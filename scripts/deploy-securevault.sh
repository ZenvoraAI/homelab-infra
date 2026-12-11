#!/usr/bin/env bash
set -euo pipefail

# Deploys one release of the SecureVault API (ZenvoraAI/securevault-framework,
# image ghcr.io/zenvoraai/securevault-api-laravel). Run on the host only by
# scripts/securevault-deploy-gate.sh -- the forced command of the SecureVault
# backend deploy key (README "SecureVault deploys"), which has already checked
# that the release is on securevault-framework main and fast-forwarded
# /opt/homelab-infra to the homelab-infra commit the deploy was approved for.
#
# Moved here from the `script:` of the deploy-backend job in securevault-framework
# .github/workflows/deploy.yml (da6734f17), which CI used to send to the host
# through appleboy/ssh-action. Same steps, same order, same backup, migration,
# readiness probe and rollback. What changed:
# - the release is an argument checked here, not ${{ github.sha }} text in the script;
# - no `git pull`: the gate's fast-forward replaces it (a pull here could move
#   the checkout past the approved commit);
# - EXTENSION_SIGNIN_REQUIRED is a host setting (SECUREVAULT_EXTENSION_SIGNIN_REQUIRED
#   in this checkout's .env), no longer a repository variable sent over ssh;
# - the pulled image must carry the release's revision label, and from then on
#   runs and is pinned by digest, <sha>@sha256:<digest> (README "Release provenance");
# - the automatic rollback also accepts a running image pinned as <sha>@<digest>,
#   which is how every deploy through this script leaves it.
#
#   deploy-securevault.sh <release sha>

RELEASE_SHA="${1:-}"
if ! printf '%s' "$RELEASE_SHA" | grep -Eqx '[0-9a-f]{40}'; then
  echo "usage: deploy-securevault.sh <40-hex release sha>" >&2
  exit 1
fi

# Overridable only so tests/verify-securevault-deploy.sh can run this script
# against fakes; the gate sets neither.
cd "${HOMELAB_DIR:-/opt/homelab-infra}"
# The image the compose services run (image: ghcr.io/${GHCR_OWNER:-zenvoraai}/...).
# Fixed here, as the old rollback's case arm was: a different GHCR_OWNER in .env
# makes the revision check below fail instead of trusting another repository.
IMAGE_REPO=ghcr.io/zenvoraai/securevault-api-laravel
# The sudoers rule names exactly this path (README "SecureVault env file").
REFRESH_SCRIPT=/opt/homelab-infra/scripts/refresh-securevault-secrets.sh
BACKUP_DIR="$HOME/backups/securevault"
BACKUP_RETENTION_DAYS=14
READY_ATTEMPTS=30
READY_INTERVAL_SECONDS=2
HASH_INVITE_CODES_TIMEOUT_SECONDS=120

# Set EXTENSION_SIGNIN_REQUIRED=1 for the preflight once the extension is meant
# to work, and the preflight fails the deploy instead of only warning. A host
# setting, so the deploy key cannot weaken it: one line in this checkout's
# gitignored .env, SECUREVAULT_EXTENSION_SIGNIN_REQUIRED=1 (or 0, or absent:
# both only warn, as an unset repository variable did). Read, never sourced.
EXTENSION_SIGNIN_REQUIRED="$(sed -n 's/^SECUREVAULT_EXTENSION_SIGNIN_REQUIRED=//p' .env 2>/dev/null | tail -n 1)"
case "$EXTENSION_SIGNIN_REQUIRED" in
  ""|0|1) ;;
  *)
    echo "❌ SECUREVAULT_EXTENSION_SIGNIN_REQUIRED in $(pwd)/.env must be 1, 0 or absent; nothing was changed" >&2
    exit 1
    ;;
esac

