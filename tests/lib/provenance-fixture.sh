# shellcheck shell=bash
# shellcheck disable=SC2034 # APP_* are for the sourcing tests
# Shared by the three deploy-gate tests: the real scripts/deploy-provenance.sh
# against a local stand-in for the app's GitHub repository, so the gate's
# release check runs end to end. Needs TMP, BIN, ROOT and g() from the caller.
#
#   provenance_fixture
#     APP_MAIN     a commit on the app repo's main (a release that may deploy)
#     APP_FEAT     a commit only on its feat/x branch
#     APP_UNKNOWN  a sha the app repo does not have
#   and exports the DEPLOY_PROVENANCE_* test overrides. A fake sudo runs its
#   command as is (dropping -n), keeping the environment the real one resets.
#   provenance_unreachable: points the mirror at a repository that does not exist.

provenance_fixture() {
  printf '#!/usr/bin/env bash\n[ "$1" = -n ] && shift\nexec "$@"\n' >"$BIN/sudo"
  # timeout is coreutils (the host and CI have it; macOS does not): only the command has to run.
  if ! command -v timeout >/dev/null 2>&1; then
    printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' >"$BIN/timeout"
  fi
  chmod +x "$BIN"/*
  local app="$TMP/app-github"
  g init -q "$app"
  echo main >"$app/f" && g -C "$app" add -A && g -C "$app" commit -qm main
  APP_MAIN="$(g -C "$app" rev-parse HEAD)"
  g -C "$app" checkout -q -b feat/x
  echo feat >"$app/f" && g -C "$app" commit -qam feat
  APP_FEAT="$(g -C "$app" rev-parse HEAD)"
  g -C "$app" checkout -q main
  APP_UNKNOWN=0000000000000000000000000000000000000001
  export DEPLOY_PROVENANCE_DIR="$TMP/provenance" DEPLOY_PROVENANCE_KEY_DIR="$TMP/provenance-keys" \
    DEPLOY_PROVENANCE_URL="$app"
  mkdir -p "$DEPLOY_PROVENANCE_DIR"
}

provenance_unreachable() { export DEPLOY_PROVENANCE_URL="$TMP/no-such-repo"; }
