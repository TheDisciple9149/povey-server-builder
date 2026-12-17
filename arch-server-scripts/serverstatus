#!/usr/bin/env python3
# =============================================================================
# serverstatus -- fullscreen status dashboard for TheDisciple9149's Server
# Builder 1.0.0. Installed to /usr/local/bin; also runnable from the repo.
#
# WHY PYTHON (project rule: Bash first, Python only where Bash can't):
#   Bash cannot do a usable fullscreen TUI with a working command prompt --
#   no curses, no clean raw-mode line editing with history/scrollback while
#   panels refresh around it. So this one script is Python 3, standard
#   library only (curses). Everything else in the builder stays Bash.
#
# MODES
#   serverstatus            fullscreen curses dashboard (default)
#   serverstatus --once     print one text snapshot and exit
#   serverstatus --check    print service health lines; exit 0 only if the
#                           Minecraft and media services are both active
#   serverstatus --help     this help
#   Non-terminal stdout (pipe/cron) automatically falls back to --once.
#
# DATA (everything degrades gracefully when absent -- this runs fine on a
# laptop, VM, or container with no server installed):
#   Minecraft service state, manifest (version / vanilla-or-modded / mods),
#   players from the server log, last backup, cached update notices,
#   RAM + DIMM detail, network, services, GPU/CPU, storage, uptime/kernel.
#   No passwords are ever read or displayed.
#
# KEYS (dashboard)
#   Type in the Command Prompt panel; Enter runs the command for real.
#   Builtins: help, check, backup, restart, restore, clear, cd, quit/exit.
#   Anything else runs in the shell. Up/Down = history, PgUp/PgDn =
#   scrollback, Ctrl-C = cancel/kill, Ctrl-Q or F10 = quit dashboard
#   (a plain "q" typed in the prompt is just text).
# =============================================================================

import curses
import getpass
import json
import os
import platform
import queue
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from datetime import datetime

CONFIG_DIR = (os.environ.get("TD_CONFIG_DIR")
              or os.environ.get("CONFIG_DIR")
              or "/etc/thedisciple-server")
MANIFEST_PATH = os.path.join(CONFIG_DIR, "minecraft-manifest.json")
MC_LATEST_PATH = os.path.join(CONFIG_DIR, "mc-latest.json")
MC_DIR = os.environ.get("TD_MINECRAFT_DIR", "/srv/minecraft")
MC_LOG = os.path.join(MC_DIR, "logs", "latest.log")
BACKUP_DIR = "/mnt/media/backups"
MEDIA_MOUNT = "/mnt/media"

MC_SERVICE = "minecraft.service"
MEDIA_SERVICE = "jellyfin.service"
AI_SERVICE = "ai-image.service"
BACKUP_TIMER = "backup.timer"

# A rendered line is a list of (text, colour-name-or-None) segments, so the
# same panel content can be drawn by curses and printed as plain/ANSI text.
ANSI = {"green": "\033[32m", "yellow": "\033[33m", "red": "\033[31m",
        "cyan": "\033[36m", "bold": "\033[1m", "dim": "\033[2m"}


def seg(text, colour=None):
    return [(str(text), colour)]


def cat(*parts):
    out = []
    for part in parts:
        if isinstance(part, str):
            out.append((part, None))
        else:
            out.extend(part)
    return out


def kv(label, value, colour=None, label_width=20):
    dots = "." * max(3, label_width - len(label))
    return cat("  %s %s  " % (label, dots), seg(value, colour))


def bar(pct, width=20):
    pct = max(0.0, min(100.0, pct or 0.0))
    filled = int(round(width * pct / 100.0))
    return "[" + "#" * filled + "-" * (width - filled) + "]"


def fmt_bytes(n):
    if n is None:
        return "unknown"
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(n) < 1024 or unit == "TiB":
            return "%.1f %s" % (n, unit)
        n /= 1024.0


