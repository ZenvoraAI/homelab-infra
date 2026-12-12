#!/usr/bin/env bash
set -euo pipefail

# Rotates one app's read-only release-provenance key (README "Deploy keys:
# rotate, revoke, recover"). Runs ON THE HOST, as root, from the checkout:
#
#   sudo bash scripts/deploy-key-rotate.sh <app> --dry-run         what the next step would do; changes nothing
#   sudo bash scripts/deploy-key-rotate.sh <app> --apply           step 1: new key beside the old one
#   sudo bash scripts/deploy-key-rotate.sh <app> --confirm-added   step 2: after the CEO added it on GitHub
#
# Step 1 writes /etc/deploy-provenance/<app>_ed25519.new (root 0600) and
# prints its public half and the `gh api` command that registers it read-only.
# The live key is untouched, so deploys keep working while the CEO adds it.
# Step 2 proves a fetch of main with the new key, archives the live key under
# /etc/deploy-provenance/archive/, moves the new key into place (one rename:
# there is no moment without a key), and prints the command that deletes the
# old key on GitHub.
#
# Idempotent: --apply with a pending new key re-prints it instead of making
# another; --confirm-added with nothing pending does nothing. Only public keys
# and fingerprints are ever printed.
#
# Fingerprints and public keys are always derived from the private key
# (ssh-keygen -y), never read from a .pub file: a run interrupted between the
# two renames cannot make a stale .pub name the wrong key.
#
# DEPLOY_PROVENANCE_KEY_DIR and DEPLOY_PROVENANCE_URL are the same test
# overrides deploy-provenance takes, honoured only with
# DEPLOY_KEY_ROTATE_TEST=1 (tests/verify-deploy-key-rotate.sh) and never by a
# copy installed as /usr/local/sbin/deploy-key-rotate (-ef: same file, whatever
# path or link reached it), as in deploy-provenance. sudo resets the
# environment as well.

INSTALLED_PATH=/usr/local/sbin/deploy-key-rotate
KEY_DIR=/etc/deploy-provenance
TEST_URL=""
TEST_MODE=""
if [ "${DEPLOY_KEY_ROTATE_TEST:-}" = 1 ] && ! [ "${BASH_SOURCE[0]}" -ef "$INSTALLED_PATH" ]; then
  KEY_DIR="${DEPLOY_PROVENANCE_KEY_DIR:-$KEY_DIR}"
  TEST_URL="${DEPLOY_PROVENANCE_URL:-}"
  TEST_MODE=1
fi
# Only the ssh command built below may reach GitHub, whoever runs this.
unset GIT_SSH GIT_SSH_COMMAND
FETCH_TIMEOUT_SECONDS=120
SSH_CONNECT_TIMEOUT_SECONDS=15
KEY_TITLE_PREFIX='homelab host release provenance (read-only)'

refuse() { echo "deploy-key-rotate: $*" >&2; exit 1; }
usage() { refuse "usage: deploy-key-rotate.sh <family|zenvora-admin|dayandyou-api|securevault> --dry-run|--apply|--confirm-added"; }

# app -> GitHub repository: the same four as scripts/deploy-provenance.sh
# (tests/verify-deploy-key-rotate.sh checks the two lists match).
repo_for() {
  case "$1" in
    family) echo ZenvoraAI/family-media-api ;;
    zenvora-admin) echo ZenvoraAI/zenvora-admin ;;
    dayandyou-api) echo ZenvoraAI/day-and-you-api ;;
    securevault) echo ZenvoraAI/securevault-framework ;;
    *) refuse "unknown app '$1' (family, zenvora-admin, dayandyou-api, securevault)" ;;
  esac
}

# <private key> -> "type base64 [comment]", from the private key itself.
derived_public() { ssh-keygen -y -f "$1" </dev/null || refuse "cannot read the key $1"; }
public_key() { derived_public "$1" | awk '{print $1, $2}'; }
fingerprint() { public_key "$1" | ssh-keygen -lf - | awk '{print $2}'; }

# Rewrites <key>.pub from <key> (0644, root-owned) when it differs.
write_pub() {
  local key="$1" want
  want="$(public_key "$key") $(derived_public "$key" | awk '{print $3}')"
  want="${want% }"
  [ -f "$key.pub" ] && [ "$(cat "$key.pub")" = "$want" ] && return 0
  printf '%s\n' "$want" >"$key.pub.tmp"
  chmod 0644 "$key.pub.tmp"
  own_root "$key.pub.tmp"
  mv -f "$key.pub.tmp" "$key.pub"
}

# Root-owned in production; a test run as a normal user keeps its own files.
own_root() { if [ "$(id -u)" = 0 ]; then chown root:root "$@"; fi; }

print_add_command() {
  local title
  title="$KEY_TITLE_PREFIX $(date -u +%Y-%m-%d)"
  cat <<EOF
New public key for $APP ($(fingerprint "$NEW")):
$(derived_public "$NEW")

On the laptop (gh logged in as a ZenvoraAI admin), register it read-only:
  gh api repos/$REPO/keys -f title='$title' -f key='$(public_key "$NEW")' -F read_only=true
  gh api repos/$REPO/keys --jq '.[] | select(.title | startswith("homelab host release")) | {id, title, read_only}'
Every listed key must say read_only: true. Then, back on the host:
  sudo bash scripts/deploy-key-rotate.sh $APP --confirm-added
EOF
}

