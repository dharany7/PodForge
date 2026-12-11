# PodForge Operations & Troubleshooting Runbook (RHEL 9 / Rootless Podman / Quadlet)

This runbook covers day-2 operations, diagnostics, and troubleshooting for the 6-service **PodForge** stack running on **RHEL 9** with **rootless Podman + Quadlet (`systemd --user`)**, as well as local developer parity with `compose.yaml`.

> **Security note:** PodForge never stores passwords in source files, images, or documentation. All credentials are stored in `podman secret` objects (for Quadlet) or gitignored `.secrets/*` files (for Compose) and mounted read-only at `/run/secrets/*`.

---

## Service & Unit Quick Reference

| Service | Container Name | Quadlet Unit | Internal / Host Port | Health Endpoint / Check |
|---|---|---|---|---|
| PostgreSQL 16 | `podforge-postgres` | `postgres.service` | `5432` (internal only) | `pg_isready -h 127.0.0.1 -U podforge -d podforge` |
| Redis 7 | `podforge-redis` | `redis.service` | `6379` (internal only) | `redis-cli ping` (auth via `/run/secrets/redis_password`) |
| FastAPI API | `podforge-api` | `api.service` | `8000` (internal; `127.0.0.1:5678` only when debugpy enabled) | `http://127.0.0.1:8000/health` |
| Nginx Reverse Proxy | `podforge-nginx` | `nginx.service` | `8080:8080` | `http://127.0.0.1:8080/nginx-health` |
| Prometheus | `podforge-prometheus` | `prometheus.service` | `9090:9090` | `http://127.0.0.1:9090/-/healthy` |
| Grafana | `podforge-grafana` | `grafana.service` | `3000:3000` | `http://127.0.0.1:3000/api/health` |

All containers share the `podforge` bridge network defined by `podforge.network`.

---

## 1. Container Logs

### Quadlet / `systemd --user` logs
Follow logs for the API service via the user journal:
```bash
journalctl --user -u api.service -f
```

Inspect recent logs across all PodForge user services without paging:
```bash
journalctl --user -u postgres.service -u redis.service -u api.service -u nginx.service -u prometheus.service -u grafana.service --since "15 minutes ago" --no-pager
```

Use the Makefile shortcut to tail Quadlet service logs (or run the full stack verification script):
```bash
make quadlet-logs
make verify
```

### Direct Podman container logs
When troubleshooting container stdout/stderr directly (works for both Quadlet and Compose):
```bash
podman logs -f podforge-api
podman logs --tail 100 --timestamps podforge-nginx
podman logs --tail 100 podforge-postgres
```

### Compose logs (laptop / local parity)
```bash
make logs
# Or target a single service:
podman compose -f compose.yaml logs -f api
```

### Healthcheck diagnostics
If a container shows `unhealthy` or keeps restarting:
```bash
podman ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
podman inspect podforge-api --format '{{json .State.Health}}'
podman healthcheck run podforge-api
```

---

## 2. Executing into Containers

### Interactive shell in `podforge-api`
`podforge-api` runs as non-root `UID 1001` on Red Hat UBI 9 minimal with `/opt/venv/bin` on `PATH`:
```bash
podman exec -it podforge-api /bin/sh
```
Useful checks inside the container:
```sh
id
ls -la /run/secrets/
python --version
```

### Inspecting PostgreSQL (`podforge-postgres`)
Open an interactive `psql` session against database `podforge` as user `podforge`:
```bash
podman exec -it podforge-postgres psql -U podforge -d podforge
```
Useful `psql` commands:
```sql
\dt
SELECT count(*) FROM items;
SELECT id, name, description FROM items ORDER BY id DESC LIMIT 10;
\q
```
Non-interactive readiness and row-count check:
```bash
podman exec podforge-postgres pg_isready -h 127.0.0.1 -U podforge -d podforge
podman exec podforge-postgres psql -U podforge -d podforge -c "SELECT count(*) FROM items;"
```

