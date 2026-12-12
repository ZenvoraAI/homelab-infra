# Official GitHub runner image plus what GitHub-hosted ubuntu-latest has and the official
# image lacks: libatomic (pnpm/action-setup v5+ binary), AWS CLI v2 (deploy jobs) and a
# Docker engine. The engine runs inside the job container under the Sysbox runtime
# (no --privileged, no host socket), so `docker build`, `services:` and `container:` work.
FROM ghcr.io/actions/actions-runner:latest
USER root
# Use the Australian Ubuntu mirror: archive.ubuntu.com / security.ubuntu.com were unreachable
# from this network on 2026-11-29 while au.archive.ubuntu.com answered.
RUN sed -i -E 's#https?://(archive|security)\.ubuntu\.com/ubuntu#http://au.archive.ubuntu.com/ubuntu#g' /etc/apt/sources.list.d/ubuntu.sources
RUN apt-get update \
 && apt-get install -y --no-install-recommends libatomic1 unzip curl ca-certificates gnupg \
 && install -m 0755 -d /etc/apt/keyrings \
 && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
 && . /etc/os-release \
 && echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip \
 && unzip -q /tmp/awscliv2.zip -d /tmp \
 && /tmp/aws/install \
 && rm -rf /tmp/aws /tmp/awscliv2.zip \
 && usermod -aG docker runner
COPY start-job.sh /usr/local/bin/start-job.sh
RUN chmod 0755 /usr/local/bin/start-job.sh
# PHP 8.4 + 8.5 (ondrej/php PPA) with the extensions our repos request, plus the packages
# setup-php installs on every self-hosted run; with these present setup-php only switches
# versions instead of installing ~80 dev packages per job.
RUN apt-get update \
 && apt-get install -y --no-install-recommends gnupg ca-certificates curl file make jq unzip autoconf automake gcc g++ apt-transport-https \
 && install -m 0755 -d /etc/apt/keyrings \
 && curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x14AA40EC0831756756D7F66C4F4EA0AAE5267A6C" | gpg --dearmor -o /etc/apt/keyrings/ondrej-php.gpg \
 && gpg --no-default-keyring --keyring /etc/apt/keyrings/ondrej-php.gpg --list-keys --with-colons | grep -q "^fpr:::::::::14AA40EC0831756756D7F66C4F4EA0AAE5267A6C:" \
 && . /etc/os-release \
 && echo "deb [signed-by=/etc/apt/keyrings/ondrej-php.gpg] https://ppa.launchpadcontent.net/ondrej/php/ubuntu ${VERSION_CODENAME} main" > /etc/apt/sources.list.d/ondrej-php.list \
 && apt-get update \
 && for v in 8.4 8.5; do apt-get install -y --no-install-recommends php$v-cli php$v-dev php$v-common php$v-pgsql php$v-mbstring php$v-gd php$v-intl php$v-apcu php$v-pcov php$v-xml php$v-curl php$v-zip php$v-bcmath php$v-sqlite3 || exit 1; done \
 && update-alternatives --set php /usr/bin/php8.4 \
 && rm -rf /var/lib/apt/lists/*
# Node.js in the Actions tool cache: setup-node finds a matching local version and skips
# the download. Latest 22.x and 24.x at image build time (the image rebuilds daily) plus
# the exact versions repos pin. Tarballs are verified against nodejs.org SHASUMS256.
ENV AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache RUNNER_TOOL_CACHE=/opt/hostedtoolcache
RUN set -e; apt-get update; apt-get install -y --no-install-recommends xz-utils; rm -rf /var/lib/apt/lists/*; mkdir -p /opt/hostedtoolcache/node; \
    latest() { curl -fsSL https://nodejs.org/dist/index.json | jq -r --arg m "v$1." '[.[] | select(.version | startswith($m))][0].version | ltrimstr("v")'; }; \
    for v in "$(latest 22)" "$(latest 24)" 24.22.2; do \
      [ -d "/opt/hostedtoolcache/node/$v" ] && continue; \
      f="node-v$v-linux-x64.tar.xz"; \
      curl -fsSLO "https://nodejs.org/dist/v$v/$f"; \
      curl -fsSL "https://nodejs.org/dist/v$v/SHASUMS256.txt" | grep " $f\$" | sha256sum -c -; \
      mkdir -p "/opt/hostedtoolcache/node/$v/x64"; \
      tar -xJf "$f" -C "/opt/hostedtoolcache/node/$v/x64" --strip-components=1; \
      touch "/opt/hostedtoolcache/node/$v/x64.complete"; rm "$f"; \
    done; \
    chown -R runner:runner /opt/hostedtoolcache

# Playwright: system libraries for Chromium and WebKit (what `--with-deps` installs), and
# the browsers for the Playwright versions our repos lock, in a shared path.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
RUN set -e; export PATH="/opt/hostedtoolcache/node/24.22.2/x64/bin:$PATH"; \
    npx -y playwright@1.65.0 install-deps chromium webkit; \
    for pw in 1.65.0 1.64.1; do npx -y playwright@$pw install chromium webkit; done; \
    chown -R runner:runner /opt/ms-playwright; \
    rm -rf /root/.npm /var/lib/apt/lists/*
# GitHub CLI (preinstalled on GitHub-hosted runners; release gates call `gh api`).
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update && apt-get install -y --no-install-recommends gh && rm -rf /var/lib/apt/lists/*
# The official image ships /home/runner as 0777; tools like Next.js SWC refuse to cache under a world-writable parent.
RUN chmod 0755 /home/runner
# npm / pnpm / bun download through the read-only Verdaccio cache on the CI network
# (ci-registry-cache.service, 172.30.0.250). Lockfile integrity hashes are still checked.
ENV NPM_CONFIG_REGISTRY=http://172.30.0.250:4873/
USER runner
