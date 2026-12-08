#!/usr/bin/env sh
# Read-only drift check between this Git repository and a live deployment directory.
# Exits 0 if in sync, 1 if drift is detected. Never prints .env values.
#
# Usage:
#   ./scripts/check-drift.sh --mode qnap   --dir /share/Config/shellcrash
#   ./scripts/check-drift.sh --mode router --dir /opt/shellcrash

set -eu

REPO_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
MODE="router"
DEPLOY_DIR=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --dir) DEPLOY_DIR="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: check-drift.sh --dir <deploy_dir> [--mode basic|router|qnap]"
      exit 0
      ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$DEPLOY_DIR" ]; then
  echo "ERROR: --dir is required" >&2
  exit 2
fi

case "$MODE" in
  basic)  SRC_COMPOSE="$REPO_DIR/compose.yaml" ;;
  router) SRC_COMPOSE="$REPO_DIR/compose.router.yaml" ;;
  qnap)   SRC_COMPOSE="$REPO_DIR/compose.qnap.yaml" ;;
  *) echo "ERROR: --mode must be basic, router, or qnap" >&2; exit 2 ;;
esac

DRIFT=0
GIT_REV="$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
LIVE_REV="$(cat "$DEPLOY_DIR/.git-deployed-rev" 2>/dev/null || echo untracked)"
echo "Git HEAD: $GIT_REV | Deployed rev: $LIVE_REV"

check_file() {
  src="$1"
  dst="$2"
  label="$3"
  if [ ! -f "$dst" ]; then
    echo "DRIFT [$label]: missing at $dst"
    DRIFT=1
  elif ! diff -u "$dst" "$src"; then
    echo "DRIFT [$label]: live file differs from Git"
    DRIFT=1
  else
    echo "OK [$label]: in sync"
  fi
}

check_file "$SRC_COMPOSE" "$DEPLOY_DIR/compose.yaml" "compose ($MODE)"
if [ "$MODE" = "qnap" ]; then
  check_file "$REPO_DIR/container/shellcrash/Dockerfile.qnap" \
    "$DEPLOY_DIR/container/shellcrash/Dockerfile.qnap" "Dockerfile.qnap"
  check_file "$REPO_DIR/container/shellcrash/qnap-host-shim.sh" \
    "$DEPLOY_DIR/container/shellcrash/qnap-host-shim.sh" "qnap-host-shim.sh"
  check_file "$REPO_DIR/container/shellcrash/enable-ipv6-slaac.sh" \
    "$DEPLOY_DIR/container/shellcrash/enable-ipv6-slaac.sh" "enable-ipv6-slaac.sh"
fi

# Check .env key drift (names only, never values)
if [ -f "$DEPLOY_DIR/.env" ]; then
  TMP_EX="$(mktemp)"
  TMP_LIVE="$(mktemp)"
  trap 'rm -f "$TMP_EX" "$TMP_LIVE"' EXIT
  awk -F= '/^[A-Z0-9_]+=/{print $1}' "$REPO_DIR/.env.example" | sort -u > "$TMP_EX"
  awk -F= '/^[A-Z0-9_]+=/{print $1}' "$DEPLOY_DIR/.env" | sort -u > "$TMP_LIVE"
  MISSING="$(comm -23 "$TMP_EX" "$TMP_LIVE")"
  if [ -n "$MISSING" ]; then
    echo "INFO [.env]: keys in .env.example not set in live .env:"
    printf '%s\n' "$MISSING" | sed 's/^/  /'
  else
    echo "OK [.env]: all .env.example keys present"
  fi
else
  echo "DRIFT [.env]: missing at $DEPLOY_DIR/.env"
  DRIFT=1
fi

exit "$DRIFT"
