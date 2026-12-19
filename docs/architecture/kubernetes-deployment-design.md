# AIRA HR Candidate Documents: Kubernetes Deployment Design (POC)

Status: draft for review · Date: 16 December 2026 · Replaces the Docker Compose layout in `seaweedfs-poc-vm-plan.md` for the POC. Production hardening is listed in section 11.

## 1. Goal

Run every component of the candidate document platform as Kubernetes workloads, so the same manifests and charts work on a single-node POC cluster and on a multi-node production cluster without changing the application.

Scope of this document:
- AIRA HR hub (Spring Boot)
- PostgreSQL (hub data and document metadata)
- Keycloak: the existing server is reused, with a new candidate realm. It is not installed in the cluster (see identity-keycloak-decision.md)
- SeaweedFS (encrypted document objects, S3 API)
- ClamAV (malware scanning)
- OpenBao (key wrapping)
- Monitoring (Prometheus and Alertmanager)
- Public entry point (Gateway API)

Out of scope: Nextcloud (not used), backups (accepted gap in the POC, see section 11).

## 2. Target topology

Two options. The choice changes sizing and resilience, so it must be decided first (section 12).

| Option | Description | Fit |
|---|---|---|
| A. Single-node cluster on the 4 vCPU VM (k3s) | One node runs control plane and workloads | Matches the single-VM POC. No node-level resilience |
| B. Small managed or self-hosted cluster (3 nodes) | Control plane and workers separated | Needed for production. Storage and failover are real |

**Decided (16 December 2026): Option A, single-node k3s on the 4 vCPU VM.** The design below still applies to option B, so production can move to a multi-node cluster without changing the manifests.

**VM specification (decided 17 December 2026):** 4 vCPU, 8 GB RAM, 100 GB SSD. A 10 GB disk was ruled out: it cannot hold the Kubernetes node components, the container images, the ClamAV signatures and the document store.

**Memory at 8 GB is tight.** It works only because Keycloak is external (see `identity-keycloak-decision.md`) and monitoring is kept minimal. Estimated budget: k3s 1.0 to 1.5 GB, ClamAV 2 to 3 GB, hub 0.8 to 1 GB, PostgreSQL, SeaweedFS and OpenBao 0.8 to 1 GB, gateway, OS and monitoring 1.5 to 2 GB, total about 6 to 8 GB. These are estimates. Measure in the first week, and set requests and limits so no pod can starve the others. If the measured total does not fit, move to 12 GB or move ClamAV off the VM.

## 3. Component mapping

| Component | Kubernetes object | Install method | Storage | Exposure |
|---|---|---|---|---|
| AIRA HR hub | Deployment (2 replicas in B, 1 in A), HPA later | Helm chart owned by the project | None (stateless) | Gateway route, HTTPS |
| PostgreSQL | CloudNativePG `Cluster` (1 instance in A, 3 in B) | CloudNativePG operator | PVC, one per instance | ClusterIP only |
| Keycloak | Not in the cluster. Existing server reused, with a new candidate realm | None | Existing Keycloak database | Hub reaches it over HTTPS (egress policy allows only that host) |
| SeaweedFS | StatefulSets: master, volume (one per disk or per PVC), filer, S3 gateway | Official SeaweedFS Helm chart (`https://seaweedfs.github.io/seaweedfs/helm`) | PVCs (one per volume server) | ClusterIP. S3 reachable from hub namespace only |
| ClamAV | Deployment (clamd + freshclam), ClusterIP service | Community or self-built chart, image pinned by digest | Signature volume (emptyDir or PVC) | Hub namespace only |
| OpenBao | StatefulSet (3 pods in B, 1 in A), transit engine enabled | Official OpenBao Helm chart | PVC per pod | Hub namespace only |
| Prometheus, Alertmanager | Prometheus Operator or kube-prometheus-stack | Helm chart | PVC | Internal; dashboards through the same gateway with SSO |
| Gateway | Gateway API `Gateway` and `HTTPRoute` | Gateway controller of your choice (section 5) | None | Only public entry point, 443 |

Notes:
- The SeaweedFS operator (separate project) and the SeaweedFS CSI driver are optional. The POC uses the official Helm chart.
- Ingress NGINX is retired (March 2026). Do not use it. The Kubernetes project recommends the Gateway API instead.

## 4. Namespaces and isolation

| Namespace | Contents | Pod Security Standard |
|---|---|---|
| `aira-app` | Hub, ClamAV | restricted |
| `aira-data` | PostgreSQL, SeaweedFS | restricted where possible; SeaweedFS may need a baseline profile for volume mounts (verify) |
| `aira-identity` | OpenBao (Keycloak is external) | restricted |
| `aira-edge` | Gateway and route objects | baseline |
| `aira-observability` | Prometheus, Alertmanager | baseline |

**NetworkPolicy (default deny in every namespace, then allow):**
- Gateway → hub (HTTPS).
- Hub → PostgreSQL, SeaweedFS S3 gateway, ClamAV, OpenBao.
- Hub → the external Keycloak (JWKS and token endpoints) through an egress rule limited to that host.
- Monitoring → metrics ports only.
- Nothing else. SeaweedFS master, volume and filer ports are reachable only inside `aira-data`.

