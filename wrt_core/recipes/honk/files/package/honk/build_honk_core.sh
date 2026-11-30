#!/usr/bin/env bash
# Compile honk-core the way upstream releases are compiled.
#
#   ./build_honk_core.sh [--if-needed] <ARCH|rust-target> <output-file> <source-dir>
#
# <ARCH> is OpenWrt's $(ARCH) (aarch64 / x86_64); the source dir is the unpacked
# PKG_BUILD_DIR, so OpenWrt owns the download and we only compile.
#
# Two build paths, both driven by upstream's own definitions:
#
#   native  host arch == target arch and docker works
#           -> runs upstream ci/build-musl.sh (Alpine 3.24 builder, native musl),
#              i.e. byte-for-byte the release recipe.
#   cross   anything else
#           -> the rustc pinned by rust-toolchain.toml, with upstream's exact
#              RUSTFLAGS/feature set; zig supplies the musl libc+linker that
#              Alpine would otherwise provide.
#
# In both paths the feature set and the eBPF step come from upstream CI:
#   .github/workflows/release.yml: full variant = ebpf,rprx,clash-api,native-ui,jemalloc
#   eBPF object: crates/honk-ebpf, nightly from crates/honk-ebpf/rust-toolchain.toml
set -euo pipefail

die() { echo "build_honk_core: $*" >&2; exit 1; }

if_needed=0
while [ $# -gt 0 ]; do
    case "$1" in
        --if-needed) if_needed=1; shift ;;
        *) break ;;
    esac
done

target_in="${1:?usage: $0 [--if-needed] <arch> <output-file> <source-dir>}"
out_file="${2:?output file required}"
src_dir="${3:?source dir required}"

[ -d "$src_dir" ] || die "source dir not found: $src_dir"
src_dir="$(cd "$src_dir" && pwd)"

case "$target_in" in
    x86_64|x86_64-unknown-linux-musl)
        rust_target=x86_64-unknown-linux-musl
        zig_target=x86_64-linux-musl
        target_host=x86_64
        ;;
    aarch64|aarch64_generic|aarch64-unknown-linux-musl)
        rust_target=aarch64-unknown-linux-musl
        zig_target=aarch64-linux-musl
        target_host=aarch64
        ;;
    *)
        die "unsupported arch: $target_in"
        ;;
esac

if [ "$if_needed" = 1 ] && [ -x "$out_file" ] && [ -f "$out_file.stamp" ] \
   && [ "$(cat "$out_file.stamp")" = "$rust_target" ]; then
    echo "build_honk_core: up to date ($rust_target)"
    exit 0
fi
rm -f "$out_file" "$out_file.stamp"

# cargo/rustup usually live outside the OpenWrt build PATH.
if [ -f "${HOME:-}/.cargo/env" ]; then
    # shellcheck disable=SC1090
    . "${HOME:-}/.cargo/env"
fi
export PATH="${HOME:-}/.cargo/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

for tool in cargo rustup zig readelf; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found in PATH: $tool"
done

# ---- upstream definitions (never hardcoded here) -------------------------
read_channel() {
    [ -f "$1" ] || die "missing toolchain file: $1"
    sed -n 's/^channel[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -n 1
}
STABLE_CHANNEL="$(read_channel "$src_dir/rust-toolchain.toml")"
EBPF_CHANNEL="$(read_channel "$src_dir/crates/honk-ebpf/rust-toolchain.toml")"
[ -n "$STABLE_CHANNEL" ] || die "cannot read the channel from crates/honk-core's rust-toolchain.toml"
[ -n "$EBPF_CHANNEL" ] || die "cannot read the channel from crates/honk-ebpf/rust-toolchain.toml"

# release.yml: full variant
FEATURES="ebpf,rprx,clash-api,native-ui,jemalloc"

# native-ui embeds the official doona / doona-lite dashboard.
[ -n "${HONK_DOONA_DIR:-}" ] || die "HONK_DOONA_DIR is not set (run prepare_honk.sh first)"
[ -f "$HONK_DOONA_DIR/index.html" ] || die "doona assets missing: $HONK_DOONA_DIR/index.html"
[ -f "$HONK_DOONA_DIR-lite/index.html" ] || die "doona-lite assets missing: $HONK_DOONA_DIR-lite/index.html"

echo "build_honk_core: rustc $STABLE_CHANNEL, eBPF $EBPF_CHANNEL, features $FEATURES"
echo "build_honk_core: target $rust_target (zig $zig_target)"

rustup toolchain install "$STABLE_CHANNEL" --profile minimal >/dev/null
rustup target add --toolchain "$STABLE_CHANNEL" "$rust_target" >/dev/null
rustup toolchain install "$EBPF_CHANNEL" --component rust-src,llvm-tools >/dev/null

