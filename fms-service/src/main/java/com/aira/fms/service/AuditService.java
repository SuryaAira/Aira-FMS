package com.aira.fms.service;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.HexFormat;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/** Hash-chained trail: each row's hash covers the previous hash, so edits or deletions break the chain. */
@Service
public class AuditService {
    private final JdbcTemplate jdbc;

    public AuditService(JdbcTemplate jdbc) { this.jdbc = jdbc; }

    @Transactional
    public void record(Actor a, String action, String targetType, String targetId, String detail) {
        jdbc.execute("LOCK TABLE audit_log IN EXCLUSIVE MODE");
        String prev = jdbc.query("SELECT hash FROM audit_log ORDER BY id DESC LIMIT 1", rs -> rs.next() ? rs.getString(1) : "GENESIS");
        String ts = java.time.Instant.now().toString();
        String hash = sha256(prev + "|" + ts + "|" + a.sub() + "|" + a.type() + "|" + action + "|" + targetType + "|" + targetId + "|" + detail);
        jdbc.update("INSERT INTO audit_log(ts, actor_sub, actor_type, action, target_type, target_id, detail, prev_hash, hash) VALUES (?::timestamptz,?,?,?,?,?,?,?,?)",
            ts, a.sub(), a.type(), action, targetType, targetId, detail, prev, hash);
    }

    static String sha256(String s) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(s.getBytes(StandardCharsets.UTF_8)));
        } catch (Exception e) { throw new IllegalStateException(e); }
    }
}
