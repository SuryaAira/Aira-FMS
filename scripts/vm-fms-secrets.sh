#!/usr/bin/env bash
# Run ON THE VM (root). Builds the FMS app secret from the stack's own secrets and a scoped OpenBao token.
# Requires secret fms-jwt (key "secret") to exist already (pushed from the Mac over stdin). Never prints values.
set -euo pipefail
K="k3s kubectl -n aira-fms"
INIT=/root/openbao-init.json
BAO() { $K exec -i openbao-0 -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$(python3 -c "import json;print(json.load(open('$INIT'))['root_token'])")" "$@"; }
if $K get secret fms-app-env >/dev/null 2>&1; then echo "fms-app-env already exists"; exit 0; fi
BAO bao policy write fms-app - >/dev/null <<'POL'
path "transit/datakey/plaintext/docs-master" { capabilities = ["update"] }
path "transit/decrypt/docs-master"           { capabilities = ["update"] }
POL
TOK=$(BAO bao token create -policy=fms-app -period=720h -format=json | python3 -c 'import sys,json;print(json.load(sys.stdin)["auth"]["client_token"])')
S3JSON=$($K get secret fms-seaweed-s3 -o jsonpath='{.data.s3\.json}' | base64 -d)
AK=$(echo "$S3JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["identities"][0]["credentials"][0]["accessKey"])')
SK=$(echo "$S3JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["identities"][0]["credentials"][0]["secretKey"])')
PW=$($K get secret fms-postgres -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d)
JW=$($K get secret fms-jwt -o jsonpath='{.data.secret}' | base64 -d)
$K create secret generic fms-app-env --from-literal=FMS_DB_PASSWORD="$PW" --from-literal=FMS_S3_ACCESS_KEY="$AK" \
  --from-literal=FMS_S3_SECRET_KEY="$SK" --from-literal=FMS_BAO_TOKEN="$TOK" --from-literal=FMS_ACTOR_JWT_SECRET="$JW"
echo "fms-app-env created (token is periodic, 30 days; renew or recreate before then)"
