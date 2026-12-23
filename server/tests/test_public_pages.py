from fastapi.testclient import TestClient

from app.main import app


client = TestClient(app)


def test_application_home_is_public_html() -> None:
    response = client.get("/")

    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/html")
    assert "邮箱助手" in response.text
    assert 'href="/privacy"' in response.text


def test_privacy_policy_describes_google_data_use() -> None:
    response = client.get("/privacy")

    assert response.status_code == 200
    assert "邮箱助手隐私权政策" in response.text
    assert "Google API Services User Data Policy" in response.text
    assert "OAuth" in response.text


def test_mailhelper_compatible_paths() -> None:
    assert client.get("/mailhelper/").status_code == 200
    assert client.get("/mailhelper/privacy").status_code == 200
