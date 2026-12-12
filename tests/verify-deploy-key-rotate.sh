#!/usr/bin/env bash
set -euo pipefail

# Behavioural test for scripts/deploy-key-rotate.sh against a temporary key
# directory and a local stand-in for the app's GitHub repository
# (tests/lib/provenance-fixture.sh). Real ssh-keygen; the test fetch goes to a
# path, so no ssh and no network. Proves: a dry run changes nothing and names
# the key it would retire, unknown apps are refused, the two steps are
# idempotent, a failed test fetch leaves the live key alone, and no private
# key ever reaches the output.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/deploy-key-rotate.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %b\n' "$*" >&2; exit 1; }

BIN="$TMP/bin"; mkdir -p "$BIN"
g() { git -c user.email=t@example.invalid -c user.name=t -c init.defaultBranch=main "$@"; }
# shellcheck source=tests/lib/provenance-fixture.sh
. "$ROOT/tests/lib/provenance-fixture.sh"
provenance_fixture
KEYS="$DEPLOY_PROVENANCE_KEY_DIR"
REPO_URL="$DEPLOY_PROVENANCE_URL"
mkdir -p "$KEYS"

ALL_OUT="$TMP/all-output"; : >"$ALL_OUT"
run() {  # run <args...>: STATUS and OUT; every output is kept for the private-key check
  STATUS=0
  OUT="$(env PATH="$BIN:$PATH" bash "$SCRIPT" "$@" 2>&1)" || STATUS=$?
  printf '%s\n' "$OUT" >>"$ALL_OUT"
}
ok() { [ "$STATUS" = 0 ] || fail "$1: exit $STATUS\n$OUT"; }
refused() { [ "$STATUS" != 0 ] || fail "$1: must be refused\n$OUT"; grep -q -- "${2:-.}" <<<"$OUT" || fail "$1: expected /$2/ in:\n$OUT"; }
has() { grep -qF -- "$2" <<<"$OUT" || fail "$1: expected '$2' in:\n$OUT"; }
snapshot() { (cd "$KEYS" && find . -type f | LC_ALL=C sort | while read -r f; do printf '%s %s ' "$(ls -l "$f" | cut -c1-10)" "$f"; cksum <"$f"; done); }
fp() { ssh-keygen -lf "$1" | awk '{print $2}'; }

# The live key, as the README setup made it.
ssh-keygen -q -t ed25519 -N '' -C homelab-provenance-family -f "$KEYS/family_ed25519" </dev/null
cp "$KEYS/family_ed25519" "$TMP/old-private"
OLD_FP="$(fp "$KEYS/family_ed25519.pub")"
OLD_PUBLIC="$(awk '{print $1, $2}' "$KEYS/family_ed25519.pub")"

# The app -> repository list is deploy-provenance's, entry for entry.
mapping() { grep -E '^    [a-z-]+\) echo ZenvoraAI/' "$1"; }
diff <(mapping "$ROOT/scripts/deploy-provenance.sh") <(mapping "$SCRIPT") >/dev/null \
  || fail "the app -> repository list differs from scripts/deploy-provenance.sh"

# Unknown apps and bad arguments are refused before anything is touched.
BEFORE="$(snapshot)"
for args in "" "family" "other --dry-run" "../family --dry-run" "family_ed25519 --apply" "FAMILY --apply" \
  "family --rotate" "family --dry-run extra" "--dry-run family"; do
  # shellcheck disable=SC2086 # split on purpose: each case is an argv
  run $args; refused "arguments '$args'"
done
run other --apply; refused "an unknown app" "unknown app 'other'"
[ "$(snapshot)" = "$BEFORE" ] || fail "a refused call changed the key directory"
# An app without a live key: rotation is not first-time setup.
run zenvora-admin --apply; refused "no live key" 'no live key for zenvora-admin'
[ ! -e "$KEYS/zenvora-admin_ed25519.new" ] || fail "a refused --apply generated a key"
# Without the test override it must run as root.
if [ "$(id -u)" != 0 ]; then
  STATUS=0; OUT="$(env -u DEPLOY_PROVENANCE_KEY_DIR bash "$SCRIPT" family --dry-run 2>&1)" || STATUS=$?
  refused "not root" 'run as root'
fi

