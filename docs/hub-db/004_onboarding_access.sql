-- Client membership and cross-client document access. Run once on the hub database after 001 to 003. Safe to run again.
--
-- onboarding_client_member        which Managers and Leads are the client admin of which client. A client admin, and everyone
--                                 who reports up to them, can see and review all onboarding at that client, in addition to
--                                 the reporting-line rule. Only an Admin maintains it.
-- onboarding_client_member_event  append-only trail of who was made or removed as client admin, by whom, and when.
-- onboarding_access_request       a staff member outside the client asks a Manager or Lead of that client for time-limited,
--                                 read-only access to named documents. The request's status is the grant (APPROVED until expires_at).
-- onboarding_access_event         append-only trail: who requested, approved, denied, revoked and viewed, with the address.
--
-- Requests are never deleted, and they are not tied to the case by a foreign key, so the trail survives the case being
-- deleted. The candidate and job names are copied into the request for the same reason.

BEGIN;

CREATE TABLE IF NOT EXISTS onboarding_client_member (
    account_id  bigint      NOT NULL,
    client_id   text        NOT NULL,                       -- hub clients.id as text
    user_id     bigint      NOT NULL,                       -- hub users.id of the Manager or Lead who is client admin
    added_by    bigint      NOT NULL,
    added_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (client_id, user_id)
);

CREATE INDEX IF NOT EXISTS onboarding_client_member_user_idx ON onboarding_client_member (user_id, account_id);

CREATE TABLE IF NOT EXISTS onboarding_client_member_event (
    id         bigserial   PRIMARY KEY,
    account_id bigint      NOT NULL,
    client_id  text        NOT NULL,
    user_id    bigint      NOT NULL,
    action     text        NOT NULL CHECK (action IN ('ADDED', 'REMOVED')),
    by_user_id bigint      NOT NULL,
    at         timestamptz NOT NULL DEFAULT now(),
    ip         text
);

CREATE INDEX IF NOT EXISTS onboarding_client_member_event_idx ON onboarding_client_member_event (account_id, client_id, at);

CREATE TABLE IF NOT EXISTS onboarding_access_request (
    id                text        PRIMARY KEY,
    account_id        bigint      NOT NULL,
    case_id           text        NOT NULL,
    client_id         text        NOT NULL,
    client_name       text        NOT NULL DEFAULT '',
    candidate_name    text        NOT NULL DEFAULT '',
    job_title         text        NOT NULL DEFAULT '',
    flow_type         text        NOT NULL DEFAULT 'onboarding',
    requester_user_id bigint      NOT NULL,
    approver_user_id  bigint      NOT NULL,
    docs              jsonb       NOT NULL,                       -- [{"id": "...", "name": "..."}] asked for
    reason            text        NOT NULL,
    hours_requested   integer     NOT NULL CHECK (hours_requested BETWEEN 1 AND 168),
    status            text        NOT NULL DEFAULT 'PENDING'
                      CHECK (status IN ('PENDING', 'APPROVED', 'DENIED', 'CANCELLED', 'REVOKED', 'EXPIRED')),
    decided_by        bigint,
    decided_at        timestamptz,
    decision_note     text,
    granted_hours     integer     CHECK (granted_hours IS NULL OR granted_hours BETWEEN 1 AND 168),
    granted_docs      jsonb,                                       -- the part of docs the approver allowed
    expires_at        timestamptz,
    created_at        timestamptz NOT NULL DEFAULT now(),
    CHECK (status <> 'APPROVED' OR (expires_at IS NOT NULL AND granted_docs IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS onboarding_access_requester_idx ON onboarding_access_request (requester_user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS onboarding_access_approver_idx  ON onboarding_access_request (approver_user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS onboarding_access_account_idx   ON onboarding_access_request (account_id, status);

-- One open request (waiting or approved) per person and case. Stale approvals are marked EXPIRED before a new one is made.
CREATE UNIQUE INDEX IF NOT EXISTS onboarding_access_open_uq
    ON onboarding_access_request (requester_user_id, case_id) WHERE status IN ('PENDING', 'APPROVED');

CREATE TABLE IF NOT EXISTS onboarding_access_event (
    id            bigserial   PRIMARY KEY,
    request_id    text        NOT NULL REFERENCES onboarding_access_request(id),
    at            timestamptz NOT NULL DEFAULT now(),
    actor_user_id bigint      NOT NULL,
    action        text        NOT NULL CHECK (action IN ('REQUESTED', 'APPROVED', 'DENIED', 'CANCELLED', 'REVOKED', 'VIEWED')),
    detail        text,
    ip            text
);

CREATE INDEX IF NOT EXISTS onboarding_access_event_request_idx ON onboarding_access_event (request_id, at);

COMMIT;

-- Rollback (deletes every request and the audit trail):
-- DROP TABLE onboarding_access_event; DROP TABLE onboarding_access_request;
-- DROP TABLE onboarding_client_member_event; DROP TABLE onboarding_client_member;
