#!/usr/bin/env bash
# Run ON THE VM (as root). Creates the stack's Kubernetes Secrets with fresh random values.
# Values are generated here and never printed. Idempotent: existing secrets are left alone.
set -euo pipefail
K="k3s kubectl -n aira-fms"
k3s kubectl get ns aira-fms >/dev/null 2>&1 || k3s kubectl create ns aira-fms
rnd() { openssl rand -hex 24; }
if ! $K get secret fms-postgres >/dev/null 2>&1; then
  $K create secret generic fms-postgres --from-literal=POSTGRES_PASSWORD="$(rnd)"
fi
if ! $K get secret fms-seaweed-env >/dev/null 2>&1; then
  $K create secret generic fms-seaweed-env \
    --from-literal=WEED_JWT_SIGNING_KEY="$(rnd)" --from-literal=WEED_JWT_SIGNING_READ_KEY="$(rnd)" \
    --from-literal=WEED_JWT_FILER_SIGNING_KEY="$(rnd)" --from-literal=WEED_JWT_FILER_SIGNING_READ_KEY="$(rnd)"
fi
if ! $K get secret fms-seaweed-s3 >/dev/null 2>&1; then
  AK="AK$(openssl rand -hex 8)"; SK="$(rnd)"
  B='"Read:aira-fms-documents","Write:aira-fms-documents","List:aira-fms-documents","Read:aira-fms-quarantine","Write:aira-fms-quarantine","List:aira-fms-quarantine"'
  printf '{"identities":[{"name":"aira-hub","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":[%s]}]}' "$AK" "$SK" "$B" > /tmp/s3.json
  $K create secret generic fms-seaweed-s3 --from-file=s3.json=/tmp/s3.json
  shred -u /tmp/s3.json
fi
echo "secrets present:"; $K get secret -o name
