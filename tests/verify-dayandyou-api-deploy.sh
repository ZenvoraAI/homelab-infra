#!/usr/bin/env bash
# shellcheck disable=SC2016 # stub sources and patterns are literal on purpose
set -euo pipefail

# Behavioural test for scripts/deploy-dayandyou-api.sh, the Day and You API
# deploy the gate hands over to. Ported from day-and-you-api
# .github/workflows/deploy.test.mjs (44dc479), which tested the same script
# when CI streamed it to the host. main() runs for real with fakes for sudo
# (origin-secret map and the SSM refresh script), curl, docker, flock, git,
# pg_dump and image-pins.sh; every fake appends its argv to one log, so order
# and argv contents are checked by behaviour. The fake curl answers like the
# origin vhost: 403 unless its stdin config carries the secret and a viewer
# address; the staging gate opens only for the exact Basic credentials.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/deploy-dayandyou-api.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }

SHA=0123456789abcdef0123456789abcdef01234567
# The registry digest of the release's image: from the revision check on, the deploy runs and pins REF.
DIGEST=sha256:$(printf '%064d' 8)
REF="$SHA@$DIGEST"
ORIGIN_SECRET=s3cr3t-0rigin-value-abcdefghijklmnopqrstuvwxyz
REFRESH_SCRIPT=/opt/homelab-infra/scripts/refresh-dayandyou-api-secrets.sh
# Everything a curl config string or a shell could misread: $, #, spaces, ", backslash, %.
GATE_PASSWORD='gate pa$$word #1 "quoted" \ 100%'
DB_PASSWORD='p@ss#w$rd'
DB_PASSWORD_ENCODED='p%40ss%23w%24rd'
APP_KEY_VALUE='base64:c2VjcmV0LWFwcC1rZXktdmFsdWUtMzItYnl0ZXMhIQ=='
SECRET_VALUES=("$GATE_PASSWORD" "$DB_PASSWORD" "$DB_PASSWORD_ENCODED" "$APP_KEY_VALUE" "$ORIGIN_SECRET")
GOOD_MAP="\"$ORIGIN_SECRET\" 1;"$'\n'
basic() { printf 'deploy-check:%s' "$1" | base64 | tr -d '\n'; }

BIN="$TMP/bin"; mkdir -p "$BIN"
cat >"$BIN/sudo" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -n ] && shift
printf 'sudo %s\n' "$*" >> "$LOG"
case "$1" in
  cat)
    [ "$2" = -- ] && [ "$3" = /opt/secrets/dayandyou/origin-secret-staging.map ] || exit 1
    [ -n "${FAKE_MAP:-}" ] && [ -f "$FAKE_MAP" ] || { echo "cat: $3: No such file or directory" >&2; exit 1; }
    cat "$FAKE_MAP" ;;
  /opt/homelab-infra/scripts/refresh-dayandyou-api-secrets.sh)
    printf 'refresh-cwd %s\n' "$PWD" >> "$LOG"
    case "$2" in staging|prod) ;; *) exit 2 ;; esac
    if [ "${FAKE_REFRESH_RC:-0}" != 0 ]; then
      echo "refresh: /dayandyou-api/$2/STRIPE_SECRET_KEY is missing" >&2
      exit "$FAKE_REFRESH_RC"
    fi
    cp "$FAKE_ENV" "$FAKE_SECRETS_DIR/$2.env" && chmod 600 "$FAKE_SECRETS_DIR/$2.env" ;;
  *) exit 1 ;;
esac
STUB
cat >"$BIN/curl" <<'STUB'
#!/usr/bin/env bash
cfg=""
for a in "$@"; do if [ "$a" = -K ]; then cfg="$(cat)"; fi; done
printf 'curl %s\n' "$*" >> "$LOG"
printf '%s\n--\n' "$cfg" >> "$CURL_STDIN"
url="${*: -1}"
if [ "${FAKE_ORIGIN:-1}" = 1 ] && { [[ "$cfg" != *"X-DayAndYou-Origin-Secret: $EXPECTED_SECRET\""* ]] || [[ "$cfg" != *'CloudFront-Viewer-Address: 127.0.0.1:0"'* ]]; }; then
  code=403
