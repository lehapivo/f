"""Check that each service's HTTP traffic reaches Prometheus and Loki."""

import json
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import urlopen

SERVICES = (
    "clients", "appointments", "orders", "diagnostics",
    "repairs", "warehouse", "billing", "payments",
)
PROMETHEUS = "http://127.0.0.1:9090/api/v1/query"
LOKI = "http://127.0.0.1:3100/loki/api/v1/query_range"


def query(url, **params):
    with urlopen(f"{url}?{urlencode(params)}", timeout=5) as response:
        return json.load(response)["data"]["result"]


def wait_for(label, condition):
    until = time.monotonic() + 90
    reason = "no matching data"
    while time.monotonic() < until:
        try:
            if condition():
                return
        except (URLError, TimeoutError) as exc:
            reason = str(exc)
        time.sleep(2)
    raise AssertionError(f"{label}: {reason}")


def make_requests():
    for port, service in enumerate(SERVICES, start=8001):
        for path, expected in [("/openapi.json", 200), ("/__pr10_missing__", 404)]:
            try:
                with urlopen(f"http://127.0.0.1:{port}{path}", timeout=8) as response:
                    actual = response.status
            except HTTPError as exc:
                actual = exc.code
                exc.close()
            if actual != expected:
                raise AssertionError(f"{service}{path}: expected {expected}, got {actual}")


def main():
    wait_for("Prometheus targets", lambda: {
        row["metric"]["service"] for row in query(PROMETHEUS, query='up{job="autoservice"}')
        if row["value"][1] == "1"
    } == set(SERVICES))

    start = time.time_ns()
    make_requests()
    expected = {(service, status) for service in SERVICES for status in ("200", "404")}
    wait_for("HTTP metrics for all services", lambda: expected <= {
        (row["metric"]["service"], row["metric"]["status"])
        for row in query(
            PROMETHEUS, query='autoservice_http_requests_total{method="GET",status=~"200|404"}',
        )
        if float(row["value"][1]) > 0
    })

    def error_logs_arrived():
        streams = query(
            LOKI, query='{job="autoservice",level="WARNING"} | json | status = 404',
            start=start, limit=1000,
        )
        return set(SERVICES) <= {
            json.loads(line)["service"] for stream in streams for _, line in stream["values"]
        }

    wait_for("Loki warning entries for all services", error_logs_arrived)
    print(f"Prometheus: {len(SERVICES)} targets, HTTP 200 and 404 metrics for every service.")
    print(f"Loki: structured HTTP 404 log entries for all {len(SERVICES)} services.")


if __name__ == "__main__":
    main()
