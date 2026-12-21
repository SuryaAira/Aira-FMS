# AIRA HR: Candidate onboarding portal, invite email and document vault (FMS)

Status: working on dev, not yet in production · Date: 20 December 2026 · Audience: engineering, QA, release owner

This document covers everything built for the candidate onboarding/offboarding flow across **four components**: the email service, the hub backend, the frontend and FMS (the document service), plus the Keycloak setup they rely on. Each part answers **what, why, how, where**. The end holds the **roadmap** (what is pending) and the **production deployment runbook**.

---

## 0. The idea in one page

A recruiter creates an onboarding or offboarding **case** for a candidate. The candidate gets an **email**, sets a **password** the first time, signs in to a **portal**, and uploads documents. Every file is **virus-scanned, encrypted and stored** in the FMS. Recruiters **review** the documents (with a watermarked viewer that records why they opened it), then **approve** or **request a revision**.

```
Recruiter (staff login, dev/prod Keycloak)            Candidate (aira-candidates realm on hub.airahr.ai)
        |                                                         |
        v                                                         v
  Frontend (React, newui) ----- /api/v1/... (Bearer token) ----> HUB BACKEND (Spring Boot, :9090)
                                                                   |    |    |
                              invite email  <----------------------+    |    +--> Keycloak admin API (find/create candidate login)
   Aira-Email-Service (Graph, support@airahr.ai)                        |
                                                                        | short-lived signed "actor token" (HS256, 120 s)
                                                                        v
                                                                 FMS service (Spring Boot, :9191)
                                                     ClamAV scan -> AES-256-GCM encrypt -> OpenBao (key wrap)
                                                                 -> SeaweedFS (object store) + Postgres (metadata, audit)
```

Two rules shape the whole design:
1. **The browser never talks to FMS and never says who it is.** The hub verifies the Keycloak login, then tells FMS who is acting (account, client, role) in a token only the hub can sign.
2. **Candidates already exist in the hub; never create duplicates.** Everything is "find or create" by email: the hub's `candidates` table is untouched, `candidate_identity` is unique on `lower(email)`, and the Keycloak login is looked up by email before it is created.

---

## 1. Email service (`~/Aira-Email-Service`, repo `aira-hr/Aira-Email-Service`)

### What
A new endpoint that emails the candidate their portal invitation.

| Item | Detail |
|---|---|
| Endpoint | `POST /api/v1/email/onboarding/invite` (header `X-API-Key`, same filter as every other endpoint) |
| Sender | `support@airahr.ai`, via Microsoft Graph (existing `EmailDispatchService`) |
| Two kinds of mail | **First time** (no password yet): button "Set your password & start", one-time link, shows when it expires. **Returning** (has a password): button "Open your portal" |
| Reminder | `reminder: true` prefixes the subject with "Reminder:" |
| Fields | `toEmail`, `candidateName`, `companyName`, `jobTitle`, `flowType` (onboarding/offboarding/custom), `portalUrl`, `activationUrl` (optional), `expiresAt`, `recruiterName`, `reminder` |

### Why
The recruiter used to copy a link and send it by hand, and the candidate's login had to exist already. Mail through the existing service keeps all outbound mail in one place (templates, sender, audit) and the hub never needs mail credentials of its own.

### How
- Every value placed in the template is **HTML-escaped** (a candidate name like `<script>` cannot inject markup).
- Links must start with `http://` or `https://`; anything else (`javascript:`) is refused (400, or `IllegalArgumentException` in the service).
- The service only renders and sends. It does not create tokens or decide who gets a link; the hub does that.

### Where
- `src/main/java/com/aira/emailservice/controller/OnboardingEmailController.java`
- `src/main/java/com/aira/emailservice/dto/OnboardingInviteRequest.java`
- `src/main/java/com/aira/emailservice/service/OnboardingEmailService.java`
- `src/main/resources/templates/onboarding_invite.html`
- `src/test/java/com/aira/emailservice/service/OnboardingEmailServiceTest.java` (3 tests: escaping, link choice, non-http refusal)

### State
- Code is on `main` (commit `cce645d`). **Deployed**: the cluster on HR-DEV runs `email-service:17-cce645d…` in namespace `airahr` (pod `aira-email-service`, service type `ClusterIP`, port 8085), and the endpoint answers `401` without a key.
- The service is **not reachable from outside the cluster** (ClusterIP). The hub on the dev server reaches it in-cluster. From a laptop use `ssh -N -L 8085:10.43.163.238:8085 root@103.189.88.85`.
- The unit test file is **not yet committed** (still untracked in git).

