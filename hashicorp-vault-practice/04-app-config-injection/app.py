import os
import sys


def main() -> int:
    app_env = os.environ.get("APP_ENV", "dev")
    db_user = os.environ.get("DB_USER")
    db_pass = os.environ.get("DB_PASS")

    if not db_user or not db_pass:
        print("ERROR: Missing required DB_USER or DB_PASS environment variables.", file=sys.stderr)
        return 1

    # Never log secret values in application stdout/stderr
    print(f"Starting app check in environment: {app_env}")
    print(f"DB_USER={db_user}, DB_PASS configured (length={len(db_pass)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
