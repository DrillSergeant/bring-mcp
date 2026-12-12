"""Check the remote server's configuration without serving and without network.

Usage (in the image): python -m bring_mcp.check_config

Imports server.py, which validates every setting at import time, with a throwaway
DATA_DIR so the real database is not touched. Prints "config ok" (exit 0) or one
line "invalid configuration: <reason>" on stderr (exit 1). The reason never holds
a secret: the server's own messages name variables, not their values (except
PUBLIC_URL and LISTEN_HOST, which are not secret), and other errors are reported
by exception type only.
"""

import os
import sys
import tempfile


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        os.environ["DATA_DIR"] = tmp
        try:
            import bring_mcp.server  # noqa: F401
        except SystemExit as e:
            print(f"invalid configuration: {e.code}", file=sys.stderr)
            return 1
        except Exception as e:
            print(f"invalid configuration: {type(e).__name__} while loading the server", file=sys.stderr)
            return 1
    print("config ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
