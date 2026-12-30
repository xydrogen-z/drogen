#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Drogen one-line installer for Linux x64 and macOS arm64.
#
# Environment overrides:
#   DROGEN_VERSION       Release tag to install (default: latest)
#   DROGEN_INSTALL_DIR   Install prefix (default: $HOME/.local)
#
# Usage: curl -fsSL .../scripts/install.sh | sh
#        sh scripts/install.sh --version v0.2.0 --prefix "$HOME/.local"

set -eu

VERSION="${DROGEN_VERSION:-latest}"
PREFIX="${DROGEN_INSTALL_DIR:-$HOME/.local}"

usage() {
  cat <<'EOF'
Install the Drogen compiler.

Options:
  --version <tag>   Release tag to install (default: latest)
  --prefix <dir>    Install prefix (default: $HOME/.local)
  -h, --help        Show this help

Environment:
  DROGEN_VERSION       Same as --version
  DROGEN_INSTALL_DIR   Same as --prefix
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      if [ "$#" -lt 2 ]; then
        echo "error: --version requires a value" >&2
        exit 2
      fi
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#--version=}"
      shift
      ;;
    --prefix)
      if [ "$#" -lt 2 ]; then
        echo "error: --prefix requires a value" >&2
        exit 2
      fi
      PREFIX="$2"
      shift 2
      ;;
    --prefix=*)
      PREFIX="${1#--prefix=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "$VERSION" ]; then
  echo "error: empty version" >&2
  exit 2
fi

if [ -z "$PREFIX" ]; then
  echo "error: empty install prefix" >&2
  exit 2
fi

OS="$(uname -s)"
ARCH="$(uname -m)"

case "$OS" in
  Linux)
    case "$ARCH" in
      x86_64|amd64)
        ASSET="drogen-linux-x64"
        ;;
      *)
        echo "error: unsupported Linux architecture: $ARCH" >&2
        echo "Drogen prebuilt binaries are published for Linux x86_64 and macOS arm64 only." >&2
        echo "Build from source with SBCL instead:" >&2
        echo "  git clone https://github.com/xydrogen-z/drogen.git" >&2
        echo "  cd drogen && DROGEN_OUT=build/drogen sbcl --non-interactive --load scripts/build-cli.lisp" >&2
        exit 1
        ;;
    esac
    ;;
  Darwin)
    case "$ARCH" in
      arm64)
        ASSET="drogen-macos-arm64"
        ;;
      *)
        echo "error: unsupported macOS architecture: $ARCH" >&2
        echo "Drogen prebuilt binaries are published for Linux x86_64 and macOS arm64 only." >&2
        echo "Build from source with SBCL instead:" >&2
        echo "  git clone https://github.com/xydrogen-z/drogen.git" >&2
        echo "  cd drogen && DROGEN_OUT=build/drogen sbcl --non-interactive --load scripts/build-cli.lisp" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    echo "error: unsupported operating system: $OS" >&2
    echo "Drogen prebuilt binaries are published for Linux x86_64 and macOS arm64 only." >&2
    echo "Build from source with SBCL instead:" >&2
    echo "  git clone https://github.com/xydrogen-z/drogen.git" >&2
    echo "  cd drogen && DROGEN_OUT=build/drogen sbcl --non-interactive --load scripts/build-cli.lisp" >&2
    exit 1
    ;;
esac

if [ "$VERSION" = "latest" ]; then
  BASE_URL="https://github.com/xydrogen-z/drogen/releases/latest/download"
else
  BASE_URL="https://github.com/xydrogen-z/drogen/releases/download/${VERSION}"
fi

if command -v curl >/dev/null 2>&1; then
  DOWNLOADER="curl"
elif command -v wget >/dev/null 2>&1; then
  DOWNLOADER="wget"
else
  echo "error: neither curl nor wget is available; one of them is required" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  HASHER="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  HASHER="shasum"
else
  echo "error: neither sha256sum nor shasum is available; one of them is required" >&2
  exit 1
fi

fetch() {
  url="$1"
  dest="$2"
  if [ "$DOWNLOADER" = "curl" ]; then
    curl -fsSL "$url" -o "$dest"
  else
    wget -qO "$dest" "$url"
  fi
}

hash_of() {
  file="$1"
  if [ "$HASHER" = "sha256sum" ]; then
    sha256sum "$file" | awk '{print $1}'
  else
    shasum -a 256 "$file" | awk '{print $1}'
  fi
}

TMPDIR_INSTALL="$(mktemp -d)"
cleanup() {
  rm -rf "$TMPDIR_INSTALL"
}
trap cleanup EXIT HUP INT TERM

echo "Downloading Drogen ${VERSION} (${ASSET})"
fetch "${BASE_URL}/${ASSET}" "${TMPDIR_INSTALL}/${ASSET}"
fetch "${BASE_URL}/drogen_rt.h" "${TMPDIR_INSTALL}/drogen_rt.h"
fetch "${BASE_URL}/SHA256SUMS.txt" "${TMPDIR_INSTALL}/SHA256SUMS.txt"

verify() {
  name="$1"
  file="${TMPDIR_INSTALL}/${name}"
  expected="$(awk -v n="$name" '{ f=$2; sub(/^\*/, "", f); if (f == n) { print $1; exit } }' "${TMPDIR_INSTALL}/SHA256SUMS.txt")"
  if [ -z "$expected" ]; then
    echo "error: ${name} is missing from SHA256SUMS.txt" >&2
    exit 1
  fi
  actual="$(hash_of "$file")"
  if [ "$actual" != "$expected" ]; then
    echo "error: checksum mismatch for ${name}" >&2
    echo "  expected: ${expected}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
  fi
  echo "Verified SHA-256 of ${name}"
}

verify "$ASSET"
verify "drogen_rt.h"

BIN_DIR="${PREFIX}/bin"
INCLUDE_DIR="${PREFIX}/include"

mkdir -p "$BIN_DIR" "$INCLUDE_DIR"
cp "${TMPDIR_INSTALL}/${ASSET}" "${BIN_DIR}/drogen"
chmod 0755 "${BIN_DIR}/drogen"
cp "${TMPDIR_INSTALL}/drogen_rt.h" "${INCLUDE_DIR}/drogen_rt.h"
chmod 0644 "${INCLUDE_DIR}/drogen_rt.h"

echo "Installed ${BIN_DIR}/drogen"
echo "Installed ${INCLUDE_DIR}/drogen_rt.h"
echo "Version: $("${BIN_DIR}/drogen" version)"

case ":${PATH}:" in
  *":${BIN_DIR}:"*)
    ;;
  *)
    echo ""
    echo "${BIN_DIR} is not on your PATH. Add it with:"
    echo "  export PATH=\"${BIN_DIR}:\$PATH\""
    ;;
esac

echo ""
echo "Optional runtime dependencies:"
echo "  Node.js     needed by 'drogen run --target wasm' and wasm execution"
echo "  gcc/clang   needed by 'drogen run --target c' and C99 compilation"
echo "              compile with: -I${INCLUDE_DIR}"
