#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
html=false
if [[ ${1:-} == --html ]]; then
    html=true
    shift
fi
if [[ $# -ne 0 ]]; then
    echo "Usage: $0 [--html]" >&2
    exit 2
fi

scratch=.build/coverage
run_dir="$(mktemp -d "${TMPDIR:-/tmp}/echo-coverage.XXXXXXXX")"
trap 'rm -rf "$run_dir"' EXIT
export ECHO_CONFIG_DIR="$run_dir/config"
mkdir -m 700 "$ECHO_CONFIG_DIR"

swift build --scratch-path "$scratch" --product echo-tests \
    -Xswiftc -profile-generate -Xswiftc -profile-coverage-mapping
bin_dir="$(swift build --scratch-path "$scratch" --product echo-tests --show-bin-path)"
tests="$bin_dir/echo-tests"

# No pipe or negation: set -e preserves the test runner's exit status.
LLVM_PROFILE_FILE="$run_dir/tests-%p.profraw" "$tests"
profile="$run_dir/tests.profdata"
xcrun llvm-profdata merge -sparse "$run_dir"/*.profraw -o "$profile"

sources=(Sources/EchoCore/*.swift)
xcrun llvm-cov report "$tests" -instr-profile="$profile" "${sources[@]}"
xcrun llvm-cov export "$tests" -instr-profile="$profile" --summary-only "${sources[@]}" > "$run_dir/summary.json"
if [[ $html == true ]]; then
    xcrun llvm-cov show "$tests" -instr-profile="$profile" -format=html \
        -output-dir="$scratch/html" "${sources[@]}"
    echo "HTML: $scratch/html/index.html"
fi

/usr/bin/python3 - "$run_dir/summary.json" <<'PY'
import json
from pathlib import Path
import sys

limits = {"lines": 90, "functions": 88, "regions": 85}
expected = {p.resolve() for p in Path("Sources/EchoCore").glob("*.swift")}
if not expected:
    sys.exit("FAIL: no Swift files in Sources/EchoCore")
files = {}
errors = []
for group in json.loads(Path(sys.argv[1]).read_text())["data"]:
    for item in group["files"]:
        path = Path(item["filename"]).resolve()
        if path not in expected:
            continue
        if path in files:
            errors.append(f"{path.name}: duplicate coverage entry")
        files[path] = item["summary"]

totals = {metric: [0, 0] for metric in limits}
for path in sorted(expected):
    if path not in files:
        errors.append(f"{path.name}: missing coverage entry")
        continue
    for metric in limits:
        counts = files[path].get(metric, {})
        count, covered = counts.get("count", 0), counts.get("covered", -1)
        if count <= 0 or not 0 <= covered <= count:
            errors.append(f"{path.name}: invalid {metric} coverage {covered}/{count}")
            continue
        totals[metric][0] += covered
        totals[metric][1] += count
        if metric == "lines" and covered * 100 < 80 * count:
            errors.append(f"{path.name}: Lines {covered}/{count} ({covered/count:.2%}) < 80%")

print(f"EchoCore: {len(files)}/{len(expected)} files; minimum per-file Lines: 80%")
for metric, limit in limits.items():
    covered, count = totals[metric]
    label = metric.capitalize()
    if count == 0:
        errors.append(f"{label}: no measurable coverage")
        continue
    print(f"{label}: {covered}/{count} = {covered/count:.2%} (required >= {limit}%)")
    if covered * 100 < limit * count:
        errors.append(f"{label}: {covered}/{count} below {limit}%")
if errors:
    sys.exit("\n".join("FAIL: " + reason for reason in errors))
print("Coverage gates passed.")
PY
