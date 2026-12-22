#!/bin/bash
# Checks mechanical AGENTS.md invariants that do not need a test run.
# Called by scripts/check-tests.sh and `just check-rules`.
set -eu

cd "$(dirname "$0")/.."
failed=0

lines=$(wc -l < AGENTS.md)
if [ "$lines" -gt 150 ]; then
    echo "AGENTS.md has $lines lines. Keep it at 150 or fewer."
    failed=1
fi

if hits=$(grep -rn 'NSLog(' Mysli/*.swift 2>/dev/null); then
    echo "NSLog is forbidden in Mysli/ (use Log.<category>):"
    echo "$hits"
    failed=1
fi

check_imports() {
    local module=$1
    shift
    local allowed_pattern=$1
    if hits=$(grep -rnE "^[[:space:]]*(@[[:alnum:]_]+[[:space:]]+)*((public|internal|fileprivate|private|package)[[:space:]]+)?import[[:space:]]+$module\\b" Mysli/ MysliTests/ 2>/dev/null | grep -vE "^($allowed_pattern):"); then
        echo "Forbidden import of $module (allowed only in $allowed_pattern):"
        echo "$hits"
        failed=1
    fi
}

check_imports "WhisperKit" "Mysli/WhisperKitTranscriber\.swift|Mysli/SpeakerKitRoomLabeller\.swift|MysliTests/WhisperKitTranscriberTests\.swift|MysliTests/SpeakerKitRoomLabellerTests\.swift"
check_imports "SpeakerKit" "Mysli/WhisperKitTranscriber\.swift|Mysli/SpeakerKitRoomLabeller\.swift|MysliTests/WhisperKitTranscriberTests\.swift|MysliTests/SpeakerKitRoomLabellerTests\.swift"
check_imports "Sparkle" "Mysli/SparkleUpdater\.swift"
check_imports "CSpeexDSP" "Mysli/SpeexEchoCanceller\.swift"
check_imports "FoundationModels" "Mysli/AppleOnDevicePolisher\.swift"

if hits=$(grep -nE 'DEVELOPMENT_TEAM|CODE_SIGN_IDENTITY|ENABLE_HARDENED_RUNTIME' Mysli.xcodeproj/project.pbxproj 2>/dev/null); then
    echo "Signing/Hardened Runtime settings belong in scripts/build-release.sh, not project.pbxproj:"
    echo "$hits"
    failed=1
fi

if hits=$(grep -n 'MYSLI_UPDATE_FEED_URL' Mysli.xcodeproj/project.pbxproj 2>/dev/null | grep -v 'MYSLI_UPDATE_FEED_URL = "";'); then
    echo "MYSLI_UPDATE_FEED_URL must stay empty in project.pbxproj:"
    echo "$hits"
    failed=1
fi

if hits=$(grep -nE '<string>https?://[^<]*appcast' Mysli/Info.plist 2>/dev/null); then
    echo "Do not hardcode the update feed URL in Mysli/Info.plist:"
    echo "$hits"
    failed=1
fi

# An async setUp or tearDown costs 0.1 to 0.2 s for each test in this host, so it must await something.
if hits=$(python3 - MysliTests/*.swift <<'PY'
import re, sys
start = re.compile(r'override func (setUp|tearDown)(WithError)?\(\) async')
for path in sys.argv[1:]:
    lines = open(path, encoding="utf-8").read().splitlines()
    for number, line in enumerate(lines):
        if not start.search(line):
            continue
        depth, body = 0, []
        for candidate in lines[number:]:
            body.append(candidate)
            depth += candidate.count("{") - candidate.count("}")
            if depth <= 0 and "{" in "".join(body):
                break
        if not any("await" in part for part in body):
            print(f"{path}:{number + 1}: {line.strip()}")
PY
); [ -n "$hits" ]; then
    echo "Make setUp and tearDown sync when they await nothing:"
    echo "$hits"
    failed=1
fi

if hits=$(grep -rn 'CGEvent\.tapCreate' Mysli/*.swift 2>/dev/null | grep -v '^Mysli/DictationKeyInput\.swift:'); then
    echo "CGEvent.tapCreate is allowed only in Mysli/DictationKeyInput.swift:"
    echo "$hits"
    failed=1
fi

tap_creates=$(grep -c 'CGEvent\.tapCreate' Mysli/DictationKeyInput.swift 2>/dev/null || true)
if [ "$tap_creates" -gt 1 ]; then
    echo "Mysli/DictationKeyInput.swift has $tap_creates CGEvent.tapCreate calls; only one passive Fn tap is allowed."
    failed=1
fi

if hits=$(grep -rn 'CGEvent\.tapEnable(' Mysli/*.swift 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' | grep -vE 'enable:[[:space:]]*true\b'); then
    echo "Never disable a CGEvent tap in place (CGEvent.tapEnable(enable: false) posts .tapDisabledByUserInput back into the callback); pass literal enable: true only:"
    echo "$hits"
    failed=1
fi

# From macOS 27.3, AXIsProcessTrusted is also true when the user allows only some apps, and Mysli needs the whole Mac.
if hits=$(grep -rn 'AXIsProcessTrusted' Mysli/*.swift MysliTests/*.swift 2>/dev/null | grep -vE '^(Mysli/AccessibilityTrust|MysliTests/AccessibilityTrustContractTests)\.swift:'); then
    echo "AXIsProcessTrusted is allowed only in Mysli/AccessibilityTrust.swift (use AccessibilityTrust.current()):"
    echo "$hits"
    failed=1
fi

# SettingsLayout.add pins child.widthAnchor == stack.widthAnchor, which breaks stack.edgeInsets and slams text to 0 pt.
if hits=$(python3 - Mysli/*.swift <<'PY'
import bisect, re, sys

def strip_comments_and_strings(src):
    out = []
    i, n = 0, len(src)
    # Stack entries: ("string", is_multiline) or ("interp", paren_depth)
    state = []
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if state and state[-1][0] == "string":
            is_multi = state[-1][1]
            if is_multi and src[i:i + 3] == '"""':
                out.append("   ")
                state.pop()
                i += 3
                continue
            if not is_multi and ch == '"':
                out.append(" ")
                state.pop()
                i += 1
                continue
            if ch == "\\" and nxt == "(":
                out.append("  ")
                state.append(["interp", 1])
                i += 2
                continue
            if ch == "\\" and i + 1 < n:
                out.append("\n" if nxt == "\n" else "  ")
                i += 2
                continue
            out.append("\n" if ch == "\n" else " ")
            i += 1
            continue

        if ch == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if src[i:i + 2] == "/*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif src[i:i + 2] == "*/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if src[i] == "\n" else " ")
                    i += 1
            continue
        if src[i:i + 3] == '"""':
            out.append("   ")
            state.append(("string", True))
            i += 3
            continue
        if ch == '"':
            out.append(" ")
            state.append(("string", False))
            i += 1
            continue

        if state and state[-1][0] == "interp":
            if ch == "(":
                state[-1][1] += 1
            elif ch == ")":
                state[-1][1] -= 1
                if state[-1][1] == 0:
                    state.pop()
                    out.append(" ")
                    i += 1
                    continue

        out.append(ch)
        i += 1
    return "".join(out)