elif [[ "$url" == */api/health ]]; then code="${FAKE_HEALTH:-200}"
elif [[ "$cfg" == *"Authorization: Basic $EXPECTED_BASIC\""* ]]; then code=200
else code="${FAKE_CLOSED:-401}"
fi
for a in "$@"; do [ "$a" = -w ] && printf '%s' "$code"; done
[ "$code" -lt 400 ] || [[ " $* " != *" -sf "* ]] || exit 22
STUB
# docker: also writes to fd 9, which must still be the gate's lock file.
cat >"$BIN/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$LOG"
{ echo docker >&9; } 2>/dev/null || true
case "$1 $2" in
  "compose run") printf 'docker-run-tag %s\n' "${DAYANDYOU_API_STAGING_TAG:-}${DAYANDYOU_API_PROD_TAG:-}" >> "$LOG" ;;
  "compose up") printf 'docker-up-tag %s\n' "${DAYANDYOU_API_STAGING_TAG:-}${DAYANDYOU_API_PROD_TAG:-}" >> "$LOG" ;;
  "compose ps") [ "$3" = -q ] && [ -n "${FAKE_PREVIOUS:-}" ] && echo cid123 ;;
  "inspect --format={{.Image}}") echo "$FAKE_PREVIOUS" ;;
  # The pulled image: labelled with its own tag unless FAKE_REVISION says otherwise; its registry
  # digest is FAKE_DIGEST unless FAKE_NO_DIGEST is set.
  "image inspect")
    ref="${*: -1}"
    case "$4" in
      *Labels*) echo "${FAKE_REVISION-${ref##*:}}" ;;
      *RepoDigests*) [ -n "${FAKE_NO_DIGEST:-}" ] || echo "${ref%:*}@$FAKE_DIGEST" ;;
    esac ;;
