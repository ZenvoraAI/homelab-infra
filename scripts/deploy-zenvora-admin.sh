#!/usr/bin/env bash
set -euo pipefail

# Deploys one release of zenvora-admin (ZenvoraAI/zenvora-admin). Run on the
# host only by scripts/zenvora-admin-deploy-gate.sh -- the forced command of the
# zenvora-admin deploy key (README "zenvora-admin deploys"), which has already
# fast-forwarded /opt/homelab-infra to the homelab-infra commit the deploy was
# approved for. Moved here from the heredoc in zenvora-admin
# .github/workflows/ci.yml (20434da), which CI used to send to the host as
# `bash -s`. Same steps, same order, same health check and rollback; what
# changed: the release is an argument checked here, not an inline variable
# from CI, and there is no `git pull` (the gate's fast-forward replaces it; a
# pull here could move the checkout past the approved commit).
#
#   deploy-zenvora-admin.sh <release sha>

RELEASE_SHA="${1:-}"
if ! printf '%s' "$RELEASE_SHA" | grep -Eqx '[0-9a-f]{40}'; then
  echo "usage: deploy-zenvora-admin.sh <40-hex release sha>" >&2
  exit 1
fi

sudo -n true
# Overridable only so tests/verify-zenvora-admin-deploy.sh can run this
# script against fakes; the gate sets neither.
cd "${HOMELAB_DIR:-/opt/homelab-infra}"
data_dir="${ZENVORA_ADMIN_DATA_DIR:-/opt/data/zenvora-admin}"
image_repo="ghcr.io/${GHCR_OWNER:-zenvoraai}/zenvora-admin"

# The tag is persisted to the gitignored root .env (which docker
# compose reads automatically), not just exported in this
# deploy's shell, so a later manual `docker compose up -d zenvora-admin`
# uses the right tag. Pinned to the exact SHA this run built, never
# :latest, matching the other products' deploy workflows -- and to its
# registry digest, <sha>@sha256:<digest> (README "Release provenance").
set_tag() {
  grep -v '^ZENVORA_ADMIN_TAG=' .env > .env.tmp || true
  echo "ZENVORA_ADMIN_TAG=$1" >> .env.tmp
  mv .env.tmp .env
}

# Images with src/probe.ts are probed inside the container, which
# reaches LISTEN_SOCKET (a volume the host shell cannot see) as well
# as PORT; older images (a rollback target) answer on :3100.
is_healthy() {
  if docker compose exec -T zenvora-admin test -f src/probe.ts 2>/dev/null; then
    docker compose exec -T zenvora-admin bun src/probe.ts >/dev/null 2>&1
    return
  fi
  # An image without src/probe.ts ignores LISTEN_SOCKET and listens on
  # :3100, which nginx no longer reaches once homelab-infra sets it:
  # the site would be down behind a passing check. Never healthy then.
  if ! docker compose exec -T zenvora-admin sh -c 'test -z "${LISTEN_SOCKET:-}"' 2>/dev/null; then
    echo "zenvora-admin: this image predates LISTEN_SOCKET support, which the compose service sets; refusing it" >&2
    return 1
  fi
  curl -fsS "http://127.0.0.1:3100/healthz" >/dev/null 2>&1
}

wait_healthy() {
  for _ in $(seq 1 30); do
    if is_healthy; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# Remember what is running now, to roll back to: the tag in .env, or
# failing that the image tag of the running container.
touch .env
previous_tag=$(sed -n 's/^ZENVORA_ADMIN_TAG=//p' .env | tail -n 1)
if [ -z "$previous_tag" ]; then
  container_id=$(docker compose ps -q zenvora-admin 2>/dev/null || true)
  if [ -n "$container_id" ]; then
    running_image=$(docker inspect --format '{{.Config.Image}}' "$container_id" 2>/dev/null || true)
    # The part after the repository: <tag>, or <tag>@sha256:<digest> since the digest pins.
    case "${running_image##*/}" in *:*) previous_tag="${running_image##*/}"; previous_tag="${previous_tag#*:}" ;; esac
  fi
fi

# Pull before touching .env: an image that cannot be pulled leaves
# the host exactly as it was.
export ZENVORA_ADMIN_TAG="$RELEASE_SHA"
docker compose pull zenvora-admin
# The pulled image must be labelled with this release (the gate has checked
# that the release is on main); from here on it runs, and is pinned in .env,
# by digest, so a tag re-pushed meanwhile changes nothing.
release_digest="$(scripts/image-revision.sh "$image_repo" "$RELEASE_SHA")" || {
  echo "zenvora-admin: image $image_repo:$RELEASE_SHA is not release $RELEASE_SHA; nothing was changed" >&2
  exit 1
}
release_ref="$RELEASE_SHA@$release_digest"
export ZENVORA_ADMIN_TAG="$release_ref"

# The image runs as the non-root `bun` user (uid 1000); the bind
# mounted data directory was created by earlier root-run images.
# Idempotent. Automatic rollbacks go to the previous deploy, which is
# always a non-root image (USER bun since 03d39e0, 2026-08-17). A
# manual rollback to an older root-run image could write this
# directory only through CAP_DAC_OVERRIDE, which homelab-infra's
# `cap_drop: [ALL]` (fix/fix-all-2026-10-31) removes. On a fresh
# host the directory does not exist yet, and chown on it would abort.
sudo -n mkdir -p "$data_dir"
sudo -n chown -R 1000:1000 "$data_dir"

set_tag "$release_ref"
if docker compose up -d zenvora-admin && wait_healthy; then
  echo "zenvora-admin $RELEASE_SHA healthy"
  # Best-effort: a cleanup failure must never turn an already-healthy
  # deployment into a failed one. Only removes images unreferenced by
  # any container and created more than 48h ago; never touches
  # volumes or running containers.
  docker image prune -af --filter 'until=48h' || echo "zenvora-admin image cleanup failed; retaining stale images" >&2
  exit 0
fi

echo "zenvora-admin $RELEASE_SHA failed its health check" >&2
docker compose logs --tail=50 zenvora-admin || true
if [ -z "$previous_tag" ]; then
  echo "no previous zenvora-admin tag recorded; cannot roll back -- the failed release is still in place" >&2
  exit 1
fi
set_tag "$previous_tag"
export ZENVORA_ADMIN_TAG="$previous_tag"
if docker compose up -d zenvora-admin && wait_healthy; then
  echo "zenvora-admin rolled back to $previous_tag, which is healthy; failing the deploy of $RELEASE_SHA" >&2
else
  echo "zenvora-admin rollback to $previous_tag is unhealthy too -- the admin dashboard is DOWN" >&2
  docker compose logs --tail=50 zenvora-admin || true
fi
exit 1
