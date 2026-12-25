#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=init-atrust-runtime.sh
source "${SCRIPT_DIR}/init-atrust-runtime.sh"

fail() { echo "build-oci-tar: $*" >&2; exit 1; }
usage() {
  cat <<'USAGE'
Usage: bash scripts/build-oci-tar.sh [--output <tar>] [--supervisor-bin <path>]
       [--compression <gzip|zstd|zstd-ultra>]
       [--experimental-prune-plugins <comma-separated-so-names>]
       [--experimental-prune-dead-libs]
       [--experimental-headless-shims <dir>]
       (--atrust-deb <deb> | --atrust-url <https-url>) --accept-upstream-license [--sha256 <hex>]
       OR --from-root <trusted initialized runtime directory>
Requires an x86-64 Linux build host with chroot privileges. For local use only.
USAGE
}

output="${SCRIPT_DIR}/../dist/atrust-lite-oci.tar"
from_root=''
supervisor_bin=''
compression='gzip'
experimental_prune_plugins=''
experimental_prune_dead_libs=0
experimental_headless_shims=''
init_args=()
while (($#)); do
  case "$1" in
    --output|--from-root|--supervisor-bin|--compression|--experimental-prune-plugins|--experimental-headless-shims|--atrust-deb|--atrust-url|--sha256)
      [[ -n "${2:-}" ]] || fail "missing value for $1"
      case "$1" in
        --output) output="$2" ;;
        --from-root) from_root="$(realpath -e -- "$2")" ;;
        --supervisor-bin) supervisor_bin="$2" ;;
        --compression) compression="$2" ;;
        --experimental-prune-plugins) experimental_prune_plugins="$2" ;;
        --experimental-headless-shims) experimental_headless_shims="$(realpath -e -- "$2")" ;;
        *) init_args+=("$1" "$2") ;;
      esac
      shift 2 ;;
    --experimental-prune-dead-libs) experimental_prune_dead_libs=1; shift ;;
    --accept-upstream-license) init_args+=("$1"); shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done
case "$compression" in
  gzip) compression_cmd='gzip' ;;
  zstd|zstd-ultra) compression_cmd='zstd' ;;
  *) fail "unsupported --compression value: $compression (expected gzip, zstd, or zstd-ultra)" ;;
esac
[[ "$(uname -m)" == x86_64 && "$(uname -s)" == Linux ]] || fail 'requires Linux amd64'
[[ $EUID == 0 ]] || fail 'run as root for staged chroot validation'
for cmd in chroot python3 readelf tar sha256sum ldd "$compression_cmd"; do
  command -v "$cmd" >/dev/null || fail "missing required command: $cmd"
done
unset LD_PRELOAD LD_LIBRARY_PATH
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
root="${work}/rootfs"
layout="${work}/oci"
blobs="${layout}/blobs/sha256"
vpn=/usr/share/sangfor/aTrust
bin="${vpn}/resources/bin"
supervisor=/opt/atrust-lite/atrust-lite-supervisor
loader=/lib64/ld-linux-x86-64.so.2

