#!/usr/bin/env bash
# Build the Tess Linux x86-64 compiler binaries into deploy/debain/output/bin.
#
# Two source trees are compiled and the outputs are kept as four sets:
#   1. rust -> tessrc: the Rust reference compiler and its companion tools,
#      built with cargo (tessrc, tessrc-link, tessrc-res, tessrc-objdump).
#   2. tessrc -> tessrcc: the self-hosted tessc project compiled by the freshly
#      built Rust tessrc (tessrcc, tessrcc-link, tessrcc-res,
#      tessrcc-objdump). The tessrcc prefix keeps this set apart from the
#      tessc-command build of the same sources.
#   3. tessrcc -> tessc: the self-hosted tessc project compiled again by the
#      tessrcc compiler built in set 2 (tessc, tessc-link, tessc-res,
#      tessc-objdump).
#   4. tessc -> tessct: the self-hosted tessc project compiled once more by the
#      self-hosted tessc toolchain built in set 3 (tessct, tessct-link,
#      tessct-res, tessct-objdump).
#
# Linux has no Windows .rc resource objects, so the resource compilation steps
# of the Windows script are omitted. The runtime archive
# (runtime/prebuilt/x86_64-unknown-linux-gnu/libtessrt.a) is rebuilt by the
# Rust tessrc before the self-hosted sets run.
#
# Output: deploy/debain/output/bin/* (overwritten in place).
# The version is read from tessrc/Cargo.toml (single source of truth).
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: bin-build.sh [options]

Options:
  --release            Cargo profile to build and consume (default).
  --debug              Use the Cargo debug profile instead of release.
  --output-dir <dir>   Output directory (default: deploy/debain/output/bin).
  --keep-work          Keep the intermediate work directory (deploy/debain/packages/bin-build).
  -h, --help           Show this help.
EOF
}

stop_with() {
    local code="$1" message="$2"
    printf '%s\n' "$message" >&2
    exit "$code"
}

assert_file() {
    local path="$1" what="$2"
    if [[ ! -f "$path" ]]; then
        stop_with 2 "$what not found: $path"
    fi
}

# Per-step timing records.
STEP_NAMES=()
STEP_TIMES=()

# Quote an argument for display when it is empty or contains whitespace/quotes.
format_arg() {
    local arg="$1"
    if [[ -z "$arg" ]]; then
        printf '""'
    elif [[ "$arg" == *[[:space:]]* || "$arg" == *'"'* ]]; then
        printf '"%s"' "${arg//\"/\\\"}"
    else
        printf '%s' "$arg"
    fi
}

# Run one external tool invocation: print its raw command line, time it, and
# stop on a non-zero exit code. WorkingDirectory is restored afterwards.
run_step() {
    local name="$1" cwd="$2"
    shift 2
    local raw="" arg first=1
    for arg in "$@"; do
        if (( first )); then
            first=0
        else
            raw+=' '
        fi
        raw+="$(format_arg "$arg")"
    done
    printf '==> step: %s\n' "$name"
    if [[ -n "$cwd" ]]; then
        printf '    cwd: %s\n' "$cwd"
    fi
    printf '    raw: %s\n' "$raw"
    local start end code=0 seconds
    start="$(date +%s%N)"
    if [[ -n "$cwd" ]]; then
        ( cd "$cwd" && "$@" ) || code=$?
    else
        "$@" || code=$?
    fi
    end="$(date +%s%N)"
    seconds="$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.2f", (e - s) / 1000000000 }')"
    STEP_NAMES+=("$name")
    STEP_TIMES+=("$seconds")
    printf '    time: %ss (exit %d)\n' "$seconds" "$code"
    if (( code != 0 )); then
        stop_with "$code" "step \`$name\` failed (exit $code)"
    fi
}

write_timing_summary() {
    printf '==> step timings\n'
    awk -F '\t' 'BEGIN { total = 0 }
         { total += $2; printf "  %-34s %8.2fs\n", $1, $2 }
         END { printf "  %-34s %8.2fs\n", "TOTAL (steps)", total }' \
        <(for i in "${!STEP_NAMES[@]}"; do
            printf '%s\t%s\n' "${STEP_NAMES[$i]}" "${STEP_TIMES[$i]}"
        done)
}

configuration="Release"
output_dir=""
keep_work=0
while (( $# > 0 )); do
    case "$1" in
        --release) configuration="Release"; shift ;;
        --debug) configuration="Debug"; shift ;;
        --output-dir)
            output_dir="${2:-}"
            if [[ -z "$output_dir" ]]; then
                stop_with 2 "missing value for --output-dir"
            fi
            shift 2
            ;;
        --output-dir=*) output_dir="${1#*=}"; shift ;;
        --keep-work) keep_work=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) stop_with 2 "unknown argument: $1" ;;
    esac
