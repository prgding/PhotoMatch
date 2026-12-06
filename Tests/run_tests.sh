#!/bin/bash
# Only generated images are used. Requires Python 3 + Pillow + NumPy to generate fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-/Applications/PhotoMatch.app}"
BIN="$APP/Contents/MacOS/PhotoMatch"
[[ -x "$BIN" ]] || { echo "Build/install the app first: ./build.sh" >&2; exit 2; }
FIXTURES="$PWD/Build/TestFixtures"
RESULTS="$PWD/Build/TestResults"
export PHOTOMATCH_LOG_DIR="$PWD/Build/TestLogs"
mkdir -p "$FIXTURES" "$RESULTS" "$PHOTOMATCH_LOG_DIR"
"$BIN" --guard-self-test
python3 Tests/generate_fixtures.py "$FIXTURES" 55
for tag in crop rounded small full asym; do
    "$BIN" --match-folder-test "$FIXTURES/reference_$tag.jpg" "$FIXTURES/photos" > "$RESULTS/$tag.json"
    python3 - "$RESULTS/$tag.json" "$tag" <<'PY'
import json,sys
data=json.load(open(sys.argv[1]))
tag=sys.argv[2]
expected={"crop":"target_sky.jpg","rounded":"target_sky.jpg","small":"target_portrait.jpg","full":"target_full.png","asym":"target_asym.png"}[tag]
assert data["phase"]=="completed" and data["compared"]==59
assert data["results"][0]["filename"]==expected
print(f"PASS {tag}: first={expected}, score={data['results'][0]['similarity']:.1f}")
PY
done
