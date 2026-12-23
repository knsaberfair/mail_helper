from app.config import Settings
from app.models import Provider
from app.oauth import provider_config


def test_outlook_public_client_does_not_send_secret() -> None:
    config = provider_config(
        Provider.OUTLOOK,
        Settings(outlook_client_id="outlook-client", outlook_client_secret="must-not-be-sent"),
    )

    assert config.client_id == "outlook-client"
    assert config.client_secret == ""


def test_gmail_confidential_client_keeps_secret() -> None:
    config = provider_config(
        Provider.GMAIL,
        Settings(gmail_client_id="gmail-client", gmail_client_secret="gmail-secret"),
    )

    assert config.client_secret == "gmail-secret"
