# SecureVault deploys through the gated key: rollout and runbook

How SecureVault's backend deploy moves from "CI sends a shell script over an
unrestricted ssh key" to "CI sends one command line to a forced-command gate"
(README "SecureVault deploys"), and how a release is deployed, checked and
rolled back afterwards. Two pull requests:

- homelab-infra `chore/securevault-deploy-gate`: `scripts/securevault-deploy-gate.sh`,
  `scripts/deploy-securevault.sh`, `securevault` in `scripts/deploy-provenance.sh`;
- securevault-framework `chore/ssh-deploy-gate`: `deploy.yml` on the iMac runners,
  labelled `--pull` build, `ssh -T … "deploy-securevault <sha> <homelab sha>"`.

`HOST` below is the Lightsail host (the value of securevault-framework's
`BACKEND_HOST` secret). Nothing in this document deploys until step 6.

## 1. Merge order

1. homelab-infra PR (review first). Nothing runs it until the gate is installed.
2. Host install (step 2), GitHub setup (step 3), checks (step 4).
3. securevault-framework PR. From its merge on, `deploy.yml` can only deploy
   through the gate; until then the old ssh-action path still works, so there
   is no window in which a deploy is half wired.
4. The first real deploy (step 6) is the securevault-framework session's; it ships
   main as it is then (U4 at da6734f17 or later, with the `recovery_kits` migration).

## 2. Host (as `ubuntu`)

```bash
cd /opt/homelab-infra && git pull --ff-only          # to the merged homelab-infra main
git log --oneline -1

# deploy-provenance changed (it now knows `securevault`): re-install it.
sudo install -o root -g root -m 0755 scripts/deploy-provenance.sh /usr/local/sbin/deploy-provenance

# The read-only provenance key for securevault-framework; only the public half leaves the host.
sudo ssh-keygen -q -t ed25519 -N '' -C homelab-provenance-securevault -f /etc/deploy-provenance/securevault_ed25519
sudo cat /etc/deploy-provenance/securevault_ed25519.pub

# The gate.
sudo install -o root -g root -m 0755 scripts/securevault-deploy-gate.sh /usr/local/sbin/securevault-deploy-gate
```

`EXTENSION_SIGNIN_REQUIRED`: the repository variable is unset today, so the
preflight only warns. Leave `.env` without a `SECUREVAULT_EXTENSION_SIGNIN_REQUIRED`
line to keep that. To make it strict later:
`echo SECUREVAULT_EXTENSION_SIGNIN_REQUIRED=1 >> /opt/homelab-infra/.env`.

## 3. GitHub (workstation, `gh` as a ZenvoraAI admin)

```bash
R=ZenvoraAI/securevault-framework

# a) The host's provenance key, read-only (paste the .pub line printed in step 2).
gh api repos/$R/keys -f title='homelab host release provenance (read-only)' \
  -f key='ssh-ed25519 AAAA… homelab-provenance-securevault' -F read_only=true
gh api repos/$R/keys --jq '.[] | select(.title | startswith("homelab host release")) | {id, read_only}'   # read_only: true

# b) The gated deploy key: generate here, keep the private half only until step 4 is done.
umask 077; ssh-keygen -q -t ed25519 -N '' -C securevault-deploy -f ./securevault_deploy
cat ./securevault_deploy.pub
```

On the host, append one line to `~ubuntu/.ssh/authorized_keys` (the public
half printed above):

```
restrict,command="/usr/local/sbin/securevault-deploy-gate" ssh-ed25519 AAAA… securevault-deploy
```

