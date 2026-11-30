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
#              feature set, driven through cargo-zigbuild.  cargo-zigbuild is
#              what makes this work: rustc only consults its own linker
#              settings (CARGO_TARGET_<triple>_LINKER / -C linker), never
#              CC/CXX, so without it the final link silently runs the host's
#              x86_64 cc and produces a binary for the wrong architecture.
#              cargo-zigbuild also points cc-rs and cmake at zig and strips the
#              host-libc flags zig cannot consume.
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

# The Makefile prepends the staging toolchain dir; re-prepend it in case the
# host PATH buries it.
if [ -n "${HONK_TOOLCHAIN_BIN:-}" ] && [ -x "$HONK_TOOLCHAIN_BIN/zig" ]; then
    export PATH="$HONK_TOOLCHAIN_BIN:$PATH"
fi

for tool in cargo rustup zig readelf; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found in PATH: $tool"
done
zig_bin="$(command -v zig)"
# Pin the zig cargo-zigbuild must drive instead of whatever `zig` resolves to
# inside the cargo process.
export CARGO_ZIGBUILD_ZIG_PATH="$zig_bin"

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
    [ "$docker_ok" = 1 ] || echo "build_honk_core: note: docker unavailable, so ci/build-musl.sh cannot run here"

    command -v cargo-zigbuild >/dev/null 2>&1 \
        || die "cargo-zigbuild not found in PATH (run prepare_honk.sh first)"
    echo "build_honk_core: cargo-zigbuild $("$(command -v cargo-zigbuild)" --version 2>/dev/null || echo '?'), zig $("$zig_bin" version)"

    target_key="$(printf '%s' "$rust_target" | tr 'a-z-' 'A-Z_')"

    # bindgen loads libclang at runtime; point it at the host library when the
    # distro keeps it outside clang-sys's built-in search paths.
    if [ -z "${LIBCLANG_PATH:-}" ]; then
        for d in /usr/lib/llvm-*/lib /usr/lib/x86_64-linux-gnu /usr/lib/aarch64-linux-gnu; do
            if compgen -G "$d/libclang*.so*" >/dev/null; then
                export LIBCLANG_PATH="$d"
                break
            fi
        done
    fi

    work_dir="$(mktemp -d)"
    trap 'rm -rf "$work_dir"' EXIT

    # boring-sys configures its vendored BoringSSL with cmake, and boringssl
    # enables its bundled benchmark when BUILD_TESTING is on. benchmark probes
    # std::regex with try_run (compile *and execute*), which cannot work while
    # cross-compiling, so configure dies with
    #   Failed to determine the source files for the regular expression backend
    # Force the answer for every cmake project in the tree (CMAKE_PROJECT_INCLUDE
    # runs after each project() call), and keep /bin/true as the emulator so any
    # remaining try_run still succeeds.
    export REAL_CMAKE="${CMAKE:-$(command -v cmake)}"
    export FORCE_CMAKE="$work_dir/force.cmake"
    cat > "$FORCE_CMAKE" <<'EOF'
set(BUILD_TESTING OFF CACHE BOOL "forced by openwrt honk build" FORCE)
set(BENCHMARK_ENABLE_TESTING OFF CACHE BOOL "forced" FORCE)
set(HAVE_STD_REGEX 1 CACHE INTERNAL "forced" FORCE)
set(HAVE_STD_REGEX_RUN 1 CACHE INTERNAL "forced" FORCE)
EOF
    cat > "$work_dir/cmake" <<'EOF'
#!/bin/sh
# cmake-rs runs the same executable for configure and for `cmake --build`;
# the -D overrides are only valid for configure, so let everything else
# through untouched or the build step fails on an unknown argument.
for a in "$@"; do
    case "$a" in
        --build|--install|-E|--version|--help|--system-information)
            exec "$REAL_CMAKE" "$@"
            ;;
    esac
done
exec "$REAL_CMAKE" \
    -DCMAKE_PROJECT_INCLUDE="$FORCE_CMAKE" \
    -DBUILD_TESTING=OFF \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_CROSSCOMPILING_EMULATOR=/bin/true \
    -DHAVE_STD_REGEX=1 -DHAVE_STD_REGEX_RUN=1 \
    -DRUN_HAVE_STD_REGEX=0 \
    -DBENCHMARK_ENABLE_TESTING=OFF "$@"
