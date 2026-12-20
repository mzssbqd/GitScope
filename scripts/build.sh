#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration=Debug
action=build
case "${1:-release}" in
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
app="$PWD/tmp/build/Build/Products/GitScope.noindex/$configuration/GitScope.app"
# Only the separate packaging workflow consumes the product after this script.
if [[ "${GITSCOPE_PACKAGING:-}" != YES && "$(git config --local --get gitscope.installRoot || :)" == "$PWD" ]]; then
  trap 'rm -rf -- "$app"' EXIT
fi
xcodebuild -project GitScope.xcodeproj -scheme GitScope \
  -configuration "$configuration" -derivedDataPath "$PWD/tmp/build" \
  -destination 'platform=macOS,arch=arm64' -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO GITSCOPE_REVISION="$revision" GITSCOPE_SCRIPTED=YES "$action"
if [[ "${GITSCOPE_PACKAGING:-}" != YES ]]; then
  scripts/finish-build.sh "$app" "$configuration"
fi
