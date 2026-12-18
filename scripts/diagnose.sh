#!/bin/bash
# Read-only live health snapshot for Mysli or Mysli RC.
# Never modifies preferences, locks, logs, or meeting files, and never prints secrets.
# Usage: scripts/diagnose.sh [--rc | --release] [--sample] [--cpu-threshold <pct>]
set -euo pipefail

MODE="auto"
FORCE_SAMPLE=0
CPU_THRESHOLD="20.0"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --rc) MODE="rc" ;;
        --release) MODE="release" ;;
        --sample) FORCE_SAMPLE=1 ;;
        --cpu-threshold)
            shift
            CPU_THRESHOLD="${1:-20.0}"
            ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/diagnose.sh [--rc | --release] [--sample] [--cpu-threshold <pct>]

Prints a read-only live health snapshot for Mysli or Mysli RC:
  - Process PID, bundle version, CPU%, RSS, uptime (and a 1 s `sample` top-of-stack if CPU is high)
  - Non-secret configuration flags read from `defaults`
  - Active / latest meeting folder files, lock state, and step timings
  - Active PID's errors, notices, and recent dictation/meeting/launcher lines from today's log
USAGE
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
    shift
done

exec python3 - "$MODE" "$FORCE_SAMPLE" "$CPU_THRESHOLD" <<'PY'
import datetime
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

mode = sys.argv[1]
force_sample = sys.argv[2] == "1"
try:
    cpu_threshold = float(sys.argv[3])
except ValueError:
    cpu_threshold = 20.0

RELEASE_ID = "io.github.christianvilen.mysli"
RC_ID = "io.github.christianvilen.mysli.rc"

LOG_LINE_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} [+-]\d{4}) \[(\d+)\] (info|notice|error) ([A-Za-z][A-Za-z0-9]*): (.*)$"
)
RECORDING_NAME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}(?:-\d+)?$")


def run_cmd(args, timeout=10):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None


def find_running_mysli():
    res = run_cmd(["ps", "-axo", "pid=,pcpu=,rss=,etime=,comm="])
    if not res or res.returncode != 0:
        return []
    found = []
    for raw in res.stdout.splitlines():
        line = raw.strip()
        if not line:
            continue
        parts = line.split(None, 4)
        if len(parts) < 5:
            continue
        pid_s, pcpu_s, rss_s, etime, comm = parts
        if not comm.endswith("/Contents/MacOS/Mysli"):
            continue
        app_path = Path(comm).parent.parent.parent
        plist_path = app_path / "Contents" / "Info.plist"
        bundle_id = None
        app_name = app_path.stem
        short_ver = "?"
        build_ver = "?"
        if plist_path.is_file():
            try:
                with plist_path.open("rb") as f:
                    info = plistlib.load(f)
                bundle_id = info.get("CFBundleIdentifier")
                app_name = info.get("CFBundleName") or app_name
                short_ver = str(info.get("CFBundleShortVersionString", "?"))
                build_ver = str(info.get("CFBundleVersion", "?"))
            except Exception:
                pass
        if bundle_id not in (RELEASE_ID, RC_ID):
            if "RC" in app_name:
                bundle_id = RC_ID
            else:
                bundle_id = RELEASE_ID
        try:
            pid = int(pid_s)
            cpu = float(pcpu_s)
            rss_kb = int(rss_s)
        except ValueError:
            continue
        found.append(
            {
                "pid": pid,
                "cpu": cpu,
                "rss_mb": rss_kb / 1024.0,
                "etime": etime,
                "comm": comm,
                "app_path": str(app_path),
                "app_name": app_name,
                "bundle_id": bundle_id,
                "version": f"{short_ver} ({build_ver})",
            }
        )
    return found


