#!/bin/bash
# Called after code signing, both from the shared Xcode scheme and from build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:?missing build product}"
configuration="${2:?missing configuration}"
[[ "$app" == */GitScope.noindex/"$configuration"/GitScope.app && -d "$app" ]] || exit 64

# Xcode registers even an unindexed build. Remove only this build's registration.
registrar=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if ! message="$("$registrar" -u "$app" 2>&1)"; then
  # An incremental build may have no Launch Services entry left to remove.
  if [[ "$message" != *-10814* ]]; then echo "$message" >&2; exit 1; fi
fi
if [[ "$configuration" == Release && "$(git config --local --get gitscope.installRoot || :)" == "$PWD" ]]; then
  exec /usr/bin/swift scripts/install.swift "$app"
fi