def fmt_duration(seconds):
    if seconds is None or seconds < 0:
        return "unknown"
    seconds = int(seconds)
    days, rem = divmod(seconds, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, secs = divmod(rem, 60)
    if days:
        return "%dd %02d:%02d:%02d" % (days, hours, minutes, secs)
    return "%02d:%02d:%02d" % (hours, minutes, secs)


# ---------------------------------------------------------------------------
# Small cached command runner: dashboard refreshes must never hang or hammer.
# ---------------------------------------------------------------------------
_cmd_cache = {}


def run_cmd(args, timeout=1.5, ttl=0):
    """Run a command, return (returncode-or-None, stdout). Never raises."""
    key = tuple(args)
    now = time.monotonic()
    if ttl and key in _cmd_cache and now - _cmd_cache[key][0] < ttl:
        return _cmd_cache[key][1]
    if not shutil.which(args[0]):
        result = (None, "")
    else:
        try:
            proc = subprocess.run(args, capture_output=True, text=True,
                                  timeout=timeout)
            result = (proc.returncode, proc.stdout.strip())
        except Exception:
            result = (None, "")
    if ttl:
        _cmd_cache[key] = (now, result)
    return result


def read_file(path, limit=None):
    try:
        with open(path, "rb") as fh:
            if limit:
                fh.seek(0, os.SEEK_END)
                size = fh.tell()
                fh.seek(max(0, size - limit))
            return fh.read().decode("utf-8", "replace")
    except OSError:
        return None


def load_json(path):
    text = read_file(path)
    if not text:
        return None
    try:
        data = json.loads(text)
        return data if isinstance(data, dict) else None
    except ValueError:
        return None


# ---------------------------------------------------------------------------
# Data gathering. Every function returns Nones/"unknown" instead of failing.
# ---------------------------------------------------------------------------
def service_state(name):
    rc, out = run_cmd(["systemctl", "is-active", name], ttl=1.0)
    state = out.splitlines()[0].strip() if out else ""
    if state in ("active", "inactive", "failed", "activating",
                 "deactivating", "reloading"):
        return state
    return "unknown"


def service_uptime(name):
    """Seconds since the service entered active state, or None."""
    rc, out = run_cmd(["systemctl", "show", name,
                       "-p", "ActiveEnterTimestampMonotonic", "--value"],
                      ttl=5.0)
    try:
        entered_us = int(out)
    except (TypeError, ValueError):
        return None
    if entered_us <= 0:
        return None
    boot = read_file("/proc/uptime")
    try:
        uptime_s = float(boot.split()[0])
    except (AttributeError, IndexError, ValueError):
        return None
    return max(0.0, uptime_s - entered_us / 1e6)


def load_manifest():
    raw = load_json(MANIFEST_PATH)
    if raw is None:
        return None
    version = (raw.get("version") or raw.get("minecraft_version")
               or raw.get("mc_version") or raw.get("server_version"))
    kind = str(raw.get("type") or raw.get("edition")
               or raw.get("loader") or raw.get("server_type") or "").lower()
    loader = str(raw.get("loader") or "").lower()
    if kind == "vanilla":
        edition, modded = "Vanilla", False
    elif kind in ("modded", "fabric", "forge", "neoforge", "quilt"):
        name = loader or (kind if kind != "modded" else "")
        edition = "Modded" + (" (%s)" % name.capitalize() if name else "")
        modded = True
    else:
        edition, modded = (kind.capitalize() or "unknown"), None
    mods = raw.get("mods") or []
    if isinstance(mods, dict):
        mods = [dict({"name": k}, **(v if isinstance(v, dict) else {}))
                for k, v in mods.items()]
    mods = [m for m in mods if isinstance(m, dict)]
    return {"version": str(version) if version else None,
            "edition": edition, "modded": modded, "mods": mods,
            "world": raw.get("world") or raw.get("level_name"),
            "raw": raw}


def server_properties():
    props = {}
    text = read_file(os.path.join(MC_DIR, "server.properties"))
    if text:
        for line in text.splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                key, _, value = line.partition("=")
                props[key.strip()] = value.strip()
    return props


def mc_players():
    """(count-or-None, [names]) from joins/leaves in the tail of the log."""
    text = read_file(MC_LOG, limit=2 * 1024 * 1024)
    if text is None:
        return None, []
    online = {}
    count = None
    for line in text.splitlines():
        m = re.search(r"There are (\d+) of a max of \d+ players online", line)
        if m:
            count = int(m.group(1))
            continue
        m = re.search(r"([A-Za-z0-9_]{3,16}) joined the game", line)
        if m:
            online[m.group(1)] = True
            continue
        m = re.search(r"([A-Za-z0-9_]{3,16}) left the game", line)
        if m:
            online.pop(m.group(1), None)
    names = sorted(online)
    return (count if count is not None else len(names)), names


def last_backup():
    """(description, age_seconds) for the newest entry under the backup dir."""
    newest, newest_mtime = None, None
    for base in (BACKUP_DIR, os.path.join(BACKUP_DIR, "minecraft")):
        try:
            entries = os.listdir(base)
        except OSError:
            continue
        for entry in entries:
            path = os.path.join(base, entry)
            try:
                mtime = os.path.getmtime(path)
            except OSError:
                continue
            if newest_mtime is None or mtime > newest_mtime:
                newest, newest_mtime = entry, mtime
    if newest is None:
        return None, None
    when = datetime.fromtimestamp(newest_mtime)
    today = datetime.now().date()
    if when.date() == today:
        desc = "today %s" % when.strftime("%H:%M")
    else:
        desc = when.strftime("%Y-%m-%d %H:%M")
    return "%s  (%s)" % (desc, newest), time.time() - newest_mtime


def update_lines(manifest):
    """Update panel lines. Vanilla: notice from the cached mc-latest.json,
    HIGHLY RECOMMENDED when exactly one release behind, a stronger warning
    when further behind. Modded: per-mod flags only -- a modded server
    version update is never suggested."""
    lines = []
    if manifest is None:
        lines.append(seg("  No manifest found -- update state unknown.",
                         "yellow"))
        lines.append(seg("  (looked in %s)" % MANIFEST_PATH, "dim"))
        return lines
    version = manifest["version"]
    if manifest["modded"]:
        lines.append(seg("  Modded server: server-version updates are "
                         "manual and are never suggested here.", "dim"))
        mods = manifest["mods"]
        stale = [m for m in mods if m.get("update_available")]
        if not mods:
            lines.append(seg("  Mod updates .......  no mod data in manifest",
                             "yellow"))
        elif not stale:
            lines.append(seg("  [OK] All %d mods up to date (per manifest)."
                             % len(mods), "green"))
        else:
            lines.append(seg("  [!] %d of %d mods have updates available:"
                             % (len(stale), len(mods)), "yellow"))
            for mod in stale[:8]:
                name = mod.get("name") or mod.get("id") or "unknown mod"
                cur = mod.get("version") or "?"
                new = (mod.get("latest_version") or mod.get("new_version")
                       or mod.get("available_version"))
                lines.append(seg("        - %s  %s%s" % (
                    name, cur, " -> %s" % new if new else ""), "yellow"))
            if len(stale) > 8:
                lines.append(seg("        ... and %d more" % (len(stale) - 8),
                                 "yellow"))
            lines.append(seg("  Run:  serverupdate   (backs up first)"))
        return lines
    if manifest["modded"] is None:
        lines.append(seg("  Edition unknown -- cannot check updates safely.",
                         "yellow"))
        return lines
    # Vanilla.
    lines.append(kv("Mod updates", "n/a  (vanilla server)", label_width=16))
    cache = load_json(MC_LATEST_PATH)
    if not cache:
        lines.append(seg("  Update check ......  no cached version data",
                         "yellow"))
        lines.append(seg("  (run serverupdate to check for a new release)",
                         "dim"))
        return lines
    latest = (cache.get("latest") or cache.get("latest_version")
              or cache.get("latest_stable") or cache.get("stable")
              or cache.get("version"))
    if not latest:
        lines.append(seg("  Update check ......  cache has no latest version",
                         "yellow"))
        return lines
    latest = str(latest)
    if version and latest == version:
        lines.append(seg("  [OK] Vanilla %s is the latest release." % version,
                         "green"))
        return lines
    behind = None
    for field in ("versions_behind", "releases_behind", "behind"):
        if isinstance(cache.get(field), int):
            behind = cache[field]
            break
    versions = (cache.get("versions") or cache.get("releases")
                or cache.get("stable_versions") or [])
    version_ids = [str(v.get("id") or v.get("version")) if isinstance(v, dict)
                   else str(v) for v in versions]
    if behind is None and version and version in version_ids:
        behind = version_ids.index(version)  # list is newest-first
    previous = (cache.get("previous") or cache.get("previous_version")
                or cache.get("second_latest") or cache.get("second_newest"))
    if behind is None and previous and version and str(previous) == version:
        behind = 1
    lines.append(seg("  [!] Vanilla %s is available." % latest, "yellow"))
    if behind == 1:
        lines.append("       You are running %s -- the second-newest release."
                     % (version or "unknown"))
        lines.append(seg("       >>> HIGHLY RECOMMENDED: update to %s <<<"
                         % latest, "green"))
        lines.append("       Vanilla + one version behind = safest update "
                     "there is.")
    elif behind and behind > 1:
        lines.append("       You are running %s -- %d releases behind."
                     % (version or "unknown", behind))
        lines.append(seg("       >>> WARNING: more than one version behind. "
                         "<<<", "red"))
        lines.append(seg("       Update soon -- bigger jumps raise the risk "
                         "of world", "red"))
        lines.append(seg("       breakage, and old versions miss security "
                         "fixes.", "red"))
    else:
        lines.append("       You are running %s." % (version or "unknown"))
        lines.append(seg("       Update when ready; a current vanilla server "
                         "is the", "yellow"))
        lines.append(seg("       easiest kind to keep current.", "yellow"))
    lines.append("       Run:  serverupdate   (backs up the world first)")
    return lines


_dimms_cache = None


def dimm_detail(total_bytes):
    """[(label, size_text)] from dmidecode if permitted, else generic sticks."""
    global _dimms_cache
    if _dimms_cache is not None:
        return _dimms_cache
    sticks = []
    rc, out = run_cmd(["dmidecode", "-t", "memory"], timeout=3)
    if rc == 0 and out:
        current = {}
        for line in out.splitlines() + ["Memory Device"]:
            stripped = line.strip()
            if stripped == "Memory Device":
                size = current.get("Size", "")
                if size and "No Module" not in size:
                    speed = (current.get("Configured Memory Speed")
                             or current.get("Speed") or "")
                    label = current.get("Locator") or "DIMM %d" % (len(sticks) + 1)
                    detail = size + (", %s" % speed if speed
                                     and "Unknown" not in speed else "")
                    sticks.append((label, detail))
                current = {}
            elif ":" in stripped:
                key, _, value = stripped.partition(":")
                current[key.strip()] = value.strip()
    if not sticks:
        # Generic sticks sized from total RAM (no root / no dmidecode).
        total_gib = (total_bytes or 0) / float(1024 ** 3)
        count = 4 if total_gib >= 16 else 2 if total_gib >= 4 else 1
        each = total_gib / count if total_gib else 0
        labels = ["DIMM A1", "DIMM A2", "DIMM B1", "DIMM B2"]
        sticks = [(labels[i] if i < len(labels) else "DIMM %d" % (i + 1),
                   "%.0f GiB (generic)" % each if each else "generic")
                  for i in range(count)]
    _dimms_cache = sticks
    return sticks


def ram_info():
    info = {}
    text = read_file("/proc/meminfo") or ""
    values = {}
    for line in text.splitlines():
        m = re.match(r"(\w+):\s+(\d+)\s*kB", line)
        if m:
            values[m.group(1)] = int(m.group(2)) * 1024
    total = values.get("MemTotal")
    available = values.get("MemAvailable", values.get("MemFree"))
    if total and available is not None:
        used = total - available
        info = {"total": total, "used": used,
                "pct": 100.0 * used / total if total else 0.0}
    info["sticks"] = dimm_detail(total)
    return info


def network_info():
    info = {"iface": None, "ip": None, "type": "unknown", "ssid": None,
            "connected": False, "secured": None}
    rc, out = run_cmd(["ip", "route", "show", "default"], ttl=5.0)
    m = re.search(r"\bdev\s+(\S+)", out or "")
    if m:
        info["iface"] = m.group(1)
    if not info["iface"]:
        routes = read_file("/proc/net/route") or ""
        for line in routes.splitlines()[1:]:
            fields = line.split()
            if len(fields) > 2 and fields[1] == "00000000":
                info["iface"] = fields[0]
                break
    iface = info["iface"]
    if iface:
        rc, out = run_cmd(["ip", "-o", "-4", "addr", "show", "dev", iface],
                          ttl=5.0)
        m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)", out or "")
        if m:
            info["ip"] = m.group(1)
        operstate = (read_file("/sys/class/net/%s/operstate" % iface)
                     or "").strip()
        info["connected"] = bool(info["ip"]) and operstate != "down"
        if os.path.isdir("/sys/class/net/%s/wireless" % iface):
            info["type"] = "WiFi"
        elif iface == "lo":
            info["type"] = "Loopback"
        else:
            rc, out = run_cmd(["iw", "dev", iface, "link"], ttl=5.0)
            info["type"] = "WiFi" if rc == 0 and "Connected" in out \
                else "Ethernet"
        if info["type"] == "WiFi":
            rc, out = run_cmd(["iw", "dev", iface, "link"], ttl=5.0)
            m = re.search(r"SSID:\s*(.+)", out or "")
            if m:
                info["ssid"] = m.group(1).strip()
            if not info["ssid"]:
                # SSID only -- never ask nmcli for any secret/password field.
                rc, out = run_cmd(["nmcli", "-t", "-f", "active,ssid",
                                   "dev", "wifi"], ttl=5.0)
                for line in (out or "").splitlines():
                    if line.startswith("yes:"):
                        info["ssid"] = line[4:].strip()
                        break
    if not info["ip"]:
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.settimeout(0.5)
            sock.connect(("8.8.8.8", 80))
            info["ip"] = sock.getsockname()[0]
            sock.close()
            info["connected"] = True
        except OSError:
            pass
    # "Secured" = a host firewall is up. State only; no credentials involved.
    rc, out = run_cmd(["ufw", "status"], ttl=10.0)
    if rc == 0 and "Status: active" in out:
        info["secured"] = True
    elif rc == 0 and "Status: inactive" in out:
        info["secured"] = False
    else:
        rc, out = run_cmd(["firewall-cmd", "--state"], ttl=10.0)
        if rc == 0 and "running" in out:
            info["secured"] = True
    return info


