#!/usr/bin/env bash
# Build and package Alcott for Linux x86_64 (or aarch64 when built there):
#
#   $DIST/alcott-<version>-linux-<arch>.tar.gz          unpack and run ./alcott
#   $DIST/alcott_<version>-1_<debarch>.deb              Debian, Ubuntu, Mint, Pop!_OS, ...
#   $DIST/alcott-<version>-linux-<arch>.rpm             Fedora, openSUSE, RHEL and friends
#   $DIST/alcott-<version>-linux-<arch>.AppImage        any distribution with glibc >= $GLIBC
#   $DIST/alcott-<version>-linux-<arch>.AppImage.zsync  delta updates (needs zsyncmake)
#
# The Flatpak bundle is made from the .deb afterwards by flatpak-bundle.sh.
#
# Usage: dist/linux/package.sh [--skip-build] [--formats "tar deb rpm appimage"]
#
# Needs cargo with cargo-zigbuild and zig (`cargo install --locked cargo-zigbuild`, zig from
# https://ziglang.org/download/): the program is linked against glibc $GLIBC whatever the build
# machine has, so the packages run on Ubuntu 22.04, Debian 12, Linux Mint 21 and newer. A plain
# `cargo build` links against the build machine's glibc instead, and the result does not start
# on older systems. Also needs nfpm for the .deb and .rpm (https://nfpm.goreleaser.com);
# appimagetool is downloaded into $CARGO_TARGET_DIR (checksum-pinned) when it isn't on the PATH.
# Optional: desktop-file-validate and appstreamcli check the metadata, zsyncmake writes the .zsync.
set -euo pipefail
# shellcheck source=common.sh
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
HERE="$ROOT/dist/linux"

SKIP_BUILD=0
FORMATS="tar deb rpm appimage"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1; shift ;;
    --formats) FORMATS="$2"; shift 2 ;;
    -h | --help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
