# homelab-infra

Docker Compose orchestration for the shared Lightsail box. This public repository contains only Compose,
nginx configuration, and deploy-support scripts. It never contains runtime env
files, certificates, database credentials, or GHCR tokens.

The checkout on the host is `/opt/homelab-infra`. Application source code and
release workflows remain in their own repositories.

## Services and routing

| Compose service | Container | Host port | Public hostnames | `mem_limit` |
| --- | --- | ---: | --- | ---: |
| `nginx` | `homelab-nginx` | 80 / 443 | all hosts below | 64m |
| `family-api-laravel` | `homelab-family-api-laravel` | none (FastCGI on unix sockets, `family-api-fpm` volume) | `family-api.valtou.com` `/api/` (CloudFront origin only, see "Family API on Laravel") | 512m |
| `securevault-api` | `homelab-securevault-api` | none (FastCGI on a unix socket, `securevault-fpm` volume) | `api.valtou.com` | 512m |
| `securevault-scheduler` | `homelab-securevault-scheduler` | — | none (no listener) | 256m |
| `dayandyou-api-staging` | `homelab-dayandyou-api-staging` | none (FastCGI on unix sockets, `dayandyou-api-fpm-staging` volume) | `api-origin-staging.dayandyou.com` (CloudFront origin only) | 320m |
| `dayandyou-api-scheduler-staging` | `homelab-dayandyou-api-scheduler-staging` | — | none (no listener) | 128m |
| `memorial-api-laravel` | `homelab-memorial-api-laravel` | none (FastCGI on unix sockets, `memorial-api-fpm` volume) | `api.aiqiuqi.com` | 256m |
| `memorial-api-laravel-scheduler` | `homelab-memorial-api-laravel-scheduler` | — | none (no listener) | 96m |
| `docker-socket-proxy` | `homelab-docker-socket-proxy` | none (internal network only) | none | 16m |
| `docker-api-filter` | `homelab-docker-api-filter` | none (private network only) | none | 16m |
| `zenvora-admin` | `homelab-zenvora-admin` | none (HTTP on a unix socket, `zenvora-admin-sock` volume) | `admin.valtou.com` | 128m |

Day and You's storefront (`dayandyou.com`, `www.dayandyou.com`,
`staging.dayandyou.com`) is a static site on S3 + CloudFront since 2026-11-14;
those names do not resolve to this host. Only its Laravel API runs here
(staging; a `dayandyou-api-prod` service for `api-origin.dayandyou.com` is to
come). The old Next.js containers `dayandyou-staging` / `dayandyou-prod` and
their `dayandyou.conf` vhosts were removed on 2026-11-15.

Every service uses `network_mode: host` except `docker-socket-proxy`,
`docker-api-filter` and `zenvora-admin`, which sit on two private bridge
networks instead:

- `docker-socket-net` (`internal: true`) holds only `docker-socket-proxy` and
  `docker-api-filter`. The proxy's `CONTAINERS=1` cannot be narrowed further
  and also serves inspect (every container's env vars, i.e. every secret on the
  host) and archive (any file in any container), so zenvora-admin no longer
  shares a network with it. This does not stop the host-network services from
  reaching the proxy's container IP directly; see "docker API allow-list".
- `docker-proxy-net` holds `docker-api-filter` and `zenvora-admin`. The filter
  forwards only `GET /containers/json` (the one call zenvora-admin makes) and
  returns 403 for everything else; see "docker API allow-list" below.

Neither is published to the host: every other service here being on
`network_mode: host` means a port merely bound to `127.0.0.1` is reachable
from all of them, not just its intended caller. `zenvora-admin` publishes
nothing either: nginx (host-network) reaches it over a unix socket in the
`zenvora-admin-sock` volume, as it reaches the family, memorial and SecureVault
APIs. `zenvora-admin`'s `DOCKER_PROXY_URL` stays
`http://docker-socket-proxy:2375`: on `docker-proxy-net` that name is now an
alias of `docker-api-filter`, not a
loopback address. The application ports must remain firewalled from the
public internet. Docker nginx is the only public reverse proxy.

Those limits sum to 2320 MiB on a host measured at 1.9 GiB (2 GB Lightsail):
the Express family `api`'s 640m left when it was retired at the Laravel
cutover, `family-api-laravel` added 512m. The box is deliberately
oversubscribed by roughly 20%. A `mem_limit` is a ceiling, not a
reservation, and no service sits near its own ceiling — but the arithmetic means
several services peaking together is an OOM, not a slowdown. Check
`docker stats --no-stream` before raising any limit, and treat the total as the
budget being spent rather than headroom being claimed.

