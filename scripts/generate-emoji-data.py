#!/usr/bin/env python3
"""Generate Mysli/launcher-emoji-data.json from official Unicode/CLDR files.

Usage:
    python3 scripts/generate-emoji-data.py [--source-dir DIR] [--output FILE]
"""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path
from typing import Any

DEFAULT_SOURCE_DIR = Path(
    "/Users/christian.vilen/.gemini/antigravity-cli/brain/"
    "d814f3bd-a3d7-4acd-942e-a1f50a61d8c2/scratch/unicode-cldr"
)
DEFAULT_OUTPUT = Path(__file__).resolve().parent.parent / "Mysli" / "launcher-emoji-data.json"

MAX_EMOJI_VERSION = (16, 0)
SKIN_TONE_ORDER = ("1F3FB", "1F3FC", "1F3FD", "1F3FE", "1F3FF")
SKIN_TONE_SET = set(SKIN_TONE_ORDER)

GROUP_TO_CATEGORY = {
    "Smileys & Emotion": "smileys",
    "People & Body": "people",
    "Animals & Nature": "nature",
    "Food & Drink": "food",
    "Travel & Places": "travel",
    "Activities": "activities",
    "Objects": "objects",
    "Symbols": "symbols",
    "Flags": "flags",
}

LOWERCASE_MINOR_WORDS = {
    "a", "an", "and", "as", "at", "by", "for", "from", "in", "into",
    "of", "off", "on", "or", "out", "over", "the", "to", "under",
    "with", "without",
}

PRESERVED_CASE_TOKENS = {
    "ok": "OK",
    "id": "ID",
    "atm": "ATM",
    "sos": "SOS",
    "vs": "VS",
    "cl": "CL",
    "ng": "NG",
    "wc": "WC",
    "abc": "ABC",
    "abcd": "ABCD",
    "cd": "CD",
    "dvd": "DVD",
    "tv": "TV",
    "dj": "DJ",
    "vip": "VIP",
    "zzz": "ZZZ",
    "us": "US",
    "uk": "UK",
    "eu": "EU",
    "un": "UN",
    "uae": "UAE",
    "t-rex": "T-Rex",
    "x-ray": "X-Ray",
    "wi-fi": "Wi-Fi",
    "1st": "1st",
    "2nd": "2nd",
    "3rd": "3rd",
    "u.s.": "U.S.",
}

POPULAR_ALIASES: dict[str, list[str]] = {
    "👍": ["+1", "yes", "approve", "ok", "good", "thumbsup"],
    "👎": ["-1", "no", "disapprove", "bad", "thumbsdown"],
    "🤷": ["shrug", "idk", "dunno"],
    "🤷‍♂️": ["shrug", "idk", "dunno"],
    "🤷‍♀️": ["shrug", "idk", "dunno"],
    "💯": ["100", "perfect", "score"],
    "🎉": ["tada", "party", "celebrate", "confetti", "hooray"],
    "🚀": ["rocket", "ship", "launch", "deploy"],
    "🔥": ["fire", "lit", "hot", "flame"],
    "❤️": ["heart", "love", "red heart"],
    "✅": ["check", "done", "yes", "checkmark", "complete"],
    "⚠️": ["warning", "alert", "caution"],
    "✨": ["sparkles", "magic", "shine", "stars"],
    "🙏": ["thanks", "please", "pray", "thank you"],
    "👀": ["eyes", "look", "watching"],
    "💡": ["idea", "bulb", "tip"],
    "🐛": ["bug", "insect"],
    "⚡": ["zap", "fast", "lightning"],
    "🎯": ["target", "bullseye", "goal"],
    "🤔": ["thinking", "hmm", "wonder"],
    "😂": ["joy", "lol", "haha", "laugh"],
    "😭": ["cry", "sob", "tears"],
    "🥳": ["party", "celebrate", "birthday"],
    "🤝": ["handshake", "deal", "agree"],
    "👏": ["clap", "applause", "bravo"],
    "💪": ["muscle", "strong", "flex"],
    "📌": ["pin", "pushpin"],
    "🔒": ["lock", "secure", "private"],
    "🔓": ["unlock", "open"],
    "📝": ["memo", "note", "edit"],
    "❌": ["x", "no", "cross", "cancel", "wrong"],
    "👋": ["wave", "hello", "hi", "bye"],
}