---

## 2. Hub backend (`~/Aira-Hub-Backend`, package `com.dashboard.demo.fms`)

### What

**Cases.** An onboarding/offboarding case belongs to an account and a client, is owned by one staff member, and points to one person (`candidate_identity`). The case body (documents, history, template snapshot) is JSON exactly as the UI uses it; the authoritative status of each document lives in a table. File contents are never stored in the hub.

**Endpoints** (all under `/api/v1`):

| Who | Method and path | Purpose |
|---|---|---|
| Staff | `GET/POST /onboarding/cases` | List visible cases / create a case and send the invite |
| Staff | `GET/PUT/DELETE /onboarding/cases/{id}` | Read, edit (add/remove documents, complete), delete |
| Staff | `POST /onboarding/cases/{id}/invite` | **Resend invite** (new activation link if needed; throttled to once per minute) |
| Staff | `POST /onboarding/cases/{id}/documents/{docId}/review` | Approve or request revision (forwarded to FMS) |
| Staff | `GET /onboarding/cases/{id}/documents/{docId}/file?reason=` | Decrypted file via FMS; the reason is written to the FMS audit log |
| Candidate | `GET /onboarding/me/cases` | Their own cases |
| Candidate | `POST /onboarding/me/cases/{id}/documents/{docId}/submit` | Upload (needs current consent) |
| Candidate | `GET/POST /onboarding/me/consents` | Read / record document-processing consent |
| Candidate | `POST /lifecycle/invites/{token}/claim` | Link the login to the invited person (verified email must match) |
| Public | `GET /lifecycle/invites/{token}` | Invite summary (masked email) |
| Public | `GET/POST /lifecycle/activations/{token}` | One-time "set your password" link |

**Roles.** Hub role to FMS role: Admin → `ACCOUNT_ADMIN`, Manager/Lead → `CLIENT_ADMIN`, Recruiter → `RECRUITER`. **Who sees a case:** its owner, everyone above the owner in the `reports_to` chain, and Admins of the account.