def compute_scopes(stripped):
    scopes = [0] * len(stripped)
    stack = [(0, False)]  # (scope_id, is_fn_scope)
    next_scope = 1
    paren_depth = 0
    pending_fn = False
    prev_non_ws = ""
    token_re = re.compile(r'[A-Za-z_]\w*|[(){};=]')
    pos = 0
    for m in token_re.finditer(stripped):
        start, end = m.start(), m.end()
        cur = stack[-1][0]
        if start > pos:
            scopes[pos:start] = [cur] * (start - pos)
        tok = m.group(0)
        if tok == "(":
            paren_depth += 1
        elif tok == ")":
            paren_depth = max(0, paren_depth - 1)
        elif paren_depth == 0:
            if tok in ("func", "init", "deinit", "subscript"):
                pending_fn = True
            elif tok in (";", "class", "struct", "enum", "protocol", "extension", "var", "let", "typealias"):
                pending_fn = False
            elif tok == "{":
                in_fn = any(is_fn for _, is_fn in stack)
                if pending_fn or (not in_fn and prev_non_ws == "="):
                    stack.append((next_scope, True))
                    next_scope += 1
                    pending_fn = False
                else:
                    stack.append((stack[-1][0], False))
            elif tok == "}":
                pending_fn = False
                if len(stack) > 1:
                    stack.pop()
        cur = stack[-1][0]
        scopes[start:end] = [cur] * (end - start)
        pos = end
        prev_non_ws = tok
    if pos < len(stripped):
        scopes[pos:] = [stack[-1][0]] * (len(stripped) - pos)
    return scopes

def top_level_args(text):
    args, start = [], 0
    p = b = c = 0
    for i, ch in enumerate(text):
        if ch == "(": p += 1
        elif ch == ")": p = max(0, p - 1)
        elif ch == "[": b += 1
        elif ch == "]": b = max(0, b - 1)
        elif ch == "{": c += 1
        elif ch == "}": c = max(0, c - 1)
        elif ch == "," and p == 0 and b == 0 and c == 0:
            args.append(text[start:i])
            start = i + 1
    args.append(text[start:])
    return args

add_call_re = re.compile(r'\bSettingsLayout\.add\s*\(')
to_arg_re = re.compile(r'^\s*to:\s*(?:self\.)?(\w+)\s*$')
inset_re = re.compile(r'(?<!\.)\b(?:(?:self\.)?(\w+)\.)?edgeInsets(?:\.\w+)?\s*=(?!=)')
decl_prefix_re = re.compile(r'\b(?:let|var)\s+$')

for path in sys.argv[1:]:
    src = open(path, encoding="utf-8").read()
    stripped = strip_comments_and_strings(src)
    newlines = [i for i, ch in enumerate(stripped) if ch == "\n"]
    def line_of(offset):
        return bisect.bisect_left(newlines, offset) + 1

    scopes = compute_scopes(stripped)
    added = {}
    for m in add_call_re.finditer(stripped):
        i, n = m.end(), len(stripped)
        depth = 1
        while i < n and depth > 0:
            if stripped[i] == "(": depth += 1
            elif stripped[i] == ")": depth -= 1
            i += 1
        if depth != 0:
            continue
        args = top_level_args(stripped[m.end():i - 1])
        for arg in args[1:]:
            tm = to_arg_re.match(arg)
            if tm:
                key = (scopes[m.start()], tm.group(1))
                added.setdefault(key, []).append(line_of(m.start()))

    for m in inset_re.finditer(stripped):
        var = m.group(1) or "self"
        if m.group(1) is None and decl_prefix_re.search(stripped[max(0, m.start() - 16):m.start()]):
            continue
        key = (scopes[m.start()], var)
        if key in added:
            add_lines = ", ".join(str(n) for n in added[key])
            print(f"{path}:{line_of(m.start())}: {var}.edgeInsets conflicts with SettingsLayout.add(..., to: {var}) at line(s) {add_lines}; use SettingsLayout.fill(..., insets:) instead")
PY
); [ -n "$hits" ]; then
    echo "SettingsLayout.add conflicts with stack.edgeInsets:"
    echo "$hits"
    failed=1
fi

exit $failed
