# Keylime Monitoring Dashboard — Deployment

Deployment automation for the [Keylime Monitoring Dashboard](https://github.com/keylime-webtool). Containerfiles, Podman Compose, and scripts for plug-and-play provisioning of the frontend, backend, Keycloak (OIDC Identity Provider), and supporting services.

## Architecture

```
Browser ──TLS 1.3──▶ Reverse Proxy (:8443)
                       ├── /           → Frontend (static files)
                       └── /api/*, /ws → Backend (:8080)
                                          ├── OIDC  → Keycloak (:8081, also exposed
                                          │            to the browser for login)
                                          ├── mTLS → Keylime Verifier (:8881)
                                          ├── mTLS → Keylime Registrar (:8891)
                                          ├── TCP  → TimescaleDB (:5432)
                                          └── TCP  → Redis (:6379)

OIDC login flow: SPA → POST /api/auth/login → redirect to Keycloak (:8081)
→ authenticate → back to https://localhost:8443/auth/callback → SPA exchanges
the code with the backend, which validates the ID token against Keycloak.
```

| Service      | Image                       | Role                               |
|--------------|-----------------------------|-------------------------------------|
| frontend     | `keylime-webtool-frontend`  | nginx reverse proxy + React SPA     |
| backend      | `keylime-webtool-backend`   | Rust/Axum REST + WebSocket API      |
| keycloak     | `keycloak/keycloak`         | Local OIDC Identity Provider        |
| timescaledb  | `timescale/timescaledb`     | Attestation event time-series store |
| redis        | `redis:7-alpine`            | Response cache with tiered TTLs     |

## Prerequisites

| Tool             | Minimum Version | Install (Fedora/RHEL)                       |
|------------------|-----------------|----------------------------------------------|
| Podman           | 4.6+            | `sudo dnf install podman`                    |
| podman-compose   | 1.6+            | `pip install podman-compose`                 |
| OpenSSL          | 3.0+            | Installed by default on RHEL 9 / Fedora 40+  |
| Make             | any             | `sudo dnf install make`                      |

> Podman 4.6+ / podman-compose 1.6+ are needed for the health-gated startup
> ordering (`depends_on: condition: service_healthy`) that makes the backend
> wait for Keycloak to be ready. Older versions log a warning, skip the
> health gating, and the backend may come up before Keycloak — in that case
> restart the backend once Keycloak is healthy (see Troubleshooting).

## Quick Start

```bash
git clone https://github.com/keylime-webtool/keylime-webtool-deploy.git
cd keylime-webtool-deploy
make setup
```

That single command will:
1. Verify `podman` and `podman-compose` are installed
2. Copy `.env.example` to `.env` (if missing) and generate a random `JWT_SECRET`
3. Generate self-signed TLS certificates (if missing)
4. Trust the TLS certificate locally (system and Firefox trust stores; needs `sudo`, skipped gracefully if unavailable)
5. Build OCI images for the frontend and backend
6. Start all services — the backend waits for Keycloak, TimescaleDB, and Redis to be healthy first

The dashboard is then available at **https://localhost:8443** and the Keycloak
admin console at **http://localhost:8081**.

## Authentication (OIDC / Keycloak)

The stack ships with a local [Keycloak](https://www.keycloak.org/) acting as
the OIDC Identity Provider, so the dashboard's login flow works out of the
box:

- **Realm:** `keylime` — imported at container startup from
  [`config/keycloak/keylime-realm.json`](config/keycloak/keylime-realm.json).
  The realm is **not persisted**: it is re-created from the JSON on every
  start, so make durable changes there (then `make down && make up`), not in
  the admin console.
- **Client:** `keylime-dashboard` — public client, PKCE S256, redirect URI
  `https://localhost:8443/auth/callback`.
- **Test user:** `demo` / `demo1234!` (password login maps to the **Admin**
  role via the backend's bootstrap role mapping).
- **Admin console:** `http://localhost:8081` with `KEYCLOAK_ADMIN_USER` /
  `KEYCLOAK_ADMIN_PASSWORD` (default `admin`/`admin` — change for anything
  beyond local development).

Open the dashboard, click *Sign in*, and authenticate as the demo user. The
backend performs OIDC discovery against Keycloak **once at startup**; the
compose file therefore starts the backend only after the Keycloak health
check (OIDC discovery endpoint of the realm) passes. If Keycloak is down,
the backend keeps serving anonymous Viewer traffic and `POST /api/auth/login`
returns 503 until it is restarted.

### Keycloak service details

The Keycloak container is deployed as follows (see the `keycloak` service in
[`compose.yaml`](compose.yaml)):

| Aspect         | Deployment behaviour                                                                 |
|----------------|---------------------------------------------------------------------------------------|
| Image          | `quay.io/keycloak/keycloak:${KEYCLOAK_IMAGE_TAG}` — `26.8` by default; pin the exact patch (e.g. `26.8.3`) for reproducible builds |
| Command        | `start-dev --import-realm` — dev profile, HTTP only, URLs derived from the Host header, realm imported from `config/keycloak/keylime-realm.json` before the HTTP port opens |
| Ports          | Container `8080` published to the host as `${KEYCLOAK_HTTP_PORT}` (`8081` by default); the admin console lives under the same port at `/admin` |
| Health check   | HTTP probe of `/realms/keylime/.well-known/openid-configuration` — healthy only once the realm is imported and serving |
| Data           | **No persistent volume**: the realm (users, clients, console changes) is re-created from the JSON on every start |
| Startup order  | Keycloak → healthy → backend starts (OIDC discovery) → frontend |

Consequences of this deployment model:

- **Durable changes go into the realm JSON.** Anything done through the
  admin console or API (new users, password resets, client edits) is lost
  on the next restart. Edit `config/keycloak/keylime-realm.json` and run
  `make down && make up` instead.
- **Adding users:** append an entry to the `users` array of the realm JSON
  (copy the `demo` entry and change username/`credentials`). Realms with
  many users are better served by a real IdP — see below.
- **Upgrading Keycloak:** bump `KEYCLOAK_IMAGE_TAG` in `.env` and run
  `make down && make up`. Since state is re-imported from the JSON, there
  is no database migration to worry about.
- **Not production-hardened:** `start-dev` speaks plain HTTP, trusts Host
  headers for URL generation, and the default admin credentials are
  `admin`/`admin`. This is intentional for a local, plug-and-play
  deployment — see [Production Deployment](#production-deployment) for the
  recommended alternatives.

### How the issuer URL works

Keycloak runs in `start-dev` mode and derives its advertised URLs (issuer,
authorization/token endpoints) from the `Host` header. Both the browser and
the backend must therefore address it as `http://localhost:8081`. The
backend container gets an `extra_hosts: localhost:host-gateway` entry so
that this URL resolves to the host's published port from inside the
container network — no split-brain issuer configuration needed.

### Using an external Identity Provider

Point the backend at any OIDC provider (e.g. Red Hat SSO / corporate
Keycloak) instead of the bundled one:

```bash
OIDC_ISSUER_URL=https://sso.example.com/auth/realms/myrealm
OIDC_CLIENT_ID=keylime-dashboard          # as registered in the IdP
OIDC_CLIENT_SECRET=...                    # only for confidential clients
OIDC_REDIRECT_URI=https://dashboard.example.com/auth/callback
ANONYMOUS_VIEWER=false                    # require login for everything
```

Register the client in the IdP (public access type, PKCE enabled, redirect
URI matching `OIDC_REDIRECT_URI`), then remove the `keycloak` service from
`compose.yaml`. Restart the backend (`podman-compose up -d backend`) after
the change — discovery only happens at startup.

### Port notes

- `KEYCLOAK_HTTP_PORT` (default `8081`) is the host port for Keycloak. If
  you change it, update `OIDC_ISSUER_URL` to match.
- `HOST_HTTPS_PORT` (default `8443`) affects the SPA origin: update
  `OIDC_REDIRECT_URI` **and** the `redirectUris` in
  `config/keycloak/keylime-realm.json` to match.

## Configuration Reference

All configuration is managed through environment variables in `.env`. See [`.env.example`](.env.example) for the full list with documentation.

| Variable                | Default                         | Description                              |
|-------------------------|---------------------------------|------------------------------------------|
| `HOST_HTTPS_PORT`       | `8443`                          | Host port for the HTTPS frontend         |
| `JWT_SECRET`            | generated by `make setup`       | HMAC secret for backend session JWTs     |
| `KEYCLOAK_HTTP_PORT`    | `8081`                          | Host port for the Keycloak IdP           |
| `KEYCLOAK_ADMIN_USER`   | `admin`                         | Keycloak admin console user (dev only)   |
| `KEYCLOAK_ADMIN_PASSWORD` | `admin`                       | Keycloak admin console password (dev)    |
| `KEYCLOAK_IMAGE_TAG`    | `26.8`                          | Keycloak image tag                       |
| `OIDC_ISSUER_URL`       | `http://localhost:8081/realms/keylime` | Backend OIDC issuer               |
| `OIDC_CLIENT_ID`        | `keylime-dashboard`             | OIDC client id                           |
| `OIDC_CLIENT_SECRET`    | *(empty = public client + PKCE)*| OIDC client secret                       |
| `OIDC_REDIRECT_URI`     | `https://localhost:8443/auth/callback` | SPA callback registered on the IdP |
| `ANONYMOUS_VIEWER`      | `true`                          | Grant anonymous requests the Viewer role |
| `KEYLIME_VERIFIER_URL`  | `https://localhost:8881`        | Keylime Verifier API endpoint            |
| `KEYLIME_REGISTRAR_URL` | `https://localhost:8891`        | Keylime Registrar API endpoint           |
| `TLS_CERT_PATH`         | `./certs/tls.crt`               | Path to TLS certificate                  |
| `TLS_KEY_PATH`          | `./certs/tls.key`               | Path to TLS private key                  |
| `KEYLIME_CA_CERT`       | `./certs/keylime-ca.crt`        | Keylime CA certificate                   |
| `KEYLIME_CLIENT_CERT`   | `./certs/keylime-client.crt`    | Keylime client certificate               |
| `KEYLIME_CLIENT_KEY`    | `./certs/keylime-client.key`    | Keylime client key                       |
| `POSTGRES_DB`           | `keylime_dashboard`             | TimescaleDB database name                |
| `POSTGRES_USER`         | `keylime`                       | TimescaleDB user                         |
| `POSTGRES_PASSWORD`     | `changeme`                      | TimescaleDB password                     |
| `DATABASE_URL`          | `postgresql://keylime:...`      | Full connection string for the backend   |
| `REDIS_URL`             | `redis://redis:6379`            | Redis connection string                  |
| `RUST_LOG`              | `info`                          | Backend log level                        |
| `FEDORA_VERSION`        | `latest`                        | Fedora release for backend base images   |

## Make Targets

```
make help       # Show all targets
make setup      # One-command bootstrap (also generates JWT_SECRET)
make build      # Build/rebuild the frontend and backend OCI images (Keycloak is pulled)
make up         # Start all five services (backend waits for Keycloak/DB/cache health)
make down       # Stop services (keep data)
make logs       # View logs (ARGS="-f" to follow, ARGS="keycloak" for one service)
make health     # Check health of all five services
make certs      # Generate self-signed TLS certificates
make clean      # Full reset: stop, remove volumes, images, and certs
```

Keycloak is not built locally — `make up` pulls `quay.io/keycloak/keycloak`
on first use. The realm is imported at container start, so every `make up`
gives you a fresh, known-good IdP state (see
[Keycloak service details](#keycloak-service-details)).

## Production Deployment

### TLS Certificates

Replace the self-signed certificates with real ones:

```bash
# Edit .env to point to your real certificates
TLS_CERT_PATH=/path/to/production.crt
TLS_KEY_PATH=/path/to/production.key
```

The development certificates generated by `make certs`/`make setup` are
self-signed, so browsers show a "connection is not secure" warning on the
first visit. `make setup` already installs the certificate into the local
trust stores (best effort); to run that step alone:

```bash
make trust-certs
```

This copies `certs/tls.crt` into the system trust store (Fedora/RHEL and
Debian/Ubuntu layouts are both supported) and into every Firefox profile's
certificate database, so no browser warning appears. It needs `sudo` and, for
the Firefox part, `certutil` (`nss-tools` on Fedora/RHEL, `libnss3-tools` on
Debian/Ubuntu). To do it manually instead (Fedora/RHEL):

```bash
sudo cp certs/tls.crt /etc/pki/ca-trust/source/anchors/keylime-dashboard.crt
sudo update-ca-trust
```

Firefox keeps its own certificate store: import `certs/tls.crt` under
Settings → Privacy & Security → Certificates → View Certificates →
Authorities. `make trust-certs` automates this via `certutil` when available.

Note: re-running `make certs` regenerates the certificate, so re-run
`make trust-certs` afterwards. `make clean` removes `certs/` but not the
installed trust anchor; remove it manually if you want a fully clean slate.

### Keylime mTLS Certificates

Mount the mTLS certificates issued by your Keylime CA:

```bash
KEYLIME_CA_CERT=/path/to/keylime/cacert.crt
KEYLIME_CLIENT_CERT=/path/to/keylime/client.crt
KEYLIME_CLIENT_KEY=/path/to/keylime/client.key
```

### Database Credentials

Set a strong password and update the `DATABASE_URL` to match:

```bash
POSTGRES_PASSWORD=<strong-random-password>
DATABASE_URL=postgresql://keylime:<strong-random-password>@timescaledb:5432/keylime_dashboard
```

### Resource Limits

Add resource limits in a `compose.override.yaml`:

```yaml
services:
  backend:
    deploy:
      resources:
        limits:
          cpus: "2.0"
          memory: 512M
  timescaledb:
    deploy:
      resources:
        limits:
          cpus: "2.0"
          memory: 1G
```

### Identity Provider (OIDC)

The bundled Keycloak runs in `start-dev` mode: plain HTTP, Host-header-based
URL resolution, and default `admin`/`admin` credentials — suitable for local
development only. For production, pick one of:

**Option A — external Identity Provider (recommended):** point the backend at
your corporate IdP (Red Hat SSO, a hardened Keycloak, etc.) and drop the
local container — see
[Using an external Identity Provider](#using-an-external-identity-provider).
Set `ANONYMOUS_VIEWER=false` to require login for every request.

**Option B — harden the bundled Keycloak:** keep the service but run it in
production mode (`start --optimized`) with TLS, a fixed `KC_HOSTNAME`,
strong admin credentials, and without the demo user. This requires changes
to the `keycloak` service definition and persistent storage for the realm
database, and is intentionally out of scope of the bundled dev realm.

In both cases keep `JWT_SECRET` stable and secret: it signs all session
JWTs, and rotating it invalidates every active session.

## Air-Gapped Deployment

For environments without internet access, pre-build and transfer images as OCI archives.

**On a connected machine:**

```bash
make build
podman save -o keylime-frontend.tar keylime-webtool-frontend:latest
podman save -o keylime-backend.tar keylime-webtool-backend:latest
podman save -o timescaledb.tar docker.io/timescale/timescaledb:latest-pg16
podman save -o redis.tar docker.io/library/redis:7-alpine
podman save -o keycloak.tar quay.io/keycloak/keycloak:26.8
```

**Transfer the `.tar` files to the air-gapped host, then:**

```bash
podman load -i keylime-frontend.tar
podman load -i keylime-backend.tar
podman load -i timescaledb.tar
podman load -i redis.tar
podman load -i keycloak.tar

cp .env.example .env
# Edit .env with production values (including JWT_SECRET)
podman-compose up -d
```

## Troubleshooting

**Services won't start:**
```bash
make health          # Check which service is unhealthy
make logs ARGS="backend"   # Check specific service logs
podman ps -a         # Check container states
```

**"Permission denied" on certificate files:**

SELinux may block volume mounts. The compose file uses the `:Z` label, but if issues persist:
```bash
sudo setsebool -P container_manage_cgroup on
```

**TimescaleDB init.sql not applied:**

The init script only runs on first container start. To re-initialize:
```bash
make clean           # Removes volumes
make up              # Fresh start with init.sql
```

**Port 8443 or 8081 already in use:**

Ports `8443` (frontend) and `8081` (Keycloak) are published to the host. If
another service uses them, change `HOST_HTTPS_PORT` / `KEYCLOAK_HTTP_PORT`
in `.env` (and see [Port notes](#port-notes) for the OIDC adjustments):
```bash
HOST_HTTPS_PORT=9443
KEYCLOAK_HTTP_PORT=9081   # then also update OIDC_ISSUER_URL
make up
```

**"rootlessport listen tcp :8081: bind: address already in use" / `make health` says "not found" after a partial `make up`:**

The published ports (`8443`, `8081`) are bound on the host and shared by
every Podman instance of your user. The error means something outside this
compose project still holds the port:

- a **leaked `rootlessport` forwarder** — rootless Podman containers do not
  survive host reboots or user-session teardown, but their port forwarders
  can linger while `podman ps` still shows them `Up`; or
- a **container in another Podman instance** with a different storage root —
  e.g. an agent/IDE sandbox with its own `XDG_DATA_HOME`, or another compose
  project publishing the same port. Containers there are invisible to this
  Podman's `podman ps`.

`make down` detects both cases and kills forwarders that are not serving
any live container of this Podman, so a full cycle usually self-heals:

```bash
make down                    # stop, remove, and free the project's ports
make up
```

If it persists, find the holder and stop it at the source:

```bash
ss -tlnp | grep -E ':(8081|8443)\b'   # find the process on the port
```

Also avoid running the stack from two environments at once (e.g. a terminal
and an agent sandbox): they use separate Podman storages but the same host
ports, so only one can bind 8443/8081 at a time.

**"400 Bad Request — The plain HTTP request was sent to HTTPS port":**

The frontend serves **TLS 1.3 only** on `HOST_HTTPS_PORT` (8443). Access it
as `https://localhost:8443` — typing `127.0.0.1:8443` without the scheme
often makes the browser default to `http://`, which nginx rejects with this
error. The self-signed certificate triggers a browser warning on first
visit; accept it (the cert covers both `localhost` and `127.0.0.1`).

**Frontend crash-loops with "PEM_read_bio_X509_AUX() failed":**

The files under `certs/` are missing or were replaced by empty directories.
Podman silently auto-creates missing bind-mount sources as empty
directories, so `make clean` followed by `make up` (without `make setup`)
breaks every bind-mounted certificate path: nginx crash-loops with the PEM
error while `podman ps` keeps showing the container as `starting`.
`make up` now preflights the certificate paths and fails fast; to repair an
already-broken state:

```bash
rm -rf certs
make certs            # or: make setup
make down && make up
```

**Frontend shows "502 Bad Gateway":**

The backend hasn't finished starting. Check its health:
```bash
make health
make logs ARGS="backend"
```

**Login returns 503 or the Sign in button is missing:**

The backend could not reach Keycloak at startup (OIDC discovery runs once
per backend start). Verify Keycloak is healthy and restart the backend:
```bash
make health
podman-compose restart backend
```

**Keycloak admin console unreachable at http://localhost:8081:**

Check the container and its logs (`make logs ARGS="keycloak"`). If you
changed `KEYCLOAK_HTTP_PORT`, also update `OIDC_ISSUER_URL` in `.env` and
restart the backend.

**Backend exits immediately with "JWT_SECRET must be set":**

`make setup` generates this value; if you skipped it, add one manually:
```bash
printf '\nJWT_SECRET=%s\n' "$(openssl rand -hex 32)" >> .env
podman-compose up -d backend
```

**"Invalid parameter: redirect_uri" during login:**

The SPA origin is not registered on the Keycloak client. The bundled realm
covers `https://localhost:8443/auth/callback`; if you changed
`HOST_HTTPS_PORT`, update `OIDC_REDIRECT_URI` in `.env` and the
`redirectUris` in `config/keycloak/keylime-realm.json`, then
`make down && make up`.

## License

Apache-2.0 — see [LICENSE](LICENSE).
