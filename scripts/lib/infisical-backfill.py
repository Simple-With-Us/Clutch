#!/usr/bin/env python3
"""Fetch allowlisted Clutch settings with a scoped service token into a private env file."""

import io
import json
import ipaddress
import os
import re
import shlex
import stat
import subprocess
import sys
from datetime import datetime, timezone
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit


#: Transport ceiling only; callers apply their own parsing on the body.
_TRANSPORT_CEILING = 64 * 1024 * 1024


def _infisical_get(url: str, token: str, timeout: float = 20) -> bytes:
    """One GET to Infisical through curl, returning the response body.

    Infisical's edge refuses Python-urllib clients (HTTP 403, error code
    1010, and body reads cut mid-stream), while curl is served, so this
    script no longer uses urllib for the wire.  The Authorization header
    travels in a curl config curl reads from a pipe (/dev/fd) — never in
    argv and never on disk.  Redirects are not followed:  a non-2xx status,
    a 3xx included, is raised as an HTTPError carrying its code, exactly as
    the previous no-redirect urllib opener surfaced it.  A response over
    the transport ceiling is a failure (curl exit 63 becomes a URLError),
    as is any other curl failure.  Error messages carry only a status or
    an exit code, never a body or a value.
    """
    headers = [
        ("Authorization", f"Bearer {token}"),
        ("Accept", "application/json"),
        ("User-Agent", "Clutch/infisical-backfill/1.0"),
    ]
    for _key, value in headers:
        if any(char in value for char in ('"', "\\", "\n", "\r")):
            raise URLError("a header value cannot be sent")
    config = "".join(f'header = "{key}: {value}"\n' for key, value in headers)
    config_read = None
    config_write = None
    try:
        config_read, config_write = os.pipe()
        view = memoryview(config.encode("utf-8"))
        while view:
            written = os.write(config_write, view)
            view = view[written:]
        os.close(config_write)
        config_write = None
        argv = [
            "curl",
            "-q",
            "--silent",
            "--show-error",
            "--max-time",
            "%g" % timeout,
            "--max-filesize",
            "%d" % _TRANSPORT_CEILING,
            "--request",
            "GET",
            "--write-out",
            "\n__infisical_status__:%{http_code}",
            "--config",
            "/dev/fd/%d" % config_read,
            url,
        ]
        try:
            proc = subprocess.run(
                argv,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=timeout + 5,
                pass_fds=(config_read,),
            )
        except subprocess.TimeoutExpired:
            raise URLError("the curl transport timed out") from None
        except (FileNotFoundError, PermissionError):
            raise URLError("curl is not available") from None
        except OSError:
            raise URLError("the curl transport failed") from None
    finally:
        for fd in (config_write, config_read):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
    if proc.returncode == 63:
        raise URLError("the response exceeds the size limit")
    if proc.returncode != 0:
        raise URLError("curl exited %d" % proc.returncode)
    marker = b"\n__infisical_status__:"
    split = proc.stdout.rfind(marker)
    if split < 0:
        raise URLError("the curl transport returned no status")
    try:
        status = int(proc.stdout[split + len(marker):].decode("ascii").strip())
    except ValueError:
        raise URLError("the curl transport returned no status") from None
    if not 200 <= status < 300:
        raise HTTPError(url, status, "HTTP %d" % status, {}, io.BytesIO(b""))
    body = proc.stdout[:split]
    if len(body) > _TRANSPORT_CEILING:
        raise URLError("the response exceeds the size limit")
    return body


def validated_site(site: str) -> str:
    try:
        parsed = urlsplit(site)
        hostname = parsed.hostname
        # Accessing .port also validates malformed ports and authorities.
        _ = parsed.port
    except ValueError as error:
        raise ValueError("invalid Infisical URL") from error
    if not hostname or parsed.username is not None or parsed.password is not None:
        raise ValueError("invalid Infisical URL authority")
    if parsed.path not in ("", "/") or parsed.query or parsed.fragment:
        raise ValueError("Infisical URL must be a base origin")
    if parsed.scheme == "https":
        return f"https://{parsed.netloc}"
    if parsed.scheme == "http":
        try:
            if not ipaddress.ip_address(hostname).is_loopback:
                raise ValueError("plain HTTP is allowed only for a loopback test server")
        except ValueError as error:
            raise ValueError("plain HTTP is allowed only for a literal loopback test server") from error
        return f"http://{parsed.netloc}"
    raise ValueError("Infisical URL must use HTTPS")


def service_token_matches(data: object, project: str, environment: str, secret_path: str, permission: str) -> bool:
    if not isinstance(data, dict):
        return False
    if "serviceTokenData" in data and not isinstance(data["serviceTokenData"], dict):
        return False
    metadata = data["serviceTokenData"] if "serviceTokenData" in data else data
    if not isinstance(metadata, dict):
        return False
    if metadata.get("projectId") != project:
        return False
    if "workspace" in metadata and metadata.get("workspace") != project:
        return False
    expires_at = metadata.get("expiresAt")
    if expires_at is not None:
        if not isinstance(expires_at, str):
            return False
        try:
            expiry = datetime.fromisoformat(expires_at.replace("Z", "+00:00"))
        except ValueError:
            return False
        if expiry.tzinfo is None or expiry <= datetime.now(timezone.utc):
            return False
    permissions = metadata.get("permissions")
    scopes = metadata.get("scopes")
    if permissions != [permission] or not isinstance(scopes, list) or len(scopes) != 1:
        return False
    scope = scopes[0]
    return (
        isinstance(scope, dict)
        and set(scope) == {"secretPath", "environment"}
        and scope.get("secretPath") == secret_path
        and scope.get("environment") == environment
    )