NetworkPolicies are enforced only by a network plugin (CNI) that supports them. Cilium and Calico do. With k3s, the bundled flannel relies on its embedded network-policy controller, which must be enabled and tested. Choose the CNI in week 1 and run a deny test (a pod in one namespace must fail to reach a pod in another namespace it is not allowed to use) before relying on isolation.

## 5. Public entry point

- Use the Gateway API. Pick one implementation that is actively maintained: Envoy Gateway, Cilium Gateway, Traefik or kgateway. The choice is a decision (section 12). The Gateway API `Gateway` runs TLS on 443 with the organisation certificate.
- Only port 443 is exposed on the node or load balancer. Everything else is `ClusterIP`.
- Admin consoles (OpenBao UI, Prometheus, Alertmanager) have no public route. Reach them with `kubectl port-forward` for the POC.
- Set request size limits at the gateway (10 MB, matching the upload rule).

## 6. Storage

- **PostgreSQL:** CloudNativePG creates one PVC per instance. Use `WAL` and data on the same storage class in the POC.
- **SeaweedFS:** each volume server pod gets its own PVC. In option A on one disk, all PVCs land on the same disk, so disk-level redundancy does not exist in the POC. That is consistent with the accepted single-disk risk.
- **OpenBao:** one PVC per pod, Raft storage.
- **ClamAV:** signatures in a volume. Size is measured after the first `freshclam` run.
- Storage class: `local-path` (k3s default) for option A. Use a replicated storage class (for example Longhorn or a CSI driver) for option B, verified against the chosen cluster.
- Volume expansion must be enabled on the storage class if you want to grow PVCs later.

## 7. Secrets and keys

- **Kubernetes Secrets are base64 encoded, not encrypted, by default.** Enable etcd encryption at rest, or do not store sensitive material in Secrets at all.
- Keys and credentials for the app: OpenBao. The hub reads its database password, SeaweedFS keys and the OpenBao token through the Kubernetes auth method or an external secrets operator (for example External Secrets Operator) that reads from OpenBao.
- OpenBao unseal: the POC uses manual unseal with key shares. Auto-unseal through a cloud KMS is documented by OpenBao. A transit auto-unseal exists but the only source found was a third-party guide, so verify it against the official seal documentation before use.
- Rotate the SeaweedFS S3 credentials every 90 days, and the OpenBao token on the same schedule.
- No secret in Helm values committed to Git. Use sealed secrets, SOPS or external secrets.

## 8. Security controls on Kubernetes

- Pod Security Standards: `restricted` for hub, ClamAV, OpenBao, PostgreSQL. Run as non-root, no privilege escalation, drop all capabilities, seccomp `RuntimeDefault`.
- Read-only root filesystem where the image allows it.
- Resource requests and limits on every container. Without limits, ClamAV or a SeaweedFS volume server can starve the hub.
- Pin every image by digest. Scan images (Trivy or equivalent) before deployment.
- RBAC: each workload has its own ServiceAccount. Automount of ServiceAccount tokens disabled unless required.
- Audit logs: Kubernetes API audit logs enabled and shipped off the cluster. OpenBao audit device enabled.
- SeaweedFS: version 4.40 or newer, filer signing key set, S3 credentials required, unsigned requests denied (see the POC plan).
- GitOps (optional for POC, recommended for production): Argo CD or Flux reconciles the manifests from Git, so the cluster state is reviewable.

## 9. Application changes needed

The hub does not need Kubernetes-specific code if it reads configuration from environment variables and mounted secrets. The changes needed are:
- Health endpoints for readiness and liveness probes.
- Graceful shutdown on SIGTERM.
- Configuration from environment variables only (no file paths specific to one host).
- A storage module that talks to SeaweedFS through the S3 API, using the service DNS name from configuration.
- A ClamAV client that uses the clamd TCP service name from configuration.

These are the same changes the Docker Compose design needed. Nothing in the business logic depends on the cluster.

## 10. Resources and sizing

Sizing numbers must be measured in the first week on the chosen cluster. The table lists what to measure, not values.

| Workload | Requests to measure | Notes |
|---|---|---|
| Hub | CPU, memory at idle and under upload load | Set memory limit above the observed peak |
| PostgreSQL | Memory, disk growth per 1,000 documents | Shared buffers tuned to memory |
| SeaweedFS (master, filer, S3, volume) | Memory per volume server, filer metadata size | Filer metadata grows with file count |
| ClamAV | Memory with signatures loaded | Typically the largest single memory user in this set |
| OpenBao | Memory, Raft storage size | Small |
| Prometheus | Storage retention | Limit retention to fit the disk |

Node budget: the sum of requests must fit the node with headroom for the Kubernetes system components. If it does not, option A is not viable at 4 vCPU.

## 11. Production gaps (out of POC scope)

