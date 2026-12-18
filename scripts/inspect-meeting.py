#!/usr/bin/env python3
"""Read-only quantitative diagnostic report for a Mysli meeting folder.

Inspects audio/me.caf and audio/them.caf (exact durations, track drift, RMS loudness,
peak/clipping, silence ratio, and cross-track correlation / echo bleed), plus
transcript.md, summary.md, review.json, notes.md, and matching log timings.

Never modifies or creates any files inside the meeting folder.
"""

import argparse
import array
import datetime
import json
import math
import os
import plistlib
import re
import struct
import subprocess
import sys
import tempfile
import wave
from collections import Counter
from pathlib import Path

RELEASE_ID = "io.github.christianvilen.mysli"
RC_ID = "io.github.christianvilen.mysli.rc"

RECORDING_NAME_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})_(\d{2})-(\d{2})(?:-(\d+))?$")
SPOKEN_LINE_RE = re.compile(r"^\*\*\[(\d{2,}:\d{2}:\d{2})\] ([^*\n]+):\*\* (.*)$")
LANG_TAG_RE = re.compile(r"^\[([A-Z]{2,3})\] (.*)$")
LOG_LINE_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})\.(\d{3}) ([+-]\d{4}) \[(\d+)\] (info|notice|error) ([A-Za-z][A-Za-z0-9]*): (.*)$"
)
KNOWN_WORDS_NOTE_RE = re.compile(r"\n---\n\nKnown words applied: ([^\n]+)")


def fmt_size(num_bytes: int) -> str:
    if num_bytes < 1024:
        return f"{num_bytes} B"
    if num_bytes < 1024 * 1024:
        return f"{num_bytes / 1024.0:.1f} KB"
    return f"{num_bytes / (1024.0 * 1024.0):.1f} MB"


def fmt_db(linear_ratio: float) -> str:
    if linear_ratio <= 0:
        return "-inf dBFS"
    return f"{20.0 * math.log10(linear_ratio):.1f} dBFS"


def fmt_duration(seconds: float) -> str:
    mins = int(seconds) // 60
    rem = seconds - mins * 60
    if mins >= 60:
        hrs = mins // 60
        mins = mins % 60
        return f"{hrs}h {mins:02d}m {rem:05.2f}s"
    if mins > 0:
        return f"{mins}m {rem:05.2f}s"
    return f"{rem:.2f}s"