def pick_target(running, requested_mode):
    rc_procs = [p for p in running if p["bundle_id"] == RC_ID]
    rel_procs = [p for p in running if p["bundle_id"] == RELEASE_ID]

    if requested_mode == "rc":
        return (rc_procs[0] if rc_procs else None), RC_ID, "Mysli RC", len(rel_procs) > 0
    if requested_mode == "release":
        return (rel_procs[0] if rel_procs else None), RELEASE_ID, "Mysli", len(rc_procs) > 0

    if rc_procs and rel_procs:
        return rc_procs[0], RC_ID, "Mysli RC", True
    if rc_procs:
        return rc_procs[0], RC_ID, "Mysli RC", False
    if rel_procs:
        return rel_procs[0], RELEASE_ID, "Mysli", False
    return None, RELEASE_ID, "Mysli", False


def load_defaults(bundle_id):
    res = subprocess.run(["defaults", "export", bundle_id, "-"], capture_output=True)
    if res.returncode != 0 or not res.stdout:
        return {}
    try:
        data = plistlib.loads(res.stdout)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def resolve_meetings_folder(prefs):
    raw = prefs.get("meetingsFolder")
    home = Path.home()
    if isinstance(raw, str) and raw.strip():
        return Path(os.path.expanduser(raw.strip()))
    preferred = home / "mysli-meetings"
    legacy = home / "Meetings"
    if legacy.is_dir() and not preferred.is_dir():
        return legacy
    return preferred


def bool_pref(prefs, key, default):
    val = prefs.get(key)
    if isinstance(val, bool):
        return val
    if isinstance(val, int):
        return bool(val)
    return default


def sample_hot_frames(pid):
    fd, path = tempfile.mkstemp(prefix="mysli-sample-", suffix=".txt")
    os.close(fd)
    try:
        res = run_cmd(["sample", str(pid), "1", "-file", path], timeout=15)
        if not res or res.returncode != 0:
            err = (res.stderr.strip() if res else "timed out") or "sample failed"
            return [f"(sample unavailable: {err})"]
        text = Path(path).read_text(encoding="utf-8", errors="replace")
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass

    lines = text.splitlines()
    # Extract the "Sort by top of stack" section when present; it surfaces spin loops immediately.
    top_idx = None
    for idx, line in enumerate(lines):
        if line.startswith("Sort by top of stack"):
            top_idx = idx
            break
    out = []
    if top_idx is not None:
        for line in lines[top_idx + 1 : top_idx + 16]:
            if not line.strip() or line.startswith("Binary Images:"):
                break
            out.append(line.rstrip())
    if not out:
        for line in lines[:20]:
            if line.strip():
                out.append(line.rstrip())
    return out


def lock_holders(lock_path):
    if not lock_path.exists():
        return []
    res = run_cmd(["lsof", "-F", "pc", "--", str(lock_path)], timeout=5)
    if not res or res.returncode != 0 or not res.stdout.strip():
        return []
    holders = []
    pid = None
    cmd = None
    for line in res.stdout.splitlines():
        if line.startswith("p"):
            if pid is not None:
                holders.append((pid, cmd or "?"))
            pid = line[1:]
            cmd = None
        elif line.startswith("c"):
            cmd = line[1:]
    if pid is not None:
        holders.append((pid, cmd or "?"))
    return holders


def meeting_stage(folder: Path):
    has_summary = (folder / "summary.md").is_file()
    has_transcript = (folder / "transcript.md").is_file()
    has_failure = (folder / "error.md").is_file()
    audio_dir = folder / "audio"
    has_audio = any((audio_dir / name).is_file() for name in ("me.caf", "them.caf"))
    if has_summary:
        return "done"
    if has_transcript:
        return "failed(summarize)" if has_failure else "pending(summarize)"
    if has_audio:
        return "failed(transcribe)" if has_failure else "pending(transcribe)"
    return "empty"


def fmt_size(num_bytes):
    if num_bytes < 1024:
        return f"{num_bytes} B"
    if num_bytes < 1024 * 1024:
        return f"{num_bytes / 1024.0:.1f} KB"
    return f"{num_bytes / (1024.0 * 1024.0):.1f} MB"


