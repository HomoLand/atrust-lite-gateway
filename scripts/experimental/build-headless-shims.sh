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

assert_only_allowed_needed() {
  local so_path="$1"
  shift
  local needed
  needed="$(readelf -dW "$so_path" | awk '/\(NEEDED\)/ { gsub(/^\[|\]$/, "", $NF); print $NF }')"
  local lib allowed ok
  while IFS= read -r lib; do
    [[ -n "$lib" ]] || continue
    ok=0
    for allowed in "$@"; do
      if [[ "$lib" =~ $allowed ]]; then
        ok=1
        break
      fi
    done
    if [[ "$ok" -ne 1 ]]; then
      echo "error: unexpected DT_NEEDED '$lib' found in $so_path (all: ${needed:-none})" >&2
      exit 1
    fi
  done <<< "$needed"
}

assert_symbol_size_x86_64() {
  local so_path="$1"
  local sym="$2"
  local expected_dec="$3"
  local expected_hex="$4"
  if [[ "$(uname -m)" != "x86_64" ]]; then
    return 0
  fi
  local sym_size
  sym_size="$(readelf -Ws --wide "$so_path" | awk -v target="$sym" '
    $1 ~ /^[0-9]+:$/ && $4 == "OBJECT" && $7 != "UND" {
      name = $8
      sub(/@.*/, "", name)
      if (name == target) {
        print $3
        exit
      }
    }
  ')"
  if [[ "$sym_size" != "$expected_dec" && "$sym_size" != "$expected_hex" ]]; then
    echo "error: unexpected size for '$sym' in $so_path (expected $expected_dec bytes, got '${sym_size:-missing}')" >&2
    exit 1
  fi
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

if ! pkg-config --exists Qt5Core; then
  echo "error: Qt5Core pkg-config file not found (install qtbase5-dev)" >&2
  exit 1
fi

mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd)"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/headless-shims.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

read -r -a qt_cflags <<< "$(pkg-config --cflags Qt5Core)"
read -r -a qt_libs <<< "$(pkg-config --libs Qt5Core)"
forbidden_qt_deps=("Qt5Network" "Qt5Widgets" "Qt5Gui" "libX11" "libGL" "harfbuzz" "freetype")

echo "[1/8] Building libQtSolutions_SingleApplication-head.so (Qt5Core only, POSIX AF_UNIX)..."
moc_cpp="$tmp_dir/moc_headless_singleapp.cpp"
"$moc_bin" "$script_dir/headless_singleapp.hpp" -o "$moc_cpp"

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
assert_no_forbidden_needed "$singleapp_so" "${forbidden_qt_deps[@]}"

echo "[2/8] Building libQtSolutions_Service-head.so (Qt5Core only, foreground lifecycle)..."
service_so="$out_dir/libQtSolutions_Service-head.so"
g++ -O2 -std=c++11 -Wall -Wextra -fPIC -shared \
  -I"$script_dir" \
  "${qt_cflags[@]}" \
  -Wl,-soname,libQtSolutions_Service-head.so \
  -Wl,--no-undefined \
  -o "$service_so" \
  "$script_dir/headless_service.cpp" \
  "${qt_libs[@]}"

required_service_syms=(
  "_ZN13QtServiceBase14processCommandEi"
  "_ZN13QtServiceBase14setStartupTypeEN19QtServiceController11StartupTypeE"
  "_ZN13QtServiceBase15setServiceFlagsE6QFlagsINS_11ServiceFlagEE"
  "_ZN13QtServiceBase21setServiceDescriptionERK7QString"
  "_ZN13QtServiceBase4execEv"
  "_ZN13QtServiceBase4stopEv"
  "_ZN13QtServiceBase5pauseEv"
  "_ZN13QtServiceBase6resumeEv"
  "_ZN13QtServiceBaseC2EiPPcRK7QString"
  "_ZN13QtServiceBaseD2Ev"
  "_ZNK13QtServiceBase12serviceFlagsEv"
  "_ZTI13QtServiceBase"
  "_ZTV13QtServiceBase"
  "_ZNK13QtServiceBase11serviceNameEv"
  "_ZNK13QtServiceBase18serviceDescriptionEv"
  "_ZNK13QtServiceBase11startupTypeEv"
  "_ZN13QtServiceBase8instanceEv"
  "_ZN13QtServiceBase10logMessageERK7QStringNS_11MessageTypeEijRK10QByteArray"
  "_ZN20QtServiceBasePrivate8instanceE"
)
for sym in "${required_service_syms[@]}"; do
  assert_exported_symbol "$service_so" "$sym"
