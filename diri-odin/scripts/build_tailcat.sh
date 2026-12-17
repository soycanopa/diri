#!/usr/bin/env bash
# Builds the bundled macOS Tailcat helper (universal arm64+x86_64) used by Phone access.
# Result: build/tailcat, copied into Diri's app bundle by build.sh.
# Needs Go 1.27.4 (or newer) and a C-free target build of github.com/tailscale/tailcat v0.8.0.
set -euo pipefail
cd "$(dirname "$0")/.."

version="${TAILCAT_VERSION:-v0.8.0}"
out="build/tailcat"
cache="build/tailcat-build"
src="$cache/tailcat"

go_bin="${GO:-}"
if [[ -z "$go_bin" ]]; then
    if command -v go >/dev/null 2>&1; then
        go_bin="$(command -v go)"
    elif [[ -x "$cache/go/bin/go" ]]; then
        go_bin="$cache/go/bin/go"
    else
        echo "build_tailcat.sh: Go 1.27.4 is needed (set GO=/path/to/go, or use build-tooling/go)" >&2
        exit 1
    fi
fi

if [[ "${FORCE:-0}" != "1" && -x "$out" && -f "$cache/version" && "$(cat "$cache/version")" == "$version" ]]; then
    exit 0
fi

mkdir -p "$cache" build
if [[ ! -d "$src/.git" ]]; then
    git clone --depth 1 --branch "$version" https://github.com/tailscale/tailcat.git "$src"
fi
tags="$(paste -sd, - < "$src/build-tags.txt")"
build_one() {
    local arch="$1"
    (cd "$src" && CGO_ENABLED=0 GOOS=darwin GOARCH="$arch" \
        "$go_bin" build -tags "$tags" -trimpath -ldflags="-s -w" -o "../tailcat-$arch" ./cmd/tailcat)
}
build_one arm64
build_one amd64
lipo -create "$cache/tailcat-arm64" "$cache/tailcat-amd64" -output "$out"
chmod +x "$out"
printf '%s\n' "$version" > "$cache/version"
echo "Built $out (Tailcat $version)"
