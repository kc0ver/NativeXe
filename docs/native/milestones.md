# 里程碑与路线图

> 目标设备：Intel Arc 130T（`8086:7D51`，Arrow Lake-H / Xe-LPG+ / graphics 12.70），macOS 26.7.3（25G342）x86_64。
> 测试用例清单见 [tests/README.md](../../tests/README.md)。

---

## 已完成里程碑（M0–M3）

### M0 — Linux i915 提交与 Compute 链路（2026-12-20，PASS）
- `backend/linux-i915`（softpin + `NO_RELOC` + context）、`native/nir-to-xe`（Mesa 26.2.5 `brw`）、`native/xe-cmd`（`gen125_pack.h` `CFE_STATE` + `COMPUTE_WALKER`）在 `8086:7D51` Linux 真机通过。
- 验收：`m0_submit` 读回 `0x4e580001`，`m0_compile_cs` 输出 `336 bytes / SIMD16 / GRF 128`，`m0_compute_fill` 256/256 字节校验通过。

### M1 — macOS 原生 Metal 插件与 Compute（2026-12-21，PASS）
- 落地 `backend/xnu-i915`（自带 UAPI 头，`'N' 0x40/0x41` 映射 + `'XGDR'` 沙盒转发）、`native/air-to-nir`（复用 UniXNU/NativeMetal 零 libLLVM AIR 2.4–2.9 前端）与 `native/metal`（`NXDevice : MTLIOAccelDevice`）。
- 验收：`m1_backend_submit`、`m1_compile_air`（CoreImage `.metallib`）、`m1_metal_compute`（1024/1024 dword）与系统级 `MTLCopyAllDevices()` 枚举（`Intel Arc 130T (NativeXe)`）全 PASS。

### M2 — 离屏 3D Render Pass 与 IOSurface（2026-12-22，PASS）
- 落地 `MTLRenderCommandEncoder`、clear 管线合成、`3DSTATE_*` 与 `ISL` 表面打包、`IOSurface` 绑定与 `NXProtocolStub` 兜底。
- 验收：`m2_clear`（4096/4096 像素）、`m2_triangle`（512 绿像素）进程内与系统级全 PASS。

### M3 — 完整桌面原生合成（2026-12-25，PASS 结项）
- **图形与渲染能力**：顶点/索引绘制、多纹理/采样器（256 纹理槽 + 16 sampler 槽 + 内联 sampler）、独立 RGB/Alpha 混合、Depth/Stencil（Tile4）、Mipmap/LOD、3D 纹理、1DArray LUT、函数常量、颜色附件自采样快照、fork 子进程隔离编译 + 4 槽并发磁盘缓存、GuC HWCONFIG 真实 480 KiB URB 查询与 `NonPerspectiveBarycentricEnable`（消除 8×8 色块花屏）。
- **异步与桌面链路**：`_execQueue`/`_waitQueue` 双队列、3 槽渲染池、`wsmark`（`'XGDR'` selector 1）+ 内核零拷贝翻页（`zcflip`）、ppGTT VA 双向合并 free-list、`IOSurface` `shm` staging 缓存与 `RT` 定向缓存。
- **验收**：16 项 M1–M3 离屏回归全绿；`WindowServer` 加速桌面连续稳定运行 27 分钟 / +37,119 帧（`iop_ok == zc_flips`，`drop=0 fail=0 timeouts=0`，`error=0`），按用户决策结项。

---

## M4 — 治本阶段（当前进行中）

### M4 前期已验证落地的通用基础能力（2026-12-25 – 2026-12-29）
- **跨进程零拷贝 & BLT**：`nx_bo_flink` / `nx_bo_open_flink`（`'N' 0x44/0x45`）+ `NXVramTag`、`I915_EXEC_BLT`（`GFX125_XY_BLOCK_COPY_BLT`）接入 `NXBlit.mm`、compute/BLT 持久化复用池、批内 `64×64` 懒同步脏瓦片（`dirtyRow`）与安全固定功能状态包跳过（`-50%` 命令字）。
- **硬件/编译器规格修复**：
  - `3DSTATE_VF` 开启 Metal primitive restart（`CutIndex` `0xffff` / `0xffffffff`，修复图标破碎与日历图标）；
  - 2-RT MRT、`MTLLinkedFunctions` + `specializedName`、`fragmentFunction == nil` 空 FS 合成、Apple stitcher 桥接；
  - 跨阶段 `[[user(...)]]` / `generated(...)` varying 按名重链接（修复 ANGLE/Skia 偏青/偏绿/发黑文字）；
  - 双源混合 `MTLBlendFactor*Source1*`（`FRAG_RESULT_DUAL_SRC_BLEND`，`NXSC-v5`）；
  - 无条件发射 `3DPRIMITIVE_EXTENDED` 覆写硬件持久化 `ExtendedParameter0`（修复索引绘制后清屏退化与离屏残影）；
  - CPU 离线 genxml 守护测试 `tests/m4_offline_checks.cpp`。
