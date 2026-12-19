package com.aira.fms.config;

import org.springframework.boot.context.properties.ConfigurationProperties;

@ConfigurationProperties(prefix = "fms")
public record FmsProperties(S3 s3, Openbao openbao, Clamav clamav, ActorJwt actorJwt, long maxUploadBytes) {
    public record S3(String endpoint, String accessKey, String secretKey, String bucket) {}
    public record Openbao(String addr, String token, String key) {}
    public record Clamav(String host, int port) {}
    public record ActorJwt(String secret, String issuer) {}
}
