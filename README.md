# UE5 Nanite Apple7 (M1) D3DMetal Bridge

Lightweight, in-memory compatibility bridge for running **Unreal Engine 5 DirectX 12 (SM6 Nanite)** games (such as *Silent Hill f*) on **Apple M1-series Macs** (`Apple7` GPU family: M1, M1 Pro, M1 Max, M1 Ultra) using Apple `D3DMetal 3.0+ / 4.0b4+` via **CrossOver 26.3+ / 27+** and **NotProton**.

> **Zero On-Disk Modifications:** Operates strictly in memory on the macOS host side (`DYLD_INSERT_LIBRARIES` under Rosetta or NotProton's `npload.so` `NOTPROTON_PLUGIN_LIBS` loader under native ARM64 FEX / CrossArch). No game executables, `.pak` files, or Windows `.dll` files are modified or replaced — preserving Steam file integrity.

## Why UE5 SM6 Nanite Breaks on Apple M1

Unreal Engine 5.3/5.4 enables SM6 Nanite visibility buffer rasterization (`OutVisBuffer64`, `R32G32_UINT`) when `GRHISupportsAtomicUInt64` is reported as true.

- **What `D3DMetal 4.0b4+` already supports on M1 (`Apple7`):**
  - `HighestShaderModel = 0x68` (Shader Model 6.8)
  - `D3D12_MESH_SHADER_TIER_1` (`HWRasterizeMS`)
  - `D3D12_FEATURE_D3D12_OPTIONS9` (`Feature = 37`): `AtomicInt64OnTypedResourceSupported = 1` and `AtomicInt64OnGroupSharedSupported = 1`
- **What blocks UE5 SM6 Nanite on M1 (`Apple7`):**
  - `D3D12_FEATURE_D3D12_OPTIONS11` (`Feature = 40`): Because M1 lacks native hardware 64-bit buffer/texture integer atomics (introduced in `Apple8` / M2+), `D3DMetal` reports `AtomicInt64OnDescriptorHeapResourceSupported = 0`.
  - Without `i64` atomic lowering, Metal PSO compilation fails for Nanite `MicropolyRasterize` (CS) and `HWRasterizePS` (PS) shaders targeting `OutVisBuffer64`, or UE5 falls back to SM5 / DX11 which breaks Nanite geometry and foliage.

## How the Bridge Works

When `D3DMetal.framework` is loaded into the macOS Wine host process, the universal (`x86_64` + `arm64`) `ue5-d3dmetal-apple7.dylib` intercepts `ID3D12Device::CheckFeatureSupport` and shader creation in memory:

1. **Feature Support Bridge**
   - Keeps `OPTIONS9.AtomicInt64OnTypedResourceSupported = 1` (`Feature = 37`).
   - Spoofs `OPTIONS11.AtomicInt64OnDescriptorHeapResourceSupported = 1` (`Feature = 40`) so UE5 enables SM6 Nanite (`GRHISupportsAtomicUInt64 = true`).
   - Forces `OPTIONS5.RaytracingTier = 0` (`Feature = 18`) on pre-M3 GPUs.
2. **In-Memory DXIL Lowering (`libdxcompiler.dylib`)**
   - Uses `D3DMetal`'s bundled `libdxcompiler.dylib` to lower `@dx.op.atomicBinOp.i64` (opcode `78`) and `@dx.op.atomicCompareExchange.i64` (opcode `79`) on 2D `OutVisBuffer64` (`R32G32_UINT`).
   - Uses two-pass `phi` predecessor fixups for loop-header blocks.
3. **Hardware TBDR ROV + Metal 3.2 `device_coherent`**
   - Pixel Shaders (`HWRasterizePS`) enable hardware **Raster Order Groups (ROV)** on Apple Silicon TBDR (`{ i32 28674, i32 517 }`), eliminating black `32x32` tile race holes.
   - Compute Shaders (`MicropolyRasterize`) and Pixel Shaders mark `OutVisBuffer64` with `IsGloballyCoherent` (`0x4000`), so `libmetalirconverter` emits L2-coherent Metal 3.2 instructions (`@air.read_texture_2d.device_coherent.u.v4i32` / `@air.write_texture_2d.device_coherent.u.v4i32`).
4. **Native Mesh Shaders & MetalFX**
   - Preserves native `MeshShaderTier = Tier 1` (`HWRasterizeMS`).
   - Enables `D3DM_ENABLE_METALFX=1` for Apple MetalFX upscaling on DLSS-capable titles.
5. **Persistent Disk Cache**
   - Rewritten DXIL containers are cached on disk at `~/Library/Caches/ue5-d3dmetal-apple7/`.

## Tested Titles

| Steam AppID | Title | Engine | Tested CrossOver | Status on M1 (Apple7) |
| --- | --- | --- | --- | --- |
| `2947440` | **Silent Hill f** | UE 5.4 (Nanite) | CrossOver 26.3 & Preview 20261211 | No Nanite issues |
| `1903340` | **Clair Obscur: Expedition 33** | UE 5 (Nanite) | CrossOver 26.3 & Preview 20261211 | No Nanite issues |
| `2358720` | **Black Myth: Wukong** | UE 5 (Nanite) | — | No Nanite issues *(community-reported)* |
| `4115450` | **Phantom Blade Zero** | UE 5 (Nanite) | — | No Nanite issues *(community-reported)* |
| `3161310` | **Hela: of Mice & Magic** | UE 5 (Nanite) | — | No Nanite issues *(community-reported)* |

## Prerequisites

- **macOS 26.0+** on Apple Silicon (`M1` / `M1 Pro` / `M1 Max` / `M1 Ultra`)
- **Native macOS Steam client** + **NotProton** installed on macOS. NotProton is what unlocks the **Properties → Compatibility** tab in the native macOS Steam app — without it, Steam hides the tab completely. (You do *not* run Windows Steam inside a bottle.)
- **CrossOver 26.3+** (`D3DMetal 3.x` via automatic `_ZTV11D3D12Device` vtable fallback) **or** **CrossOver Preview 20261211+** (`CrossOver 27.0.0.41428+` / `D3DMetal 4.0b4`, recommended) paired with **NotProton** (`notproton-26.3` or `notproton-fex-rosetta-41428`).
- *(Only when building from source)*: Xcode Command Line Tools (`clang++`, `codesign`) — prebuilt `.pkg` and `.zip` releases require no compiler.

## One-Click Installation

The installer deploys `ue5-d3dmetal-apple7.dylib` and `88-ue5-d3dmetal-apple7.conf` into `~/Library/Application Support/notproton/plugins/`, clears macOS quarantine flags, and restarts Steam cleanly if it is open.

### Option 1: Native macOS `.pkg` Installer (Recommended for End Users)

1. Download **`UE5-D3DMetal-Apple7.pkg`** from the latest [GitHub Release](https://github.com/MRFOX1230/ue5-d3dmetal-apple7/releases/latest).
2. Double-click `UE5-D3DMetal-Apple7.pkg` (or right-click → **Open** if Gatekeeper prompts) and complete the macOS Installer wizard.
3. In the native macOS Steam app, right-click the game → **Properties → Compatibility**:
   - Check **Force the use of a specific Steam Play compatibility tool** and select **`notproton-fex-rosetta-41428`** (`CrossOver 27.0.0.41428` / `D3DMetal 4.0b4`).
   - Under **GRAPHICS**, make sure the **UE5 Nanite / D3DMetal Apple7 (M1) Bridge** toggle is enabled.
   - To suppress the *"WARNING: Known issues with graphics driver (512.33 / 536.40)"* popup, enable the built-in **NVIDIA driver version** toggle in **GRAPHICS**.

### Option 2: Finder Double-Click (`Install.command`)

1. Download and extract **`UE5-D3DMetal-Apple7-macOS.zip`** from [Releases](https://github.com/MRFOX1230/ue5-d3dmetal-apple7/releases/latest) (or clone this repository).
2. Double-click **`Install.command`** in Finder (if macOS blocks it, right-click → **Open**).
3. Verify the runner and toggle settings in Steam as shown above.

## Build from Source & Packaging

Build, verify against offline DXIL dumps, and install from Terminal:

```bash
git clone https://github.com/MRFOX1230/ue5-d3dmetal-apple7.git
cd ue5-d3dmetal-apple7
make all test install
```

Build redistributable release artifacts (`build/UE5-D3DMetal-Apple7.pkg` and `build/UE5-D3DMetal-Apple7-macOS.zip`):

```bash
./scripts/build-pkg.sh 1.0
```

## Standalone CrossOver / Wine Usage (Without NotProton)

```bash
make all
DYLD_INSERT_LIBRARIES="/path/to/ue5-d3dmetal-apple7.dylib" \
  CX_GRAPHICS_BACKEND=d3dmetal \
  D3DM_SUPPORT_DXR=0 \
  D3DM_ENABLE_METALFX=1 \
  wine SHf.exe
```

## Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `NOTPROTON_UE5_D3DMETAL_APPLE7=1` | `0` | Activates the NotProton plugin (`88-ue5-d3dmetal-apple7.conf`) for the target game. |
| `UE5_APPLE7_LOG=1` | `0` | Enables diagnostic logging (hook activation, shader rewrites, and PSO counts) to `/private/tmp/ue5-d3dmetal-apple7.log`. |
| `D3DM_SUPPORT_DXR=0` | `0` | Disables DXR ray tracing on pre-M3 GPUs. |
| `D3DM_ENABLE_METALFX=1` | `1` | Enables Apple MetalFX translation for DLSS-enabled games. |

## Uninstallation

Double-click **`Uninstall.command`** in Finder (removes the plugin files, clears `~/Library/Caches/ue5-d3dmetal-apple7`, and restarts Steam), or run from Terminal:

```bash
rm -f "$HOME/Library/Application Support/notproton/plugins/ue5-d3dmetal-apple7.dylib"
rm -f "$HOME/Library/Application Support/notproton/plugins/88-ue5-d3dmetal-apple7.conf"
rm -rf "$HOME/Library/Caches/ue5-d3dmetal-apple7"
```

## Repository Structure

```text
.
├── 88-ue5-d3dmetal-apple7.conf     # NotProton GRAPHICS toggle definition
├── Install.command                 # One-click Finder installer (with Steam restart)
├── Uninstall.command               # One-click Finder uninstaller (with Steam restart)
├── LICENSE                         # MIT License
├── Makefile                        # Universal x86_64/arm64 build, test, and install targets
├── README.md                       # Documentation
├── scripts/
│   └── build-pkg.sh                # Builds UE5-D3DMetal-Apple7.pkg & .zip
├── src/
│   └── ue5_d3dmetal_apple7.mm      # D3DMetal hook & in-memory DXIL i64 atomic lowering
└── tests/
    └── verify_dxil.mm              # Offline AGXMetal PSO verification harness
```

## License

Released under the [MIT License](LICENSE).
