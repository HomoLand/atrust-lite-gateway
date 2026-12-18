# Experimental Headless Shims

Opt-in open-source replacements that sever unused desktop/GUI/network library chains, trim ICU data, and optionally return idle glibc heap pages inside minimal headless container builds. These files are **not** used unless you explicitly build them and pass the output directory to `scripts/build-oci-tar.sh --experimental-headless-shims <dir>`.

## Contents

| File | Output Artifact | Purpose |
| --- | --- | --- |
| `headless_singleapp.hpp`, `headless_singleapp.cpp` | `libQtSolutions_SingleApplication-head.so` | Qt5Core-only implementation of `QtLP_Private::QtLockedFile`, `QtLocalPeer` (pure POSIX `AF_UNIX` sockets + `fcntl` locks), and `QtSingleCoreApplication` (zero `Qt5Network`/`Qt5Widgets`/`Qt5Gui`/`GL`/`X11` dependencies). |
| `headless_service.hpp`, `headless_service.cpp` | `libQtSolutions_Service-head.so` | Qt5Core-only foreground replacement for `QtServiceBase` with verified `d_ptr` field offsets and exact 88-byte / 11-slot x86_64 vtable layout (no daemon fork, zero `Qt5Network`/`Qt5Widgets`/`Qt5Gui`/`GL`/`X11` dependencies). |
| `headless_x11.c` | `libX11.so.6` | Dependency-free stub returning `NULL`/`0` for headless environments with no display server (`XOpenDisplay`, `XCloseDisplay`, `XFree`, `XSetErrorHandler`, `XSetIOErrorHandler`, `XSync`). |
| `headless_xtst.c` | `libXtst.so.6` | Dependency-free stub returning `NULL`/`0` for XRecord entry points (`XRecordAllocRange`, `XRecordCreateContext`, `XRecordDisableContext`, `XRecordEnableContext`, `XRecordFreeData`). |
| `headless_gio.c` | `libgio-2.0.so.0` | Minimal stub for 13 unused desktop/D-Bus GIO entry points (`g_app_info_*`, `g_dbus_*`, `g_desktop_app_info_*`, `g_file_*`), populating caller-supplied `GError **` slots via `libglib-2.0.so.0` `g_set_error_literal()`. |
| `headless_gobject.c` | `libgobject-2.0.so.0` | Dependency-free stub exporting `g_object_unref` (no-op) and `g_signal_connect_data` (returns `0UL`). |
| `malloc_trim_preload.c` | `libmalloc_trim.so` | Optional `LD_PRELOAD` helper that spawns a single 64 KiB-stack detached thread calling `malloc_trim(0)` when `ATRUST_MALLOC_TRIM_INTERVAL_SECONDS` is set to a positive integer (minimum clamped to `15`s; unset or `<= 0` leaves zero threads and zero overhead). |
| `shrink-icudata.py` | `libicudata.so.72.1` | Parses an existing little-endian ICU 72 CommonData library, retains a minimal ASCII-sorted subset of entries, verifies SHA-256 integrity after re-parsing, and emits a zero-`DT_NEEDED` `.so` exporting only `icudt72_dat`. |
| `build-headless-shims.sh` | — | One-shot Debian 12 build and ABI verification script. |

## Prerequisites (Debian 12)

```bash
sudo apt-get update
sudo apt-get install -y gcc g++ binutils pkg-config qtbase5-dev qtbase5-dev-tools python3
```

## Build

Build all C/C++ shims:

```bash
bash scripts/experimental/build-headless-shims.sh --out-dir ./out/headless-shims
```

Build all C/C++ shims and shrink an existing `libicudata.so.72.1` staged from the base rootfs:

```bash
bash scripts/experimental/build-headless-shims.sh \
  --out-dir ./out/headless-shims \
  --icudata-src /path/to/staged/libicudata.so.72.1
```

By default, `shrink-icudata.py` keeps these 5 entries:
`cnvalias.icu`, `zoneinfo64.res`, `pool.res`, `root.res`, `res_index.res`.
Override with `--icudata-entries <csv>` if needed (all requested entries must exist in the input package).

## Self-Test

Run the standalone unit tests for `shrink-icudata.py` (no compiler or external ICU file required):

```bash
python3 scripts/experimental/shrink-icudata.py --self-test
```

## Automatic Verification

`build-headless-shims.sh` verifies every produced artifact using `readelf`:

1. `libQtSolutions_SingleApplication-head.so`: exports all 10 required mangled symbols for `QtLockedFile` and `QtSingleCoreApplication`, and has no `DT_NEEDED` entries matching `Qt5Network`, `Qt5Widgets`, `Qt5Gui`, `libX11`, `libGL`, `harfbuzz`, or `freetype`.
2. `libQtSolutions_Service-head.so`: exports all required `QtServiceBase` / `QtServiceBasePrivate` mangled symbols including `_ZTI13QtServiceBase` and an exact 88-byte `_ZTV13QtServiceBase` on x86_64, with no `DT_NEEDED` entries matching `Qt5Network`, `Qt5Widgets`, `Qt5Gui`, `libX11`, `libGL`, `harfbuzz`, or `freetype`.
3. `libX11.so.6`: exports all 6 X11 stub symbols with no extra `DT_NEEDED` entries.
4. `libXtst.so.6`: exports all 5 XRecord stub symbols with no extra `DT_NEEDED` entries.
5. `libgio-2.0.so.0`: exports all 13 GIO stub symbols and depends only on `libc`/`libglib-2.0.so.0`.
6. `libgobject-2.0.so.0`: exports `g_object_unref` and `g_signal_connect_data` with no extra `DT_NEEDED` entries.
7. `libmalloc_trim.so`: links only against `libc`/`libpthread` and contains an `.init_array` constructor section.
8. `libicudata.so.72.1` (when `--icudata-src` is provided): zero `DT_NEEDED`, sole exported global symbol `OBJECT:icudt72_dat`, and size under 1 MiB.

## Integration

Pass the built directory to `build-oci-tar.sh` before unreferenced system library pruning so the dependency closure drops unused network/GUI/desktop libraries automatically:

```bash
bash scripts/build-oci-tar.sh \
  --compression zstd \
  --experimental-headless-shims ./out/headless-shims \
  ...
```

To enable periodic heap trimming at runtime, load `libmalloc_trim.so` via `LD_PRELOAD` and set `ATRUST_MALLOC_TRIM_INTERVAL_SECONDS` (for example `30` or `60`).

## Caveats

- Intended strictly for headless environments with no display server.
- Because the shims change the runtime library set, validate login, tunnel establishment, and long-running stability in a staging environment before production use.
- These shims are clean-room replacements for open-source/system libraries and do not modify or bypass any proprietary client binaries, signatures, or MFA flows.