# Dry run, nothing pending: changes nothing, names the key it would retire.
run family --dry-run; ok "dry run"
[ "$(snapshot)" = "$BEFORE" ] || fail "--dry-run changed the key directory"
has "dry run" "$OLD_FP"
has "dry run" "would generate $KEYS/family_ed25519.new"

# Step 1: a new key beside the old one, root-only, and the gh command to add it read-only.
run family --apply; ok "apply"
[ -f "$KEYS/family_ed25519.new" ] && [ -f "$KEYS/family_ed25519.new.pub" ] || fail "--apply made no new key"
[ "$(ls -l "$KEYS/family_ed25519.new" | cut -c1-10)" = "-rw-------" ] || fail "the new private key is not 0600"
cmp -s "$TMP/old-private" "$KEYS/family_ed25519" || fail "--apply touched the live key"
NEW_FP="$(fp "$KEYS/family_ed25519.new.pub")"
NEW_PUBLIC="$(awk '{print $1, $2}' "$KEYS/family_ed25519.new.pub")"
has "apply" "$NEW_FP"
has "apply" "gh api repos/ZenvoraAI/family-media-api/keys -f title='homelab host release provenance (read-only)"
has "apply" "-f key='$NEW_PUBLIC' -F read_only=true"
cp "$KEYS/family_ed25519.new" "$TMP/new-private"

# Idempotent: a second --apply keeps the pending key and prints it again.
run family --apply; ok "apply again"
has "apply again" "already exists"
cmp -s "$TMP/new-private" "$KEYS/family_ed25519.new" || fail "a second --apply replaced the pending key"
has "apply again" "$NEW_PUBLIC"

# Dry run with a rotation pending: still nothing changes.
BEFORE="$(snapshot)"
run family --dry-run; ok "dry run, pending"
[ "$(snapshot)" = "$BEFORE" ] || fail "--dry-run (pending) changed the key directory"
has "dry run, pending" "$NEW_FP"
has "dry run, pending" "remove from GitHub: $OLD_PUBLIC ($OLD_FP)"

# Step 2 with a fetch that fails (key not added yet): refused, nothing swapped.
DEPLOY_PROVENANCE_URL="$TMP/no-such-repo" run family --confirm-added
refused "confirm before the key works" 'fetch of ZenvoraAI/family-media-api main with the new key failed'
[ "$(snapshot)" = "$BEFORE" ] || fail "a failed --confirm-added changed the key directory"

# Step 2: fetch works, old key archived, new key live, delete command for the old one.
DEPLOY_PROVENANCE_URL="$REPO_URL" run family --confirm-added; ok "confirm-added"
cmp -s "$TMP/new-private" "$KEYS/family_ed25519" || fail "the new key is not live"
[ "$(fp "$KEYS/family_ed25519.pub")" = "$NEW_FP" ] || fail "the live .pub is not the new key's"
[ ! -e "$KEYS/family_ed25519.new" ] && [ ! -e "$KEYS/family_ed25519.new.pub" ] || fail "the pending key was left behind"
archived="$(find "$KEYS/archive" -type f -name 'family_ed25519.*' ! -name '*.pub')"
[ "$(printf '%s\n' "$archived" | grep -c .)" = 1 ] || fail "expected one archived key, got:\n$archived"
cmp -s "$TMP/old-private" "$archived" || fail "the archived key is not the old one"
[ "$(ls -l "$archived" | cut -c1-10)" = "-rw-------" ] || fail "the archived private key is not 0600"
has "confirm-added" "select(.key == \"$OLD_PUBLIC\")"
has "confirm-added" 'gh api -X DELETE "repos/ZenvoraAI/family-media-api/keys/$id"'

# Idempotent: nothing pending, nothing done.
BEFORE="$(snapshot)"
run family --confirm-added; ok "confirm-added again"
has "confirm-added again" "nothing to confirm"
[ "$(snapshot)" = "$BEFORE" ] || fail "a second --confirm-added changed the key directory"

# No private key in any output: no PEM armour, no line of either private key's body.
! grep -q 'PRIVATE KEY' "$ALL_OUT" || fail "a private key header reached the output"
for key in "$TMP/old-private" "$TMP/new-private"; do
  grep -v -- '-----' "$key" >"$TMP/body"
  ! grep -qF -f "$TMP/body" "$ALL_OUT" || fail "private key material from $key reached the output"
done

echo "verify-deploy-key-rotate: ok"
