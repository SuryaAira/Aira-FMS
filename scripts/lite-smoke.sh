#!/usr/bin/env bash
# Smoke test for the lite stack. Prints no secrets. Exit code 1 if any check fails.
set -uo pipefail
cd "$(dirname "$0")/.."

set -a; . deploy/local/.env; set +a
COMPOSE=(docker-compose -f deploy/local/compose.lite.yaml --env-file deploy/local/.env)
S3=http://127.0.0.1:8333
fail=0
ok()  { printf '  [ok]   %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; fail=1; }
aws_s3() { AWS_ACCESS_KEY_ID="$S3_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY" AWS_DEFAULT_REGION=us-east-1 AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "$S3" "$@"; }

echo "A. Service health"
"${COMPOSE[@]}" exec -T postgres pg_isready -U aira_fms -d aira_fms >/dev/null 2>&1 && ok "PostgreSQL ready" || bad "PostgreSQL not ready"
curl -fsS "http://127.0.0.1:8200/v1/sys/health" >/dev/null 2>&1 && ok "OpenBao healthy" || bad "OpenBao not healthy"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:9333/cluster/status)
[ "$code" = "200" ] && ok "SeaweedFS master up" || bad "SeaweedFS master not up (HTTP $code)"

echo "B. S3 access control"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$S3/aira-fms-documents/")
{ [ "$code" = "403" ] || [ "$code" = "401" ]; } && ok "unsigned request refused (HTTP $code)" || bad "unsigned request NOT refused (HTTP $code)"
AWS_ACCESS_KEY_ID=wrong AWS_SECRET_ACCESS_KEY=wrong AWS_DEFAULT_REGION=us-east-1 AWS_EC2_METADATA_DISABLED=true \
  aws --endpoint-url "$S3" s3 ls s3://aira-fms-documents >/dev/null 2>&1 && bad "wrong credentials accepted" || ok "wrong credentials refused"
aws_s3 s3 ls s3://aira-fms-documents >/dev/null 2>&1 && ok "hub identity can list its bucket" || bad "hub identity cannot list its bucket"
echo probe > /tmp/aira-fms-probe.txt
aws_s3 s3 cp /tmp/aira-fms-probe.txt s3://aira-fms-other/probe.txt >/dev/null 2>&1 \
  && bad "hub identity wrote to a bucket outside its scope" || ok "hub identity refused on an out-of-scope bucket"
rm -f /tmp/aira-fms-probe.txt

echo "C. Encrypt, store, read back, tamper, delete"
OPENBAO_DEV_ROOT_TOKEN="$OPENBAO_DEV_ROOT_TOKEN" S3_ACCESS_KEY="$S3_ACCESS_KEY" S3_SECRET_KEY="$S3_SECRET_KEY" \
  python3 scripts/lite_roundtrip.py || fail=1

echo
[ "$fail" -eq 0 ] && echo "SMOKE TEST PASSED" || echo "SMOKE TEST FAILED"
exit "$fail"
