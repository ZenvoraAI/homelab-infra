#!/usr/bin/env bash
set -euo pipefail

# Behavioural test for scripts/deploy-provenance.sh against real git
# repositories: a local "GitHub" repository with main, a feat/ branch and an
# unmerged commit stands in for the app repo; the mirror is a real bare
# repository the script creates and fetches into. Only the transport differs
# (a path instead of git@github.com, so no ssh and no key).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/deploy-provenance.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }

BIN="$TMP/bin"; mkdir -p "$BIN"
# timeout is coreutils (the host and CI have it; macOS does not): only the command has to run.
if ! command -v timeout >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' >"$BIN/timeout"; chmod +x "$BIN/timeout"
fi

g() { git -c user.email=t@example.invalid -c user.name=t -c init.defaultBranch=main "$@"; }
g init -q "$TMP/github"
commit() { echo "$1" >"$TMP/github/f" && g -C "$TMP/github" add -A && g -C "$TMP/github" commit -qm "$1" && g -C "$TMP/github" rev-parse HEAD; }
OLD_MAIN="$(commit one)"
MAIN="$(commit two)"
g -C "$TMP/github" checkout -q -b feat/x
FEAT="$(commit feature)"
g -C "$TMP/github" checkout -q main
NEVER=0000000000000000000000000000000000000001

run() {  # run <args...>: STATUS and OUT
  STATUS=0
  OUT="$(env PATH="$BIN:$PATH" DEPLOY_PROVENANCE_DIR="$TMP/mirrors" DEPLOY_PROVENANCE_KEY_DIR="$TMP/keys" \
    DEPLOY_PROVENANCE_URL="${URL-$TMP/github}" bash "$SCRIPT" "$@" 2>&1)" || STATUS=$?
}
ok() { [ "$STATUS" = 0 ] || fail "$1: exit $STATUS\n$OUT"; }
refused() { [ "$STATUS" != 0 ] || fail "$1: must be refused\n$OUT"; grep -q "${2:-.}" <<<"$OUT" || fail "$1: expected /$2/ in:\n$OUT"; }

# Usage and app allow-list: nothing outside the four apps, no free-form sha.
for args in "" "fetch" "fetch other" "fetch family extra" "check family" "check family main" \
  "check family ${MAIN:0:12}" "check family ${MAIN}0" "check ../family $MAIN" "push family"; do
  # shellcheck disable=SC2086 # split on purpose: each case is an argv
  run $args; refused "arguments '$args'"
done
[ ! -e "$TMP/mirrors" ] || fail "a refused call created a mirror"

# Before any fetch there is no mirror: check refuses.
mkdir -p "$TMP/mirrors"
run check family "$MAIN"; refused "check before fetch" 'no mirror'

# A main commit passes; so does an older one (downgrade stays possible).
run fetch family; ok "fetch"
[ -z "$OUT" ] || fail "fetch must be quiet:\n$OUT"
[ "$(git --git-dir="$TMP/mirrors/family.git" rev-parse refs/heads/main)" = "$MAIN" ] || fail "the mirror's main is not GitHub's main"
run check family "$MAIN"; ok "main tip"
grep -q "is on ZenvoraAI/family-media-api main" <<<"$OUT" || fail "main tip: no confirmation:\n$OUT"
run check family "$OLD_MAIN"; ok "an older main commit"

# A commit that is only on a branch, or nowhere, is refused for production.
run check family "$FEAT"; refused "a feat/ commit" "(not on main)"
run check family "$NEVER"; refused "an unknown commit" 'not a commit of'
# Even when its objects are in the mirror (fetched for staging), a branch commit is not main.
run fetch-branches dayandyou-api; ok "fetch-branches"
run check dayandyou-api "$FEAT"; refused "a feat/ commit present in the mirror" 'not on ZenvoraAI/day-and-you-api main'
run check dayandyou-api "$MAIN"; ok "dayandyou-api main"
# SecureVault: ZenvoraAI/securevault-framework, main only.
run fetch securevault; ok "securevault fetch"
run check securevault "$MAIN"; ok "securevault main"
grep -q "is on ZenvoraAI/securevault-framework main" <<<"$OUT" || fail "securevault: wrong repository:\n$OUT"
run check securevault "$FEAT"; refused "a securevault feat/ commit" 'not a commit of ZenvoraAI/securevault-framework'
run fetch-branches securevault; refused "fetch-branches for securevault" 'deploys main only'

