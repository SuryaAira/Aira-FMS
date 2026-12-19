# AIRA HR Candidate Documents: Tenancy and Access Model

Status: draft for review · Date: 17 December 2026 · Source: hand-drawn hierarchy diagram and the answers recorded in section 2. Supersedes the single-tenant assumptions in `seaweedfs-poc-vm-plan.md` (object key convention) and the role list in the earlier proposal drafts.

## 1. Hierarchy

```
FMS (platform)
 ├─ Account A1  ── account admins, account users
 │    └─ Client C1  ── client admins, recruiters
 │         └─ cases for candidates Can1, Can2, Can3
 ├─ Account A2  ── ...
 └─ ...

Candidate vault (one login per candidate, spans all accounts and clients)
 └─ documents  ──linked, with consent──▶  cases of many clients
```

- An **account** is the top-level tenant boundary. An account never sees another account's data.
- A **client** belongs to one account. Its data is visible to its own client admins and recruiters, and to the account's admins and users.
- A **candidate** has one global identity. The candidate owns their documents in a personal vault, and clients only see what the candidate attaches to a case.

## 2. Decisions recorded

| # | Question | Decision |
|---|---|---|
| 1 | Can one candidate belong to more than one account? | Yes. One candidate login and one document vault span all accounts |
| 2 | Reused document: how is it reviewed by the second client? | The second client reviews it again. Approval is per client and does not carry over |
| 3 | Who approves one client's request to see another client's candidate data? | The owning client's admin only |
| 4 | What can an account user do? | View only, across all data in the account |
| 5 | Candidate withdraws consent for a client | The client loses access to new views. Documents the client already approved stay with that client, held as a separate copy under the client's own retention rules |
| 6 | A client's case or link is deleted | Only the link is deleted. The candidate's vault documents stay, because the candidate may be linked to other clients |
| 7 | Candidate has no client linked at all | The candidate receives a notice that their documents will be deleted on a date. The waiting period is set by the account admin |

Assumptions (from the sketch and the discussion). The first three were confirmed on 17 December 2026. The consent-withdrawal and case-deletion rules were replaced by decisions 5 to 7 above. The assumptions below were also confirmed on 17 December 2026:
- "P" (person in charge) in the diagram is the **client admin** assigned by an account admin.
- **Platform operators** manage accounts and settings and cannot read document content.
- Cross-client requests are between clients **in the same account**. Requests between different accounts are out of POC scope.
- **Confirmed on 17 December 2026:** a candidate can be linked to clients in several accounts, so several account admins may set a deletion period. The period of the **account whose link ended last** applies, with a default of 90 days if that account has not set one.
- A client-held copy of an approved document is made at the moment consent is withdrawn (or when the vault document is deleted), not at approval time, so the POC storage is not doubled for every approval.

## 3. Roles

| Role | Scope | Count | Permissions |
|---|---|---|---|
| Platform operator | FMS | Few | Manage accounts, system settings. No document content access |
| Account admin | Account | No limit | View all account data; create client admins and assign roles; manage clients; review; share; revoke |
| Account user | Account | No limit | View all account data. No edits, approvals or sharing |
| Client admin | Client | No limit, assigned by an account admin | View and manage own client data; approve or refuse cross-client requests for own client's data; manage recruiters |
| Recruiter | Client | Many | View and manage cases and candidates of own client; review documents |
| Candidate | Own data | One per person | Manage own vault, forms, signatures and consents; see only own data |

Roles are assigned by an account admin (for client admins and recruiters) or by the platform operator (for account admins).

## 4. Authorization model

Evaluated in this order on every request. The decision is deny by default.

1. **Authenticate.** Staff sign in through the staff realm. Candidates sign in through the candidate realm.
2. **Resolve scope.** From the token only: `account_id`, `client_id`, role, `candidate_id`. Never from the request body or URL.
3. **RBAC.** Does the role include the permission (view, upload, review, share, revoke, delete, manage roles)?
4. **ABAC.** Do the attributes allow it:
   - account matches the data's account
   - client matches the case's client, or an approved cross-client grant exists
   - candidate consent link exists for this client and is active
   - document sensitivity (identity documents need an access reason)
   - grant and share windows are valid right now
