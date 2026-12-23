import base64
import json
from dataclasses import dataclass
from pathlib import Path
from time import time
from urllib.parse import urlencode

import httpx
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

from app.config import Settings, get_settings


@dataclass(frozen=True)
class MailNotification:
    event_id: str
    account_id: str
    client_account_id: str
    provider: str
    uid: int
    sender: str
    subject: str
    count: int = 1


class HuaweiPushClient:
    token_audience = "https://oauth-login.cloud.huawei.com/oauth2/v3/token"

    def __init__(self, settings: Settings | None = None, client: httpx.AsyncClient | None = None):
        self.settings = settings or get_settings()
        self.client = client
        self._jwt_token = ""
        self._jwt_expires_at = 0
        self._service_account: dict[str, str] | None = None

    async def send(self, push_token: str, notification: MailNotification, preview_mode: str) -> None:
        if not self.settings.huawei_push_service_account_path:
            raise RuntimeError("Huawei Push service account key is not configured")
        service_account = self._load_service_account()
        project_id = self._project_id(service_account)
        jwt_token = self._server_token(service_account)
        title, body = self._content(notification, preview_mode)
        data = {
            "eventId": notification.event_id,
            "accountId": notification.client_account_id,
            "backendAccountId": notification.account_id,
            "provider": notification.provider,
            "uid": str(notification.uid),
        }
        deep_link = "mailhelper://mail/open?" + urlencode(data)
        message = {
            "payload": {
                # Push Kit exposes this JSON string to receiveMessage().  Keep it
                # alongside the notification so the foreground app can refresh
                # the matching mailbox instead of silently discarding the event.
                "data": json.dumps(data, ensure_ascii=False, separators=(",", ":")),
                "notification": {
                    "category": "MAIL",
                    "title": title,
                    "body": body,
                    "clickAction": {
                        "actionType": 1,
                        "uri": deep_link,
                        "data": data,
                    },
                    "style": 0,
                    # Let Push Kit render the notification in both foreground and
                    # background. The data payload still drives in-app refresh.
                    "foregroundShow": True,
                    "appMessageId": notification.event_id,
                },
            },
            "pushOptions": {"ttl": 86400},
            "target": {"token": [push_token]},
        }
        endpoint = f"https://push-api.cloud.huawei.com/v3/{project_id}/messages:send"
        client = self.client or httpx.AsyncClient(timeout=20)
        owns_client = self.client is None
        try:
            response = await client.post(
                endpoint,
                json=message,
                headers={
                    "Authorization": f"Bearer {jwt_token}",
                    "Content-Type": "application/json",
                    "push-type": "0",
                },
            )
            try:
                payload = response.json()
            except (ValueError, TypeError):
                payload = {}
            if response.is_error:
                detail = self._safe_error_message(payload.get("msg", "unknown error"), push_token)
                raise RuntimeError(
                    f"Huawei Push request failed with HTTP {response.status_code}: {detail}"
                )
            if str(payload.get("code", "80000000")) != "80000000":
                detail = self._safe_error_message(payload.get("msg", "unknown error"), push_token)
                raise RuntimeError(f"Huawei Push rejected the message: {detail}")
        finally:
            if owns_client:
                await client.aclose()

    def _content(self, notification: MailNotification, preview_mode: str) -> tuple[str, str]:
        title = "邮箱助手" if notification.count == 1 else f"收到 {notification.count} 封新邮件"
        if preview_mode == "hidden":
            return title, "你有新邮件"
        if preview_mode == "sender_only":
            return title, notification.sender or "新邮件"
        body = notification.subject or "（无主题）"
        if notification.sender:
            body = f"{notification.sender} · {body}"
        if notification.count > 1:
            body += f"，另有 {notification.count - 1} 封"
        return title, body

    def _load_service_account(self) -> dict[str, str]:
        if self._service_account is not None:
            return self._service_account
        path = Path(self.settings.huawei_push_service_account_path)
        if not path.is_file():
            raise RuntimeError(f"Huawei Push service account key file not found: {path}")
        try:
            payload = json.loads(path.read_text(encoding="utf-8"))
        except OSError as error:
            raise RuntimeError(f"Unable to read Huawei Push service account key: {path}") from error
        except (ValueError, TypeError) as error:
            raise RuntimeError(f"Huawei Push service account key is not valid JSON: {path}") from error
        required = ("project_id", "key_id", "private_key", "sub_account")
        service_account = {name: str(payload.get(name, "")).strip() for name in required}
        missing = [name for name in required if not service_account[name]]
        if missing:
            raise RuntimeError(
                "Huawei Push service account key is incomplete: " + ", ".join(missing)
            )
        self._service_account = service_account
        return service_account

    def _project_id(self, service_account: dict[str, str]) -> str:
        project_id = self.settings.huawei_push_project_id.strip()
        service_project_id = service_account["project_id"]
        if project_id and project_id != service_project_id:
            raise RuntimeError("Huawei Push project ID does not match the service account key")
        return project_id or service_project_id

    def _server_token(self, service_account: dict[str, str]) -> str:
        now = int(time())
        if self._jwt_token and self._jwt_expires_at > now + 120:
            return self._jwt_token
        header = {"kid": service_account["key_id"], "typ": "JWT", "alg": "PS256"}
        self._jwt_expires_at = now + 3600
        payload = {
            "aud": self.token_audience,
            "iss": service_account["sub_account"],
            "exp": self._jwt_expires_at,
            "iat": now,
        }
        encoded_header = self._base64url_json(header)
        encoded_payload = self._base64url_json(payload)
        signing_input = f"{encoded_header}.{encoded_payload}".encode("ascii")
        try:
            private_key = serialization.load_pem_private_key(
                service_account["private_key"].replace("\\n", "\n").encode("utf-8"),
                password=None,
            )
        except (TypeError, ValueError) as error:
            raise RuntimeError("Huawei Push service account private key is invalid") from error
        if not isinstance(private_key, rsa.RSAPrivateKey):
            raise RuntimeError("Huawei Push service account private key must be RSA")
        signature = private_key.sign(
            signing_input,
            padding.PSS(mgf=padding.MGF1(hashes.SHA256()), salt_length=hashes.SHA256().digest_size),
            hashes.SHA256(),
        )
        self._jwt_token = f"{encoded_header}.{encoded_payload}.{self._base64url(signature)}"
        return self._jwt_token

    @staticmethod
    def _base64url_json(value: dict[str, object]) -> str:
        raw = json.dumps(value, ensure_ascii=True, separators=(",", ":")).encode("utf-8")
        return HuaweiPushClient._base64url(raw)

    @staticmethod
    def _base64url(value: bytes) -> str:
        return base64.urlsafe_b64encode(value).rstrip(b"=").decode("ascii")

    @staticmethod
    def _safe_error_message(message: object, push_token: str) -> str:
        return str(message).replace(push_token, "<push-token>")
