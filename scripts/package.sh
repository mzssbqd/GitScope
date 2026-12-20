#!/bin/bash
# Publish only a verified ZIP and checksum. Keep unpacked bundles out of Spotlight.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 ]]; then echo "Usage: $0 [new-output-directory]" >&2; exit 64; fi
revision="$(git rev-parse HEAD)"
destination="${1:-outputs/GitScope-${revision:0:12}}"
if [[ -e "$destination" || -L "$destination" ]]; then
  echo "Output already exists. Specify a new empty destination path." >&2
  exit 73
fi
if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  echo "Commit the verified changes before making a release archive." >&2
  exit 65
fi

mkdir -p tmp/package.noindex
scratch="$(mktemp -d "$PWD/tmp/package.noindex/check.XXXXXXXX")"
source_app="$PWD/tmp/build/Build/Products/GitScope.noindex/Release/GitScope.app"
trap 'rm -rf -- "$scratch" "$source_app"' EXIT
GITSCOPE_PACKAGING=YES scripts/build.sh release
metadata="$source_app/Contents/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw "$metadata")"
[[ "$revision" == "$(plutil -extract GitScopeRevision raw "$metadata")" ]]
[[ "$(plutil -extract LSUIElement raw "$metadata")" == true ]]
[[ "$(lipo -archs "$source_app/Contents/MacOS/GitScope")" == arm64 ]]
staging="$scratch/archive"
mkdir "$staging"
archive="GitScope-$version-macOS-arm64.zip"
codesign --verify --strict --deep --verbose=2 "$source_app"
ditto -c -k --norsrc --noextattr --keepParent "$source_app" "$staging/$archive"
ditto -x -k "$staging/$archive" "$scratch/unpacked"
codesign --verify --strict --deep --verbose=2 "$scratch/unpacked/GitScope.app"
diff -qr "$source_app" "$scratch/unpacked/GitScope.app"
(
    cd "$staging"
    shasum -a 256 "$archive" > "$archive.sha256"
    shasum -a 256 -c "$archive.sha256"
)
mkdir -p "$(dirname "$destination")"
scripts/finish-build.sh "$source_app" Release
mv "$staging" "$destination"
printf 'Version %s\nCommit %s\nArchive %s/%s\n' "$version" "$revision" "$destination" "$archive"
cat "$destination/$archive.sha256"