# ---- 1) eBPF object: identical to the upstream "Build and verify eBPF object" step
(
    cd "$src_dir/crates/honk-ebpf"
    cargo "+$EBPF_CHANNEL" build --release -Zbuild-std=core --target bpfel-unknown-none
)
ebpf_obj="$src_dir/crates/honk-ebpf/target/bpfel-unknown-none/release/honk-ebpf"
[ -f "$ebpf_obj" ] || die "eBPF object missing: $ebpf_obj"
readelf -S "$ebpf_obj" | grep -q '\.BTF' || die "$ebpf_obj has no .BTF section"
# build.rs requires the exact compiler channel without a trailing newline.
printf '%s' "$EBPF_CHANNEL" > "$ebpf_obj.toolchain"

# ---- 2) honk-core ---------------------------------------------------------
host_arch="$(uname -m)"
docker_ok=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker_ok=1
fi

if [ "$host_arch" = "$target_host" ] && [ "$docker_ok" = 1 ]; then
    echo "build_honk_core: native path -> ci/build-musl.sh (Alpine 3.24, upstream recipe)"
    (
        cd "$src_dir"
        HONK_DOONA_DIR="$HONK_DOONA_DIR" \
            ci/build-musl.sh honk-core --no-default-features --features "$FEATURES"
    )
else
    echo "build_honk_core: cross path (host $host_arch -> $rust_target)"
    echo "build_honk_core: same rustc/flags/features as upstream; zig supplies musl libc + linker"
    [ "$docker_ok" = 1 ] || echo "build_honk_core: note: docker unavailable, so ci/build-musl.sh cannot run here"

    target_key="$(printf '%s' "$rust_target" | tr 'a-z-' 'A-Z_')"

    # Per-target CC/CXX/AR/LINKER/RUSTFLAGS have dashes in their names, which
    # `export` cannot set (bash requires a valid identifier).  Pass them to
    # cargo through `env` instead, one `name=value` argument per entry.
    # zig cannot parse cc-rs's `--target=aarch64-unknown-linux-musl` (the
    # `unknown` vendor is rejected as "UnknownOperatingSystem").  Wrap zig so
    # that flag is rewritten to zig's own `-target aarch64-linux-musl`.
    zig_wrap_dir="$(mktemp -d)"
    export ZIG_TARGET="$zig_target"
    cat > "$zig_wrap_dir/zig-cc" <<'EOF'
#!/bin/sh
mode=cc
case "${0##*/}" in zig-cxx|zig-c++) mode=c++ ;; esac
out=""
i=1
while [ "$i" -le "$#" ]; do
    eval "a=\${$i}"
    case "$a" in
        --target=*) ;;
        --target) i=$((i + 1)) ;;
        *) out="$out $a" ;;
    esac
    i=$((i + 1))
done
# shellcheck disable=SC2086
exec zig "$mode" -target "$ZIG_TARGET" $out
EOF
    chmod +x "$zig_wrap_dir/zig-cc"
    ln -s zig-cc "$zig_wrap_dir/zig-cxx"

    # The boringssl pinned by boring-sys adds benchmark without pre-setting
    # HAVE_STD_REGEX, and benchmark's regex probe cannot run while
    # cross-compiling, so cmake configure dies with
    # "Failed to determine the source files for the regular expression backend".
    # Route cmake through a wrapper that pre-defines the probe results.
    export REAL_CMAKE="${CMAKE:-$(command -v cmake)}"
    export FORCE_CMAKE="$zig_wrap_dir/force.cmake"
    # Runs after every project() (including boringssl and its bundled
    # benchmark), so BUILD_TESTING cannot be re-enabled later on.
    cat > "$FORCE_CMAKE" <<'EOF'
set(BUILD_TESTING OFF CACHE BOOL "forced by openwrt honk build" FORCE)
set(BENCHMARK_ENABLE_TESTING OFF CACHE BOOL "forced" FORCE)
set(HAVE_STD_REGEX 1 CACHE INTERNAL "forced" FORCE)
set(HAVE_STD_REGEX_RUN 1 CACHE INTERNAL "forced" FORCE)
EOF
    cat > "$zig_wrap_dir/cmake" <<'EOF'
#!/bin/sh
exec "$REAL_CMAKE" \
    -DCMAKE_PROJECT_INCLUDE="$FORCE_CMAKE" \
    -DBUILD_TESTING=OFF \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_CROSSCOMPILING_EMULATOR=/bin/true \
    -DHAVE_STD_REGEX=1 -DHAVE_STD_REGEX_RUN=1 \
    -DRUN_HAVE_STD_REGEX=0 \
    -DBENCHMARK_ENABLE_TESTING=OFF "$@"
