# NativeXe — Intel Xe-LPG 原生 Metal 驱动

> 工作名 **NativeXe**，基于 [watchthelight-labs/WTLIntelGfx](https://github.com/watchthelight-labs/WTLIntelGfx)（i915-on-XNU 内核与显示栈），直接实现一条**不经过 Vulkan / metal2vulkan / SPIR-V** 的原生 Metal 图形驱动路径。

**当前状态（2026-12-29）：M0–M3 全部完成，进入 M4 治本阶段。**
- **已验证能力**：Intel Arc 130T（`8086:7D51` / macOS 26.7.3 x86_64）上已跑通完整 `Metal → AIR → NIR → Xe-LPG ISA → genxml → i915 softpin → GuC` 管线；支持 `WindowServer` 硬件合成 + 零拷贝翻页（`zcflip`）、Compute、3D Render（含 2-RT MRT、双源混合、深度/模板、Mipmap/LOD、多顶点缓冲、实例步进、`CutIndex`、无条件 `3DPRIMITIVE_EXTENDED`）、`I915_EXEC_BLT` 硬件拷贝、`flink` 跨进程零拷贝、4 槽并发子进程隔离着色器磁盘缓存（`NXSC-v5`），以及 Chromium/ANGLE/Skia 硬件加速。
- **M4 三条治本主线**（详见 [docs/native/milestones.md](docs/native/milestones.md)）：
  1. **主线 1（最高优先）**：根治 `XeGfx.kext` 内核内存/同步缺陷（`pmap_recycle_page`、`idr_preload` `preemption_level 1`），为**彻底移除 `nvmtl-allow.txt` 白名单**与启用硬件 timeline 同步清路；
  2. **主线 2**：全桌面 60fps 瓶颈定量归因（打开 App 菜单 / 控制中心掉帧拆解），去除驱动内进程名特判，统一所有客户端的 `IOSurface`/BO/零拷贝内存架构；
  3. **主线 3**：对照 Metal 2 与 Intel Xe-LPG+（Mesa ANV）硬件规格系统盘点渲染/编译缺口，沉淀自动化离线与真机回归测试。

## 目标硬件与软件栈

| 项 | 值 |
|---|---|
| GPU | Intel Arc 130T（Core Ultra 5 225H，Arrow Lake-H） |
| PCI ID | `8086:7D51` |
| GPU 架构 | Xe-LPG+（graphics 12.70，7 Xe-core / 112 EU，480 KiB URB，GuC 提交） |
| 系统 | macOS 26 Tahoe（x86_64）Hackintosh，i915-on-XNU |
| 图形路径 | `Metal API → AIR 2.9 → NIR → Xe-LPG ISA → genxml → i915 softpin → GuC → Xe-LPG` |

```
Metal API（WindowServer / QuartzCore / CoreImage / Chromium ANGLE / App）
   │
   ▼
native/metal        Metal 设备插件（ObjC++，NXDevice : MTLIOAccelDevice）
   │  AIR (.metallib)
   ▼
native/air-to-nir   AIR 2.4–2.9 → Mesa NIR（零 libLLVM）
   │
   ▼
native/nir-to-xe    NIR → Xe-LPG ISA（Mesa 26.2.5 brw 后端）+ fork 隔离 + 磁盘缓存
   │
   ▼
native/xe-cmd       genxml 打包：3DSTATE_*、COMPUTE_WALKER、XY_BLOCK_COPY_BLT、3DPRIMITIVE_EXTENDED
   │
   ▼
backend/xnu-i915    softpin + NO_RELOC + 'N' 0x40..0x45 + 'XGDR'（backend/linux-i915 为 Linux M0 harness）
   │
   ▼
shim/ + xkpi/ + kexts/（XeGfx / XeGfxAccel / XeGfxIntelFB / XeGfxAGDC）
```

## 目录结构

| 路径 | 职责 |
|---|---|
| `native/` | 原生 Metal 驱动核心（`metal` / `air-to-nir` / `nir-to-xe` / `xe-cmd` / `xe-plan`） |
| `backend/` | 提交后端：`xnu-i915/`（macOS 生产后端，自带 UAPI 头、不依赖 libdrm）、`linux-i915/`（Linux M0 探针） |
| `tests/` | CPU 离线 genxml 守护（`m4_offline_checks`）及 M1–M4 真机回归用例 |
| `docs/native/` | NativeXe 架构、里程碑路线图、工程知识库、依赖与编码约定 |
| `tools/nx/` | 插件安装与看护脚本（`install-m1-plugin.sh`、`install-onscreen-plugin.sh`、`onscreen-watch.sh`） |
| `shim/` `xkpi/` `kext/` `kexts/` `harness/` `build/` `tools/` `docs/xg_*.md` | i915-on-XNU 内核栈、显示/AGDC kext 与内核构建工具（主线 1 维护范围） |

## 构建与离线检查（macOS）

依赖准备见 [docs/native/dependencies.md](docs/native/dependencies.md)（Mesa 26.2.5 静态库构建在 `$HOME/nx-deps/mesa-build`）。

```bash
# 构建 NXMTLDriver.bundle
NX_OUT=$PWD/out/latest MESA_SRC=$HOME/nx-deps/mesa-26.2.5 MESA_BUILD=$HOME/nx-deps/mesa-build \
PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312 \
bash native/metal/build.sh

# 运行 CPU 离线不变量检查（无需加载 XeGfx）
MS=$HOME/nx-deps/mesa-26.2.5 MB=$HOME/nx-deps/mesa-build
clang++ -std=c++20 -O2 -DNDEBUG -DHAVE_FUNC_ATTRIBUTE_PACKED=1 \
  -Inative/xe-cmd/include -Inative/nir-to-xe/include -Inative/air-to-nir/include -Ibackend/include \
  -I$MS/src -I$MS/include -I$MS/src/intel -I$MS/src/intel/genxml \
  -I$MB/src/intel/genxml -I$MB/src/intel -I$MB/src \
  tests/m4_offline_checks.cpp native/xe-cmd/src/*.cpp \
  $MB/src/intel/common/libintel_common.a \
  $MB/src/intel/dev/libintel_dev.a \
  $MB/src/intel/isl/libisl.a \
  $MB/src/intel/isl/libisl_per_hw_ver*.a \
  $MB/src/intel/isl/libisl_tiled_memcpy*.a \
  $MB/src/util/libmesa_util.a \
  $MB/src/c11/impl/libmesa_util_c11.a \
  -lz -lpthread -o /tmp/m4_offline_checks && /tmp/m4_offline_checks
```

## 文档索引

- [docs/native/milestones.md](docs/native/milestones.md) — M0–M3 验收摘要与 M4 三条治本主线
- [docs/native/architecture.md](docs/native/architecture.md) — 分层架构、内存模型、同步与调试开关
- [docs/native/findings.md](docs/native/findings.md) — 工程知识库：硬件/i915/XNU 契约、已验证根因与当前待解决清单
- [docs/native/dependencies.md](docs/native/dependencies.md) — Mesa 26.2.5 依赖与 macOS 构建步骤
- [docs/native/upstream-map.md](docs/native/upstream-map.md) — 相对 WTLIntelGfx 的保留与裁剪清单
- [docs/native/conventions.md](docs/native/conventions.md) — 命名、错误处理与提交规范
- [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) / `docs/xg_*.md` — i915-on-XNU 内核栈设计文档
- [AGENTS.md](AGENTS.md) — AI 协作约束与真机安全红线

## 许可

沿用上游混合许可：`shim/`、`harness/`、`tools/`、`build/` 为 BSD-2-Clause（`LICENSE`）；`kexts/XeGfxAccel`、`kexts/XeGfxAGDC` 为 PolyForm Noncommercial 1.0.0；`native/`、`backend/`、`tests/`、`docs/native/`、`tools/nx/` 为 BSD-2-Clause（复用自 UniXNU/NativeMetal 的 `air-to-nir` 前端保留 BSD-2-Clause-Patent）。详见 `NOTICE`。