# Curated high-utility symbols prepended at the top of the Symbols category.
# Tuple format: (glyph, display_name, keywords)
CURATED_SYMBOLS: list[tuple[str, str, list[str]]] = [
    # macOS Keycaps
    ("⌘", "Command Key", ["cmd", "command", "clover", "shortcut", "macos", "apple", "meta"]),
    ("⌥", "Option Key", ["opt", "option", "alt", "shortcut", "macos"]),
    ("⌃", "Control Key", ["ctrl", "control", "caret", "shortcut", "macos"]),
    ("⇧", "Shift Key", ["shift", "shortcut", "macos"]),
    ("⎋", "Escape Key", ["esc", "escape", "shortcut", "macos"]),
    ("↵", "Return Key", ["enter", "return", "newline", "shortcut", "macos"]),
    ("⇥", "Tab Key", ["tab", "indent", "shortcut", "macos"]),
    ("⌫", "Delete Key", ["backspace", "delete", "erase", "shortcut", "macos"]),
    ("⌦", "Forward Delete Key", ["delete", "forward delete", "del", "shortcut", "macos"]),
    ("⇪", "Caps Lock Key", ["caps", "capslock", "caps lock", "shortcut", "macos"]),
    ("⏏", "Eject Key", ["eject", "media", "shortcut", "macos"]),
    ("\uf8ff", "Apple Logo", ["apple", "logo", "mac", "macos"]),

    # Arrows
    ("→", "Right Arrow", ["arrow", "right", "next", "east", "->"]),
    ("←", "Left Arrow", ["arrow", "left", "back", "previous", "west", "<-"]),
    ("↑", "Up Arrow", ["arrow", "up", "north"]),
    ("↓", "Down Arrow", ["arrow", "down", "south"]),
    ("↔", "Left-Right Arrow", ["arrow", "horizontal", "both", "bidirectional", "<->"]),
    ("↕", "Up-Down Arrow", ["arrow", "vertical", "both"]),
    ("↗", "Up-Right Arrow", ["arrow", "northeast", "diagonal", "external"]),
    ("↘", "Down-Right Arrow", ["arrow", "southeast", "diagonal"]),
    ("↙", "Down-Left Arrow", ["arrow", "southwest", "diagonal"]),
    ("↖", "Up-Left Arrow", ["arrow", "northwest", "diagonal"]),
    ("⇒", "Double Right Arrow", ["arrow", "implies", "therefore", "=>"]),
    ("⇐", "Double Left Arrow", ["arrow", "implied by", "<="]),
    ("⇑", "Double Up Arrow", ["arrow", "up", "double"]),
    ("⇓", "Double Down Arrow", ["arrow", "down", "double"]),
    ("⇔", "Double Left-Right Arrow", ["arrow", "iff", "equivalent", "<=>"]),
    ("↩", "Left Arrow with Hook", ["arrow", "return", "undo", "reply", "back"]),
    ("↪", "Right Arrow with Hook", ["arrow", "forward", "redo"]),
    ("↻", "Clockwise Arrow", ["arrow", "refresh", "reload", "rotate", "clockwise"]),
    ("↺", "Counterclockwise Arrow", ["arrow", "undo", "rotate", "counterclockwise"]),
    ("⟶", "Long Right Arrow", ["arrow", "right", "long", "-->"]),
    ("⟵", "Long Left Arrow", ["arrow", "left", "long", "<--"]),
    ("⟷", "Long Left-Right Arrow", ["arrow", "both", "long", "<-->"]),

    # Math & Logic
    ("±", "Plus-Minus", ["plus", "minus", "math", "tolerance", "+-"]),
    ("×", "Multiplication Sign", ["times", "multiply", "cross", "math"]),
    ("÷", "Division Sign", ["divide", "division", "obelus", "math"]),
    ("≠", "Not Equal", ["not equal", "inequality", "math", "!="]),
    ("≈", "Almost Equal", ["approx", "approximately", "about", "math", "~="]),
    ("≤", "Less Than or Equal", ["less", "lte", "math", "<="]),
    ("≥", "Greater Than or Equal", ["greater", "gte", "math", ">="]),
    ("∞", "Infinity", ["infinity", "forever", "endless", "math"]),
    ("√", "Square Root", ["sqrt", "radical", "root", "math"]),
    ("∑", "Summation", ["sum", "sigma", "total", "math"]),
    ("∏", "N-Ary Product", ["product", "pi", "math"]),
    ("∫", "Integral", ["integral", "calculus", "math"]),
    ("∂", "Partial Differential", ["partial", "derivative", "calculus", "math"]),
    ("∆", "Increment", ["delta", "change", "diff", "laplace", "math"]),
    ("∇", "Nabla", ["gradient", "del", "divergence", "curl", "math"]),
    ("∈", "Element Of", ["in", "member", "set", "math"]),
    ("∉", "Not an Element Of", ["not in", "set", "math"]),
    ("⊂", "Subset Of", ["subset", "set", "math"]),
    ("⊃", "Superset Of", ["superset", "set", "math"]),
    ("∪", "Union", ["union", "cup", "set", "math"]),
    ("∩", "Intersection", ["intersection", "cap", "set", "math"]),
    ("∅", "Empty Set", ["null", "empty", "zero", "set", "math"]),
    ("∀", "For All", ["forall", "universal", "logic", "math"]),
    ("∃", "There Exists", ["exists", "existential", "logic", "math"]),
    ("¬", "Not Sign", ["not", "negation", "logic", "math"]),
    ("∧", "Logical And", ["and", "conjunction", "logic", "math"]),
    ("∨", "Logical Or", ["or", "disjunction", "logic", "math"]),
    ("∴", "Therefore", ["therefore", "logic", "proof", "math"]),
    ("∵", "Because", ["because", "since", "logic", "math"]),
    ("∝", "Proportional To", ["proportional", "math"]),
    ("∠", "Angle", ["angle", "geometry", "math"]),
    ("⊥", "Perpendicular", ["perpendicular", "orthogonal", "bottom", "math"]),
    ("∥", "Parallel To", ["parallel", "geometry", "math"]),
    ("≡", "Identical To", ["identical", "congruent", "equivalent", "math", "==="]),
    ("∼", "Tilde Operator", ["similar", "distributed", "tilde", "math"]),
    ("°", "Degree Sign", ["degree", "temperature", "angle", "celsius", "fahrenheit"]),
    ("‰", "Per Mille", ["permille", "thousand", "percent", "math"]),
    ("′", "Prime", ["prime", "feet", "minutes", "math"]),
    ("″", "Double Prime", ["double prime", "inches", "seconds", "math"]),
    ("−", "Minus Sign", ["minus", "subtract", "negative", "math"]),
    ("⋅", "Dot Operator", ["dot", "multiply", "scalar", "math"]),
    ("∗", "Asterisk Operator", ["asterisk", "star", "convolution", "math"]),

    # Typography & Punctuation
    ("—", "Em Dash", ["emdash", "dash", "long dash", "punctuation", "---"]),
    ("–", "En Dash", ["endash", "dash", "range", "punctuation", "--"]),
    ("…", "Ellipsis", ["dots", "three dots", "ellipsis", "punctuation", "..."]),
    ("•", "Bullet", ["bullet", "dot", "list", "punctuation"]),
    ("·", "Middle Dot", ["middot", "interpunct", "dot", "punctuation"]),
    ("«", "Left Double Angle Quote", ["guillemet", "quote", "chevron", "punctuation"]),
    ("»", "Right Double Angle Quote", ["guillemet", "quote", "chevron", "punctuation"]),
    ("‹", "Single Left Angle Quote", ["guillemet", "quote", "chevron", "punctuation"]),
    ("›", "Single Right Angle Quote", ["guillemet", "quote", "chevron", "punctuation"]),
    ("“", "Left Double Quote", ["quote", "curly", "open quote", "punctuation"]),
    ("”", "Right Double Quote", ["quote", "curly", "close quote", "punctuation"]),
    ("‘", "Left Single Quote", ["quote", "curly", "open quote", "punctuation"]),
    ("’", "Right Single Quote", ["apostrophe", "quote", "curly", "close quote", "punctuation"]),
    ("§", "Section Sign", ["section", "legal", "paragraph", "punctuation"]),
    ("¶", "Pilcrow Sign", ["paragraph", "pilcrow", "punctuation"]),
    ("†", "Dagger", ["dagger", "footnote", "punctuation"]),
    ("‡", "Double Dagger", ["double dagger", "footnote", "punctuation"]),
    ("©", "Copyright Sign", ["copyright", "legal", "(c)"]),
    ("®", "Registered Sign", ["registered", "trademark", "legal", "(r)"]),
    ("™", "Trade Mark Sign", ["trademark", "tm", "legal"]),
    ("№", "Numero Sign", ["number", "no", "numero", "punctuation"]),
    ("¡", "Inverted Exclamation Mark", ["exclamation", "spanish", "punctuation"]),
    ("¿", "Inverted Question Mark", ["question", "spanish", "punctuation"]),
    ("‽", "Interrobang", ["interrobang", "question", "exclamation", "punctuation", "?!"]),
    ("¦", "Broken Bar", ["pipe", "bar", "broken bar", "punctuation"]),
    ("~", "Tilde", ["tilde", "approx", "home", "punctuation"]),

    # Currency
    ("€", "Euro Sign", ["euro", "eur", "currency", "money"]),
    ("£", "Pound Sign", ["pound", "gbp", "sterling", "currency", "money"]),
    ("¥", "Yen Sign", ["yen", "jpy", "yuan", "cny", "currency", "money"]),
    ("¢", "Cent Sign", ["cent", "currency", "money"]),
    ("₹", "Indian Rupee Sign", ["rupee", "inr", "currency", "money"]),
    ("₩", "Won Sign", ["won", "krw", "currency", "money"]),
    ("₿", "Bitcoin Sign", ["bitcoin", "btc", "crypto", "currency", "money"]),
    ("¤", "Currency Sign", ["currency", "money", "generic"]),
    ("₣", "Franc Sign", ["franc", "chf", "currency", "money"]),
    ("₽", "Ruble Sign", ["ruble", "rub", "currency", "money"]),
    ("₺", "Turkish Lira Sign", ["lira", "try", "currency", "money"]),
    ("₴", "Hryvnia Sign", ["hryvnia", "uah", "currency", "money"]),
    ("₫", "Dong Sign", ["dong", "vnd", "currency", "money"]),
    ("₱", "Peso Sign", ["peso", "php", "currency", "money"]),
    ("₪", "New Sheqel Sign", ["shekel", "sheqel", "ils", "currency", "money"]),
    ("฿", "Baht Sign", ["baht", "thb", "currency", "money"]),

    # Checks, Stars & Shapes
    ("✓", "Check Mark", ["check", "tick", "done", "yes", "ok"]),
    ("✔", "Heavy Check Mark", ["check", "tick", "done", "yes", "bold"]),
    ("✗", "Ballot X", ["cross", "no", "cancel", "fail", "x"]),
    ("✘", "Heavy Ballot X", ["cross", "no", "cancel", "fail", "bold", "x"]),
    ("★", "Black Star", ["star", "favorite", "rating", "filled"]),
    ("☆", "White Star", ["star", "favorite", "rating", "outline"]),
    ("♠", "Spade Suit", ["spade", "cards", "poker", "suit"]),
    ("♥", "Heart Suit", ["heart", "love", "cards", "poker", "suit"]),
    ("♦", "Diamond Suit", ["diamond", "cards", "poker", "suit"]),
    ("♣", "Club Suit", ["club", "cards", "poker", "suit"]),
    ("●", "Black Circle", ["circle", "dot", "filled", "shape"]),
    ("○", "White Circle", ["circle", "ring", "outline", "shape"]),
    ("◉", "Fisheye", ["circle", "target", "bullseye", "radio", "shape"]),
    ("◎", "Bullseye", ["circle", "target", "rings", "shape"]),
    ("■", "Black Square", ["square", "box", "filled", "shape"]),
    ("□", "White Square", ["square", "box", "checkbox", "outline", "shape"]),
    ("▪", "Black Small Square", ["square", "bullet", "small", "shape"]),
    ("▫", "White Small Square", ["square", "small", "outline", "shape"]),
    ("▲", "Black Up Triangle", ["triangle", "up", "play", "shape"]),
    ("△", "White Up Triangle", ["triangle", "up", "outline", "shape"]),
    ("▼", "Black Down Triangle", ["triangle", "down", "dropdown", "shape"]),
    ("▽", "White Down Triangle", ["triangle", "down", "outline", "shape"]),
    ("◆", "Black Diamond", ["diamond", "rhombus", "filled", "shape"]),
    ("◇", "White Diamond", ["diamond", "rhombus", "outline", "shape"]),
    ("❖", "Four Diamond", ["diamond", "ornament", "shape"]),
    ("✦", "Black Four-Pointed Star", ["star", "sparkle", "four", "shape"]),
    ("✧", "White Four-Pointed Star", ["star", "sparkle", "outline", "shape"]),

    # Fractions & Superscripts
    ("½", "One Half", ["fraction", "half", "1/2", "0.5"]),
    ("⅓", "One Third", ["fraction", "third", "1/3"]),
    ("⅔", "Two Thirds", ["fraction", "thirds", "2/3"]),
    ("¼", "One Quarter", ["fraction", "quarter", "fourth", "1/4", "0.25"]),
    ("¾", "Three Quarters", ["fraction", "quarters", "3/4", "0.75"]),
    ("⅕", "One Fifth", ["fraction", "fifth", "1/5", "0.2"]),
    ("⅛", "One Eighth", ["fraction", "eighth", "1/8"]),
    ("⅜", "Three Eighths", ["fraction", "eighths", "3/8"]),
    ("⅝", "Five Eighths", ["fraction", "eighths", "5/8"]),
    ("⅞", "Seven Eighths", ["fraction", "eighths", "7/8"]),
    ("⁰", "Superscript Zero", ["superscript", "power", "0", "zero"]),
    ("¹", "Superscript One", ["superscript", "power", "1", "one"]),
    ("²", "Superscript Two", ["superscript", "squared", "power", "2", "two"]),
    ("³", "Superscript Three", ["superscript", "cubed", "power", "3", "three"]),
    ("⁴", "Superscript Four", ["superscript", "power", "4", "four"]),
    ("⁵", "Superscript Five", ["superscript", "power", "5", "five"]),
    ("⁶", "Superscript Six", ["superscript", "power", "6", "six"]),
    ("⁷", "Superscript Seven", ["superscript", "power", "7", "seven"]),
    ("⁸", "Superscript Eight", ["superscript", "power", "8", "eight"]),
    ("⁹", "Superscript Nine", ["superscript", "power", "9", "nine"]),
    ("ⁿ", "Superscript N", ["superscript", "power", "n"]),
    ("⁺", "Superscript Plus", ["superscript", "plus", "positive"]),
    ("⁻", "Superscript Minus", ["superscript", "minus", "negative"]),

    # Greek Letters
    ("α", "Greek Small Alpha", ["alpha", "greek", "math"]),
    ("β", "Greek Small Beta", ["beta", "greek", "math"]),
    ("γ", "Greek Small Gamma", ["gamma", "greek", "math"]),
    ("δ", "Greek Small Delta", ["delta", "greek", "math"]),
    ("ε", "Greek Small Epsilon", ["epsilon", "greek", "math"]),
    ("ζ", "Greek Small Zeta", ["zeta", "greek", "math"]),
    ("η", "Greek Small Eta", ["eta", "greek", "math"]),
    ("θ", "Greek Small Theta", ["theta", "greek", "math", "angle"]),
    ("λ", "Greek Small Lambda", ["lambda", "greek", "math", "function"]),
    ("μ", "Greek Small Mu", ["mu", "micro", "greek", "math"]),
    ("ν", "Greek Small Nu", ["nu", "greek", "math"]),
    ("ξ", "Greek Small Xi", ["xi", "greek", "math"]),
    ("π", "Greek Small Pi", ["pi", "greek", "math", "3.14"]),
    ("ρ", "Greek Small Rho", ["rho", "greek", "math"]),
    ("σ", "Greek Small Sigma", ["sigma", "greek", "math", "std"]),
    ("τ", "Greek Small Tau", ["tau", "greek", "math"]),
    ("φ", "Greek Small Phi", ["phi", "golden ratio", "greek", "math"]),
    ("χ", "Greek Small Chi", ["chi", "greek", "math"]),
    ("ψ", "Greek Small Psi", ["psi", "greek", "math"]),
    ("ω", "Greek Small Omega", ["omega", "greek", "math"]),
    ("Γ", "Greek Capital Gamma", ["gamma", "greek", "math"]),
    ("Δ", "Greek Capital Delta", ["delta", "change", "greek", "math"]),
    ("Θ", "Greek Capital Theta", ["theta", "greek", "math"]),
    ("Λ", "Greek Capital Lambda", ["lambda", "greek", "math"]),
    ("Π", "Greek Capital Pi", ["pi", "product", "greek", "math"]),
    ("Σ", "Greek Capital Sigma", ["sigma", "sum", "greek", "math"]),
    ("Φ", "Greek Capital Phi", ["phi", "greek", "math"]),
    ("Ψ", "Greek Capital Psi", ["psi", "greek", "math"]),
    ("Ω", "Greek Capital Omega", ["omega", "ohm", "greek", "math"]),
]

