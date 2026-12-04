#!/bin/zsh
# Runs the MyMemoryTests sources (listed in project.yml) as a macOS executable linked against XCTest.
# Usage: zsh scripts/run-unit-tests.sh   (no simulator needed)
set -e
REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$(mktemp -d -t mymemory-tests)"
trap 'rm -rf "$OUT"' EXIT
PLAT="$(xcrun --sdk macosx --show-sdk-platform-path)"
SRCS=($(python3 -c "
import re
y=open('$REPO/project.yml').read()
m=re.search(r'MyMemoryTests:.*?sources: \[(.*?)\]', y, re.S)
print(' '.join(s.strip() for s in m.group(1).split(',')))"))
FILES=()
for s in $SRCS; do
  if [[ -d "$REPO/$s" ]]; then FILES+=("$REPO/$s"/*.swift); else FILES+=("$REPO/$s"); fi
done
cat > "$OUT/main.swift" <<'SW'
import XCTest
let suite = XCTestSuite.default
suite.run()
let run = suite.testRun!
print("tests=\(run.executionCount) failures=\(run.totalFailureCount)")
exit(run.totalFailureCount == 0 ? 0 : 1)
SW
xcrun --sdk macosx swiftc -swift-version 5 -Onone -module-name MyMemoryTestRunner \
  -F "$PLAT/Developer/Library/Frameworks" -I "$PLAT/Developer/usr/lib" -L "$PLAT/Developer/usr/lib" \
  -Xlinker -rpath -Xlinker "$PLAT/Developer/Library/Frameworks" -Xlinker -rpath -Xlinker "$PLAT/Developer/usr/lib" \
  -framework XCTest "${FILES[@]}" "$OUT/main.swift" -o "$OUT/runner"
"$OUT/runner" 2>&1 | grep -E "error:|tests="
exit ${pipestatus[1]}
