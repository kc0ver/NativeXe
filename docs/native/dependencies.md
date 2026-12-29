# 依赖与构建环境

`native/nir-to-xe` 与 `native/xe-cmd` 依赖 Mesa 26.2.5 的 Intel 编译器、NIR、genxml 与 ISL 静态库（MIT，见 `licenses/Mesa-license.rst`）。Mesa 源码不入本仓库，统一放在 `$HOME/nx-deps/`（不要放 `/tmp`，macOS 重启会清空）。

## 1. Mesa 26.2.5（MIT）

- **版本锁定**：全部模块（`air-to-nir`、`nir-to-xe`、`xe-cmd`）必须使用**同一份 Mesa 26.2.5 源码树与构建目录**。
- **必需编译宏**：任何包含 `compiler/nir/nir.h` 的编译单元必须带 `-DHAVE_FUNC_ATTRIBUTE_PACKED=1 -DHAVE_ENDIAN_H=1`（release 配 `-DNDEBUG`）；缺失 `HAVE_FUNC_ATTRIBUTE_PACKED=1` 会导致 `sizeof(nir_instr_type)` 从 1 变 4 并在运行期破坏 NIR 结构体。
- **使用子集**：`src/compiler/nir/`、`src/intel/compiler/`、`src/intel/genxml/`（由 Meson 生成 `gen125_pack.h`）、`src/intel/dev/`、`src/intel/isl/`、`src/intel/common/`、`src/util/`。不需要 `vulkan/`、`gallium/`、`spirv/`、`mesa_clc`、`glsl/`。

## 2. macOS 构建步骤

macOS 生产后端 `backend/xnu-i915` 已自带 Mesa DRM UAPI 头（`backend/xnu-i915/include/uapi/`），**不需要 libdrm**。

```bash
# 1) 准备 Mesa 26.2.5 源码
mkdir -p ~/nx-deps && cd ~/nx-deps
curl -L -o mesa-26.2.5.tar.xz https://archive.mesa3d.org/mesa-26.2.5.tar.xz
tar -xJf mesa-26.2.5.tar.xz

# 2) 准备 Python >= 3.10 + meson/ninja/mako/packaging/pyyaml（系统 Python 3.9 不满足要求）
mkdir -p ~/nx-deps/pybin ~/nx-deps/py312
ln -sf ~/.local/bin/python3.12 ~/nx-deps/pybin/python
~/.local/bin/python3.12 -m pip install --target ~/nx-deps/py312 'meson>=1.4' ninja mako packaging pyyaml
chmod +x ~/nx-deps/py312/bin/meson
export PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312

# 3) 构建 Mesa 26.2.5 静态库（默认 ~/nx-deps/mesa-26.2.5 -> ~/nx-deps/mesa-build）
bash native/metal/build-mesa-macos.sh

# 4) 构建 NXMTLDriver.bundle
NX_OUT=$PWD/out/latest MESA_SRC=$HOME/nx-deps/mesa-26.2.5 MESA_BUILD=$HOME/nx-deps/mesa-build \
bash native/metal/build.sh
```

## 3. Linux M0 探针构建（可选）

```bash
bash scripts/build-mesa.sh
make -C backend/linux-i915 clean all
./backend/linux-i915/nx_i915_probe m0_compile_cs
./backend/linux-i915/nx_i915_probe m0_compute_fill
```

## 4. 其他组件与许可

| 组件 | 位置 / 来源 | 许可 | 说明 |
|---|---|---|---|
| `cpp/air-to-nir` 前端 | 已集成至 `native/air-to-nir/`（源自 UniXNU/NativeMetal） | BSD-2-Clause-Patent | 保留原文件头与版权声明 |
| GuC 固件 `mtl_guc_70.bin` | linux-firmware | Intel 许可 | 内核构建时链入 `XeGfx.kext` |
| 内核构建源码（linux / freebsd / drm-kmod） | `~/src/xe-src` | MIT / BSD / GPL 替换层 | 供 `harness/` 与 `build/build_xegfx.sh` 使用 |
| Xcode CLT / SDK | 系统 | — | 编译插件、测试与 kext |