esac
env >> "$DOCKER_ENV"
exit 0
STUB
cat >"$BIN/flock" <<'STUB'
#!/usr/bin/env bash
printf 'flock %s\n' "$*" >> "$LOG"
STUB
cat >"$BIN/git" <<'STUB'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$LOG"
STUB
cat >"$BIN/pg_dump" <<'STUB'
#!/usr/bin/env bash
printf 'pg_dump %s\n' "$*" >> "$LOG"
cat "$PGPASSFILE" > "$PGPASS_COPY"
ls -l "$PGPASSFILE" | cut -c1-10 > "$PGPASS_COPY.mode"
env >> "$DOCKER_ENV"
echo "-- dump"
STUB
cat >"$TMP/image-pins.sh" <<'STUB'
#!/usr/bin/env bash
printf 'image-pins %s\n' "$*" >> "$LOG"
exit "${FAKE_PROMOTE_RC:-0}"
STUB
chmod +x "$BIN"/* "$TMP/image-pins.sh"
# The same fakes without pg_dump.
mkdir -p "$TMP/bin-nopg"
for f in "$BIN"/*; do [ "$(basename "$f")" = pg_dump ] || ln -s "$f" "$TMP/bin-nopg/"; done

# The deploy's PATH is the fakes plus symlinks to exactly the real tools the script and the fakes
# use, never /usr/bin or /bin: a runner with a real pg_dump (ubuntu-latest has /usr/bin/pg_dump)
# would otherwise answer the "without pg_dump" cases. Any tool added to the script must be listed.
REAL_TOOLS=(bash base64 cat chmod cp cut date env gzip id ls mkdir mktemp rm seq sleep tail tr xargs)
TOOLS="$TMP/tools"; mkdir -p "$TOOLS"
for t in "${REAL_TOOLS[@]}"; do
  real="$(command -v "$t")" && [ "${real#/}" != "$real" ] || fail "required tool not found: $t"
  ln -s "$real" "$TOOLS/$t"
done
PATH="$TMP/bin-nopg:$TOOLS" command -v pg_dump >/dev/null && fail "the no-pg_dump PATH still finds a pg_dump"

# The script without its last line, then test-only overrides; fd 9 stands in
# for the gate's lock, which the deploy inherits and must keep open.
[ "$(tail -n 1 "$SCRIPT")" = 'main "$@" < /dev/null' ] || fail "the script must end with: main \"\$@\" < /dev/null"
RUN="$TMP/run"
HARNESS="$TMP/harness.sh"
{
  sed '$d' "$SCRIPT"
  printf 'COMPOSE_DIR=%q\nSECRETS_DIR=%q\n' "$RUN/homelab" "$RUN/secrets"
  printf 'HEALTH_ATTEMPTS=2\nHEALTH_INTERVAL_SECONDS=0\n'
  printf 'exec 9>>%q\n' "$RUN/gate-lock"
  printf 'main "$@" < /dev/null\n'
} >"$HARNESS"

env_file() {  # env_file [env] [password|__none__] [extra line]
  local e="${1:-staging}" pw="${2-$GATE_PASSWORD}" extra="${3:-}"
  printf "APP_KEY='%s'\n" "$APP_KEY_VALUE"
  printf "DATABASE_URL='postgresql://api_%s:%s@127.0.0.1:5432/dayandyou_%s?sslmode=disable'\n" "$e" "$DB_PASSWORD_ENCODED" "$e"
  printf "SITE_MODE='coming-soon'\n"
  [ "$pw" = __none__ ] || printf "SITE_PASSWORD='%s'\n" "$pw"
  [ -z "$extra" ] || printf '%s\n' "$extra"
}

# run_deploy <args...>. Inputs: SECRETS (what SSM holds), MAP (unset: no map
# file), OLD_ENV (unset: no env file yet), EXTRA (env assignments), NO_PG_DUMP.
# Outputs: STATUS, OUT, and the files under $RUN.
run_deploy() {
  rm -rf "$RUN"; mkdir -p "$RUN/homelab/scripts" "$RUN/secrets"
  cp "$TMP/image-pins.sh" "$ROOT/scripts/image-revision.sh" "$RUN/homelab/scripts/"
  printf '%s' "$SECRETS" >"$RUN/ssm.env"
  local map_path="" bin="$BIN" secrets_env=staging
  if [ -n "${MAP+x}" ]; then printf '%s' "$MAP" >"$RUN/map"; map_path="$RUN/map"; fi
  [ "${1:-}" = production ] && secrets_env=prod
  ENV_PATH="$RUN/secrets/$secrets_env.env"
  if [ -n "${OLD_ENV+x}" ]; then printf '%s' "$OLD_ENV" >"$ENV_PATH"; chmod 600 "$ENV_PATH"; fi
  [ -z "${NO_PG_DUMP:-}" ] || bin="$TMP/bin-nopg"
  touch "$RUN/log" "$RUN/curl-stdin" "$RUN/docker-env" "$RUN/gate-lock"
  STATUS=0
  env -i PATH="$bin:$TOOLS" HOME="$RUN" LOG="$RUN/log" CURL_STDIN="$RUN/curl-stdin" \
    DOCKER_ENV="$RUN/docker-env" PGPASS_COPY="$RUN/pgpass" EXPECTED_SECRET="$ORIGIN_SECRET" \
    EXPECTED_BASIC="$(basic "$GATE_PASSWORD")" FAKE_MAP="$map_path" FAKE_ENV="$RUN/ssm.env" \
    FAKE_SECRETS_DIR="$RUN/secrets" FAKE_DIGEST="$DIGEST" ${EXTRA[@]+"${EXTRA[@]}"} \
    bash "$HARNESS" "$@" >"$RUN/output" 2>&1 || STATUS=$?
  OUT="$(cat "$RUN/output")"
  # Minus the harness's own variable (the fake curl's expected secret).
  grep -v '^EXPECTED_' "$RUN/docker-env" >"$RUN/child-env" || true
}
reset_inputs() { SECRETS="$(env_file)"$'\n'; MAP="$GOOD_MAP"; unset OLD_ENV NO_PG_DUMP; EXTRA=(); }
log() { cat "$RUN/log"; }
first() { awk -v p="$1" 'index($0, p) == 1 { print NR; exit }' "$RUN/log"; }
last() { awk -v p="$1" 'index($0, p) == 1 { n = NR } END { if (n) print n }' "$RUN/log"; }
count() { awk -v p="$1" 'index($0, p) == 1 { n++ } END { print n + 0 }' "$RUN/log"; }
has_line() { grep -qxF -- "$1" "$RUN/log"; }
before() {  # before <prefix a> <prefix b>: a's first line is before b's
  local a b; a="$(first "$1")"; b="$(first "$2")"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || fail "'$1' must run before '$2':\n$(log)"
}
never() { [ -z "$(first "$1")" ] || fail "$2: '$1' ran:\n$(log)"; }
ok() { [ "$STATUS" = 0 ] || fail "$1 failed ($STATUS):\n$OUT\n$(log)"; }
refused() { [ "$STATUS" != 0 ] || fail "$1 must fail:\n$OUT"; }
no_secret_leaks() {
  local v
  for v in "${SECRET_VALUES[@]}"; do
    grep -qF -- "$v" "$RUN/log" && fail "$1: on a command line: $v"
    grep -qF -- "$v" "$RUN/output" && fail "$1: printed: $v"
    grep -qF -- "$v" "$RUN/child-env" && fail "$1: exported to docker or pg_dump: $v"
  done
  return 0
}

# --- static properties (the rest is behaviour below) ---------------------------
code_only="$(grep -v '^[[:space:]]*#' "$SCRIPT")"
grep -Eq 'artisan[[:space:]]+(config:cache|optimize(:clear)?|cache:clear)\b' <<<"$code_only" \
  && fail "nothing may freeze or wipe runtime state (config:cache, optimize, cache:clear)"
grep -Eq 'docker run\b|--env-file|--env-from-file|\bsource\b|\beval\b|^[[:space:]]*\. ' <<<"$code_only" \
  && fail "the env file is never sourced or handed to docker by hand; no plain docker run"
grep -Eq '(^|[[:space:];&|])git[[:space:]]' <<<"$code_only" && fail "no git: the gate's fast-forward is the only checkout move"
[ "$(grep -c 'artisan migrate' <<<"$code_only")" = 1 ] || fail "exactly one migration"
grep -Eq 'export[^#]*\b(ORIGIN_SECRET|GATE_PASSWORD|SITE_PASSWORD|DATABASE_URL|url)\b' <<<"$code_only" \
  && fail "the origin secret, the gate password and the database URL are never exported"
while IFS= read -r line; do
  grep -Eq 'curl -sf? -K - ' <<<"$line" || fail "every curl reads its config from stdin (-K -): $line"
done < <(grep -E '\bcurl -' <<<"$code_only")
grep -qx 'LOCK_FILE="$HOME/.dayandyou-api-deploy.lock"' "$SCRIPT" || fail "the API's own lock file moved"

# --- arguments ---------------------------------------------------------------
reset_inputs
for args in "" "staging" "prod $SHA" "Staging $SHA" "staging main" "staging ${SHA:0:12}" "staging ${SHA}0" "production ABCDEF${SHA:6}"; do
  # shellcheck disable=SC2086 # split on purpose: each case is an argv
  run_deploy $args
  refused "arguments '$args'"
  [ ! -s "$RUN/log" ] || fail "arguments '$args' ran something:\n$(log)"
done
# The environment cannot stand in for the arguments.
EXTRA=(DEPLOY_ENV=staging IMAGE_TAG="$SHA"); run_deploy
refused "no arguments, with DEPLOY_ENV and IMAGE_TAG in the environment"
[ ! -s "$RUN/log" ] || fail "the environment chose a deploy:\n$(log)"

# --- staging, happy path -----------------------------------------------------
reset_inputs; run_deploy staging "$SHA"; ok "staging"
[ "$(count 'curl ')" = 3 ] || fail "health, gate without and with the password:\n$(log)"
while IFS= read -r line; do
  [[ "$line" == *"-K - "* && "$line" == *"--resolve api-origin-staging.dayandyou.com:443:127.0.0.1"* ]] || fail "probe: $line"
  grep -Eq ' https://api-origin-staging\.dayandyou\.com/api/(health|products)$' <<<"$line" || fail "probe target: $line"
done < <(grep '^curl ' "$RUN/log")
[ "$(grep -cxF "header = \"X-DayAndYou-Origin-Secret: $ORIGIN_SECRET\"" "$RUN/curl-stdin")" = 3 ] || fail "every probe carries the origin secret"
[ "$(grep -cxF 'header = "CloudFront-Viewer-Address: 127.0.0.1:0"' "$RUN/curl-stdin")" = 3 ] || fail "every probe carries the viewer address"
has_line "sudo cat -- /opt/secrets/dayandyou/origin-secret-staging.map" || fail "origin secret read with sudo:\n$(log)"
before "sudo cat" "flock "
has_line "flock -w 600 8" || fail "the API's own lock is fd 8:\n$(log)"
grep -q docker "$RUN/gate-lock" || fail "fd 9 (the gate's lock) was not kept open for the deploy's children"
[ ! -s "$RUN/.dayandyou-api-deploy.lock" ] || fail "fd 9 was reopened on the API's own lock file"
before "flock " "sudo $REFRESH_SCRIPT"
has_line "sudo $REFRESH_SCRIPT staging" || fail "refresh via sudo -n for staging:\n$(log)"
[ "$(count "sudo $REFRESH_SCRIPT")" = 1 ] || fail "refresh exactly once"
n="$(first "sudo $REFRESH_SCRIPT")"
[ "$(sed -n "$((n + 1))p" "$RUN/log")" = "refresh-cwd $RUN/homelab" ] || fail "refresh runs from the homelab checkout"
for later in "docker " "pg_dump " "docker compose run" "docker compose up"; do before "sudo $REFRESH_SCRIPT" "$later"; done
never "git " "no pull: the gate already fast-forwarded"
before "docker compose pull dayandyou-api-staging dayandyou-api-scheduler-staging" "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-staging artisan dayandyou:preflight"
before "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-staging artisan dayandyou:preflight" "pg_dump "
before "pg_dump " "docker compose ps -q dayandyou-api-staging"
before "docker compose ps -q dayandyou-api-staging" "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-staging artisan migrate --force --no-interaction"
before "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-staging artisan migrate" "docker compose up -d dayandyou-api-staging dayandyou-api-scheduler-staging"
[ "$(grep '^docker compose run' "$RUN/log")" = "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-staging artisan dayandyou:preflight
docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-staging artisan migrate --force --no-interaction" ] \
  || fail "exactly preflight and migrate as compose one-offs:\n$(log)"
# Pulled by tag; checked; from then on run by digest (a re-pushed tag changes nothing).
before "docker compose pull dayandyou-api-staging" "docker image inspect --format {{ index .Config.Labels \"org.opencontainers.image.revision\" }} ghcr.io/zenvoraai/dayandyou-api:$SHA"
before "docker image inspect --format {{range .RepoDigests}}" "docker compose run"
[ "$(grep -c "^docker-run-tag $REF$" "$RUN/log")" = 2 ] || fail "the one-offs run the release by digest:\n$(log)"
grep -qx "docker-up-tag $REF" "$RUN/log" || fail "compose up runs the release by digest"
has_line "docker image prune -af --filter label=com.dayandyou.project=dayandyou-api --filter until=48h" \
  || fail "prune only this project's images:\n$(log)"
[ "$(grep '^image-pins ' "$RUN/log")" = "image-pins promote dayandyou-api-staging $REF" ] || fail "one promote, by digest:\n$(log)"
before "docker compose up" "image-pins "
[ "$(last 'curl ')" -lt "$(first 'image-pins ')" ] || fail "promote after the health check and both gate probes"
# Backups: private directory, the URL without its password on argv, the password only in a 0600 PGPASSFILE.
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
[ "$(mode_of "$RUN/backups/dayandyou")" = 700 ] || fail "the backup directory must be 0700"
ls "$RUN"/backups/dayandyou/api-staging-*.sql.gz >/dev/null 2>&1 || fail "no pre-migration backup was kept"
[ "$(grep '^pg_dump ' "$RUN/log")" = "pg_dump --no-password -d postgresql://api_staging@127.0.0.1:5432/dayandyou_staging?sslmode=disable" ] \
  || fail "pg_dump argv:\n$(log)"
[ "$(cat "$RUN/pgpass")" = "*:*:*:*:$DB_PASSWORD" ] || fail "PGPASSFILE content: $(cat "$RUN/pgpass")"
[ "$(cat "$RUN/pgpass.mode")" = "-rw-------" ] || fail "PGPASSFILE mode: $(cat "$RUN/pgpass.mode")"
# The gate password: the one authenticated probe's Basic header decodes to exactly the env file's value.
auth="$(sed -n 's/^header = "Authorization: Basic \(.*\)"$/\1/p' "$RUN/curl-stdin")"
[ "$(wc -l <<<"$auth" | tr -d ' ')" = 1 ] && [ -n "$auth" ] || fail "one authenticated probe, got: $auth"
[ "$(printf '%s' "$auth" | openssl base64 -d -A)" = "deploy-check:$GATE_PASSWORD" ] || fail "the Basic header does not carry the env file's password"
no_secret_leaks "staging"
grep -Eq '^(SITE_PASSWORD|GATE_PASSWORD|DATABASE_URL|APP_KEY)=' "$RUN/child-env" && fail "an app variable was exported to a child"

# --- staging refusals ---------------------------------------------------------
# A failed refresh aborts before backup, migrate and compose, leaving the env file alone.
reset_inputs; OLD_ENV="$(env_file staging the-previous-password)"$'\n'; EXTRA=(FAKE_REFRESH_RC=3)
run_deploy staging "$SHA"; refused "a failed refresh"
grep -q 'refresh-dayandyou-api-secrets.sh staging failed: SSM parameters under /dayandyou-api/staging/' <<<"$OUT" || fail "refresh message:\n$OUT"
grep -q 'Nothing was deployed' <<<"$OUT" || fail "refresh message:\n$OUT"
for p in "docker " "pg_dump " "image-pins " "curl "; do never "$p" "failed refresh"; done
[ "$(cat "$ENV_PATH")"$'\n' = "$OLD_ENV" ] || fail "the old env file was changed"

# A blank, missing, double-quoted or repeated SITE_PASSWORD stops staging before docker.
check_password_refusal() {  # label, message regex
  run_deploy staging "$SHA"; refused "$1 SITE_PASSWORD"
  grep -Eq "$2" <<<"$OUT" || fail "$1: expected /$2/ in:\n$OUT"
  for p in "docker " "pg_dump " "image-pins "; do never "$p" "$1 SITE_PASSWORD"; done
  grep -qF -- "$GATE_PASSWORD" <<<"$OUT" && fail "$1: the password was printed"
  return 0
}
reset_inputs; SECRETS="$(env_file staging '  ')"; check_password_refusal blank 'SITE_PASSWORD is unset or blank in .*staging\.env'
reset_inputs; SECRETS="$(env_file staging __none__)"; check_password_refusal missing 'SITE_PASSWORD is unset or blank'
reset_inputs; SECRETS="$(env_file staging __none__ "SITE_PASSWORD=\"$GATE_PASSWORD\"")"; check_password_refusal double-quoted "the SITE_PASSWORD line is not KEY='value'"
reset_inputs; SECRETS="$(env_file staging "$GATE_PASSWORD" "SITE_PASSWORD='another'")"; check_password_refusal twice 'sets SITE_PASSWORD more than once'

# A missing DATABASE_URL fails the backup before the migration.
reset_inputs; SECRETS="$(env_file | grep -v '^DATABASE_URL=')"
run_deploy staging "$SHA"; refused "a missing DATABASE_URL"
grep -Eq 'DATABASE_URL is missing from .*staging\.env' <<<"$OUT" || fail "DATABASE_URL message:\n$OUT"
never "pg_dump " "missing DATABASE_URL"; never "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-staging artisan migrate" "missing DATABASE_URL"
never "docker compose up" "missing DATABASE_URL"

# A missing, malformed or unsafe origin secret stops staging before the lock, docker or the database.
check_map_refusal() {  # label, message regex
  run_deploy staging "$SHA"; refused "$1 origin secret"
  grep -Eq "$2" <<<"$OUT" || fail "$1: expected /$2/ in:\n$OUT"
  for p in "docker " "flock " "image-pins "; do never "$p" "$1 origin secret"; done
  return 0
}
reset_inputs; unset MAP; check_map_refusal missing 'Cannot read the origin secret /opt/secrets/dayandyou/origin-secret-staging\.map'
reset_inputs; MAP=""; check_map_refusal empty 'is malformed'
reset_inputs; MAP="$ORIGIN_SECRET 1;"$'\n'; check_map_refusal unquoted 'is malformed'
reset_inputs; MAP="$GOOD_MAP\"another-secret-another-secret-another\" 1;"$'\n'; check_map_refusal "two lines" 'is malformed'
reset_inputs; MAP='"short" 1;'$'\n'; check_map_refusal short 'must be 32\+ characters'
reset_inputs; MAP="\"$ORIGIN_SECRET\\x\" 1;"$'\n'; check_map_refusal backslash 'must be 32\+ characters'

# --- the pulled image must be this release (review H-1) ---------------------------
# Another commit's label, no label or no registry digest: refused right after the pull, before
# preflight, the backup, the migration or compose up.
for extra in "FAKE_REVISION=1111111111111111111111111111111111111111" "FAKE_REVISION=" "FAKE_NO_DIGEST=1"; do
  reset_inputs; EXTRA=("$extra"); run_deploy staging "$SHA"; refused "image $extra"
  grep -q "Image ghcr.io/zenvoraai/dayandyou-api:$SHA is not release $SHA; nothing was changed" <<<"$OUT" || fail "image $extra: message:\n$OUT"
  for p in "docker compose run" "pg_dump " "docker compose up" "image-pins "; do never "$p" "image $extra"; done
done
reset_inputs; EXTRA=(FAKE_REVISION=1111111111111111111111111111111111111111); unset MAP; SECRETS="$(env_file prod __none__)"$'\n'
EXTRA+=(FAKE_ORIGIN=0); run_deploy production "$SHA"; refused "production image with another commit's label"
never "pg_dump " "production image with another commit's label"

# --- no promote when the health check or the gate probe fails -------------------
reset_inputs; EXTRA=(FAKE_HEALTH=503); run_deploy staging "$SHA"; refused "an unhealthy release"
grep -q 'nginx answers 503 for https://api-origin-staging.dayandyou.com/api/health' <<<"$OUT" || fail "unhealthy message:\n$OUT"
never "image-pins " "unhealthy"
grep -q 'No previous container recorded' <<<"$OUT" || fail "no previous container: no rollback target:\n$OUT"

reset_inputs; EXTRA=(FAKE_CLOSED=200); run_deploy staging "$SHA"; refused "an open gate"
has_line "docker compose stop dayandyou-api-staging" || fail "an open gate stops the API:\n$(log)"
never "image-pins " "open gate"

reset_inputs; EXTRA=(EXPECTED_SECRET=the-vhost-holds-another-secret-value); run_deploy staging "$SHA"; refused "a refused origin secret"
grep -q 'nginx answers 403' <<<"$OUT" || fail "a vhost refusal is visible in the log:\n$OUT"
never "image-pins " "wrong origin secret"

reset_inputs; EXTRA=(EXPECTED_BASIC="$(basic what-the-container-has)"); run_deploy staging "$SHA"; refused "a password mismatch"
grep -Eq "running container's SITE_PASSWORD differs from .*staging\.env" <<<"$OUT" || fail "mismatch message:\n$OUT"
never "image-pins " "password mismatch"

# --- rollback to the image that was running ---------------------------------------
PREV_IMAGE=sha256:$(printf '%064d' 7)
reset_inputs; EXTRA=(FAKE_HEALTH=503 FAKE_PREVIOUS="$PREV_IMAGE"); run_deploy staging "$SHA"; refused "an unhealthy upgrade"
has_line "docker tag $PREV_IMAGE ghcr.io/zenvoraai/dayandyou-api:staging" || fail "the previous image is re-tagged:\n$(log)"
before "docker tag $PREV_IMAGE" "docker compose up -d --force-recreate dayandyou-api-staging dayandyou-api-scheduler-staging"
n="$(first "docker compose up -d --force-recreate")"
[ "$(sed -n "$((n + 1))p" "$RUN/log")" = "docker-up-tag staging" ] || fail "the rollback starts the pointer tag:\n$(log)"
grep -q 'Rollback is NOT healthy' <<<"$OUT" || fail "an unhealthy rollback is reported:\n$OUT"
grep -q 'Database was migrated' <<<"$OUT" || fail "the backup hint is printed:\n$OUT"
never "image-pins " "rollback"
never "docker image prune" "rollback"

# --- a failed promote fails the healthy deploy with the command to finish it ---------
reset_inputs; EXTRA=(FAKE_PROMOTE_RC=1); run_deploy staging "$SHA"; refused "a failed promote"
grep -qF "&& scripts/image-pins.sh promote dayandyou-api-staging $SHA" <<<"$OUT" || fail "manual promote command:\n$OUT"
grep -q 'healthy and serving, but its image pin was not recorded' <<<"$OUT" || fail "promote message:\n$OUT"
has_line "docker compose stop dayandyou-api-staging" && fail "a pin failure never stops a healthy API"

# --- production: symmetric, without origin headers, gate or promote -----------------
reset_inputs; SECRETS="$(env_file prod __none__)"$'\n'; unset MAP; EXTRA=(FAKE_ORIGIN=0)
run_deploy production "$SHA"; ok "production"
[ "$(grep '^sudo ' "$RUN/log")" = "sudo $REFRESH_SCRIPT prod" ] || fail "production: no origin map, the prod refresh:\n$(log)"
before "sudo " "docker "
[ "$(grep '^docker compose run' "$RUN/log")" = "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-prod artisan dayandyou:preflight
docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-prod artisan migrate --force --no-interaction" ] \
  || fail "production one-offs:\n$(log)"
[ "$(grep -c "^docker-run-tag $REF$" "$RUN/log")" = 2 ] || fail "production one-offs run the release by digest"
grep -qx "DAYANDYOU_API_PROD_TAG=$REF" "$RUN/child-env" || fail "production exports its own tag variable"
[ "$(grep '^pg_dump ' "$RUN/log")" = "pg_dump --no-password -d postgresql://api_prod@127.0.0.1:5432/dayandyou_prod?sslmode=disable" ] \
  || fail "production backup from prod.env:\n$(log)"
ls "$RUN"/backups/dayandyou/api-prod-*.sql.gz >/dev/null 2>&1 || fail "no production backup was kept"
[ "$(count 'curl ')" = 1 ] || fail "production: health only, no gate probe"
grep -Eq -- '--resolve dayandyou\.com:443:127\.0\.0\.1 https://dayandyou\.com/api/health$' <<<"$(grep '^curl ' "$RUN/log")" || fail "production probe:\n$(log)"
[ "$(cat "$RUN/curl-stdin")" = $'\n--' ] || fail "production: an empty curl config, got: $(cat "$RUN/curl-stdin")"
never "image-pins " "production (no pin row yet)"
never "git " "production"
no_secret_leaks "production"

# Production refuses to migrate without pg_dump; staging only warns.
reset_inputs; SECRETS="$(env_file prod __none__)"$'\n'; unset MAP; EXTRA=(FAKE_ORIGIN=0); NO_PG_DUMP=1
run_deploy production "$SHA"; refused "production without pg_dump"
grep -q 'refusing to migrate the production database without a backup' <<<"$OUT" || fail "no-backup message:\n$OUT"
never "docker compose run --rm --no-deps -T --entrypoint php dayandyou-api-prod artisan migrate" "production without pg_dump"
reset_inputs; NO_PG_DUMP=1; run_deploy staging "$SHA"; ok "staging without pg_dump"
grep -q 'proceeding without a staging backup' <<<"$OUT" || fail "staging warns without pg_dump:\n$OUT"

echo "PASS: deploy-dayandyou-api takes its environment and release only as arguments, never pulls, keeps the gate's lock, refreshes secrets before docker, backs up before migrating, rolls back an unhealthy release, promotes only after health and the gate probe, and leaks no secret"
