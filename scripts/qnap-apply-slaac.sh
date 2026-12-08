#!/usr/bin/env sh
# Idempotent QNAP IPv6 dynamic-prefix sync + stack alignment script.
# - Keeps mihomo-macvlan on a permanent dummy ULA (fd00:131::/64) so Docker keeps EnableIPv6=true
#   and never needs macvlan recreation when ISP rotates dynamic IPv6 prefixes.
# - Syncs the live global IPv6 /64 prefix & default gateway from QNAP host PARENT_IFACE (qvs0)
#   directly onto shellcrash eth0 via netlink (`ip -6 addr/route replace`) with zero downtime.
# - Can be run repeatedly (e.g. via QNAP cron every 5 min) without restarting containers.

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
DUMMY_ULA_SUBNET="${DUMMY_ULA_SUBNET:-fd00:131::/64}"
DUMMY_ULA_GW="${DUMMY_ULA_GW:-fd00:131::1}"
HOST_SUFFIX="${SHELLCRASH_IPV6_SUFFIX:-::2}"

echo "=== 1. Ensure $MACVLAN_NETWORK_NAME uses permanent dummy ULA ($DUMMY_ULA_SUBNET) ==="
NET_JSON="$("$DOCKER_BIN" network inspect "$MACVLAN_NETWORK_NAME")"
if printf '%s\n' "$NET_JSON" | grep -q "$DUMMY_ULA_SUBNET"; then
  echo "OK: $MACVLAN_NETWORK_NAME already uses $DUMMY_ULA_SUBNET (zero-downtime sync mode)"
else
  [ -z "${LAN_SUBNET:-}" ] && LAN_SUBNET="$(printf '%s\n' "$NET_JSON" | awk -F'"' '/"Subnet":/ && $4 !~ /:/ {print $4; exit}')"
  [ -z "${GATEWAY_IP:-}" ] && GATEWAY_IP="$(printf '%s\n' "$NET_JSON" | awk -F'"' '/"Gateway":/ && $4 !~ /:/ {print $4; exit}')"
  : "${LAN_SUBNET:?could not determine LAN_SUBNET}"
  : "${GATEWAY_IP:?could not determine GATEWAY_IP}"

  "$DOCKER_BIN" stop "$TS_NAME" "$SC_NAME" || true
  "$DOCKER_BIN" rm -f "$TS_NAME" "$SC_NAME" || true
  "$DOCKER_BIN" network rm "$MACVLAN_NETWORK_NAME"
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
  "$DOCKER_BIN" compose --project-directory "$DEPLOY_DIR" --env-file "$ENV_FILE" \
    -f "$DEPLOY_DIR/compose.yaml" up -d --no-build --force-recreate shellcrash tailscale
  sleep 3
fi

echo "=== 2. Detect live global IPv6 prefix & gateway from QNAP host ($PARENT_IFACE) ==="
# Prefer active (non-deprecated) global 2xxx:/3xxx: address on PARENT_IFACE
LIVE_ADDR="$(ip -6 addr show dev "$PARENT_IFACE" scope global -deprecated 2>/dev/null | \
  awk '!/deprecated/ && /inet6 [23][0-9a-fA-F]*:/ {print $2; exit}')"
if [ -z "$LIVE_ADDR" ]; then
  LIVE_ADDR="$(ip -6 addr show dev "$PARENT_IFACE" scope global 2>/dev/null | \
    awk '!/deprecated/ && /inet6 [23][0-9a-fA-F]*:/ {print $2; exit}')"
fi
LIVE_GW="$(ip -6 route show default dev "$PARENT_IFACE" 2>/dev/null | awk '/via /{print $3; exit}')"
if [ -z "$LIVE_GW" ]; then
  LIVE_GW="$(ip -6 route show default 2>/dev/null | awk '/via /{print $3; exit}')"
fi

echo "Host $PARENT_IFACE global IPv6: ${LIVE_ADDR:-NONE} | gw: ${LIVE_GW:-NONE}"
if [ -z "$LIVE_ADDR" ] || [ -z "$LIVE_GW" ]; then
  echo "ERROR: could not detect live global IPv6 prefix or gateway on $PARENT_IFACE" >&2
  ip -6 addr show dev "$PARENT_IFACE" >&2 || true
  ip -6 route show >&2 || true
  exit 1
fi

# Extract /64 prefix (first 4 hextets) from global address
LIVE_PREFIX="$(printf '%s\n' "$LIVE_ADDR" | cut -d/ -f1 | awk -F: '{print $1":"$2":"$3":"$4}')"
TARGET_V6="${LIVE_PREFIX}${HOST_SUFFIX}/64"
echo "Target container IPv6: $TARGET_V6 via $LIVE_GW"

echo "=== 3. Sync live IPv6 address & default route onto $SC_NAME eth0 (zero restart) ==="
# Remove dummy ULA default route and any stale 2xxx:/3xxx: addresses on eth0
"$DOCKER_BIN" exec "$SC_NAME" ip -6 route del default via "$DUMMY_ULA_GW" dev eth0 2>/dev/null || true
OLD_V6S="$("$DOCKER_BIN" exec "$SC_NAME" ip -6 addr show dev eth0 scope global | \
  awk '/inet6 [23][0-9a-fA-F]*:/ {print $2}')"
for old in $OLD_V6S; do
  if [ "$old" != "$TARGET_V6" ]; then
    echo "Removing stale container IPv6: $old"
    "$DOCKER_BIN" exec "$SC_NAME" ip -6 addr del "$old" dev eth0 2>/dev/null || true
  fi
done

"$DOCKER_BIN" exec "$SC_NAME" ip -6 addr replace "$TARGET_V6" dev eth0
"$DOCKER_BIN" exec "$SC_NAME" ip -6 route replace default via "$LIVE_GW" dev eth0

echo "=== 4. Verify live IPv6 reachability & Tailscale netcheck ==="
echo "--- ip -6 addr show dev eth0 ---"
"$DOCKER_BIN" exec "$SC_NAME" ip -6 addr show dev eth0
echo "--- ip -6 route show ---"
"$DOCKER_BIN" exec "$SC_NAME" ip -6 route show
echo "--- ip -6 route get 2606:4700:4700::1111 ---"
"$DOCKER_BIN" exec "$SC_NAME" ip -6 route get 2606:4700:4700::1111 || true
echo "--- ping6 2400:3200::1 ---"
"$DOCKER_BIN" exec "$SC_NAME" ping -6 -c 2 -W 2 2400:3200::1 || true
echo "--- tailscale netcheck ---"
"$DOCKER_BIN" exec "$TS_NAME" tailscale netcheck || true