EOF
    chmod +x "$work_dir/cmake"

    # boring-sys builds the BoringSSL source it vendors inside its cargo git
    # checkout, so the checkout has to exist before it can be patched.
    cargo "+$STABLE_CHANNEL" fetch --target "$rust_target" >/dev/null 2>&1 || true
    bssl_seen=0
    bssl_patched=0
    for co in "$HOME"/.cargo/git/checkouts/boring-sys-*/*; do
        [ -d "$co" ] || continue
        bssl="$co/deps/boringssl"
        if [ ! -f "$bssl/CMakeLists.txt" ]; then
            git -C "$co" submodule update --init --recursive deps/boringssl >/dev/null 2>&1 || true
        fi
        [ -f "$bssl/CMakeLists.txt" ] || continue
        bssl_seen=$((bssl_seen + 1))
        grep -q "openwrt-honk: BUILD_TESTING" "$bssl/CMakeLists.txt" && continue
        # Insert after cmake_minimum_required()/project(): the cache entry has
        # to exist before boringssl's own BUILD_TESTING option() call, but no
        # command may precede cmake_minimum_required().
        if awk '
            { print }
            !done && /^[ \t]*(cmake_minimum_required|project)[ \t]*\(/ {
                print "# openwrt-honk: BUILD_TESTING dropped (cross build cannot run try_run probes)"
                print "set(BUILD_TESTING OFF CACHE BOOL \"forced by openwrt honk\" FORCE)"
                done = 1
            }
            END { exit(done ? 0 : 1) }
        ' "$bssl/CMakeLists.txt" > "$bssl/CMakeLists.txt.openwrt-honk"; then
            mv "$bssl/CMakeLists.txt.openwrt-honk" "$bssl/CMakeLists.txt"
            bssl_patched=$((bssl_patched + 1))
        else
            rm -f "$bssl/CMakeLists.txt.openwrt-honk"
        fi
    done
    echo "build_honk_core: boringssl sources seen=$bssl_seen, newly patched=$bssl_patched"

    # bindgen (used by boring-sys) needs the target C library headers;
    # cargo-zigbuild derives them from `zig cc -v` and appends them to
    # BINDGEN_EXTRA_CLANG_ARGS_<target> itself, so nothing to do here.
    unset GITHUB_REF

    # Only two knobs are ours: the cmake wrapper and the static-libc flag.
    # Everything else (CARGO_TARGET_*_LINKER, CC_/CXX_/AR_, the cmake toolchain
    # file, and filtering of the host-libc flags rustc would otherwise hand to
    # the linker) is cargo-zigbuild's job.
    build_env=(
        "CMAKE_${rust_target}=${work_dir}/cmake"
        "CARGO_TARGET_${target_key}_RUSTFLAGS=-C target-feature=+crt-static"
    )

    # Keep cargo output both on the console and in a file so a failure is
    # always visible in the CI log even when the output gets interleaved away.
    honk_build_log="$src_dir/target/honk-cargo-build.log"
    mkdir -p "$(dirname "$honk_build_log")"
    set +e
    (
        cd "$src_dir"
        env "${build_env[@]}" \
            cargo "+$STABLE_CHANNEL" zigbuild --release \
                -p honk-core \
                --no-default-features \
                --features "$FEATURES" \
                --target "$rust_target"
    ) 2>&1 | tee "$honk_build_log"
    honk_rc="${PIPESTATUS[0]}"
    set -e
    if [ "$honk_rc" -ne 0 ]; then
        echo "build_honk_core: cargo zigbuild FAILED (rc=$honk_rc)" >&2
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
# Guard against the original failure mode: a host-arch binary produced by
# linking with the host's cc instead of the target toolchain.
machine="$(readelf -h "$built" | sed -n 's/^[[:space:]]*Machine:[[:space:]]*//p' | head -n 1)"
case "$rust_target:$machine" in
    aarch64-unknown-linux-musl:AArch64) ;;
    x86_64-unknown-linux-musl:"Advanced Micro Devices X86-64") ;;
    *) die "wrong architecture: $built is '$machine', expected $rust_target" ;;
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