The host key for `SSH_KNOWN_HOSTS`: read it on the host, so nothing on the
network can substitute it, and check it against the fingerprint already pinned
in `BACKEND_SSH_FINGERPRINT`:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub                 # on the host: SHA256:…
awk '{print "HOST", $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub   # on the host: the known_hosts line (HOST = the BACKEND_HOST value)
```

Secrets, all in the `production` environment (its branch policy allows `main`
only; verify with `gh api repos/$R/environments/production/deployment-branch-policies`):

```bash
gh secret set DEPLOY_SSH_KEY  --env production -R $R < ./securevault_deploy
gh secret set SSH_KNOWN_HOSTS --env production -R $R --body 'HOST ssh-ed25519 AAAA…'
gh secret set BACKEND_HOST    --env production -R $R --body 'HOST'   # today a repository secret; the environment copy wins
```

## 4. Prove the path without deploying

Nothing below starts a deploy: every probe is refused before
`scripts/deploy-securevault.sh` runs.

On the host:

```bash
sudo -n /usr/local/sbin/deploy-provenance fetch securevault        # first fetch: the whole main history (~370 MB packed)
sudo -n /usr/local/sbin/deploy-provenance check securevault 919b3566b72b19dac0d2ce7a47cb0560ada66f9f
# deploy-provenance: 919b3566… is on ZenvoraAI/securevault-framework main
grep -c 'command="/usr/local/sbin/securevault-deploy-gate"' ~/.ssh/authorized_keys   # 1
```

If the first fetch hits the 120 s timeout, run the same fetch once by hand
without it (later fetches are incremental):

```bash
sudo git --git-dir=/opt/deploy-provenance/securevault.git -c core.sshCommand='ssh -F /dev/null -i /etc/deploy-provenance/securevault_ed25519 -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/deploy-provenance/known_hosts -o GlobalKnownHostsFile=/dev/null' \
  fetch --no-tags --no-write-fetch-head git@github.com:ZenvoraAI/securevault-framework.git refs/heads/main:refs/heads/main
```

From the workstation, with the new key (its source address must be allowed to
reach `HOST`'s ssh port, as for the other gated keys):

```bash
K=./securevault_deploy
S='ssh -T -i ./securevault_deploy -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes'
$S ubuntu@HOST id
#   securevault-deploy-gate: only 'deploy-securevault <release sha> <homelab sha>' is allowed      (exit 1)
$S ubuntu@HOST "deploy-securevault 919b3566b72b19dac0d2ce7a47cb0560ada66f9f 0000000000000000000000000000000000000000"
#   deploy-provenance: 919b3566… is on ZenvoraAI/securevault-framework main
#   securevault-deploy-gate: homelab-infra main is <tip>, but this deploy was approved for 0000…; re-run …   (exit 1)
$S ubuntu@HOST "deploy-securevault <a commit only on a feature branch> $(git ls-remote https://github.com/ZenvoraAI/homelab-infra.git refs/heads/main | cut -f1)"
#   … is not on ZenvoraAI/securevault-framework main; not deploying                                (exit 1)
ssh -N -i $K -o ExitOnForwardFailure=yes -L 15432:127.0.0.1:5432 ubuntu@HOST
#   refused (restrict: no port forwarding)
rm -P ./securevault_deploy ./securevault_deploy.pub     # the only copy left is the GitHub secret
```

The second probe exercises the key, the forced command, the gate's sudo call
of `deploy-provenance`, the mirror and the homelab-infra fetch; the homelab sha
of zeros stops it before the fast-forward, so nothing changes on the host.
None of these probes needs code that a key holder could misuse: they are
refusals the gate gives anyone.

## 5. What production runs before the first deploy

```bash
cd /opt/homelab-infra
scripts/image-pins.sh get securevault-api                                  # expect 919b3566…@sha256:…
docker inspect --format '{{.Config.Image}}' homelab-securevault-api        # the automatic-rollback target
```

The second must be `ghcr.io/zenvoraai/securevault-api-laravel:<40 hex>` (with
or without `@sha256:…`). Anything else (`:latest`, a bare digest) means the
first deploy has no automatic rollback; decide before dispatching whether to
recreate the container from the pin first
(`docker compose up -d --no-deps securevault-api securevault-scheduler`).

## 6. Deploying a release (frontend + backend, with migrations)

1. Read homelab-infra `main`'s tip and review what it runs:
   `git ls-remote https://github.com/ZenvoraAI/homelab-infra.git refs/heads/main`.
