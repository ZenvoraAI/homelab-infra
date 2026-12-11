#!/usr/bin/env bash
# shellcheck disable=SC2016 # stub sources are literal on purpose
set -euo pipefail

# Behavioural test for scripts/deploy-securevault.sh, the SecureVault backend
# deploy the gate hands over to. It carries over what securevault-framework's
# .github/workflows/deploy.test.mjs (da6734f17) pinned about the old ssh
# script -- secrets refresh first, preflight before the backup, backup before
# the guarded migration, the pg_dump connection only through six PG* variables,
# the running image recorded before it is replaced, rollback judged by the same
# /readyz probe, promote and prune only when healthy -- and checks it by running
# the script against fake docker/sudo/pg_dump/pg_restore in a throwaway
# directory, with the real scripts/image-revision.sh and scripts/image-pins.sh.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/deploy-securevault.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }

REPO=ghcr.io/zenvoraai/securevault-api-laravel
NEW=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222
NEW_DIGEST=sha256:$(printf '%064d' 8)
OLD_DIGEST=sha256:$(printf '%064d' 9)
NEW_REF="$NEW@$NEW_DIGEST"

BIN="$TMP/bin"; mkdir -p "$BIN"
cat >"$BIN/docker" <<STUB
#!/usr/bin/env bash
echo "docker \$*" >> "\$STATE/log"
case "\$*" in
  "compose pull securevault-api securevault-scheduler") [ -z "\${FAIL_PULL:-}" ]; exit ;;
  *"artisan securevault:preflight")
    echo "preflight tag=\$SECUREVAULT_API_TAG esr=\${EXTENSION_SIGNIN_REQUIRED-unset}" >> "\$STATE/log"
    [ -z "\${FAIL_PREFLIGHT:-}" ]; exit ;;
  *"artisan securevault:pg-env")
    echo "pg-env tag=\$SECUREVAULT_API_TAG" >> "\$STATE/log"
    printf '%b\n' "\${PG_ENV_OUT-PGHOST=db.internal\nPGPORT=5432\nPGDATABASE=securevault\nPGUSER=sv\nPGPASSWORD=s3cret}"
    exit 0 ;;
  *"artisan securevault:migrate")
    echo "migrate tag=\$SECUREVAULT_API_TAG" >> "\$STATE/log"
    [ -z "\${FAIL_MIGRATE:-}" ]; exit ;;
  "compose exec -T securevault-api /usr/local/share/securevault/docker/fcgi-probe.sh /readyz")
    polls=\$(( \$(cat "\$STATE/polls" 2>/dev/null || echo 0) + 1 ))
    echo "\$polls" > "\$STATE/polls"
    echo "readyz" >> "\$STATE/log"
    [ "\$polls" -gt "\${SLOW_START_POLLS:-0}" ] || exit 7
    running=\$(cat "\$STATE/running" 2>/dev/null)
    case " \${BAD_TAGS:-} " in *" \$running "*) exit 7 ;; esac
    exit 0 ;;
  "compose exec -T securevault-api php artisan securevault:hash-invite-codes")
    echo "hash-invite-codes running=\$(cat "\$STATE/running" 2>/dev/null)" >> "\$STATE/log"
    [ -z "\${FAIL_HASH:-}" ]; exit ;;
  "compose up -d securevault-api securevault-scheduler")
    echo "\$SECUREVAULT_API_TAG" > "\$STATE/running"; echo "up \$SECUREVAULT_API_TAG" >> "\$STATE/log"; exit 0 ;;
  "compose ps -q securevault-api") [ -n "\${RUNNING_IMAGE:-}" ] && echo cid123; exit 0 ;;
  "inspect --format {{.Config.Image}} cid123") echo "\$RUNNING_IMAGE"; exit 0 ;;
esac
case "\$1 \$2" in
  # The pulled image: labelled with its own tag unless REVISION says otherwise;
  # its registry digest is NEW_DIGEST unless NO_DIGEST is set.
  "image inspect")
    ref="\${!#}"
    case "\$4" in
      *Labels*) echo "\${REVISION-\${ref##*:}}" ;;
      *RepoDigests*) [ -n "\${NO_DIGEST:-}" ] || echo "\${ref%:*}@$NEW_DIGEST" ;;
    esac
    exit 0 ;;
  "image prune") [ -z "\${FAIL_PRUNE:-}" ]; exit ;;
  "compose logs"|"compose ps") exit 0 ;;
