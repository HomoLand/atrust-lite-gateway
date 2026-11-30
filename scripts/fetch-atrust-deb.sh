#!/bin/bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  fetch-atrust-deb.sh [options]

Downloads an official Sangfor aTrust Linux .deb and verifies its SHA-256.
Nothing is extracted; feed the result to init-atrust-runtime.sh or
build-runtime-image.sh via --atrust-deb.

Options:
  --version <x.y.z.w>       Catalogue version to fetch. Default: 2.5.16.20
  --out <path>              Output file. Default: ./aTrustInstaller_amd64.deb
  --url <https-url>         Override the catalogue URL (requires --sha256).
  --sha256 <hex>            Expected SHA-256. Required with --url.
  --list                    Print the built-in catalogue and exit.
  --accept-upstream-license Acknowledge that the package belongs to Sangfor
                            and is governed by its licence. Required.
  --force                   Re-download even if --out already matches.

The built-in catalogue only contains packages this project has actually
verified byte-for-byte. Adding an entry requires recording the real size,
sha256 and CDN Last-Modified in docs/upstream/.
USAGE
}

# version|url|size|sha256
CATALOGUE=(
  "2.5.16.20|https://atrustcdn.sangfor.com/standard/linux/2.5.16.20/ubuntu/amd64/aTrustInstaller_amd64.deb|144354734|f5fb4939ef1423252d3451e9eee7c500970e114ac65bd94288b78feaaf1de0d9"
)

VERSION="2.5.16.20"
OUT="./aTrustInstaller_amd64.deb"
URL=""
SHA256=""
EXPECTED_SIZE=""
ACCEPT=0
FORCE=0

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH}"

fail() {
  echo "fetch-atrust-deb: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || fail "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --out)
      [[ $# -ge 2 ]] || fail "--out requires a path"
      OUT="$2"
      shift 2
      ;;
    --url)
      [[ $# -ge 2 ]] || fail "--url requires a value"
      URL="$2"
      shift 2
      ;;
    --sha256)
      [[ $# -ge 2 ]] || fail "--sha256 requires a value"
      SHA256="$2"
      shift 2
      ;;
    --list)
      for entry in "${CATALOGUE[@]}"; do
        IFS='|' read -r v _u size sum <<<"${entry}"
        printf '%s  %s B  %s\n' "${v}" "${size}" "${sum}"
      done
      exit 0
      ;;
    --accept-upstream-license)
      ACCEPT=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "unknown argument: $1"
      ;;
  esac
done

if [[ -z "${URL}" ]]; then
  for entry in "${CATALOGUE[@]}"; do
    IFS='|' read -r v u size sum <<<"${entry}"
    if [[ "${v}" == "${VERSION}" ]]; then
      URL="${u}"
      SHA256="${sum}"
      EXPECTED_SIZE="${size}"
      break
    fi
  done
  [[ -n "${URL}" ]] || fail "version ${VERSION} is not in the catalogue (run with --list)"
else
  [[ -n "${SHA256}" ]] || fail "--url requires --sha256; refusing to download an unpinned package"
fi

[[ "${ACCEPT}" -eq 1 ]] || fail "pass --accept-upstream-license to acknowledge the Sangfor licence"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

size_of() {
  wc -c <"$1" | tr -d ' '
}

if [[ -f "${OUT}" && "${FORCE}" -eq 0 ]]; then
  existing="$(sha256_of "${OUT}")"
  if [[ "${existing}" == "${SHA256}" ]]; then
    echo "${OUT} already matches ${SHA256}, skipping download"
    exit 0
  fi
  fail "${OUT} exists but does not match the expected sha256 (${existing}); use --force to replace"
fi

command -v curl >/dev/null 2>&1 || fail "curl is required"

tmp="${OUT}.part"
rm -f "${tmp}"
trap 'rm -f "${tmp}"' EXIT

echo "downloading ${URL}"
# -f: fail on HTTP errors, -L: follow the CDN redirect, --retry-all-errors so a
# stalled TLS handshake does not leave a truncated file behind.
curl -fL --retry 3 --retry-delay 2 --retry-all-errors \
  --connect-timeout 20 -o "${tmp}" "${URL}"

actual="$(sha256_of "${tmp}")"
if [[ "${actual}" != "${SHA256}" ]]; then
  fail "sha256 mismatch: expected ${SHA256}, got ${actual} (threat model: CDN content swap)"
fi

if [[ -n "${EXPECTED_SIZE}" ]]; then
  actual_size="$(size_of "${tmp}")"
  [[ "${actual_size}" == "${EXPECTED_SIZE}" ]] \
    || fail "size mismatch: expected ${EXPECTED_SIZE}, got ${actual_size}"
fi

mv -f "${tmp}" "${OUT}"
trap - EXIT

echo "ok  ${OUT}"
echo "    version ${VERSION}"
echo "    sha256  ${SHA256}"
echo "    size    $(size_of "${OUT}") B"
echo
echo "next:"
echo "  bash scripts/init-atrust-runtime.sh --atrust-deb ${OUT} \\"
echo "    --sha256 ${SHA256} --accept-upstream-license --out-root ./atrust-lite-root"
