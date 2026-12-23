import base64
import hashlib
import hmac
import secrets

from cryptography.fernet import Fernet, InvalidToken

from app.config import get_settings


def random_token(size: int = 32) -> str:
    return secrets.token_urlsafe(size)


def hash_secret(value: str) -> str:
    key = get_settings().installation_hash_secret.encode("utf-8")
    return hmac.new(key, value.encode("utf-8"), hashlib.sha256).hexdigest()


def pkce_challenge(verifier: str) -> str:
    digest = hashlib.sha256(verifier.encode("ascii")).digest()
    return base64.urlsafe_b64encode(digest).decode("ascii").rstrip("=")


class TokenCipher:
    def __init__(self, key: str | None = None):
        configured = key or get_settings().token_encryption_key
        try:
            self._fernet = Fernet(configured.encode("ascii"))
        except (ValueError, TypeError) as error:
            raise RuntimeError("TOKEN_ENCRYPTION_KEY must be a valid Fernet key") from error

    def encrypt(self, value: str) -> str:
        return self._fernet.encrypt(value.encode("utf-8")).decode("ascii")

    def decrypt(self, value: str) -> str:
        try:
            return self._fernet.decrypt(value.encode("ascii")).decode("utf-8")
        except InvalidToken as error:
            raise RuntimeError("Stored OAuth token cannot be decrypted") from error

