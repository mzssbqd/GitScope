#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration=Debug
action=build
mode="${1:-release}"
case "$mode" in
  debug) ;;
  release|review) configuration=Release ;;
  test) action=test ;;
  *) echo "Usage: $0 [debug|test|release|review]" >&2; exit 64 ;;
esac
derived="$PWD/tmp/build"
if [[ "$mode" == review ]]; then derived="$PWD/tmp/build-review"; fi
mkdir -p "$derived"
revision="$(git rev-parse --verify HEAD 2>/dev/null || printf 'source')"
if [[ "$revision" != source && -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  revision="$revision-dirty"
fi
build_settings=(-project GitScope.xcodeproj -scheme GitScope
  -configuration "$configuration" -derivedDataPath "$derived"
  -destination 'platform=macOS,arch=arm64' -disableAutomaticPackageResolution
  -parallel-testing-enabled NO GITSCOPE_REVISION="$revision" GITSCOPE_SCRIPTED=YES)
# Always keep the review build outside the installation and packaging paths.
if [[ "$mode" == review ]]; then
  output="$PWD/outputs/review"
  xcodebuild "${build_settings[@]}" "PRODUCT_NAME=GitScope Review" EXECUTABLE_NAME=GitScope \
    PRODUCT_BUNDLE_IDENTIFIER=local.gitscope.review "CONFIGURATION_BUILD_DIR=$output" build
  /usr/bin/codesign --verify --strict --deep "$output/GitScope Review.app"
  exit 0
fi
app="$derived/Build/Products/GitScope.noindex/$configuration/GitScope.app"
# Only the separate packaging workflow consumes the product after this script.
if [[ "${GITSCOPE_PACKAGING:-}" != YES && "$(git config --local --get gitscope.installRoot || :)" == "$PWD" ]]; then
  trap 'rm -rf -- "$app"' EXIT
fi
xcodebuild "${build_settings[@]}" "$action"
if [[ "${GITSCOPE_PACKAGING:-}" != YES ]]; then
  scripts/finish-build.sh "$app" "$configuration"
fi
