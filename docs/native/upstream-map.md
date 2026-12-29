# 上游代码取舍清单（相对 WTLIntelGfx main）

NativeXe Fork 自 [watchthelight-labs/WTLIntelGfx](https://github.com/watchthelight-labs/WTLIntelGfx)，已于 2026-12-29 物理移除旧 Metal→Vulkan 路径与冗余用户态工具。

## 保留（内核与显示栈，主线 1 维护范围）

| 路径 | 作用 |
|---|---|
| `shim/` | FreeBSD 内核 API 在 XNU 上的实现（sched、vm、pci、dma、fd、misc、devfs、IOKit 胶水） |
| `xkpi/` | drm-kmod overlay：GPL 替换件、LinuxKPI 修正、`xg_i915_*`（含 `'N' 0x40..0x45` 映射/同步/flink） |
| `kext/`、`kexts/XeGfxAccel/` | Metal accelerator（`IOAccelerator` family）+ `NMXAccel` `'XGDR'` user client |
| `kexts/XeGfxIntelFB/` | 内置面板 framebuffer kext（硬件光标、eDP/EDID、刷新率） |
| `kexts/XeGfxAGDC/` | AppleGraphicsDeviceControl 服务（WindowServer display pipe） |
| `harness/`、`tools/`（`igfx/`、`link.sh`、`kpi_*.py`、`shadow_check.py`、`stubs.py`、`install.sh`、`xgprobe.c` 等） | 内核栈构建、KPI 检查、安装与底层提交参考 |
| `build/build_xegfx*.sh`、`build/kext_flags.sh`、`build/*-pkg/` | 内核栈构建脚本 |
| `docs/HOW-IT-WORKS.md`、`docs/xg_*.md`、`docs/areas/`、`docs/kpi-todo-baseline.txt` | 内核栈设计文档 |
| `licenses/`、`LICENSE`、`NOTICE`、`CHANGELOG.md` | 许可与历史出处 |

## 已删除（不再需要的上游 legacy 代码）

| 已删除路径 | 原用途 | 删除原因 |
|---|---|---|
| `plugin/` | 旧 Metal→Vulkan 插件（`NVMTL*`，PolyForm NC） | 已被 `native/metal` 原生插件完全替代 |
| `translator/` | 旧 `metal2vulkan`（Rust AIR→SPIR-V，LGPL-3.0） | 已被 `native/air-to-nir` 原生前端完全替代 |
| `userland/` | 旧 libdrm/Mesa-ANV/Vulkan loader 补丁与测试工具 | `backend/xnu-i915` 已自带 UAPI 头与薄层 ioctl，不依赖 libdrm 或 Vulkan |
| `kexts/NMIntelFB/`、`build/build_nmintelfb.sh` | 一期旧 framebuffer | 已被 `kexts/XeGfxIntelFB/` 替代 |
| `build/build_plugin.sh`、`build/build_xlate.sh` | 旧插件与 translator 构建脚本 | 对应源码已移除 |

## 本仓库新增（原生 Metal 驱动）

| 路径 | 作用 |
|---|---|
| `native/metal/` | Metal 设备插件（ObjC++，`NX*` 类，`build.sh` 构建 `NXMTLDriver.bundle`） |
| `native/air-to-nir/` | AIR 2.4–2.9 → NIR 前端（复用 UniXNU/NativeMetal，BSD-2-Clause-Patent，零 libLLVM） |
| `native/nir-to-xe/` | NIR → Xe-LPG ISA（封装 Mesa 26.2.5 `brw` 后端 + fork 隔离 + 磁盘缓存） |
| `native/xe-cmd/` | genxml 命令流打包（Compute、3D Render、BLT、ISL 纹理布局） |
| `native/xe-plan/` | Metal 状态 → 计划接口层 |
| `backend/include/nx_backend.h` | 后端统一 C 接口 |
| `backend/xnu-i915/` | macOS 生产后端（softpin + `NO_RELOC` + `'N' 0x40..0x45` + `'XGDR'` + timeline syncobj） |
| `backend/linux-i915/` | Linux M0 验证 harness |
| `tests/` | CPU 离线 genxml 守护（`m4_offline_checks`）与 M1–M4 真机测试 |
| `tools/nx/` | 插件安装脚本与桌面看护脚本 |
| `docs/native/` | NativeXe 核心技术文档 |