_prev_cpu = None


def cpu_info():
    global _prev_cpu
    info = {"model": "unknown CPU", "cores": None, "threads": None,
            "load": None, "temp": None, "pct": None}
    text = read_file("/proc/cpuinfo") or ""
    models = re.findall(r"^model name\s*:\s*(.+)$", text, re.M)
    if models:
        info["model"] = re.sub(r"\s+", " ", models[0]).strip()
        info["threads"] = len(models)
    cores = re.findall(r"^cpu cores\s*:\s*(\d+)", text, re.M)
    sockets = set(re.findall(r"^physical id\s*:\s*(\d+)", text, re.M))
    if cores:
        info["cores"] = int(cores[0]) * max(1, len(sockets))
    try:
        info["load"] = os.getloadavg()
    except OSError:
        pass
    stat = read_file("/proc/stat") or ""
    m = re.search(r"^cpu\s+([\d ]+)$", stat, re.M)
    if m:
        fields = [int(x) for x in m.group(1).split()]
        idle = fields[3] + (fields[4] if len(fields) > 4 else 0)
        total = sum(fields)
        if _prev_cpu and total > _prev_cpu[0]:
            d_total = total - _prev_cpu[0]
            d_idle = idle - _prev_cpu[1]
            info["pct"] = 100.0 * (1.0 - d_idle / d_total)
        _prev_cpu = (total, idle)
    temps = []
    for base in ("/sys/class/thermal", "/sys/class/hwmon"):
        try:
            entries = os.listdir(base)
        except OSError:
            continue
        for entry in entries:
            for name in ("temp", "temp1_input", "temp2_input"):
                raw = read_file(os.path.join(base, entry, name))
                if raw:
                    try:
                        value = int(raw.strip()) / 1000.0
                    except ValueError:
                        continue
                    if 5 < value < 125:
                        temps.append(value)
    if temps:
        info["temp"] = max(temps)
    return info


def gpu_info():
    rc, out = run_cmd(
        ["nvidia-smi",
         "--query-gpu=name,utilization.gpu,memory.used,memory.total,"
         "temperature.gpu,fan.speed",
         "--format=csv,noheader,nounits"], ttl=1.0)
    if rc != 0 or not out:
        return None
    fields = [f.strip() for f in out.splitlines()[0].split(",")]
    if len(fields) < 4:
        return None

    def num(index):
        try:
            return float(fields[index])
        except (IndexError, ValueError):
            return None

    return {"name": fields[0], "pct": num(1),
            "vram_used": num(2), "vram_total": num(3),
            "temp": num(4), "fan": num(5)}


def storage_info():
    if not os.path.ismount(MEDIA_MOUNT):
        return None
    try:
        stats = os.statvfs(MEDIA_MOUNT)
    except OSError:
        return None
    total = stats.f_blocks * stats.f_frsize
    free = stats.f_bfree * stats.f_frsize
    if not total:
        return None
    used = total - free
    return {"total": total, "used": used, "pct": 100.0 * used / total}


