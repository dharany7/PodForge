# PodForge

**PodForge** is a production-styled, 6-service containerized application stack designed for **RHEL 9** using **rootless Podman**, **Quadlet (`systemd --user`)**, **Red Hat UBI 9 multi-stage Containerfiles**, **SELinux (`:Z`)**, **Podman secrets**, and **Prometheus + Grafana** observability — with full local developer parity via `compose.yaml`.

---

## Architecture & 6-Service Overview

```text
                      ┌─────────────────────────────────────────┐
                      │       podforge bridge network           │
                      │       (netavark + aardvark-dns)         │
                      │                                         │
Host :8080 ──────────▶│  podforge-nginx (UBI 9, UID 1001)       │
                      │     │ /nginx-health (local)             │
                      │     ▼ proxy_pass http://podforge-api:8000
                      │  podforge-api (FastAPI, UBI 9, UID 1001)│◀──── Optional SSH tunnel
                      │     │                │                  │      127.0.0.1:5678 (debugpy)
                      │     ▼                ▼                  │
                      │  podforge-postgres   podforge-redis     │
                      │  (postgres:16-alpine)(redis:7-alpine)   │
                      │                                         │
Host :9090 ──────────▶│  podforge-prometheus ──scrape /metrics──┼──▶ podforge-api:8000
                      │     ▲                                   │
Host :3000 ──────────▶│  podforge-grafana                       │
                      └─────────────────────────────────────────┘
```

| Service | Container Name | Quadlet Unit | Base / Image | Host / Internal Ports | Storage & Secrets |
|---|---|---|---|---|---|
| **Nginx** | `podforge-nginx` | `nginx.service` | Multi-stage UBI 9 (`ubi9/ubi` -> `ubi9/ubi-minimal`, `USER 1001`) | `8080:8080` | Stateless reverse proxy; `/nginx-health` local check |
| **API** | `podforge-api` | `api.service` | Multi-stage UBI 9 (`ubi9/python-312` -> `ubi9/ubi-minimal`, `USER 1001`) | `8000` internal (`127.0.0.1:5678` only when debugpy enabled) | Mounts `postgres_password` and `redis_password` (`uid=1001,mode=0400`) |
| **PostgreSQL** | `podforge-postgres` | `postgres.service` | `docker.io/library/postgres:16-alpine` | `5432` internal | `podforge-postgres-data` (`:Z`); `postgres_password` (`uid=0,mode=0400`) |
| **Redis** | `podforge-redis` | `redis.service` | `docker.io/library/redis:7-alpine` | `6379` internal | `podforge-redis-data` (`:Z`); `redis_password` (`uid=0,mode=0400`) |
| **Prometheus** | `podforge-prometheus` | `prometheus.service` | `quay.io/prometheus/prometheus:v2.55.1` | `9090:9090` | `podforge-prometheus-data` (`:Z`); `prometheus.yml` (`:ro,Z`) |
| **Grafana** | `podforge-grafana` | `grafana.service` | `docker.io/grafana/grafana:11.3.0` | `3000:3000` | `podforge-grafana-data` (`:Z`); `grafana-provisioning` (`:ro,Z`); `grafana_admin_password` (`uid=472,mode=0400`) |

### FastAPI Endpoints (`api/app/main.py`)
- `GET /` — Service name, version, and endpoint index JSON
- `GET /health` — Probes PostgreSQL (`SELECT 1`) and Redis (`PING`), returning HTTP `200` (`{"status": "ok", ...}`) or `503` (`{"status": "degraded", ...}`)
- `GET /items`, `POST /items` (`201`), `GET /items/{item_id}`, `PUT /items/{item_id}`, `DELETE /items/{item_id}` — PostgreSQL CRUD (`items` table auto-created via `CREATE TABLE IF NOT EXISTS` with startup retry + lazy fallback)
- `POST /counter/hit`, `GET /counter` — Atomically increments / reads Redis key `podforge:hits`
- `GET /metrics` — Prometheus text exposition metrics (`podforge_http_requests_total`, `podforge_http_request_duration_seconds`, `podforge_redis_counter_value`, `podforge_items_total`, `podforge_dependency_up`)

---

## Repository Layout

