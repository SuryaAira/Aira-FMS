#!/usr/bin/env bash
# Run ON THE VM (root), after the stack is up. Idempotent. Never prints secrets.
#  - OpenBao: init (3 shares, threshold 2), unseal, enable transit, create docs-master
#  - SeaweedFS: create buckets
# Init output (unseal keys + root token) is written to /root/openbao-init.json (mode 600).
# Move it off the VM and out of reach once the POC is signed off; losing it means losing the master key.
set -euo pipefail
K="k3s kubectl -n aira-fms"
BAO() { $K exec -i openbao-0 -- env BAO_ADDR=http://127.0.0.1:8200 "$@"; }
INIT=/root/openbao-init.json
if [ ! -f $INIT ]; then
  umask 077
  BAO bao operator init -key-shares=3 -key-threshold=2 -format=json > $INIT
  echo "openbao initialised"
fi
if { BAO bao status -format=json || true; } | python3 -c 'import sys,json;sys.exit(0 if json.load(sys.stdin)["sealed"] else 1)'; then
  for i in 0 1; do
    KEY=$(python3 -c "import json;print(json.load(open('$INIT'))['unseal_keys_b64'][$i])")
    BAO bao operator unseal "$KEY" >/dev/null
  done
  echo "openbao unsealed"
fi
TOKEN=$(python3 -c "import json;print(json.load(open('$INIT'))['root_token'])")
BAO env BAO_TOKEN="$TOKEN" bao secrets list -format=json | grep -q '"transit/"' || BAO env BAO_TOKEN="$TOKEN" bao secrets enable transit >/dev/null
BAO env BAO_TOKEN="$TOKEN" bao read transit/keys/docs-master >/dev/null 2>&1 || BAO env BAO_TOKEN="$TOKEN" bao write -f transit/keys/docs-master type=aes256-gcm96 >/dev/null
echo "transit + docs-master ready"
printf 's3.bucket.create -name aira-fms-documents\ns3.bucket.create -name aira-fms-quarantine\nexit\n' \
  | $K exec -i seaweedfs-0 -- /usr/bin/weed shell -master=localhost:9333 -filer=localhost:8888 2>&1 | tail -4
