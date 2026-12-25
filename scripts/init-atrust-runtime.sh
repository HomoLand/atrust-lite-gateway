#!/bin/bash
set -euo pipefail

# Shared with build-oci-tar.sh for previously initialized roots. Never replace
# their glibc baseline with the compiler host's loader or C runtime.
copy_non_glibc_deps() {
  local root="$1" dep
  shift
  LC_ALL=C ldd "$@" | awk '/=> \// {print $3}' | sort -u | while IFS= read -r dep; do
    case "${dep##*/}" in
      libc.so.*|ld-linux*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|libresolv.so.*|libnss_*.so.*|libutil.so.*) continue ;;
    esac
    install -d -m 0755 "${root}$(dirname "${dep}")"
    rm -f "${root}${dep}"
    cp -aL "${dep}" "${root}${dep}"
  done
}

copy_xtables_plugins() {
  local root="$1" dir
  for dir in /usr/lib/x86_64-linux-gnu/xtables /usr/lib/xtables; do
    [[ -d "${dir}" ]] || continue
    install -d -m 0755 "${root}${dir}"
    cp -a "${dir}/." "${root}${dir}/"
    copy_non_glibc_deps "${root}" "${dir}"/*.so
  done
}

install_iptables_hooks() {
  local root="$1" exec_path
  install -d -m 0755 "${root}/usr/local/bin" "${root}/usr/sbin"
  cat >"${root}/usr/local/bin/detect-iptables.sh" <<'EOF'
#!/bin/sh
set -eu
iptables_type=legacy
if [ -z "${IPTABLES_LEGACY:-}" ] &&
   [ -z "$(xtables-legacy-multi iptables-save 2>/dev/null || true)" ] &&
   xtables-nft-multi iptables-save >/dev/null 2>&1 &&
   xtables-nft-multi iptables -A INPUT -j ACCEPT >/dev/null 2>&1 &&
   xtables-nft-multi iptables -D INPUT -j ACCEPT >/dev/null 2>&1; then
  iptables_type=nft
fi
echo "$iptables_type" >/etc/iptables-type
for exec in \
  /usr/sbin/iptables /usr/sbin/iptables-legacy /usr/sbin/iptables-nft \
  /usr/sbin/iptables-save /usr/sbin/iptables-legacy-save /usr/sbin/iptables-nft-save \
  /usr/sbin/iptables-restore /usr/sbin/iptables-legacy-restore /usr/sbin/iptables-nft-restore \
  /usr/sbin/ip6tables /usr/sbin/ip6tables-legacy /usr/sbin/ip6tables-nft \
  /usr/sbin/ip6tables-save /usr/sbin/ip6tables-legacy-save /usr/sbin/ip6tables-nft-save \
  /usr/sbin/ip6tables-restore /usr/sbin/ip6tables-legacy-restore /usr/sbin/ip6tables-nft-restore; do
  ln -sf /usr/sbin/xtables-echook-multi "$exec"
done
echo "export ECHACK_NOWARN=1"
EOF
  chmod 0755 "${root}/usr/local/bin/detect-iptables.sh"

  cat >"${root}/usr/sbin/xtables-echook-multi" <<'EOF'
#!/bin/sh
name="$(basename "$0")"
iptables_type="$(cat /etc/iptables-type 2>/dev/null || echo legacy)"
xtables_multi="xtables-${iptables_type}-multi"

if [ -z "${ECHACK_NOWARN:-}" ]; then
  echo "# warning: using ${iptables_type} iptables through aTrust lite hook" >&2
fi

case "$name" in
  iptables|iptables-legacy|iptables-nft)
    [ "$*" = "-t filter -A SANGFOR_VIRTUAL -j DROP" ] && exit 0
    case "$*" in
      "-t filter -A OUTPUT -j ATRUST_BLOCK_DNS"|"-A OUTPUT -j ATRUST_BLOCK_DNS")
        "$xtables_multi" iptables -t filter -C OUTPUT -j ATRUST_BLOCK_DNS >/dev/null 2>&1 && exit 0
        ;;
    esac
    subcommand=iptables
    ;;
  iptables-save|iptables-nft-save|iptables-legacy-save)
    subcommand=iptables-save
    ;;
  iptables-restore|iptables-nft-restore|iptables-legacy-restore)
    sed -E 's/ -j DNAT --to-destination 127\.0\.0\.1:4440$/ -j REDIRECT --to-ports 4440/' | "$xtables_multi" iptables-restore "$@"
    exit $?
    ;;
  ip6tables|ip6tables-legacy|ip6tables-nft)
    subcommand=ip6tables
    ;;
  ip6tables-save|ip6tables-nft-save|ip6tables-legacy-save)
    subcommand=ip6tables-save
    ;;
  ip6tables-restore|ip6tables-nft-restore|ip6tables-legacy-restore)
    subcommand=ip6tables-restore
    ;;
  *)
    echo "unknown xtables hook subcommand: $name" >&2
    exit 1
    ;;
esac

exec "$xtables_multi" "$subcommand" "$@"
EOF
  chmod 0755 "${root}/usr/sbin/xtables-echook-multi"

  for exec_path in \
    /usr/sbin/iptables /usr/sbin/iptables-legacy /usr/sbin/iptables-nft \
    /usr/sbin/iptables-save /usr/sbin/iptables-legacy-save /usr/sbin/iptables-nft-save \
    /usr/sbin/iptables-restore /usr/sbin/iptables-legacy-restore /usr/sbin/iptables-nft-restore \
    /usr/sbin/ip6tables /usr/sbin/ip6tables-legacy /usr/sbin/ip6tables-nft \
    /usr/sbin/ip6tables-save /usr/sbin/ip6tables-legacy-save /usr/sbin/ip6tables-nft-save \
    /usr/sbin/ip6tables-restore /usr/sbin/ip6tables-legacy-restore /usr/sbin/ip6tables-nft-restore; do
    ln -sf /usr/sbin/xtables-echook-multi "${root}${exec_path}"
  done
}

prune_unused_sangfor_files() {
  local root="$1"
  local bin_dir="${root}/usr/share/sangfor/aTrust/resources/bin"
  [[ -d "${bin_dir}" ]] || return 0
  local entry
  for entry in \
    aTrustClientTools \
    aTrustDiagnosisTool \
    aTrustTray2 \
    ConfigUpgrade \
    PkcsLogin \
    LogCollectionTool \
    plugin-daemon \
    libAuthCore.a; do
    rm -rf -- "${bin_dir}/${entry}"
  done
  find "${bin_dir}" -maxdepth 1 \( -type f -o -type l \) -name 'libtcmalloc.so*' -exec rm -f -- {} +
}

prune_dead_sangfor_libs() {
  local root="$1"
  local bin_dir="${root}/usr/share/sangfor/aTrust/resources/bin"
  [[ -d "${bin_dir}" ]] || return 0
  local entry target removed=0 saved_bytes=0 file_bytes
  for entry in \
    libnss3.so \
    libfreeblpriv3.so \
    libnssckbi.so \
    libssl3.so \
    libnspr4.so \
    libsoftokn3.so \
    libsmime3.so \
    libnssutil3.so \
    libnssdbm3.so \
    libplc4.so \
    libplds4.so \
    libfreebl3.so \
    libSkfApi.so \
    pkcs11.so \
    libp11.so.3 \
    libp11.so.3.5.0 \
    skf.so \
    libaTrustControllerCheck.so \
    libfruit.so \
    libip4tc.so.0 \
    libQtSolutions_LockedFile-head.so \
    libsfcore.a \
    gtk_launch; do
    target="${bin_dir}/${entry}"
    if [[ -f "${target}" || -L "${target}" ]]; then
      file_bytes=0
      if [[ -f "${target}" && ! -L "${target}" ]]; then
        file_bytes="$(stat -c '%s' -- "${target}" 2>/dev/null || echo 0)"
      fi
      rm -f -- "${target}"
      removed=$((removed + 1))
      saved_bytes=$((saved_bytes + file_bytes))
    fi
  done
  if ((removed > 0)); then
    awk -v count="${removed}" -v bytes="${saved_bytes}" \
      'BEGIN { printf "experimental-prune-dead-libs: removed %d dead Sangfor file(s) (%.2f MiB raw)\n", count, bytes / (1024 * 1024) }' >&2
  fi
}

prune_gconv_modules() {
  local root="$1"
  local dir entry base
  for dir in \
    "${root}/usr/lib/x86_64-linux-gnu/gconv" \
    "${root}/lib/x86_64-linux-gnu/gconv"; do
    [[ -d "${dir}" && ! -L "${dir}" ]] || continue
    for entry in "${dir}"/*; do
      [[ -e "${entry}" || -L "${entry}" ]] || continue
      base="${entry##*/}"
      case "${base}" in
        gconv-modules*|UTF-16.so|UTF-32.so|ISO8859-1.so|GBK.so|GB18030.so|CP1252.so|UNICODE.so|BIG5.so)
          ;;
        *)
          rm -rf -- "${entry}"
          ;;
      esac
    done
  done
}