def load_defaults(bundle_id: str) -> dict:
    try:
        res = subprocess.run(["defaults", "export", bundle_id, "-"], capture_output=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return {}
    if res.returncode != 0 or not res.stdout:
        return {}
    try:
        data = plistlib.loads(res.stdout)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def resolve_meetings_folder(mode: str) -> Path:
    home = Path.home()
    ids = [RC_ID] if mode == "rc" else ([RELEASE_ID] if mode == "release" else [RC_ID, RELEASE_ID])
    for bundle_id in ids:
        prefs = load_defaults(bundle_id)
        raw = prefs.get("meetingsFolder")
        if isinstance(raw, str) and raw.strip():
            return Path(os.path.expanduser(raw.strip()))
    preferred = home / "mysli-meetings"
    legacy = home / "Meetings"
    if legacy.is_dir() and not preferred.is_dir():
        return legacy
    return preferred


def find_latest_meeting(root: Path) -> Path | None:
    if not root.is_dir():
        return None
    dirs = [
        p
        for p in root.iterdir()
        if p.is_dir() and not p.is_symlink() and not p.name.startswith(".")
        and (
            RECORDING_NAME_RE.match(p.name)
            or (p / "summary.md").is_file()
            or (p / "transcript.md").is_file()
            or (p / "audio").is_dir()
        )
    ]
    if not dirs:
        return None
    dirs.sort(key=lambda p: (p.name, p.stat().st_mtime), reverse=True)
    return dirs[0]


def lock_holders(lock_path: Path) -> list[tuple[str, str]]:
    if not lock_path.exists():
        return []
    try:
        res = subprocess.run(["lsof", "-F", "pc", "--", str(lock_path)], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return []
    if res.returncode != 0 or not res.stdout.strip():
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


def meeting_stage(folder: Path) -> str:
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


def read_caf_pcm_int16(path: Path) -> tuple[dict, array.array]:
    """Read a CAF LPCM audio file directly into normalized Int16 mono samples without touching disk.

    Handles open/in-progress recordings where the CAF data chunk size is -1.
    Falls back to `afconvert` into a temporary WAV only for non-LPCM or exotic formats.
    """
    file_size = path.stat().st_size
    with path.open("rb") as f:
        header = f.read(8)
        if len(header) < 8 or header[:4] != b"caff":
            raise ValueError("Not a CAF file")
        desc = None
        data_offset = None
        data_len = None
        is_open_chunk = False
        while True:
            ch = f.read(12)
            if len(ch) < 12:
                break
            ctype, csize = struct.unpack(">4sq", ch)
            if ctype == b"desc":
                raw_desc = f.read(32)
                if len(raw_desc) < 32:
                    raise ValueError("Truncated CAF desc chunk")
                sr, fmt_id, fmt_flags, bpp, fpp, channels, bits = struct.unpack(">d4sIIIII", raw_desc)
                desc = {
                    "sample_rate": sr,
                    "format_id": fmt_id.decode("ascii", errors="replace"),
                    "format_flags": fmt_flags,
                    "bytes_per_packet": bpp,
                    "frames_per_packet": fpp,
                    "channels": channels,
                    "bits": bits,
                }
                if csize > 32:
                    f.seek(csize - 32, os.SEEK_CUR)
            elif ctype == b"data":
                _edit_count = f.read(4)
                data_offset = f.tell()
                if csize < 0:
                    is_open_chunk = True
                    data_len = max(0, file_size - data_offset)
                    break
                data_len = max(0, csize - 4)
                break
            else:
                if csize < 0:
                    break
                f.seek(csize, os.SEEK_CUR)

        if desc is None or data_offset is None:
            raise ValueError("CAF missing desc or data chunk")

        is_float = bool(desc["format_flags"] & 1)
        is_little_endian = bool(desc["format_flags"] & 2)

        if desc["format_id"] == "lpcm" and desc["channels"] == 1 and not is_float and desc["bits"] == 16:
            # Align to whole Int16 frames in case the file is being written live.
            usable = data_len - (data_len % 2)
            f.seek(data_offset)
            raw_bytes = f.read(usable)
            samples = array.array("h")
            samples.frombytes(raw_bytes)
            host_little = sys.byteorder == "little"
            if is_little_endian != host_little:
                samples.byteswap()
            desc["open_data_chunk"] = is_open_chunk
            desc["file_size"] = file_size
            desc["frame_count"] = len(samples)
            return desc, samples

    # Fallback via afconvert into a temp WAV outside the meeting folder.
    fd, wav_path = tempfile.mkstemp(prefix="mysli-inspect-", suffix=".wav")
    os.close(fd)
    try:
        res = subprocess.run(
            ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(path), wav_path],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if res.returncode != 0:
            raise RuntimeError(res.stderr.strip() or "afconvert failed")
        with wave.open(wav_path, "rb") as wf:
            raw_bytes = wf.readframes(wf.getnframes())
            samples = array.array("h")
            samples.frombytes(raw_bytes)
            if sys.byteorder != "little":
                samples.byteswap()
            desc["open_data_chunk"] = is_open_chunk
            desc["file_size"] = file_size
            desc["frame_count"] = len(samples)
            desc["decoded_via"] = "afconvert"
            return desc, samples
    finally:
        try:
            os.unlink(wav_path)
        except OSError:
            pass


def analyze_track(samples: array.array, sample_rate: float) -> dict:
    n = len(samples)
    if n == 0:
        return {
            "duration": 0.0,
            "rms_norm": 0.0,
            "active_rms_norm": 0.0,
            "peak_norm": 0.0,
            "clipped": 0,
            "silence_pct": 100.0,
            "frame_rms": [],
        }

    # 20 ms frames for silence % and fast envelope analysis (320 samples at 16 kHz).
    frame_len = max(1, int(round(sample_rate * 0.020)))
    silence_peak_threshold = 33  # ~-60 dBFS on Int16
    total_sq = 0.0
    active_sq = 0.0
    active_samples = 0
    peak = 0
    clipped = 0
    silent_frames = 0
    total_frames = 0
    frame_rms = []

    for start in range(0, n, frame_len):
        chunk = samples[start : start + frame_len]
        c_len = len(chunk)
        if c_len == 0:
            break
        c_sq = 0
        c_peak = 0
        for s in chunk:
            a = -s if s < 0 else s
            c_sq += s * s
            if a > c_peak:
                c_peak = a
            if a >= 32767:
                clipped += 1
        if c_peak > peak:
            peak = c_peak
        total_sq += c_sq
        total_frames += 1
        rms_int = math.sqrt(c_sq / c_len)
        frame_rms.append(rms_int)
        if c_peak < silence_peak_threshold:
            silent_frames += 1
        else:
            active_sq += c_sq
            active_samples += c_len

    rms_norm = math.sqrt(total_sq / n) / 32768.0
    active_rms_norm = (math.sqrt(active_sq / active_samples) / 32768.0) if active_samples > 0 else 0.0
    return {
        "duration": n / sample_rate,
        "rms_norm": rms_norm,
        "active_rms_norm": active_rms_norm,
        "peak_norm": peak / 32768.0,
        "clipped": clipped,
        "silence_pct": (100.0 * silent_frames / total_frames) if total_frames > 0 else 100.0,
        "frame_rms": frame_rms,
    }


def analyze_cross_track(me: array.array, them: array.array, me_stats: dict, them_stats: dict, sr: float) -> dict:
    """Measure cross-track correlation and echo bleed between me.caf and them.caf."""
    overlap = min(len(me), len(them))
    if overlap < int(sr * 0.2):
        return {"insufficient": True}

    # 1. Envelope correlation (20 ms RMS frames) across lags -20 ms .. +160 ms (step 20 ms).
    me_env = me_stats["frame_rms"]
    them_env = them_stats["frame_rms"]
    env_n = min(len(me_env), len(them_env))

    def pearson_env(lag_frames: int) -> float | None:
        if lag_frames >= 0:
            xs = them_env[: env_n - lag_frames]
            ys = me_env[lag_frames:env_n]
        else:
            k = -lag_frames
            xs = them_env[k:env_n]
            ys = me_env[: env_n - k]
        m = len(xs)
        if m < 5:
            return None
        mx = sum(xs) / m
        my = sum(ys) / m
        num = 0.0
        dx2 = 0.0
        dy2 = 0.0
        for x, y in zip(xs, ys):
            dx = x - mx
            dy = y - my
            num += dx * dy
            dx2 += dx * dx
            dy2 += dy * dy
        denom = math.sqrt(dx2 * dy2)
        if denom < 1e-9:
            return 0.0
        return num / denom

    env_lag0 = pearson_env(0)
    best_env_corr = None
    best_env_lag_ms = 0
    for lag in range(-1, 9):  # -20 ms to +160 ms
        c = pearson_env(lag)
        if c is not None and (best_env_corr is None or c > best_env_corr):
            best_env_corr = c
            best_env_lag_ms = lag * 20

    # 2. Active-far-end bleed ratio: compare me RMS when them is active (> -35 dBFS) vs silent (< -55 dBFS).
    them_active_thresh = 32768.0 * (10.0 ** (-35.0 / 20.0))  # ~583
    them_silent_thresh = 32768.0 * (10.0 ** (-55.0 / 20.0))  # ~58
    me_when_them_loud_sq = []
    them_loud_sq = []
    me_when_them_quiet_sq = []
    for m_rms, t_rms in zip(me_env[:env_n], them_env[:env_n]):
        if t_rms >= them_active_thresh:
            me_when_them_loud_sq.append(m_rms * m_rms)
            them_loud_sq.append(t_rms * t_rms)
        elif t_rms <= them_silent_thresh:
            me_when_them_quiet_sq.append(m_rms * m_rms)

    bleed_db = None
    if me_when_them_loud_sq and them_loud_sq:
        me_loud_rms = math.sqrt(sum(me_when_them_loud_sq) / len(me_when_them_loud_sq))
        them_loud_rms = math.sqrt(sum(them_loud_sq) / len(them_loud_sq))
        if them_loud_rms > 0 and me_loud_rms > 0:
            bleed_db = 20.0 * math.log10(me_loud_rms / them_loud_rms)
        elif them_loud_rms > 0:
            bleed_db = float("-inf")

    me_quiet_db = None
    if me_when_them_quiet_sq:
        me_quiet_rms = math.sqrt(sum(me_when_them_quiet_sq) / len(me_when_them_quiet_sq)) / 32768.0
        me_quiet_db = 20.0 * math.log10(me_quiet_rms) if me_quiet_rms > 0 else float("-inf")

    # 3. Direct waveform Pearson correlation at lag 0 (over up to 60 s sampled from loudest them window).
    win_samples = min(overlap, int(sr * 10))
    best_start = 0
    if overlap > win_samples and env_n > 0:
        win_frames = max(1, win_samples // max(1, int(round(sr * 0.020))))
        cur = sum(them_env[:win_frames])
        best_sum = cur
        best_frame = 0
        for i in range(win_frames, env_n):
            cur += them_env[i] - them_env[i - win_frames]
            if cur > best_sum:
                best_sum = cur
                best_frame = i - win_frames + 1
        best_start = min(overlap - win_samples, best_frame * int(round(sr * 0.020)))

    num = 0.0
    m2 = 0.0
    t2 = 0.0
    for i in range(best_start, best_start + win_samples):
        ms = me[i]
        ts = them[i]
        num += ms * ts
        m2 += ms * ms
        t2 += ts * ts
    wave_lag0 = (num / math.sqrt(m2 * t2)) if (m2 > 0 and t2 > 0) else 0.0

    return {
        "insufficient": False,
        "wave_lag0": wave_lag0,
        "env_lag0": env_lag0,
        "best_env_corr": best_env_corr,
        "best_env_lag_ms": best_env_lag_ms,
        "them_active_frames": len(me_when_them_loud_sq),
        "bleed_db": bleed_db,
        "me_during_them_silent_dbfs": me_quiet_db,
    }


def analyze_transcript(path: Path) -> dict:
    text = path.read_text(encoding="utf-8", errors="replace")
    lines = text.splitlines()
    speaker_lines: Counter[str] = Counter()
    speaker_words: Counter[str] = Counter()
    lang_tags: Counter[str] = Counter()
    total_lines = 0
    total_words = 0
    first_ts = None
    last_ts = None
    longest_run_speaker = None
    longest_run_lines = 0
    longest_run_words = 0
    cur_speaker = None
    cur_lines = 0
    cur_words = 0
    transcriber_line = None

    for raw in lines:
        if transcriber_line is None and raw.startswith("Transcript by "):
            transcriber_line = raw.strip()
        m = SPOKEN_LINE_RE.match(raw)
        if not m:
            continue
        ts, speaker, body = m.group(1), m.group(2), m.group(3)
        lm = LANG_TAG_RE.match(body)
        if lm:
            lang_tags[lm.group(1)] += 1
            body = lm.group(2)
        words = len(body.split())
        total_lines += 1
        total_words += words
        speaker_lines[speaker] += 1
        speaker_words[speaker] += words
        if first_ts is None:
            first_ts = ts
        last_ts = ts
        if speaker == cur_speaker:
            cur_lines += 1
            cur_words += words
        else:
            cur_speaker = speaker
            cur_lines = 1
            cur_words = words
        if cur_lines > longest_run_lines or (cur_lines == longest_run_lines and cur_words > longest_run_words):
            longest_run_speaker = cur_speaker
            longest_run_lines = cur_lines
            longest_run_words = cur_words

    kw_match = KNOWN_WORDS_NOTE_RE.search(text)
    kw_note = kw_match.group(1).strip() if kw_match else None
    is_silent = "No speech was detected." in text and total_lines == 0

    return {
        "size": path.stat().st_size,
        "transcriber": transcriber_line,
        "total_lines": total_lines,
        "total_words": total_words,
        "speaker_lines": speaker_lines,
        "speaker_words": speaker_words,
        "lang_tags": lang_tags,
        "first_ts": first_ts,
        "last_ts": last_ts,
        "longest_run": (longest_run_speaker, longest_run_lines, longest_run_words),
        "known_words_note": kw_note,
        "is_silent": is_silent,
    }


def analyze_summary(path: Path) -> dict:
    text = path.read_text(encoding="utf-8", errors="replace")
    headings = []
    open_actions = 0
    done_actions = 0
    for raw in text.splitlines():
        s = raw.strip()
        if s.startswith("## "):
            headings.append(s[3:].strip())
        elif s.startswith("- [ ]"):
            open_actions += 1
        elif s.startswith("- [x]") or s.startswith("- [X]"):
            done_actions += 1
    return {
        "size": path.stat().st_size,
        "words": len(text.split()),
        "headings": headings,
        "open_actions": open_actions,
        "done_actions": done_actions,
    }


def analyze_review(folder: Path) -> dict | None:
    rev = folder / "review.json"
    if not rev.is_file():
        return None
    try:
        payload = json.loads(rev.read_text(encoding="utf-8"))
        if isinstance(payload, dict) and isinstance(payload.get("questions"), list):
            questions = payload["questions"]
        elif isinstance(payload, list):
            questions = payload
        else:
            return {"error": "unexpected JSON shape"}
    except Exception as exc:
        return {"error": str(exc)}
    kinds = Counter(str(q.get("kind", "?")) for q in questions if isinstance(q, dict))
    skipped = 0
    skip_path = folder / "review-skipped.json"
    if skip_path.is_file():
        try:
            skip_data = json.loads(skip_path.read_text(encoding="utf-8"))
            if isinstance(skip_data, dict) and isinstance(skip_data.get("skipped"), list):
                skipped = len(skip_data["skipped"])
            elif isinstance(skip_data, list):
                skipped = len(skip_data)
        except Exception:
            pass
    return {"total": len(questions), "kinds": kinds, "skipped": skipped}


def find_matching_logs(folder: Path, duration_s: float, mode: str, explicit_log: Path | None) -> tuple[Path | None, list[str]]:
    m = RECORDING_NAME_RE.match(folder.name)
    if not m:
        return None, []
    date_str = f"{m.group(1)}-{m.group(2)}-{m.group(3)}"
    start_dt = datetime.datetime(int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4)), int(m.group(5)))
    window_start = start_dt - datetime.timedelta(seconds=30)
    window_end = start_dt + datetime.timedelta(seconds=max(duration_s, 60.0) + 900.0)

    candidates: list[Path] = []
    if explicit_log:
        candidates.append(explicit_log)
    else:
        app_dirs = ["Mysli RC"] if mode == "rc" else (["Mysli"] if mode == "release" else ["Mysli RC", "Mysli"])
        for app_dir in app_dirs:
            p = Path.home() / "Library" / "Logs" / app_dir / f"Mysli-{date_str}.log"
            if p.is_file():
                candidates.append(p)

    interesting_prefixes = (
        "Meeting recording ",
        "Live transcript ",
        "No live transcript:",
        "First ",
        "Echo cancellation at Stop:",
        "Step time:",
        "Teams speaker names",
        "Failed to flush",
        "Summary ",
    )

    for log_path in candidates:
        matches = []
        for raw in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
            lm = LOG_LINE_RE.match(raw)
            if not lm:
                continue
            dt = datetime.datetime.strptime(f"{lm.group(1)} {lm.group(2)}", "%Y-%m-%d %H:%M:%S")
            if not (window_start <= dt <= window_end):
                continue
            level, cat, msg = lm.group(6), lm.group(7), lm.group(8)
            if cat in ("meeting", "teams") and (level == "error" or msg.startswith(interesting_prefixes)):
                matches.append(f"{lm.group(2)}.{lm.group(3)} [{lm.group(5)}] {level:<6} {cat}: {msg}")
        if matches:
            return log_path, matches
    return (candidates[0] if candidates else None), []


def main() -> int:
    parser = argparse.ArgumentParser(description="Quantitative read-only report for a Mysli meeting folder.")
    parser.add_argument("folder", nargs="?", help="Path to a meeting folder (defaults to latest meeting)")
    parser.add_argument("--rc", action="store_true", help="Resolve defaults/logs for Mysli RC")
    parser.add_argument("--release", action="store_true", help="Resolve defaults/logs for released Mysli")
    parser.add_argument("--no-audio", action="store_true", help="Skip decoding CAF audio samples")
    parser.add_argument("--log", type=Path, help="Explicit log file path to match timings against")
    args = parser.parse_args()

    mode = "rc" if args.rc else ("release" if args.release else "auto")

    if args.folder:
        folder = Path(os.path.expanduser(args.folder)).resolve()
    else:
        root = resolve_meetings_folder(mode)
        latest = find_latest_meeting(root)
        if latest is None:
            print(f"No meeting folders found in {root}", file=sys.stderr)
            return 1
        folder = latest.resolve()

    if not folder.is_dir():
        print(f"Meeting folder does not exist: {folder}", file=sys.stderr)
        return 1

    stage = meeting_stage(folder)
    holders = lock_holders(folder / ".lock")
    lock_desc = (
        "LOCKED by " + ", ".join(f"{cmd} (PID {pid})" for pid, cmd in holders)
        if holders
        else ("unlocked (.lock present)" if (folder / ".lock").exists() else "unlocked")
    )

    print(f"=== Meeting Inspect: {folder.name} ===")
    print(f"  Path:   {folder}")
    print(f"  Stage:  {stage}   Lock: {lock_desc}")

    file_rows = []
    for child in sorted(folder.iterdir(), key=lambda p: p.name):
        if child.is_dir():
            for sub in sorted(child.iterdir(), key=lambda p: p.name):
                if sub.is_file():
                    file_rows.append((f"{child.name}/{sub.name}", sub.stat().st_size))
        elif child.is_file():
            file_rows.append((child.name, child.stat().st_size))
    if file_rows:
        print("  Files:")
        for rel, sz in file_rows:
            print(f"    {rel:<30} {fmt_size(sz):>10}")

    max_duration = 0.0
    print("\n[Audio Tracks]")
    audio_dir = folder / "audio"
    track_samples: dict[str, array.array] = {}
    track_stats: dict[str, dict] = {}
    track_descs: dict[str, dict] = {}

    if args.no_audio:
        print("  (skipped via --no-audio)")
    else:
        for label, fname in (("me", "me.caf"), ("them", "them.caf")):
            p = audio_dir / fname
            if not p.is_file():
                print(f"  {fname}: missing")
                continue
            try:
                desc, samples = read_caf_pcm_int16(p)
                stats = analyze_track(samples, desc["sample_rate"])
                track_samples[label] = samples
                track_stats[label] = stats
                track_descs[label] = desc
                max_duration = max(max_duration, stats["duration"])
                open_tag = " [open/live]" if desc.get("open_data_chunk") else ""
                print(
                    f"  {fname:<8} {int(desc['sample_rate'])} Hz {desc['channels']}ch {desc['bits']}-bit {desc['format_id']}"
                    f" | {fmt_duration(stats['duration'])} ({desc['frame_count']} frames){open_tag}"
                )
                print(
                    f"           RMS: {fmt_db(stats['rms_norm'])} (active {fmt_db(stats['active_rms_norm'])})"
                    f" | Peak: {fmt_db(stats['peak_norm'])} | Clipped: {stats['clipped']} | Silence: {stats['silence_pct']:.1f}%"
                )
            except Exception as exc:
                print(f"  {fname}: error reading audio ({exc})")

        if "me" in track_stats and "them" in track_stats:
            drift_ms = (track_stats["me"]["duration"] - track_stats["them"]["duration"]) * 1000.0
            print(f"  Track drift (me - them): {drift_ms:+.1f} ms")
            sr = track_descs["me"]["sample_rate"]
            if sr == track_descs["them"]["sample_rate"]:
                cross = analyze_cross_track(
                    track_samples["me"], track_samples["them"], track_stats["me"], track_stats["them"], sr
                )
                if cross.get("insufficient"):
                    print("  Cross-track echo check: insufficient overlapping audio")
                else:
                    bleed_s = (
                        "n/a (them silent)"
                        if cross["bleed_db"] is None
                        else ("-inf dB" if math.isinf(cross["bleed_db"]) else f"{cross['bleed_db']:+.1f} dB")
                    )
                    quiet_s = (
                        "n/a"
                        if cross["me_during_them_silent_dbfs"] is None
                        else (
                            "-inf dBFS"
                            if math.isinf(cross["me_during_them_silent_dbfs"])
                            else f"{cross['me_during_them_silent_dbfs']:.1f} dBFS"
                        )
                    )
                    env0 = f"{cross['env_lag0']:+.3f}" if cross["env_lag0"] is not None else "n/a"
                    best_c = f"{cross['best_env_corr']:+.3f}" if cross["best_env_corr"] is not None else "n/a"
                    print(
                        f"  Cross-track bleed: wave_r(0)={cross['wave_lag0']:+.3f} | env_r(0)={env0} | "
                        f"peak_env_r={best_c} at {cross['best_env_lag_ms']:+d} ms"
                    )
                    print(
                        f"           me/them ratio during active them ({cross['them_active_frames']} frames): {bleed_s}"
                        f" | me during silent them: {quiet_s}"
                    )

    print("\n[Transcript]")
    transcript_path = folder / "transcript.md"
    if not transcript_path.is_file():
        print("  transcript.md: missing")
    else:
        tr = analyze_transcript(transcript_path)
        if tr["transcriber"]:
            print(f"  Engine:  {tr['transcriber']}")
        if tr["is_silent"]:
            print("  Result:  No speech was detected.")
        else:
            span = f"{tr['first_ts']} -> {tr['last_ts']}" if tr["first_ts"] else "n/a"
            print(f"  Lines:   {tr['total_lines']}   Words: {tr['total_words']}   Span: {span}")
            if tr["speaker_lines"]:
                parts = [
                    f"{spk}: {cnt} lines / {tr['speaker_words'][spk]} words"
                    for spk, cnt in tr["speaker_lines"].most_common()
                ]
                print(f"  Speakers: {'; '.join(parts)}")
            if tr["longest_run"][0]:
                spk, ln, wd = tr["longest_run"]
                print(f"  Longest run: {spk} ({ln} lines, {wd} words)")
            if tr["lang_tags"]:
                tags = ", ".join(f"{k}={v}" for k, v in tr["lang_tags"].most_common())
                print(f"  Language tags: {tags}")
        if tr["known_words_note"]:
            print(f"  Known words applied: {tr['known_words_note']}")
        heard_path = folder / ".transcript-as-heard.md"
        if heard_path.is_file():
            same = heard_path.read_bytes() == transcript_path.read_bytes()
            print(f"  .transcript-as-heard.md: present ({'identical to transcript.md' if same else 'differs from transcript.md'})")

    print("\n[Summary, Notes & Review]")
    summary_path = folder / "summary.md"
    if summary_path.is_file():
        sm = analyze_summary(summary_path)
        headings = ", ".join(sm["headings"]) if sm["headings"] else "(none)"
        print(
            f"  summary.md: {fmt_size(sm['size'])}, {sm['words']} words, "
            f"actions={sm['open_actions']} open / {sm['done_actions']} done"
        )
        print(f"  Headings:   {headings}")
    else:
        print("  summary.md: missing")

    error_path = folder / "error.md"
    if error_path.is_file():
        first_line = error_path.read_text(encoding="utf-8", errors="replace").splitlines()[:3]
        print(f"  error.md:   PRESENT ({' | '.join(l.strip() for l in first_line if l.strip())})")

    notes_path = folder / "notes.md"
    if notes_path.is_file():
        nlines = len(notes_path.read_text(encoding="utf-8", errors="replace").splitlines())
        attachments = list((folder / "attachments").iterdir()) if (folder / "attachments").is_dir() else []
        print(f"  notes.md:   present ({nlines} lines, {len(attachments)} attachments)")
    else:
        print("  notes.md:   absent")

    rev = analyze_review(folder)
    if rev is None:
        print("  review.json: absent")
    elif "error" in rev:
        print(f"  review.json: parse error ({rev['error']})")
    else:
        kinds = ", ".join(f"{k}={v}" for k, v in rev["kinds"].most_common()) or "none"
        print(f"  review.json: {rev['total']} questions ({kinds}), skipped={rev['skipped']}")

    log_path, log_lines = find_matching_logs(folder, max_duration, mode, args.log)
    print("\n[Matching Log Lines]")
    if not log_path:
        print("  (no matching day log file found)")
    elif not log_lines:
        print(f"  No meeting/teams milestone lines in {log_path} near {folder.name}")
    else:
        print(f"  Source: {log_path}")
        for line in log_lines:
            print(f"    {line}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
