#!/usr/bin/env python3
# =============================================================================
# serverapi.py — dashboard API + command router for
# TheDisciple9149's Server Builder 1.1.0 (finalized Dec 17, 2026;
# unreleased — nothing here is on GitHub yet).
#
# WHAT IT IS
#   A small stdlib-only Python HTTPS service. It is the one door that the
#   phone app (1.2), the voice assistant (1.2) and any future client talk
#   to. Two halves:
#
#     GET  /api/v1/status          read-only machine/service snapshot
#     GET  /api/v1/commands        the allowlist (names, tiers, descriptions)
#     POST /api/v1/command         {"intent": "mc.restart", "source": "app"}
#     POST /api/v1/command/confirm {"token": "..."}   (tier 2 second step)
#     GET  /api/v1/audit?limit=50  recent audit records
#     GET  /api/v1/fingerprint     TLS cert SHA-256 fingerprint (no data,
#                                  no auth — for pinning during pairing)
#     GET  /healthz                unauthenticated liveness (no data)
#
# DECIDED Dec 17, 2026 (Liam): port 8443, TLS from day one, tier 2 is
# confirm-only (no PIN in 1.1), the command list below is PROVISIONAL —
# Liam will pitch the final list later — the dashboard starts reading
# this API in 1.2 (not 1.1), and guest tokens are a later version (see
# guest-tokens-dropin.py beside this file; it is NOT imported or wired
# in here, on purpose, until Liam says when).
#
# SECURITY MODEL (see outline)
#   * Allowlist, never shell. Only named intents in COMMANDS can run, each
#     mapped to a fixed argv list. Request data is never executed.
#   * Risk tiers: 0 read-only, 1 reversible (auth), 2 destructive/physical
#     (auth + explicit confirmation step with a short-lived token).
#     Confirm-only in 1.1; PIN/biometric can layer on in the app later.
#   * TLS from day one. The installer generates a self-signed cert; the
#     app pins its SHA-256 fingerprint (printed at install, shown by the
#     `fingerprint` subcommand and /api/v1/fingerprint). Plain HTTP is
#     REFUSED: if the cert/key are missing or unreadable the service
#     exits instead of falling back. The only exception is the explicit
#     developer flag --allow-plain-http-dev (or allow_plain_http=1 /
#     TD_API_ALLOW_PLAIN_HTTP=1), for localhost dummy tests only.
#   * Per-device bearer tokens from pairing. Tokens are stored HASHED
#     (sha256) in the config; the plaintext is shown once at pairing.
#   * Binds to the LAN address by default, never 0.0.0.0 unless configured.
#     Remote access is Tailscale/VPN only. Never port-forward this.
#   * Every command attempt (allowed, refused, confirmed) is audit-logged.
#   * Runs as its own unprivileged user (serverapi). Privileged intents go
#     through a sudoers allowlist of exact commands (see api-module.sh).
#
# CONFIG: /etc/thedisciple-server/api.conf (key=value, see api.conf.example)
#   bind, port, tls_cert, tls_key, allow_plain_http, audit_log,
#   token.<device>=sha256:<hex>, dry_run_commands
# Env overrides for testing: TD_API_CONFIG, TD_API_BIND, TD_API_PORT,
#   TD_API_AUDIT, TD_API_TLS_CERT, TD_API_TLS_KEY,
#   TD_API_ALLOW_PLAIN_HTTP=1 (dev only),
#   TD_API_DRY_RUN=1 (commands print instead of executing),
#   TD_API_TOKEN=<plaintext> (dev device token, hashed in memory).
#
# SUBCOMMANDS
#   serverapi.py                        run the service (TLS)
#   serverapi.py pair <device>          mint a device token (shown once)
#   serverapi.py fingerprint            print the TLS cert fingerprint
#   serverapi.py --allow-plain-http-dev run without TLS (dev/localhost only)
# =============================================================================
import hashlib
import hmac
import json
import os
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs

VERSION = "1.1.0"
CONFIG_PATH = Path(os.environ.get("TD_API_CONFIG", "/etc/thedisciple-server/api.conf"))
DEFAULT_TLS_CERT = "/etc/thedisciple-server/api.crt"
DEFAULT_TLS_KEY = "/etc/thedisciple-server/api.key"

