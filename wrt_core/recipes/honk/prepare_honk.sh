#!/usr/bin/env bash
# Provision the honk build toolchain (zig / cargo-zigbuild / cmake / bpf-linker
# / doona) into staging_dir/host/honk-toolchain/bin, so stage_dir caching
# survives between runs. Executed by wrt_core/recipes/honk/recipe.json at
# pre_defconfig, before make defconfig, i.e. before package/honk is ever
# compiled.
#
# Pins come from two places, both authoritative:
#   * the honk commit  -> PKG_SOURCE_VERSION in package/honk/Makefile
#   * bpf-linker pin   -> <upstream>/.github/ci/pins.env at that commit
#
# cargo-zigbuild is what makes the aarch64 cross build work at all: it is the
# only component that wires rustc's *own* linker (not just the cc-rs/cmake
# sub-builds) to zig, so a target-arch musl binary can be linked on an x86_64
# builder.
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

for cmd in awk curl sed sha256sum tar file jq; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing host command: $cmd"
done

# ---------------------------------------------------------------- host deps
# Install these first: zstd/xz are consumed by the downloads below, and
# pahole (dwarves) generates the kernel BTF honk's CO-RE object needs.
missing=()
for cmd in clang pkg-config file zstd xz; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
command -v pahole >/dev/null 2>&1 || missing+=(dwarves)
ldconfig -p 2>/dev/null | grep -q 'libclang-' || missing+=(libclang-dev)
pkg-config --exists libbpf 2>/dev/null || missing+=(libbpf-dev)
if [ "${#missing[@]}" -gt 0 ]; then
    if [ "$(id -u)" -eq 0 ]; then APT=(apt-get)
    elif command -v sudo >/dev/null 2>&1; then APT=(sudo apt-get)
    else die "missing host packages (${missing[*]}) and neither root nor sudo is available"; fi
    "${APT[@]}" update
    "${APT[@]}" install -y clang libclang-dev libbpf-dev pkg-config zstd xz-utils file dwarves
fi

if [ -f "${HOME:-}/.cargo/env" ]; then
    # shellcheck disable=SC1090
    . "${HOME:-}/.cargo/env"
fi
for cmd in cargo rustup; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing host command: $cmd (install Rust on the builder)"
done

# ---------------------------------------------------------------- pins
HONK_SRC_URL=$(sed -n 's/^[[:space:]]*PKG_SOURCE_URL:=//p' "$MAKEFILE" | head -n 1)
HONK_SRC_VERSION=$(sed -n 's/^[[:space:]]*PKG_SOURCE_VERSION:=//p' "$MAKEFILE" | head -n 1)
[ -n "$HONK_SRC_URL" ] && [ -n "$HONK_SRC_VERSION" ] \
    || die "PKG_SOURCE_URL / PKG_SOURCE_VERSION missing in $MAKEFILE"

REPO_PATH="${HONK_SRC_URL#https://github.com/}"
REPO_PATH="${REPO_PATH%.git}"
# Keyed by commit: the staging_dir cache survives pin bumps, and a stale
# pins.env would pin the wrong bpf-linker/doona releases.
PINS_FILE="$TOOLCHAIN_ROOT/pins-$HONK_SRC_VERSION.env"
if [ ! -s "$PINS_FILE" ]; then
    curl -fsSL --retry 3 \
        "https://raw.githubusercontent.com/${REPO_PATH}/${HONK_SRC_VERSION}/.github/ci/pins.env" \
        -o "$PINS_FILE" || die "failed to fetch upstream pins.env for ${HONK_SRC_VERSION}"
fi
find "$TOOLCHAIN_ROOT" -maxdepth 1 -name 'pins-*.env' ! -name "pins-$HONK_SRC_VERSION.env" \
    -delete 2>/dev/null || true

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
# Pinned to a released zig: "master"/nightly changes every day, and a dev
# build that cargo-zigbuild has not been exercised against turns a green build
# red for no reason. Override with HONK_ZIG_VERSION=<ver> or HONK_ZIG_VERSION=master.
ZIG_VERSION="${HONK_ZIG_VERSION:-0.17.1}"

ZIG_INDEX="$TOOLCHAIN_ROOT/zig-index.json"
if [ ! -s "$ZIG_INDEX" ]; then
    curl -fsSL --retry 3 "https://ziglang.org/download/index.json" -o "$ZIG_INDEX" \
        || die "failed to fetch the Zig download index"
fi
# The index holds released versions as "<ver>": {...} and nightlies under
# "master", with the same x86_64-linux {tarball,shasum} shape in both.
ZIG_INSTALL_VERSION="$(jq -r --arg v "$ZIG_VERSION" '.[$v].version // empty' "$ZIG_INDEX")"
ZIG_TARBALL="$(jq -r --arg v "$ZIG_VERSION" '.[$v]["x86_64-linux"].tarball // empty' "$ZIG_INDEX")"
ZIG_SHA256="$(jq -r --arg v "$ZIG_VERSION" '.[$v]["x86_64-linux"].shasum // empty' "$ZIG_INDEX")"
[ -n "$ZIG_INSTALL_VERSION" ] || die "zig $ZIG_VERSION is not in the download index"
[ -n "$ZIG_TARBALL" ] || die "cannot resolve the zig $ZIG_VERSION x86_64-linux tarball"
[ -n "$ZIG_SHA256" ] || die "cannot resolve the zig $ZIG_VERSION x86_64-linux checksum"

