from contextlib import asynccontextmanager
from datetime import datetime
from urllib.parse import urlencode

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request, status
from fastapi.responses import HTMLResponse, RedirectResponse
from starlette.concurrency import run_in_threadpool
from sqlalchemy import delete, select, text
from sqlalchemy.ext.asyncio import AsyncSession

from app.auth import current_installation
from app.config import get_settings
from app.database import get_session
from app.models import DeviceRegistrationCode, Installation, MailAccount, MailOperationReceipt, Provider
from app.oauth import OAuthManager
from app.public_pages import home_page, html_response, privacy_page
from app.schemas import (
    AccessTokenResponse,
    HealthResponse,
    InstallationRegister,
    InstallationResponse,
    NotificationPreferences,
    OAuthCompleteRequest,
    OAuthCompleteResponse,
    OAuthStartRequest,
    OAuthStartResponse,
)
from app.security import hash_secret, random_token
from app.gmail_relay import Folder, GmailRelay, OperationRequest, PageRequest, RecordsRequest, SendRequest


@asynccontextmanager
async def lifespan(_: FastAPI):
    yield


app = FastAPI(title="Mail Helper Push API", version="1.0.0", lifespan=lifespan)


@app.middleware("http")
async def prevent_api_caching(request: Request, call_next):
    response = await call_next(request)
    if request.url.path.startswith("/v1/"):
        response.headers["Cache-Control"] = "no-store"
        response.headers["Pragma"] = "no-cache"
    return response


@app.get("/", response_class=HTMLResponse, include_in_schema=False)
@app.get("/mailhelper", response_class=HTMLResponse, include_in_schema=False)
@app.get("/mailhelper/", response_class=HTMLResponse, include_in_schema=False)
async def application_home() -> HTMLResponse:
    return html_response(home_page(get_settings().support_email))


@app.get("/privacy", response_class=HTMLResponse, include_in_schema=False)
@app.get("/mailhelper/privacy", response_class=HTMLResponse, include_in_schema=False)
async def application_privacy() -> HTMLResponse:
    return html_response(privacy_page(get_settings().support_email))


@app.get("/health/live", response_model=HealthResponse)
async def live() -> HealthResponse:
    return HealthResponse(status="ok")


@app.get("/health/ready", response_model=HealthResponse)
async def ready(session: AsyncSession = Depends(get_session)) -> HealthResponse:
    try:
        get_settings().validate_runtime_secrets()
        await session.execute(text("SELECT 1"))
    except Exception as error:
        raise HTTPException(status_code=503, detail="Service is not ready") from error
    return HealthResponse(status="ready")


@app.post("/v1/installations/register", response_model=InstallationResponse)
async def register_installation(
    body: InstallationRegister,
    authorization: str | None = Header(default=None),
    session: AsyncSession = Depends(get_session),
) -> InstallationResponse:
    if authorization:
        if not authorization.startswith("Bearer ") or not authorization[7:].strip():
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid installation token")
        installation = await session.scalar(
            select(Installation).where(
                Installation.bearer_hash == hash_secret(authorization[7:].strip()),
                Installation.active.is_(True),
            )
        )
        if installation is None:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid installation token")
        installation.push_token = body.push_token
        installation.active = True
        installation.last_seen_at = datetime.utcnow()
        await session.commit()
        return InstallationResponse(installation_id=installation.id)

    registration_code = body.registration_code.strip().upper()
    if not registration_code:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Device registration is closed; a one-time registration code is required",
        )
    now = datetime.utcnow()
    code = await session.scalar(
        select(DeviceRegistrationCode)
        .where(DeviceRegistrationCode.code_hash == hash_secret(registration_code))
        .with_for_update()
    )
    if code is None or code.consumed_at is not None or code.expires_at <= now:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="The device registration code is invalid, expired, or already used",
        )
    bearer = random_token(48)
    installation = Installation(bearer_hash=hash_secret(bearer), push_token=body.push_token)
    session.add(installation)
    await session.flush()
    code.consumed_at = now
    code.consumed_by_installation_id = installation.id
    await session.commit()
    return InstallationResponse(installation_id=installation.id, bearer_token=bearer)


