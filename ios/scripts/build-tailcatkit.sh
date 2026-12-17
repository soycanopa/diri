#!/usr/bin/env bash
# Builds TailcatKit's CTailcat.xcframework (macOS + iOS device + simulator) from the pinned
# tailcat release and places it in Vendor/TailcatKit/CTailcat.xcframework.
# Needs Go 1.27.4+ and Xcode with the iOS SDK. The xcframework itself is a build artifact.
set -euo pipefail
cd "$(dirname "$0")/.."

version="${TAILCAT_VERSION:-v0.8.0}"
cache="build/tailcat-src"
src="$cache/tailcat"
pkg="Vendor/TailcatKit"

mkdir -p "$cache"
if [[ ! -d "$src/.git" ]]; then
    git clone --depth 1 --branch "$version" https://github.com/tailscale/tailcat.git "$src"
fi

if [[ -n "${GO:-}" ]]; then
    export PATH="$(dirname "$GO"):$PATH"
fi
if command -v go >/dev/null 2>&1; then
    (cd "$src/swift" && make xcframework)
else
    echo "build-tailcatkit.sh: Go 1.27.4 is needed (set GO=/path/to/go)" >&2
    exit 1
fi

if [[ ! -d "$pkg/Sources/TailcatKit" ]]; then
    cp -R "$src/swift/Sources/TailcatKit" "$pkg/Sources/TailcatKit"
    cp -R "$src/swift/include" "$pkg/include"
    cp "$src/swift/Package.swift" "$pkg/Package.swift"
    cp "$src/LICENSE" "$pkg/LICENSE"
fi
rm -rf "$pkg/CTailcat.xcframework"
cp -R "$src/swift/CTailcat.xcframework" "$pkg/CTailcat.xcframework"
echo "Built $pkg/CTailcat.xcframework (Tailcat $version)"
