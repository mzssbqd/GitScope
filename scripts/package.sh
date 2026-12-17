#!/bin/bash
# Construct and audit the local Apple Silicon archive. Never install or launch the app here.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 ]]; then echo "Usage: $0 [new-output-directory]" >&2; exit 64; fi
destination="${1:-outputs/GitScope}"
if [[ -e "$destination" || -L "$destination" ]]; then
  echo "Output already exists. Specify a new empty destination path." >&2
  exit 73
fi
if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  echo "Commit the verified changes before making a release archive." >&2
  exit 65
fi
revision="$(git rev-parse HEAD)"
scripts/build.sh release
source_app="$PWD/tmp/build/Build/Products/Release/GitScope.app"
metadata="$source_app/Contents/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw "$metadata")"
[[ "$revision" == "$(plutil -extract GitScopeRevision raw "$metadata")" ]]
[[ "$(plutil -extract LSUIElement raw "$metadata")" == true ]]
[[ "$(lipo -archs "$source_app/Contents/MacOS/GitScope")" == arm64 ]]
mkdir -p tmp/package
staging="$(mktemp -d "$PWD/tmp/package/staging.XXXXXXXX")"
unpacked="$(mktemp -d "$PWD/tmp/package/unpacked.XXXXXXXX")"
archive="GitScope-$version-macOS-arm64.zip"
ditto --norsrc --noextattr "$source_app" "$staging/GitScope.app"
codesign --verify --strict --deep --verbose=2 "$staging/GitScope.app"
ditto -c -k --norsrc --noextattr --keepParent "$staging/GitScope.app" "$staging/$archive"
ditto -x -k "$staging/$archive" "$unpacked"
codesign --verify --strict --deep --verbose=2 "$unpacked/GitScope.app"
diff -qr "$staging/GitScope.app" "$unpacked/GitScope.app"
(
    cd "$staging"
    shasum -a 256 "$archive" > "$archive.sha256"
    shasum -a 256 -c "$archive.sha256"
)
mkdir -p "$(dirname "$destination")"
mv "$staging" "$destination"
printf 'Version %s\nCommit %s\nApp %s/GitScope.app\nArchive %s/%s\nUnpacked %s/GitScope.app\n' \
       "$version" "$revision" "$destination" "$destination" "$archive" "$unpacked"
cat "$destination/$archive.sha256"
