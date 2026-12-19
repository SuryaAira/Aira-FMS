#!/usr/bin/env bash
# Run the FMS service against the local lite stack. Secrets come from deploy/local/.env; the actor-JWT secret is
# generated once into deploy/local/.fms-jwt-secret (git-ignored). Nothing is printed.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; . deploy/local/.env; set +a
[ -f deploy/local/.fms-jwt-secret ] || { umask 077; openssl rand -hex 32 > deploy/local/.fms-jwt-secret; }
export FMS_ACTOR_JWT_SECRET="$(cat deploy/local/.fms-jwt-secret)"
export FMS_DB_PASSWORD="$POSTGRES_PASSWORD" FMS_S3_ACCESS_KEY="$S3_ACCESS_KEY" FMS_S3_SECRET_KEY="$S3_SECRET_KEY" FMS_BAO_TOKEN="$OPENBAO_DEV_ROOT_TOKEN"
cd fms-service
exec ./mvnw -q spring-boot:run
