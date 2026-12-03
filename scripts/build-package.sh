#!/usr/bin/env bash
set -euo pipefail

# Build a single Arch Linux package inside an official `archlinux:base-devel` container.
#
# Expected mounts:
#   /workspace   (ro) -> repository root containing packages/<PKG_NAME>/
#   /out         (rw) -> output directory where .pkg.tar.*, updated PKGBUILD and meta.json are written
#   /local-deps  (ro, optional) -> stage-1 built .pkg.tar.* files for internal dependencies
#
# Required env vars:
#   PKG_NAME, PKGVER, PKGREL
# Optional env vars:
#   UPDATE_SUMS (true|false, default false)
#   PACKAGER
#   EXISTING_REPO_NAME
#   EXISTING_REPO_URL

: "${PKG_NAME:?PKG_NAME must be set}"
: "${PKGVER:?PKGVER must be set}"
: "${PKGREL:=1}"
: "${UPDATE_SUMS:=false}"
: "${PACKAGER:=Self-Built CI <noreply@localhost>}"
: "${EXISTING_REPO_NAME:=}"
: "${EXISTING_REPO_URL:=}"

PKG_SRC="/workspace/packages/${PKG_NAME}"
if [ ! -f "${PKG_SRC}/PKGBUILD" ]; then
  echo "ERROR: PKGBUILD not found at ${PKG_SRC}/PKGBUILD" >&2
  exit 1
fi

echo "==> [${PKG_NAME}] Updating Arch Linux container..."
pacman -Syu --noconfirm

BASE_PKGS=(git sudo)
if [ "${UPDATE_SUMS}" = "true" ]; then
  BASE_PKGS+=(pacman-contrib)
fi
pacman -S --needed --noconfirm "${BASE_PKGS[@]}"

echo "==> [${PKG_NAME}] Configuring makepkg (!debug, parallel MAKEFLAGS)..."
sed -i 's/\bdebug\b/!debug/g' /etc/makepkg.conf
if grep -q '^#\?MAKEFLAGS=' /etc/makepkg.conf; then
  sed -i "s|^#\?MAKEFLAGS=.*|MAKEFLAGS=\"-j$(nproc)\"|" /etc/makepkg.conf
else
  printf '\nMAKEFLAGS="-j%s"\n' "$(nproc)" >> /etc/makepkg.conf
fi

# Register local stage-1 packages as a temporary pacman repository (if any exist)
if [ -d /local-deps ] && compgen -G "/local-deps/*.pkg.tar.*" >/dev/null; then
  echo "==> [${PKG_NAME}] Registering local stage-1 dependency repository..."
  mkdir -p /tmp/local-deps-repo
  cp -a /local-deps/*.pkg.tar.* /tmp/local-deps-repo/
  rm -f /tmp/local-deps-repo/*.sig
  repo-add /tmp/local-deps-repo/local-deps.db.tar.zst /tmp/local-deps-repo/*.pkg.tar.*
  cat >> /etc/pacman.conf <<'EOF'

[local-deps]
SigLevel = Optional TrustAll
Server = file:///tmp/local-deps-repo
EOF
fi

# Optionally register existing published repository so stage-2 packages can resolve
# internal dependencies that were already up-to-date and skipped in stage 1.
if [ -n "${EXISTING_REPO_NAME}" ] && [ -n "${EXISTING_REPO_URL}" ]; then
  if curl -fsSLI "${EXISTING_REPO_URL}/${EXISTING_REPO_NAME}.db" >/dev/null 2>&1; then
    echo "==> [${PKG_NAME}] Registering existing published repo (${EXISTING_REPO_NAME})..."
    cat >> /etc/pacman.conf <<EOF

[${EXISTING_REPO_NAME}]
SigLevel = Optional TrustAll
Server = ${EXISTING_REPO_URL}
EOF
  fi
fi

pacman -Sy --noconfirm

echo "==> [${PKG_NAME}] Preparing non-root builder user..."
if ! id -u builder >/dev/null 2>&1; then
  useradd -m -s /bin/bash builder
fi
printf 'builder ALL=(ALL) NOPASSWD: /usr/bin/pacman\n' > /etc/sudoers.d/builder
chmod 0440 /etc/sudoers.d/builder

BUILD_DIR="/home/builder/build"
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"
cp -a "${PKG_SRC}/." "${BUILD_DIR}/"

sed -i "s/^pkgver=.*/pkgver=${PKGVER}/" "${BUILD_DIR}/PKGBUILD"
sed -i "s/^pkgrel=.*/pkgrel=${PKGREL}/" "${BUILD_DIR}/PKGBUILD"
chown -R builder:builder "${BUILD_DIR}"