EMOJI_LINE_RE = re.compile(
    r"^(?P<cps>[0-9A-Fa-f ]+?)\s*;\s*(?P<status>[a-z-]+)\s*#\s*(?P<glyph>\S+)\s+E(?P<major>\d+)\.(?P<minor>\d+)\s+(?P<name>.+)$"
)


def format_title_word(word: str, force_capitalize: bool) -> str:
    lower = word.lower()
    if lower in PRESERVED_CASE_TOKENS:
        return PRESERVED_CASE_TOKENS[lower]
    if not force_capitalize and lower in LOWERCASE_MINOR_WORDS:
        return lower
    if "-" in word:
        parts = word.split("-")
        return "-".join(
            format_title_word(part, force_capitalize=(idx == 0 or part.lower() not in LOWERCASE_MINOR_WORDS))
            for idx, part in enumerate(parts)
        )
    if word.isupper() and len(word) <= 4 and word.isalpha():
        return word
    return word[:1].upper() + word[1:] if word else word


def title_case_name(raw_name: str) -> str:
    name = raw_name.strip()
    if not name:
        return name
    # Preserve colon clauses cleanly (e.g. "Flag: Finland", "Person: Beard").
    clauses = name.split(": ")
    formatted_clauses: list[str] = []
    for clause in clauses:
        words = clause.split()
        formatted_words = [
            format_title_word(word, force_capitalize=(idx == 0))
            for idx, word in enumerate(words)
        ]
        formatted_clauses.append(" ".join(formatted_words))
    return ": ".join(formatted_clauses)


