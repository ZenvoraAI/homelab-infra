#!/usr/bin/env bash
set -euo pipefail

# The pulled image is the release it claims to be (review H-1, README "Release
# provenance"). Run by the deploys right after `docker compose pull`:
#
#   image-revision.sh <image repository> <release sha>
#
# Refuses unless <repository>:<sha> carries the label
# org.opencontainers.image.revision=<sha> (the app builds set it to the commit
# they built), then prints the image's registry digest (sha256:<64 hex>), so
# the deploy can run and pin <sha>@<digest> instead of a tag that could be
# re-pushed. Images built before the label existed are refused.
# bash builtins and docker only: the Day and You deploy test runs it on a
# hermetic PATH.

REVISION_LABEL=org.opencontainers.image.revision

refuse() { echo "image-revision: $*" >&2; exit 1; }

[ "$#" -eq 2 ] || refuse "usage: image-revision.sh <image repository> <40-hex release sha>"
repo="$1"
sha="$2"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || refuse "release sha must be 40 lowercase hex"
[[ "$repo" =~ ^[a-z0-9][a-z0-9._/-]*$ ]] || refuse "not an image repository: $repo"
ref="$repo:$sha"

revision="$(docker image inspect --format "{{ index .Config.Labels \"$REVISION_LABEL\" }}" "$ref")" \
  || refuse "cannot inspect $ref (was it pulled?)"
[ "$revision" = "$sha" ] \
  || refuse "$ref is labelled $REVISION_LABEL='$revision', not $sha; refusing an image that is not this release"

digest=""
while IFS= read -r line; do
  case "$line" in "$repo@sha256:"*) digest="${line#"$repo@"}"; break ;; esac
done < <(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref")
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || refuse "$ref has no registry digest for $repo; refusing to run it by tag alone"
echo "image-revision: $ref is revision $sha, digest $digest" >&2
printf '%s\n' "$digest"
