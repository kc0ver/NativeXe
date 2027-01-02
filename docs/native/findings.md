# NativeXe 工程知识库与已验证根因

> 本文沉淀经 `8086:7D51`（Intel Arc 130T / Arrow Lake-H / macOS 26.7.3 x86_64）真机验证的**硬件契约、关键根因、不可回退不变量**，以及当前待解决的核心问题清单。
> 历史逐版流水账已归档在 git 历史中；路线图见 [milestones.md](milestones.md)。

---

## 1. 硬件、i915 与 XNU 提交契约

1. **唯一提交路径（softpin + `NO_RELOC`）**：
   - Tiger Lake 之后的 i915 拒绝 `pread`/`pwrite` 与 relocation；Arrow Lake-H（`0x7D51`，graphics 12.70）仅支持 GuC 提交。
   - 提交必须使用 `DRM_IOCTL_I915_GEM_CONTEXT_CREATE` + `EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS` + `I915_EXEC_NO_RELOC`，batch BO 置于 `exec_object2[]` 末尾；单批实测支持至 `512` 个 BO。
   - ppGTT VA 池需 `1 MiB` 对齐（Tile4 深度/模板 ISL 基址要求），`GEM_CLOSE` 后归还 `std::map` 双向合并 free-list。
2. **XNU GEM 映射与沙盒转发**：
   - XNU kext 不能为字符设备实现 `mmap(2)`；映射统一走 `DRM_IOCTL_I915_GEM_MMAP_OFFSET(WC/WB)` → `'N' 0x40`（`NX_DRM_IOCTL_MMAP`），释放走 `'N' 0x41`（`NX_DRM_IOCTL_MUNMAP`）；**GTT 类型被拒**。
   - 跨进程零拷贝共享走 `'N' 0x44/0x45`（`GEM_FLINK` / `GEM_OPEN`）。
   - `WindowServer` 沙盒无法直接 `O_RDWR` 打开 `/dev/dri/renderD128`，退回 `O_RDONLY` clone 实例节点并经 `NMXAccel` `'XGDR'` user client（`0x58474452`）转发：method 0 转发 ioctl，selector 1 发送 `wsmark`（`{surface_id, pending}`）配合 `debug.nvaccel_surface_gpu_on=1` 实现异步零拷贝翻页（`zcflip`）。
3. **实测硬件参数（`8086:7D51`）**：
   - GuC HWCONFIG 返回的实际 URB 容量为 **`480 KiB`**（Mesa 静态表默认 `768 KiB`）；未用真实值配置 `devinfo->urb.size` 会触发 1/2 行 URB 切换 GPU HANG。
   - 驱动能力：`HAS_EXEC_SOFTPIN=1`、`HAS_EXEC_FENCE=1`、`HAS_EXEC_TIMELINE_FENCES=1`、`DRM_CAP_SYNCOBJ_TIMELINE=1`、`GEM_CREATE_EXT_SET_PAT(3)=OK`。
   - SLPC 最低频率：`debug.xegfx_gt_min=2000` 相比默认 `800` 可将同负载 GPU `wait` 降低 ~28%。

---

## 2. AIR → NIR → Xe-LPG 编译器契约与不变量

1. **ABI 对齐**：所有包含 Mesa `compiler/nir/nir.h` 的编译单元必须定义 `-DHAVE_FUNC_ATTRIBUTE_PACKED=1 -DHAVE_ENDIAN_H=1` 并锁定同一 Mesa 26.2.5 构建，否则 `sizeof(nir_instr_type)` 不一致会导致运行期静默内存破坏。
2. **编译前准备**：调用 `brw_compile_*` 前必须先执行 `nir_shader_gather_info` + `brw_preprocess_nir`。
3. **子进程隔离与磁盘缓存**：Mesa 内部遇到不支持构造可能触发 `abort()`/`trap`，因此在 4 槽 `fork()` 子进程内编译；磁盘缓存格式当前为 `NXSC-v5|mesa-26.2.5`（**禁止**在缓存键里混入 `__DATE__`/`__TIME__`，否则每次重编都会清空缓存引发登录卡顿）。
4. **跨阶段 varying 必须按名重链接**：ANGLE/Skia 等客户端的 VS 输出可能含未消费或插队 varying，FS 侧按 `[[user(...)]]` / `generated(...)` 名称重映射到匹配的 `vsVar + 1`，不可假设 VS/FS 槽位顺序天然一致。
5. **双源混合（Dual-Source Blending）**：`MTLBlendFactor*Source1*` 需在 NIR 中设置 `FRAG_RESULT_DUAL_SRC_BLEND`，`nx_ps_meta.dual_src_blend` 透传至 `xe-cmd`；若 FS 未产出双源结果而管线配了 `SRC1` 因子，参照 ANV 禁用混合防止硬件异常。
6. **其他已验证编译支持**：`MTLLinkedFunctions` + `specializedName` 别名；`fragmentFunction == nil` 仅模板管线自动合成 `nx_empty_fs`；函数常量（索引/命名）；`compute_average_luma` 的 `load_num_workgroups`/SLM/barrier。

---

## 3. Xe-LPG+ `genxml` 与 3D/BLT 不可回退不变量

以下不变量均由真实画面故障或 GPU HANG 定位得出，已在 `tests/m4_offline_checks.cpp` 固化检查：

| 不变量 | 破坏后的症状 |
|---|---|
| **`3DPRIMITIVE_EXTENDED` 无条件发射**（`ExtendedParametersPresent=true`，`XP0 = indexed ? base_vertex : first_vertex`、`XP1 = base_instance`、`XP2 = 0`，对齐 ANV GFX11+） | 索引绘制写入持久化硬件寄存器 `ExtendedParameter0` 后，后续非索引 `[[vertex_id]]` 清屏/绘制会继承脏 `base_vertex` 导致清屏退化、离屏残影堆叠与滚动重影 |
| **`3DSTATE_VF` 开启 `IndexedDrawCutIndexEnable`**（UInt16 `0xffff` / UInt32 `0xffffffff`） | Metal `TriangleStrip`/`LineStrip` 的 primitive restart 结束符被当成顶点，拉出跨屏尖刺导致图标破碎 |
| **`3DSTATE_CLIP` 透传 `NonPerspectiveBarycentricEnable`** | CoreAnimation `fixed_frag_lpf_cpf` 使用 `noperspective` 插值失效，产生全屏 8×8 均匀色块花屏 |
| **批内每笔必发 `3DSTATE_MULTISAMPLE` + `3DSTATE_SAMPLE_MASK`**（仅 4 DW） | 跳过二者会在 `8086:7D51` 出现随机闪烁黑/彩色矩形块（`HS/TE/DS/STREAMOUT/GS`、`RASTER`、`CONSTANT_ALL(mocs==0)` 与 `skip_urb` 时的 `SF` 已证实可安全跳过） |
| **颜色附件自采样快照与 `PIPE_CONTROL` 拆分** | 写后自读必须刷新并按 `64×64` `dirtyRow` 懒快照；Flush（`DC`/`TileCache`）与 Invalidate 分步提交避免缓存陈旧 |
| **单 encoder draw 上限放宽至 `2048`** | 早期 64-draw 静默截断会导致 `com.apple.coreanimation.assembly-encoder` 丢绘制、上半屏残影与锁屏加深 |
| **`I915_EXEC_BLT` 硬件拷贝** | `GFX125_XY_BLOCK_COPY_BLT` 实测 Linear/Tile4 双向正确，边界判断必须用减法防 `uint32_t` 溢出 |

---

## 4. macOS Metal / WindowServer / IOSurface 关键教训

