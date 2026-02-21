#!/usr/bin/env bash
# generate-swift-sdk.sh
#
# Generates a Swift SDK artifact bundle from a Yocto/OpenEmbedded SDK.
# Run this after installing the Yocto SDK on macOS.
#
# Usage:
#   ./generate-swift-sdk.sh [OPTIONS] <yocto-env-setup-script>
#
# Arguments:
#   <yocto-env-setup-script>  Path to the Yocto SDK environment-setup script
#                              (e.g. /Volumes/my-sdk/environment-setup-armv8a-oe-linux)
#
# Options:
#   --swift-version VERSION  Swift version (default: auto-detected from sysroot)
#   --sdk-name NAME          SDK artifact name (default: VERSION-yocto-ARCH)
#   --target-arch ARCH       Target CPU architecture (default: aarch64)
#   --target-triple TRIPLE   Full target triple (default: ARCH-unknown-linux-gnu)
#   --output-dir DIR         Output directory for the bundle (default: current dir)
#   --install                Install the SDK via 'swift sdk install' after creation
#   --toolchain-pkg PATH     Use a local macOS Swift toolchain pkg/tar.gz file
#   -v, --verbose            Verbose output
#
# Example:
#   ./generate-swift-sdk.sh --install \
#     /Volumes/oecore-meta-swift/environment-setup-armv8a-oe-linux

set -euo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
SWIFT_VERSION=""
SDK_NAME=""
TARGET_ARCH="aarch64"
TARGET_TRIPLE=""
OUTPUT_DIR="$(pwd)"
DO_INSTALL=false
TOOLCHAIN_PKG=""
VERBOSE=false
ENV_SETUP_SCRIPT=""

# ── Helpers ──────────────────────────────────────────────────────────────────
die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }
verbose() { $VERBOSE && echo "    $*" || true; }

usage() {
    sed -n '2,/^$/p' "$0" | grep -v '^$'
    exit 0
}

# ── Argument parsing ─────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --swift-version) SWIFT_VERSION="$2"; shift 2 ;;
        --sdk-name)      SDK_NAME="$2"; shift 2 ;;
        --target-arch)   TARGET_ARCH="$2"; shift 2 ;;
        --target-triple) TARGET_TRIPLE="$2"; shift 2 ;;
        --output-dir)    OUTPUT_DIR="$2"; shift 2 ;;
        --install)       DO_INSTALL=true; shift ;;
        --toolchain-pkg) TOOLCHAIN_PKG="$2"; shift 2 ;;
        -v|--verbose)    VERBOSE=true; shift ;;
        -h|--help)       usage ;;
        -*)              die "Unknown option: $1" ;;
        *)               ENV_SETUP_SCRIPT="$1"; shift ;;
    esac
done

[[ -n "$ENV_SETUP_SCRIPT" ]] || die "Missing argument: <yocto-env-setup-script>\nRun with --help for usage."
[[ -f "$ENV_SETUP_SCRIPT" ]] || die "File not found: $ENV_SETUP_SCRIPT"

# ── Parse the Yocto environment-setup script ─────────────────────────────────
info "Parsing Yocto environment: $ENV_SETUP_SCRIPT"

# Extract SDKTARGETSYSROOT from the env-setup script without sourcing it
# (sourcing would pollute our environment with cross-compilation settings)
SYSROOT=""
while IFS= read -r line; do
    if [[ "$line" =~ ^export\ SDKTARGETSYSROOT=(.+)$ ]]; then
        SYSROOT="${BASH_REMATCH[1]}"
        # Strip surrounding quotes if present
        SYSROOT="${SYSROOT%\"}"
        SYSROOT="${SYSROOT#\"}"
        break
    fi
done < "$ENV_SETUP_SCRIPT"

[[ -n "$SYSROOT" ]] || die "Could not extract SDKTARGETSYSROOT from: $ENV_SETUP_SCRIPT"
[[ -d "$SYSROOT" ]] || die "Target sysroot directory not found: $SYSROOT"
verbose "Target sysroot: $SYSROOT"

# ── Auto-detect Swift version ────────────────────────────────────────────────
if [[ -z "$SWIFT_VERSION" ]]; then
    info "Auto-detecting Swift version from sysroot..."
    SWIFT_CORE_LIB="$SYSROOT/usr/lib/swift/linux/libswiftCore.so"
    [[ -f "$SWIFT_CORE_LIB" ]] || die "libswiftCore.so not found at: $SWIFT_CORE_LIB"

    # The build path embedded in the binary has the format:
    #   /path/work/<triple>/swift-stdlib/<version>+git/swift/...
    SWIFT_VERSION=$(strings "$SWIFT_CORE_LIB" 2>/dev/null \
        | grep -Eo 'swift-stdlib/[0-9]+\.[0-9]+\.[0-9]+' \
        | head -1 \
        | sed 's|swift-stdlib/||')

    [[ -n "$SWIFT_VERSION" ]] || die \
        "Could not auto-detect Swift version from $SWIFT_CORE_LIB." \
        $'\nPass --swift-version VERSION explicitly.'
    info "Detected Swift version: $SWIFT_VERSION"
