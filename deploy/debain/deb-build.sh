#!/usr/bin/env bash
# Build a Debian package for the Tess compiler toolchain from prebuilt
# binaries. No compiler is invoked here: run bin-build.sh first to populate
# deploy/debain/output/bin.
#
# Inputs bundled into the package:
#   - deploy/debain/output/bin (or --bin-dir): every file (the four sets built
#     by bin-build.sh: tessrc*, tessrcc*, tessc*, tessct* and their companion
#     tools)
#   - deploy/debain/tools (or --tools-dir): every file, packaged unconditionally
#     and installed into the same directory as tessc (/usr/lib/tess/bin)
#   - the repository runtime source tree and prebuilt Linux x86-64 runtime
#     archive (libtessrt.a), plus README.md, README.zh-CN.md and LICENSE
#
# Package layout:
#   /usr/lib/tess/bin/<tool>      real binaries and extra tools
#   /usr/bin/<tool>               wrapper scripts that inject the default
#                                 TESS_RUNTIME_DIR / TESS_RUNTIME_ARCHIVE /
#                                 TESS_LINK environment variables
#   /usr/lib/tess/runtime/        runtime sources + prebuilt/x86_64-unknown-linux-gnu/libtessrt.a
#   /usr/share/doc/tess/          README.md, README.zh-CN.md, LICENSE, copyright
#
# Output: deploy/debain/output/tess-<version>.deb
# The version is read from tessrc/Cargo.toml (single source of truth).
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: deb-build.sh [options]

Options:
  --output <path>        Output .deb path (default: deploy/debain/output/tess-<version>.deb).
  --bin-dir <dir>        Directory with prebuilt binaries (default: deploy/debain/output/bin).
  --tools-dir <dir>      Directory with extra tools (default: deploy/debain/tools).
  --keep-staging         Keep the staging directory (deploy/debain/packages/staging) after the build.
  --maintainer <name>    Maintainer field (default: $DEB_MAINTAINER or "Tess Maintainers <tess@localhost>").
  -h, --help             Show this help.
EOF
}

stop_with() {
    local code="$1" message="$2"
    printf '%s\n' "$message" >&2
    exit "$code"
}

required_bins=(
    tessrc tessrc-link tessrc-res tessrc-objdump
    tessrcc tessrcc-link tessrcc-res tessrcc-objdump
    tessc tessc-link tessc-res tessc-objdump
    tessct tessct-link tessct-res tessct-objdump
)

output=""
bin_dir=""
tools_dir=""
keep_staging=0
maintainer="${DEB_MAINTAINER:-Tess Maintainers <tess@localhost>}"
while (( $# > 0 )); do
    case "$1" in
        --output)
            output="${2:-}"
            [[ -n "$output" ]] || stop_with 2 "missing value for --output"
            shift 2
            ;;
        --output=*) output="${1#*=}"; shift ;;
        --bin-dir)
            bin_dir="${2:-}"
            [[ -n "$bin_dir" ]] || stop_with 2 "missing value for --bin-dir"
            shift 2
            ;;
        --bin-dir=*) bin_dir="${1#*=}"; shift ;;
        --tools-dir)
            tools_dir="${2:-}"
            [[ -n "$tools_dir" ]] || stop_with 2 "missing value for --tools-dir"
            shift 2
            ;;
        --tools-dir=*) tools_dir="${1#*=}"; shift ;;
        --keep-staging) keep_staging=1; shift ;;
        --maintainer)
            maintainer="${2:-}"
            [[ -n "$maintainer" ]] || stop_with 2 "missing value for --maintainer"
            shift 2
            ;;
        --maintainer=*) maintainer="${1#*=}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) stop_with 2 "unknown argument: $1" ;;
    esac
done

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"

if [[ "$(uname -s)" != "Linux" ]]; then
    stop_with 2 "tess deb packaging supports Linux x86-64 only (found $(uname -s))"
fi
if [[ "$(uname -m)" != "x86_64" ]]; then
    stop_with 2 "tess deb packaging supports Linux x86-64 only (found $(uname -m))"
fi

cargo_toml="$root/tessrc/Cargo.toml"
if [[ ! -f "$cargo_toml" ]]; then
    stop_with 2 "cannot find $cargo_toml"
fi
version="$(awk -F'"' '/^version *= *"/{ print $2; exit }' "$cargo_toml")"
if [[ -z "$version" ]]; then
    stop_with 2 "cannot find version in $cargo_toml"
fi

if ! command -v dpkg-deb >/dev/null 2>&1; then
    stop_with 2 "dpkg-deb not found"
fi
arch="$(dpkg --print-architecture 2>/dev/null || true)"
if [[ "$arch" != "amd64" ]]; then
    stop_with 2 "tess deb packaging supports linux amd64 only (found ${arch:-unknown})"
fi

if [[ -z "$bin_dir" ]]; then
    bin_dir="$here/output/bin"
fi
if [[ -z "$tools_dir" ]]; then
    tools_dir="$here/tools"
fi
if [[ ! -d "$bin_dir" ]]; then
    stop_with 2 "bin directory not found: $bin_dir (run bin-build.sh first)"
fi
bin_dir="$(cd "$bin_dir" && pwd)"
tools_dir_abs=""
if [[ -d "$tools_dir" ]]; then
    tools_dir_abs="$(cd "$tools_dir" && pwd)"
fi

bin_names=()
declare -A reserved_names=()
for name in "${required_bins[@]}"; do
    if [[ ! -f "$bin_dir/$name" ]]; then
        stop_with 2 "build artifact not found: $bin_dir/$name (run bin-build.sh first)"
    fi
    reserved_names["$name"]=1
