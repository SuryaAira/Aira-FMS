# Keycloak: candidate realm setup (admin console steps)

Target: the existing hub Keycloak server. Create a NEW realm; do not touch the staff realm (`Development`).
Realm name used in these docs: `aira-candidates` (change it if you prefer, then tell me so config matches).

## 1. Create the realm
1. Realm selector (top-left) > Create realm > Realm name `aira-candidates` > Enabled > Create.
2. Realm settings > General: Display name `AIRA Candidate Portal`. User profile enabled. Unmanaged attributes: off.

## 2. Realm settings
- **Login tab:** User registration OFF (candidates are created by the hub, never self-registered). Forgot password ON. Email as username ON. Edit username OFF. Remember me OFF. Verify email ON.
- **Email tab:** point at the same SMTP the hub uses (From: a no-reply address). Click Test connection.
- **Sessions tab:** SSO session idle 30 min, SSO session max 8 h. Offline sessions: leave off.
- **Tokens tab:** Access token lifespan 5 min. Refresh tokens: revoke refresh token ON (refresh token max reuse 0).
- **Security defenses > Brute force detection:** ON, permanent lockout OFF, max login failures 5, wait increment 1 min, max wait 15 min, failure reset 12 h.
- **Security defenses > Headers:** keep defaults (X-Frame-Options SAMEORIGIN, CSP frame-ancestors 'self').

## 3. Authentication policies
- Authentication > Policies > Password policy: minimum length 12, not username, not email, password history 3, hashing algorithm pbkdf2-sha512 (default).
- Authentication > Required actions: enable `Verify Email`, `Update Password`, `Configure OTP`. Disable `Terms and Conditions` unless you want it.
- Second factor: for the POC require **Configure OTP (authenticator app)** as a default required action. Email OTP is not built into Keycloak; if you want it, it needs an extension (decide later, not needed for the POC).

## 4. Roles
Realm roles (Realm roles > Create role):
- `candidate` (the only role candidates get)

Make `candidate` a default role: Realm settings > User registration > Default roles > Assign role > `candidate`.

## 5. Client for the candidate portal (frontend)
Clients > Create client:
- Client type OpenID Connect, Client ID `candidate-portal`
- Client authentication OFF (public client), Standard flow ON, Direct access grants OFF, Implicit OFF
- Root URL / Home URL: the portal URL. Valid redirect URIs: the exact portal URLs (local: `http://localhost:5173/*` and the other computer's address `http://<that-pc-ip>:5173/*`; VM: the real https URL). Valid post logout redirect URIs: same. Web origins: the same origins (no `*`).
- Advanced > Proof Key for Code Exchange method: `S256`.
- Advanced > Access token lifespan: inherit.
- Client scopes: keep `profile`, `email`, `roles`. Remove anything unused.

## 6. Client for the hub backend (service account)
Clients > Create client:
- Client ID `hub-backend`, Client authentication ON, Service accounts roles ON, Standard flow OFF, Direct access grants OFF.
- Credentials tab: copy the secret into the hub's secret store / env var (never into git or chat).
- Service account roles: grant ONLY `realm-management` > `manage-users`, `view-users`, `query-users`. Nothing else (no `realm-admin`).

## 7. Mapper so the hub knows the candidate
Hub looks up the candidate row by the token subject, so no extra claims are required. Optional but useful: Client scopes > `candidate-portal-dedicated` > Add mapper > User Attribute `candidate_id` > token claim `candidate_id` (String, add to access token). The hub sets this attribute when it creates the user.

## 8. Test with a user
Users > Add user: email `test-candidate@example.test` (synthetic only), Email verified ON > Credentials > set a temporary password. Sign in at
`https://<keycloak-host>/realms/aira-candidates/account` to confirm the flow, OTP setup and lockout.

## 9. What to send back to me (names only, no secrets)
- Keycloak base URL (and whether the VM and your Mac can reach it)
- Realm name, portal client ID, hub service client ID
- Whether you did step 7 (the `candidate_id` claim)
- Issuer URL: `https://<keycloak-host>/realms/aira-candidates` (the hub and FMS validate tokens against this)

## 10. Hub backend note
The hub must trust two issuers (staff realm + this one). That change is on the hub side and is tracked in `identity-keycloak-decision.md`.