dedupe_merged_usr_libs() {
  local root="$1"
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "${root}" <<'PY'
import hashlib
import os
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
lib_dir = root / "lib" / "x86_64-linux-gnu"
usr_dir = root / "usr" / "lib" / "x86_64-linux-gnu"
if not lib_dir.is_dir() or lib_dir.is_symlink() or not usr_dir.is_dir() or usr_dir.is_symlink():
    raise SystemExit(0)

def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def is_elf(path: pathlib.Path) -> bool:
    try:
        with path.open("rb") as f:
            return f.read(4) == b"\x7fELF"
    except OSError:
        return False

count = 0
elf_aligned = 0
saved_bytes = 0
for lib_file in sorted(lib_dir.rglob("*")):
    if lib_file.is_symlink() or not lib_file.is_file():
        continue
    rel = lib_file.relative_to(lib_dir)
    usr_file = usr_dir / rel
    if usr_file.is_symlink() or not usr_file.is_file():
        continue
    lib_st = lib_file.stat()
    usr_st = usr_file.stat()
    if lib_st.st_ino == usr_st.st_ino and lib_st.st_dev == usr_st.st_dev:
        continue
    rel_target = os.path.relpath(usr_file, lib_file.parent)
    if lib_st.st_size == usr_st.st_size and sha256_file(lib_file) == sha256_file(usr_file):
        lib_file.unlink()
        lib_file.symlink_to(rel_target)
        count += 1
        saved_bytes += lib_st.st_size
    elif is_elf(lib_file) and is_elf(usr_file):
        # Consolidate Debian patch-skewed regular ELF copies (e.g. libc.so.6).
        # Keep the newer mtime; on tie keep the /lib side.
        if lib_st.st_mtime_ns >= usr_st.st_mtime_ns:
            os.replace(lib_file, usr_file)
            saved_bytes += usr_st.st_size
        else:
            lib_file.unlink()
            saved_bytes += lib_st.st_size
        lib_file.symlink_to(rel_target)
        count += 1
        elf_aligned += 1

if count:
    suffix = f" ({elf_aligned} ELF patch-aligned)" if elf_aligned else ""
    print(f"deduped {count} merged-/usr library file(s){suffix} ({saved_bytes / (1024 * 1024):.2f} MiB raw)", file=sys.stderr)
PY
}

