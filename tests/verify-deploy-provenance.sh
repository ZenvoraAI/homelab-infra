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

echo "PASS: deploy-provenance passes main and older main commits, refuses branch-only and unknown commits for production, passes any branch's commit for Day and You staging only, and fails closed on a failed fetch or a rewritten main"