def load_cldr_annotations(source_dir: Path) -> tuple[dict[str, dict[str, list[str]]], dict[str, dict[str, list[str]]]]:
    primary_path = source_dir / "annotations.json"
    derived_path = source_dir / "annotationsDerived.json"
    primary = json.loads(primary_path.read_text(encoding="utf-8"))["annotations"]["annotations"]
    derived = json.loads(derived_path.read_text(encoding="utf-8"))["annotationsDerived"]["annotations"]
    return primary, derived


def lookup_cldr(
    glyph: str,
    primary: dict[str, dict[str, list[str]]],
    derived: dict[str, dict[str, list[str]]],
) -> tuple[str | None, list[str]]:
    stripped = glyph.replace("\ufe0f", "")
    keys = [glyph] if stripped == glyph else [glyph, stripped]

    tts: str | None = None
    for store in (primary, derived):
        for key in keys:
            entry = store.get(key)
            if entry and entry.get("tts"):
                tts = entry["tts"][0]
                break
        if tts is not None:
            break

    keywords: list[str] = []
    for store in (primary, derived):
        for key in keys:
            entry = store.get(key)
            if entry and entry.get("default"):
                keywords.extend(entry["default"])
    return tts, keywords


def dedupe_keywords(raw_keywords: list[str], display_name: str) -> list[str]:
    seen: set[str] = set()
    name_lower = display_name.lower()
    result: list[str] = []
    for kw in raw_keywords:
        cleaned = kw.strip()
        if not cleaned:
            continue
        key = cleaned.lower()
        if key == name_lower or key in seen:
            continue
        seen.add(key)
        result.append(cleaned)
    return result


