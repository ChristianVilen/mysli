#!/usr/bin/env python3
"""Manage Mysli's plain-English changelog (site/src/data/changelog.json).

Single source of truth for:
  - https://getmysli.app/changelog
  - GitHub Release descriptions
  - Sparkle in-app update release notes

Subcommands:
  validate               Validate site/src/data/changelog.json
  next-version <bump>    Compute the next version (patch|minor|major) for scripts/release.sh, matching release.yml
  has <version>          Exit 0 if <version> already exists in changelog.json, else 1
  render <version>       Render clean Markdown release notes for <version>
  keep-released <tags>   Remove the entries without a public release (used by deploy-site.yml)
  draft [version]        Draft a plain-English entry from git commits using local claude/agy CLI
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CHANGELOG = REPO_ROOT / "site" / "src" / "data" / "changelog.json"
ALLOWED_HEADINGS = ("New", "Improved", "Fixed")
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
CHANGELOG_URL = "https://getmysli.app/changelog"


class ChangelogError(Exception):
    """Raised when changelog data or CLI generation is invalid."""


def normalize_version(raw: str) -> str:
    version = raw.strip()
    if version.startswith(("V", "v")):
        version = version[1:]
    if not VERSION_RE.match(version):
        raise ChangelogError(f"Bad version '{raw}'. Expected X.Y.Z (for example 1.3.1).")
    return version


def release_anchor(version: str) -> str:
    return f"v{version.replace('.', '-')}"


def load_changelog(path: Path = DEFAULT_CHANGELOG) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise ChangelogError(f"Changelog file not found: {path}") from exc
    except json.JSONDecodeError as exc:
        raise ChangelogError(f"Invalid JSON in {path}: {exc}") from exc
    validate_changelog(data)
    return data


def save_changelog(data: dict[str, Any], path: Path = DEFAULT_CHANGELOG) -> None:
    validate_changelog(data)
    # Tab indentation matches site/biome.json so `just site-check` stays clean.
    text = json.dumps(data, indent="\t", ensure_ascii=False) + "\n"
    path.write_text(text, encoding="utf-8")


def validate_sections(sections: Any, context: str) -> None:
    if not isinstance(sections, list) or not sections:
        raise ChangelogError(f"{context}: 'sections' must be a non-empty list.")
    seen_headings: set[str] = set()
    for idx, section in enumerate(sections):
        if not isinstance(section, dict):
            raise ChangelogError(f"{context}.sections[{idx}]: must be an object.")
        heading = section.get("heading")
        if heading not in ALLOWED_HEADINGS:
            raise ChangelogError(
                f"{context}.sections[{idx}]: heading must be one of {ALLOWED_HEADINGS}, got {heading!r}."
            )
        if heading in seen_headings:
            raise ChangelogError(f"{context}: duplicate section heading {heading!r}.")
        seen_headings.add(heading)
        items = section.get("items")
        if not isinstance(items, list) or not items:
            raise ChangelogError(f"{context}.sections[{idx}]: 'items' must be a non-empty list.")
        for item_idx, item in enumerate(items):
            validate_item(item, f"{context}.sections[{idx}].items[{item_idx}]")


def validate_item(item: Any, context: str) -> None:
    if not isinstance(item, dict):
        raise ChangelogError(f"{context}: must be an object with 'lead' and 'text'.")
    for key in ("lead", "text"):
        val = item.get(key)
        if not isinstance(val, str) or not val.strip():
            raise ChangelogError(f"{context}.{key}: must be a non-empty string.")


def validate_release(release: Any, context: str) -> None:
    if not isinstance(release, dict):
        raise ChangelogError(f"{context}: must be an object.")
    version = release.get("version")
    if not isinstance(version, str) or not VERSION_RE.match(version):
        raise ChangelogError(f"{context}.version: invalid version {version!r}.")
    expected_tag = f"V{version}"
    if release.get("tag") != expected_tag:
        raise ChangelogError(f"{context}.tag: expected {expected_tag!r}, got {release.get('tag')!r}.")
    date = release.get("date")
    if not isinstance(date, str) or not DATE_RE.match(date):
        raise ChangelogError(f"{context}.date: expected YYYY-MM-DD, got {date!r}.")
    for key in ("title", "summary"):
        val = release.get(key)
        if not isinstance(val, str) or not val.strip():
            raise ChangelogError(f"{context}.{key}: must be a non-empty string.")
    validate_sections(release.get("sections"), context)


def validate_changelog(data: Any) -> None:
    if not isinstance(data, dict):
        raise ChangelogError("Changelog root must be a JSON object.")
    releases = data.get("releases")
    if not isinstance(releases, list) or not releases:
        raise ChangelogError("'releases' must be a non-empty list.")
    seen_versions: set[str] = set()
    for idx, release in enumerate(releases):
        validate_release(release, f"releases[{idx}]")
        version = release["version"]
        if version in seen_versions:
            raise ChangelogError(f"Duplicate release version {version!r}.")
        seen_versions.add(version)
    earlier = data.get("earlierHighlights")
    if earlier is not None:
        if not isinstance(earlier, dict):
            raise ChangelogError("'earlierHighlights' must be an object.")
        for key in ("range", "dateRange", "title", "summary"):
            val = earlier.get(key)
            if not isinstance(val, str) or not val.strip():
                raise ChangelogError(f"earlierHighlights.{key}: must be a non-empty string.")
        items = earlier.get("items")
        if not isinstance(items, list) or not items:
            raise ChangelogError("earlierHighlights.items: must be a non-empty list.")
        for idx, item in enumerate(items):
            validate_item(item, f"earlierHighlights.items[{idx}]")


def find_release(data: dict[str, Any], version: str) -> dict[str, Any] | None:
    target = normalize_version(version)
    for release in data["releases"]:
        if release["version"] == target:
            return release
    return None


def keep_released(data: dict[str, Any], released_tags: list[str]) -> dict[str, Any]:
    """Return the changelog without the versions that nobody can download yet."""
    kept = [r for r in data["releases"] if r["tag"] in released_tags]
    if not kept:
        raise ChangelogError("None of the changelog versions has a public release.")
    return {**data, "releases": kept}


def render_markdown(release: dict[str, Any]) -> str:
    lines = [
        f"## {release['title']}",
        "",
        release["summary"],
        "",
    ]
    for section in release["sections"]:
        lines.append(f"### {section['heading']}")
        lines.append("")
        for item in section["items"]:
            lines.append(f"- **{item['lead']}:** {item['text']}")
        lines.append("")
    anchor = release_anchor(release["version"])
    lines.append(f"[Read full changelog on getmysli.app]({CHANGELOG_URL}#{anchor})")
    return "\n".join(lines) + "\n"


def upsert_release(data: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
    validate_release(entry, "new release")
    remaining = [r for r in data["releases"] if r["version"] != entry["version"]]
    updated = dict(data)
    updated["releases"] = [entry, *remaining]
    validate_changelog(updated)
    return updated


def run_git(args: list[str], cwd: Path = REPO_ROOT) -> str:
    result = subprocess.run(
        ["git", *args],
        cwd=cwd,
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout


def compute_next_version(
    bump: str,
    tags: list[str],
    head_tags: list[str],
) -> tuple[str, str]:
    """Return (version, previous_tag) matching .github/workflows/release.yml."""
    if bump not in ("patch", "minor", "major"):
        raise ChangelogError(f"Unknown bump '{bump}'. Use patch, minor, or major.")
    if head_tags:
        current = head_tags[0]
        previous = ""
        found = False
        for tag in tags:
            if found:
                previous = tag
                break
            if tag == current:
                found = True
        return normalize_version(current), previous

    previous = tags[0] if tags else ""
    last = normalize_version(previous) if previous else "0.0.0"
    major, minor, patch = (int(part) for part in last.split("."))
    if bump == "major":
        major, minor, patch = major + 1, 0, 0
    elif bump == "minor":
        minor, patch = minor + 1, 0
    else:
        patch += 1
    return f"{major}.{minor}.{patch}", previous


def git_version_info(bump: str, cwd: Path = REPO_ROOT) -> tuple[str, str]:
    tags = [t for t in run_git(["tag", "--list", "V*", "--sort=-version:refname"], cwd).splitlines() if t.strip()]
    head_tags = [
        t
        for t in run_git(
            ["tag", "--points-at", "HEAD", "--list", "V*", "--sort=-version:refname"], cwd
        ).splitlines()
        if t.strip()
    ]
    return compute_next_version(bump, tags, head_tags)


def collect_commits(previous_tag: str, cwd: Path = REPO_ROOT) -> list[dict[str, str]]:
    rev_range = f"{previous_tag}..HEAD" if previous_tag else "HEAD"
    sep = "\x1e"
    field_sep = "\x1f"
    raw = run_git(
        ["log", "--no-merges", f"--format=%s{field_sep}%b{sep}", rev_range],
        cwd,
    )
    commits: list[dict[str, str]] = []
    for record in raw.split(sep):
        record = record.strip()
        if not record:
            continue
        subject, _, body = record.partition(field_sep)
        subject = subject.strip()
        # Keep short first paragraph of commit body for extra context without bloating the prompt.
        body_lines = [
            line.strip()
            for line in body.strip().splitlines()
            if line.strip() and not line.strip().lower().startswith(("co-authored-by:", "signed-off-by:"))
        ]
        summary_body = " ".join(body_lines)[:400]
        if subject:
            commits.append({"subject": subject, "body": summary_body})
    return commits


def build_prompt(version: str, commits: list[dict[str, str]]) -> str:
    commit_lines = []
    for c in commits[:120]:
        line = f"- {c['subject']}"
        if c["body"]:
            line += f"\n  Context: {c['body']}"
        commit_lines.append(line)
    commit_block = "\n".join(commit_lines) if commit_lines else "- Maintenance and stability improvements."

    return f"""You are writing plain-English release notes for Mysli version {version}, a friendly macOS menu bar app with seven tools: Screenshots, Clipboard history, Window tiling, Keep Awake, Meeting notes, Dictation, and Launcher.