1. **跨进程 `IOSurface` 必须 retain 引用**：不 retain `IOSurfaceRef` 会导致每次 `IOSurfaceLookup` 重新映射并触发数千次 minor fault（`2880×1578` 耗时 `7.0–7.9 ms`）；保活引用复用同一 VA 后降至 `1.04–1.37 ms`（提速 ~7×）。
2. **非 `WindowServer` 写 `IOSurface` 的同步语义（I-119）**：非 `WindowServer` 进程写 `IOSurface` 时 commit 必须等 GPU 完成，否则 `WindowServer` 合成半成品产生横纹。
3. **私有 SPI 必需项**：`-[MTLCommandBuffer userDictionary]` 必须返回非 `nil`；`initLimits` 需调用父类初始化纹理尺寸上限；未实现 selector 由 `NXProtocolStub` 兜底并记录 `os_log`。
4. **`XeGfxIntelFB` `boot guard` 防护**：连续两次快速崩溃/重启会使 NVRAM `xeintelfb-starts` 触发 `boot guard`，退回 EFI 100% 缩放且无 `XeGfxIntelFramebuffer` 节点；武装脚本在重启 `WindowServer` 前须先查 `ioreg -r -c XeGfxIntelFramebuffer -d 1`，若退回则清除 `xeintelfb-starts=%00` 并中止，避免进入异常 WS。

---

## 5. 主线 1 完结沉淀（内核稳定性与全系统无白名单，2026-12-29 全部根治）

原阻碍取消 `/Library/GPUBundles/nvmtl-allow.txt` 白名单的内核与系统级根因已全部修复并经真机全系统 `!*` 放行验收通过：

### 5.1 `pmap_recycle_page: page 0x1800xxxxx is referenced @pmap.c:1511`（历史 11 次 panic）— **已修复并真机压测通过（2026-12-29）**
- **内核反汇编证实**：`/System/Library/Kernels/kernel` 中 `_pmap_recycle_page` 对正常托管 RAM 页唯一触发条件为 **`pv_head_table[pn].pmap != NULL`**（物理页回收回空闲链表时，仍有某个用户态 `pmap` 持有该页 PTE）。
- **已排除原因**：运行中 `XeGfx.kext` 的 4 KiB 投毒检测（`quarantine`）经 5,889 万次释放 `bad=0`，排除释放后野指针/DMA 写坏页。
- **源码树已统一**：已将 `/Users/xiake/src/wtl-scratch/` 中的有效改动（`flink` `'N' 0x44/0x45`、`zcflip`、`debug.xegfx_gt_{act,min}`、`xg_vm.c` 补丁及 3 处 `pci_dev_put` 泄漏修复）合入本仓库，剔除 `watch180`/4 KiB quarantine。
- **双根因与修复**：
  1. **路径 A（`xg_vm_x_map_user` + `xg_fd` close 竞态）**：旧实现用 `IOMemoryDescriptor::withAddressRanges(kIOMemoryTypePhysical64)` 将 `IOBufferMemoryDescriptor` 分配的**托管 RAM** 走 `device_pager` 映入用户 `pmap`（不持有底层 `vm_object` 引用却写入 `pv_head_table`）；现改为在 `xg_vm_x_alloc` 启用 `kIOMemoryKernelUserShared`，通过 `xg_vm_backing_of_pa` + `IOSubMemoryDescriptor::withSubRange` + `IOMultiMemoryDescriptor::withDescriptors(..., asReference=false)` 经真实 `vm_object` 映射，并补充 `map_task` 校验、`xg_vm_x_release` 显式 `map->unmap()` 以及 `xg_fd.c` 的 `XI_CLOSING` + `xi_busy` 活跃 ioctl 排空机制。
  2. **路径 B（`GEM_USERPTR` / `xg_vm_x_hold_user`）**：XNU 缺失 `mmu_notifier`，用户进程 `GEM_CLOSE` 或退出后 i915 异步 `free_work` 滞后执行 `md->complete()`。现于 `xg_gem_close()` 对 userptr BO 先 `i915_gem_object_wait` 再同步 `i915_gem_flush_free_objects()`，并在 `xg_fd_dev_close` 末尾新增 `xg_fd_map_post_close` 同步冲刷；`XG_RUN_USER` 升级为维护重叠 `xg_vm_hold_ref` 链表并修复 `xg_vm_run_destroy` / `xg_vm_phys_to_kva` 竞态。
- **真机验证（`XeGfx.kext` UUID `80B8EEE0-796F-39C9-A30C-B83A74235A5F`）**：`m4_ktest_vm_stress` 全量并发 soak（`mmap` 4 KiB..16 MiB WC/WB 1,659 次 + 160 次 `fork`/`vmmap`、`close` 500 轮竞态、`userptr` anon 17,704 + `IOSurface` 17,704 + 双 fd 重叠 4,426 + 553 次子进程带未完成 GPU batch 直接 `_exit(0)`）全部 `PASS`（`errs=0`、`nowait reserve misses=0`、`dmesg` 0 告警、0 panic）。

### 5.2 `_idr_preload` `preemption_level 1` panic — **已修复并真机压测通过（2026-12-29）**
- **根因**：`DRM_IOCTL_SYNCOBJ_CREATE` → `idr_preload()` 在 `sched_pin()`（XNU 上为 `critical_enter`，`preemption_level = 1`）内调用 `M_WAITOK` 分配（`IOMallocZero`），触发 `lck_spin_sleep_with_inheritor → thread_block_reason (preemption_level 1)` panic（`Kernel-2026-12-29-153848.panic`）。
- **修复**：在 `xkpi/src/lkpi/linux_idr.c`（覆盖上游）中于 `sched_pin()` 前判定 `can_sleep`，需补货时先解锁并 `sched_unpin()` 批量分配后再重新 pin 装入；同步加固 `shim/src/fbsd/xg_mem.c`（`XG_NW_CAP` 512→1024、`curthread->td_critnest != 0` 绝不回退阻塞 `IOMalloc`）。
- **真机验证**：`m4_ktest_syncobj` 累计 **2,304,000** 次 8 线程高频 `SYNCOBJ_CREATE/DESTROY`（独立 fd + `--shared-fd` + 与 VM 压测并发）`errs=0`、`misses=0`；`m4_timeline_probe`、`m4_backend_timeline` 以及默认启用 timeline 下的 `m1_metal_compute`、`m2_triangle`、`m3_async_submit`、`m3_tex_draw` 全量 `PASS`。`NXDevice` 已恢复默认启用 timeline syncobj（`NX_USE_TIMELINE=0` 可回退 `GEM_WAIT`）。

### 5.3 `SecurityAgent` 登录崩溃与全系统放行兼容性 — **已根治并真机全系统验收通过（2026-12-29）**
- **主崩溃根因（`LoginUIKit → AvatarKit -[AVTView initWithFrame:options:] → VFX+0x1652dc`，`SIGSEGV` at `0x18`）**：
  - 反汇编 `VFX+0x1651da` / `VFX+0x146608` 与 `Metal.framework!MTLCopyDeviceForRegistryID` 证实：`VFX` 以 `MTLCopyDeviceForRegistryID([device registryID])` 作为全局 `weakToStrongObjectsMapTable` 的键缓存 `VFXMTLDeviceContext`。
  - 旧版 `NXDevice.mm` 硬编码 `- (uint64_t)registryID { return 0x7d51; }`（误用 PCI Device ID 覆盖了 `MTLIOAccelDevice` 的真实 IOKit `IORegistryEntryID`，如 `0x100000867`），导致 `MTLCopyDeviceForRegistryID(0x7d51)` 必定返回 `nil`；`[mapTable setObject:ctx forKey:nil]` 静默未 retain，紧接着 `objc_release(ctx)` 立即释放对象并清零 `isa`，下一条 `[ctx incrementUsageCount]` 读 `*(0 + 0x18)` 触发 100% `SIGSEGV`。