prune_experimental_plugins() {
  local root="$1"
  local csv="$2"
  local bin_dir="${root}/usr/share/sangfor/aTrust/resources/bin"
  local plugin_dir="${bin_dir}/plugins/aTrustCore"
  [[ -n "${csv}" ]] || return 0
  local IFS=','
  local -a names=()
  read -r -a names <<<"${csv}"
  local name target removed=0
  for name in "${names[@]}"; do
    [[ "${name}" =~ ^[A-Za-z0-9._+-]+\.so$ ]] || {
      echo "prune_experimental_plugins: invalid plugin filename: ${name}" >&2
      return 1
    }
    case "${name}" in
      libaTrustCore.so|libaTrustAuth.so|libaTrustApplication.so|libaTrustStorage.so|libaTrustEnvReportor.so|libaTrustEnvChecker.so)
        echo "prune_experimental_plugins: refusing to remove core plugin: ${name}" >&2
        return 1
        ;;
    esac
    target=""
    if [[ -f "${plugin_dir}/${name}" || -L "${plugin_dir}/${name}" ]]; then
      target="${plugin_dir}/${name}"
    elif [[ ( "${name}" == "libApprovalSDK.so" || "${name}" == "libeaio_stub.so" || "${name}" == "libDefenserUpdate.so" ) && ( -f "${bin_dir}/${name}" || -L "${bin_dir}/${name}" ) ]]; then
      target="${bin_dir}/${name}"
    fi
    if [[ -n "${target}" ]]; then
      rm -f -- "${target}"
      echo "experimental-prune-plugins: removed ${target#${root}}" >&2
      removed=$((removed + 1))
      if [[ "${name}" == "libEAIOSDKWrapper.so" && ( -f "${bin_dir}/libeaio_stub.so" || -L "${bin_dir}/libeaio_stub.so" ) ]]; then
        rm -f -- "${bin_dir}/libeaio_stub.so"
        echo "experimental-prune-plugins: removed /usr/share/sangfor/aTrust/resources/bin/libeaio_stub.so (exclusive dep of libEAIOSDKWrapper.so)" >&2
        removed=$((removed + 1))
      fi
    else
      echo "experimental-prune-plugins: plugin not present, skipped: ${name}" >&2
    fi
  done
  echo "experimental-prune-plugins: removed ${removed} plugin(s)" >&2
}