# The API's settings and secrets: written from SSM into
# /opt/secrets/securevault/api.env, which compose gives securevault-api, the
# scheduler and every `compose run` below (README "SecureVault env file"). It
# validates every value's shape and never prints one; on any problem it exits
# non-zero with the old file untouched, so the deploy stops here, before the
# image pull, the preflight, the backup and the migration. NODE_ENV and
# TRUST_PROXY=1 are literals in the compose file; ALLOWED_EXTENSION_ORIGINS is
# derived into the file from EXTENSION_IDS.
sudo -n "$REFRESH_SCRIPT"

# Pin to the release, not whatever is tagged :latest in GHCR at pull time.
# The API (PHP-FPM behind the host's nginx) and the scheduler run the same image.
export SECUREVAULT_API_TAG="$RELEASE_SHA"
docker compose pull securevault-api securevault-scheduler
# The pulled image must be labelled with this release (the gate has checked
# that the release is on main). From here on the preflight, the pg-env and
# migration one-offs and the services run it, and the pin records it, by
# digest, so a tag re-pushed meanwhile changes nothing. Before the database: a
# refused image leaves everything as it was.
if ! release_digest="$(scripts/image-revision.sh "$IMAGE_REPO" "$RELEASE_SHA")"; then
  echo "❌ Image $IMAGE_REPO:$RELEASE_SHA is not release $RELEASE_SHA; nothing was changed" >&2
  exit 1
fi
export SECUREVAULT_API_TAG="$RELEASE_SHA@$release_digest"

# Boot preflight, before anything touches the schema. The same checks the
# container entrypoint runs (JWT_SECRET length, IS_E2E_TEST, captcha, SMTP,
# WebAuthn, inheritance secret, ALLOWED_ORIGINS, the argon2id self-test), so a bad
# environment fails here, before the backup and the migration, and not when the
# new container starts. `compose run` gives this one-off container exactly the
# environment the real one gets. It prints which check failed, never a value.
echo "Running boot preflight in the new image..."
if ! EXTENSION_SIGNIN_REQUIRED="$EXTENSION_SIGNIN_REQUIRED" docker compose run --rm --no-deps -e EXTENSION_SIGNIN_REQUIRED --entrypoint php securevault-api artisan securevault:preflight; then
  echo "❌ Boot preflight failed (check named above); schema and running container untouched"
  exit 1
fi

# Schema: `securevault:migrate` (`migrate --force` behind a guard), before the
# new image serves traffic. Migrations are the schema's history from the Phase 6
# baseline on; an up-to-date database makes it a no-op. It never seeds or wipes
# (the cutover's hard reset is a separate, interactive command run by hand,
# securevault-framework docs/DEPLOYMENT.md "Laravel cutover"), and nothing here
# ever runs migrate:rollback: a migration is undone by restoring the dump below.
# On a database with tables but no recorded migration (the Express schema) the
# guard refuses, so the deploy stops here with the running container untouched.
#
# Backed up first: an image rollback (below) cannot undo a migration, so a dump
# taken right before it is the restore path for the data. A host without
# pg_dump refuses to migrate rather than proceeding unprotected. Dumps hold
# ciphertext and account metadata, so the directory is owner-only.
if ! command -v pg_dump >/dev/null 2>&1; then
  echo "❌ pg_dump not found on the host — refusing to migrate the production schema without a backup"
  exit 1
