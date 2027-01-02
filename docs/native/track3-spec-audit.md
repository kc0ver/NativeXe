# M4 主线 3：Metal 2 × Mesa ANV（GFX12.5/12.70）系统规格核对清单

> 目标设备：Intel Arc 130T（`8086:7D51`，`INTEL_PLATFORM_ARL_H`，graphics 12.70 / `verx10=125`）。
> 参考基准：`$HOME/nx-deps/mesa-26.2.5/src/intel/vulkan/`（`genX_cmd_buffer.c`、`genX_gfx_state.c`、`genX_init_state.c`、`genX_cmd_draw.c`）与 `mesa-build/src/intel/dev/intel_wa.c`。
> 状态图例：`✅ 已对齐` / `🔧 本轮已修（含离线回归）` / `⬜ 待修（已定位）`。

---

## 1. `3DSTATE_*` 持久化寄存器与 ARL-H 硬件规避项

| 检查项 | 现状与依据 | 状态 |
|---|---|---|
| `3DPRIMITIVE_EXTENDED` 无条件发射（`XP0/XP1/XP2`） | `nx_state_render.cpp` 无条件发射；`m4_offline_checks` 已覆盖 | ✅ 已对齐 |
| `3DSTATE_VF` Metal primitive restart（`CutIndex`） | UInt16 `0xffff` / UInt32 `0xffffffff`；`m4_offline_checks` 已覆盖 | ✅ 已对齐 |
| `3DSTATE_MULTISAMPLE` / `3DSTATE_SAMPLE_MASK` | 批内每笔必发（包括 `REUSE_STATE`）；`m4_offline_checks` 已覆盖 | ✅ 已对齐 |
| `3DSTATE_CLIP.NonPerspectiveBarycentricEnable` | 透传 `uses_nonperspective_interp_modes` / `barycentric_interp_modes` | ✅ 已对齐 |
| `3DSTATE_CLIP.ViewportXYClipTestEnable` | 对齐 ANV `genX_gfx_state.c:1566`：线框模式（`fill_lines != 0`）关闭 XY 裁剪，实心模式开启 | 🔧 本轮已修 |
| `3DSTATE_RASTER` `CullMode` / `FrontWinding` / `FillMode` | `track3_batch1` 已逐 DWORD 校验 | ✅ 已对齐 |
| `3DSTATE_RASTER` `GlobalDepthOffset*`（`setDepthBias:`）与 Z-clip（`setDepthClipMode:`） | `NXRender.mm` 实现 `setDepthBias:slopeScale:clamp:` 与 `setDepthClipMode:`，并修复原 `ViewportZNear/ZFarClipTestEnable` 默认 `false` 的 bug；`track3_batch3` 已逐 DWORD 校验 | 🔧 本轮已修 |
| `rasterizationEnabled = NO`（`3DSTATE_STREAMOUT.RenderingDisable`） | `3DSTATE_STREAMOUT.RenderingDisable` 随 `rasterization_disabled` 设置并由 `NX_CMD_DRAW_FORCE_STREAMOUT` 在批内切换时强制重发（覆盖点/线/面剔除）；`track3_batch3` 已断言 | 🔧 本轮已修 |
| `3DSTATE_VFG`（`RR_FREE` + `ListCutIndexEnable`） | 批首发射（`nx_state_render.cpp`） | ✅ 已对齐 |
| `Wa_1606932921`（GPGPU 模式禁止 3D RT/Depth flush） | `nx_state_compute.cpp` 与 `nx_state_render.cpp` 切模式前仅发 CS/HDC/Untyped/DC | ✅ 已对齐 |
| `Wa_14016407139`（修改 SBA 前 CS stall + RT flush） | `nx_state_render.cpp` SBA 前发完整 CS/RT/Depth/HDC/Untyped/DC + PostSync | ✅ 已对齐 |
| `Wa_14016712196`（深度/模板状态后 dummy PostSync `PIPE_CONTROL`） | `nx_state_render.cpp` 发射 `WriteImmediateData` 至 `kOffScratch` | ✅ 已对齐 |
| `Wa_14024015672`（`3DSTATE_3D_MODE.RCCRHWOOptimizationDisable`） | 批首固定禁用 | ✅ 已对齐 |
| `Wa_16013063087`（3D→GPGPU 切前 `CS_STALL` + `StateCacheInv`） | `nx_state_compute.cpp` 发 `kPc3dFlush`（含 `CS_STALL`）→ `kPcStateInvOnly` → `PIPELINE_SELECT(GPGPU)` | ✅ 已对齐 |
| `Wa_18040209780`（hwconfig GS 线程数异常） | 当前禁用 GS，无影响 | ✅ 已对齐 |
| `Wa_14018912822`（MSAA 下 `DST_BLEND = ZERO`） | `intel_wa.c` 列出，但 ANV 默认关闭（需 drirc）；如遇 MSAA 混合异常可按需启用 | ⬜ 待评估 |
| `Wa_14019166699` / `22018402687` / `18022508906` / `22019225126` | 分别涉及 GS/Tess primID、Tess+Mesh、occlusion query、BLT compression pairing；当前均未启用对应特性 | ✅ 不触发 |