### Inspecting Redis (`podforge-redis`) with `/run/secrets/redis_password`
`podforge-redis` enables `--requirepass` using `/run/secrets/redis_password`. Pass the password via `REDISCLI_AUTH` inside the container so it never appears on the host command line or process list:
```bash
podman exec -it podforge-redis sh -c 'REDISCLI_AUTH="$(tr -d "\r\n" < /run/secrets/redis_password)" redis-cli'
```
Non-interactive `PING` and counter lookup for `podforge:hits`:
```bash
podman exec podforge-redis sh -c 'REDISCLI_AUTH="$(tr -d "\r\n" < /run/secrets/redis_password)" redis-cli ping'
podman exec podforge-redis sh -c 'REDISCLI_AUTH="$(tr -d "\r\n" < /run/secrets/redis_password)" redis-cli GET podforge:hits'
```

### Inspecting Nginx (`podforge-nginx`)
```bash
podman exec -it podforge-nginx /bin/sh
podman exec podforge-nginx nginx -t
```

---

## 3. Inspecting Containers, Networks, Secrets, and Quadlet Generator Output

### Containers & volumes
```bash
podman ps -a
podman inspect podforge-api
podman inspect podforge-api --format '{{.Config.User}}'
podman inspect podforge-prometheus --format '{{json .Mounts}}'
podman volume ls
```
Expected named volumes (shared naming across Quadlet `.volume` units and `compose.yaml`):
- `podforge-postgres-data` (`quadlet/postgres-data.volume`)
- `podforge-redis-data` (`quadlet/redis-data.volume`)
- `podforge-prometheus-data` (`quadlet/prometheus-data.volume`)
- `podforge-grafana-data` (`quadlet/grafana-data.volume`)

### Networks
```bash
podman network ls
podman network inspect podforge
```
Confirm `"driver": "bridge"`, `"dns_enabled": true`, and that all six `podforge-*` containers appear under `containers` with assigned IPv4 addresses.

### Secrets
List secrets managed by rootless Podman:
```bash
podman secret ls
```
Expected secret names:
- `postgres_password`
- `redis_password`
- `grafana_admin_password`

Inspect metadata (without printing secret material):
```bash
podman secret inspect postgres_password
```
Verify mounted secret ownership and `0400` permissions inside the containers (`uid=1001` for `podforge-api`, `uid=472` for `podforge-grafana`, `uid=0` for `podforge-postgres` and `podforge-redis`):
```bash
podman exec podforge-api ls -la /run/secrets
podman exec podforge-grafana ls -la /run/secrets
```

