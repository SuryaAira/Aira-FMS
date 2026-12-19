# Identity decision: reuse the existing Keycloak, add a candidate realm

Status: decided · Date: 17 December 2026 · Applies to: POC on the single-node k3s VM (4 vCPU, 8 GB RAM, 100 GB SSD)

## Decision

- The POC does **not** run its own Keycloak. It uses the Keycloak server the hub already uses.
- Candidates get a **new, separate realm** on that server. They are never created in the existing staff realm.
- Staff keep signing in through the existing staff realm. The existing realm is not changed for this work.

## Why

| Reason | Detail |
|---|---|
| Memory | A second Keycloak needs about 1.3 GB of RAM (Keycloak sizing guide: 1250 MB request, 1360 MB limit). The 8 GB VM cannot hold it next to ClamAV, k3s and the hub |
| Isolation | A realm has its own users, clients, roles, password rules, brute-force settings, token lifetimes and signing keys. Candidates are external people across many accounts and need different policies from staff |
| Token safety | A candidate token has a different issuer, so the backend cannot mistake it for a staff token |
| One staff identity source | Staff already sign in there. Account and client roles are added in the hub, not by changing the staff realm |

## What exists today (from the hub backend configuration)

- Keycloak URL on `dev.airahr.ai`, realm `Development`, login client `AIRA-Login`.
- The backend validates JWTs from one issuer with Spring Security's resource server and converts `realm_access` and `resource_access` roles to `ROLE_*` authorities.
- The backend creates and manages users through the Keycloak admin client, using an `admin-cli` login with an admin username and password held in the application properties.
- A second Keycloak address appears in the development properties. Which Keycloak the POC points at must be confirmed.

## Plan for the candidate realm

| Item | Setting |
|---|---|
| Realm | `aira-candidates` (name to confirm) on the existing server, dev environment for the POC |
| Public client | `candidate-portal`: authorization code with PKCE, no client secret, exact redirect URIs |
| Backend client | A confidential service client with only the realm-management roles needed to create candidates and send actions. **Not the existing admin login** |
| Password policy | Minimum 12 characters; brute-force detection on; lockout 15 minutes after 5 failures |
| Sessions | 30 minutes idle for candidates |
| Sign-in code | A one-time code on every sign-in. Email one-time codes are not part of Keycloak as far as I know. Verify. If missing, use an extension or have the hub issue and check the code |
| Roles | One realm role `candidate`. No account or client roles in this realm |
| Claims | `sub` links to `candidate.keycloak_id`. No tenant claims. Access to client data comes from consent links in the hub database |

## Hub backend changes this implies

1. Accept tokens from **two issuers** (staff realm and candidate realm), for example with Spring Security's issuer-based authentication manager resolver. Keep the existing staff behaviour unchanged.
2. Map each issuer to its own authority converter. Candidate tokens get only the candidate authority.
3. For staff, **look up `account_id`, `client_id` and role in the hub database by username**, instead of adding claims to the existing staff realm.
4. Use a dedicated service client for candidate user creation. Move the existing admin credentials out of the properties file into environment variables or the secret store, and do not reuse them for new work.

## Conditions that must hold

- The k3s VM can reach the Keycloak server over HTTPS (JWKS and token endpoints). The cluster egress policy allows only that host.
- Someone with realm-admin rights (not master-admin) creates the realm and clients, and the owner of the Keycloak agrees.
- Keycloak has enough capacity for the extra realm and test candidates. If it is a production system, do not use it for POC experiments.

## If the conditions fail

Fall back to a dedicated Keycloak on the VM. That adds about 1.3 GB of RAM, so the VM then needs 12 GB or more. The realm design stays the same.

## Not verified

- The existing Keycloak version and its URL path (`/auth` is used in the hub configuration).
- Whether the VM can reach it, and whether the dev server is the right target.
- Email one-time code support.
- Realm and client names (to confirm).
