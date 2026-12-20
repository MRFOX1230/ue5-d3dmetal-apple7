#define UE5_APPLE7_STANDALONE_TEST 1
#include "../src/ue5_d3dmetal_apple7.mm"

using PFN_IRCompilerCreate = void *(*)();
using PFN_IRCompilerDestroy = void (*)(void *);
using PFN_IRCompilerIgnoreRootSignature = void (*)(void *, bool);
using PFN_IRObjectCreateFromDXIL = void *(*)(const uint8_t *, size_t, int);
using PFN_IRCompilerAllocCompileAndLink = void *(*)(void *, const char *, const void *, void **);
using PFN_IRObjectGetMetalLibBinary = bool (*)(const void *, int, void *);
using PFN_IRMetalLibBinaryCreate = void *(*)();
using PFN_IRMetalLibGetBytecodeSize = size_t (*)(const void *);
using PFN_IRMetalLibGetBytecode = size_t (*)(const void *, uint8_t *);
using PFN_IRObjectGetMetalIRShaderStage = int (*)(const void *);

static std::vector<uint8_t> LoadBytes(const std::string &path) {
  FILE *f = std::fopen(path.c_str(), "rb");
  if (!f) return {};
  std::fseek(f, 0, SEEK_END);
  long sz = std::ftell(f);
  std::fseek(f, 0, SEEK_SET);
  if (sz <= 0) { std::fclose(f); return {}; }
  std::vector<uint8_t> buf(static_cast<size_t>(sz));
  std::fread(buf.data(), 1, buf.size(), f);
  std::fclose(f);
  return buf;
}