def verify_service_token(site: str, token: str, project: str, environment: str, secret_path: str, permission: str) -> bool:
    try:
        metadata = json.loads(_infisical_get(f"{site}/api/v2/service-token", token, timeout=20))
    except Exception:
        return False
    return service_token_matches(metadata, project, environment, secret_path, permission)


def main() -> int:
    token = os.environ.get("INFISICAL_TOKEN", "").strip()
    project = os.environ.get("INFISICAL_PROJECT_ID", "").strip() or os.environ.get("CLUTCH_INFISICAL_PROJECT_ID", "").strip()
    output = os.environ.get("CLUTCH_INFISICAL_OUTPUT_FILE", "")
    site = os.environ.get("CLUTCH_INFISICAL_URL") or os.environ.get("INFISICAL_SITE_URL") or "https://app.infisical.com"
    keys = os.environ.get("CLUTCH_MANAGED_KEYS", "").split()
    if not token:
        print("clutch-infisical-env: no read service token — keeping process environment", file=sys.stderr)
        return 0
    if not token.startswith("st.") or not 20 <= len(token) <= 2048 or any(ch.isspace() for ch in token):
        print("clutch-infisical-env: read service token is invalid — keeping process environment", file=sys.stderr)
        return 0
    if not project or not output:
        print("clutch-infisical-env: project ID or private output file is missing — keeping process environment", file=sys.stderr)
        return 0
    try:
        site = validated_site(site)
    except ValueError:
        print("clutch-infisical-env: Infisical URL is invalid or unsafe — keeping process environment", file=sys.stderr)
        return 0
    try:
        if stat.S_IMODE(os.stat(output).st_mode) & 0o077:
            print("clutch-infisical-env: output file permissions are too broad — keeping process environment", file=sys.stderr)
            return 0
    except OSError:
        print("clutch-infisical-env: private output file is unavailable — keeping process environment", file=sys.stderr)
        return 0

    if not verify_service_token(site, token, project, "prod", "/", "read"):
        print("clutch-infisical-env: service token scope verification failed — keeping process environment", file=sys.stderr)
        return 0

    query = urlencode({
        "workspaceId": project,
        "environment": "prod",
        "secretPath": "/",
        "recursive": "false",
        "include_imports": "false",
        "expandSecretReferences": "false",
    })
    try:
        data = json.loads(_infisical_get(f"{site}/api/v3/secrets/raw?{query}", token, timeout=20))
    except HTTPError as error:
        print(f"clutch-infisical-env: secrets fetch failed (HTTP {error.code}) — keeping process environment", file=sys.stderr)
        return 0
    except (URLError, TimeoutError, OSError, ValueError):
        print("clutch-infisical-env: secrets fetch failed — keeping process environment", file=sys.stderr)
        return 0

    if not isinstance(data, dict) or not isinstance(data.get("secrets"), list):
        print("clutch-infisical-env: secrets response was invalid — keeping process environment", file=sys.stderr)
        return 0
    # Validate the whole snapshot before emitting any shell statements.
    values = {}
    for item in data["secrets"]:
        if not isinstance(item, dict):
            print("clutch-infisical-env: invalid snapshot entry — keeping process environment", file=sys.stderr)
            return 0
        key, value = item.get("secretKey"), item.get("secretValue")
        if not isinstance(key, str) or not key or key in values or not isinstance(value, str) or "\0" in value:
            print("clutch-infisical-env: invalid snapshot entry — keeping process environment", file=sys.stderr)
            return 0
        values[key] = value
    if any(not re.fullmatch(r"[A-Z_][A-Z0-9_]*", key) for key in keys):
        print("clutch-infisical-env: invalid managed key list — keeping process environment", file=sys.stderr)
        return 0
    filled = []
    removed = []
    exports = []
    for key in keys:
        if key in values:
            exports.append(f"export {key}={shlex.quote(values[key])}\n")
            filled.append(key)
        elif key in os.environ:
            exports.append(f"unset {key}\n")
            removed.append(key)
    try:
        with open(output, "w", encoding="utf-8") as env_file:
            env_file.writelines(exports)
    except OSError:
        print("clutch-infisical-env: could not write the private output file — keeping process environment", file=sys.stderr)
        return 1 # The wrapper must not source a partial output file.
    if filled:
        print("clutch-infisical-env: backfilled from Infisical: " + " ".join(filled), file=sys.stderr)
    if removed:
        print("clutch-infisical-env: removed managed keys absent from Infisical: " + " ".join(removed), file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