**Public ports (Lightsail firewall, instance `Ubuntu-1`).** 22 is open as
before. 80 and 443 accept only Cloudflare's published ranges
(https://www.cloudflare.com/ips-v4, https://www.cloudflare.com/ips-v6), so the
origin cannot be reached around Cloudflare's WAF and rate limits. Every public
hostname is proxied (orange cloud); the last DNS-only one,
`api.family.valtou.com`, was retired on 2026-11-01; its DNS-only A record (pointing
straight at the origin IP) lingered until the CEO deleted it in Cloudflare on 2026-11-28. Certbot's HTTP-01
challenge still works because Let's Encrypt reaches the webroot through
Cloudflare. A new hostname must be proxied before it can work, and the ranges
should be re-checked now and then (Cloudflare announces changes in advance):

```bash
v4=$(curl -fsS https://www.cloudflare.com/ips-v4 | jq -Rsc 'split("\n")|map(select(length>0))')
v6=$(curl -fsS https://www.cloudflare.com/ips-v6 | jq -Rsc 'split("\n")|map(select(length>0))')
aws lightsail put-instance-public-ports --instance-name Ubuntu-1 --port-infos \
  "[{\"fromPort\":22,\"toPort\":22,\"protocol\":\"tcp\",\"cidrs\":[\"0.0.0.0/0\"],\"ipv6Cidrs\":[\"::/0\"]},
    {\"fromPort\":80,\"toPort\":80,\"protocol\":\"tcp\",\"cidrs\":$v4,\"ipv6Cidrs\":$v6},
    {\"fromPort\":443,\"toPort\":443,\"protocol\":\"tcp\",\"cidrs\":$v4,\"ipv6Cidrs\":$v6}]"
```

### Memory budget (proposal, 2026-10-31; no limit changed)

The only measurement on record is 2026-08-16 (`docs/superpowers/specs/2026-08-16-zenvora-admin-design.md`):
every container together used about 660 MB, and the Express memorial-api sat at
171.9/192 MiB (it has since been retired; the Laravel pair measured 28 and
31 MiB against 256m and 96m limits on 2026-11-22). That supports no reduction,
so none is made here. Native
Postgres shares the same 1.9 GiB and has no ceiling at all, which is what an
oversubscribed OOM puts at risk.

| Service | Limit now | Known usage | Proposal |
| --- | ---: | --- | --- |
| securevault-api | 512m | 302 MiB peak (Laravel/FPM load test, 6 workers) | keep; FPM's own ceiling (6 x 192M) is above it by design |
| securevault-scheduler | 256m | not measured | measure after the cutover |
| dayandyou-api-staging | 320m | not measured (main pool 2 + payments pool 1-2) | re-measure once the API's argon2 gate lands |
| dayandyou-api-scheduler-staging | 128m | 93 MiB peak, measured locally | keep |
| nginx / filter / proxy / zenvora-admin | 64m / 16m / 16m / 128m | small | keep |
| family-api-laravel | 512m | ~79 MiB idle (image smoke test); peak not measured | measure a 50 MB upload (and a face sweep if re-enabled); set ~1.5x peak |
| **Total** | **2320 MiB** (compose limits, 2026-11-28: Express family api retired, family-api-laravel added) | ~660 MB measured | target: total of measured peaks x 1.5, well under 1.9 GiB minus Postgres |

To gather the evidence (host, read-only, run over a normal week including a
deploy and a photo upload):

```bash
# every 5 minutes; keep the max per container
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' >> /var/log/homelab-mem.log
free -m; ps -o rss=,cmd= -C postgres | awk '{s+=$1} END {print s/1024 " MiB postgres"}'
```

Until then, an OOM-ordering safety net is worth considering (not applied):
`oom_score_adj: 500` on the staging API services, so the
kernel kills those before Postgres or a production API.

## Images and tags

Images come from GHCR under the `zenvoraai` namespace. The application
repositories moved from the `qclawchang` personal account to the `ZenvoraAI`
organization on 2026-08-15, and **GHCR packages do not follow a repository
transfer** — the old `ghcr.io/qclawchang/*` packages still exist but nothing
pushes to them any more, so pinning to one would pull a frozen image for ever
with no error to notice.

The organization is spelled `ZenvoraAI`, but every image reference here says
`zenvoraai`: a Docker image reference must be lower case or the client rejects
it outright with `repository name must be lowercase`, before the request ever
reaches the registry.

Every service image is named through a pin variable, in one of two modes
(`PINS_COMPOSE_MODE` in `scripts/lib/image-pins-lib.sh`;
`tests/verify-image-pinning.sh` holds the compose file to it):

- **transition** (before rollout): `${VAR:-<fallback>}`. An unset variable falls back to
  exactly what that service ran before pinning: `:latest`/`:release`/`:staging`
  for the app images (moving, as before) and a digest-pinned
  `nginx:1.30.6-alpine` / `tecnativa/docker-socket-proxy:v0.5.0` for the
  third-party ones (nginx moved off the end-of-life 1.27 branch; see "nginx
  version" below). `image-pins.sh check` lists what is still falling back.
- **strict** (now): `${VAR:?…}`. With any variable unset, every
  `docker compose` command fails rather than pulling a moving tag.

Strict mode is on: every variable must be pinned in `.env` (check with
`scripts/image-pins.sh check`) before any `docker compose` command runs here.
It was introduced in transition mode first because Compose interpolates the
*whole* file for every command, so one unset required variable fails every
product's deploy, and zenvora-admin's deploy pulls homelab `main` unattended.
To add a service, pin its variable on the host before merging.

| Variable | Service(s) | Value |
| --- | --- | --- |
| `GHCR_OWNER` | GHCR services | namespace, default `zenvoraai` |
| `NGINX_IMAGE` | `nginx`, `docker-api-filter` | `nginx:<tag>@sha256:<digest>` |
| `DOCKER_SOCKET_PROXY_IMAGE` | `docker-socket-proxy` | `tecnativa/docker-socket-proxy:<tag>@sha256:<digest>` |
| `FAMILY_API_LARAVEL_TAG` | `family-api-laravel` | tag of `family-media-api-laravel` |
| `SECUREVAULT_API_TAG` | `securevault-api`, `securevault-scheduler` | tag of `securevault-api-laravel` |
| `DAYANDYOU_API_STAGING_TAG` | `dayandyou-api-staging`, `dayandyou-api-scheduler-staging` | tag of `dayandyou-api` |
| `MEMORIAL_API_LARAVEL_TAG` | `memorial-api-laravel`, `memorial-api-laravel-scheduler` | tag of `memorial-api` |
| `ZENVORA_ADMIN_TAG` | `zenvora-admin` | tag of `zenvora-admin` |

A `*_TAG` value is a 40-hex commit SHA, optionally followed by
`@sha256:<digest>`, or any tag *with* a digest (`release@sha256:…`). A
third-party `*_IMAGE` value must carry a digest. `scripts/image-pins.sh`
refuses anything else.

Where the values live: the gitignored project `.env` in `/opt/homelab-infra`,
which Compose reads on its own, plus one known-good history file per variable
under `.image-pins/`. Only `scripts/image-pins.sh` writes either. A deploy
exports the value it just built; the shell beats `.env`. **Only after the
health check passes** does it run `image-pins.sh promote <service> <sha>`,
which pins the pulled image's digest into `.env` and appends it to the history.
So `.env` always names the last known-good release:

- A failed deploy rolls back by exporting `$(scripts/image-pins.sh get
  <service>)` (or unsetting its variable) and running `up` again. It never
  retags `:release` locally, which would last only until the next pull.
- A release that went bad after it passed: `scripts/image-pins.sh rollback
  <service> <bad sha>` re-pins the previous known-good value and drops the bad
  one from the history. It refuses unless `.env` currently pins `<bad sha>`, so
  running it after a deploy that failed *before* promote (when `.env` still
  holds the good release) cannot step back past a good one. It changes state only. Then recreate the service (re-run that product's
  deploy, or `docker compose up -d --no-deps <service>`).
- A manual or recovery `docker compose pull`/`up` gets exactly the pinned
  digest.

`scripts/image-pins.sh check` lists every value. `scripts/image-pins.sh seed`
pins each unset variable to the digest its container runs now (one-off, at
rollout; it never overwrites).

### Rollout (done before strict mode was merged; kept for a rebuilt host)

Not every product workflow calls `promote`/`docker-prune.sh` yet. Until each
product's patch lands, its deploys keep working because of the transition
fallback and because their exported `*_TAG` beats `.env`. (The original step 1,
making the Next.js day-and-you deploys export their tag variables, went away
with those services on 2026-11-15.)

1. Merge this (transition mode) into homelab `main`. Nothing changes on the
   host until something runs compose; then the fallbacks give today's images,
   except that the third-party fallbacks are digests, so the next recreate of
   `docker-socket-proxy`/`docker-api-filter` (a zenvora deploy recreates them
   as dependencies) may pull a newer build of the same tag.
2. On the host: `scripts/image-pins.sh seed`, then `promote zenvora-admin
   <running sha>` by hand if seed refuses it (pre-transfer namespace), then
   `scripts/image-pins.sh check` until it exits 0.
3. Land the product patches (promote after health, `docker-prune.sh` instead
   of the 48h prune), one product at a time.
4. Strict mode was merged on 2026-11-15, once `check` passed on the host. On a
   rebuilt host, seed and `check` before the first deploy, or nothing will start.

### nginx version

The fallback is `nginx:1.30.6-alpine@sha256:0e52bd05…` (1.30 is the current
stable branch; 1.27 and 1.28 no longer get fixes).
`tests/verify-nginx-image-branch.sh` refuses a mainline or end-of-life
branch. Config checked with nginx 1.30.6 built from nginx.org source: `nginx -t`
passes for `nginx/nginx.conf` + `conf.d` and for the docker-api-filter config.

On a host where `seed` already pinned `NGINX_IMAGE` (the running 1.27), the
fallback is not used; move it explicitly. **Recreating `nginx` restarts the
only public listener: every site drops for a few seconds**, so pick a quiet
moment and keep the old ref to hand:

```bash
cd /opt/homelab-infra
NEW='nginx:1.30.6-alpine@sha256:0e52bd054126cdc040b1276c0af347aeb02a41b9cfe305d6094767ac30e97949'
docker pull "$NEW"
docker run --rm -v "$PWD/nginx/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$PWD/nginx/conf.d:/etc/nginx/conf.d:ro" \
  -v /etc/letsencrypt:/etc/letsencrypt:ro "$NEW" nginx -t
docker run --rm -v "$PWD/nginx/docker-api-filter/nginx.conf:/etc/nginx/nginx.conf:ro" "$NEW" nginx -t
OLD="$(scripts/image-pins.sh get nginx)"; echo "rollback target: $OLD"
scripts/image-pins.sh promote nginx "$NEW"
docker compose up -d --no-deps nginx docker-api-filter
curl -sI https://admin.valtou.com/healthz | head -1     # and each public site
# if anything is wrong: scripts/image-pins.sh rollback nginx "$NEW" && docker compose up -d --no-deps nginx docker-api-filter
```

## Normal deployment model

Each product's GitHub Actions workflow builds and pushes its own GHCR image,
runs any required migration, then SSHes to this host to update exactly one named
service:

```bash
cd /opt/homelab-infra
git pull --ff-only
export <SERVICE>_TAG=<the sha this run built>   # the service's own tag var
docker compose pull <service>
docker compose up -d <service>
# after the health check passes:
scripts/image-pins.sh promote <service> "$<SERVICE>_TAG"
scripts/docker-prune.sh || true    # best-effort, see scripts/ below
```

Pass the tag the run just built. Do not promote before the health check: a
failed release must never become the value `.env` falls back to.

For an existing service, never run an unqualified `docker compose up -d` during
a product deploy. It risks restarting unrelated sites. The application workflow
is responsible for migrations; this repository is responsible for runtime
orchestration only.

## Day-to-day operations

```bash
cd /opt/homelab-infra
docker compose ps
docker compose logs --tail=100 <service>
docker compose restart <service>
docker stats --no-stream
```

Health checks on the host:

```bash
docker compose exec -T family-api-laravel fcgi-probe.sh /api/health/ready  # family API (FastCGI only)
docker compose exec -T securevault-api /usr/local/share/securevault/docker/fcgi-probe.sh /readyz  # SecureVault API (FastCGI only)
docker compose exec -T memorial-api-laravel fcgi-probe.sh /health/ready  # memorial API (FastCGI socket)
docker compose exec -T zenvora-admin bun src/probe.ts  # zenvora-admin (unix socket; /healthz)
docker compose exec -T dayandyou-api-staging fcgi-probe.sh /api/health  # Day and You API staging (FastCGI only)
```

After deploying the socket change, confirm no app still answers on TCP, from a
host-network container (each line must print `refused`):

```bash
ADMIN_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' homelab-zenvora-admin | awk '{print $1}')"
for target in 127.0.0.1:4000 127.0.0.1:3001 127.0.0.1:3100 "$ADMIN_IP:3100"; do
  docker run --rm --network host busybox:1.37 nc -z -w 2 "${target%:*}" "${target##*:}" && echo "OPEN $target" || echo "refused $target"
done
```

Use `docker compose config` before applying a Compose or nginx configuration
change. Check nginx syntax without replacing the running container:

```bash
docker compose run --rm --no-deps nginx nginx -t
```

`run` matters here, not `exec`. It creates a fresh container, so the bind mounts
resolve to the files currently on disk; `exec` reuses the running container's
mounts, which can be stale — see below.

### Changing `nginx/nginx.conf` needs a recreate, not a reload

`nginx/conf.d` is a **directory** mount, so edits inside it are visible to the
running container and `nginx -s reload` picks them up.

`nginx/nginx.conf` is a **single-file** mount, and `git pull` replaces files
rather than editing them in place. The container keeps pointing at the old
inode, so no amount of reloading will ever load a new `nginx.conf`:

```bash
docker compose up -d --force-recreate nginx   # brief outage for every site
```

This bites in a confusing way: `conf.d` (directory mount, fresh) can reference
a zone that `nginx.conf` (single-file mount, stale) hasn't defined yet, so
`nginx -t` fails with a shared-memory-zone error even though the file on disk
is correct — the mount is what's stale. `docker compose run` validates
against the current files and will catch this before `exec` would. (Full
incident writeup: private `aws-infrastructure` repo,
`docs/homelab-infra-incidents.md`.)

The running nginx keeps its loaded config until a reload succeeds, so an invalid
file on disk breaks nothing. Validate, then recreate.

## Secrets and state

- The family-media API (`family-api-laravel`) reads
  `/opt/secrets/family-media/api-laravel.env` through `env_file`
  (`required: false`), `ubuntu` `0600`. Its source of truth is SSM
  `/env/family-media/api`; every deploy pulls it (see "Env files from SSM").
  Do not hand-edit it. The retired Express API's
  `/opt/secrets/family-media/.env` stays on the host, unused, for a rollback;
  nothing mounts it.
- The family API's CloudFront origin secret lives in
  `/opt/secrets/family-media-origin/origin-secret.map`, mounted read-only into
  nginx only (see "Family API on Laravel").
- The memorial API reads `/opt/secrets/aiqiuqi-memorial/api.env` through
  `env_file`. Its source of truth is SSM `/env/aiqiuqi-memorial/api`; every
  deploy pulls it (see "Env files from SSM"). Do not hand-edit it. (The media worker and
  its `worker.env` were retired on 2026-11-19 by aiqiuqi-memorial Part A; a
  leftover `worker.env` and `MEMORIAL_WORKER_TAG` line in `.env` are unused and
  may be deleted.)
- The Day and You storefront is static (S3 + CloudFront) and has no runtime
  or secrets on this host.
- SecureVault (`securevault-api` and its scheduler) reads everything from
  `/opt/secrets/securevault/api.env` through `env_file` (`required: false`),
  `ubuntu` `0600` in an `ubuntu` `0700` directory; written only by
  `scripts/refresh-securevault-secrets.sh` from SSM `/securevault/prod/*`
  (see "SecureVault env file"). Do not hand-edit it.
- The Day and You API (`dayandyou-api-staging` and its scheduler) reads
  everything from `/opt/secrets/dayandyou-api/staging.env` through `env_file`
  (`required: false`, so a missing file breaks only those two services, never
  `docker compose config` for the others). `ubuntu` `0600` in an `ubuntu`
  `0700` directory; written only by `scripts/refresh-dayandyou-api-secrets.sh`
  from SSM `/dayandyou-api/<env>/*`. Do not hand-edit it.
- The Day and You CloudFront origin secret lives in
  `/opt/secrets/dayandyou/origin-secret-staging.map` (see "Day and You API
  origin"), mounted read-only into nginx only.
- PostgreSQL runs natively on Lightsail. Its backup, archival, and restore
  tooling lives in the private `aws-infrastructure` repository, not here, and
  it is not a Compose service.
- Certbot state lives under `/etc/letsencrypt`; ACME challenge files live at
  `/var/lib/homelab-acme` and are mounted read-only into Docker nginx.

## Env backups in SSM

Every service's whole env file is also kept in SSM Parameter Store, so a lost
host or a broken hand edit can be undone without reassembling it key by key.
`scripts/env-to-ssm.sh` writes the backup and checks it. `scripts/ssm-to-env.sh`
restores it. For securevault, dayandyou, zenvora-admin and the origin secret
this is a copy of the files, not where they come from: their refresh scripts
still write them from `/<product>/prod/*`. For the family and memorial APIs
it is the source: see "Env files from SSM".

### Naming and contents

| Parameter (`/env/` + …) | Source file under `/opt/secrets/` |
| --- | --- |
| `family-media/api` | `family-media/api-laravel.env` |
| `aiqiuqi-memorial/api` | `aiqiuqi-memorial/api.env` |
| `securevault/api` | `securevault/api.env` |
| `dayandyou-api/staging` | `dayandyou-api/staging.env` |
| `zenvora-admin/app` | `zenvora-admin/.env` |
| `family-media/origin-secret` | `family-media-origin/origin-secret.map` (the nginx map line, stored as is) |
| `family-media/express-legacy` | `family-media/.env`, optional: skipped by `all` when the file is gone. Delete both of its parameters when the Express rollback window closes. |

The table is `ENVSSM_SERVICES` in `scripts/lib/env-ssm-lib.sh`; add a service there.

Each file becomes two SecureStrings (default `aws/ssm` key, Standard tier,
so each value can be at most 4096 bytes):

- `/env/<service>` holds every line in file order, except the long ones.
  Each long line is replaced by a marker `#env-ssm:pem KEY`.
- `/env/<service>-pem` holds the long lines, in order. A line is long when it is
  `KEY=value` (or `export KEY=value`) and the value is over 512 characters
  (CLOUDFRONT_PRIVATE_KEY, FM_HANDOFF_PRIVATE_KEY_PEM). Routing is by length
  only: a short public-key PEM stays in the main part. Two one-line
  RSA-2048 private keys already make `-pem` about 3550 of its 4096 bytes.
- Both values start with a header line and end with `#env-ssm end`. The main
  header records the file's sha256, whether it ends with a newline, and the
  number of long lines. Comments, blank lines, duplicate keys and lines that
  are not `KEY=value` are kept byte for byte and in place, so the restored
  file is identical to the source. A file that already has a line starting
  with `#env-ssm` is refused.
- A file containing a CR byte is refused, in `--dry-run` too. The error names
  the line numbers, never the content. The AWS CLI reads `--value file://` in
  text mode and turns `\r\n` and a lone `\r` into `\n`, so such a file could
  never verify. Convert it to LF first (and check the service still reads it).
- `-pem` is always written, with zero lines when nothing is long. That way a
  key removed from the file never lives on in SSM as a stale secret, and a
  restore always reads exactly two parameters.
- If either part would be over 4096 bytes, the backup refuses before
  writing anything. It never falls back to the Advanced tier, and it never
  splits into a third parameter. Fix it by moving a value out of the file, not
  by changing the tier. `--dry-run` prints each part's bytes and headroom.
- Tags: `env-ssm-source` (the path), `env-ssm-part` (`main` or `pem`) and
  `env-ssm-format` (`1`). No hash tag: tags are readable without decrypt
  rights, so a hash there would fingerprint the file. The file's sha256 is
  inside the encrypted main value. The description names the path. A value
  never goes into a tag, a description, a command line (the scripts pass it as
  `file://` from a `0700` temp dir, removed on every exit the shell sees), or
  the output. The temp dir is under `$TMPDIR` when it is set, else
  `/dev/shm` when writable, else `/tmp` (under `sudo`, as the deploys run
  it, `TMPDIR` is reset, so `/dev/shm`). `env-edit.sh` puts `/dev/shm`
  first, then `$TMPDIR`, then `/tmp`. The scripts print only names, byte sizes, versions and hashes.
  AWS error text is cut down to the error code, because it can quote the request.

The per-service read profiles must **not** get `/env/*`. A parameter there
holds a service's entire env, and all of them together are every secret on the
host. The one exception: `family-ssm` and `memorial-ssm` may read exactly
their own service's pair (`/env/family-media/api` and `-pem`,
`/env/aiqiuqi-memorial/api` and `-pem`), because their deploys pull it. They
get nothing else under `/env/`. `securevault-ssm`, `dayandyou-api-ssm` and
`zenvora-admin-ssm` get nothing under `/env/`.

### Writer credential (temporary)

The CEO creates a dedicated IAM user `env-backup-temp` (access key only, no
console) with this inline policy and nothing else. The scripts call only
`PutParameter`, `GetParameter` and `AddTagsToResource`; `GetParameters` and
`ListTagsForResource` are there for a manual check. No KMS statement is
needed: the AWS-managed `aws/ssm` key's policy already allows in-account
principals to use it through SSM. `env-edit.sh` also calls
`sts:GetCallerIdentity` and refuses unless the ARN ends in
`:user/env-backup-temp`. That call needs no IAM permission, so the user name
must stay exactly `env-backup-temp` (the constant `ENVSSM_WRITER_USER` in
`scripts/lib/env-ssm-lib.sh`).

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EnvBackupsOnly",
      "Effect": "Allow",
      "Action": [
        "ssm:PutParameter",
        "ssm:GetParameter",
        "ssm:GetParameters",
        "ssm:AddTagsToResource",
        "ssm:ListTagsForResource"
      ],
      "Resource": "arn:aws:ssm:ap-southeast-2:198075950569:parameter/env/*"
    }
  ]
}
```

On the host, as the user who runs the scripts (`ubuntu`, not root; a file
`ubuntu` cannot read is read with `sudo cat`):

```bash
aws configure --profile env-backup-temp     # region ap-southeast-2, output text
```

Neither script has a default profile. Pass `--profile env-backup-temp`, or set
`AWS_PROFILE`. The region is `ap-southeast-2` unless `AWS_REGION` says
otherwise.

### Back up and verify

```bash
cd /opt/homelab-infra
scripts/env-to-ssm.sh --dry-run all                          # names, sizes, headroom; no AWS call
scripts/env-to-ssm.sh --profile env-backup-temp all          # write, read back, compare sha256 (canonical services skipped)
scripts/env-to-ssm.sh --profile env-backup-temp --verify-only all   # later: does SSM still match the files?
```

The family and memorial APIs are never backed up this way: `/env` is their
source (see "Env files from SSM"). Writing the host file over it would
silently revert an `env-edit.sh` change that the next deploy has not pulled
yet. A backup of either refuses, and `all` skips both with a note.
`--dry-run` and `--verify-only` still work for them. `--verify-only` tells
whether the host file still equals `/env`.

A backup reads both parameters back, reassembles them and compares the sha256
with the file. Any mismatch, a missing required file, or an oversize part
exits non-zero, and `all` names the services that failed. The others still
run. The `-pem` part is written before the main part, so a run cut off
between the two leaves a new `-pem` beside the old main part. The restore
refuses that pair, because its hash disagrees with the one in the main part.
Re-run the backup, or restore the previous pair by version (below). Each run
prints both versions. They stay equal only while every run wrote both parts.

**Rotation:** after any change to one of the backed-up files (a refresh
script, a redeploy that rewrites it, a rotated key), re-run the backup for
that service. `--verify-only all` shows which backups are stale. For the two
canonical services it works the other way round: change `/env` with
`env-edit.sh`, and the deploy changes the file.

### Restore drill

Restore into a scratch path and compare hashes. Never `cat` the file. The
restore prints the versions it read. `--print-sha` adds the file's sha256,
for drills only; the deploys never pass it.

```bash
D=$(mktemp -d /dev/shm/drill.XXXXXX)                         # 0700, RAM
scripts/ssm-to-env.sh --profile env-backup-temp --print-sha --target "$D/api.env" securevault/api
sudo sha256sum /opt/secrets/securevault/api.env              # must equal the printed sha256
rm -rf "$D"
```

A real restore writes the service's own path. A non-empty existing file is
refused unless `--force` is given:

```bash
scripts/ssm-to-env.sh --profile env-backup-temp --force family-media/api
```

An older pair, e.g. after a backup that was cut off (the versions are in the
backup's output):

```bash
scripts/ssm-to-env.sh --profile env-backup-temp --version 3 --target "$D/api.env" family-media/api
scripts/ssm-to-env.sh --profile env-backup-temp --version 3 --pem-version 2 --target "$D/api.env" family-media/api
```

`--version N` reads `<name>:N` for both parts; `--pem-version M` overrides
the `-pem` part's version. A wrong pairing fails the hash check and writes
nothing.

The restore refuses to write anything if the reassembled file does not match
the sha256 recorded at backup. It writes a `0600` temp file in the target's
directory and `mv`s it into place. With `--force`, the replaced file is first
copied to a `0600` `<target>.bak-<UTC timestamp>` with its owner, using the
same naming as the refresh scripts. Nothing prunes it unless
`--keep-one-backup` is given (the deploys give it: every older
`<target>.bak-<UTC timestamp>` is removed after the replace). Delete it once
the restore is confirmed. `--if-changed` leaves a file with the same content
alone, even if its owner or mode drifted; fix those by hand. Owner and mode: `--owner`/`--mode` when given,
else those of the replaced file, else the invoking user (`SUDO_USER` under
sudo) and `0600`. Neither a given nor an inherited mode may give "other" any
access: `--mode 0644` is refused, and an inherited `0644` becomes `0640` (and
is reported). When the target directory is not writable, the install steps
use `sudo`. Restart the service's containers afterwards
(`docker compose up -d --no-deps --force-recreate <service>`).

### Afterwards: remove the temporary credential

The writer profile can read every env backup. Once the run is done:

1. On the host, delete the `[env-backup-temp]` section from
   `~/.aws/credentials` and the `[profile env-backup-temp]` section from
   `~/.aws/config` of the user that ran `aws configure`, and check that
   `aws configure list-profiles` no longer shows it.
2. In IAM, delete the access key of `env-backup-temp`, then the user.

The next backup (rotation, drill) creates a fresh temporary user the same way.

## Env files from SSM

For two services the `/env` pair is where the env file comes from, not a copy:

| Service | Host file | Source | Deploy's read profile |
| --- | --- | --- | --- |
| `family-media/api` | `/opt/secrets/family-media/api-laravel.env` | `/env/family-media/api` + `-pem` | `family-ssm` |
| `aiqiuqi-memorial/api` | `/opt/secrets/aiqiuqi-memorial/api.env` | `/env/aiqiuqi-memorial/api` + `-pem` | `memorial-ssm` |

The table is `ENVSSM_CANONICAL` in `scripts/lib/env-ssm-lib.sh`.

**Deploy.** The first step of `deploy-family-api-laravel.sh` and
`deploy-memorial-api-laravel.sh`, before the env-file shape check, is

```bash
sudo env PATH="$PATH" AWS_SHARED_CREDENTIALS_FILE=/home/ubuntu/.aws/credentials AWS_CONFIG_FILE=/home/ubuntu/.aws/config \
  scripts/ssm-to-env.sh --profile <read profile> --target <host file> --force --if-changed --keep-one-backup --check-shape <service>
