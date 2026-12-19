package com.aira.fms.service;

import com.aira.fms.config.FmsProperties;
import java.util.Base64;
import java.util.Map;
import org.springframework.stereotype.Component;
import org.springframework.web.client.RestClient;

/** Envelope encryption: OpenBao transit mints and unwraps per-file data keys. The master key never leaves OpenBao. */
@Component
public class OpenBaoClient {
    private final RestClient http;
    private final String key;

    public OpenBaoClient(FmsProperties p) {
        this.http = RestClient.builder().baseUrl(p.openbao().addr()).defaultHeader("X-Vault-Token", p.openbao().token()).build();
        this.key = p.openbao().key();
    }

    public record DataKey(byte[] plaintext, String wrapped) {}

    /** The app token is periodic: renewing within each period keeps it alive indefinitely. Runs daily and at start-up. */
    @org.springframework.scheduling.annotation.Scheduled(initialDelay = 60_000, fixedDelay = 86_400_000)
    public void renewSelf() {
        try {
            http.post().uri("/v1/auth/token/renew-self").body(java.util.Map.of()).retrieve().toBodilessEntity();
            log.info("OpenBao token renewed");
        } catch (Exception e) {
            log.warn("OpenBao token renewal failed: {}", e.getClass().getSimpleName());
        }
    }

    private static final org.slf4j.Logger log = org.slf4j.LoggerFactory.getLogger(OpenBaoClient.class);

    @SuppressWarnings("unchecked")
    public DataKey newDataKey() {
        Map<String, Object> r = http.post().uri("/v1/transit/datakey/plaintext/{k}", key)
            .body(Map.of("bits", 256)).retrieve().body(Map.class);
        Map<String, String> d = (Map<String, String>) r.get("data");
        return new DataKey(Base64.getDecoder().decode(d.get("plaintext")), d.get("ciphertext"));
    }

    @SuppressWarnings("unchecked")
    public byte[] unwrap(String wrapped) {
        Map<String, Object> r = http.post().uri("/v1/transit/decrypt/{k}", key)
            .body(Map.of("ciphertext", wrapped)).retrieve().body(Map.class);
        return Base64.getDecoder().decode(((Map<String, String>) r.get("data")).get("plaintext"));
    }
}