5. **Decide and audit.** Allow or deny, and write an audit event with the reason.

Example: a recruiter in Client C1 views Candidate Can1's PAN card only if (a) it is attached to a case in C1, (b) the candidate's consent for C1 is active, and (c) a reason is supplied.

## 5. Data model (PostgreSQL)

| Table | Purpose | Key fields |
|---|---|---|
| `account` | Top-level tenant | id, name, status |
| `client` | Client under an account | id, account_id, name, status |
| `staff_user` | Staff identity link to Keycloak | id, keycloak_id, account_id, client_id (null for account-level), role |
| `candidate` | Global candidate identity | id, keycloak_id, email, name, created_at |
| `vault_document` | A logical document owned by the candidate | id, candidate_id, type, sensitivity, current_version_id |
| `vault_document_version` | Each uploaded version (never overwritten) | id, document_id, object_key, sha256, size, mime, wrapped_dek, uploaded_at |
| `case` | A lifecycle case for one candidate at one client | id, account_id, client_id, candidate_id, process, status |
| `case_document_link` | Attaches a vault document version to a case | id, case_id, document_version_id, consent_id, status, revoked_at |
| `consent` | Candidate's consent for a client to see a document | id, candidate_id, client_id, scope, granted_at, withdrawn_at, policy_version |
| `review_event` | Decision per link | id, link_id, reviewer_id, decision, reason, decided_at |
| `cross_client_grant` | Client A's approved access to Client B's candidate data | id, requester_client_id, owner_client_id, candidate_id, scope, starts_at, ends_at, approved_by, revoked_at |
| `cross_client_request` | The request before approval | id, requester_user_id, owner_client_id, candidate_id, scope, reason, status |
| `client_held_document` | Copy of an approved document kept by a client after consent is withdrawn | id, client_id, case_id, candidate_id, source_version_id, object_key, sha256, wrapped_dek, approved_at, retain_until |
| `account_setting` | Per-account policy values | account_id, key, value (includes `vault_deletion_days`) |
| `retention_notice` | Notice sent to a candidate with no client link | id, candidate_id, sent_at, delete_on, status (pending, cancelled, completed), account_id_used |
| `audit_event` | Append-only, hash-chained | id, account_id, client_id, actor, action, target, ip, reason, created_at, prev_hash, hash |

Notes:
- `account_id` and `client_id` appear on every staff-visible row so row-level checks are simple.
- The wrapped data key stays in `wrapped_dek` in PostgreSQL. The file in storage holds only ciphertext.
- Row-level security in PostgreSQL is an extra safety net, but the application remains the primary enforcement point.

## 6. Storage and keys

- Object key convention (replaces `docs/{orgId}/{candidateId}/{documentId}` in the storage plan): `vault/{candidate_id}/{document_id}/{version_id}` and `quarantine/{upload_id}`. All segments are internal UUIDs.
- One stored object per document version. Many cases may link to it.
- Client-held copies (after consent withdrawal) use `client/{client_id}/{candidate_id}/{document_id}/{version_id}`. They are separate objects with their own wrapped keys and follow the client's retention rules, not the vault's.
- Per-file data keys (AES-256-GCM) are wrapped by the OpenBao transit key. The wrapped key is stored in `vault_document_version.wrapped_dek`.
- Per-candidate erasure removes the objects, the wrapped keys and the links. Review decisions and audit entries stay as records of what happened.

## 7. Flows

**Candidate attaches an existing document to a new client's case**
1. Candidate signs in and sees the client's requirements.
2. Candidate picks an existing vault document for a requirement.
3. The hub records a `consent` for that client and creates a `case_document_link`.
4. The client's recruiter sees the document in the review queue and reviews it separately.

**Cross-client request**
1. A recruiter or client admin at Client A requests access to a candidate's data held by Client B, with a reason.
2. Client B's admin sees the request, and approves or refuses it.
3. On approval a `cross_client_grant` is created with a scope and an end time (default 24 hours, maximum 7 days, proposed).
4. Access is checked on every request. It stops at the end time or on revocation.
5. Request, approval, every view and expiry are written to the audit trail.

