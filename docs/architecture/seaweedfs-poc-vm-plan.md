# SeaweedFS POC on a Single VM: Implementation Plan

| Field | Value |
|---|---|
| System | AIRA HR (Aira Hub Backend, Spring Boot, PostgreSQL, Keycloak) |
| Component | Object storage for candidate onboarding documents (SeaweedFS, S3 API) |
| Status | Draft for POC. Not approved for production data. |
| Audience | An infrastructure or backend engineer who is new to SeaweedFS |
| Owner | INFRA_OWNER_NAME |
| Last reviewed | REVIEW_DATE |

## Conventions used in this document

- `ALL_CAPS` values are placeholders the operator supplies. A full list is in section 21.
- **VERIFY AGAINST RELEASE** marks any SeaweedFS flag, endpoint, file format or behaviour that must be confirmed against the exact SeaweedFS release chosen in section 6 before use. Do not deploy a command marked this way until it has been checked against that release's `weed <command> -h` output and release notes.
- `$` is a command run as the admin user (`aira-ops`) with `sudo` where shown. `#` lines inside code blocks are comments.
- Names used throughout and never changed in this document:

| Item | Value |
|---|---|
| SeaweedFS VM hostname | `SEAWEEDFS_VM_HOSTNAME` |
| SeaweedFS VM private IP | `PRIVATE_IP` |
| App VM private IP | `APP_VM_IP` |
| Admin source range | `ADMIN_CIDR` |
| S3 endpoint DNS name | `S3_HOSTNAME` (for example `s3.aira.internal`) |
| S3 endpoint URL (the only client-facing address) | `https://S3_HOSTNAME:8443` |
| Documents bucket | `aira-hr-documents` |
| Quarantine bucket | `aira-hr-quarantine` |
| Nextcloud bucket (only if section 17 is pursued) | `aira-nextcloud-primary` |
| Compose project directory | `/opt/seaweedfs` |
| Metadata and master state | `/srv/seaweedfs/master`, `/srv/seaweedfs/filer` (OS disk) |
| Data disk mount points | `/data/disk01` to `/data/disk10` |
| Volume data directory per disk | `/data/diskNN/volume` |
| App-side storage env file | `/etc/aira/storage.env` on the app VM |
| AWS CLI test profile | `seaweed-poc` |

Port plan, used consistently in every section:

| Port | Component | Bound to | Reachable from |
|---|---|---|---|
| 22/tcp | sshd | `PRIVATE_IP` | `ADMIN_CIDR` only |
| 8443/tcp | nginx TLS proxy in front of the S3 gateway | `PRIVATE_IP` | `APP_VM_IP` only (plus the VM itself) |
| 8333/tcp | SeaweedFS S3 gateway (plain HTTP) | Docker network only, not published | nginx container only |
| 9333/tcp, 19333/tcp | SeaweedFS master HTTP / gRPC | 9333 published to `127.0.0.1` only; gRPC not published | containers; admin via SSH tunnel |
| 8888/tcp, 18888/tcp | SeaweedFS filer HTTP / gRPC | 8888 published to `127.0.0.1` only; gRPC not published | containers; admin via SSH tunnel |
| 8080/tcp, 18080/tcp | SeaweedFS volume servers HTTP / gRPC (10 containers) | Docker network only | containers only |
| 9324, 9325, 9326, 9327 | Metrics: master, volume, filer, S3 | Docker network only | Prometheus container only |
| 9100 | node-exporter | Docker network only | Prometheus container only |
| 9090 | Prometheus | `127.0.0.1` only | admin via SSH tunnel |
| 9093 | Alertmanager | `127.0.0.1` only | admin via SSH tunnel |

The default gRPC port of each SeaweedFS component is its HTTP port plus 10000. **VERIFY AGAINST RELEASE**.

---

## 1. Scope, goals, non-goals

### 1.1 Scope

A single Ubuntu VM running SeaweedFS in Docker Compose, exposing an S3-compatible endpoint on a private network to one client: the Aira Hub backend on the app VM. The backend (not covered here as code) receives candidate uploads, scans them with ClamAV, encrypts identity documents (Aadhaar, PAN) per file, and writes the resulting objects to SeaweedFS.

In scope:

- VM sizing, disk layout, OS hardening, Docker install.
- SeaweedFS master, 10 volume servers, filer, S3 gateway, TLS proxy, monitoring.
- Buckets, credentials, TLS, firewalling.
- Persistence, functional and failure tests with synthetic data.
- Backup, restore drill, runbook.
- The handoff contract the Spring Boot application consumes.

### 1.2 Goals

1. Prove that the hub can store and retrieve encrypted document objects through a standard S3 API against self-hosted storage on a private network.
2. Prove data survives container restarts, volume-server restarts and VM reboots.
3. Prove one data-disk failure does not lose data (via cross-disk replication, section 4).
4. Prove backups can be restored to a clean stack with checksum-verified results.
5. Produce a deployment that can move to two VMs or Kubernetes without changing the application contract (section 18).

### 1.3 Non-goals

- No change to frontend screens (Aira-Hub-Frontend). Errors surface through the backend's existing error responses.
- No staff file manager work. Nextcloud is out of scope except the note in section 17.
- No high availability. One VM is a single point of failure.
- No production data. Synthetic test documents only; never real Aadhaar, PAN or other identity documents, including "redacted" real ones.
- No Java code in this document.
- No compliance claim. Deploying SeaweedFS does not make the platform compliant with the DPDP Act 2023, UIDAI rules on Aadhaar handling, ISO 27001 or any other framework. Compliance depends on application controls (encryption, access control, retention, audit), operational process and legal review. That assessment is separate from this POC.

### 1.4 What the POC proves and does not prove

| Proves | Does not prove |
|---|---|
| S3 API compatibility for the operations the hub uses (PUT, GET, HEAD, DELETE, ListObjectsV2, multipart upload) | Compatibility with every S3 feature (Object Lock, versioning, bucket policies, SSE). These are open items (section 21). |
| Data persists across container restart, volume server restart and host reboot | Durability against loss of the whole VM, its storage backend or the site |
| One data-disk loss is survivable with replication `001` | Survival of two concurrent disk failures holding both copies of a volume |
| The S3 endpoint is reachable only from the app VM over TLS | Resistance to a compromised app VM (the app VM holds valid credentials) |
| Backup and restore of objects, metadata and configuration works within a measured time | A production RPO/RTO commitment |
| Throughput and latency adequate for POC volumes on this VM | Production-scale performance |

### 1.5 Phases (the application stays runnable at every phase)

| Phase | Work | Application impact |
|---|---|---|
| 0 | Provision VM, network, disks | None |
| 1 | OS hardening, disk layout, Docker | None |
| 2 | SeaweedFS stack, buckets, credentials, TLS | None |
| 3 | Persistence, functional and failure tests with AWS CLI from the app VM | None. Tests use a CLI profile, not the app. |
| 4 | Monitoring, backup, restore drill | None |
| 5 | Backend integration behind a storage-provider switch (section 16), default off | App unchanged until the switch is turned on in a non-production environment |

---

## 2. Architecture

```
                         PRIVATE SUBNET  PRIVATE_SUBNET_CIDR   (no public IPs on either VM)
 +--------------------------------------+          +------------------------------------------------------------+
 | APP VM  (APP_VM_IP)                  |          | SEAWEEDFS VM  (PRIVATE_IP)  Ubuntu 24.04 LTS               |
 |                                      |          |                                                            |
 |  Aira Hub backend (Spring Boot)      |          |  sshd :22  <---------------- ADMIN_CIDR only               |
 |   - upload API (frontend unchanged)  |          |                                                            |
 |   - ClamAV scan                      |  TLS     |  +-------------------- Docker network "seaweed" --------+  |
 |   - per-file encryption (Aadhaar,PAN)| 8443/tcp |  |                                                      |  |
 |   - DocumentStorageService ---------------------------> nginx :8443 (PRIVATE_IP:8443, TLS termination)  |  |
 |     (AWS SDK, SigV4, path-style)     |          |  |        |                                             |  |
 |                                      |          |  |        v  http :8333 (not published)                 |  |
 |  PostgreSQL (metadata only,          |          |  |    s3 gateway  ---gRPC--->  filer :8888/18888        |  |
 |   never binaries)                    |          |  |                               | metadata: leveldb2   |  |
 |  Keycloak                            |          |  |                               | /srv/seaweedfs/filer |  |
 +--------------------------------------+          |  |                               v                      |  |
                                                   |  |    master :9333/19333  (/srv/seaweedfs/master)       |  |
                                                   |  |        ^ heartbeats          | assigns file ids      |  |
                                                   |  |        |                     v                       |  |
                                                   |  |  volume01 ... volume10   :8080/18080 each            |  |
                                                   |  |   |          |                                        |  |
                                                   |  |  /data/disk01/volume ... /data/disk10/volume (XFS)    |  |
                                                   |  |                                                      |  |
                                                   |  |  prometheus :9090 (127.0.0.1)  alertmanager :9093    |  |
                                                   |  |  node-exporter (host fs, read-only)                  |  |
                                                   |  +------------------------------------------------------+  |
                                                   |   127.0.0.1:9333 master UI, 127.0.0.1:8888 filer UI        |
                                                   |   (reach via: ssh -L ... aira-ops@PRIVATE_IP)              |
                                                   +------------------------------------------------------------+
                                                                         |
                                                                         | outbound only: encrypted backups
                                                                         v
                                                              BACKUP_REMOTE (off-VM, encrypted)
```

Network paths allowed:

| From | To | Port | Purpose |
|---|---|---|---|
| `ADMIN_CIDR` | `PRIVATE_IP` | 22/tcp | Administration (SSH, key only) |
| `APP_VM_IP` | `PRIVATE_IP` | 8443/tcp | S3 API over TLS |
| SeaweedFS VM | `BACKUP_REMOTE_HOST` | `BACKUP_REMOTE_PORT` | Backups |
| SeaweedFS VM | Ubuntu mirrors, Docker registry, `NTP_SERVERS` | 80, 443, 123 | Updates, images, time |

Everything else inbound is dropped by the cloud network security group and by the host firewall (section 5). No SeaweedFS master, volume, filer, metrics or admin port is reachable from outside the VM.

Data flow for one upload: browser -> hub (existing endpoint) -> ClamAV scan -> encrypt (identity documents) -> `PUT https://S3_HOSTNAME:8443/aira-hr-documents/<key>` -> nginx -> S3 gateway -> filer (metadata) + volume servers (chunks, two copies on two disks) -> success -> hub writes metadata row (key, SHA-256, size, content type, key reference) to PostgreSQL.

---

## 3. Sizing and capacity

### 3.1 VM size

| Resource | Minimum | Recommended | Notes |
|---|---|---|---|
| vCPU | 4 | 4 | 4 vCPU is the stated target. 2 vCPU works for a smoke test only; 10 volume servers plus filer and TLS proxy compete for CPU during large or concurrent uploads. |
| RAM | 8 GB | 16 GB | With 8 GB, halve the volume server memory limits in section 7. 16 GB leaves room for page cache, which matters for read latency. |
| OS disk | 64 GB | 100 GB SSD | Holds OS, Docker images and logs, filer metadata (leveldb2), master state, Prometheus data (15 days) and backup staging. |
| Data disks | 10 x 64 GB | 10 x `DATA_DISK_SIZE_GB` from 3.3 | All the same size and performance class. Mixed sizes complicate placement. |
| Network | 1 Gbps | 10 Gbps if available | A 2 GB upload at 1 Gbps takes about 17 s of wire time. |

**Assumption stated explicitly:** "10 disks" means **10 data disks plus 1 separate OS disk**, 11 block devices in total.

### 3.2 Storage growth inputs (operator fills in)

| # | Input | Symbol | Value | Source / owner |
|---|---|---|---|---|
| 1 | Candidates onboarded per month (current) | `C` | `CANDIDATES_PER_MONTH` | Product / ops |
| 2 | Monthly growth rate of candidates | `g` | `MONTHLY_GROWTH_RATE` | Product |
| 3 | Documents per candidate | `N` | `DOCS_PER_CANDIDATE` | Onboarding checklist |
| 4 | Average stored size per document (after encryption) | `S` | `AVG_DOC_SIZE_MB` | Measure from synthetic samples |
| 5 | Re-uploads / replaced versions kept, as a factor | `V` | `VERSION_FACTOR` (1.0 if replaced docs are deleted) | Product |
| 6 | Quarantine share of uploads stored (if quarantine used) | `q` | `QUARANTINE_SHARE` | Security |
| 7 | Retention period | `H` | `RETENTION_MONTHS` | Legal / HR policy |
| 8 | Replication copies (fixed by this design) | `R` | 2 (replication `001`) | Section 4 |
| 9 | Fill ceiling (below the 85% alert) | `F` | 0.80 | Section 13 |
| 10 | Safety margin for estimate error | `m` | 0.30 | Engineering |

Per-file encryption overhead (IV, auth tag, header) is small relative to document size; measure it with the hub's encryption format and fold it into `S`.

### 3.3 Calculation

```
monthly_logical_GB(t) = C * (1+g)^t * N * S * V * (1+q) / 1024
logical_GB            = sum over t = 0..H-1 of monthly_logical_GB(t)        # data held at end of retention window
required_raw_GB       = logical_GB * (1+m) * R
DATA_DISK_SIZE_GB     = ceil( required_raw_GB / (10 * F) ), rounded up to the provider's disk size
```

Illustrative only (not an estimate for AIRA): C = 2000, g = 0, N = 6, S = 1.5 MB, V = 1.0, q = 0, H = 36.

- monthly = 2000 x 6 x 1.5 / 1024 = 17.6 GB; logical = 17.6 x 36 = 633 GB
- raw = 633 x 1.3 x 2 = 1646 GB
- per disk = 1646 / (10 x 0.8) = 206 GB, so provision 256 GB disks.

### 3.4 How the 10 disks are used

- Each disk is one XFS filesystem mounted at `/data/diskNN`, holding exactly one SeaweedFS volume server's directory `/data/diskNN/volume`.
- 10 volume server containers, `volume01` to `volume10`, one per disk.
- The master's default replication is `001`: every volume has two copies on two different volume servers in the same rack, which here means two different disks. The replication string digits mean other data centre, other rack, other server in the same rack, and the SeaweedFS wiki confirms this (verified 2026-12-15). Placement depends on each volume server's `-dataCenter` and `-rack` labels being set correctly, so the labels in section 7 must be checked with `volume.list` after start. **VERIFY AGAINST RELEASE** (that the two copies land on different volume servers on the same host, and that the labels are honoured in the chosen release).
- Usable capacity is therefore about half of raw: `10 x DATA_DISK_SIZE_GB x F / 2`.

### 3.5 Volume sizing inside SeaweedFS

SeaweedFS stores many objects inside large "volume" files. Two settings decide how many fit on a disk:

| Setting | Where | Value | Rule |
|---|---|---|---|
| Volume size limit | master `-volumeSizeLimitMB` | `VOLUME_SIZE_LIMIT_MB`, recommended 10000 for disks up to 500 GB, 30000 above | Smaller volumes give finer placement and faster repair; must stay below the per-volume maximum of the build (32 GB for standard builds; larger needs the `large_disk` image variant). **VERIFY AGAINST RELEASE** |
| Max volumes per volume server | volume `-max` | `VOLUME_MAX_PER_DISK` = `floor(DATA_DISK_SIZE_GB * 0.9 * 1024 / VOLUME_SIZE_LIMIT_MB)` | Example: 256 GB disk, 10000 MB limit, gives `floor(23.6)` = 23 |