```text
PodForge/
├── .env.example
├── .gitignore
├── Makefile
├── README.md
├── compose.yaml
├── api/
│   ├── .containerignore
│   ├── Containerfile
│   ├── requirements.txt
│   ├── app/
│   │   ├── __init__.py
│   │   ├── config.py
│   │   ├── db.py
│   │   ├── main.py
│   │   ├── metrics.py
│   │   └── redis_client.py
│   └── tests/
│       ├── __init__.py
│       └── test_api.py
├── docs/
│   └── runbook.md
├── monitoring/
│   ├── prometheus.yml
│   └── grafana-provisioning/
│       ├── dashboards/
│       │   ├── dashboard.yml
│       │   └── podforge-dashboard.json
│       └── datasources/
│           └── datasource.yml
├── nginx/
│   ├── .containerignore
│   ├── Containerfile
│   └── nginx.conf
├── quadlet/
│   ├── api.container
│   ├── grafana-data.volume
│   ├── grafana.container
│   ├── nginx.container
│   ├── podforge.network
│   ├── postgres-data.volume
│   ├── postgres.container
│   ├── prometheus-data.volume
│   ├── prometheus.container
│   ├── redis-data.volume
│   ├── redis.container
│   └── debug/
│       └── api-debug.conf.example
└── scripts/
    └── verify-stack.sh
```

---

## Prerequisites

For RHEL 9 production-style Quadlet deployment:
- **RHEL 9** with SELinux in `Enforcing` mode (`getenforce`)
- **Rootless container toolchain:** `podman`, `skopeo`, and optionally `buildah` (`sudo dnf install -y podman skopeo buildah make openssl`)
- **Quay.io account** for publishing `podforge-api` and `podforge-nginx` images (defaults to `QUAY_USER=dharany7`; override via `QUAY_USER=<your-username>`)
- **Systemd user session & lingering:** Connect directly via `ssh <user>@<rhel9-host>` (not `su`/`sudo -u`, so `pam_systemd` initializes `XDG_RUNTIME_DIR`) and enable lingering (`loginctl enable-linger "$USER"`, automated by `make install-quadlet`)

For local developer laptop parity:
- `podman` (with `podman compose`) or `docker compose`, `make`, `openssl`, and `curl`

---

## Build & Push to Quay.io with `skopeo`

Both application images use **multi-stage Red Hat UBI 9 Containerfiles** running as non-root `USER 1001`:
- `api/Containerfile`: builds Python wheels on `registry.access.redhat.com/ubi9/python-312:latest`, then installs them offline (`--no-index`) into `/opt/venv` on `registry.access.redhat.com/ubi9/ubi-minimal:latest` with `libpq`.
- `nginx/Containerfile`: validates `nginx.conf` on `registry.access.redhat.com/ubi9/ubi:latest`, then installs `nginx` + `curl-minimal` on `registry.access.redhat.com/ubi9/ubi-minimal:latest` with `1001:0` permissions and `nginx -t` build-time validation.

Build locally (using `podman build` by default, or `buildah bud` via `BUILDER=buildah`):
```bash
make build
# Or with buildah and a version tag:
make build BUILDER=buildah IMAGE_TAG=v1.0.0
```

Authenticate to Quay.io and copy both images from `containers-storage` to `quay.io/$(QUAY_USER)` using `skopeo`:
```bash
skopeo login quay.io
make push QUAY_USER=<your-quay-user>
```
*(If your Quay.io repositories are private rather than public, ensure your rootless Podman registry credentials are stored for `systemd --user` / `podman auto-update` pulls.)*

---

## Secrets Setup (Zero Hardcoded Passwords)

PodForge contains **no hardcoded passwords** anywhere in source code, Containerfiles, Compose, Quadlet units, or documentation.

Generate random credentials and populate both local Compose secret files and rootless Podman secrets:
```bash
make secrets
```
What `make secrets` does:
1. Creates `.secrets/` (`chmod 700`, gitignored in `.gitignore`) and generates `postgres_password`, `redis_password`, and `grafana_admin_password` with `openssl rand -base64 24` (`chmod 0444` so mapped non-root UIDs in rootless Compose can read the mounted files).
2. Creates rootless Podman secrets (`podman secret create`) for `postgres_password`, `redis_password`, and `grafana_admin_password` when `podman` is installed.

Runtime secret consumption:
- `api/app/config.py` reads `/run/secrets/postgres_password` and `/run/secrets/redis_password` (`POSTGRES_PASSWORD_FILE` / `REDIS_PASSWORD_FILE`), raising a `RuntimeError` if missing or empty.
- Quadlet units mount each secret read-only (`mode=0400`) with exact container-UID ownership (`uid=0` for `postgres`/`redis` entrypoints, `uid=1001` for `api`, `uid=472` for `grafana`).

---

## Rootless Quadlet Deployment (RHEL 9)