fi

SWIFT_TAG="swift-${SWIFT_VERSION}-RELEASE"

# ── Derive SDK name and target triple ────────────────────────────────────────
[[ -n "$TARGET_TRIPLE" ]] || TARGET_TRIPLE="${TARGET_ARCH}-unknown-linux-gnu"
[[ -n "$SDK_NAME" ]]      || SDK_NAME="${SWIFT_VERSION}-yocto-${TARGET_ARCH}"

BUNDLE_NAME="${SDK_NAME}.artifactbundle"
BUNDLE_DIR="${OUTPUT_DIR}/${BUNDLE_NAME}"
VARIANT_DIR="${BUNDLE_DIR}/${SDK_NAME}/${TARGET_TRIPLE}"

# ── Find GCC runtime directory ────────────────────────────────────────────────
# Searches up to 3 levels deep under $SYSROOT/usr/lib for crtbeginS.o
find_gcc_runtime_dir() {
    local usr_lib="$SYSROOT/usr/lib"
    local result=""
    # Level 1: usr/lib/<dir>/crtbeginS.o  (unlikely but check)
    # Level 2: usr/lib/<dir>/<version>/crtbeginS.o  (Yocto pattern)
    # Level 3: usr/lib/gcc/<triple>/<version>/crtbeginS.o  (standard pattern)
    while IFS= read -r -d '' f; do
        result="$(dirname "$f")"
        break
    done < <(find "$usr_lib" -maxdepth 3 -name "crtbeginS.o" -print0 2>/dev/null)
    echo "$result"
}

GCC_RUNTIME_DIR=$(find_gcc_runtime_dir)
if [[ -n "$GCC_RUNTIME_DIR" ]]; then
    info "GCC runtime directory: $GCC_RUNTIME_DIR"
else
    echo "WARNING: Could not find crtbeginS.o in $SYSROOT/usr/lib" >&2
    echo "         Linker flags for GCC runtime will not be added." >&2
fi

# ── Determine macOS Swift toolchain download URL ──────────────────────────────
HOST_ARCH=$(uname -m)
case "$HOST_ARCH" in
    x86_64)  SWIFT_OSX_FILE="${SWIFT_TAG}-osx.pkg" ;;
    arm64)   SWIFT_OSX_FILE="${SWIFT_TAG}-osx.pkg" ;;
    *)       die "Unsupported host architecture: $HOST_ARCH" ;;
esac

SWIFT_DOWNLOAD_URL="https://download.swift.org/swift-${SWIFT_VERSION}-release/xcode/${SWIFT_TAG}/${SWIFT_OSX_FILE}"

# ── Create bundle directory structure ─────────────────────────────────────────
info "Creating SDK bundle: $BUNDLE_DIR"
if [[ -d "$BUNDLE_DIR" ]]; then
    echo "WARNING: Bundle directory already exists, removing: $BUNDLE_DIR" >&2
    rm -rf "$BUNDLE_DIR"
fi
mkdir -p "$VARIANT_DIR"

# ── Download macOS Swift toolchain ────────────────────────────────────────────
TOOLCHAIN_DIR="$VARIANT_DIR/swift.xctoolchain"
mkdir -p "$TOOLCHAIN_DIR"

if [[ -n "$TOOLCHAIN_PKG" ]]; then
    info "Using local toolchain package: $TOOLCHAIN_PKG"
    [[ -f "$TOOLCHAIN_PKG" ]] || die "Toolchain package not found: $TOOLCHAIN_PKG"
    PKG_PATH="$TOOLCHAIN_PKG"
else
    PKG_PATH="/tmp/${SWIFT_OSX_FILE}"
    if [[ -f "$PKG_PATH" ]]; then
        info "Using cached toolchain package: $PKG_PATH"
    else
        info "Downloading macOS Swift toolchain..."
        info "  URL: $SWIFT_DOWNLOAD_URL"
        curl -L --progress-bar -o "$PKG_PATH" "$SWIFT_DOWNLOAD_URL" \
            || die "Download failed: $SWIFT_DOWNLOAD_URL"
    fi
fi

