#!/bin/sh
set -eu

data_home=${XDG_DATA_HOME:-"$HOME/.local/share"}
if [ -z "${OPENCODE_GO_API_KEY:-}" ]; then
    OPENCODE_GO_API_KEY=$(python3 -c '
import json
import sys
from pathlib import Path

for filename in sys.argv[1:]:
    try:
        value = json.loads(Path(filename).read_text())["opencode-go"]["key"]
    except (OSError, ValueError, KeyError, TypeError):
        continue
    if isinstance(value, str) and value:
        sys.stdout.write(value)
        break
' "$HOME/.local/share/opencode/auth.json" "$data_home/opencode/auth.json")
    export OPENCODE_GO_API_KEY
fi

# Omnigent gives each native conversation its own XDG data directory.
if [ -n "${XDG_DATA_HOME:-}" ]; then
    OPENCODE_GO_SESSION_ID=$(printf '%s' "$data_home" | sha256sum | cut -d ' ' -f 1)
else
    OPENCODE_GO_SESSION_ID=$(cat /proc/sys/kernel/random/uuid)
fi
export OPENCODE_GO_SESSION_ID

if [ -d "$data_home/opencode" ] && [ ! -w "$data_home/opencode" ]; then
    shared_auth="$data_home/opencode/auth.json"
    export XDG_DATA_HOME="$HOME/.local/share/omnigent-opencode"
    umask 077
    mkdir -p "$XDG_DATA_HOME/opencode"
    if [ -r "$shared_auth" ] && [ ! -e "$XDG_DATA_HOME/opencode/auth.json" ]; then
        cp -n "$shared_auth" "$XDG_DATA_HOME/opencode/auth.json"
    fi
fi

exec "$HOME/.opencode/bin/opencode-real" "$@"