prune_unreferenced_system_libs() {
  local root="$1"
  local supervisor_rel="$2"
  command -v python3 >/dev/null 2>&1 || return 0
  command -v readelf >/dev/null 2>&1 || return 0
  python3 - "${root}" "${supervisor_rel}" <<'PY'
import collections
import fnmatch
import os
import pathlib
import re
import shutil
import subprocess
import sys

root = pathlib.Path(sys.argv[1]).resolve()
supervisor_rel = sys.argv[2].lstrip("/")

bundled_bin = root / "usr" / "share" / "sangfor" / "aTrust" / "resources" / "bin"
has_bundled_openssl11 = (
    (bundled_bin / "libssl.so.1.1").is_file()
    and (bundled_bin / "libcrypto.so.1.1").is_file()
)

# Narrow glibc/zlib patterns avoid accidentally pinning unrelated libraries
# such as libcrypto.so.3, libcurl.so.4, librtmp.so.1, libmvec.so.1, libmd4c.so.0,
# or an unreferenced libzstd.so.1.5.7 copy. libQt5* is intentionally omitted so
# BFS keeps only what DT_NEEDED actually requires (e.g. Core/Network/DBus when
# a headless SingleApplication shim removes the Qt5Widgets dependency).
ALLOWLIST = [
    "libnss_*",
    "libresolv.so.*",
    "libresolv-*.so",
    "libgcc_s.so.*",
    "libz.so.*",
    "libxt_*",
    "libip*t_*",
    "libebt_*",
    "libnftnl*",
    "libmnl*",
    "libxtables*",
    "libpthread.so.*",
    "libpthread-*.so",
    "libdl.so.*",
    "libdl-*.so",
    "librt.so.*",
    "librt-*.so",
    "libm.so.*",
    "libm-*.so",
    "libc.so.*",
    "libc-*.so",
    "ld-linux*",
    "libutil.so.*",
    "libutil-*.so",
    "libaTrust*",
]
if not has_bundled_openssl11:
    ALLOWLIST.extend(("libssl.so.*", "libcrypto.so.*"))

PRUNABLE_DIRS = (
    root / "usr" / "lib" / "x86_64-linux-gnu",
    root / "lib" / "x86_64-linux-gnu",
    root / "usr" / "lib",
    root / "lib",
)

LOOKUP_DIRS = (
    root / "usr" / "share" / "sangfor" / "aTrust",
    root / "usr" / "share" / "sangfor" / "aTrust" / "resources" / "bin",
    root / "usr" / "share" / "sangfor" / "aTrust" / "resources" / "lib",
)

NEEDED_RE = re.compile(r"\(NEEDED\)\s+Shared library:\s+\[([^\]]+)\]")
SONAME_RE = re.compile(r"\(SONAME\)\s+Library soname:\s+\[([^\]]+)\]")

def is_elf(path: pathlib.Path) -> bool:
    try:
        if path.is_symlink() or not path.is_file():
            return False
        with path.open("rb") as f:
            return f.read(4) == b"\x7fELF"
    except OSError:
        return False

def is_so_name(name: str) -> bool:
    return name.endswith(".so") or ".so." in name

def is_allowlisted(name: str) -> bool:
    return any(fnmatch.fnmatchcase(name, pat) for pat in ALLOWLIST)

def resolve_link_in_root(path: pathlib.Path) -> pathlib.Path | None:
    seen = set()
    cur = path
    while cur.is_symlink():
        if cur in seen:
            return None
        seen.add(cur)
        try:
            target = os.readlink(cur)
        except OSError:
            return None
        if target.startswith("/"):
            nxt = root / target.lstrip("/")
        else:
            nxt = cur.parent / target
        nxt = pathlib.Path(os.path.normpath(str(nxt)))
        try:
            nxt.relative_to(root)
        except ValueError:
            return None
        cur = nxt
    return cur if cur.is_file() else None

def read_dynamic_batch(paths: list[pathlib.Path]) -> dict[pathlib.Path, tuple[list[str], str | None]]:
    result: dict[pathlib.Path, tuple[list[str], str | None]] = {}
    elf_paths = [p for p in paths if is_elf(p)]
    chunk_size = 128
    for i in range(0, len(elf_paths), chunk_size):
        chunk = elf_paths[i : i + chunk_size]
        proc = subprocess.run(
            ["readelf", "-dW", *[str(p) for p in chunk]],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            env={**os.environ, "LC_ALL": "C"},
        )
        cur = chunk[0] if len(chunk) == 1 else None
        for line in proc.stdout.splitlines():
            if line.startswith("File: "):
                cur = pathlib.Path(line[6:].strip())
                result.setdefault(cur, ([], None))
                continue
            if cur is None:
                continue
            entry = result.setdefault(cur, ([], None))
            m = NEEDED_RE.search(line)
            if m:
                entry[0].append(m.group(1))
                continue
            m = SONAME_RE.search(line)
            if m:
                result[cur] = (entry[0], m.group(1))
    return result

# Collect candidate prunable files (direct .so* entries in PRUNABLE_DIRS only).
candidates: dict[pathlib.Path, pathlib.Path | None] = {}
by_exact_name: dict[str, list[pathlib.Path]] = collections.defaultdict(list)
by_soname: dict[str, list[pathlib.Path]] = collections.defaultdict(list)
lookup_entries: set[pathlib.Path] = set()
real_targets_to_scan: set[pathlib.Path] = set()

for d in PRUNABLE_DIRS:
    if not d.is_dir() or d.is_symlink():
        continue
    for entry in d.iterdir():
        if entry.is_dir() and not entry.is_symlink():
            continue
        if not is_so_name(entry.name):
            continue
        target = resolve_link_in_root(entry) if entry.is_symlink() else (entry if entry.is_file() else None)
        candidates[entry] = target
        by_exact_name[entry.name].append(entry)
        if target is not None:
            real_targets_to_scan.add(target)

# Index read-only Sangfor directories for DT_NEEDED lookup.
for d in LOOKUP_DIRS:
    if not d.is_dir() or d.is_symlink():
        continue
    for entry in d.iterdir():
        if entry.is_dir() and not entry.is_symlink():
            continue
        if not is_so_name(entry.name):
            continue
        target = resolve_link_in_root(entry) if entry.is_symlink() else (entry if entry.is_file() else None)
        lookup_entries.add(entry)
        by_exact_name[entry.name].append(entry)
        if target is not None:
            real_targets_to_scan.add(target)

# Collect seed ELF files.
seeds: set[pathlib.Path] = set()
sup_path = root / supervisor_rel
if is_elf(sup_path):
    seeds.add(sup_path)

for rel in (
    "usr/share/sangfor/aTrust/resources/bin",
    "usr/share/sangfor/aTrust/resources/lib",
):
    base = root / rel
    if base.is_dir():
        for p in base.rglob("*"):
            if is_elf(p):
                seeds.add(p)

for rel in ("bin", "sbin", "usr/bin", "usr/sbin"):
    base = root / rel
    if base.is_dir() and not base.is_symlink():
        for p in base.iterdir():
            target = resolve_link_in_root(p) if p.is_symlink() else p
            if target is not None and is_elf(target):
                seeds.add(target)

for rel in (
    "usr/lib/x86_64-linux-gnu/xtables",
    "usr/lib/xtables",
    "lib/x86_64-linux-gnu/xtables",
    "lib/xtables",
):
    base = root / rel
    if base.is_dir() and not base.is_symlink():
        for p in base.iterdir():
            if is_so_name(p.name):
                target = resolve_link_in_root(p) if p.is_symlink() else p
                if target is not None and is_elf(target):
                    seeds.add(target)

all_scan = sorted(real_targets_to_scan | seeds)
dyn_info = read_dynamic_batch(all_scan)

# Add SONAME aliases separately so exact filename/symlink matches take
# precedence and unlinked sibling versions (e.g. libzstd.so.1.5.7 when
# libzstd.so.1 -> libzstd.so.1.5.4) are not kept alive.
for entry in list(candidates.keys()):
    target = candidates[entry]
    if target is not None and target in dyn_info:
        soname = dyn_info[target][1]
        if soname and entry not in by_soname[soname]:
            by_soname[soname].append(entry)

for entry in sorted(lookup_entries):
    target = resolve_link_in_root(entry) if entry.is_symlink() else (entry if entry.is_file() else None)
    if target is not None and target in dyn_info:
        soname = dyn_info[target][1]
        if soname and entry not in by_soname[soname]:
            by_soname[soname].append(entry)

kept_entries: set[pathlib.Path] = set()
visited_elfs: set[pathlib.Path] = set()
queue: collections.deque[pathlib.Path] = collections.deque()

def keep_entry(entry: pathlib.Path) -> None:
    if entry in kept_entries:
        return
    kept_entries.add(entry)
    cur = entry
    seen_links = set()
    while cur.is_symlink() and cur not in seen_links:
        seen_links.add(cur)
        try:
            tgt = os.readlink(cur)
        except OSError:
            break
        nxt = (root / tgt.lstrip("/")) if tgt.startswith("/") else (cur.parent / tgt)
        nxt = pathlib.Path(os.path.normpath(str(nxt)))
        try:
            nxt.relative_to(root)
        except ValueError:
            break
        kept_entries.add(nxt)
        cur = nxt
    if cur not in visited_elfs and is_elf(cur):
        visited_elfs.add(cur)
        queue.append(cur)

for seed in seeds:
    if seed not in visited_elfs:
        visited_elfs.add(seed)
        queue.append(seed)

for entry in candidates:
    if is_allowlisted(entry.name):
        keep_entry(entry)

while queue:
    elf = queue.popleft()
    info = dyn_info.get(elf)
    if not info:
        continue
    for dep in info[0]:
        matches = by_exact_name.get(dep) or by_soname.get(dep) or ()
        if has_bundled_openssl11 and dep in ("libssl.so.1.1", "libcrypto.so.1.1"):
            shadowed = [m for m in matches if m in lookup_entries]
            if shadowed:
                matches = shadowed
        for match in matches:
            keep_entry(match)

removed_files = []
saved_bytes = 0
for entry in sorted(candidates.keys()):
    if entry in kept_entries:
        continue
    try:
        size = 0 if entry.is_symlink() else entry.stat().st_size
        entry.unlink()
        removed_files.append((size, entry.name))
        saved_bytes += size
    except OSError:
        continue

keep_openssl3 = any(
    e in kept_entries and (e.name.startswith("libcrypto.so.3") or e.name.startswith("libssl.so.3"))
    for e in candidates
)
if has_bundled_openssl11 and not keep_openssl3:
    for d in PRUNABLE_DIRS:
        for subdir_name in ("engines-3", "ossl-modules"):
            subdir = d / subdir_name
            if not subdir.is_dir() or subdir.is_symlink():
                continue
            dir_bytes = sum(
                f.stat().st_size for f in subdir.rglob("*") if f.is_file() and not f.is_symlink()
            )
            shutil.rmtree(subdir)
            removed_files.append((dir_bytes, subdir_name))
            saved_bytes += dir_bytes

if removed_files:
    top = ", ".join(name for _, name in sorted(removed_files, reverse=True)[:12])
    print(
        f"pruned {len(removed_files)} unreferenced system lib entry/entries "
        f"({saved_bytes / (1024 * 1024):.2f} MiB raw); top: {top}",
        file=sys.stderr,
    )
PY
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

usage() {
  cat <<'USAGE'
Usage:
  init-atrust-runtime.sh --output-root <dir> --atrust-deb <aTrustInstaller.deb> --accept-upstream-license [--sha256 <hex>]
  init-atrust-runtime.sh --output-root <dir> --atrust-url <https-url> --accept-upstream-license [--sha256 <hex>]

This script runs only on the user's build/install host. It extracts the
licensed upstream aTrust .deb locally and creates an atrust-lite runtime root.
The project does not redistribute Sangfor aTrust binaries or prebuilt images
containing them.

Use --skip-dependency-check only when a later packaging layer, such as the slim
Dockerfile, will provide distro shared libraries.
USAGE
}

fail() {
  echo "init-atrust-runtime: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

validate_sha256_arg() {
  [[ "$1" =~ ^[0-9a-fA-F]{64}$ ]] || fail "--sha256 must be a 64-character hex digest"
}

require_runtime_file() {
  local path="$1"
  [[ -f "${path}" ]] || fail "extracted aTrust runtime is missing file: ${path#${OUTPUT_ROOT}}"
}

require_runtime_executable() {
  local path="$1"
  [[ -x "${path}" ]] || fail "extracted aTrust runtime is missing executable: ${path#${OUTPUT_ROOT}}"
}

require_runtime_dir() {
  local path="$1"
  [[ -d "${path}" ]] || fail "extracted aTrust runtime is missing directory: ${path#${OUTPUT_ROOT}}"
}

ATRUST_DEB=""
ATRUST_URL=""
SHA256=""
OUTPUT_ROOT=""
ACCEPT_LICENSE=0
KEEP_TEMP=0
SKIP_DEPENDENCY_CHECK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --atrust-deb)
      [[ $# -ge 2 ]] || fail "--atrust-deb requires a path"
      ATRUST_DEB="$2"
      shift 2
      ;;
    --atrust-url)
      [[ $# -ge 2 ]] || fail "--atrust-url requires a URL"
      ATRUST_URL="$2"
      shift 2
      ;;
    --sha256)
      [[ $# -ge 2 ]] || fail "--sha256 requires a hex digest"
      SHA256="$2"
      shift 2
      ;;
    --output-root)
      [[ $# -ge 2 ]] || fail "--output-root requires a directory"
      OUTPUT_ROOT="$2"
      shift 2
      ;;
    --accept-upstream-license)
      ACCEPT_LICENSE=1
      shift
      ;;
    --keep-temp)
      KEEP_TEMP=1
      shift
      ;;
    --skip-dependency-check)
      SKIP_DEPENDENCY_CHECK=1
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

[[ "${ACCEPT_LICENSE}" == "1" ]] || fail "pass --accept-upstream-license after confirming your aTrust license permits local extraction"
[[ -n "${OUTPUT_ROOT}" ]] || fail "--output-root is required"
if [[ -n "${ATRUST_DEB}" && -n "${ATRUST_URL}" ]]; then
  fail "use only one of --atrust-deb or --atrust-url"
fi
if [[ -z "${ATRUST_DEB}" && -z "${ATRUST_URL}" ]]; then
  fail "one of --atrust-deb or --atrust-url is required"
fi

need_cmd awk
need_cmd cp
need_cmd find
need_cmd install
need_cmd ldd
need_cmd readlink
need_cmd rm
need_cmd sed
need_cmd sha256sum
need_cmd sort
need_cmd tr

OUTPUT_ROOT="$(readlink -m "${OUTPUT_ROOT}")"
case "${OUTPUT_ROOT}" in
  /|"")
    fail "refusing to initialize unsafe output root: ${OUTPUT_ROOT}"
    ;;
esac

WORK_DIR="$(mktemp -d)"
if [[ "${KEEP_TEMP}" == "1" ]]; then
  echo "init-atrust-runtime: keeping temp directory ${WORK_DIR}" >&2
else
  trap 'rm -rf "${WORK_DIR}"' EXIT
fi

DEB_PATH="${WORK_DIR}/atrust-upstream.deb"
EXTRACT_ROOT="${WORK_DIR}/extract"

if [[ -n "${ATRUST_URL}" ]]; then
  case "${ATRUST_URL}" in
    https://*) ;;
    *) fail "--atrust-url must use https" ;;
  esac
  if command -v curl >/dev/null 2>&1; then
    curl --fail --location --proto '=https' --tlsv1.2 --output "${DEB_PATH}" "${ATRUST_URL}"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "${DEB_PATH}" "${ATRUST_URL}"
  else
    fail "curl or wget is required for --atrust-url"
  fi
else
  [[ -f "${ATRUST_DEB}" ]] || fail "aTrust deb not found: ${ATRUST_DEB}"
  cp -f "${ATRUST_DEB}" "${DEB_PATH}"
fi

if [[ -n "${SHA256}" ]]; then
  validate_sha256_arg "${SHA256}"
  actual_sha256="$(sha256sum "${DEB_PATH}" | awk '{print $1}')"
  if [[ "${actual_sha256,,}" != "${SHA256,,}" ]]; then
    fail "sha256 mismatch: expected ${SHA256}, got ${actual_sha256}"
  fi
fi

extract_deb() {
  local deb="$1"
  local out="$2"
  install -d -m 0755 "${out}"
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -R "${deb}" "${out}"
    return
  fi

  need_cmd ar
  local ar_dir data_tar
  ar_dir="${WORK_DIR}/ar"
  install -d -m 0755 "${ar_dir}"
  (cd "${ar_dir}" && ar x "${deb}")
  data_tar="$(find "${ar_dir}" -maxdepth 1 -type f -name 'data.tar.*' | sort | head -n 1)"
  [[ -n "${data_tar}" ]] || fail "could not find data.tar.* in deb"
  case "${data_tar}" in
    *.tar.xz) tar -xJf "${data_tar}" -C "${out}" ;;
    *.tar.gz) tar -xzf "${data_tar}" -C "${out}" ;;
    *.tar.zst) tar --use-compress-program=unzstd -xf "${data_tar}" -C "${out}" ;;
    *) fail "unsupported deb data archive: ${data_tar}" ;;
  esac
}