1. Install Quadlet units (`quadlet/*.{network,volume,container}`) into `~/.config/containers/systemd/` and monitoring configs into `~/.config/podforge/monitoring/` (with `chmod -R a+rX`), reload `systemd --user`, and enable lingering:
   ```bash
   make install-quadlet QUAY_USER=<your-quay-user>
   ```
2. Start all 6 rootless services in dependency order:
   ```bash
   make quadlet-up
   ```
3. Check service status and follow logs:
   ```bash
   make quadlet-status
   make quadlet-logs
   ```
4. Stop services cleanly when needed:
   ```bash
   make quadlet-down
   ```

### Automatic Image Updates (`AutoUpdate=registry`)
Every `.container` unit specifies `AutoUpdate=registry`. Preview pending image updates or enable Podman's systemd user auto-update timer:
```bash
podman auto-update --dry-run
systemctl --user enable --now podman-auto-update.timer
```

For full day-2 operations, SELinux troubleshooting, rootless low-port (`80` vs `8080`) guidance, `aardvark-dns` checks, and `debugpy` remote debugging over SSH, see [docs/runbook.md](docs/runbook.md).

---

## Developer Laptop Parity (`compose.yaml`)

`compose.yaml` mirrors the 6-service Quadlet topology locally using local image builds for `api` and `nginx`, `depends_on` with `condition: service_healthy`, `:ro,Z` SELinux bind mounts, and `./.secrets/*`:

```bash
cp .env.example .env   # optional: customize ports or ENABLE_DEBUGPY=true
make secrets
make up
make logs
```

To enable `debugpy` locally on `127.0.0.1:5678`:
```bash
ENABLE_DEBUGPY=true podman compose -f compose.yaml up -d api
```
Tear down the Compose stack (add `-v` only if you want to wipe volumes):
```bash
make down
```

---

## Monitoring (Prometheus & Grafana)

- **Prometheus** (`http://127.0.0.1:9090`): configured via `monitoring/prometheus.yml` (`scrape_interval: 15s`) to scrape `podforge-api:8000/metrics` and `localhost:9090`.
- **Grafana** (`http://127.0.0.1:3000`): username `admin` (`GF_SECURITY_ADMIN_USER=admin`), password stored in `grafana_admin_password` (locally in `.secrets/grafana_admin_password`).
- **Auto-provisioned assets:**
  - Datasource: `monitoring/grafana-provisioning/datasources/datasource.yml` (`uid: prometheus`, `http://podforge-prometheus:9090`)
  - Dashboard provider & JSON: `monitoring/grafana-provisioning/dashboards/dashboard.yml` and `podforge-dashboard.json` (folder `PodForge`, title `PodForge Overview`, `schemaVersion: 39`) featuring 6 panels:
    1. **Total Request Count** (`sum(podforge_http_requests_total)`)
    2. **Redis Counter** (`podforge_redis_counter_value`)
    3. **PostgreSQL Items Count** (`podforge_items_total`)
    4. **Dependency Health** (`podforge_dependency_up`)
    5. **Request Rate by Endpoint** (`sum by (path, status_code) (rate(podforge_http_requests_total[1m]))`)
    6. **API Request Latency (p95)** (`histogram_quantile(0.95, sum by (le) (rate(podforge_http_request_duration_seconds_bucket[5m])))`)

---

## Verification Checklist & VM Reboot Test

### Automated Stack Verification
Run the non-destructive RHEL 9 verification script:
```bash
make verify
# Equivalent to: bash scripts/verify-stack.sh
```
`scripts/verify-stack.sh` verifies:
- `loginctl show-user "$USER" -p Linger` reports `yes`
- All 6 `systemd --user` units (`postgres.service` through `grafana.service`) are `active`
- All 3 Podman secrets (`postgres_password`, `redis_password`, `grafana_admin_password`) exist
- All 6 containers (`podforge-*`) are `running` and `healthy`
- HTTP endpoints through Nginx (`http://127.0.0.1:8080/nginx-health`, `/`, `/health`, `/items`, `/counter`, `/metrics`) return valid payloads
- Prometheus `/-/healthy` and `/api/v1/targets` show `podforge-api` is `up`
- Grafana `/api/health` is `ok`
- `podman auto-update --dry-run` succeeds

### Functional CRUD & Metrics Smoke Test
```bash
curl -fsS http://127.0.0.1:8080/health
curl -fsS -X POST http://127.0.0.1:8080/items \
  -H 'Content-Type: application/json' \
  -d '{"name":"rhel9-test","description":"persisted across reboot"}'
curl -fsS http://127.0.0.1:8080/items
curl -fsS -X POST http://127.0.0.1:8080/counter/hit
curl -fsS http://127.0.0.1:8080/metrics | grep -E 'podforge_(items_total|redis_counter_value|dependency_up)'
```