def parse_emoji_test(source_dir: Path) -> list[dict[str, Any]]:
    text = (source_dir / "emoji-test.txt").read_text(encoding="utf-8")
    current_group = ""
    base_entries: list[dict[str, Any]] = []
    # Map FE0F-stripped base codepoint tuple -> index into base_entries.
    base_lookup: dict[tuple[str, ...], int] = {}
    # Pending uniform-skin-tone variants: (base_stripped_tuple, tone_codepoint) -> variant glyph
    variants_by_base: dict[tuple[str, ...], dict[str, str]] = {}

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if line.startswith("# group:"):
            current_group = line.split(":", 1)[1].strip()
            continue
        if not line or line.startswith("#"):
            continue
        if current_group == "Component":
            continue
        category = GROUP_TO_CATEGORY.get(current_group)
        if category is None:
            continue

        match = EMOJI_LINE_RE.match(line)
        if not match:
            continue
        if match.group("status") != "fully-qualified":
            continue

        version = (int(match.group("major")), int(match.group("minor")))
        if version > MAX_EMOJI_VERSION:
            continue

        cps = match.group("cps").upper().split()
        glyph = "".join(chr(int(cp, 16)) for cp in cps)
        name = match.group("name").strip()

        tones = [cp for cp in cps if cp in SKIN_TONE_SET]
        if not tones:
            base_key = tuple(cp for cp in cps if cp != "FE0F")
            if base_key not in base_lookup:
                base_lookup[base_key] = len(base_entries)
                base_entries.append({
                    "glyph": glyph,
                    "fallback_name": name,
                    "category": category,
                    "base_key": base_key,
                })
        else:
            distinct_tones = set(tones)
            if len(distinct_tones) != 1:
                # Skip multi-skin-tone handshake / couple combinations.
                continue
            tone = next(iter(distinct_tones))
            stripped_base = tuple(cp for cp in cps if cp not in SKIN_TONE_SET and cp != "FE0F")
            variants_by_base.setdefault(stripped_base, {})[tone] = glyph

    for base in base_entries:
        tone_map = variants_by_base.get(base["base_key"])
        if tone_map and all(tone in tone_map for tone in SKIN_TONE_ORDER):
            base["tones"] = [tone_map[tone] for tone in SKIN_TONE_ORDER]

    return base_entries