done
reserved_names['README.md']=1
reserved_names['README.zh-CN.md']=1
reserved_names['LICENSE']=1

while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    bin_names+=("$name")
    reserved_names["$name"]=1
done < <(find "$bin_dir" -mindepth 1 -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort)

# Every file in the tools directory is bundled alongside tessc, unconditionally
# (no extension filter); the tools directory is optional.
tool_names=()
if [[ -n "$tools_dir_abs" ]]; then
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if [[ -n "${reserved_names[$name]:-}" ]]; then
            stop_with 2 "tool $name in $tools_dir_abs conflicts with a built-in package file"
        fi
        reserved_names["$name"]=1
        tool_names+=("$name")
    done < <(find "$tools_dir_abs" -mindepth 1 -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort)
fi

runtime_dir="$root/runtime"
runtime_archive="$runtime_dir/prebuilt/x86_64-unknown-linux-gnu/libtessrt.a"
if [[ ! -f "$runtime_archive" ]]; then
    stop_with 2 "runtime archive not found: $runtime_archive"
fi
for doc in README.md README.zh-CN.md LICENSE; do
    if [[ ! -f "$root/$doc" ]]; then
        stop_with 2 "document not found: $root/$doc"
    fi
done

packages_dir="$here/packages"
staging="$packages_dir/staging"
output_dir="$here/output"
if [[ -z "$output" ]]; then
    output="$output_dir/tess-$version.deb"
fi
out_deb="$(cd "$(dirname "$output")" 2>/dev/null && pwd || { mkdir -p "$(dirname "$output")"; cd "$(dirname "$output")" && pwd; })/$(basename "$output")"
tmp_deb="$(dirname "$out_deb")/.$(basename "$out_deb").tmp"

cleanup() {
    if (( ! keep_staging )); then
        rm -rf "$staging"
    fi
    rm -f "$tmp_deb"
}
trap cleanup EXIT

rm -rf "$staging"
mkdir -p "$staging/DEBIAN" \
    "$staging/usr/bin" \
    "$staging/usr/lib/tess/bin" \
    "$staging/usr/lib/tess/runtime" \
    "$staging/usr/share/doc/tess" \
    "$(dirname "$out_deb")"

printf '==> staging package files\n'
for name in "${bin_names[@]}"; do
    install -m 0755 "$bin_dir/$name" "$staging/usr/lib/tess/bin/$name"
done
for name in "${tool_names[@]}"; do
    if [[ -x "$tools_dir_abs/$name" ]]; then
        install -m 0755 "$tools_dir_abs/$name" "$staging/usr/lib/tess/bin/$name"
    else
        install -m 0644 "$tools_dir_abs/$name" "$staging/usr/lib/tess/bin/$name"
    fi
done
for doc in README.md README.zh-CN.md LICENSE; do
    install -m 0644 "$root/$doc" "$staging/usr/share/doc/tess/$doc"
done
install -m 0644 "$root/LICENSE" "$staging/usr/share/doc/tess/copyright"

for name in "${required_bins[@]}"; do
    cat > "$staging/usr/bin/$name" <<EOF
#!/bin/sh
export TESS_RUNTIME_DIR="\${TESS_RUNTIME_DIR:-/usr/lib/tess/runtime}"
export TESS_RUNTIME_ARCHIVE="\${TESS_RUNTIME_ARCHIVE:-/usr/lib/tess/runtime/prebuilt/x86_64-unknown-linux-gnu/libtessrt.a}"
export TESS_LINK="\${TESS_LINK:-/usr/lib/tess/bin/tessc-link}"
exec /usr/lib/tess/bin/$name "\$@"
EOF
    chmod 0755 "$staging/usr/bin/$name"
done

cp -a "$runtime_dir/core" "$staging/usr/lib/tess/runtime/"
cp -a "$runtime_dir/platform" "$staging/usr/lib/tess/runtime/"
mkdir -p "$staging/usr/lib/tess/runtime/prebuilt/x86_64-unknown-linux-gnu"
cp -a "$runtime_archive" "$staging/usr/lib/tess/runtime/prebuilt/x86_64-unknown-linux-gnu/"

# Keep the prebuilt archive newer than the runtime sources so tessrc never
# tries to rebuild it into the read-only /usr/lib/tess tree.
find "$staging/usr/lib/tess/runtime/core" "$staging/usr/lib/tess/runtime/platform" \
    -type f -exec touch -d '2000-01-01 00:00:00 UTC' {} +
touch -d '2000-01-02 00:00:00 UTC' \
    "$staging/usr/lib/tess/runtime/prebuilt/x86_64-unknown-linux-gnu/libtessrt.a"

installed_size="$(du -sk "$staging/usr" | awk '{ print $1 }')"
cat > "$staging/DEBIAN/control" <<EOF
Package: tess
Version: $version
Section: devel
Priority: optional
Architecture: $arch
Maintainer: $maintainer
Depends: libc6
Installed-Size: $installed_size
Description: Tess AI programming language compiler toolchain
 Tess compiler toolchain bundling four sets of binaries (tessrc, tessrcc,
 tessc, tessct) with their companion tools, extra tools, the Tess runtime
 sources with the prebuilt Linux x86-64 runtime archive.
EOF
chmod 0644 "$staging/DEBIAN/control"

printf '==> building %s\n' "$out_deb"
rm -f "$tmp_deb"
dpkg-deb --root-owner-group --build "$staging" "$tmp_deb" >/dev/null
mv -f "$tmp_deb" "$out_deb"
printf 'built %s\n' "$out_deb"
