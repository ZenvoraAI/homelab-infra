#!/usr/bin/env bash
set -euo pipefail

# The forced command of the Day and You API deploy key (README "Day and You
# API deploys"). Copied from scripts/family-deploy-gate.sh; its own lock and
# log directory, the same checks. Installed outside the checkout -- root-owned
# /usr/local/sbin/dayandyou-deploy-gate -- because it is what decides which
# checkout runs: a script inside the checkout could be replaced by the very
# commit it is about to check out.
#
# The key can do exactly two things, one per GitHub environment of
# day-and-you-api:
#   deploy-dayandyou-api <release sha> <homelab sha>          (production)
#   deploy-dayandyou-api-staging <release sha> <homelab sha>  (staging)
# The command word is the only way to name the environment, so it is an
# allow-list, never a free-form value. Its authorized_keys line carries
# `restrict` (no shell, no tunnel, no agent or X11 forwarding). The homelab sha
# is the commit of homelab-infra the deploy was approved for when the workflow
# was dispatched; it must be the tip of origin/main right now, so a push to
# homelab-infra after the approval does not run under it.

REPO="${DAYANDYOU_GATE_REPO:-/opt/homelab-infra}"
LOCK="${DAYANDYOU_GATE_LOCK:-/run/lock/dayandyou-deploy.lock}"
LOCK_WAIT_SECONDS=600
# Tests only (they prove a held lock refuses, in seconds): the installed copy
# ignores it (-ef: the same file, whatever path or link reached it).
if ! [ "${BASH_SOURCE[0]}" -ef /usr/local/sbin/dayandyou-deploy-gate ]; then
  LOCK_WAIT_SECONDS="${DAYANDYOU_GATE_LOCK_WAIT_SECONDS:-$LOCK_WAIT_SECONDS}"
fi
# The deploy outlives this SSH session (see the end); its full output stays here.
LOG_DIR="${DAYANDYOU_GATE_LOG_DIR:-$HOME/dayandyou-deploy-logs}"
LOGS_KEPT=20
# Root-owned, outside the checkout, like this gate (README "Release provenance").
PROVENANCE="${DAYANDYOU_GATE_PROVENANCE:-/usr/local/sbin/deploy-provenance}"

refuse() { echo "dayandyou-deploy-gate: $*" >&2; exit 1; }
is_sha() { printf '%s' "$1" | grep -Eqx '[0-9a-f]{40}'; }

# One line only (read would silently drop the rest), then no word splitting or
# globbing of client input: exactly three fields.
case "${SSH_ORIGINAL_COMMAND:-}" in
  *$'\n'*|*$'\r'*) refuse "only one line is allowed" ;;
esac
read -r -a words <<<"${SSH_ORIGINAL_COMMAND:-}"
usage="only 'deploy-dayandyou-api[-staging] <release sha> <homelab sha>' is allowed"
[ "${#words[@]}" -eq 3 ] || refuse "$usage"
case "${words[0]}" in
  deploy-dayandyou-api) deploy_env=production ;;
  deploy-dayandyou-api-staging) deploy_env=staging ;;
  *) refuse "$usage" ;;
esac
# The environment is bound to the key, not chosen by its holder: authorized_keys runs
# `dayandyou-deploy-gate staging` for the staging key and `... production` for the production
# key, so the staging key (reachable from feat/* and port/* runs) cannot send the production command.
key_env="${1:-}"
case "$key_env" in staging|production) ;; *) refuse "this key is not bound to an environment (forced command needs staging|production)" ;; esac
[ "$deploy_env" = "$key_env" ] || refuse "this key may deploy $key_env only"
release_sha="${words[1]}"
homelab_sha="${words[2]}"
is_sha "$release_sha" || refuse "release sha must be 40 lowercase hex"
is_sha "$homelab_sha" || refuse "homelab sha must be 40 lowercase hex"

# One Day and You API deploy at a time on this host (a second waits, then gives up).
exec 9>"$LOCK"
flock -w "$LOCK_WAIT_SECONDS" 9 || refuse "another Day and You API deploy held the lock for ${LOCK_WAIT_SECONDS}s"

# The release must come from ZenvoraAI/day-and-you-api (review H-1): production only from main
# (an older main commit passes, so a downgrade stays possible), staging from
# any branch -- feat/* and port/* are what staging is for. A failed fetch
# refuses: a stale mirror is never trusted. The image's own revision label is
# checked against the release after the pull, in the deploy.
if [ "$deploy_env" = production ]; then
  sudo -n "$PROVENANCE" fetch dayandyou-api || refuse "cannot confirm where release $release_sha comes from; not deploying"
  sudo -n "$PROVENANCE" check dayandyou-api "$release_sha" || refuse "release $release_sha is not on ZenvoraAI/day-and-you-api main; not deploying"
else
  sudo -n "$PROVENANCE" fetch-branches dayandyou-api || refuse "cannot confirm where release $release_sha comes from; not deploying"
  sudo -n "$PROVENANCE" check-branch dayandyou-api "$release_sha" || refuse "release $release_sha is on no branch of ZenvoraAI/day-and-you-api; not deploying"
fi

cd "$REPO"
[ "$(git symbolic-ref -q --short HEAD || true)" = main ] || refuse "$REPO is not on main"
[ -z "$(git status --porcelain --untracked-files=no)" ] || refuse "$REPO has local changes to tracked files"
git fetch --quiet origin main
remote_main="$(git rev-parse origin/main)"
[ "$remote_main" = "$homelab_sha" ] \
  || refuse "homelab-infra main is $remote_main, but this deploy was approved for $homelab_sha; re-run with the current commit after reviewing it"
git merge --ff-only --quiet "$homelab_sha"
[ "$(git rev-parse HEAD)" = "$homelab_sha" ] || refuse "checkout is not at $homelab_sha after the fast-forward"

# The deploy runs detached from this session: a runner that times out, is
# cancelled or loses its network must not kill it between the migration and
# the readiness gate (where only it can roll back). Its own session, no stdin,
# output to a log that is streamed back while it runs; it inherits the lock.
umask 077
mkdir -p "$LOG_DIR"
log="$LOG_DIR/$(date -u +%Y%m%dT%H%M%SZ)-$deploy_env-${release_sha:0:12}.log"
setsid bash "$REPO/scripts/deploy-dayandyou-api.sh" "$deploy_env" "$release_sha" </dev/null >"$log" 2>&1 &
deploy_pid=$!
# The stream must not keep the lock (fd 9) or outlive the deploy: if this gate
# dies, an orphaned tail would hold the lock for good. --pid ends it with the deploy.
tail --pid="$deploy_pid" -n +1 -f "$log" 9>&- &
tail_pid=$!
rc=0
wait "$deploy_pid" || rc=$?
sleep 1
kill "$tail_pid" 2>/dev/null || true
# shellcheck disable=SC2012 # names are ours: <UTC stamp>-<env>-<sha>.log
ls -1t -- "$LOG_DIR"/*.log | tail -n +$((LOGS_KEPT + 1)) | xargs -r rm --
echo "dayandyou-deploy-gate: deploy exited $rc (log on the host: $log)"
exit "$rc"
