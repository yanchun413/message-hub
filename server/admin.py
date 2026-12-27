import os
from getpass import getpass
from pathlib import Path

from argon2 import PasswordHasher


def main():
    root = Path(os.getenv("HUB_DATA", "state"))
    root.mkdir(exist_ok=True, parents=True)
    pw = getpass("Administrator password: ")
    if len(pw) < 10 or pw != getpass("Confirm: "):
        raise SystemExit("Passwords differ or too short.")
    path = root / "admin.hash"
    path.write_text(PasswordHasher().hash(pw))
    path.chmod(0o600)
    print("Updated. Restart the relay to invalidate active sessions.")


if __name__ == "__main__":
    main()