# --- The allowlist -----------------------------------------------------------
# intent -> (tier, description, argv). argv None = handled internally.
# Tier 0 read-only, 1 reversible, 2 destructive/physical (confirm required).
# Adding a command = adding a line here + a sudoers line if it needs root.
# That is deliberate: new powers are reviewed in code, never invented by a
# client, a voice model, or an LLM.
#
# PROVISIONAL (Dec 17, 2026): this is the draft list. Liam will pitch the
# final 1.1 command list later; do not treat these intents as settled.
COMMANDS = {
    "server.status":   (0, "Health snapshot", None),
    "mc.status":       (0, "Minecraft service state", ["systemctl", "is-active", "minecraft"]),
    "media.status":    (0, "Jellyfin service state", ["systemctl", "is-active", "jellyfin"]),
    "backup.last":     (0, "Last backup time", None),
    "mc.restart":      (1, "Restart Minecraft", ["sudo", "-n", "systemctl", "restart", "minecraft"]),
    "media.restart":   (1, "Restart Jellyfin", ["sudo", "-n", "systemctl", "restart", "jellyfin"]),
    "backup.now":      (1, "Run backup now", ["sudo", "-n", "/usr/local/bin/backup-server.sh"]),
    "server.update-check": (1, "Check for updates (report only)",
                            ["sudo", "-n", "/usr/local/bin/serverupdate", "--check-only"]),
    "server.shutdown": (2, "Shut down the server", ["sudo", "-n", "systemctl", "poweroff"]),
    "server.reboot":   (2, "Reboot the server", ["sudo", "-n", "systemctl", "reboot"]),
    # Workshop-era intents slot in here later, e.g.:
    # "workshop.lockdown": (2, "Lock down workshop", ["sudo","-n","/usr/local/bin/workshop-lockdown.sh"]),
}
CONFIRM_TTL_SECONDS = 60


def load_config(path=CONFIG_PATH):
    cfg = {"bind": "127.0.0.1", "port": "8443",
           "tls_cert": DEFAULT_TLS_CERT, "tls_key": DEFAULT_TLS_KEY,
           "allow_plain_http": "0",
           "audit_log": "/var/log/thedisciple-server/api-audit.log",
           "dry_run_commands": "0"}
    tokens = {}
    try:
        for line in Path(path).read_text().splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k, v = k.strip(), v.strip()
            if k.startswith("token."):
                tokens[k[6:]] = v  # device -> "sha256:<hex>"
            else:
                cfg[k] = v
    except FileNotFoundError:
        pass
    cfg["bind"] = os.environ.get("TD_API_BIND", cfg["bind"])
    cfg["port"] = os.environ.get("TD_API_PORT", cfg["port"])
    cfg["audit_log"] = os.environ.get("TD_API_AUDIT", cfg["audit_log"])
    cfg["tls_cert"] = os.environ.get("TD_API_TLS_CERT", cfg["tls_cert"])
    cfg["tls_key"] = os.environ.get("TD_API_TLS_KEY", cfg["tls_key"])
    if os.environ.get("TD_API_ALLOW_PLAIN_HTTP") == "1":
        cfg["allow_plain_http"] = "1"
    if os.environ.get("TD_API_DRY_RUN") == "1":
        cfg["dry_run_commands"] = "1"
    # Test/dev convenience: TD_API_TOKEN=plaintext registers device "dev".
    if os.environ.get("TD_API_TOKEN"):
        tokens["dev"] = "sha256:" + hashlib.sha256(
            os.environ["TD_API_TOKEN"].encode()).hexdigest()
    cfg["tokens"] = tokens
    return cfg


CFG = load_config()
_pending = {}  # confirm token -> (intent, device, expiry)


def audit(event, **fields):
    rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "event": event, **fields}
    try:
        p = Path(CFG["audit_log"])
        p.parent.mkdir(parents=True, exist_ok=True)
        with p.open("a") as f:
            f.write(json.dumps(rec) + "\n")
    except OSError as e:
        print(f"audit log failed: {e}", file=sys.stderr)
    return rec


def check_token(header):
    """Return device name for a valid Bearer token, else None."""
    if not header or not header.startswith("Bearer "):
        return None
    digest = hashlib.sha256(header[7:].strip().encode()).hexdigest()
    for device, stored in CFG["tokens"].items():
        want = stored.split(":", 1)[-1]
        if hmac.compare_digest(digest, want):
            return device
    return None



