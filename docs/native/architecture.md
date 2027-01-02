# NativeXe 架构

本文描述 `native/` 与 `backend/` 的分层、职责、内存与同步模型，以及运行期环境变量与调试开关。里程碑与路线图见 [milestones.md](milestones.md)，上游取舍见 [upstream-map.md](upstream-map.md)。

## 1. 目标与范围

- **目标**：在 macOS 26 Tahoe（x86_64）上，让 Intel Arc 130T（`8086:7D51`，Xe-LPG+ / graphics 12.70）走一条原生路径：
  `Metal API → AIR 2.9 → NIR → Xe-LPG ISA → genxml 命令流 → i915 softpin → GuC → Xe-LPG`
  **不经过 Vulkan / metal2vulkan / ANV / SPIR-V**。
- **底座**：复用并维护 i915-on-XNU 内核与显示栈（`shim/`、`xkpi/`、`kexts/{XeGfxAccel,XeGfxIntelFB,XeGfxAGDC}`）。
- **非目标（当前大版本）**：光追、mesh shader、MetalFX、MPS、其他 GPU 代际、ARM64。

## 2. 分层与数据流

```
                        ┌──────────────────────────────┐
                        │  native/metal                │  ObjC++（NX* 类）
                        │  NXDevice : MTLIOAccelDevice │
                        │  CommandQueue / Buffer / Encoders
                        └───────┬──────────────┬───────┘
              .metallib (AIR)   │              │  Metal 编码状态（管线、绑定、render pass）
                                ▼              ▼
                 ┌──────────────────┐   ┌──────────────┐
                 │ native/air-to-nir│   │ native/xe-plan│
                 │ AIR 2.4–2.9 → NIR│   │ 状态 → 计划    │
                 └────────┬─────────┘   └──────┬───────┘
                          ▼                    ▼
                 ┌──────────────────┐   ┌──────────────┐
                 │ native/nir-to-xe │   │ native/xe-cmd│  genxml pack
                 │ NIR → Xe ISA     │──▶│ → 命令流      │
                 └──────────────────┘   └──────┬───────┘
                                               ▼
                                    ┌────────────────────┐
                                    │ backend (nx_backend.h) │
                                    │ xnu-i915 / linux-i915  │
                                    └────────────────────┘
```

依赖方向严格单向：`metal → (air-to-nir → nir-to-xe) / xe-plan → xe-cmd → backend`。模块间只通过 `include/` 里的 C 接口交互，`native/` 不直接发 `ioctl`。

### 2.1 `native/metal` —— Metal 设备插件

- **形态**：构建为 `/Library/GPUBundles/NXMTLDriver.bundle`（ObjC++），入口类 `NXDevice` 继承 `MTLIOAccelDevice`，实现 `<MTLDevice, MTLDeviceSPI>`；macOS 通过 `-initWithAcceleratorPort:` 实例化。
- **职责**：
  - 实现 Metal 对象语义：`NXDevice`、`NXCommandQueue`、`NXCommandBuffer`、`NXComputeCommandEncoder`、`NXRenderCommandEncoder`、`NXBlitCommandEncoder`、`NXBuffer`、`NXTexture`、`NXSamplerState`、`NXDepthStencilState`、`NXLibrary`、`NXFunction`、`NXComputePipelineState`、`NXRenderPipelineState`、`NXFence`、`NXEvent` / `NXSharedEvent`、`NXProtocolStub`。
  - `.metallib` / MSL 源码编译 → `air-to-nir` → `nir-to-xe`；`NXDevice` 将结果落盘到磁盘着色器缓存（`NXSC-v5`）。
  - 管理资源、编码器批处理、IOSurface 导入/跨进程共享（`flink` / `NXVramTag`）及异步提交调度。

### 2.2 `native/air-to-nir` —— AIR → NIR

- **复用来源**：UniXNU/NativeMetal 的 `cpp/air-to-nir`（BSD-2-Clause-Patent，零 libLLVM Bitstream 读取器 + AIR 2.4–2.9 前端），剥离 Adreno/IR3 后端，统一对接 Mesa 26.2.5 NIR ABI（`-DHAVE_FUNC_ATTRIBUTE_PACKED=1 -DHAVE_ENDIAN_H=1`）。
- **能力**：支持 vertex / fragment / compute、函数常量（索引与命名）、`MTLLinkedFunctions` 跨模块链接与 `specializedName` 别名、内联采样器反射、跨阶段 `[[user(...)]]` / `generated(...)` varying 名称重链接、双源混合 `FRAG_RESULT_DUAL_SRC_BLEND`。

### 2.3 `native/nir-to-xe` —— NIR → Xe-LPG ISA

