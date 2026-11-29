#!/usr/bin/env bash
# Provision the honk build toolchain (zig / cmake / bpf-linker / doona)
# into staging_dir/host/honk-toolchain/bin, so stage_dir caching survives between
# runs. Executed by wrt_core/recipes/honk/recipe.json at pre_defconfig, before
# make defconfig, i.e. before package/honk is ever compiled.
#
# Pins come from two places, both authoritative:
#   * the honk commit  -> PKG_SOURCE_VERSION in package/honk/Makefile
#   * bpf-linker pin   -> <upstream>/.github/ci/pins.env at that commit
set -euo pipefail

: "${BUILD_DIR:?BUILD_DIR is required}"

die() { echo "honk: $*" >&2; exit 1; }

PKG_DIR="$BUILD_DIR/package/honk"
MAKEFILE="$PKG_DIR/Makefile"
[ -f "$MAKEFILE" ] || die "package Makefile missing: $MAKEFILE (recipe files action must run first)"
[ -x "$PKG_DIR/build_honk_core.sh" ] || die "build_honk_core.sh missing or not executable in $PKG_DIR"

TOOLCHAIN_ROOT="$BUILD_DIR/staging_dir/host/honk-toolchain"
TOOL_BIN="$TOOLCHAIN_ROOT/bin"
mkdir -p "$TOOL_BIN"

for cmd in awk curl sed sha256sum tar file; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing host command: $cmd"
done

# ---------------------------------------------------------------- pins
HONK_SRC_URL=$(sed -n 's/^[[:space:]]*PKG_SOURCE_URL:=//p' "$MAKEFILE" | head -n 1)
HONK_SRC_VERSION=$(sed -n 's/^[[:space:]]*PKG_SOURCE_VERSION:=//p' "$MAKEFILE" | head -n 1)
[ -n "$HONK_SRC_URL" ] && [ -n "$HONK_SRC_VERSION" ] \
    || die "PKG_SOURCE_URL / PKG_SOURCE_VERSION missing in $MAKEFILE"

REPO_PATH="${HONK_SRC_URL#https://github.com/}"
REPO_PATH="${REPO_PATH%.git}"
PINS_FILE="$TOOLCHAIN_ROOT/pins.env"
if [ ! -s "$PINS_FILE" ]; then
    curl -fsSL --retry 3 \
        "https://raw.githubusercontent.com/${REPO_PATH}/${HONK_SRC_VERSION}/.github/ci/pins.env" \
        -o "$PINS_FILE" || die "failed to fetch upstream pins.env for ${HONK_SRC_VERSION}"
fi
BPF_LINKER_VERSION=$(sed -n 's/^BPF_LINKER_VERSION=//p' "$PINS_FILE" | head -n 1)
BPF_LINKER_SHA256=$(sed -n 's/^BPF_LINKER_SHA256=//p' "$PINS_FILE" | head -n 1)
[ -n "$BPF_LINKER_VERSION" ] && [ -n "$BPF_LINKER_SHA256" ] \
    || die "BPF_LINKER_VERSION / BPF_LINKER_SHA256 missing in $PINS_FILE"

# native-ui embeds the official doona + doona-lite dashboard, pinned in the
# same pins.env (DOONA_VERSION / DOONA_SHA256 / DOONA_LITE_SHA256).
DOONA_VERSION=$(sed -n 's/^DOONA_VERSION=//p' "$PINS_FILE" | head -n 1)
DOONA_SHA256=$(sed -n 's/^DOONA_SHA256=//p' "$PINS_FILE" | head -n 1)
DOONA_LITE_SHA256=$(sed -n 's/^DOONA_LITE_SHA256=//p' "$PINS_FILE" | head -n 1)
[ -n "$DOONA_VERSION" ] && [ -n "$DOONA_SHA256" ] && [ -n "$DOONA_LITE_SHA256" ] \
    || die "DOONA_* pins missing in $PINS_FILE"

