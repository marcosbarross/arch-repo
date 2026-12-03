#!/usr/bin/env bash
set -euo pipefail

# Generate pacman repository database, optional GPG signatures, SHA256SUMS,
# and static status dashboard HTML inside an `archlinux:base-devel` container.
#
# Expected mounts:
#   /repo-pkgs (ro) -> directory containing ALL active .pkg.tar.* (and existing .sig) files
#   /new-pkgs  (ro) -> directory containing ONLY newly built .pkg.tar.* files from this run
#   /out       (rw) -> outputs:
#                        /out/release/ -> files to upload to GitHub Release `x86_64`
#                        /out/site/    -> static status dashboard for GitHub Pages
#
# Required env vars:
#   REPO_NAME, GITHUB_REPOSITORY, GITHUB_REPOSITORY_OWNER, RELEASE_TAG
# Optional env vars:
#   GPG_PRIVATE_KEY, GPG_PASSPHRASE

: "${REPO_NAME:=arch-repo}"
: "${GITHUB_REPOSITORY:=owner/repo}"
: "${GITHUB_REPOSITORY_OWNER:=owner}"
: "${RELEASE_TAG:=x86_64}"

RELEASE_URL="https://github.com/${GITHUB_REPOSITORY}/releases/download/${RELEASE_TAG}"

OUT_RELEASE="/out/release"
OUT_SITE="/out/site"
WORK_DIR="/tmp/repo-gen"

rm -rf "${OUT_RELEASE}" "${OUT_SITE}" "${WORK_DIR}"
mkdir -p "${OUT_RELEASE}" "${OUT_SITE}" "${WORK_DIR}"