**Invite and activation flow.**
1. Case created → `CandidateInviteService.send`.
2. Find the candidate's Keycloak login by email; create it only if absent (`CandidateKeycloakClient.findOrCreate`).
3. If the login has **no password**: create a 256-bit one-time token, store only its SHA-256 (`candidate_activation`), expire in 72 hours, replace any older link; email the activation link. Otherwise email a plain sign-in link.
4. Candidate opens `/activate/<token>`, picks a password. The hub claims the link first, calls Keycloak `reset-password` (Keycloak's password policy decides), marks the email verified (the emailed link proves the mailbox), and releases the link again if Keycloak fails.
5. Mail or Keycloak failure never loses the case: the invite is marked `FAILED` with a reason and staff can press **Resend invite**.

**Consent** is recorded per person and version (time, IP, browser). Uploads are refused with `consent_required` until the current version is accepted.

### Why
- One place decides identity and access. FMS trusts the hub's signed token, so FMS needs no knowledge of Keycloak or hub tables.
- The hub already owns users, accounts, clients and the `reports_to` hierarchy, so staff visibility is derived from real data.
- Passwords pass through the hub **once** and are never stored or logged; the hub's Keycloak service account has only user-management permission.

### How (security model)
- **Two trusted token issuers** (`SecurityConfig`): the staff realm (unchanged behaviour) and `aira-candidates`. Candidate tokens get only the authority `ROLE_FMS_CANDIDATE` and every path outside the candidate paths **refuses** them.
- The catch-all rule also refuses **anonymous** requests (Spring counts anonymous as authenticated; this was a real bug, fixed in `8c7b75d`/`266da6c`).
- A candidate token with no `sub` claim is refused (`token_missing_subject`).
- **Actor token** (`ActorTokenService`): HS256, issuer `aira-hub`, valid 120 seconds, claims `sub, actor_type, account_id, client_id, candidate_id, roles`. The signing secret is shared only with FMS.
- A Keycloak login already linked to a different person yields 409 `account_linked_to_other_person`.
- **Client of a case:** an explicit client must belong to the staff member's account; otherwise the company name is matched to the account's clients; otherwise `ACC<account>-GENERAL`.

### Where
| File | Role |
|---|---|
| `fms/CaseService.java` | cases, review, candidate submit, visibility, status rules |
| `fms/CandidateInviteService.java` | invite, activation, resend, throttle |
| `fms/CandidateKeycloakClient.java` | admin calls on the candidate realm (find/create user, set password, verify email) |
| `fms/InviteMailClient.java` | calls the email service |
| `fms/ConsentService.java` | consent records |
| `fms/FmsClient.java`, `ActorTokenService.java`, `StaffResolver.java`, `StaffActor.java` | FMS calls, token, staff lookup, role mapping |
| `fms/OnboardingCaseController.java`, `fms/SchemaCheck.java`, `fms/FmsSettings.java` | endpoints, start-up table check, settings |
| `config/SecurityConfig.java` | two issuers, candidate-only paths, public activation paths |
| `src/test/.../CaseServiceIT.java`, `InviteFlowIT.java` | integration tests (need a scratch DB, `FMS_IT_DB`) |

**Database** (run by hand, dev first, then prod; they only create new tables):
- `docs/hub-db/001_onboarding_fms.sql` (in the Aira-FMS repo): `candidate_identity`, `onboarding_case`, `onboarding_case_document`.
- `docs/hub-db/002_candidate_activation_and_consent.sql`: `candidate_activation`, `candidate_consent`.
- The hub runs with `ddl-auto=update`. These scripts use plain SQL, not JPA entities, so the hub never creates or alters tables on its own. At start-up `SchemaCheck` logs `ONBOARDING SETUP INCOMPLETE: table '…' is missing. Run docs/hub-db/…` for any missing table.

**Configuration** (property or environment variable; secrets are files or env, never git):

| Property | Default | Meaning |
|---|---|---|
| `fms.base-url` | `http://localhost:9191` | FMS address |
| `fms.actor-jwt.secret` / `.secret-file` | `~/.aira-fms/actor-jwt-secret` | signing secret shared with FMS (32+ bytes) |
| `fms.candidate-issuer-uri` | `https://hub.airahr.ai/auth/realms/aira-candidates` | trusted candidate issuer |
| `fms.candidate-kc.base-url` / `.realm` / `.client-id` | `https://hub.airahr.ai/auth` / `aira-candidates` / `hub-backend` | candidate Keycloak |
| `fms.candidate-kc.client-secret` / `.client-secret-file` | `~/.aira-fms/candidate-kc-secret` | `hub-backend` service-account secret |
| `fms.portal-base-url` | `http://localhost:5173` | base of the links in emails (must be https in production) |
| `fms.activation-hours` | `72` | activation link lifetime |
| `fms.invite-mail.base-url` / `.api-key` | `email.service.base-url` / `email.service.api-key` | email service |
| `fms.consent-version` | `v1.2 (2026-12)` | must equal `CURRENT_CONSENT_VERSION` in the portal |

---

## 3. Frontend (`~/Aira-Hub-Frontend`, branch `newui`)

### What
- **Staff screen** (Onboarding & Offboarding, `LifecycleHubPage.jsx`): cases come from the hub (refresh every 10 s). Creating a case sends the invite and shows "invite emailed" or the reason it failed. **Resend invite** is a real button with the invite status shown on the case. The watermarked viewer asks for a reason, fetches the decrypted file with the auth header, and the reason is recorded in FMS.
- **Invite page** (`/lifecycle/:token`): shows the invitation, then sends the candidate to sign in.
- **Activation page** (`/activate/:token`, new `ActivateAccountPage.jsx`): choose a password (12+ characters, live rules, show/hide, clear errors such as "link already used" or "expired").
- **Candidate portal** (`/candidate-portal`): real login, own cases from the hub, upload through the hub, consent saved on the server (no repeat prompt after a reload). Wording is now password-only.
- Teammate's vault, grants and consent screens (`components/…`) are merged in; those screens have **no backend yet** (see roadmap).

### Why
The old screens kept cases, templates and files in browser storage, so a candidate on another device saw nothing and files never left the browser. Moving case data to the hub and files to FMS makes the flow real and auditable.

### How
- `onboardingApi.js`: one client for all hub calls; no `Authorization` header when there is no token (an empty `Bearer` made the hub reject public pages); `friendlyError` turns codes such as `malware_detected`, `consent_required`, `activation_expired`, `account_service_unavailable` into plain sentences.
- `onboardingService.js`: keeps a snapshot of cases and exposes the same function names the screens already used, now async.
- Candidate sign-in uses `components/candidateAuthService.js` (authorization code + PKCE S256, tokens **in memory only**, silent re-login after reload).
- Fixes found during testing: use-before-define crash in the upload workspace, consent dialog missing from the upload view, the wrong Keycloak host.

### Where
`src/app/pages/student/onboarding/`: `LifecycleHubPage.jsx`, `CandidateLifecyclePortal.jsx`, `CandidatePortalApp.jsx`, `ActivateAccountPage.jsx`, `onboardingApi.js`, `onboardingService.js`, `components/candidateAuthService.js`; route `/activate/:token` in `src/app/routes.jsx`.

### Settings
| Variable | Value | Note |
|---|---|---|
| `VITE_BACKEND_URL` | `https://<hub host>/api` | must end in `/api` |
| `VITE_CANDIDATE_KEYCLOAK_URL` | default `https://hub.airahr.ai/auth` | **separate** from `VITE_KEYCLOAK_URL`, which may point at the staff Keycloak (`dev.airahr.ai`) where the candidate realm does not exist |

---

## 4. FMS: the document service (`~/Aira-FMS`, `fms-service/`)

### What
A separate Spring Boot service that stores candidate documents safely. Base path `/api/fms/v1`, every call needs the hub's actor token.

| Endpoint | Purpose |
|---|---|
| `POST /me/documents` | candidate upload into their vault (links to the client in the token) |
| `POST /me/documents/{id}/attach` | share the latest version with another client (separate review) |
| `GET /me/vault` | the candidate's documents |
| `GET /review-queue` | pending documents for the staff member's scope |
| `GET /document-links/{id}/view` | decrypted file; writes `DOCUMENT_VIEWED` with the reason (`X-Access-Reason`) |
| `POST /document-links/{id}/approve` / `reject` | decisions; reject needs a reason code (`OTHER` needs a comment) |
| `GET /document-links/{id}/history` | audit trail of one link |

### Why
Identity documents (Aadhaar, PAN, bank details) need protection beyond a database column: malware screening, encryption with keys that never sit next to the data, per-client review, and a tamper-evident log.

### How
1. **Scan first.** The file goes to ClamAV (INSTREAM); a hit returns 422 and nothing is stored; if the scanner is down the upload fails closed (503).
2. **Type and size.** PDF/JPEG/PNG by magic bytes, 10 MB maximum.
3. **Encrypt.** A fresh AES-256-GCM key per file version; the version id is bound as authenticated data so blobs cannot be swapped. The key is wrapped by **OpenBao transit** (`docs-master`); only the wrapped key is stored.
4. **Store.** Ciphertext in **SeaweedFS** (S3 API, signed requests only); metadata in **PostgreSQL** (`aira_fms`).
5. **Scope.** Staff see their client's links (Admin: whole account). Out-of-scope ids return 404, not 403. A second decision on a link returns 409.
6. **Audit.** Hash-chained table (each row includes the previous hash; update and delete are blocked in the database).
- Changed this round: review filters use bound parameters, view reasons are audited, and the OpenBao token renews itself daily (30-day periodic token).

### Where
- Code: `fms-service/src/main/java/com/aira/fms/…` (`DocumentService`, `OpenBaoClient`, `CryptoService`, `ClamAvClient`, `ObjectStore`, `AuditService`, `FmsController`, `SecurityConfig`); schema `src/main/resources/db/migration/V1__core.sql`.
- Deployment: `deploy/k8s/fms-stack.yaml`, scripts `scripts/vm-*.sh`, test `scripts/fms_e2e.py` (22 checks).
- **Runs on the FMS VM** `195.58.131.168` (Ubuntu 24.04, 4 vCPU, 15 GB): single-node k3s, namespace `aira-fms` with `postgres`, `openbao`, `seaweedfs`, `clamav`, `fms-api`. The jar is in `/opt/fms/fms-service.jar` (hostPath); the previous jar is kept as `.prev`. Firewall allows only 22/80/443. FMS is reachable only through an SSH tunnel (`-L 9191:127.0.0.1:30191`). Access is by key `aira_fms_vm2` (old key retired).

---

## 5. Keycloak (candidate realm `aira-candidates` on `https://hub.airahr.ai/auth`)

| Setting | Value | Why |
|---|---|---|
| Client `candidate-portal` | public, standard flow, PKCE S256; redirect URI and post-logout URI `http://localhost:5173/*`; web origin `http://localhost:5173` | the portal login; **add the production origin** before go-live |
| Mapper `sub` (Subject) on `candidate-portal` | on, access token | the realm had no `basic` scope, so tokens had no `sub` and the hub could not match a candidate |
| Mapper `candidate_id` (user attribute) | on | carries the FMS person id |
| Client `hub-backend` | confidential service account with only `manage-users`, `view-users`, `query-users` | find/create candidate logins; verified: it is refused on the realm's client list (403) |
| Realm email (SMTP) | **not used** | the hub sends invites through the email service; Keycloak's own SMTP is still broken (Azure token setup) |
| Test user | `fms.test.candidate@example.com` | delete before production |

---

## 6. End-to-end test status

- FMS on the VM: **22 of 22** checks pass (`scripts/fms_e2e.py`).
- Hub integration: `CaseServiceIT` (against the real FMS, covers upload, scan refusal, consent, visibility, revision, approval) and `InviteFlowIT` (find-or-create without duplicates, one-time activation, throttle, mail failure) pass.
- Email service: 3 of 3.
- Browser (dev): case creation, candidate sign-in, upload, scan, encrypt, store on the VM, staff watermarked view, reject, resubmit as version 2, approve: **verified**. The activation-link flow with a **real delivered email** is **not yet verified**; it needs the SQL on dev and a readable mailbox.

---

## 7. Roadmap: what is pending

### A. Before production (blocking)
1. **Run SQL on prod**: `001` then `002` (idempotent, only new tables). Verify with the hub start-up log (`SchemaCheck`).
2. **Network path hub ↔ FMS.** Today FMS has no public address (tunnel only) and the hub's dev profile calls it on `localhost:9191`. Production needs a decision: an HTTPS gateway on 443 with a certificate and a firewall allow-list of the hub's outbound IP (plus mTLS or a private link), or moving FMS into the same network as the hub.
3. **Candidate Keycloak for production**: production redirect, post-logout and web-origin URLs; keep the `sub` mapper; password policy (12+ characters), brute-force protection, session timeouts; confirm `hub-backend` roles.
4. **Hub production config**: `FMS_*` values above, `fms.portal-base-url` as `https://…`, `fms.invite-mail.base-url` as `http://aira-email-service.airahr:8085`, consent version, tighter CORS (dev uses `*`).
5. **Secrets hygiene** (some were exposed in chat or sit in plain text in repos; rotate all):
   - FMS VM root password (shared in chat); turn off password SSH login.
   - Azure client secret pasted earlier; Graph client secret and API key in `Aira-Email-Service/src/main/resources/application.yml`; OpenAI key in the hub's `application-dev.properties`; hub dev database password. Move to environment variables or Kubernetes secrets.
   - A new `actor-jwt` secret and `hub-backend` secret for production.
6. **OpenBao**: it is in server mode with **manual unseal**; after any restart the unseal steps must be repeated by hand (`scripts/vm-bootstrap.sh`). Store `/root/openbao-init.json` offline, then remove it from the VM; plan auto-unseal.
7. **Backups**: none today (accepted for the POC). Production needs Postgres dumps and SeaweedFS plus OpenBao snapshots with a tested restore. Losing OpenBao's keys makes every stored file unreadable.
8. **Legal and security review**: DPDP Act, Aadhaar handling rules, retention policy, independent penetration test, before any real candidate data.
9. **Commit what is only staged or local**: the email service test file; the hub, frontend and FMS changes of 20 Dec (check with `git status` in each repo).

### B. Features still to build
- Server-side **e-signature** (typed or drawn with evidence) for the Offer letter and NDA.
- **Vault reuse** (a candidate reuses an approved document for another client), **cross-client access requests and grants** (`GET /grants`, owning client's admin approves, 24 h default, 7 days maximum), the hierarchy tree endpoint.
- **Delete and restore** of vault documents, retention and deletion-notice jobs, consent withdrawal server-side, account settings (retention days, quota, file size), role-management endpoints.
- Cases linked to a real **client** in the form (today a company-name match, else "General"); templates and kits stored in the database (still browser-only).
- Teammate's vault, grants and consent-withdrawal screens need these endpoints.
- Branded **login page** (Keycloak theme), scheduled reminders, bounce handling, candidate download of their own files, asynchronous scan states.
- Operations: dashboards and alerts (scanner down, mail failures, token renewal), log shipping, load test.

### C. Known limitations today
- The reject reason in the review queue is free text (reason codes exist in the API).
- The email service is reachable only inside its cluster.
- The first full-delivery test of the invite email is outstanding.

---

## 8. Production deployment runbook

Order matters; each step can be checked before the next.

**0. Prepare**
- Merge to the release branches: Aira-Email-Service `main` (done), Aira-FMS `main`, Aira-Hub-Backend, Aira-Hub-Frontend. Tag the release in each.
- Rotate the secrets in section 7A.5 and put the new values in the production secret store.

**1. Database (hub production DB)** in a maintenance window:
```
psql -d <hub db> -f docs/hub-db/001_onboarding_fms.sql
psql -d <hub db> -f docs/hub-db/002_candidate_activation_and_consent.sql
```
Check: `select to_regclass('candidate_activation'), to_regclass('onboarding_case');` returns both names. Rollback is the commented `DROP TABLE` lines at the end of each script (this deletes case data).

**2. Keycloak (`aira-candidates`)**: add production redirect, post-logout and web-origin URLs to `candidate-portal`; confirm the `sub` mapper, password policy and `hub-backend` roles. Test with one user.

**3. FMS service**
- Build and publish an image to the internal registry (`150.241.244.15:8888/airahr/…`) from `fms-service` (today the jar is copied to `/opt/fms` and the pod restarted: `kubectl -n aira-fms rollout restart deploy/fms-api`). Use an image tag per commit, as the email service does.
- Secrets in `aira-fms`: `fms-postgres`, `fms-seaweed-*`, `fms-app-env` (database password, S3 keys, OpenBao app token, `FMS_ACTOR_JWT_SECRET`). Unseal OpenBao and confirm the transit key `docs-master` exists.
- Smoke test: `FMS_BASE=<url> python3 scripts/fms_e2e.py <secret-file>` must print `ALL PASSED`.
- Expose FMS to the hub as decided in 7A.2, with TLS.

**4. Email service**: already deployed (image `17-cce645d…`); confirm the endpoint returns `401` without a key, and send one real invite.

**5. Hub backend**
- Deploy through the normal pipeline with the environment variables from section 2 and the two secret files (or env values) mounted.
- Check the start-up log has **no** `ONBOARDING SETUP INCOMPLETE` line, and that `GET /api/v1/lifecycle/invites/x` returns 404 `invite_not_found`, `GET /api/v1/onboarding/cases` without a token returns **401** (never 500, never 200).

**6. Frontend**: build with `VITE_BACKEND_URL` and `VITE_CANDIDATE_KEYCLOAK_URL`; deploy; confirm `/activate/<token>` and `/candidate-portal` load over https.

**7. Go-live smoke test** (use a mailbox you control, synthetic documents only):
1. Staff creates a case, then the invite email arrives and the link opens `/activate/…`.
2. Set a password, sign in, accept consent, upload a PDF.
3. Staff sees it in the review queue, opens it in the viewer, rejects, the candidate resubmits (version 2), staff approves.
4. In FMS check the audit rows (`DOCUMENT_UPLOADED`, `DOCUMENT_VIEWED` with the reason, `DOCUMENT_REJECTED`, `DOCUMENT_APPROVED`).
5. Re-open the same invite: a used activation link must say it was already used; a second case for the same email must not create a second Keycloak user.

**8. Rollback**
- Frontend and hub: redeploy the previous image tag. The new tables are additive and can stay.
- FMS: `mv /opt/fms/fms-service.jar.prev /opt/fms/fms-service.jar` and restart (or the previous image tag).
- Email service: redeploy the previous tag; the hub then marks invites `FAILED` and staff can resend later.
- Database: only drop the new tables if the feature is abandoned.

**9. After go-live**: monitor mail failures, scanner availability and OpenBao seal status; confirm backups run; schedule the secret rotation.