printf 'honk: upstream %s @ %s, bpf-linker %s\n' \
    "$HONK_SRC_URL" "$HONK_SRC_VERSION" "$BPF_LINKER_VERSION"

# ---------------------------------------------------------------- zig
# Upstream tracks Zig master ("latest"); released versions live under
# /download/<ver>/ while nightlies live under /builds/. Resolve through the
# official index so we always fetch a URL that exists.
# Override with HONK_ZIG_VERSION=<ver> when a fixed toolchain is needed.
ZIG_VERSION="${HONK_ZIG_VERSION:-latest}"

case "$ZIG_VERSION" in
    latest)
        ZIG_INDEX="$TOOLCHAIN_ROOT/zig-index.json"
        curl -fsSL --retry 3 "https://ziglang.org/download/index.json" -o "$ZIG_INDEX" \
            || die "failed to fetch the Zig download index"
        ZIG_INSTALL_VERSION="$(awk '
            /^[[:space:]]*"master"[[:space:]]*:[[:space:]]*\{/ { inb = 1 }
            inb && /^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"/ {
                line = $0
                sub(/.*"version"[[:space:]]*:[[:space:]]*"/, "", line)
                sub(/".*/, "", line)
                print line
                exit
            }' "$ZIG_INDEX")"
        [ -n "$ZIG_INSTALL_VERSION" ] || die "cannot resolve the Zig master version from the index"
        ZIG_TARBALL="$(awk '
            /^[[:space:]]*"x86_64-linux"[[:space:]]*:[[:space:]]*\{/ { inb = 1; next }
            inb && /"tarball"[[:space:]]*:/ {
                line = $0
                sub(/.*"tarball"[[:space:]]*:[[:space:]]*"/, "", line)
                sub(/".*/, "", line)
                print line
                exit
            }' "$ZIG_INDEX")"
        ZIG_SHA256="$(awk '
            /^[[:space:]]*"x86_64-linux"[[:space:]]*:[[:space:]]*\{/ { inb = 1; next }
            inb && /"shasum"[[:space:]]*:/ {
                line = $0
                sub(/.*"shasum"[[:space:]]*:[[:space:]]*"/, "", line)
                sub(/".*/, "", line)
                print line
                exit
            }' "$ZIG_INDEX")"
        [ -n "$ZIG_TARBALL" ] || die "cannot resolve the Zig master x86_64-linux tarball"
        ;;
    *-dev.*)
        ZIG_INSTALL_VERSION="$ZIG_VERSION"
        ZIG_TARBALL="https://ziglang.org/builds/zig-x86_64-linux-${ZIG_VERSION}.tar.xz"
        ZIG_SHA256=""
        ;;
    *)
        ZIG_INSTALL_VERSION="$ZIG_VERSION"
        ZIG_TARBALL="https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz"
        ZIG_SHA256=""
        ;;
esac

if [ ! -x "$TOOL_BIN/zig" ] || [ "$("$TOOL_BIN/zig" version 2>/dev/null || true)" != "$ZIG_INSTALL_VERSION" ]; then
    ZIG_ARCHIVE="$TOOLCHAIN_ROOT/zig-${ZIG_INSTALL_VERSION}-x86_64-linux.tar.xz"
    echo "honk: fetching zig ${ZIG_INSTALL_VERSION}"
    curl -fsSL --retry 3 "$ZIG_TARBALL" -o "$ZIG_ARCHIVE" \
        || die "failed to download zig ${ZIG_INSTALL_VERSION} from $ZIG_TARBALL"
    if [ -n "$ZIG_SHA256" ]; then
        echo "$ZIG_SHA256  $ZIG_ARCHIVE" | sha256sum -c - >/dev/null || die "zig checksum mismatch"
    fi
    ZIG_DIR="$TOOLCHAIN_ROOT/zig-${ZIG_INSTALL_VERSION}"
    rm -rf "$ZIG_DIR"
    mkdir -p "$ZIG_DIR"
    tar -xJf "$ZIG_ARCHIVE" -C "$ZIG_DIR" --strip-components=1
    ln -sfn "$ZIG_DIR/zig" "$TOOL_BIN/zig"
fi
[ "$("$TOOL_BIN/zig" version)" = "$ZIG_INSTALL_VERSION" ] \
    || die "zig $ZIG_INSTALL_VERSION is not available from $TOOL_BIN"

# ---------------------------------------------------------------- cmake
# boring-sys needs CMake >= 3.22, newer than some build hosts ship.
CMAKE_VERSION=3.31.8
CMAKE_SHA256=630615d8e98ac33eba7fbe472626dff5c899c85af3c024585ae109166a6909d0
CMAKE_DIR="$TOOLCHAIN_ROOT/cmake-$CMAKE_VERSION-linux-x86_64"
if [ ! -x "$TOOL_BIN/cmake" ] || \
   [ "$("$TOOL_BIN/cmake" --version 2>/dev/null | awk 'NR == 1 { print $3 }')" != "$CMAKE_VERSION" ]; then
    CMAKE_ARCHIVE="$TOOLCHAIN_ROOT/cmake-$CMAKE_VERSION-linux-x86_64.tar.gz"
    curl -fsSL --retry 3 \
        "https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/cmake-${CMAKE_VERSION}-linux-x86_64.tar.gz" \
        -o "$CMAKE_ARCHIVE" || die "failed to download cmake $CMAKE_VERSION"
    echo "$CMAKE_SHA256  $CMAKE_ARCHIVE" | sha256sum -c - >/dev/null || die "cmake checksum mismatch"
    rm -rf "$CMAKE_DIR"
    mkdir -p "$CMAKE_DIR"
    tar -xzf "$CMAKE_ARCHIVE" -C "$CMAKE_DIR" --strip-components=1
    ln -sfn "$CMAKE_DIR/bin/cmake" "$TOOL_BIN/cmake"
fi

# ---------------------------------------------------------------- bpf-linker
if [ ! -x "$TOOL_BIN/bpf-linker" ] || \
   [ ! -f "$TOOL_BIN/.bpf-linker-$BPF_LINKER_VERSION" ]; then
    BPF_ARCHIVE="$TOOLCHAIN_ROOT/bpf-linker-$BPF_LINKER_VERSION.tar.zst"
    curl -fsSL --retry 3 \
        "https://github.com/aya-rs/bpf-linker/releases/download/v${BPF_LINKER_VERSION}/bpf-linker-x86_64-unknown-linux-musl.tar.zst" \
        -o "$BPF_ARCHIVE" || die "failed to download bpf-linker $BPF_LINKER_VERSION"
    echo "$BPF_LINKER_SHA256  $BPF_ARCHIVE" | sha256sum -c - >/dev/null || die "bpf-linker checksum mismatch"
    rm -f "$TOOL_BIN/bpf-linker"
    zstd -dc "$BPF_ARCHIVE" | tar -xf - -C "$TOOL_BIN"
    [ -x "$TOOL_BIN/bpf-linker" ] || die "bpf-linker archive did not contain an executable"
    touch "$TOOL_BIN/.bpf-linker-$BPF_LINKER_VERSION"
fi

# ---------------------------------------------------------------- doona (native-ui)
# The official panel: honk's native-ui feature embeds the doona and doona-lite
# dashboard pinned by upstream. Mirrors https://github.com/daeuniverse/honk/blob/
# <pin>/ci/fetch-doona.sh (sha256 verified, fonts excluded, notices required).
DOONA_REPO="https://github.com/Zakkaus/doona"
DOONA_ROOT="$TOOLCHAIN_ROOT/doona"
DOONA_DIR="$DOONA_ROOT/doona-$DOONA_VERSION"
DOONA_PATH_FILE="$TOOLCHAIN_ROOT/doona-path"

if [ ! -f "$DOONA_DIR/index.html" ] || [ ! -f "$DOONA_DIR-lite/index.html" ]; then
    echo "honk: fetching doona $DOONA_VERSION (native-ui panel)"
    work="$(mktemp -d)"
    for edition in doona doona-lite; do
        checksum="$DOONA_SHA256"
        [ "$edition" = doona-lite ] && checksum="$DOONA_LITE_SHA256"
        curl -fsSL --retry 3 \
            "$DOONA_REPO/releases/download/v$DOONA_VERSION/$edition-$DOONA_VERSION.tar.gz" \
            -o "$work/$edition.tar.gz" || die "failed to download $edition $DOONA_VERSION"
        echo "$checksum  $work/$edition.tar.gz" | sha256sum -c - >/dev/null \
            || die "$edition $DOONA_VERSION checksum mismatch"
        mkdir -p "$work/$edition"
        tar -xzf "$work/$edition.tar.gz" -C "$work/$edition"
        # fonts ship in the separate doona-fonts package and are not embedded
        rm -rf "$work/$edition/fonts"
        for f in LICENSE NOTICE THIRD-PARTY-NOTICES.txt; do
            [ -f "$work/$edition/$f" ] || die "$edition $DOONA_VERSION archive lacks $f"
        done
    done
    mkdir -p "$DOONA_ROOT"
    rm -rf "$DOONA_DIR" "$DOONA_DIR-lite"
    mv "$work/doona" "$DOONA_DIR"
    mv "$work/doona-lite" "$DOONA_DIR-lite"
    rm -rf "$work"
fi
[ -f "$DOONA_DIR/index.html" ] || die "doona index.html missing in $DOONA_DIR"
[ -f "$DOONA_DIR-lite/index.html" ] || die "doona-lite index.html missing in $DOONA_DIR-lite"
# Drop older doona versions from the cache.
find "$DOONA_ROOT" -mindepth 1 -maxdepth 1 \
    ! -name "doona-$DOONA_VERSION" ! -name "doona-$DOONA_VERSION-lite" \
    -exec rm -rf {} + 2>/dev/null || true
printf '%s\n' "$DOONA_DIR" > "$DOONA_PATH_FILE"

# ---------------------------------------------------------------- host deps
if [ -f "${HOME:-}/.cargo/env" ]; then
    # shellcheck disable=SC1090
    . "${HOME:-}/.cargo/env"
fi
for cmd in cargo rustup; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing host command: $cmd (install Rust on the builder)"
done

missing=()
for cmd in clang pkg-config file zstd; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
# pahole generates the kernel BTF that honk's CO-RE object needs.
command -v pahole >/dev/null 2>&1 || missing+=(dwarves)
ldconfig -p 2>/dev/null | grep -q 'libclang-' || missing+=(libclang-dev)
pkg-config --exists libbpf 2>/dev/null || missing+=(libbpf-dev)
if [ "${#missing[@]}" -gt 0 ]; then
    if [ "$(id -u)" -eq 0 ]; then APT=(apt-get)
    elif command -v sudo >/dev/null 2>&1; then APT=(sudo apt-get)
    else die "missing host packages (${missing[*]}) and neither root nor sudo is available"; fi
    "${APT[@]}" update
    "${APT[@]}" install -y clang libclang-dev libbpf-dev pkg-config zstd file dwarves
fi

# Docker is only needed for the native (ci/build-musl.sh) path; the cross path
# uses zig. Both are checked at compile time, so just report what we see here.
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    echo "honk: docker available -> native builds will use upstream ci/build-musl.sh"
else
    echo "honk: docker unavailable -> honk-core will be cross-built with zig"
fi

echo "honk: toolchain ready (zig $ZIG_INSTALL_VERSION, cmake $CMAKE_VERSION, bpf-linker $BPF_LINKER_VERSION, doona $DOONA_VERSION)"
