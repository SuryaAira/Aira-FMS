package com.aira.fms.config;

import java.nio.charset.StandardCharsets;
import javax.crypto.SecretKey;
import javax.crypto.spec.SecretKeySpec;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.security.config.Customizer;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.http.SessionCreationPolicy;
import org.springframework.security.oauth2.core.DelegatingOAuth2TokenValidator;
import org.springframework.security.oauth2.core.OAuth2TokenValidator;
import org.springframework.security.oauth2.jose.jws.MacAlgorithm;
import org.springframework.security.oauth2.jwt.*;
import org.springframework.security.web.SecurityFilterChain;

/** Every call carries a short-lived actor token minted by the hub. No other way in. */
@Configuration
public class SecurityConfig {

    @Bean
    SecurityFilterChain chain(HttpSecurity http) throws Exception {
        http.csrf(c -> c.disable())
            .sessionManagement(s -> s.sessionCreationPolicy(SessionCreationPolicy.STATELESS))
            .authorizeHttpRequests(a -> a
                .requestMatchers("/actuator/health").permitAll()
                .anyRequest().authenticated())
            .oauth2ResourceServer(o -> o.jwt(Customizer.withDefaults()));
        return http.build();
    }

    @Bean
    JwtDecoder jwtDecoder(FmsProperties p) {
        byte[] key = p.actorJwt().secret() == null ? new byte[0] : p.actorJwt().secret().getBytes(StandardCharsets.UTF_8);
        if (key.length < 32) {
            throw new IllegalStateException("FMS_ACTOR_JWT_SECRET must be at least 32 bytes");
        }
        SecretKey sk = new SecretKeySpec(key, "HmacSHA256");
        NimbusJwtDecoder d = NimbusJwtDecoder.withSecretKey(sk).macAlgorithm(MacAlgorithm.HS256).build();
        OAuth2TokenValidator<Jwt> v = new DelegatingOAuth2TokenValidator<>(
            JwtValidators.createDefaultWithIssuer(p.actorJwt().issuer()));
        d.setJwtValidator(v);
        return d;
    }
}