fi
(umask 077 && mkdir -p "$BACKUP_DIR")
chmod 700 "$BACKUP_DIR"
rm -f -- "$BACKUP_DIR"/*.partial
BACKUP_FILE="$BACKUP_DIR/securevault-$(date -u +%Y%m%dT%H%M%SZ)-$RELEASE_SHA.dump"
# The connection reaches pg_dump through its environment, never its command line:
# `ps` shows argv (and so a URL's password) to every user on the host. The new
# image's securevault:pg-env prints it as PG* lines, parsed by the app's own
# DATABASE_URL rules. Only those six names are taken, without eval; anything else,
# or a missing host/database/user, refuses the backup and so the migration.
PG_ENV="$(docker compose run --rm -T --no-deps --entrypoint php securevault-api artisan securevault:pg-env)"
printf '%s\n' "$PG_ENV" | (
  # No libpq variable from the deploy user's environment (PGHOSTADDR, PGSERVICE, PGPASSFILE,
  # …) may steer the dump: only the six below apply (security review LOW-2).
  for v in $(env | sed -n 's/^\(PG[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
  while IFS= read -r line; do
    # shellcheck disable=SC2163 # exports the NAME=value line itself, one of the six names above
    case "$line" in
      PGHOST=*|PGPORT=*|PGDATABASE=*|PGUSER=*|PGPASSWORD=*|PGSSLMODE=*) export "$line" ;;
      *) echo "❌ securevault:pg-env printed an unexpected line — refusing to back up"; exit 1 ;;
    esac
  done
  if [ -z "${PGHOST:-}" ] || [ -z "${PGDATABASE:-}" ] || [ -z "${PGUSER:-}" ]; then
    echo "❌ securevault:pg-env gave no host, database or user — refusing to back up"
    exit 1
  fi
  umask 077
  exec pg_dump --format=custom --no-owner --no-privileges --file="$BACKUP_FILE.partial"
)
unset PG_ENV
test -s "$BACKUP_FILE.partial"
# Non-empty is not enough: the archive's table of contents must read.
pg_restore --list "$BACKUP_FILE.partial" > /dev/null
mv "$BACKUP_FILE.partial" "$BACKUP_FILE"
echo "Pre-migration backup: $BACKUP_FILE"
find "$BACKUP_DIR" -name 'securevault-*.dump' -mtime +"$BACKUP_RETENTION_DAYS" -delete

echo "Applying migrations..."
docker compose run --rm --no-deps --entrypoint php securevault-api artisan securevault:migrate

# Record the image the running container uses, so a failed readiness check
# below can put it back. Images in use are never pruned, so it is still on the
# host. The rollback starts that exact ref again; it is NOT re-checked against
# the revision label, which only gates a new release (an image built before the
# label existed, such as everything up to 919b356, stays a valid rollback target).
PREVIOUS_TAG=""
PREVIOUS_CONTAINER="$(docker compose ps -q securevault-api 2>/dev/null || true)"
if [ -n "$PREVIOUS_CONTAINER" ]; then
  PREVIOUS_IMAGE_REF="$(docker inspect --format '{{.Config.Image}}' "$PREVIOUS_CONTAINER")"
  echo "Currently running: $PREVIOUS_IMAGE_REF"
  # Only an immutable SHA tag of this same image is a safe rollback target, with
  # or without the @sha256:<digest> every deploy through this script pins:
  # :latest moves, a bare repo@digest has no release to name, and the Express
  # image (the cutover run) cannot run under the Laravel service, whose rollback
  # is reverting homelab-infra and restoring the pre-migration dump.
  if [[ "$PREVIOUS_IMAGE_REF" =~ ^ghcr\.io/zenvoraai/securevault-api-laravel:([0-9a-f]{40}(@sha256:[0-9a-f]{64})?)$ ]]; then
    PREVIOUS_TAG="${BASH_REMATCH[1]}"
  else
    case "$PREVIOUS_IMAGE_REF" in
      ghcr.io/zenvoraai/securevault-api-laravel[:@]*) echo "Running image is not pinned to a SHA tag; automatic rollback disabled for this deploy" ;;
      *) echo "Running image is not the Laravel API image (cutover run); automatic rollback disabled for this deploy" ;;
    esac
  fi
fi

echo "Starting the API and the scheduler..."
docker compose up -d securevault-api securevault-scheduler

# /readyz runs a query and the schema checks, so passing it proves FPM, the
# app and Postgres all answer. FPM speaks FastCGI only and is never published,
# so the probe runs inside the container (docker/fcgi-probe.sh); the host's
# nginx in front of it is checked by the workflow's smoke test (public /readyz).
# Polls up to 30 attempts 2s apart (~60s plus each attempt's 5s cap). One
# function for the deploy and the rollback, so both are judged by the same
# probe and budget.
wait_ready() {
  for attempt in $(seq 1 "$READY_ATTEMPTS"); do
    if timeout 5 docker compose exec -T securevault-api /usr/local/share/securevault/docker/fcgi-probe.sh /readyz; then
      echo "Backend ready after $attempt attempt(s)"
      return 0
    fi
    sleep "$READY_INTERVAL_SECONDS"
  done
  return 1
}
READY=false
if wait_ready; then READY=true; fi
if [ "$READY" = true ]; then
  echo "✅ Backend health check passed"
  # Only now record the release as known-good in .env (README "Images and
  # tags"). The tag exported above lives only in this shell: without the pin, a
  # later `docker compose up` on the host starts whatever older release .env
  # still names. The service is already serving, so a failure here only fails
  # the deploy, loudly.
  if ! scripts/image-pins.sh promote securevault-api "$SECUREVAULT_API_TAG"; then
    echo "securevault-api $SECUREVAULT_API_TAG is healthy and serving, but its image pin was not recorded; on the host run: cd /opt/homelab-infra && scripts/image-pins.sh promote securevault-api $SECUREVAULT_API_TAG" >&2
    exit 1
  fi
  # SEC-INV-HOST: hash any invite codes still stored in plaintext. Only here,
  # once the new image is healthy, serving and pinned, and inside that running
  # container, so it is the release's own code. The command is idempotent
  # (already-hashed codes are skipped), so it runs on every deploy. A failure is
  # reported loudly but neither rolls back nor fails the deploy: the release is
  # already serving and the command can be rerun by hand. Time-capped so a hung
  # command cannot hold the deploy; a timeout is a failure like any other.
  if ! timeout "$HASH_INVITE_CODES_TIMEOUT_SECONDS" docker compose exec -T securevault-api php artisan securevault:hash-invite-codes; then
    echo "❌ securevault-api $SECUREVAULT_API_TAG is healthy and serving, but securevault:hash-invite-codes FAILED or timed out (${HASH_INVITE_CODES_TIMEOUT_SECONDS}s): invite codes may still be plaintext, or this image does not have the command (a rollback to an older release). On the host run: cd /opt/homelab-infra && docker compose exec -T securevault-api php artisan securevault:hash-invite-codes" >&2
  fi
  # Best-effort: a cleanup failure must never turn an already-healthy
  # deployment into a failed one. Only removes images unreferenced by
  # any container and created more than 48h ago; never touches
  # volumes or running containers.
  docker image prune -af --filter 'until=48h' || echo "securevault-api image cleanup failed; retaining stale images" >&2
else
  echo "❌ Backend health check failed"
  docker compose logs --tail=50 securevault-api securevault-scheduler || true
  if [ -n "$PREVIOUS_TAG" ] && [ "${PREVIOUS_TAG%%@*}" != "$RELEASE_SHA" ]; then
    echo "↩️  Rolling back securevault-api to $PREVIOUS_TAG"
    export SECUREVAULT_API_TAG="$PREVIOUS_TAG"
    if docker compose up -d securevault-api securevault-scheduler && wait_ready; then
      echo "↩️  Rollback is healthy: $PREVIOUS_TAG is serving again"
    else
      echo "❌ Rollback is NOT healthy: securevault-api is down, investigate now"
      docker compose logs --tail=50 securevault-api || true
    fi
  else
    echo "No earlier securevault-api image recorded — cannot roll back automatically"
  fi
  echo "The migrations stay applied. Pre-migration backup: $BACKUP_FILE"
  exit 1
fi

docker compose ps securevault-api securevault-scheduler
