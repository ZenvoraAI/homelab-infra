#!/usr/bin/env bash
# The Day and You API deploy (ZenvoraAI/day-and-you-api), run on the host from /opt/homelab-infra
# only by scripts/dayandyou-deploy-gate.sh -- the forced command of the Day and You API deploy key
# (README "Day and You API deploys"), which has already fast-forwarded this checkout to the
# homelab-infra commit the deploy was approved for. Moved here from day-and-you-api
# .github/deploy/api-deploy.sh (44dc479), which CI used to stream to the host as `bash -s`. The
# steps, their order, the rollback and the probes are unchanged; what changed:
# - the two inputs are arguments, checked here, instead of `export` lines from CI;
# - no `git pull`: the gate's fast-forward replaces it, and a pull here could move the checkout
#   past the commit the deploy was approved for;
# - the API's own lock is fd 8, so the gate's lock (fd 9, inherited) stays held until this exits.
#
#   deploy-dayandyou-api.sh <staging|production> <release sha>
#
# Order: lock → secrets refresh → pull → image revision and digest → preflight → backup → one-off migration → up → readiness →
# rollback (→ staging password-gate probe → image pin promoted in homelab's .env).
#
# The release sha is IMAGE_TAG, the commit the runner built and pushed. The app's runtime secrets
# never pass through GitHub (owner decision 2026-11-14): homelab's refresh script fetches them from
# SSM Parameter Store (/dayandyou-api/<env>/*) into $SECRETS_DIR/<env>.env, which the services and
# the one-off containers read through compose's `env_file:`. This script reads only the two values
# it needs itself (DATABASE_URL for pg_dump, staging's SITE_PASSWORD for the gate probe) from that
# file, without sourcing it, and never exports them.
#
# Everything runs inside main(), invoked on the last line with stdin from /dev/null.

IMAGE=ghcr.io/zenvoraai/dayandyou-api
COMPOSE_DIR=/opt/homelab-infra
# One deploy at a time (staging and prod share the Compose project and host), so migrations and
# restarts never interleave. Bounded, so a stuck holder fails this deploy instead of hanging it.
# In the deploy user's home, not /tmp: another local user could pre-create a world-writable path.
LOCK_FILE="$HOME/.dayandyou-api-deploy.lock"
LOCK_WAIT_SECONDS=600
BACKUP_DIR="$HOME/backups/dayandyou"
HEALTH_ATTEMPTS=30
HEALTH_INTERVAL_SECONDS=2
# homelab-owned: fetches /dayandyou-api/<staging|prod>/* from SSM, validates the shapes and
# atomically replaces $SECRETS_DIR/<env>.env (0600, owned by the deploy user, `KEY='value'` lines).
# Non-zero = invalid or missing parameters, old file untouched; never prints a value. An absolute
# path: the sudoers rule names exactly this file.
REFRESH_SCRIPT=/opt/homelab-infra/scripts/refresh-dayandyou-api-secrets.sh
SECRETS_DIR=/opt/secrets/dayandyou-api
# Only this project's images (Dockerfile LABEL): the host also runs valtou.com and the frontend.
PRUNE_LABEL=com.dayandyou.project=dayandyou-api
# What the origin vhost needs besides its secret: CloudFront always sends the viewer's ip:port, and
# the vhost refuses a request without one. Loopback with port 0 marks the deploy's own probes in
# the access log; no viewer can have it.
PROBE_VIEWER_ADDRESS=127.0.0.1:0
# Charset and length the origin secret must have. The value lands inside a double-quoted curl
# config string (`-K -`), where `"` and `\` would need escaping; refusing them keeps the
# probe simple and makes a damaged map file fail here instead of as a 403 after migrating.
ORIGIN_SECRET_PATTERN='^[A-Za-z0-9._~+/=-]{32,}$'

