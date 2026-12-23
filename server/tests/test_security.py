from cryptography.fernet import Fernet

from app.security import TokenCipher, pkce_challenge


def test_token_cipher_round_trip() -> None:
    cipher = TokenCipher(Fernet.generate_key().decode("ascii"))
    encrypted = cipher.encrypt("refresh-token")
    assert encrypted != "refresh-token"
    assert cipher.decrypt(encrypted) == "refresh-token"


def test_pkce_challenge_is_url_safe() -> None:
    challenge = pkce_challenge("a" * 64)
    assert "=" not in challenge
    assert "+" not in challenge
    assert "/" not in challenge

