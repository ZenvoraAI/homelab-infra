#!/usr/bin/env bash
set -euo pipefail

# Where a release may come from (review H-1, README "Release provenance").
# The deploy gates only see a 40-hex release sha; without this, whoever holds
# a deploy key could deploy any tag in GHCR -- an image built from a feature
# branch, or one pushed by anyone with write access to the app repository.
# The gates run this, as root, before they hand over to a deploy:
#
#   deploy-provenance fetch <app>                 main only, into the app's mirror
#   deploy-provenance check <app> <sha>           exit 0 only if <sha> is main or an ancestor of it
#   deploy-provenance fetch-branches <app>        every branch (staging apps only)
#   deploy-provenance check-branch <app> <sha>    exit 0 only if some branch contains <sha>
#
# Each app has a bare mirror, /opt/deploy-provenance/<app>.git, fetched over
# SSH with that repository's own read-only GitHub deploy key,
# /etc/deploy-provenance/<app>_ed25519 (root 0600), against github.com's
# pinned host keys in /etc/deploy-provenance/known_hosts. Installed root-owned
# as /usr/local/sbin/deploy-provenance, outside the checkout, like the gates.
#
# Fail closed: a fetch that fails or times out refuses the deploy; a stale
# mirror is never trusted. main is fetched without `+`, so a rewritten main
# (force push) fails the fetch instead of moving what counts as main.
# An older main commit passes `check` on purpose: a downgrade to an earlier
# main release stays possible.
#
# The DEPLOY_PROVENANCE_* overrides exist only for tests/verify-deploy-provenance.sh
# and the gate tests: sudo resets the environment, so a gate cannot pass them.

BASE_DIR="${DEPLOY_PROVENANCE_DIR:-/opt/deploy-provenance}"
KEY_DIR="${DEPLOY_PROVENANCE_KEY_DIR:-/etc/deploy-provenance}"
FETCH_TIMEOUT_SECONDS=120
SSH_CONNECT_TIMEOUT_SECONDS=15

refuse() { echo "deploy-provenance: $*" >&2; exit 1; }
usage() { refuse "usage: deploy-provenance fetch|fetch-branches <app> | check|check-branch <app> <40-hex sha>"; }

# app -> GitHub repository. The only apps there are.
repo_for() {
  case "$1" in
    family) echo ZenvoraAI/family-media-api ;;
    zenvora-admin) echo ZenvoraAI/zenvora-admin ;;
    dayandyou-api) echo ZenvoraAI/day-and-you-api ;;
    securevault) echo ZenvoraAI/securevault-framework ;;
    *) refuse "unknown app '$1' (family, zenvora-admin, dayandyou-api, securevault)" ;;
  esac
}

# Only Day and You has a staging environment that deploys feat/* and port/*.
require_staging_app() {
  [ "$1" = dayandyou-api ] || refuse "$1 deploys main only; branch checks are for dayandyou-api staging"
}

mirror_git() { git --git-dir="$MIRROR" "$@"; }

# fetch_into_mirror <what, for the message> <refspec>...: only ssh, only this
# app's key, only github.com's pinned host keys; no user or agent configuration.
fetch_into_mirror() {
  local what="$1" key="$KEY_DIR/${APP}_ed25519" known_hosts="$KEY_DIR/known_hosts" url ssh_cmd
  shift
  url="${DEPLOY_PROVENANCE_URL:-git@github.com:$REPO.git}"
  if [ -z "${DEPLOY_PROVENANCE_URL:-}" ]; then
    [ -f "$key" ] || refuse "no deploy key for $APP at $key (README \"Release provenance\")"
    [ -f "$known_hosts" ] || refuse "no pinned github.com host keys at $known_hosts"
  fi
  [ -d "$MIRROR" ] || git init --quiet --bare "$MIRROR" || refuse "cannot create $MIRROR"
  printf -v ssh_cmd 'ssh -F /dev/null -i %q -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=%q -o GlobalKnownHostsFile=/dev/null -o ConnectTimeout=%d' \
    "$key" "$known_hosts" "$SSH_CONNECT_TIMEOUT_SECONDS"
  GIT_TERMINAL_PROMPT=0 timeout "$FETCH_TIMEOUT_SECONDS" \
    git --git-dir="$MIRROR" -c core.sshCommand="$ssh_cmd" \
    fetch --quiet --no-tags --no-write-fetch-head --prune "$url" "$@" \
    || refuse "fetching $what of $REPO failed or timed out; refusing to deploy on a stale mirror"
}

# $1 sha: present as a commit in the mirror, or refused with $2 as the reason.
require_commit() {
  mirror_git cat-file -e "$1^{commit}" 2>/dev/null || refuse "$1 is not a commit of $REPO ($2)"
}

cmd_check() {
  local main
  main="$(mirror_git rev-parse --verify -q "refs/heads/main^{commit}")" \
    || refuse "the $APP mirror has no main; run: deploy-provenance fetch $APP"
  require_commit "$SHA" "not on main"
  mirror_git merge-base --is-ancestor "$SHA" "$main" \
    || refuse "release $SHA is not on $REPO main (main is $main); production deploys only main commits"
  echo "deploy-provenance: $SHA is on $REPO main"
}

cmd_check_branch() {
  local branch
  require_commit "$SHA" "on no branch"
  branch="$(mirror_git for-each-ref --contains "$SHA" --count=1 --format='%(refname:lstrip=2)' refs/branches/)"
  [ -n "$branch" ] || refuse "release $SHA is on no branch of $REPO"
  echo "deploy-provenance: $SHA is on $REPO branch $branch"
}

[ "$#" -ge 2 ] || usage
CMD="$1"
APP="$2"
REPO="$(repo_for "$APP")"
MIRROR="$BASE_DIR/$APP.git"
case "$CMD" in
  fetch)
    [ "$#" -eq 2 ] || usage
    fetch_into_mirror main refs/heads/main:refs/heads/main
    ;;
  fetch-branches)
    [ "$#" -eq 2 ] || usage
    require_staging_app "$APP"
    # Branches live under refs/branches/, apart from main, and deleted ones are pruned.
    fetch_into_mirror branches refs/heads/main:refs/heads/main '+refs/heads/*:refs/branches/*'
    ;;
  check|check-branch)
    [ "$#" -eq 3 ] || usage
    SHA="$3"
    printf '%s' "$SHA" | grep -Eqx '[0-9a-f]{40}' || refuse "release sha must be 40 lowercase hex"
    [ -d "$MIRROR" ] || refuse "no mirror at $MIRROR; run: deploy-provenance fetch $APP"
    if [ "$CMD" = check ]; then cmd_check; else require_staging_app "$APP"; cmd_check_branch; fi
    ;;
  *) usage ;;
esac