### Quadlet generator output & generated systemd units
Validate Quadlet unit syntax before or after editing `~/.config/containers/systemd/*` by dry-running the RHEL 9 Quadlet user generator (or point `QUADLET_UNIT_DIRS` directly at the repo's `quadlet/` directory, which `make lint` also does when the generator is present):
```bash
/usr/lib/systemd/user-generators/podman-user-generator --dryrun
QUADLET_UNIT_DIRS="$PWD/quadlet" /usr/lib/systemd/user-generators/podman-user-generator --dryrun
```
Inspect the exact systemd unit generated from `api.container` (and any drop-in overrides):
```bash
systemctl --user cat api.service
```
Inspect active unit properties and failure states:
```bash
systemctl --user status api.service
systemctl --user show api.service -p FragmentPath -p DropInPaths -p ActiveState -p SubState
```

---

## 4. Networking Troubleshooting (`aardvark-dns` on `podforge.network`)

Rootless Podman uses **netavark** for bridge networking and **aardvark-dns** for container-to-container name resolution on custom networks (`podforge.network` -> `podforge`). Podman's default `podman` bridge does not provide DNS; containers must be attached to `podforge`.

### Verify `aardvark-dns` and DNS resolution
1. Confirm `dns_enabled: true` on the `podforge` network:
   ```bash
   podman network inspect podforge
   ```
2. Verify `aardvark-dns` is running in your user session:
   ```bash
   pgrep -u "$USER" -a aardvark-dns
   ```
3. Verify `podforge-nginx` (which includes `curl-minimal`) can resolve and reach `podforge-api:8000`:
   ```bash
   podman exec podforge-nginx curl -fsSv http://podforge-api:8000/health
   ```
4. Verify `podforge-prometheus` can resolve and scrape `podforge-api:8000/metrics`:
   ```bash
   podman exec podforge-prometheus nslookup podforge-api
   podman exec podforge-prometheus wget -qO- http://podforge-api:8000/metrics | head -n 20
   ```
   Check Prometheus target health from the host:
   ```bash
   curl -fsS http://127.0.0.1:9090/api/v1/targets
   ```
5. Verify `podforge-api` can resolve backend dependencies (`podforge-postgres`, `podforge-redis`):
   ```bash
   podman exec podforge-api python -c "import socket; print(socket.gethostbyname('podforge-postgres'), socket.gethostbyname('podforge-redis'))"
   ```

### Common fixes
- **DNS fails after a host firewall reload or manual container kill:** Reload Podman's network rules or restart the dependent units:
  ```bash
  podman network reload --all
  systemctl --user restart api.service nginx.service prometheus.service
  ```
- **API reports `503` on `/health`:** Check `podforge-postgres` and `podforge-redis` status (`make quadlet-status`) and logs, then verify secret mounts match across `postgres.container`, `redis.container`, and `api.container`.

---

## 5. Rootless Low-Port Issue (`PublishPort=80:8080`)

### Symptom
If you change `PublishPort=8080:8080` in `nginx.container` to `PublishPort=80:8080`, `nginx.service` fails to start and `journalctl --user -u nginx.service` reports:
```text
rootlessport: cannot expose privileged port 80, you can add 'net.ipv4.ip_unprivileged_port_start=80' to /etc/sysctl.conf (currently 1024), or choose a larger port number (>= 1024): listen tcp 0.0.0.0:80: bind: permission denied
```

### Root cause
Rootless Podman runs as a normal unprivileged user without `CAP_NET_BIND_SERVICE` in the host network namespace. On RHEL 9, the kernel defaults to:
```bash
sysctl net.ipv4.ip_unprivileged_port_start
# net.ipv4.ip_unprivileged_port_start = 1024
```
Any port below `1024` is rejected when `rootlessport` tries to bind on the host.

### Fix Option A (Recommended): Keep `8080:8080` + optional `firewalld` forward-port
Keep `PublishPort=8080:8080` in `~/.config/containers/systemd/nginx.container` so no kernel privilege boundary is weakened. If external clients on RHEL 9 need to reach port `80`, forward host port `80` to `8080` with `firewalld`:
```bash
sudo firewall-cmd --permanent --add-service=http
sudo firewall-cmd --permanent --add-forward-port=port=80:proto=tcp:toport=8080
sudo firewall-cmd --reload
sudo firewall-cmd --list-all
```
> **Note:** `firewalld` `forward-port` rules rewrite traffic arriving on external interfaces (`PREROUTING`). To test port `80` forwarding, connect from another host or via the VM's non-loopback IP rather than `127.0.0.1:80`. To expose `8080` directly as well, run `sudo firewall-cmd --permanent --add-port=8080/tcp && sudo firewall-cmd --reload`.

### Fix Option B: Lower `net.ipv4.ip_unprivileged_port_start=80`
If the container runtime itself must bind host port `80`:
```bash
echo 'net.ipv4.ip_unprivileged_port_start=80' | sudo tee /etc/sysctl.d/99-podforge-ports.conf
sudo sysctl --system
sysctl net.ipv4.ip_unprivileged_port_start
```
Then update `PublishPort=80:8080` in `~/.config/containers/systemd/nginx.container`, run `systemctl --user daemon-reload`, and restart `nginx.service`. Note that this sysctl applies host-wide to all unprivileged users on the VM.

---

## 6. SELinux Denial Fixed with `:Z`

### Symptom
On RHEL 9 with SELinux in `Enforcing` mode (`getenforce` -> `Enforcing`), a container with a bind mount or volume missing `:Z` fails with `Permission denied` when opening config files or data directories (for example, `podforge-prometheus` unable to read `/etc/prometheus/prometheus.yml` or `podforge-grafana` unable to read `/etc/grafana/provisioning`) even when standard Unix permissions look valid.

### How to diagnose
1. Check recent SELinux AVC denials:
   ```bash
   sudo ausearch -m AVC -ts recent
   ```
   Look for `avc:  denied` entries referencing `scontext=...container_t...` and `tcontext=...user_home_t...`.
2. Generate human-readable diagnostics (if `setroubleshoot-server` is installed):
   ```bash
   sudo sealert -a /var/log/audit/audit.log
   ```
3. Inspect the host path's SELinux label with `ls -Z`:
   ```bash
   ls -Z ~/.config/podforge/monitoring/prometheus.yml
   ```
   - **Before `:Z` (broken):** `unconfined_u:object_r:user_home_t:s0` — `container_t` processes are blocked from accessing `user_home_t`.
   - **After `:Z` (fixed):** `system_u:object_r:container_file_t:s0:c...,c...` — relabeled for container access with per-container MCS categories.

### `:Z` vs `:z`
- **`:Z` (uppercase — private unshared label):** Relabels the host file/directory with `container_file_t` and a **unique MCS category pair** so **only that single container** can access it. PodForge uses `:Z` (and `:ro,Z` for read-only monitoring configs) on all named volumes and bind mounts.
- **`:z` (lowercase — shared label):** Relabels the host file/directory with `container_file_t` **without exclusive MCS isolation**, allowing multiple containers to share the same host directory simultaneously.

> **Important safety rule:** Never apply `:Z` directly to `$HOME`, `/`, or `~/.config` because Podman recursively relabels the mounted path, which would break host user services. Always scope bind mounts to dedicated subdirectories such as `~/.config/podforge/monitoring/...`.

### Applying & verifying the fix
1. Ensure every bind mount and named volume in `quadlet/*.container` and `compose.yaml` ends with `:Z` or `:ro,Z`, e.g.:
   ```ini
   Volume=%h/.config/podforge/monitoring/prometheus.yml:/etc/prometheus/prometheus.yml:ro,Z
   ```
2. Also ensure host config files are world-readable/traversable (`chmod -R a+rX ~/.config/podforge/monitoring`) so non-root container UIDs (e.g., Grafana `UID 472`) pass POSIX checks in addition to SELinux.
3. Reload and restart the unit, then verify:
   ```bash
   systemctl --user daemon-reload
   systemctl --user restart prometheus.service grafana.service
   ls -Z ~/.config/podforge/monitoring/prometheus.yml
   sudo ausearch -m AVC -ts recent
   ```
   Confirm `container_file_t` appears on the mounted files, no new `avc: denied` records are logged, and the services report `active (running)` / `(healthy)`.

---

## 7. Remote Debugging with `debugpy`

PodForge keeps `debugpy` disabled by default (`ENABLE_DEBUGPY=false`) and does **not** expose port `5678` in `api.container` until explicitly enabled.

### Step 1A: Enable `debugpy` via Quadlet drop-in (RHEL 9 VM)
Create a systemd drop-in override for `api.container` (without editing the base unit):
```bash
mkdir -p ~/.config/containers/systemd/api.container.d
cp quadlet/debug/api-debug.conf.example ~/.config/containers/systemd/api.container.d/debug.conf
```
The drop-in file (`~/.config/containers/systemd/api.container.d/debug.conf`) sets:
```ini
[Container]
Environment=ENABLE_DEBUGPY=true
PublishPort=127.0.0.1:5678:5678
```
(Optionally add `Environment=DEBUGPY_WAIT_FOR_CLIENT=true` if you want startup to pause until the debugger attaches.)

Reload Quadlet units and restart `api.service`:
```bash
systemctl --user daemon-reload
systemctl --user restart api.service
```
Confirm `debugpy` is listening on loopback only (`127.0.0.1:5678`, never `0.0.0.0`):
```bash
journalctl --user -u api.service -n 50 --no-pager
ss -ltnp | grep 5678
```

### Step 1B: Enable `debugpy` via Compose (local dev)
`compose.yaml` maps `127.0.0.1:${DEBUGPY_PORT:-5678}:5678` on host loopback, while keeping `ENABLE_DEBUGPY` disabled (`false`) by default. Start the API service with `ENABLE_DEBUGPY=true` (via shell env or `.env`):
```bash
ENABLE_DEBUGPY=true podman compose -f compose.yaml up -d api
```

### Step 2: SSH port forward (when debugging a remote RHEL 9 VM)
Forward local port `5678` on your laptop to loopback `127.0.0.1:5678` on the RHEL 9 VM:
```bash
ssh -N -L 5678:127.0.0.1:5678 <user>@<rhel9-vm-host>
```
If `firewalld` or corporate policy blocks direct external access to `5678`, SSH tunneling keeps the debugger traffic encrypted and restricted to `127.0.0.1`.

### Step 3: Attach from VS Code
Add an attach configuration to `.vscode/launch.json`:
```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "PodForge: Attach debugpy (API)",
      "type": "debugpy",
      "request": "attach",
      "connect": {
        "host": "127.0.0.1",
        "port": 5678
      },
      "pathMappings": [
        {
          "localRoot": "${workspaceFolder}/api/app",
          "remoteRoot": "/app/app"
        }
      ],
      "justMyCode": true
    }
  ]
}
```
Set a breakpoint in `api/app/main.py`, start **PodForge: Attach debugpy (API)** in VS Code, and send a request through `http://127.0.0.1:8080/...` (or `http://localhost:8080/...`).

### Step 4: Turn debug mode back off
Always remove the debug override when finished so port `5678` is closed again:

- **Quadlet:**
  ```bash
  rm -f ~/.config/containers/systemd/api.container.d/debug.conf
  systemctl --user daemon-reload
  systemctl --user restart api.service
  ss -ltnp | grep 5678 || echo "Port 5678 closed"
  ```
- **Compose:**
  ```bash
  ENABLE_DEBUGPY=false podman compose -f compose.yaml up -d api
  ```

---

## 8. Reboot & Linger Checks

Rootless Quadlet services run under `systemd --user`. Without **lingering** enabled, `systemd --user` shuts down when your SSH session exits and will not start containers at host boot.

### Verify and enable lingering
```bash
loginctl show-user "$USER" -p Linger
```
Expected output:
```text
Linger=yes
```
If it shows `Linger=no`, enable it (already automated by `make install-quadlet`):
```bash
loginctl enable-linger "$USER"
```

### Verify active units and boot persistence
Check running user units and PodForge service health:
```bash
systemctl --user list-units --type=service
systemctl --user --failed
make quadlet-status
make verify
podman ps
```

### Troubleshooting common `systemd --user` session issues
- **`Failed to connect to bus: No medium found` (or `Operation not permitted`):**
  This happens if you switched users with `su` or `sudo -u`, which does not create a `pam_systemd` session or export `XDG_RUNTIME_DIR=/run/user/$(id -u)` and `DBUS_SESSION_BUS_ADDRESS`. Always connect directly via `ssh <user>@<rhel9-host>` (or `sudo machinectl shell <user>@`) when managing `systemctl --user`.
- **Services fail to start on boot before network is ready or image pull stalls:**
  Inspect boot logs and unit ordering:
  ```bash
  journalctl --user -b -p err
  systemctl --user status postgres.service redis.service api.service nginx.service prometheus.service grafana.service
  ```
