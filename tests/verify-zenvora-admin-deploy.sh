#!/usr/bin/env bash
# shellcheck disable=SC2016 # stub sources are literal on purpose
set -euo pipefail

# Behavioural test for scripts/deploy-zenvora-admin.sh, the zenvora-admin
# deploy the gate hands over to. Ported from zenvora-admin
# tests/deployment/deployWorkflow.test.ts (20434da), which ran the same script
# as the deploy job's heredoc. Runs it against fake docker/curl/sudo/git in a
# throwaway directory: `docker compose up` records the tag it started; the
# health probe is curl on :3100, or, for an image that ships src/probe.ts,
# `docker compose exec ... bun src/probe.ts`.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/deploy-zenvora-admin.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }

NEW=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222
STALE=3333333333333333333333333333333333333333
RUNNING=4444444444444444444444444444444444444444
# The registry digest of the release's image; the deploy runs and pins NEW by it.
NEW_DIGEST=sha256:$(printf '%064d' 8)
NEW_REF="$NEW@$NEW_DIGEST"

BIN="$TMP/bin"; mkdir -p "$BIN"
# One health answer for both probes: fails until SLOW_START_POLLS polls have
# passed, and always for a running tag listed in BAD_TAGS.
HEALTH_ANSWER='polls=$(( $(cat "$STATE/polls" 2>/dev/null || echo 0) + 1 ))
echo "$polls" > "$STATE/polls"
[ "$polls" -gt "${SLOW_START_POLLS:-0}" ] || exit 7
running=$(cat "$STATE/running" 2>/dev/null)
case " ${BAD_TAGS:-} " in *" $running "*) exit 7 ;; esac
exit 0'
cat >"$BIN/docker" <<STUB
#!/bin/sh
echo "docker \$*" >> "\$STATE/log"
case "\$*" in
  "compose exec -T zenvora-admin test -f src/probe.ts") [ -n "\${PROBE_IN_IMAGE:-}" ]; exit ;;
  "compose exec -T zenvora-admin sh -c "*) [ -z "\${CONTAINER_LISTEN_SOCKET:-}" ]; exit ;;
  "compose exec -T zenvora-admin bun src/probe.ts")
    echo "probe" >> "\$STATE/log"
$HEALTH_ANSWER
    ;;
esac
case "\$1 \$2" in
  # The pulled image: labelled with its own tag unless REVISION says otherwise;
  # its registry digest is NEW_DIGEST unless NO_DIGEST is set.
  "image inspect")
    ref="\$(for last; do :; done; echo "\$last")"
    case "\$4" in
      *Labels*) echo "\${REVISION-\${ref##*:}}" ;;
      *RepoDigests*) [ -n "\${NO_DIGEST:-}" ] || echo "\${ref%:*}@$NEW_DIGEST" ;;
    esac
    exit 0 ;;
  "compose pull") [ -z "\${FAIL_PULL:-}" ] ;;
  "compose up") echo "\$ZENVORA_ADMIN_TAG" > "\$STATE/running"; echo "up \$ZENVORA_ADMIN_TAG" >> "\$STATE/log" ;;
  "image prune") [ -z "\${FAIL_PRUNE:-}" ] ;;
  "compose ps") [ -n "\${RUNNING_IMAGE:-}" ] && echo cid123; exit 0 ;;
  "inspect "*) echo "\$RUNNING_IMAGE" ;;
  *) exit 0 ;;
