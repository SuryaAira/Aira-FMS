-- AIRA Hub: candidate account activation links + recorded consent.
-- Run on DEV first, verify, then PROD, BEFORE starting a hub build that has CandidateInviteService.
-- Only creates new tables; existing hub tables are not touched. Safe to re-run.
-- Depends on 001_onboarding_fms.sql (candidate_identity, onboarding_case).

BEGIN;

-- One-time "set your password" links. Only a SHA-256 of the token is stored; the token itself exists only in the email.
CREATE TABLE IF NOT EXISTS candidate_activation (
    id                    bigserial   PRIMARY KEY,
    candidate_identity_id bigint      NOT NULL REFERENCES candidate_identity(id),
    case_id               text        REFERENCES onboarding_case(id) ON DELETE SET NULL,
    token_hash            text        NOT NULL UNIQUE,
    expires_at            timestamptz NOT NULL,
    used_at               timestamptz,
    revoked_at            timestamptz,
    created_at            timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS candidate_activation_identity_idx ON candidate_activation (candidate_identity_id);

-- Document-processing consent, per person and consent version (what the portal's consent dialog records).
CREATE TABLE IF NOT EXISTS candidate_consent (
    id                    bigserial   PRIMARY KEY,
    candidate_identity_id bigint      NOT NULL REFERENCES candidate_identity(id),
    consent_version       text        NOT NULL,
    accepted_at           timestamptz NOT NULL DEFAULT now(),
    withdrawn_at          timestamptz,
    ip_address            text,
    user_agent            text,
    UNIQUE (candidate_identity_id, consent_version)
);

COMMIT;

-- Rollback (deletes activation links and consent records):
-- DROP TABLE candidate_consent; DROP TABLE candidate_activation;