- 封装 Mesa 26.2.5 `intel/compiler`（`brw_preprocess_nir`、`brw_compile_cs/vs/fs`），目标芯片锁定 `0x7D51`（graphics 12.70，实际 URB 从 GuC HWCONFIG 读取为 `480 KiB`）。
- **编译隔离与缓存**：在 4 槽并发的 `fork()` 子进程池内执行 Mesa 编译（防止 Mesa 内部 trap 杀死宿主进程），缓存分三层：L1 进程内 `g_nx_stage_cache`、L1.5 跨进程阶段磁盘缓存 `NXST-v1`（`<cache_dir>/stage/*.nxs`，通过 `nx_compile_cache_dir()` 复用缓存目录，在 `AIR -> NIR` 之前直接命中并恢复 `nx_shader_bin` / `inline_samplers` / `varying_names` / 自读分析掩码）、L2 编译产物缓存 `NXSC-v5`（键含芯片指纹、版本签名 `NXSC-v5|mesa-26.2.5` 与 `nir_serialize` SHA-256）。`NXLibrary` 对 `.metallib` 按 `NSDataReadingMappedIfSafe` 映射并仅哈希一次 `_dataHash`（避免对 153 MiB `QuartzCore/default.metallib` 逐函数重复复制与 SHA-256）。

### 2.4 `native/xe-cmd` —— genxml 命令流与 ISL 布局

- 使用 Mesa 26.2.5 `gen125_pack.h` 与 `libisl` 打包硬件命令与表面状态，不手写寄存器位域：
  - **Compute**：`STATE_BASE_ADDRESS`、`PIPELINE_SELECT(GPGPU)`、`CFE_STATE`、`COMPUTE_WALKER`（InlineData 含 >4 槽 GPU VA 指针表）。
  - **3D Render**：`3DSTATE_*`（支持 2-RT MRT、双源混合、16 顶点缓冲槽 + `VF_INSTANCING`、Metal `CutIndex` primitive restart、`NonPerspectiveBarycentricEnable`、256 纹理槽 / 16 sampler 槽、Depth/Stencil Tile4、批内安全固定功能包跳过、无条件 `3DPRIMITIVE_EXTENDED` 清 `ExtendedParameter0`）。
  - **BLT**：`GFX125_XY_BLOCK_COPY_BLT`（Linear / Tile4 双向拷贝，提交至 `I915_EXEC_BLT`）。

### 2.5 `backend/` —— 提交后端

统一接口见 [backend/include/nx_backend.h](../../backend/include/nx_backend.h)：

- `backend/xnu-i915`（macOS 生产后端）：自带 Mesa UAPI 头（不依赖 libdrm），实现 softpin（`EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS`）+ `I915_EXEC_NO_RELOC` + context；1 MiB 对齐的 `std::map` 双向合并 ppGTT VA free-list；`GEM_MMAP_OFFSET(WC/WB)` + `'N' 0x40/0x41` 映射；`'N' 0x44/0x45` `flink` 跨进程共享；沙盒只读节点经 `NMXAccel` `'XGDR'` user client 转发 ioctl（method 0）与完成标记（selector 1）；`I915_EXEC_USE_EXTENSIONS` timeline syncobj API；进程级 `g_nx_vm_lock` 串行化 `vm_map` 变更 ioctl。
- `backend/linux-i915`（Linux M0 探针）：等价的裸 `ioctl` softpin 参考实现。

## 3. 内存与表面模型

