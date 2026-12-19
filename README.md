# Aira-FMS

This is for onboarding storage repo.

Candidate document management for AIRA HR: accounts, clients, a candidate-owned document vault, encrypted storage, malware scanning, key management and role/attribute-based access. The design is local first, then a single-node k3s VM.

## Layout

| Path | Contents |
|---|---|
| `docs/architecture/` | Tenancy and access model, Kubernetes design, identity decision, SeaweedFS POC plan, SeaweedFS 4.58 verification |
| `docs/proposal/` | Management proposal (PDF, 3 pages) |
| `deploy/local/compose.lite.yaml` | Lite local stack: PostgreSQL, OpenBao (dev mode), SeaweedFS |
| `deploy/local/k3d-config.yaml` | Local Kubernetes config for later. Untested |
| `scripts/` | `preflight.sh`, `lite-env.sh`, `lite-bootstrap.sh`, `lite-smoke.sh`, `lite_roundtrip.py` |
| `Makefile` | Entry points (run `make help`) |

## Lite local stack

Needs Colima (or Docker), `docker-compose`, the AWS CLI and Python 3 with `cryptography`.

```bash
make colima-up        # start the container runtime
make lite-up          # generates local secrets (git-ignored) and starts the stack
make lite-bootstrap   # OpenBao transit key and the SeaweedFS buckets
make lite-smoke       # end-to-end check
make lite-down        # stop, keeping data
make lite-reset       # stop and delete data and local secrets
```

What the smoke test proves: services are healthy; unsigned and wrong-credential S3 requests are refused; the hub identity is limited to its buckets; a file is encrypted with a per-file key wrapped by OpenBao, stored in SeaweedFS, recorded in PostgreSQL, read back and decrypted; tampering and a swapped record are detected; deleting works.

Limits of the lite stack:
- **OpenBao runs in dev mode.** A restart loses its keys, so anything encrypted before the restart can no longer be decrypted. Use it for throwaway test data only.
- PostgreSQL is published on `127.0.0.1:55432` (the Mac already runs Postgres on 5432).
- Everything is published on `127.0.0.1` for convenience. The VM layout exposes only HTTPS.
- Not covered yet: ClamAV, Keycloak, the hub application, the gateway, Kubernetes.

## Status

- Design documents are written (docs/architecture, docs/proposal).
- The lite stack runs and its smoke test passes on this Mac (see `docs/architecture/seaweedfs-4.58-verification.md`).
- The full stack and the Kubernetes layout are not built or tested locally. They need more disk and RAM than this Mac has free, so they go on the VM.
- The VM target is single-node k3s: 4 vCPU, 8 GB RAM, 100 GB SSD, with the existing Keycloak reused (new candidate realm).

## Documents

- [Tenancy and access model](docs/architecture/tenancy-and-access-model.md)
- [Kubernetes deployment design](docs/architecture/kubernetes-deployment-design.md)
- [SeaweedFS POC plan](docs/architecture/seaweedfs-poc-vm-plan.md) (written for Docker Compose; the object key convention is superseded by the tenancy document)
- [SeaweedFS 4.58 verification](docs/architecture/seaweedfs-4.58-verification.md)
- [Identity decision: reuse the existing Keycloak](docs/architecture/identity-keycloak-decision.md)