# Staging: any branch's commit passes; an unknown or deleted-branch commit does not.
run check-branch dayandyou-api "$FEAT"; ok "staging feat/ commit"
grep -q 'branch feat/x' <<<"$OUT" || fail "staging: the branch is not named:\n$OUT"
run check-branch dayandyou-api "$MAIN"; ok "staging main commit"
run check-branch dayandyou-api "$NEVER"; refused "staging unknown commit" 'not a commit of'
g -C "$TMP/github" branch -q -D feat/x
run fetch-branches dayandyou-api; ok "fetch-branches after a branch deletion"
run check-branch dayandyou-api "$FEAT"; refused "a deleted branch's commit" 'on no branch'
# Branch checks are Day and You staging only.
run fetch-branches family; refused "fetch-branches for a main-only app" 'deploys main only'
run check-branch family "$MAIN"; refused "check-branch for a main-only app" 'deploys main only'

# main moves on: the next fetch follows it.
NEW_MAIN="$(commit three)"
run check family "$NEW_MAIN"; refused "a commit not fetched yet" 'not a commit of'
run fetch family; ok "second fetch"
run check family "$NEW_MAIN"; ok "the new main tip"

# Review M-A: a commit merged in from a side branch is an ancestor of main but
# was never main itself (not on the first-parent chain): refused. The merge
# commit, made on main, passes, and so do older first-parent commits.
g -C "$TMP/github" checkout -q -b side
SIDE="$(commit side)"
g -C "$TMP/github" checkout -q main
g -C "$TMP/github" merge -q --no-ff -m "merge side" side
MERGE="$(g -C "$TMP/github" rev-parse HEAD)"
run fetch family; ok "fetch after a merge"
git --git-dir="$TMP/mirrors/family.git" merge-base --is-ancestor "$SIDE" "$MERGE" || fail "fixture: the side commit must be an ancestor of main"
run check family "$SIDE"; refused "a side-branch commit merged into main" 'never main itself (not on main.s first-parent chain)'
run check family "$MERGE"; ok "the merge commit on main"
run check family "$NEW_MAIN"; ok "the first-parent commit before the merge"
run check family "$OLD_MAIN"; ok "an older first-parent commit"

# A long main (securevault-framework has ~2700 first-parent commits): the
# release near the tip is found before rev-list has written everything, and
# the cut-off rev-list must not turn a pass into a refusal; the root passes too.
LONG_COMMITS=3000
g init -q --bare "$TMP/long.git"
{
  for ((i = 1; i <= LONG_COMMITS; i++)); do
    printf 'commit refs/heads/main\ncommitter t <t@example.invalid> %d +0000\ndata 2\nc\n\n' "$((1700000000 + i))"
  done
} | git --git-dir="$TMP/long.git" fast-import --quiet
URL="$TMP/long.git" run fetch zenvora-admin; ok "fetch a long main"
LONG_TIP="$(git --git-dir="$TMP/long.git" rev-parse main)"
LONG_ROOT="$(git --git-dir="$TMP/long.git" rev-list --max-parents=0 main)"
run check zenvora-admin "$LONG_TIP"; ok "the tip of a long main"
run check zenvora-admin "$LONG_ROOT"; ok "the root of a long main"

# A fetch failure fails closed, and names neither a key nor a mirror it trusted.
URL="$TMP/does-not-exist" run fetch family; refused "an unreachable repository" 'failed or timed out; refusing to deploy on a stale mirror'
# A rewritten main (force push) is not followed: the fetch fails instead.
g -C "$TMP/github" reset -q --hard "$OLD_MAIN"
REWRITTEN="$(commit rewritten)"
run fetch family; refused "a force-pushed main" 'failed or timed out'
run check family "$REWRITTEN"; refused "the rewritten main's commit" 'not on ZenvoraAI/family-media-api main'

# Without the test URL, the real transport needs this app's key and the pinned host keys.
URL="" run fetch zenvora-admin; refused "no deploy key" "no deploy key for zenvora-admin at $TMP/keys/zenvora-admin_ed25519"
mkdir -p "$TMP/keys"; : >"$TMP/keys/zenvora-admin_ed25519"
URL="" run fetch zenvora-admin; refused "no pinned host keys" 'no pinned github.com host keys'

