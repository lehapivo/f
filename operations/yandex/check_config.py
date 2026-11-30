"""Validate GitHub Actions settings without printing credentials."""

import json
import os
import re
from urllib.parse import urlsplit


REQUIRED = (
    "YC_KEYS",
    "YC_REGISTRY_ID",
    "YC_FOLDER_ID",
    "YC_CONTAINER_NAME",
    "YC_SA_ID",
    "ENV_POSTGRES_URL",
    "ENV_AMQP_URL",
)


def validate(settings):
    issues = {name: "missing" for name in REQUIRED if not settings.get(name, "").strip()}
    if "YC_KEYS" not in issues:
        try:
            key = json.loads(settings["YC_KEYS"])
            if any(not isinstance(key[name], str) or not key[name].strip()
                   for name in ("id", "service_account_id", "private_key")):
                raise ValueError
        except (ValueError, TypeError, KeyError):
            issues["YC_KEYS"] = "expected an authorized service account key in JSON"

    if "YC_CONTAINER_NAME" not in issues and not re.fullmatch(
        r"[a-z][a-z0-9-]{1,61}[a-z0-9]", settings["YC_CONTAINER_NAME"]
    ):
        issues["YC_CONTAINER_NAME"] = "expected a valid Serverless Containers name"

    for name, schemes in (
        ("ENV_POSTGRES_URL", {"postgresql", "postgresql+psycopg2"}),
        ("ENV_AMQP_URL", {"amqp", "amqps"}),
    ):
        if name in issues:
            continue
        value = settings[name]
        try:
            url = urlsplit(value)
            port = url.port
            if (re.search(r"\s", value) or url.scheme not in schemes
                    or not url.hostname or url.hostname in {"localhost", "postgres", "rabbitmq", "::1", "0.0.0.0"}
                    or url.hostname.startswith("127.")
                    or port == 0 or (name == "ENV_POSTGRES_URL" and url.path in {"", "/"})):
                raise ValueError
        except ValueError:
            issues[name] = "expected a URL reachable from the cloud container"

    return issues


def main():
    enabled = os.environ.get("DEPLOY_ENABLED") == "true"
    issues = validate(os.environ)
    lines = [f"Yandex Cloud deploy enabled: {str(enabled).lower()}"]
    if issues:
        lines.extend(f"{name}: {reason}" for name, reason in issues.items())
    else:
        lines.append("All required settings are present and pass local validation.")
    summary = "\n".join(lines) + "\n"
    print(summary, end="")
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a", encoding="utf-8") as report:
            report.write("### Yandex Cloud configuration\n\n")
            report.writelines(f"- {line}\n" for line in lines)
    return int(enabled and bool(issues))


if __name__ == "__main__":
    raise SystemExit(main())