def build_dataset(source_dir: Path) -> dict[str, Any]:
    primary_cldr, derived_cldr = load_cldr_annotations(source_dir)
    parsed_emojis = parse_emoji_test(source_dir)

    seen_glyphs: set[str] = set()
    entries: list[dict[str, Any]] = []

    def append_curated_symbols() -> None:
        for glyph, name, keywords in CURATED_SYMBOLS:
            if glyph in seen_glyphs:
                continue
            seen_glyphs.add(glyph)
            _, cldr_keywords = lookup_cldr(glyph, primary_cldr, derived_cldr)
            merged_keywords = dedupe_keywords(list(keywords) + cldr_keywords, name)
            entries.append({
                "g": glyph,
                "n": name,
                "k": merged_keywords,
                "c": "symbols",
                "s": True,
            })

    inserted_curated = False
    for raw in parsed_emojis:
        if raw["category"] == "symbols" and not inserted_curated:
            append_curated_symbols()
            inserted_curated = True

        glyph = raw["glyph"]
        if glyph in seen_glyphs:
            continue
        seen_glyphs.add(glyph)

        cldr_tts, cldr_keywords = lookup_cldr(glyph, primary_cldr, derived_cldr)
        display_name = title_case_name(cldr_tts or raw["fallback_name"])
        alias_keywords = POPULAR_ALIASES.get(glyph, [])
        merged_keywords = dedupe_keywords(alias_keywords + cldr_keywords, display_name)

        item: dict[str, Any] = {
            "g": glyph,
            "n": display_name,
            "k": merged_keywords,
            "c": raw["category"],
        }
        if "tones" in raw:
            item["t"] = raw["tones"]
        entries.append(item)

    if not inserted_curated:
        append_curated_symbols()

    return {"v": 1, "e": entries}


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate Mysli launcher emoji & symbols JSON dataset.")
    parser.add_argument(
        "--source-dir",
        type=Path,
        default=DEFAULT_SOURCE_DIR,
        help="Directory containing emoji-test.txt, annotations.json, and annotationsDerived.json.",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT,
        help="Output JSON file path.",
    )
    args = parser.parse_args()

    dataset = build_dataset(args.source_dir)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(dataset, ensure_ascii=False, separators=(",", ":"))
    args.output.write_text(payload, encoding="utf-8")

    entries = dataset["e"]
    symbols_count = sum(1 for item in entries if item.get("s"))
    toned_count = sum(1 for item in entries if "t" in item)
    print(
        f"Wrote {args.output} ({len(payload.encode('utf-8')):,} bytes): "
        f"{len(entries)} entries ({symbols_count} curated symbols, {toned_count} with 5 skin tones)"
    )


if __name__ == "__main__":
    main()
