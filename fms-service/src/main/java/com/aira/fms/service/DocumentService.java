package com.aira.fms.service;

import com.aira.fms.config.FmsProperties;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.*;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.server.ResponseStatusException;

@Service
public class DocumentService {
    static final Set<String> REASONS = Set.of("UNREADABLE", "WRONG_DOCUMENT", "EXPIRED", "NAME_MISMATCH", "INCOMPLETE", "OTHER");
    static final Set<String> DOC_TYPES = Set.of("AADHAAR", "PAN", "PASSPORT", "EDUCATION", "EXPERIENCE", "PHOTO", "OTHER");

    private final JdbcTemplate jdbc;
    private final ClamAvClient clam;
    private final OpenBaoClient bao;
    private final CryptoService crypto;
    private final ObjectStore store;
    private final AuditService audit;
    private final long maxBytes;

    public DocumentService(JdbcTemplate jdbc, ClamAvClient clam, OpenBaoClient bao, CryptoService crypto,
                           ObjectStore store, AuditService audit, FmsProperties p) {
        this.jdbc = jdbc; this.clam = clam; this.bao = bao; this.crypto = crypto; this.store = store; this.audit = audit;
        this.maxBytes = p.maxUploadBytes();
    }

    /** Upload into the candidate's vault. Scan first, encrypt second, store third; nothing is stored unless the scan is clean. */
    @Transactional
    public Map<String, Object> upload(Actor a, String docType, UUID existingDocId, String filename, byte[] data) {
        if (!a.isCandidate()) throw new ResponseStatusException(HttpStatus.FORBIDDEN, "forbidden_action");
        if (!DOC_TYPES.contains(docType)) throw new ResponseStatusException(HttpStatus.UNPROCESSABLE_ENTITY, "unknown_doc_type");
        if (data.length == 0 || data.length > maxBytes) throw new ResponseStatusException(HttpStatus.PAYLOAD_TOO_LARGE, "bad_size");
        var scan = clam.scan(data);
        if (!scan.clean()) {
            audit.record(a, "UPLOAD_REJECTED_MALWARE", "candidate", a.candidateId(), scan.detail());
            throw new ResponseStatusException(HttpStatus.UNPROCESSABLE_ENTITY, "malware_detected");
        }
        String ctype = sniff(data);
        if (ctype == null) throw new ResponseStatusException(HttpStatus.UNSUPPORTED_MEDIA_TYPE, "only_pdf_jpeg_png");

        UUID docId = existingDocId;
        int versionNo = 1;
        if (docId == null) {
            docId = UUID.randomUUID();
            jdbc.update("INSERT INTO document(id, candidate_id, doc_type) VALUES (?,?,?)", docId, a.candidateId(), docType);
        } else {
            Integer max = jdbc.query("SELECT max(v.version_no) FROM document d JOIN document_version v ON v.document_id=d.id WHERE d.id=? AND d.candidate_id=?",
                rs -> rs.next() ? (Integer) rs.getObject(1) : null, docId, a.candidateId());
            if (max == null) throw new ResponseStatusException(HttpStatus.NOT_FOUND, "not_found");
            versionNo = max + 1;
        }
        UUID versionId = UUID.randomUUID();
        String key = "vault/" + a.candidateId() + "/" + docId + "/" + versionId;
        var dk = bao.newDataKey();
        byte[] blob = crypto.encrypt(dk.plaintext(), data, versionId.toString());
        store.put(key, blob);
        jdbc.update("INSERT INTO document_version(id, document_id, version_no, object_key, wrapped_dek, size_bytes, sha256, content_type, original_name) VALUES (?,?,?,?,?,?,?,?,?)",
            versionId, docId, versionNo, key, dk.wrapped(), data.length, sha256(data), ctype, safeName(filename));
        audit.record(a, "DOCUMENT_UPLOADED", "document", docId.toString(), "version=" + versionNo + " type=" + docType);

        Map<String, Object> out = new LinkedHashMap<>();
        out.put("documentId", docId); out.put("versionId", versionId); out.put("version", versionNo);
        if (a.clientId() != null) out.put("linkId", link(a, docId, versionId));
        return out;
    }

    /** Share the latest version with the client named in the actor token. Starts a separate review for that client. */
    @Transactional
    public UUID attach(Actor a, UUID docId) {
        if (!a.isCandidate() || a.clientId() == null || a.accountId() == null) throw new ResponseStatusException(HttpStatus.FORBIDDEN, "forbidden_action");
        UUID versionId = jdbc.query("SELECT v.id FROM document d JOIN document_version v ON v.document_id=d.id WHERE d.id=? AND d.candidate_id=? ORDER BY v.version_no DESC LIMIT 1",
            rs -> rs.next() ? (UUID) rs.getObject(1) : null, docId, a.candidateId());
        if (versionId == null) throw new ResponseStatusException(HttpStatus.NOT_FOUND, "not_found");
        return link(a, docId, versionId);
    }

    private UUID link(Actor a, UUID docId, UUID versionId) {
        UUID id = UUID.randomUUID();
        int n = jdbc.update("INSERT INTO document_link(id, document_id, version_id, account_id, client_id, status) VALUES (?,?,?,?,?,'PENDING_REVIEW') ON CONFLICT (version_id, client_id) DO NOTHING",
            id, docId, versionId, a.accountId(), a.clientId());
        if (n == 0) throw new ResponseStatusException(HttpStatus.CONFLICT, "already_linked");
        audit.record(a, "LINK_CREATED", "document_link", id.toString(), "client=" + a.clientId());
        return id;
    }

