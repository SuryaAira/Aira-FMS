# Approval hierarchy and API contract (for the frontend team)

Status: **proposed contract, not built yet** · Date: 18 December 2026 · Builds on `tenancy-and-access-model.md` (roles, scope rules, consent rules). Everything here is what the backend will implement; the frontend team should confirm field names before we freeze them. Synthetic data only.

## 1. The hierarchy tree and who may approve or reject at each level

```
FMS (platform)                      Platform operator: manages accounts. Cannot read document content.
 └─ Account A1                      Account admin: everything in the account.
     │                               Account user: view only.
     ├─ Client C1                   Client admin: approves/rejects for C1, decides cross-client requests for C1's data.
     │   │                           Recruiter: reviews (approves/rejects) documents in C1.
     │   └─ Case (candidate Can1 @ C1)
     │       └─ Document link ── review: PENDING_REVIEW ─▶ APPROVED | REJECTED     (decided per client)
     └─ Client C2
         └─ Case (candidate Can1 @ C2)       <- same candidate, separate review, separate decision

Candidate Can1 (one login, spans accounts)
 └─ Vault document ── linked, with consent, to cases of many clients
```

Two kinds of approve/reject exist. They are different screens and different people.

| # | Decision | Who decides | Who asks | Scope |
|---|---|---|---|---|
| 1 | **Document review**: approve or reject a candidate's document for a case | Recruiter or client admin of that client. Account admin may also decide. Account user cannot | The candidate uploads or attaches the document | One document link, one client. Approval does not carry over to another client |
| 2 | **Cross-client access request**: allow Client A to see Client B's candidate data | **Admin of the owning client (Client B) only** | Recruiter or client admin of Client A | One candidate, one scope, a time window |

Rules the frontend can rely on:
- The backend decides what the user may do. Every node returned by the API carries an `actions` list. The UI shows a button only if the action is in that list and never works out permissions itself.
- Account B users never see Account A data. The API answers 404 (not 403) for data outside the caller's scope.

## 2. Document review: states and transitions

```
 upload ─▶ SCANNING ─▶ PENDING_REVIEW ─▶ APPROVED
              │              │
              │              └────────▶ REJECTED ─▶ (candidate uploads a new version) ─▶ PENDING_REVIEW
              └─▶ SCAN_FAILED (virus found or scanner down; candidate sees "try again")

 consent withdrawn by the candidate:  APPROVED stays approved (client keeps its own copy)
                                      PENDING_REVIEW disappears from that client's queue
```

- Only `PENDING_REVIEW` can be approved or rejected. Anything else returns `409 invalid_state`.
- **Reject needs a reason code** and, for `OTHER`, a comment. Codes: `UNREADABLE`, `WRONG_DOCUMENT`, `EXPIRED`, `NAME_MISMATCH`, `INCOMPLETE`, `OTHER`. The candidate sees the code and comment in the portal.
- **Approve needs nothing** but may carry an optional note.
- Two reviewers acting at once: the second gets `409 already_decided`. Show the current state and refresh.
- Opening an identity document (PAN, Aadhaar) needs an access reason in the view request. The viewer is watermarked.

## 3. Cross-client request: states and transitions

```
 request ─▶ PENDING ─▶ APPROVED ─▶ grant ACTIVE ─▶ EXPIRED (time ran out)
               │                         └───────▶ REVOKED (owning admin revoked)
               ├──────▶ REJECTED (owning admin refused, reason optional)
               └──────▶ CANCELLED (requester withdrew)
```

- Approver: admin of the **owning** client. Requester and approver can never be the same client.
- Grant window: default 24 h, maximum 7 days (proposed). The owning admin may shorten it when approving.
- After expiry or revocation the data endpoints answer 404.

## 4. Endpoints (proposed)

Base path: `/api/fms/v1` on the hub. Staff use the staff token. Candidates use the candidate-realm token. All bodies are JSON unless noted. Errors: `{ "error": "<code>", "message": "..." }`.

### 4.1 The tree (what the staff UI renders)

`GET /tree` returns only what the caller may see. Lazy loading: add `?expand=client:{id}` or `?expand=case:{id}` to open a branch.

```json
{
  "role": "CLIENT_ADMIN",
  "nodes": [
    {
      "type": "ACCOUNT", "id": "a1", "name": "Account A1",
      "actions": [],
      "children": [
        {
          "type": "CLIENT", "id": "c1", "name": "Client C1",
          "counts": { "pendingReview": 4, "pendingRequests": 1 },
          "actions": ["VIEW"],
          "children": [
            {
              "type": "CASE", "id": "case9", "candidate": { "id": "can1", "name": "Test Candidate" },
              "status": "IN_PROGRESS", "actions": ["VIEW"],
              "children": [
                {
                  "type": "DOCUMENT_LINK", "id": "lnk77", "docType": "PAN", "sensitivity": "HIGH",
                  "status": "PENDING_REVIEW", "version": 2, "uploadedAt": "2026-12-18T09:30:00Z",
                  "actions": ["VIEW_WITH_REASON", "APPROVE", "REJECT"]
                }
              ]
            }
          ]
        }
      ]
    }
  ]
}
```