- **硬件 timeline 同步底层**：`backend/xnu-i915` 已实现 `nx_timeline_*`（`I915_EXEC_USE_EXTENSIONS` + `TIMELINE_FENCES`），随着主线 1 根治内核 `idr_preload` panic，`NXDevice` 现已默认启用（设 `NX_USE_TIMELINE=0` 可回退 `GEM_WAIT`）。

---

### 接下来三条治本主线（按优先级严格推进）

放弃零散单应用打补丁模式，聚焦以下三条解决本质问题的主线：

#### 主线 1：根治 `XeGfx.kext` 内核崩溃底座，移除白名单/黑名单 — **已完结（2026-12-29）**
- **目标**：从内核根因消除随机 panic，撤掉 `/Library/GPUBundles/nvmtl-allow.txt` 的 7 进程白名单，进入全系统无白名单 GPU 加速开发环境。
- **核心任务**：
  1. **统一内核源码树**（已完成）：已将 `/Users/xiake/src/wtl-scratch` 有效改动合入本仓库 `shim/` / `xkpi/`。
  2. **根治 `pmap_recycle_page` panic**（已完成）：改为 backing `IOBufferMemoryDescriptor` + `IOMultiMemoryDescriptor` 映射、`xg_fd` 关闭排空、`GEM_USERPTR` 同步 wait/flush 与重叠 hold 链表，经 `m4_ktest_vm_stress` 真机并发压测通过。
  3. **根治 `idr_preload` `preemption_level 1` panic**（已完成）：覆盖修复 `xkpi/src/lkpi/linux_idr.c` 并加固 `xg_mem.c`，经 `m4_ktest_syncobj` 230 万次压测通过，已恢复默认启用 timeline syncobj。
  4. **根治 `SecurityAgent` 及全系统放行兼容性**（已完成）：修复 `NXDevice.registryID` 硬编码 `0x7d51` 导致 `VFX` 调用 `MTLCopyDeviceForRegistryID` 返回 `nil` 触发 UAF `SIGSEGV`，补齐 `NXTexture setPurgeableState:` / `resourceOptions` 移位消除 `RenderBox precondition failure`，并修复 `NXProtocolStub` 误拦截 `originalObject`/`baseObject` 与 `vendorName` 缺失引发的 `AppleMetalOpenGLRenderer` (`CGLQueryRendererInfo`) 崩溃。
- **验收（PASS，2026-12-29 真机）**：新 `XeGfx.kext`（UUID `80B8EEE0-796F-39C9-A30C-B83A74235A5F`）+ 新 `NXMTLDriver.bundle`（默认 timeline syncobj）在 `/Library/GPUBundles/nvmtl-allow.txt = !*` 全系统放行状态下成功登录并稳定运行，`SecurityAgent` 与 25+ 系统/用户进程零崩溃、零 kernel panic，`debug.nvaccel_iop_zc_flips` 100% 零拷贝翻页。

#### 主线 2：全桌面 60fps 定量归因与通用内存架构重构 — **已完结（2026-12-30）**
- **目标**：解决打开 App 菜单、顶部控制中心及常规应用交互掉帧，消除进程名特判，让所有 Metal 客户端共享同一套高效内存与同步模型。
- **核心交付**：
  1. **16.6 ms 帧预算定量拆解与瓶颈根治（4 轮真机数据驱动）**：先后定位并消除 ① CPU 主线程大表面 `recopy`（`2.5–5.8 ms`）、② `Spotlight` `bo_pool` 逐出与 `MUNMAP` 抖动（`2,215` 次）、③ 逐 draw `VF` cache `CS_STALL` 与同步编译阻塞、④ 客户端离屏 render pass 同步 `commitAndWaitUntilSubmitted` + 空 compute encoder 失败、⑤ `WindowServer` 自采样 `copyPs`（控制中心高达 `30.9` 次 / `31.6M` Linear→Tile4 像素拷贝 + ~60 次管线停顿）。
  2. **彻底去除进程名特判，统一通用内存与同步架构**：全仓移除 `strcmp(me, "WindowServer") == 0`；所有进程统一共享 `rtSurfCache`（64 项 / 384 MiB，自动将动态 `>= 2 MiB` 可读写 `noTag` 表面经 `mach_vm_region_recurse` 校验后晋升为零拷贝）、`NXVramTag` (`NXV2`，Render/Blit 写端共发) + `flink` 跨进程零拷贝、`bo_pool`（1024 项 / 256 MiB）、`NoCopy` 缓冲 `mach_vm_region_recurse` 页表分类与 `'XGDR'` selector 1 能力探测激活 `NXCaPacing`。
  3. **零拷贝原位自读（Attachment Feedback Loop）与轻量 flush**：新增 `nx_nir_analyze_fs_tex()`（不改 `NXSC-v5` 磁盘缓存）证明 1:1 `txf(uint2/int2(gl_FragCoord.xy), 0)` 自读、`NX_CMD_DRAW_ALLOW_SELF_READ` 与 `64×64` `flushDirtyRow` 按需最小 `RT+Tile+CS_STALL + TexInv`（`nx_cmd_render_color_flush` / `NX_CMD_DRAW_COLOR_ONLY_FLUSH`）；邻域采样保留 8 槽多 RT LRU 懒快照 + 像素级前瞻合并回退（`/Library/XeGfx/nodirectselfread` 等热开关支持 1 秒 A/B 切换）。