extract_deb "${DEB_PATH}" "${EXTRACT_ROOT}"

ATRUST_ROOT="${EXTRACT_ROOT}/usr/share/sangfor/aTrust"
ATRUST_BIN="${ATRUST_ROOT}/resources/bin"
ATRUST_LIB="${ATRUST_ROOT}/resources/lib"
[[ -d "${ATRUST_ROOT}" ]] || fail "upstream package does not contain /usr/share/sangfor/aTrust"
[[ -d "${ATRUST_BIN}" ]] || fail "upstream package does not contain aTrust resources/bin"

rm -rf "${OUTPUT_ROOT}"
install -d -m 0755 "${OUTPUT_ROOT}"

copy_to_root() {
  local src="$1"
  local dst="${2:-$1}"
  [[ -e "${src}" || -L "${src}" ]] || return 0
  install -d -m 0755 "${OUTPUT_ROOT}$(dirname "${dst}")"
  cp -a "${src}" "${OUTPUT_ROOT}${dst}"
  if [[ -L "${src}" ]]; then
    local target
    target="$(readlink -f "${src}" 2>/dev/null || true)"
    if [[ -n "${target}" ]]; then
      copy_to_root "${target}" "${target}"
    fi
  fi
}

copy_from_extract() {
  local rel="$1"
  copy_to_root "${EXTRACT_ROOT}${rel}" "${rel}"
}