done

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"

if [[ "$(uname -s)" != "Linux" ]]; then
    stop_with 2 "tess bin build supports Linux x86-64 only (found $(uname -s))"
fi
if [[ "$(uname -m)" != "x86_64" ]]; then
    stop_with 2 "tess bin build supports Linux x86-64 only (found $(uname -m))"
fi

cargo_toml="$root/tessrc/Cargo.toml"
assert_file "$cargo_toml" "Cargo.toml"
version="$(awk -F'"' '/^version *= *"/{ print $2; exit }' "$cargo_toml")"
if [[ -z "$version" ]]; then
    stop_with 2 "cannot find version in $cargo_toml"
fi

if ! command -v cargo >/dev/null 2>&1; then
    stop_with 2 "cargo not found on PATH"
fi

if [[ -z "$output_dir" ]]; then
    output_dir="$here/output/bin"
fi
bin_dir="$(cd "$(dirname "$output_dir")" 2>/dev/null && pwd || { mkdir -p "$(dirname "$output_dir")"; cd "$(dirname "$output_dir")" && pwd; })/$(basename "$output_dir")"
packages_dir="$here/packages"
work_dir="$packages_dir/bin-build"

runtime_dir="$root/runtime"
runtime_archive="$runtime_dir/prebuilt/x86_64-unknown-linux-gnu/libtessrt.a"
if [[ ! -d "$runtime_dir" ]]; then
    stop_with 2 "runtime source tree not found: $runtime_dir"
fi

tessc_dir="$root/tessc"
tessc_entry="$tessc_dir/src/90_main.tess"
assert_file "$tessc_entry" "tessc entry"

profile_lower="$(printf '%s' "$configuration" | tr '[:upper:]' '[:lower:]')"
target_dir="$root/tessrc/target/$profile_lower"
cargo_profile_args=()
if [[ "$configuration" == "Release" ]]; then
    cargo_profile_args=(--release)
fi

tessrc_bin="$target_dir/tessrc"
tess_link_bin="$target_dir/tessrc-link"
tess_res_bin="$target_dir/tessrc-res"
tess_objdump_bin="$target_dir/tessrc-objdump"

rm -rf "$work_dir"
mkdir -p "$work_dir" "$bin_dir"

# Pin the runtime and built tools to this repository so no installed (possibly
# older) Tess environment variables leak into any of the builds below.
export TESS_RUNTIME_DIR="$runtime_dir"
export TESS_RUNTIME_ARCHIVE="$runtime_archive"
wall_start="$(date +%s%N)"

cleanup() {
    if (( ! keep_work )) && [[ -d "$work_dir" ]]; then
        rm -rf "$work_dir"
        if [[ -d "$packages_dir" ]] && [[ -z "$(ls -A "$packages_dir" 2>/dev/null)" ]]; then
            rmdir "$packages_dir" 2>/dev/null || true
        fi
    fi
}
trap cleanup EXIT

