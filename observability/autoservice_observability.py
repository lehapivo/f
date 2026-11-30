import json
import logging
from datetime import datetime, timezone
from logging.handlers import RotatingFileHandler
from pathlib import Path
from time import perf_counter

from prometheus_client import CollectorRegistry, Counter, Histogram, make_asgi_app


class ObserveHttp:
    def __init__(self, app, service: str, registry: CollectorRegistry):
        self.app = app
        self.service = service
        labels = ("method", "route", "status")
        self.requests = Counter(
            "autoservice_http_requests_total", "Completed HTTP requests",
            labels, registry=registry,
        )
        self.duration = Histogram(
            "autoservice_http_request_duration_seconds", "HTTP request duration in seconds",
            labels, registry=registry,
        )
        self.logs = logging.Logger(f"{service}.http")
        handler = RotatingFileHandler(
            Path("/var/log/autoservice") / f"{service}.jsonl",
            maxBytes=5 * 1024 * 1024,
            backupCount=2,
            encoding="utf-8",
        )
        self.logs.addHandler(handler)

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope["path"] in {"/health", "/metrics", "/metrics/"}:
            await self.app(scope, receive, send)
            return

        start = perf_counter()
        status = 500

        async def observe_send(message):
            nonlocal status
            if message["type"] == "http.response.start":
                status = message["status"]
            await send(message)

        try:
            await self.app(scope, receive, observe_send)
        finally:
            duration = perf_counter() - start
            # FastAPI populates the matched route in the ASGI scope.
            route = getattr(scope.get("route"), "path", "unmatched")
            method = scope["method"]
            if method not in {"GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"}:
                method = "OTHER"
            self.requests.labels(method, route, str(status)).inc()
            self.duration.labels(method, route, str(status)).observe(duration)

            level = logging.ERROR if status >= 500 else logging.WARNING if status >= 400 else logging.INFO
            self.logs.log(level, json.dumps({
                "timestamp": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                "level": logging.getLevelName(level),
                "service": self.service,
                "method": method,
                "route": route,
                "status": status,
                "duration_ms": round(duration * 1000, 2),
            }))


def create_app():
    from app.main import app

    service = app.title.lower().split()[0]
    registry = CollectorRegistry()
    app.mount("/metrics", make_asgi_app(registry=registry))
    app.add_middleware(ObserveHttp, service=service, registry=registry)
    return app