@app.patch("/v1/installations/preferences", response_model=InstallationResponse)
@app.put("/v1/installations/preferences", response_model=InstallationResponse)
async def update_preferences(
    body: NotificationPreferences,
    installation: Installation = Depends(current_installation),
    session: AsyncSession = Depends(get_session),
) -> InstallationResponse:
    installation.notifications_enabled = body.notifications_enabled
    installation.quiet_hours_enabled = body.quiet_hours_enabled
    installation.quiet_hours_start = body.quiet_hours_start
    installation.quiet_hours_end = body.quiet_hours_end
    installation.preview_mode = body.preview_mode
    await session.commit()
    return InstallationResponse(installation_id=installation.id)


@app.post("/v1/oauth/start", response_model=OAuthStartResponse)
async def oauth_start(
    body: OAuthStartRequest,
    installation: Installation = Depends(current_installation),
    session: AsyncSession = Depends(get_session),
) -> OAuthStartResponse:
    url = await OAuthManager().start(
        session, installation.id, body.provider, str(body.email), body.client_account_id
    )
    return OAuthStartResponse(authorization_url=url)


@app.get("/v1/oauth/callback/{provider}")
async def oauth_callback(
    provider: Provider,
    state: str = Query(default=""),
    code: str = Query(default=""),
    error: str = Query(default=""),
    error_description: str = Query(default=""),
    session: AsyncSession = Depends(get_session),
):
    deep_link = get_settings().app_deep_link
    if error or not state or not code:
        query = urlencode({"error": error_description or error or "OAuth authorization was cancelled"})
        return RedirectResponse(f"{deep_link}?{query}", status_code=302)
    try:
        grant = await OAuthManager().callback(session, provider, state, code)
    except Exception as callback_error:
        detail = callback_error.detail if isinstance(callback_error, HTTPException) else "OAuth callback failed"
        return RedirectResponse(f"{deep_link}?{urlencode({'error': str(detail)})}", status_code=302)
    return RedirectResponse(f"{deep_link}?{urlencode({'grant': grant})}", status_code=302)


@app.post("/v1/oauth/complete", response_model=OAuthCompleteResponse)
async def oauth_complete(
    body: OAuthCompleteRequest,
    installation: Installation = Depends(current_installation),
    session: AsyncSession = Depends(get_session),
) -> OAuthCompleteResponse:
    account, token, expires_at = await OAuthManager().consume_grant(session, installation.id, body.grant)
    return OAuthCompleteResponse(
        account_id=account.id,
        client_account_id=account.client_account_id,
        provider=account.provider,
        email=account.email,
        access_token=token,
        expires_at=int(expires_at.timestamp() * 1000),
    )


async def owned_account(
    account_id: str,
    installation: Installation,
    session: AsyncSession,
) -> MailAccount:
    account = await session.scalar(
        select(MailAccount).where(
            MailAccount.id == account_id, MailAccount.installation_id == installation.id
        )
    )
    if account is None:
        raise HTTPException(status_code=404, detail="Mail account not found")
    return account


async def gmail_relay(
    account_id: str,
    installation: Installation = Depends(current_installation),
    session: AsyncSession = Depends(get_session),
) -> GmailRelay:
    account = await owned_account(account_id, installation, session)
    if account.provider != Provider.GMAIL or not account.enabled:
        raise HTTPException(400, "此接口仅支持已启用的 Gmail 账户")
    token, _ = await OAuthManager().access_token(session, account)
    relay = GmailRelay(account.email, token)
    # Token refresh takes a row lock; release it before any slow mailbox I/O.
    await session.commit()
    return relay


@app.post("/v1/accounts/{account_id}/gmail/probe")
async def gmail_probe(relay: GmailRelay = Depends(gmail_relay)):
    return await run_in_threadpool(relay.probe)


@app.post("/v1/accounts/{account_id}/gmail/page")
async def gmail_page(body: PageRequest, relay: GmailRelay = Depends(gmail_relay)):
    return await run_in_threadpool(relay.page, body)


