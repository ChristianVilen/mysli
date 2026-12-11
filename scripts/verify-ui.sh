#!/bin/bash
# Renders core Mysli UI snapshot surfaces into one folder and builds an HTML contact sheet
# for fast visual verification before shipping or opening a UI PR.
#
# Usage:
#   scripts/verify-ui.sh [output-dir] [--open]
set -eu

cd "$(dirname "$0")/.."

out_dir="/tmp/mysli-verify"
should_open=false
for arg in "$@"; do
    if [ "$arg" = "--open" ]; then
        should_open=true
    else
        out_dir="$arg"
    fi
done

mkdir -p "$out_dir"

surfaces=(dictation panel combined meeting-viewer onboarding)
for surface in "${surfaces[@]}"; do
    echo "Rendering $surface snapshots..."
    # Remove only what this script makes: the folder can be one that the user named.
    rm -rf "${out_dir:?}/$surface"
    scripts/snapshots.sh "$surface" "$out_dir/$surface" >/dev/null
done

html="$out_dir/index.html"
cat > "$html" <<'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<title>Mysli UI Verification Contact Sheet</title>
<style>
  body { margin: 0; padding: 28px 32px; background: #111319; color: #eef1f7; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
  h1 { font-size: 20px; margin: 0 0 6px; }
  h2 { font-size: 14px; text-transform: uppercase; letter-spacing: 0.06em; color: #8b93a7; margin: 28px 0 12px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(340px, 1fr)); gap: 16px; }
  .card { background: #191c25; border: 1px solid rgba(255,255,255,0.08); border-radius: 12px; padding: 12px; }
  .card img { max-width: 100%; height: auto; display: block; border-radius: 8px; }
  .label { font-size: 11.5px; color: #9ea6ba; margin-top: 8px; font-family: ui-monospace, SFMono-Regular, monospace; }
</style>
</head>
<body>
<h1>Mysli UI Verification Contact Sheet</h1>
EOF

for surface in "${surfaces[@]}"; do
    echo "<h2>$surface</h2><div class=\"grid\">" >> "$html"
    for img in "$out_dir/$surface"/*.png; do
        [ -e "$img" ] || continue
        name=$(basename "$img")
        echo "<div class=\"card\"><img src=\"$surface/$name\" alt=\"$name\" /><div class=\"label\">$name</div></div>" >> "$html"
    done
    echo "</div>" >> "$html"
done

echo "</body></html>" >> "$html"
echo "Wrote contact sheet: $html"
if [ "$should_open" = true ]; then
    open "$html"
fi
