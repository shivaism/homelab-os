"""Shared env-file and HTTP request helpers for AI automation scripts."""

from __future__ import annotations

import http.client
import json
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


class TransientHttpError(RuntimeError):
    """Raised when an HTTP request still fails with a retryable status after retries."""

    def __init__(self, message: str, status: int) -> None:
        super().__init__(message)
        self.status = status


def parse_env_file(path: Path) -> dict[str, str]:
    """Parse KEY=VALUE lines from an env file, stripping surrounding quotes."""
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return values
    for raw_line in lines:
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
            val = val[1:-1]
        values[key] = val
    return values


def api_request(
    method: str,
    url: str,
    token: str | None = None,
    headers: dict[str, str] | None = None,
    payload: dict | None = None,
    timeout: int = 30,
    ok_statuses: tuple[int, ...] = (200, 204),
    retry_statuses: tuple[int, ...] = (),
    retry_delays: tuple[float, ...] = (2.0, 5.0),
) -> tuple[int, str]:
    """Execute a JSON HTTP request, bypassing proxies for loopback targets."""
    req_headers: dict[str, str] = {}
    if token is not None:
        req_headers["Authorization"] = f"Bearer {token}"
    if headers:
        req_headers.update(headers)
    data: bytes | None = None
    if payload is not None:
        req_headers["Content-Type"] = "application/json"
        data = json.dumps(payload).encode("utf-8")
    parsed_host = urllib.parse.urlsplit(url).hostname
    opener = (
        urllib.request.build_opener(urllib.request.ProxyHandler({}))
        if parsed_host in ("127.0.0.1", "localhost", "::1")
        else urllib.request.build_opener()
    )
    max_attempts = (len(retry_delays) + 1) if retry_statuses else 1
    for attempt in range(max_attempts):
        req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
        try:
            with opener.open(req, timeout=timeout) as resp:
                status = resp.status
                body = resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            if exc.code in ok_statuses:
                return exc.code, ""
            err_body = exc.read().decode("utf-8", errors="replace").strip()
            detail = f": {err_body[:200]}" if err_body else ""
            if exc.code in retry_statuses:
                if attempt < len(retry_delays):
                    time.sleep(retry_delays[attempt])
                    continue
                raise TransientHttpError(
                    f"{method} {url} failed with HTTP {exc.code}{detail}", exc.code
                ) from exc
            raise RuntimeError(f"{method} {url} failed with HTTP {exc.code}{detail}") from exc
        except (urllib.error.URLError, TimeoutError, OSError, http.client.HTTPException) as exc:
            raise RuntimeError(f"{method} {url} failed: {exc}") from exc
        if status not in ok_statuses:
            raise RuntimeError(f"{method} {url} returned unexpected HTTP {status}")
        return status, body
    raise AssertionError("unreachable")