---

## 2. Blend / ColorMask / MRT

| 检查项 | 现状与依据 | 状态 |
|---|---|---|
| `3DSTATE_PS_BLEND.AlphaToCoverageEnable` | 原缺失，未镜像 `BLEND_STATE.AlphaToCoverageEnable`（影响硬件早深/PMA kill 判定，见 ANV `genX_gfx_state.c:353,1975`） | 🔧 本轮已修 |
| `BLEND_STATE_ENTRY[1..7]` 双源混合保护 | 原仅保护 RT0；现对齐 ANV `genX_gfx_state.c:1776,1878`：非 RT0 或 `!ps.dual_src_blend` 时关闭 `ColorBufferBlendEnable` 并将 `SRC1` 钳回 `ONE` | 🔧 本轮已修 |
| `MIN`/`MAX` 混合因子钳位 | 对齐 ANV `genX_gfx_state.c:1895`：显式将 `Source*` 与 `Destination*` **双端**置为 `BLENDFACTOR_ONE` | 🔧 本轮已修 |
| `BLEND_STATE.IndependentAlphaBlendEnable` | 原在任意混合开启时恒为 `1`；现对齐 ANV `genX_gfx_state.c:1857` 仅在 RGB/Alpha 因子或操作不同时置 `1` | 🔧 本轮已修 |
| 颜色写掩码与 `HasWriteableRT` | `disable_mask` 正确反映 R/G/B/A，`noColorAttachment` 置 `0xf` | ✅ 已对齐 |
| 2..8 RT MRT 绑定表与 `SURFTYPE_NULL` | 使用 `isl_null_fill_state_s` 填充未绑定槽（`kOffSurface1`..） | ✅ 已对齐 |
| `nx_addDraw:` 扩容路径残留死代码 | 清理 `NXRender.mm` 中未使用的局部 `direct_self_read_enabled` 拷贝 | 🔧 本轮已修 |

---

## 3. Sampler / LOD / Border

| 检查项 | 现状与依据 | 状态 |
|---|---|---|
| `SAMPLER_STATE.RAddressMin/MagFilterRoundingEnable` | 原仅设 U/V，缺失 R（3D 纹理 Z 轴线性过滤舍入不一致）；对齐 ANV `genX_init_state.c:1401` 补齐 | 🔧 本轮已修 |
| `SAMPLER_STATE.ShadowFunction` | `kShadowOps` 与 ANV `vk_to_intel_shadow_compare_op` 完全一致；`track3_batch1` 已断言 | ✅ 已对齐 |
| `LODPreClampMode` / `CPSLODCompensationEnable` / `CubeSurfaceControlMode` | `CLAMP_MODE_OGL` / `true`（ver < 20）/ `OVERRIDE`（seamless cube），与 ANV 一致 | ✅ 已对齐 |
| `setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:` | 补齐 `haveVertexSamplerLod` / `vertexSamplerLodMin/Max`（单槽与批量 range 版），在 VS sampler 打包时生效 | 🔧 本轮已修 |
| 阴影采样（`tex->is_shadow` / `air.sample_compare_*`） | 放行 `nx_compile.cpp` 的 `tex->is_shadow`；`nx_inline_sampler` 按 `air_to_nir_cabi.h` 枚举映射 `compare_func`；新增 `NX_CMD_FMT_R24_UNORM_X8` 与 `nx_cmd_depth_layout_msaa` 使 Tile4/Tile64 深度纹理可作为采样表面绑定 | 🔧 本轮已修 |
| `borderColor` 与 `ClampToZero` | 支持 TransparentBlack / OpaqueBlack / OpaqueWhite（`0xc00 + 64*slot`） | ✅ 已对齐 |

