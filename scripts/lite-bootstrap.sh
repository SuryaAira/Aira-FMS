#!/usr/bin/env bash
# One-time (idempotent) setup after `make lite-up`:
#   - OpenBao: enable the transit engine and create the document master key
#   - SeaweedFS: create the buckets (done with `weed shell`, so no S3 identity needs bucket-admin rights)
set -euo pipefail
cd "$(dirname "$0")/.."

set -a; . deploy/local/.env; set +a
COMPOSE=(docker-compose -f deploy/local/compose.lite.yaml --env-file deploy/local/.env)
BAO=http://127.0.0.1:8200
bao_curl() { curl -fsS -H "X-Vault-Token: ${OPENBAO_DEV_ROOT_TOKEN}" "$@"; }

wait_for() { # name, command...
  local name=$1; shift
  for _ in $(seq 1 60); do
    if "$@" >/dev/null 2>&1; then echo "  ready: $name"; return 0; fi
    sleep 2
  done
  echo "  TIMEOUT waiting for $name" >&2; return 1
}

echo "Waiting for services"
wait_for postgres  "${COMPOSE[@]}" exec -T postgres pg_isready -U aira_fms -d aira_fms
wait_for openbao   curl -fsS "$BAO/v1/sys/health"
wait_for seaweedfs curl -s -o /dev/null --max-time 3 http://127.0.0.1:9333/cluster/status

echo "OpenBao: transit engine and master key"
if bao_curl "$BAO/v1/sys/mounts" | grep -q '"transit/"'; then
  echo "  transit already enabled"
else
  bao_curl -X POST -d '{"type":"transit"}' "$BAO/v1/sys/mounts/transit" && echo "  transit enabled"
fi
if bao_curl "$BAO/v1/transit/keys/docs-master" >/dev/null 2>&1; then
  echo "  key docs-master already exists"
else
  bao_curl -X POST -d '{"type":"aes256-gcm96"}' "$BAO/v1/transit/keys/docs-master" >/dev/null && echo "  key docs-master created"
fi

echo "SeaweedFS: buckets"
# S3 may need a few seconds after the master is up; retry the shell command.
for attempt in 1 2 3 4 5; do
  if printf 's3.bucket.create -name aira-fms-documents\ns3.bucket.create -name aira-fms-quarantine\ns3.bucket.create -name aira-fms-other\nexit\n' \
     | "${COMPOSE[@]}" exec -T seaweedfs /usr/bin/weed shell -master=localhost:9333 -filer=localhost:8888 2>&1 | tail -15; then
    break
  fi
  sleep 3
done
echo "Bootstrap finished."
