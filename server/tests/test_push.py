import base64
import json
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

from app.config import Settings
from app.push import HuaweiPushClient, MailNotification


class FakeResponse:
    status_code = 200
    is_error = False

    def json(self) -> dict[str, str]:
        return {"code": "80000000", "msg": "Success", "requestId": "request"}


class FakeClient:
    def __init__(self) -> None:
        self.url = ""
        self.body: dict[str, object] = {}
        self.headers: dict[str, str] = {}

    async def post(self, url: str, json: dict[str, object], headers: dict[str, str]) -> FakeResponse:
        self.url = url
        self.body = json
        self.headers = headers
        return FakeResponse()


def write_service_account(path: Path) -> rsa.RSAPrivateKey:
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    private_pem = private_key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    ).decode("utf-8")
    path.write_text(json.dumps({
        "project_id": "101653523865009059",
        "key_id": "test-key",
        "private_key": private_pem,
        "sub_account": "test-service-account",
    }), encoding="utf-8")
    return private_key


def decode_base64url(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def test_aggregated_notification_content() -> None:
    client = HuaweiPushClient(Settings(), client=None)
    title, body = client._content(
        MailNotification("event", "backend", "local", "gmail", 20, "Alice", "Status", 3),
        "sender_subject",
    )
    assert title == "收到 3 封新邮件"
    assert body == "Alice · Status，另有 2 封"


@pytest.mark.asyncio
async def test_harmonyos_next_push_uses_v3_service_account_jwt(tmp_path: Path) -> None:
    service_account_path = tmp_path / "service-account.json"
    private_key = write_service_account(service_account_path)
    fake_client = FakeClient()
    client = HuaweiPushClient(Settings(
        huawei_push_project_id="101653523865009059",
        huawei_push_service_account_path=str(service_account_path),
    ), client=fake_client)  # type: ignore[arg-type]

    await client.send(
        "device-token",
        MailNotification("event-1", "backend", "local-account", "gmail", 20, "Alice", "Status"),
        "sender_subject",
    )

    assert fake_client.url == (
        "https://push-api.cloud.huawei.com/v3/101653523865009059/messages:send"
    )
    assert fake_client.headers["push-type"] == "0"
    assert fake_client.body["target"] == {"token": ["device-token"]}
    notification = fake_client.body["payload"]["notification"]  # type: ignore[index]
    assert notification["category"] == "MAIL"
    assert notification["foregroundShow"] is True
    assert notification["clickAction"]["actionType"] == 1
    assert notification["clickAction"]["uri"].startswith("mailhelper://mail/open?")
    data = json.loads(fake_client.body["payload"]["data"])  # type: ignore[index]
    assert data == {
        "eventId": "event-1",
        "accountId": "local-account",
        "backendAccountId": "backend",
        "provider": "gmail",
        "uid": "20",
    }

    jwt_token = fake_client.headers["Authorization"].removeprefix("Bearer ")
    encoded_header, encoded_payload, encoded_signature = jwt_token.split(".")
    assert json.loads(decode_base64url(encoded_header))["alg"] == "PS256"
    payload = json.loads(decode_base64url(encoded_payload))
    assert payload["iss"] == "test-service-account"
    assert payload["aud"] == HuaweiPushClient.token_audience
    private_key.public_key().verify(
        decode_base64url(encoded_signature),
        f"{encoded_header}.{encoded_payload}".encode("ascii"),
        padding.PSS(mgf=padding.MGF1(hashes.SHA256()), salt_length=hashes.SHA256().digest_size),
        hashes.SHA256(),
    )


def test_push_rejects_project_id_mismatch(tmp_path: Path) -> None:
    service_account_path = tmp_path / "service-account.json"
    write_service_account(service_account_path)
    client = HuaweiPushClient(Settings(
        huawei_push_project_id="different-project",
        huawei_push_service_account_path=str(service_account_path),
    ))

    with pytest.raises(RuntimeError, match="project ID does not match"):
        client._project_id(client._load_service_account())


def test_push_reports_missing_service_account_file(tmp_path: Path) -> None:
    missing_path = tmp_path / "missing.json"
    client = HuaweiPushClient(Settings(huawei_push_service_account_path=str(missing_path)))

    with pytest.raises(RuntimeError, match="service account key file not found"):
        client._load_service_account()