- **统一内存**：Xe-LPG+ 为核显，所有 GEM BO 位于系统内存，通过 ppGTT 映射给 GPU，分配时即确定固定 48-bit GPU VA。
- **纹理布局**：颜色纹理与多级 Mipmap（最多 16 级）采用 ISL linear 布局；深度/模板附件（D32F/D16/S8/D32F_S8/D24_S8）采用 Tile4（1 MiB 对齐）。
- **IOSurface 与 NoCopy 缓冲通用内存架构（无进程名特判）**：
  - 所有 Metal 客户端统一共享 `rtSurfCache`（RenderTarget / ShaderWrite 及晋升的热态动态大表面 `IOSurface` LRU，64 项 / 384 MiB），复用 `GEM_USERPTR` BO 并保活 `flink` 句柄，消除客户端每帧重复 wire 抖动；`backend/xnu-i915` `bo_pool` 扩至 1024 项 / 256 MiB 消除图标密集型客户端（如 `Spotlight`）的 `MUNMAP` 抖动；
  - 所有进程的只读 `ShaderRead` `IOSurface` 优先走 `NXVramTag` (`NXV2`，Render/Blit 写端均发布) + `flink`（`'N' 0x44/0x45`）跨进程零拷贝共享物理页（不受 24 MiB 限制、不因 `CAMetalLayer` 递增 `seed` 失配，释放时延后到 `_waitQueue` 先 `GEM_CLOSE` 再 `CFRelease`）；无有效 tag 时回退 `WB` `shm` staging 缓存 + `IOSurfaceGetSeed` 脏跳过，动态 `>= 2 MiB` 表面触发 `recopy` 且页表可写时自动晋升到 `rtSurfCache` 零拷贝（`/Library/XeGfx/noshmzero` 可 1 秒热关）；
  - `newBufferWithBytesNoCopy:` 经 `mach_vm_region_recurse` 分类：可写匿名页对齐缓冲走 `GEM_USERPTR` 零拷贝，只读映射走一次性 WB 拷贝（`_hostImmutable=YES`，0 `memcmp`、0 `EFAULT`），其余或开启 `/Library/XeGfx/nonocopyup` 时回退 `WB` staging + `didModifyRange:` 局部同步；
  - 批内颜色附件自采样优先走**零拷贝原位自读（Attachment Feedback Loop）**：`nx_nir_analyze_fs_tex()` 在编译后不改 `NXSC-v5` 磁盘缓存的前提下分析 FS NIR，凡所有别名 RT 纹理槽均证实为 2D 非数组 `txf(uint2/int2(gl_FragCoord.xy), lod=0)`（如 QuartzCore `fixed_frag_lph_cph` `*Bvcm*` 与 RenderBox 可编程混合）且单级同 BO 时，直接绑定 `_colorTexture` 零 `targetSnapshot` / 零 `copyPs`，并按 `64×64` `flushDirtyRow` 瓦片位图仅在与未刷新写区重叠时发射对齐 Mesa `iris_texture_barrier` 的最小 `RT+Tile+CS_STALL + TexInv`（`/Library/XeGfx/nodirectselfread` 可 1 秒热关）；含邻域采样/偏置读取的着色器仍走 8 槽多 RT LRU `dirtyRow` + 像素级前瞻快照合并（`/Library/XeGfx/nocoalesce`）+ `NX_CMD_DRAW_COLOR_ONLY_FLUSH`；批内 draw 通过 `NX_CMD_DRAW_SKIP_VF_STALL` 免去逐 draw `VF` CS Stall。
- **进程可见性**：`NXDevice initWithAcceleratorPort:` 读取 `/Library/GPUBundles/nvmtl-allow.txt`（`-name` 拒绝、`!name` 仅 armed 时放行、`*` 通配），`NX_TEST_PLUGIN` 进程内测试自动放行。M4 主线 1 已完结（2026-12-29），真机现以 `!*` 全系统放行（含 `SecurityAgent`）。

## 4. 同步与显示呈现

- **双队列异步提交**：`NXDevice` 持 `_execQueue`（串行编码与 `EXECBUFFER2` 提交）与 `_waitQueue`（串行等待完成、触发 `Completed` 回调与释放槽位），配合 3 槽渲染池与持久化 compute/BLT 池。
- **硬件同步**：`backend/xnu-i915` 支持 `DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES` 与 `SYNCOBJ_TIMELINE_WAIT`；`NXDevice` 默认启用硬件 timeline syncobj 等待（设 `NX_USE_TIMELINE=0` 可回退 `GEM_WAIT`）。
- **零拷贝翻页（`zcflip`）与非合成器流水线**：`WindowServer` 在 `debug.nvaccel_surface_gpu_on=1` 下，通过 `'XGDR'` selector 1（`wsmark`）能力探测（无进程名特判）激活 `NXCaPacing` 并标记写入中的 `IOSurface` pending/ready，`commitAndWaitUntilSubmitted` 仅等待 `Scheduled`，由 `XeGfxAccel` 异步翻页线程等待完成并直扫上屏；非合成器进程的纯内部离屏 render pass 亦只等 `Scheduled` 重叠编码与执行（`getBytes:` 回读前自动排空 `_waitQueue`），写 `IOSurface` 或含 compute/blit/event 时仍等待 `Completed`，防止跨进程撕裂与横纹。
- **显示栈**：由 `XeGfxIntelFB`（硬件光标、eDP/EDID、`NVRMTiming`）+ `XeGfxAGDC`（K5 link / plane-scaler）提供。

## 5. 环境变量与热开关