int main() {
  const char *d3dmDir = "/Users/foxyc/Library/Application Support/notproton/runners/crossover-27.0.0.41428-fex/CrossOver/lib/apple_gptk/external/D3DMetal.framework/Versions/A";
  std::snprintf(g_d3dmetal_dir, sizeof(g_d3dmetal_dir), "%s", d3dmDir);
  g_use_rov = true;
  g_use_cs_lock = false;

  std::string ircPath = std::string(d3dmDir) + "/Resources/libmetalirconverter.dylib";
  void *hIrc = dlopen(ircPath.c_str(), RTLD_LAZY);
  if (!hIrc) {
    std::fprintf(stderr, "Failed to dlopen %s: %s\n", ircPath.c_str(), dlerror());
    return 1;
  }

  auto IRCompilerCreate = reinterpret_cast<PFN_IRCompilerCreate>(dlsym(hIrc, "IRCompilerCreate"));
  auto IRCompilerIgnoreRootSignature = reinterpret_cast<PFN_IRCompilerIgnoreRootSignature>(dlsym(hIrc, "IRCompilerIgnoreRootSignature"));
  auto IRObjectCreateFromDXIL = reinterpret_cast<PFN_IRObjectCreateFromDXIL>(dlsym(hIrc, "IRObjectCreateFromDXIL"));
  auto IRCompilerAllocCompileAndLink = reinterpret_cast<PFN_IRCompilerAllocCompileAndLink>(dlsym(hIrc, "IRCompilerAllocCompileAndLink"));
  auto IRObjectGetMetalLibBinary = reinterpret_cast<PFN_IRObjectGetMetalLibBinary>(dlsym(hIrc, "IRObjectGetMetalLibBinary"));
  auto IRMetalLibBinaryCreate = reinterpret_cast<PFN_IRMetalLibBinaryCreate>(dlsym(hIrc, "IRMetalLibBinaryCreate"));
  auto IRMetalLibGetBytecodeSize = reinterpret_cast<PFN_IRMetalLibGetBytecodeSize>(dlsym(hIrc, "IRMetalLibGetBytecodeSize"));
  auto IRMetalLibGetBytecode = reinterpret_cast<PFN_IRMetalLibGetBytecode>(dlsym(hIrc, "IRMetalLibGetBytecode"));
  auto IRObjectGetMetalIRShaderStage = reinterpret_cast<PFN_IRObjectGetMetalIRShaderStage>(dlsym(hIrc, "IRObjectGetMetalIRShaderStage"));

  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  std::printf("Testing on GPU: %s\n", [[dev name] UTF8String]);

  auto compileDxilToLib = [&](const uint8_t *ptr, size_t len, const char *entry, const char *saveMtlb = nullptr) -> id<MTLLibrary> {
    void *irc = IRCompilerCreate();
    IRCompilerIgnoreRootSignature(irc, true);
    void *obj = IRObjectCreateFromDXIL(ptr, len, 0);
    if (!obj) { std::printf("  ERROR: IRObjectCreateFromDXIL failed\n"); return nil; }
    void *err = nullptr;
    void *mobj = IRCompilerAllocCompileAndLink(irc, entry, obj, &err);
    if (!mobj) { std::printf("  ERROR: IRCompilerAllocCompileAndLink failed\n"); return nil; }
    int stage = IRObjectGetMetalIRShaderStage(mobj);
    void *bin = IRMetalLibBinaryCreate();
    IRObjectGetMetalLibBinary(mobj, stage, bin);
    size_t sz = IRMetalLibGetBytecodeSize(bin);
    std::vector<uint8_t> mb(sz);
    IRMetalLibGetBytecode(bin, mb.data());
    if (saveMtlb) {
      if (FILE *wf = std::fopen(saveMtlb, "wb")) { std::fwrite(mb.data(), 1, mb.size(), wf); std::fclose(wf); }
    }
    dispatch_data_t dd = dispatch_data_create(mb.data(), mb.size(), dispatch_get_main_queue(), DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *nsErr = nil;
    id<MTLLibrary> lib = [dev newLibraryWithData:dd error:&nsErr];
    if (!lib) {
      std::printf("  ERROR: newLibraryWithData failed: %s\n", [[nsErr localizedDescription] UTF8String]);
    }
    return lib;
  };

  const std::string dumpDir = "/Users/foxyc/.gemini/antigravity/brain/fee8b981-c3cd-42d4-92b6-838004023f98/scratch/dxil_dumps";
  int failures = 0;

  for (int i = 1; i <= 5; ++i) {
    char name[64];
    std::snprintf(name, sizeof(name), "/fail_cs_%02d.dxil", i);
    auto orig = LoadBytes(dumpDir + name);
    D3D12ShaderBytecode bc{orig.data(), orig.size()};
    auto lowered = LowerShaderIfNeeded(bc);
    if (!lowered) {
      std::printf("[CS %02d] FAILED to lower DXIL!\n", i);
      ++failures;
      continue;
    }
    id<MTLLibrary> lib = compileDxilToLib(lowered->data(), lowered->size(), "MicropolyRasterize",
                                          (i == 2) ? "/private/var/folders/yp/0p67z7w94jl_n_g0b8mjyp3m0000gn/T/opencode/cs02_gc.metallib" : nullptr);
    if (!lib) { ++failures; continue; }
    id<MTLFunction> fn = [lib newFunctionWithName:[[lib functionNames] firstObject]];
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) {
      std::printf("[CS %02d] MTLComputePipelineState FAILED: %s\n", i, [[err localizedDescription] UTF8String]);
      ++failures;
    } else {
      std::printf("[CS %02d] PASS (%zu -> %zu bytes, maxThreads=%lu)\n",
                  i, orig.size(), lowered->size(), (unsigned long)pso.maxTotalThreadsPerThreadgroup);
    }
  }

  for (int i = 1; i <= 5; ++i) {
    char msName[64], psName[64];
    std::snprintf(msName, sizeof(msName), "/fail_mesh_ms_%02d.dxil", i);
    std::snprintf(psName, sizeof(psName), "/fail_mesh_ps_%02d.dxil", i);
    auto origMs = LoadBytes(dumpDir + msName);
    auto origPs = LoadBytes(dumpDir + psName);
    D3D12ShaderBytecode psBc{origPs.data(), origPs.size()};
    auto loweredPs = LowerShaderIfNeeded(psBc);
    if (!loweredPs) {
      std::printf("[PS %02d] FAILED to lower DXIL!\n", i);
      ++failures;
      continue;
    }
    id<MTLLibrary> msLib = compileDxilToLib(origMs.data(), origMs.size(), "HWRasterizeMS");
    id<MTLLibrary> psLib = compileDxilToLib(loweredPs->data(), loweredPs->size(), "HWRasterizePS");
    if (!msLib || !psLib) { ++failures; continue; }
    id<MTLFunction> msFn = [msLib newFunctionWithName:[[msLib functionNames] firstObject]];
    id<MTLFunction> fsFn = [psLib newFunctionWithName:[[psLib functionNames] firstObject]];
    MTLMeshRenderPipelineDescriptor *mpd = [[MTLMeshRenderPipelineDescriptor alloc] init];
    mpd.meshFunction = msFn;
    mpd.fragmentFunction = fsFn;
    mpd.rasterSampleCount = 1;
    NSError *err = nil;
    id<MTLRenderPipelineState> rpso = [dev newRenderPipelineStateWithMeshDescriptor:mpd options:MTLPipelineOptionNone reflection:nil error:&err];
    if (!rpso) {
      std::printf("[PS %02d] AGX Mesh+ROV Pipeline FAILED: %s\n", i, [[err localizedDescription] UTF8String]);
      ++failures;
    } else {
      std::printf("[PS %02d] PASS AGX Mesh+ROV PSO (%zu -> %zu bytes, maxMeshThreads=%lu)\n",
                  i, origPs.size(), loweredPs->size(), (unsigned long)rpso.maxTotalThreadsPerMeshThreadgroup);
    }
  }

  std::printf("Verification finished: %d failures.\n", failures);
  return failures == 0 ? 0 : 1;
}