**Candidate withdraws consent for a client**
1. Candidate withdraws consent for Client C in the portal.
2. In one transaction, the hub copies every document Client C has already approved into client-held objects (`client_held_document`), then ends Client C's access to the vault documents.
3. Documents not yet reviewed are no longer visible to Client C.
4. The copies follow Client C's own retention rules. The withdrawal, the copy and the end of access are audited.

**Link or case deleted**
1. Deleting a case or link removes only that client's link. The vault documents stay, because other clients may be linked.
2. If the deleted link was the candidate's last, the retention flow below starts.

**Candidate has no client linked**
1. The hub detects that the candidate has no active link to any client.
2. It sends the candidate a notice (email and portal) that their documents will be deleted on a stated date. The waiting period is the `vault_deletion_days` setting of the account whose link ended last (default 90 days).
3. If the candidate is linked to a client before the date, the notice is cancelled. The candidate can also delete or download documents earlier.
4. On the date, the hub deletes the vault objects and their wrapped keys. Client-held copies are not touched, because they follow the clients' retention rules. The deletion is audited.

## 8. Changes to the POC design

| Area | Change |
|---|---|
| Keycloak | Existing server reused. The staff realm is not changed: the hub looks up `account_id`, `client_id` and role in its database by username. One new candidate realm spans all accounts (see `identity-keycloak-decision.md`) |
| Hub APIs | Add account and client scope on every route. Add vault and attachment endpoints. Add request and grant endpoints |
| Frontend | Existing Lifecycle Hub screens stay. Add a candidate vault page and a cross-client request screen. Existing case screens continue to work per client |
| Storage plan | New object key convention (section 6). Keys, quotas and the 90% upload refusal still apply per vault |
| Quotas | Per-candidate quota applies to the vault, not per client, so reuse does not multiply storage |
| Tests | Hierarchy isolation, vault reuse, cross-client grant, consent withdrawal (see section 9) |

## 9. Acceptance tests for this model

| ID | Test | Pass condition |
|---|---|---|
| H1 | Client admin opens another client's candidate | Refused; attempt audited |
| H2 | Account admin opens any client's candidate in the same account | Allowed; view audited |
| H3 | Account user tries to edit, approve or share | Refused |
| H4 | User from Account B requests Account A's candidate data | Not found; attempt audited |
| H5 | Recruiter opens a candidate in their own client | Allowed; reason recorded for identity documents |
| V1 | Candidate attaches one document to two clients | One stored object; two links; two separate reviews |
| V2 | Client A approves; Client B opens the same document | Client B sees its own status, not Client A's approval |
| V3 | Candidate withdraws consent for Client B | Client B loses access immediately; review record stays |
| X1 | Client A requests Client B's candidate data | Visible only after Client B's admin approves |
| X2 | Open the data after the grant ends | Refused |
| X3 | Revoke a grant during an active window | Refused immediately |
| W1 | Candidate withdraws consent for a client with approved and unreviewed documents | Approved documents copied to client-held objects; unreviewed documents no longer visible to that client; audited |
| W2 | Delete a client's link or case | Link removed; vault documents unchanged; other clients still see theirs |
| R1 | Remove the candidate's last client link | Notice sent with a deletion date from the account's `vault_deletion_days` |
| R2 | Link the candidate to a client before the date | Notice cancelled; documents stay |
| R3 | Reach the deletion date with no link | Vault objects and wrapped keys deleted; client-held copies untouched; audited |

## 10. Risks specific to this model

| Risk | Mitigation |
|---|---|
| A candidate spanning accounts crosses the account boundary by design | Candidate owns the vault; accounts see only linked documents; consent recorded per client; audit shows each link |
| Retention conflicts between clients | Retention applies to links and case data; vault documents follow candidate-level rules. Needs a documented policy before real data |
| Account admins see everything in their account | Reason and audit for identity documents; alerts for bulk viewing |
| Consent text and withdrawal flow may be legally required | Legal review before real candidate data |
| Client-held copies add storage and a second retention clock | Copies are made only on withdrawal; they follow the client's rules; quotas and the 90% upload refusal apply to them |
| Deletion period for a candidate in several accounts is ambiguous | Rule confirmed: the account whose link ended last, default 90 days |
| More complex authorization increases bug risk | Central policy module, deny by default, the test set in section 9, and automated tests in CI |
