from typing import Literal

from pydantic import BaseModel, EmailStr, Field

from app.models import Provider


class InstallationRegister(BaseModel):
    push_token: str = Field(default="", max_length=4096)
    registration_code: str = Field(default="", max_length=128)


class InstallationResponse(BaseModel):
    installation_id: str
    bearer_token: str | None = None


class NotificationPreferences(BaseModel):
    notifications_enabled: bool = True
    quiet_hours_enabled: bool = False
    quiet_hours_start: int = Field(default=22, ge=0, le=23)
    quiet_hours_end: int = Field(default=8, ge=0, le=23)
    preview_mode: Literal["sender_subject", "sender_only", "hidden"] = "sender_subject"


class OAuthStartRequest(BaseModel):
    provider: Provider
    email: EmailStr
    client_account_id: str = Field(min_length=3, max_length=80)


class OAuthStartResponse(BaseModel):
    authorization_url: str


class OAuthCompleteRequest(BaseModel):
    grant: str = Field(min_length=16, max_length=512)


class OAuthCompleteResponse(BaseModel):
    account_id: str
    client_account_id: str
    provider: Provider
    email: str
    access_token: str
    expires_at: int


class AccessTokenResponse(BaseModel):
    access_token: str
    expires_at: int


class HealthResponse(BaseModel):
    status: str
