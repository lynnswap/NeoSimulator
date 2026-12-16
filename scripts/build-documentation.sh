#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hosting_base_path="${1-NeoSimulator}"
output_path="$repo_root/.build/documentation"
work_path="$repo_root/.build/documentation-work"
archives="$work_path/archives"

convert() {
  local name="$1" catalog="$2"
  shift 2
  xcrun docc convert "$catalog" \
    --fallback-display-name "$name" \
    --fallback-bundle-identifier "dev.lynnswap.$name" \
    --fallback-bundle-version 1 \
    --hosting-base-path "$hosting_base_path" \
    --output-path "$archives/$name.doccarchive" \
    --warnings-as-errors \
    "$@"
}

rm -rf "$output_path" "$work_path/symbol-graphs" "$work_path/catalogs" "$archives"
mkdir -p "$archives"

# Article-only archives cannot resolve module symbol links. DocC's renderer adds the hosting base
# to local links, so their destinations must start at /documentation in every deployment.
python3 - "$repo_root" "$work_path/catalogs" <<'PYTHON'
from os.path import relpath
from pathlib import Path
import shutil
import sys

root, catalogs = map(Path, sys.argv[1:3])
# Source links remain usable on GitHub; stage them as owner-independent DocC routes.
routes = {
    root / "Documentation/NeoSimulator.docc/UsingTheSDK.md": "/documentation/neosimulator/usingthesdk",
    root / "Sources/NeoSimulatorKit/NeoSimulatorKit.docc/NeoSimulatorKit.md": "/documentation/neosimulatorkit",
    root / "Sources/NeoSimulatorUI/NeoSimulatorUI.docc/NeoSimulatorUI.md": "/documentation/neosimulatorui",
}
for name, source in {
    "NeoSimulator": root / "Documentation/NeoSimulator.docc",
    "NeoSimulatorKit": root / "Sources/NeoSimulatorKit/NeoSimulatorKit.docc",
    "NeoSimulatorUI": root / "Sources/NeoSimulatorUI/NeoSimulatorUI.docc",
}.items():
    destination = catalogs / (name + ".docc")
    shutil.copytree(source, destination)
    for page in destination.rglob("*.md"):
        markdown = page.read_text().replace("https://lynnswap.github.io/NeoSimulator", "")
        source_dir = (source / page.relative_to(destination)).parent
        for target, route in routes.items():
            markdown = markdown.replace(f"]({relpath(target, source_dir)})", f"]({route})")
        page.write_text(markdown)
PYTHON

swift package --package-path "$repo_root" --scratch-path "$work_path/package" \
  dump-symbol-graph --minimum-access-level public --skip-synthesized-members

# Only these modules are supported API, so only their symbols reach the site.
for module in NeoSimulatorKit NeoSimulatorUI; do
  graphs="$work_path/symbol-graphs/$module"
  mkdir -p "$graphs"
  find "$work_path/package" -type f \( -name "$module.symbols.json" -o -name "$module@*.symbols.json" \) \
    -exec cp {} "$graphs" \;
  if [[ ! -f "$graphs/$module.symbols.json" ]]; then
    echo "error: no symbol graph for $module under $work_path/package" >&2
    exit 1
  fi
done

# Each archive resolves links only into archives built before it: UI depends on Kit, and the guide links to both.
convert NeoSimulatorKit "$work_path/catalogs/NeoSimulatorKit.docc" \
  --additional-symbol-graph-dir "$work_path/symbol-graphs/NeoSimulatorKit" \
  --enable-experimental-external-link-support
convert NeoSimulatorUI "$work_path/catalogs/NeoSimulatorUI.docc" \
  --additional-symbol-graph-dir "$work_path/symbol-graphs/NeoSimulatorUI" \
  --dependency "$archives/NeoSimulatorKit.doccarchive" \
  --enable-experimental-external-link-support
convert NeoSimulator "$work_path/catalogs/NeoSimulator.docc" \
  --dependency "$archives/NeoSimulatorKit.doccarchive" \
  --dependency "$archives/NeoSimulatorUI.doccarchive"

xcrun docc merge \
  "$archives/NeoSimulator.doccarchive" \
  "$archives/NeoSimulatorKit.doccarchive" \
  "$archives/NeoSimulatorUI.doccarchive" \
  --synthesized-landing-page-name NeoSimulator \
  --output-path "$output_path"

cat > "$output_path/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>NeoSimulator documentation</title>
  <meta http-equiv="refresh" content="0;url=./documentation/">
</head>
<body><a href="./documentation/">NeoSimulator documentation</a></body>
</html>
HTML
