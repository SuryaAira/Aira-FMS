# AIRA candidate login theme for Keycloak

Branded sign-in page for the `aira-candidates` realm: the AIRA HR office photo, a frosted card, the AIRA logo and the
indigo action button, matching the AIRA HR login screen.

It is a **styling layer on Keycloak's own login theme** (`parent=keycloak.v2`). Keycloak keeps rendering the forms,
validation, password reset, error pages and lockout, so security behaviour is unchanged. There are no custom
templates or scripts, which also keeps it working across Keycloak upgrades.

```
aira/login/
  theme.properties            parent=keycloak.v2, adds css/aira.css
  resources/css/aira.css      the look
  resources/img/bg.jpg        background photo (from the frontend assets)
  resources/img/logo.svg      AIRA HR logo (from the frontend assets)
```

Built against Keycloak with PatternFly 5 (`pf-v5-*` classes, the `keycloak.v2` login theme), as on dev.airahr.ai.

## Install on a Keycloak server

The theme folder must end up at `<keycloak>/themes/aira/login/...`, so Keycloak sees a theme called `aira`.

1. **Find the themes folder** on the Keycloak container (Quarkus image: `/opt/keycloak/themes`; Bitnami image:
   `/opt/bitnami/keycloak/themes`):
   ```bash
   kubectl -n airahr exec deploy/keycloak -- sh -c 'ls -d /opt/keycloak/themes /opt/bitnami/keycloak/themes 2>/dev/null'
   ```
2. **Quick try (lost when the pod restarts):**
   ```bash
   kubectl -n airahr cp keycloak-theme/aira $(kubectl -n airahr get pod -l app=keycloak -o name | head -1 | cut -d/ -f2):/opt/keycloak/themes/aira
   ```
   Keycloak in production mode caches themes, so restart it once (`kubectl -n airahr rollout restart deploy/keycloak`).
3. **Durable (survives restarts):** put the theme in a ConfigMap and mount it, or bake it into the Keycloak image.
   - ConfigMap: `kubectl -n airahr create configmap keycloak-theme-aira --from-file=...` for each file, then mount at
     `/opt/keycloak/themes/aira/login/...` (one entry per folder; a ConfigMap cannot hold subfolders).
   - Simpler for production: add `COPY keycloak-theme/aira /opt/keycloak/themes/aira` to the Keycloak Dockerfile.
4. **Switch the realm to it:** Keycloak admin console > realm `aira-candidates` > Realm settings > Themes >
   **Login theme: `aira`** > Save.

## Check

Open the portal sign-in again (`/realms/aira-candidates/protocol/openid-connect/auth?...`). Also check the
"Forgot Password?" screen and a wrong-password error, since they share the same styling.

## Roll back

Realm settings > Themes > Login theme > back to `keycloak.v2` (or empty). Nothing else depends on the theme.

## Production

Repeat steps 1 to 4 on the production Keycloak (`hub.airahr.ai/auth`) and its `aira-candidates` realm. The staff realm
(`Development`) is not touched, because the theme is only selected per realm.