EOF
    chmod +x "$zig_wrap_dir/cmake"
    echo "build_honk_core: cmake wrapper = PROJECT_INCLUDE(force BUILD_TESTING=OFF), STATIC_LIBRARY, EMULATOR=/bin/true"

    # boring-sys copies deps/boringssl into OUT_DIR and configures it with
    # cmake.  boringssl's test/benchmark targets are gated by BUILD_TESTING,
    # and the benchmark regex probe uses try_run (compile *and execute*),
    # which cannot work when cross-compiling:
    #   CMake Error at third_party/benchmark/CMakeLists.txt:325
    # Disable BUILD_TESTING in the vendored source itself; libssl/libcrypto
    # are unaffected because no test target is part of them.
    cargo "+$STABLE_CHANNEL" fetch --target "$rust_target" >/dev/null 2>&1 || true
    bssl_patched=0
    bssl_seen=0
    for co in "$HOME"/.cargo/git/checkouts/boring-sys-*/*; do
        [ -d "$co" ] || continue
        bssl="$co/deps/boringssl"
        if [ ! -f "$bssl/CMakeLists.txt" ]; then
            git -C "$co" submodule update --init --recursive deps/boringssl >/dev/null 2>&1 || true
        fi
        [ -f "$bssl/CMakeLists.txt" ] || continue
        bssl_seen=$((bssl_seen + 1))
        if ! grep -q "openwrt-honk: BUILD_TESTING" "$bssl/CMakeLists.txt"; then
            sed -i "1i # openwrt-honk: BUILD_TESTING dropped (cross build cannot run try_run probes)" "$bssl/CMakeLists.txt"
            sed -i "1i set(BUILD_TESTING OFF CACHE BOOL \"forced by openwrt honk\" FORCE)" "$bssl/CMakeLists.txt"
            bssl_patched=$((bssl_patched + 1))
        fi
    done
    echo "build_honk_core: boringssl sources seen=$bssl_seen, BUILD_TESTING disabled in $bssl_patched"

    cargo_env=(
        "CC_${rust_target}=${zig_wrap_dir}/zig-cc"
        "CXX_${rust_target}=${zig_wrap_dir}/zig-cxx"
        "AR_${rust_target}=zig ar"
        "CMAKE_${rust_target}=${zig_wrap_dir}/cmake"
        # Upstream musl release flags, with zig standing in for Alpine's gcc.
        "CARGO_TARGET_${target_key}_RUSTFLAGS=-C target-feature=+crt-static -C link-self-contained=no"
    )
    # boring-sys runs bindgen: give it the target headers, not the host's.
    BINDGEN_EXTRA_CLANG_ARGS="$(
        zig cc -target "$zig_target" -E -x c /dev/null -v 2>&1 |
            tr ' ' '\n' |
            awk '/^-triple$/ { getline; printf "--target=%s ", $0 }
                 /^-isystem$/ { getline; printf "-isystem %s ", $0 }
                 /^-D$/ { getline; if ($0 != "_DEBUG") printf "-D%s ", $0 }'
    )"
    export BINDGEN_EXTRA_CLANG_ARGS
    unset GITHUB_REF

    # Keep cargo output both on the console and in a file so a failure is
    # always visible in the CI log even when the output gets interleaved away.
    honk_build_log="$src_dir/target/honk-cargo-build.log"
    mkdir -p "$(dirname "$honk_build_log")"
    set +e
    (
        cd "$src_dir"
        env "${cargo_env[@]}" \
            cargo "+$STABLE_CHANNEL" build --release \
                -p honk-core \
                --no-default-features \
                --features "$FEATURES" \
                --target "$rust_target"
    ) 2>&1 | tee "$honk_build_log"
    honk_rc="${PIPESTATUS[0]}"
    set -e
    if [ "$honk_rc" -ne 0 ]; then
        echo "build_honk_core: cargo build FAILED (rc=$honk_rc)" >&2
        echo "build_honk_core: last 120 lines of $honk_build_log:" >&2
        tail -n 120 "$honk_build_log" >&2
        exit 1
    fi
fi

built="$src_dir/target/$rust_target/release/honk-core"
[ -f "$built" ] || die "expected binary missing: $built"

desc=$(file -b "$built")
case "$desc" in
    ELF*) ;;
    *) die "output is not an ELF binary: $desc" ;;
esac
# Same static-link acceptance test upstream CI applies to musl builds.
if readelf -l "$built" | grep -q INTERP; then
    die "$built is dynamically linked (PT_INTERP present)"
fi
if readelf -d "$built" 2>/dev/null | grep -q NEEDED; then
    die "$built has shared library dependencies (DT_NEEDED present)"
fi

mkdir -p "$(dirname "$out_file")"
cp -f "$built" "$out_file"
chmod +x "$out_file"
printf '%s\n' "$rust_target" > "$out_file.stamp"
echo "build_honk_core: built $out_file ($desc)"
