#!/bin/sh
set -eu

# Resolve Compose and build paths from any working directory.
stack_dir=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
cd "$stack_dir"

for command_name in bw bwbio jq podman; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "Required command not found: $command_name" >&2
    exit 1
  fi
done

cleanup_secrets() {
  unset BW_SESSION CURSOR_API_KEY MAAS_API_KEY AI_GITHUB_TOKEN AI_GIT_NAME AI_GIT_EMAIL
  unset RHAI_MAAS_API_KEY OPENCODE_GO_API_KEY
  unset AI_SSH_KEY_B64 AI_GPG_KEY_B64
}
trap cleanup_secrets EXIT HUP INT TERM

echo "Requesting Vaultwarden Touch ID..."
if ! BW_SESSION=$(bwbio unlock --raw 2>/dev/null) || [ -z "$BW_SESSION" ]; then
  echo "Vaultwarden Touch ID unlock failed; the Bitwarden Desktop app is disconnected or locked." >&2
  echo "Open and unlock Bitwarden Desktop, confirm browser integration is enabled, then rerun this script." >&2
  echo "No Vaultwarden credentials were loaded into Omnigent." >&2
  exit 1
fi
export BW_SESSION

echo "Syncing Vaultwarden changes..."
bw sync >/dev/null

echo "Fetching runner credentials from Vaultwarden..."
CURSOR_API_KEY=$(bw get password "Cursor API")
MAAS_API_KEY=$(bw get password "maas")
if ! OPENCODE_GO_API_KEY=$(bw get password "opencode go") || [ -z "$OPENCODE_GO_API_KEY" ]; then
  echo "OpenCode Go key unavailable from Vaultwarden; keeping any saved OpenCode credentials." >&2
  OPENCODE_GO_API_KEY=
fi
if ! RHAI_MAAS_API_KEY=$(bw get password "rh-ai.apps.ocp.cloud.rhai-tmm.dev") || [ -z "$RHAI_MAAS_API_KEY" ]; then
  echo "OpenShift AI MaaS key unavailable from Vaultwarden; continuing with the existing Pi provider." >&2
  RHAI_MAAS_API_KEY=
fi
AI_GITHUB_TOKEN=$(bw get password "AI GitHub PAT")
GITHUB_PAT_JSON=$(bw get item "AI GitHub PAT")
AI_GIT_NAME=$(printf '%s' "$GITHUB_PAT_JSON" | jq -r '.fields[]? | select(.name == "Git Name") | .value // empty')
AI_GIT_EMAIL=$(printf '%s' "$GITHUB_PAT_JSON" | jq -r '.fields[]? | select(.name == "Git Email") | .value // empty')
unset GITHUB_PAT_JSON

fetch_required_note() {
  item_name=$1
  if ! note_value=$(bw get notes "$item_name"); then
    echo "Could not fetch the required Vaultwarden secure note: $item_name" >&2
    return 1
  fi
  if [ -z "$note_value" ]; then
    echo "The required Vaultwarden secure note is empty: $item_name" >&2
    return 1
  fi
  printf '%s' "$note_value"
}

AI_SSH_KEY=$(fetch_required_note "AI SSH Key")
AI_SSH_KEY_B64=$(printf '%s' "$AI_SSH_KEY" | base64 | tr -d '\n')
unset AI_SSH_KEY
AI_GPG_KEY=$(fetch_required_note "AI GPG Key")
AI_GPG_KEY_B64=$(printf '%s' "$AI_GPG_KEY" | base64 | tr -d '\n')
unset AI_GPG_KEY

MACHINE=${PODMAN_MACHINE:-podman-machine-default}
MACHINE_UID=$(podman machine ssh "$MACHINE" id -u)
PODMAN_SOCKET=${OMNIGENT_PODMAN_SOCKET:-/run/user/${MACHINE_UID}/podman/podman.sock}

if ! podman machine ssh "$MACHINE" curl --connect-timeout 2 --max-time 3 -fsS \
  --unix-socket "$PODMAN_SOCKET" http://d/v1.40/_ping >/dev/null; then
  echo "Podman API socket is not ready at $PODMAN_SOCKET in machine $MACHINE" >&2
  exit 1
fi

BASE_IMAGE=$(sed -n 's/^FROM //p' Containerfile | head -n 1)

