#!/usr/bin/env bash
# Inside the job container: start the inner Docker engine, then register an ephemeral
# runner, take exactly one job, and exit.
set -euo pipefail
sudo sh -c 'dockerd >/var/log/dockerd.log 2>&1 &'
for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 1; done
docker info >/dev/null 2>&1 || { echo "inner dockerd did not start" >&2; sudo tail -n 50 /var/log/dockerd.log >&2; exit 1; }
cd /home/runner
./config.sh --unattended --ephemeral --disableupdate --replace \
  --url "$ORG_URL" --token "$REG_TOKEN" --name "$RUNNER_NAME" --labels imac --work _work
unset REG_TOKEN
exec ./run.sh