def find_latest_meeting(root: Path):
    if not root.is_dir():
        return None, []
    candidates = []
    for entry in root.iterdir():
        if not entry.is_dir() or entry.is_symlink() or entry.name.startswith("."):
            continue
        stage = meeting_stage(entry)
        if stage == "empty" and not RECORDING_NAME_RE.match(entry.name):
            continue
        holders = lock_holders(entry / ".lock")
        candidates.append((entry, stage, holders))
    if not candidates:
        return None, []
    # Prefer an actively locked meeting, then newest recording name / mtime.
    candidates.sort(key=lambda item: (bool(item[2]), item[0].name, item[0].stat().st_mtime), reverse=True)
    return candidates[0], candidates


def read_today_log(app_name, active_pid):
    today = datetime.date.today().strftime("%Y-%m-%d")
    log_path = Path.home() / "Library" / "Logs" / app_name / f"Mysli-{today}.log"
    if not log_path.is_file():
        return log_path, None, []
    parsed = []
    for raw in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = LOG_LINE_RE.match(raw)
        if not m:
            continue
        parsed.append(
            {
                "ts": m.group(1),
                "pid": int(m.group(2)),
                "level": m.group(3),
                "category": m.group(4),
                "message": m.group(5),
                "raw": raw,
            }
        )
    target_pid = active_pid
    if target_pid is None and parsed:
        target_pid = parsed[-1]["pid"]
    filtered = [entry for entry in parsed if entry["pid"] == target_pid] if target_pid is not None else []
    return log_path, target_pid, filtered


running = find_running_mysli()
proc, bundle_id, app_name, other_running = pick_target(running, mode)

print(f"=== Mysli Diagnose ({app_name} / {bundle_id}) ===")

print("\n[Process]")
if proc:
    print(
        f"  PID:     {proc['pid']}   CPU: {proc['cpu']:.1f}%   RSS: {proc['rss_mb']:.1f} MB   Uptime: {proc['etime']}"
    )
    print(f"  App:     {proc['app_path']}   Version: {proc['version']}")
    if other_running:
        other_name = "Mysli" if bundle_id == RC_ID else "Mysli RC"
        print(f"  Note:    {other_name} is also running (shared shortcuts / Fn key can conflict).")
    if force_sample or proc["cpu"] >= cpu_threshold:
        reason = "--sample" if force_sample else f"CPU {proc['cpu']:.1f}% >= {cpu_threshold:.1f}%"
        print(f"  Sample (1 s, triggered by {reason}):")
        for line in sample_hot_frames(proc["pid"]):
            print(f"    {line}")
else:
    print(f"  Not running ({app_name}).")
    if running:
        others = ", ".join(f"{p['app_name']} (PID {p['pid']})" for p in running)
        print(f"  Running instead: {others}")

prefs = load_defaults(bundle_id)
meetings_folder = resolve_meetings_folder(prefs)

enabled_tools = []
for name, key, default in (
    ("screenshots", "screenshotShortcutsEnabled", True),
    ("clipboard", "clipboardHistoryEnabled", True),
    ("windows", "windowTilingEnabled", True),
    ("keepAwake", "keepAwakeEnabled", True),
    ("meetings", "meetingsEnabled", True),
    ("dictation", "dictationEnabled", False),
    ("launcher", "launcherEnabled", False),
):
    if bool_pref(prefs, key, default):
        enabled_tools.append(name)