# --- TLS ---------------------------------------------------------------------
def cert_fingerprint(cert_path=None):
    """SHA-256 fingerprint (plain lowercase hex) of the PEM cert, or None.

    This is the value the app pins: it must match the fingerprint of the
    cert the TLS handshake actually presents, and the one printed at
    install time.
    """
    path = cert_path or CFG["tls_cert"]
    try:
        pem = Path(path).read_text()
        der = ssl.PEM_cert_to_DER_cert(pem)
    except (OSError, ValueError):
        return None
    return hashlib.sha256(der).hexdigest()


def format_fingerprint(hex_digest):
    """Colon-separated uppercase form, matching `openssl x509 -fingerprint`."""
    if not hex_digest:
        return None
    return ":".join(hex_digest[i:i + 2].upper()
                    for i in range(0, len(hex_digest), 2))


def make_tls_context():
    """Build the server TLS context, or exit with a plain explanation.

    No silent fallback: missing/unreadable cert or key is a hard error
    unless the explicit dev flag allowed plain HTTP (handled in main).
    """
    cert, key = CFG["tls_cert"], CFG["tls_key"]
    for label, path in (("certificate", cert), ("private key", key)):
        if not Path(path).is_file():
            raise SystemExit(
                f"ERROR: TLS {label} not found: {path}\n"
                "The API refuses to serve plain HTTP. Re-run the api module "
                "(serverupdate) to generate a self-signed cert, or point "
                "tls_cert/tls_key in api.conf at a real cert/key. "
                "For a localhost dummy test only: --allow-plain-http-dev")
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    try:
        ctx.load_cert_chain(certfile=cert, keyfile=key)
    except (OSError, ssl.SSLError) as e:
        raise SystemExit(
            f"ERROR: could not load TLS cert/key ({cert}, {key}): {e}\n"
            "The API refuses to serve plain HTTP. Fix the cert/key (check "
            "permissions: key must be readable by the serverapi user, "
            "mode 0640 root:serverapi) and restart.") from e
    return ctx


# --- Status collection (dashboard-style, graceful degradation) ---------------
def _read(path):
    try:
        return Path(path).read_text()
    except OSError:
        return ""


def _service_state(unit):
    if not shutil.which("systemctl"):
        return "unknown"
    r = subprocess.run(["systemctl", "is-active", unit],
                       capture_output=True, text=True, timeout=5)
    return r.stdout.strip() or "unknown"


def collect_status():
    mem = {}
    for line in _read("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        if k in ("MemTotal", "MemAvailable"):
            mem[k] = int(v.split()[0]) * 1024
    load = _read("/proc/loadavg").split()[:3]
    disk = shutil.disk_usage("/")
    media_disk = None
    if os.path.ismount("/mnt/media"):
        d = shutil.disk_usage("/mnt/media")
        media_disk = {"total": d.total, "used": d.used, "free": d.free}
    cpu_model = ""
    for line in _read("/proc/cpuinfo").splitlines():
        if line.startswith("model name"):
            cpu_model = line.split(":", 1)[1].strip()
            break
    last_backup = None
    bdir = Path("/mnt/media/backups")
    if bdir.is_dir():
        archives = sorted(bdir.glob("server-*.tar.gz"))
        if archives:
            last_backup = time.strftime(
                "%Y-%m-%dT%H:%M:%S%z",
                time.localtime(archives[-1].stat().st_mtime))
    return {
        "version": VERSION,
        "hostname": socket.gethostname(),
        "uptime_seconds": float((_read("/proc/uptime").split() or [0])[0]),
        "cpu": {"model": cpu_model, "cores": os.cpu_count(),
                "load": [float(x) for x in load] if load else []},
        "ram": {"total": mem.get("MemTotal"), "available": mem.get("MemAvailable")},
        "disk_root": {"total": disk.total, "used": disk.used, "free": disk.free},
        "disk_media": media_disk,
        "services": {"minecraft": _service_state("minecraft"),
                     "jellyfin": _service_state("jellyfin")},
        "last_backup": last_backup,
        "tls_fingerprint_sha256": cert_fingerprint(),
    }


def run_command(intent, device, source):
    tier, desc, argv = COMMANDS[intent]
    if argv is None:
        result = {"ok": True, "intent": intent, "desc": desc,
                  "output": collect_status() if intent == "server.status"
                            else {"last_backup": collect_status()["last_backup"]}}
        audit("command", intent=intent, tier=tier, device=device,
              source=source, ok=True)
        return 200, result
    if CFG["dry_run_commands"] == "1":
        audit("command", intent=intent, tier=tier, device=device,
              source=source, ok=True, dry_run=True, argv=argv)
        return 200, {"ok": True, "intent": intent, "desc": desc,
                     "dry_run": True, "would_run": argv}
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=120)
        ok = r.returncode == 0
        audit("command", intent=intent, tier=tier, device=device,
              source=source, ok=ok, returncode=r.returncode)
        return (200 if ok else 500), {
            "ok": ok, "intent": intent, "desc": desc,
            "returncode": r.returncode,
            "output": (r.stdout + r.stderr).strip()[-2000:]}
    except (OSError, subprocess.TimeoutExpired) as e:
        audit("command", intent=intent, tier=tier, device=device,
              source=source, ok=False, error=str(e))
        return 500, {"ok": False, "intent": intent, "error": str(e)}