if [ ! -x "$TOOL_BIN/zig" ] || [ "$("$TOOL_BIN/zig" version 2>/dev/null || true)" != "$ZIG_INSTALL_VERSION" ]; then
    ZIG_ARCHIVE="$TOOLCHAIN_ROOT/zig-${ZIG_INSTALL_VERSION}-x86_64-linux.tar.xz"
    echo "honk: fetching zig ${ZIG_INSTALL_VERSION}"
    curl -fsSL --retry 3 "$ZIG_TARBALL" -o "$ZIG_ARCHIVE" \
        || die "failed to download zig ${ZIG_INSTALL_VERSION} from $ZIG_TARBALL"
    echo "$ZIG_SHA256  $ZIG_ARCHIVE" | sha256sum -c - >/dev/null || die "zig checksum mismatch"
    ZIG_DIR="$TOOLCHAIN_ROOT/zig-${ZIG_INSTALL_VERSION}"
    rm -rf "$ZIG_DIR"
    mkdir -p "$ZIG_DIR"
    tar -xJf "$ZIG_ARCHIVE" -C "$ZIG_DIR" --strip-components=1
    ln -sfn "$ZIG_DIR/zig" "$TOOL_BIN/zig"
fi
[ "$("$TOOL_BIN/zig" version)" = "$ZIG_INSTALL_VERSION" ] \
    || die "zig $ZIG_INSTALL_VERSION is not available from $TOOL_BIN"

# ---------------------------------------------------------------- cargo-zigbuild
# The cross path builds honk-core for an arch the builder cannot execute.
# rustc only consults its own linker/-C env (CARGO_TARGET_<triple>_LINKER), not
# CC/CXX, so cargo-zigbuild is required to point rustc - and cc-rs and cmake -
# at zig for the target triple.
CARGO_ZIGBUILD_VERSION="${HONK_CARGO_ZIGBUILD_VERSION:-0.24.1}"
CARGO_ZIGBUILD_TRIPLE=x86_64-unknown-linux-gnu
if [ ! -x "$TOOL_BIN/cargo-zigbuild" ] \
   || [ ! -f "$TOOL_BIN/.cargo-zigbuild-$CARGO_ZIGBUILD_VERSION" ]; then
    CZ_NAME="cargo-zigbuild-$CARGO_ZIGBUILD_TRIPLE"
    CZ_ARCHIVE="$TOOLCHAIN_ROOT/$CZ_NAME.tar.xz"
    CZ_URL="https://github.com/rust-cross/cargo-zigbuild/releases/download/v${CARGO_ZIGBUILD_VERSION}/${CZ_NAME}.tar.xz"
    echo "honk: fetching cargo-zigbuild $CARGO_ZIGBUILD_VERSION"
    curl -fsSL --retry 3 "$CZ_URL" -o "$CZ_ARCHIVE" \
        || die "failed to download cargo-zigbuild $CARGO_ZIGBUILD_VERSION"
    curl -fsSL --retry 3 "$CZ_URL.sha256" -o "$CZ_ARCHIVE.sha256" \
        || die "failed to download the cargo-zigbuild checksum"
    # The published sidecar ends with a blank line, so take the digest itself
    # instead of feeding the file to sha256sum -c.
    cz_sha256="$(awk 'NR == 1 { print $1 }' "$CZ_ARCHIVE.sha256")"
    [ -n "$cz_sha256" ] || die "cannot read the cargo-zigbuild checksum"
    echo "$cz_sha256  $CZ_ARCHIVE" | sha256sum -c - >/dev/null \
        || die "cargo-zigbuild checksum mismatch"
    CZ_DIR="$TOOLCHAIN_ROOT/cargo-zigbuild-$CARGO_ZIGBUILD_VERSION"
    rm -rf "$CZ_DIR"
    mkdir -p "$CZ_DIR"
    tar -xJf "$CZ_ARCHIVE" -C "$CZ_DIR" --strip-components=1
    [ -x "$CZ_DIR/cargo-zigbuild" ] || die "cargo-zigbuild archive did not contain the binary"
    ln -sfn "$CZ_DIR/cargo-zigbuild" "$TOOL_BIN/cargo-zigbuild"
    touch "$TOOL_BIN/.cargo-zigbuild-$CARGO_ZIGBUILD_VERSION"
fi
[ -x "$TOOL_BIN/cargo-zigbuild" ] || die "cargo-zigbuild is not available from $TOOL_BIN"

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
        # Same notice check as upstream ci/fetch-doona.sh: every edition must
        # carry the notices it references, because native-ui embeds them.
        missing=()
        for f in LICENSE NOTICE THIRD-PARTY-NOTICES.txt \
            $(grep -o 'LICENSES/[A-Za-z0-9.+-]*\.txt' "$work/$edition/NOTICE" 2>/dev/null | sort -u); do
            [ -f "$work/$edition/$f" ] || missing+=("$f")
        done
        if [ "${#missing[@]}" -gt 0 ]; then
            die "$edition $DOONA_VERSION archive lacks required notices: ${missing[*]}"
        fi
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

# Docker is only needed for the native (ci/build-musl.sh) path; the cross path
# uses zig. Both are checked at compile time, so just report what we see here.
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    echo "honk: docker available -> native builds will use upstream ci/build-musl.sh"
else
    echo "honk: docker unavailable -> honk-core will be cross-built with zig"
fi

echo "honk: toolchain ready (zig $ZIG_INSTALL_VERSION, cargo-zigbuild $CARGO_ZIGBUILD_VERSION, cmake $CMAKE_VERSION, bpf-linker $BPF_LINKER_VERSION, doona $DOONA_VERSION)"
