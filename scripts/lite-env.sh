#!/usr/bin/env bash
# Generates deploy/local/.env (random local secrets) and deploy/local/generated/s3.json.
# Refuses to overwrite an existing .env. Secret values are never printed.
set -euo pipefail
cd "$(dirname "$0")/.."

dir=deploy/local
env_file="$dir/.env"
gen="$dir/generated"

if [ -f "$env_file" ]; then
  echo "$env_file already exists; not overwriting. Delete it (and run 'make lite-reset') to regenerate."
  exit 0
fi

umask 077
mkdir -p "$gen"
rnd() { openssl rand -hex "$1"; }

cat > "$env_file" <<EOF
POSTGRES_PASSWORD=$(rnd 16)
OPENBAO_DEV_ROOT_TOKEN=$(rnd 16)
S3_ACCESS_KEY=$(rnd 10)
S3_SECRET_KEY=$(rnd 20)
WEED_JWT_SIGNING_KEY=$(rnd 24)
WEED_JWT_SIGNING_READ_KEY=$(rnd 24)
WEED_JWT_FILER_SIGNING_KEY=$(rnd 24)
WEED_JWT_FILER_SIGNING_READ_KEY=$(rnd 24)
EOF

# shellcheck disable=SC1090
set -a; . "$env_file"; set +a

# One S3 identity for the hub, limited to the two document buckets.
cat > "$gen/s3.json" <<EOF
{
  "identities": [
    {
      "name": "aira-hub",
      "credentials": [
        { "accessKey": "${S3_ACCESS_KEY}", "secretKey": "${S3_SECRET_KEY}" }
      ],
      "actions": [
        "Read:aira-fms-documents", "Write:aira-fms-documents", "List:aira-fms-documents",
        "Read:aira-fms-quarantine", "Write:aira-fms-quarantine", "List:aira-fms-quarantine"
      ]
    }
  ]
}
EOF
chmod 600 "$env_file" "$gen/s3.json"
echo "Wrote $env_file and $gen/s3.json (mode 600, git-ignored)."
