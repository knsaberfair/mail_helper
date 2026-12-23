from dataclasses import dataclass
from datetime import datetime, timedelta
from urllib.parse import urlencode

import httpx
from fastapi import HTTPException
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.config import Settings, get_settings
from app.models import MailAccount, OAuthGrant, OAuthState, Provider
from app.security import TokenCipher, hash_secret, pkce_challenge, random_token


@dataclass(frozen=True)
class ProviderConfig:
    authorization_endpoint: str
    token_endpoint: str
    client_id: str
    client_secret: str
    scope: str
    imap_host: str


@dataclass(frozen=True)
class TokenResult:
    access_token: str
    refresh_token: str
    expires_at: datetime
    scope: str


def provider_config(provider: Provider, settings: Settings | None = None) -> ProviderConfig:
    settings = settings or get_settings()
    if provider == Provider.GMAIL:
        return ProviderConfig(
            "https://accounts.google.com/o/oauth2/v2/auth",
            "https://oauth2.googleapis.com/token",
            settings.gmail_client_id,
            settings.gmail_client_secret,
            "openid email https://mail.google.com/",
            "imap.gmail.com",
        )
    return ProviderConfig(
        "https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize",
        "https://login.microsoftonline.com/consumers/oauth2/v2.0/token",
        settings.outlook_client_id,
        "",
        "offline_access openid email https://outlook.office.com/IMAP.AccessAsUser.All "
        "https://outlook.office.com/SMTP.Send",
        "outlook.office365.com",
    )