# A read of main with one key, the ssh options deploy-provenance uses. Nothing
# is written: ls-remote needs no mirror.
test_fetch() {
  local key="$1" known_hosts="$KEY_DIR/known_hosts" url ssh_cmd
  url="${TEST_URL:-git@github.com:$REPO.git}"
  [ -n "$TEST_URL" ] || [ -f "$known_hosts" ] || refuse "no pinned github.com host keys at $known_hosts"
  printf -v ssh_cmd 'ssh -F /dev/null -i %q -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=%q -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=%d' \
    "$key" "$known_hosts" "$SSH_CONNECT_TIMEOUT_SECONDS"
  GIT_TERMINAL_PROMPT=0 timeout "$FETCH_TIMEOUT_SECONDS" \
    git -c core.sshCommand="$ssh_cmd" ls-remote --exit-code "$url" refs/heads/main >/dev/null
}

cmd_dry_run() {
  echo "deploy-key-rotate: dry run for $APP ($REPO); nothing is changed"
  echo "live key: $LIVE ($(fingerprint "$LIVE"))"
  if [ -f "$NEW" ]; then
    echo "pending new key: $NEW ($(fingerprint "$NEW"))"
    echo "--confirm-added would test a fetch of $REPO main with it, archive the live key under $ARCHIVE_DIR/ and"
    echo "remove from GitHub: $(public_key "$LIVE") ($(fingerprint "$LIVE"))"
  else
    echo "--apply would generate $NEW (ed25519, root 0600) and print the gh api command that adds it read-only"
    echo "after --confirm-added it would remove from GitHub: $(public_key "$LIVE") ($(fingerprint "$LIVE"))"
  fi
}

cmd_apply() {
  if [ -f "$NEW" ]; then
    echo "deploy-key-rotate: $NEW already exists (a rotation is pending); not generating another"
  else
    # -q: ssh-keygen prints nothing, the private half never reaches the terminal.
    (umask 077 && ssh-keygen -q -t ed25519 -N '' -C "homelab-provenance-$APP-$(date -u +%Y%m%d)" -f "$NEW" </dev/null) \
      || refuse "ssh-keygen failed for $NEW"
    chmod 0600 "$NEW"
    chmod 0644 "$NEW.pub"
    own_root "$NEW" "$NEW.pub"
  fi
  print_add_command
}

cmd_confirm_added() {
  if [ ! -f "$NEW" ]; then
    # A run cut off after the key rename leaves only .pub files to tidy.
    rm -f "$NEW.pub"
    write_pub "$LIVE"
    echo "deploy-key-rotate: no pending key for $APP ($NEW); nothing to confirm"
    return 0
  fi
  test_fetch "$NEW" \
    || refuse "a fetch of $REPO main with the new key failed; is it added as a deploy key of $REPO? The live key is unchanged."
  local old_public old_fp stamp
  old_public="$(public_key "$LIVE")"
  old_fp="$(fingerprint "$LIVE")"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  (umask 077 && mkdir -p "$ARCHIVE_DIR")
  own_root "$ARCHIVE_DIR"
  cp -p "$LIVE" "$ARCHIVE_DIR/${APP}_ed25519.$stamp"
  derived_public "$LIVE" >"$ARCHIVE_DIR/${APP}_ed25519.$stamp.pub"
  # rename(2) replaces the live file in one step: a deploy running now reads
  # either the old key or the new one, both still on GitHub.
  mv -f "$NEW" "$LIVE"
  write_pub "$LIVE"
  rm -f "$NEW.pub"
  echo "deploy-key-rotate: $APP now uses $(fingerprint "$LIVE"); old key archived as $ARCHIVE_DIR/${APP}_ed25519.$stamp"
  cat <<EOF
On the laptop, delete the old key ($old_fp) from GitHub:
  id=\$(gh api repos/$REPO/keys --jq '.[] | select(.key == "$old_public") | .id')
  echo "\$id"   # exactly one id
  gh api -X DELETE "repos/$REPO/keys/\$id"
Then on the host: sudo -n /usr/local/sbin/deploy-provenance fetch $APP
EOF
}

[ "$#" -eq 2 ] || usage
APP="$1"
MODE="$2"
REPO="$(repo_for "$APP")"
case "$MODE" in --dry-run|--apply|--confirm-added) ;; *) usage ;; esac
if [ -z "$TEST_MODE" ] && [ "$(id -u)" != 0 ]; then
  refuse "run as root (sudo): the keys are root 0600"
fi
LIVE="$KEY_DIR/${APP}_ed25519"
NEW="$LIVE.new"
ARCHIVE_DIR="$KEY_DIR/archive"
[ -f "$LIVE" ] \
  || refuse "no live key for $APP at $LIVE; first-time setup is README \"Setting up the mirrors and deploy keys\""

case "$MODE" in
  --dry-run) cmd_dry_run ;;
  --apply) cmd_apply ;;
  --confirm-added) cmd_confirm_added ;;
esac