class Handler(BaseHTTPRequestHandler):
    server_version = "TheDiscipleServerAPI/" + VERSION

    def log_message(self, fmt, *args):  # quiet; audit log is the record
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _device(self):
        return check_token(self.headers.get("Authorization", ""))

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/healthz":
            return self._send(200, {"ok": True, "version": VERSION})
        if u.path == "/api/v1/fingerprint":
            # Unauthenticated by design: a fingerprint is public (the TLS
            # handshake itself presents the cert), and a client needs it
            # to verify pinning before it has a token. No other data here.
            fp = cert_fingerprint()
            return self._send(200, {
                "ok": fp is not None, "version": VERSION,
                "hostname": socket.gethostname(),
                "tls_fingerprint_sha256": fp,
                "tls_fingerprint_sha256_colon": format_fingerprint(fp)})
        device = self._device()
        if not device:
            audit("auth_refused", path=u.path, ip=self.client_address[0])
            return self._send(401, {"ok": False, "error": "unauthorized"})
        if u.path == "/api/v1/status":
            return self._send(200, {"ok": True, "status": collect_status()})
        if u.path == "/api/v1/commands":
            return self._send(200, {"ok": True, "commands": [
                {"intent": k, "tier": v[0], "desc": v[1]}
                for k, v in sorted(COMMANDS.items())]})
        if u.path == "/api/v1/audit":
            try:
                limit = int(parse_qs(u.query).get("limit", ["50"])[0])
            except ValueError:
                limit = 50
            limit = max(1, min(limit, 500))
            lines = _read(CFG["audit_log"]).splitlines()[-limit:]
            return self._send(200, {"ok": True, "audit":
                                    [json.loads(x) for x in lines if x.strip()]})
        return self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        device = self._device()
        if not device:
            audit("auth_refused", path=u.path, ip=self.client_address[0])
            return self._send(401, {"ok": False, "error": "unauthorized"})
        try:
            length = int(self.headers.get("Content-Length", 0))
            body = json.loads(self.rfile.read(length) or b"{}")
        except (ValueError, json.JSONDecodeError):
            return self._send(400, {"ok": False, "error": "bad JSON"})

        if u.path == "/api/v1/command":
            intent = body.get("intent", "")
            source = body.get("source", "unknown")
            if intent not in COMMANDS:
                audit("command_refused", intent=intent, device=device,
                      source=source, reason="unknown intent")
                return self._send(403, {"ok": False,
                                        "error": f"unknown intent refused: {intent}"})
            tier, desc, _ = COMMANDS[intent]
            if tier == 2:
                # Tier 2 = confirm-only (decided Dec 17, 2026; no PIN in 1.1).
                token = secrets.token_urlsafe(24)
                _pending[token] = (intent, device, time.time() + CONFIRM_TTL_SECONDS)
                audit("confirm_requested", intent=intent, device=device,
                      source=source)
                return self._send(202, {
                    "ok": False, "needs_confirmation": True,
                    "prompt": f"Confirm: {desc}?",
                    "confirm_token": token,
                    "expires_in": CONFIRM_TTL_SECONDS})
            code, result = run_command(intent, device, source)
            return self._send(code, result)

        if u.path == "/api/v1/command/confirm":
            token = body.get("confirm_token", body.get("token", ""))
            entry = _pending.pop(token, None)
            if not entry or entry[2] < time.time() or entry[1] != device:
                audit("confirm_refused", device=device)
                return self._send(403, {"ok": False,
                                        "error": "invalid or expired confirmation"})
            code, result = run_command(entry[0], device,
                                       body.get("source", "unknown"))
            return self._send(code, result)

        return self._send(404, {"ok": False, "error": "not found"})


