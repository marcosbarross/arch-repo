#!/usr/bin/env bash
set -euo pipefail

# Local validation helper for PKGBUILDs, nvchecker.toml, and CI scripts.
# Usage: ./scripts/validate-local.sh [--with-nvchecker]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WITH_NVCHECKER="false"
if [ "${1:-}" = "--with-nvchecker" ]; then
  WITH_NVCHECKER="true"
fi

echo "==> Checking shell script syntax..."
for sh in "${ROOT_DIR}"/scripts/*.sh; do
  bash -n "${sh}"
  echo "  OK: ${sh#"${ROOT_DIR}"/}"
done

echo "==> Checking Python script syntax..."
python3 -m py_compile "${ROOT_DIR}/scripts/detect-updates.py"
echo "  OK: scripts/detect-updates.py"

echo "==> Checking PKGBUILDs and nvchecker.toml alignment..."
for dir in "${ROOT_DIR}"/packages/*; do
  [ -d "${dir}" ] || continue
  pkg="$(basename "${dir}")"
  pkgbuild="${dir}/PKGBUILD"
  if [ ! -f "${pkgbuild}" ]; then
    echo "ERROR: Missing PKGBUILD in packages/${pkg}" >&2
    exit 1
  fi
  bash -n "${pkgbuild}"
  if ! grep -qx "\[${pkg}\]" "${ROOT_DIR}/nvchecker.toml"; then
    echo "ERROR: Package '${pkg}' missing section [${pkg}] in nvchecker.toml" >&2
    exit 1
  fi
  if command -v namcap >/dev/null 2>&1; then
    namcap_out="$(namcap "${pkgbuild}" 2>&1 || true)"
    if grep -q ' E: ' <<< "${namcap_out}"; then
      echo "ERROR: namcap reported errors for ${pkg}:" >&2
      echo "${namcap_out}" >&2
      exit 1
    fi
  fi
  echo "  OK: packages/${pkg}/PKGBUILD"
done

echo "==> Testing detect-updates.py dry-run..."
python3 "${ROOT_DIR}/scripts/detect-updates.py"

if [ "${WITH_NVCHECKER}" = "true" ]; then
  echo "==> Running nvchecker check inside Docker (python:3.12-slim)..."
  docker run --rm \
    -v "${ROOT_DIR}:/workspace:ro" \
    python:3.12-slim \
    bash -c 'apt-get update -qq && apt-get install -y -qq git >/dev/null && pip install -q nvchecker && nvchecker -c /workspace/nvchecker.toml && cat /tmp/nvchecker-new.json'
fi

echo "==> All local validations passed!"
