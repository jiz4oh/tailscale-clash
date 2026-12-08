#!/usr/bin/env sh
# Git-centric idempotent deployment script for tailscale-clash.
# Syncs tracked compose and build/shim files from this Git repo to a deployment directory,
# validates with `docker compose config --quiet`, backs up previous files,
# applies `up -d`, and runs post-deploy health checks.
#
# Usage:
#   ./scripts/deploy.sh --mode qnap   --dir /share/Config/shellcrash --docker /share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker [--dry-run]
#   ./scripts/deploy.sh --mode router --dir /opt/shellcrash
#   ./scripts/deploy.sh --mode basic  --dir /opt/shellcrash

set -eu

REPO_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
MODE="router"
DEPLOY_DIR=""
DOCKER_BIN="${DOCKER_BIN:-docker}"
PROFILES=""
DRY_RUN=0
FORCE_RECREATE=0
BUILD_IMAGES=0

usage() {
  cat <<'EOF'
Usage: deploy.sh --dir <deploy_dir> [options]

Options:
  --mode <basic|router|qnap>  Compose flavor (default: router)
  --dir <path>                Target deployment directory containing .env (required)
  --docker <path>             Path to docker binary (default: docker)
  --profile <name>            Optional compose profile (e.g. mitmproxy)
  --build                     Pass --build to docker compose up (needed when Dockerfile.qnap changes)
  --force-recreate            Pass --force-recreate to docker compose up
  --dry-run                   Show sync diff & compose validation without applying
  -h, --help                  Show this help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --dir) DEPLOY_DIR="$2"; shift 2 ;;
    --docker) DOCKER_BIN="$2"; shift 2 ;;
    --profile) PROFILES="${PROFILES} --profile $2"; shift 2 ;;
    --build) BUILD_IMAGES=1; shift ;;
    --force-recreate) FORCE_RECREATE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ -z "$DEPLOY_DIR" ]; then
  echo "ERROR: --dir is required" >&2
  usage >&2
  exit 2
fi

case "$MODE" in
  basic)  SRC_COMPOSE="$REPO_DIR/compose.yaml" ;;
  router) SRC_COMPOSE="$REPO_DIR/compose.router.yaml" ;;
  qnap)   SRC_COMPOSE="$REPO_DIR/compose.qnap.yaml" ;;
  *) echo "ERROR: --mode must be basic, router, or qnap" >&2; exit 2 ;;
esac

ENV_FILE="$DEPLOY_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: $ENV_FILE not found. Copy .env.example and fill deployment values first." >&2
  exit 1
fi

TARGET_COMPOSE="$DEPLOY_DIR/compose.yaml"
BACKUP_DIR="$DEPLOY_DIR/.backups/$(date '+%Y%m%d-%H%M%S')"

echo "=== 1. Validate source compose against $ENV_FILE ==="
# shellcheck disable=SC2086
"$DOCKER_BIN" compose --env-file "$ENV_FILE" -f "$SRC_COMPOSE" $PROFILES config --quiet
echo "OK: compose config valid ($MODE)"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "=== DRY-RUN: Diff $TARGET_COMPOSE vs $SRC_COMPOSE ==="
  if [ -f "$TARGET_COMPOSE" ]; then
    diff -u "$TARGET_COMPOSE" "$SRC_COMPOSE" || true
  else
    echo "(new file: $TARGET_COMPOSE)"
  fi
  if [ "$MODE" = "qnap" ]; then
    for rel in container/shellcrash/Dockerfile.qnap container/shellcrash/qnap-host-shim.sh container/shellcrash/enable-ipv6-slaac.sh; do
      echo "=== DRY-RUN: Diff $DEPLOY_DIR/$rel vs $REPO_DIR/$rel ==="
      if [ -f "$DEPLOY_DIR/$rel" ]; then
        diff -u "$DEPLOY_DIR/$rel" "$REPO_DIR/$rel" || true
      else
        echo "(new file: $DEPLOY_DIR/$rel)"
      fi
    done
  fi
  exit 0
fi

echo "=== 2. Backup existing deployment files -> $BACKUP_DIR ==="
mkdir -p "$BACKUP_DIR"
[ -f "$TARGET_COMPOSE" ] && cp -p "$TARGET_COMPOSE" "$BACKUP_DIR/compose.yaml"
if [ "$MODE" = "qnap" ]; then
  mkdir -p "$BACKUP_DIR/container/shellcrash" "$DEPLOY_DIR/container/shellcrash"
  for f in Dockerfile.qnap qnap-host-shim.sh enable-ipv6-slaac.sh; do
    [ -f "$DEPLOY_DIR/container/shellcrash/$f" ] && \
      cp -p "$DEPLOY_DIR/container/shellcrash/$f" "$BACKUP_DIR/container/shellcrash/$f"
  done
fi

echo "=== 3. Sync tracked files from Git ($REPO_DIR) ==="
cp "$SRC_COMPOSE" "$TARGET_COMPOSE"
if [ "$MODE" = "qnap" ]; then
  cp "$REPO_DIR/container/shellcrash/Dockerfile.qnap" "$DEPLOY_DIR/container/shellcrash/Dockerfile.qnap"
  cp "$REPO_DIR/container/shellcrash/qnap-host-shim.sh" "$DEPLOY_DIR/container/shellcrash/qnap-host-shim.sh"
  cp "$REPO_DIR/container/shellcrash/enable-ipv6-slaac.sh" "$DEPLOY_DIR/container/shellcrash/enable-ipv6-slaac.sh"
  chmod +x "$DEPLOY_DIR/container/shellcrash/qnap-host-shim.sh" "$DEPLOY_DIR/container/shellcrash/enable-ipv6-slaac.sh"
fi
git -C "$REPO_DIR" rev-parse --short HEAD > "$DEPLOY_DIR/.git-deployed-rev" 2>/dev/null || true

echo "=== 4. Apply docker compose up -d ==="
UP_FLAGS="-d"
[ "$BUILD_IMAGES" -eq 1 ] && UP_FLAGS="$UP_FLAGS --build"
[ "$FORCE_RECREATE" -eq 1 ] && UP_FLAGS="$UP_FLAGS --force-recreate"
# shellcheck disable=SC2086
"$DOCKER_BIN" compose --project-directory "$DEPLOY_DIR" --env-file "$ENV_FILE" \
  -f "$TARGET_COMPOSE" $PROFILES up $UP_FLAGS

echo "=== 5. Post-deploy verification ==="
"$DOCKER_BIN" compose --project-directory "$DEPLOY_DIR" --env-file "$ENV_FILE" \
  -f "$TARGET_COMPOSE" ps
"$DOCKER_BIN" exec shellcrash-tailscale tailscale debug prefs | grep -A4 '"AdvertiseRoutes"' || true
echo "Deployed commit: $(cat "$DEPLOY_DIR/.git-deployed-rev" 2>/dev/null || echo unknown)"