Audience: Everyday Mac users who are NOT software developers.

Rules:
1. Write warmly, clearly, and concisely in Mysli's voice—short sentences, concrete benefits.
2. NEVER use developer jargon, code identifiers, file names, PR numbers, error types, or internal architecture terms (no "SwiftUI", "AppKit", "CGEvent", "FSEvents", "AEC", "CocoaError", "WhisperKit", "Phase 1", "refactor", "unit test", "CI", "workflow", "fallback", etc.).
3. Translate technical fixes into what a user actually notices (for example, "guard AEC coarse-delay confirmation" -> "More reliable echo removal on speakerphone calls").
4. Omit commits that have zero user-visible effect (tests, CI, agent docs, internal refactors, scripts, website-only tweaks). If ALL commits are internal/maintenance, include one honest item under "Fixed" or "Improved" such as lead "Under-the-hood improvements" with a brief friendly sentence.
5. Group items ONLY under applicable headings from: "New", "Improved", "Fixed" (in that order; omit empty headings).
6. Combine closely related commits into one clear bullet instead of listing them one by one. Aim for 1–8 crisp bullets total.
7. Each item has:
   - "lead": short bold title (2–6 words, no trailing colon or period)
   - "text": 1–2 plain sentences explaining what the user can do or what got better.
8. Return ONLY a valid JSON object (no markdown fences, no commentary) with this exact shape:
{{
  "title": "Short friendly release headline (4–10 words, no period)",
  "summary": "One friendly 1–2 sentence overview of this release.",
  "sections": [
    {{
      "heading": "New",
      "items": [
        {{"lead": "Short feature name", "text": "Plain-English explanation."}}
      ]
    }}
  ]
}}

