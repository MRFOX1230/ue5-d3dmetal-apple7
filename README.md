# ue5-d3dmetal-apple7

In-memory D3DMetal plugin for **NotProton** that enables **Unreal Engine 5 SM6 Nanite** games on **Apple7 (M1 / M1 Pro / M1 Max / M1 Ultra)** GPUs without Mullion or modifying game files on disk.

Tested on *Silent Hill f* (Steam App ID `2947440`) under CrossOver `27.0.0.41428` / `D3DMetal 4.0b4`.

## Why This Exists

Apple7 (M1 family) GPUs lack native hardware 64-bit integer atomics on typed 2D textures (`RWTexture2D<uint64_t>` / `R32G32_UINT`). Unreal Engine 5 Nanite relies on `InterlockedMax` / `InterlockedCompareExchange` on `OutVisBuffer64` for visibility buffer rasterization. Without this bridge, UE5 either crashes during PSO creation or falls back to SM5 / DX11, breaking foliage and Nanite geometry.

## How It Works

1. **Feature Support Spoofing** — keeps `OPTIONS9.AtomicInt64OnTypedResourceSupported = 1` and reports `OPTIONS11.AtomicInt64OnDescriptorHeapResourceSupported = 1` so UE5 enables SM6 Nanite (`GRHISupportsAtomicUInt64 = true`), while forcing `OPTIONS5.RaytracingTier = 0` on pre-M3 GPUs.
2. **In-Memory DXIL Lowering** — uses D3DMetal's bundled `libdxcompiler.dylib` to lower `@dx.op.atomicBinOp.i64` (opcode 78) and `@dx.op.atomicCompareExchange.i64` (opcode 79) on `OutVisBuffer64` (`R32G32_UINT`).
3. **Hardware TBDR ROV + L2 Coherence** —
   - Pixel Shaders (`HWRasterizePS`) use hardware **Raster Order Groups (ROV)** on Apple Silicon TBDR (`{ 28674, 517 }`), eliminating black tile race holes.
   - Compute Shaders (`MicropolyRasterize`) and Pixel Shaders mark `OutVisBuffer64` with `IsGloballyCoherent` (`0x4000`), so `libmetalirconverter` emits Metal 3.2 `device_coherent` texture reads/writes (`@air.read_texture_2d.device_coherent.u.v4i32` / `@air.write_texture_2d.device_coherent.u.v4i32`).
4. **Native Mesh Shaders & MetalFX** — preserves native `MeshShaderTier = Tier 1` (`HWRasterizeMS`) and enables `D3DM_ENABLE_METALFX=1`.
5. **Persistent Disk Cache** — rewritten DXIL shaders are cached in `~/Library/Caches/ue5-d3dmetal-apple7/`.

## Installation

### Option 1: macOS `.pkg` Installer (Recommended)
1. Download `ue5-d3dmetal-apple7.pkg` from the [Releases](../../releases) page.
2. Open it and follow the installer steps. It installs both files into:
   - `~/Library/Application Support/notproton/plugins/ue5-d3dmetal-apple7.dylib`
   - `~/Library/Application Support/notproton/plugins/88-ue5-d3dmetal-apple7.conf`

### Option 2: `installer.command` (One-Click)
1. Download `installer.command` (or clone this repo).
2. Double-click `installer.command` in Finder (if macOS blocks it, right-click → **Open**).
3. If a prebuilt `ue5-d3dmetal-apple7.dylib` is next to the script, it installs it directly. Otherwise it downloads the latest release from GitHub, or builds from source if `clang++` is available.

### Option 3: Build from Source
Requires macOS with Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/MRFOX1230/ue5-d3dmetal-apple7.git
cd ue5-d3dmetal-apple7
make all install
```

Build the `.pkg` installer locally:
```bash
./scripts/build-pkg.sh
```

## Optional Environment Variables

| Variable | Default | Description |
|---|---|---|
| `UE5_APPLE7_LOG` | `0` | Set to `1` to write runtime logs to `/private/tmp/ue5-d3dmetal-apple7.log`. |
| `D3DM_ENABLE_METALFX` | `1` (via `.conf`) | Enables Apple MetalFX translation for DLSS-enabled games. |
| `D3DM_SUPPORT_DXR` | `0` (via `.conf`) | Disables DXR ray tracing on pre-M3 GPUs. |

## Uninstall

```bash
rm -f ~/Library/Application\ Support/notproton/plugins/ue5-d3dmetal-apple7.dylib
rm -f ~/Library/Application\ Support/notproton/plugins/88-ue5-d3dmetal-apple7.conf
rm -rf ~/Library/Caches/ue5-d3dmetal-apple7
```

## Notes

- Built as a universal binary (`x86_64` + `arm64`) and ad-hoc signed.
- Does **not** modify any game files on disk.
- This repository does not include Apple's `D3DMetal.framework`, `libdxcompiler.dylib`, or game shaders.