class OAuthManager:
    def __init__(self, settings: Settings | None = None, client: httpx.AsyncClient | None = None):
        self.settings = settings or get_settings()
        self.client = client
        self.cipher = TokenCipher(self.settings.token_encryption_key)

    async def start(
        self,
        session: AsyncSession,
        installation_id: str,
        provider: Provider,
        email: str,
        client_account_id: str,
    ) -> str:
        config = provider_config(provider, self.settings)
        if not config.client_id:
            raise HTTPException(status_code=503, detail=f"{provider.value} OAuth is not configured")
        state = random_token(32)
        verifier = random_token(64)
        callback = f"{self.settings.public_base_url.rstrip('/')}/v1/oauth/callback/{provider.value}"
        session.add(
            OAuthState(
                state_hash=hash_secret(state),
                installation_id=installation_id,
                provider=provider,
                email=email,
                client_account_id=client_account_id,
                code_verifier=verifier,
                expires_at=datetime.utcnow() + timedelta(minutes=10),
            )
        )
        await session.commit()
        parameters = {
            "client_id": config.client_id,
            "redirect_uri": callback,
            "response_type": "code",
            "scope": config.scope,
            "state": state,
            "code_challenge": pkce_challenge(verifier),
            "code_challenge_method": "S256",
            "login_hint": email,
        }
        if provider == Provider.GMAIL:
            parameters.update({"access_type": "offline", "prompt": "consent"})
        else:
            parameters["response_mode"] = "query"
        return f"{config.authorization_endpoint}?{urlencode(parameters)}"

    async def callback(
        self, session: AsyncSession, provider: Provider, state: str, code: str
    ) -> str:
        oauth_state = await session.get(OAuthState, hash_secret(state))
        if oauth_state is None or oauth_state.provider != provider or oauth_state.expires_at <= datetime.utcnow():
            raise HTTPException(status_code=400, detail="OAuth state is invalid or expired")
        token = await self.exchange_code(provider, code, oauth_state.code_verifier)
        account = await session.scalar(
            select(MailAccount).where(
                MailAccount.installation_id == oauth_state.installation_id,
                MailAccount.client_account_id == oauth_state.client_account_id,
            )
        )
        config = provider_config(provider, self.settings)
        if account is None:
            account = MailAccount(
                installation_id=oauth_state.installation_id,
                client_account_id=oauth_state.client_account_id,
                provider=provider,
                email=oauth_state.email,
                encrypted_refresh_token=self.cipher.encrypt(token.refresh_token),
                token_endpoint=config.token_endpoint,
                scope=token.scope,
                imap_host=config.imap_host,
            )
            session.add(account)
            await session.flush()
        else:
            account.provider = provider
            account.email = oauth_state.email
            account.encrypted_refresh_token = self.cipher.encrypt(token.refresh_token)
            account.token_endpoint = config.token_endpoint
            account.scope = token.scope
            account.imap_host = config.imap_host
            account.enabled = True
        account.access_token_cache = self.cipher.encrypt(token.access_token)
        account.access_token_expires_at = token.expires_at
        grant = random_token(32)
        session.add(
            OAuthGrant(
                grant_hash=hash_secret(grant),
                installation_id=oauth_state.installation_id,
                mail_account_id=account.id,
                expires_at=datetime.utcnow() + timedelta(seconds=self.settings.oauth_grant_ttl_seconds),
            )
        )
        await session.delete(oauth_state)
        await session.commit()
        return grant

    async def consume_grant(
        self, session: AsyncSession, installation_id: str, grant: str
    ) -> tuple[MailAccount, str, datetime]:
        oauth_grant = await session.get(OAuthGrant, hash_secret(grant))
        now = datetime.utcnow()
        if (
            oauth_grant is None
            or oauth_grant.installation_id != installation_id
            or oauth_grant.consumed_at is not None
            or oauth_grant.expires_at <= now
        ):
            raise HTTPException(status_code=400, detail="OAuth grant is invalid or expired")
        account = await session.get(MailAccount, oauth_grant.mail_account_id)
        if account is None:
            raise HTTPException(status_code=404, detail="Mail account not found")
        token, expires_at = await self.access_token(session, account)
        oauth_grant.consumed_at = now
        await session.commit()
        return account, token, expires_at

    async def access_token(self, session: AsyncSession, account: MailAccount) -> tuple[str, datetime]:
        locked_account = await session.scalar(
            select(MailAccount)
            .where(MailAccount.id == account.id)
            .with_for_update()
            .execution_options(populate_existing=True)
        )
        if locked_account is None:
            raise HTTPException(status_code=404, detail="Mail account not found")
        account = locked_account
        now = datetime.utcnow()
        if account.access_token_cache and account.access_token_expires_at:
            if account.access_token_expires_at > now + timedelta(minutes=5):
                return self.cipher.decrypt(account.access_token_cache), account.access_token_expires_at
        refresh_token = self.cipher.decrypt(account.encrypted_refresh_token)
        refreshed = await self.refresh(account.provider, refresh_token, account.scope, account.token_endpoint)
        account.access_token_cache = self.cipher.encrypt(refreshed.access_token)
        account.access_token_expires_at = refreshed.expires_at
        account.scope = refreshed.scope
        if refreshed.refresh_token and refreshed.refresh_token != refresh_token:
            account.encrypted_refresh_token = self.cipher.encrypt(refreshed.refresh_token)
        await session.commit()
        return refreshed.access_token, refreshed.expires_at

    async def exchange_code(self, provider: Provider, code: str, verifier: str) -> TokenResult:
        config = provider_config(provider, self.settings)
        callback = f"{self.settings.public_base_url.rstrip('/')}/v1/oauth/callback/{provider.value}"
        form = {
            "client_id": config.client_id,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": callback,
            "grant_type": "authorization_code",
        }
        if config.client_secret:
            form["client_secret"] = config.client_secret
        return await self._request_token(config.token_endpoint, form, config.scope, require_refresh=True)

    async def refresh(
        self, provider: Provider, refresh_token: str, scope: str, endpoint: str
    ) -> TokenResult:
        config = provider_config(provider, self.settings)
        form = {
            "client_id": config.client_id,
            "refresh_token": refresh_token,
            "grant_type": "refresh_token",
            "scope": scope or config.scope,
        }
        if config.client_secret:
            form["client_secret"] = config.client_secret
        result = await self._request_token(endpoint or config.token_endpoint, form, scope or config.scope)
        if not result.refresh_token:
            return TokenResult(result.access_token, refresh_token, result.expires_at, result.scope)
        return result

    async def _request_token(
        self, endpoint: str, form: dict[str, str], default_scope: str, require_refresh: bool = False
    ) -> TokenResult:
        client = self.client or httpx.AsyncClient(timeout=20)
        owns_client = self.client is None
        try:
            response = await client.post(endpoint, data=form, headers={"Accept": "application/json"})
            data = response.json()
            if response.is_error or not data.get("access_token"):
                detail = data.get("error_description") or data.get("error") or "OAuth token request failed"
                raise HTTPException(status_code=502, detail=detail)
            refresh_token = data.get("refresh_token", "")
            if require_refresh and not refresh_token:
                raise HTTPException(status_code=502, detail="OAuth provider did not return a refresh token")
            return TokenResult(
                access_token=data["access_token"],
                refresh_token=refresh_token,
                expires_at=datetime.utcnow() + timedelta(seconds=max(60, int(data.get("expires_in", 3600)))),
                scope=data.get("scope", default_scope),
            )
        finally:
            if owns_client:
                await client.aclose()
