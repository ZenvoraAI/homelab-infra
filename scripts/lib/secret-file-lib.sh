# shellcheck shell=sh
# Shared helpers for the refresh-*-secrets.sh scripts. Not standalone --
# sourced with `. "$(dirname "$0")/lib/secret-file-lib.sh"`.
#
# Covers the two steps that are identical across every refresh script:
# rotating to exactly one backup before a rewrite (an exposed secret must
# stop existing on disk once rotated, not accumulate in backups next to the
# file that replaced it), and installing the new file at 0600 owned by
# whoever owned the original (these scripts run under sudo; docker compose,
# which reads the file, does not -- a root-owned rewrite would lock compose
# out of a file it could read a moment ago). Each script still assembles its
# own replacement content -- that part is genuinely different per script and
# isn't touched here.

# Prints "$ENV_FILE.new"'s destined owner, in `chown`'s uid:gid form.
secretlib_orig_owner() {
  stat -c '%u:%g' "$1"
}

# Creates today's backup at 0600 directly (no window where a plain `cp` would
# leave it at the umask's default mode), then removes every older backup, so
# exactly one remains: the value being replaced. (It used to prune to the
# newest existing backup *before* adding one, which left two -- including a
# value already rotated out twice.) Prints the new backup's path.
secretlib_rotate_backup() {
  env_file="$1"
  orig_owner="$2"
  backup="$env_file.bak-$(date -u +%Y%m%dT%H%M%SZ)"
  install -m 600 "$env_file" "$backup"
  chown "$orig_owner" "$backup"
  for old in "$env_file".bak-*; do
    [ -e "$old" ] || continue
    [ "$old" = "$backup" ] || rm -f "$old"
  done
  printf '%s\n' "$backup"
}

# Installs the already-assembled "$env_file.new" over "$env_file", at 0600
# owned by orig_owner. Caller is responsible for writing "$env_file.new"
# under `umask 077` first.
secretlib_finalize() {
  env_file="$1"
  orig_owner="$2"
  mv "$env_file.new" "$env_file"
  chown "$orig_owner" "$env_file"
  chmod 600 "$env_file"
}

# Refuses (exit 1, before any fetch) to touch an env file whose source of
# truth is SSM /env (ENVSSM_CANONICAL in env-ssm-lib.sh: the family and
# memorial API files). A per-key write there would last only until the next
# deploy pulls /env again, and make the host differ from /env meanwhile.
# Matches the configured path, the same path under any root (…/family-media/
# api-laravel.env), and any other name for the same file (-ef: a symlink).
secretlib_refuse_canonical() {
  # shellcheck source=scripts/lib/env-ssm-lib.sh source-path=SCRIPTDIR
  . "$(dirname -- "$0")/lib/env-ssm-lib.sh"
  for canon in $(envssm_canonical_paths); do
    rel=${canon#"$ENVSSM_SECRETS_ROOT"/}
    case "$1" in
      "$canon"|*/"$rel") ;;
      *)
        # shellcheck disable=SC3013 # -ef is in dash, bash and busybox sh; 0.9 flags it, 0.10+ does not
        [ "$1" -ef "$canon" ] || continue ;;
    esac
    echo "$(basename -- "$0"): $1 comes from SSM /env (README \"Env files from SSM\"); per-key refreshes no longer write it -- use scripts/env-edit.sh. Nothing fetched or written." >&2
    exit 1
  done
}