esac
STUB
cat >"$BIN/curl" <<STUB
#!/bin/sh
for last; do :; done
[ "\$last" = "http://127.0.0.1:3100/healthz" ] || exit 7
echo "curl" >> "\$STATE/log"
$HEALTH_ANSWER
STUB
printf '#!/bin/sh\necho "sudo $*" >> "$STATE/log"\n' >"$BIN/sudo"
printf '#!/bin/sh\necho "git $*" >> "$STATE/log"\n' >"$BIN/git"
printf '#!/bin/sh\nexit 0\n' >"$BIN/sleep"
chmod +x "$BIN"/*

INFRA="$TMP/infra"; DATA="$TMP/data"; STATE="$TMP/state"
# run [.env content|__none__]; options as env: BAD_TAGS, FAIL_PULL, FAIL_PRUNE,
# RUNNING_IMAGE, SLOW_START_POLLS, PROBE_IN_IMAGE, CONTAINER_LISTEN_SOCKET, SHA.
run() {
  rm -rf "$INFRA" "$DATA" "$STATE"; mkdir -p "$INFRA/scripts" "$DATA" "$STATE"
  cp "$ROOT/scripts/image-revision.sh" "$INFRA/scripts/"
  [ "$1" = __none__ ] || printf '%s' "$1" >"$INFRA/.env"
  STATUS=0
  env PATH="$BIN:$PATH" HOME="$TMP" HOMELAB_DIR="$INFRA" ZENVORA_ADMIN_DATA_DIR="$DATA" STATE="$STATE" \
    BAD_TAGS="${BAD_TAGS:-}" FAIL_PULL="${FAIL_PULL:-}" FAIL_PRUNE="${FAIL_PRUNE:-}" \
    SLOW_START_POLLS="${SLOW_START_POLLS:-0}" RUNNING_IMAGE="${RUNNING_IMAGE:-}" \
    PROBE_IN_IMAGE="${PROBE_IN_IMAGE:-}" CONTAINER_LISTEN_SOCKET="${CONTAINER_LISTEN_SOCKET:-}" \
    ${REVISION+REVISION="$REVISION"} NO_DIGEST="${NO_DIGEST:-}" \
    bash "$SCRIPT" "${SHA-$NEW}" </dev/null >"$TMP/stdout" 2>"$TMP/stderr" || STATUS=$?
  ENV_AFTER="$(cat "$INFRA/.env" 2>/dev/null || true)"
  LOG="$(cat "$STATE/log" 2>/dev/null || true)"
  ERR="$(cat "$TMP/stderr")"
  UPS="$(sed -n 's/^up //p' <<<"$LOG" | tr '\n' ' ' | sed 's/ $//')"
}
ok() { [ "$STATUS" = 0 ] || fail "$1: exit $STATUS\n$ERR\n$LOG"; }
refused() { [ "$STATUS" != 0 ] || fail "$1: must fail\n$LOG"; }
ups_are() { [ "$UPS" = "$2" ] || fail "$1: compose up ran '$UPS', expected '$2'\n$LOG"; }

# The release is a 40-hex argument; nothing runs otherwise.
for bad in "" main "${NEW:0:12}" "${NEW}0" ABCDEF1111111111111111111111111111111111 "$NEW;id"; do
  SHA="$bad" run "ZENVORA_ADMIN_TAG=$OLD"$'\n'
  refused "release '$bad'"
  [ -z "$LOG" ] || fail "release '$bad' ran something:\n$LOG"
done

# A healthy release persists its tag, keeps other .env lines, and prunes old images.
run "OTHER=1"$'\n'"ZENVORA_ADMIN_TAG=$OLD"$'\n'; ok healthy
grep -qx OTHER=1 <<<"$ENV_AFTER" || fail "healthy: lost OTHER=1"
grep -qx "ZENVORA_ADMIN_TAG=$NEW_REF" <<<"$ENV_AFTER" || fail "healthy: tag not persisted"
grep -q "$OLD" <<<"$ENV_AFTER" && fail "healthy: the old tag is still in .env"
ups_are healthy "$NEW_REF"
grep -q 'docker image prune' <<<"$LOG" || fail "healthy: no prune"
# The gate already fast-forwarded the checkout: no pull here.
grep -q '^git ' <<<"$LOG" && fail "the deploy must not move the homelab checkout:\n$LOG"
grep -qx 'sudo -n true' <<<"$LOG" || fail "passwordless sudo is checked first"

# An image that ships src/probe.ts is probed inside the container, never over :3100.
PROBE_IN_IMAGE=1 run "ZENVORA_ADMIN_TAG=$OLD"$'\n'; ok "in-container probe"
grep -qx probe <<<"$LOG" || fail "in-container probe: not probed"
grep -qx curl <<<"$LOG" && fail "in-container probe: probed over :3100"

# An image without src/probe.ts is refused when the service sets LISTEN_SOCKET, even though :3100 answers.
CONTAINER_LISTEN_SOCKET=/run/zenvora-admin/http.sock run "ZENVORA_ADMIN_TAG=$OLD"$'\n'; refused "pre-LISTEN_SOCKET image"
grep -qx curl <<<"$LOG" && fail "pre-LISTEN_SOCKET image: probed over :3100"
grep -q 'predates LISTEN_SOCKET support' <<<"$ERR" || fail "pre-LISTEN_SOCKET image: no explanation\n$ERR"

# A failing in-container probe still rolls back.
PROBE_IN_IMAGE=1 BAD_TAGS="$NEW_REF" run "ZENVORA_ADMIN_TAG=$OLD"$'\n'; refused "failing in-container probe"
ups_are "failing in-container probe" "$NEW_REF $OLD"

# Image cleanup is a 48h prune, and its failure never fails a healthy deploy.
FAIL_PRUNE=1 run ""; ok "failed prune"
grep -qx 'docker image prune -af --filter until=48h' <<<"$LOG" || fail "prune is not the 48h prune:\n$LOG"
grep -q 'image cleanup failed' <<<"$ERR" || fail "failed prune: not reported"

# The data directory is created, then handed to the image's non-root uid, before the start.
run ""; ok "data dir"
line_of() { { grep -n "$1" <<<"$LOG" || true; } | head -1 | cut -d: -f1; }
mk="$(line_of "^sudo -n mkdir -p $DATA\$")"
ch="$(line_of "^sudo -n chown -R 1000:1000 $DATA\$")"
up="$(line_of '^up ')"
[ -n "$mk" ] && [ -n "$ch" ] && [ "$mk" -lt "$ch" ] && [ "$ch" -lt "$up" ] || fail "mkdir, then chown, then up:\n$LOG"

# A failed health check restores the previous tag, restarts it, and still fails the job.
BAD_TAGS="$NEW_REF" run "OTHER=1"$'\n'"ZENVORA_ADMIN_TAG=$OLD"$'\n'; refused "unhealthy"
grep -qx OTHER=1 <<<"$ENV_AFTER" || fail "unhealthy: lost OTHER=1"
grep -qx "ZENVORA_ADMIN_TAG=$OLD" <<<"$ENV_AFTER" || fail "unhealthy: previous tag not restored"
grep -q "$NEW" <<<"$ENV_AFTER" && fail "unhealthy: the failed tag is still in .env"
ups_are unhealthy "$NEW_REF $OLD"
grep -q 'docker image prune' <<<"$LOG" && fail "unhealthy: pruned"
grep -q "rolled back to $OLD" <<<"$ERR" || fail "unhealthy: rollback not reported\n$ERR"

# Without a tag in .env, rolls back to the image the running container was using.
BAD_TAGS="$NEW_REF" RUNNING_IMAGE="ghcr.io/zenvoraai/zenvora-admin:$RUNNING" run "OTHER=1"$'\n'; refused "running image"
grep -qx "ZENVORA_ADMIN_TAG=$RUNNING" <<<"$ENV_AFTER" || fail "running image: not restored\n$ENV_AFTER"
ups_are "running image" "$NEW_REF $RUNNING"

# Reports loudly when the rollback is unhealthy too.
BAD_TAGS="$NEW_REF $OLD" run "ZENVORA_ADMIN_TAG=$OLD"$'\n'; refused "unhealthy rollback"
grep -qx "ZENVORA_ADMIN_TAG=$OLD" <<<"$ENV_AFTER" || fail "unhealthy rollback: tag"
grep -q "rollback to $OLD is unhealthy too" <<<"$ERR" || fail "unhealthy rollback: not reported\n$ERR"

# Fails without touching .env or the container when the image cannot be pulled.
FAIL_PULL=1 run "ZENVORA_ADMIN_TAG=$OLD"$'\n'; refused "failed pull"
[ "$ENV_AFTER" = "ZENVORA_ADMIN_TAG=$OLD" ] || fail "failed pull: .env changed: $ENV_AFTER"
ups_are "failed pull" ""

# The pulled image must be this release (review H-1): another commit's label,
# no label or no registry digest stops the deploy before .env, the data
# directory or the container is touched.
for refusal in "REVISION=$OLD" "REVISION=" "NO_DIGEST=1"; do
  case "$refusal" in
    REVISION=*) REVISION="${refusal#REVISION=}" run "ZENVORA_ADMIN_TAG=$OLD"$'\n' ;;
    *) NO_DIGEST=1 run "ZENVORA_ADMIN_TAG=$OLD"$'\n' ;;
  esac
  refused "image $refusal"
  [ "$ENV_AFTER" = "ZENVORA_ADMIN_TAG=$OLD" ] || fail "image $refusal: .env changed: $ENV_AFTER"
  ups_are "image $refusal" ""
  grep -q "sudo -n chown" <<<"$LOG" && fail "image $refusal: the data directory was touched"
  grep -q "is not release $NEW; nothing was changed" <<<"$ERR" || fail "image $refusal: no explanation\n$ERR"
done
# A running container started from a digest-pinned ref is rolled back to that ref.
BAD_TAGS="$NEW_REF" RUNNING_IMAGE="ghcr.io/zenvoraai/zenvora-admin:$OLD@$NEW_DIGEST" run "OTHER=1"$'\n'; refused "running pinned image"
ups_are "running pinned image" "$NEW_REF $OLD@$NEW_DIGEST"

# Keeps polling the health check while a new container starts up.
SLOW_START_POLLS=5 run "ZENVORA_ADMIN_TAG=$OLD"$'\n'; ok "slow start"
ups_are "slow start" "$NEW_REF"
grep -qx "ZENVORA_ADMIN_TAG=$NEW_REF" <<<"$ENV_AFTER" || fail "slow start: tag"

# Fails the job when there is nothing to roll back to.
BAD_TAGS="$NEW_REF" run "OTHER=1"$'\n'; refused "nothing to roll back to"
ups_are "nothing to roll back to" "$NEW_REF"
grep -q 'cannot roll back' <<<"$ERR" || fail "nothing to roll back to: not reported\n$ERR"

# docker compose reads the last assignment of a repeated key: roll back to that one.
BAD_TAGS="$NEW_REF" run "ZENVORA_ADMIN_TAG=$STALE"$'\n'"ZENVORA_ADMIN_TAG=$OLD"$'\n'; refused "repeated key"
ups_are "repeated key" "$NEW_REF $OLD"

echo "PASS: deploy-zenvora-admin takes a 40-hex release, never moves the checkout, persists a healthy tag, rolls an unhealthy one back, prunes only after success"