- Multi-node cluster with replicated storage.
- PostgreSQL with 3 instances and tested backups (CloudNativePG supports backup to object storage; this is not part of the POC).
- OpenBao with 3 or more replicas and auto-unseal.
- SeaweedFS with multiple masters, volume servers across nodes, and replication.
- Backups of PostgreSQL, SeaweedFS filer metadata and OpenBao data, with a tested restore.
- Independent security review and a penetration test.
- Legal and privacy approval before real candidate data (DPDP Act 2023, GDPR, Aadhaar rules).

## 12. Decisions needed

1. **Cluster target:** decided: option A, single-node k3s.
2. **VM size:** decided: 4 vCPU, 8 GB RAM, 100 GB SSD (section 2). Keycloak is external, so it is not part of the memory budget.
3. **Gateway implementation:** recommended: Cilium Gateway API, so one component provides both the CNI and the gateway on a 4 vCPU node. Confirm.
4. **CNI:** recommended: Cilium, because it enforces NetworkPolicies and avoids a second network component. Confirm.
5. **Deployment method:** recommended: plain Helm for the POC, moving to GitOps for production. Confirm.

## 13. Phased plan (indicative)

| Week | Work | Done when |
|---|---|---|
| 1 | Cluster install (option A or B), CNI with NetworkPolicy, Gateway, certificates | `kubectl get nodes` healthy; 443 route answers |
| 2 | CloudNativePG, OpenBao (Helm), secrets wiring; candidate realm and clients on the existing Keycloak | Database healthy; OpenBao unsealed; hub reaches Keycloak |
| 3 | SeaweedFS (Helm), ClamAV, hub deployment with storage and scan | Upload → scan → store round trip works in the cluster |
| 4 | Candidate and HR flows connected, NetworkPolicies enforced | Isolation tests pass |
| 5 | Monitoring, resource measurement, restart and node-drain tests | Restart and drain tests pass; sizing recorded |
| 6 | Acceptance tests and demo | Acceptance checklist signed off |

## 14. Risks

| Risk | Mitigation |
|---|---|
| 8 GB RAM is tight | Keycloak external, minimal monitoring, memory limits on every pod, measure in week 1. Fallback: 12 GB or ClamAV off the VM |
| Single node on option A | Accepted for POC; option B for production |
| NetworkPolicy not enforced by CNI | Verify with a test before relying on isolation |
| Secrets in etcd unencrypted | Enable encryption at rest, or use external secrets |
| Ingress NGINX used by mistake | Use Gateway API only |
| Unverified OpenBao transit auto-unseal | Manual unseal for POC |
| Resource starvation | Requests and limits on every pod; measure in week 5 |

## 15. Single-node k3s runbook (outline)

Preconditions: VM with Ubuntu Server LTS, 4 vCPU, 8 GB RAM, 100 GB SSD (section 12, item 2), reachability to the existing Keycloak over HTTPS, private network, SSH by key only, host firewall allowing 443 and admin SSH only. Commands below are an outline. Verify each flag against the installed k3s version before running.

**Step 1: install k3s without bundled ingress and without the default CNI**

Disable the bundled Traefik (the Gateway API replaces it), disable the default flannel CNI (Cilium replaces it), and enable secrets encryption at rest.

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=<PINNED_K3S_VERSION> sh -s - server \
  --disable traefik \
  --flannel-backend=none \
  --disable-network-policy \
  --secrets-encryption \
  --write-kubeconfig-mode 600
```

VERIFY: the flag names and the secrets-encryption behaviour for the pinned version.

**Step 2: install Gateway API CRDs, then Cilium**

Install the Gateway API CRDs first, then Cilium with Gateway API and NetworkPolicy enabled. Pin the Cilium chart version. VERIFY the chart values for the pinned Cilium version.

**Step 3: confirm the node and the network policy**

Run a deny test: a pod in one namespace must fail to reach a pod in another namespace it is not allowed to use. The test must pass before any application is deployed.

**Step 4: storage**

k3s ships the local-path provisioner. Confirm it is the default storage class and that volume expansion is handled as intended. Local-path volumes live on the single disk.

**Step 5: install in this order**

1. Gateway and TLS certificate (443 only).
2. CloudNativePG operator and the PostgreSQL cluster (1 instance).
3. Candidate realm and clients on the existing Keycloak (nothing installed on the VM).
4. OpenBao (Helm, 1 pod, manual unseal, transit engine enabled).
5. SeaweedFS (official Helm chart, single node, replication off because only one disk path is available in the POC).
6. ClamAV (signature update on first start, then daily).
7. AIRA HR hub.
8. Monitoring with resource limits and retention sized to the disk.

**Step 6: measure and record**

Record memory and CPU per pod after one day of idle and after a test upload load. Compare the sum of requests with 4 vCPU and the node memory. If the sum does not fit, reduce replicas, retention or limits before continuing.

**Notes for single-node operation**
- The node reboot stops all services. Plan the reboot window and the OpenBao unseal step after each reboot.
- No node-level redundancy. Same accepted risk as the single-VM plan.
- Do not expose the Kubernetes API publicly. Keep it on the private network or behind the admin IP range.