The `actions` vocabulary: `VIEW`, `VIEW_WITH_REASON`, `APPROVE`, `REJECT`, `REQUEST_ACCESS`, `DECIDE_REQUEST`, `REVOKE_GRANT`, `MANAGE_ROLES`. An account user receives `VIEW` only.

### 4.2 Document review

| Call | Who | Body | Result |
|---|---|---|---|
| `GET /review-queue?clientId=c1&status=PENDING_REVIEW&page=0` | Recruiter, client admin, account admin | none | Page of document links with candidate, type, version, age |
| `POST /document-links/{id}/view` | same | `{ "reason": "Identity check" }` | `{ "url": "<short-lived streaming URL>", "expiresAt": "...", "watermark": "..." }` |
| `POST /document-links/{id}/approve` | same | `{ "note": "optional" }` | `{ "id", "status": "APPROVED", "decidedBy", "decidedAt" }` |
| `POST /document-links/{id}/reject` | same | `{ "reasonCode": "UNREADABLE", "comment": "Photo is blurred" }` | `{ "id", "status": "REJECTED", ... }` |
| `GET /document-links/{id}/history` | same | none | Review events in order, each with actor, decision, reason, time |

Errors: `403 forbidden_action` (role cannot do this), `404` (outside scope), `409 invalid_state`, `409 already_decided`, `422 reason_required`.

### 4.3 Cross-client requests

| Call | Who | Body | Result |
|---|---|---|---|
| `POST /access-requests` | Recruiter, client admin of the requesting client | `{ "ownerClientId": "c2", "candidateId": "can1", "scope": ["PAN","AADHAAR_MASKED"], "reason": "Duplicate check" }` | `{ "id", "status": "PENDING" }` |
| `GET /access-requests?direction=incoming\|outgoing&status=PENDING` | Client admin (incoming = decide, outgoing = track) | none | Page of requests |
| `POST /access-requests/{id}/approve` | Admin of the owning client only | `{ "durationHours": 24 }` | `{ "id", "status": "APPROVED", "grant": { "id", "startsAt", "endsAt" } }` |
| `POST /access-requests/{id}/reject` | Admin of the owning client only | `{ "comment": "optional" }` | `{ "id", "status": "REJECTED" }` |
| `POST /access-requests/{id}/cancel` | The requester | none | `{ "status": "CANCELLED" }` |
| `POST /grants/{id}/revoke` | Admin of the owning client only | none | `{ "status": "REVOKED" }` |

Errors: `403 forbidden_action`, `404`, `409 invalid_state`, `422 duration_too_long`.

### 4.4 Candidate side (candidate token)

| Call | Purpose |
|---|---|
| `GET /me/tasks` | Requirements per client, each with the review status of the candidate's document |
| `GET /me/vault` | Vault documents and versions, with which clients each is linked to |
| `POST /me/documents` (multipart) | Upload. Returns `201` with status `SCANNING`. Poll `GET /me/documents/{id}` for `PENDING_REVIEW` or `SCAN_FAILED` |
| `POST /me/tasks/{taskId}/attach` | `{ "documentId": "d5" }` attach an existing vault document to a client's requirement. Records consent |
| `POST /me/consents/{clientId}/withdraw` | Withdraw consent for a client |
| `GET /me/notices` | Deletion notices (candidate with no client linked) |

The candidate sees the rejection reason code and comment on the document, and a reupload button when status is `REJECTED`.

## 5. What the backend enforces (the frontend does not need to)

1. Scope comes from the token only. Ids in the URL are checked against it.
2. Role, then attributes (account, client, active consent, grant window, sensitivity, reason). Deny by default.
3. Every decision and every identity-document view is written to an append-only, hash-chained audit trail with actor, reason and time.
4. Rejection and approval are idempotent-safe: a second decision on the same link is refused.

## 6. Open points for the frontend team to confirm

- Paging format (`page`, `size`) and sort keys on the queues.
- Whether the tree should be one call or lazy per branch. The contract above supports both.
- Polling (every 3 s while `SCANNING`) versus server push for scan results.
- Wording of the rejection reason codes shown to candidates.

## 7. Build status

Nothing in section 4 exists yet. The FMS service that implements it is the next build step. The hub forwards these calls to it. Until then the frontend can build against this contract with mock data.
