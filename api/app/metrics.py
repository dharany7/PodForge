"""Prometheus metrics definitions and helpers for PodForge API."""

from __future__ import annotations

from prometheus_client import Counter, Gauge, Histogram

HTTP_REQUESTS_TOTAL = Counter(
    "podforge_http_requests_total",
    "Total HTTP requests processed by PodForge API",
    ["method", "path", "status_code"],
)

HTTP_REQUEST_DURATION_SECONDS = Histogram(
    "podforge_http_request_duration_seconds",
    "HTTP request duration in seconds",
    ["method", "path"],
)

REDIS_COUNTER_VALUE = Gauge(
    "podforge_redis_counter_value",
    "Current value of the podforge:hits Redis counter",
)

ITEMS_TOTAL = Gauge(
    "podforge_items_total",
    "Total number of items stored in PostgreSQL",
)

DEPENDENCY_UP = Gauge(
    "podforge_dependency_up",
    "Availability of backend dependencies (1 = up, 0 = down)",
    ["dependency"],
)


def set_dependency_status(dependency: str, is_up: bool) -> None:
    """Update the podforge_dependency_up gauge for a named dependency."""
    DEPENDENCY_UP.labels(dependency=dependency).set(1.0 if is_up else 0.0)