done
assert_symbol_size_x86_64 "$service_so" "_ZTV13QtServiceBase" "88" "0x58"
assert_no_forbidden_needed "$service_so" "${forbidden_qt_deps[@]}"

echo "[3/8] Building libX11.so.6 stub..."
x11_so="$out_dir/libX11.so.6"
gcc -O2 -Wall -Wextra -fPIC -shared \
  -Wl,-soname,libX11.so.6 \
  -Wl,--no-undefined \
  -o "$x11_so" \
  "$script_dir/headless_x11.c"

for sym in XOpenDisplay XCloseDisplay XFree XSetErrorHandler XSetIOErrorHandler XSync; do
  assert_exported_symbol "$x11_so" "$sym"
done
assert_only_allowed_needed "$x11_so" '^libc\.so'

echo "[4/8] Building libXtst.so.6 stub..."
xtst_so="$out_dir/libXtst.so.6"
gcc -O2 -Wall -Wextra -fPIC -shared \
  -Wl,-soname,libXtst.so.6 \
  -Wl,--no-undefined \
  -o "$xtst_so" \
  "$script_dir/headless_xtst.c"

for sym in XRecordAllocRange XRecordCreateContext XRecordDisableContext XRecordEnableContext XRecordFreeData; do
  assert_exported_symbol "$xtst_so" "$sym"
done
assert_only_allowed_needed "$xtst_so" '^libc\.so'

echo "[5/8] Building libgio-2.0.so.0 stub..."
gio_so="$out_dir/libgio-2.0.so.0"
glib_link_args=()
if pkg-config --exists glib-2.0; then
  read -r -a glib_link_args <<< "$(pkg-config --libs glib-2.0)"
else
  glib_link_args=(-l:libglib-2.0.so.0)
fi
gcc -O2 -Wall -Wextra -fPIC -shared \
  -Wl,-soname,libgio-2.0.so.0 \
  -Wl,--no-undefined \
  -o "$gio_so" \
  "$script_dir/headless_gio.c" \
  "${glib_link_args[@]}"

required_gio_syms=(
  "g_app_info_get_default_for_type"
  "g_app_info_get_default_for_uri_scheme"
  "g_app_info_launch"
  "g_dbus_error_strip_remote_error"
  "g_dbus_proxy_new_for_bus_sync"
  "g_desktop_app_info_get_filename"
  "g_desktop_app_info_get_string"
  "g_desktop_app_info_has_key"
  "g_desktop_app_info_new_from_filename"
  "g_file_info_get_content_type"
  "g_file_new_for_path"
  "g_file_new_for_uri"
  "g_file_query_info"
)
for sym in "${required_gio_syms[@]}"; do
  assert_exported_symbol "$gio_so" "$sym"
done
assert_only_allowed_needed "$gio_so" '^libc\.so' '^libglib-2\.0\.so'

echo "[6/8] Building libgobject-2.0.so.0 stub..."
gobject_so="$out_dir/libgobject-2.0.so.0"
gcc -O2 -Wall -Wextra -fPIC -shared \
  -Wl,-soname,libgobject-2.0.so.0 \
  -Wl,--no-undefined \
  -o "$gobject_so" \
  "$script_dir/headless_gobject.c"

for sym in g_object_unref g_signal_connect_data; do
  assert_exported_symbol "$gobject_so" "$sym"
done
assert_only_allowed_needed "$gobject_so" '^libc\.so'

echo "[7/8] Building libmalloc_trim.so preload helper..."
trim_so="$out_dir/libmalloc_trim.so"
gcc -O2 -Wall -Wextra -fPIC -shared \
  -Wl,-soname,libmalloc_trim.so \
  -Wl,--as-needed \
  -Wl,--no-undefined \
  -o "$trim_so" \
  "$script_dir/malloc_trim_preload.c" \
  -lpthread

assert_only_allowed_needed "$trim_so" '^libc\.so' '^libpthread\.so'
if ! readelf -SW "$trim_so" | grep -q '\.init_array'; then
  echo "error: missing .init_array constructor section in $trim_so" >&2
  exit 1
fi

if [[ -n "$icudata_src" ]]; then
  echo "[8/8] Shrinking libicudata.so.72.1..."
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
  echo "[8/8] Skipping libicudata.so.72.1 (--icudata-src not provided)."
fi

echo "Built headless shims in $out_dir:"
ls -lh "$out_dir"