- **伴随根因（`RenderBox precondition failure`）**：`NXTexture.mm` 缺失 `-setPurgeableState:`（落入 `NXProtocolStub` 返回非法枚举值 `0`，而合法 `MTLPurgeableState` 为 `1..4`），且 `resourceOptions` 未对 `_storageMode` 左移 `MTLResourceStorageModeShift`。
- **OpenGL-over-Metal 兼容性（`AppleMetalOpenGLRenderer` / `WKWebView`）**：`NXProtocolStub` 的 catch-all stub 曾误拦截 `originalObject` 并返回 `nil`，导致 `GLDDeviceRec::initWithDisplayMask` 将有效 `NXDevice` 覆写为 `nil` 并 `strdup(NULL)` 崩溃；现拒绝拦截 `originalObject`/`baseObject` 并为 `NXDevice` 补齐 `vendorName = @"Intel"`。
- **全系统实机验收**：新 `NXMTLDriver.bundle` 安装至 `/Library/GPUBundles/` 并将 `/Library/GPUBundles/nvmtl-allow.txt` 放开为 `!*` 后，系统态 `m4_avt_vfx_probe --system` 与 `CGLQueryRendererInfo` 均 `PASS`；重启 `WindowServer` 后 `SecurityAgent` 正常登录、25+ 系统与应用进程稳定运行，`clash-verge` 等 `WKWebView` 应用不再闪退，0 kernel panic。

