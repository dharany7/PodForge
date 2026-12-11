#!/usr/bin/env bash
# Non-destructive runtime verification for PodForge on RHEL 9 (rootless Podman + Quadlet).

set -euo pipefail

NGINX_URL="${NGINX_URL:-http://127.0.0.1:8080}"
PROMETHEUS_URL="${PROMETHEUS_URL:-http://127.0.0.1:9090}"
GRAFANA_URL="${GRAFANA_URL:-http://127.0.0.1:3000}"

SERVICES=(
    postgres.service
    redis.service
    api.service
    nginx.service
    prometheus.service
    grafana.service
)

CONTAINERS=(
    podforge-postgres
    podforge-redis
    podforge-api
    podforge-nginx
    podforge-prometheus
    podforge-grafana
)

SECRETS=(
    postgres_password
    redis_password
    grafana_admin_password
)

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

pass() {
    echo "[PASS] $1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

warn() {
    echo "[WARN] $1" >&2
    WARN_COUNT=$((WARN_COUNT + 1))
}

fail() {
    echo "[FAIL] $1" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "[ERROR] Required command '$1' not found in PATH." >&2
        exit 1
    fi
}

require_cmd curl
require_cmd podman
require_cmd systemctl
require_cmd loginctl

PYTHON_BIN=""
if command -v python3 >/dev/null 2>&1; then
    PYTHON_BIN="python3"
elif command -v python >/dev/null 2>&1; then
    PYTHON_BIN="python"
fi

echo "=== 1. User Linger & Systemd User Units ==="
linger_state="$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || echo "unknown")"
if [[ "$linger_state" == "yes" ]]; then
    pass "User lingering is enabled for $USER"
else
    fail "User lingering is '$linger_state' for $USER (expected 'yes'; run: loginctl enable-linger $USER)"
fi

for svc in "${SERVICES[@]}"; do
    if systemctl --user is-active --quiet "$svc"; then
        pass "systemd user unit $svc is active"
    else
        state="$(systemctl --user is-active "$svc" 2>/dev/null || true)"
        fail "systemd user unit $svc is not active (state=${state:-unknown})"
    fi
done

echo ""
echo "=== 2. Podman Secrets & Container Health ==="
for sec in "${SECRETS[@]}"; do
    if podman secret inspect "$sec" >/dev/null 2>&1; then
        pass "Podman secret $sec exists"
    else
        fail "Podman secret $sec is missing"
    fi
done

for ctr in "${CONTAINERS[@]}"; do
    if ! info="$(podman inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$ctr" 2>/dev/null)"; then
        fail "Container $ctr not found"
        continue
    fi
    status="${info%%|*}"
    health="${info#*|}"
    if [[ "$status" == "running" && "$health" == "healthy" ]]; then
        pass "Container $ctr is running and healthy"
    else
        fail "Container $ctr state is status=$status health=$health (expected running/healthy)"
    fi
done

echo ""
echo "=== 3. HTTP Endpoints via Nginx ($NGINX_URL) ==="
if nginx_health="$(curl -fsS --max-time 5 "$NGINX_URL/nginx-health" 2>/dev/null)" && [[ "$nginx_health" == *"ok"* ]]; then
    pass "GET /nginx-health returned ok"
else
    fail "GET /nginx-health failed or unexpected body"
fi

if root_json="$(curl -fsS --max-time 5 "$NGINX_URL/" 2>/dev/null)" && [[ "$root_json" == *"podforge-api"* ]]; then
    pass "GET / returned podforge-api info"
else
    fail "GET / failed or missing podforge-api service info"
fi

if api_health="$(curl -fsS --max-time 5 "$NGINX_URL/health" 2>/dev/null)"; then
    if [[ -n "$PYTHON_BIN" ]]; then
        if "$PYTHON_BIN" -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if d.get("status")=="ok" and d.get("postgres")=="ok" and d.get("redis")=="ok" else 1)' <<<"$api_health"; then
            pass "GET /health reported status=ok, postgres=ok, redis=ok"
        else
            fail "GET /health returned unexpected payload: $api_health"
        fi
    elif [[ "$api_health" == *'"status":"ok"'* || "$api_health" == *'"status": "ok"'* ]]; then
        pass "GET /health reported ok"
    else
        fail "GET /health returned unexpected payload: $api_health"
    fi