Each S3 bucket maps to its own SeaweedFS "collection", and the master pre-creates a group of writable volumes per collection and replication setting. With 2 or 3 buckets and replication `001`, that can consume a noticeable number of volume slots on small disks. Check the volume growth count for the chosen release and confirm `10 x VOLUME_MAX_PER_DISK` is well above `buckets x growth_count x 2`. **VERIFY AGAINST RELEASE** (collection-per-bucket behaviour and volume growth defaults).

---

## 4. Disk layout

### 4.1 Layout

| Device (example) | Role | Partition | Filesystem | Label | Mount point |
|---|---|---|---|---|---|
| `/dev/sda` | OS | Ubuntu installer default (EFI + root on LVM or plain) | ext4 | (default) | `/` |
| `DATA_DEV_01` | data | GPT, 1 partition, name `seaweed-d01` | XFS | `disk01` | `/data/disk01` |
| `DATA_DEV_02` | data | GPT, 1 partition, name `seaweed-d02` | XFS | `disk02` | `/data/disk02` |
| ... | ... | ... | ... | ... | ... |
| `DATA_DEV_10` | data | GPT, 1 partition, name `seaweed-d10` | XFS | `disk10` | `/data/disk10` |

Device names (`/dev/sdb`, `/dev/nvme1n1`, ...) are not stable across reboots or providers. Identify each disk by its stable ID (`/dev/disk/by-id/...` or the provider's LUN/serial) and record the mapping:

| Disk | Provider disk name / LUN | `/dev/disk/by-id` path | XFS UUID (after mkfs) | Volume server |
|---|---|---|---|---|
| disk01 | `PROVIDER_DISK_01` | `BYID_01` | `UUID_01` | volume01 |
| ... | | | | |
| disk10 | `PROVIDER_DISK_10` | `BYID_10` | `UUID_10` | volume10 |

### 4.2 Filesystem choice: XFS

| Criterion | XFS | ext4 |
|---|---|---|
| Large files and large directories | Designed for it; allocation groups give parallel I/O | Good, but fewer parallel allocation paths |
| SeaweedFS pattern (few large append-heavy `.dat` files plus `.idx` files) | Strong fit; delayed allocation and extent-based layout reduce fragmentation | Adequate |
| Online growth | `xfs_growfs` online | `resize2fs` online |
| Shrink | Not possible | Possible offline |
| Repair | `xfs_repair` (offline), fast on large FS | `e2fsck`, slower on large FS |
| Ubuntu support | Fully supported (`xfsprogs`) | Default |

XFS is recommended because SeaweedFS writes a small number of large, append-mostly volume files, where XFS's extent allocation and parallel allocation groups perform well, and shrinking is never needed for dedicated data disks.

### 4.3 One volume directory per disk versus RAID or ZFS

| Option | Description | Pros | Cons |
|---|---|---|---|
| **A. JBOD: one XFS per disk, one volume server per disk, SeaweedFS replication `001` (recommended)** | SeaweedFS places two copies of each volume on two different disks | Disk failure isolated to one volume server; SeaweedFS knows where copies are and can re-replicate (`volume.fix.replication`); simple filesystem; maps directly to multi-VM later (replace "other disk" with "other VM") | 50% capacity overhead; repair is a manual shell command in POC |
| B. mdadm RAID 6 or RAID 10 under one filesystem, SeaweedFS replication `000` | Block-level redundancy | Familiar; SeaweedFS sees one disk | Long rebuilds on large disks, rebuild stress can fail a second disk; RAID layer invisible to SeaweedFS; one filesystem corruption affects everything; does not carry over to a multi-VM design |
| C. ZFS raidz2 pool, SeaweedFS replication `000` | Checksummed pool with snapshots | End-to-end checksums, snapshots, compression | Extra memory use (ARC) on a 16 GB VM; out-of-tree kernel module on Ubuntu; another layer to operate; snapshots on the same VM are not backups |
| D. Single volume server with ten `-dir` paths, replication `000` | One process, ten directories | Fewest containers | A disk failure loses every volume on that disk, with no copy |

**Decision: Option A.** Reasons: failure isolation per disk, SeaweedFS-native repair, and the same model scales to a second VM by changing the replication string rather than re-architecting storage.

Durability consequence, stated plainly:

- Replication `001` on one VM protects against **one** data-disk failure (or one volume server's directory being lost).
- It does **not** protect against loss of the VM, its hypervisor, the storage backend, the region, accidental deletion, ransomware, or a bad upgrade. **This single VM is a single point of failure for availability and, without off-VM backups, for data.**
- Replication and RAID are not backups. Section 14 is mandatory.

### 4.4 Commands

Run as root (`sudo -i`) on the SeaweedFS VM. Fill `DATA_DEVS` with the stable by-id paths in disk order. This wipes the listed disks.

```bash
apt-get update && apt-get install -y xfsprogs parted

# 1. Inspect. Confirm none of these are the OS disk.
lsblk -o NAME,SIZE,TYPE,MOUNTPOINT,MODEL,SERIAL
ls -l /dev/disk/by-id/

# 2. Disk list, in order disk01..disk10
DATA_DEVS=(BYID_01 BYID_02 BYID_03 BYID_04 BYID_05 BYID_06 BYID_07 BYID_08 BYID_09 BYID_10)

# 3. Safety check: refuse to continue if any target is mounted or holds the root fs
ROOT_DISK=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")
for d in "${DATA_DEVS[@]}"; do
  real=$(readlink -f "/dev/disk/by-id/$d")
  [[ "$(basename "$real")" == "$ROOT_DISK" ]] && { echo "ABORT: $d is the OS disk"; exit 1; }
  lsblk -no MOUNTPOINT "$real" | grep -q . && { echo "ABORT: $d has mounted partitions"; exit 1; }
done

# 4. Partition, format, label
i=1
for d in "${DATA_DEVS[@]}"; do
  n=$(printf "%02d" $i)
  dev=$(readlink -f "/dev/disk/by-id/$d")
  wipefs -a "$dev"
  parted -s "$dev" mklabel gpt mkpart "seaweed-d$n" xfs 1MiB 100%
  partprobe "$dev"; udevadm settle
  part=$(lsblk -lnpo NAME "$dev" | sed -n 2p)
  mkfs.xfs -f -L "disk$n" "$part"
  i=$((i+1))
done

# 5. Mount points. chattr +i on the EMPTY mount point means that if a disk
#    fails to mount, nothing (including Docker) can write into /data/diskNN
#    on the OS disk.
for n in 01 02 03 04 05 06 07 08 09 10; do
  mkdir -p "/data/disk$n"
  chattr +i "/data/disk$n"
done

# 6. fstab entries by UUID
cp /etc/fstab /etc/fstab.bak.$(date +%F)
for n in 01 02 03 04 05 06 07 08 09 10; do
  uuid=$(blkid -s UUID -o value -t LABEL="disk$n")
  echo "UUID=$uuid  /data/disk$n  xfs  defaults,noatime,nofail,x-systemd.device-timeout=30s  0 0" >> /etc/fstab
done
systemctl daemon-reload
mount -a

# 7. Volume directories live INSIDE the mounted filesystem only
for n in 01 02 03 04 05 06 07 08 09 10; do
  mountpoint -q "/data/disk$n" || { echo "disk$n not mounted"; exit 1; }
  mkdir -p "/data/disk$n/volume"
  chmod 750 "/data/disk$n/volume"
done
```

Mount options explained:

| Option | Reason |
|---|---|
| `UUID=` | Stable across device renaming |
| `noatime` | Avoids a metadata write on every read |
| `nofail` | VM still boots if one data disk is missing, so the remaining nine serve data and SSH works |
| `x-systemd.device-timeout=30s` | Limits boot delay for a missing disk |
| pass `0` | XFS does not use boot-time fsck; repair with `xfs_repair` |

Why `nofail` is safe here: the mount point is immutable (`chattr +i`) and the Compose bind mount points at `/data/diskNN/volume`, which exists only on the mounted filesystem. With `create_host_path: false` in Compose (section 7), a missing disk makes only that one volume container fail to start, rather than silently writing to the OS disk.

The container user must be able to write to `/data/diskNN/volume`. Check which UID the chosen image runs as and set ownership to match: `docker run --rm --entrypoint id chrislusf/seaweedfs:SEAWEEDFS_TAG`, then `chown -R UID:GID /data/disk*/volume /srv/seaweedfs/master /srv/seaweedfs/filer` if it is not root. **VERIFY AGAINST RELEASE** (image default user).

### 4.5 Verification script

`/usr/local/sbin/verify-data-disks.sh` (root:root, mode 750). It exits non-zero on any failure and also writes a Prometheus textfile metric used in section 13.

```bash
#!/usr/bin/env bash
set -uo pipefail
DISKS=(01 02 03 04 05 06 07 08 09 10)
TEXTFILE_DIR=/var/lib/node_exporter/textfile
mkdir -p "$TEXTFILE_DIR"
tmp=$(mktemp "$TEXTFILE_DIR/.disks.XXXX")
fail=0
echo "# HELP aira_data_disk_ok 1 if data disk is mounted, XFS, labelled, writable and matches fstab" >> "$tmp"
echo "# TYPE aira_data_disk_ok gauge" >> "$tmp"
for n in "${DISKS[@]}"; do
  mp="/data/disk$n"; ok=1; why=""
  mountpoint -q "$mp"                                   || { ok=0; why+=" not-mounted"; }
  [[ "$(findmnt -no FSTYPE "$mp")" == "xfs" ]]          || { ok=0; why+=" not-xfs"; }
  src=$(findmnt -no SOURCE "$mp")
  [[ "$(blkid -s LABEL -o value "$src" 2>/dev/null)" == "disk$n" ]] || { ok=0; why+=" wrong-label"; }
  uuid=$(blkid -s UUID -o value "$src" 2>/dev/null)
  grep -q "^UUID=$uuid[[:space:]]\+$mp[[:space:]]" /etc/fstab || { ok=0; why+=" fstab-mismatch"; }
  [[ -d "$mp/volume" ]]                                 || { ok=0; why+=" no-volume-dir"; }
  if [[ $ok -eq 1 ]]; then
    t="$mp/volume/.write-test.$$"
    { echo test > "$t" && sync "$t" && rm -f "$t"; } 2>/dev/null || { ok=0; why+=" not-writable"; }
  fi
  used=$(df --output=pcent "$mp" 2>/dev/null | tail -1 | tr -dc '0-9')
  printf "disk%s %-10s used=%s%%%s\n" "$n" "$([[ $ok -eq 1 ]] && echo OK || echo FAIL)" "${used:-?}" "$why"
  echo "aira_data_disk_ok{disk=\"disk$n\",mountpoint=\"$mp\"} $ok" >> "$tmp"
  [[ $ok -eq 1 ]] || fail=1
done
chmod 644 "$tmp"; mv "$tmp" "$TEXTFILE_DIR/aira_data_disks.prom"
exit $fail
```

Run it once now and after every reboot:

```bash
sudo /usr/local/sbin/verify-data-disks.sh   # expected: 10 lines "OK", exit code 0
```

Schedule it every 5 minutes with a systemd timer:

```ini
# /etc/systemd/system/verify-data-disks.service
[Unit]
Description=Verify SeaweedFS data disks
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/verify-data-disks.sh

# /etc/systemd/system/verify-data-disks.timer
[Unit]
Description=Run data disk verification every 5 minutes
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
```

```bash
sudo systemctl daemon-reload && sudo systemctl enable --now verify-data-disks.timer
```

---

## 5. OS hardening

### 5.1 OS choice: Ubuntu Server 24.04 LTS

| Criterion | 24.04 LTS (chosen) | 26.04 LTS | 22.04 LTS |
|---|---|---|---|
| Standard support | To 2029 (ESM longer with Ubuntu Pro) | To 2031 | To 2027 |
| Docker Engine official packages | Supported, long track record | Confirm Docker's repository lists it before choosing | Supported |
| Kernel / XFS | 6.8 GA kernel, mature XFS | Newer | 5.15 |
| Operational maturity | Two-plus years of point releases and fixes | Newer, fewer point releases | Older; shorter remaining support |

Ubuntu 24.04 LTS is chosen for its support window and mature Docker packaging. 26.04 LTS is acceptable if the operator's organisation standardises on it and Docker's repository supports it; the commands below are the same except the `noble` codename. Install the minimal server image with OpenSSH only, OS on its own disk (section 4).

### 5.2 Accounts

```bash
# Admin account (key-only). Use a named account per human in real deployments.
sudo adduser --disabled-password --gecos "" aira-ops
sudo usermod -aG sudo aira-ops
sudo install -d -m 700 -o aira-ops -g aira-ops /home/aira-ops/.ssh
echo "ADMIN_SSH_PUBLIC_KEY" | sudo tee /home/aira-ops/.ssh/authorized_keys
sudo chown aira-ops:aira-ops /home/aira-ops/.ssh/authorized_keys
sudo chmod 600 /home/aira-ops/.ssh/authorized_keys

# Do not add aira-ops to the docker group: docker group membership is root-equivalent.
# Use sudo for docker commands so they are logged by sudo/auditd.

# Lock the default cloud image user once aira-ops login is confirmed (name varies: ubuntu, azureuser, ...)
sudo usermod -L CLOUD_DEFAULT_USER
sudo passwd -l root
```

### 5.3 SSH, key-only

`/etc/ssh/sshd_config.d/99-aira-hardening.conf`:

```
ListenAddress PRIVATE_IP
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowUsers aira-ops
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding local
PermitTunnel no
ClientAliveInterval 300
ClientAliveCountMax 2
```

```bash
sudo sshd -t && sudo systemctl restart ssh
# Before closing your current session, open a second SSH session to confirm login still works.
```

On Ubuntu 24.04 sshd is socket-activated by default; if `ListenAddress` is ignored, disable `ssh.socket` and enable `ssh.service`: `sudo systemctl disable --now ssh.socket && sudo systemctl enable --now ssh.service`.

`AllowTcpForwarding local` is kept so admins can reach `127.0.0.1:9333`, `:8888`, `:9090` and `:9093` through `ssh -L`.

### 5.4 Firewall (ufw plus Docker's DOCKER-USER chain)

The first layer is the cloud security group / NSG for the VM: inbound 22/tcp from `ADMIN_CIDR`, inbound 8443/tcp from `APP_VM_IP/32`, deny all other inbound. The host firewall is the second layer.

```bash
sudo apt-get install -y ufw
sudo ufw --force reset
sudo ufw default deny incoming
sudo ufw default allow outgoing     # tighten to required destinations once stable (section 2 table)
sudo ufw allow from ADMIN_CIDR to PRIVATE_IP port 22 proto tcp comment 'ssh admin'
sudo ufw allow from APP_VM_IP to PRIVATE_IP port 8443 proto tcp comment 's3 tls from app vm'
sudo ufw logging low
sudo ufw --force enable
sudo ufw status verbose
```

Docker publishes container ports with its own iptables NAT rules, which bypass ufw's INPUT rules. Two controls prevent accidental exposure:

1. Compose binds published ports to a specific address (`PRIVATE_IP:8443`, `127.0.0.1:...`), never `0.0.0.0`.
2. Rules in the `DOCKER-USER` chain drop any traffic to containers arriving on the external interface except 8443 from the app VM.

Append to the end of `/etc/ufw/after.rules` (replace `EXT_IFACE`, for example `eth0` or `ens4`; find it with `ip -br addr`):

```
# BEGIN AIRA DOCKER-USER
*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -i EXT_IFACE -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -i EXT_IFACE -p tcp -s APP_VM_IP/32 -m conntrack --ctorigdst PRIVATE_IP --ctorigdstport 8443 -j RETURN
-A DOCKER-USER -i EXT_IFACE -j DROP
-A DOCKER-USER -j RETURN
COMMIT
# END AIRA DOCKER-USER
```

```bash
sudo ufw reload
sudo systemctl restart docker          # Docker recreates its chains; DOCKER-USER is left to us
sudo iptables -L DOCKER-USER -n -v     # expect the four rules above
```

Check this ordering after Docker restarts on the chosen Docker version: `DOCKER-USER` must be jumped to before Docker's own accept rules (`iptables -L FORWARD -n --line-numbers`).

### 5.5 Unattended security updates

```bash
sudo apt-get install -y unattended-upgrades apt-listchanges
sudo dpkg-reconfigure -f noninteractive unattended-upgrades
```

`/etc/apt/apt.conf.d/52aira-unattended`:

```
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::Package-Blacklist {
    "docker-ce"; "docker-ce-cli"; "containerd.io"; "docker-compose-plugin"; "docker-buildx-plugin";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Mail "OPS_ALERT_EMAIL";
```

Reboots are planned (section 15). Check `/var/run/reboot-required` weekly; the reboot is also the persistence test in section 10.

### 5.6 Time sync

```bash
sudo apt-get install -y chrony
# /etc/chrony/chrony.conf: replace default pools with the organisation's servers if required
#   server NTP_SERVER_1 iburst
#   server NTP_SERVER_2 iburst
sudo systemctl enable --now chrony
chronyc tracking      # "Leap status : Normal", offset in milliseconds or less
timedatectl           # "System clock synchronized: yes"
```

Time matters: S3 SigV4 requests are rejected when client and server clocks differ by more than a few minutes. The app VM must also run time sync.

### 5.7 Disable unneeded services and baseline hardening

```bash
systemctl list-unit-files --state=enabled --type=service
# Disable what the VM does not need. Typical candidates on a cloud image:
sudo systemctl disable --now ModemManager.service 2>/dev/null || true
sudo systemctl disable --now multipathd.service multipathd.socket 2>/dev/null || true   # only if the provider does not use multipath
sudo systemctl disable --now snapd.service snapd.socket 2>/dev/null || true             # only if no snaps are needed
sudo apt-get purge -y telnet ftp rsh-client 2>/dev/null || true

# Auditing of admin actions
sudo apt-get install -y auditd
sudo systemctl enable --now auditd
```

`/etc/sysctl.d/90-aira.conf`:

```
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.rp_filter = 1
net.ipv4.tcp_syncookies = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
vm.swappiness = 10
```

```bash
sudo sysctl --system
```

Do not set `net.ipv4.ip_forward = 0`; Docker needs forwarding.

---

## 6. Docker install and version pinning

### 6.1 Docker Engine from Docker's apt repository

```bash
sudo apt-get install -y ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list
sudo apt-get update

apt-cache madison docker-ce | head        # choose DOCKER_VERSION_STRING, e.g. "5:XX.Y.Z-1~ubuntu.24.04~noble"
apt-cache madison docker-compose-plugin | head

sudo apt-get install -y \
  docker-ce=DOCKER_VERSION_STRING docker-ce-cli=DOCKER_VERSION_STRING \
  containerd.io=CONTAINERD_VERSION_STRING docker-compose-plugin=COMPOSE_VERSION_STRING
sudo apt-mark hold docker-ce docker-ce-cli containerd.io docker-compose-plugin
sudo systemctl enable docker containerd
```

`/etc/docker/daemon.json`:

```json
{
  "log-driver": "local",
  "log-opts": { "max-size": "50m", "max-file": "5" },
  "live-restore": true,
  "no-new-privileges": true,
  "userland-proxy": false
}
```

```bash
sudo systemctl restart docker
docker version && docker compose version
```

Record the installed versions in `/opt/seaweedfs/RELEASE_CHECK.md` (6.3).

### 6.2 Pin the SeaweedFS image

- Use the open-source image `chrislusf/seaweedfs` with a specific release tag, never `latest`: `SEAWEEDFS_TAG`.
- **Minimum version: 4.40.** Verified on 2026-12-15: CVE-2026-77368 (filer TUS cross-prefix access) and CVE-2026-77611 (S3 PutObjectAcl overwrite outside scope) are fixed in 4.40. The earlier 2026 S3 fixes landed in 4.34 (CVE-2026-55873, CVE-2026-58372, CVE-2026-55874), and the filer IAM unauthenticated-access fix (CVE-2026-72920) landed in 4.24. Do not deploy anything older than 4.40.
- Choose the newest release at or above 4.40 that is not a pre-release. Check the GitHub releases page on the day of deployment, because the newest release may be newer than 4.40 and may carry further fixes.
- Confirm `jwt.filer_signing.key` is set (section 7). Without it, versions before 4.24 expose the filer IAM service without authentication, and the fix relies on this key being present.
- Pin by digest as well so the tag cannot be moved under you:

```bash
sudo docker pull chrislusf/seaweedfs:SEAWEEDFS_TAG
sudo docker image inspect --format '{{index .RepoDigests 0}}' chrislusf/seaweedfs:SEAWEEDFS_TAG
# -> chrislusf/seaweedfs@sha256:SEAWEEDFS_DIGEST
```

- Use the standard build unless volumes larger than the standard per-volume limit are needed (then the `_large_disk` tag variant). **VERIFY AGAINST RELEASE**.
- Pin the other images the same way: `nginx:NGINX_TAG`, `prom/prometheus:PROMETHEUS_TAG`, `prom/alertmanager:ALERTMANAGER_TAG`, `prom/node-exporter:NODE_EXPORTER_TAG`.

### 6.3 Mandatory security check before deploying a tag

Before first deploy and before every upgrade:

1. Read the SeaweedFS GitHub security advisories: `https://github.com/seaweedfs/seaweedfs/security/advisories`.
2. Read the release notes for `SEAWEEDFS_TAG` and every release between the current and target tag: `https://github.com/seaweedfs/seaweedfs/releases`.
3. Look specifically for: S3 authentication or signature bugs, IAM/identity changes, filer metadata format changes, volume format changes, changes to default ports or flags used in section 7.
4. Run `docker run --rm --entrypoint /usr/bin/weed chrislusf/seaweedfs:SEAWEEDFS_TAG <master|volume|filer|s3> -h` and confirm every flag in section 7 exists. **VERIFY AGAINST RELEASE** (binary path inside the image).
5. Scan the image: `trivy image chrislusf/seaweedfs:SEAWEEDFS_TAG` (or the organisation's scanner). Record critical/high findings and the decision.
6. Record the check:

`/opt/seaweedfs/RELEASE_CHECK.md` (keep a copy in the infra repository):

| Date | Operator | Component | Tag | Digest | Advisories reviewed (IDs or "none open") | Release notes reviewed (range) | Flags verified (y/n) | Scanner result | Decision |
|---|---|---|---|---|---|---|---|---|---|
| `YYYY-MM-DD` | `NAME` | seaweedfs | `SEAWEEDFS_TAG` | `sha256:...` | | | | | approve / reject |

---

## 7. Docker Compose

### 7.1 Directory layout on the VM

```
/opt/seaweedfs/                       root:root 750
├── docker-compose.yml                root:root 640
├── .env                              root:root 600   non-secret settings (IPs, tags, sizes); not committed
├── RELEASE_CHECK.md                  root:root 640
├── config/
│   ├── filer.toml                    root:root 644
│   ├── nginx/s3-proxy.conf           root:root 644
│   └── prometheus/{prometheus.yml,alerts.yml}   root:root 644
├── secrets/                          root:root 700   not committed
│   ├── s3.json                       600   S3 identities (contains secret keys)
│   └── alertmanager.yml              600   contains webhook URL
└── certs/                            root:root 750
    ├── s3.crt                        644
    ├── s3.key                        600
    └── aira-internal-ca.crt          644
/srv/seaweedfs/master                 master state (OS disk)
/srv/seaweedfs/filer                  filer leveldb2 metadata (OS disk) and metadata exports
/srv/seaweedfs/prometheus             Prometheus TSDB
/data/disk01/volume ... /data/disk10/volume
```

```bash
sudo install -d -m 750 /opt/seaweedfs /opt/seaweedfs/config /opt/seaweedfs/config/nginx /opt/seaweedfs/config/prometheus /opt/seaweedfs/certs
sudo install -d -m 700 /opt/seaweedfs/secrets
sudo install -d -m 750 /srv/seaweedfs/master /srv/seaweedfs/filer /srv/seaweedfs/filer/backup
sudo install -d -m 750 -o 65534 -g 65534 /srv/seaweedfs/prometheus   # Prometheus image runs as nobody
```

Keep templates of these files (no secrets) in version control, for example `deploy/seaweedfs/` in an infrastructure repository. Add to that repository's `.gitignore`:

```
deploy/seaweedfs/.env
deploy/seaweedfs/secrets/
deploy/seaweedfs/certs/*.key
```

Commit `deploy/seaweedfs/.env.example` and `deploy/seaweedfs/secrets/s3.json.example` with placeholder values only.

### 7.2 `.env`

```bash
# /opt/seaweedfs/.env  (chmod 600)  — read by Docker Compose for ${...} substitution
COMPOSE_PROJECT_NAME=seaweedfs
SEAWEEDFS_IMAGE=chrislusf/seaweedfs:SEAWEEDFS_TAG@sha256:SEAWEEDFS_DIGEST
NGINX_IMAGE=nginx:NGINX_TAG@sha256:NGINX_DIGEST
PROMETHEUS_IMAGE=prom/prometheus:PROMETHEUS_TAG@sha256:PROMETHEUS_DIGEST
ALERTMANAGER_IMAGE=prom/alertmanager:ALERTMANAGER_TAG@sha256:ALERTMANAGER_DIGEST
NODE_EXPORTER_IMAGE=prom/node-exporter:NODE_EXPORTER_TAG@sha256:NODE_EXPORTER_DIGEST
PRIVATE_IP=PRIVATE_IP
VOLUME_SIZE_LIMIT_MB=10000
VOLUME_MAX_PER_DISK=23
VOLUME_MIN_FREE_SPACE=5%
DEFAULT_REPLICATION=001
```

### 7.3 Component roles

| Service | Why it exists |
|---|---|
| `master` | Tracks volume servers and volumes, assigns file IDs, decides where new volumes and replicas go. Small state, critical for writes. Single instance in POC. |
| `volume01`..`volume10` | Store the data. One per disk so a disk failure affects one server and SeaweedFS can place the second replica on a different disk. |
| `filer` | Provides the directory/bucket namespace (paths, object keys, metadata) on top of the flat volume store, persisted in leveldb2. The S3 gateway needs it. |
| `s3` | S3-compatible API (SigV4 authentication, buckets, multipart upload). The only interface the hub uses. Plain HTTP, internal only. |
| `nginx` | TLS termination for the S3 endpoint on `PRIVATE_IP:8443`; the only published port reachable from the network. |
| `node-exporter` | Host metrics: disk usage per mount, filesystem, CPU, memory; textfile metrics from section 4.5 and 13. |
| `prometheus`, `alertmanager` | Scrape internal metrics and send alerts. |

A single-binary `weed server` (all components in one process) exists and is simpler, but was rejected because it couples failure of all components, makes per-disk failure tests impossible and does not map to the Kubernetes layout (decision log, section 22).

### 7.4 Resource budget (4 vCPU, 16 GB)

| Service | CPU limit | Memory limit | Count | Memory total |
|---|---|---|---|---|
| master | 0.50 | 512 MB | 1 | 0.5 GB |
| volumeNN | 0.50 | 768 MB | 10 | 7.5 GB |
| filer | 1.00 | 2 GB | 1 | 2.0 GB |
| s3 | 1.00 | 1 GB | 1 | 1.0 GB |
| nginx | 0.50 | 256 MB | 1 | 0.25 GB |
| prometheus | 0.50 | 1 GB | 1 | 1.0 GB |
| alertmanager | 0.10 | 128 MB | 1 | 0.13 GB |
| node-exporter | 0.10 | 128 MB | 1 | 0.13 GB |
| **Total caps** | | | | **about 12.5 GB** |

CPU limits are ceilings, not reservations; their sum exceeds 4 vCPU deliberately because components are rarely busy together. Roughly 3.5 GB remains for the OS and page cache. On an 8 GB VM, set volume servers to 384 MB and filer to 1 GB. Volume servers use the leveldb needle index (`-index=leveldb`) to keep index memory low. **VERIFY AGAINST RELEASE**.

### 7.5 `docker-compose.yml`

All SeaweedFS flags below must be checked with `weed <component> -h` for `SEAWEEDFS_TAG`. **VERIFY AGAINST RELEASE**: `-mdir`, `-ip`, `-ip.bind`, `-port`, `-defaultReplication`, `-volumeSizeLimitMB`, `-metricsPort`, `-mserver` (volume), `-dir`, `-max`, `-dataCenter`, `-rack`, `-index`, `-minFreeSpace`, `-master` (filer), `-filer` (s3), `-config` (s3), the `/usr/bin/weed` entrypoint path, and the healthcheck URLs.

```yaml
# /opt/seaweedfs/docker-compose.yml
name: seaweedfs

x-seaweed-common: &seaweed-common
  image: ${SEAWEEDFS_IMAGE}
  entrypoint: ["/usr/bin/weed"]          # bypass image entrypoint defaults; VERIFY AGAINST RELEASE
  restart: unless-stopped
  networks: [seaweed]
  security_opt: ["no-new-privileges:true"]
  ulimits:
    nofile: { soft: 65536, hard: 65536 }
  logging:
    driver: local
    options: { max-size: "50m", max-file: "5" }

x-volume-common: &volume-common
  <<: *seaweed-common
  cpus: "0.50"
  mem_limit: 768m
  pids_limit: 512
  stop_grace_period: 60s
  depends_on:
    master: { condition: service_healthy }
  healthcheck:
    test: ["CMD-SHELL", "wget -q -O /dev/null http://127.0.0.1:8080/status || exit 1"]
    interval: 15s
    timeout: 5s
    retries: 5
    start_period: 30s

networks:
  seaweed:
    driver: bridge
    name: seaweed

services:

  master:
    <<: *seaweed-common
    container_name: sw-master
    hostname: master
    command:
      - master
      - -mdir=/data
      - -ip=master
      - -ip.bind=0.0.0.0
      - -port=9333
      - -defaultReplication=${DEFAULT_REPLICATION}
      - -volumeSizeLimitMB=${VOLUME_SIZE_LIMIT_MB}
      - -metricsPort=9324
    ports:
      - name: master-http
        target: 9333
        published: "9333"
        host_ip: 127.0.0.1          # admin UI via SSH tunnel only
        protocol: tcp
    volumes:
      - type: bind
        source: /srv/seaweedfs/master
        target: /data
        bind: { create_host_path: false }
    cpus: "0.50"
    mem_limit: 512m
    pids_limit: 256
    stop_grace_period: 30s
    healthcheck:
      test: ["CMD-SHELL", "wget -q -O /dev/null http://127.0.0.1:9333/cluster/status || exit 1"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 20s

  volume01:
    <<: *volume-common
    container_name: sw-volume01
    hostname: volume01
    command: [volume, -mserver=master:9333, -ip=volume01, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk01/volume, target: /data, bind: { create_host_path: false } }

  volume02:
    <<: *volume-common
    container_name: sw-volume02
    hostname: volume02
    command: [volume, -mserver=master:9333, -ip=volume02, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk02/volume, target: /data, bind: { create_host_path: false } }

  volume03:
    <<: *volume-common
    container_name: sw-volume03
    hostname: volume03
    command: [volume, -mserver=master:9333, -ip=volume03, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk03/volume, target: /data, bind: { create_host_path: false } }

  volume04:
    <<: *volume-common
    container_name: sw-volume04
    hostname: volume04
    command: [volume, -mserver=master:9333, -ip=volume04, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk04/volume, target: /data, bind: { create_host_path: false } }

  volume05:
    <<: *volume-common
    container_name: sw-volume05
    hostname: volume05
    command: [volume, -mserver=master:9333, -ip=volume05, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk05/volume, target: /data, bind: { create_host_path: false } }

  volume06:
    <<: *volume-common
    container_name: sw-volume06
    hostname: volume06
    command: [volume, -mserver=master:9333, -ip=volume06, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk06/volume, target: /data, bind: { create_host_path: false } }

  volume07:
    <<: *volume-common
    container_name: sw-volume07
    hostname: volume07
    command: [volume, -mserver=master:9333, -ip=volume07, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk07/volume, target: /data, bind: { create_host_path: false } }

  volume08:
    <<: *volume-common
    container_name: sw-volume08
    hostname: volume08
    command: [volume, -mserver=master:9333, -ip=volume08, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk08/volume, target: /data, bind: { create_host_path: false } }

  volume09:
    <<: *volume-common
    container_name: sw-volume09
    hostname: volume09
    command: [volume, -mserver=master:9333, -ip=volume09, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk09/volume, target: /data, bind: { create_host_path: false } }

  volume10:
    <<: *volume-common
    container_name: sw-volume10
    hostname: volume10
    command: [volume, -mserver=master:9333, -ip=volume10, -ip.bind=0.0.0.0, -port=8080, -dir=/data,
              "-max=${VOLUME_MAX_PER_DISK}", -dataCenter=dc1, -rack=rack1, -index=leveldb,
              "-minFreeSpace=${VOLUME_MIN_FREE_SPACE}", -metricsPort=9325]
    volumes:
      - { type: bind, source: /data/disk10/volume, target: /data, bind: { create_host_path: false } }

  filer:
    <<: *seaweed-common
    container_name: sw-filer
    hostname: filer
    command:
      - filer
      - -master=master:9333
      - -ip=filer
      - -ip.bind=0.0.0.0
      - -port=8888
      - -metricsPort=9326
    ports:
      - name: filer-http
        target: 8888
        published: "8888"
        host_ip: 127.0.0.1          # admin UI via SSH tunnel only
        protocol: tcp
    volumes:
      - { type: bind, source: /srv/seaweedfs/filer, target: /data, bind: { create_host_path: false } }
      - { type: bind, source: /opt/seaweedfs/config/filer.toml, target: /etc/seaweedfs/filer.toml, read_only: true }
    cpus: "1.00"
    mem_limit: 2g
    pids_limit: 512
    stop_grace_period: 30s
    depends_on:
      master: { condition: service_healthy }
      volume01: { condition: service_healthy }
      volume02: { condition: service_healthy }
    healthcheck:
      test: ["CMD-SHELL", "wget -q -O /dev/null http://127.0.0.1:8888/ || exit 1"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 30s

  s3:
    <<: *seaweed-common
    container_name: sw-s3
    hostname: s3
    command:
      - s3
      - -filer=filer:8888
      - -ip.bind=0.0.0.0
      - -port=8333
      - -config=/etc/seaweedfs/s3.json
      - -metricsPort=9327
    # no "ports:" — reachable only on the Docker network, by nginx
    volumes:
      - { type: bind, source: /opt/seaweedfs/secrets/s3.json, target: /etc/seaweedfs/s3.json, read_only: true }
    cpus: "1.00"
    mem_limit: 1g
    pids_limit: 512
    stop_grace_period: 30s
    depends_on:
      filer: { condition: service_healthy }
    healthcheck:
      # Unauthenticated S3 requests return 403, so check the TCP listener.
      test: ["CMD-SHELL", "nc -z 127.0.0.1 8333 || exit 1"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 20s

  nginx:
    image: ${NGINX_IMAGE}
    container_name: sw-s3-tls
    restart: unless-stopped
    networks: [seaweed]
    security_opt: ["no-new-privileges:true"]
    ports:
      - name: s3-tls
        target: 8443
        published: "8443"
        host_ip: ${PRIVATE_IP}      # private interface only; never 0.0.0.0
        protocol: tcp
    volumes:
      - { type: bind, source: /opt/seaweedfs/config/nginx/s3-proxy.conf, target: /etc/nginx/conf.d/default.conf, read_only: true }
      - { type: bind, source: /opt/seaweedfs/certs, target: /etc/nginx/certs, read_only: true }
    cpus: "0.50"
    mem_limit: 256m
    depends_on:
      s3: { condition: service_healthy }
    healthcheck:
      test: ["CMD-SHELL", "nc -z 127.0.0.1 8443 || exit 1"]
      interval: 15s
      timeout: 5s
      retries: 5

  node-exporter:
    image: ${NODE_EXPORTER_IMAGE}
    container_name: sw-node-exporter
    restart: unless-stopped
    networks: [seaweed]
    pid: host
    command:
      - --path.rootfs=/host
      - --collector.textfile.directory=/host/var/lib/node_exporter/textfile
      - --collector.filesystem.mount-points-exclude=^/(dev|proc|run|sys|var/lib/docker/.+)($|/)
    volumes:
      - { type: bind, source: /, target: /host, read_only: true, bind: { propagation: rslave } }
    cpus: "0.10"
    mem_limit: 128m

  prometheus:
    image: ${PROMETHEUS_IMAGE}
    container_name: sw-prometheus
    restart: unless-stopped
    networks: [seaweed]
    command:
      - --config.file=/etc/prometheus/prometheus.yml
      - --storage.tsdb.path=/prometheus
      - --storage.tsdb.retention.time=15d
    ports:
      - { name: prometheus, target: 9090, published: "9090", host_ip: 127.0.0.1, protocol: tcp }
    volumes:
      - { type: bind, source: /opt/seaweedfs/config/prometheus, target: /etc/prometheus, read_only: true }
      - { type: bind, source: /srv/seaweedfs/prometheus, target: /prometheus, bind: { create_host_path: false } }
    cpus: "0.50"
    mem_limit: 1g

  alertmanager:
    image: ${ALERTMANAGER_IMAGE}
    container_name: sw-alertmanager
    restart: unless-stopped
    networks: [seaweed]
    command: [--config.file=/etc/alertmanager/alertmanager.yml]
    ports:
      - { name: alertmanager, target: 9093, published: "9093", host_ip: 127.0.0.1, protocol: tcp }
    volumes:
      - { type: bind, source: /opt/seaweedfs/secrets/alertmanager.yml, target: /etc/alertmanager/alertmanager.yml, read_only: true }
    cpus: "0.10"
    mem_limit: 128m
```

Notes:

- `-ip.bind=0.0.0.0` binds inside each container's own network namespace only, so other containers on the `seaweed` network can connect. It does not expose anything on the host; host exposure is controlled solely by the `ports:` entries, which use `127.0.0.1` or `${PRIVATE_IP}`.
- The healthcheck commands assume the SeaweedFS image provides BusyBox `wget` and `nc`, and that `/cluster/status` (master), `/status` (volume) and `/` (filer) return HTTP 200. **VERIFY AGAINST RELEASE**. Check with `sudo docker compose exec master sh -c 'wget -S -O- http://127.0.0.1:9333/cluster/status'`.
- `restart: unless-stopped` restarts containers after crashes and after reboot (Docker is enabled at boot), except containers an operator explicitly stopped before the reboot. That is intended: a deliberately stopped volume server stays stopped.
- Bind mounts (not named volumes) are used so data paths are explicit and survive `docker compose down`. Never run `docker system prune --volumes` or delete `/srv/seaweedfs` or `/data/disk*` as part of troubleshooting.
- Kubernetes portability: every component is configured via command-line flags, environment interpolation and mounted files, with no host networking for SeaweedFS. Each mounted file maps to a ConfigMap or Secret, each bind mount to a PersistentVolume, and service names (`master`, `filer`, `s3`) to Kubernetes Service names.

### 7.6 `config/filer.toml`

```toml
# /opt/seaweedfs/config/filer.toml
# Filer metadata store. leveldb2 is embedded; data lives on the OS disk under /srv/seaweedfs/filer.
# VERIFY AGAINST RELEASE: section and key names, and that the filer reads /etc/seaweedfs/filer.toml.
[leveldb2]
enabled = true
dir = "/data/filerldb2"
```

Generate the full template for the chosen release with `docker run --rm --entrypoint /usr/bin/weed SEAWEEDFS_IMAGE scaffold -config=filer` and keep only the leveldb2 section enabled. **VERIFY AGAINST RELEASE**.

### 7.7 Bring-up

```bash
cd /opt/seaweedfs
sudo docker compose config --quiet            # validates YAML and interpolation
sudo docker compose pull
sudo docker compose up -d
sudo docker compose ps                        # all services "healthy"
sudo ss -tlnp | grep -E ':(22|8443|9333|8888|9090|9093|8333|8080|19333|18888)\b'
# Expected: 22 and 8443 on PRIVATE_IP; 9333, 8888, 9090, 9093 on 127.0.0.1; nothing on 0.0.0.0 or [::]
```

Cluster check:

```bash
sudo docker compose exec master /usr/bin/weed shell -master=master:9333 -filer=filer:8888
> cluster.check
> volume.list
> exit
```

Expected: 10 volume servers listed under `dc1/rack1`. **VERIFY AGAINST RELEASE** (`weed shell` flags and command names).

---

## 8. S3 gateway configuration

**Critical (verified 2026-12-15):** if the S3 gateway starts with no credentials configured, SeaweedFS falls back to allowing all access. The gateway must never start without the identity file in place. Check with a request that has no signature: it must return `AccessDenied`, not a bucket listing. Identities are read from the `-config` file, not from `-s3.iam.config`. The wiki's flag name is `-s3.config`; the plan uses `-config` until `weed s3 -h` confirms which one the pinned release accepts.

### 8.1 Buckets

Create buckets with `weed shell` on the VM, so no S3 identity needs bucket-admin rights:

```bash
sudo docker compose -f /opt/seaweedfs/docker-compose.yml exec master /usr/bin/weed shell -master=master:9333 -filer=filer:8888
> s3.bucket.create -name aira-hr-documents
> s3.bucket.create -name aira-hr-quarantine
> s3.bucket.list
> exit
```

**VERIFY AGAINST RELEASE** (`s3.bucket.create`, `s3.bucket.list`).

| Bucket | Purpose | Written by | Read by |
|---|---|---|---|
| `aira-hr-documents` | Clean, scanned documents; identity documents are already encrypted per file by the hub | hub | hub, backup |
| `aira-hr-quarantine` | Only if the security team wants infected uploads retained for analysis. Default behaviour should be: reject the upload, store nothing, log the SHA-256 and ClamAV signature in PostgreSQL. | hub | hub (security review path only), backup |

Whether the quarantine bucket is used is an open item (section 21). If unused, do not create it.

### 8.2 Identities and minimum permissions

SeaweedFS S3 identities are defined in `/opt/seaweedfs/secrets/s3.json`. Actions can be scoped to a bucket with the `Action:bucket` form. **VERIFY AGAINST RELEASE** (file format, action names `Read`, `Write`, `List`, `Tagging`, `Admin`, bucket scoping syntax, and whether `Write` includes DELETE and multipart operations).

| Identity | Used by | Permissions |
|---|---|---|
| `aira-hub` | Spring Boot backend on the app VM; also the AWS CLI `seaweed-poc` test profile during the POC | `Read`, `Write`, `List` on `aira-hr-documents` and `aira-hr-quarantine`. No `Admin`. Cannot create or delete buckets. |
| `aira-backup` | Backup job on the SeaweedFS VM | `Read`, `List` on both buckets. No `Write`. |

No `Admin` identity is defined. Bucket administration uses `weed shell` on the VM.

For production, give the POC test profile its own identity rather than sharing `aira-hub`'s keys.

```json
{
  "identities": [
    {
      "name": "aira-hub",
      "credentials": [
        { "accessKey": "HUB_ACCESS_KEY_ID", "secretKey": "HUB_SECRET_ACCESS_KEY" }
      ],
      "actions": [
        "Read:aira-hr-documents", "Write:aira-hr-documents", "List:aira-hr-documents",
        "Read:aira-hr-quarantine", "Write:aira-hr-quarantine", "List:aira-hr-quarantine"
      ]
    },
    {
      "name": "aira-backup",
      "credentials": [
        { "accessKey": "BACKUP_ACCESS_KEY_ID", "secretKey": "BACKUP_SECRET_ACCESS_KEY" }
      ],
      "actions": [
        "Read:aira-hr-documents", "List:aira-hr-documents",
        "Read:aira-hr-quarantine", "List:aira-hr-quarantine"
      ]
    }
  ]
}
```

AWS-style JSON bucket policies and IAM policy documents may or may not be supported by the chosen release; this design does not depend on them. **VERIFY AGAINST RELEASE**.

### 8.3 Generating and storing keys

```bash
# On the SeaweedFS VM, as root. Values never appear in shell history or tickets.
umask 077
HUB_AK="AIRAHUB$(openssl rand -hex 8 | tr a-f A-F)"
HUB_SK="$(openssl rand -base64 48 | tr -d '/+=\n' | cut -c1-40)"
BK_AK="AIRABKP$(openssl rand -hex 8 | tr a-f A-F)"
BK_SK="$(openssl rand -base64 48 | tr -d '/+=\n' | cut -c1-40)"
sed -e "s|HUB_ACCESS_KEY_ID|$HUB_AK|" -e "s|HUB_SECRET_ACCESS_KEY|$HUB_SK|" \
    -e "s|BACKUP_ACCESS_KEY_ID|$BK_AK|" -e "s|BACKUP_SECRET_ACCESS_KEY|$BK_SK|" \
    /opt/seaweedfs/secrets/s3.json.example > /opt/seaweedfs/secrets/s3.json
chmod 600 /opt/seaweedfs/secrets/s3.json && chown root:root /opt/seaweedfs/secrets/s3.json
unset HUB_SK BK_SK
```

If the container user is not root (section 4.4), make `s3.json` readable by that UID only (`chown root:CONTAINER_GID` and `chmod 640`), never world-readable.

Transfer the hub key pair to the app VM over SSH, into `/etc/aira/storage.env` (root:`AIRA_APP_GROUP`, mode 640, or 600 if the app runs as root), never via chat, email or tickets. That file is not in any repository.

Later option: store keys in HashiCorp Vault or OpenBao, render `s3.json` on the VM with Vault Agent / OpenBao Agent templates, and have the app read credentials from the same secret store. The file paths and variable names stay the same, so this is a drop-in change.

### 8.4 Applying identity changes

```bash
cd /opt/seaweedfs && sudo docker compose restart s3
```

Whether the S3 gateway reloads `-config` without a restart, and whether identities set with `weed shell s3.configure` override or merge with the file, depends on the release. This plan treats the file as the source of truth and restarts `s3` after edits (a few seconds of S3 unavailability; the hub retries). **VERIFY AGAINST RELEASE**.

### 8.5 Rotation procedure (every 90 days, and immediately on suspected leak)

1. Generate a new key pair (8.3) and add it as a **second** entry in the identity's `credentials` array. Multiple credentials per identity: **VERIFY AGAINST RELEASE**. If not supported, create identity `aira-hub-v2` with identical actions instead.
2. `sudo docker compose restart s3`. Verify both keys work: `aws --profile seaweed-poc s3 ls s3://aira-hr-documents/ --endpoint-url https://S3_HOSTNAME:8443` with each key.
3. Update `/etc/aira/storage.env` on the app VM with the new pair; restart the backend. Confirm uploads and downloads succeed (section 11 tests F1, F2).
4. Wait one full business cycle (at least 24 hours) with no use of the old key. Check S3 gateway logs for the old access key ID if the release logs it: `sudo docker compose logs s3 | grep OLD_ACCESS_KEY_ID`. **VERIFY AGAINST RELEASE** (access logging).
5. Remove the old credential from `s3.json`, restart `s3`, and confirm requests with the old key return `403 InvalidAccessKeyId`.
6. Record date, operator, identity and key ID prefix (never the secret) in the change log.

For a suspected leak, do steps 1 to 3 immediately, then step 5 without waiting, and follow incident step I3 in section 15.

---

## 9. TLS

### 9.1 Design

- The S3 gateway listens on plain HTTP 8333 inside the Docker network only.
- nginx terminates TLS 1.2/1.3 on `PRIVATE_IP:8443` and proxies to `http://s3:8333`.
- The traffic is also on a private subnet and limited by firewall to the app VM, but TLS is still required because the payload includes sensitive documents and S3 credentials are sent as signatures with every request.

The S3 gateway also has native TLS options (certificate and key file flags). They are not used here so certificate handling, protocol versions and ciphers are controlled in one well-understood place. If native TLS is chosen instead, confirm the flag names (for example `-cert.file` and `-key.file`) for the release. **VERIFY AGAINST RELEASE**.

### 9.2 Certificates

Use the organisation's internal CA if one exists. Otherwise create a POC CA on an admin workstation (not the VM) and keep the CA key offline.

```bash
# On the admin workstation
openssl req -x509 -newkey rsa:4096 -sha256 -days 1825 -nodes \
  -keyout aira-internal-ca.key -out aira-internal-ca.crt \
  -subj "/O=AIRA HR/CN=AIRA Internal POC CA"

openssl req -newkey rsa:2048 -nodes -keyout s3.key -out s3.csr \
  -subj "/O=AIRA HR/CN=S3_HOSTNAME"

cat > s3.ext <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:S3_HOSTNAME,IP:PRIVATE_IP
EOF

openssl x509 -req -in s3.csr -CA aira-internal-ca.crt -CAkey aira-internal-ca.key -CAcreateserial \
  -out s3.crt -days 397 -sha256 -extfile s3.ext

scp s3.crt s3.key aira-internal-ca.crt aira-ops@PRIVATE_IP:/tmp/
```

```bash
# On the SeaweedFS VM
sudo install -m 644 -o root -g root /tmp/s3.crt /opt/seaweedfs/certs/s3.crt
sudo install -m 600 -o root -g root /tmp/s3.key /opt/seaweedfs/certs/s3.key
sudo install -m 644 -o root -g root /tmp/aira-internal-ca.crt /opt/seaweedfs/certs/aira-internal-ca.crt
shred -u /tmp/s3.key; rm -f /tmp/s3.crt /tmp/aira-internal-ca.crt
```

The nginx master process reads the key as root before dropping privileges, so mode 600 root works.

On the app VM: add `PRIVATE_IP S3_HOSTNAME` to `/etc/hosts` (or internal DNS), install `aira-internal-ca.crt` at `/etc/aira/certs/aira-internal-ca.crt`, and make the JVM trust it (a truststore referenced by an environment variable, section 16). Do not disable certificate verification in the app or the CLI.

### 9.3 `config/nginx/s3-proxy.conf`

```nginx
server {
    listen 8443 ssl;
    server_name S3_HOSTNAME;

    ssl_certificate     /etc/nginx/certs/s3.crt;
    ssl_certificate_key /etc/nginx/certs/s3.key;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache   shared:S3TLS:10m;
    ssl_session_timeout 1h;

    # Large and streaming uploads
    client_max_body_size    0;
    proxy_request_buffering off;
    proxy_buffering         off;
    proxy_http_version      1.1;
    proxy_read_timeout      300s;
    proxy_send_timeout      300s;

    # SigV4 signs the Host header: pass it through unchanged
    proxy_set_header Host              $http_host;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header Connection        "";

    access_log /var/log/nginx/access.log;
    server_tokens off;

    location / {
        proxy_pass http://s3:8333;
    }
}
```

How the S3 gateway uses `Host` and `X-Forwarded-*` headers when verifying SigV4 behind a proxy differs between releases. Test F1 in section 11 detects a mismatch as `SignatureDoesNotMatch`. **VERIFY AGAINST RELEASE**.

### 9.4 Certificate renewal

- Validity 397 days. Alert at 30 days before expiry (section 13).
- Renew: issue a new `s3.crt` with the same SAN, install it, `sudo docker compose exec nginx nginx -s reload`, verify with `openssl s_client -connect S3_HOSTNAME:8443 -servername S3_HOSTNAME </dev/null 2>/dev/null | openssl x509 -noout -dates` from the app VM.

---

## 10. Persistence tests

Run from the app VM with the `seaweed-poc` AWS CLI profile (setup in 11.1), plus admin commands on the SeaweedFS VM. Let `EP="--endpoint-url https://S3_HOSTNAME:8443"` and `P="--profile seaweed-poc"`.

### 10.1 Seed data and manifest (app VM)

```bash
mkdir -p ~/swpoc/persist && cd ~/swpoc/persist
for i in $(seq -w 1 20); do
  { echo "SYNTHETIC TEST DOCUMENT - NOT A REAL IDENTITY DOCUMENT - $i"; head -c $((RANDOM*64)) /dev/urandom; } > "doc-$i.bin"
done
sha256sum doc-*.bin > manifest.sha256
aws $P $EP s3 cp . s3://aira-hr-documents/poc/persist/ --recursive --exclude "*" --include "doc-*.bin"
```

Verification routine, used after each event below:

```bash
verify_persist() {
  rm -rf ~/swpoc/persist-check && mkdir ~/swpoc/persist-check && cd ~/swpoc/persist-check
  aws $P $EP s3 cp s3://aira-hr-documents/poc/persist/ . --recursive --only-show-errors
  sha256sum -c ~/swpoc/persist/manifest.sha256 --quiet && echo "PERSIST OK: $(ls | wc -l) objects"
}
verify_persist     # expected: "PERSIST OK: 20 objects"
```

### 10.2 Tests

| ID | Event | Commands (SeaweedFS VM) | Expected |
|---|---|---|---|
| P1 | Restart all containers | `cd /opt/seaweedfs && sudo docker compose restart && sudo docker compose ps` | All healthy within 2 min; `verify_persist` passes |
| P2 | Recreate containers | `sudo docker compose down && sudo docker compose up -d` | All healthy; `verify_persist` passes. Data on `/srv/seaweedfs` and `/data/disk*/volume` unchanged: `sudo du -sh /data/disk*/volume` before/after equal |
| P3 | Kill (unclean) | `sudo docker kill sw-volume03 sw-filer sw-master` then wait 60 s | Docker restarts them (`unless-stopped`); `verify_persist` passes |
| P4 | Single volume server restart | `sudo docker compose restart volume05` | During restart, `verify_persist` still passes (second replica on another disk); after restart, `volume.list` shows volume05 again |
| P5 | Docker daemon restart | `sudo systemctl restart docker` | With `live-restore`, containers keep running; `verify_persist` passes |
| P6 | Host reboot | `sudo reboot`; after boot: `sudo /usr/local/sbin/verify-data-disks.sh && sudo docker compose -f /opt/seaweedfs/docker-compose.yml ps` | Disks all OK; containers healthy without manual action; `verify_persist` passes |
| P7 | Reboot with one data disk detached (if the provider allows hot detach) | Detach disk07 at provider, reboot | VM boots (nofail); `verify-data-disks.sh` reports disk07 FAIL; `sw-volume07` fails to start (no host path); `verify_persist` passes from replicas; no files appear under `/data/disk07` on the OS disk |

After each test, check the master sees 10 servers (`volume.list` in `weed shell`) except where one is intentionally down. Record start time, end time and results as evidence (section 19).

Confirm data is physically on the data disks: `sudo ls -l /data/disk01/volume/` shows `.dat` and `.idx` files (names include the collection, which is the bucket name). **VERIFY AGAINST RELEASE** (file naming).

---

## 11. Functional test plan

### 11.1 Test profile on the app VM

```bash
sudo apt-get install -y awscli || pip install --user awscli   # or the AWS CLI v2 installer
aws configure --profile seaweed-poc
#   AWS Access Key ID:     (the aira-hub key, typed or pasted locally; not echoed into logs)
#   AWS Secret Access Key: (...)
#   Default region name:   us-east-1
#   Default output format: json
aws configure set profile.seaweed-poc.ca_bundle /etc/aira/certs/aira-internal-ca.crt
aws configure set profile.seaweed-poc.s3.addressing_style path
aws configure set profile.seaweed-poc.s3.multipart_threshold 64MB
aws configure set profile.seaweed-poc.s3.multipart_chunksize 64MB
aws configure set profile.seaweed-poc.s3.max_concurrent_requests 10
chmod 600 ~/.aws/credentials ~/.aws/config
export EP="--endpoint-url https://S3_HOSTNAME:8443" P="--profile seaweed-poc"
```

The region string is required by SigV4 but SeaweedFS does not use it for placement; keep `us-east-1` consistent between CLI and app. Recent AWS CLI versions add CRC checksums to uploads by default; if the gateway rejects them, set `aws configure set profile.seaweed-poc.request_checksum_calculation when_required` and `response_checksum_validation when_required`. **VERIFY AGAINST RELEASE** (gateway handling of `x-amz-checksum-*` and `aws-chunked` encoding).

All test data is synthetic. Files representing identity documents are random bytes with a "SYNTHETIC" header (ciphertext from the hub looks random too). Never use real or sample-from-internet Aadhaar/PAN images.

### 11.2 Tests

| ID | Test | Command | Expected result |
|---|---|---|---|
| F1 | Upload | `printf 'SYNTHETIC TEST DOCUMENT\n' > s.bin; head -c 1048576 /dev/urandom >> s.bin; aws $P $EP s3api put-object --bucket aira-hr-documents --key poc/func/f1.bin --body s.bin --content-type application/octet-stream --metadata sha256=$(sha256sum s.bin \| cut -d' ' -f1)` | JSON with `ETag`; exit 0 |
| F2 | Download + SHA-256 | `aws $P $EP s3api get-object --bucket aira-hr-documents --key poc/func/f1.bin out.bin && sha256sum s.bin out.bin` | Both hashes identical |
| F3 | Metadata / HEAD | `aws $P $EP s3api head-object --bucket aira-hr-documents --key poc/func/f1.bin` | `ContentLength` = size of `s.bin`; `Metadata.sha256` equals local hash; `ContentType` preserved |
| F4 | List objects | `aws $P $EP s3api list-objects-v2 --bucket aira-hr-documents --prefix poc/func/` | Contains `poc/func/f1.bin`; `KeyCount` correct |
| F5 | Pagination | Upload 1200 small objects (`for i in $(seq 1 1200); do echo $i > o; aws $P $EP s3 cp o s3://aira-hr-documents/poc/page/$i --only-show-errors; done`), then `aws $P $EP s3api list-objects-v2 --bucket aira-hr-documents --prefix poc/page/ --max-keys 1000` and repeat with `--continuation-token` | First page 1000 with `IsTruncated: true` and `NextContinuationToken`; second page 200 |
| F6 | Delete | `aws $P $EP s3api delete-object --bucket aira-hr-documents --key poc/func/f1.bin; aws $P $EP s3api head-object --bucket aira-hr-documents --key poc/func/f1.bin` | Delete exit 0; HEAD returns `404 Not Found` |
| F7 | Large file 2 GB (multipart) | `head -c 2G /dev/urandom > big.bin; sha256sum big.bin > big.sha256; time aws $P $EP s3 cp big.bin s3://aira-hr-documents/poc/large/big.bin; aws $P $EP s3api head-object --bucket aira-hr-documents --key poc/large/big.bin; aws $P $EP s3 cp s3://aira-hr-documents/poc/large/big.bin big.down; sha256sum big.down` | Upload completes; `ETag` has a `-N` suffix (multipart); `ContentLength` 2147483648; downloaded hash equals `big.sha256`. Record elapsed time. |
| F8 | Abort multipart | `aws $P $EP s3api create-multipart-upload --bucket aira-hr-documents --key poc/large/aborted.bin` then `abort-multipart-upload --upload-id ID`; `list-multipart-uploads --bucket aira-hr-documents` | Upload ID no longer listed |
| F9 | Concurrent uploads | `head -c 5M /dev/urandom > c.bin; seq 1 100 \| xargs -P 20 -I{} aws $P $EP s3 cp c.bin s3://aira-hr-documents/poc/conc/{}.bin --only-show-errors; aws $P $EP s3api list-objects-v2 --bucket aira-hr-documents --prefix poc/conc/ --query KeyCount` | No errors; `KeyCount` 100; download 5 random ones and compare SHA-256 with `c.bin` |
| F10 | Overwrite same key | Upload `a.bin` then `b.bin` to `poc/func/ow.bin`; download | Downloaded hash equals `b.bin` |
| F11 | Unauthenticated rejected | `curl -s -o /dev/null -w '%{http_code}\n' --cacert /etc/aira/certs/aira-internal-ca.crt https://S3_HOSTNAME:8443/aira-hr-documents/` and `curl -s -o /dev/null -w '%{http_code}\n' --cacert /etc/aira/certs/aira-internal-ca.crt https://S3_HOSTNAME:8443/aira-hr-documents/poc/persist/doc-01.bin` | `403` for both; body (if shown) is an S3 XML error such as `AccessDenied` |
| F12 | Wrong secret rejected | `AWS_ACCESS_KEY_ID=HUB_ACCESS_KEY_ID_VALUE AWS_SECRET_ACCESS_KEY=wrongwrongwrong aws $EP --ca-bundle /etc/aira/certs/aira-internal-ca.crt s3 ls s3://aira-hr-documents/` | Error `SignatureDoesNotMatch` (403) |
| F13 | Unknown key rejected | `AWS_ACCESS_KEY_ID=AKIDOESNOTEXIST AWS_SECRET_ACCESS_KEY=x aws $EP --ca-bundle ... s3 ls s3://aira-hr-documents/` | `InvalidAccessKeyId` (403) |
| F14 | Least privilege | `aws $P $EP s3api create-bucket --bucket aira-test-forbidden`; `aws $P $EP s3api delete-bucket --bucket aira-hr-quarantine` | Both `AccessDenied` |
| F15 | Plain HTTP refused | `curl -s -o /dev/null -w '%{http_code}\n' http://S3_HOSTNAME:8443/` | `400` (nginx: plain HTTP sent to HTTPS port); no S3 response |
| F16 | Internal ports unreachable from app VM | `for p in 22 8333 8080 8888 9333 9090 9093 9324 9100 18888 19333; do nc -zvw3 PRIVATE_IP $p; done` | All fail (timeout or refused). 22 also fails unless `APP_VM_IP` is inside `ADMIN_CIDR`. |
| F17 | Not reachable from elsewhere | From a host in `ADMIN_CIDR` that is not the app VM: `nc -zvw3 PRIVATE_IP 8443` | Fails (timeout) |
| F18 | TLS settings | `openssl s_client -connect S3_HOSTNAME:8443 -servername S3_HOSTNAME -tls1_1 </dev/null` and same with `-tls1_2` | TLS 1.1 handshake fails; TLS 1.2 succeeds with certificate chain verified against the internal CA |
| F19 | Key with special characters | Upload to key `poc/func/a b+c%d.bin` and download | Round-trip succeeds (the app never uses such keys, but the gateway must not corrupt them) |

Clean up after the run: `aws $P $EP s3 rm s3://aira-hr-documents/poc/ --recursive` (leave `poc/persist/` until section 10 and 14 tests are complete).

---

## 12. Failure tests

Run each on the POC only, with synthetic data, and record observations.

| ID | Scenario | Steps | Expected / observe |
|---|---|---|---|
| X1 | One volume server stopped | `sudo docker compose stop volume04`; run F2, F1 (10 new uploads) and `verify_persist` from the app VM; in `weed shell`: `volume.list` | Reads succeed from replicas. New writes succeed to volumes whose replicas are on running servers. Record whether any writes fail and the error seen; with replication `001`, volumes that have a copy on volume04 become read-only until it returns. **VERIFY AGAINST RELEASE** (write behaviour when one replica is down). Alert `SeaweedTargetDown` and `ContainerUnhealthy` fire within 5 min. |
| X2 | Volume server returns | `sudo docker compose start volume04`; `volume.list`; then in `weed shell`: `lock`, `volume.fix.replication -n` (dry run), `unlock` | volume04 rejoins; dry run reports no under-replicated volumes, or lists them for repair. **VERIFY AGAINST RELEASE** (`volume.fix.replication` and its dry-run flag). |
| X3 | Disk loss (simulated) | Stop volume06, move its data aside: `sudo mv /data/disk06/volume /data/disk06/volume.lost && sudo mkdir /data/disk06/volume`, start volume06, then `lock; volume.fix.replication; unlock` | volume06 starts empty; fix.replication recreates missing replicas from surviving copies; `verify_persist` passes; afterwards remove `volume.lost` |
| X4 | Disk fill to 70%, 85%, 95% | On disk07: `sudo fallocate -l FILL_BYTES /data/disk07/fill.tmp` with `FILL_BYTES` computed to reach each threshold (`df -B1 /data/disk07`) | `DiskUsageWarning` at 70%, `DiskUsageHigh` at 85%, `DiskUsageCritical` at 95%. Near `VOLUME_MIN_FREE_SPACE`, volume07 marks its volumes read-only and the master stops assigning writes there; writes continue on other disks. Delete `fill.tmp` afterwards. **VERIFY AGAINST RELEASE** (`-minFreeSpace` semantics). |
| X5 | App receives a clear error on full storage | Use a bucket quota on a throwaway bucket `aira-poc-quota` (create via `weed shell`, add `Write:aira-poc-quota` to the test identity only) set small (`s3.bucket.quota -name aira-poc-quota -sizeMB 10`, then enforce with `s3.bucket.quota.enforce -apply`), then upload 20 MB | Upload fails with an S3 error response (status 4xx/5xx with error code). Record exact code. **VERIFY AGAINST RELEASE** (quota commands, enforcement behaviour). Delete the bucket afterwards. |
| X6 | S3 gateway down | `sudo docker compose stop s3` | CLI gets HTTP 502 from nginx. App behaviour: upload request returns the backend's existing error format with a "storage temporarily unavailable" message and HTTP 503; nothing is written to PostgreSQL as "stored". Start s3 again. |
| X7 | Filer down | `sudo docker compose stop filer` | S3 requests fail (5xx). After start, metadata intact (`verify_persist`). |
| X8 | Master down | `sudo docker compose stop master` | New writes fail; reads of existing objects may continue for a while from cached locations. **VERIFY AGAINST RELEASE**. After start, all volume servers re-register. |
| X9 | TLS failure | On app VM, temporarily point the CLI at a wrong CA bundle | CLI fails with certificate verification error; confirms no silent fallback |
| X10 | Clock skew | On a scratch client, set clock 20 min ahead (or use `faketime`) and run `s3 ls` | `RequestTimeTooSkewed` or signature error (403) |

The app-side expectations in X5 and X6 apply once section 16 integration exists. The backend must map storage failures to its existing error response shape so frontend screens need no change; the storage layer must not leave a PostgreSQL row claiming an object exists when the PUT failed.

---

## 13. Monitoring and alerting

### 13.1 What is collected

| Signal | Source | Notes |
|---|---|---|
| Disk usage per mount (`/`, `/data/disk01`..`/data/disk10`) | node-exporter `node_filesystem_avail_bytes`, `node_filesystem_size_bytes` | Mountpoint labels appear without the `/host` prefix when `--path.rootfs` is used |
| Disk mounted and healthy | textfile `aira_data_disk_ok` (section 4.5) | |
| Disk I/O errors | `sudo journalctl -k \| grep -i -E 'xfs\|i/o error'`; node-exporter disk stats | Add SMART monitoring if the provider exposes it |
| SeaweedFS component metrics | `metricsPort` on each component, scraped internally | Metric names: list them with `sudo docker compose exec prometheus wget -qO- http://master:9324/metrics \| head`. **VERIFY AGAINST RELEASE** |
| Container health | textfile `aira_container_healthy` (13.3) | |
| TLS certificate expiry | textfile `aira_tls_cert_expiry_seconds` (13.3) | |
| Backup freshness | textfile `aira_backup_last_success_timestamp_seconds` (section 14) | |

Metrics endpoints are never published outside the Docker network. Prometheus and Alertmanager UIs are on `127.0.0.1` and reached with `ssh -L 9090:127.0.0.1:9090 -L 9093:127.0.0.1:9093 aira-ops@PRIVATE_IP`. To use a central monitoring system later, federate from it through a dedicated firewall rule, never by exposing component ports.

### 13.2 `config/prometheus/prometheus.yml`

```yaml
global:
  scrape_interval: 30s
  evaluation_interval: 30s
rule_files: [/etc/prometheus/alerts.yml]
alerting:
  alertmanagers:
    - static_configs: [{ targets: ["alertmanager:9093"] }]
scrape_configs:
  - job_name: node
    static_configs: [{ targets: ["node-exporter:9100"] }]
  - job_name: seaweedfs-master
    static_configs: [{ targets: ["master:9324"] }]
  - job_name: seaweedfs-volume
    static_configs:
      - targets: ["volume01:9325","volume02:9325","volume03:9325","volume04:9325","volume05:9325",
                  "volume06:9325","volume07:9325","volume08:9325","volume09:9325","volume10:9325"]
  - job_name: seaweedfs-filer
    static_configs: [{ targets: ["filer:9326"] }]
  - job_name: seaweedfs-s3
    static_configs: [{ targets: ["s3:9327"] }]
```

### 13.3 Host textfile scripts

`/usr/local/sbin/seaweedfs-health-textfile.sh` (run every minute by a systemd timer, same pattern as 4.5):

```bash
#!/usr/bin/env bash
set -uo pipefail
D=/var/lib/node_exporter/textfile; tmp=$(mktemp "$D/.c.XXXX")
echo "# TYPE aira_container_healthy gauge" >> "$tmp"
for c in sw-master sw-filer sw-s3 sw-s3-tls $(printf 'sw-volume%02d ' $(seq 1 10)); do
  s=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$c" 2>/dev/null || echo missing)
  v=0; [[ "$s" == "healthy" ]] && v=1
  echo "aira_container_healthy{container=\"$c\",status=\"$s\"} $v" >> "$tmp"
done
exp=$(date -d "$(openssl x509 -enddate -noout -in /opt/seaweedfs/certs/s3.crt | cut -d= -f2)" +%s)
echo "# TYPE aira_tls_cert_expiry_seconds gauge" >> "$tmp"
echo "aira_tls_cert_expiry_seconds{cert=\"s3\"} $exp" >> "$tmp"
chmod 644 "$tmp"; mv "$tmp" "$D/aira_containers.prom"
```

### 13.4 `config/prometheus/alerts.yml`

```yaml
groups:
  - name: aira-seaweedfs
    rules:
      - alert: DiskUsageWarning
        expr: (1 - node_filesystem_avail_bytes{mountpoint=~"/|/data/disk[0-9]+"} / node_filesystem_size_bytes{mountpoint=~"/|/data/disk[0-9]+"}) > 0.70
        for: 15m
        labels: { severity: warning }
        annotations: { summary: "{{ $labels.mountpoint }} above 70% used" }
      - alert: DiskUsageHigh
        expr: (1 - node_filesystem_avail_bytes{mountpoint=~"/|/data/disk[0-9]+"} / node_filesystem_size_bytes{mountpoint=~"/|/data/disk[0-9]+"}) > 0.85
        for: 10m
        labels: { severity: high }
        annotations: { summary: "{{ $labels.mountpoint }} above 85% used: plan capacity now (runbook R5)" }
      - alert: DiskUsageCritical
        expr: (1 - node_filesystem_avail_bytes{mountpoint=~"/|/data/disk[0-9]+"} / node_filesystem_size_bytes{mountpoint=~"/|/data/disk[0-9]+"}) > 0.95
        for: 5m
        labels: { severity: critical }
        annotations: { summary: "{{ $labels.mountpoint }} above 95% used: writes at risk" }
      - alert: DataDiskNotOk
        expr: aira_data_disk_ok == 0
        for: 5m
        labels: { severity: critical }
      - alert: SeaweedTargetDown
        expr: up{job=~"seaweedfs-.*"} == 0
        for: 3m
        labels: { severity: critical }
      - alert: ContainerUnhealthy
        expr: aira_container_healthy == 0
        for: 3m
        labels: { severity: critical }
      - alert: TlsCertExpiringSoon
        expr: aira_tls_cert_expiry_seconds - time() < 30*24*3600
        labels: { severity: warning }
      - alert: BackupStale
        expr: time() - aira_backup_last_success_timestamp_seconds > 26*3600
        labels: { severity: high }
      - alert: NodeExporterDown
        expr: up{job="node"} == 0
        for: 5m
        labels: { severity: critical }
```

Thresholds summary:

| Metric | Warning | High | Critical |
|---|---|---|---|
| Disk used per mount | 70% | 85% | 95% |
| Component scrape down | | | 3 min |
| Container unhealthy | | | 3 min |
| Backup age | | 26 h | |
| TLS cert remaining | 30 days | | |

`/opt/seaweedfs/secrets/alertmanager.yml` routes to the team's channel (webhook `ALERT_WEBHOOK_URL` or email `OPS_ALERT_EMAIL` with `SMTP_RELAY_HOST`). Test it once: `sudo docker compose exec alertmanager amtool alert add test severity=warning --alertmanager.url=http://127.0.0.1:9093`.

---

## 14. Backup and restore

Replication `001` and any future RAID/ZFS protect against hardware failure only. They copy deletions, overwrites and corruption instantly. **They are not backups.** Backups must be off-VM, encrypted, and restorable without this VM.

### 14.1 What must be backed up

| Item | Location | Method | Why |
|---|---|---|---|
| Encrypted objects | Buckets `aira-hr-documents`, `aira-hr-quarantine` | Logical copy over the S3 API with rclone, using the read-only `aira-backup` identity | Version-independent; restorable into any S3 store, including a new SeaweedFS release |
| Filer metadata | `/srv/seaweedfs/filer/filerldb2` | `weed shell` `fs.meta.save` export to `/srv/seaweedfs/filer/backup/` (mounted at `/data/backup` in the filer container), then copy off-VM | Namespace (keys to chunks); needed for a physical restore. **VERIFY AGAINST RELEASE** (`fs.meta.save` / `fs.meta.load` and output flags) |
| Master state | `/srv/seaweedfs/master` | Tar while running (small) | Sequence/topology; normally rebuilt from volume heartbeats, kept for completeness |
| Configuration | `/opt/seaweedfs` (compose, `.env`, config, secrets, certs) | Tar, encrypted | Rebuild the stack exactly |
| Host configuration | `/etc/fstab`, `/etc/ufw/`, `/etc/ssh/sshd_config.d/`, `/etc/docker/daemon.json`, `/usr/local/sbin/*.sh`, systemd units | Tar, encrypted | Rebuild the VM |

Outside this VM but required for a usable restore (owned by the application team):

- **The per-file encryption keys / key-encryption key used by the hub.** Without them, restored identity-document objects are unreadable. Back them up separately under the organisation's key management process, never in the same backup target with the same credentials as the objects.
- **The PostgreSQL database**, which holds document metadata (object key, SHA-256, size, owner, key reference). Object backup and database backup should be taken close in time; restores must reconcile them (14.5).

### 14.2 Target, encryption, credentials

- `BACKUP_REMOTE`: an off-VM target in a different failure domain (another region/account S3-compatible bucket, or an SFTP host). Not on this VM, not on a disk attached to it.
- Encryption: rclone `crypt` remote over `BACKUP_REMOTE` (file contents and names encrypted client-side). Passwords `RCLONE_CRYPT_PASSWORD` and `RCLONE_CRYPT_SALT` are stored in `/root/.config/rclone/rclone.conf` (mode 600) and also in the organisation's password vault; losing them makes backups unrecoverable.
- The backup target credential can write but, where the target supports it, cannot delete (or delete is protected by object lock / retention on the target side).
- Network: the VM reaches `BACKUP_REMOTE_HOST:BACKUP_REMOTE_PORT` outbound only.

`/root/.config/rclone/rclone.conf` (create with `rclone config`; shown for structure):

```ini
[seaweed]
type = s3
provider = Other
endpoint = https://S3_HOSTNAME:8443
access_key_id = BACKUP_ACCESS_KEY_ID
secret_access_key = BACKUP_SECRET_ACCESS_KEY
region = us-east-1
force_path_style = true

[offsite]
type = BACKUP_REMOTE_TYPE            # s3 / sftp / ...
# provider-specific settings for BACKUP_REMOTE

[offsite-crypt]
type = crypt
remote = offsite:BACKUP_REMOTE_PATH
password = RCLONE_CRYPT_PASSWORD_OBSCURED
password2 = RCLONE_CRYPT_SALT_OBSCURED
```

On the VM, add `PRIVATE_IP S3_HOSTNAME` to `/etc/hosts` and run rclone with `--ca-cert /opt/seaweedfs/certs/aira-internal-ca.crt`. Backup traffic from the VM to its own `PRIVATE_IP:8443` does not arrive on `EXT_IFACE`, so the DOCKER-USER rules do not block it; confirm with a test run.

### 14.3 Backup job

`/usr/local/sbin/seaweedfs-backup.sh` (root, 750), run by a systemd timer:

```bash
#!/usr/bin/env bash
set -euo pipefail
TS=$(date -u +%Y%m%dT%H%M%SZ)
STAGE=/var/backups/seaweedfs; mkdir -p -m 700 "$STAGE"
RC="rclone --ca-cert /opt/seaweedfs/certs/aira-internal-ca.crt --transfers 4 --checkers 8 --log-level INFO --log-file /var/log/seaweedfs-backup.log"

# 1. Filer metadata export (VERIFY AGAINST RELEASE: fs.meta.save flags)
# Runs in the filer container so /data/backup maps to /srv/seaweedfs/filer/backup on the host.
docker compose -f /opt/seaweedfs/docker-compose.yml exec -T filer \
  /usr/bin/weed shell -master=master:9333 -filer=filer:8888 <<< "fs.meta.save -o=/data/backup/filer-$TS.meta"
test -s "/srv/seaweedfs/filer/backup/filer-$TS.meta"   # fail the job if the export is missing or empty

# 2. Config, master state, host config
tar -C / -czf "$STAGE/config-$TS.tgz" opt/seaweedfs srv/seaweedfs/master etc/fstab etc/ufw etc/ssh/sshd_config.d etc/docker/daemon.json usr/local/sbin etc/systemd/system
cp "/srv/seaweedfs/filer/backup/filer-$TS.meta" "$STAGE/"

$RC copy "$STAGE" "offsite-crypt:meta/$TS/"

# 3. Objects: current mirror plus dated archive of anything changed or deleted since the last run
for B in aira-hr-documents aira-hr-quarantine; do
  $RC sync "seaweed:$B" "offsite-crypt:objects/current/$B" --backup-dir "offsite-crypt:objects/archive/$TS/$B"
done

# 4. Local cleanup and freshness metric
find "$STAGE" -type f -mtime +2 -delete
find /srv/seaweedfs/filer/backup -type f -mtime +2 -delete
echo "aira_backup_last_success_timestamp_seconds $(date +%s)" > /var/lib/node_exporter/textfile/aira_backup.prom.tmp
mv /var/lib/node_exporter/textfile/aira_backup.prom.tmp /var/lib/node_exporter/textfile/aira_backup.prom
```

If the quarantine bucket is not used, remove it from the loop. Whether rclone change detection should use size+modtime or checksums against this gateway is to be confirmed in the first run (compare counts and sizes with `rclone check`). **VERIFY AGAINST RELEASE** (S3 Last-Modified/ETag behaviour of the gateway).

### 14.4 Frequency and retention (POC defaults; operator confirms)

| Item | Frequency | Retention |
|---|---|---|
| Objects (`current` mirror) | Every `OBJECT_BACKUP_INTERVAL` (default 4 h) | Always current |
| Objects (`archive/<TS>` changed/deleted) | Each run | `BACKUP_RETENTION_DAYS` (default 35), pruned by `rclone purge` of archive folders older than that |
| Filer metadata, config, master state | Daily, and before every upgrade or config change | 30 daily + 12 monthly |

Retention of deleted candidate documents in backups must be reconciled with HR retention and data-subject deletion obligations; that is a policy decision (section 21), not a technical default.

### 14.5 Restore drill (run before acceptance and then quarterly)

Target: a scratch VM (`RESTORE_VM`) built from this document, or a second Compose project on the same VM with different ports and paths if no scratch VM exists. Never restore over the live stack during a drill.

1. Build the stack on `RESTORE_VM` from `meta/<TS>/config-<TS>.tgz` (same tag and digest).
2. Create the buckets (8.1) and a temporary restore identity with `Write` on them.
3. Restore objects: `rclone copy offsite-crypt:objects/current/aira-hr-documents restore-seaweed:aira-hr-documents` (where `restore-seaweed` points at `RESTORE_VM`).
4. Verify: download the `poc/persist/` objects and run `sha256sum -c manifest.sha256`; run `rclone check offsite-crypt:objects/current/aira-hr-documents restore-seaweed:aira-hr-documents --download` on a sample or all of the synthetic set.
5. Application check (once section 16 exists): point a non-production hub instance at `RESTORE_VM`, open three synthetic documents through the existing UI, confirm they decrypt and display.
6. Optional physical path: on an empty filer, `fs.meta.load` the metadata export together with copies of the volume directories, and confirm listings match. **VERIFY AGAINST RELEASE**.
7. Measure time from start to step 4 complete.
8. Destroy `RESTORE_VM` and the temporary identity; remove copies of restored data.

Pass criteria (all required):

| # | Criterion |
|---|---|
| R-1 | 100% of objects in the manifest restored, with matching SHA-256 |
| R-2 | Object count and total bytes in restored bucket equal the source at backup time (`rclone size`) |
| R-3 | Restore completed within `RTO_TARGET_HOURS`; data loss window no greater than `RPO_TARGET_HOURS` (age of last successful backup) |
| R-4 | No step required credentials or files that exist only on the original VM |
| R-5 | Hub can read and decrypt restored synthetic identity documents (once integrated) |

Fail if any criterion is not met; record the cause and re-run after a fix.

---

## 15. Operational runbook

All commands from `/opt/seaweedfs` as `aira-ops` with sudo.

### R1 Start

```bash
sudo /usr/local/sbin/verify-data-disks.sh
sudo docker compose up -d
sudo docker compose ps          # wait until all healthy
```

Start order is enforced by `depends_on`: master, volumes, filer, s3, nginx.

### R2 Stop

```bash
# Tell the backend team first: S3 will be unavailable.
sudo docker compose stop nginx s3 filer
sudo docker compose stop $(printf 'volume%02d ' $(seq 1 10))
sudo docker compose stop master
```

Stop in reverse order so clients see the gateway go away first and volume servers flush cleanly (`stop_grace_period: 60s`).

### R3 Upgrade SeaweedFS (pinned tags, with rollback)

1. Complete the release check (6.3) for the target tag and record it.
2. Rehearse on a scratch stack with a copy of synthetic data.
3. Run the backup job (section 14) and confirm success.
4. Record the current image line from `.env` as `ROLLBACK_IMAGE`.
5. Set `SEAWEEDFS_IMAGE` in `.env` to the new tag and digest. `sudo docker compose pull`.
6. Upgrade in order, checking health after each:

```bash
sudo docker compose up -d master
for n in $(seq -w 1 10); do sudo docker compose up -d volume$n; sleep 20; sudo docker compose ps volume$n; done
sudo docker compose up -d filer s3 nginx
```

7. Run F1 to F4 and `verify_persist`.
8. Rollback: restore `ROLLBACK_IMAGE` in `.env`, `sudo docker compose up -d` in the same order. Rollback is only safe if the release notes confirm no on-disk format change (filer store, volume index). If they report one, rollback means restoring from backup, and that must be decided before upgrading.

### R4 Rotate credentials

Section 8.5. TLS certificate renewal: section 9.4.

### R5 Add capacity: add a disk

1. Attach the new disk; record its by-id path.
2. Partition, format with label `disk11`, create `/data/disk11` with `chattr +i`, add the fstab line by UUID, `mount -a`, create `/data/disk11/volume` (same commands as 4.4).
3. Add `11` to `DISKS` in `/usr/local/sbin/verify-data-disks.sh`; run it.
4. Add a `volume11` service to `docker-compose.yml` (copy `volume10`, change name, hostname, `-ip=volume11`, and source `/data/disk11/volume`). Add `volume11:9325` to the Prometheus targets and `sw-volume11` to the health script.
5. `sudo docker compose up -d volume11 && sudo docker compose restart prometheus`.
6. `weed shell`: `volume.list` shows 11 servers. New volumes will land on the new disk; to rebalance existing ones use `volume.balance` (dry run first). **VERIFY AGAINST RELEASE**.
7. Check CPU and memory budget (7.4) before going past 12 disks on 4 vCPU.

Alternative for growth: increase each provider disk size and `xfs_growfs /data/diskNN` online, then raise `VOLUME_MAX_PER_DISK` and restart volume servers one at a time.

### R6 Replace a failed disk

1. Alert `DataDiskNotOk` or XFS errors in `journalctl -k`. Stop the affected volume server: `sudo docker compose stop volumeNN`.
2. Confirm all other servers are healthy; if a second disk is degraded, treat as incident I1.
3. Replace the disk, partition/format/label as `diskNN`, update the fstab UUID, mount, create `volume/`.
4. `sudo docker compose up -d volumeNN`.
5. `weed shell`: `lock`, `volume.fix.replication -n`, then `volume.fix.replication`, `unlock`. Run `verify_persist`.

### R7 Routine checks (weekly)

`verify-data-disks.sh`, `docker compose ps`, Prometheus alerts page, backup log tail, `/var/run/reboot-required`, disk growth trend versus section 3 projection, SeaweedFS advisories page.

### Incident steps

| ID | Incident | Immediate steps |
|---|---|---|
| I1 | Two or more volume servers or disks down | Stop writes: ask backend team to switch storage feature off or put uploads in maintenance; do not run `fix.replication` until disks are understood; check backups are current; restore missing objects from backup if both replicas lost |
| I2 | Suspected public exposure | From an outside host: `nmap -Pn -p 22,8080,8333,8443,8888,9333,9090,9093,9100,19333 PUBLIC_IP_IF_ANY`. On the VM: `sudo ss -tlnp`, `sudo ufw status`, `sudo iptables -L DOCKER-USER -n -v`, review cloud security group. Remove any public IP / rule, rotate S3 credentials (8.5), review nginx access logs and S3 logs for unknown sources, inform security lead |
| I3 | Credential leak | Rotate immediately (8.5, no waiting period); review access logs for the leaked key ID; if any object read by an unknown party, follow the organisation's breach process (identity documents are encrypted per file, but metadata and other documents may not be) |
| I4 | Disk above 95% | Confirm alert, identify mount, check whether growth is expected; free space only by deleting via the application (never delete `.dat` files by hand); add capacity (R5) |
| I5 | S3 errors reported by app | `docker compose ps`; `docker compose logs --since 15m s3 filer nginx`; check clock sync on both VMs; check cert expiry; run F1/F2 from the app VM |
| I6 | Data corruption suspected | Stop writes, take a metadata export, compare SHA-256 from PostgreSQL with downloaded objects for the affected keys, restore affected objects from backup |

---

## 16. Integration handoff to Spring Boot

This section defines the contract. No Java code is written here; implementation is a separate change in Aira-Hub-Backend.

### 16.1 Contract

| Item | Value |
|---|---|
| Endpoint | `https://S3_HOSTNAME:8443` |
| Region string | `us-east-1` (signing only) |
| Addressing | Path-style (`https://S3_HOSTNAME:8443/<bucket>/<key>`); no virtual-host DNS |
| Auth | SigV4 with the `aira-hub` key pair |
| TLS trust | Internal CA at `/etc/aira/certs/aira-internal-ca.crt` |
| Buckets | `aira-hr-documents`; `aira-hr-quarantine` only if quarantine is approved |
| Operations used | PutObject, multipart upload (for files above the multipart threshold), GetObject (streaming), HeadObject, DeleteObject, ListObjectsV2 (admin/reconciliation only) |
| Not used | Presigned URLs to browsers (the endpoint is private, browsers cannot reach it; downloads stream through the hub, which also keeps frontend screens unchanged), bucket creation, ACLs |

### 16.2 Object key convention

```
docs/{orgId}/{candidateId}/{documentId}
quarantine/{orgId}/{uploadId}
```

- All segments are internal, system-generated identifiers (UUIDs). **Superseded on 17 December 2026:** the key convention is now `vault/{candidate_id}/{document_id}/{version_id}` and `quarantine/{upload_id}`, because candidates own their documents and reuse them across clients and accounts. See `tenancy-and-access-model.md` section 6. The `orgId` form above is kept here only for history.
- **Never** include user-supplied file names, document numbers (Aadhaar/PAN), names, email addresses or paths. The original file name, MIME type, size, SHA-256 of the plaintext and of the stored object, encryption key reference and document type live in PostgreSQL.
- No file extension in the key; content type is stored as object metadata and in PostgreSQL.
- A replaced document gets a new `documentId`; the old object is deleted or retained according to the retention policy.
- The candidate prefix lets the hub find and delete all of a candidate's objects for erasure requests (and the backups' archive retention governs how long copies remain).

### 16.3 Environment variables (names only)

Set on the app VM in `/etc/aira/storage.env` or the platform's secret store. No values in source code, `application.properties` defaults, or the repository.

| Variable | Purpose |
|---|---|
| `AIRA_STORAGE_PROVIDER` | `none` / `s3`; feature switch so the app runs unchanged until enabled |
| `AIRA_STORAGE_S3_ENDPOINT` | S3 endpoint URL |
| `AIRA_STORAGE_S3_REGION` | Signing region |
| `AIRA_STORAGE_S3_PATH_STYLE` | `true` |
| `AIRA_STORAGE_S3_ACCESS_KEY_ID` | Access key ID |
| `AIRA_STORAGE_S3_SECRET_ACCESS_KEY` | Secret key |
| `AIRA_STORAGE_S3_BUCKET_DOCUMENTS` | Documents bucket name |
| `AIRA_STORAGE_S3_BUCKET_QUARANTINE` | Quarantine bucket name (empty if unused) |
| `AIRA_STORAGE_S3_TRUSTSTORE_PATH` | Truststore containing the internal CA |
| `AIRA_STORAGE_S3_TRUSTSTORE_PASSWORD` | Truststore password, if a password-protected format is used |
| `AIRA_STORAGE_S3_CONNECT_TIMEOUT_MS` | Connect timeout |
| `AIRA_STORAGE_S3_READ_TIMEOUT_MS` | Socket/read timeout |
| `AIRA_STORAGE_S3_MAX_RETRIES` | SDK retry count |
| `AIRA_STORAGE_S3_MULTIPART_THRESHOLD_BYTES` | Size above which multipart upload is used |
| `AIRA_STORAGE_MAX_UPLOAD_BYTES` | Maximum accepted document size |

### 16.4 Storage abstraction boundary: `DocumentStorageService`

- The rest of the application depends only on a `DocumentStorageService` interface. Controllers, onboarding services and ClamAV/encryption code never import the S3 SDK.
- Responsibilities of the interface (described, not coded): store a byte stream of known length under an internal key with content type and metadata, returning a storage reference (key, ETag/size); open a stream for a key; check existence/metadata; delete; and, for maintenance, list by prefix.
- Order of operations in the upload path: receive -> ClamAV scan -> encrypt (identity documents) -> compute SHA-256 -> `DocumentStorageService` store -> on success, write or commit the PostgreSQL metadata row. On storage failure, no row claims the object exists; the user receives the existing error format (HTTP 503 for unavailability, 413 for size). On database failure after a successful PUT, delete the orphan object or record it for a reconciliation job.
- The S3 implementation is selected by `AIRA_STORAGE_PROVIDER`. A future implementation (another S3 vendor, a Kubernetes-hosted SeaweedFS, a second VM) changes only configuration, not callers.
- Binaries are never written to PostgreSQL, including as a fallback when storage is down.
- Spring Boot health indicator: a lightweight HEAD on the documents bucket, reported as a separate component so storage outages are visible without taking the whole app down.

---

## 17. Nextcloud note

Out of scope for this POC.

**Recommendation (verified 2026-12-15):** do not use this SeaweedFS endpoint as Nextcloud primary storage. Nextcloud's official primary-storage documentation names S3-compatible stores generically, and it documents Garage and MinIO. Nextcloud's developers use MinIO as their main S3 test backend. I found no official Nextcloud listing for SeaweedFS, only forum discussion. For the POC, Nextcloud stays on local disk on its own VM. If Nextcloud object storage is wanted later, evaluate Garage or MinIO for that separate store, not this one.

If Nextcloud is nevertheless configured against SeaweedFS as its **primary** object storage:

- Use a separate bucket `aira-nextcloud-primary` and a separate identity `aira-nextcloud` with `Read`, `Write`, `List` on that bucket only. Nextcloud must not have access to `aira-hr-documents`.
- Nextcloud's S3 primary storage is configured in `config/config.php` with an `objectstore` entry using class `\OC\Files\ObjectStore\S3` and arguments for bucket, hostname (`S3_HOSTNAME`), port (`8443`), `use_ssl` true, `use_path_style` true, region, key and secret. Confirm the exact keys in the Nextcloud administration manual for the deployed Nextcloud version.
- Primary object storage is normally chosen at Nextcloud installation; migrating an existing local-storage Nextcloud to S3 primary storage is not a simple setting change. Check Nextcloud documentation before planning it.
- In primary-storage mode Nextcloud stores objects as opaque `urn:oid:<id>` keys; the Nextcloud database is required to map them back to files, so Nextcloud DB backups become part of the restore.
- Adding Nextcloud makes it a second S3 client, which changes section 2's rule that the app VM is the only client: add a firewall rule for `NEXTCLOUD_VM_IP` to 8443 and update the risk table.
- **The combination must be tested before anyone relies on it**: Nextcloud's S3 client behaviour (multipart, chunked uploads, large files, HEAD/ListObjects patterns) against the chosen SeaweedFS release. Run the equivalent of sections 10 to 12 plus Nextcloud's own upload/download/versioning/trash flows. SeaweedFS is not among the backends Nextcloud's documentation names; treat compatibility as unproven until tested, and do not rely on it. **VERIFY AGAINST RELEASE**.

---

## 18. Migration path

The application contract (section 16: endpoint URL, region, path-style, bucket names, key convention, credentials via environment) stays constant through each step. Only infrastructure changes.

### 18.1 To a second storage VM

| Step | Action |
|---|---|
| 1 | Build VM2 from this document (same tag/digest), volume servers only, `-dataCenter=dc1 -rack=rack2`, pointing `-mserver` at the master on VM1 over the private network on 9333 and 19333 (new firewall rules between VM1 and VM2 only for 9333, 19333, 8080, 18080) |
| 2 | Change master `-defaultReplication` to `010` (one copy on another rack, that is, the other VM) for new volumes |
| 3 | Change existing volumes' replication (`volume.configure.replication`) and run `volume.fix.replication` to create copies on VM2. **VERIFY AGAINST RELEASE** |
| 4 | Optional: move filer metadata from leveldb2 to an external, replicated metadata store (for example a dedicated PostgreSQL database for filer metadata only, separate from the app's database) to allow more than one filer and S3 gateway |
| 5 | Put `S3_HOSTNAME` behind an internal load balancer or keepalived VIP across nginx instances on both VMs |
| 6 | Keep 3 masters (VM1, VM2, a small third VM) for a master quorum if master availability matters. **VERIFY AGAINST RELEASE** (`-peers` configuration) |

The app sees no change: same hostname, buckets and keys.

### 18.2 To Kubernetes

| Compose item | Kubernetes equivalent |
|---|---|
| `master` service | StatefulSet (3 replicas for quorum) + headless Service `master` |
| `volumeNN` services | StatefulSet with one PersistentVolume per pod (local PVs or block storage), topology labels for rack/zone |
| `filer` + `filer.toml` | Deployment or StatefulSet + ConfigMap; external metadata store for HA |
| `s3` + `s3.json` | Deployment + Secret (rendered from Vault/OpenBao) |
| `nginx` TLS | Ingress controller or Service with TLS on an internal load balancer, cert-manager with the internal CA |
| ufw/DOCKER-USER | NetworkPolicies + cloud firewall |
| Prometheus targets | ServiceMonitors |

Use the SeaweedFS Helm chart or operator from the SeaweedFS project; confirm maturity and values for the chosen release. **VERIFY AGAINST RELEASE**.

Data migration: build the Kubernetes cluster, create buckets and identities, `rclone sync` from the VM endpoint to the Kubernetes endpoint (repeat until delta is small), short write freeze, final sync, verify counts and SHA-256 sample, switch `S3_HOSTNAME` DNS (or change `AIRA_STORAGE_S3_ENDPOINT` only), keep the VM read-only for a rollback window.

---

## 19. Acceptance criteria

Each item needs evidence (command output, screenshot, log excerpt) attached to the POC record. Mark Pass/Fail and evidence reference.

| # | Criterion | Evidence | Pass / Fail | Evidence ref |
|---|---|---|---|---|
| A1 | VM matches section 3.1 (vCPU, RAM, 1 OS disk + 10 data disks) | `nproc`, `free -g`, `lsblk` | | |
| A2 | 10 data disks XFS, labelled, mounted by UUID, mount points immutable | `verify-data-disks.sh` exit 0; `/etc/fstab`; `lsattr -d /data/disk*` before mount | | |
| A3 | SSH key-only; password login refused | `ssh -o PubkeyAuthentication=no aira-ops@PRIVATE_IP` fails; `sshd -T \| grep -E 'passwordauth\|permitroot'` | | |
| A4 | Firewall: only 22 from admin, 8443 from app VM | `ufw status verbose`; `iptables -L DOCKER-USER -n -v`; tests F16, F17 | | |
| A5 | No SeaweedFS port bound to 0.0.0.0 or public IP | `ss -tlnp` output | | |
| A6 | Unattended security updates active; Docker packages held | `systemctl status unattended-upgrades`; `apt-mark showhold` | | |
| A7 | Time synchronised | `chronyc tracking` on both VMs | | |
| A8 | Images pinned by tag and digest; release check recorded | `.env`; `RELEASE_CHECK.md` row | | |
| A9 | All containers healthy; 10 volume servers registered | `docker compose ps`; `volume.list` | | |
| A10 | Buckets exist; identities least-privilege | `s3.bucket.list`; F14 | | |
| A11 | Secrets files mode 600, not in git | `stat -c '%a %U' /opt/seaweedfs/secrets/* /etc/aira/storage.env`; `git check-ignore` in infra repo | | |
| A12 | TLS 1.2+ with internal CA; plain HTTP refused | F15, F18 | | |
| A13 | Persistence tests P1 to P6 pass (P7 if provider allows) | `verify_persist` outputs with timestamps | | |
| A14 | Functional tests F1 to F19 pass | CLI outputs; SHA-256 comparisons | | |
| A15 | 2 GB upload/download round-trip with matching SHA-256 | F7 output and timing | | |
| A16 | Unauthenticated and bad-signature requests rejected | F11, F12, F13 | | |
| A17 | Failure tests X1 to X10 executed; behaviour recorded; no data loss in X1 to X4 | Test log | | |
| A18 | Alerts fire for 70/85/95% disk, target down, container unhealthy, and reach the team channel | Alertmanager screenshots / received messages | | |
| A19 | Backup job runs on schedule; backup is off-VM and encrypted | Backup log; listing of `offsite-crypt:` and of raw `offsite:` showing encrypted names | | |
| A20 | Restore drill meets R-1 to R-4 (R-5 once integrated) | Drill record with timings | | |
| A21 | Only synthetic documents used throughout | Test data inventory signed by operator | | |
| A22 | Runbook procedures R1, R2, R3 (on scratch), R5 rehearsed | Change log entries | | |
| A23 | Application unchanged and runnable through phases 0 to 4; frontend unchanged | Deploy log, no frontend changes | | |

---

## 20. Risks

| # | Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|---|
| K1 | Security vulnerability in SeaweedFS (e.g., S3 auth bypass, path traversal) | Medium | High | Pin tag+digest; check advisories and release notes before deploy/upgrade (6.3); private network only; TLS; least-privilege identities; per-file encryption of identity documents by the hub limits exposure of contents; subscribe to repository security advisories |
| K2 | Single VM failure (host, hypervisor, storage backend, region) | Medium | High (availability), High (data, without backups) | Off-VM encrypted backups (14); tested restore; documented path to second VM (18); accept for POC only |
| K3 | Single disk failure | Medium | Low with `001` replication | Replication across disks; `DataDiskNotOk` alert; R6 replacement; X3 rehearsed |
| K4 | Two concurrent disk failures holding both replicas | Low | High | Backups; prompt R6 response; second VM later (`010`) |
| K5 | Credential leak (S3 keys) | Medium | High | Env/secret files 600, not committed; no Admin identity; scoped actions; rotation procedure (8.5); later Vault/OpenBao; access only from app VM IP limits use of a leaked key |
| K6 | Misconfigured public exposure (public IP, `0.0.0.0` binding, Docker bypassing ufw, security group change) | Medium | High | No public IP; cloud security group; explicit `host_ip` bindings; DOCKER-USER drop rules; tests F16, F17, A5; incident I2 |
| K7 | S3 compatibility gaps with the AWS SDK used by the hub (checksums, chunked encoding, multipart edge cases) | Medium | Medium | Functional tests with CLI and, at phase 5, with the hub's SDK version; pin SDK checksum behaviour; record any gaps |
| K8 | Disk fills unexpectedly | Medium | High (write failures) | Sizing (3); 70/85/95% alerts; `-minFreeSpace`; R5 capacity |
| K9 | Filer metadata (leveldb2 on OS disk) corruption or loss | Low | High | Daily `fs.meta.save` export; object-level backups allow full logical restore regardless; OS disk monitored |
| K10 | Upgrade introduces incompatible on-disk format; rollback impossible | Low | High | Read release notes; rehearse on scratch; backup before upgrade; decide rollback strategy before upgrading (R3) |
| K11 | Encryption keys lost or not backed up | Low | Critical (restored objects unreadable) | Key backup owned by app team under key management process; restore drill R-5 checks decryptability |
| K12 | Backups retain data beyond policy (erasure obligations) | Medium | Medium (legal) | Retention set by policy (21); archive pruning; documented |
| K13 | Real identity documents used during POC testing | Low | High | Synthetic-only rule; A21 sign-off |
| K14 | Mistaking this deployment for compliance | Medium | Medium | Explicit non-claim (1.3); separate compliance assessment |
| K15 | Clock drift causing SigV4 failures | Low | Medium | chrony on both VMs; X10 test |

---

## 21. Open items the operator must confirm

| # | Item | Owner | Decision / value |
|---|---|---|---|
| O1 | Exact SeaweedFS release `SEAWEEDFS_TAG` and digest; advisories check recorded | Infra | |
| O2 | All items marked VERIFY AGAINST RELEASE checked against that release | Infra | |
| O3 | Whether object versioning is needed, and whether the chosen release supports S3 versioning correctly | Product + Infra | |
| O4 | Whether Object Lock / WORM retention is needed, and whether the chosen release supports it | Legal + Infra | |
| O5 | Data volume inputs (section 3.2) and resulting `DATA_DISK_SIZE_GB`, `VOLUME_SIZE_LIMIT_MB`, `VOLUME_MAX_PER_DISK` | Product + Infra | |
| O6 | Backup target `BACKUP_REMOTE` (provider, region/account, credentials with no delete if possible) | Infra | |
| O7 | `RPO_TARGET_HOURS`, `RTO_TARGET_HOURS`, backup frequency and `BACKUP_RETENTION_DAYS` | Business + Legal | |
| O8 | Retention and deletion policy for candidate documents, including copies in backups | Legal / HR | |
| O9 | Whether the quarantine bucket is used, or infected uploads are rejected without storage | Security | |
| O10 | Internal CA: organisation CA or POC CA; owner of the CA key | Security | |
| O11 | Ubuntu version (24.04 recommended; 26.04 if standard in the organisation) | Infra | |
| O12 | Provider disk type (performance class) and whether hot detach is possible for test P7 | Infra | |
| O13 | Alert destination (`ALERT_WEBHOOK_URL` / `OPS_ALERT_EMAIL`) | Ops | |
| O14 | Encryption key management for the hub's per-file encryption (KMS/HSM/Vault) and its backup | App + Security | |
| O15 | Whether the app SDK version requires disabling default request checksums against this gateway | App | |
| O16 | Whether Nextcloud will ever use this endpoint (affects firewall and risk table) | Product | |
| O17 | Legal review of Aadhaar/PAN storage obligations (for example UIDAI requirements on storing Aadhaar numbers and documents) | Legal | |

Placeholder list: `ADMIN_CIDR`, `ADMIN_SSH_PUBLIC_KEY`, `ALERTMANAGER_TAG`, `ALERT_WEBHOOK_URL`, `APP_VM_IP`, `AIRA_APP_GROUP`, `BACKUP_REMOTE`, `BACKUP_REMOTE_HOST`, `BACKUP_REMOTE_PATH`, `BACKUP_REMOTE_PORT`, `BACKUP_REMOTE_TYPE`, `BACKUP_RETENTION_DAYS`, `BYID_01`..`BYID_10`, `CLOUD_DEFAULT_USER`, `COMPOSE_VERSION_STRING`, `CONTAINERD_VERSION_STRING`, `DATA_DEV_01`..`DATA_DEV_10`, `DATA_DISK_SIZE_GB`, `DOCKER_VERSION_STRING`, `EXT_IFACE`, `NGINX_TAG`, `NODE_EXPORTER_TAG`, `NTP_SERVER_1`, `NTP_SERVER_2`, `OBJECT_BACKUP_INTERVAL`, `OPS_ALERT_EMAIL`, `PRIVATE_IP`, `PRIVATE_SUBNET_CIDR`, `PROMETHEUS_TAG`, `PROVIDER_DISK_01`..`PROVIDER_DISK_10`, `RCLONE_CRYPT_PASSWORD`, `RCLONE_CRYPT_SALT`, `RPO_TARGET_HOURS`, `RTO_TARGET_HOURS`, `S3_HOSTNAME`, `SEAWEEDFS_DIGEST`, `SEAWEEDFS_TAG`, `SEAWEEDFS_VM_HOSTNAME`, `SMTP_RELAY_HOST`, `VOLUME_MAX_PER_DISK`, `VOLUME_SIZE_LIMIT_MB`, and the generated key values (`HUB_ACCESS_KEY_ID`, `HUB_SECRET_ACCESS_KEY`, `BACKUP_ACCESS_KEY_ID`, `BACKUP_SECRET_ACCESS_KEY`), which are never written into documents.

---

## 22. Decision log

| # | Decision | Chosen | Alternatives | Reason |
|---|---|---|---|---|
| D1 | Interpretation of "10 disks" | 10 data disks + 1 OS disk | 10 disks including OS | OS isolation from data; stated assumption |
| D2 | OS | Ubuntu Server 24.04 LTS | 26.04 LTS, 22.04 LTS, Debian, RHEL-family | Support to 2029, mature Docker packaging, team familiarity assumed |
| D3 | Disk redundancy model | JBOD, one XFS per disk, SeaweedFS replication `001` | mdadm RAID 6/10; ZFS raidz2; single server with replication `000` | Per-disk failure isolation, SeaweedFS-native repair, same model scales to multi-VM |
| D4 | Filesystem | XFS | ext4, ZFS | Suits large append-heavy volume files; online grow; mainline kernel |
| D5 | Volume server layout | One volume server container per disk | One server with 10 `-dir` paths | Enables cross-disk replication placement, per-disk failure tests and per-disk resource limits |
| D6 | Deployment form | Discrete components (master, volumes, filer, s3) in Docker Compose | `weed server` all-in-one; systemd binaries | Failure isolation; maps 1:1 to Kubernetes objects |
| D7 | Filer metadata store | Embedded leveldb2 on OS disk | PostgreSQL/Redis/etcd external store | Fewest moving parts for one VM; external store reserved for HA (18.1); keeps app PostgreSQL free of storage internals |
| D8 | TLS | nginx reverse proxy terminating TLS on `PRIVATE_IP:8443` | S3 gateway native TLS; no TLS on private network | One well-understood place for TLS policy; native TLS flags release-dependent; private network alone is insufficient for sensitive documents |
| D9 | Client-facing port | 8443 only | Expose 8333 directly | Single audited entry point; gateway never on the network |
| D10 | Admin access to UIs | SSH local port forwarding to `127.0.0.1` bindings | Publish UIs on private IP; VPN | No extra network exposure |
| D11 | Bucket administration | `weed shell` on the VM; no Admin S3 identity | Admin S3 key | Removes a high-privilege credential from the network path |
| D12 | Credential storage | `s3.json` and env files, mode 600, not committed | Hardcoded; Vault/OpenBao now | Meets "no hardcoding" with minimal setup; Vault/OpenBao is the planned next step with same file/variable names |
| D13 | Quarantine handling | Default reject-and-log; quarantine bucket only if security approves | Always store infected files | Avoids storing malware by default; open item O9 |
| D14 | Object key convention | `docs/{orgId}/{candidateId}/{documentId}` with internal UUIDs | Flat `{documentId}`; user file names | No user input in keys; supports per-candidate erasure; metadata in PostgreSQL |
| D15 | Browser download path | Stream through the hub | Presigned URLs | Endpoint is private; keeps frontend unchanged; central authorisation and audit |
| D16 | Backup method | rclone logical copy of objects to an encrypted off-VM remote + metadata/config archives | Volume-file snapshots only; same-VM snapshots; restic with local staging | Version-independent restore, client-side encryption, no local staging space needed |
| D17 | Monitoring | Prometheus + Alertmanager + node-exporter in the same Compose project, UIs on localhost | Central monitoring now; none | Self-contained POC; can federate later through a single firewall rule |
| D18 | Restart policy | `unless-stopped` | `always`; systemd units per container | Survives crashes and reboots while respecting deliberate operator stops |
| D19 | Data mounts | Bind mounts with `create_host_path: false` and immutable mount points | Named Docker volumes | Explicit paths; a missing disk fails one container instead of writing to the OS disk |
| D20 | Image pinning | Tag plus digest, recorded release check | Tag only; `latest` | Reproducible deploys; prevents silent image changes |
| D21 | Compliance position | No compliance claim from this deployment | | Compliance depends on application controls, process and legal review |
