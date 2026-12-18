# Experimental Headless Shims

Opt-in open-source replacements that sever unused desktop/GUI library chains and trim ICU data inside minimal headless container builds. These files are **not** used unless you explicitly build them and pass the output directory to `scripts/build-oci-tar.sh --experimental-headless-shims <dir>`.

## Contents

| File | Output Artifact | Purpose |
| --- | --- | --- |
| `headless_singleapp.hpp`, `headless_singleapp.cpp` | `libQtSolutions_SingleApplication-head.so` | Qt5Core + Qt5Network-only implementation of `QtLP_Private::QtLockedFile`, `QtLocalPeer`, and `QtSingleCoreApplication` (zero `Qt5Widgets`/`Qt5Gui`/`GL`/`X11` dependencies). |
| `headless_x11.c` | `libX11.so.6` | Dependency-free stub returning `NULL`/`0` for headless environments with no display server (`XOpenDisplay`, `XCloseDisplay`, `XFree`, `XSetErrorHandler`, `XSetIOErrorHandler`, `XSync`). |
| `headless_xtst.c` | `libXtst.so.6` | Dependency-free stub returning `NULL`/`0` for XRecord entry points (`XRecordAllocRange`, `XRecordCreateContext`, `XRecordDisableContext`, `XRecordEnableContext`, `XRecordFreeData`). |
| `shrink-icudata.py` | `libicudata.so.72.1` | Parses an existing little-endian ICU 72 CommonData library, retains a minimal ASCII-sorted subset of entries, verifies SHA-256 integrity after re-parsing, and emits a zero-`DT_NEEDED` `.so` exporting only `icudt72_dat`. |
| `build-headless-shims.sh` | — | One-shot Debian 12 build and ABI verification script. |

## Prerequisites (Debian 12)

```bash
sudo apt-get update
sudo apt-get install -y gcc g++ binutils pkg-config qtbase5-dev qtbase5-dev-tools python3
```

## Build

Build only the C/C++ shims:

```bash
bash scripts/experimental/build-headless-shims.sh --out-dir ./out/headless-shims
```

Build the C/C++ shims and shrink an existing `libicudata.so.72.1` staged from the base rootfs:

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

1. `libQtSolutions_SingleApplication-head.so`: exports all required mangled symbols for `QtLockedFile` and `QtSingleCoreApplication`, and has no `DT_NEEDED` entries matching `Qt5Widgets`, `Qt5Gui`, `libX11`, `libGL`, `harfbuzz`, or `freetype`.
2. `libX11.so.6`: exports all 6 X11 stub symbols.
3. `libXtst.so.6`: exports all 5 XRecord stub symbols.
4. `libicudata.so.72.1` (when `--icudata-src` is provided): zero `DT_NEEDED`, sole exported global symbol `OBJECT:icudt72_dat`, and size under 1 MiB.

## Integration

Pass the built directory to `build-oci-tar.sh` before unreferenced system library pruning so the dependency closure drops unused GUI/graphics libraries automatically:

```bash
bash scripts/build-oci-tar.sh \
  --compression zstd \
  --experimental-headless-shims ./out/headless-shims \
  ...
```

## Caveats

- Intended strictly for headless environments with no display server.
- Because the shims change the runtime library set, validate login, tunnel establishment, and long-running stability in a staging environment before production use.
- These shims are clean-room replacements for open-source/system libraries and do not modify or bypass any proprietary client binaries, signatures, or MFA flows.
