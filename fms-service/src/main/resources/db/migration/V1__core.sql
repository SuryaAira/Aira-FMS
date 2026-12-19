-- Opaque ids (candidate, client, account) come from the hub; this service never joins to hub tables.
CREATE TABLE document (
    id           uuid PRIMARY KEY,
    candidate_id text NOT NULL,
    doc_type     text NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX document_candidate_idx ON document (candidate_id);

CREATE TABLE document_version (
    id            uuid PRIMARY KEY,
    document_id   uuid NOT NULL REFERENCES document(id),
    version_no    int  NOT NULL,
    object_key    text NOT NULL,
    wrapped_dek   text NOT NULL,          -- DEK wrapped by OpenBao transit (never the plaintext key)
    size_bytes    bigint NOT NULL,        -- plaintext size
    sha256        text NOT NULL,          -- of the plaintext, for integrity and duplicate checks
    content_type  text NOT NULL,
    original_name text NOT NULL,
    created_at    timestamptz NOT NULL DEFAULT now(),
    UNIQUE (document_id, version_no)
);

-- One row per (version, client): each client reviews separately.
CREATE TABLE document_link (
    id                 uuid PRIMARY KEY,
    document_id        uuid NOT NULL REFERENCES document(id),
    version_id         uuid NOT NULL REFERENCES document_version(id),
    account_id         text NOT NULL,
    client_id          text NOT NULL,
    status             text NOT NULL CHECK (status IN ('PENDING_REVIEW','APPROVED','REJECTED')),
    reject_reason_code text,
    reject_comment     text,
    decided_by         text,
    decided_at         timestamptz,
    created_at         timestamptz NOT NULL DEFAULT now(),
    UNIQUE (version_id, client_id)
);
CREATE INDEX document_link_client_idx ON document_link (client_id, status);

-- Append-only, hash-chained audit trail.
CREATE TABLE audit_log (
    id          bigserial PRIMARY KEY,
    ts          timestamptz NOT NULL DEFAULT now(),
    actor_sub   text NOT NULL,
    actor_type  text NOT NULL,
    action      text NOT NULL,
    target_type text NOT NULL,
    target_id   text NOT NULL,
    detail      text,
    prev_hash   text NOT NULL,
    hash        text NOT NULL
);
CREATE RULE audit_log_no_update AS ON UPDATE TO audit_log DO INSTEAD NOTHING;
CREATE RULE audit_log_no_delete AS ON DELETE TO audit_log DO INSTEAD NOTHING;