    public List<Map<String, Object>> vault(Actor a) {
        if (!a.isCandidate()) throw new ResponseStatusException(HttpStatus.FORBIDDEN, "forbidden_action");
        return jdbc.queryForList("""
            SELECT d.id AS "documentId", d.doc_type AS "docType", v.version_no AS "version", v.original_name AS "name",
                   v.size_bytes AS "size", v.created_at AS "uploadedAt"
            FROM document d JOIN document_version v ON v.document_id=d.id
            WHERE d.candidate_id=? AND v.version_no=(SELECT max(version_no) FROM document_version WHERE document_id=d.id)
            ORDER BY v.created_at DESC""", a.candidateId());
    }

    public List<Map<String, Object>> reviewQueue(Actor a, String status) {
        requireReviewer(a);
        String st = status == null ? "PENDING_REVIEW" : status;
        Scope sc = scope(a);
        return jdbc.queryForList("""
            SELECT l.id AS "linkId", l.status, l.client_id AS "clientId", d.candidate_id AS "candidateId",
                   d.doc_type AS "docType", v.original_name AS "name", l.created_at AS "submittedAt"
            FROM document_link l JOIN document d ON d.id=l.document_id JOIN document_version v ON v.id=l.version_id
            WHERE l.status=? AND
            """ + " " + sc.sql() + " ORDER BY l.created_at", st, sc.value());
    }

    public record Viewed(byte[] data, String contentType, String name) {}

    @Transactional
    public Viewed view(Actor a, UUID linkId, String reason) {
        var l = scopedLink(a, linkId);
        byte[] blob = store.get((String) l.get("object_key"));
        byte[] plain = crypto.decrypt(bao.unwrap((String) l.get("wrapped_dek")), blob, l.get("version_id").toString());
        if (!sha256(plain).equals(l.get("sha256"))) throw new IllegalStateException("integrity check failed");
        audit.record(a, "DOCUMENT_VIEWED", "document_link", linkId.toString(), reason == null || reason.isBlank() ? "" : "reason=" + reason);
        return new Viewed(plain, (String) l.get("content_type"), (String) l.get("original_name"));
    }

    @Transactional
    public void decide(Actor a, UUID linkId, boolean approve, String reason, String comment) {
        var l = scopedLink(a, linkId);
        if (!approve) {
            if (reason == null || !REASONS.contains(reason)) throw new ResponseStatusException(HttpStatus.UNPROCESSABLE_ENTITY, "reason_required");
            if ("OTHER".equals(reason) && (comment == null || comment.isBlank())) throw new ResponseStatusException(HttpStatus.UNPROCESSABLE_ENTITY, "reason_required");
        }
        int n = jdbc.update("UPDATE document_link SET status=?, reject_reason_code=?, reject_comment=?, decided_by=?, decided_at=now() WHERE id=? AND status='PENDING_REVIEW'",
            approve ? "APPROVED" : "REJECTED", approve ? null : reason, approve ? null : comment, a.sub(), linkId);
        if (n == 0) throw new ResponseStatusException(HttpStatus.CONFLICT, "already_decided");
        audit.record(a, approve ? "DOCUMENT_APPROVED" : "DOCUMENT_REJECTED", "document_link", linkId.toString(), approve ? "" : reason);
    }

    public List<Map<String, Object>> history(Actor a, UUID linkId) {
        scopedLink(a, linkId);
        return jdbc.queryForList("SELECT ts, actor_sub AS \"actor\", action, detail FROM audit_log WHERE target_type='document_link' AND target_id=? ORDER BY id", linkId.toString());
    }

    // ---- helpers ----
    private void requireReviewer(Actor a) {
        if (!a.canReview()) throw new ResponseStatusException(HttpStatus.FORBIDDEN, "forbidden_action");
    }

    /** Which rows this actor may see. The column is fixed text; the value is always a bound parameter. */
    private record Scope(String sql, String value) {}

    private Scope scope(Actor a) {
        if (a.hasRole("ACCOUNT_ADMIN") && a.accountId() != null) return new Scope("l.account_id=?", a.accountId());
        if (a.clientId() != null) return new Scope("l.client_id=?", a.clientId());
        return new Scope("l.client_id=? AND false", "");
    }

    /** Out-of-scope links look like missing ones (404), so ids cannot be probed. */
    private Map<String, Object> scopedLink(Actor a, UUID linkId) {
        requireReviewer(a);
        List<Map<String, Object>> rows = jdbc.queryForList("""
            SELECT l.id, l.account_id, l.client_id, l.status, l.version_id, v.object_key, v.wrapped_dek, v.sha256, v.content_type, v.original_name
            FROM document_link l JOIN document_version v ON v.id=l.version_id WHERE l.id=? AND
            """ + " " + scope(a).sql(), linkId, scope(a).value());
        if (rows.isEmpty()) throw new ResponseStatusException(HttpStatus.NOT_FOUND, "not_found");
        return rows.get(0);
    }

    static String sniff(byte[] d) {
        if (d.length >= 5 && d[0] == '%' && d[1] == 'P' && d[2] == 'D' && d[3] == 'F' && d[4] == '-') return "application/pdf";
        if (d.length >= 3 && (d[0] & 0xFF) == 0xFF && (d[1] & 0xFF) == 0xD8 && (d[2] & 0xFF) == 0xFF) return "image/jpeg";
        if (d.length >= 8 && (d[0] & 0xFF) == 0x89 && d[1] == 'P' && d[2] == 'N' && d[3] == 'G') return "image/png";
        return null;
    }

    static String sha256(byte[] d) {
        try { return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(d)); }
        catch (Exception e) { throw new IllegalStateException(e); }
    }

    static String safeName(String n) {
        String s = n == null ? "document" : n.replaceAll("[^A-Za-z0-9._ -]", "_");
        return s.length() > 120 ? s.substring(0, 120) : s;
    }
}