if [[ -n "$from_root" ]]; then
  ((${#init_args[@]} == 0)) || fail '--from-root cannot be combined with package options'
  [[ "$from_root" != / && -f "${from_root}${bin}/libaTrustSDK.so" ]] || fail 'expected an initialized runtime root'
  [[ "$work/" != "$from_root/"* ]] || fail 'temporary directory must be outside the source root'
  mkdir -m 0755 "$root"
  # Do not even stage bind mounts, live pseudo-filesystems or persisted sessions.
  tar -C "$from_root" --one-file-system --exclude=./proc --exclude=./sys --exclude=./dev \
    --exclude=./root --exclude=./home/sangfor/.aTrust --exclude=./usr/share/sangfor/.aTrust \
    --exclude=./tmp --exclude=./run --exclude=./var/log --exclude=./etc/hosts \
    --exclude=./etc/resolv.conf -cf - . | tar -C "$root" -xf -
  for dir in etc usr usr/lib usr/lib/x86_64-linux-gnu opt opt/atrust-lite home home/sangfor usr/share usr/share/sangfor var lib lib64 bin; do
    [[ ! -L "$root/$dir" ]] || fail "unexpected symlink in runtime root: $dir"
  done
  if [[ ! -f "$root/usr/lib/x86_64-linux-gnu/xtables/libxt_mark.so" && ! -f "$root/usr/lib/xtables/libxt_mark.so" ]]; then
    copy_xtables_plugins "$root"
  fi
  install_iptables_hooks "$root"
  # Older roots copied the final targets but not merged-/usr or alternatives links.
  if [[ -L "$root$loader" && -f "$root/usr/lib/x86_64-linux-gnu/${loader##*/}" ]]; then
    ln -sfn "/usr/lib/x86_64-linux-gnu/${loader##*/}" "$root$loader"
  fi
  if [[ -L "$root/bin/sh" && -f "$root/usr/bin/dash" ]]; then
    ln -sfn /usr/bin/dash "$root/bin/sh"
  fi
  if [[ -L "$root/usr/bin/awk" ]]; then
    for awk in mawk gawk; do
      if [[ -f "$root/usr/bin/$awk" ]]; then ln -sfn "$awk" "$root/usr/bin/awk"; break; fi
    done
  fi
else
  bash "${SCRIPT_DIR}/init-atrust-runtime.sh" --output-root "$root" "${init_args[@]}"
fi

install -d -m 0755 "${root}/opt/atrust-lite"
rm -f "${root}${supervisor}"
if [[ -n "$supervisor_bin" ]]; then
  install -m 0755 "$supervisor_bin" "${root}${supervisor}"
else
  bash "${SCRIPT_DIR}/build-atrust-lite-supervisor.sh" --runtime-root "$root" --output "${root}${supervisor}"
fi
copy_non_glibc_deps "$root" "${root}${supervisor}"

apply_headless_shims() {
  local shims_dir="$1"
  local usr_lib="${root}/usr/lib/x86_64-linux-gnu"
  local lib_dir="${root}/lib/x86_64-linux-gnu"
  local bin_dir="${root}${bin}"
  local shim_src dst target_base

  shim_src="${shims_dir}/libQtSolutions_SingleApplication-head.so"
  if [[ -f "$shim_src" && -d "$bin_dir" ]]; then
    rm -f -- "${bin_dir}/libQtSolutions_SingleApplication-head.so"
    install -m 0755 "$shim_src" "${bin_dir}/libQtSolutions_SingleApplication-head.so"
    for gui_tool in SdpProgress linuxHelper visitHistory; do
      rm -rf -- "${bin_dir}/${gui_tool}"
    done
    echo "experimental-headless-shims: installed SingleApplication shim and removed GUI helpers" >&2
  fi

  shim_src="${shims_dir}/libQtSolutions_Service-head.so"
  if [[ -f "$shim_src" && -d "$bin_dir" ]]; then
    rm -f -- "${bin_dir}/libQtSolutions_Service-head.so"
    install -m 0755 "$shim_src" "${bin_dir}/libQtSolutions_Service-head.so"
    echo "experimental-headless-shims: installed libQtSolutions_Service-head.so shim" >&2
  fi

  shim_src="${shims_dir}/libicudata.so.72.1"
  if [[ -f "$shim_src" && ( -f "${usr_lib}/libicudata.so.72.1" || -L "${usr_lib}/libicudata.so.72.1" || -f "${lib_dir}/libicudata.so.72.1" ) ]]; then
    install -d -m 0755 "$usr_lib"
    rm -f -- "${usr_lib}/libicudata.so.72.1" "${lib_dir}/libicudata.so.72.1"
    install -m 0644 "$shim_src" "${usr_lib}/libicudata.so.72.1"
    echo "experimental-headless-shims: installed libicudata.so.72.1 shim" >&2
  fi

  local soname
  for soname in libX11.so.6 libXtst.so.6 libgio-2.0.so.0 libgobject-2.0.so.0; do
    shim_src="${shims_dir}/${soname}"
    [[ -f "$shim_src" ]] || continue
    dst="${usr_lib}/${soname}"
    if [[ ! -e "$dst" && ! -L "$dst" && ! -e "${lib_dir}/${soname}" && ! -L "${lib_dir}/${soname}" ]]; then
      continue
    fi
    install -d -m 0755 "$usr_lib"
    target_base=''
    if [[ -L "$dst" ]]; then
      target_base="$(basename -- "$(readlink "$dst")")"
    elif [[ -L "${lib_dir}/${soname}" ]]; then
      target_base="$(basename -- "$(readlink "${lib_dir}/${soname}")")"
    fi
    case "$target_base" in
      "${soname}."*) ;;
      *) target_base='' ;;
    esac
    rm -f -- "${usr_lib}/${soname}."* "${lib_dir}/${soname}" "${lib_dir}/${soname}."*
    if [[ -n "$target_base" ]]; then
      install -m 0644 "$shim_src" "${usr_lib}/${target_base}"
      ln -sfn "$target_base" "$dst"
    else
      rm -f -- "$dst"
      install -m 0644 "$shim_src" "$dst"
    fi
    echo "experimental-headless-shims: installed ${soname} shim" >&2
  done

  shim_src="${shims_dir}/libmalloc_trim.so"
  if [[ -f "$shim_src" ]]; then
    install -d -m 0755 "${root}/opt/atrust-lite"
    rm -f -- "${root}/opt/atrust-lite/libmalloc_trim.so"
    install -m 0755 "$shim_src" "${root}/opt/atrust-lite/libmalloc_trim.so"
    echo "experimental-headless-shims: installed libmalloc_trim.so preload shim" >&2
  fi
}

# Zero-risk image slimming: remove known-unmapped Sangfor GUI/diagnostic tools,
# trim gconv to common encodings, optionally prune dead legacy Sangfor libs,
# optionally prune explicitly requested non-core plugins, optionally install
# headless replacement shims (before BFS so orphaned GUI/graphics libraries
# cascade-prune), remove unreferenced system libs outside the DT_NEEDED/dlopen
# allowlist, and deduplicate merged-/usr /lib copies into relative symlinks.
prune_unused_sangfor_files "$root"
if [[ "$experimental_prune_dead_libs" == 1 ]]; then
  prune_dead_sangfor_libs "$root"
fi
prune_gconv_modules "$root"
if [[ -n "$experimental_prune_plugins" ]]; then
  prune_experimental_plugins "$root" "$experimental_prune_plugins"
fi
if [[ -n "$experimental_headless_shims" ]]; then
  apply_headless_shims "$experimental_headless_shims"
fi
prune_unreferenced_system_libs "$root" "$supervisor"
dedupe_merged_usr_libs "$root"

# Recreate whole directories (including dotfiles); never follow resolver symlinks.
rm -rf "$root/root" "$root/home/sangfor/.aTrust" "$root/usr/share/sangfor/.aTrust" \
  "$root/tmp" "$root/run" "$root/var/log" "$root/etc/hosts" "$root/etc/resolv.conf" "$root/etc/hostname"
install -d -m 0700 "$root/root"
install -d -m 1777 "$root/tmp"
install -d -m 0755 "$root/dev" "$root/proc" "$root/sys" "$root/run" "$root/var/log" "$root/usr/share/sangfor/.aTrust"
printf '127.0.0.1 localhost\n' >"$root/etc/hosts"
printf 'localhost\n' >"$root/etc/hostname"
printf 'options ndots:1 timeout:1 attempts:1\n' >"$root/etc/resolv.conf"

# Host ldd can silently find missing libraries outside the image. Ask only the
# staged loader, with the same library search path as the final OCI entrypoint.
libpath="${vpn}:${bin}:${vpn}/resources/lib"
check_elf() {
  local elf="$1" dynamic
  dynamic="$(LC_ALL=C readelf -dW "${root}${elf}")" || fail "invalid ELF: ${elf}"
  # Some releases ship a statically linked Go tunnel.
  if [[ "$dynamic" == *'(NEEDED)'* ]]; then
    chroot "$root" "$loader" --library-path "$libpath" --list "$elf" >/dev/null || fail "unresolved ELF: ${elf}"
  fi
}
for elf in "${bin}/libaTrustSDK.so" "${bin}/plugins/aTrustCore/libaTrustCore.so" \
  "${bin}/aTrustAgent" "${bin}/aTrustXtunnel-64" "$supervisor"; do
  check_elf "$elf"
done
for plugin in "${root}${bin}/plugins/aTrustCore/"*.so; do
  [[ -f "$plugin" ]] || continue
  check_elf "${plugin#${root}}"
done
if [[ -f "${root}/opt/atrust-lite/libmalloc_trim.so" ]]; then
  check_elf /opt/atrust-lite/libmalloc_trim.so
fi
leaked_state="$(find "$root" \( -type f \( -name 'helper.env' -o -name 'helper.env.*' -o -name 'connected.request' -o -name 'socks-gate.state' -o -name 'Cookies.txt' \) -o -type d -name '.atrust-lite' \) -print)"
[[ -z "$leaked_state" ]] || fail "refusing to package runtime state/credentials found in staged root: ${leaked_state}"

chroot "$root" /bin/sh -ec '
  test -x "$1/aTrustAgent" && test -x "$1/aTrustXtunnel-64" && test -x "$2" || exit 1
  test -x /usr/local/bin/detect-iptables.sh && test -x /usr/sbin/iptables && test -x /usr/sbin/ip6tables && test -x /usr/sbin/ip6tables-legacy || exit 1
  test -x /usr/sbin/xtables-nft-multi || test -x /usr/sbin/xtables-legacy-multi || exit 1
  /bin/sh -n /usr/local/bin/detect-iptables.sh /usr/sbin/xtables-echook-multi || exit 1
  test -f /usr/lib/x86_64-linux-gnu/xtables/libxt_mark.so || test -f /usr/lib/xtables/libxt_mark.so
  test -f /usr/lib/x86_64-linux-gnu/xtables/libxt_multiport.so || test -f /usr/lib/xtables/libxt_multiport.so
' sh "$bin" "$supervisor" || fail 'missing runtime executable, xtables backend, libxt_mark.so, or libxt_multiport.so'
for backend in /usr/sbin/xtables-nft-multi /usr/sbin/xtables-legacy-multi; do
  if [[ -x "$root$backend" ]]; then check_elf "$backend"; fi
done
for dir in /usr/lib/x86_64-linux-gnu/xtables /usr/lib/xtables; do
  for plugin in libxt_mark.so libxt_multiport.so; do
    if [[ -f "$root$dir/$plugin" ]]; then check_elf "$dir/$plugin"; fi
  done
done

mkdir -p "$blobs" "$(dirname "$output")"
tar --numeric-owner -C "$root" -cf "$work/layer.tar" .
diff_id="$(sha256sum "$work/layer.tar" | awk '{print $1}')"
if [[ "$compression" == zstd ]]; then
  zstd -19 --long=27 -T0 --rm "$work/layer.tar"
  compressed_layer="$work/layer.tar.zst"
  layer_media_kind='layer.v1.tar+zstd'
elif [[ "$compression" == zstd-ultra ]]; then
  zstd --ultra -22 --long=27 -T0 --rm "$work/layer.tar"
  compressed_layer="$work/layer.tar.zst"
  layer_media_kind='layer.v1.tar+zstd'
else
  gzip -n -9 "$work/layer.tar"
  compressed_layer="$work/layer.tar.gz"
  layer_media_kind='layer.v1.tar+gzip'
fi
layer="$(sha256sum "$compressed_layer" | awk '{print $1}')"
mv "$compressed_layer" "$blobs/$layer"
python3 - "$layout" "$layer" "$diff_id" "$vpn" "$supervisor" "$layer_media_kind" <<'PY'
import hashlib, json, pathlib, sys
layout, layer, diff_id, vpn, supervisor, layer_media_kind = sys.argv[1:]
layout = pathlib.Path(layout)
blobs = layout / 'blobs/sha256'
resources = vpn + '/resources'
bin_dir = resources + '/bin'
platform = {'os': 'linux', 'architecture': 'amd64'}

def descriptor(kind, digest):
    return {'mediaType': 'application/vnd.oci.image.' + kind, 'digest': 'sha256:' + digest,
            'size': (blobs / digest).stat().st_size}

def blob(kind, obj):
    data = json.dumps(obj, separators=(',', ':')).encode()
    digest = hashlib.sha256(data).hexdigest()
    (blobs / digest).write_bytes(data)
    return descriptor(kind, digest)

config = blob('config.v1+json', {
    **platform, 'rootfs': {'type': 'layers', 'diff_ids': ['sha256:' + diff_id]},
    'config': {
        'Entrypoint': [supervisor, 'run'], 'WorkingDir': bin_dir, 'StopSignal': 'SIGTERM',
        'Env': ['PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
                'HOME=/root', 'USER=root', 'LOGNAME=root',
                f'LD_LIBRARY_PATH={vpn}:{bin_dir}:{resources}/lib', 'SANGFOR_ROOT=/usr/share/sangfor',
                f'VPN_ROOT={vpn}', f'VPN_RESOURCES={resources}', f'VPN_BIN={bin_dir}', f'VPN_CONF={resources}/conf',
                'ATRUST_STATE_DIR=/root/.atrust-lite', 'ATRUST_AUTO_DETECT_IPTABLES=1',
                'ATRUST_SOCKS_GATE_SELF_MANAGE=1', 'ATRUST_HELPER_REQUIRE_TOKEN=1',
                'ATRUST_DNS_FACADE_SELF_REDIRECT=0', 'ATRUST_SOCKS_IO_TIMEOUT_SECONDS=660',
                'ATRUST_AGENT_MALLOC_ARENA_MAX=2', 'ATRUST_AGENT_MALLOC_MMAP_THRESHOLD=16384',
                'ATRUST_AGENT_MALLOC_TRIM_THRESHOLD=131072', 'ATRUST_AGENT_MALLOC_TOP_PAD=65536',
                'ATRUST_XTUNNEL_MALLOC_ARENA_MAX=2',
                'ATRUST_LOG_TRIM_ENABLED=1',
                'ECHACK_NOWARN=1'],
        'Volumes': {'/root': {}, '/usr/share/sangfor/.aTrust': {}}
    }
})
manifest = blob('manifest.v1+json', {'schemaVersion': 2, 'mediaType': 'application/vnd.oci.image.manifest.v1+json',
                                   'config': config, 'layers': [descriptor(layer_media_kind, layer)]})
(layout / 'oci-layout').write_text(json.dumps({'imageLayoutVersion': '1.0.0'}))
(layout / 'index.json').write_text(json.dumps({'schemaVersion': 2, 'mediaType': 'application/vnd.oci.image.index.v1+json',
                                             'manifests': [{**manifest, 'platform': platform}]}))
PY
tar -C "$layout" -cf "$work/image.tar" oci-layout index.json blobs
mv -f "$work/image.tar" "$output"
echo "Created local OCI image: $output"