print("\n[Config (non-secret)]")
print(f"  enabledTools:     {', '.join(enabled_tools) if enabled_tools else '(none)'}")
print(
    f"  dictation:        keyMode={prefs.get('dictationKeyMode', 'fn')}, "
    f"polishTool={prefs.get('dictationPolishTool', 'default')}, "
    f"language={prefs.get('dictationLanguage', 'en')}, "
    f"nearbyText={bool_pref(prefs, 'dictationNearbyText', True)}"
)
print(
    f"  meetings:         locale={prefs.get('meetingLocale', 'en_US')}, "
    f"summaryTool={prefs.get('summaryTool', 'automatic')}, "
    f"summaryStyle={prefs.get('summaryStyle', 'automatic')}, "
    f"teamsNames={bool_pref(prefs, 'teamsSpeakerNamesEnabled', False)}, "
    f"autoHidePill={bool_pref(prefs, 'autoHidePillWhenSharing', True)}"
)
print(
    f"  other:            calendarReminders={bool_pref(prefs, 'calendarRecordingRemindersEnabled', False)}, "
    f"launcherProtectedFolders={bool_pref(prefs, 'launcherProtectedFoldersRequested', False)}"
)
print(f"  meetingsFolder:   {meetings_folder} ({'exists' if meetings_folder.is_dir() else 'missing'})")

log_path, log_pid, entries = read_today_log(app_name, proc["pid"] if proc else None)

print("\n[Active / Latest Meeting]")
latest, all_meetings = find_latest_meeting(meetings_folder)
if latest is None:
    print(f"  No meeting folders found in {meetings_folder}.")
else:
    folder, stage, holders = latest
    lock_desc = (
        "LOCKED by " + ", ".join(f"{cmd} (PID {pid})" for pid, cmd in holders)
        if holders
        else ("unlocked (.lock file present, no open holder)" if (folder / ".lock").exists() else "unlocked")
    )
    print(f"  Folder:  {folder} ({len(all_meetings)} total)")
    print(f"  Stage:   {stage}   Lock: {lock_desc}")
    items = []
    for child in sorted(folder.iterdir(), key=lambda p: p.name):
        if child.is_dir():
            sub_items = sorted(child.iterdir(), key=lambda p: p.name)
            for sub in sub_items:
                if sub.is_file():
                    items.append((f"{child.name}/{sub.name}", sub.stat().st_size))
        elif child.is_file():
            items.append((child.name, child.stat().st_size))
    if items:
        print("  Files:")
        for rel, size in items:
            print(f"    {rel:<30} {fmt_size(size):>10}")

    step_lines = [e for e in entries if e["message"].startswith("Step time:") or e["message"].startswith("Echo cancellation at Stop:")]
    if step_lines:
        print(f"  Recent Step/AEC timings (PID {log_pid}):")
        for e in step_lines[-10:]:
            print(f"    {e['ts'][11:23]} {e['message']}")

print("\n[Today's Log]")
if not log_path.is_file():
    print(f"  No log file for today at {log_path}")
else:
    pid_note = f"PID {log_pid}" if proc else f"latest PID {log_pid} (not running)"
    err_lines = [e for e in entries if e["level"] == "error"]
    notice_lines = [e for e in entries if e["level"] == "notice"]
    info_lines = [e for e in entries if e["level"] == "info"]
    print(f"  File:    {log_path} ({pid_note}: {len(err_lines)} error, {len(notice_lines)} notice, {len(info_lines)} info)")

    print("  Errors:")
    if err_lines:
        for e in err_lines[-20:]:
            print(f"    {e['ts'][11:23]} [{e['category']}] {e['message']}")
    else:
        print("    (none)")

    print("  Recent notices (last 20):")
    if notice_lines:
        for e in notice_lines[-20:]:
            print(f"    {e['ts'][11:23]} [{e['category']}] {e['message']}")
    else:
        print("    (none)")

    recent_focus = [
        e
        for e in entries
        if e["category"] in ("dictation", "meeting", "teams", "launcher") and e["level"] != "error"
    ]
    print("  Recent dictation / meeting / teams / launcher lines (last 15):")
    if recent_focus:
        for e in recent_focus[-15:]:
            print(f"    {e['ts'][11:23]} {e['level']:<6} [{e['category']}] {e['message']}")
    else:
        print("    (none)")
PY