configure() {
  case "${DEPLOY_ENV:-}" in
    staging)
      SERVICE=dayandyou-api-staging
      SCHEDULER=dayandyou-api-scheduler-staging
      # homelab compose reads this; the shell beats any pin in /opt/homelab-infra/.env.
      TAG_VAR=DAYANDYOU_API_STAGING_TAG
      POINTER_TAG=staging
      # The refresh script's argument and the env file's basename.
      SECRETS_ENV=staging
      # The API's own origin vhost: CloudFront forwards the static storefront's /api/* here (owner
      # decision 2026-11-14). staging.dayandyou.com still sends /api/* to Next, so a probe there
      # proves nothing about this deploy. The vhost answers 403 without the origin secret.
      PUBLIC_HOST=api-origin-staging.dayandyou.com
      # Root-owned 0600 nginx map line `"<secret>" 1;`, read with sudo (homelab-changes.md §2).
      ORIGIN_SECRET_FILE=/opt/secrets/dayandyou/origin-secret-staging.map
      # homelab scripts/image-pins.sh service whose variable is TAG_VAR. The scheduler shares the
      # variable, so one promote pins both services.
      PIN_SERVICE=dayandyou-api-staging
      # `api-staging-`, not `staging-`: the frontend deploy rotates staging-*.sql.gz here.
      BACKUP_PREFIX=api-staging
      BACKUP_KEEP=7
      # Staging is disposable: a missing pg_dump only warns.
      BACKUP_REQUIRED=0
      ;;
    production)
      SERVICE=dayandyou-api-prod
      SCHEDULER=dayandyou-api-scheduler-prod
      TAG_VAR=DAYANDYOU_API_PROD_TAG
      POINTER_TAG=release
      # Written symmetrically with staging, but NOT runnable yet: homelab has no prod services
      # (dayandyou-api-prod, dayandyou-api-scheduler-prod) and no prod.env wiring until it adds
      # them (homelab-changes.md §1b).
      SECRETS_ENV=prod
      # Until production gets its own origin vhost (api-origin.dayandyou.com, with an
      # origin-secret-prod.map like staging's), production probes the storefront host without an
      # origin secret, exactly as before.
      PUBLIC_HOST=dayandyou.com
      ORIGIN_SECRET_FILE=""
      # Empty: no promote yet. homelab's image-pins.sh has no dayandyou-api-prod row; promoting an
      # unknown service would fail every healthy production deploy (homelab-changes.md §1).
      PIN_SERVICE=""
      BACKUP_PREFIX=api-prod
      BACKUP_KEEP=14
      # Migrations are forward-only: the pre-migration dump is the only way back.
      BACKUP_REQUIRED=1
      ;;
    *)
      echo "❌ usage: deploy-dayandyou-api.sh <staging|production> <release sha>; got environment '${DEPLOY_ENV:-}'"
      exit 1
      ;;
  esac
  ENV_FILE="$SECRETS_DIR/$SECRETS_ENV.env"
  if ! [[ "${IMAGE_TAG:-}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "❌ IMAGE_TAG must be the 40-character commit SHA the runner pushed"
    exit 1
  fi
  # The API has no HTTP port of its own: the deploy probes FPM inside the container and the
  # public path through the homelab nginx, with the real Host header and SNI (staging: the origin
  # vhost, with the origin secret).
  NGINX_BASE="https://$PUBLIC_HOST"
  NGINX_RESOLVE="$PUBLIC_HOST:443:127.0.0.1"
  # A GATED path: /api/health and /api/stripe-webhook bypass the staging gate.
  GATED_PATH=/api/products
}

# Runs homelab's refresh script for this environment, after the gate's fast-forward (so the script
# is the reviewed one) and before any docker command or the database: a failure leaves the old env file
# and the running containers exactly as they were. Run from $COMPOSE_DIR, as the contract says.
refresh_secrets() {
  echo "Refreshing $SECRETS_ENV secrets from SSM Parameter Store ..."
  if ! sudo -n "$REFRESH_SCRIPT" "$SECRETS_ENV"; then
    echo "❌ $REFRESH_SCRIPT $SECRETS_ENV failed: SSM parameters under /dayandyou-api/$SECRETS_ENV/"
    echo "   are missing or invalid (or no passwordless sudo for it). Nothing was deployed; fix the"
    echo "   parameters (aws ssm get-parameters-by-path --path /dayandyou-api/$SECRETS_ENV/), then re-run."
    exit 1
  fi
  if ! [ -f "$ENV_FILE" ] || ! [ -r "$ENV_FILE" ]; then
    echo "❌ The refresh script succeeded but $ENV_FILE is missing or unreadable by $(id -un)."
    exit 1
  fi
}

# Sets the shell variable named $2 to KEY $1's value in $ENV_FILE, or to "" when the key is
# absent. The file is parsed, never sourced or eval'd: a line for the key must be exactly
# KEY='value' with no single quote inside (the refresh script's format, which compose's env_file
# parser reads literally). printf -v assigns without a subshell or argv; nothing is exported.
env_file_value() {
  local key="$1" line value="" found=0
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" == "$key="* ]] || continue
    found=$((found + 1))
    if ! [[ "$line" =~ ^[A-Z_][A-Z0-9_]*=\'([^\']*)\'$ ]]; then
      echo "❌ $ENV_FILE: the $key line is not KEY='value'; re-run the refresh script." >&2
      return 1
    fi
    value="${BASH_REMATCH[1]}"
  done < "$ENV_FILE"
  if [ "$found" -gt 1 ]; then
    echo "❌ $ENV_FILE sets $key more than once; re-run the refresh script." >&2
    return 1
  fi
  printf -v "$2" '%s' "$value"
}

# Staging only. A blank SITE_PASSWORD would deploy, pass the health check (which bypasses the
# gate) and serve the API to the internet ungated. Loaded into GATE_PASSWORD (never exported) for
# the gate probe; checked before any docker command and the database.
require_site_password() {
  GATE_PASSWORD=""
  env_file_value SITE_PASSWORD GATE_PASSWORD || exit 1
  if [ -z "$(printf '%s' "$GATE_PASSWORD" | tr -d '[:space:]')" ]; then
    echo "❌ SITE_PASSWORD is unset or blank in $ENV_FILE — refusing to deploy staging unprotected."
    echo "   Set the SSM parameter /dayandyou-api/staging/SITE_PASSWORD, then re-run this workflow."
    exit 1
  fi
}

# Staging only. Loads the origin vhost's secret into ORIGIN_SECRET (never exported: compose and
# the one-off containers must not inherit it). `sudo -n cat` puts only the file's path on a
# command line; the value goes from cat's stdout into this shell and later reaches curl on stdin
# (probe_config), never argv, a file or the log. Runs before the lock and the database: without
# the secret every probe is a 403, so the deploy would migrate, fail its health check and
# roll back a release that was fine.
load_origin_secret() {
  local content
  if ! content="$(sudo -n cat -- "$ORIGIN_SECRET_FILE")"; then
    echo "❌ Cannot read the origin secret $ORIGIN_SECRET_FILE (missing, or no passwordless sudo)."
    echo "   Create it on the host as root, mode 0600, one line: \"<secret>\" 1;"
    exit 1
  fi
  if ! [[ "$content" =~ ^\"([^\"]*)\"[[:space:]]+1\;[[:space:]]*$ ]]; then
    echo "❌ $ORIGIN_SECRET_FILE is malformed: expected exactly one line \"<secret>\" 1;"
    exit 1
  fi
  ORIGIN_SECRET="${BASH_REMATCH[1]}"
  if ! [[ "$ORIGIN_SECRET" =~ $ORIGIN_SECRET_PATTERN ]]; then
    ORIGIN_SECRET=""
    echo "❌ The secret in $ORIGIN_SECRET_FILE must be 32+ characters of [A-Za-z0-9._~+/=-]."
    exit 1
  fi
}

# curl config lines (`-K -`) every probe through nginx sends: on staging the origin secret and a
# viewer address, nothing on production. printf is a builtin: the secret is in no process's argv.
probe_config() {
  if [ -n "$ORIGIN_SECRET_FILE" ]; then
    printf 'header = "X-DayAndYou-Origin-Secret: %s"\n' "$ORIGIN_SECRET"
    printf 'header = "CloudFront-Viewer-Address: %s"\n' "$PROBE_VIEWER_ADDRESS"
  fi
}

# fd 8: fd 9 is the gate's lock, inherited, and must stay open until this deploy ends.
take_lock() {
  exec 8>"$LOCK_FILE"
  if ! flock -w "$LOCK_WAIT_SECONDS" 8; then
    echo "❌ Another Day and You deploy held $LOCK_FILE for ${LOCK_WAIT_SECONDS}s; giving up."
    exit 1
  fi
}

# One-off containers on the API service, so they get exactly the service's env_file (compose's
# parser: never `docker run --env-file`, which would keep the single quotes in every value), its
# host network and its mem_limit (compose run has no --memory flag). The image is the service's
# `${TAG_VAR}` tag, which pin_release_digest exports as IMAGE_REF (the release by digest).
# --no-deps: nothing else starts; -T: no TTY (stdin is /dev/null); --entrypoint php + the arguments replace the image's entrypoint and the service's
# command, as `docker run --entrypoint php IMAGE artisan …` did.
one_off() {
  docker compose run --rm --no-deps -T --entrypoint php "$SERVICE" "$@"
}

# Before the database is touched: a missing secret or a bad SITE_MODE stops here, not after
# migrating.
preflight() {
  echo "Preflight (one-off container, pinned to $IMAGE_TAG)..."
  one_off artisan dayandyou:preflight
}

# pg_dump of the env file's DATABASE_URL into $1 without the password on any command line (review
# p1-docker M6). libpq does not read a URL from PGDATABASE (checked against postgres:16), so the
# password is lifted out of the URL into a 0600 PGPASSFILE and pg_dump gets the URL without it.
# Runs in a subshell: umask 077, the cleanup trap and the URL itself stay local.
dump_database() (
  umask 077
  local out="$1" url="" scheme rest authority path userinfo hostport user password passfile
  env_file_value DATABASE_URL url || exit 1
  if [ -z "$url" ]; then
    echo "❌ DATABASE_URL is missing from $ENV_FILE; re-run the refresh script."
    exit 1
  fi
  scheme="${url%%://*}"
  rest="${url#*://}"
  authority="${rest%%/*}"
  path="${rest#"$authority"}"
  userinfo=""
  hostport="$authority"
  if [[ "$authority" == *@* ]]; then
    userinfo="${authority%@*}"
    hostport="${authority##*@}"
  fi
  user="${userinfo%%:*}"
  password=""
  if [[ "$userinfo" == *:* ]]; then password="${userinfo#*:}"; fi
  if [[ "$password" == *\\* ]]; then
    echo "❌ DATABASE_URL's password contains a raw backslash; percent-encode it (%5C)."
    exit 1
  fi

  passfile="$(mktemp)"
  trap 'rm -f "$passfile"' EXIT
  # Percent-decode (libpq decodes the URL; .pgpass holds the raw value), then escape for .pgpass.
  printf -v password '%b' "${password//%/\\x}"
  password="${password//\\/\\\\}"
  password="${password//:/\\:}"
  printf '*:*:*:*:%s\n' "$password" > "$passfile"

  local target="$scheme://${user:+$user@}$hostport$path"
  PGPASSFILE="$passfile" pg_dump --no-password -d "$target" | gzip > "$out" || {
    rm -f "$out"
    exit 1
  }
)

backup() {
  BACKUP_FILE=""
  if ! command -v pg_dump > /dev/null 2>&1; then
    if [ "$BACKUP_REQUIRED" -eq 1 ]; then
      echo "❌ pg_dump not found — refusing to migrate the $DEPLOY_ENV database without a backup"
      exit 1
    fi
    echo "⚠️  pg_dump not found — proceeding without a $DEPLOY_ENV backup"
    return 0
  fi
  # umask 077 before mkdir and the dump: backups hold every customer record.
  (umask 077 && mkdir -p "$BACKUP_DIR")
  chmod 0700 "$BACKUP_DIR"
  BACKUP_FILE="$BACKUP_DIR/$BACKUP_PREFIX-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
  dump_database "$BACKUP_FILE"
  echo "Pre-migration backup: $BACKUP_FILE"
  # shellcheck disable=SC2012 # names are ours: <prefix>-<UTC stamp>.sql.gz
  ls -1t "$BACKUP_DIR"/"$BACKUP_PREFIX"-*.sql.gz | tail -n +"$((BACKUP_KEEP + 1))" | xargs -r rm -f
}

record_previous_image() {
  PREVIOUS_IMAGE=""
  local container
  container="$(docker compose ps -q "$SERVICE" 2> /dev/null || true)"
  if [ -n "$container" ]; then
    PREVIOUS_IMAGE="$(docker inspect --format='{{.Image}}' "$container")"
    echo "Current image: $PREVIOUS_IMAGE"
  fi
}

# Same image, tag and env file as the containers about to start.
migrate() {
  echo "Running migrations (one-off container, pinned to $IMAGE_TAG)..."
  one_off artisan migrate --force --no-interaction
}

# Ready = /api/health answers 200 over FastCGI inside the container (payments pool) AND through
# the homelab nginx. One loop for the deploy and the rollback, so both are judged alike.
wait_healthy() {
  local _
  for _ in $(seq 1 "$HEALTH_ATTEMPTS"); do
    if docker compose exec -T "$SERVICE" fcgi-probe.sh /api/health < /dev/null \
      && probe_config | curl -sf -K - --max-time 10 --resolve "$NGINX_RESOLVE" \
        "$NGINX_BASE/api/health" > /dev/null; then
      return 0
    fi
    sleep "$HEALTH_INTERVAL_SECONDS"
  done
  return 1
}

# `compose up` failing (bad compose file, port clash, pull race) takes the same rollback path as
# a failed health check (review p1-docker M4): never exit with the old containers half-replaced.
start_new_version() {
  docker compose up -d "$SERVICE" "$SCHEDULER" && wait_healthy
}

rollback() {
  docker compose logs --tail=100 "$SERVICE" "$SCHEDULER" || true
  if [ -z "$PREVIOUS_IMAGE" ]; then
    echo "No previous container recorded — cannot roll back automatically"
    return 0
  fi
  echo "↩️  Rolling back to $PREVIOUS_IMAGE"
  # Local tag only; the registry's pointer tag moves only after a healthy deploy (runner). Same as
  # the frontend's rollback today: the exact image that was running, even one never promoted (the
  # first deploy after pinning, or a host where homelab's .env pin lags). homelab .env still names
  # the last promoted release, because this deploy never promoted.
  docker tag "$PREVIOUS_IMAGE" "$IMAGE:$POINTER_TAG"
  export "$TAG_VAR=$POINTER_TAG"
  echo "Re-checking /api/health after rollback ..."
  if docker compose up -d --force-recreate "$SERVICE" "$SCHEDULER" && wait_healthy; then
    echo "↩️  Rollback is healthy: $PREVIOUS_IMAGE is serving again"
  else
    echo "❌ Rollback is NOT healthy: the API is down, investigate now"
    docker compose logs --tail=100 "$SERVICE" || true
  fi
}

# Best-effort and never fatal: a cleanup failure must not fail a healthy deploy. Only this
# project's images, unreferenced by any container and older than 48h; never volumes.
prune_images() {
  docker image prune -af --filter "label=$PRUNE_LABEL" --filter 'until=48h' \
    || echo "$SERVICE image cleanup failed; retaining stale images" >&2
}

# Staging only: proves the gate is live in the RUNNING CONTAINER, through nginx. Both directions:
# a 401 alone would also come from a gate nobody can open. Credentials reach curl on stdin
# (`-K -`) as a base64 Authorization header, so they are in no process list or temp file and
# need no quoting (base64 has no quote or backslash).
gate_probe() {
  {
    probe_config
    if [ "$1" = "with-password" ]; then
      printf 'header = "Authorization: Basic %s"\n' \
        "$(printf 'deploy-check:%s' "$GATE_PASSWORD" | base64 | tr -d '\n')"
    fi
  } | curl -s -K - --max-time 10 -o /dev/null --resolve "$NGINX_RESOLVE" \
    -w '%{http_code}' "$NGINX_BASE$GATED_PATH" || true
  # `|| true` only stops `set -e`; curl prints 000 itself when it cannot connect.
}

check_site_gate() {
  local closed open
  closed="$(gate_probe without-password)"
  open="$(gate_probe with-password)"
  if [ "$closed" = "401" ] && [ "$open" != "401" ] && [ "$open" != "000" ]; then
    echo "✅ API staging password gate active and openable"
    return 0
  fi
  echo "❌ API staging password gate is not working correctly ($GATED_PATH)."
  echo "   Without a password: $closed (expected 401)"
  echo "   With the password:  $open (expected a response other than 401 or 000)"
  if [ "$closed" != "401" ]; then
    echo "   Likely cause: the $SERVICE service does not read SITE_PASSWORD from $ENV_FILE"
    echo "   (its env_file: in $COMPOSE_DIR)."
    # Never leave an ungated staging API serving. Rolling back would not help: the previous
    # image runs under the same Compose file.
    echo "   Stopping the service rather than serving it unprotected."
    docker compose stop "$SERVICE" || true
  elif [ "$open" = "000" ]; then
    echo "   The authenticated request never got an answer (curl 000)."
  else
    echo "   Likely cause: the running container's SITE_PASSWORD differs from $ENV_FILE's"
    echo "   (env_file: points at another file, or the container was not recreated)."
  fi
  exit 1
}

# Records the release as known-good in homelab's .env (homelab README "Images and tags"), only
# once it passed its health check and, on staging, the gate probe: the tag exported above lives
# only in this shell, so without the pin a later `docker compose up` on the host would start the
# older release .env still names. Run from $COMPOSE_DIR like the frontend's deploys. The API is
# already serving, so a failure only fails the job, loudly, with the command to finish by hand.
promote_pin() {
  if ! scripts/image-pins.sh promote "$PIN_SERVICE" "$IMAGE_REF"; then
    echo "❌ $PIN_SERVICE $IMAGE_TAG is healthy and serving, but its image pin was not recorded; on the host run:" >&2
    echo "   cd $COMPOSE_DIR && scripts/image-pins.sh promote $PIN_SERVICE $IMAGE_REF" >&2
    exit 1
  fi
}

# The pulled image must be labelled with this release (the gate has checked where the release
# comes from: main for production, a branch for staging). From here on the services and the
# one-offs run it, and the pin records it, by digest -- <sha>@sha256:<digest> -- so a tag
# re-pushed meanwhile changes nothing (homelab README "Release provenance"). Before the
# database: a refused image leaves everything as it was.
pin_release_digest() {
  local digest
  if ! digest="$(scripts/image-revision.sh "$IMAGE" "$IMAGE_TAG")"; then
    echo "❌ Image $IMAGE:$IMAGE_TAG is not release $IMAGE_TAG; nothing was changed."
    exit 1
  fi
  IMAGE_REF="$IMAGE_TAG@$digest"
  export "$TAG_VAR=$IMAGE_REF"
}

main() {
  set -euo pipefail
  # Arguments only: nothing from the caller's environment chooses the environment or the image.
  DEPLOY_ENV="${1:-}"
  IMAGE_TAG="${2:-}"
  configure
  export "$TAG_VAR=$IMAGE_TAG"
  if [ -n "$ORIGIN_SECRET_FILE" ]; then load_origin_secret; fi

  take_lock
  cd "$COMPOSE_DIR"
  refresh_secrets
  if [ "$DEPLOY_ENV" = staging ]; then require_site_password; fi
  docker compose pull "$SERVICE" "$SCHEDULER"
  pin_release_digest

  preflight
  backup
  record_previous_image
  migrate

  echo "Waiting for /api/health (FPM socket and nginx) ..."
  if start_new_version; then
    echo "✅ API $DEPLOY_ENV health check passed"
    prune_images
  else
    echo "❌ API $DEPLOY_ENV deploy failed (compose up or health check)"
    # 403 = the vhost refused the origin secret or viewer address (host map vs vhost), not the API.
    echo "   nginx answers $(probe_config | curl -s -K - --max-time 10 -o /dev/null --resolve "$NGINX_RESOLVE" \
      -w '%{http_code}' "$NGINX_BASE/api/health" || true) for $NGINX_BASE/api/health"
    rollback
    echo "Database was migrated. Restore from ${BACKUP_FILE:-<no backup>} if the schema must be reverted."
    exit 1
  fi

  if [ "$DEPLOY_ENV" = staging ]; then check_site_gate; fi
  if [ -n "$PIN_SERVICE" ]; then promote_pin; fi
  docker compose ps "$SERVICE" "$SCHEDULER"
}

main "$@" < /dev/null
