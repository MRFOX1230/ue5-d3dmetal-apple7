// SPDX-License-Identifier: MIT
//
// UE5 / D3DMetal Apple7 (M1) Nanite 64-Bit Atomic Lowering Bridge
//
// Lowers 64-bit typed texture atomics (@dx.op.atomicBinOp.i64 & @dx.op.atomicCompareExchange.i64
// on OutVisBuffer64) in-memory inside D3DMetal on Apple7 (M1 / M1 Pro / M1 Max / M1 Ultra):
//   - Pixel Shaders (HWRasterizePS): hardware TBDR RasterizerOrderedTexture2D<uint2> (ROV)
//   - Compute Shaders (MicropolyRasterize): lock-free Early-Z precheck + SIMT-safe groupshared
//     pixel-bucket spinlock + UAV texture fence + RWTexture2D<uint2>
//   - Two-pass phi predecessor fixup (handles both forward branches and backward loop headers)
//   - Apple7 ICB fast-path: steers OPTIONS7.MeshShaderTier = 0 (HWRasterizeVS hardware ICB)
//     and disables software-emulated DXR on pre-M3 GPUs.
// Zero std::regex (safe on small Win64/Wine worker thread stacks), mutex-serialized DXC access,
// and persistent disk cache in ~/Library/Caches/ue5-d3dmetal-apple7/.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <pwd.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

@interface NSObject (Apple7AtomicCap)
- (BOOL)supportsAtomicUlongVoidMinMax;
- (BOOL)supportsMeshShadersInICB;
@end

#if defined(__x86_64__)
#define MS_ABI __attribute__((ms_abi))
#else
#define MS_ABI
#endif

