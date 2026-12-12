# iMac CI runner (ci-runner-01): config copy and rebuild steps

This folder is a copy of the host files, taken 2026-12-12 from ci-runner-01 (an iMac running Ubuntu 24.04.5, 192.168.4.25). It keeps them so a dead disk does not lose the design.
- `rootfs/` mirrors the absolute paths on the host.
- The **token** (`/etc/ci-runner/token`) is deliberately left out.
- **The host is the source of truth.** When you change a file on the host, copy it here in the same PR.

## What it is
Three ephemeral GitHub Actions runner slots for the `ZenvoraAI` org (label `imac`). Each slot works like this:
1. It runs `ci-runner-slot N`, which uses the org token (host only) to get a one-hour registration token.
2. It starts a fresh `ci-runner-local` container under the **Sysbox** runtime. That gives Docker-in-Docker without `--privileged` and without the host socket.
3. The container takes exactly one job and exits. systemd then restarts the slot.

Isolation and support pieces:
- Jobs run on the `ci-isolated` bridge, created by `ci-network-setup`. It drops traffic to every private range (LAN, router, other homelab hosts) and has no inter-container traffic.
- The one exception is the read-only npm cache, Verdaccio at `172.30.0.250:4873`.
- The runner image is rebuilt weekly (`ci-runner-image.timer`) from `rootfs/etc/ci-runner/image/`.

Nothing on the host needs a backup. Job workspaces are thrown away, and the npm cache refills on its own.

| File | Purpose |
|---|---|
| `usr/local/bin/ci-runner-slot` | One slot: get a registration token, then run one job container |
| `usr/local/sbin/ci-network-setup` | `ci-isolated` network and the DOCKER-USER drop rules (root 0750) |
| `etc/ci-runner/image/{Dockerfile,start-job.sh}` | Local runner image: the official image plus Docker, AWS CLI, PHP 8.4/8.5, Node, Playwright browsers, gh, and the npm cache registry |
| `etc/ci-runner/verdaccio/config.yaml` | Read-only npm pull-through cache |
| `etc/docker/daemon.json` | Sysbox runtime, plus bridge and address pools that keep clear of the LAN (192.168.4.0/22) |
| `etc/systemd/system/*` | `ci-network`, `ci-registry-cache`, `ci-runner-image` (+ timer), `ci-runner@` (slots 1–3) |

## Rebuild on a fresh Ubuntu 24.04 host
Versions in use on 2026-12-12: docker-ce 29.10.1, sysbox-ce 0.7.1.

```bash
# 1. Docker Engine (docs.docker.com/engine/install/ubuntu), then Sysbox CE 0.7.1 (.deb from nestybox/sysbox releases;
#    stop all containers before installing it).
# 2. Files, from a checkout of this repo:
sudo cp -R imac-ci-runner/rootfs/. /
sudo chmod 0755 /usr/local/bin/ci-runner-slot && sudo chmod 0750 /usr/local/sbin/ci-network-setup
sudo chown -R root:root /etc/ci-runner && sudo chmod 0700 /etc/ci-runner
sudo install -d -o 10001 -g 65533 /var/lib/ci-registry-cache     # Verdaccio runs as uid 10001
sudo systemctl restart docker                                       # picks up daemon.json (sysbox runtime)
# 3. Org token: new token for the ZenvoraAI org, allowed to create self-hosted runner registration tokens
#    (fine-grained: organization "Self-hosted runners: read and write"). Expiry 90 days. Type it, never paste it into a chat:
sudo sh -c 'umask 077; cat > /etc/ci-runner/token'                  # paste, Enter, Ctrl-D
# 4. Start everything:
sudo systemctl daemon-reload
sudo systemctl enable --now ci-network ci-registry-cache ci-runner-image.timer
sudo systemctl start ci-runner-image                                # first image build (~10–15 min)
sudo systemctl enable --now ci-runner@1 ci-runner@2 ci-runner@3
```

Check:
- GitHub → ZenvoraAI → Settings → Actions → Runners should list `ci-runner-01-s1/2/3-*` as Idle.
- `sudo iptables -S DOCKER-USER` should show the private-range DROPs and the two 4873 ACCEPTs.
- Re-run any CI job with the label `imac`.

## Things to remember
- **The token expires around 2027-02-27.** Rotate it before then: write the new value with the step 3 command, then `sudo systemctl restart 'ci-runner@*'`.
- If the host IP or LAN range changes, check that `daemon.json` pools and the drop list still keep clear of it.
