#!/usr/bin/env bash
set -euo pipefail

# Behavioural test for scripts/dayandyou-deploy-gate.sh, the forced command of
# the Day and You API deploy key, against real git repositories. The key must be
# able to run exactly two commands (one per environment), and only with the
# homelab-infra commit the deploy was approved for -- which must still be the
# tip of origin/main.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GATE="$ROOT/scripts/dayandyou-deploy-gate.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }

REL=1111111111111111111111111111111111111111
BIN="$TMP/bin"; mkdir -p "$BIN"
# flock is util-linux (the host has it; macOS does not).
printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/flock"
# setsid too (util-linux): here it only has to run the command.
printf '#!/usr/bin/env bash\nexec "$@"\n' >"$BIN/setsid"
# tail: the gate's log stream must not hold the lock (fd 9) and must end with
# the deploy (--pid), so a dead gate cannot keep the lock. The stub records both
# for the stream (-f) only; BSD tail (macOS) has no --pid, so there it is
# dropped before the real tail runs.
cat >"$BIN/tail" <<'STUB'
#!/usr/bin/env bash
args=(); follow=""
for a in "$@"; do
  case "$a" in
    -f) follow=1; args+=("$a") ;;
    --pid=*) echo "tail $a" >>"$TAIL_LOG"; /usr/bin/tail "--pid=$$" -n 0 /dev/null 2>/dev/null && args+=("$a") ;;
    *) args+=("$a") ;;
  esac
done
if [ -n "$follow" ]; then
  if [ -e /dev/fd/9 ]; then echo "tail fd9 open" >>"$TAIL_LOG"; else echo "tail fd9 closed" >>"$TAIL_LOG"; fi
fi
exec /usr/bin/tail "${args[@]}"
STUB
chmod +x "$BIN/flock" "$BIN/setsid" "$BIN/tail"

g() { git -c user.email=t@example.invalid -c user.name=t -c init.defaultBranch=main "$@"; }
g init -q --bare "$TMP/origin.git"
g clone -q "$TMP/origin.git" "$TMP/seed" 2>/dev/null
mkdir -p "$TMP/seed/scripts"
# The deploy script the gate hands over to: records what it was given and from which commit.
cat >"$TMP/seed/scripts/deploy-dayandyou-api.sh" <<'STUB'
echo "deployed $1 $2 from $(git rev-parse HEAD)" >"$GATE_OUT"
STUB
g -C "$TMP/seed" add -A && g -C "$TMP/seed" commit -qm one && g -C "$TMP/seed" push -q origin main
g clone -q "$TMP/origin.git" "$TMP/host"
advance() {  # a new commit on origin/main, printed
  echo "$1" >"$TMP/seed/f" && g -C "$TMP/seed" add -A && g -C "$TMP/seed" commit -qm "$1" && g -C "$TMP/seed" push -q origin main
  g -C "$TMP/seed" rev-parse HEAD
}
run_gate() { # command [key environment; default: the one the command names]
  rm -f "$TMP/out" "$TMP/tail.log"
  local key_env="${2-}"
  [ "$#" -ge 2 ] || case "$1" in deploy-dayandyou-api-staging*) key_env=staging ;; *) key_env=production ;; esac
  env PATH="$BIN:$PATH" SSH_ORIGINAL_COMMAND="$1" DAYANDYOU_GATE_REPO="$TMP/host" \
    DAYANDYOU_GATE_LOCK="$TMP/lock" DAYANDYOU_GATE_LOG_DIR="$TMP/logs" GATE_OUT="$TMP/out" TAIL_LOG="$TMP/tail.log" bash "$GATE" ${key_env:+"$key_env"} 2>&1
}

TIP="$(advance two)"

# 1. Anything but the one command shape is refused, and nothing runs.
for cmd in "" "bash" "deploy-dayandyou-api $REL" "deploy-dayandyou-api $REL $TIP extra" \
  "deploy-dayandyou-api main $TIP" "deploy-dayandyou-api $REL ${TIP:0:12}" \
  "deploy-dayandyou-api $REL;id $TIP" "deploy-dayandyou-api ABCDEF1111111111111111111111111111111111 $TIP" \
  "other-command $REL $TIP" "deploy-dayandyou-api \$(id) $TIP" \
  "deploy-dayandyou-api $REL $TIP"$'\n'"id" "deploy-dayandyou-api $REL $TIP"$'\r' \
  "deploy-dayandyou-api-prod $REL $TIP" "deploy-dayandyou-api-production $REL $TIP" \
  "deploy-dayandyou-api staging $REL $TIP" "deploy-dayandyou-api-staging $REL" \
  "deploy-dayandyou-api-staging main $TIP" "deploy-dayandyou-api-staging $REL $TIP extra"; do
  if OUT="$(run_gate "$cmd")"; then fail "refused nothing for '$cmd':\n$OUT"; fi
  [ ! -e "$TMP/out" ] || fail "'$cmd' reached the deploy"