copy_dep() {
  local dep="$1"
  [[ -n "${dep}" ]] || return 0
  case "${dep}" in
    "${EXTRACT_ROOT}"/*)
      copy_to_root "${dep}" "${dep#${EXTRACT_ROOT}}"
      ;;
    /*)
      # A merged-/usr host can resolve /lib symlinks into a different tree.
      install -d -m 0755 "${OUTPUT_ROOT}$(dirname "${dep}")"
      rm -f "${OUTPUT_ROOT}${dep}"
      cp -aL "${dep}" "${OUTPUT_ROOT}${dep}"
      ;;
  esac
}

copy_elf_deps() {
  local elf="$1"
  [[ -e "${elf}" ]] || return 0
  LD_LIBRARY_PATH="${ATRUST_BIN}:${ATRUST_LIB:-}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
    ldd "${elf}" 2>/dev/null | \
    awk '/=> \// { print $3 } /^\// { print $1 }' | \
    sort -u | \
    while IFS= read -r dep; do
      copy_dep "${dep}"
    done
}

copy_host_bin() {
  local bin="$1"
  [[ -e "${bin}" || -L "${bin}" ]] || return 0
  # Keep /bin/sh and alternatives such as awk usable without host symlinks.
  install -d -m 0755 "${OUTPUT_ROOT}$(dirname "${bin}")"
  cp -aL "${bin}" "${OUTPUT_ROOT}${bin}"
  local resolved
  resolved="$(readlink -f "${bin}" 2>/dev/null || true)"
  if [[ -n "${resolved}" ]]; then
    copy_elf_deps "${resolved}"
  else
    copy_elf_deps "${bin}"
  fi
}

copy_from_extract /usr/share/sangfor/aTrust/resources/bin
if [[ -d "${ATRUST_LIB}" ]]; then
  copy_from_extract /usr/share/sangfor/aTrust/resources/lib
fi

while IFS= read -r elf; do
  copy_elf_deps "${elf}" || true
done < <(
  find "${ATRUST_BIN}" "${ATRUST_LIB}" \
    -type f \( -perm /111 -o -name '*.so' -o -name '*.so.*' \) -print 2>/dev/null || true
)

for bin in \
  /bin/sh \
  /usr/bin/awk \
  /usr/bin/basename \
  /usr/bin/cat \
  /usr/bin/chmod \
  /usr/bin/cp \
  /usr/bin/date \
  /usr/bin/dirname \
  /usr/bin/dpkg-query \
  /usr/bin/env \
  /usr/bin/expr \
  /usr/bin/getent \
  /usr/bin/grep \
  /usr/bin/head \
  /usr/bin/hostname \
  /usr/bin/id \
  /usr/bin/kill \
  /usr/bin/ln \
  /usr/bin/mkdir \
  /usr/bin/mktemp \
  /usr/bin/pkill \
  /usr/bin/pgrep \
  /usr/bin/ps \
  /usr/bin/readlink \
  /usr/bin/rm \
  /usr/bin/sed \
  /usr/bin/sleep \
  /usr/bin/sort \
  /usr/bin/stat \
  /usr/bin/tail \
  /usr/bin/touch \
  /usr/bin/tr \
  /usr/bin/true \
  /usr/bin/uname \
  /usr/bin/wc \
  /usr/bin/xargs \
  /usr/sbin/ip \
  /usr/sbin/iptables \
  /usr/sbin/iptables-save \
  /usr/sbin/iptables-restore \
  /usr/sbin/xtables-legacy-multi \
  /usr/sbin/xtables-nft-multi; do
  copy_host_bin "${bin}"
done
copy_xtables_plugins "${OUTPUT_ROOT}"

sysctl_bin="$(readlink -f /usr/sbin/sysctl 2>/dev/null || true)"
if [[ -n "${sysctl_bin}" ]]; then
  copy_to_root "${sysctl_bin}" /usr/sbin/sysctl.real
  copy_elf_deps "${sysctl_bin}"
fi

copy_to_root /etc/nsswitch.conf
copy_to_root /etc/ssl/certs
copy_to_root /usr/lib/x86_64-linux-gnu/gconv
copy_to_root /usr/lib/locale/C.utf8
install -d -m 0755 "${OUTPUT_ROOT}/lib64"
cp -aL /lib64/ld-linux-x86-64.so.2 "${OUTPUT_ROOT}/lib64/ld-linux-x86-64.so.2"

install -d -m 0755 \
  "${OUTPUT_ROOT}/dev" \
  "${OUTPUT_ROOT}/etc" \
  "${OUTPUT_ROOT}/home/sangfor" \
  "${OUTPUT_ROOT}/opt/atrust-lite" \
  "${OUTPUT_ROOT}/proc" \
  "${OUTPUT_ROOT}/root/.atrust-lite" \
  "${OUTPUT_ROOT}/run" \
  "${OUTPUT_ROOT}/sys" \
  "${OUTPUT_ROOT}/tmp" \
  "${OUTPUT_ROOT}/usr/bin" \
  "${OUTPUT_ROOT}/usr/local/bin" \
  "${OUTPUT_ROOT}/usr/sbin" \
  "${OUTPUT_ROOT}/var/lib/dbus"
chmod 1777 "${OUTPUT_ROOT}/tmp"

printf '0123456789abcdef0123456789abcdef\n' >"${OUTPUT_ROOT}/etc/machine-id"
cp "${OUTPUT_ROOT}/etc/machine-id" "${OUTPUT_ROOT}/var/lib/dbus/machine-id"
printf 'root:x:0:0:root:/root:/bin/sh\nsangfor:x:1234:1234:sangfor:/home/sangfor:/usr/sbin/nologin\n' >"${OUTPUT_ROOT}/etc/passwd"
printf 'root:x:0:\nsangfor:x:1234:\n' >"${OUTPUT_ROOT}/etc/group"
printf 'localhost\n' >"${OUTPUT_ROOT}/etc/hostname"
printf '127.0.0.1 localhost\n' >"${OUTPUT_ROOT}/etc/hosts"
printf 'legacy\n' >"${OUTPUT_ROOT}/etc/iptables-type"
chown -R 1234:1234 "${OUTPUT_ROOT}/home/sangfor" 2>/dev/null || true

cat >"${OUTPUT_ROOT}/usr/bin/loginctl" <<'EOF'
#!/bin/sh
if [ "$*" = "--no-legend list-sessions" ]; then
  echo 10644 1234 sangfor seat0
  exit 0
fi
if [ "$1" = show-session ]; then
  cat <<SESSION
Id=10644
User=1234
Name=sangfor
Timestamp=Mon 2023-03-06 14:52:44 CST
TimestampMonotonic=1097012996679
VTNr=7
Seat=seat0
Display=:1
Remote=no
Service=sddm
Desktop=KDE
Scope=session-10644.scope
Leader=2268286
Audit=10644
Type=x11
Class=user
Active=yes
State=active
IdleHint=no
IdleSinceHint=0
IdleSinceHintMonotonic=0
LockedHint=no
SESSION
  exit 0
fi
exit 1
EOF
chmod 0755 "${OUTPUT_ROOT}/usr/bin/loginctl"

cat >"${OUTPUT_ROOT}/usr/bin/systemctl" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 0755 "${OUTPUT_ROOT}/usr/bin/systemctl"

install_iptables_hooks "${OUTPUT_ROOT}"

cat >"${OUTPUT_ROOT}/usr/local/bin/detect-route.sh" <<'EOF'
#!/bin/sh
set -eu
if command -v ip >/dev/null 2>&1; then
  ip route flush table 2 >/dev/null 2>&1 || true
  ip route show | while IFS= read -r route; do
    [ -n "$route" ] && ip route add $route table 2 >/dev/null 2>&1 || true
  done
  if [ -n "${VPN_TUN:-}" ]; then
    ip rule add iif "$VPN_TUN" table 2 >/dev/null 2>&1 || true
  fi
  ip rule add iif lo table 2 sport 1080 >/dev/null 2>&1 || true
  if ip rule show iif lo table 2 2>/dev/null | grep sport >/dev/null 2>&1; then
    echo 'open_port() { ip rule add iif lo table 2 sport "$1" >/dev/null 2>&1 || true; }'
    echo 'close_port() { ip rule del iif lo table 2 sport "$1" >/dev/null 2>&1 || true; }'
    ip rule del iif lo sport 1080 table 2 >/dev/null 2>&1 || true
    exit 0
  fi
fi
echo 'open_port() { true; }'
echo 'close_port() { true; }'
EOF
chmod 0755 "${OUTPUT_ROOT}/usr/local/bin/detect-route.sh"

cat >"${OUTPUT_ROOT}/usr/sbin/sysctl-hook" <<'EOF'
#!/bin/sh
if [ "x$*" = "x-w net.ipv4.conf.utun7.route_localnet=1" ]; then
  if [ "$(/usr/sbin/sysctl.real -n net.ipv4.conf.utun7.route_localnet 2>/dev/null || echo 0)" = "1" ] ||
     /usr/sbin/sysctl.real "$@"; then
    exit 0
  fi
  exit 1
fi
exec /usr/sbin/sysctl.real "$@"
EOF
chmod 0755 "${OUTPUT_ROOT}/usr/sbin/sysctl-hook"

ln -sf /usr/sbin/sysctl-hook "${OUTPUT_ROOT}/usr/sbin/sysctl"

find "${OUTPUT_ROOT}/usr/share/sangfor/aTrust" -type d -name app -prune -exec rm -rf {} + 2>/dev/null || true
find "${OUTPUT_ROOT}/usr/share/sangfor/aTrust" -type d -name shell -prune -exec rm -rf {} + 2>/dev/null || true
find "${OUTPUT_ROOT}/usr/share/sangfor/aTrust" -type d -name uem -prune -exec rm -rf {} + 2>/dev/null || true
rm -rf \
  "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/locales" \
  "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/swiftshader" \
  "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/app" \
  "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/shell"
prune_unused_sangfor_files "${OUTPUT_ROOT}"
prune_gconv_modules "${OUTPUT_ROOT}"
dedupe_merged_usr_libs "${OUTPUT_ROOT}"

require_runtime_executable "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/aTrustAgent"
require_runtime_executable "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64"
require_runtime_file "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so"
require_runtime_file "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so"
require_runtime_dir "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore"

verify_runtime_deps() {
  local runtime_ld_path missing
  runtime_ld_path="${OUTPUT_ROOT}/usr/share/sangfor/aTrust:${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin:${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/lib"
  missing="$(
    (
      LD_LIBRARY_PATH="${runtime_ld_path}" \
        ldd \
          "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so" \
          "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so" \
          "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/aTrustAgent" \
          "${OUTPUT_ROOT}/usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64" \
          2>/dev/null || true
    ) | awk '/not found/ { print $1 }' | sort -u
  )"
  if [[ -n "${missing}" ]]; then
    cat >&2 <<EOF
init-atrust-runtime: missing shared libraries after extraction:
${missing}

Install the distro runtime libraries on this build host and run this script
again so they can be copied into the runtime root. Common Debian/Ubuntu package
names for recent aTrust builds:
  libx11-6 libxtst6 libproxy1v5 libharfbuzz0b libgl1

For the slim Docker image path, the Dockerfile provides these libraries; pass
--skip-dependency-check only for that packaging layer.
EOF
    exit 1
  fi
}

if [[ "${SKIP_DEPENDENCY_CHECK}" != "1" ]]; then
  verify_runtime_deps
fi

echo "created local aTrust lite runtime root: ${OUTPUT_ROOT}"
