#!/usr/bin/env sh
# Idempotent QNAP cutover script: syncs tracked QNAP stack files from GitHub master,
# pre-builds the new image (with ipv6-slaac oneshot) BEFORE stopping production,
# recreates the external macvlan as IPv4-only (removing stale static IPv6 prefix),
# restarts shellcrash + tailscale, and verifies live SLAAC IPv6 + netcheck.
#
# Run on QNAP:
#   /share/Config/shellcrash/qnap-apply-slaac.sh

set -eu

DEPLOY_DIR="${DEPLOY_DIR:-/share/Config/shellcrash}"
DOCKER_BIN="${DOCKER_BIN:-/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker}"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/jiz4oh/tailscale-clash/master}"
ENV_FILE="$DEPLOY_DIR/.env"

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: $ENV_FILE not found" >&2
  exit 1
fi

read_env() {
  awk -v k="$1" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    {
      pos = index($0, "=")
      if (pos == 0) next
      key = substr($0, 1, pos - 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      if (key == k) {
        val = substr($0, pos + 1)
        gsub(/\r$/, "", val)
        if ((substr(val, 1, 1) == "\"" && substr(val, length(val), 1) == "\"") ||
            (substr(val, 1, 1) == "'"'"'" && substr(val, length(val), 1) == "'"'"'")) {
          val = substr(val, 2, length(val) - 2)
        }
        print val
        exit
      }
    }
  ' "$ENV_FILE"
}

MACVLAN_NETWORK_NAME="${MACVLAN_NETWORK_NAME:-$(read_env MACVLAN_NETWORK_NAME)}"
PARENT_IFACE="${PARENT_IFACE:-$(read_env PARENT_IFACE)}"
SHELLCRASH_IP="${SHELLCRASH_IP:-$(read_env SHELLCRASH_IP)}"
SC_CONTAINER_NAME="${SC_CONTAINER_NAME:-$(read_env SC_CONTAINER_NAME)}"
TS_CONTAINER_NAME="${TS_CONTAINER_NAME:-$(read_env TS_CONTAINER_NAME)}"
LAN_SUBNET="${LAN_SUBNET:-$(read_env LAN_SUBNET)}"
GATEWAY_IP="${GATEWAY_IP:-$(read_env GATEWAY_IP)}"
MACVLAN_IP_RANGE="${MACVLAN_IP_RANGE:-$(read_env MACVLAN_IP_RANGE)}"

: "${MACVLAN_NETWORK_NAME:?set MACVLAN_NETWORK_NAME in .env}"
: "${PARENT_IFACE:?set PARENT_IFACE in .env}"
: "${SHELLCRASH_IP:?set SHELLCRASH_IP in .env}"

SC_NAME="${SC_CONTAINER_NAME:-shellcrash}"
TS_NAME="${TS_CONTAINER_NAME:-shellcrash-tailscale}"
BACKUP_DIR="$DEPLOY_DIR/.backups/$(date '+%Y%m%d-%H%M%S')"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fetch_file() {
  rel="$1"
  dst="$2"
  url="${REPO_RAW}/${rel}"
  if curl -fsSL --connect-timeout 5 --max-time 20 "$url" -o "$dst" 2>/dev/null; then
    return 0
  fi
  if curl -fsSL -x "http://${SHELLCRASH_IP}:37890" --connect-timeout 5 --max-time 20 "$url" -o "$dst"; then
    return 0
  fi
  echo "ERROR: failed to download $url" >&2
  return 1
}

echo "=== 1. Inspect existing $MACVLAN_NETWORK_NAME IPv4 IPAM ==="
# Read exact existing Subnet & Gateway from Docker if not set in .env
if [ -z "${LAN_SUBNET:-}" ]; then
  LAN_SUBNET="$("$DOCKER_BIN" network inspect "$MACVLAN_NETWORK_NAME" \
    --format '{{range .IPAM.Config}}{{if not (contains .Subnet ":")}}{{.Subnet}}{{end}}{{end}}' 2>/dev/null || true)"
fi
if [ -z "${GATEWAY_IP:-}" ]; then
  GATEWAY_IP="$("$DOCKER_BIN" network inspect "$MACVLAN_NETWORK_NAME" \
    --format '{{range .IPAM.Config}}{{if not (contains .Subnet ":")}}{{.Gateway}}{{end}}{{end}}' 2>/dev/null || true)"
fi
# Fallback parser for older Docker templates without `contains`
if [ -z "${LAN_SUBNET:-}" ] || [ -z "${GATEWAY_IP:-}" ]; then
  NET_JSON="$("$DOCKER_BIN" network inspect "$MACVLAN_NETWORK_NAME")"
  [ -z "${LAN_SUBNET:-}" ] && LAN_SUBNET="$(printf '%s\n' "$NET_JSON" | awk -F'"' '/"Subnet":/ && $4 !~ /:/ {print $4; exit}')"
  [ -z "${GATEWAY_IP:-}" ] && GATEWAY_IP="$(printf '%s\n' "$NET_JSON" | awk -F'"' '/"Gateway":/ && $4 !~ /:/ {print $4; exit}')"
fi

: "${LAN_SUBNET:?could not determine LAN_SUBNET}"
: "${GATEWAY_IP:?could not determine GATEWAY_IP}"
echo "IPv4 macvlan: name=$MACVLAN_NETWORK_NAME parent=$PARENT_IFACE subnet=$LAN_SUBNET gw=$GATEWAY_IP"

echo "=== 2. Download tracked files from Git ($REPO_RAW) ==="
mkdir -p "$TMP_DIR/container/shellcrash"
fetch_file "compose.qnap.yaml" "$TMP_DIR/compose.yaml"
fetch_file "container/shellcrash/Dockerfile.qnap" "$TMP_DIR/container/shellcrash/Dockerfile.qnap"
fetch_file "container/shellcrash/qnap-host-shim.sh" "$TMP_DIR/container/shellcrash/qnap-host-shim.sh"
fetch_file "container/shellcrash/enable-ipv6-slaac.sh" "$TMP_DIR/container/shellcrash/enable-ipv6-slaac.sh"
chmod +x "$TMP_DIR/container/shellcrash/qnap-host-shim.sh" "$TMP_DIR/container/shellcrash/enable-ipv6-slaac.sh"

echo "=== 3. Backup current live files -> $BACKUP_DIR ==="
mkdir -p "$BACKUP_DIR/container/shellcrash" "$DEPLOY_DIR/container/shellcrash"
[ -f "$DEPLOY_DIR/compose.yaml" ] && cp -p "$DEPLOY_DIR/compose.yaml" "$BACKUP_DIR/compose.yaml"
for f in Dockerfile.qnap qnap-host-shim.sh enable-ipv6-slaac.sh; do
  [ -f "$DEPLOY_DIR/container/shellcrash/$f" ] && \
    cp -p "$DEPLOY_DIR/container/shellcrash/$f" "$BACKUP_DIR/container/shellcrash/$f"
done

echo "=== 4. Sync files & validate compose BEFORE touching running containers ==="
cp "$TMP_DIR/compose.yaml" "$DEPLOY_DIR/compose.yaml"
cp "$TMP_DIR/container/shellcrash/Dockerfile.qnap" "$DEPLOY_DIR/container/shellcrash/Dockerfile.qnap"
cp "$TMP_DIR/container/shellcrash/qnap-host-shim.sh" "$DEPLOY_DIR/container/shellcrash/qnap-host-shim.sh"
cp "$TMP_DIR/container/shellcrash/enable-ipv6-slaac.sh" "$DEPLOY_DIR/container/shellcrash/enable-ipv6-slaac.sh"
chmod +x "$DEPLOY_DIR/container/shellcrash/qnap-host-shim.sh" "$DEPLOY_DIR/container/shellcrash/enable-ipv6-slaac.sh"

if ! "$DOCKER_BIN" compose --project-directory "$DEPLOY_DIR" --env-file "$ENV_FILE" \
  -f "$DEPLOY_DIR/compose.yaml" config --quiet; then
  echo "ERROR: compose validation failed; restoring backup" >&2
  cp -p "$BACKUP_DIR/compose.yaml" "$DEPLOY_DIR/compose.yaml"
  exit 1
fi

echo "=== 5. Pre-build shellcrash-qnap offline if base image is cached ==="
if "$DOCKER_BIN" image inspect juewuy/shellcrash:latest >/dev/null 2>&1; then
  DOCKER_BUILDKIT=0 "$DOCKER_BIN" compose --project-directory "$DEPLOY_DIR" --env-file "$ENV_FILE" \
    -f "$DEPLOY_DIR/compose.yaml" build shellcrash || \
    echo "WARN: offline build skipped; reusing existing local shellcrash-qnap image"
else
  echo "INFO: juewuy/shellcrash:latest not cached locally; reusing existing shellcrash-qnap image"
fi

echo "=== 6. Recreate $MACVLAN_NETWORK_NAME with dummy ULA IPv6 (keeps EnableIPv6=true for SLAAC) ==="
"$DOCKER_BIN" stop "$TS_NAME" "$SC_NAME" || true
"$DOCKER_BIN" rm -f "$TS_NAME" "$SC_NAME" || true
"$DOCKER_BIN" network rm "$MACVLAN_NETWORK_NAME"

DUMMY_ULA_SUBNET="${DUMMY_ULA_SUBNET:-fd00:131::/64}"
DUMMY_ULA_GW="${DUMMY_ULA_GW:-fd00:131::1}"

if [ -n "${MACVLAN_IP_RANGE:-}" ]; then
  "$DOCKER_BIN" network create --driver macvlan --ipv6 \
    --subnet "$LAN_SUBNET" --gateway "$GATEWAY_IP" --ip-range "$MACVLAN_IP_RANGE" \
    --subnet "$DUMMY_ULA_SUBNET" --gateway "$DUMMY_ULA_GW" \
    --opt parent="$PARENT_IFACE" "$MACVLAN_NETWORK_NAME"
else
  "$DOCKER_BIN" network create --driver macvlan --ipv6 \
    --subnet "$LAN_SUBNET" --gateway "$GATEWAY_IP" \
    --subnet "$DUMMY_ULA_SUBNET" --gateway "$DUMMY_ULA_GW" \
    --opt parent="$PARENT_IFACE" "$MACVLAN_NETWORK_NAME"
fi

echo "=== 7. Start updated shellcrash + tailscale ==="
"$DOCKER_BIN" compose --project-directory "$DEPLOY_DIR" --env-file "$ENV_FILE" \
  -f "$DEPLOY_DIR/compose.yaml" up -d --no-build --force-recreate shellcrash tailscale

echo "=== 8. Drop dummy ULA default route, persist hook, wait 10s for H3C RA & verify ==="
"$DOCKER_BIN" exec "$SC_NAME" /usr/local/sbin/enable-ipv6-slaac.sh || true
"$DOCKER_BIN" exec "$SC_NAME" /bin/sh -c '
  if [ ! -f /etc/s6-overlay/s6-rc.d/ipv6-slaac/up ]; then
    mkdir -p /etc/ShellCrash/task
    touch /etc/ShellCrash/task/bfstart.sh
    grep -q "enable-ipv6-slaac.sh" /etc/ShellCrash/task/bfstart.sh || \
      printf "\n/usr/local/sbin/enable-ipv6-slaac.sh &\n" >> /etc/ShellCrash/task/bfstart.sh
    chmod +x /etc/ShellCrash/task/bfstart.sh
  fi
' || true
sleep 10
echo "--- ip -6 addr show dev eth0 ---"
"$DOCKER_BIN" exec "$SC_NAME" ip -6 addr show dev eth0 || true
echo "--- ip -6 route show ---"
"$DOCKER_BIN" exec "$SC_NAME" ip -6 route show || true
echo "--- tailscale netcheck ---"
"$DOCKER_BIN" exec "$TS_NAME" tailscale netcheck || true
