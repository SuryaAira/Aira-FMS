-- AIRA Hub: onboarding/offboarding cases + FMS linkage.
-- Run on DEV first, verify, then PROD. Only creates new tables; nothing existing is altered.
-- Safe to re-run (IF NOT EXISTS). Requires PostgreSQL 13+ (gen_random_uuid).
-- Run this BEFORE starting the hub build that contains the com.dashboard.demo.fms package.

BEGIN;

-- One row per person (by email). fms_person_id is the id the document vault (FMS) knows the person by.
-- It is global across accounts and clients, unlike candidates.id which is per account.
CREATE TABLE IF NOT EXISTS candidate_identity (
    id            bigserial   PRIMARY KEY,
    email         text        NOT NULL,
    keycloak_sub  text,
    fms_person_id uuid        NOT NULL DEFAULT gen_random_uuid(),
    created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS candidate_identity_email_uq ON candidate_identity (lower(email));
CREATE UNIQUE INDEX IF NOT EXISTS candidate_identity_sub_uq   ON candidate_identity (keycloak_sub) WHERE keycloak_sub IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS candidate_identity_fms_uq   ON candidate_identity (fms_person_id);

-- A case is one onboarding/offboarding/custom process for one person at one client.
-- payload keeps the case as the UI shows it (documents, history, template snapshot) without file contents.
-- token is the invite link id: 128-bit random, identifies the case only. It is not a login.
CREATE TABLE IF NOT EXISTS onboarding_case (
    id                    text        PRIMARY KEY,
    token                 text        NOT NULL UNIQUE,
    account_id            bigint      NOT NULL,
    client_id             text        NOT NULL,        -- hub clients.id as text; "ACC<account>-GENERAL" when the case names no client
    owner_user_id         bigint      NOT NULL,        -- users.id of the staff member who owns the case
    candidate_identity_id bigint      NOT NULL REFERENCES candidate_identity(id),
    flow_type             text        NOT NULL,
    status                text        NOT NULL,
    payload               jsonb       NOT NULL,
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS onboarding_case_account_idx   ON onboarding_case (account_id);
CREATE INDEX IF NOT EXISTS onboarding_case_owner_idx     ON onboarding_case (owner_user_id);
CREATE INDEX IF NOT EXISTS onboarding_case_candidate_idx ON onboarding_case (candidate_identity_id);

-- Per-document state. The authoritative status lives here, tied to the FMS document and link.
CREATE TABLE IF NOT EXISTS onboarding_case_document (
    case_id         text        NOT NULL REFERENCES onboarding_case(id) ON DELETE CASCADE,
    doc_id          text        NOT NULL,
    status          text        NOT NULL DEFAULT 'PENDING',   -- PENDING | SUBMITTED | APPROVED | REVISION_REQUESTED
    fms_document_id uuid,
    fms_link_id     uuid,
    file_name       text,
    reviewer_note   text,
    reviewed_by     text,
    reviewed_at     timestamptz,
    submitted_at    timestamptz,
    PRIMARY KEY (case_id, doc_id)
);

COMMIT;

-- Rollback (only if you need to undo; this deletes the case data):
-- DROP TABLE onboarding_case_document; DROP TABLE onboarding_case; DROP TABLE candidate_identity;