# Copy all active packages (and any pre-existing signatures) into working directory
cp -a /repo-pkgs/*.pkg.tar.* "${WORK_DIR}/" 2>/dev/null || true
if compgen -G "/repo-pkgs/*.sig" >/dev/null; then
  cp -a /repo-pkgs/*.sig "${WORK_DIR}/"
fi

mapfile -t ALL_PKGS < <(find "${WORK_DIR}" -maxdepth 1 -type f -name "*.pkg.tar.*" ! -name "*.sig" | sort)
if [ "${#ALL_PKGS[@]}" -eq 0 ]; then
  echo "ERROR: No .pkg.tar.* packages found in /repo-pkgs." >&2
  exit 1
fi

# Validate filenames against GitHub Releases sanitization rules
for pkg_path in "${ALL_PKGS[@]}"; do
  pkg_file="$(basename "${pkg_path}")"
  if [[ "${pkg_file}" =~ [:+\~@] ]]; then
    echo "ERROR: Package filename '${pkg_file}' contains characters rewritten by GitHub Releases." >&2
    exit 1
  fi
done

# Copy newly built packages to /out/release for upload
if [ -d /new-pkgs ] && compgen -G "/new-pkgs/*.pkg.tar.*" >/dev/null; then
  cp -a /new-pkgs/*.pkg.tar.* "${OUT_RELEASE}/"
fi

REPO_ADD_ARGS=()
SIG_LEVEL_SNIPPET="Optional TrustAll"
GPG_ENABLED="false"
GPG_KEY_ID=""

if [ -n "${GPG_PRIVATE_KEY:-}" ]; then
  echo "==> GPG_PRIVATE_KEY provided; signing packages and pacman database..."
  pacman -Sy --needed --noconfirm gnupg

  export GNUPGHOME="/tmp/gnupg"
  rm -rf "${GNUPGHOME}"
  mkdir -p "${GNUPGHOME}"
  chmod 700 "${GNUPGHOME}"

  printf '%s' "${GPG_PRIVATE_KEY}" | gpg --batch --import
  GPG_KEY_ID="$(gpg --list-secret-keys --with-colons | awk -F: '/^fpr:/ {print $10; exit}')"
  if [ -z "${GPG_KEY_ID}" ]; then
    echo "ERROR: Failed to extract GPG key fingerprint from GPG_PRIVATE_KEY." >&2
    exit 1
  fi

  GPG_SIGN_ARGS=(--batch --yes --pinentry-mode loopback --detach-sign --default-key "${GPG_KEY_ID}")
  if [ -n "${GPG_PASSPHRASE:-}" ]; then
    GPG_SIGN_ARGS+=(--passphrase "${GPG_PASSPHRASE}")
  fi

  # Sign every package missing a .sig (newly built or previously unsigned)
  for pkg_path in "${ALL_PKGS[@]}"; do
    pkg_file="$(basename "${pkg_path}")"
    if [ ! -f "${pkg_path}.sig" ]; then
      gpg "${GPG_SIGN_ARGS[@]}" -o "${pkg_path}.sig" "${pkg_path}"
      cp -a "${pkg_path}.sig" "${OUT_RELEASE}/${pkg_file}.sig"
    elif [ -f "${OUT_RELEASE}/${pkg_file}" ]; then
      # Newly built package: always re-sign fresh
      rm -f "${pkg_path}.sig"
      gpg "${GPG_SIGN_ARGS[@]}" -o "${pkg_path}.sig" "${pkg_path}"
      cp -a "${pkg_path}.sig" "${OUT_RELEASE}/${pkg_file}.sig"
    fi
  done

  gpg --armor --export "${GPG_KEY_ID}" > "${OUT_RELEASE}/pubkey.asc"
  cp -a "${OUT_RELEASE}/pubkey.asc" "${OUT_SITE}/pubkey.asc"

  if [ -n "${GPG_PASSPHRASE:-}" ]; then
    mkdir -p /tmp/gpg-bin
    cat > /tmp/gpg-bin/gpg <<'EOF'
#!/usr/bin/env bash
exec /usr/bin/gpg --batch --yes --pinentry-mode loopback --passphrase "${GPG_PASSPHRASE}" "$@"
EOF
    chmod +x /tmp/gpg-bin/gpg
    export PATH="/tmp/gpg-bin:${PATH}"
  fi

  REPO_ADD_ARGS=(-s -k "${GPG_KEY_ID}")
  SIG_LEVEL_SNIPPET="Required DatabaseOptional"
  GPG_ENABLED="true"
fi

echo "==> Generating pacman repository database (${REPO_NAME}.db.tar.zst) for ${#ALL_PKGS[@]} packages..."
repo-add "${REPO_ADD_ARGS[@]}" "${WORK_DIR}/${REPO_NAME}.db.tar.zst" "${ALL_PKGS[@]}"

# Dereference symlinks created by repo-add into regular files for GitHub Releases
(
  cd "${WORK_DIR}"
  for ext in db files db.sig files.sig; do
    if [ -L "${REPO_NAME}.${ext}" ]; then
      target="$(readlink "${REPO_NAME}.${ext}")"
      rm -f "${REPO_NAME}.${ext}"
      cp -a "${target}" "${REPO_NAME}.${ext}"
    fi
  done
)

# Copy repo database and files indexes to /out/release
for f in \
  "${REPO_NAME}.db" \
  "${REPO_NAME}.db.tar.zst" \
  "${REPO_NAME}.files" \
  "${REPO_NAME}.files.tar.zst" \
  "${REPO_NAME}.db.sig" \
  "${REPO_NAME}.db.tar.zst.sig" \
  "${REPO_NAME}.files.sig" \
  "${REPO_NAME}.files.tar.zst.sig"; do
  if [ -f "${WORK_DIR}/${f}" ]; then
    cp -a "${WORK_DIR}/${f}" "${OUT_RELEASE}/${f}"
  fi
done

# Generate unified SHA256SUMS for all active packages
(
  cd "${WORK_DIR}"
  sha256sum *.pkg.tar.* | grep -v '\.sig$' > "${OUT_RELEASE}/SHA256SUMS"
)

BUILD_DATE_UTC="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

# Build package table rows for static HTML status page
TABLE_ROWS=""
for pkg_path in "${ALL_PKGS[@]}"; do
  pkg_file="$(basename "${pkg_path}")"
  sha_val="$(sha256sum "${pkg_path}" | awk '{print $1}')"
  short_sha="${sha_val:0:12}"
  size_hr="$(numfmt --to=iec-i --suffix=B "$(stat -c%s "${pkg_path}")")"

  # Extract pkgname, pkgver, arch from .PKGINFO inside archive
  pkginfo="$(bsdtar -xOf "${pkg_path}" .PKGINFO 2>/dev/null || true)"
  p_name="$(awk -F' = ' '$1=="pkgname"{print $2; exit}' <<< "${pkginfo}")"
  p_ver="$(awk -F' = ' '$1=="pkgver"{print $2; exit}' <<< "${pkginfo}")"
  p_arch="$(awk -F' = ' '$1=="arch"{print $2; exit}' <<< "${pkginfo}")"
  p_desc="$(awk -F' = ' '$1=="pkgdesc"{print $2; exit}' <<< "${pkginfo}")"
  p_url="$(awk -F' = ' '$1=="url"{print $2; exit}' <<< "${pkginfo}")"

  # Escape basic HTML entities in description
  p_desc="${p_desc//&/&amp;}"
  p_desc="${p_desc//</&lt;}"
  p_desc="${p_desc//>/&gt;}"

  TABLE_ROWS+="      <tr>
        <td><a href=\"${p_url}\" target=\"_blank\" rel=\"noopener\"><strong>${p_name}</strong></a><br><small class=\"desc\">${p_desc}</small></td>
        <td><code>${p_ver}</code></td>
        <td><code>${p_arch}</code></td>
        <td>${size_hr}</td>
        <td><a href=\"${RELEASE_URL}/${pkg_file}\"><code>${pkg_file}</code></a><br><small class=\"sha\" title=\"${sha_val}\">sha256: ${short_sha}&hellip;</small></td>
      </tr>
"
done

GPG_SECTION=""
if [ "${GPG_ENABLED}" = "true" ]; then
  GPG_SECTION="  <h2>GPG Key</h2>
  <pre><code>curl -fsSL ${RELEASE_URL}/pubkey.asc | sudo pacman-key --add -
sudo pacman-key --lsign-key ${GPG_KEY_ID}</code></pre>"
fi

cat > "${OUT_SITE}/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${REPO_NAME} — Arch Linux Repository</title>
  <style>
    :root { color-scheme: light dark; }
    body { font-family: system-ui, -apple-system, sans-serif; max-width: 1040px; margin: 2.5rem auto; padding: 0 1.25rem; line-height: 1.6; }
    pre { background: rgba(127,127,127,0.1); padding: 1rem; border-radius: 8px; overflow-x: auto; border: 1px solid rgba(127,127,127,0.25); }
    code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 0.9em; }
    table { width: 100%; border-collapse: collapse; margin-top: 1rem; font-size: 0.95rem; }
    th, td { text-align: left; padding: 0.65rem 0.75rem; border-bottom: 1px solid rgba(127,127,127,0.25); vertical-align: top; }
    th { font-weight: 600; }
    .meta { background: rgba(127,127,127,0.08); padding: 0.85rem 1rem; border-radius: 8px; border: 1px solid rgba(127,127,127,0.25); margin-bottom: 1.5rem; }
    .desc, .sha { opacity: 0.78; font-size: 0.85em; }
  </style>
</head>
<body>
  <h1>${REPO_NAME} (Arch Linux x86_64)</h1>
  <p>Automated source-built Arch Linux repository hosted on
     <a href="https://github.com/${GITHUB_REPOSITORY}">GitHub Releases</a>.</p>

  <div class="meta">
    <strong>Packages:</strong> ${#ALL_PKGS[@]} &nbsp;&middot;&nbsp;
    <strong>Updated:</strong> <code>${BUILD_DATE_UTC}</code> &nbsp;&middot;&nbsp;
    <strong>Checksums:</strong> <a href="${RELEASE_URL}/SHA256SUMS"><code>SHA256SUMS</code></a>
  </div>

  <h2>Configure in <code>/etc/pacman.conf</code></h2>
  <p>Add this block <strong>above</strong> <code>[extra]</code>:</p>
  <pre><code>[${REPO_NAME}]
SigLevel = ${SIG_LEVEL_SNIPPET}
Server = https://github.com/${GITHUB_REPOSITORY}/releases/download/\$arch</code></pre>
${GPG_SECTION}

  <h2>Available Packages</h2>
  <table>
    <thead>
      <tr>
        <th>Package</th>
        <th>Version</th>
        <th>Arch</th>
        <th>Size</th>
        <th>Artifact</th>
      </tr>
    </thead>
    <tbody>
${TABLE_ROWS}    </tbody>
  </table>
</body>
</html>
EOF

touch "${OUT_SITE}/.nojekyll"

if [ -n "${HOST_UID:-}" ] && [ -n "${HOST_GID:-}" ]; then
  chown -R "${HOST_UID}:${HOST_GID}" /out
fi

echo "==> Pacman repository generation complete!"
ls -lh "${OUT_RELEASE}"