| 开关 / 环境变量 | 作用 |
|---|---|
| `NX_LOG=info\|all` | 输出提交 BO 列表、诊断与调试日志（默认仅记录关键 `NativeXe:` 错误到 `os_log`） |
| `NX_SHADER_CACHE_DIR=<dir>` | 指定着色器磁盘缓存目录（默认 `$DARWIN_USER_CACHE_DIR/org.nativexe.sc`） |
| `NX_NO_SHADER_CACHE=1` | 禁用着色器磁盘缓存 |
| `NX_USE_TIMELINE=0` | 禁用硬件 timeline syncobj 等待并回退 `GEM_WAIT`（默认启用） |
| `NX_TEST_PLUGIN=<path>` | 进程内 `dlopen` 测试指定 `NXMTLDriver`，绕过系统 bundle 与白名单 |
| `NX_TEST_METALLIB=<path>` | 测试时跳过 MSL 源码编译，直接加载 `.metallib` |
| `/Library/XeGfx/nodirectselfread` / `nolazysnap` / `nocoalesce` / `nosurfpin` / `noshmstage` / `noshmseed` / `noshmzero` / `notriplebuf` / `nonocopyup` / `vfstall` | 无需重启 `WindowServer` 的 1 秒热关/热开调试开关（`nodirectselfread` 关闭 1:1 零拷贝原位自读退回 `copyPs`、`nocoalesce` 关闭前瞻快照合并、`noshmzero` 关闭无 tag 大表面零拷贝晋升、`nonocopyup` 关闭 NoCopy `GEM_USERPTR`、`vfstall` 恢复每 draw VF stall） |

## 6. 电源管理与休眠/唤醒层级

- **电源树顺序**：`GFX0@2 (IOPCIDevice)` → `XeGfxResident`（0=Off, 1=On）→ `NMXAccel`（0=Off, 1=On），与 `XeGfxIntelFramebuffer`（继承 `IONDRVFramebuffer`，已接入 `IOPower`）并行挂于 `GFX0@2` 下。`IOPCIFamily` 仍负责 `GFX0@2` 的 PCI 配置保存/恢复与 D0↔D3 切换。
- **`XeGfx.kext`（`XeGfxResident` + `xg_fd` + `xg_i915`）**：注册 `IOPMPowerState`（不置 `kIOPMPreventSystemSleep`），休眠时经 `xg_fd_pm_suspend()` 阻塞新 DRM `ioctl`/`rw`（不阻塞在途等待与 `close`），执行无显示版 `xg_i915_suspend()`（`i915_gem_suspend` → `intel_irq_suspend` → 保存 bootfb GGTT PTE → `i915_ggtt_suspend` → `i915_gem_suspend_late` / `gtawake` 安全跳过 → `intel_uncore_suspend`）；唤醒时逆序执行 `xg_i915_resume()`（`intel_gt_resume_early` → `intel_pcode_init` → `i915_ggtt_enable_hw` / `i915_ggtt_resume` → 恢复 bootfb PTE → `setup_private_pat` → `intel_irq_resume` → `i915_gem_resume`）并 `xg_fd_pm_resume()`。状态通过只读 `debug.xegfx_pm` 查询。
- **`XeGfxAccel.kext`（`NMXAccel`）**：优先 `joinPMtree` 挂到 `XeGfxResident` 下（确保先睡后醒）；休眠时停用 `fTempTimer` / `gXeBoost*` / `gXeTraceCall`，排空 `nvXeAsync*` 队列并还原/释放 `gZcHeld[]` 零拷贝翻页槽；唤醒后恢复定时器。状态通过只读 `debug.nmxaccel_pm` 查询。
- **`XeGfxIntelFB.kext`（`XeGfxIntelFramebuffer`）**：
  - 覆写虚函数 `registerPowerDriver()`，清除 `IONDRVFramebuffer`/`IOFramebuffer` 在低功耗状态 `0`/`1`（原始能力位 `orig=10/10/8010`）上附带的 `kIOPMPreventSystemSleep`（`0x10`），修正为 `0/0/8010`，避免息屏后 `.Display_boot` 长期触发 `kPMChildPreventSystemSleep` 阻塞整机休眠（启动参数 `-xeintelfbkeeppm` 可回退原始表）。
  - 监听 `kIOFBNotifyEvent_PowerOnOff` 并提供 `debug.xifb_pm`（只读状态）、`debug.xifb_pm_sleep`（默认 `0`；设 `1` 时在 `DidPowerOff` 后经独立 `thread_call_t` 主动降至 state `0` 并在 `WillPowerOn` 恢复 state `1`）与 `debug.xifb_pm_blank`（默认 `1`；息屏关断 `PLANE_CTL_1_A` bit 31 并将 DPCD `0x734..0x736` 亮度写 `0` 实现 OLED 纯黑，唤醒时原样恢复 `PLANE_CTL_1_A`/`PLANE_SURF_1_A` 与亮度，亮屏手动滑块仍保留 1 nit 下限；设 `0` 可关闭）。
  - 覆写 `setPowerState()` 与 `setAttribute(kIOPowerAttribute)` 日志，休眠前隐藏硬件光标并复位 `fCurDdb`，唤醒后核对 `XIFB_P1_BUF` 并重刷 DBUF/PTE/光标寄存器。
