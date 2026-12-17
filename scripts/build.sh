#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration=Debug
action=build
case "${1:-debug}" in
  debug) ;;
  release) configuration=Release ;;
  test) action=test ;;
  *) echo "Usage: $0 [debug|test|release]" >&2; exit 64 ;;
esac
mkdir -p tmp/build
revision="$(git rev-parse --verify HEAD 2>/dev/null || printf 'source')"
if [[ "$revision" != source && -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  revision="$revision-dirty"
fi
exec xcodebuild -project GitScope.xcodeproj -scheme GitScope \
  -configuration "$configuration" -derivedDataPath "$PWD/tmp/build" \
  -destination 'platform=macOS,arch=arm64' -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO GITSCOPE_REVISION="$revision" "$action"
