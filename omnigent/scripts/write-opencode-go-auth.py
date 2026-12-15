#!/usr/bin/env python3
"""Import the Vaultwarden key into OpenCode's shared auth volume."""

import json
import os
import sys
import tempfile
from pathlib import Path


def main() -> None:
    key = sys.stdin.read().strip()
    if not key or any(character.isspace() for character in key):
        raise SystemExit("Expected one nonempty OpenCode Go API key on stdin.")

    data_home = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
    target = data_home / "opencode/auth.json"
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        auth = json.loads(target.read_text(encoding="utf-8"))
    except FileNotFoundError:
        auth = {}
    if not isinstance(auth, dict):
        raise SystemExit("OpenCode auth.json must contain a JSON object.")
    auth["opencode-go"] = {"type": "api", "key": key}

    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=target.parent,
                                     prefix=".auth.", delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(auth, output)
            output.write("\n")
            output.close()
            temporary.replace(target)
        finally:
            temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