if [ "${UPDATE_SUMS}" = "true" ]; then
  echo "==> [${PKG_NAME}] Updating source checksums with updpkgsums..."
  su - builder -c "cd '${BUILD_DIR}' && updpkgsums"
fi

echo "==> [${PKG_NAME}] Building ${PKG_NAME} ${PKGVER}-${PKGREL} from source..."
export PACKAGER
su --whitelist-environment=PACKAGER - builder -c "cd '${BUILD_DIR}' && makepkg -s --noconfirm --clean"

mapfile -t PKGS < <(
  find "${BUILD_DIR}" -maxdepth 1 -type f -name "*.pkg.tar.*" \
    ! -name "*.sig" \
    ! -name "*-debug-*.pkg.tar.*"
)

if [ "${#PKGS[@]}" -ne 1 ]; then
  echo "ERROR: Expected exactly 1 built package for ${PKG_NAME}, found ${#PKGS[@]}:" >&2
  printf '  %s\n' "${PKGS[@]}" >&2
  exit 1
fi

PKG_PATH="${PKGS[0]}"
PKG_FILE="$(basename "${PKG_PATH}")"

# Guard against characters rewritten by GitHub Releases asset uploads
if [[ "${PKG_FILE}" =~ [:+\~@] ]]; then
  echo "ERROR: Built filename '${PKG_FILE}' contains characters rewritten by GitHub Releases (:, +, ~, @)." >&2
  exit 1
fi

echo "==> [${PKG_NAME}] Built package: ${PKG_FILE}"

# Basic sanity check: ensure package archive is non-empty and readable by bsdtar
FILE_COUNT="$(bsdtar -tf "${PKG_PATH}" | wc -l)"
if [ "${FILE_COUNT}" -lt 3 ]; then
  echo "ERROR: Built package ${PKG_FILE} looks unexpectedly empty (${FILE_COUNT} entries)." >&2
  exit 1
fi

mkdir -p /out
cp -a "${PKG_PATH}" "/out/${PKG_FILE}"
cp -a "${BUILD_DIR}/PKGBUILD" "/out/PKGBUILD"

SHA256_VAL="$(sha256sum "/out/${PKG_FILE}" | awk '{print $1}')"
SIZE_BYTES="$(stat -c%s "/out/${PKG_FILE}")"
BUILT_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

PKGNAME_ACTUAL="$(bash -c "source '${BUILD_DIR}/PKGBUILD'; printf '%s' \"\${pkgname}\"")"

cat > /out/meta.json <<EOF
{
  "pkg": "${PKG_NAME}",
  "pkgname": "${PKGNAME_ACTUAL}",
  "pkgver": "${PKGVER}",
  "pkgrel": "${PKGREL}",
  "filename": "${PKG_FILE}",
  "sha256": "${SHA256_VAL}",
  "size_bytes": ${SIZE_BYTES},
  "built_at": "${BUILT_AT}"
}
EOF

if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
  chown -R "${HOST_UID}:${HOST_GID}" /out
fi

echo "==> [${PKG_NAME}] Done! (${PKG_FILE}, ${SIZE_BYTES} bytes, sha256=${SHA256_VAL})"