2. Dispatch from `main`, the backend first and then the frontend as a second run, so a
   failed backend (automatic rollback) never leaves a new portal in front of the old API.
   That is how U4 shipped on 2026-12-08 (runs 47976186054, 47976844741):

   ```bash
   # backend
   gh workflow run deploy.yml -R ZenvoraAI/securevault-framework --ref main \
     -f deploy_backend=true -f deploy_frontend=false \
     -f deploy_landing=false -f deploy_cards=false \
     -f homelab_sha=<the tip from 1> -f runner=imac
   # then, after it succeeded, the frontend
   gh workflow run deploy.yml -R ZenvoraAI/securevault-framework --ref main \
     -f deploy_backend=false -f deploy_frontend=true \
     -f deploy_landing=false -f deploy_cards=false -f runner=imac
   ```

   `runner` (since securevault-framework #206): `imac` (the default; omitting it
   is the same) or `github` (GitHub-hosted, uses Actions minutes; for when the
   iMac is down or busy). It changes only where the jobs run; the gate, the key
   and OIDC are the same either way.

   A backend deploy without a 40-hex `homelab_sha` fails the whole run before
   any surface ships. A push to homelab-infra after step 1 makes the gate
   refuse; dispatch again with the new tip after reviewing it.
3. The deploy-backend job streams the host log (also kept in
   `~ubuntu/securevault-deploy-logs/`). Expected, in order: the secrets refresh;
   `image-revision: …:<sha> is revision <sha>, digest sha256:…`; the preflight;
   `Pre-migration backup: /home/ubuntu/backups/securevault/securevault-<UTC>-<sha>.dump`;
   `Applying migrations...` (U4: `recovery_kits`); `Backend ready after N attempt(s)`;
   `image-pins: SECUREVAULT_API_TAG=<sha>@sha256:… (known-good)`; and
   `securevault-deploy-gate: deploy exited 0`.
4. Smoke: the workflow's smoke-test job checks `https://api.valtou.com/health`,
   `/readyz` (through Cloudflare and nginx) and the login endpoint (400/401). By
   hand afterwards:

   ```bash
   curl -sf https://api.valtou.com/health && curl -sf https://api.valtou.com/readyz
   # on the host
   docker compose ps securevault-api securevault-scheduler
   scripts/image-pins.sh get securevault-api            # <released sha>@sha256:…
   docker inspect --format '{{.Config.Image}}' homelab-securevault-api
   ```

   plus the release's own product checks (for U4: the recovery-kit flows) in
   the portal.

## 7. Rollback under the "release on main" gate

Never `migrate:rollback`. The paths, in the order to try them (README
"SecureVault deploys", Rollback):

- **The deploy failed `/readyz`**: the deploy has already put the previous
  image back and re-probed it; the job fails with `Rollback is healthy: <sha>
  is serving again`. Nothing was promoted. The migration stays applied; the
  dump path is in the log. Fix forward with a new commit on `main`.
- **The release is live and bad**: revert it on `main` (a PR), then deploy the
  revert as in step 6. The revert's image carries the label, so the gate takes it.
- **An image the gate refuses** (built before the revision label, e.g.
  919b356): on the host, `scripts/image-pins.sh rollback securevault-api <bad
  sha>`, then `docker compose up -d --no-deps securevault-api
  securevault-scheduler` and the `/readyz` probe. If the schema must go back
  too, restore the pre-migration dump first; that is a data decision taken by
  hand.

## 8. After the first successful deploy

- Delete the old unrestricted path's secrets: `gh secret delete PROD_SSH_KEY -R
  $R` (repository level) and `gh secret delete BACKEND_SSH_FINGERPRINT --env
  production -R $R`; then the repository-level `BACKEND_HOST`.
- Remove `PROD_SSH_KEY`'s public half from `~ubuntu/.ssh/authorized_keys`, only
  once nothing else (another workflow, a person) uses that key.
- The repository-level `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` are not
  read by `deploy.yml` (OIDC); check the other workflows, then delete them and
  deactivate the key in IAM.