Commits included in Mysli {version}:
{commit_block}
"""


def find_cli(preferred: str) -> tuple[str, str]:
    order = ["claude", "agy"] if preferred == "auto" else [preferred]
    extra_dirs = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        str(Path.home() / ".local" / "bin"),
    ]
    search_path = os.pathsep.join([os.environ.get("PATH", ""), *extra_dirs])
    for tool in order:
        path = shutil.which(tool, path=search_path)
        if path:
            return tool, path
    raise ChangelogError(
        f"Could not find {' or '.join(order)} on PATH. Install Claude Code (`claude`) or Antigravity (`agy`) first."
    )


def invoke_ai(tool: str, binary: str, prompt: str) -> str:
    if tool == "claude":
        cmd = [
            binary,
            "-p",
            "--model",
            "sonnet",
            "--effort",
            "medium",
            "--tools",
            "",
            "--no-session-persistence",
            "--strict-mcp-config",
        ]
        result = subprocess.run(cmd, input=prompt, capture_output=True, text=True, timeout=120)
    elif tool == "agy":
        cmd = [binary, "--sandbox", "--disable-slash-commands", "-p", prompt]
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    else:
        raise ChangelogError(f"Unsupported AI tool: {tool}")

    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()[-400:]
        raise ChangelogError(f"{tool} exited with status {result.returncode}: {detail}")
    return result.stdout.strip()


def extract_json_object(raw: str) -> dict[str, Any]:
    text = raw.strip()
    fence = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, re.DOTALL)
    if fence:
        text = fence.group(1)
    else:
        start = text.find("{")
        end = text.rfind("}")
        if start != -1 and end != -1 and end > start:
            text = text[start : end + 1]
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError as exc:
        raise ChangelogError(f"AI output was not valid JSON: {exc}\nRaw output:\n{raw[:500]}") from exc
    if not isinstance(parsed, dict):
        raise ChangelogError("AI output JSON must be an object.")
    return parsed


def normalize_ai_entry(parsed: dict[str, Any], version: str, date: str) -> dict[str, Any]:
    sections_raw = parsed.get("sections", [])
    order_index = {h: i for i, h in enumerate(ALLOWED_HEADINGS)}
    cleaned_sections = []
    for section in sections_raw:
        if not isinstance(section, dict):
            continue
        heading = section.get("heading")
        items = section.get("items")
        if heading not in ALLOWED_HEADINGS or not isinstance(items, list):
            continue
        cleaned_items = []
        for item in items:
            if not isinstance(item, dict):
                continue
            lead = str(item.get("lead", "")).strip().rstrip(":.")
            text = str(item.get("text", "")).strip()
            if lead and text:
                cleaned_items.append({"lead": lead, "text": text})
        if cleaned_items:
            cleaned_sections.append({"heading": heading, "items": cleaned_items})
    cleaned_sections.sort(key=lambda s: order_index[s["heading"]])

    entry = {
        "version": version,
        "tag": f"V{version}",
        "date": date,
        "title": str(parsed.get("title", "")).strip().rstrip("."),
        "summary": str(parsed.get("summary", "")).strip(),
        "sections": cleaned_sections,
    }
    validate_release(entry, f"drafted V{version}")
    return entry


def edit_entry_in_editor(entry: dict[str, Any]) -> dict[str, Any]:
    editor = os.environ.get("VISUAL") or os.environ.get("EDITOR") or "vi"
    with tempfile.NamedTemporaryFile("w+", suffix=".json", encoding="utf-8", delete=False) as tmp:
        tmp_path = Path(tmp.name)
        tmp.write(json.dumps(entry, indent="\t", ensure_ascii=False) + "\n")
    try:
        subprocess.run([*editor.split(), str(tmp_path)], check=True)
        edited = json.loads(tmp_path.read_text(encoding="utf-8"))
        validate_release(edited, "edited entry")
        return edited
    finally:
        tmp_path.unlink(missing_ok=True)


def cmd_validate(args: argparse.Namespace) -> int:
    load_changelog(Path(args.file))
    print(f"OK: {args.file}")
    return 0


def cmd_next_version(args: argparse.Namespace) -> int:
    version, _ = git_version_info(args.bump)
    print(version)
    return 0


def cmd_has(args: argparse.Namespace) -> int:
    data = load_changelog(Path(args.file))
    return 0 if find_release(data, args.version) is not None else 1


def cmd_render(args: argparse.Namespace) -> int:
    data = load_changelog(Path(args.file))
    release = find_release(data, args.version)
    if release is None:
        print(f"No changelog entry found for version {args.version}.", file=sys.stderr)
        return 1
    sys.stdout.write(render_markdown(release))
    return 0


def cmd_keep_released(args: argparse.Namespace) -> int:
    path = Path(args.file)
    data = load_changelog(path)
    kept = keep_released(data, args.tags)
    for release in data["releases"]:
        if release not in kept["releases"]:
            print(f"Left out {release['tag']}: it has no public release.")
    save_changelog(kept, path)
    return 0


def cmd_draft(args: argparse.Namespace) -> int:
    changelog_path = Path(args.file)
    data = load_changelog(changelog_path)

    if args.version:
        version = normalize_version(args.version)
        _, default_prev = git_version_info("patch")
        previous_tag = args.from_tag if args.from_tag is not None else default_prev
    else:
        version, default_prev = git_version_info(args.bump)
        previous_tag = args.from_tag if args.from_tag is not None else default_prev

    date = args.date or dt.date.today().isoformat()
    if not DATE_RE.match(date):
        raise ChangelogError(f"Bad date '{date}'. Expected YYYY-MM-DD.")

    commits = collect_commits(previous_tag)
    if not commits:
        raise ChangelogError(
            f"No commits found since {previous_tag or 'initial commit'}. Make a commit before drafting a release."
        )

    tool, binary = find_cli(args.tool)
    print(
        f"Drafting plain-English changelog for V{version} from {len(commits)} commit(s) "
        f"(since {previous_tag or 'start'}) using {tool}...",
        file=sys.stderr,
    )
    raw = invoke_ai(tool, binary, build_prompt(version, commits))
    entry = normalize_ai_entry(extract_json_object(raw), version, date)

    while True:
        print("\n" + "=" * 60, file=sys.stderr)
        print(f"Mysli V{entry['version']} ({entry['date']})", file=sys.stderr)
        print("=" * 60, file=sys.stderr)
        print(render_markdown(entry), file=sys.stderr)

        if args.dry_run:
            return 0
        if args.yes or not sys.stdin.isatty():
            break

        choice = input("Save this entry to site/src/data/changelog.json? [Y/e(dit)/r(egenerate)/n(cancel)] ").strip().lower()
        if choice in ("", "y", "yes"):
            break
        if choice in ("e", "edit"):
            entry = edit_entry_in_editor(entry)
            continue
        if choice in ("r", "regenerate"):
            raw = invoke_ai(tool, binary, build_prompt(version, commits))
            entry = normalize_ai_entry(extract_json_object(raw), version, date)
            continue
        if choice in ("n", "no", "q", "quit"):
            print("Cancelled. Changelog was not modified.", file=sys.stderr)
            return 1

    updated = upsert_release(data, entry)
    save_changelog(updated, changelog_path)
    print(f"Updated {changelog_path} with V{entry['version']}.", file=sys.stderr)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Manage Mysli's plain-English changelog.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_val = sub.add_parser("validate", help="Validate changelog.json")
    p_val.add_argument("--file", default=str(DEFAULT_CHANGELOG))
    p_val.set_defaults(func=cmd_validate)

    p_next = sub.add_parser("next-version", help="Print the next version for patch|minor|major")
    p_next.add_argument("bump", choices=("patch", "minor", "major"), default="patch", nargs="?")
    p_next.set_defaults(func=cmd_next_version)

    p_has = sub.add_parser("has", help="Check if a version already exists in changelog.json")
    p_has.add_argument("version")
    p_has.add_argument("--file", default=str(DEFAULT_CHANGELOG))
    p_has.set_defaults(func=cmd_has)

    p_render = sub.add_parser("render", help="Render Markdown release notes for a version")
    p_render.add_argument("version")
    p_render.add_argument("--file", default=str(DEFAULT_CHANGELOG))
    p_render.set_defaults(func=cmd_render)

    p_keep = sub.add_parser("keep-released", help="Remove the entries without a public release (the site deploy only)")
    p_keep.add_argument("tags", nargs="*", help="Tags of the public releases, e.g. V1.5.0 V1.4.0")
    p_keep.add_argument("--file", default=str(DEFAULT_CHANGELOG))
    p_keep.set_defaults(func=cmd_keep_released)

    p_draft = sub.add_parser("draft", help="Draft plain-English changelog entry using local claude/agy CLI")
    p_draft.add_argument("version", nargs="?", help="Explicit version (e.g. 1.3.1); defaults to next-version")
    p_draft.add_argument("--bump", choices=("patch", "minor", "major"), default="patch")
    p_draft.add_argument("--from", dest="from_tag", default=None, help="Previous git tag (defaults to newest V*)")
    p_draft.add_argument("--tool", choices=("auto", "claude", "agy"), default="auto")
    p_draft.add_argument("--date", default=None, help="Release date YYYY-MM-DD (defaults to today)")
    p_draft.add_argument("--file", default=str(DEFAULT_CHANGELOG))
    p_draft.add_argument("--yes", "-y", action="store_true", help="Save without interactive prompt")
    p_draft.add_argument("--dry-run", action="store_true", help="Print drafted notes without modifying changelog.json")
    p_draft.set_defaults(func=cmd_draft)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except ChangelogError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
