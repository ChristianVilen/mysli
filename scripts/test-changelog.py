#!/usr/bin/env python3
"""Unit tests for scripts/changelog.py (runs offline with zero external calls)."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "changelog.py"
SPEC = importlib.util.spec_from_file_location("changelog", SCRIPT_PATH)
assert SPEC and SPEC.loader
changelog = importlib.util.module_from_spec(SPEC)
sys.modules["changelog"] = changelog
SPEC.loader.exec_module(changelog)


class ChangelogTests(unittest.TestCase):
    def test_repo_changelog_is_valid(self) -> None:
        data = changelog.load_changelog()
        self.assertGreaterEqual(len(data["releases"]), 6)
        self.assertEqual(data["releases"][-1]["version"], "1.2.0")
        versions = [tuple(int(part) for part in r["version"].split(".")) for r in data["releases"]]
        self.assertEqual(versions, sorted(versions, reverse=True))

    def test_compute_next_version(self) -> None:
        tags = ["V1.3.0", "V1.2.4", "V1.2.3"]
        self.assertEqual(changelog.compute_next_version("patch", tags, []), ("1.3.1", "V1.3.0"))
        self.assertEqual(changelog.compute_next_version("minor", tags, []), ("1.4.0", "V1.3.0"))
        self.assertEqual(changelog.compute_next_version("major", tags, []), ("2.0.0", "V1.3.0"))
        self.assertEqual(changelog.compute_next_version("patch", tags, ["V1.3.0"]), ("1.3.0", "V1.2.4"))
        self.assertEqual(changelog.compute_next_version("patch", [], []), ("0.0.1", ""))

    def test_render_markdown_contains_sections_and_anchor(self) -> None:
        release = {
            "version": "1.3.1",
            "tag": "V1.3.1",
            "date": "2026-12-20",
            "title": "Faster search and quieter alerts",
            "summary": "A small update that makes Launcher snappier.",
            "sections": [
                {"heading": "Improved", "items": [{"lead": "Snappier search", "text": "Results show up right away."}]},
            ],
        }
        md = changelog.render_markdown(release)
        self.assertIn("## Faster search and quieter alerts", md)
        self.assertIn("### Improved", md)
        self.assertIn("- **Snappier search:** Results show up right away.", md)
        self.assertIn("https://getmysli.app/changelog#v1-3-1", md)

    def test_extract_json_handles_fences_and_chatter(self) -> None:
        fenced = 'Sure! Here you go:\n```json\n{"title": "Hi", "summary": "Short.", "sections": []}\n```\n'
        self.assertEqual(changelog.extract_json_object(fenced)["title"], "Hi")

        bare = 'Result: {"title": "Bare", "summary": "Ok.", "sections": []} done.'
        self.assertEqual(changelog.extract_json_object(bare)["title"], "Bare")

    def test_normalize_and_upsert_replaces_same_version_idempotently(self) -> None:
        raw = {
            "title": "Polish and fixes.",
            "summary": "Small improvements all around.",
            "sections": [
                {"heading": "Fixed", "items": [{"lead": "Echo fix:", "text": "Cleaner speaker calls."}]},
                {"heading": "New", "items": [{"lead": "Quick tip", "text": "Helpful hint in Settings."}]},
            ],
        }
        entry = changelog.normalize_ai_entry(raw, "1.3.1", "2026-12-20")
        self.assertEqual(entry["title"], "Polish and fixes")
        self.assertEqual([s["heading"] for s in entry["sections"]], ["New", "Fixed"])
        self.assertEqual(entry["sections"][1]["items"][0]["lead"], "Echo fix")

        base = changelog.load_changelog()
        first = changelog.upsert_release(base, entry)
        self.assertEqual(first["releases"][0]["version"], "1.3.1")
        second = changelog.upsert_release(first, entry)
        self.assertEqual(len(second["releases"]), len(first["releases"]))

    def test_keep_released_drops_only_versions_without_a_public_release(self) -> None:
        base = changelog.load_changelog()
        tags = [r["tag"] for r in base["releases"]]
        kept = changelog.keep_released(base, ["V0.0.1", *tags[1:]])
        self.assertEqual([r["tag"] for r in kept["releases"]], tags[1:])
        self.assertEqual(kept["earlierHighlights"], base["earlierHighlights"])
        # An empty answer from GitHub must stop the deploy, not publish an empty page.
        with self.assertRaises(changelog.ChangelogError):
            changelog.keep_released(base, [])

    def test_validate_rejects_bad_heading_and_duplicates(self) -> None:
        bad = {
            "releases": [
                {
                    "version": "1.0.0",
                    "tag": "V1.0.0",
                    "date": "2026-12-18",
                    "title": "Title",
                    "summary": "Summary",
                    "sections": [{"heading": "Chores", "items": [{"lead": "A", "text": "B"}]}],
                }
            ]
        }
        with self.assertRaises(changelog.ChangelogError):
            changelog.validate_changelog(bad)

        dup = changelog.load_changelog()
        dup["releases"].append(dict(dup["releases"][0]))
        with self.assertRaises(changelog.ChangelogError):
            changelog.validate_changelog(dup)


if __name__ == "__main__":
    unittest.main()