check_base_image_update() {
  local_arch=$(podman info --format '{{.Host.Arch}}')
  case "$local_arch" in
    aarch64) local_arch=arm64 ;;
    x86_64) local_arch=amd64 ;;
  esac

  if ! remote_manifest=$(podman manifest inspect "$BASE_IMAGE" 2>/dev/null); then
    echo "Could not check for an Omnigent server image update; continuing with the installed version." >&2
    return 0
  fi

  remote_manifest_digest=$(printf '%s' "$remote_manifest" | jq -r \
    --arg arch "$local_arch" \
    '.manifests[]? | select(.platform.os == "linux" and .platform.architecture == $arch) | .digest' \
    | head -n 1)
  if [ -n "$remote_manifest_digest" ] && [ "$remote_manifest_digest" != "null" ]; then
    if ! remote_image_manifest=$(podman manifest inspect "$BASE_IMAGE@$remote_manifest_digest" 2>/dev/null); then
      echo "Could not inspect the latest Omnigent image; continuing with the installed version." >&2
      return 0
    fi
    remote_config_digest=$(printf '%s' "$remote_image_manifest" | jq -r '.config.digest // empty')
  else
    remote_config_digest=$(printf '%s' "$remote_manifest" | jq -r '.config.digest // empty')
  fi
  if [ -z "$remote_config_digest" ]; then
    echo "Could not identify the Omnigent image for architecture $local_arch; continuing with the installed version." >&2
    return 0
  fi

  local_config_digest=$(podman image inspect "$BASE_IMAGE" --format '{{.Id}}' 2>/dev/null || true)
  if [ -n "$local_config_digest" ] && [ "$local_config_digest" = "$remote_config_digest" ]; then
    echo "Omnigent server image is up to date."
    return 0
  fi

  echo "A newer Omnigent server image is available."
  printf "Pull and install it now? [y/N] "
  read answer || answer=
  case "$answer" in
    y|Y|yes|YES|Yes)
      echo "Pulling the latest Omnigent server image and rebuilding the stack..."
      podman pull "$BASE_IMAGE"
      PODMAN_SOCKET="$PODMAN_SOCKET" podman compose build
      ;;
    *)
      echo "Keeping the installed Omnigent server image."
      ;;
  esac
}

if podman image exists omnigent-local; then
  check_base_image_update
else
  image_status=$?
  if [ "$image_status" -ne 1 ]; then
    echo "Could not check for the local Omnigent image." >&2
    exit "$image_status"
  fi
  echo "Building the local Omnigent image..."
  PODMAN_SOCKET="$PODMAN_SOCKET" podman compose build omnigent
fi
PODMAN_SOCKET="$PODMAN_SOCKET" podman compose up -d

if [ -n "$OPENCODE_GO_API_KEY" ]; then
  printf '%s\n' "$OPENCODE_GO_API_KEY" |
    podman exec -i omnigent-host python3 -c "$(cat scripts/write-opencode-go-auth.py)"
  unset OPENCODE_GO_API_KEY
fi
if [ -f ../.smolvm-bridge/profile.json ]; then
  sh scripts/omnigent-smolvm-bridge.sh start
fi

# Keep secret values off the long-lived runner's container environment/config.
# Send them over stdin into a tmpfs inside omnigent-server instead.
printf '%s\n' \
  "$CURSOR_API_KEY" \
  "$MAAS_API_KEY" \
  "$AI_GITHUB_TOKEN" \
  "$AI_SSH_KEY_B64" \
  "$AI_GPG_KEY_B64" \
  "$AI_GIT_NAME" \
  "$AI_GIT_EMAIL" \
  "$RHAI_MAAS_API_KEY" \
  | podman exec -i omnigent-server /usr/local/bin/write-omnigent-secrets.py

echo "Runner credentials loaded into tmpfs; new project sandboxes can now use them."

echo "Waiting for the Omnigent server to become healthy..."
server_wait_attempt=0
until podman exec omnigent-server python -c \
  'import httpx; httpx.get("http://127.0.0.1:8000/health", timeout=2.0).raise_for_status()' \
  >/dev/null 2>&1; do
  server_wait_attempt=$((server_wait_attempt + 1))
  if [ "$server_wait_attempt" -ge 60 ]; then
    echo "Omnigent server did not become healthy within 60 seconds." >&2
    exit 1
  fi
  sleep 1
done

sh scripts/omnigent-reconnect.sh