### Step-by-Step RHEL 9 VM Reboot Persistence Test
1. **Seed state before reboot:** Run the smoke test above (`POST /items` and `POST /counter/hit`) and record the returned item ID and `hits` count.
2. **Verify pre-reboot readiness:** Confirm `loginctl show-user "$USER" -p Linger` outputs `Linger=yes`, and run `make verify`.
3. **Reboot the RHEL 9 VM:**
   ```bash
   sudo reboot
   ```
4. **Verify boot-time startup without manual intervention:**
   - Optional pre-login check (if port `8080/tcp` is opened in `firewalld`): from another machine, run `curl -fsS http://<rhel9-vm-ip>:8080/health` *before* logging into SSH to prove `systemd --user` started the stack automatically at boot.
   - Reconnect via SSH (`ssh <user>@<rhel9-vm-ip>`) and inspect units & containers:
     ```bash
     make quadlet-status
     podman ps
     make verify
     ```
5. **Confirm data persistence across the reboot:**
   ```bash
   curl -fsS http://127.0.0.1:8080/items
   curl -fsS http://127.0.0.1:8080/counter
   ```
   Confirm the seeded PostgreSQL item and Redis `podforge:hits` value are intact from `podforge-postgres-data` and `podforge-redis-data`.

---

## Interview Talking Points

- **Rootless Podman vs. Docker daemon:** Podman uses a daemonless fork/exec architecture running inside unprivileged user namespaces (`subuid`/`subgid`) rather than a root-privileged `dockerd` socket. Compromising a container does not equate to host root, and `systemd --user` supervises each container directly without a central daemon single point of failure.
- **Quadlet vs. legacy `podman generate systemd`:** `podman generate systemd` is deprecated and generates static unit files that drift when flags or images change. Quadlet uses concise, declarative `.container`, `.network`, and `.volume` files in `~/.config/containers/systemd/` that `podman-user-generator` translates dynamically on `daemon-reload` and boot, supporting systemd drop-ins (`api.container.d/debug.conf`), dependency ordering, and `AutoUpdate=registry`.
- **What `:Z` does (SELinux):** On RHEL 9 with SELinux `Enforcing`, host files in a user's home directory have context `user_home_t`, which `container_t` processes are denied from accessing (`avc: denied`). Mounting with `:Z` tells Podman to relabel the target to `container_file_t` with a container-exclusive MCS category pair (versus `:z` for a shared label across multiple containers).
- **How secrets stay out of the image and repository:** No credentials exist in `Containerfile` layers, `ENV` defaults, `.env.example`, `compose.yaml`, or `quadlet/*.container`. `make secrets` generates random 24-byte base64 tokens with `openssl` into gitignored `.secrets/` and `podman secret` objects. Containers receive read-only tmpfs mounts at `/run/secrets/*` owned by the exact runtime UID (`1001` for FastAPI, `472` for Grafana, `0` for Postgres/Redis startup), and `api/app/config.py` fails fast with `RuntimeError` if a secret is missing or empty.

---

## Verification Scope: Local Checks vs. RHEL 9 VM Runtime

### Verified locally on the Windows development host
- Python bytecode compilation (`python -m py_compile`) and AST syntax checks across `api/app/*.py` and `api/tests/*.py`
- JSON syntax validation (`python -m json.tool`) on `monitoring/grafana-provisioning/dashboards/podforge-dashboard.json`
- Bash syntax validation (`bash -n`) on `scripts/verify-stack.sh`
- Cross-file static audit confirming consistent service/container/network/volume names, endpoints, PromQL metrics, secret names, zero hardcoded passwords, and documentation parity with the files on disk

### Requires a RHEL 9 VM (or Linux container host) to execute at runtime
- Full `pytest` / `unittest` suite execution of `api/tests/test_api.py` (dependencies in `api/requirements.txt` are installed inside the UBI 9 image build, not on the Windows host)
- Multi-stage `podman build` / `buildah bud` image builds (`api/Containerfile`, `nginx/Containerfile`) and `skopeo copy` pushes to `quay.io`
- `systemd --user` Quadlet generation (`/usr/lib/systemd/user-generators/podman-user-generator --dryrun`), `loginctl enable-linger`, SELinux `:Z` relabeling (`ausearch`, `ls -Z`), `aardvark-dns` resolution, `scripts/verify-stack.sh` (`make verify`), `podman auto-update --dry-run`, `debugpy` attach, and the VM reboot persistence test