# ----------------------------------------------------------------
# Set 1: rust -> tessrc (cargo build)
# ----------------------------------------------------------------
printf '==> building tessrc (cargo, %s, tessrc %s)\n' "$configuration" "$version"
cargo_args=(build --manifest-path "$cargo_toml" --locked)
if (( ${#cargo_profile_args[@]} > 0 )); then
    cargo_args+=("${cargo_profile_args[@]}")
fi
cargo_args+=(--bin tessrc --bin tessrc-link --bin tessrc-res --bin tessrc-objdump)
run_step 'cargo build tessrc*' "" cargo "${cargo_args[@]}"

for bin in "$tessrc_bin" "$tess_link_bin" "$tess_res_bin" "$tess_objdump_bin"; do
    assert_file "$bin" "cargo build output"
    install -m 0755 "$bin" "$bin_dir/$(basename "$bin")"
done

# Build the Linux runtime archive required by the self-hosted link steps.
run_step 'runtime archive (tessrc build-runtime)' "$root" \
    "$tessrc_bin" build-runtime --target x86_64-unknown-linux-gnu
assert_file "$runtime_archive" "runtime archive"

export TESS_LINK="$bin_dir/tessrc-link"

# ----------------------------------------------------------------
# Set 2: tessrc -> tessrcc (the Rust tessrc compiles the tessc project)
# ----------------------------------------------------------------
printf '==> building tessc project with tessrc (tessrcc*)\n'
rcc_dir="$work_dir/tessrcc"
mkdir -p "$rcc_dir"
rcc_exe="$rcc_dir/tessrcc"
run_step 'tessrcc (tessrc build)' "" \
    "$tessrc_bin" build -o "$rcc_exe" "$tessc_entry"
assert_file "$rcc_exe" "tessrc build output"

for tool in \
    'tessrcc-objdump:src/91_objdump.tess' \
    'tessrcc-link:src/92_link.tess' \
    'tessrcc-res:src/93_res.tess'; do
    tool_name="${tool%%:*}"
    tool_src="${tool#*:}"
    tool_out="$rcc_dir/$tool_name"
    run_step "$tool_name (tessrc build)" "" \
        "$tessrc_bin" build -o "$tool_out" "$tessc_dir/$tool_src"
    assert_file "$tool_out" "tessrc build of $tool_name"
done

printf '==> self-checking tessrcc (no diagnostics)\n'
run_step 'tessrcc self-check (--diag-digest)' "" \
    "$rcc_exe" --diag-digest "$tessc_entry"
printf 'self-check: no diagnostics\n'

for name in tessrcc tessrcc-link tessrcc-res tessrcc-objdump; do
    install -m 0755 "$rcc_dir/$name" "$bin_dir/$name"
done

# ----------------------------------------------------------------
# Set 3: tessrcc -> tessc (the tessrcc compiler built in set 2
# compiles the tessc project again).
# ----------------------------------------------------------------
printf '==> building tessc project with tessrcc (tessc*)\n'
c_dir="$work_dir/tessc"
mkdir -p "$c_dir"
c_exe="$c_dir/tessc"
run_step 'tessc (tessrcc build)' "" \
    "$rcc_exe" build -o "$c_exe" "$tessc_entry"
assert_file "$c_exe" "tessrcc build output"

for tool in \
    'tessc-objdump:src/91_objdump.tess' \
    'tessc-link:src/92_link.tess' \
    'tessc-res:src/93_res.tess'; do
    tool_name="${tool%%:*}"
    tool_src="${tool#*:}"
    tool_out="$c_dir/$tool_name"
    run_step "$tool_name (tessc build)" "" \
        "$c_exe" build -o "$tool_out" "$tessc_dir/$tool_src"
    assert_file "$tool_out" "tessc build of $tool_name"
done

for name in tessc tessc-link tessc-res tessc-objdump; do
    install -m 0755 "$c_dir/$name" "$bin_dir/$name"
done

# ----------------------------------------------------------------
# Set 4: tessc -> tessct (the tessc toolchain built in set 3
# compiles the tessc project once more). The linker is the set 3
# tessc-link.
# ----------------------------------------------------------------
printf '==> building tessc project with tessc (tessct*)\n'
c_link="$c_dir/tessc-link"
assert_file "$c_link" "tessc linker"
export TESS_LINK="$c_link"

t_dir="$work_dir/tessct"
mkdir -p "$t_dir"
t_exe="$t_dir/tessct"
run_step 'tessct (tessc build)' "" \
    "$c_exe" build -o "$t_exe" "$tessc_entry"
assert_file "$t_exe" "tessc build output"

for tool in \
    'tessct-objdump:src/91_objdump.tess' \
    'tessct-link:src/92_link.tess' \
    'tessct-res:src/93_res.tess'; do
    tool_name="${tool%%:*}"
    tool_src="${tool#*:}"
    tool_out="$t_dir/$tool_name"
    run_step "$tool_name (tessc build)" "" \
        "$c_exe" build -o "$tool_out" "$tessc_dir/$tool_src"
    assert_file "$tool_out" "tessc build of $tool_name"
done

for name in tessct tessct-link tessct-res tessct-objdump; do
    install -m 0755 "$t_dir/$name" "$bin_dir/$name"
done

# ----------------------------------------------------------------
# Final verification
# ----------------------------------------------------------------
wall_end="$(date +%s%N)"
write_timing_summary
awk -v s="$wall_start" -v e="$wall_end" \
    'BEGIN { printf "==> total wall time: %.2fs\n", (e - s) / 1000000000 }'

expected=(
    tessrc tessrc-link tessrc-res tessrc-objdump
    tessrcc tessrcc-link tessrcc-res tessrcc-objdump
    tessc tessc-link tessc-res tessc-objdump
    tessct tessct-link tessct-res tessct-objdump
)
for name in "${expected[@]}"; do
    assert_file "$bin_dir/$name" "build artifact"
done

printf '==> built %d binaries in %s\n' "${#expected[@]}" "$bin_dir"
for name in "${expected[@]}"; do
    size="$(stat -c '%s' "$bin_dir/$name")"
    printf '  %s (%s bytes)\n' "$name" "$size"
done