### 5.4 Lenovo `cbmr_driver.efi` 遗留 `0x1800xx000` 崩溃根治与上游 PR 合入（2026-12-30）
- **真根因（复发 14 次 `pmap_recycle_page` + 1 次 `PTE Corruption`）**：
  - 核对 `/Library/Logs/DiagnosticReports/Retired/Kernel-*.panic` 全部记录确认：所有 `pmap_recycle_page`（`0x180002, 0f, 10, 14, 16, 17, 18, 1b, 1d, 23×2, 26×2, 28`）与 `PTE Corruption`（`0x180027`）100% 落入固定物理区间 **`0x180000000..0x180028fff`（41 页 = 164 KiB）**。
  - 本机为 Lenovo（`subsystem 17aa:3803`，`INSYDE Corp.`），该区间系固件加载 Microsoft `cbmr_driver.efi`（`EfiBootServicesCode`）所致；对应上游修复为 [`watchthelight-labs/WTLLegionCbmrFix`](https://github.com/watchthelight-labs/WTLLegionCbmrFix)。
  - `f0ffbb5` 的 `IOMultiMemoryDescriptor` / `_idr_preload` / 同步 userptr 冲刷仍为有效驱动修复，予以完整保留。
- **EFI 修复与启动验证**：
  - 已安装 `LegionCbmrFix.efi` v1.0.0（SHA-256 `13cb762ed028f5326cecb57a61c7496e90fb3d44fdbeea5c4e978ca8a9cfe4e9`）至 `EFI/OC/Drivers/` 并启用（原配置备份为 `config.plist.before-cbmr-20261230`）。
  - 重启后 `cbmr-status.sh` 实测：`record RBMC`、`cbmr found and unloaded`、`range 0x180000000, 41 pages (164 KiB)`、`reserve success`。
- **上游 `XeGfx.kext` PR 合入（保留全部 `f0ffbb5` 本地改动）**：
  - **`WTLIntelGfx` PR #55**（含 #46/#47）：`xg_vm_prefault()`（`wireRange` 预填充内核多段映射，stage 1 自检扩展为 3+1+5 页并用 `xg_vm_x_entered()` 校验）、`XG_THREAD_ABORTSAFE=2` + `static_assert`、`critical_exit_KBI` 顺序修复、`xg_map_mmap` 权限检查移出 RCU 与 `kvcalloc`、`cv_signal`/`cv_broadcastpri`、`taskqueue_free`、`vmap()` 拒绝混杂缓存属性、GuC G2H 边界校验、PCI/VT-d 检查、`xg_fw_gate` 与 `xg_env_has` 整词匹配。
  - **`WTLIntelGfx` PR #59**：`spin_unlock()` 先释放互斥锁再恢复抢占（`shim/include/linux/spinlock.h`）、单共享有序 callout 队列（消除每请求 `thread_call` 泄漏）、`M_NOWAIT` 跨档借用与关中断锁及 >2 GiB 分配返回 `NULL`、`xg_fd` 所有者/close 竞态防护（保留 `XI_CLOSING`/`xi_busy`）、`linux_xarray.c` `__xa_next()` 跳过保留 `NULL_VALUE`、`debug.xegfx_spin` 输出最长自旋位置。
  - **`WTLIntelGfx` PR #60**：`struct thread` shadow 回收复用与 32 字节对齐（`shim/include/xg_td.h`、`td_locks` 追踪、`debug.xegfx_threads`）。
  - **`bayernliga123` (`f6611f98`)**：`intel_guc_invalidate_tlb_engines()` 超时重试一次、`__xa_alloc_cyclic()` 真正循环递增 seqno、`linux_schedule.c` 唤醒全部非独占等待者 / `sleepq_broadcast` / `1UL << bit`。
- **构建与上机验证**：`out/XeGfx.kext` 编译零错误、`tools/kpi_check.py` 通过（450 symbols，UUID `F126A32C-1635-3993-A2C5-7F662F5B9CB8`），安装并重建 AuxKC 后完成重启与全管线武装（`agdc=1`、`nvaccelfb=1`、`heads_piped=16`、`zcflip=1`），`!*` 加速桌面实测：`debug.xegfx_threads` `refused 0, left busy 0, lost 0`、`debug.xegfx_mem` `unsafe 0 up to 0`、`debug.xegfx_spin` `max_us 352 long 0`、`nvaccel_iop_ok` 持续递增、0 kernel panic。

---

## 6. 主线 2 完结沉淀（全桌面 60fps 与通用内存架构，2026-12-30 结项）

### 6.1 Round 1–4 实测教训与已验证收益（2026-12-29 – 2026-12-30 真机）
- **只读 `mmap` 不可走可写 `GEM_USERPTR`**：`WindowServer` 会将只读资产映射（`VM_PROT_READ`，不含 `VM_PROT_WRITE`）传入 `newBufferWithBytesNoCopy:`；仅用 `mincore()` 检查驻留会导致内核 `xg_vm_x_hold_user` 调用 `IOMemoryDescriptor::prepare(kIODirectionInOut)` 返回 `KERN_PROTECTION_FAILURE (0x2)` 并触发 `EXECBUFFER2: EFAULT`（黑屏仅见鼠标）。现改为经 `mach_vm_region_recurse` 分类：只读页走一次性 WB 拷贝（`_hostImmutable=YES`，0 `memcmp`、0 `EFAULT`），仅可写匿名非 external-pager / 非 COW 页走 `GEM_USERPTR`。
- **跨进程 `flink` 共享与释放顺序**：`NXVramTag` 升级为 `NXV2`（去除了 `tag.seed == curSeed` 门控并携带 `surface_id`/`offset`）；所有非 `_wsKernelWaits` 写端（Render + Blit）共享发布路径，所有 `ShaderRead` 读端无视 24 MiB 门槛优先 `flink` 命中（`fmiss=4947/0/0`，`metaMiss=0, openFail=0`）。`NXSurfaceBO dealloc` 必须在 `_waitQueue` 上先完成 `nx_bo_free`（含内核 sync userptr flush）再 `CFRelease(surf)`，防止跨进程 `IOSurface` 提前释放。
- **去进程名特判与动态大表面零拷贝晋升**：彻底移除全仓 `strcmp(me, "WindowServer") == 0` 特判；`rtSurfCache` 扩至 `64 项 / 384 MiB` 并自动将动态 `>= 2 MiB` 可读写 `noTag` 表面晋升入 `rtSurfCache`（命中率 **`99.6%`**、`upF=0.0`、`shm-slow=0`），彻底消除主线程 `2.5–5.8 ms` CPU `recopy`；`kNxBoPoolMaxCount` 扩至 `1024`，`Spotlight` `evict/munmap` 从 `2,215` 归零；0-dispatch `NXComputeCommandEncoder` 改为合法 Metal 2 no-op；非合成器客户端纯内部离屏 pass 的 `commitAndWaitUntilSubmitted` 仅等 `Scheduled`（配合 `-[NXDevice nx_drainAllQueues]` 保障 `getBytes:` 回读一致）。
- **零拷贝原位自读（Attachment Feedback Loop，Round 4 决定性突破）**：
  - 离线反编译苹果 `QuartzCore.framework/default.metallib` 的 `fixed_frag_lph_cph`（`*Bvcm*`）证实：CoreAnimation 遵循 Metal 2 `textureBarrier` 契约，对别名 RT 槽 `t0` **100% 仅执行 `txf(uint2(gl_FragCoord.xy), lod=0)`**，且沿用整个面板大 `scissor`（此前被 `copyPs` 放大成每批 `30.9` 次 / `31.6M` Linear→Tile4 像素拷贝与 ~60 次 `CS_STALL`）。
  - 对齐 Mesa 26.2.5 `anv`（`EXT_attachment_feedback_loop_layout`）与 `iris_texture_barrier`，通过 `nx_nir_analyze_fs_tex()`（不改 `NXSC-v5` 缓存）证明 1:1 原位自读并经 `NX_CMD_DRAW_ALLOW_SELF_READ` 原位绑定 `_colorTexture`，配合 `flushDirtyRow` 按需发射最小 `RT+Tile+CS_STALL + TexInv`（`/Library/XeGfx/nodirectselfread` 1 秒热关）。
  - **结项实测**：控制中心 + 蓝牙分菜单 `wait-top avg_wait` 从 `15.0–20.2 ms`（R3 `9.75–11.07 ms`）降至 **`4.49–6.39 ms`**、`batch-stat` 降至 **`3.93–5.71 ms`（`max 9.5–12.3 ms < 16.6 ms`）**、`cp` 从 `30.9 (31.6M px)` 归零为 **`0.0`（`dir=29.0–37.9`，`1893/1893` 100% 命中）**；静默稳态 `3.35–3.40 ms`、窗口拖动 `3.06–3.71 ms`、`WindowServer %CPU` 从 `96.5%` 降至 **`7.8%`**，`zcflip` 100%（`78,521/78,521`, `fail=0`），18/18 离线与真机测试全绿。
  - **注**：后续若面向 120 Hz（`8.33 ms`），控制中心长尾可通过单 quad 顶点包围盒收紧 `flushDirtyRow` 与跨 draw `3DSTATE_*` 差量跳过进一步压低；全屏多 pass 毛玻璃（当前 `10.7–13.1 ms`）需在显示栈解锁 120 Hz timing 后结合 Tile4 扫描面 + Flat CCS 压缩根治。

## 7. 待解决问题：主线 3（已知缺陷与当前状态，2026-12-31 盘点）
- **已修复 / 阶段进展**：
  - [x] `Spotlight` 空 compute encoder（`compute encoder without dispatch`）契约确认（已于 M4 主线 2 按 Metal 2 规范改为合法 no-op 并纳入 `m4_unified_mem_test` 回归）。
  - [x] 访达（Finder）左上角 Liquid Glass 白色高光闪烁已修复。
  - [x] Chromium / Microsoft Edge GPU 沙盒与渲染管线兼容（Gate 1 Seatbelt `'XGDR'` 沙盒直通、Gate 2 MSAA / Skia Graphite / ANGLE WebGL 跑通，并完成 5 轮用户态渲染/BO/锁竞争优化；`edge://gpu` 显示 `Intel Arc 130T (NativeXe)` 硬件加速生效且 `GPU process crash count: 0`）。
  - [x] **Minecraft 26.4.1（OpenGL / `AppleMetalOpenGLRenderer`）黑屏**：`native/air-to-nir/src/air_metadata.cpp` 修复 GLIR Metal UBO 反射命名（`vs_ubo_<location_index-18>` / `fs_ubo_<location_index-2>`），`const-buf-missing` 归零、画面正常显示；同时补齐 ARL-H 硬件规避项（`Wa_14016712196`、`Wa_1606932921`、`Wa_14024015672`、`3DSTATE_VFG`）、`isl_null_fill_state_s` 合法 `SURFTYPE_NULL`、`nx_nir_prune_fs_outputs()`（按 `colorAttachments` 裁剪 `texturedFragment2DFloat` 冗余 8-RT 输出：`784 B / 8 RT` → `304 B / 1 RT`）以及 `nx_cb_track_inflight` 对 `dr.pipeline` / `_resolveTexture` 的在途保活。
- **待解决问题（主线 3 继续攻关，请勿误判为已解决）**：
  - [ ] **Minecraft 26.4.1 偶发 `RCS0` GPU HANG（`ecode 12:1:85dff5fb` / `85dffffb`，连续 3 次 7.5s 超时后 context 被 ban 报 `EXECBUFFER2: Input/output error`）**：
    - **现象**：OpenGL 模式（`AppleMetalOpenGLRenderer`）正常以 ~100 fps 渲染数百帧后随机触发 `RCS0` 挂死；此前 Vulkan 模式（MoltenVK）香草 MC 亦偶发同一错误码 `12:1:85dff5fb` 且帧率约 30 fps。HMCL 启动器同进程连续 6,000+ batch 0 挂死。
    - **已验证证据与已排除根因**：
      1. 解码 `ecode = IPEHR ^ RING_INSTDONE` 确认 CS 停在 `PIPE_CONTROL(CS_STALL)` 等待 3D 管线排空（`0x7A000A04` / `0x7A000004`、`RING_INSTDONE = 0xFFDFFFFF`），与具体 cache flush 位无关；
      2. 已排除 8-RT / `SURFTYPE_NULL`（裁剪至 1-RT 后仍复现）、已排除 `Wa_14016712196` / `Wa_1606932921` / `Wa_14024015672` / SBA IC 失效 / `FlushLLC` 缺失；
      3. 开启 `/Library/XeGfx/nobatchopt`（`bf=0x0`，每笔 draw 全量发射状态 + 全量 stalling `PIPE_CONTROL`）后仍复现，且进度标记证实挂死可发生在**批中私有 Tile4 FBO 绘制（如 `draw[7]` 模糊 pass）**，也可发生在末尾 Linear IOSurface `texturedVertex2D/texturedFragment2DFloat` 绘制——排除了批内状态跳过优化与单一 `texturedVertex2D` / `IOSurface` 路径；
      4. 后续需转向底层排查：跨进程 `WindowServer` / `java` 并发争抢单 `RCS0` 时的硬件抢占/上下文切换、内核 `XeGfx.kext` GuC 提交/中断/SLPC 或 GT/Engine 级 ARL-H 硬件规避项（以及 `m3_depth_stencil` 子项 7 偶发编译子进程 `SIGBUS`）。
  - [ ] **Safari**：右上液态玻璃工具栏下载按钮与闪烁问题虽然现象消失，但实际**回退到了软件渲染**（2027-01-02 已实锤根因：见 §7.1，卡在 WebKit 沙盒 `file-map-executable` 路径白名单，非驱动代码或签名问题）；
  - [ ] **终端（Terminal）与系统信息（System Information）**（含 OpenCore Configurator）：原有渲染/显示 bug 仍存在，且打开后冷启动卡 3.9–9.1 s（2027-01-02 已实测记录：见 §7.1）；
  - [ ] **Microsoft Edge**：已支持 GPU 渲染，但**性能仍待优化**（打开 B站、Apple 官网流畅，但登录态 `gemini.google.com` 仍会卡顿/卡死，待排查密集 `EXECBUFFER2` 与单 render 环抢占）；
  - [ ] **Trae 客户端**：开启 GPU 渲染后打开界面**无文字**（2027-01-02 已实测排除沙盒与 `shmSurfCache`，定位到 `2048×2048 R8Unorm Tile4` 字形图集路径：见 §7.1）；
  - [x] **反重力（Antigravity）GPU 加速**（2027-01-02 实锤已启用，此前误判）：`ioreg -r -c NMXAccel -l` 确认 `pid 2695, Antigravity Help`（`--type=gpu-process`）已建立多个 `NMXAccel` 内核连接、`lsof` 确认已映射 `NXMTLDriver` 并打开 6.4 MB `libraries.data`、`/usr/bin/log` 有 `Metal Compiling Shader` 活动；此前误判是因为该进程未输出 `Df` 级 `os_log`（连 `CoreFoundation`/`TCC` 也仅剩 `A` Activity 事件）；
  - [ ] **反重力（Antigravity）等应用三色按钮**：窗口左上角三色按钮点击缩小后消失、部分窗口圆点内缺 `×`/`-`/`⤢` 符号；
  - [ ] **Dock 右键菜单**：偶发性背景透明无高斯模糊；
  - [ ] **App 面板（Spotlight + IconServices）**：弹出时图标不干脆、每次重启后第一次打开特别卡（2027-01-02 已抓取现场日志并修复 `Spotlight` 并发 `SIGFPE` 竞态：见 §7.1）。
- **无关外部问题备忘**：`WeType`（微信输入法）闪退为 TFLite `ruy::CpuInfo::Initialize()` 在 Arrow Lake 上的 `SIGSEGV`，与 NativeXe 无关。

### 7.1 主线 3 排查补记（2027-01-02 真机实测）
- **驱动更新与离线验证（后续已于 §7.2 升级至 `5503e97a` / `XeGfx B274F89D` 并重启验证）**：
  - 补齐 `docs/native/track3-spec-audit.md` 最后两项：`tex->is_shadow`（放行 `nx_compile.cpp`、`nx_inline_sampler()` 按 `air_to_nir_cabi.h` 映射 `compare_func`、新增 `NX_CMD_FMT_R24_UNORM_X8` 与 `nx_cmd_depth_layout_msaa()`）与 Depth/Stencil MSAA Resolve（`setDepthResolveTexture:` / `setStencilResolveTexture:`、`renderPassDescriptor` D/S resolve 与 `nx_depthStencilResolvePipelineWithSampleCount:`）；`out/m4_offline_checks` `track3 batch1~4` 全绿，已安装 `64d502cdc7eb04fc31db15f1ed53ccebcd9cd97e3c4792eb6bef22a810b84249`（备份 `/Library/XeGfx/backup-m1-plugin-20270102-174825`）并重启验证 `WindowServer` 正常出帧、无 `pso-fail`/D-S/shadow 报错（尚待针对性真机阴影/resolve 用例验证）。
  - **修复 `nx_render_dev()` 无锁竞态崩溃**：重启瞬间 `Spotlight` 触发 `EXC_ARITHMETIC`（`SIGFPE`，`~/Library/Logs/DiagnosticReports/Spotlight-2027-01-02-175330.ips`），栈在 `nx_cmd_tile4_layout` → `intel_get_device_info_from_pci_id` → `intel_device_info_update_pixel_pipes +104`；根因是 `native/xe-cmd/src/nx_state_render.cpp` `nx_render_dev()` 对静态 `cache` 无锁 `memset` 清零。已核查 `nx_state_compute.cpp` / `nx_state_blt.cpp` / `nx_compile.cpp` 与 Mesa `intel_device_info.c` 无同类可变静态缓存，将 `nx_render_dev()` 改为 `std::atomic<const NxRenderDev *>`（acquire/release 快路径）+ `std::mutex` 堆分配条目，`m4_offline_checks` 新增 16 线程冷启动并发用例并连跑 20/20 PASS；先安装 `be71eafd2d28e65d384ceb9d2466030eecc7a19b3e23696026e175b6eb804afb`（备份 `/Library/XeGfx/backup-m1-plugin-20270102-180446`），随后又叠加 `XY_BLOCK_COPY_BLT` `HALIGN` 修复并安装 `e45539207ea17f9c1fb01092ee75563b19fc44851c0bc013625621cf0612ebde`（备份 `/Library/XeGfx/backup-m1-plugin-20270102-185952`），待下次重启对 `WindowServer` 及全进程生效。
- **Safari `WebKit.GPU` / `WebContent` 无法走 GPU（已定性：系统沙盒路径白名单）**：
  - Safari 主进程（PID `4504`）正常加载 `NXMTLDriver`（`allow-listed: device for Safari`、`shm-zero-promote`）；
  - 但 `com.apple.WebKit.GPU`（PID `4516`、`2832`）和 `com.apple.WebKit.WebContent`（PID `4563`）均被内核拦截：`Sandbox: deny(1) file-map-executable /Library/GPUBundles/NXMTLDriver.bundle/Contents/MacOS/NXMTLDriver`；
  - 核查 `com.apple.WebKit.GPUProcess.sb:211-215,348` 与 `com.apple.WebProcess.x86.sb:620-621`：`IOAccelerator` 的 `iokit-open-user-client` 已放行，但对 `/Library/GPUBundles` **仅授予 `file-read*`，未授予 `file-map-executable`**（后者仅放行 `/System/Library/Components`、`/System/Library/CoreServices`、`/System/Library/Extensions`、`/System/Library/Video/Plug-Ins`）。非签名问题，属部署路径与系统沙盒边界限制。
  - 注：启动日志另见 `talagentd` `deny(1) file-read-data /Library/GPUBundles/NXMTLDriver.bundle` 及 `mediaanalysisd` `TARR_image_scale_bias (compute) unsupported image op`、`SecurityAgent` `no default.metallib`（均与 Safari 网页渲染独立）。
- **Trae 无文字（Electron 39.2.7 / Skia）**：
  - `Trae CN Helper (GPU)`（PID `9833`）正常跑在 `NXMTLDriver` 上，**零沙盒拒绝、零 `pso-fail`、零编译失败、零 `replaceRegion dropped`**（与 Safari 不是同一机制）；
  - 日志特征：`tex-stat: 2048x2048 fmt=10 (R8Unorm) storage=1 usage=0x7 mip=1 tiled=1`，以及 `ps=main0`、`cfmt=80 (BGRA8Unorm)` 采样 `t0=10` 配合 `bl=1 rgb=1,5 a=1,5`（`ONE / ONE_MINUS_SRC_ALPHA`），并存在 `cfmt=10 rt_t=1 t0=10` 渲染路径。
  - 热开关 `/Library/XeGfx/noshmstage` 对照测试无变化（已移除），排除 `shmSurfCache` WB staging；
  - 热开关 `/Library/XeGfx/notile4` 对照测试（重开 Trae PID `15041`，日志确认 `2048x2048 fmt=10 ... tiled=0`）仍无文字与单色图标（已移除），排除 `Tile4` 布局本身；
  - 截图证实矩形、圆角边框、彩色头像、绿/蓝圆点、加载圈均正常，缺失的是全部文字和单色图标；
  - 新增真机探针 `tests/m4_r8_glyph_probe.m`（Arc 130T 实测 **PASS, fails=0**）：`R8Unorm` `Tile4` 与 `Linear` 的 `replaceRegion`（`diff=0/4096`）、`XY_BLOCK_COPY_BLT`（`diff=0/4096`）、`BGRA8Unorm`（`ONE/INV_SRC_ALPHA`）采样混合及直接渲染到 `R8Unorm` 再采样全部正常；
  - 修复 `native/xe-cmd/src/nx_state_blt.cpp` 硬编码 `HALIGN_16`（对齐 Mesa `isl_gfx12.c` `isl_gfx125_choose_image_alignment_el()`：`Linear→HALIGN_128`、`Tile4 8/16/32bpp→HALIGN_32`、`Tile4 64/128bpp→HALIGN_64`），`m4_offline_checks` 新增 8/32/64bpp 断言全绿并安装 `e4553920...`；重开 Trae 仍无文字，排除 BLT `HALIGN` 导致缺字（该规格修复保留）。
  - 对比同为 Electron/Chromium 的 **Antigravity**（`pid 2695, Antigravity Help` 已持有 `NMXAccel` 连接且文字正常）与 **Edge**（文字正常），后续应排查 Trae `main0` 实际特性差异（如非对齐子矩形拷贝、`UShort2`/instanced 顶点属性、inline/非归一化 sampler 等）。
- **终端（Terminal）、系统信息（System Information）、OpenCore Configurator（OCC）**：
  - 三个进程（PID `11355`、`11291`、`11442`）均正常加载 `NXMTLDriver`，零沙盒拒绝、零 `pso-fail`/报错；
  - 启动卡顿时间戳实测（首帧 `pipe-stat` 延迟）：`System Information` **6.9 s**（`18:36:20.515 -> 18:36:27.406`，后续新 shader 至 `18:36:35.481`）、`Terminal` **3.9 s**（`18:36:41.042 -> 18:36:44.938`）、`OCC` **9.1 s**（`18:37:05.757 -> 18:37:14.901`，且出现 7 次 `slow-eb: 21–79 ms`）；
  - 渲染特征与 Trae 上层不同：三者均走 macOS 26 原生 `cfmt=115 (RGBA16Float)` + `ps=buffer_image_blit_frag_lph`（`bl=1 rgb=1,5 a=1,5`）与 `ps=fixed_frag_lph_cpf spec=Xghc`（`System Info`/`OCC` 另命中 `ps=image_rect_blit_frag_lph` + `512×512 fmt=70 RGBA8Unorm linear`；`System Info` 命中 `cfmt=10 R8Unorm`；`OCC` 命中 `t3=30 RG8Unorm`）。是否与 Trae 在底层窄格式/混合上同源尚未定性；`/Library/XeGfx/noshmstage` 对照同样无变化（已移除）。
- **App 面板（`18:42:30–18:42:32` 现场抓包）**：
  - **每次弹出不干脆（`WindowServer[1722]`）**：由静默 `Tile4 px=0.5–0.7M, batch avg=1.7–2.0 ms, max=7–14 ms` 飙升至 `wait-top avg_wait=13.6 ms, Tile4 px=158.9M`（200 倍+）、`batch-stat d=49.7, bo=50.5, avg=13.0 ms (q=6.56 ms, exec=2.36 ms, wait=4.11 ms), max=146 / 210 ms`（`slow-eb: 20 ms, n_bos=112, batch=67 KB`），吻合全屏多层毛玻璃（Linear 扫描面 + 无 CCS 压缩）带宽/单环排队瓶颈。
  - **重启后首次特别卡**：`iconservicesagent[1874]` 进程内 `stage-cache-stat: hits=1544 misses=256 entries=256`，`Spotlight[2072]` `hits=331 misses=69 entries=69`（虽磁盘缓存 `$DARWIN_USER_CACHE_DIR/org.nativexe.sc` 已有 2,337 个 `.bin` 可跳过 `NIR->Xe`，但每新进程首次仍需重走 `AIR->NIR` 前端与磁盘读取；另 `Spotlight` 在 `18:42:31` 触发 `TARR_vimage2espresso (compute) unsupported image op`）。

### 7.2 性能评测机制与 6 项性能优化（2027-01-02 收工，已装机重启验证）
- **当前运行版本**：`NXMTLDriver.bundle` SHA-256 `5503e97abea844b65cd03acc2f008ec3502883cda913b9a1832b332611c9334f`、`XeGfx.kext` UUID `B274F89D-F40A-332E-8B92-315FB9ACF7C6`（AuxKC `9768EC29-08DE-3AEE-C802-52B98F6397FB`）。
- **新增评测机制**：
  - `tests/m4_perf.m` + `tests/build_perf.sh`：15 项 GPU 微基准与 JSON `--compare` 回归（基线与复测见 `docs/native/perf/`）；
  - `tools/nx/perf-report.py`：聚合 `sysctl`（`zcflip`/`fail`/`late`/`drop`）、`NMXAccel`、`WindowServer` CPU/RSS 及 `/usr/bin/log` 遥测（默认排除 `Trae CN Helper (GPU)`）。
- **已验证优化收益**：
  1. **渲染槽位按需复用**（`NXRender.mm` `nx_render_batch_begin()`）：优先复用已分配且空闲的槽位，避免轻/同步进程强制冷分配 16 × 4 MiB WC `_renderStateBO`；`submit_empty_rt` p50 **`27,193 µs` → `149–294 µs`（-99%）**。
  2. **Tile4 块序 SSE 流式打包**（`NXTexture.mm`）：按 Tile4 精确内存顺序 + `_mm_loadu_si128`/`_mm_storeu_si128` 消除 WC 缓冲随机 16B `memcpy`；`upload_2880x1800_t4` p50 **`20,867 µs (0.99 GB/s)` → `1,007–1,769 µs (11.7–20.6 GB/s)`（12–21×）**、`r8_512_upload_and_blend` **`713.5 µs` → `331.8 µs`**。
  3. **`NXLibrary._dataHash` 单次映射哈希 + `NSDataReadingMappedIfSafe`**（`NXMetal.h` / `NXDevice.mm`）：消除对 153 MB `QuartzCore/default.metallib` 逐函数重复堆拷贝与 SHA-256（`hash16_qc_fns` **`10.2–12.3 s` → `0.1 ms`**，`load_lib` 约 **2×** 加速并节省跨进程 153 MB 堆副本）。
  4. **L1.5 跨进程阶段磁盘缓存 `NXST-v1`**（`nx_compile.h` / `nx_compile.cpp` / `NXRender.mm`）：复用 `nx_compile_cache_dir()` 存 `<dir>/stage/*.nxs`（1.5–1.8 KB/个），跳过冷进程 `AIR->NIR` + `nir_serialize` + `fork()`；重启真机命中 **`Spotlight 69/69 (100%)`**、**`WindowServer 130/131 (99.2%)`**、**`iconservicesagent 216/253 (85.4%)`**。
  5. **`XeGfx.kext` `xg_vm_alloc_obj()` 批量分块分配**（`shim/src/fbsd/xg_vm.c`）：`OBJT_SWAP` 每次最多一次申请 `64` 页（256 KiB，退避 `16` → `max_chunk` → `1` 页），避免每 4 KiB 页建独立 `IOBufferMemoryDescriptor`；`fresh_4mb_tex` 首次 `EXECBUFFER2` **`12.2–20.4 ms` → `3.0–7.7 ms`（快 3.3×）**，`iconservicesagent` `slow-eb` **`17 → 2`（-88%）**、`Spotlight` `slow-eb` **`5 → 1`（-80%）**、`debug.xegfx_spin max_us` **`811 → 360 µs`**、`debug.xegfx_mem misses` **`81,876 → 22,328`**。
  6. **`nx_addDraw` 高水位 + `memcpy` 扩容 + 7 处 256 槽循环收紧 + `NX_CMD_DRAW_REUSE_STATE_SCISSOR`**（`NXMetal.h` / `NXRender.mm` / `nx_cmd.h` / `nx_state_render.cpp`）：192-draw `api_enc` **`1,419 → 335 µs`（4.2×）**、257-draw 批命令流 **`28,486 DW (114 KB)` → `4,976 DW (19.4 KB)`（-82.5%）**、WC 状态写入 **`2,048 KiB → 10 KiB`（-99.5%）**、`draw_batch_256` **`11,637 µs (22.0 k/s)` → `5,494 µs (46.6 k/s)`**；真机控制中心/面板动画稳态 `enc=0.48–0.72 ms`、`exec=0.20–0.33 ms`、`batch max=16.7–19.6 ms`（原 `121–176 ms`），剩余 `93%` 为纯 GPU 像素/barrier 执行（`wait=4.1–4.3 ms`、`q=4.2–4.8 ms`、`dir=9.0`）。
- **内核只读审计遗留项（挂账至后续批次，本轮未改）**：
  - `xg_vm_alloc_obj()` 3 处边界加固（`pindex + 1` 回绕、`max_chunk >= 4 && max_chunk < 16`、`VM_ALLOC_WAITFAIL` 解锁休眠）；
  - P0：`xg_vm.c` `xg_vm_phys_to_kva()`/`pmap_page_set_memattr()` NULL 与引用计数、`vm_fault_quick_hold_pages()` 无锁 `r->kind`；`linux_idr.c` `sched_pin()` 区间内持 `MTX_DEF`；`XeGfxAGDC/nvrm-agdc.cpp` `gAgdcFB[]` 无锁双释放；`XeGfxIntelFB/intelfb.cpp` `getDDCBlock()` `(int)(block*128)` 回绕与 `thread_call_cancel()` 未 wait；
  - P1：`nvrm-accel.cpp` `'XGDR'` sel 3 `-1` 校验、`gZcLock` CAS、`xgFlipUnmap` 失败保护、`nvaccel_mmio_win_sysctl()` TOCTOU；`xg_i915_map.c` 溢出校验；`xg_fd.cpp` 失败重复释放；`linux_schedule.c` / `linux_xarray.c` / `xg_i915_exec.c` 竞态与边界。

## 8. 电源管理与首次真休眠/唤醒实测（2026-12-31）
- **根因定位**：
  - 完成 `XeGfxResident` + `NMXAccel` `IOPower` 注册（`GFX0@2 -> XeGfxResident -> NMXAccel`，`CapabilityFlags = 0x8102`，不含 `kIOPMPreventSystemSleep`）后，`pmset sleepnow` 仍长期卡在 DarkWake：`PMRD: System sleep prevented by kPMChildPreventSystemSleep`。
  - 扫描整棵 `IOPower` 树并逐秒采样确认：唯一持有 `kIOPMPreventSystemSleep`（`0x10`）的是 `.Display_boot`（`XeGfxIntelFramebuffer`）。进一步实测发现，即使将 `XeGfxIntelFramebuffer` 降至 `CurrentPowerState=0 / DevicePowerState=0 / DriverPowerState=0`，其 `CapabilityFlags` 仍为 `0x10`——`IONDRVFramebuffer`/`IOFramebuffer` 注册的三态表原始值即为 **`orig=10/10/8010`**。
  - 修复：在 `XeGfxIntelFramebuffer` 中覆写虚函数 `registerPowerDriver()`，仅保留 state `2`（亮屏可用）的 `0x8010`，清除 state `0`/`1` 的 `0x10` → **`new=0/0/8010`**（`-xeintelfbkeeppm` 可回退）。
- **真机验证结果（`--no-ws` 模式，`XeGfxIntelFB FF150DBB` / `XeGfx 1707E31A` / `XeGfxAccel AC05BFE5`）**：
  - `debug.xifb_pm: sleep=0 drv=0 state=2 dropped=0 reg=1 n=3 orig=10/10/8010 new=0/0/8010 attr=0 pwr=4 will_off=1 did_off=1 will_on=1 did_on=1 last_attr=0 err=0x0`
  - `debug.xegfx_pm: state 1 susp 0 joined 1 suspends 1 resumes 1 last_err 0`
  - `debug.nmxaccel_pm: state 1 susp 0 suspends 1 resumes 1`
  - `S0ixStandby: "Sleep count" = 1`
  - 关键时间线：`20:31:35.561` `XeGfxIntelFB 1 -> 0` → `20:31:35.563` `NMXAccel: pm: suspended` → `20:31:35.565` `xegfx: pm: i915 suspended` → `20:31:35.672` `PMRD: System Sleep` → `20:31:41.000` `PMRD: System Wake` → `20:31:43.670..684`（**14 ms**）完成 `i915` + `mtl_guc_70.bin 70.53.0` + `GUC submission/SLPC/RC` 恢复（`err=0`）→ `NMXAccel: pm: resumed` → `20:31:54.028` 正常创建 GPU task。
- **附带修复（加速桌面 `SIGBUS`）**：`WindowServer` / `SecurityAgent` 在 GPU 加速模式下重启时因 `NXMTLDriver` 的 `nx_compile` 在 `libdispatch` **512 KB** 工作线程栈上 `fork()`（子进程继承 512 KB 栈），Mesa `brw_lower_scoreboard` → `gather_inst_dependencies`（单帧 `0xf598` 字节）触发 `___chkstk_darwin` 越界 `SIGBUS`；已在 `native/nir-to-xe/src/nx_compile.cpp` 的 `nx_compile()` 入口（`fork()` 之前）增加 `< 4 MiB` 切 `8 MiB` `pthread` 栈（`NXMTLDriver b30210c1` / `A19AC4DE`），加速桌面 `debug.nvaccel_iop_ok=3121`、`zcflip=1`，零 `WindowServer`/`SecurityAgent` 崩溃。
- **加速桌面默认纯黑息屏/秒亮验证**：`XeGfxIntelFB 01A4543C`（默认 `debug.xifb_pm_blank=1`）在加速桌面下触发 `21:07:31 -> 21:07:35` 息屏/唤醒，`PMRD: Removed .Display_boot from system sleep preventers list (Total 0)`、`panel blanked (plane1 off, saved ctl=0x84000008)` → `panel restored (ctl=0x84000008)`（该次仅停留 4 s，尚未越过 `darkwakelinger` 进入 `SLEEP_STATE`，`suspends 0 resumes 0`）。
- **加速桌面真实休眠/唤醒 2 连测通过（`XeGfx 60838EC6` / `XeGfxAccel 939FC27A` / `XeGfxIntelFB 01A4543C` / `NXMTLDriver b30210c1`）**：
  - 首次加速桌面 `pmset sleepnow`（`21:13:14`）硬死机（`0x0000001F`，错过计划 RTC 唤醒）：定位并修复两处竞态/缺失——① `XeGfx`（`0.0.48`, `60838EC6`）在 `xg_i915_suspend()` / `xg_i915_resume()` 外包裹上游 `disable_rpm_wakeref_asserts` / `enable_rpm_wakeref_asserts`（消除 2 条 `RPM wakelock` 警告），并新增 `xg_pm_mark()` 写 NVRAM `xegfx-pm` 诊断步标；② `XeGfxAccel`（`0.9`, `939FC27A`）修复 `nvXeZcRestore()` 在 Plane 1 已由 `XeGfxIntelFB` 关闭时不空等 vblank latch，且 `nvXePmQuiesce()` 仅在 `gZcLive == ~0u` 时释放其它槽位（避免悬空 `xgFlipUnmap` 正在扫描的槽位）。
  - 修复后同一开机周期连续通过 2 轮完整 `SLEEP_STATE` 休眠/唤醒（零崩溃、零 `RPM` 警告、`xegfx-pm=fd-res`）：
    - `debug.xegfx_pm: state 1 susp 0 joined 1 suspends 2 resumes 2 last_err 0`
    - `debug.nmxaccel_pm: state 1 susp 0 suspends 2 resumes 2`
    - `debug.xifb_pm: sleep=0 blank=1 drv=0 state=2 dropped=0 reg=1 n=3 orig=10/10/8010 new=0/0/8010 attr=0 pwr=15 will_off=6 did_off=6 will_on=6 did_on=6 last_attr=0 err=0x0`
    - `debug.nvaccel_iop_ok: 6015`、`debug.nvaccel_iop_zcflip: 1`、`S0ixStandby: "Sleep count" = 2`
    - 第 2 轮（`22:08:08 -> 22:08:17`）：`NMXAccel suspended` → `xegfx: pm: suspending i915 (gtawake=0)` → `i915 suspended` → 唤醒 `i915 resuming` → `i915 resumed (err=0)` → `NMXAccel resumed` → `Wake from Deep Idle [CDNVA] : due to RTC/UserActivity Assertion`（`Total Sleep/Wakes since boot :2`）。
- **附带踩坑与后续待办**：
  - OpenCore 注入未配置完成的 `YogaSMCAlter.kext`（`CFBundlePackageType: $(PRODUCT_BUNDLE_PACKAGE_TYPE)`）会导致 `kernelmanagerd` 拒绝所有 `kmutil` 操作，已从 EFI 移除。
  - `-v` 跑码间歇性卡顿在原版 `4B01DB42` 上亦曾复现，与 PM 补丁无关。
  - 已验证/已修复：① ~~`xg_i915_suspend()` 的 2 条 `RPM` 警告~~ → **已解决**（`XeGfx 60838EC6`）；② ~~GPU 加速桌面整轮休眠/唤醒~~ → **已通过 2/2 轮**；③ ~~面板 DPCD 1 nit 下限导致息屏微亮~~ → **已解决**（`debug.xifb_pm_blank=1` 默认开启）。
  - 已验证/已修复（`SSDT-BATFULL` + 移除 `UEFIGraphicsFB`）：① `UEFIGraphicsFB.kext` 已在 OpenCore `config.plist` 中禁用（`Enabled=false`，备份 `config.plist.before-pmfix-20261231-225317`），重启后 `IOFramebuffer` 仅剩 `.Display_boot`（`XeGfxIntelFramebuffer`），`IOPMrootDomain` 的 `"AppleClamshellCausesSleep"` 从 `No` 变为 `Yes`（`23:19:05` 合盖已验证 `PMRD: Clamshell closed` + `panel blanked`），且 **入睡 90.002 s 卡顿彻底消失**：`00:07:42.943 -> 00:07:42.969` `IOGraphicsFamily` ack 仅 **`26 ms`**（零 `PM priority notification timeout`、零 `graphics notify timeout (1, 1)`，实睡 `00:07:43 -> 00:08:05` 共 21.8 s 准点 RTC 唤醒）；② 新增 `SSDT-BATFULL.aml`（适配 `\_SB.PC00.LPCB.BAT1`）——因 OpenCore `ACPI -> Patch` 先于 `ACPI -> Add` 执行、不会修补自定义 `DSDT-ARLH.aml`，首启报 `AE_ALREADY_EXISTS [_BST]`，随后直接对 `DSDT-ARLH.aml` 打精确 2 字节补丁（`0x77e5e: 0x5f -> 0x58` + 校验和 `0x09: 0x96 -> 0x9d`，备份 `DSDT-ARLH.aml.before-batfull-20261231-230203`）——重启后 `AppleSmartBattery` 显示 `4998/4998`、`StateOfCharge=100`、**`FullyCharged = Yes`**，`S0ixStandby` 显示 **`"Battery full state" = "ok: on AC, fully charged"`**，`GaugingMitigationActions` 从 `47~252 s` 拉长至 `3295~3557 s`。
  - **重大定位（`0x0000001F` 假/真死机真相已锁定，`s0ixtrace=0xc0`）**：
    - 在**未加载 `XeGfx` / `NMXAccel`** 的纯 `XeGfxIntelFB` 模式下（`ws=204 mapped=0 starts=0`），`00:20:15` 合盖睡眠复现 `0x0000001F`，重启后 `S0ixStandby` 读出 **`CMOS 0xc0: previous boot reached 0xa4 (last step before the Deep Idle halt); write check ok`**。
    - 彻底**排除了 `XeGfx`、`XeGfxAccel`、`NXMTLDriver` 与 `XeGfxIntelFB`**：CPU 确实进入了 Deep Idle halt，但**合盖开盖（`_Q15` 走 EC GPE `0x6E`）与短按电源键（`PWRB` `_PRW=0x6F`，`PM1_EN.PWRBTN_EN=0`，`PRW0 none`）都没能把 CPU 从 `0xA4` halt 唤醒**；此前 4 轮能醒都是靠 `RTC (Alarm)`（`00:08:05` 等）叫醒。
    - 反编译 `DSDT-ARLH.aml` 实锤：**不仅合盖（`_Q15` → `Notify(LID0, 0x80)`），连电源键（`_Q33` → `ADBG("EC Power button press"); Notify(PWRB, 0x80)`）也走 EC GPE `0x6E`（`110`）**！`PWRB._PRW` 仅指向 `GGPE(0x00140083)`（GPE `0x6F`），`LID0` 无 `_PRW`，且两者均无 `PRW0`。
    - 已编译安装 **`SSDT-WAKE-PRW0.aml`**（`131 B`，给 `\_SB.PWRB` 与 `\_SB.PC00.LPCB.LID0` 各加 `Name (PRW0, Package (0x02) { 0x6E, 0x03 })`，备份 `config.plist.before-wake-prw0-20270101-002807`）。
    - **重启实测 2/2 轮合盖睡眠 → 开盖秒亮通过**（纯 `XeGfxIntelFB` 模式，`00:42:45 -> 00:43:14` 睡 29 s、`00:44:11 -> 00:45:15` 睡 64 s）：
      - `PWRB`: `acpi-wake-s0-gpe = 110`（`0x6e`），`acpi-wake-gpe = 111`（`0x6f`）
      - `S0ixStandby`: `"Wake GPEs armed during halt" = "GPE 0x28, GPE 0x30, GPE 0x6e (EC), GPE 0x6f"`、`"Last wake source" = "GPE 0x6e (EC)"`、`"EC wakes" = 2`、`"Sleep count" = 2`、`"Sleep trace now" = "CMOS 0xc0 = 0xa8"`（完整走完唤醒）。
    - **GPU 加速桌面合练验收通过（`00:52:08 -> 00:56:20`，合盖实睡 252 s → `GPE 0x6e (EC)` 唤醒，`ws=2637` 未重启）**：
      - `debug.xegfx_pm: state 1 susp 0 joined 1 suspends 1 resumes 1 last_err 0`、`xegfx-pm = fd-res`
      - `debug.nmxaccel_pm: state 1 susp 0 suspends 1 resumes 1`
      - `debug.xifb_pm: will_off=12 did_off=12 will_on=12 did_on=12 err=0x0`
      - `debug.nvaccel_iop_ok: 5582 -> 8167`（`zcflip=1`），`S0ixStandby: Sleep count = 3, EC wakes = 3, CMOS 0xc0 = 0xa8`，无提前 RTC 唤醒。
  - **S0ix 深睡驻留单变量对照（均在合盖睡眠 112~158 s、`GPE 0x6e` 正常唤醒下完成）**：
    - `s0ixfn=0x198`（跳过 `fn 5/6`、`DPOF=1`）：`Total residency us = 0`（已移除）。
    - `-s0ixtpmidle`：`TPM CRB` 成功释放 locality 0（`LOC_STATE 0x83 -> 0x81, CTRL_STS 0x2 -> 0x0`），保留；`Total residency us = 0`。
    - `-s0ixd3 s0ixd3skip=7ec2`：11 个无驱动 PCI 设备（`TCPU/GNA0/7d0d/VPU0/ISHD/I2C2..5/HECI/10ec:522a`）全部进入 D3hot，保留；`Total residency us = 0`。
    - **根因判断**：`XeGfxIntelFB` 为保证秒亮和零 eDP 重训风险，息屏时仅关闭 `PLANE_CTL_1_A` bit 31 与 DPCD 亮度，**未关闭 Display Power Wells / CDCLK / eDP Transcoder A、未进 DC9**（另叠加 `S0ixStandby 0.11.9` 尚无 Arrow Lake `cpu-c5` blocker map），因此 CPU 能真实 halt 休眠，但 `SLP_S0#`（`0xfe00193c`）不会累加。实现真 `SLP_S0` 需完整的 `i915` display suspend/DC9 + eDP uninit/retrain 工程。
  - 后续待办：① 若不再排查睡死，可移除调试用 `s0ixtrace=0xc0` 并清理 `/tmp/acpi-check`、`/tmp/iasl-dl`、`/tmp/oc-audio`；②（另开对话处理）唤醒后动画略卡顿、`VoodooPS2Keyboard` 合盖前末键在唤醒后重复、以及 `AudioDxe.efi` 开机咚声调试（目前仅轻微电流声）。