def system_info():
    uptime = None
    raw = read_file("/proc/uptime")
    try:
        uptime = float(raw.split()[0])
    except (AttributeError, IndexError, ValueError):
        pass
    os_name = None
    release = read_file("/etc/os-release") or ""
    m = re.search(r'^NAME="?([^"\n]+)"?', release, re.M)
    if m:
        os_name = m.group(1)
    return {"uptime": uptime, "kernel": platform.release(),
            "os": os_name or platform.system()}


def gather():
    manifest = load_manifest()
    props = server_properties()
    mc_state = service_state(MC_SERVICE)
    players, names = mc_players()
    backup_desc, backup_age = last_backup()
    return {
        "manifest": manifest, "props": props,
        "mc_state": mc_state,
        "media_state": service_state(MEDIA_SERVICE),
        "ai_state": service_state(AI_SERVICE),
        "mc_uptime": service_uptime(MC_SERVICE) if mc_state == "active"
        else None,
        "players": players, "player_names": names,
        "backup_desc": backup_desc, "backup_age": backup_age,
        "ram": ram_info(), "net": network_info(), "cpu": cpu_info(),
        "gpu": gpu_info(), "storage": storage_info(),
        "system": system_info(), "cwd": os.getcwd(),
        "host": socket.gethostname().split(".")[0],
        "user": getpass.getuser(),
    }


def service_label(state, busy=False):
    """(text, colour): Online/Idle/Offline style used across the dashboard."""
    if state == "active":
        return ("Online, Running" if busy else "Online, Idle"), "green"
    if state in ("activating", "reloading"):
        return "Starting...", "yellow"
    if state == "failed":
        return "Offline, Failed", "red"
    if state == "unknown":
        return "Offline, ---", "red"
    return "Offline, ---", "red"


# ---------------------------------------------------------------------------
# Panel content builders. Each takes (data, inner_width) -> [segment-lines].
# ---------------------------------------------------------------------------
def minecraft_lines(data, width):
    manifest = data["manifest"]
    lines = [seg("MINECRAFT SERVER STATUS", "bold"),
             seg("=" * max(10, width - 2), "dim"), seg("")]
    label, colour = service_label(data["mc_state"],
                                  busy=bool(data["players"]))
    if data["mc_state"] == "active" and not data["players"]:
        label = "Online, Running" if data["players"] is None else label
    lines.append(kv("Status", label, colour))
    lines.append(kv("Edition", manifest["edition"] if manifest
                    else "unknown (no manifest)"))
    lines.append(kv("Version", manifest["version"] if manifest
                    and manifest["version"] else "unknown"))
    max_players = data["props"].get("max-players", "20")
    if data["players"] is None:
        players_text = "unknown (no log at %s)" % MC_LOG
    else:
        players_text = "%d / %s online" % (data["players"], max_players)
        if data["player_names"]:
            players_text += "  (%s)" % ", ".join(data["player_names"])
    lines.append(kv("Players", players_text))
    world = (manifest or {}).get("world") \
        or data["props"].get("level-name") or "world"
    lines.append(kv("World", "%s  (seed hidden)" % world))
    port = data["props"].get("server-port", "25565")
    ip = data["net"]["ip"] or "unknown"
    lines.append(kv("Address", "%s:%s" % (ip, port)))
    lines.append(kv("Uptime", fmt_duration(data["mc_uptime"])
                    if data["mc_uptime"] is not None else "---"))
    lines.append(kv("TPS", "n/a  (needs RCON)"))
    if data["backup_desc"]:
        stale = data["backup_age"] is not None \
            and data["backup_age"] > 36 * 3600
        lines.append(cat("  Last backup %s  " % ("." * 7),
                         seg(data["backup_desc"] + ("  [STALE]" if stale
                                                    else "  [OK]"),
                             "yellow" if stale else "green")))
    else:
        lines.append(cat("  Last backup %s  " % ("." * 7),
                         seg("none found in %s" % BACKUP_DIR, "yellow")))
    lines.append(seg(""))
    lines.append(seg("-" * max(10, width - 2), "dim"))
    lines.append(seg("UPDATES", "bold"))
    lines.append(seg("-" * max(10, width - 2), "dim"))
    lines.extend(update_lines(manifest))
    lines.append(seg(""))
    lines.append(seg('  In the prompt below:  "check"   "restart"   '
                     '"backup"', "dim"))
    return lines