- **验收（PASS，2026-12-30 真机）**：
  - `WindowServer[15778]` 控制中心 + 蓝牙分菜单 `wait-top avg_wait` 从 `15.0–20.2 ms`（R3 `9.75–11.07 ms`）降至 **`4.49–6.39 ms`**，`batch-stat avg` 降至 **`3.93–5.71 ms`（`max 9.5–12.3 ms < 16.6 ms`）**，`copyPs` 从 `30.9 (31.6M px)` 归零为 **`cp=0.0 (0.0M px), dir=29.0–37.9`（`1893/1893` 100% 命中）**；
  - 静默稳态 `wait-top 3.35–3.40 ms`、`batch-stat 3.06–4.44 ms`；窗口拖动 `3.06–3.71 ms`；`WindowServer %CPU` 从 `96.5%` 降至 **`7.8%`**；
  - `rtSurfCache` 命中率 **`99.6%`**（`upF=0.0`），`Spotlight` / `iconservicesagent` `evict/munmap = 0`，`zcflip` `78,521 / 78,521`（100%，`fail=0`），18/18 离线与真机单测全绿。

#### 主线 3：Metal 2 × Xe-LPG+ 硬件规格系统盘点与自动化回归 — **阶段性收工（2027-01-02）**
- **目标**：停止按单应用症状救火，按规范一次扫清剩余渲染/编译瑕疵并防回归。
- **已完成交付**：
  1. 对照 Metal 2 规范与 Mesa ANV（GFX12.5/12.7）完成 37 项规格核对（详见 [track3-spec-audit.md](track3-spec-audit.md)），**33/37 项已对齐或修复**（含 `tex->is_shadow`、D/S MSAA resolve、`R24_UNORM_X8`、`XY_BLOCK_COPY_BLT` `HALIGN`、`nx_render_dev()` 竞态、`m4_offline_checks` / `m4_r8_glyph_probe` 回归）。
  2. 落地统一性能评测机制（`tests/m4_perf.m`、`tools/nx/perf-report.py`、基线 `docs/native/perf/`），并完成 6 项真机验证的性能优化（Render 槽位复用、Tile4 SSE 打包、`NXLibrary._dataHash` + mmap、L1.5 `NXST-v1` 阶段磁盘缓存、`XeGfx` `xg_vm_alloc_obj()` 批量分块分配、`nx_addDraw` 高水位 + `NX_CMD_DRAW_REUSE_STATE_SCISSOR`）。
  3. 确认反重力（Antigravity Helper）已启用 GPU 加速、Safari `WebKit.GPU`/`WebContent` 卡在 `.sb` `file-map-executable /Library/GPUBundles` 白名单（非签名或驱动缺陷）。
- **遗留转入后续 / M5**（详见 [findings.md §7](findings.md)）：
  - 核心稳定性：Minecraft 26.4.1 偶发 `RCS0` GPU HANG（`ecode 12:1:85dff5fb` / `85dffffb`）及内核只读审计 P0/P1 加固（`shim/`、`xkpi/`、`kexts/`）；
  - 应用缺陷：Trae 无文字、终端/系统信息/OCC 显示 bug、三色按钮缺符号/消失、Dock 右键菜单偶发无模糊、Edge 重度网页性能、Safari 强沙盒（需 Remote Metal 方向）；
  - M5 候选：120 Hz Tile4 扫描面 + Flat CCS、显示栈 DC9 真 S0ix、Remote Metal、VideoToolbox/HDR 多媒体、多屏热插拔、开机即加速两振回退、SLPC 动态频点与 GPU Hang 软复位。

---

## 明确不做（当前大版本）

光追、mesh shader、MetalFX、MPS、其他 Intel GPU 代际、ARM64。