esac
echo "unexpected docker \$*" >> "\$STATE/log"
exit 99
STUB
# sudo: only the secrets refresh is expected; it is recorded, not run.
cat >"$BIN/sudo" <<'STUB'
#!/usr/bin/env bash
echo "sudo $*" >> "$STATE/log"
[ -z "${FAIL_REFRESH:-}" ]
STUB
# pg_dump records its argv and the PG* variables it was given, then writes the archive.
cat >"$BIN/pg_dump" <<'STUB'
#!/usr/bin/env bash
echo "pg_dump $*" >> "$STATE/log"
env | grep '^PG' | sort | sed 's/^/pg_dump env /' >> "$STATE/log"
file=""; for a in "$@"; do case "$a" in --file=*) file="${a#--file=}" ;; esac; done
echo "pg_dump umask $(umask)" >> "$STATE/log"
if [ -z "${EMPTY_DUMP:-}" ]; then echo archive > "$file"; else : > "$file"; fi
STUB
cat >"$BIN/pg_restore" <<'STUB'
#!/usr/bin/env bash
echo "pg_restore $*" >> "$STATE/log"
[ -z "${FAIL_RESTORE:-}" ]
STUB
printf '#!/usr/bin/env bash\necho "git $*" >> "$STATE/log"\n' >"$BIN/git"
printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/sleep"
# timeout is coreutils (the host has it; macOS does not): record the cap and run
# the command, or, with HANG_HASH, act as if hash-invite-codes ran past it (124).
cat >"$BIN/timeout" <<'STUB'
#!/usr/bin/env bash
echo "timeout $1 ${*: -1}" >> "$STATE/log"
if [ -n "${HANG_HASH:-}" ] && [ "${*: -1}" = securevault:hash-invite-codes ]; then exit 124; fi
shift
exec "$@"
STUB
chmod +x "$BIN"/*

INFRA="$TMP/infra"; STATE="$TMP/state"; HOMEDIR="$TMP/home"
# run [.env content|__none__]; options as env: BAD_TAGS, FAIL_PULL, FAIL_PRUNE,
# FAIL_PREFLIGHT, FAIL_MIGRATE, FAIL_REFRESH, FAIL_RESTORE, FAIL_HASH, HANG_HASH, EMPTY_DUMP,
# PG_ENV_OUT, RUNNING_IMAGE, SLOW_START_POLLS, REVISION, NO_DIGEST, SHA,
# CALLER_ESR (EXTENSION_SIGNIN_REQUIRED in the caller's environment), RUN_PATH.
run() {
  rm -rf "$INFRA" "$STATE" "$HOMEDIR"; mkdir -p "$INFRA/scripts/lib" "$STATE" "$HOMEDIR"
  cp "$ROOT/scripts/image-revision.sh" "$ROOT/scripts/image-pins.sh" "$INFRA/scripts/"
  cp "$ROOT/scripts/lib/image-pins-lib.sh" "$INFRA/scripts/lib/"
  [ "$1" = __none__ ] || printf '%s' "$1" >"$INFRA/.env"
  [ -z "${PRE_RUN:-}" ] || eval "$PRE_RUN"
  STATUS=0
  env -i PATH="${RUN_PATH:-$BIN:$PATH}" HOME="$HOMEDIR" HOMELAB_DIR="$INFRA" STATE="$STATE" \
    PGSERVICE=from-caller PGPASSFILE=/tmp/from-caller \
    BAD_TAGS="${BAD_TAGS:-}" FAIL_PULL="${FAIL_PULL:-}" FAIL_PRUNE="${FAIL_PRUNE:-}" \
    FAIL_PREFLIGHT="${FAIL_PREFLIGHT:-}" FAIL_MIGRATE="${FAIL_MIGRATE:-}" FAIL_REFRESH="${FAIL_REFRESH:-}" \
    FAIL_RESTORE="${FAIL_RESTORE:-}" FAIL_HASH="${FAIL_HASH:-}" HANG_HASH="${HANG_HASH:-}" EMPTY_DUMP="${EMPTY_DUMP:-}" ${PG_ENV_OUT+PG_ENV_OUT="$PG_ENV_OUT"} \
    SLOW_START_POLLS="${SLOW_START_POLLS:-0}" RUNNING_IMAGE="${RUNNING_IMAGE:-}" \
    ${REVISION+REVISION="$REVISION"} NO_DIGEST="${NO_DIGEST:-}" \
    ${CALLER_ESR+EXTENSION_SIGNIN_REQUIRED="$CALLER_ESR"} PINS_LOCK_TRIES=3 \
    bash "$SCRIPT" "${SHA-$NEW}" </dev/null >"$TMP/stdout" 2>"$TMP/stderr" || STATUS=$?
  ENV_AFTER="$(cat "$INFRA/.env" 2>/dev/null || true)"
  LOG="$(cat "$STATE/log" 2>/dev/null || true)"
  OUT="$(cat "$TMP/stdout" "$TMP/stderr")"
  UPS="$(sed -n 's/^up //p' <<<"$LOG" | tr '\n' ' ' | sed 's/ $//')"
  BACKUPS="$(ls "$HOMEDIR/backups/securevault" 2>/dev/null || true)"
}
ok() { [ "$STATUS" = 0 ] || fail "$1: exit $STATUS\n$OUT\n$LOG"; }
refused() { [ "$STATUS" != 0 ] || fail "$1: must fail\n$OUT\n$LOG"; }
ups_are() { [ "$UPS" = "$2" ] || fail "$1: compose up ran '$UPS', expected '$2'\n$LOG"; }
has() { grep -q -- "$2" <<<"$LOG" || fail "$1: expected /$2/ in the log:\n$LOG"; }
hasnt() { if grep -q -- "$2" <<<"$LOG"; then fail "$1: unexpected /$2/ in the log:\n$LOG"; fi; }
said() { grep -q -- "$2" <<<"$OUT" || fail "$1: expected /$2/ in the output:\n$OUT"; }
line_of() { { grep -n -- "$1" <<<"$LOG" || true; } | head -1 | cut -d: -f1; }
in_order() {  # in_order <what> <pattern>...: each pattern's first line comes after the previous one's
  local what="$1" prev=0 n
  shift
  for p in "$@"; do
    n="$(line_of "$p")"
    [ -n "$n" ] && [ "$n" -gt "$prev" ] || fail "$what: /$p/ missing or out of order:\n$LOG"
    prev="$n"
  done
}
PINNED="SECUREVAULT_API_TAG=$OLD@$OLD_DIGEST"$'\n'

# The release is a 40-hex argument; nothing runs otherwise.
for bad in "" main "${NEW:0:12}" "${NEW}0" ABCDEF1111111111111111111111111111111111 "$NEW;id"; do
  SHA="$bad" run "$PINNED"; refused "release '$bad'"
  [ -z "$LOG" ] || fail "release '$bad' ran something:\n$LOG"
done

# A healthy release: refresh, pull, revision check, preflight, backup, migrate,
# record, up, readiness, promote, prune -- in that order, by digest, no git.
RUNNING_IMAGE="$REPO:$OLD" run "OTHER=1"$'\n'"$PINNED"; ok healthy
in_order healthy '^sudo -n /opt/homelab-infra/scripts/refresh-securevault-secrets.sh$' \
  '^docker compose pull securevault-api securevault-scheduler$' '^docker image inspect' \
  "^preflight tag=$NEW_REF " "^pg-env tag=$NEW_REF\$" '^pg_dump --format=custom' "^pg_restore --list $HOMEDIR/backups/securevault/securevault-.*-$NEW.dump.partial\$" \
  "^migrate tag=$NEW_REF\$" '^docker inspect --format {{.Config.Image}} cid123$' "^up $NEW_REF\$" '^readyz$' \
  "^hash-invite-codes running=$NEW_REF\$" "^docker image prune -af --filter until=48h\$"
[ "$(grep -c '^hash-invite-codes' <<<"$LOG")" = 1 ] || fail "healthy: hash-invite-codes must run exactly once"
has healthy '^timeout 120 securevault:hash-invite-codes$'
ups_are healthy "$NEW_REF"
hasnt healthy '^git '
grep -qx OTHER=1 <<<"$ENV_AFTER" || fail "healthy: promote lost OTHER=1"
grep -qx "SECUREVAULT_API_TAG=$NEW_REF" <<<"$ENV_AFTER" || fail "healthy: the release was not promoted by digest:\n$ENV_AFTER"
grep -qx "$NEW_REF" "$INFRA/.image-pins/SECUREVAULT_API_TAG.history" || fail "healthy: not in the known-good history"
[[ "$BACKUPS" =~ ^securevault-[0-9]{8}T[0-9]{6}Z-$NEW\.dump$ ]] || fail "healthy: backup file is '$BACKUPS'"
[ "$(stat -c %a "$HOMEDIR/backups/securevault" 2>/dev/null || stat -f %Lp "$HOMEDIR/backups/securevault")" = 700 ] || fail "healthy: backup dir is not 0700"
has healthy '^pg_dump umask 0077$'
said healthy "Pre-migration backup: $HOMEDIR/backups/securevault/securevault-"

# pg_dump: the connection only through the six PG* names from securevault:pg-env;
# no URL or password on its command line; nothing from the caller's environment.
dump_line="$(grep '^pg_dump --' <<<"$LOG")"
[ "$dump_line" = "pg_dump --format=custom --no-owner --no-privileges --file=$HOMEDIR/backups/securevault/${BACKUPS}.partial" ] \
  || fail "pg_dump argv: $dump_line"
[ "$(sed -n 's/^pg_dump env //p' <<<"$LOG" | tr '\n' ' ')" = "PGDATABASE=securevault PGHOST=db.internal PGPASSWORD=s3cret PGPORT=5432 PGUSER=sv " ] \
  || fail "pg_dump env:\n$(grep '^pg_dump env' <<<"$LOG")"
grep -q s3cret "$TMP/stdout" "$TMP/stderr" && fail "the database password reached the output"

# EXTENSION_SIGNIN_REQUIRED is a host setting in .env; the caller cannot set it.
has "no setting" '^preflight tag=.* esr=$'
run "SECUREVAULT_EXTENSION_SIGNIN_REQUIRED=1"$'\n'"$PINNED"; ok "setting 1"; has "setting 1" '^preflight tag=.* esr=1$'
run "SECUREVAULT_EXTENSION_SIGNIN_REQUIRED=0"$'\n'"$PINNED"; ok "setting 0"; has "setting 0" '^preflight tag=.* esr=0$'
CALLER_ESR=1 run "$PINNED"; ok "caller's value"; has "caller's value" '^preflight tag=.* esr=$'
for bad in yes "1 x" '$(id)'; do
  run "SECUREVAULT_EXTENSION_SIGNIN_REQUIRED=$bad"$'\n'"$PINNED"; refused "setting '$bad'"
  [ -z "$LOG" ] || fail "setting '$bad': something ran before the refusal:\n$LOG"
done

# A refresh refusal stops everything: no docker command, no database.
FAIL_REFRESH=1 run "$PINNED"; refused "failed refresh"
hasnt "failed refresh" '^docker '; hasnt "failed refresh" '^pg_dump'

# A failed pull, or an image that is not this release (another commit's label,
# no label, no registry digest), changes nothing: no preflight, backup, migration or up.
for refusal in FAIL_PULL=1 "REVISION=$OLD" REVISION= NO_DIGEST=1; do
  case "$refusal" in
    FAIL_PULL=1) FAIL_PULL=1 run "$PINNED" ;;
    REVISION=*) REVISION="${refusal#REVISION=}" run "$PINNED" ;;
    NO_DIGEST=1) NO_DIGEST=1 run "$PINNED" ;;
  esac
  refused "image $refusal"
  hasnt "image $refusal" '^preflight'; hasnt "image $refusal" '^pg_dump'; hasnt "image $refusal" '^migrate'
  ups_are "image $refusal" ""
  [ "$ENV_AFTER" = "${PINNED%$'\n'}" ] || fail "image $refusal: .env changed: $ENV_AFTER"
done
said "image NO_DIGEST=1" "is not release $NEW; nothing was changed"

# A failed preflight stops before the backup and the migration.
FAIL_PREFLIGHT=1 run "$PINNED"; refused "failed preflight"
hasnt "failed preflight" '^pg-env'; hasnt "failed preflight" '^pg_dump'; hasnt "failed preflight" '^migrate'; ups_are "failed preflight" ""
said "failed preflight" 'Boot preflight failed'

# No backup, no migration: pg_dump missing, an unexpected pg-env line, no
# host/database/user, an empty dump, an unreadable archive.
if [ ! -x /usr/bin/pg_dump ] && [ ! -x /bin/pg_dump ]; then
  NOPG="$TMP/nopg"; mkdir -p "$NOPG"; cp "$BIN"/* "$NOPG/"; rm "$NOPG/pg_dump"
  RUN_PATH="$NOPG:/usr/bin:/bin" run "$PINNED"; refused "no pg_dump"
  said "no pg_dump" 'pg_dump not found'; hasnt "no pg_dump" '^migrate'; ups_are "no pg_dump" ""
else
  echo "note: a system pg_dump exists, so the missing-pg_dump case is not exercised here" >&2
fi
FULL='PGHOST=db\nPGDATABASE=sv\nPGUSER=sv'
for pgenv in "$FULL\nPGOPTIONS=-c x" "$FULL\nPGSERVICE=evil" "$FULL\nexport PGUSER=x" "$FULL\nnoise" 'PGPORT=5432\nPGDATABASE=sv\nPGUSER=sv' 'PGHOST=db\nPGUSER=sv' 'PGHOST=db\nPGDATABASE=sv'; do
  PG_ENV_OUT="$pgenv" run "$PINNED"; refused "pg-env '$pgenv'"
  hasnt "pg-env '$pgenv'" '^pg_dump'; hasnt "pg-env '$pgenv'" '^migrate'; ups_are "pg-env '$pgenv'" ""
done
EMPTY_DUMP=1 run "$PINNED"; refused "empty dump"; hasnt "empty dump" '^migrate'
FAIL_RESTORE=1 run "$PINNED"; refused "unreadable dump"; hasnt "unreadable dump" '^migrate'
grep -q '\.dump$' <<<"$BACKUPS" && fail "an unreadable dump was kept as a backup: $BACKUPS"

# Old dumps are pruned by age (14 days); leftover partials are removed.
PRE_RUN='mkdir -p -m 755 "$HOMEDIR/backups/securevault"; touch -t 202001010000 "$HOMEDIR/backups/securevault/securevault-old.dump"; touch "$HOMEDIR/backups/securevault/securevault-recent.dump" "$HOMEDIR/backups/securevault/x.partial"' \
  run "$PINNED"; ok "backup retention"
grep -qx securevault-old.dump <<<"$BACKUPS" && fail "a 14+ day old dump was kept"
grep -qx securevault-recent.dump <<<"$BACKUPS" || fail "a recent dump was deleted"
grep -q '\.partial$' <<<"$BACKUPS" && fail "a leftover partial was kept"
[ "$(stat -c %a "$HOMEDIR/backups/securevault" 2>/dev/null || stat -f %Lp "$HOMEDIR/backups/securevault")" = 700 ] || fail "an existing backup dir was not made 0700"

# A failed migration stops before anything starts.
FAIL_MIGRATE=1 run "$PINNED"; refused "failed migration"; ups_are "failed migration" ""

# Unhealthy: the previous SHA-tagged image comes back under the same probe,
# nothing is promoted or pruned, and the deploy still fails. The previous image
# is NOT label-checked (U3 predates the label).
BAD_TAGS="$NEW_REF" RUNNING_IMAGE="$REPO:$OLD" run "$PINNED"; refused unhealthy
ups_are unhealthy "$NEW_REF $OLD"
[ "$(grep -c '^readyz$' <<<"$LOG")" = 31 ] || fail "unhealthy: expected 30 polls for the release and 1 for the rollback"
[ "$ENV_AFTER" = "${PINNED%$'\n'}" ] || fail "unhealthy: .env changed: $ENV_AFTER"
hasnt unhealthy 'image prune'; hasnt unhealthy "image inspect.*:$OLD"
said unhealthy "Rollback is healthy: $OLD is serving again"
said unhealthy "The migrations stay applied. Pre-migration backup: "

# A running image pinned by digest (how this script leaves every deploy) is a rollback target too.
BAD_TAGS="$NEW_REF" RUNNING_IMAGE="$REPO:$OLD@$OLD_DIGEST" run "$PINNED"; refused "unhealthy, pinned previous"
ups_are "unhealthy, pinned previous" "$NEW_REF $OLD@$OLD_DIGEST"

# Never a rollback target: :latest, a bare digest, a non-SHA tag, another
# image (Express, the cutover run), or the release itself.
for running in "$REPO:latest" "$REPO@$OLD_DIGEST" "$REPO:release" "$REPO:latest@$OLD_DIGEST" \
  "ghcr.io/zenvoraai/securevault-api:$OLD" "ghcr.io/evil/securevault-api-laravel:$OLD" "$REPO:$NEW" "$REPO:$NEW@$OLD_DIGEST"; do
  BAD_TAGS="$NEW_REF" RUNNING_IMAGE="$running" run "$PINNED"; refused "unhealthy, running $running"
  ups_are "unhealthy, running $running" "$NEW_REF"
  said "unhealthy, running $running" 'cannot roll back automatically'
done
BAD_TAGS="$NEW_REF" run "$PINNED"; refused "unhealthy, nothing running"; ups_are "unhealthy, nothing running" "$NEW_REF"

# Reports loudly when the rollback is unhealthy too.
BAD_TAGS="$NEW_REF $OLD" RUNNING_IMAGE="$REPO:$OLD" run "$PINNED"; refused "unhealthy rollback"
said "unhealthy rollback" 'Rollback is NOT healthy'

# Keeps polling while the new container starts.
SLOW_START_POLLS=5 run "$PINNED"; ok "slow start"; ups_are "slow start" "$NEW_REF"

# SEC-INV-HOST: a failed hash-invite-codes is loud but neither fails nor rolls
# back a healthy deploy; the pin stays recorded and the prune still runs.
FAIL_HASH=1 RUNNING_IMAGE="$REPO:$OLD" run "$PINNED"; ok "failed hash-invite-codes"
ups_are "failed hash-invite-codes" "$NEW_REF"
grep -qx "SECUREVAULT_API_TAG=$NEW_REF" <<<"$ENV_AFTER" || fail "failed hash-invite-codes: the release was not promoted"
has "failed hash-invite-codes" 'image prune'
grep -q 'securevault:hash-invite-codes FAILED' "$TMP/stderr" || fail "failed hash-invite-codes: no loud message on stderr:\n$OUT"
grep -q 'may still be plaintext, or this image does not have the command' "$TMP/stderr" \
  || fail "failed hash-invite-codes: message must name both causes:\n$OUT"
# A hash-invite-codes that runs past its cap is the same: loud, deploy still succeeds.
HANG_HASH=1 RUNNING_IMAGE="$REPO:$OLD" run "$PINNED"; ok "timed-out hash-invite-codes"
hasnt "timed-out hash-invite-codes" '^hash-invite-codes running='
grep -qx "SECUREVAULT_API_TAG=$NEW_REF" <<<"$ENV_AFTER" || fail "timed-out hash-invite-codes: the release was not promoted"
has "timed-out hash-invite-codes" 'image prune'
grep -q 'FAILED or timed out (120s)' "$TMP/stderr" || fail "timed-out hash-invite-codes: no loud message on stderr:\n$OUT"
# Never before the release is healthy: not on any failed or rolled-back deploy,
# nor when the pin could not be recorded.
BAD_TAGS="$NEW_REF" RUNNING_IMAGE="$REPO:$OLD" run "$PINNED"; refused "unhealthy, no hash"; hasnt "unhealthy, no hash" '^hash-invite-codes'
FAIL_MIGRATE=1 run "$PINNED"; refused "failed migration, no hash"; hasnt "failed migration, no hash" '^hash-invite-codes'

# Cleanup failure never fails a healthy deploy.
FAIL_PRUNE=1 run "$PINNED"; ok "failed prune"; said "failed prune" 'image cleanup failed'

# A healthy release whose pin cannot be recorded fails loudly, with the command to finish by hand.
PRE_RUN='mkdir -p "$INFRA/.image-pins/.lock"; echo $$ > "$INFRA/.image-pins/.lock/pid"' run "$PINNED"; refused "promote failure"
said "promote failure" "scripts/image-pins.sh promote securevault-api $NEW_REF"
ups_are "promote failure" "$NEW_REF"; hasnt "promote failure" 'image prune'; hasnt "promote failure" '^hash-invite-codes'

# Rollback semantics (securevault-framework, 2026-12-08): never migrate:rollback,
# never a reset, wipe or seed; only the guarded securevault:migrate.
code="$(grep -v '^[[:space:]]*#' "$SCRIPT")"
grep -Eq 'migrate:(rollback|fresh|reset|refresh)|db:(wipe|seed)|securevault:(reset-database|seed)' <<<"$code" \
  && fail "the deploy must never roll back, reset, wipe or seed the schema"
grep -Eq 'artisan migrate\b' <<<"$code" && fail "the deploy must use securevault:migrate, never plain artisan migrate"

echo "PASS: deploy-securevault refreshes secrets first, deploys only a labelled release by digest, backs up before the guarded migration, promotes and prunes only when ready, and rolls back to the running SHA-pinned image"