# ── Unpack macOS Swift toolchain ──────────────────────────────────────────────
info "Unpacking Swift toolchain into $TOOLCHAIN_DIR ..."
if [[ "$PKG_PATH" == *.tar.gz ]]; then
    tar -xzf "$PKG_PATH" -C "$TOOLCHAIN_DIR" \
        --strip-components=1 \
        --exclude "usr/lib/swift/appletvos" \
        --exclude "usr/lib/swift/appletvsimulator" \
        --exclude "usr/lib/swift/embedded" \
        --exclude "usr/lib/swift/iphoneos" \
        --exclude "usr/lib/swift/iphonesimulator" \
        --exclude "usr/lib/swift/watchos" \
        --exclude "usr/lib/swift/watchsimulator" \
        --exclude "usr/lib/swift/xros" \
        --exclude "usr/lib/swift/xrsimulator" \
        --exclude "usr/lib/swift_static/appletvos" \
        --exclude "usr/lib/swift_static/embedded" \
        --exclude "usr/lib/swift_static/iphoneos" \
        --exclude "usr/lib/swift_static/watchos" \
        --exclude "usr/bin/clangd" \
        --exclude "usr/bin/docc" \
        --exclude "usr/bin/dsymutil" \
        --exclude "usr/bin/sourcekit-lsp" \
        --exclude "usr/bin/swift-format" \
        --exclude "usr/bin/swift-package" \
        --exclude "usr/bin/swift-package-collection"
else
    # macOS .pkg file: extract Payload cpio archive
    # The .pkg is an outer xar archive containing inner .pkg directories
    # Each inner .pkg has a Payload file (gzipped cpio)
    info "Extracting macOS .pkg file..."
    TMPDIR_PKG=$(mktemp -d)
    trap 'rm -rf "$TMPDIR_PKG"' EXIT

    # Outer xar → inner pkgs (use tar for the xar outer format on macOS)
    tar -xf "$PKG_PATH" -C "$TMPDIR_PKG" 2>/dev/null || true

    # Find all Payload files and extract them
    PAYLOAD_COUNT=0
    while IFS= read -r payload; do
        verbose "Extracting payload: $payload"
        (cd "$TOOLCHAIN_DIR" && gunzip -c "$payload" | cpio -i --quiet 2>/dev/null) || true
        PAYLOAD_COUNT=$((PAYLOAD_COUNT + 1))
    done < <(find "$TMPDIR_PKG" -name "Payload" 2>/dev/null)

    [[ $PAYLOAD_COUNT -gt 0 ]] || die "No Payload files found in pkg: $PKG_PATH"

    # Clean up apple-only platforms
    for platform in appletvos appletvsimulator embedded iphoneos iphonesimulator \
                    watchos watchsimulator xros xrsimulator; do
        rm -rf "$TOOLCHAIN_DIR/usr/lib/swift/$platform"
        rm -rf "$TOOLCHAIN_DIR/usr/lib/swift_static/$platform"
    done
    # Clean up unused binaries
    for binary in clangd docc dsymutil sourcekit-lsp swift-format \
                  swift-package swift-package-collection; do
        rm -f "$TOOLCHAIN_DIR/usr/bin/$binary"
    done

    trap - EXIT
    rm -rf "$TMPDIR_PKG"
fi

# Verify key binaries exist
[[ -f "$TOOLCHAIN_DIR/usr/bin/swiftc" ]] || \
    [[ -L "$TOOLCHAIN_DIR/usr/bin/swiftc" ]] || \
    die "Toolchain extraction failed: swiftc not found in $TOOLCHAIN_DIR/usr/bin/"
verbose "Toolchain extraction complete"

# ── Create custom.sdk symlink ─────────────────────────────────────────────────
info "Creating sysroot symlink: custom.sdk → $SYSROOT"
ln -sf "$SYSROOT" "$VARIANT_DIR/custom.sdk"

# ── Create swift-resources/ directory ────────────────────────────────────────
# SwiftC derives the clang resource dir (for built-in headers like stdbool.h)
# as <swiftResourcesPath>/clang/. The Yocto sysroot has usr/lib/swift/linux/
# but no clang/ subdir. We merge them here:
#   swift-resources/clang  → toolchain's clang resource dir (has stdbool.h etc.)
#   swift-resources/*      → Yocto sysroot's usr/lib/swift/* (has linux/ stdlib)
info "Creating swift-resources/ overlay..."
SWIFT_RESOURCES_DIR="$VARIANT_DIR/swift-resources"
mkdir -p "$SWIFT_RESOURCES_DIR"

# Symlink to the toolchain's clang resource dir using a relative path so the
# bundle stays relocatable after 'swift sdk install' copies it.
# The toolchain's usr/lib/swift/clang is itself a symlink (e.g. → ../clang/17),
# so pointing here via a relative path works transitively.
TOOLCHAIN_SWIFT_CLANG="$TOOLCHAIN_DIR/usr/lib/swift/clang"
if [[ -d "$TOOLCHAIN_SWIFT_CLANG" ]] || [[ -L "$TOOLCHAIN_SWIFT_CLANG" ]]; then
    verbose "Clang resource dir: swift.xctoolchain/usr/lib/swift/clang"
    # Relative from swift-resources/ to swift.xctoolchain/usr/lib/swift/clang
    ln -sf "../swift.xctoolchain/usr/lib/swift/clang" "$SWIFT_RESOURCES_DIR/clang"
