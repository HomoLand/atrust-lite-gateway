#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out_dir="./out/headless-shims"
icudata_src=""
icudata_entries=""

usage() {
  cat <<'EOF'
Usage: build-headless-shims.sh [options]

Build experimental headless replacement shared libraries on Debian 12.

Options:
  --out-dir <dir>            Output directory (default: ./out/headless-shims)
  --icudata-src <path>       Optional input libicudata.so.72.1 to shrink via shrink-icudata.py
  --icudata-entries <csv>    Optional comma-separated ICU entries to keep (passed to shrink-icudata.py)
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir)
      [[ $# -ge 2 ]] || { echo "error: --out-dir requires a value" >&2; exit 1; }
      out_dir="$2"
      shift 2
      ;;
    --icudata-src)
      [[ $# -ge 2 ]] || { echo "error: --icudata-src requires a value" >&2; exit 1; }
      icudata_src="$2"
      shift 2
      ;;
    --icudata-entries)
      [[ $# -ge 2 ]] || { echo "error: --icudata-entries requires a value" >&2; exit 1; }
      icudata_entries="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "error: required command not found: $cmd" >&2
    exit 1
  }
}

find_moc() {
  if command -v moc >/dev/null 2>&1; then
    command -v moc
  elif command -v moc-qt5 >/dev/null 2>&1; then
    command -v moc-qt5
  elif [[ -x /usr/lib/qt5/bin/moc ]]; then
    printf '%s\n' "/usr/lib/qt5/bin/moc"
  else
    echo "error: Qt5 moc not found (install qtbase5-dev-tools)" >&2
    exit 1
  fi
}

assert_exported_symbol() {
  local so_path="$1"
  local sym="$2"
  local syms
  syms="$(readelf -Ws --wide "$so_path" | awk '
    $1 ~ /^[0-9]+:$/ && $4 ~ /^(FUNC|OBJECT)$/ && $7 != "UND" && ($5 == "GLOBAL" || $5 == "WEAK") {
      name = $8
      sub(/@.*/, "", name)
      print name
    }
  ')"
  if ! printf '%s\n' "$syms" | grep -Fxq "$sym"; then
    echo "error: missing required exported symbol '$sym' in $so_path" >&2
    exit 1
  fi
}

assert_no_forbidden_needed() {
  local so_path="$1"
  shift
  local needed
  needed="$(readelf -dW "$so_path" | awk '/\(NEEDED\)/ { gsub(/^\[|\]$/, "", $NF); print $NF }')"
  local pattern
  for pattern in "$@"; do
    if printf '%s\n' "$needed" | grep -Eiq "$pattern"; then
      echo "error: forbidden DT_NEEDED matching '$pattern' found in $so_path:" >&2
      printf '%s\n' "$needed" >&2
      exit 1
    fi
  done
}

require_cmd gcc
require_cmd g++
require_cmd pkg-config
require_cmd readelf
moc_bin="$(find_moc)"

if [[ -n "$icudata_src" ]]; then
  require_cmd python3
  [[ -f "$icudata_src" ]] || { echo "error: --icudata-src file not found: $icudata_src" >&2; exit 1; }
fi

if ! pkg-config --exists Qt5Core Qt5Network; then
  echo "error: Qt5Core and Qt5Network pkg-config files not found (install qtbase5-dev)" >&2
  exit 1
fi

mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd)"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/headless-shims.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

echo "[1/4] Building libQtSolutions_SingleApplication-head.so (Qt5Core + Qt5Network only)..."
moc_cpp="$tmp_dir/moc_headless_singleapp.cpp"
"$moc_bin" "$script_dir/headless_singleapp.hpp" -o "$moc_cpp"

read -r -a qt_cflags <<< "$(pkg-config --cflags Qt5Core Qt5Network)"
read -r -a qt_libs <<< "$(pkg-config --libs Qt5Core Qt5Network)"

singleapp_so="$out_dir/libQtSolutions_SingleApplication-head.so"
g++ -O2 -std=c++11 -Wall -Wextra -fPIC -shared \
  -I"$script_dir" \
  "${qt_cflags[@]}" \
  -Wl,-soname,libQtSolutions_SingleApplication-head.so \
  -Wl,--no-undefined \
  -o "$singleapp_so" \
  "$script_dir/headless_singleapp.cpp" \
  "$moc_cpp" \
  "${qt_libs[@]}"

required_singleapp_syms=(
  "_ZN12QtLP_Private12QtLockedFileC1ENS0_9LockScopeE"
  "_ZN12QtLP_Private12QtLockedFileC1ERK7QStringNS0_9LockScopeE"
  "_ZN12QtLP_Private12QtLockedFileD1Ev"
  "_ZN12QtLP_Private12QtLockedFile4openE6QFlagsIN9QIODevice12OpenModeFlagEE"
  "_ZN12QtLP_Private12QtLockedFile4lockENS0_8LockModeEb"
  "_ZNK12QtLP_Private12QtLockedFile8isLockedEv"
  "_ZN23QtSingleCoreApplicationC1ERiPPc"
  "_ZN23QtSingleCoreApplicationC1ERK7QStringRiPPcN12QtLP_Private12QtLockedFile9LockScopeES2_"
  "_ZN23QtSingleCoreApplication9isRunningEv"
  "_ZN23QtSingleCoreApplication11sendMessageERK7QStringi"
)
for sym in "${required_singleapp_syms[@]}"; do
  assert_exported_symbol "$singleapp_so" "$sym"
done
assert_no_forbidden_needed "$singleapp_so" "Qt5Widgets" "Qt5Gui" "libX11" "libGL" "harfbuzz" "freetype"

echo "[2/4] Building libX11.so.6 stub..."
x11_so="$out_dir/libX11.so.6"
gcc -O2 -Wall -Wextra -fPIC -shared \
  -Wl,-soname,libX11.so.6 \
  -o "$x11_so" \
  "$script_dir/headless_x11.c"

for sym in XOpenDisplay XCloseDisplay XFree XSetErrorHandler XSetIOErrorHandler XSync; do
  assert_exported_symbol "$x11_so" "$sym"
done

echo "[3/4] Building libXtst.so.6 stub..."
xtst_so="$out_dir/libXtst.so.6"
gcc -O2 -Wall -Wextra -fPIC -shared \
  -Wl,-soname,libXtst.so.6 \
  -o "$xtst_so" \
  "$script_dir/headless_xtst.c"

for sym in XRecordAllocRange XRecordCreateContext XRecordDisableContext XRecordEnableContext XRecordFreeData; do
  assert_exported_symbol "$xtst_so" "$sym"
done

if [[ -n "$icudata_src" ]]; then
  echo "[4/4] Shrinking libicudata.so.72.1..."
  icudata_so="$out_dir/libicudata.so.72.1"
  shrink_cmd=(
    python3 "$script_dir/shrink-icudata.py"
    --input "$icudata_src"
    --output "$icudata_so"
  )
  if [[ -n "$icudata_entries" ]]; then
    shrink_cmd+=(--entries "$icudata_entries")
  fi
  "${shrink_cmd[@]}"

  needed_count="$(readelf -dW "$icudata_so" | awk '/\(NEEDED\)/ { c++ } END { print c+0 }')"
  if [[ "$needed_count" -ne 0 ]]; then
    echo "error: shrunk libicudata.so.72.1 must have zero DT_NEEDED entries (got $needed_count)" >&2
    exit 1
  fi

  icu_exports="$(readelf --dyn-syms --wide "$icudata_so" | awk '
    $1 ~ /^[0-9]+:$/ && $7 != "UND" && ($5 == "GLOBAL" || $5 == "WEAK") {
      print $4 ":" $8
    }
  ')"
  if [[ "$icu_exports" != "OBJECT:icudt72_dat" ]]; then
    echo "error: shrunk libicudata.so.72.1 must export only OBJECT GLOBAL icudt72_dat (got: ${icu_exports:-none})" >&2
    exit 1
  fi

  icu_size="$(wc -c < "$icudata_so")"
  if [[ "$icu_size" -ge 1048576 ]]; then
    echo "error: shrunk libicudata.so.72.1 exceeds 1 MiB limit (${icu_size} bytes)" >&2
    exit 1
  fi
else
  echo "[4/4] Skipping libicudata.so.72.1 (--icudata-src not provided)."
fi

echo "Built headless shims in $out_dir:"
ls -lh "$out_dir"