```

It reads the current version of both parts first (no decryption) and then
fetches exactly those versions, so the two parts always belong together and
the log can name them.

- **Fail closed.** If either part cannot be read, or the reassembled file
  does not match its recorded sha256, or it is not blank lines, comments and
  `KEY=value` only (`--check-shape`, checked on the staged copy, line numbers
  only), the deploy stops with "…; nothing was changed". That happens before the image pull, preflight, dump, migration
  and swap. The host file is left byte for byte as it was, with no `.bak`. The deploy's
  own shape check still runs afterwards, as a second line.
- **Identical file.** A host file that already equals `/env` is not touched:
  no rewrite, no `.bak`, owner and mode unchanged (a drifted owner or mode is
  not fixed either). The log says `<file> unchanged (/env/<svc> vN,
  /env/<svc>-pem vM)`. The rest of the deploy runs exactly as before.
- **Changed file.** The new file is installed atomically with the old file's
  owner and mode, and the old file becomes `<file>.bak-<UTC stamp>`. Every
  older `<file>.bak-<UTC stamp>` is removed, so exactly one remains. This is
  the refresh scripts' rotation. Other names, such as `.bak-manual`, are left
  alone. The log says `changed: installed <file> from /env/<svc> vN,
  /env/<svc>-pem vM, <bytes> bytes (hash verified)`.
- **Rollback.** If the release fails readiness after the swap and the pull
  had replaced the file, the rollback first puts the `.bak` back (`0600`, the
  file's owner), so the previous release runs with the env it ran with. It
  prints a `WARNING`: the host file now differs from `/env` until that is
  fixed with `env-edit` and redeployed.
- Then `scripts/env-ssm-mirror-check.sh` compares the per-key parameters
  (below) with the pulled file. It never changes anything and never fails the
  deploy.
- The deploys no longer run `refresh-family-media-secrets.sh`,
  `refresh-memorial-secrets.sh` or `refresh-memorial-laravel-secrets.sh`.
  Those scripts, and `refresh-memorial-aws-credentials.sh`, now refuse the two
  canonical files before fetching anything (`secretlib_refuse_canonical` in
  `scripts/lib/secret-file-lib.sh`, which takes the paths from the env-ssm
  service table and also catches a symlink to them).
- No hash of the env file reaches the deploy log (the memorial's streams to
  GitHub Actions): only versions, byte counts and "hash verified".

**Edit.** `scripts/env-edit.sh` is the only way to change these files. Run it
as `ubuntu` on the host, with the temporary writer credential (see "Writer
credential (temporary)"; create it for the edit and remove it afterwards):

```bash
cd /opt/homelab-infra
scripts/env-edit.sh --profile env-backup-temp family-media/api                          # $EDITOR, then asks
scripts/env-edit.sh --profile env-backup-temp --from-file /dev/shm/new.env --yes aiqiuqi-memorial/api   # scripted
```

It does these steps in order:

1. Confirms with `aws sts get-caller-identity` that the profile is the IAM
   user `env-backup-temp`. This needs no IAM permission. Any other identity is
   refused before anything is read.
2. Reads both parts' current versions and fetches exactly those into a
   `0700` directory under `/dev/shm`, and checks the sha256.
3. Opens the plain file in `$EDITOR`, or takes `--from-file`. A
   `--from-file` source readable by group or others is refused, and env-edit
   reminds you to delete the source. The editor runs with `HOME`,
   `XDG_STATE_HOME`, `XDG_DATA_HOME` and `XDG_CACHE_HOME` inside the work
   directory. vi, vim and nvim also get `-n -i NONE '+set noundofile nobackup
   nowritebackup'`: no swap, viminfo/shada, undo or backup copy of the
   plaintext.