done

# 2. An approved commit that is no longer main's tip is refused.
OLD="$TIP"; TIP="$(advance three)"
if OUT="$(run_gate "deploy-dayandyou-api $REL $OLD")"; then fail "a stale homelab sha must be refused:\n$OUT"; fi
grep -q 'approved for' <<<"$OUT" || fail "expected the approved-for explanation, got:\n$OUT"
[ ! -e "$TMP/out" ] || fail "a stale approval reached the deploy"

# 3. The approved tip: the checkout fast-forwards to it and the deploy runs from it.
# A key is bound to one environment: the staging key cannot send the production command, and
# a key without a bound environment runs nothing.
if OUT="$(run_gate "deploy-dayandyou-api $REL $TIP" staging)"; then fail "the staging key deployed production:\n$OUT"; fi
if OUT="$(run_gate "deploy-dayandyou-api-staging $REL $TIP" "")"; then fail "an unbound key deployed:\n$OUT"; fi
[ ! -e "$TMP/out" ] || fail "a refused key ran the deploy"
OUT="$(run_gate "deploy-dayandyou-api $REL $TIP")" || fail "the approved tip was refused:\n$OUT"
[ "$(cat "$TMP/out")" = "deployed production $REL from $TIP" ] || fail "unexpected hand-over: $(cat "$TMP/out")"
grep -q 'deploy exited 0' <<<"$OUT" || fail "the gate did not report the deploy's exit:\n$OUT"
ls "$TMP"/logs/*.log >/dev/null 2>&1 || fail "the deploy's log was not kept"
if ! grep -qx 'tail fd9 closed' "$TMP/tail.log" || grep -q 'fd9 open' "$TMP/tail.log"; then
  fail "the log stream must not hold the lock (fd 9):\n$(cat "$TMP/tail.log")"
fi
grep -Eqx 'tail --pid=[0-9]+' "$TMP/tail.log" || fail "the log stream must end with the deploy (--pid):\n$(cat "$TMP/tail.log")"

# 3a. The staging command word is the only way to name staging.
TIP="$(advance three-a)"
OUT="$(run_gate "deploy-dayandyou-api-staging $REL $TIP")" || fail "the approved staging deploy was refused:\n$OUT"
[ "$(cat "$TMP/out")" = "deployed staging $REL from $TIP" ] || fail "unexpected staging hand-over: $(cat "$TMP/out")"
ls "$TMP"/logs/*-staging-111111111111.log >/dev/null 2>&1 || fail "the staging log is not named for its environment"

# 3b. The deploy's exit code and output reach the client.
TIP="$(advance three-b)"
cat >"$TMP/seed/scripts/deploy-dayandyou-api.sh" <<'STUB'
echo "deploy says hello"; exit 7
STUB
g -C "$TMP/seed" add -A && g -C "$TMP/seed" commit -qm fail7 && g -C "$TMP/seed" push -q origin main
TIP="$(g -C "$TMP/seed" rev-parse HEAD)"
if OUT="$(run_gate "deploy-dayandyou-api $REL $TIP")"; then fail "a failing deploy must fail the gate"; fi
grep -q 'deploy says hello' <<<"$OUT" || fail "the deploy's output was not streamed:\n$OUT"
grep -q 'deploy exited 7' <<<"$OUT" || fail "the exit code was lost:\n$OUT"

# 4. A checkout with local changes to tracked files is refused.
TIP="$(advance four)"
echo tampered >>"$TMP/host/scripts/deploy-dayandyou-api.sh"
if OUT="$(run_gate "deploy-dayandyou-api $REL $TIP")"; then fail "a dirty checkout must be refused:\n$OUT"; fi
[ ! -e "$TMP/out" ] || fail "a dirty checkout reached the deploy"
g -C "$TMP/host" checkout -q -- scripts/deploy-dayandyou-api.sh

# 5. A checkout off main is refused.
g -C "$TMP/host" checkout -q -b elsewhere
if OUT="$(run_gate "deploy-dayandyou-api $REL $TIP")"; then fail "a checkout off main must be refused:\n$OUT"; fi
[ ! -e "$TMP/out" ] || fail "a checkout off main reached the deploy"

echo "PASS: dayandyou-deploy-gate runs only 'deploy-dayandyou-api[-staging] <sha> <sha>', only from the approved tip of homelab main"