else
    echo "WARNING: Clang resource dir not found at $TOOLCHAIN_SWIFT_CLANG" >&2
    echo "         C module compilation (stdbool.h etc.) may fail." >&2
fi

# Symlink each subdirectory from the Yocto sysroot's usr/lib/swift/
SYSROOT_SWIFT_DIR="$SYSROOT/usr/lib/swift"
if [[ -d "$SYSROOT_SWIFT_DIR" ]]; then
    for entry in "$SYSROOT_SWIFT_DIR"/*/; do
        [[ -e "$entry" ]] || continue
        dirname=$(basename "$entry")
        [[ "$dirname" == "clang" ]] && continue  # already handled above
        # Use relative symlink so bundle is relocatable for these
        ln -sf "../custom.sdk/usr/lib/swift/$dirname" "$SWIFT_RESOURCES_DIR/$dirname"
        verbose "swift-resources/$dirname → ../custom.sdk/usr/lib/swift/$dirname"
    done
else
    echo "WARNING: Yocto sysroot has no usr/lib/swift directory." >&2
fi

# ── Build swiftCompiler extra CLI options ─────────────────────────────────────
# Always include: runtime search path + use lld
SWIFT_EXTRA_OPTIONS='["-Xlinker", "-R/usr/lib/swift/linux/", "-use-ld=lld"'

# Add GCC runtime flags if we found the directory
if [[ -n "$GCC_RUNTIME_DIR" ]]; then
    SWIFT_EXTRA_OPTIONS+=$(printf ', "-Xclang-linker", "-B", "-Xclang-linker", "%s", "-Xlinker", "-L%s"' \
        "$GCC_RUNTIME_DIR" "$GCC_RUNTIME_DIR")
fi
SWIFT_EXTRA_OPTIONS+=']'

# ── Write info.json ───────────────────────────────────────────────────────────
info "Writing info.json..."
python3 -c "
import json, sys

data = {
    'schemaVersion': '1.0',
    'artifacts': {
        '${SDK_NAME}': {
            'version': '0.0.1',
            'type': 'swiftSDK',
            'variants': [
                {
                    'path': '${SDK_NAME}/${TARGET_TRIPLE}',
                    'supportedTriples': ['arm64-apple-macos', 'x86_64-apple-macos']
                }
            ]
        }
    }
}
print(json.dumps(data, indent=2))
" > "$BUNDLE_DIR/info.json"

# ── Write swift-sdk.json ──────────────────────────────────────────────────────
info "Writing swift-sdk.json..."
python3 -c "
import json

data = {
    'schemaVersion': '4.0',
    'targetTriples': {
        '${TARGET_TRIPLE}': {
            'sdkRootPath': 'custom.sdk',
            'swiftResourcesPath': 'swift-resources',
            'swiftStaticResourcesPath': 'custom.sdk/usr/lib/swift_static',
            'toolsetPaths': ['toolset.json']
        }
    }
}
print(json.dumps(data, indent=2))
" > "$VARIANT_DIR/swift-sdk.json"

# ── Write toolset.json ────────────────────────────────────────────────────────
info "Writing toolset.json..."
python3 -c "
import json

extra_opts = ${SWIFT_EXTRA_OPTIONS}

data = {
    'schemaVersion': '1.0',
    'rootPath': 'swift.xctoolchain/usr/bin',
    'swiftCompiler': {
        'extraCLIOptions': extra_opts
    },
    'cxxCompiler': {
        'extraCLIOptions': ['-lstdc++']
    },
    'librarian': {
        'path': 'llvm-ar'
    },
    'linker': {
        'path': 'ld.lld'
    }
}
print(json.dumps(data, indent=2))
" > "$VARIANT_DIR/toolset.json"

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
info "SDK bundle created successfully:"
echo "    Bundle:   $BUNDLE_DIR"
echo "    SDK name: $SDK_NAME"
echo "    Target:   $TARGET_TRIPLE"
echo "    Swift:    $SWIFT_VERSION"
echo ""

# ── Install ───────────────────────────────────────────────────────────────────
if $DO_INSTALL; then
    info "Installing SDK..."
    swift sdk install "$BUNDLE_DIR"
    echo ""
    info "SDK installed. Use with:"
    echo "    swift build --swift-sdk $SDK_NAME"
else
    info "To install the SDK, run:"
    echo "    swift sdk install $BUNDLE_DIR"
    echo ""
    info "Or re-run with --install flag."
fi