4. Refuses: a CR byte, a `#env-ssm` line, a line that is not blank, a comment
   or `KEY=value` (no `export`; `envssm_check_shape`, the same rule as the
   deploy's shape check), a key repeated more often than it already was, an
   empty file, and either part over 4096 bytes after the split. Refusals name
   line numbers and keys only.
5. Prints the key names that were added, removed or changed. It never prints
   a value.
6. When the edit touches `FM_HANDOFF_KEY_ID` or `FM_HANDOFF_PRIVATE_KEY_PEM`
   (family) or `MEMORIAL_HANDOFF_PUBLIC_KEYS` (memorial), it fetches the other
   service's pair (the writer can read both). It derives the public key from
   family's private key with `openssl` and refuses unless that key and
   family's kid are both in memorial's list. Refusals name keys only.
   `--allow-handoff-mismatch` overrides; the rotation below never needs it.
7. Asks for confirmation. `--yes` skips the prompt, with `--from-file` only.
8. Re-reads both versions and refuses if either moved since step 2, so
   another edit is never undone. SSM has no conditional write, so a write
   landing between this check and the put (well under a second) is not
   caught. The printed versions and the next deploy's log show it.
9. Writes `-pem`, then the main part, with the same code and format as
   `env-to-ssm.sh`.
10. Reads both parts back and checks the sha256.
11. Prints the new versions.

The work directory is removed on every exit the shell sees, an interrupt
included. A `SIGKILL` (or a crash of the host) skips that: the plaintext stays
in `/dev/shm/env-ssm.*` until the next reboot. Check for leftovers with
`ls -d /dev/shm/env-ssm.*` after an aborted session, and `rm -rf` them. The
writer must be passed as `--profile`: `AWS_PROFILE` is ignored, and the read
profiles are refused. Only the services in the table above are accepted.

The host file changes at the next deploy. To apply an edit now, without a
release:

```bash
sudo env AWS_SHARED_CREDENTIALS_FILE=/home/ubuntu/.aws/credentials AWS_CONFIG_FILE=/home/ubuntu/.aws/config \
  scripts/ssm-to-env.sh --profile memorial-ssm --force --if-changed --keep-one-backup aiqiuqi-memorial/api
docker compose up -d --no-deps --force-recreate memorial-api-laravel memorial-api-laravel-scheduler
```

For the family API, use `family-ssm`, `family-media/api` and
`family-api-laravel`.

Do not hand-edit the host file. The next deploy replaces it with `/env` and
the change is lost (its `.bak` keeps it until the deploy after). The refresh
scripts refuse it.

### Per-key parameters

**Decision: `/env` is the only source for these two files.** Before this
change, the deploys overwrote some keys from per-key parameters after the env
was in place:

- family: `FM_HANDOFF_KEY_ID` and `FM_HANDOFF_PRIVATE_KEY_PEM`, from
  `/family-media/prod/*`.
- memorial: the CloudFront pair, the six `MEMORIAL_*` handoff keys and
  `MEMORIAL_HANDOFF_TENANT`, from `/aiqiuqi-memorial/preview/*`. `APP_KEY`
  came from `/aiqiuqi-memorial/preview/APP_KEY`.

Keeping both would make the file differ from `/env` on every deploy, and the
next deploy would revert any `env-edit`. Merging the per-key values over
`/env` was rejected for the same reason: two sources for one key means every
rotation needs both, and an edit through `env-edit` would be silently
overridden. So the refreshes no longer run for these files.

The per-key parameters are **kept**, as mirrors (`ENVSSM_MIRRORS` in the lib),
because something other than this deploy still reads them or rotates into
them:

- The memorial side of the family handoff, through
  `MEMORIAL_HANDOFF_PUBLIC_KEYS`.
- The memorial site.
- The rotation tooling, for example `refresh-memorial-aws-credentials.sh`,
  which reads `API_AWS_*` (written into the file by hand until now).

They are no longer read into these two files. The read profiles
(`family-ssm`, `memorial-ssm`) must keep their per-key read grants
(`/family-media/prod/*`, `/aiqiuqi-memorial/preview/*`) for the mirror check;
the new `/env` grant is added next to them, not instead of them.
`env-ssm-mirror-check.sh` runs
in every deploy and prints a `WARNING` naming the key and the parameter when
a mirror differs from the pulled file, or cannot be read. `/env` still wins,
and the deploy goes on. `env-edit` reminds you when you change a mirrored key.
A warning means a rotation updated only one side. Fix whichever side is
stale.

**Rotation procedure** (any mirrored key):

1. Create the new value (key pair, IAM access key, `APP_KEY`, …), validated as
   before. For example, `php artisan key:generate --show` for `APP_KEY`, or
   an `AKIA…`/40-character pair for the AWS credentials.
2. Write it into the file with `env-edit.sh --profile env-backup-temp
   <service>`. The diff must list only the keys you meant to change.
3. Update the mirror parameter to the same value (`aws ssm put-parameter
   --overwrite`, by whoever owns that path), so other readers and the next
   mirror check agree.
4. Deploy, or apply now (above). The deploy log must show `0 differ` for the
   service's mirrors.
5. Retire the old value: deactivate the old IAM key, remove the old public
   key, and so on.

**Handoff key pair (family signs, memorial verifies):**

Each step passes env-edit's cross-check without an override:

1. Add the new public key to `MEMORIAL_HANDOFF_PUBLIC_KEYS` (memorial
   `env-edit` and its mirror), and deploy the memorial.
2. Switch `FM_HANDOFF_KEY_ID` and `FM_HANDOFF_PRIVATE_KEY_PEM` (family
   `env-edit` and both mirrors), and deploy the family.
3. Remove the old public key from the memorial, and deploy.

Two one-line RSA-2048 private keys already fill most of the family's `-pem`
part, so keep the old private key out of the family file.

**Alerts.** An EventBridge stack (aws-infrastructure) emails the CEO on every
write under `/env/*`, and on every read under `/env/*` by any identity other
than the `family-ssm` and `memorial-ssm` users. So:

- The deploys' reads under those two profiles are expected and silent.
- Every `env-edit` emails twice: it reads with the writer, then writes.
- A restore drill or `--verify-only` with `env-backup-temp` emails too.
- An `/env` email nobody can account for is an incident.

### Rollout (the CEO's steps)

1. **IAM.** Apply the env-ssm read policies from aws-infrastructure
   `policies/`. They give `family-ssm` and `memorial-ssm` `ssm:GetParameter`
   on exactly their own service's two `/env` ARNs. A versioned read
   (`name:N`) is authorised against the same ARN. No policy is defined in
   this repository. Then verify on the host, as `ubuntu`, from
   `/opt/homelab-infra` (`ssm-to-env.sh` is already on `main`):

   ```bash
   D=$(mktemp -d /dev/shm/envchk.XXXXXX)          # 0700, RAM
   # positive: each profile reads its own pair, hash matches the live file
   scripts/ssm-to-env.sh --profile family-ssm   --target "$D/f.env" family-media/api
   sudo sha256sum /opt/secrets/family-media/api-laravel.env      # = printed sha256
   scripts/ssm-to-env.sh --profile memorial-ssm --target "$D/m.env" aiqiuqi-memorial/api
   sudo sha256sum /opt/secrets/aiqiuqi-memorial/api.env          # = printed sha256
   # negative: each must fail with AccessDeniedException, nothing written
   scripts/ssm-to-env.sh --profile family-ssm   --target "$D/x.env" aiqiuqi-memorial/api
   scripts/ssm-to-env.sh --profile memorial-ssm --target "$D/y.env" family-media/api
   scripts/ssm-to-env.sh --profile family-ssm   --target "$D/z.env" securevault/api
   ls "$D"                                                       # f.env m.env only
   rm -rf "$D"
   ```

   These commands run from `main`, before the merge, whose `ssm-to-env.sh`
   prints the sha256 by default. (After the merge, add `--print-sha`.)
   If a printed sha256 differs from the live file, the version 1 backup is
   stale. A refresh or a hand edit happened since the backup was taken.
   Re-run `scripts/env-to-ssm.sh --profile env-backup-temp <service>` from
   `main` before merging. After the merge it refuses canonical services; use
   `env-edit.sh --from-file` with an owner-only copy of the live file
   instead. Otherwise the first deploy installs the older file. When they
   match, the first deploy of each service reports "unchanged".
2. **Merge** this branch.
3. **Family.** Run a deploy on the host (the gate or
   `scripts/deploy-family-api-laravel.sh <sha>`). Expect "already matches …
   unchanged (…/api v1, …/api-pem v1)" and `mirrors: 2 match, 0 differ`.
4. **Memorial.** Deploy through the normal GitHub dispatch of
   memorial-api's `deploy.yml`. Expect "unchanged". Any mirror `WARNING`
   (for example, the `API_AWS_*` mirrors were never synced with the file)
   needs a follow-up from the rotation procedure. It does not block.

**Rollback.**

- **Code:** revert the merge. The deploys run the per-key refreshes again,
  over the last pulled file.
- **Content:** make an older version the latest again. The deploy always
  pulls the latest, so a `--force` restore of an old version alone would be
  undone by the next deploy:

  ```bash
  D=$(mktemp -d /dev/shm/envrb.XXXXXX)
  scripts/ssm-to-env.sh --profile env-backup-temp --version N --target "$D/old.env" family-media/api
  scripts/env-edit.sh --profile env-backup-temp --from-file "$D/old.env" --yes family-media/api
  rm -rf "$D"
  ```

  Then deploy, or apply now. The previous host file is also in its one
  `.bak-<stamp>`.

## `scripts/` — host tooling

| Script | What it does |
| --- | --- |
| `docker-prune.sh` | Keeps, per service, the image `.env` pins plus the newest `IMAGE_KEEP_GOOD` (default 3) known-good releases from `.image-pins/`. Removes every other image of the repositories it manages, plus dangling layers. That is the rollback window. It removes nothing while any service is unpinned or any current pin does not resolve to a local image, runs under the pins lock, never touches other repositories, exits non-zero if a repository cannot be listed, and `DRY_RUN=1` previews. Meant to replace each product's age-based `docker image prune -af --filter until=48h`, which deletes other products' previous releases; no product calls it yet (Rollout step 4). |
| `image-pins.sh` | `seed`, `check`, `get`, `promote`, `rollback <svc> <bad sha>`: the only writer of the pinned image values (see Images and tags). A lock left by a killed run is cleared automatically. |
| `refresh-dayandyou-api-secrets.sh <staging\|prod>` | Writes the Day and You Laravel API's whole env file, `/opt/secrets/dayandyou-api/<env>.env`, from SSM `/dayandyou-api/<env>/*` (profile `dayandyou-api-ssm`). Refuses a missing required key, an unknown extra one, a prod `SITE_PASSWORD`, a partial `FRONTEND_REBUILD_*` set, or a value of the wrong shape (test vs live Stripe key, `APP_KEY`, URLs, minimum lengths, line breaks or single quotes). Values are written `KEY='value'`, which Compose's `env_file` takes literally. Run by the API deploy on every staging deploy (`sudo -n`), creates the file on first run. |
| `refresh-family-media-secrets.sh [file]` | Pulls the family-media handoff key id and private key from SSM `/family-media/prod/*` into the Express API's `/opt/secrets/family-media/.env` (its only target). Refuses the Laravel API's `api-laravel.env`, which comes from `/env` (see "Env files from SSM"). |
| `refresh-memorial-aws-credentials.sh` | Pulls the memorial API's AWS credentials from SSM Parameter Store into its env file (the media worker was retired). Refuses `api.env`, which comes from `/env` (see "Per-key parameters"): rotate with `env-edit.sh`. |
| `refresh-securevault-secrets.sh` | Writes SecureVault's whole env file, `/opt/secrets/securevault/api.env`, from SSM `/securevault/prod/*` (profile `securevault-ssm`), deriving `ALLOWED_EXTENSION_ORIGINS` from `EXTENSION_IDS`. Refuses a missing required key, an unknown extra one, a partial `GOOGLE_*` set, `PHOTO_S3_*` without `OBJECT_STORE`, or a value of the wrong shape (secret lengths, WebAuthn RP ID and origins, URLs, SMTP port, extension ids, line breaks or single quotes). Written `KEY='value'`. Run by SecureVault's deploy on every backend deploy (`sudo -n`); creates the file on first run. |
| `refresh-memorial-secrets.sh` | Pulls the CloudFront media signing key pair and the family-media handoff settings from SSM into the memorial API env file, and writes the constant `MEMORIAL_HANDOFF_TENANT=aiqiuqi`. Refuses `api.env`, which comes from `/env` (see "Env files from SSM"); no deploy runs it. |
| `refresh-memorial-laravel-secrets.sh` | Writes the Laravel memorial API's `APP_KEY` (SSM `/aiqiuqi-memorial/preview/APP_KEY`) into the same api.env; refuses anything but `base64:` + 32 bytes. Refuses `api.env`, which comes from `/env` (see "Env files from SSM"); no deploy runs it. |
| `family-deploy-gate.sh` | The forced command of the family-media-api deploy key, installed as `/usr/local/sbin/family-deploy-gate` (see "Family API on Laravel"). Allows only `deploy-family-api-laravel <release sha> <homelab sha>`, and only when the homelab sha is origin/main's tip; fast-forwards to it and hands over to the next script. |
| `deploy-family-api-laravel.sh` | The Laravel family-media deploy on the host: whole `api-laravel.env` from `/env/family-media/api` (fail closed), mirror check, env-file shape, pull, preflight, pre-migration dump (root `0700` `/opt/backups/family-media-premigrate`, files `0600` from creation, verified with `pg_restore --list`, 14 days), migration, swap, readiness of both FPM pools, pin, image cleanup. Rolls an unready release back to the pinned one. |
| `memorial-deploy-gate.sh` | The forced command of the memorial-api deploy key, installed as `/usr/local/sbin/memorial-deploy-gate` (see "Memorial API on Laravel"). Allows only `deploy-memorial-api-laravel <release sha> <homelab sha>`, and only when the homelab sha is origin/main's tip; fast-forwards to it and hands over to the next script. |
| `deploy-memorial-api-laravel.sh` | The Laravel memorial deploy on the host: whole `api.env` from `/env/aiqiuqi-memorial/api` (fail closed), mirror check, env-file shape, pull, preflight, pre-migration dump, migration, swap of both services, readiness of both FPM pools, pin, prune. Rolls an unready release back to the previous one. |
| `dayandyou-deploy-gate.sh` | The forced command of the Day and You API deploy key, installed as `/usr/local/sbin/dayandyou-deploy-gate` (see "Day and You API deploys"). Allows only `deploy-dayandyou-api[-staging] <release sha> <homelab sha>`, and only when the homelab sha is origin/main's tip; fast-forwards to it and hands over to the next script. |
| `deploy-dayandyou-api.sh` | The Day and You API deploy on the host (moved from day-and-you-api `api-deploy.sh`): lock, SSM secrets refresh, preflight, pre-migration backup, one-off migration, up, readiness through FPM and nginx, rollback, staging password-gate probe, staging pin. |
| `zenvora-admin-deploy-gate.sh` | The forced command of the zenvora-admin deploy key, installed as `/usr/local/sbin/zenvora-admin-deploy-gate` (see "zenvora-admin deploys"). Allows only `deploy-zenvora-admin <release sha> <homelab sha>`, as above. |
| `deploy-zenvora-admin.sh` | The zenvora-admin deploy on the host (moved from zenvora-admin's `ci.yml` heredoc): pull, data-dir ownership, `.env` tag, up, health check, rollback to the previous tag, 48h prune. |
| `securevault-deploy-gate.sh` | The forced command of the SecureVault backend deploy key, installed as `/usr/local/sbin/securevault-deploy-gate` (see "SecureVault deploys"). Allows only `deploy-securevault <release sha> <homelab sha>`, as above. |
| `deploy-securevault.sh` | The SecureVault API deploy on the host (moved from securevault-framework's `deploy.yml` ssh script): SSM secrets refresh, pull, revision label and digest, preflight, pre-migration `pg_dump` (verified with `pg_restore --list`, 14 days), `securevault:migrate`, up, `/readyz`, promote, 48h prune; rolls an unready release back to the running SHA-tagged image. |
| `deploy-provenance.sh` | Installed root-owned as `/usr/local/sbin/deploy-provenance`; the gates run it with `sudo -n` (see "Release provenance"). `fetch <app>` / `check <app> <sha>`: the release must be a commit made on the app repository's `main` (its first-parent chain: tip or older), checked against a bare mirror fetched with a read-only deploy key; fails closed when the fetch fails. `fetch-branches` / `check-branch`: any branch, for Day and You staging only. |
| `deploy-key-rotate.sh <app> --dry-run\|--apply\|--confirm-added` | Run on the host with `sudo bash` (see "Deploy keys: rotate, revoke, recover"). Rotates one app's read-only provenance key: `--apply` puts a new key beside the live one and prints its public half and the `gh api` command that adds it read-only; `--confirm-added` tests a fetch of `main` with it, archives the old key under `/etc/deploy-provenance/archive/`, swaps, and prints the command that deletes the old key on GitHub. `--dry-run` changes nothing and names the key that would be retired. Refuses unknown apps; prints only public keys and fingerprints; a repeated step is a no-op. |
| `image-revision.sh <repository> <sha>` | Run by the family-media, zenvora-admin, Day and You and SecureVault deploys after the pull: refuses an image whose `org.opencontainers.image.revision` label is not the release, or that has no registry digest; prints the digest the deploy then runs and pins. |
| `refresh-zenvora-admin-secrets.sh` | Pulls zenvora-admin's 13 secrets from SSM into its env file: GitHub App credentials, SES SMTP credentials, token-encryption key, whitelisted user ID, plus two tokens for external read-only APIs (a fine-grained GitHub alert-check PAT covering all ZenvoraAI-owned tracked repos, and a classic PAT for GHCR package listing since neither GitHub Apps nor fine-grained PATs expose an org-level Packages permission). `CLOUDFLARE_API_TOKEN` was dropped on 2026-12-12: it was never created in SSM, so every run failed (found by the DR rebuild drill); a line already in the env file is left untouched. Same pattern as the memorial scripts, for the same reason. |
| `env-to-ssm.sh [--dry-run\|--verify-only] <service\|all>` | Refuses (and `all` skips) the canonical family and memorial files in backup mode. Backs up a whole env file into SSM `/env/<service>` and `/env/<service>-pem` (SecureString, Standard tier), then reads both back and checks the sha256 (see "Env backups in SSM"). Needs an explicit `--profile` or `AWS_PROFILE`. |
| `ssm-to-env.sh [--target path] [--force [--if-changed] [--keep-one-backup]] [--check-shape] [--print-sha] [--version N] <service>` | Restores an env file from those two parameters (at the versions read first), atomically, after checking the sha256 recorded at backup. Refuses to overwrite a non-empty file without `--force`, and with it keeps a `0600` `.bak-<timestamp>`. `--if-changed` leaves an identical file alone; `--keep-one-backup` prunes older `.bak-<timestamp>` files; `--check-shape` refuses a stored file that is not `KEY=value` before touching the target; `--print-sha` adds the file's sha256 (drills only). `--version` restores an older pair. |
| `env-edit.sh --profile WRITER [--from-file F [--yes]] [--allow-handoff-mismatch] <service>` | Edits a canonical env file in SSM (family and memorial APIs only): writer identity check, fetch and verify, `$EDITOR`, validate, key-names-only diff, handoff cross-check, confirm, version-race check, write in the env-to-ssm format, read back (see "Env files from SSM"). |
| `env-ssm-mirror-check.sh --profile P <service> <file>` | Run by those two deploys: warns, by name, when a per-key mirror parameter differs from the pulled file. Never changes or fails anything. |
| `reload-nginx-after-cert-renewal.sh` | Certbot deploy hook; reloads the `nginx` container after a renewal. |

The refresh scripts exist because hand-copying a secret through a
terminal is a failure mode that can sit silently broken for a long time
before anything notices — see the private `aws-infrastructure` repo,
`docs/homelab-infra-incidents.md`, for what that cost once. The scripts
remove the hand.

Fetching from SSM only moves *where* a value is typed. The validation is the
actual guard: each script refuses to write a value that is not shaped like the
credential it claims to be, and it validates **both** files before writing
either. A per-file check as it goes would leave the API holding a fresh key and
the worker holding a placeholder — harder to notice than either file being
plainly wrong.

Both run under `sudo` while Compose does not, so they restore the original
owner after rewriting; a root-owned env file would lock Compose out of a file it
could read a moment earlier.

## `tests/`

These run on a workstation or on the host and assert properties of this
repository, not of a live deployment:

```bash
bash tests/verify-container-log-limits.sh    # every service bounds its log
bash tests/verify-email-rate-limits.sh       # nginx limits + TRUST_PROXY reaches the container
bash tests/verify-certbot-webroot.sh         # the webroot renewal path is intact
bash tests/verify-memorial-credential-refresh.sh  # refuses the canonical api.env before fetching
bash tests/verify-memorial-laravel-secret-refresh.sh  # refuses the canonical api.env before fetching
bash tests/verify-memorial-api-laravel.sh    # Laravel memorial FPM only over its socket volume; client IP only from $remote_addr
bash tests/verify-memorial-laravel-deploy.sh  # nothing swapped before preflight+dump+migrate; unready release rolled back, never pinned
bash tests/verify-memorial-deploy-gate.sh    # the deploy key runs one command, from the approved homelab main tip only
bash tests/verify-family-api-laravel.sh      # Laravel family FPM only over its socket volume, no scheduler; client IP only from $family_client_ip
bash tests/verify-family-api-origin.sh       # family-api.valtou.com: secret/viewer gate before limit_req, viewer-keyed throttles, only /api/
bash tests/verify-family-laravel-deploy.sh   # nothing swapped before preflight+dump+migrate; unready release rolled back, never pinned
bash tests/verify-family-deploy-gate.sh      # the family deploy key runs one command, from the approved homelab main tip only
bash tests/verify-dayandyou-deploy-gate.sh   # the Day and You deploy key runs two commands (staging, production), from the approved homelab main tip only
bash tests/verify-dayandyou-api-deploy.sh    # arguments only, no pull, gate lock kept, refresh before docker, backup before migrate, rollback, no secret leaked
bash tests/verify-zenvora-admin-deploy-gate.sh  # the zenvora-admin deploy key runs one command, from the homelab main tip only
bash tests/verify-zenvora-admin-deploy.sh    # 40-hex release, no pull, healthy tag persisted, unhealthy one rolled back
bash tests/verify-securevault-deploy-gate.sh  # the SecureVault deploy key runs one command, main releases only, from the homelab main tip only
bash tests/verify-securevault-deploy.sh      # refresh first, labelled release by digest, backup before securevault:migrate, rollback to the running SHA image
bash tests/verify-deploy-provenance.sh       # only main (or older first-parent main) commits pass; staging any branch; a failed fetch or rewritten main refuses; pinned ssh options; the installed copy ignores test overrides
bash tests/verify-deploy-key-rotate.sh      # provenance key rotation: dry run changes nothing, unknown apps refused, both steps idempotent, no private key printed
bash tests/verify-family-media-secret-refresh.sh  # the handoff refresh writes only Express's .env, refuses api-laravel.env
bash tests/verify-zenvora-admin-secret-refresh.sh  # rotation accepts short non-secrets, still refuses short secrets
bash tests/verify-dayandyou-api-secret-refresh.sh  # exact KEY='value' file, every shape rule refuses, no value echoed
bash tests/verify-securevault-secret-refresh.sh  # same for SecureVault, plus derived extension origins
bash tests/verify-secret-backup-rotation.sh  # a rotation leaves exactly one .bak copy
bash tests/verify-nginx-server-tokens.sh    # nginx does not advertise its version
bash tests/verify-docker-api-allowlist.sh   # zenvora-admin reaches only GET /containers/json
bash tests/verify-cloudflare-real-ip.sh      # the Cloudflare real-IP config exists and is well-formed
bash tests/verify-admin-hardening.sh        # admin.valtou.com carries rate limits + security headers
bash tests/verify-image-pinning.sh           # every image is digest-pinned or a required env ref
bash tests/verify-image-pins-script.sh       # pin/rollback/prune behaviour, stubbed docker
bash tests/verify-nginx-image-branch.sh      # nginx fallback is a digest-pinned, supported stable branch
bash tests/verify-nginx-default-server.sh    # unknown Host/SNI: 444 / handshake rejected, never the admin vhost
bash tests/verify-container-hardening.sh     # no-new-privileges / cap_drop / read_only where verified
bash tests/verify-securevault-api-env.sh     # API + scheduler read only securevault/api.env, no forwarded names
bash tests/verify-securevault-fpm-socket.sh  # FastCGI only over unix sockets; only the API and nginx mount them
bash tests/verify-dayandyou-api-origin.sh    # api-origin-staging: secret/viewer gate, viewer-keyed throttles, include
bash tests/verify-dayandyou-api-env.sh       # API services read only staging.env (required: false), no forwarded names
bash tests/verify-env-ssm.sh                 # env backup split + exact round trip, 4096-byte refusal, no value echoed, temp files cleaned
bash tests/verify-env-ssm-deploy.sh          # deploys pull /env first, fail closed (read, hash, staged shape), restore the .bak on rollback, no hash logged
bash tests/verify-env-edit.sh                # env-edit identity, round trip, names-only diff, refusals, races, handoff cross-check, editor isolation
```

To run all of them and get the failing ones by name: `bash tests/run-all.sh`.

**CI.** `.github/workflows/ci.yml` runs on every PR to `main` and every push
to `main`, on a GitHub-hosted `ubuntu-latest` runner (never the self-hosted
iMac runner: this repo is public, so fork PRs must not run on a home machine).
It runs `shellcheck -x -S warning` over `scripts/` and `tests/`, then
`tests/run-all.sh` with one exclusion: `verify-handoff-env.sh` reads the
`.env.example` of the private `family-media-api` and `memorial-api` repos,
which CI cannot check out without a token. Run it on a workstation with both
cloned next to this checkout (`../family-media-api`, `../memorial-api`):
`bash tests/verify-handoff-env.sh`. The runner has
bash 5, GNU coreutils and Ruby 3.x; a test that passes only with macOS tools
or Ruby 2.6 fails there.

`verify-container-log-limits.sh` asserts per service rather than grepping for
the `x-logging` anchor, so a service added later without a `logging:` key fails
the test instead of quietly growing an unbounded log.

## docker API allow-list

`docker-api-filter` (nginx, config in `nginx/docker-api-filter/nginx.conf`)
sits between `zenvora-admin` and `docker-socket-proxy`. It forwards
`GET /containers/json` to a fixed upstream request,
`/containers/json?all=true` (the client's query string is dropped, so e.g.
`?size=true` cannot make Docker size every container's filesystem), and
returns 403 for every other path or method. If zenvora-admin ever needs another
Docker endpoint, add that exact path to the filter -- never widen it to a
prefix, and never put `zenvora-admin` back on `docker-socket-net`.

`zenvora-admin` waits for the filter's healthcheck (a request through the
filter to the raw proxy), so a broken filter or unreachable proxy fails
`docker compose up` instead of deploying: zenvora-admin's own `/healthz` does
not cover Docker access and would call a broken filter healthy.

**The first zenvora-admin deploy after this lands applies the change
unattended.** Its CI deploy runs `git pull` + `docker compose up -d
zenvora-admin`, which creates `docker-api-filter` and recreates
`docker-socket-proxy` on its new network. Do not leave that to the next
zenvora push: right after merging, run the rollout and probes below by hand.

```bash
cd /opt/homelab-infra && git pull --ff-only
# 1. Syntax-check the filter config before anything is recreated.
docker run --rm -v "$PWD/nginx/docker-api-filter/nginx.conf:/etc/nginx/nginx.conf:ro" \
  "$(docker compose config --images docker-api-filter)" nginx -t
# 2. Recreate all three together, so no old container keeps the
#    docker-socket-proxy name on docker-proxy-net.
docker compose up -d --force-recreate docker-socket-proxy docker-api-filter zenvora-admin
docker inspect -f '{{.State.Health.Status}}' homelab-docker-api-filter   # expect: healthy
# 3. From zenvora-admin (oven/bun slim has no curl/wget, so probe with bun).
#    Expect 200 for the first path, 403 for every other one.
for path in '/containers/json?all=true' /containers/homelab-nginx/json \
            '/containers/homelab-nginx/archive?path=/etc/hostname' \
            '/containers/x/..%2F..%2Fcontainers/homelab-nginx/json' /info; do
  docker exec -e P="$path" homelab-zenvora-admin \
    bun -e 'const r = await fetch("http://docker-socket-proxy:2375" + process.env.P); console.log(r.status, process.env.P)'
done
# 4. From the host itself -- i.e. what any network_mode: host container can do.
#    Bypasses the filter and talks to the raw proxy's container IP.
PROXY_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' homelab-docker-socket-proxy | awk '{print $1}')
curl -s -o /dev/null -m 5 -w '%{http_code}\n' "http://$PROXY_IP:2375/containers/homelab-nginx/json"
#    Anything other than 200 (000 = unreachable) means the host path is closed.
# 5. The admin panel's Deployment Drift section should still list containers.
```

If step 4 prints `200`, the host-network services can bypass the filter (this
was already true before the filter, when the proxy sat on docker-proxy-net).
Candidate mitigations, none applied because none can be verified off-host:

- **Take the raw proxy off TCP.** Drop tecnativa and have the filter talk to the
  Docker socket itself (`proxy_pass http://unix:/var/run/docker.sock:`), with
  the socket mounted only into the filter. Needs the nginx workers to be able
  to open the socket (root:docker 0660), e.g. `user nginx docker;` with the
  host's docker GID -- the allow-list then becomes the only guard, so it needs
  the same probes.
- **Host firewall.** An iptables rule in `DOCKER-USER` does not see host ->
  container traffic; it needs an `OUTPUT` rule, e.g.
  `iptables -I OUTPUT -d <docker-socket-net subnet> -p tcp --dport 2375 -j REJECT`
  (pin the subnet in compose with `ipam` so the rule stays valid), persisted
  with the host's firewall tooling. Container-to-container traffic from the
  filter goes through the bridge, not OUTPUT, so it is unaffected -- verify
  with steps 3 and 4.

The list response still carries each container's name, image, state, labels,
mounts and command line -- not env or files. Nothing here passes secrets on a
command line.

## Day and You API origin

The Day and You storefront is a static site on S3 + CloudFront; CloudFront
sends `/api/*` to `api-origin-staging.dayandyou.com` (Cloudflare proxied), which
`nginx/conf.d/dayandyou-api-origin.conf` serves from `dayandyou-api-staging`'s
PHP-FPM sockets. Browsers never use that name. Staging only for now. The
Next.js storefront's `dayandyou.conf` vhosts, once the rollback path, were
removed on 2026-11-15 together with its containers.
Runbook: private `aws-infrastructure` repo, `docs/dayandyou-static-frontend.md`.

**Trust chain.** The firewall admits only Cloudflare, and
`00-cloudflare-realip.conf` turns `$remote_addr` into the CloudFront edge that
called -- shared by many customers, so useless as a client key. CloudFront adds
a secret header, `X-Dayandyou-Origin-Secret`; only a request carrying it is
believed about `CloudFront-Viewer-Address` (set by CloudFront, not the viewer).
The 443 block returns 403 at server level, before any location, when either is
missing, so such a request never reaches PHP. PHP gets the viewer only as
`DAY_CLIENT_IP` (`nginx/dayandyou/fastcgi-dayandyou-api-cloudfront.conf`), never
the secret, the raw viewer header or a forwarding header, and every throttle
there (`dayandyou_cf_*`, `00-dayandyou-cloudfront.conf`) is keyed on the viewer.
`tests/verify-dayandyou-api-origin.sh` pins all of it.

**The secret file.** `/opt/secrets/dayandyou/origin-secret-staging.map`, root
`0600` in a root `0700` directory mounted read-only into nginx only, one line:
`"<48 hex chars>" 1;` (`openssl rand -hex 24`; hex only -- a key starting with
`~` would be a regex). nginx includes it at http level, so **a missing file
stops nginx from starting**; a prod map is added with the prod vhost, not
before. A 48-character key needs `map_hash_bucket_size 128` (nginx.conf). The
same value goes into the distribution's origin custom header (aws-infrastructure).
To rotate: add the new value as a second line, `docker compose exec -T nginx
nginx -s reload`, switch CloudFront's header and wait for its deploy, then delete
the old line and reload again.

**Certificate first.** nginx refuses a config naming a missing certificate, so
this went in two commits: the port-80 ACME vhost alone, then the 443 block and
everything above. Apply in that order, each validated before it goes live:

```bash
cd /opt/homelab-infra
# 1. Port-80 vhost (conf.d only: a reload is enough). Needs the proxied A record.
git pull --ff-only                                   # the ACME-only commit
docker compose run --rm --no-deps nginx nginx -t
docker compose exec -T nginx nginx -s reload
echo ok | sudo tee /var/lib/homelab-acme/.well-known/acme-challenge/probe >/dev/null
curl -s -H 'Host: api-origin-staging.dayandyou.com' http://127.0.0.1/.well-known/acme-challenge/probe   # ok
sudo rm /var/lib/homelab-acme/.well-known/acme-challenge/probe
sudo certbot certonly --webroot -w /var/lib/homelab-acme -d api-origin-staging.dayandyou.com
# 2. This change: new nginx mounts and a changed nginx.conf, so recreate, not reload.
#    Pull and recreate in one sitting: until then a restart of the old container
#    would fail on the new conf.d (secret dir not mounted), taking every site down.
sudo test -s /opt/secrets/dayandyou/origin-secret-staging.map && echo secret present
git pull --ff-only
docker compose run --rm --no-deps nginx nginx -t     # fresh container: the new mounts and files
docker compose up -d --no-deps --force-recreate nginx   # brief outage for every site
curl -s -o /dev/null -w '%{http_code}\n' https://api-origin-staging.dayandyou.com/api/health   # 403
```

Until the API's first deploy, a request with the secret and a viewer address
gets `503 {"error":"Service unavailable"}` (no FPM socket yet).

**The API's env file (one-time setup, before its first deploy).** The API's
settings and secrets live in SSM as SecureStrings under
`/dayandyou-api/staging/<KEY>`; the deploy runs
`sudo -n /opt/homelab-infra/scripts/refresh-dayandyou-api-secrets.sh staging`
before it starts any container, and on any refusal it stops with the old file
untouched. The key list and rules are in the script header.

1. In aws-infrastructure: IAM user `dayandyou-api-ssm`, read-only on
   `/dayandyou-api/*` (`ssm:GetParameter`, `ssm:GetParametersByPath`, plus
   `kms:Decrypt` if the parameters use a customer-managed key).
2. On the host, its access key as root's profile (the script runs under sudo
   and defaults `AWS_PROFILE` to it):

   ```bash
   sudo aws configure --profile dayandyou-api-ssm   # region ap-southeast-2, output text
   ```

3. Put every parameter in SSM, then write the file once by hand to see it pass:

   ```bash
   cd /opt/homelab-infra && git pull --ff-only
   sudo scripts/refresh-dayandyou-api-secrets.sh staging   # as ubuntu: the new file is ubuntu 0600
   sudo ls -l /opt/secrets/dayandyou-api/                   # staging.env, never cat it
   docker compose config -q && echo compose ok
   ```

To change a value: update SSM, then redeploy the API (or rerun step 3 and
`docker compose up -d --no-deps --force-recreate dayandyou-api-staging
dayandyou-api-scheduler-staging`). The one previous file is kept as
`staging.env.bak-<timestamp>`.

## SecureVault env file

SecureVault's settings and secrets live in SSM as SecureStrings under
`/securevault/prod/<KEY>`; SecureVault's backend deploy
(`scripts/deploy-securevault.sh`, see "SecureVault deploys") runs
`sudo -n /opt/homelab-infra/scripts/refresh-securevault-secrets.sh` first,
and on any refusal stops before the image pull, the
preflight, the backup and the migration, with the old file untouched. The key
list and rules are in the script header. No app secret passes through GitHub
Actions.

One-time setup, done **before the host pulls the homelab-infra change that
switches these services to `env_file:`**: compose treats the file as optional,
so any `compose up` of them (another product's deploy included) without it
starts the API with no config, and it refuses to boot.

The sudo rule lets the deploy user run a script in a checkout it owns, so it
is root-equivalent for that user; so is its membership of the `docker` group,
which it already needs to run compose. Same trust boundary as the other
refresh scripts here.

1. In aws-infrastructure: IAM user `securevault-ssm`, read-only on
   `/securevault/prod/*` (`ssm:GetParameter`, `ssm:GetParametersByPath`,
   plus `kms:Decrypt` for the SecureStrings' key). Nothing else.
2. On the host, its access key as root's profile (the script runs under sudo
   and defaults `AWS_PROFILE` to it; never the deploy key's profile):

   ```bash
   sudo aws configure --profile securevault-ssm   # region ap-southeast-2, output text
   ```

3. Let the deploy user run exactly this script, nothing else:

   ```bash
   echo 'ubuntu ALL=(root) NOPASSWD: /opt/homelab-infra/scripts/refresh-securevault-secrets.sh' \
     | sudo tee /etc/sudoers.d/securevault-secrets >/dev/null
   sudo chmod 440 /etc/sudoers.d/securevault-secrets && sudo visudo -c
   ```

4. Put every parameter in SSM, then write the file once by hand to see it pass:

   ```bash
   cd /opt/homelab-infra && git pull --ff-only
   sudo -n scripts/refresh-securevault-secrets.sh   # as ubuntu: the new file is ubuntu 0600
   sudo ls -l /opt/secrets/securevault/              # api.env, never cat it
   docker compose config -q && echo compose ok
   ```

To change a value: update SSM, then redeploy the backend (or rerun step 4 and
`docker compose up -d --no-deps --force-recreate securevault-api
securevault-scheduler`). The one previous file is kept as
`api.env.bak-<timestamp>`. Never change `WEBAUTHN_RP_ID` or `JWT_SECRET` by
accident: the first kills every registered passkey, the second signs every
user out.

## Memorial API on Laravel

`memorial-api-laravel` (PHP-FPM) and `memorial-api-laravel-scheduler` run the
memorial API ported to Laravel (ZenvoraAI/memorial-api), and nginx serves
`api.aiqiuqi.com` from them over FastCGI. The Express API that ran here
before was switched over on 2026-11-22 and retired the same day; the plan and
the order of every step is memorial-api
`docs/laravel-migration/phase-4-plan.md`.

**Deploys** come only from memorial-api's `deploy.yml`, through a deploy key
that can do one thing. CI holds no database URL and opens no tunnel; the
pre-migration dump (`sudo -u postgres pg_dump`) and `php artisan migrate` run
here, in `scripts/deploy-memorial-api-laravel.sh`.

The key's `authorized_keys` line for `ubuntu` (the user installs it; the
public key is the one whose private half is memorial-api's
`MEMORIAL_DEPLOY_SSH_KEY` secret):

```
restrict,command="/usr/local/sbin/memorial-deploy-gate" ssh-ed25519 AAAA… memorial-api-deploy
```

and the gate itself, from a reviewed commit of this repository:

```bash
sudo install -o root -g root -m 0755 scripts/memorial-deploy-gate.sh /usr/local/sbin/memorial-deploy-gate
```

`restrict` turns off port forwarding, the pty and agent/X11 forwarding; the
gate refuses every command but `deploy-memorial-api-laravel <release sha>
<homelab sha>`, and runs it only when `<homelab sha>` is the tip of this
repository's `main` (the commit named in the deploy run's `homelab_sha` input,
which a dispatcher typed), after a fast-forward to it. Re-install the gate whenever
`scripts/memorial-deploy-gate.sh` changes; the copy in the checkout is never
run.

GitHub settings this relies on (the user sets them): memorial-api's
`production` environment holds the three deploy secrets and allows only `main`;
this repository's `main` is protected (pull requests only, no force push).
Required reviewers are not among them: GitHub refuses that rule on a private
repository on the Free plan, so the deploy's approval is the manual dispatch of
the two SHAs, not a second person.

**First deploy.** `MEMORIAL_API_LARAVEL_TAG` must be pinned before the commit
that adds these services reaches `main` (strict pins: an unset variable stops
every compose command, for every product). From a temporary worktree of the
reviewed branch commit, with the first release `<S>` already built:

```bash
cd /opt/homelab-infra
docker pull ghcr.io/zenvoraai/memorial-api:<S>
git fetch origin <branch> && git worktree add --detach /tmp/homelab-pin <branch sha>
IMAGE_PINS_ENV_FILE=/opt/homelab-infra/.env IMAGE_PINS_STATE_DIR=/opt/homelab-infra/.image-pins \
  /tmp/homelab-pin/scripts/image-pins.sh promote memorial-api-laravel <S>
git worktree remove /tmp/homelab-pin
```

Then merge, then dispatch the deploy with `<S>` and the new `main` sha. A first
deploy that fails readiness stops both services (no previous release to return
to); nginx does not depend on them yet.

**Detached run.** The gate starts the deploy in its own session with its output
in `~ubuntu/memorial-deploy-logs/` (newest 20 kept) and streams that log back.
A runner that times out or drops its connection ends only the stream; the
deploy still finishes or rolls back. Read the log on the host when that happens.

**Limits of the gate (review 2026-11-20; decisions for the user):**

- The Express deploy's key (aiqiuqi-memorial `DEPLOY_SSH_KEY`) opens a full
  shell as `ubuntu`, who has passwordless sudo. Retiring Express removes it
  (2026-11-22); until that key is deleted from the repository's secrets, a
  stolen one is still the host.
- The Express deploy ran `git pull --ff-only` in this checkout without the
  gate's lock, so it could move the checkout after the gate had checked it.
  Retiring it removes that race.
- The host trusts the `production` environment to have verified the release
  (on main, CI green); the key holder can name any published image. Keep that
  environment limited to `main`, its secrets in it only, and remember that no
  second person reviews the dispatch on this plan.
- From the seed until the first deploy passes, `.env` names a release that has
  not passed readiness. Nothing starts it unless someone runs an unscoped
  `docker compose up -d` (never do that here, see "Normal deployment model").

**nginx** mounts `memorial-api-fpm` and `nginx/memorial/` read-only. A running
nginx sees neither until it is recreated (`docker compose up -d --no-deps
nginx`, a second of downtime for every site). It was recreated on 2026-11-22,
when nginx was switched to the Laravel API,
not before the first deploy.

## Family API on Laravel

`family-api-laravel` (PHP-FPM, two pools: main and a one-worker argon2 `auth`
pool) runs the family-media API ported to Laravel (ZenvoraAI/family-media-api)
on the `family_media` database. The Express `api` was retired at the cutover
(service, socket volume and pin removed; its database, S3 media and env file
untouched). The ordered cutover, with the data checks and the rollback, is
`docs/family-api-laravel-cutover.md`.

**No scheduler container** (owner decision D1). The Laravel console has no
`Schedule::` entries; the sweeps run from the host crontab with
`docker compose exec -T family-api-laravel php artisan ...` (see "Family
sweeps (host cron)" below). Do not add a scheduler service: the sweeps would
run twice (`tests/verify-family-api-laravel.sh` refuses one).

**Env file.** `/opt/secrets/family-media/api-laravel.env`, `ubuntu` `0600`,
Laravel's own (not Express's `.env`: `APP_KEY` and the rotated `JWT_SECRET`
are Laravel's alone). `env_file` with `required: false`, so a missing file
breaks only this service: the image's BootGuard and `family:preflight` refuse
to start without their config, an unreachable database or a bad handoff key.
The key list is in the cutover runbook. The deploy pulls the whole file,
`FM_HANDOFF_KEY_ID` / `FM_HANDOFF_PRIVATE_KEY_PEM` included, from SSM
`/env/family-media/api` (see "Env files from SSM"); the PEM must be one line
with literal `\n` (the deploy's shape check refuses a multi-line value,
printing line numbers only).

**Deploys** come only from family-media-api's `deploy.yml`, through a deploy
key that can do one thing, exactly as the memorial API's (see "Memorial API on
Laravel" for the reasoning and the gate's limits, which apply here too). The
key's `authorized_keys` line for `ubuntu` (the public half of family-media-api's
deploy secret):

```
restrict,command="/usr/local/sbin/family-deploy-gate" ssh-ed25519 AAAA… family-media-api-deploy
```

and the gate itself, from a reviewed commit of this repository (re-install it
whenever `scripts/family-deploy-gate.sh` changes; the copy in the checkout is
never run):

```bash
sudo install -o root -g root -m 0755 scripts/family-deploy-gate.sh /usr/local/sbin/family-deploy-gate
```

The gate runs `scripts/deploy-family-api-laravel.sh <release sha>` detached,
with its log in `~ubuntu/family-deploy-logs/` (newest 20). Its lock
(`/run/lock/family-deploy.lock`) is not the memorial gate's: do not dispatch a
family and a memorial deploy at the same moment, both fast-forward this
checkout.

**First deploy.** `FAMILY_API_LARAVEL_TAG` must be pinned before the commit
that adds the service reaches `main` (strict pins: an unset variable stops
every compose command, for every product). Same procedure as the memorial
API's first deploy, with `family-media-api-laravel:<S>` and
`image-pins.sh promote family-api-laravel <S>`. A first deploy that fails
readiness stops the service; nginx does not depend on it until the switch.

**The origin vhost** (`conf.d/family-api.conf`, http-level parts in
`00-family-cloudfront.conf`) serves `family-api.valtou.com` to CloudFront only,
as the Day and You origin does: 403 at server level, before any location or
`limit_req`, without the `X-Family-Origin-Secret` value from
`/opt/secrets/family-media-origin/origin-secret.map` (`"<48 hex>" 1;`, root
`0600` in a root `0700` dir; a missing file stops nginx) or without a
`CloudFront-Viewer-Address`; the viewer IP (port stripped, IPv4 or IPv6)
becomes `FAMILY_CLIENT_IP` and the key of `fam_cf_auth` / `fam_cf_general`;
the argon2 routes go to the auth pool; `/api/metrics`, `/…/index.php` and
everything outside `/api/` are 404. Rotation as for the Day and You secret (a
second line, reload, switch CloudFront, remove the old line, reload).
`tests/verify-family-api-origin.sh` pins it.

**nginx** mounts `family-api-fpm`, `nginx/family/` and the origin-secret
directory `/opt/secrets/family-media-origin` read-only. A running nginx sees
none of them until it is recreated (`docker compose up -d --no-deps
--force-recreate nginx`, a second of downtime for every site), which is due
after this change and before the switch, so the switch and its revert are a
reload.

### Family sweeps (host cron)

The family-media sweeps (visibility repair, stranded backup claims, orphan
upload intents, offsite backups, audit retention, expired refresh tokens,
trash retention, pending offsite deletes) are artisan commands of the Laravel API, run in the live
`family-api-laravel` container from `ubuntu`'s crontab. Nothing in this
repository schedules them and no container runs a schedule, so they run
exactly once. The crontab itself is family-media's `infra/crontab.txt`
(reviewed at family-media `37d0bd90`); install that file, do not retype it:

| Time (host) | Command (from `/opt/homelab-infra`) | Guard | Log |
| --- | --- | --- | --- |
| `0 4,12,20 * * *` | `docker compose exec -T family-api-laravel php artisan family:sweep` | none (steps are leased) | `/var/log/family-sweep.log` |
| `20 4,12,20 * * *` **disabled 2026-12-06** | `... php artisan family:sweep-face-embeddings` (batch 50, the default) | `flock -n /tmp/family-sweep-face.lock` | `/var/log/family-sweep-face.log` |
| `40 4,12,20 * * *` **disabled 2026-12-06** | `... php artisan family:sweep-face-clustering` (batch 100) | `flock -n /tmp/family-sweep-cluster.lock` | `/var/log/family-sweep-cluster.log` |

The two face sweeps are disabled: on 2026-12-06 the CEO decided the family-media
people (faces) feature is hidden in the UI and its data kept. On the host both
lines are commented out with the prefix `# disabled 2026-12-06 fma (people
hidden; data kept): `; the backup is `/home/ubuntu/crontab.bak-20261206-fma`.
family-media `infra/crontab.txt` carries the same change (family-media#81). The
API commands still exist. To re-enable, uncomment the two lines in `crontab -e`
(or restore the backup) and `touch` their two logs as in the install step.
Effects: uploads no longer contend with a face batch, and the face logs stop
growing.

The Express crontab (`node dist/scripts/sweep*.js` in the `api` container) was
never installed on this host (family-media jobs-inventory: face scans stopped
2026-09-17, offsite backups never ran), so these jobs have never run against the
production data. Several steps **delete data**:

| Step (`family:sweep`) | Deletes |
| --- | --- |
| orphan upload intents | S3 objects of uploads never confirmed (intent older than its deadline) |
| audit retention | `AuditEvent` rows older than the platform's `auditRetentionDays` (0 = keep) |
| expired refresh tokens | refresh-token rows expired for more than a day |
| trash retention | trashed media past each family's `trashRetentionDays`: S3 objects and rows, **permanently** |
| pending offsite deletes | offsite backup copies already queued for deletion |
| offsite backups | nothing (writes copies to `OFFSITE_BACKUP_URI`) |

The face sweeps (disabled, see above) only add rows (embeddings, person assignments). There is no
dry-run option (`family:sweep` takes none at family-media-api 9b023ec). So the
first run is by hand, after the cutover's verified database dump, with counts
taken before and after; the cron is installed only once that run is checked:

```bash
cd /opt/homelab-infra
crontab -l 2>/dev/null | grep -nE 'sweep|family' || echo "no family/sweep entries"   # expect none
# What the first run may delete (read-only; database name from api-laravel.env):
sudo -u postgres psql -d <db> -c 'SELECT f.id, f."trashRetentionDays", count(m.*) AS trashed FROM "Family" f LEFT JOIN "Media" m ON m."familyId" = f.id AND m."deletedAt" IS NOT NULL GROUP BY 1, 2;'
sudo -u postgres psql -d <db> -c 'SELECT "auditRetentionDays" FROM "PlatformSettings";'
# Row counts + S3 counts before (S3 per prefix from a workstation: docs/family-api-laravel-cutover.md)
docker compose exec -T family-api-laravel php artisan family:sweep; echo "exit $?"   # 0; one summary line
# Same counts after; every difference must be explained by the summary line.
```

The mandatory prechecks (today's 02:30 backup present, the trash-purge count
reviewed, the orphan-intent and face re-scan safety counts at 0) are step 9 of
`docs/family-api-laravel-cutover.md`. Then install (family-media
`infra/crontab.txt`, 37d0bd90 or later on main):

```bash
# Only family-sweep is active; add family-sweep-face and family-sweep-cluster to re-enable the face sweeps.
for f in family-sweep; do
  sudo touch /var/log/$f.log && sudo chown ubuntu:ubuntu /var/log/$f.log && sudo chmod 0640 /var/log/$f.log
done
{ crontab -l 2>/dev/null; cat crontab.txt; } | crontab -
crontab -l | grep -c '^[^#].*family-api-laravel php artisan family:sweep'           # 1 (the two face lines are commented out)
```

To re-enable the face sweeps later, uncomment the two `family:sweep-face-*`
lines (keep the `# disabled ...` prefix out) and create their two logs with the
same `touch`/`chown`/`chmod` loop over `family-sweep-face family-sweep-cluster`.

While enabled, face sweeps and uploads share the app's container-wide pixel lock
(one Node job at a time): an upload that waits more than 10 s for a running face
batch gets a 503 and can be retried; the face sweeps are also under `flock -n`,
so they never overlap each other. With them disabled there is no such
contention. Each command exits 1 when any step failed; the log files
are the only trace, so read them after the first scheduled run. They are not
rotated yet (a `logrotate` rule is an open item). Rollback: `crontab -e` and
delete the `family:sweep` line (and any re-enabled face lines); nothing else depends on them.

## Day and You API deploys

Day and You API deploys (staging and production) come only from
day-and-you-api's `staging-deploy.yml` and `deploy-prod.yml`, both manual,
through a deploy key that can do two things -- the same pattern as the
memorial API's (see "Memorial API on Laravel" for the reasoning and the
gate's limits, which apply here too). The host side is
`scripts/deploy-dayandyou-api.sh`; CI sends no script and no variables, only
the command line. The key's `authorized_keys` line for the deploy user (the
public half of day-and-you-api's `LIGHTSAIL_SSH_KEY` environment secret; if
`staging` and `production` hold different keys, one line per key):

```
restrict,command="/usr/local/sbin/dayandyou-deploy-gate staging" ssh-ed25519 AAAA… dayandyou-api-deploy-staging
restrict,command="/usr/local/sbin/dayandyou-deploy-gate production" ssh-ed25519 AAAA… dayandyou-api-deploy-production
```

and the gate itself, from a reviewed commit of this repository (re-install it
whenever `scripts/dayandyou-deploy-gate.sh` changes; the copy in the checkout
is never run):

```bash
sudo install -o root -g root -m 0755 scripts/dayandyou-deploy-gate.sh /usr/local/sbin/dayandyou-deploy-gate
```

The gate accepts only `deploy-dayandyou-api-staging <release sha> <homelab
sha>` (staging) and `deploy-dayandyou-api <release sha> <homelab sha>`
(production): the command word is the only way to name the environment. The
homelab sha is the workflow's `homelab_sha` input, typed by the dispatcher;
it must be the tip of this repository's `main`. The gate runs
`scripts/deploy-dayandyou-api.sh <staging|production> <release sha>`
detached, with its log in `~/dayandyou-deploy-logs/` (newest 20). Its lock is
`/run/lock/dayandyou-deploy.lock`; the deploy also keeps the API's own
`~/.dayandyou-api-deploy.lock`, which staging and production share.

Production stays not runnable until the prod services, their env file and
an image-pins row exist (day-and-you-api `docs/laravel-migration/homelab-changes.md`).

## zenvora-admin deploys

zenvora-admin deploys on every push to its `main` (its `ci.yml` deploy job),
through a deploy key that can do one thing, as above. The host side is
`scripts/deploy-zenvora-admin.sh`. The key's `authorized_keys` line for
`ubuntu` (the public half of zenvora-admin's `DEPLOY_SSH_KEY` secret):

```
restrict,command="/usr/local/sbin/zenvora-admin-deploy-gate" ssh-ed25519 AAAA… zenvora-admin-deploy
```

and the gate, from a reviewed commit (re-install it whenever
`scripts/zenvora-admin-deploy-gate.sh` changes):

```bash
sudo install -o root -g root -m 0755 scripts/zenvora-admin-deploy-gate.sh /usr/local/sbin/zenvora-admin-deploy-gate
```

The gate accepts only `deploy-zenvora-admin <release sha> <homelab sha>`.
Because the deploy is push-triggered, nobody types the homelab sha: the
deploy job reads `main`'s tip from this (public) repository with `git
ls-remote` just before it connects, and the gate still requires that sha to
be the tip when it runs, so a push to this repository in between fails the
deploy (re-run it) rather than running a commit nobody named. In effect every
commit on this repository's protected `main` is approved for zenvora-admin
deploys. The gate runs `scripts/deploy-zenvora-admin.sh <release sha>`
detached, log in `~ubuntu/zenvora-admin-deploy-logs/` (newest 20), lock
`/run/lock/zenvora-admin-deploy.lock`.

Each product's gate has its own lock, and every gate fast-forwards the same
checkout: do not dispatch two products' deploys at the same moment (a
zenvora-admin push can still coincide with one; the second fast-forward to the
same tip is a no-op, and a git lock collision fails that deploy, which can be
re-run).

## SecureVault deploys

SecureVault's backend deploys come only from securevault-framework's
`deploy.yml` (manual, `deploy_backend`), on the self-hosted iMac runners,
through a deploy key that can do one thing, as above. The host side is
`scripts/deploy-securevault.sh`; CI sends no script and no variables, only the
command line. The key's `authorized_keys` line for `ubuntu` (the public half
of securevault-framework's `DEPLOY_SSH_KEY` secret in its `production`
environment):

```
restrict,command="/usr/local/sbin/securevault-deploy-gate" ssh-ed25519 AAAA… securevault-deploy
```

and the gate, from a reviewed commit (re-install it whenever
`scripts/securevault-deploy-gate.sh` changes):

```bash
sudo install -o root -g root -m 0755 scripts/securevault-deploy-gate.sh /usr/local/sbin/securevault-deploy-gate
```

The gate accepts only `deploy-securevault <release sha> <homelab sha>`. The
release must be on securevault-framework `main` (`deploy-provenance check
securevault`, "Release provenance"); the homelab sha is the workflow's
`homelab_sha` input, typed by the dispatcher, and must be the tip of this
repository's `main`. The gate runs `scripts/deploy-securevault.sh <release
sha>` detached, log in `~ubuntu/securevault-deploy-logs/` (newest 20), lock
`/run/lock/securevault-deploy.lock`. Pre-migration dumps stay where they were,
`~ubuntu/backups/securevault/` (0700, 14 days).

**EXTENSION_SIGNIN_REQUIRED** is a host setting, not a repository variable:
one line in this checkout's gitignored `.env`,
`SECUREVAULT_EXTENSION_SIGNIN_REQUIRED=1`, makes the preflight fail the deploy
when extension sign-in is broken; `0` or no line only warns (what an unset
repository variable did). Anything else refuses the deploy before it starts.
The deploy key cannot change it.

**Rollback.** Never `migrate:rollback`: migrations are forward-only, and the
dump taken right before `securevault:migrate` is the only way back for the
schema. Three paths, none of them weakening the label check for new releases:

1. *Automatic, in the deploy.* When the new release does not pass `/readyz`,
   the deploy starts the image the container was running before, by its exact
   ref (`<sha>` or `<sha>@sha256:<digest>` of `securevault-api-laravel`),
   re-probes it, and fails. That image is not label-checked: it is already
   on the host and already ran. So the first deploy through the gate can fall
   back to the unlabelled 919b356 image. The migration stays applied (the
   old code must tolerate the new schema, as before), nothing is promoted, and
   `.env` still names the last known-good release.
2. *A revert on `main`.* The normal way back from a release that is live and
   bad: revert it on securevault-framework `main` and deploy the revert like
   any release. The revert is built with the label, so it passes the gate.
   Redeploying an *older* `main` commit also passes provenance, but its image
   has the label only if it was built after the label was added (anything up
   to and including 919b356 has none and is refused).
3. *By hand on the host*, for an image the gate refuses (an unlabelled one):

   ```bash
   cd /opt/homelab-infra
   scripts/image-pins.sh get securevault-api                        # what is pinned now
   scripts/image-pins.sh rollback securevault-api <bad sha>         # re-pin the previous known-good
   docker compose up -d --no-deps securevault-api securevault-scheduler
   docker compose exec -T securevault-api /usr/local/share/securevault/docker/fcgi-probe.sh /readyz
   ```

   If the schema must go back too, restore the dump named in the deploy log
   (`Pre-migration backup: …`) with `pg_restore` before starting the old
   image; that is a data decision, never automatic.

The full rollout (keys, GitHub environment, first deploy, smoke checks) is
`docs/securevault-deploy-runbook.md`.

## Release provenance

The deploy keys name a release by its commit sha. Before H-1 (review
2026-12) the host checked only that the sha was 40 hex and then pulled
`ghcr.io/zenvoraai/<image>:<sha>`, so a deploy key could deploy any tag in
GHCR: an image built from a feature branch, or one pushed by anyone with write
access to the app repository. Two checks now stand between the key and the
container:

1. **The release is a commit of the app repository's `main`** (the gate,
   before the deploy starts). Each gate runs, as root,
   `/usr/local/sbin/deploy-provenance fetch <app>` and then `check <app> <release sha>`
   (`scripts/deploy-provenance.sh`). `fetch` updates a bare mirror of
   `main`, `/opt/deploy-provenance/<app>.git`, over SSH with that repository's
   own **read-only GitHub deploy key**, `/etc/deploy-provenance/<app>_ed25519`
   (root `0600`), against github.com's host keys pinned in
   `/etc/deploy-provenance/known_hosts`, with a 120 s timeout. `check` passes
   only when the release is a commit made on `main`: its tip or an older
   commit on its **first-parent** chain (the merge commits and squash or
   direct commits that `main` itself pointed at).
   - A commit that reached `main` only inside a merged branch is an ancestor
     of `main` but is refused (review M-A): no `main` build released it, and
     it may predate fixes or the label that `main` had at the time. Deploy
     the merge commit instead.
   - A fetch that fails or times out refuses the deploy: a stale mirror is
     never trusted.
   - `main` is fetched without `+`: a force-pushed `main` fails the fetch
     instead of rewriting what counts as `main`. Recovering from an intended
     rewrite is a manual step: `sudo rm -rf /opt/deploy-provenance/<app>.git`,
     then `sudo deploy-provenance fetch <app>`.
   - **Day and You staging** deploys `feat/*` and `port/*` commits on
     purpose, so the staging command checks with `fetch-branches` and
     `check-branch` instead: the commit must be on some branch of
     day-and-you-api (branches mirrored under `refs/branches/`, deleted ones
     pruned). Staging stays bound to its own key (`dayandyou-deploy-gate
     staging`), so the staging key still cannot run the production command.

   | app | repository | gate |
   | --- | --- | --- |
   | `family` | ZenvoraAI/family-media-api | `family-deploy-gate` |
   | `zenvora-admin` | ZenvoraAI/zenvora-admin | `zenvora-admin-deploy-gate` |
   | `dayandyou-api` | ZenvoraAI/day-and-you-api | `dayandyou-deploy-gate` (production: main; staging: any branch) |
| `securevault` | ZenvoraAI/securevault-framework | `securevault-deploy-gate` |

2. **The pulled image is that release** (the deploy, right after `docker
   compose pull`). `scripts/image-revision.sh <repository> <sha>` refuses unless
   the image carries `org.opencontainers.image.revision=<sha>` (the app builds
   set it to the commit they built, card HARDEN-1) and has a registry digest
   for that repository. From then on the deploy runs the release, and pins it
   in `.env`, as `<sha>@sha256:<digest>`. A tag re-pushed between the pull and
   the swap changes nothing.
   - family-media: preflight, migrate and up run by digest; `image-pins.sh
     promote family-api-laravel <sha>@<digest>`.
   - zenvora-admin: `ZENVORA_ADMIN_TAG=<sha>@<digest>` in `.env`
     (`set_tag`), and up runs it.
   - Day and You: preflight, migrate and up run by digest; staging promotes
     `<sha>@<digest>`.
   - SecureVault: preflight, pg-env, migrate and up run by digest;
     `image-pins.sh promote securevault-api <sha>@<digest>`.

**Rollback.** An older `main` commit passes `check` by design, so a downgrade
by redeploying an earlier `main` release stays possible. One limit: an image
built before its repository set the revision label (before HARDEN-1) is
refused by the label check, so it cannot be redeployed through the gate. The
paths back to such a release do not go through the gate: each deploy's own
automatic rollback (to the pinned or running image), and by hand
`scripts/image-pins.sh rollback <service> <bad value>` then `docker compose
up -d --no-deps <service>` (family-media, Day and You staging), or editing
`ZENVORA_ADMIN_TAG` in `.env` and `docker compose up -d zenvora-admin`.
SecureVault's are spelled out in "SecureVault deploys" (rollback).

What this does not cover: anyone who can push to an app repository's `main`
(branch protection decides that), and the memorial deploy, which is not
wired to it.

### Setting up the mirrors and deploy keys (host and GitHub)

Run once, before the commit that adds the provenance calls to the gates is
installed. Order matters: the app builds must already label their images
(HARDEN-1 merged and built in all three repositories), otherwise the first
deploy after this lands is refused by the label check.

On the host, as `ubuntu` (passwordless sudo; the gates call
`sudo -n /usr/local/sbin/deploy-provenance`):

```bash
cd /opt/homelab-infra && git pull --ff-only   # after this repository's PR is merged
sudo install -d -o root -g root -m 0700 /etc/deploy-provenance /opt/deploy-provenance
sudo install -o root -g root -m 0755 scripts/deploy-provenance.sh /usr/local/sbin/deploy-provenance

# github.com's host keys, from GitHub's API; compare the fingerprints printed
# below with https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
# before going on (they must match exactly).
curl -fsS https://api.github.com/meta \
  | python3 -c 'import json,sys; [print("github.com " + k) for k in json.load(sys.stdin)["ssh_keys"]]' \
  | sudo tee /etc/deploy-provenance/known_hosts >/dev/null
sudo chmod 0644 /etc/deploy-provenance/known_hosts
ssh-keygen -lf /etc/deploy-provenance/known_hosts

# One key per app; only the public half leaves the host.
for app in family zenvora-admin dayandyou-api; do
  sudo ssh-keygen -q -t ed25519 -N '' -C "homelab-provenance-$app" -f "/etc/deploy-provenance/${app}_ed25519"
  sudo cat "/etc/deploy-provenance/${app}_ed25519.pub"
done
```

On a workstation with `gh` logged in as an admin of the ZenvoraAI
repositories, register each public key as a **read-only** deploy key of its
repository (paste the `.pub` line printed above for that app):

```bash
gh api repos/ZenvoraAI/family-media-api/keys -f title='homelab host release provenance (read-only)' \
  -f key='ssh-ed25519 AAAA… homelab-provenance-family' -F read_only=true
gh api repos/ZenvoraAI/zenvora-admin/keys -f title='homelab host release provenance (read-only)' \
  -f key='ssh-ed25519 AAAA… homelab-provenance-zenvora-admin' -F read_only=true
gh api repos/ZenvoraAI/day-and-you-api/keys -f title='homelab host release provenance (read-only)' \
  -f key='ssh-ed25519 AAAA… homelab-provenance-dayandyou-api' -F read_only=true
# each must list read_only: true
gh api repos/ZenvoraAI/family-media-api/keys --jq '.[] | select(.title | startswith("homelab host release")) | {id, read_only}'
```

Back on the host: the first fetches (they create the mirrors), a check of each
app's currently pinned release, then the gates:

```bash
sudo -n /usr/local/sbin/deploy-provenance fetch family
sudo -n /usr/local/sbin/deploy-provenance fetch zenvora-admin
sudo -n /usr/local/sbin/deploy-provenance fetch-branches dayandyou-api
sudo -n /usr/local/sbin/deploy-provenance check family "$(scripts/image-pins.sh get family-api-laravel | cut -c1-40)"
sudo -n /usr/local/sbin/deploy-provenance check zenvora-admin "$(sed -n 's/^ZENVORA_ADMIN_TAG=//p' .env | tail -n 1 | cut -c1-40)"
sudo -n /usr/local/sbin/deploy-provenance check-branch dayandyou-api "$(scripts/image-pins.sh get dayandyou-api-staging | cut -c1-40)"

sudo install -o root -g root -m 0755 scripts/family-deploy-gate.sh /usr/local/sbin/family-deploy-gate
sudo install -o root -g root -m 0755 scripts/zenvora-admin-deploy-gate.sh /usr/local/sbin/zenvora-admin-deploy-gate
sudo install -o root -g root -m 0755 scripts/dayandyou-deploy-gate.sh /usr/local/sbin/dayandyou-deploy-gate
```

Re-install `/usr/local/sbin/deploy-provenance` whenever
`scripts/deploy-provenance.sh` changes; the copy in the checkout is never run.
The installed copy ignores the `DEPLOY_PROVENANCE_*` test overrides (review
L-B; it compares itself with `/usr/local/sbin/deploy-provenance` by file, so
no other path or link to it turns them back on), and fetches only with
`ssh -F /dev/null` and this app's key, `IdentitiesOnly`, no agent, batch mode
and strict checking against the pinned `known_hosts` (tested in
`tests/verify-deploy-provenance.sh`). The gates' `*_GATE_LOCK_WAIT_SECONDS`
is the same kind of test-only override: their installed copies ignore it.

**The read-only key check, for every repository.** After registering, and
after any key rotation, each must print `"read_only": true` for exactly one
`homelab host release` key:

```bash
for repo in family-media-api zenvora-admin day-and-you-api securevault-framework; do
  echo "== $repo"
  gh api "repos/ZenvoraAI/$repo/keys" --jq '.[] | select(.title | startswith("homelab host release")) | {id, title, read_only}'
done
```

A `read_only: false` key is removed at once (`gh api -X DELETE
repos/ZenvoraAI/<repo>/keys/<id>`) and re-added with `-F read_only=true`.
securevault-framework's key is set up in `docs/securevault-deploy-runbook.md`.

### Release order (app label first, then homelab)

A homelab-infra change that adds or tightens a check on releases (the label
check, provenance, a new app in a gate) lands **after** the app side is live,
never before:

1. Merge the app repository's change (for example the revision label,
   HARDEN-1) to its `main`.
2. Let its release workflow build `main` (dispatch `release.yml` on `main`
   where it is manual) and confirm the image carries the label, the same
   check the deploys run: `docker pull ghcr.io/zenvoraai/<image>:<sha>`, then
   `scripts/image-revision.sh ghcr.io/zenvoraai/<image> <sha>` prints
   `… is revision <sha>, digest sha256:…`.
3. Only then merge the homelab-infra change and re-install the gates and
   `deploy-provenance` on the host.

The other way round, the next deploy is refused: the newest `main` image has
no label yet.

**Day and You staging branches from before the label.** Staging deploys
`feat/*` and `port/*` commits, and each image is checked for the label. A
branch cut from `main` before day-and-you-api's label commit (#17) builds
images without it, so its staging deploys are refused. Rebase it onto the
current `main` (or merge `main` into it) and push; the next build is labelled.

### GitHub SSH host-key rotation

`deploy-provenance` trusts only the github.com keys in
`/etc/deploy-provenance/known_hosts`. When GitHub rotates or adds a host key
(announced on the GitHub blog; every fetch then fails with `Host key
verification failed` and deploys are refused), refresh the pin on the host
and check it before any deploy:

```bash
# 1. The keys GitHub publishes now, into a candidate file (not yet live).
curl -fsS https://api.github.com/meta \
  | python3 -c 'import json,sys; [print("github.com " + k) for k in json.load(sys.stdin)["ssh_keys"]]' \
  >/tmp/github-known-hosts.new
# 2. Their fingerprints: compare each, character by character, with
#    https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
#    (a second source: the API response is only as good as the TLS path to it).
ssh-keygen -lf /tmp/github-known-hosts.new
# 3. What changed against the live pin: only the announced keys may differ.
diff <(ssh-keygen -lf /etc/deploy-provenance/known_hosts | sort) <(ssh-keygen -lf /tmp/github-known-hosts.new | sort)
# 4. Only if both checks match: make it live, then prove a fetch works.
sudo install -o root -g root -m 0644 /tmp/github-known-hosts.new /etc/deploy-provenance/known_hosts
rm /tmp/github-known-hosts.new
sudo -n /usr/local/sbin/deploy-provenance fetch family
```

If the fingerprints do not match the documentation, do not install the file:
stop and treat it as a possible interception.
Rotating or recovering a provenance key: "Deploy keys: rotate, revoke,
recover" below.

## Deploy keys: rotate, revoke, recover

Three kinds of credential reach the host or act for it. The CEO is the only
operator and does every step below; no agent and no workflow runs them.
"Host" means a shell on the Lightsail instance through the Lightsail
console's browser SSH (or `aws lightsail` CA login), which is the only human
way in. "Laptop" means the CEO's workstation with `gh` logged in as a
ZenvoraAI admin.

| Key | Private half lives | Public half lives | Lost or leaked means |
| --- | --- | --- | --- |
| Gate key (GitHub Actions → host) | the app repository's deploy secret | a `restrict,command=` line in `~ubuntu/.ssh/authorized_keys` | whoever holds it can ask the gate for a deploy of a `main` release |
| Provenance key (host → GitHub, read-only) | `/etc/deploy-provenance/<app>_ed25519`, root `0600` | a read-only deploy key of the app repository | it can read the app repository; nothing else |
| Human CA certificate | Lightsail, issued per login | sshd `TrustedUserCAKeys` | a shell as `ubuntu`, with passwordless sudo |

### a) Gate keys (GitHub Actions → host)

One key per app; the secret names and `authorized_keys` lines are in each
app's deploys section above ("Memorial API on Laravel", "Family API on
Laravel", "Day and You API deploys", "zenvora-admin deploys", "SecureVault
deploys"). Confirm the secret name before you replace it:
`gh secret list -R ZenvoraAI/<repo>` (add `--env production` or `--env
staging` where the deploy uses an environment).

**Rotate** (old and new key both work until step 5, so no deploy fails):

1. Laptop, CEO: make the new key in an empty directory.
   ```bash
   umask 077; ssh-keygen -q -t ed25519 -N '' -C "<app>-deploy-$(date -u +%Y%m%d)" -f ./<app>_deploy
   cat ./<app>_deploy.pub
   ```
2. Host, CEO: add the new line under the old one, with the same forced
   command (copy the old line's `restrict,command="…"` prefix exactly).
   ```bash
   cp ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak-$(date -u +%Y%m%d)
   echo 'restrict,command="/usr/local/sbin/<app>-deploy-gate" ssh-ed25519 AAAA… <app>-deploy-YYYYMMDD' >> ~/.ssh/authorized_keys
   grep -c 'restrict,command=' ~/.ssh/authorized_keys     # one more than before
   grep -vc '^restrict,command=' ~/.ssh/authorized_keys   # 0: no unrestricted key
   ```
3. Laptop, CEO: replace the secret. `SSH_KNOWN_HOSTS` pins the *host's* key,
   which a deploy-key rotation does not change; set it only after a host
   rebuild (the line from `awk '{print "HOST", $1, $2}'
   /etc/ssh/ssh_host_ed25519_key.pub` on the host).
   ```bash
   gh secret set DEPLOY_SSH_KEY [--env production] -R ZenvoraAI/<repo> < ./<app>_deploy
   ```
4. Laptop, CEO: verify the new key reaches the gate and nothing else. The gate
   refusing `id` proves the key is accepted and forced; then run one real
   deploy of the current release from the workflow. (The probe needs the
   Lightsail firewall to let the laptop reach port 22; if it does not, the
   real deploy is the check.)
   ```bash
   ssh -T -i ./<app>_deploy -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes ubuntu@HOST id
   #   <app>-deploy-gate: only '…' is allowed   (exit 1)
   ```
5. Host, CEO: revoke the old key by deleting its line (match on its comment),
   then check what is left as in step 2.
   ```bash
   grep -n 'restrict,command=' ~/.ssh/authorized_keys
   sed -i '/ <old comment>$/d' ~/.ssh/authorized_keys
   ```
6. Laptop, CEO: `ssh -T -i <old key> ubuntu@HOST id` now gives
   `Permission denied (publickey)`. Delete the new private key's local copy:
   `rm -P ./<app>_deploy ./<app>_deploy.pub` (the GitHub secret is the only
   copy).

**Revoke at once** (the secret leaked): on the host, take step 2's backup
first (`cp ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak-$(date -u +%Y%m%d)`),
then do step 5, so the key stops working now; the app cannot deploy until
steps 1–4 are done.
Also look for deploys you did not start: `ls -lt ~ubuntu/*-deploy-logs/` on
the host and the workflow's run list on GitHub.

### b) Provenance keys (host → GitHub, read-only)

**Rotate** with `scripts/deploy-key-rotate.sh`, on the host, from the
checkout. The live key stays in place until the new one has fetched, so no
deploy fails during a rotation.

1. Host, CEO: `cd /opt/homelab-infra && git pull --ff-only`, then
   `sudo bash scripts/deploy-key-rotate.sh <app> --dry-run`. It prints the
   live key's fingerprint (the key that will be retired) and changes nothing.
2. Host, CEO: `sudo bash scripts/deploy-key-rotate.sh <app> --apply`. It
   writes `/etc/deploy-provenance/<app>_ed25519.new` (root `0600`) and prints
   its public key and the exact `gh api … -F read_only=true` command. Run
   again, it re-prints the same key.
3. Laptop, CEO: run the printed `gh api` commands. The listing must show
   `read_only: true` for every `homelab host release` key.
4. Host, CEO: `sudo bash scripts/deploy-key-rotate.sh <app> --confirm-added`.
   It reads `main` with the new key; only if that works it archives the old key
   as `/etc/deploy-provenance/archive/<app>_ed25519.<UTC time>` and moves the
   new one into place. It prints the commands that delete the old key on
   GitHub, found by its public key.
5. Laptop, CEO: run those delete commands (the `echo` must print exactly one
   id), then the read-only check for every repository (see "Setting up the
   mirrors and deploy keys").
6. Host, CEO: `sudo -n /usr/local/sbin/deploy-provenance fetch <app>` succeeds.
   When the old key is no longer wanted, `sudo rm
   /etc/deploy-provenance/archive/<app>_ed25519.<UTC time>*`.

If the host may be compromised, rotating on it does not help: the new key is
born on the same host. Delete the deploy keys on GitHub first (that stops all
deploys, which fail closed), then rebuild the host.

**Recover** (2026-12-12: all four read-only keys disappeared from GitHub,
cause unknown, and every deploy failed closed at `deploy-provenance fetch`).
The keys on the host were intact, so the public halves were re-derived and
re-added; nothing on the host changed.

1. Host, CEO, for each app (`family`, `zenvora-admin`, `dayandyou-api`,
   `securevault`): print the public half from the private key.
   ```bash
   sudo ssh-keygen -y -f /etc/deploy-provenance/<app>_ed25519
   ```
2. Laptop, CEO: add it read-only to that app's repository (app → repository:
   `repo_for` in `scripts/deploy-provenance.sh`: family → family-media-api,
   zenvora-admin → zenvora-admin, dayandyou-api → day-and-you-api,
   securevault → securevault-framework).
   ```bash
   gh api repos/ZenvoraAI/<repo>/keys -f title='homelab host release provenance (read-only)' \
     -f key='ssh-ed25519 AAAA…' -F read_only=true
   ```
3. Laptop, CEO: the read-only check for every repository ("Setting up the
   mirrors and deploy keys"): exactly one `homelab host release` key each,
   `read_only: true`.
4. Host, CEO: `sudo -n /usr/local/sbin/deploy-provenance fetch <app>` for each
   app, then re-run the failed deploys.
5. Afterwards, CEO: the cause is still unknown, so check the org's audit log
   for `public_key.delete` / `deploy_key` events
   (`https://github.com/organizations/ZenvoraAI/settings/audit-log`). If they
   were deleted by someone else, treat the keys as exposed and rotate each one
   (above) instead of keeping the re-added ones.

### c) Human access: revoke a Lightsail CA certificate

Not rehearsed on the host; check each command there before relying on it.

People log in with a short-lived certificate that Lightsail issues and signs
with its CA (`TrustedUserCAKeys` in sshd); there is no human key in
`authorized_keys`. A certificate is issued to whoever can call
`lightsail:GetInstanceAccessDetails` (the console's browser SSH uses it), so
revoking access means both stopping new certificates and ending the ones in
use.

1. AWS console, CEO: stop new certificates. Revoke the leaked credential: sign
   the session out, deactivate the IAM user's access keys, or for a role use
   "Revoke active sessions". Check that no other principal holds
   `lightsail:GetInstanceAccessDetails` on this instance.
2. Host, CEO (your own browser SSH session): find the other logins, by the
   certificate's serial and key ID.
   ```bash
   sudo sshd -T | grep -i -E 'trustedusercakeys|revokedkeys'
   sudo grep -E 'Accepted publickey .*CERT' /var/log/auth.log | tail -n 20
   loginctl list-sessions
   ```
3. Host, CEO: refuse that certificate for the rest of its validity, with a key
   revocation list. Never revoke by key ID (Lightsail may reuse an ID, and
   revoking it would lock you out too). **Check the serial is unique first**:
   a serial revocation refuses *every* certificate of this CA with that
   serial, so a shared serial (for example `0`) would lock everyone out, you
   included.
   ```bash
   S=<serial from auth.log>
   # every login with this serial, and the certificate key each used:
   sudo grep -E "CERT .*serial $S\b" /var/log/auth.log | grep -oE 'CERT SHA256:[^ ]+' | sort | uniq -c
   # your own session's line (the newest login from your address) must NOT show this serial
   ```
   Only if the serial is not `0` and every line with it belongs to the
   intruder's certificate, revoke the serial; otherwise revoke that one
   certificate key by fingerprint (`sha256: SHA256:…` from the same log line):
   ```bash
   CA="$(sudo sshd -T | awk 'tolower($1)=="trustedusercakeys" {print $2}')"
   echo "serial: $S" > /tmp/krl-spec          # or: echo 'sha256: SHA256:…' > /tmp/krl-spec
   sudo test -f /etc/ssh/revoked_keys && U=-u || U=""
   [ -z "$U" ] || sudo cp -p /etc/ssh/revoked_keys /etc/ssh/revoked_keys.bak   # for the undo below
   sudo ssh-keygen -k $U -f /etc/ssh/revoked_keys -s "$CA" /tmp/krl-spec
   # once only: sshd_config gets `RevokedKeys /etc/ssh/revoked_keys`
   sudo sshd -t && sudo systemctl reload ssh
   ```
   Keep your session open and log in once more from a new browser SSH window
   before closing it: a broken sshd config or a revocation that matches your
   own certificate would otherwise lock everyone out. If that second login
   fails, undo it from the session still open, then try a new login again:
   ```bash
   sudo sed -i 's|^RevokedKeys /etc/ssh/revoked_keys$|# &|' /etc/ssh/sshd_config
   sudo sshd -t && sudo systemctl reload ssh
   # if the line was added before today, restore the KRL instead:
   # sudo cp -p /etc/ssh/revoked_keys.bak /etc/ssh/revoked_keys
   ```
4. Host, CEO: end the other session(s): `sudo loginctl terminate-session <id>`.
5. Host, CEO: look for what the session left behind: new lines in
   `~ubuntu/.ssh/authorized_keys` (only `restrict,command=` lines may exist),
   `/etc/sudoers.d/`, crontabs, `/usr/local/sbin/*-gate` and
   `/usr/local/sbin/deploy-provenance` against this checkout (`cmp`). Then
   rotate the provenance keys (b), since root could read them.

Do not remove `TrustedUserCAKeys`: that is the only way in, for you too.

## Container hardening

Applied only where the product's Dockerfile and runtime code (origin/main,
2026-10-31) show it is safe; `tests/verify-container-hardening.sh` pins it.

| Service | no-new-privileges | cap_drop ALL | read_only | Evidence / why not |
| --- | --- | --- | --- | --- |
| securevault-api, securevault-scheduler | yes | yes | no | `USER www-data`. Not verified on a read-only root: the deploy runs artisan one-offs (preflight, migrate) in this service's config, and Laravel writes `storage/` and `bootstrap/cache` |
| dayandyou-api-staging, dayandyou-api-scheduler-staging | yes | yes | no | `USER www-data` (day-and-you-api Dockerfile), as securevault-api. Laravel writes `storage/` and `bootstrap/cache`; a read-only root with tmpfs is not verified yet |
| family-api-laravel | yes | yes | **yes**, `/tmp` tmpfs 128m | `USER www-data`; run read-only by family-media-api `scripts/docker-smoke.sh`; writes only its socket volume and `/tmp` (the Node pixel jobs' upload and renditions); migrations run as a one-off before the swap |
| memorial-api | yes | yes | **yes**, `/tmp` tmpfs 16m | `USER node`; `apps/api/src` only reads files; migrations run outside the container; Prisma 7 has no engine binary |
| zenvora-admin | yes | yes | no | `USER bun`; writes only `/app/data` (volume), but Bun's runtime cache behaviour on a read-only root was not verified |
| nginx, docker-api-filter, docker-socket-proxy | yes | no | no | start as root (worker user switch, socket access); capability needs not verifiable without running the images |

A non-root process has no effective capabilities, so `cap_drop: [ALL]` changes
nothing for the app itself; it removes what a privilege escalation could pick up
(NET_RAW on the host interfaces, with host networking). Applies on each
service's next recreate. Next steps, each needing a host test: `read_only` for
zenvora-admin and securevault-api (with tmpfs for Laravel's `storage/` and `bootstrap/cache`), and
`cap_drop: [ALL]` + `cap_add: [CHOWN, SETUID, SETGID, NET_BIND_SERVICE]` for
nginx (`docker compose up -d --no-deps nginx` and probe every site).

## Container logs are bounded in two places

Docker's `json-file` driver has no size limit by default, and a full disk takes
down every site at once because they all share one box. `scripts/docker-prune.sh`
handles the image-accumulation half of that; unbounded logs are the same
failure by another route.

| Where | Covers | Takes effect |
| --- | --- | --- |
| `x-logging` anchor in `docker-compose.yml` | every service here | when a container is next recreated, which every deploy does |
| `/etc/docker/daemon.json` on the host | anything started outside Compose | when the Docker daemon next restarts |

Both say `max-size: 10m`, `max-file: 3` — 30 MB per container, ~210 MB in total
against a 58 GB disk. An explicit setting in Compose wins over the daemon
default, and they agree anyway.

Neither was applied by restarting the Docker daemon. A daemon restart bounces
every container, and log settings are baked in at container creation, so a
restart would have caused an outage *and* still left the existing containers
unbounded until each was recreated. Letting each service pick the limit up on
its next deploy costs nothing.

Validate a `daemon.json` edit before it can break anything — a malformed file
stops Docker from starting at all:

```bash
sudo dockerd --validate --config-file=/etc/docker/daemon.json
```

Check what a running container actually got:

```bash
docker inspect <container> --format '{{.HostConfig.LogConfig}}'
```

## Certificate renewal (Certbot webroot)

The Certbot webroot migration completed on 2026-08-02. Docker nginx serves
HTTP-01 challenges from `/var/lib/homelab-acme` and the Certbot deploy hook
reloads the `nginx` container after renewal.

Normal verification:

```bash
sudo certbot renew --dry-run
cd /opt/homelab-infra
docker compose logs --since 10m nginx
```

The `dayandyou.com` (with `www`) and `staging.dayandyou.com` certificates
served only the Next.js vhosts removed on 2026-11-15. Those names now resolve
to CloudFront, so their HTTP-01 renewals can no longer reach this webroot and
fail. Once nginx runs without `dayandyou.conf`, delete those lineages
(`sudo certbot certificates` to confirm the names, then
`sudo certbot delete --cert-name <name>`). `api-origin-staging.dayandyou.com`
is a separate lineage and stays.

Do not use `certbot --nginx`: the host nginx service is intentionally stopped and, since
2026-11-28, disabled and masked (`systemctl disable nginx; systemctl mask nginx`). The nginx container
mounts nothing from `/etc/nginx`; that tree is pre-Docker history, kept as a record. Its leftover `/etc/nginx` config still names
the certificate of `api.family.valtou.com` (retired 2026-11-01), so it fails its config test at
boot; the reboot that day showed it as a failed unit. Keep it disabled: if it ever started at boot,
it would race the nginx container for ports 80/443.
Do not repeat the migration's `certbot certonly --force-renewal` commands during
normal maintenance.

## Onboarding a new service

1. Add the Compose service, an image ref in the current pin mode
   (`${NEW_TAG:?…}` in strict, `${NEW_TAG:-<fallback>}` in transition) plus its
   row in `pins_table` (scripts/lib/image-pins-lib.sh), `mem_limit`, `logging: *default-logging`,
   and any needed nginx server block in this repository. Do not put secrets in
   Compose. Subtract the new limit from the memory budget above before choosing
   it — the host is already oversubscribed.
2. Validate locally with `docker compose config`, nginx syntax validation, and
   `bash tests/verify-container-log-limits.sh`, which fails on a service added
   without a `logging:` key.
3. Merge and pull this repository on the host.
4. Ensure the product repository's workflow builds/pushes its image under
   `ghcr.io/zenvoraai/`, passes the built SHA as the service's tag variable,
   runs `scripts/image-pins.sh promote` after its health check, then
   `scripts/image-pins.sh promote`/`seed` once on the host before anything else
   pulls this repository (an unset variable stops every compose command), and
   starts only its named service.
5. Add its hostname to the Certbot webroot procedure and verify a local ACME
   probe before requesting a certificate.