has() { case " $FORMATS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# The oldest glibc the program runs with (Ubuntu 22.04; Debian 12 has 2.36). Keep nfpm.yaml's
# libc6 / glibc dependency the same.
GLIBC=2.35
TARGET="$ARCH-unknown-linux-gnu"
echo "==> Alcott $VERSION for Linux $ARCH ($FORMATS)"

if [[ "$SKIP_BUILD" = 0 ]]; then
  command -v cargo-zigbuild >/dev/null || { echo "error: cargo-zigbuild not found (cargo install --locked cargo-zigbuild)" >&2; exit 1; }
  command -v zig >/dev/null || { echo "error: zig not found (https://ziglang.org/download/)" >&2; exit 1; }
  (cd "$APP" && cargo zigbuild --release --locked --target "$TARGET.$GLIBC")
fi
BIN="$CARGO_TARGET_DIR/$TARGET/release/alcott"
[[ -x "$BIN" ]] || { echo "error: $BIN not found (run without --skip-build)" >&2; exit 1; }
WORK="$CARGO_TARGET_DIR/linux-package"
STAGE="$WORK/root"
rm -rf "$WORK"

# The newest glibc version a file asks for must not be past $GLIBC.
check_glibc() {
  local newest
  newest="$(objdump -T "$1" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)"
  if [[ "$(printf '%s\n' "GLIBC_$GLIBC" "$newest" | sort -V | tail -1)" != "GLIBC_$GLIBC" ]]; then
    echo "error: $1 needs $newest, newer than glibc $GLIBC" >&2
    exit 1
  fi
  echo "$(basename "$1") needs ${newest:-no glibc}"
}
check_glibc "$BIN"

copy_docs() {
  local dest="$1"
  mkdir -p "$dest"
  cp "$ROOT/README.md" "$ROOT/LICENSE-MIT" "$dest/"
}

# ---- an FHS tree shared by the .deb, the .rpm, the AppImage and the Flatpak --------------------
install -Dm755 "$BIN" "$STAGE/usr/bin/alcott"
strip "$STAGE/usr/bin/alcott" 2>/dev/null || true
install -Dm644 "$HERE/$APP_ID.desktop" "$STAGE/usr/share/applications/$APP_ID.desktop"
mkdir -p "$STAGE/usr/share/metainfo"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@DATE@/$BUILD_DATE/g" \
  "$HERE/$APP_ID.metainfo.xml.in" >"$STAGE/usr/share/metainfo/$APP_ID.metainfo.xml"
# Icons are named after the app id (Flatpak exports only icons with that name).
install -Dm644 "$ROOT/assets/icon-256.png" "$STAGE/usr/share/icons/hicolor/256x256/apps/$APP_ID.png"
install -Dm644 "$ROOT/assets/icon.svg" "$STAGE/usr/share/icons/hicolor/scalable/apps/$APP_ID.svg"
copy_docs "$STAGE/usr/share/doc/alcott"

if command -v desktop-file-validate >/dev/null; then
  desktop-file-validate "$STAGE/usr/share/applications/$APP_ID.desktop"
fi
if command -v appstreamcli >/dev/null; then
  appstreamcli validate --no-net --explain "$STAGE/usr/share/metainfo/$APP_ID.metainfo.xml"
fi
"$STAGE/usr/bin/alcott" --version

# ---- .tar.gz: one folder to unpack and run from ------------------------------------------------
if has tar; then
  dir="$WORK/tar/$BASENAME"
  mkdir -p "$dir"
  cp "$STAGE/usr/bin/alcott" "$dir/"
  copy_docs "$dir"
  tar -C "$WORK/tar" -czf "$DIST/$BASENAME.tar.gz" "$BASENAME"
  echo "wrote $DIST/$BASENAME.tar.gz"
fi

# ---- .deb and .rpm ------------------------------------------------------------------------------
if has deb || has rpm; then
  command -v nfpm >/dev/null || { echo "error: nfpm not found (https://nfpm.goreleaser.com/install/)" >&2; exit 1; }
  # nfpm expands environment variables in fields like `version`, but not in `contents[].src`.
  sed "s|\${STAGE}|$STAGE|g" "$HERE/nfpm.yaml" >"$WORK/nfpm.yaml"
fi
if has deb; then
  (cd "$ROOT" && NFPM_ARCH="$DEB_ARCH" NFPM_RELEASE=1 nfpm package -f "$WORK/nfpm.yaml" -p deb -t "$DIST/$DEB_NAME")
fi
if has rpm; then
  (cd "$ROOT" && NFPM_ARCH="$ARCH" NFPM_RELEASE="${ALCOTT_RPM_RELEASE:-1}" \
    nfpm package -f "$WORK/nfpm.yaml" -p rpm -t "$DIST/$BASENAME.rpm")
fi

# ---- AppImage -----------------------------------------------------------------------------------
# Run it from a terminal (./alcott-….AppImage); the desktop entry opens it in one too.
if has appimage; then
  APPIMAGETOOL_VERSION=1.9.1
  # appimagetool otherwise downloads the unpinned `continuous` runtime and embeds it.
  APPIMAGE_RUNTIME_VERSION=20251108
  case "$ARCH" in
    x86_64)
      APPIMAGETOOL_SHA256=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
      APPIMAGE_RUNTIME_SHA256=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
    aarch64)
      APPIMAGETOOL_SHA256=f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158
      APPIMAGE_RUNTIME_SHA256=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
  esac
  APPDIR="$WORK/Alcott.AppDir"
  cp -R "$STAGE" "$APPDIR"
  ln -s usr/bin/alcott "$APPDIR/AppRun"
  cp "$HERE/$APP_ID.desktop" "$APPDIR/$APP_ID.desktop"
  cp "$STAGE/usr/share/icons/hicolor/256x256/apps/$APP_ID.png" "$APPDIR/$APP_ID.png"
  ln -s "$APP_ID.png" "$APPDIR/.DirIcon"

  TOOL="${APPIMAGETOOL:-$(command -v appimagetool || true)}"
  if [[ -z "$TOOL" ]]; then
    fetch_pinned "https://github.com/AppImage/appimagetool/releases/download/$APPIMAGETOOL_VERSION/appimagetool-$ARCH.AppImage" \
      "$APPIMAGETOOL_SHA256" "appimagetool-$APPIMAGETOOL_VERSION-$ARCH.AppImage"
    TOOL="$CARGO_TARGET_DIR/appimagetool-$APPIMAGETOOL_VERSION-$ARCH.AppImage"
    chmod 755 "$TOOL"
  fi
  fetch_pinned "https://github.com/AppImage/type2-runtime/releases/download/$APPIMAGE_RUNTIME_VERSION/runtime-$ARCH" \
    "$APPIMAGE_RUNTIME_SHA256" "appimage-runtime-$APPIMAGE_RUNTIME_VERSION-$ARCH"
  RUNTIME="$CARGO_TARGET_DIR/appimage-runtime-$APPIMAGE_RUNTIME_VERSION-$ARCH"
  TOOL="$(cd "$(dirname "$TOOL")" && pwd)/$(basename "$TOOL")"
  RUNTIME="$(cd "$(dirname "$RUNTIME")" && pwd)/$(basename "$RUNTIME")"
  OUT="$DIST/$BASENAME.AppImage"
  rm -f "$OUT" "$OUT.zsync"
  # Update information: AppImageUpdate and similar tools fetch only the changed blocks of the
  # newest release (not a pre-release) through the .zsync published next to the AppImage.
  REPO="${GITHUB_REPOSITORY:-jennraeross/alcott}"
  UPDATE_INFO="gh-releases-zsync|${REPO%%/*}|${REPO#*/}|latest|alcott-*-linux-$ARCH.AppImage.zsync"
  # Extract-and-run works without FUSE (containers, CI). The AppImage embeds the static runtime,
  # so users don't need libfuse2 either. appimagetool writes the .zsync into its working
  # directory, hence the cd.
  (cd "$DIST" && ARCH="$ARCH" APPIMAGE_EXTRACT_AND_RUN=1 "$TOOL" --no-appstream \
    --runtime-file "$RUNTIME" -u "$UPDATE_INFO" "$APPDIR" "$OUT")
  echo "wrote $OUT"
  if [[ ! -s "$OUT.zsync" ]]; then
    warn "zsyncmake not found, so $OUT.zsync was not written; AppImage delta updates need it"
  fi
  APPIMAGE_EXTRACT_AND_RUN=1 "$OUT" --version
fi

echo "==> done"
ls -lh "$DIST"