@app.post("/v1/accounts/{account_id}/gmail/records")
async def gmail_records(body: RecordsRequest, relay: GmailRelay = Depends(gmail_relay)):
    return await run_in_threadpool(relay.records, body)


@app.post("/v1/accounts/{account_id}/gmail/summaries")
async def gmail_summaries(body: PageRequest, relay: GmailRelay = Depends(gmail_relay)):
    return await run_in_threadpool(relay.summaries, body)


@app.get("/v1/accounts/{account_id}/gmail/messages/{uid}")
async def gmail_message(
    uid: int,
    folder: Folder,
    validity: str = Query(default="", max_length=64),
    relay: GmailRelay = Depends(gmail_relay),
):
    if uid <= 0:
        raise HTTPException(422, "Invalid UID")
    return await run_in_threadpool(relay.record, folder, uid, validity)


@app.get("/v1/accounts/{account_id}/gmail/messages/{uid}/attachments")
async def gmail_attachment_metadata(uid: int, folder: Folder, relay: GmailRelay = Depends(gmail_relay)):
    if uid <= 0:
        raise HTTPException(422, "Invalid UID")
    return await run_in_threadpool(relay.metadata, folder, uid)


@app.get("/v1/accounts/{account_id}/gmail/messages/{uid}/attachment")
async def gmail_attachment(
    uid: int,
    folder: Folder,
    part_id: str = Query(default="", pattern=r"^(?:\d+(?:\.\d+)*)?$", max_length=80),
    index: int = Query(default=0, ge=0, le=1000),
    relay: GmailRelay = Depends(gmail_relay),
):
    if uid <= 0:
        raise HTTPException(422, "Invalid UID")
    return await run_in_threadpool(relay.attachment, folder, uid, part_id, index)


@app.post("/v1/accounts/{account_id}/gmail/operations")
async def gmail_operation(
    account_id: str, body: OperationRequest, relay: GmailRelay = Depends(gmail_relay),
    session: AsyncSession = Depends(get_session),
):
    if not body.request_id:
        raise HTTPException(422, "操作需要 request_id")
    # Serialize mutations per owned mailbox; replay the recorded destination UID
    # if the HTTP response was lost after a successful move.
    account = await session.scalar(select(MailAccount).where(MailAccount.id == account_id).with_for_update())
    if account is None:
        raise HTTPException(404, "Mail account not found")
    receipt = await session.get(MailOperationReceipt, (account_id, body.request_id))
    if receipt:
        return {"remoteUid": receipt.remote_uid, "remoteFolder": receipt.remote_folder}
    result = await run_in_threadpool(relay.execute, body)
    session.add(MailOperationReceipt(account_id=account_id, request_id=body.request_id,
                                    remote_uid=result["remoteUid"], remote_folder=result["remoteFolder"]))
    await session.commit()
    return result


@app.post("/v1/accounts/{account_id}/gmail/send")
async def gmail_send(body: SendRequest, relay: GmailRelay = Depends(gmail_relay)):
    return await run_in_threadpool(relay.send, body)


@app.get("/v1/accounts/{account_id}/access-token", response_model=AccessTokenResponse)
async def account_access_token(
    account_id: str,
    installation: Installation = Depends(current_installation),
    session: AsyncSession = Depends(get_session),
) -> AccessTokenResponse:
    account = await owned_account(account_id, installation, session)
    token, expires_at = await OAuthManager().access_token(session, account)
    return AccessTokenResponse(access_token=token, expires_at=int(expires_at.timestamp() * 1000))


@app.delete("/v1/accounts/{account_id}", status_code=status.HTTP_204_NO_CONTENT)
async def remove_account(
    account_id: str,
    installation: Installation = Depends(current_installation),
    session: AsyncSession = Depends(get_session),
) -> None:
    account = await owned_account(account_id, installation, session)
    await session.execute(delete(MailAccount).where(MailAccount.id == account.id))
    await session.commit()