---

## 4. RenderPass Load / Store / Resolve

| 检查项 | 现状与依据 | 状态 |
|---|---|---|
| Color[0..7] / Depth / Stencil `MTLLoadActionClear` | `NXRender.mm` 统一按 `clear_rt_idx`（`0..7`）循环为全部带 `MTLLoadActionClear` 的 color attachment 生成 clear job | 🔧 本轮已修 |
| Color[0..7] MSAA Resolve | `NXCommandBuffer.mm` 与 `NXRender.mm` 扩展 `_resolveTextureExtra[1..7]`，对所有多采样 color attachment 执行 resolve | 🔧 本轮已修 |
| Depth/Stencil Resolve | 实现 `setDepthResolveTexture:` / `setStencilResolveTexture:`、`renderPassDescriptor` D/S resolve 字段及 `nx_depthStencilResolvePipelineWithSampleCount:`（支持 `Sample0/Min/Max`、`DepthResolvedSample` 与合并 D/S resolve pass） | 🔧 本轮已修 |
| `MTLStoreActionDontCare` 优化 | 语义上保留写入（合法，仅无带宽省略） | ✅ 语义安全 |

---

## 5. Memory / Texture Barrier & Cache Flush

| 检查项 | 现状与依据 | 状态 |
|---|---|---|
| `nx_pipe_control` Flush / Invalidate 拆分 | 先 `CS_STALL + flush`，再单独 `invalidate`，符合 PRM / ANV 时序 | ✅ 已对齐 |
| `NX_CMD_DRAW_ALLOW_SELF_READ` 零拷贝原位自读 | 仅 2D `txf(uint2/int2(gl_FragCoord.xy), 0)` 启用，按 `flushDirtyRow` 发射 `nx_cmd_render_color_flush` | ✅ 已对齐 |
| Render ↔ Compute ↔ Blit 跨 encoder 同步 | `NXCommandBuffer.mm` 在切换 encoder 时异步提交前序 batch；CPU 回退路径自动 `nx_drainWaitQueue` | ✅ 已对齐 |
| `NXBlitCommandEncoder` / `NXComputeCommandEncoder` 的 `memoryBarrier*` / `updateFence:` / `waitForFence:` | 当前多为 no-op（compute 每笔 `nx_cmd_emit_compute_next` 自带 `kPcGpgpuFlush`）；跨 queue/细粒度 fence 尚未建模 | ⬜ 待评估 |
| **Minecraft 26.4.1 偶发 `RCS0` GPU HANG** | CS 停在 `PIPE_CONTROL(CS_STALL)`（`ecode 12:1:85dff5fb` / `85dffffb`）；已排除 8-RT/`SURFTYPE_NULL`/批优化/已知上述 WA；待排查跨进程单环抢占与内核 GuC/SLPC | ⬜ 核心待攻关 |

---

## 6. AIR → NIR 语义边界

| 检查项 | 现状与依据 | 状态 |
|---|---|---|
| `allow_fp16 = false` 与 VideoToolbox `half` `BitCast` | `m4_air_compat_check` 覆盖 17/17 变体 | ✅ 已对齐 |
| 跨阶段 `[[user(...)]]` varying 按名重链接 | `NXRender.mm` 按名称重映射到匹配的 `vsVar + 1` | ✅ 已对齐 |
| GLIR Metal UBO 反射命名 | `air_metadata.cpp` 修复 `vs_ubo_*` / `fs_ubo_*` | ✅ 已对齐 |
| FS 冗余 RT 输出裁剪 | `nx_nir_prune_fs_outputs()` 按 `activeRtMask` 裁剪 | ✅ 已对齐 |
| `nir_intrinsic_load_constant` | `nx_lower_load_constants()` 降级为平衡二分 `bcsel` 树 | ✅ 已对齐 |
| 不支持的 NIR 特性 | render storage images、render SSBO intel opcodes、array textures（非 1DArray/Cube）与 `total_scratch > 0` 当前显式返回 `-ENOTSUP` | ⬜ 按需开放 |