# Review L-A: the ssh command of the real transport. A fake ssh records its
# argv (one per line) and fails, so nothing leaves this machine; a
# GIT_SSH_COMMAND in the caller's environment must not replace it.
: >"$TMP/keys/known_hosts"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"$SSH_ARGS"\nexit 255\n' >"$BIN/ssh"; chmod +x "$BIN/ssh"
export SSH_ARGS="$TMP/ssh-args"
GIT_SSH_COMMAND="$BIN/never" URL="" run fetch zenvora-admin; refused "the fake ssh fails the fetch" 'failed or timed out'
[ -s "$SSH_ARGS" ] || fail "the fetch did not run ssh from PATH (core.sshCommand overridden?):\n$OUT"
has_args() {  # has_args <arg>...: the args appear in this order, adjacent
  local want="$*" i n line got=(); n=$#
  while IFS= read -r line; do got+=("$line"); done <"$SSH_ARGS"
  for ((i = 0; i + n <= ${#got[@]}; i++)); do
    [ "${got[*]:i:n}" = "$want" ] && return 0
  done
  return 1
}
for opt in StrictHostKeyChecking=yes IdentitiesOnly=yes IdentityAgent=none BatchMode=yes \
  "UserKnownHostsFile=$TMP/keys/known_hosts" GlobalKnownHostsFile=/dev/null; do
  has_args -o "$opt" || fail "ssh lacks -o $opt:\n$(cat "$SSH_ARGS")"
done
has_args -F /dev/null || fail "ssh lacks -F /dev/null:\n$(cat "$SSH_ARGS")"
has_args -i "$TMP/keys/zenvora-admin_ed25519" || fail "ssh lacks this app's key:\n$(cat "$SSH_ARGS")"
grep -qx 'git@github.com' "$SSH_ARGS" || fail "ssh does not go to git@github.com:\n$(cat "$SSH_ARGS")"
# The installed known_hosts path is the default the test overrides above.
grep -q '^KEY_DIR=/etc/deploy-provenance$' "$SCRIPT" || fail "the installed key directory is not /etc/deploy-provenance"

# Review L-B: the installed copy ignores the DEPLOY_PROVENANCE_* overrides.
# /usr/local/sbin, /opt and /etc cannot be written here, so a stand-in copy
# whose only changes are the installed path and the two default directories
# (all three moved under $INST) plays the installed copy; it is reached by its
# own path, by other spellings of it and by a symlink (-ef compares files).
INST="$TMP/installed"; mkdir -p "$INST/sbin" "$INST/keys" "$INST/mirrors"
: >"$INST/keys/family_ed25519"; : >"$INST/keys/known_hosts"
sed -e "s|^INSTALLED_PATH=/usr/local/sbin/deploy-provenance\$|INSTALLED_PATH=$INST/sbin/deploy-provenance|" \
  -e "s|^BASE_DIR=/opt/deploy-provenance\$|BASE_DIR=$INST/mirrors|" \
  -e "s|^KEY_DIR=/etc/deploy-provenance\$|KEY_DIR=$INST/keys|" "$SCRIPT" >"$INST/sbin/deploy-provenance"
[ "$(diff "$SCRIPT" "$INST/sbin/deploy-provenance" | grep -c '^>')" = 3 ] || fail "the stand-in must differ in exactly the three installed defaults"
ln -s "$INST/sbin/deploy-provenance" "$TMP/link"
run_as() {  # run_as <path> <args...>: the overrides set, as the file at <path>
  local path="$1"; shift
  STATUS=0
  OUT="$(env PATH="$BIN:$PATH" DEPLOY_PROVENANCE_DIR="$TMP/mirrors" DEPLOY_PROVENANCE_KEY_DIR="$TMP/keys" \
    DEPLOY_PROVENANCE_URL="$TMP/github" bash "$path" "$@" 2>&1)" || STATUS=$?
}
before="$(git --git-dir="$TMP/mirrors/family.git" rev-parse refs/heads/main)"
for path in "$INST/sbin/deploy-provenance" "$INST/sbin//deploy-provenance" "$INST/sbin/../sbin/deploy-provenance" "$TMP/link"; do
  rm -rf "$INST/mirrors/family.git" "$SSH_ARGS"
  run_as "$path" check family "$MERGE"; refused "installed copy ($path): check" "no mirror at $INST/mirrors/family.git"
  run_as "$path" fetch family; refused "installed copy ($path): fetch" 'failed or timed out'
  [ -s "$SSH_ARGS" ] || fail "installed copy ($path): the fetch did not go over ssh (URL override honoured?):\n$OUT"
  grep -qx 'git@github.com' "$SSH_ARGS" || fail "installed copy ($path): ssh not to github.com:\n$(cat "$SSH_ARGS")"
  has_args -i "$INST/keys/family_ed25519" || fail "installed copy ($path): not its own key:\n$(cat "$SSH_ARGS")"
  has_args -o "UserKnownHostsFile=$INST/keys/known_hosts" || fail "installed copy ($path): not its own known_hosts:\n$(cat "$SSH_ARGS")"
done
[ "$(git --git-dir="$TMP/mirrors/family.git" rev-parse refs/heads/main)" = "$before" ] || fail "the installed copy wrote to the override mirror"
# The same file, copied anywhere else, honours them (the tests above rely on that).
cp "$INST/sbin/deploy-provenance" "$TMP/elsewhere.sh"
run_as "$TMP/elsewhere.sh" check family "$MERGE"; ok "a non-installed copy honours the overrides"

echo "PASS: deploy-provenance passes main and older first-parent main commits, refuses side-branch, branch-only and unknown commits for production, passes any branch's commit for Day and You staging only, fails closed on a failed fetch or a rewritten main, fetches only with the pinned ssh options, and its installed copy ignores the test overrides"