def pair(device):
    """Mint a token for a device; print config line. Plaintext shown once."""
    token = secrets.token_urlsafe(32)
    digest = hashlib.sha256(token.encode()).hexdigest()
    print(f"Device: {device}")
    print(f"Token (shown once, enter it in the app): {token}")
    print(f"Add to {CONFIG_PATH}:")
    print(f"token.{device}=sha256:{digest}")
    fp = cert_fingerprint()
    if fp:
        print("Server TLS fingerprint (the app pins this; it must match "
              "what the app shows during pairing):")
        print(f"  SHA256 {format_fingerprint(fp)}")
    else:
        print(f"WARNING: no TLS cert found at {CFG['tls_cert']} \u2014 the API "
              "will refuse to start until the api module generates one.")


def print_fingerprint():
    fp = cert_fingerprint()
    if not fp:
        print(f"ERROR: no readable TLS cert at {CFG['tls_cert']}",
              file=sys.stderr)
        return 1
    print(f"Certificate: {CFG['tls_cert']}")
    print(f"SHA256 fingerprint: {format_fingerprint(fp)}")
    print(f"SHA256 fingerprint (plain hex): {fp}")
    print("Pin this exact fingerprint in the app for this server. If it "
          "ever changes and you did not regenerate the cert, do not "
          "accept the new one \u2014 something is wrong or in the middle.")
    return 0


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == "pair":
        pair(argv[1] if len(argv) > 1 else "device")
        return 0
    if argv and argv[0] == "fingerprint":
        return print_fingerprint()
    if argv and argv[0] in ("--help", "-h"):
        print("usage: serverapi.py [pair <device> | fingerprint | "
              "--allow-plain-http-dev]")
        print("  (no args)               run the HTTPS service (TLS, port 8443)")
        print("  pair <device>           mint a device token (shown once)")
        print("  fingerprint             print the TLS cert SHA-256 fingerprint")
        print("  --allow-plain-http-dev  plain HTTP, localhost dummy tests only")
        return 0
    allow_plain = CFG["allow_plain_http"] == "1"
    if "--allow-plain-http-dev" in argv:
        allow_plain = True
        argv.remove("--allow-plain-http-dev")
    if argv:
        print(f"ERROR: unknown argument(s): {' '.join(argv)}", file=sys.stderr)
        return 2

    bind, port = CFG["bind"], int(CFG["port"])
    if not CFG["tokens"]:
        print("WARNING: no device tokens configured; all API calls will "
              "be refused. Run: serverapi.py pair <device>", file=sys.stderr)
    ctx = None if allow_plain else make_tls_context()  # fail before binding
    httpd = ThreadingHTTPServer((bind, port), Handler)
    if allow_plain:
        print("WARNING: plain HTTP dev mode (--allow-plain-http-dev). "
              "Localhost dummy tests only \u2014 never on the LAN.",
              file=sys.stderr)
        audit("startup", bind=bind, port=port, version=VERSION, tls=False,
              plain_http_dev=True)
        print(f"serverapi {VERSION} listening on http://{bind}:{port} "
              f"(PLAIN HTTP DEV, dry_run_commands={CFG['dry_run_commands']})")
    else:
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        fp = cert_fingerprint()
        audit("startup", bind=bind, port=port, version=VERSION, tls=True,
              tls_fingerprint_sha256=fp)
        print(f"serverapi {VERSION} listening on https://{bind}:{port} "
              f"(TLS, dry_run_commands={CFG['dry_run_commands']})")
        print(f"TLS SHA256 fingerprint: {format_fingerprint(fp)}")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
