import json
from functools import lru_cache
from pathlib import Path

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    database_url: str = "mysql+asyncmy://mailhelper:password@localhost:3306/mailhelper?charset=utf8mb4"
    public_base_url: str = "https://mail.example.com"
    token_encryption_key: str = ""
    installation_hash_secret: str = Field(default="", min_length=0)

    gmail_client_id: str = ""
    gmail_client_secret: str = ""
    outlook_client_id: str = ""
    outlook_client_secret: str = ""

    huawei_push_client_id: str = ""
    huawei_push_client_secret: str = ""
    huawei_push_app_id: str = ""
    huawei_push_project_id: str = ""
    huawei_agconnect_config_path: str = ""
    huawei_push_service_account_path: str = ""
    app_deep_link: str = "mailhelper://oauth/complete"
    support_email: str = "cybertron1102@gmail.com"

    oauth_grant_ttl_seconds: int = 300
    push_aggregation_seconds: int = 5
    imap_reconnect_max_seconds: int = 900
    log_level: str = "INFO"

    def validate_runtime_secrets(self) -> None:
        if len(self.installation_hash_secret) < 32:
            raise RuntimeError("INSTALLATION_HASH_SECRET must contain at least 32 characters")
        if not self.token_encryption_key:
            raise RuntimeError("TOKEN_ENCRYPTION_KEY is required")
        required = {
            "GMAIL_CLIENT_ID": self.gmail_client_id,
            "GMAIL_CLIENT_SECRET": self.gmail_client_secret,
            "OUTLOOK_CLIENT_ID": self.outlook_client_id,
            "HUAWEI_PUSH_PROJECT_ID": self.huawei_push_project_id,
            "HUAWEI_PUSH_SERVICE_ACCOUNT_PATH": self.huawei_push_service_account_path,
        }
        missing = [name for name, value in required.items() if not value]
        if missing:
            raise RuntimeError(f"Missing required settings: {', '.join(missing)}")


@lru_cache
def get_settings() -> Settings:
    settings = Settings()
    config_path = settings.huawei_agconnect_config_path.strip()
    if not config_path:
        return settings

    path = Path(config_path)
    # AGConnect metadata is optional for Push v3. A missing host-side bind
    # mount is represented by Docker as a directory; ignore it and use the
    # explicitly configured HUAWEI_PUSH_PROJECT_ID instead.
    if not path.is_file():
        return settings

    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
        client = payload.get("client", {})
        app_id = str(client.get("app_id", "")).strip()
        project_id = str(client.get("project_id", "")).strip()
    except (OSError, ValueError, TypeError) as error:
        raise RuntimeError("Unable to load Huawei AGConnect configuration") from error

    if not app_id:
        raise RuntimeError("Huawei AGConnect configuration is incomplete")
    settings.huawei_push_app_id = app_id
    if project_id:
        settings.huawei_push_project_id = project_id
    return settings
