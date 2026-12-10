#!/bin/bash
# CI trial: reproduce the JINLON local build of fcitx5-hazkey-community-local
# inside an Arch Linux container and produce the .pkg.tar.zst in /src/out.
# Mirrors: ~/tools/setup1/2/4/5.sh (toolchain), PRESIRE_STEP3_RECORD (configure
# recipe + PKGBUILD shape). Runs as root; the build itself runs as "builder".
set -euxo pipefail

SRC=/src
WORK=/home/builder/work

# --- 1. system dependencies (JINLON pacman equivalents) ---
# qt6-declarative is needed at runtime by lupdate (libQt6Qml) during the
# hazkey-settings translation step; JINLON has it installed.
pacman -Syu --noconfirm --needed \
  base-devel git cmake ninja \
  qt6-base qt6-tools qt6-declarative fcitx5 protobuf \
  shaderc vulkan-headers vulkan-icd-loader spirv-headers \
  gettext pkgconf libarchive curl unzip gnupg zstd ncurses

# --- 2. Swift 6.4.2 ubuntu24.04 toolchain (upstream CI version; round-2 trial, production JINLON stays on 6.2.3) ---
SWIFT_URL=https://download.swift.org/swift-6.4.2-release/ubuntu2404/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE-ubuntu24.04.tar.gz
cd /tmp
curl -fL --retry 5 --retry-all-errors -o swift.tar.gz "$SWIFT_URL"
curl -fL --retry 5 --retry-all-errors -o swift.tar.gz.sig "$SWIFT_URL.sig"
curl -fsSL --compressed --retry 5 --retry-all-errors \
  -o swift-keys.asc https://www.swift.org/keys/all-keys.asc
export GNUPGHOME="$(mktemp -d)"
gpg --batch --quiet --import swift-keys.asc
gpg --batch --status-fd 1 --verify swift.tar.gz.sig swift.tar.gz \
  > swift-verify.status 2>/dev/null || true
cat swift-verify.status
if grep -Eq '^\[GNUPG:\] (BADSIG|ERRSIG|REVKEYSIG|NO_PUBKEY)' swift-verify.status; then
  echo "Swift toolchain signature verification failed" >&2
  exit 1
fi
grep -Eq '^\[GNUPG:\] VALIDSIG .* 52BB7E3DE28A71BE22EC05FFEF80A866B47A981F$' swift-verify.status
mkdir -p /opt/swift
tar -xzf swift.tar.gz --strip-components=1 -C /opt/swift

# --- 3. Ubuntu library shim for the Swift toolchain (mirrors setup5.sh) ---
# NOTE: do not rely on bsdtar's .deb handling here: its extraction layout
# differs between libarchive builds (on JINLON the .so files ended up under
# ubuntu-libs/{xml2,icu}/usr/... and setup5.sh's fixed-path cp failed; in
# this container bsdtar produced no .so files at all). Unpack the ar layer
# and the data tar explicitly instead, then locate libraries with find.
mkdir -p /opt/swift-shim/lib /tmp/debs/root
cd /tmp/debs
curl -fLO https://archive.ubuntu.com/ubuntu/pool/main/libx/libxml2/libxml2_2.9.14+dfsg-1.3ubuntu3_amd64.deb
curl -fLO https://archive.ubuntu.com/ubuntu/pool/main/i/icu/libicu74_74.2-1ubuntu3_amd64.deb
for d in *.deb; do
  rm -rf debx && mkdir debx
  (cd debx && ar x "../$d" && tar -xf data.tar.* -C /tmp/debs/root)
done
find root -name 'libxml2.so.2*' -print -exec cp -a {} /opt/swift-shim/lib/ \;
find root -name 'libicu*.so.74*' -print -exec cp -a {} /opt/swift-shim/lib/ \;
# Arch has no libncurses.so.6 (only the wide-char libncursesw.so.6). JINLON's
# tools/lib solves this with alias symlinks; mirror them exactly.
ln -sf /usr/lib/libncursesw.so.6 /opt/swift-shim/lib/libncurses.so.6
ln -sf /usr/lib/libtinfo.so.6 /opt/swift-shim/lib/libtinfo.so.6
# The shim aliases only help processes that inherit LD_LIBRARY_PATH. The
# SwiftPM link task's swiftc did not see it (compile tasks run
# swift-frontend, which has no ncurses dependency, so this stayed hidden
# until the final link in run 6). Put the alias where the loader always
# looks, independent of the environment.
ln -sf libncursesw.so.6 /usr/lib/libncurses.so.6
ls -la /opt/swift-shim/lib/
export LD_LIBRARY_PATH=/opt/swift-shim/lib
export PATH=/opt/swift/usr/bin:$PATH
swift --version
if ldd /opt/swift/usr/bin/swift-build | grep -q "not found"; then
  ldd /opt/swift/usr/bin/swift-build
  echo "Swift toolchain has unresolved libraries" >&2
  exit 1
fi

# swiftc (the driver) is the binary that links libncurses.so.6. Prove it
# starts with an empty environment, the way the SwiftPM link task spawns
# it, so a loader problem fails here in seconds instead of after the
# full compile.
if ! env -i /opt/swift/usr/bin/swiftc --version >/dev/null 2>&1; then
  env -i ldd /opt/swift/usr/bin/swiftc || true
  echo "swiftc does not start in a clean environment" >&2
  exit 1
fi

# --- 4. builder user + writable copy of the checkout ---
useradd -m builder
mkdir -p "$WORK"
cp -a "$SRC"/. "$WORK"/
chown -R builder:builder /home/builder

# --- 5. configure + build (as builder; production recipe) ---
runuser -u builder -- env \
  PATH=/opt/swift/usr/bin:/usr/bin:/bin \
  LD_LIBRARY_PATH=/opt/swift-shim/lib \
  GGML_VULKAN_SHADER_MAX_PARALLEL=1 \
  bash -euxo pipefail -c '
    cd /home/builder/work
    git config --global --add safe.directory "*"
    # upstream CI workaround for some Qt6 versions (no-op if pattern absent)
    sed -i "s/Qt::Orientation::/Qt::/g" hazkey-settings/mainwindow.ui
    cmake -S . -B build-pkg -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=/usr \
      -DProtobuf_USE_STATIC_LIBS=OFF
    ninja -C build-pkg -j"$(nproc)"
  '

# --- 6. makepkg (as builder; PKGBUILD mirrors the production one) ---
runuser -u builder -- env \
  PATH=/opt/swift/usr/bin:/usr/bin:/bin \
  LD_LIBRARY_PATH=/opt/swift-shim/lib \
  bash -euxo pipefail -c '
    mkdir -p /home/builder/pkgbuild
    cp /home/builder/work/.github/scripts/PKGBUILD.ci /home/builder/pkgbuild/PKGBUILD
    cd /home/builder/pkgbuild
    makepkg --noconfirm
  '

# --- 7. hand the package back to the workspace for upload-artifact ---
mkdir -p "$SRC/out"
cp /home/builder/pkgbuild/*.pkg.tar.zst "$SRC/out/"
ls -la "$SRC/out/"
