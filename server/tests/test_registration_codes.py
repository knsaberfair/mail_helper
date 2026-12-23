import re

from app.registration_codes import generate_registration_code


def test_registration_code_is_human_readable_and_high_entropy() -> None:
    codes = {generate_registration_code() for _ in range(20)}

    assert len(codes) == 20
    assert all(re.fullmatch(r"MH-[A-Z2-9]{4}(?:-[A-Z2-9]{4}){3}", code) for code in codes)
    assert all("0" not in code and "1" not in code and "I" not in code and "O" not in code for code in codes)