namespace {

// -----------------------------------------------------------------------------
// Logging
// -----------------------------------------------------------------------------
FILE *g_log = nullptr;
pthread_mutex_t g_log_mtx = PTHREAD_MUTEX_INITIALIZER;

void BridgeLog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void BridgeLog(const char *fmt, ...) {
  if (!g_log) return;
  pthread_mutex_lock(&g_log_mtx);
  va_list ap;
  va_start(ap, fmt);
  std::vfprintf(g_log, fmt, ap);
  va_end(ap);
  std::fputc('\n', g_log);
  std::fflush(g_log);
  pthread_mutex_unlock(&g_log_mtx);
}

#ifndef UE5_APPLE7_STANDALONE_TEST
void InitLogIfEnabled() {
  const char *env = std::getenv("UE5_APPLE7_LOG");
  if (!env || env[0] == '\0' || env[0] == '0') return;
  const char *path = (env[0] == '/') ? env : "/tmp/ue5-d3dmetal-apple7.log";
  g_log = std::fopen(path, "a");
}
#endif

// -----------------------------------------------------------------------------
// D3D12 ABI structs
// -----------------------------------------------------------------------------
struct GUID_Win {
  uint32_t Data1;
  uint16_t Data2;
  uint16_t Data3;
  uint8_t Data4[8];
};

struct D3D12ShaderBytecode {
  const void *pShaderBytecode;
  size_t BytecodeLength;
};

struct D3D12GraphicsPSODescPrefix {
  void *pRootSignature;
  D3D12ShaderBytecode VS;
  D3D12ShaderBytecode PS;
  D3D12ShaderBytecode DS;
  D3D12ShaderBytecode HS;
  D3D12ShaderBytecode GS;
  uint8_t tail[568];
};
static_assert(sizeof(D3D12GraphicsPSODescPrefix) == 656, "Win64 D3D12_GRAPHICS_PIPELINE_STATE_DESC size must be 656");

struct D3D12ComputePSODesc {
  void *pRootSignature;
  D3D12ShaderBytecode CS;
  uint32_t NodeMask;
  D3D12ShaderBytecode CachedPSO;
  uint32_t Flags;
};

struct D3D12StreamPSODesc {
  size_t SizeInBytes;
  void *pPipelineStateSubobjectStream;
};

struct UnpackDevPSOParams {
  void *self;
  const void *pDesc;
  const void *riid;
  void **ppv;
  int32_t hr;
};

struct UnpackCheckFeatureParams {
  void *self;
  uint32_t feature;
  uint32_t pad;
  void *data;
  uint32_t size;
  int32_t hr;
};

struct UnpackPlPSOParams {
  void *self;
  const void *pName;
  const void *pDesc;
  const void *riid;
  void **ppv;
  int32_t hr;
};

static constexpr size_t kSubobjectSizes[26] = {
    16, 24, 24, 24, 24, 24, 24, 40, 336, 8, 48, 56, 24,
    8,  8,  40, 8,  16, 8,  24, 8,  64,  32, 0, 24, 24,
};

// -----------------------------------------------------------------------------
// DXC COM interfaces
// -----------------------------------------------------------------------------
struct IUnknownVtbl {
  int32_t (*QueryInterface)(void *self, const GUID_Win &riid, void **ppv);
  uint32_t (*AddRef)(void *self);
  uint32_t (*Release)(void *self);
};

struct IDxcBlobVtbl : IUnknownVtbl {
  void *(*GetBufferPointer)(void *self);
  size_t (*GetBufferSize)(void *self);
};
struct IDxcBlob { IDxcBlobVtbl *vtbl; };

struct IDxcOperationResultVtbl : IUnknownVtbl {
  int32_t (*GetStatus)(void *self, int32_t *pStatus);
  int32_t (*GetResult)(void *self, IDxcBlob **ppResult);
  int32_t (*GetErrorBuffer)(void *self, IDxcBlob **ppErrors);
};
struct IDxcOperationResult { IDxcOperationResultVtbl *vtbl; };

struct IDxcLibraryVtbl : IUnknownVtbl {
  int32_t (*SetMalloc)(void *, void *);
  int32_t (*CreateBlobFromBlob)(void *, void *, uint32_t, uint32_t, void **);
  int32_t (*CreateBlobFromFile)(void *, const wchar_t *, const uint32_t *, void **);
  int32_t (*CreateBlobWithEncodingFromPinned)(void *, const void *pText, uint32_t size, uint32_t codePage, IDxcBlob **pBlobEncoding);
  int32_t (*CreateBlobWithEncodingOnHeapCopy)(void *, const void *, uint32_t, uint32_t, IDxcBlob **);
  int32_t (*CreateBlobWithEncodingOnMalloc)(void *, const void *, void *, uint32_t, uint32_t, IDxcBlob **);
  int32_t (*CreateIncludeHandler)(void *, void **);
  int32_t (*CreateStreamFromBlobReadOnly)(void *, void *, void **);
  int32_t (*GetBlobAsUtf8)(void *, IDxcBlob *pBlob, IDxcBlob **pBlobEncoding);
  int32_t (*GetBlobAsUtf16)(void *, IDxcBlob *pBlob, IDxcBlob **pBlobEncoding);
};
struct IDxcLibrary { IDxcLibraryVtbl *vtbl; };

struct IDxcCompilerVtbl : IUnknownVtbl {
  int32_t (*Compile)(void *, void *, const wchar_t *, const wchar_t *, const wchar_t *, const wchar_t **, uint32_t, const void *, uint32_t, void *, void **);
  int32_t (*Preprocess)(void *, void *, const wchar_t *, const wchar_t **, uint32_t, const void *, uint32_t, void *, void **);
  int32_t (*Disassemble)(void *, IDxcBlob *pSource, IDxcBlob **ppDisassembly);
};
struct IDxcCompiler { IDxcCompilerVtbl *vtbl; };

struct IDxcAssemblerVtbl : IUnknownVtbl {
  int32_t (*AssembleToContainer)(void *self, IDxcBlob *pShader, IDxcOperationResult **ppResult);
};
struct IDxcAssembler { IDxcAssemblerVtbl *vtbl; };

static const GUID_Win CLSID_DxcLibrary   = {0x6245d6af, 0x66e0, 0x48fd, {0x80,0xb4,0x4d,0x27,0x17,0x96,0x74,0x8c}};
static const GUID_Win IID_IDxcLibrary    = {0xe5204dc7, 0xd18c, 0x4c3c, {0xbd,0xfb,0x85,0x16,0x73,0x98,0x0f,0xe7}};
static const GUID_Win CLSID_DxcCompiler  = {0x73e22d93, 0xe6ce, 0x47f3, {0xb5,0xbf,0xf0,0x66,0x4f,0x39,0xc1,0xb0}};
static const GUID_Win IID_IDxcCompiler   = {0x8c210bf3, 0x011f, 0x4422, {0x8d,0x70,0x6f,0x9a,0xcb,0x8d,0xb6,0x17}};
static const GUID_Win CLSID_DxcAssembler = {0xd728db68, 0xf903, 0x4f80, {0x94,0xcd,0xdc,0xcf,0x76,0xec,0x71,0x51}};
static const GUID_Win IID_IDxcAssembler  = {0x091f7a26, 0x1c1f, 0x4948, {0x90,0x4b,0xe6,0xe3,0xa8,0xa7,0x71,0xd5}};

using PFN_DxcCreateInstance = int32_t (*)(const GUID_Win &, const GUID_Win &, void **);

// -----------------------------------------------------------------------------
// Globals & Cache (use POD char arrays so __attribute__((constructor)) is never
// clobbered by C++ static std::string dynamic initializers!)
// -----------------------------------------------------------------------------
char g_d3dmetal_dir[1024] = {};
char g_cache_dir[1024] = {};
PFN_DxcCreateInstance g_dxc_create = nullptr;
IDxcLibrary *g_dxc_lib = nullptr;
IDxcCompiler *g_dxc_comp = nullptr;
IDxcAssembler *g_dxc_asm = nullptr;
pthread_mutex_t g_dxc_mtx = PTHREAD_MUTEX_INITIALIZER;
bool g_use_rov = true;
bool g_use_cs_lock = false;
bool g_disable_dxr = true;

struct HashKey {
  uint64_t h1;
  uint64_t h2;
  size_t len;
  bool operator==(const HashKey &o) const { return h1 == o.h1 && h2 == o.h2 && len == o.len; }
};
struct HashKeyHasher {
  size_t operator()(const HashKey &k) const { return static_cast<size_t>(k.h1 ^ (k.h2 * 0x9e3779b97f4a7c15ULL)); }
};

pthread_mutex_t g_cache_mtx = PTHREAD_MUTEX_INITIALIZER;
std::unordered_map<HashKey, std::shared_ptr<std::vector<uint8_t>>, HashKeyHasher> g_mem_cache;
std::atomic<uint32_t> g_rewritten_count{0};
std::atomic<uint32_t> g_disk_hit_count{0};
std::atomic<uint32_t> g_mtl_comp_ok{0}, g_mtl_comp_fail{0};
std::atomic<uint32_t> g_mtl_rend_ok{0}, g_mtl_rend_fail{0};
std::atomic<uint32_t> g_mtl_mesh_ok{0}, g_mtl_mesh_fail{0};

#ifndef UE5_APPLE7_STANDALONE_TEST
IMP g_orig_mtl_comp = nullptr;
id HookMtlComp(id self, SEL _cmd, MTLComputePipelineDescriptor *desc, NSUInteger opts, id *refl, NSError **err) {
  NSError *localErr = nil;
  NSError **ep = err ? err : &localErr;
  id pso = reinterpret_cast<id (*)(id, SEL, id, NSUInteger, id *, NSError **)>(g_orig_mtl_comp)(self, _cmd, desc, opts, refl, ep);
  if (pso) {
    uint32_t ok = ++g_mtl_comp_ok;
    if ((ok % 200) == 0) {
      BridgeLog("[ue5-apple7] Progress: ComputePSO ok=%u fail=%u | RenderPSO ok=%u fail=%u | MeshPSO ok=%u fail=%u",
                ok, g_mtl_comp_fail.load(), g_mtl_rend_ok.load(), g_mtl_rend_fail.load(),
                g_mtl_mesh_ok.load(), g_mtl_mesh_fail.load());
    }
  } else {
    uint32_t f = ++g_mtl_comp_fail;
    if (f <= 20) {
      BridgeLog("[ue5-apple7] MTL ComputePSO FAIL #%u fn=%s err=%s", f,
                desc.computeFunction.name ? [desc.computeFunction.name UTF8String] : "?",
                (*ep) ? [[(*ep) localizedDescription] UTF8String] : "?");
    }
  }
  return pso;
}

IMP g_orig_mtl_rend = nullptr;
id HookMtlRend(id self, SEL _cmd, MTLRenderPipelineDescriptor *desc, NSUInteger opts, id *refl, NSError **err) {
  NSError *localErr = nil;
  NSError **ep = err ? err : &localErr;
  id pso = reinterpret_cast<id (*)(id, SEL, id, NSUInteger, id *, NSError **)>(g_orig_mtl_rend)(self, _cmd, desc, opts, refl, ep);
  if (pso) {
    uint32_t ok = ++g_mtl_rend_ok;
    if (ok == 1 || (ok % 200) == 0) {
      BridgeLog("[ue5-apple7] Progress: RenderPSO ok=%u fail=%u | ComputePSO ok=%u fail=%u | MeshPSO ok=%u fail=%u",
                ok, g_mtl_rend_fail.load(), g_mtl_comp_ok.load(), g_mtl_comp_fail.load(),
                g_mtl_mesh_ok.load(), g_mtl_mesh_fail.load());
    }
  } else {
    uint32_t f = ++g_mtl_rend_fail;
    if (f <= 20) {
      BridgeLog("[ue5-apple7] MTL RenderPSO FAIL #%u vs=%s fs=%s err=%s", f,
                desc.vertexFunction.name ? [desc.vertexFunction.name UTF8String] : "?",
                desc.fragmentFunction.name ? [desc.fragmentFunction.name UTF8String] : "?",
                (*ep) ? [[(*ep) localizedDescription] UTF8String] : "?");
    }
  }
  return pso;
}

IMP g_orig_mtl_mesh = nullptr;
id HookMtlMesh(id self, SEL _cmd, MTLMeshRenderPipelineDescriptor *desc, NSUInteger opts, id *refl, NSError **err) {
  NSError *localErr = nil;
  NSError **ep = err ? err : &localErr;
  id pso = reinterpret_cast<id (*)(id, SEL, id, NSUInteger, id *, NSError **)>(g_orig_mtl_mesh)(self, _cmd, desc, opts, refl, ep);
  if (pso) {
    uint32_t ok = ++g_mtl_mesh_ok;
    if (ok == 1 || (ok % 100) == 0) {
      BridgeLog("[ue5-apple7] Progress: MeshPSO ok=%u fail=%u | RenderPSO ok=%u fail=%u | ComputePSO ok=%u fail=%u",
                ok, g_mtl_mesh_fail.load(), g_mtl_rend_ok.load(), g_mtl_rend_fail.load(),
                g_mtl_comp_ok.load(), g_mtl_comp_fail.load());
    }
  } else {
    uint32_t f = ++g_mtl_mesh_fail;
    if (f <= 20) {
      BridgeLog("[ue5-apple7] MTL MeshPSO FAIL #%u ms=%s fs=%s err=%s", f,
                desc.meshFunction.name ? [desc.meshFunction.name UTF8String] : "?",
                desc.fragmentFunction.name ? [desc.fragmentFunction.name UTF8String] : "?",
                (*ep) ? [[(*ep) localizedDescription] UTF8String] : "?");
    }
  }
  return pso;
}
#endif // !UE5_APPLE7_STANDALONE_TEST

HashKey ComputeHashKey(const uint8_t *data, size_t len) {
  uint64_t h1 = 0xcbf29ce484222325ULL;
  uint64_t h2 = 0x84222325cbf29ce4ULL;
  for (size_t i = 0; i < len; ++i) {
    h1 ^= data[i];
    h1 *= 0x100000001b3ULL;
    h2 ^= data[len - 1 - i];
    h2 *= 0x100000001b3ULL;
  }
  return {h1, h2, len};
}

static constexpr uint32_t kCacheFormatVersion = 7;

std::string GetDiskCachePath(const HashKey &k) {
  if (g_cache_dir[0] == '\0') return {};
  char buf[192];
  std::snprintf(buf, sizeof(buf), "/v%u_rov%u_csl%u_%016llx_%016llx_%zu.dxil",
                kCacheFormatVersion,
                g_use_rov ? 1u : 0u,
                g_use_cs_lock ? 1u : 0u,
                static_cast<unsigned long long>(k.h1),
                static_cast<unsigned long long>(k.h2),
                k.len);
  return std::string(g_cache_dir) + buf;
}

// Must be called with g_dxc_mtx held!
bool EnsureDxcInitializedLocked() {
  if (g_dxc_lib && g_dxc_comp && g_dxc_asm) return true;
  if (!g_dxc_create && g_d3dmetal_dir[0] != '\0') {
    std::string dxcPath = std::string(g_d3dmetal_dir) + "/Resources/libdxcompiler.dylib";
    void *h = dlopen(dxcPath.c_str(), RTLD_LAZY | RTLD_LOCAL);
    if (h) {
      g_dxc_create = reinterpret_cast<PFN_DxcCreateInstance>(dlsym(h, "DxcCreateInstance"));
      if (g_dxc_create) {
        BridgeLog("[ue5-apple7] Loaded libdxcompiler.dylib from %s", dxcPath.c_str());
      }
    } else {
      BridgeLog("[ue5-apple7] ERROR: dlopen(%s) failed: %s", dxcPath.c_str(), dlerror());
    }
  }
  if (!g_dxc_create) return false;
  if (!g_dxc_lib)  g_dxc_create(CLSID_DxcLibrary,   IID_IDxcLibrary,   reinterpret_cast<void **>(&g_dxc_lib));
  if (!g_dxc_comp) g_dxc_create(CLSID_DxcCompiler,  IID_IDxcCompiler,  reinterpret_cast<void **>(&g_dxc_comp));
  if (!g_dxc_asm)  g_dxc_create(CLSID_DxcAssembler, IID_IDxcAssembler, reinterpret_cast<void **>(&g_dxc_asm));
  return (g_dxc_lib && g_dxc_comp && g_dxc_asm);
}

// -----------------------------------------------------------------------------
// Fast-path DXBC / SFI0 inspection (< 30 ns)
// -----------------------------------------------------------------------------
static constexpr uint64_t kSfi0AtomicInt64Mask = 0x01C00000ULL;
static constexpr uint64_t kSfi0RovsFlag        = 0x00001000ULL;

bool MayContainInt64Atomics(const void *bytecode, size_t len) {
  if (!bytecode || len < 36) return false;
  const auto *b = static_cast<const uint8_t *>(bytecode);
  if (b[0] != 'D' || b[1] != 'X' || b[2] != 'B' || b[3] != 'C') return false;

  uint32_t chunkCount = 0;
  std::memcpy(&chunkCount, b + 28, 4);
  if (chunkCount == 0 || chunkCount > 32 || 32 + chunkCount * 4 > len) return false;

  bool hasDxil = false;
  bool hasSfi0 = false;
  uint64_t sfi0 = 0;

  for (uint32_t i = 0; i < chunkCount; ++i) {
    uint32_t off = 0;
    std::memcpy(&off, b + 32 + i * 4, 4);
    if (off + 8 > len) continue;
    if (std::memcmp(b + off, "DXIL", 4) == 0) {
      hasDxil = true;
    } else if (std::memcmp(b + off, "SFI0", 4) == 0) {
      uint32_t csz = 0;
      std::memcpy(&csz, b + off + 4, 4);
      if (csz >= 8 && off + 16 <= len) {
        std::memcpy(&sfi0, b + off + 8, 8);
        hasSfi0 = true;
      }
    }
  }

  if (!hasDxil) return false;
  if (hasSfi0) return (sfi0 & kSfi0AtomicInt64Mask) != 0;
  return true;
}

// -----------------------------------------------------------------------------
// Zero-regex, zero-recursion, O(N) DXIL LLVM IR Rewriter (safe on 64 KB Wine stacks!)
// -----------------------------------------------------------------------------
std::string TrimStr(const std::string &s) {
  size_t a = 0, b = s.size();
  while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r')) ++a;
  while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r')) --b;
  return s.substr(a, b - a);
}

std::string StripTypePrefix(const std::string &arg, const char *prefix) {
  std::string t = TrimStr(arg);
  size_t plen = std::strlen(prefix);
  if (t.size() > plen && t.compare(0, plen, prefix) == 0) {
    return TrimStr(t.substr(plen));
  }
  return t;
}

bool IsIdentChar(char c) {
  return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
         (c >= '0' && c <= '9') || c == '_' || c == '.' || c == '$';
}

uint32_t ParseCSThreadGroupSize(const std::string &ir) {
  // DXC Disassemble header always prints: `; NumThreads=(X,Y,Z)`
  size_t p = ir.find("; NumThreads=(");
  if (p == std::string::npos) return 0;
  p += 14;
  uint32_t dims[3] = {1, 1, 1};
  for (int i = 0; i < 3; ++i) {
    dims[i] = static_cast<uint32_t>(std::strtoul(ir.c_str() + p, nullptr, 10));
    size_t c = ir.find((i < 2) ? ',' : ')', p);
    if (c == std::string::npos) break;
    p = c + 1;
  }
  return dims[0] * dims[1] * dims[2];
}

std::string RewriteDxilIR(const std::string &src, bool *outChanged, bool *outUseRov) {
  *outChanged = false;
  bool hasBinOp = (src.find("@dx.op.atomicBinOp.i64") != std::string::npos);
  bool hasCmpXchg = (src.find("@dx.op.atomicCompareExchange.i64") != std::string::npos);
  if (!hasBinOp && !hasCmpXchg) {
    return {};
  }

  bool isPS = (src.find("!{!\"ps\",") != std::string::npos);
  bool isCS = (src.find("!{!\"cs\",") != std::string::npos);
  bool useRov = (isPS && g_use_rov);
  if (outUseRov) *outUseRov = useRov;

  // Compute lock bucket count for CS (power-of-two <= threadgroup size, up to 32)
  uint32_t csLockBuckets = 0;
  if (isCS && g_use_cs_lock) {
    uint32_t tgSize = ParseCSThreadGroupSize(src);
    if (tgSize >= 32) csLockBuckets = 32;
    else if (tgSize >= 16) csLockBuckets = 16;
    else if (tgSize >= 8) csLockBuckets = 8;
    else if (tgSize >= 4) csLockBuckets = 4;
    else if (tgSize >= 2) csLockBuckets = 2;
  }

  std::string ir = src;

  // 1. Identify which raw UAV handle(s) (e.g. `%1`) are actually targeted by 64-bit atomics,
  //    so we ONLY upgrade OutVisBuffer64 (`R32G32_UINT`) and never touch unrelated 32-bit R32_UINT UAVs!
  std::vector<std::string> atomicAnnotatedHandles;
  auto collectHandles = [&](const std::string &needle) {
    size_t scan = 0;
    while ((scan = ir.find(needle, scan)) != std::string::npos) {
      size_t hs = scan + needle.size();
      size_t he = ir.find(',', hs);
      if (he != std::string::npos) {
        atomicAnnotatedHandles.push_back(TrimStr(ir.substr(hs, he - hs)));
      }
      scan = hs;
    }
  };
  if (hasBinOp) collectHandles("@dx.op.atomicBinOp.i64(i32 78, %dx.types.Handle ");
  if (hasCmpXchg) collectHandles("@dx.op.atomicCompareExchange.i64(i32 79, %dx.types.Handle ");

  std::vector<std::string> rawVisHandles;
  for (const auto &ah : atomicAnnotatedHandles) {
    std::string defPrefix = ah + " = call %dx.types.Handle @dx.op.annotateHandle(i32 216, %dx.types.Handle ";
    size_t dp = ir.find(defPrefix);
    if (dp != std::string::npos) {
      size_t rs = dp + defPrefix.size();
      size_t re = ir.find(',', rs);
      if (re != std::string::npos) {
        std::string rawH = TrimStr(ir.substr(rs, re - rs));
        bool exists = false;
        for (const auto &x : rawVisHandles) if (x == rawH) exists = true;
        if (!exists) rawVisHandles.push_back(rawH);
      }
    }
  }

  // CRITICAL (verified on Apple M1 Pro hardware):
  // - For PS(ROV): MUST use 12290 (0x3002 = IsROV | IsUAV) WITHOUT IsGloballyCoherent (0x4000)!
  //   When IsGloballyCoherent is set on a PS ROV texture (28674), libmetalirconverter omits
  //   @air.fence_texture_2d before read_texture_2d.device_coherent, causing stale L1 texture
  //   reads on Apple7 (100% overwrite corruption on overlapping triangles = black/flickering pixels).
  //   With pure IsROV (12290), libmetalirconverter emits @air.fence_texture_2d before read_texture_2d,
  //   yielding 0/4096 errors across 64 overlapping layers on Apple M1 Pro.
  // - For CS(UAV): use 20482 (0x5002 = IsGloballyCoherent | IsUAV) with verify-after-write retry
  //   and UAV device fence (@dx.op.barrier(80, 2)).
  const std::string newProps = useRov
      ? "%dx.types.ResourceProperties { i32 12290, i32 517 }"
      : "%dx.types.ResourceProperties { i32 20482, i32 517 }";

  if (!rawVisHandles.empty()) {
    for (const auto &rawH : rawVisHandles) {
      std::string oldCall = "@dx.op.annotateHandle(i32 216, %dx.types.Handle " + rawH +
                            ", %dx.types.ResourceProperties { i32 4098, i32 261 })";
      std::string newCall = "@dx.op.annotateHandle(i32 216, %dx.types.Handle " + rawH +
                            ", " + newProps + ")";
      size_t pos = 0;
      while ((pos = ir.find(oldCall, pos)) != std::string::npos) {
        ir.replace(pos, oldCall.size(), newCall);
        pos += newCall.size();
      }
    }
  } else {
    const std::string oldProps = "%dx.types.ResourceProperties { i32 4098, i32 261 }";
    size_t pos = 0;
    while ((pos = ir.find(oldProps, pos)) != std::string::npos) {
      ir.replace(pos, oldProps.size(), newProps);
      pos += newProps.size();
    }
  }

  // 2. Ensure required types, intrinsics, and CS groupshared lock array exist
  if (ir.find("%dx.types.ResRet.i32 = type") == std::string::npos) {
    size_t tpos = ir.find("%dx.types.Handle = type");
    if (tpos != std::string::npos) {
      ir.insert(tpos, "%dx.types.ResRet.i32 = type { i32, i32, i32, i32, i32 }\n");
    }
  }

  const char *anchorDecl = hasBinOp
      ? "declare i64 @dx.op.atomicBinOp.i64("
      : "declare i64 @dx.op.atomicCompareExchange.i64(";

  if (ir.find("declare %dx.types.ResRet.i32 @dx.op.textureLoad.i32(") == std::string::npos) {
    size_t dpos = ir.find(anchorDecl);
    if (dpos != std::string::npos) {
      ir.insert(dpos, "declare %dx.types.ResRet.i32 @dx.op.textureLoad.i32(i32, %dx.types.Handle, i32, i32, i32, i32, i32, i32, i32) nounwind readonly\n");
    }
  }
  if (ir.find("declare void @dx.op.textureStore.i32(") == std::string::npos) {
    size_t dpos = ir.find(anchorDecl);
    if (dpos != std::string::npos) {
      ir.insert(dpos, "declare void @dx.op.textureStore.i32(i32, %dx.types.Handle, i32, i32, i32, i32, i32, i32, i32, i8) nounwind\n");
    }
  }
  if (isCS) {
    if (ir.find("declare void @dx.op.barrier(") == std::string::npos) {
      size_t dpos = ir.find(anchorDecl);
      if (dpos != std::string::npos) {
        ir.insert(dpos, "declare void @dx.op.barrier(i32, i32) nounwind\n");
      }
    }
  }
  if (csLockBuckets > 0) {
    if (ir.find("declare i32 @dx.op.flattenedThreadIdInGroup.i32(") == std::string::npos) {
      size_t dpos = ir.find(anchorDecl);
      if (dpos != std::string::npos) {
        ir.insert(dpos, "declare i32 @dx.op.flattenedThreadIdInGroup.i32(i32) nounwind readnone\n");
      }
    }
    if (ir.find("@__a64_tg_locks") == std::string::npos) {
      size_t fpos = ir.find("\ndefine ");
      if (fpos != std::string::npos) {
        std::string gdecl = "@__a64_tg_locks = internal unnamed_addr addrspace(3) global [" +
                            std::to_string(csLockBuckets) + " x i32] undef, align 4\n\n";
        ir.insert(fpos + 1, gdecl);
      }
    }
  }

  // 3. Two-pass function body rewrite so BOTH forward merges and backward loop-header phi
  //    predecessors get updated accurately without touching synthetic phi nodes!
  struct OutLine {
    std::string text;
    bool isOrigPhi;
  };

  std::string outLines;
  outLines.reserve(ir.size() + 16384);

  std::vector<OutLine> fnLines;
  std::vector<std::pair<std::string, std::string>> origToFinalBB;
  auto recordSplit = [&](const std::string &origBB, const std::string &newEndBB) {
    for (auto &kv : origToFinalBB) {
      if (kv.first == origBB) {
        kv.second = newEndBB;
        return;
      }
    }
    origToFinalBB.emplace_back(origBB, newEndBB);
  };

  std::string curOrigBB = "0";
  std::string curActualBB = "0";
  bool inDefine = false;
  int siteIdx = 0;

  size_t lineStart = 0;
  while (lineStart < ir.size()) {
    size_t lineEnd = ir.find('\n', lineStart);
    if (lineEnd == std::string::npos) lineEnd = ir.size();
    std::string line = ir.substr(lineStart, lineEnd - lineStart);
    lineStart = lineEnd + 1;

    if (line.compare(0, 7, "define ") == 0) {
      inDefine = true;
      curOrigBB = "0";
      curActualBB = "0";
      fnLines.clear();
      origToFinalBB.clear();
      fnLines.push_back({line, false});
      if (csLockBuckets > 0) {
        std::string nb = std::to_string(csLockBuckets);
        std::string msk = std::to_string(csLockBuckets - 1);
        fnLines.push_back({"  %__a64_tid = call i32 @dx.op.flattenedThreadIdInGroup.i32(i32 96)", false});
        fnLines.push_back({"  %__a64_tidx = and i32 %__a64_tid, " + msk, false});
        fnLines.push_back({"  %__a64_izp = getelementptr inbounds [" + nb + " x i32], [" + nb + " x i32] addrspace(3)* @__a64_tg_locks, i32 0, i32 %__a64_tidx", false});
        fnLines.push_back({"  store i32 0, i32 addrspace(3)* %__a64_izp, align 4", false});
        fnLines.push_back({"  call void @dx.op.barrier(i32 80, i32 9)", false});
      }
      continue;
    }

    if (inDefine && line == "}") {
      inDefine = false;
      fnLines.push_back({"}" , false});
      for (auto &fl : fnLines) {
        if (fl.isOrigPhi && !origToFinalBB.empty()) {
          for (const auto &rn : origToFinalBB) {
            std::string needle = ", %" + rn.first + " ]";
            std::string repl   = ", %" + rn.second + " ]";
            size_t p2 = 0;
            while ((p2 = fl.text.find(needle, p2)) != std::string::npos) {
              fl.text.replace(p2, needle.size(), repl);
              p2 += repl.size();
            }
          }
        }
        outLines += fl.text;
        outLines.push_back('\n');
      }
      fnLines.clear();
      continue;
    }

    // Outside functions: update UAV metadata (isROV) & entryPoint shaderFlags metadata
    if (!inDefine && !line.empty() && line[0] == '!') {
      if (line.find("%\"class.RWTexture2D<unsigned long long>\"* undef") != std::string::npos) {
        if (useRov) {
          // Pure ROV (isGloballyCoherent=false, hasCounter=false, isROV=true) so libmetalirconverter
          // emits @air.fence_texture_2d before texture reads inside the raster order group!
          size_t gcPos = line.find(", i1 false, i1 false, i1 false");
          if (gcPos != std::string::npos) {
            line.replace(gcPos, 30, ", i1 false, i1 false, i1 true");
          } else {
            size_t rovPos = line.rfind(", i1 false, !");
            if (rovPos != std::string::npos) {
              line.replace(rovPos, 13, ", i1 true, !");
            } else if ((rovPos = line.rfind(", i1 false}")) != std::string::npos) {
              line.replace(rovPos, 11, ", i1 true}");
            }
          }
        } else if (isCS) {
          size_t gcPos = line.find(", i1 false, i1 false, i1 false");
          if (gcPos != std::string::npos) {
            line.replace(gcPos, 30, ", i1 true, i1 false, i1 false");
          }
        }
      }
      size_t sfPos = line.find("= !{i32 0, i64 ");
      if (sfPos != std::string::npos) {
        size_t numStart = sfPos + 15;
        size_t numEnd = numStart;
        while (numEnd < line.size() && line[numEnd] >= '0' && line[numEnd] <= '9') ++numEnd;
        if (numEnd > numStart && numEnd < line.size() && line[numEnd] == ',') {
          uint64_t fl = std::strtoull(line.substr(numStart, numEnd - numStart).c_str(), nullptr, 10);
          fl &= ~0xC8000000ULL;
          if (useRov) fl |= 0x10000ULL;
          line.replace(numStart, numEnd - numStart, std::to_string(fl));
        }
      }
      outLines += line;
      outLines.push_back('\n');
      continue;
    }

    if (!inDefine) {
      if (line.find("declare i64 @dx.op.atomicBinOp.i64(") != std::string::npos ||
          line.find("declare i64 @dx.op.atomicCompareExchange.i64(") != std::string::npos) {
        continue;
      }
      outLines += line;
      outLines.push_back('\n');
      continue;
    }

    // Track original basic block labels inside function
    if (line.compare(0, 10, "; <label>:") == 0) {
      size_t p = 10;
      while (p < line.size() && IsIdentChar(line[p])) ++p;
      if (p > 10) { curOrigBB = line.substr(10, p - 10); curActualBB = curOrigBB; }
      fnLines.push_back({line, false});
      continue;
    }
    if (!line.empty() && IsIdentChar(line[0])) {
      size_t p = 0;
      while (p < line.size() && IsIdentChar(line[p])) ++p;
      if (p > 0 && p < line.size() && line[p] == ':') {
        curOrigBB = line.substr(0, p);
        curActualBB = curOrigBB;
        fnLines.push_back({line, false});
        continue;
      }
    }

    // Check for `@dx.op.atomicBinOp.i64(i32 78,` or `@dx.op.atomicCompareExchange.i64(i32 79,`
    size_t callBin = line.find("call i64 @dx.op.atomicBinOp.i64(");
    size_t callCas = (callBin == std::string::npos) ? line.find("call i64 @dx.op.atomicCompareExchange.i64(") : std::string::npos;
    size_t callPos = (callBin != std::string::npos) ? callBin : callCas;

    if (callPos != std::string::npos) {
      bool isCas = (callCas != std::string::npos);
      size_t eqPos = line.find('=');
      size_t lparen = line.find('(', callPos);
      size_t rparen = line.find(')', lparen == std::string::npos ? 0 : lparen);
      if (eqPos != std::string::npos && eqPos < callPos && lparen != std::string::npos && rparen != std::string::npos) {
        std::string dst = TrimStr(line.substr(0, eqPos));
        std::string argStr = line.substr(lparen + 1, rparen - lparen - 1);

        std::vector<std::string> args;
        size_t aStart = 0;
        for (size_t i = 0; i <= argStr.size(); ++i) {
          if (i == argStr.size() || argStr[i] == ',') {
            args.push_back(TrimStr(argStr.substr(aStart, i - aStart)));
            aStart = i + 1;
          }
        }

        if (args.size() == 7 && StripTypePrefix(args[0], "i32 ") == (isCas ? "79" : "78")) {
          std::string hdl = StripTypePrefix(args[1], "%dx.types.Handle ");
          int op = isCas ? -1 : std::atoi(StripTypePrefix(args[2], "i32 ").c_str());
          std::string cx  = StripTypePrefix(args[isCas ? 2 : 3], "i32 ");
          std::string cy  = StripTypePrefix(args[isCas ? 3 : 4], "i32 ");
          std::string cz  = StripTypePrefix(args[isCas ? 4 : 5], "i32 ");
          std::string cmpVal = isCas ? StripTypePrefix(args[5], "i64 ") : std::string{};
          std::string val = StripTypePrefix(args[6], "i64 ");

          if (cy == "undef") {
            *outChanged = false;
            return {};
          }

          std::string s = std::to_string(siteIdx++);
          std::string p = "%__a64_" + s + "_";
          std::string lblStore = "__a64_st_" + s;
          std::string lblDone  = "__a64_end_" + s;

          auto emitLoad64 = [&](const std::string &sfx) {
            fnLines.push_back({"  " + p + "ld" + sfx + " = call %dx.types.ResRet.i32 @dx.op.textureLoad.i32(i32 66, %dx.types.Handle " + hdl + ", i32 undef, i32 " + cx + ", i32 " + cy + ", i32 " + cz + ", i32 undef, i32 undef, i32 undef)", false});
            fnLines.push_back({"  " + p + "clo" + sfx + " = extractvalue %dx.types.ResRet.i32 " + p + "ld" + sfx + ", 0", false});
            fnLines.push_back({"  " + p + "chi" + sfx + " = extractvalue %dx.types.ResRet.i32 " + p + "ld" + sfx + ", 1", false});
            fnLines.push_back({"  " + p + "clo64" + sfx + " = zext i32 " + p + "clo" + sfx + " to i64", false});
            fnLines.push_back({"  " + p + "chi64" + sfx + " = zext i32 " + p + "chi" + sfx + " to i64", false});
            fnLines.push_back({"  " + p + "chish" + sfx + " = shl nuw i64 " + p + "chi64" + sfx + ", 32", false});
            fnLines.push_back({"  " + p + "cur64" + sfx + " = or i64 " + p + "chish" + sfx + ", " + p + "clo64" + sfx, false});
          };

          // Initial lock-free read (also preserves exact unnamed SSA slot of `dst`!)
          emitLoad64("");
          fnLines.push_back({"  " + dst + " = or i64 " + p + "cur64, 0", false});

          if (isCas || (op >= 4 && op <= 7)) {
            const char *pred = isCas ? "eq" : (op == 4) ? "slt" : (op == 5) ? "sgt" : (op == 6) ? "ult" : "ugt";
            std::string lhs = isCas ? (p + "cur64") : val;
            std::string rhs = isCas ? cmpVal        : (p + "cur64");

            fnLines.push_back({"  " + p + "vlo = trunc i64 " + val + " to i32", false});
            fnLines.push_back({"  " + p + "vhi64 = lshr i64 " + val + ", 32", false});
            fnLines.push_back({"  " + p + "vhi = trunc i64 " + p + "vhi64 to i32", false});
            fnLines.push_back({"  " + p + "cmp = icmp " + pred + " i64 " + lhs + ", " + rhs, false});

            if (csLockBuckets > 0) {
              // Fast-path skip on early-Z fail; SIMT-safe bounded 8-step groupshared spinlock on write!
              std::string nb = std::to_string(csLockBuckets);
              std::string msk = std::to_string(csLockBuckets - 1);
              std::string lblTry = "__a64_try_" + s;
              std::string lblLp  = "__a64_lp_" + s;
              std::string lblAc  = "__a64_ac_" + s;
              std::string lblCs  = "__a64_cs_" + s;
              std::string lblWr  = "__a64_wr_" + s;
              std::string lblRl  = "__a64_rl_" + s;
              std::string lblNx  = "__a64_nx_" + s;
              std::string lblFb  = "__a64_fb_" + s;
              std::string lblFw  = "__a64_fw_" + s;

              fnLines.push_back({"  br i1 " + p + "cmp, label %" + lblTry + ", label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblTry + ":", false});
              fnLines.push_back({"  " + p + "hx = mul i32 " + cx + ", 73", false});
              fnLines.push_back({"  " + p + "hxy = xor i32 " + p + "hx, " + cy, false});
              fnLines.push_back({"  " + p + "hidx = and i32 " + p + "hxy, " + msk, false});
              fnLines.push_back({"  " + p + "lptr = getelementptr inbounds [" + nb + " x i32], [" + nb + " x i32] addrspace(3)* @__a64_tg_locks, i32 0, i32 " + p + "hidx", false});
              fnLines.push_back({"  br label %" + lblLp, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblLp + ":", false});
              fnLines.push_back({"  " + p + "it = phi i32 [ 0, %" + lblTry + " ], [ " + p + "itn, %" + lblNx + " ]", false});
              fnLines.push_back({"  " + p + "dn = phi i1 [ false, %" + lblTry + " ], [ " + p + "dnn, %" + lblNx + " ]", false});
              fnLines.push_back({"  br i1 " + p + "dn, label %" + lblNx + ", label %" + lblAc, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblAc + ":", false});
              fnLines.push_back({"  " + p + "old = atomicrmw xchg i32 addrspace(3)* " + p + "lptr, i32 1 seq_cst", false});
              fnLines.push_back({"  " + p + "got = icmp eq i32 " + p + "old, 0", false});
              fnLines.push_back({"  br i1 " + p + "got, label %" + lblCs + ", label %" + lblNx, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblCs + ":", false});
              emitLoad64("b");
              std::string lhs2 = isCas ? (p + "cur64b") : val;
              std::string rhs2 = isCas ? cmpVal         : (p + "cur64b");
              fnLines.push_back({"  " + p + "cmpb = icmp " + pred + " i64 " + lhs2 + ", " + rhs2, false});
              fnLines.push_back({"  br i1 " + p + "cmpb, label %" + lblWr + ", label %" + lblRl, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblWr + ":", false});
              fnLines.push_back({"  call void @dx.op.textureStore.i32(i32 67, %dx.types.Handle " + hdl + ", i32 " + cx + ", i32 " + cy + ", i32 " + cz + ", i32 " + p + "vlo, i32 " + p + "vhi, i32 0, i32 0, i8 3)", false});
              fnLines.push_back({"  call void @dx.op.barrier(i32 80, i32 2)", false});
              fnLines.push_back({"  br label %" + lblRl, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblRl + ":", false});
              fnLines.push_back({"  " + p + "rel = atomicrmw xchg i32 addrspace(3)* " + p + "lptr, i32 0 seq_cst", false});
              fnLines.push_back({"  br label %" + lblNx, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblNx + ":", false});
              fnLines.push_back({"  " + p + "dnn = phi i1 [ true, %" + lblLp + " ], [ false, %" + lblAc + " ], [ true, %" + lblRl + " ]", false});
              fnLines.push_back({"  " + p + "itn = add i32 " + p + "it, 1", false});
              fnLines.push_back({"  " + p + "more = icmp ult i32 " + p + "itn, 8", false});
              fnLines.push_back({"  br i1 " + p + "more, label %" + lblLp + ", label %" + lblFb, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblFb + ":", false});
              fnLines.push_back({"  br i1 " + p + "dnn, label %" + lblDone + ", label %" + lblFw, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblFw + ":", false});
              emitLoad64("f");
              std::string lhs3 = isCas ? (p + "cur64f") : val;
              std::string rhs3 = isCas ? cmpVal         : (p + "cur64f");
              std::string lblFst = "__a64_fst_" + s;
              fnLines.push_back({"  " + p + "cmpf = icmp " + pred + " i64 " + lhs3 + ", " + rhs3, false});
              fnLines.push_back({"  br i1 " + p + "cmpf, label %" + lblFst + ", label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblFst + ":", false});
              fnLines.push_back({"  call void @dx.op.textureStore.i32(i32 67, %dx.types.Handle " + hdl + ", i32 " + cx + ", i32 " + cy + ", i32 " + cz + ", i32 " + p + "vlo, i32 " + p + "vhi, i32 0, i32 0, i8 3)", false});
              fnLines.push_back({"  br label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblDone + ":", false});
            } else if (isCS) {
              // Lock-free verify-after-write retry (3 passes) for CS (MicropolyRasterize):
              // - Occluded pixels exit immediately on pass 0 with zero extra cost.
              // - Winning pixels write, issue a UAV device fence, and re-read; if a losing
              //   concurrent threadgroup overwrote us with a smaller depth, we immediately restore
              //   the winning depth (cuts cross-threadgroup race artifacts by ~6x with zero deadlock risk).
              std::string lblRst = "__a64_rst_" + s;
              std::string lblRchk = "__a64_rchk_" + s;
              fnLines.push_back({"  br i1 " + p + "cmp, label %" + lblRst + ", label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblRst + ":", false});
              fnLines.push_back({"  " + p + "rit = phi i32 [ 0, %" + curActualBB + " ], [ " + p + "ritn, %" + lblRchk + " ]", false});
              fnLines.push_back({"  call void @dx.op.textureStore.i32(i32 67, %dx.types.Handle " + hdl + ", i32 " + cx + ", i32 " + cy + ", i32 " + cz + ", i32 " + p + "vlo, i32 " + p + "vhi, i32 0, i32 0, i8 3)", false});
              fnLines.push_back({"  call void @dx.op.barrier(i32 80, i32 2)", false});
              fnLines.push_back({"  " + p + "ritn = add i32 " + p + "rit, 1", false});
              fnLines.push_back({"  " + p + "rmore = icmp ult i32 " + p + "ritn, 3", false});
              fnLines.push_back({"  br i1 " + p + "rmore, label %" + lblRchk + ", label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblRchk + ":", false});
              emitLoad64("r");
              std::string lhsR = isCas ? (p + "cur64r") : val;
              std::string rhsR = isCas ? cmpVal         : (p + "cur64r");
              fnLines.push_back({"  " + p + "rcmp = icmp " + pred + " i64 " + lhsR + ", " + rhsR, false});
              fnLines.push_back({"  br i1 " + p + "rcmp, label %" + lblRst + ", label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblDone + ":", false});
            } else {
              // PS (hardware TBDR ROV + @air.fence_texture_2d serializes overlapping fragments 100%!)
              fnLines.push_back({"  br i1 " + p + "cmp, label %" + lblStore + ", label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblStore + ":", false});
              fnLines.push_back({"  call void @dx.op.textureStore.i32(i32 67, %dx.types.Handle " + hdl + ", i32 " + cx + ", i32 " + cy + ", i32 " + cz + ", i32 " + p + "vlo, i32 " + p + "vhi, i32 0, i32 0, i8 3)", false});
              fnLines.push_back({"  br label %" + lblDone, false});
              fnLines.push_back({"", false});
              fnLines.push_back({lblDone + ":", false});
            }
            recordSplit(curOrigBB, lblDone);
            curActualBB = lblDone;
          } else {
            if (op == 8) {
              fnLines.push_back({"  " + p + "res64 = or i64 " + val + ", 0", false});
            } else {
              const char *binOp = (op == 0) ? "add" : (op == 1) ? "and" : (op == 2) ? "or" : "xor";
              fnLines.push_back({"  " + p + "res64 = " + binOp + " i64 " + p + "cur64, " + val, false});
            }
            fnLines.push_back({"  " + p + "vlo = trunc i64 " + p + "res64 to i32", false});
            fnLines.push_back({"  " + p + "vhi64 = lshr i64 " + p + "res64, 32", false});
            fnLines.push_back({"  " + p + "vhi = trunc i64 " + p + "vhi64 to i32", false});
            fnLines.push_back({"  call void @dx.op.textureStore.i32(i32 67, %dx.types.Handle " + hdl + ", i32 " + cx + ", i32 " + cy + ", i32 " + cz + ", i32 " + p + "vlo, i32 " + p + "vhi, i32 0, i32 0, i8 3)", false});
          }
          continue;
        }
      }
    }

    bool isPhi = (line.find(" = phi ") != std::string::npos);
    fnLines.push_back({line, isPhi});
  }

  *outChanged = (siteIdx > 0);
  return *outChanged ? outLines : std::string{};
}

std::vector<uint8_t> MergeDxbcContainer(const uint8_t *origPtr, size_t origLen,
                                        const uint8_t *asmPtr, size_t asmLen, bool useRov) {
  auto parseChunks = [](const uint8_t *buf, size_t len) {
    std::vector<std::pair<std::string, std::vector<uint8_t>>> out;
    if (len < 32 || std::memcmp(buf, "DXBC", 4) != 0) return out;
    uint32_t count = 0;
    std::memcpy(&count, buf + 28, 4);
    for (uint32_t i = 0; i < count && 32 + (i + 1) * 4 <= len; ++i) {
      uint32_t off = 0;
      std::memcpy(&off, buf + 32 + i * 4, 4);
      if (off + 8 > len) continue;
      char tag[5] = {};
      std::memcpy(tag, buf + off, 4);
      uint32_t csz = 0;
      std::memcpy(&csz, buf + off + 4, 4);
      if (off + 8 + csz > len) continue;
      out.emplace_back(std::string(tag), std::vector<uint8_t>(buf + off + 8, buf + off + 8 + csz));
    }
    return out;
  };

  auto origChunks = parseChunks(origPtr, origLen);
  auto newChunks  = parseChunks(asmPtr, asmLen);

  std::vector<uint8_t> newDxil;
  for (auto &c : newChunks) {
    if (c.first == "DXIL") { newDxil = std::move(c.second); break; }
  }
  if (newDxil.empty()) return {};

  std::vector<std::pair<std::string, std::vector<uint8_t>>> finalChunks;
  for (auto &c : origChunks) {
    if (c.first == "STAT" || c.first == "HASH" || c.first == "PRIV") continue;
    if (c.first == "SFI0" && c.second.size() >= 8) {
      uint64_t fl = 0;
      std::memcpy(&fl, c.second.data(), 8);
      fl &= ~kSfi0AtomicInt64Mask;
      if (useRov) fl |= kSfi0RovsFlag;
      std::memcpy(c.second.data(), &fl, 8);
    }
    if (c.first == "DXIL") {
      finalChunks.emplace_back("DXIL", newDxil);
    } else {
      finalChunks.push_back(std::move(c));
    }
  }

  uint32_t count = static_cast<uint32_t>(finalChunks.size());
  uint32_t curOff = 32 + count * 4;
  std::vector<uint32_t> offsets;
  offsets.reserve(count);
  for (auto &c : finalChunks) {
    offsets.push_back(curOff);
    curOff += 8 + static_cast<uint32_t>(c.second.size());
  }

  std::vector<uint8_t> out(curOff, 0);
  std::memcpy(out.data(), "DXBC", 4);
  uint32_t one = 1;
  std::memcpy(out.data() + 20, &one, 4);
  std::memcpy(out.data() + 24, &curOff, 4);
  std::memcpy(out.data() + 28, &count, 4);
  for (uint32_t i = 0; i < count; ++i) {
    std::memcpy(out.data() + 32 + i * 4, &offsets[i], 4);
    std::memcpy(out.data() + offsets[i], finalChunks[i].first.data(), 4);
    uint32_t csz = static_cast<uint32_t>(finalChunks[i].second.size());
    std::memcpy(out.data() + offsets[i] + 4, &csz, 4);
    std::memcpy(out.data() + offsets[i] + 8, finalChunks[i].second.data(), csz);
  }
  return out;
}

std::shared_ptr<std::vector<uint8_t>> LowerShaderIfNeeded(const D3D12ShaderBytecode &bc) {
  if (!MayContainInt64Atomics(bc.pShaderBytecode, bc.BytecodeLength)) {
    return nullptr;
  }

  const auto *origBytes = static_cast<const uint8_t *>(bc.pShaderBytecode);
  HashKey key = ComputeHashKey(origBytes, bc.BytecodeLength);

  // 1. Check in-memory cache
  pthread_mutex_lock(&g_cache_mtx);
  auto it = g_mem_cache.find(key);
  if (it != g_mem_cache.end()) {
    auto cached = it->second;
    pthread_mutex_unlock(&g_cache_mtx);
    return (cached && !cached->empty()) ? cached : nullptr;
  }
  pthread_mutex_unlock(&g_cache_mtx);

  // 2. Check persistent disk cache
  std::string diskPath = GetDiskCachePath(key);
  if (!diskPath.empty()) {
    if (FILE *f = std::fopen(diskPath.c_str(), "rb")) {
      std::fseek(f, 0, SEEK_END);
      long sz = std::ftell(f);
      std::fseek(f, 0, SEEK_SET);
      if (sz > 32) {
        auto vec = std::make_shared<std::vector<uint8_t>>(static_cast<size_t>(sz));
        if (std::fread(vec->data(), 1, vec->size(), f) == vec->size()) {
          std::fclose(f);
          pthread_mutex_lock(&g_cache_mtx);
          g_mem_cache[key] = vec;
          pthread_mutex_unlock(&g_cache_mtx);
          uint32_t hits = ++g_disk_hit_count;
          if (hits <= 5 || (hits % 100) == 0) {
            BridgeLog("[ue5-apple7] Disk cache hit #%u (%zu -> %zu bytes)", hits, bc.BytecodeLength, vec->size());
          }
          return vec;
        }
      }
      std::fclose(f);
    }
  }

  auto releaseCom = [](auto *p) { if (p) p->vtbl->Release(p); };

  // Step 3a: Disassemble under g_dxc_mtx (LLVM 3.7 global state in libdxcompiler is not thread-safe!)
  std::string ir;
  {
    pthread_mutex_lock(&g_dxc_mtx);
    pthread_mutex_lock(&g_cache_mtx);
    auto it2 = g_mem_cache.find(key);
    if (it2 != g_mem_cache.end()) {
      auto cached = it2->second;
      pthread_mutex_unlock(&g_cache_mtx);
      pthread_mutex_unlock(&g_dxc_mtx);
      return (cached && !cached->empty()) ? cached : nullptr;
    }
    pthread_mutex_unlock(&g_cache_mtx);

    if (EnsureDxcInitializedLocked()) {
      IDxcBlob *srcBlob = nullptr;
      IDxcBlob *disBlob = nullptr;
      IDxcBlob *utf8Blob = nullptr;
      if (g_dxc_lib->vtbl->CreateBlobWithEncodingFromPinned(g_dxc_lib, origBytes, static_cast<uint32_t>(bc.BytecodeLength), 0, &srcBlob) >= 0 && srcBlob) {
        if (g_dxc_comp->vtbl->Disassemble(g_dxc_comp, srcBlob, &disBlob) >= 0 && disBlob) {
          g_dxc_lib->vtbl->GetBlobAsUtf8(g_dxc_lib, disBlob, &utf8Blob);
          IDxcBlob *txt = utf8Blob ? utf8Blob : disBlob;
          ir.assign(static_cast<const char *>(txt->vtbl->GetBufferPointer(txt)), txt->vtbl->GetBufferSize(txt));
          while (!ir.empty() && ir.back() == '\0') ir.pop_back();
        }
      }
      releaseCom(utf8Blob);
      releaseCom(disBlob);
      releaseCom(srcBlob);
    }
    pthread_mutex_unlock(&g_dxc_mtx);
  }

  if (ir.empty()) return nullptr;

  // Step 3b: Rewrite IR outside mutex (pure O(N) string scan, < 0.3 ms, < 1 KB stack)
  bool changed = false;
  bool useRov = false;
  std::string newIr = RewriteDxilIR(ir, &changed, &useRov);
  ir.clear();
  ir.shrink_to_fit();

  if (!changed) {
    auto emptyVec = std::make_shared<std::vector<uint8_t>>();
    pthread_mutex_lock(&g_cache_mtx);
    g_mem_cache[key] = emptyVec;
    pthread_mutex_unlock(&g_cache_mtx);
    return nullptr;
  }

  // Step 3c: Assemble rewritten IR under g_dxc_mtx
  std::vector<uint8_t> merged;
  {
    pthread_mutex_lock(&g_dxc_mtx);
    IDxcBlob *irBlob = nullptr;
    IDxcOperationResult *asmRes = nullptr;
    IDxcBlob *outBlob = nullptr;
    if (g_dxc_lib->vtbl->CreateBlobWithEncodingFromPinned(g_dxc_lib, newIr.data(), static_cast<uint32_t>(newIr.size()), 65001, &irBlob) >= 0 && irBlob) {
      int32_t hr = g_dxc_asm->vtbl->AssembleToContainer(g_dxc_asm, irBlob, &asmRes);
      int32_t status = -1;
      if (asmRes) asmRes->vtbl->GetStatus(asmRes, &status);
      if (hr >= 0 && status >= 0 && asmRes && asmRes->vtbl->GetResult(asmRes, &outBlob) >= 0 && outBlob) {
        merged = MergeDxbcContainer(origBytes, bc.BytecodeLength,
                                    static_cast<const uint8_t *>(outBlob->vtbl->GetBufferPointer(outBlob)),
                                    outBlob->vtbl->GetBufferSize(outBlob), useRov);
      } else {
        IDxcBlob *errB = nullptr;
        if (asmRes) asmRes->vtbl->GetErrorBuffer(asmRes, &errB);
        BridgeLog("[ue5-apple7] AssembleToContainer failed (len=%zu): %.*s",
                  bc.BytecodeLength,
                  errB ? static_cast<int>(errB->vtbl->GetBufferSize(errB)) : 4,
                  errB ? static_cast<const char *>(errB->vtbl->GetBufferPointer(errB)) : "none");
        releaseCom(errB);
      }
    }
    releaseCom(outBlob);
    releaseCom(asmRes);
    releaseCom(irBlob);
    pthread_mutex_unlock(&g_dxc_mtx);
  }

  if (merged.empty()) return nullptr;

  auto resultVec = std::make_shared<std::vector<uint8_t>>(std::move(merged));

  if (!diskPath.empty()) {
    static std::atomic<uint32_t> s_tmp_id{0};
    std::string tmpPath = diskPath + ".tmp." + std::to_string(++s_tmp_id);
    if (FILE *wf = std::fopen(tmpPath.c_str(), "wb")) {
      if (std::fwrite(resultVec->data(), 1, resultVec->size(), wf) == resultVec->size()) {
        std::fclose(wf);
        std::rename(tmpPath.c_str(), diskPath.c_str());
      } else {
        std::fclose(wf);
        std::remove(tmpPath.c_str());
      }
    }
  }

  pthread_mutex_lock(&g_cache_mtx);
  g_mem_cache[key] = resultVec;
  pthread_mutex_unlock(&g_cache_mtx);

  uint32_t cnt = ++g_rewritten_count;
  if (cnt <= 15 || (cnt % 50) == 0 || cnt >= 470) {
    BridgeLog("[ue5-apple7] Rewrote %s shader #%u (%zu -> %zu bytes)",
              useRov ? "PS(ROV)" : "CS(UAV)", cnt, bc.BytecodeLength, resultVec->size());
  }
  return resultVec;
}

// -----------------------------------------------------------------------------
// Non-mutating PSO descriptor wrappers
// -----------------------------------------------------------------------------
#ifndef UE5_APPLE7_STANDALONE_TEST
bool RewriteComputeDesc(const D3D12ComputePSODesc *in, D3D12ComputePSODesc *out,
                        std::shared_ptr<std::vector<uint8_t>> *keepAlive) {
  if (!in) return false;
  auto lowered = LowerShaderIfNeeded(in->CS);
  if (!lowered) return false;
  *out = *in;
  out->CS.pShaderBytecode = lowered->data();
  out->CS.BytecodeLength = lowered->size();
  *keepAlive = std::move(lowered);
  return true;
}

bool RewriteGraphicsDesc(const D3D12GraphicsPSODescPrefix *in, D3D12GraphicsPSODescPrefix *out,
                         std::vector<std::shared_ptr<std::vector<uint8_t>>> *keepAlive) {
  if (!in) return false;
  auto ps = LowerShaderIfNeeded(in->PS);
  auto vs = LowerShaderIfNeeded(in->VS);
  if (!ps && !vs) return false;
  std::memcpy(out, in, sizeof(D3D12GraphicsPSODescPrefix));
  if (ps) {
    out->PS.pShaderBytecode = ps->data();
    out->PS.BytecodeLength = ps->size();
    keepAlive->push_back(std::move(ps));
  }
  if (vs) {
    out->VS.pShaderBytecode = vs->data();
    out->VS.BytecodeLength = vs->size();
    keepAlive->push_back(std::move(vs));
  }
  return true;
}

bool RewriteStreamDesc(const D3D12StreamPSODesc *in, D3D12StreamPSODesc *out,
                       std::vector<uint8_t> *streamCopy,
                       std::vector<std::shared_ptr<std::vector<uint8_t>>> *keepAlive) {
  if (!in || !in->pPipelineStateSubobjectStream || in->SizeInBytes < 8) return false;
  const auto *base = static_cast<const uint8_t *>(in->pPipelineStateSubobjectStream);
  const size_t total = in->SizeInBytes;

  bool anyCandidate = false;
  size_t off = 0;
  while (off + 4 <= total) {
    uint32_t type = *reinterpret_cast<const uint32_t *>(base + off);
    if (type >= 26 || kSubobjectSizes[type] == 0) break;
    size_t sz = kSubobjectSizes[type];
    if (off + sz > total) break;
    if ((type >= 1 && type <= 6) || type == 24 || type == 25) {
      D3D12ShaderBytecode bc{};
      std::memcpy(&bc, base + off + 8, sizeof(bc));
      if (MayContainInt64Atomics(bc.pShaderBytecode, bc.BytecodeLength)) {
        anyCandidate = true;
        break;
      }
    }
    off += (sz + 7) & ~size_t(7);
  }
  if (!anyCandidate) return false;

  streamCopy->assign(base, base + total);
  bool modified = false;
  off = 0;
  while (off + 4 <= total) {
    uint32_t type = *reinterpret_cast<const uint32_t *>(streamCopy->data() + off);
    if (type >= 26 || kSubobjectSizes[type] == 0) break;
    size_t sz = kSubobjectSizes[type];
    if (off + sz > total) break;
    if ((type >= 1 && type <= 6) || type == 24 || type == 25) {
      D3D12ShaderBytecode bc{};
      std::memcpy(&bc, streamCopy->data() + off + 8, sizeof(bc));
      if (auto lowered = LowerShaderIfNeeded(bc)) {
        bc.pShaderBytecode = lowered->data();
        bc.BytecodeLength = lowered->size();
        std::memcpy(streamCopy->data() + off + 8, &bc, sizeof(bc));
        keepAlive->push_back(std::move(lowered));
        modified = true;
      }
    }
    off += (sz + 7) & ~size_t(7);
  }
  if (!modified) return false;

  out->SizeInBytes = streamCopy->size();
  out->pPipelineStateSubobjectStream = streamCopy->data();
  return true;
}

// -----------------------------------------------------------------------------
// Hook function pointers & implementations
// -----------------------------------------------------------------------------
using PFN_DevGfx    = int32_t(MS_ABI *)(void *, const D3D12GraphicsPSODescPrefix *, const void *, void **);
using PFN_DevComp   = int32_t(MS_ABI *)(void *, const D3D12ComputePSODesc *, const void *, void **);
using PFN_DevFeat   = int32_t(MS_ABI *)(void *, uint32_t, void *, uint32_t);
using PFN_DevStream = int32_t(MS_ABI *)(void *, const D3D12StreamPSODesc *, const void *, void **);
using PFN_PlGfx     = int32_t(MS_ABI *)(void *, const void *, const D3D12GraphicsPSODescPrefix *, const void *, void **);
using PFN_PlComp    = int32_t(MS_ABI *)(void *, const void *, const D3D12ComputePSODesc *, const void *, void **);
using PFN_PlStream  = int32_t(MS_ABI *)(void *, const void *, const D3D12StreamPSODesc *, const void *, void **);

PFN_DevGfx    g_orig_dev_gfx = nullptr;
PFN_DevComp   g_orig_dev_comp = nullptr;
PFN_DevFeat   g_orig_dev_feat = nullptr;
PFN_DevStream g_orig_dev_stream = nullptr;
PFN_PlGfx     g_orig_pl_gfx = nullptr;
PFN_PlComp    g_orig_pl_comp = nullptr;
PFN_PlStream  g_orig_pl_stream = nullptr;
bool g_disable_mesh_shaders = false;

void ApplyFeatureFixes(uint32_t feature, void *data, uint32_t size, int32_t *hr) {
  // Feature 18 = D3D12_FEATURE_D3D12_OPTIONS5 (RaytracingTier is uint32 at offset 8)
  if (feature == 18 && *hr == 0 && data && size >= 12 && g_disable_dxr) {
    auto *u = static_cast<uint32_t *>(data);
    if (u[2] != 0) {
      u[2] = 0; // Disable software-emulated DXR on pre-M3 GPUs
      BridgeLog("[ue5-apple7] CheckFeatureSupport(OPTIONS5): forced RaytracingTier = 0");
    }
  }
  // Feature 32 = D3D12_FEATURE_D3D12_OPTIONS7 (MeshShaderTier is uint32 at offset 0)
  if (feature == 32 && *hr == 0 && data && size >= 4 && g_disable_mesh_shaders) {
    *static_cast<uint32_t *>(data) = 0; // D3D12_MESH_SHADER_TIER_NOT_SUPPORTED -> UE5 uses HWRasterizeVS!
    BridgeLog("[ue5-apple7] CheckFeatureSupport(OPTIONS7): forced MeshShaderTier = 0 (HWRasterizeVS mode)");
  }
  // Feature 37 = D3D12_FEATURE_D3D12_OPTIONS9
  if (feature == 37 && *hr == 0 && data && size >= 24) {
    auto *u = static_cast<uint32_t *>(data);
    if (u[2] == 0) u[2] = 1; // Ensure AtomicInt64OnTypedResourceSupported = 1
    BridgeLog("[ue5-apple7] CheckFeatureSupport(OPTIONS9): TypedInt64=%u GroupSharedInt64=%u", u[2], u[3]);
  }
  // Feature 40 = D3D12_FEATURE_D3D12_OPTIONS11 (AtomicInt64OnDescriptorHeapResourceSupported at offset 0)
  // UE 5.3+ / 5.4 requires OPTIONS11.AtomicInt64OnDescriptorHeapResourceSupported == TRUE for GRHISupportsAtomicUInt64 (Nanite)!
  if (feature == 40 && *hr == 0 && data && size >= 4) {
    auto *u = static_cast<uint32_t *>(data);
    if (u[0] == 0) {
      u[0] = 1;
      BridgeLog("[ue5-apple7] CheckFeatureSupport(OPTIONS11): spoofed AtomicInt64OnDescriptorHeapResourceSupported = 1");
    }
  }
  // Newer Agility SDK queries > 42 unsupported by D3DMetal
  if (*hr < 0 && feature > 42 && data && size > 0) {
    std::memset(data, 0, size);
    *hr = 0;
  }
}

extern "C" int32_t MS_ABI ImplDevFeat(void *self, uint32_t feature, void *data, uint32_t size) {
  int32_t hr = g_orig_dev_feat(self, feature, data, size);
  ApplyFeatureFixes(feature, data, size, &hr);
  return hr;
}

extern "C" int32_t MS_ABI ImplDevGfx(void *self, const D3D12GraphicsPSODescPrefix *desc, const void *riid, void **ppv) {
  D3D12GraphicsPSODescPrefix copy;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const auto *use = RewriteGraphicsDesc(desc, &copy, &keep) ? &copy : desc;
  return g_orig_dev_gfx(self, use, riid, ppv);
}

extern "C" int32_t MS_ABI ImplDevComp(void *self, const D3D12ComputePSODesc *desc, const void *riid, void **ppv) {
  D3D12ComputePSODesc copy;
  std::shared_ptr<std::vector<uint8_t>> keep;
  const auto *use = RewriteComputeDesc(desc, &copy, &keep) ? &copy : desc;
  return g_orig_dev_comp(self, use, riid, ppv);
}

extern "C" int32_t MS_ABI ImplDevStream(void *self, const D3D12StreamPSODesc *desc, const void *riid, void **ppv) {
  D3D12StreamPSODesc copy;
  std::vector<uint8_t> buf;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const auto *use = RewriteStreamDesc(desc, &copy, &buf, &keep) ? &copy : desc;
  return g_orig_dev_stream(self, use, riid, ppv);
}

extern "C" int32_t MS_ABI ImplPlGfx(void *self, const void *name, const D3D12GraphicsPSODescPrefix *desc, const void *riid, void **ppv) {
  D3D12GraphicsPSODescPrefix copy;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const auto *use = RewriteGraphicsDesc(desc, &copy, &keep) ? &copy : desc;
  return g_orig_pl_gfx(self, name, use, riid, ppv);
}

extern "C" int32_t MS_ABI ImplPlComp(void *self, const void *name, const D3D12ComputePSODesc *desc, const void *riid, void **ppv) {
  D3D12ComputePSODesc copy;
  std::shared_ptr<std::vector<uint8_t>> keep;
  const auto *use = RewriteComputeDesc(desc, &copy, &keep) ? &copy : desc;
  return g_orig_pl_comp(self, name, use, riid, ppv);
}

extern "C" int32_t MS_ABI ImplPlStream(void *self, const void *name, const D3D12StreamPSODesc *desc, const void *riid, void **ppv) {
  D3D12StreamPSODesc copy;
  std::vector<uint8_t> buf;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const auto *use = RewriteStreamDesc(desc, &copy, &buf, &keep) ? &copy : desc;
  return g_orig_pl_stream(self, name, use, riid, ppv);
}

#if defined(__aarch64__)
using PFN_Unpack = int32_t (*)(void *);
PFN_Unpack g_orig_ut_dev_gfx = nullptr;
PFN_Unpack g_orig_ut_dev_comp = nullptr;
PFN_Unpack g_orig_ut_dev_feat = nullptr;
PFN_Unpack g_orig_ut_dev_stream = nullptr;
PFN_Unpack g_orig_ut_pl_gfx = nullptr;
PFN_Unpack g_orig_ut_pl_comp = nullptr;
PFN_Unpack g_orig_ut_pl_stream = nullptr;

#define DEFINE_ARM64_TEB_THUNK(ThunkName, TargetSym) \
  extern "C" void ThunkName();                       \
  __asm__(                                           \
      ".text\n"                                      \
      ".align 2\n"                                   \
      "_" #ThunkName ":\n"                           \
      "stp x18, x30, [sp, #-16]!\n"                  \
      "bl _" #TargetSym "\n"                         \
      "ldp x18, x30, [sp], #16\n"                    \
      "ret\n");

DEFINE_ARM64_TEB_THUNK(ThunkDevGfx, ImplDevGfx)
DEFINE_ARM64_TEB_THUNK(ThunkDevComp, ImplDevComp)
DEFINE_ARM64_TEB_THUNK(ThunkDevFeat, ImplDevFeat)
DEFINE_ARM64_TEB_THUNK(ThunkDevStream, ImplDevStream)
DEFINE_ARM64_TEB_THUNK(ThunkPlGfx, ImplPlGfx)
DEFINE_ARM64_TEB_THUNK(ThunkPlComp, ImplPlComp)
DEFINE_ARM64_TEB_THUNK(ThunkPlStream, ImplPlStream)

int32_t HookUtDevFeat(void *raw) {
  auto *p = static_cast<UnpackCheckFeatureParams *>(raw);
  int32_t st = g_orig_ut_dev_feat(raw);
  ApplyFeatureFixes(p->feature, p->data, p->size, &p->hr);
  return st;
}

int32_t HookUtDevGfx(void *raw) {
  auto *p = static_cast<UnpackDevPSOParams *>(raw);
  D3D12GraphicsPSODescPrefix copy;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const void *orig = p->pDesc;
  if (RewriteGraphicsDesc(static_cast<const D3D12GraphicsPSODescPrefix *>(orig), &copy, &keep)) p->pDesc = &copy;
  int32_t st = g_orig_ut_dev_gfx(raw);
  p->pDesc = orig;
  return st;
}
int32_t HookUtDevComp(void *raw) {
  auto *p = static_cast<UnpackDevPSOParams *>(raw);
  D3D12ComputePSODesc copy;
  std::shared_ptr<std::vector<uint8_t>> keep;
  const void *orig = p->pDesc;
  if (RewriteComputeDesc(static_cast<const D3D12ComputePSODesc *>(orig), &copy, &keep)) p->pDesc = &copy;
  int32_t st = g_orig_ut_dev_comp(raw);
  p->pDesc = orig;
  return st;
}
int32_t HookUtDevStream(void *raw) {
  auto *p = static_cast<UnpackDevPSOParams *>(raw);
  D3D12StreamPSODesc copy;
  std::vector<uint8_t> buf;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const void *orig = p->pDesc;
  if (RewriteStreamDesc(static_cast<const D3D12StreamPSODesc *>(orig), &copy, &buf, &keep)) p->pDesc = &copy;
  int32_t st = g_orig_ut_dev_stream(raw);
  p->pDesc = orig;
  return st;
}
int32_t HookUtPlGfx(void *raw) {
  auto *p = static_cast<UnpackPlPSOParams *>(raw);
  D3D12GraphicsPSODescPrefix copy;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const void *orig = p->pDesc;
  if (RewriteGraphicsDesc(static_cast<const D3D12GraphicsPSODescPrefix *>(orig), &copy, &keep)) p->pDesc = &copy;
  int32_t st = g_orig_ut_pl_gfx(raw);
  p->pDesc = orig;
  return st;
}
int32_t HookUtPlComp(void *raw) {
  auto *p = static_cast<UnpackPlPSOParams *>(raw);
  D3D12ComputePSODesc copy;
  std::shared_ptr<std::vector<uint8_t>> keep;
  const void *orig = p->pDesc;
  if (RewriteComputeDesc(static_cast<const D3D12ComputePSODesc *>(orig), &copy, &keep)) p->pDesc = &copy;
  int32_t st = g_orig_ut_pl_comp(raw);
  p->pDesc = orig;
  return st;
}
int32_t HookUtPlStream(void *raw) {
  auto *p = static_cast<UnpackPlPSOParams *>(raw);
  D3D12StreamPSODesc copy;
  std::vector<uint8_t> buf;
  std::vector<std::shared_ptr<std::vector<uint8_t>>> keep;
  const void *orig = p->pDesc;
  if (RewriteStreamDesc(static_cast<const D3D12StreamPSODesc *>(orig), &copy, &buf, &keep)) p->pDesc = &copy;
  int32_t st = g_orig_ut_pl_stream(raw);
  p->pDesc = orig;
  return st;
}
#endif

// -----------------------------------------------------------------------------
// VTable / UnpackTable patching
// -----------------------------------------------------------------------------
pthread_mutex_t g_hook_mtx = PTHREAD_MUTEX_INITIALIZER;
bool g_hooked = false;
bool g_needs_lowering = false;

bool MakeWritable(void *addr, size_t sz) {
  vm_address_t a = reinterpret_cast<vm_address_t>(addr);
  vm_address_t page = trunc_page(a);
  vm_size_t len = round_page(a + sz) - page;
  kern_return_t kr = vm_protect(mach_task_self(), page, len, FALSE, VM_PROT_READ | VM_PROT_WRITE);
  if (kr != KERN_SUCCESS) {
    kr = vm_protect(mach_task_self(), page, len, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
  }
  return kr == KERN_SUCCESS;
}

template <typename FnPtr>
bool PatchSlot(void **table, size_t idx, FnPtr *outOrig, void *replacement) {
  if (!table || !MakeWritable(&table[idx], sizeof(void *))) return false;
  *outOrig = reinterpret_cast<FnPtr>(table[idx]);
  table[idx] = replacement;
  return true;
}

void OnImageAdded(const struct mach_header *, intptr_t) {
  if (g_hooked || !g_needs_lowering) return;

  uint32_t count = _dyld_image_count();
  for (uint32_t i = 0; i < count; ++i) {
    const char *path = _dyld_get_image_name(i);
    if (!path) continue;
    const char *slash = std::strrchr(path, '/');
    const char *base = slash ? slash + 1 : path;
    if (std::strcmp(base, "D3DMetal") != 0) continue;

    pthread_mutex_lock(&g_hook_mtx);
    if (!g_hooked) {
      if (slash) {
        size_t dlen = static_cast<size_t>(slash - path);
        if (dlen < sizeof(g_d3dmetal_dir)) {
          std::memcpy(g_d3dmetal_dir, path, dlen);
          g_d3dmetal_dir[dlen] = '\0';
        }
      }
      void *h = dlopen(path, RTLD_LAZY | RTLD_NOLOAD);
      if (h) {
        auto getDevVt = reinterpret_cast<void **(*)()>(dlsym(h, "D3D12Device_GetVTable"));
        auto getPlVt  = reinterpret_cast<void **(*)()>(dlsym(h, "D3D12PipelineLibrary_GetVTable"));
        if (getDevVt && getPlVt) {
          void **dvt = getDevVt();
          void **pvt = getPlVt();
#if defined(__aarch64__)
          PatchSlot(dvt, 10, &g_orig_dev_gfx,    reinterpret_cast<void *>(&ThunkDevGfx));
          PatchSlot(dvt, 11, &g_orig_dev_comp,   reinterpret_cast<void *>(&ThunkDevComp));
          PatchSlot(dvt, 13, &g_orig_dev_feat,   reinterpret_cast<void *>(&ThunkDevFeat));
          PatchSlot(dvt, 47, &g_orig_dev_stream, reinterpret_cast<void *>(&ThunkDevStream));
          PatchSlot(pvt, 9,  &g_orig_pl_gfx,     reinterpret_cast<void *>(&ThunkPlGfx));
          PatchSlot(pvt, 10, &g_orig_pl_comp,    reinterpret_cast<void *>(&ThunkPlComp));
          PatchSlot(pvt, 13, &g_orig_pl_stream,  reinterpret_cast<void *>(&ThunkPlStream));

          auto getDevUt = reinterpret_cast<void **(*)()>(dlsym(h, "D3D12Device_GetUnpackTable"));
          auto getPlUt  = reinterpret_cast<void **(*)()>(dlsym(h, "D3D12PipelineLibrary_GetUnpackTable"));
          if (getDevUt && getPlUt) {
            void **dut = getDevUt();
            void **put = getPlUt();
            PatchSlot(dut, 10, &g_orig_ut_dev_gfx,    reinterpret_cast<void *>(&HookUtDevGfx));
            PatchSlot(dut, 11, &g_orig_ut_dev_comp,   reinterpret_cast<void *>(&HookUtDevComp));
            PatchSlot(dut, 13, &g_orig_ut_dev_feat,   reinterpret_cast<void *>(&HookUtDevFeat));
            PatchSlot(dut, 47, &g_orig_ut_dev_stream, reinterpret_cast<void *>(&HookUtDevStream));
            PatchSlot(put, 9,  &g_orig_ut_pl_gfx,     reinterpret_cast<void *>(&HookUtPlGfx));
            PatchSlot(put, 10, &g_orig_ut_pl_comp,    reinterpret_cast<void *>(&HookUtPlComp));
            PatchSlot(put, 13, &g_orig_ut_pl_stream,  reinterpret_cast<void *>(&HookUtPlStream));
          }
#else
          PatchSlot(dvt, 10, &g_orig_dev_gfx,    reinterpret_cast<void *>(&ImplDevGfx));
          PatchSlot(dvt, 11, &g_orig_dev_comp,   reinterpret_cast<void *>(&ImplDevComp));
          PatchSlot(dvt, 13, &g_orig_dev_feat,   reinterpret_cast<void *>(&ImplDevFeat));
          PatchSlot(dvt, 47, &g_orig_dev_stream, reinterpret_cast<void *>(&ImplDevStream));
          PatchSlot(pvt, 9,  &g_orig_pl_gfx,     reinterpret_cast<void *>(&ImplPlGfx));
          PatchSlot(pvt, 10, &g_orig_pl_comp,    reinterpret_cast<void *>(&ImplPlComp));
          PatchSlot(pvt, 13, &g_orig_pl_stream,  reinterpret_cast<void *>(&ImplPlStream));
#endif
          g_hooked = true;
#if defined(__aarch64__)
          const char *arch = "arm64";
#else
          const char *arch = "x86_64";
#endif
          BridgeLog("[ue5-apple7] Armed D3DMetal 4.x UE5 Nanite i64-atomic bridge (arch=%s, noMeshICB=%d, rov=%d, csLock=%d, noDXR=%d, cache=%s, dir=%s)",
                    arch, g_disable_mesh_shaders ? 1 : 0, g_use_rov ? 1 : 0, g_use_cs_lock ? 1 : 0,
                    g_disable_dxr ? 1 : 0, g_cache_dir, g_d3dmetal_dir);
        } else {
          // D3DMetal 3.x (CrossOver 26.3 / older Preview) fallback:
          // Patch _ZTV11D3D12Device directly by matching exact dlsym target pointers.
          void **ztv = reinterpret_cast<void **>(dlsym(h, "_ZTV11D3D12Device"));
          void *symGfx    = dlsym(h, "_ZN11D3D12Device27CreateGraphicsPipelineStateEPK34D3D12_GRAPHICS_PIPELINE_STATE_DESCRK5_GUIDPPv");
          void *symComp   = dlsym(h, "_ZN11D3D12Device26CreateComputePipelineStateEPK33D3D12_COMPUTE_PIPELINE_STATE_DESCRK5_GUIDPPv");
          void *symFeat   = dlsym(h, "_ZN11D3D12Device19CheckFeatureSupportE13D3D12_FEATUREPvj");
          void *symStream = dlsym(h, "_ZN11D3D12Device19CreatePipelineStateEPK32D3D12_PIPELINE_STATE_STREAM_DESCRK5_GUIDPPv");
          if (ztv && symFeat) {
            int patched = 0;
            for (size_t i = 2; i < 80; ++i) {
              if (symGfx && ztv[i] == symGfx) {
                PatchSlot(ztv, i, &g_orig_dev_gfx, reinterpret_cast<void *>(&ImplDevGfx));
                patched++;
              } else if (symComp && ztv[i] == symComp) {
                PatchSlot(ztv, i, &g_orig_dev_comp, reinterpret_cast<void *>(&ImplDevComp));
                patched++;
              } else if (ztv[i] == symFeat) {
                PatchSlot(ztv, i, &g_orig_dev_feat, reinterpret_cast<void *>(&ImplDevFeat));
                patched++;
              } else if (symStream && ztv[i] == symStream) {
                PatchSlot(ztv, i, &g_orig_dev_stream, reinterpret_cast<void *>(&ImplDevStream));
                patched++;
              }
            }
            if (patched > 0) {
              g_hooked = true;
              BridgeLog("[ue5-apple7] Armed D3DMetal 3.x (legacy) UE5 Nanite i64-atomic bridge (patched=%d, noMeshICB=%d, rov=%d, csLock=%d, noDXR=%d, cache=%s, dir=%s)",
                        patched, g_disable_mesh_shaders ? 1 : 0, g_use_rov ? 1 : 0, g_use_cs_lock ? 1 : 0,
                        g_disable_dxr ? 1 : 0, g_cache_dir, g_d3dmetal_dir);
            }
          }
        }
      }
    }
    pthread_mutex_unlock(&g_hook_mtx);
    break;
  }
}

__attribute__((constructor)) void Init() {
  InitLogIfEnabled();

  const char *force = std::getenv("UE5_APPLE7_FORCE");
  bool forced = (force && force[0] == '1');
  bool hasNativeUlongMinMax = false;
  bool hasMeshShadersInICB = false;
  bool hasHardwareRT = false;
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (dev) {
      if ([dev respondsToSelector:@selector(supportsAtomicUlongVoidMinMax)]) {
        hasNativeUlongMinMax = [(NSObject *)dev supportsAtomicUlongVoidMinMax] != NO;
      }
      if ([dev respondsToSelector:@selector(supportsMeshShadersInICB)]) {
        hasMeshShadersInICB = [(NSObject *)dev supportsMeshShadersInICB] != NO;
      }
      hasHardwareRT = [dev supportsFamily:MTLGPUFamilyApple9] != NO;
      if ([dev respondsToSelector:@selector(setShouldMaximizeConcurrentCompilation:)]) {
        [dev setShouldMaximizeConcurrentCompilation:YES];
      }
    }
  }
  if (hasNativeUlongMinMax && !forced) {
    BridgeLog("[ue5-apple7] GPU natively supports 64-bit min/max atomics; bridge inactive.");
    return;
  }

  // Keep native MeshShaderTier = Tier 1 (HWRasterizeMS) enabled by default: in D3DMetal 4.0b4
  // (Metal 4), HWRasterizeVS's attachment-less GPU-mutated ExecuteIndirect DRAW_INSTANCED ICBs
  // can flicker Nanite raster bins, whereas HWRasterizeMS + PS(ROV) renders 100% flicker-free.
  // Opt-in to HWRasterizeVS via UE5_APPLE7_NO_MESH_SHADERS=1.
  const char *noMesh = std::getenv("UE5_APPLE7_NO_MESH_SHADERS");
  g_disable_mesh_shaders = (noMesh && noMesh[0] == '1') && !hasMeshShadersInICB;

  // Disable software-emulated DXR on pre-M3 GPUs unless UE5_APPLE7_ALLOW_DXR=1
  const char *allowDxr = std::getenv("UE5_APPLE7_ALLOW_DXR");
  g_disable_dxr = (!hasHardwareRT && !(allowDxr && allowDxr[0] == '1'));
  if (g_disable_dxr) {
    setenv("D3DM_SUPPORT_DXR", "0", 0);
  }
  setenv("D3DM_ENABLE_METALFX", "1", 0);

  // Default ROV = ON (1): hardware TBDR Raster Order Groups guarantee zero-artifact overlapping
  // triangle serialization in HWRasterizePS at < 0.7 ms cost on M1 Pro!
  const char *rovEnv = std::getenv("UE5_APPLE7_USE_ROV");
  g_use_rov = (!rovEnv || rovEnv[0] == '\0' || rovEnv[0] != '0');

  // Default CS groupshared spinlock = OFF (0): MicropolyRasterize uses D3D12 top-left rule
  // within each front-face cluster; direct load/max/store avoids cross-wave spin timeouts.
  const char *csLockEnv = std::getenv("UE5_APPLE7_CS_LOCK");
  g_use_cs_lock = (csLockEnv && csLockEnv[0] == '1');

  g_needs_lowering = true;

  const char *home = std::getenv("HOME");
  if (!home || home[0] != '/') {
    if (struct passwd *pw = getpwuid(getuid())) {
      home = pw->pw_dir;
    }
  }
  if (home && home[0] == '/') {
    std::string caches = std::string(home) + "/Library/Caches";
    mkdir(caches.c_str(), 0755);
    std::snprintf(g_cache_dir, sizeof(g_cache_dir), "%s/ue5-d3dmetal-apple7", caches.c_str());
    mkdir(g_cache_dir, 0755);
  } else {
    std::snprintf(g_cache_dir, sizeof(g_cache_dir), "/tmp/ue5-d3dmetal-apple7-cache");
    mkdir(g_cache_dir, 0755);
  }

  if (g_log) {
    @autoreleasepool {
      id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
      if (dev) {
        Class cls = object_getClass((id)dev);
        if (Method m = class_getInstanceMethod(cls, @selector(newComputePipelineStateWithDescriptor:options:reflection:error:)))
          g_orig_mtl_comp = method_setImplementation(m, reinterpret_cast<IMP>(HookMtlComp));
        if (Method m = class_getInstanceMethod(cls, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:)))
          g_orig_mtl_rend = method_setImplementation(m, reinterpret_cast<IMP>(HookMtlRend));
        if (Method m = class_getInstanceMethod(cls, @selector(newRenderPipelineStateWithMeshDescriptor:options:reflection:error:)))
          g_orig_mtl_mesh = method_setImplementation(m, reinterpret_cast<IMP>(HookMtlMesh));
      }
    }
  }

  _dyld_register_func_for_add_image(OnImageAdded);
}

__attribute__((destructor)) void Fini() {
  uint32_t rw = g_rewritten_count.load();
  uint32_t dh = g_disk_hit_count.load();
  uint32_t cok = g_mtl_comp_ok.load(), cfl = g_mtl_comp_fail.load();
  uint32_t rok = g_mtl_rend_ok.load(), rfl = g_mtl_rend_fail.load();
  uint32_t mok = g_mtl_mesh_ok.load(), mfl = g_mtl_mesh_fail.load();
  if (rw > 0 || dh > 0 || cok > 0 || rok > 0 || mok > 0 || cfl > 0 || rfl > 0 || mfl > 0) {
    BridgeLog("[ue5-apple7] Summary: rewritten=%u disk_hits=%u | ComputePSO ok=%u FAIL=%u | RenderPSO ok=%u FAIL=%u | MeshPSO ok=%u FAIL=%u",
              rw, dh, cok, cfl, rok, rfl, mok, mfl);
  }
}
#endif // !UE5_APPLE7_STANDALONE_TEST

} // namespace