else
    fail "GET /health failed"
fi

if items_json="$(curl -fsS --max-time 5 "$NGINX_URL/items" 2>/dev/null)"; then
    if [[ -n "$PYTHON_BIN" ]]; then
        if "$PYTHON_BIN" -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(d, list) else 1)' <<<"$items_json"; then
            pass "GET /items returned a valid JSON list"
        else
            fail "GET /items did not return a JSON list"
        fi
    else
        pass "GET /items returned HTTP 200"
    fi
else
    fail "GET /items failed"
fi

if counter_json="$(curl -fsS --max-time 5 "$NGINX_URL/counter" 2>/dev/null)"; then
    if [[ "$counter_json" == *"podforge:hits"* ]]; then
        pass "GET /counter returned podforge:hits payload"
    else
        fail "GET /counter returned unexpected payload: $counter_json"
    fi
else
    fail "GET /counter failed"
fi

echo ""
echo "=== 4. Prometheus Metrics & Target Status ==="
if metrics_body="$(curl -fsS --max-time 5 "$NGINX_URL/metrics" 2>/dev/null)"; then
    expected_metrics=(
        podforge_http_requests_total
        podforge_http_request_duration_seconds
        podforge_redis_counter_value
        podforge_items_total
        podforge_dependency_up
    )
    missing_metric=0
    for m in "${expected_metrics[@]}"; do
        if [[ "$metrics_body" != *"$m"* ]]; then
            fail "GET /metrics missing expected metric: $m"
            missing_metric=1
        fi
    done
    if [[ "$missing_metric" -eq 0 ]]; then
        pass "GET /metrics exposes all expected PodForge Prometheus metrics"
    fi
else
    fail "GET /metrics failed"
fi

if curl -fsS --max-time 5 "$PROMETHEUS_URL/-/healthy" >/dev/null 2>&1; then
    pass "Prometheus /-/healthy returned HTTP 200"
else
    fail "Prometheus /-/healthy failed at $PROMETHEUS_URL"
fi

if targets_json="$(curl -fsS --max-time 5 "$PROMETHEUS_URL/api/v1/targets" 2>/dev/null)"; then
    if [[ -n "$PYTHON_BIN" ]]; then
        target_state="$("$PYTHON_BIN" -c '
import json, sys
data = json.loads(sys.stdin.read())
targets = data.get("data", {}).get("activeTargets", [])
api_targets = [t for t in targets if t.get("labels", {}).get("job") == "podforge-api"]
if not api_targets:
    print("missing")
elif any(t.get("health") == "up" for t in api_targets):
    print("up")
else:
    print(api_targets[0].get("health", "unknown"))
' <<<"$targets_json")"
        if [[ "$target_state" == "up" ]]; then
            pass "Prometheus target podforge-api is up"
        elif [[ "$target_state" == "unknown" ]]; then
            warn "Prometheus target podforge-api health is 'unknown' (first 15s scrape may still be pending)"
        else
            fail "Prometheus target podforge-api health is '$target_state'"
        fi
    elif [[ "$targets_json" == *'"job":"podforge-api"'* ]]; then
        pass "Prometheus target podforge-api is registered"
    else
        fail "Prometheus target podforge-api missing from /api/v1/targets"
    fi
else
    fail "Prometheus /api/v1/targets query failed"
fi

echo ""
echo "=== 5. Grafana Health ==="
if grafana_health="$(curl -fsS --max-time 5 "$GRAFANA_URL/api/health" 2>/dev/null)"; then
    if [[ "$grafana_health" == *"ok"* ]]; then
        pass "Grafana /api/health reported ok"
    else
        fail "Grafana /api/health returned unexpected payload: $grafana_health"
    fi
else
    fail "Grafana /api/health failed at $GRAFANA_URL"
fi

echo ""
echo "=== 6. Podman Auto-Update Dry-Run ==="
if auto_out="$(podman auto-update --dry-run 2>&1)"; then
    pass "podman auto-update --dry-run succeeded"
    if [[ -n "$auto_out" ]]; then
        echo "$auto_out"
    fi
else
    fail "podman auto-update --dry-run failed: $auto_out"
fi

echo ""
echo "=== Verification Summary ==="
echo "Passed: $PASS_COUNT | Warnings: $WARN_COUNT | Failed: $FAIL_COUNT"

if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
fi
