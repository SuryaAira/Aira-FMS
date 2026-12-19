package com.aira.fms.service;

import java.util.List;
import org.springframework.security.oauth2.jwt.Jwt;

/** Who is calling, as asserted by the hub in the actor token. */
public record Actor(String sub, String type, String accountId, String clientId, String candidateId, List<String> roles) {
    public static Actor from(Jwt jwt) {
        List<String> roles = jwt.getClaimAsStringList("roles");
        return new Actor(jwt.getSubject(), jwt.getClaimAsString("actor_type"), jwt.getClaimAsString("account_id"),
            jwt.getClaimAsString("client_id"), jwt.getClaimAsString("candidate_id"), roles == null ? List.of() : roles);
    }
    public boolean isCandidate() { return "candidate".equals(type) && candidateId != null; }
    public boolean isStaff() { return "staff".equals(type); }
    public boolean hasRole(String r) { return roles.contains(r); }
    /** Roles that may open and decide documents. ACCOUNT_USER is view-only on the tree, never on documents. */
    public boolean canReview() { return isStaff() && (hasRole("RECRUITER") || hasRole("CLIENT_ADMIN") || hasRole("ACCOUNT_ADMIN")); }
}
