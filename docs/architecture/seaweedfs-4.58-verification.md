# SeaweedFS 4.58 verification (lite local stack)

Date: 17 December 2026 · Image: `chrislusf/seaweedfs:4.58` (newest numeric tag on Docker Hub that day, 4.40 or newer is required) · Where: the lite stack on this Mac (`deploy/local/compose.lite.yaml`, `scripts/lite-smoke.sh`).

This resolves some of the "VERIFY AGAINST RELEASE" items in `seaweedfs-poc-vm-plan.md`. Items not listed here are still unverified.

## Verified

| Item | Result |
|---|---|
| Binary path and image defaults | `/usr/bin/weed` exists. Entrypoint is `/entrypoint.sh`, default command is `mini -dir=/data`. The image sets no `USER`, so it runs as root |
| `weed server` flags | Present: `-dir`, `-filer`, `-s3`, `-s3.config`, `-master.volumeSizeLimitMB`, `-master.defaultReplication`, `-master.peers`, `-ip.bind`, `-metricsPort`, `-iam.config`, `-s3.cert.file`, `-s3.key.file`, `-filer.encryptVolumeData`, `-s3.encryptVolumeData` |
| Standalone `weed s3` flags | Present: `-config`, `-iam.config`, `-filer`, `-port`, `-cert.file`, `-key.file`, `-allowDeleteBucketNotEmpty`. The S3 identity file is `-config` for `weed s3` and `-s3.config` for `weed server` |
| JWT signing keys as environment variables | From `weed scaffold -config=security`: `WEED_JWT_SIGNING_KEY`, `WEED_JWT_SIGNING_READ_KEY`, `WEED_JWT_FILER_SIGNING_KEY`, `WEED_JWT_FILER_SIGNING_READ_KEY`. The server starts and works with all four set |
| `security.toml` lookup order | `./security.toml`, `$HOME/.seaweedfs/security.toml`, `/etc/seaweedfs/security.toml`. Any value can be set as `WEED_` + upper-cased key with `.` replaced by `_` |
| Bucket creation | `weed shell` command `s3.bucket.create -name <bucket>` works without taking a lock |
| S3 identity format | `s3.json` with `identities`, `credentials` and `actions` works. Actions scoped as `Read:<bucket>`, `Write:<bucket>`, `List:<bucket>` work |
| `Write` covers delete | A hub identity with only `Read`, `Write` and `List` on a bucket could upload, download and delete objects |
| Scope enforcement | The same identity was refused when writing to a bucket outside its actions |
| Unsigned and wrong-credential requests | Unsigned request returned HTTP 403; wrong credentials were refused (with the identity file present) |
| **No identity file means open access** | A separate container started without `-s3.config` answered an unsigned bucket listing and an unsigned bucket creation with HTTP 200. The S3 gateway must never start without its identity file, and a deployment check must confirm that unsigned requests are refused |
| AWS CLI v2.43.4 | Default checksum behaviour works for a 200 KB single-part upload and download |
| Persistence | An object (checksum matched) and a PostgreSQL row survived a full `down` and `up` with volumes kept |
| Idle memory after the smoke test | SeaweedFS (all four roles in one process) about 76 MiB, PostgreSQL 23 MiB, OpenBao dev 22 MiB |

## Not verified yet

- Multipart and large uploads; aws-chunked uploads from other SDK versions.
- Standalone volume, filer and S3 containers (the lite stack uses one `weed server` process). Flags such as `-mserver`, `-max`, `-minFreeSpace`, `-rack` and `-dataCenter`.
- Replication string `001` placement across volume servers on one host; behaviour with a volume server down; `volume.fix.replication`.
- TLS on the S3 gateway (flags exist, not exercised); the effect of `WEED_CORS_ALLOWED_ORIGINS_VALUES`.
- Object Lock, versioning and bucket policies.
- Healthcheck URLs inside the container; metric names.

## OpenBao note

The lite stack runs OpenBao 2.7.3 in dev mode. It keeps keys in memory, so **a restart loses the `docs-master` key and any file keys wrapped with it become unrecoverable**. This was observed in the restart test. Re-run `make lite-bootstrap` after a restart to recreate the key. For anything beyond throwaway test data, use a non-dev OpenBao server with persistent storage and an unseal step.