def ram_lines(data, width):
    ram = data["ram"]
    lines = []
    if ram.get("total"):
        lines.append(cat(seg("RAM Usage - %.0f%%" % ram["pct"], "bold"),
                         "   (%s / %s)" % (fmt_bytes(ram["used"]),
                                            fmt_bytes(ram["total"]))))
    else:
        lines.append(seg("RAM Usage - unknown (/proc/meminfo unreadable)",
                         "yellow"))
    lines.append(seg(""))
    sticks = ram["sticks"][:8]
    pct = ram.get("pct") or 0.0
    per_row = 2 if width >= 62 else 1
    stick_w = 28 if width >= 62 else max(20, min(28, width - 4))
    inner = stick_w - 2
    chips = max(3, (inner - 2) // 4)
    chip_text = ("[]" * chips + "  " + "[]" * chips).center(inner)
    for start in range(0, len(sticks), per_row):
        group = sticks[start:start + per_row]
        top = "  ".join("+" + "-" * inner + "+" for _ in group)
        chip_row = "  ".join("|" + chip_text + "|" for _ in group)
        pins = "  ".join(
            "+--" + "--||" * max(1, (inner - 4) // 4) + "--+" for _ in group)
        lines.append(seg(top[:width]))
        lines.append(seg(chip_row[:width]))
        lines.append(seg(chip_row[:width]))
        lines.append(seg(pins[:width]))
        labels = []
        for label, detail in group:
            short = detail.split(",")[0].replace(" (generic)", "") \
                .replace(" ", "")
            labels.append("%s %s %s %.0f%%" % (
                label, short, bar(pct, 8), pct))
        lines.append(seg(("   ".join(labels))[:width],
                         "red" if pct >= 90 else "yellow" if pct >= 75
                         else "green"))
        lines.append(seg(""))
    if len(ram["sticks"]) > 8:
        lines.append(seg("  ... and %d more DIMMs" % (len(ram["sticks"]) - 8),
                         "dim"))
    note = "  (per-stick bars show overall RAM usage"
    if any("generic" in detail for _, detail in sticks):
        note += "; generic sticks, dmidecode unavailable"
    lines.append(seg(note + ")", "dim"))
    return lines


def network_lines(data, width):
    net = data["net"]
    lines = []
    if net["connected"]:
        status = "Connected"
        colour = "green"
        if net["secured"] is True:
            status += ", Secured"
        elif net["secured"] is False:
            status += ", firewall inactive"
            colour = "yellow"
    else:
        status, colour = "Disconnected", "red"
    lines.append(cat("Network Status:  ", seg(status, colour)))
    name = net["ssid"] or net["iface"] or "unknown"
    lines.append("Network Name:    %s" % name)
    lines.append("Connection Type: %s" % net["type"])
    lines.append("IP Address:      %s" % (net["ip"] or "unknown"))
    lines.append(seg("-" * max(10, width - 2), "dim"))
    lines.append("Current Working Directory:")
    lines.append("  %s" % data["cwd"])
    lines.append(seg("-" * max(10, width - 2), "dim"))
    mc_label, mc_colour = service_label(data["mc_state"],
                                        busy=bool(data["players"]))
    media_label, media_colour = service_label(data["media_state"])
    ai_label, ai_colour = service_label(data["ai_state"])
    lines.append(cat("Minecraft Server Status:  ", seg(mc_label, mc_colour)))
    lines.append(cat("Media Server Status:      ",
                     seg(media_label, media_colour)))
    lines.append(cat("AI Server:                ", seg(ai_label, ai_colour)))
    return lines


CHIP_ART = [
    "      _|_|_|_|_|_|_",
    "    _|               |_",
    "   |   +-----------+   |",
    "   |   |   %s   |   |",
    "   |   +-----------+   |",
    "    |_               _|",
    "      -|-|-|-|-|-|-",
]


def gpu_cpu_lines(data, width):
    gpu, cpu = data["gpu"], data["cpu"]
    lines = []
    gpu_pct = "%.0f%%" % gpu["pct"] if gpu and gpu["pct"] is not None \
        else "---"
    cpu_pct = "%.0f%%" % cpu["pct"] if cpu["pct"] is not None else "---"
    lines.append(cat(seg("GPU Usage - %s" % gpu_pct, "bold"),
                     "        ", seg("CPU Usage - %s" % cpu_pct, "bold")))
    if gpu:
        vram = "VRAM: %.1f / %.1f GB" % ((gpu["vram_used"] or 0) / 1024.0,
                                          (gpu["vram_total"] or 0) / 1024.0)
        gpu_name = gpu["name"]
    else:
        vram = "VRAM: ---"
        gpu_name = "no NVIDIA GPU detected"
    cores = cpu["cores"] if cpu["cores"] else "?"
    threads = cpu["threads"] if cpu["threads"] else "?"
    lines.append("%-24s Cores: %s  Threads: %s" % (vram, cores, threads))
    lines.append("%-24s %s" % (gpu_name[:24], cpu["model"][:width - 25]
                                if width > 30 else cpu["model"]))
    lines.append(seg("-" * max(10, width - 2), "dim"))
    if width >= 56:
        for row in CHIP_ART:
            left = row % " GPU " if "%s" in row else row
            right = row % " CPU " if "%s" in row else row
            lines.append(seg("%-28s %s" % (left, right), "cyan"))
    else:
        for row in CHIP_ART:
            lines.append(seg(row % " CPU " if "%s" in row else row, "cyan"))
    lines.append(seg("-" * max(10, width - 2), "dim"))
    gpu_temp = "%.0f C" % gpu["temp"] if gpu and gpu["temp"] is not None \
        else "---"
    cpu_temp = "%.0f C" % cpu["temp"] if cpu["temp"] is not None else "---"
    load = " ".join("%.2f" % x for x in cpu["load"]) if cpu["load"] \
        else "unknown"
    lines.append("GPU temp: %-14s CPU temp: %s" % (gpu_temp, cpu_temp))
    gpu_fan = "%.0f%%" % gpu["fan"] if gpu and gpu["fan"] is not None \
        else "---"
    lines.append("GPU fan:  %-14s Load avg: %s" % (gpu_fan, load))
    storage = data["storage"]
    if storage:
        lines.append(cat("Storage %s:  " % MEDIA_MOUNT,
                         seg("%s %.0f%%  (%s / %s)" % (
                             bar(storage["pct"], 18), storage["pct"],
                             fmt_bytes(storage["used"]),
                             fmt_bytes(storage["total"])),
                             "red" if storage["pct"] >= 90 else
                             "yellow" if storage["pct"] >= 75 else "green")))
    else:
        lines.append(cat("Storage %s:  " % MEDIA_MOUNT,
                         seg("not mounted", "yellow")))
    system = data["system"]
    lines.append("Uptime: %-16s Kernel: %s (%s)" % (
        fmt_duration(system["uptime"]), system["kernel"], system["os"]))
    return lines


def prompt_lines(data, width):
    return [
        seg('COMMAND LINE  (type "help" for server commands)', "bold"),
        seg("=" * max(10, width - 2), "dim"),
        seg(""),
        seg("%s@%s:%s$ " % (data["user"], data["host"],
                             data["cwd"].replace(os.path.expanduser("~"),
                                                 "~", 1))),
        seg(""),
        seg("  Builtins: help  check  backup  restart  restore  clear  "
            "quit", "dim"),
        seg("  Anything else runs in the shell, right in this panel.",
            "dim"),
    ]


# ---------------------------------------------------------------------------
# Panel rendering (shared by --once text and the curses TUI).
# ---------------------------------------------------------------------------
def clip_segments(line, width):
    out, used = [], 0
    for text, colour in line:
        if used >= width:
            break
        piece = text[:width - used]
        out.append((piece, colour))
        used += len(piece)
    return out, used


def render_panel(title, lines, width, height=None):
    width = max(12, width)
    inner = width - 4
    header = "+--- [ %s ] " % title
    rendered = [seg(header + "-" * max(0, width - len(header) - 1) + "+",
                    "cyan")]
    body = lines if height is None else lines[:max(0, height - 2)]
    for line in body:
        if isinstance(line, str):
            line = seg(line)
        clipped, used = clip_segments(line, inner)
        rendered.append(cat(seg("| ", "cyan"), clipped,
                            " " * (inner - used), seg(" |", "cyan")))
    if height is not None:
        while len(rendered) < height - 1:
            rendered.append(cat(seg("| ", "cyan"), " " * inner,
                                seg(" |", "cyan")))
    rendered.append(seg("+" + "-" * (width - 2) + "+", "cyan"))
    return rendered


def line_text(line, ansi=False):
    parts = []
    for text, colour in line:
        if ansi and colour in ANSI:
            parts.append(ANSI[colour] + text + "\033[0m")
        else:
            parts.append(text)
    return "".join(parts)


def side_by_side(left, right, left_width, gap=2):
    rows = []
    for i in range(max(len(left), len(right))):
        left_line = left[i] if i < len(left) else seg("")
        _, used = clip_segments(left_line, left_width)
        right_line = right[i] if i < len(right) else seg("")
        rows.append(cat(left_line, " " * (left_width - used + gap),
                        right_line))
    return rows


def snapshot_lines(data, width):
    """Mockup-style layout: MINECRAFT top-left, COMMAND PROMPT bottom-left,
    RAM top-right, NETWORK/SERVICES middle-right, GPU/CPU bottom-right."""
    header = [
        seg("=" * width, "cyan"),
        cat(seg("| ", "cyan"),
            seg("TheDisciple9149's Server Builder  ::  serverstatus", "bold"),
            " " * max(1, width - 78),
            seg("[Ctrl-Q] quit  [?] help", "dim"), seg(" |", "cyan")),
        seg("=" * width, "cyan"),
    ]
    footer = [
        seg("=" * width, "cyan"),
        cat(seg("| ", "cyan"),
            "serverstatus  |  refresh: 1.5s  |  backups: daily 04:00, "
            "keep 14  |  no passwords are ever displayed on this screen",
            seg(" |", "cyan")),
        seg("=" * width, "cyan"),
    ]
    if width < 110:
        panels = []
        for title, builder in (("MINECRAFT", minecraft_lines),
                               ("RAM", ram_lines),
                               ("NETWORK / SERVICES", network_lines),
                               ("GPU / CPU", gpu_cpu_lines),
                               ("COMMAND PROMPT", prompt_lines)):
            panels.extend(render_panel(title, builder(data, width - 4),
                                       width))
        return header + panels + footer
    left_w = int(width * 0.58)
    right_w = width - left_w - 2
    mc = render_panel("MINECRAFT", minecraft_lines(data, left_w - 4), left_w)
    ram = render_panel("RAM", ram_lines(data, right_w - 4), right_w)
    net = render_panel("NETWORK / SERVICES",
                       network_lines(data, right_w - 4), right_w)
    top = side_by_side(mc, ram + net, left_w)
    cmd = render_panel("COMMAND PROMPT", prompt_lines(data, left_w - 4),
                       left_w)
    gpu = render_panel("GPU / CPU", gpu_cpu_lines(data, right_w - 4),
                       right_w)
    bottom = side_by_side(cmd, gpu, left_w)
    return header + top + bottom + footer


def print_once():
    if sys.stdout.isatty():
        width = shutil.get_terminal_size((160, 50)).columns
    else:
        try:
            width = int(os.environ.get("COLUMNS", "160"))
        except ValueError:
            width = 160
    width = max(76, min(172, width))
    data = gather()
    ansi = sys.stdout.isatty()
    for line in snapshot_lines(data, width):
        print(line_text(line, ansi=ansi).rstrip())
    return 0


# ---------------------------------------------------------------------------
# --check
# ---------------------------------------------------------------------------
def check_lines():
    """[(text, colour, ok)] health lines; AI is optional/experimental."""
    rows = []
    specs = [(MC_SERVICE, True, ""), (MEDIA_SERVICE, True, ""),
             (AI_SERVICE, False, " (experimental)")]
    for name, required, note in specs:
        state = service_state(name)
        ok = state == "active"
        rows.append((name, state + note, ok, required))
    timer_state = service_state(BACKUP_TIMER)
    rc, out = run_cmd(["systemctl", "show", BACKUP_TIMER,
                       "-p", "NextElapseUSecRealtime", "--value"], ttl=1.0)
    next_run = out.strip() if rc == 0 and out.strip() \
        and out.strip() != "n/a" else ""
    detail = ("next run %s" % next_run) if next_run else timer_state
    rows.append((BACKUP_TIMER, detail, timer_state == "active", False))
    lines = []
    for name, detail, ok, required in rows:
        dots = "." * max(3, 26 - len(name))
        lines.append(cat(seg("  [OK]  " if ok else "  [--]  ",
                             "green" if ok else "yellow"),
                         "%s %s %s" % (name, dots, detail)))
    healthy = all(ok for _, _, ok, required in rows if required)
    return lines, healthy


def print_check():
    lines, healthy = check_lines()
    ansi = sys.stdout.isatty()
    for line in lines:
        print(line_text(line, ansi=ansi))
    return 0 if healthy else 1


HELP_TEXT = """\
serverstatus -- fullscreen status dashboard for TheDisciple9149's Server
Builder 1.0.0.

Usage:
  serverstatus [--once] [--check] [--refresh SECONDS] [--help]

  (no options)   fullscreen dashboard with a real command prompt
  --once         print one text snapshot and exit
  --check        print service health lines ([OK]/[--]); exit code 0 only
                 if minecraft.service and jellyfin.service are active
  --refresh N    dashboard refresh interval in seconds (default 1.5)
  --help         show this help

Non-terminal stdout automatically falls back to --once.

Dashboard keys: type commands in the Command Prompt panel and press Enter.
Builtins: help, check, backup (backup-server.sh), restart (Minecraft),
restore (server-restore), clear, cd, quit/exit. Anything else runs in the
shell. Up/Down = history, PgUp/PgDn = scrollback, Ctrl-C = cancel/kill,
Ctrl-Q or F10 = quit (a plain "q" in the prompt is just text).

No passwords are ever read or displayed.
"""


# ---------------------------------------------------------------------------
# Fullscreen curses TUI with a real command prompt.
# ---------------------------------------------------------------------------
BUILTINS = ["help", "check", "backup", "restart", "restore", "clear",
            "cd", "pwd", "quit", "exit"]

BUILTIN_HELP = [
    "Server commands (builtins):",
    "  help      this list",
    "  check     service health ([OK]/[--])",
    "  backup    run backup-server.sh now",
    "  restart   restart minecraft.service",
    "  restore   run server-restore",
    "  clear     clear this panel",
    "  cd <dir>  change the prompt's working directory",
    "  quit      leave the dashboard (or Ctrl-Q / F10)",
    "Anything else runs in the shell. Up/Down history, PgUp/PgDn scroll.",
]


def find_script(name):
    found = shutil.which(name)
    if found:
        return found
    for base in ("/usr/local/bin", os.path.dirname(os.path.abspath(__file__))):
        candidate = os.path.join(base, name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


class Dashboard:
    def __init__(self, stdscr, refresh):
        self.stdscr = stdscr
        self.refresh = refresh
        self.data = gather()
        self.last_gather = time.monotonic()
        self.cwd = os.getcwd()
        self.input = ""
        self.cursor = 0
        self.history = []
        self.history_idx = None
        self.scrollback = [seg(line, "dim") for line in BUILTIN_HELP[:2]]
        self.scrollback.append(seg(""))
        self.scroll_offset = 0
        self.output_queue = queue.Queue()
        self.proc = None
        self.proc_lock = threading.Lock()
        self.running_label = None
        self.attrs = {}
        self._init_colours()

    def _init_colours(self):
        if curses.has_colors():
            curses.start_color()
            try:
                curses.use_default_colors()
                bg = -1
            except curses.error:
                bg = curses.COLOR_BLACK
            pairs = {"green": curses.COLOR_GREEN,
                     "yellow": curses.COLOR_YELLOW,
                     "red": curses.COLOR_RED, "cyan": curses.COLOR_CYAN}
            for index, (name, colour) in enumerate(pairs.items(), start=1):
                curses.init_pair(index, colour, bg)
                self.attrs[name] = curses.color_pair(index)
        self.attrs["bold"] = curses.A_BOLD
        self.attrs["dim"] = curses.A_DIM

    # -- drawing ---------------------------------------------------------
    def draw_segments(self, y, x, line, max_width):
        height, width = self.stdscr.getmaxyx()
        if y < 0 or y >= height or x >= width or max_width <= 0:
            return
        col = x
        for text, colour in line:
            if col >= x + max_width or col >= width:
                break
            piece = text[:min(x + max_width, width) - col]
            # Writing the bottom-right cell raises in curses; avoid it.
            if y == height - 1 and col + len(piece) >= width:
                piece = piece[:max(0, width - col - 1)]
            if not piece:
                continue
            try:
                self.stdscr.addstr(y, col, piece,
                                   self.attrs.get(colour, 0))
            except curses.error:
                pass
            col += len(piece)

    def draw_panel(self, y, x, width, height, title, lines):
        if width < 8 or height < 3:
            return
        for i, line in enumerate(render_panel(title, lines, width, height)):
            self.draw_segments(y + i, x, line, width)

    def prompt_string(self):
        home = os.path.expanduser("~")
        shown = self.cwd.replace(home, "~", 1) \
            if self.cwd.startswith(home) else self.cwd
        return "%s@%s:%s$ " % (self.data["user"], self.data["host"], shown)

    def draw(self):
        scr = self.stdscr
        height, width = scr.getmaxyx()
        scr.erase()
        if height < 8 or width < 40:
            self.draw_segments(0, 0, seg("Terminal too small for "
                                         "serverstatus.", "yellow"), width)
            self.draw_segments(1, 0, seg("Resize, or run: serverstatus "
                                         "--once", "dim"), width)
            scr.refresh()
            return
        # Header / footer, mockup style.
        self.draw_segments(0, 0, seg("=" * width, "cyan"), width)
        title = "| TheDisciple9149's Server Builder  ::  serverstatus"
        keys = "[Ctrl-Q] quit  [F1] help |"
        self.draw_segments(1, 0, seg(title, "bold"), width)
        self.draw_segments(1, max(len(title) + 1, width - len(keys)),
                           seg(keys, "dim"), len(keys))
        self.draw_segments(2, 0, seg("=" * width, "cyan"), width)
        footer = ("| serverstatus  |  refresh: %.1fs  |  backups: daily "
                  "04:00, keep 14  |  no passwords are ever displayed on "
                  "this screen" % self.refresh)
        self.draw_segments(height - 3, 0, seg("=" * width, "cyan"), width)
        self.draw_segments(height - 2, 0, seg(footer), width)
        self.draw_segments(height - 1, 0, seg("=" * width, "cyan"), width)

        top, bottom = 3, height - 3
        area_h = bottom - top
        left_w = max(30, int(width * 0.58))
        right_x = left_w + 2
        right_w = max(20, width - right_x)
        left_top_h = max(8, int(area_h * 0.55))
        left_bot_h = area_h - left_top_h
        ram_h = max(7, int(area_h * 0.38))
        net_h = max(7, int(area_h * 0.30))
        gpu_h = max(5, area_h - ram_h - net_h)

        data = dict(self.data)
        data["cwd"] = self.cwd
        self.draw_panel(top, 0, left_w, left_top_h, "MINECRAFT",
                        minecraft_lines(data, left_w - 4))
        self.draw_panel(top, right_x, right_w, ram_h, "RAM",
                        ram_lines(data, right_w - 4))
        self.draw_panel(top + ram_h, right_x, right_w, net_h,
                        "NETWORK / SERVICES",
                        network_lines(data, right_w - 4))
        self.draw_panel(top + ram_h + net_h, right_x, right_w, gpu_h,
                        "GPU / CPU", gpu_cpu_lines(data, right_w - 4))
        self.draw_command_panel(top + left_top_h, 0, left_w, left_bot_h)
        scr.refresh()

    def draw_command_panel(self, y, x, width, height):
        if width < 8 or height < 3:
            return
        inner_w = width - 4
        header = "+--- [ COMMAND PROMPT ] "
        self.draw_segments(y, x, seg(header + "-" * max(
            0, width - len(header) - 1) + "+", "cyan"), width)
        self.draw_segments(y + height - 1, x,
                           seg("+" + "-" * (width - 2) + "+", "cyan"), width)
        body_h = height - 2
        # Last body row is the input line; the rest is scrollback.
        view_h = max(0, body_h - 1)
        total = len(self.scrollback)
        end = max(0, total - self.scroll_offset)
        start = max(0, end - view_h)
        visible = self.scrollback[start:end]
        for row in range(body_h):
            line_y = y + 1 + row
            self.draw_segments(line_y, x, seg("| ", "cyan"), 2)
            self.draw_segments(line_y, x + width - 2, seg(" |", "cyan"), 2)
            if row < len(visible):
                clipped, _ = clip_segments(visible[row], inner_w)
                self.draw_segments(line_y, x + 2, clipped, inner_w)
        input_y = y + height - 2
        prompt = self.prompt_string()
        if self.running_label:
            prompt = "[running: %s -- Ctrl-C to kill] " % self.running_label
        shown = prompt + self.input
        # Keep the cursor visible by windowing long input lines.
        cursor_col = len(prompt) + self.cursor
        offset = max(0, cursor_col - inner_w + 1)
        self.draw_segments(input_y, x + 2,
                           seg(shown[offset:offset + inner_w]), inner_w)
        try:
            curses.curs_set(1)
            self.stdscr.move(input_y, x + 2 + cursor_col - offset)
        except curses.error:
            pass

    # -- command execution -------------------------------------------------
    def append_output(self, line):
        if isinstance(line, str):
            line = seg(line)
        self.scrollback.append(line)
        if len(self.scrollback) > 2000:
            del self.scrollback[:len(self.scrollback) - 2000]
        if self.scroll_offset:
            self.scroll_offset = min(self.scroll_offset + 1,
                                     len(self.scrollback))

    def drain_output(self):
        while True:
            try:
                kind, payload = self.output_queue.get_nowait()
            except queue.Empty:
                return
            if kind == "line":
                self.append_output(payload)
            elif kind == "done":
                with self.proc_lock:
                    self.proc = None
                self.running_label = None
                if payload not in (0, None):
                    self.append_output(seg("[exit code %s]" % payload,
                                           "yellow"))

    def run_in_thread(self, label, argv=None, shell_cmd=None, func=None):
        self.running_label = label

        def worker():
            if func is not None:
                try:
                    for line in func():
                        self.output_queue.put(("line", line))
                    self.output_queue.put(("done", 0))
                except Exception as exc:  # never take the dashboard down
                    self.output_queue.put(
                        ("line", seg("error: %s" % exc, "red")))
                    self.output_queue.put(("done", 1))
                return
            try:
                proc = subprocess.Popen(
                    shell_cmd if shell_cmd is not None else argv,
                    shell=shell_cmd is not None, cwd=self.cwd,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    text=True, errors="replace", start_new_session=True,
                    env=dict(os.environ, TERM="dumb"))
            except OSError as exc:
                self.output_queue.put(("line", seg("cannot run: %s" % exc,
                                                   "red")))
                self.output_queue.put(("done", 127))
                return
            with self.proc_lock:
                self.proc = proc
            try:
                for raw in proc.stdout:
                    self.output_queue.put(
                        ("line", raw.rstrip("\n").expandtabs(4)))
            except Exception:
                pass
            self.output_queue.put(("done", proc.wait()))

        threading.Thread(target=worker, daemon=True).start()

    def kill_running(self):
        with self.proc_lock:
            proc = self.proc
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(os.getpgid(proc.pid), 15)
            except (OSError, ProcessLookupError):
                try:
                    proc.terminate()
                except OSError:
                    pass
            self.append_output(seg("^C (sent SIGTERM)", "yellow"))
            return True
        return False

    def execute(self, command_line):
        """Run one prompt line. Returns False when the dashboard should quit."""
        stripped = command_line.strip()
        self.append_output(cat(seg(self.prompt_string(), "cyan"),
                               command_line))
        if not stripped:
            return True
        if self.running_label:
            self.append_output(seg("A command is still running -- wait for "
                                   "it or press Ctrl-C.", "yellow"))
            return True
        parts = stripped.split(None, 1)
        name = parts[0].lower()
        arg = parts[1] if len(parts) > 1 else ""
        if name in ("quit", "exit"):
            return False
        if name == "clear":
            self.scrollback = []
            self.scroll_offset = 0
            return True
        if name == "help":
            for line in BUILTIN_HELP:
                self.append_output(line)
            return True
        if name == "pwd":
            self.append_output(self.cwd)
            return True
        if name == "cd":
            target = os.path.expanduser(arg or "~")
            if not os.path.isabs(target):
                target = os.path.join(self.cwd, target)
            if os.path.isdir(target):
                self.cwd = os.path.normpath(target)
            else:
                self.append_output(seg("cd: no such directory: %s" % arg,
                                       "red"))
            return True
        if name == "check":
            self.run_in_thread("check",
                               func=lambda: check_lines()[0])
            return True
        if name == "backup":
            script = find_script("backup-server.sh")
            if script:
                self.run_in_thread("backup", argv=[script])
            else:
                self.append_output(seg("backup-server.sh not found in PATH "
                                       "or /usr/local/bin.", "red"))
            return True
        if name == "restore":
            script = find_script("server-restore")
            if script:
                self.run_in_thread("restore", argv=[script])
            else:
                self.append_output(seg("server-restore not found in PATH "
                                       "or /usr/local/bin.", "red"))
            return True
        if name == "restart":
            self.append_output(seg("Restarting %s..." % MC_SERVICE,
                                   "yellow"))
            self.run_in_thread(
                "restart",
                argv=["systemctl", "restart", MC_SERVICE])
            return True
        # Anything else is a real shell command.
        self.run_in_thread(stripped.split()[0], shell_cmd=stripped)
        return True

    # -- main loop ---------------------------------------------------------
    def handle_key(self, key):
        """Returns False to quit."""
        if key in (17, curses.KEY_F10):  # Ctrl-Q / F10; plain q is text
            return False
        if key == curses.KEY_F1:
            return self.execute("help")
        if key == curses.KEY_F5:
            self.data = gather()
            self.last_gather = time.monotonic()
            return True
        if key == 3:  # Ctrl-C: kill running command, else cancel input
            if not self.kill_running():
                self.append_output(cat(seg(self.prompt_string(), "cyan"),
                                       self.input + "^C"))
                self.input, self.cursor = "", 0
            return True
        if key == 12:  # Ctrl-L
            self.scrollback, self.scroll_offset = [], 0
            return True
        if key in (curses.KEY_ENTER, 10, 13):
            command = self.input
            if command.strip():
                self.history.append(command)
            self.history_idx = None
            self.input, self.cursor = "", 0
            self.scroll_offset = 0
            return self.execute(command)
        if key in (curses.KEY_BACKSPACE, 127, 8):
            if self.cursor > 0:
                self.input = (self.input[:self.cursor - 1]
                              + self.input[self.cursor:])
                self.cursor -= 1
            return True
        if key == curses.KEY_DC:
            self.input = (self.input[:self.cursor]
                          + self.input[self.cursor + 1:])
            return True
        if key == curses.KEY_LEFT:
            self.cursor = max(0, self.cursor - 1)
            return True
        if key == curses.KEY_RIGHT:
            self.cursor = min(len(self.input), self.cursor + 1)
            return True
        if key in (curses.KEY_HOME, 1):  # Home / Ctrl-A
            self.cursor = 0
            return True
        if key in (curses.KEY_END, 5):  # End / Ctrl-E
            self.cursor = len(self.input)
            return True
        if key == 21:  # Ctrl-U
            self.input, self.cursor = "", 0
            return True
        if key == curses.KEY_UP:
            if self.history:
                if self.history_idx is None:
                    self.history_idx = len(self.history) - 1
                else:
                    self.history_idx = max(0, self.history_idx - 1)
                self.input = self.history[self.history_idx]
                self.cursor = len(self.input)
            return True
        if key == curses.KEY_DOWN:
            if self.history_idx is not None:
                self.history_idx += 1
                if self.history_idx >= len(self.history):
                    self.history_idx = None
                    self.input = ""
                else:
                    self.input = self.history[self.history_idx]
                self.cursor = len(self.input)
            return True
        if key == curses.KEY_PPAGE:
            self.scroll_offset = min(len(self.scrollback),
                                     self.scroll_offset + 10)
            return True
        if key == curses.KEY_NPAGE:
            self.scroll_offset = max(0, self.scroll_offset - 10)
            return True
        if key == 9:  # Tab: complete builtin names
            prefix = self.input[:self.cursor]
            if " " not in prefix:
                matches = [b for b in BUILTINS if b.startswith(prefix)]
                if len(matches) == 1:
                    self.input = matches[0] + " " + self.input[self.cursor:]
                    self.cursor = len(matches[0]) + 1
                elif matches:
                    self.append_output(seg("  " + "  ".join(matches), "dim"))
            return True
        if 32 <= key < 127:
            char = chr(key)
            self.input = (self.input[:self.cursor] + char
                          + self.input[self.cursor:])
            self.cursor += 1
        return True

    def run(self):
        scr = self.stdscr
        # raw(), not cbreak(): cbreak leaves IXON flow control on, so the
        # tty driver would swallow Ctrl-Q (XON) before we ever see it.
        # Ctrl-C likewise arrives as a key, which handle_key deals with.
        try:
            curses.raw()
        except curses.error:
            pass
        scr.keypad(True)
        scr.timeout(200)
        try:
            curses.curs_set(1)
        except curses.error:
            pass
        while True:
            self.drain_output()
            if time.monotonic() - self.last_gather >= self.refresh:
                self.data = gather()
                self.last_gather = time.monotonic()
            self.draw()
            try:
                key = scr.getch()
            except KeyboardInterrupt:
                key = 3
            if key == -1:
                continue
            if key == curses.KEY_RESIZE:
                continue
            if not self.handle_key(key):
                break
        return 0


def run_tui(refresh):
    def main(stdscr):
        return Dashboard(stdscr, refresh).run()
    return curses.wrapper(main)


def main(argv):
    mode = "tui"
    refresh = 1.5
    i = 1
    while i < len(argv):
        arg = argv[i]
        if arg in ("--help", "-h"):
            print(HELP_TEXT)
            return 0
        if arg == "--once":
            mode = "once"
        elif arg == "--check":
            mode = "check"
        elif arg == "--refresh":
            i += 1
            try:
                refresh = float(argv[i])
            except (IndexError, ValueError):
                print("serverstatus: --refresh needs a number of seconds",
                      file=sys.stderr)
                return 2
            refresh = max(0.5, min(10.0, refresh))
        else:
            print("serverstatus: unknown option %s (try --help)" % arg,
                  file=sys.stderr)
            return 2
        i += 1
    if mode == "check":
        return print_check()
    if mode == "once" or not sys.stdout.isatty() or not sys.stdin.isatty():
        return print_once()
    try:
        return run_tui(refresh)
    except curses.error as exc:
        print("serverstatus: terminal error (%s); printing snapshot "
              "instead." % exc, file=sys.stderr)
        return print_once()


if __name__ == "__main__":
    sys.exit(main(sys.argv))
