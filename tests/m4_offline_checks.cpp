// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 — CPU-only offline command-stream & dirty-tile regression suite.
// Does NOT open /dev/dri or require XeGfx.kext.

#include "nx_cmd.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <algorithm>
#include <atomic>
#include <thread>
#include <vector>

struct NxTestGenUserData { int unused; };
#define __gen_user_data struct NxTestGenUserData
#define __gen_address_type uint64_t
static uint64_t nx_test_combine_address(struct NxTestGenUserData *, void *, uint64_t a, uint32_t d)
{
    return a + d;
}
#define __gen_combine_address nx_test_combine_address
#include "gen125_pack.h"

namespace {

int g_fails = 0;

void check(bool cond, const char *name)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", name);
        g_fails++;
    }
}

struct CmdWalk {
    uint32_t pipeline_select = 0;
    uint32_t sba = 0;
    uint32_t btpa = 0;
    uint32_t urb_vs = 0;
    uint32_t const_all = 0;
    uint32_t multisample = 0;
    uint32_t sample_mask = 0;
    uint32_t hs = 0;
    uint32_t te = 0;
    uint32_t ds = 0;
    uint32_t streamout = 0;
    uint32_t streamout_disabled = 0;
    uint32_t gs = 0;
    uint32_t clip = 0;
    uint32_t clip_nonpersp = 0;
    uint32_t clip_xy_test = 0;
    uint32_t ps_blend = 0;
    uint32_t ps_blend_a2c = 0;
    uint32_t sf = 0;
    uint32_t raster = 0;
    uint32_t raster_dw[GFX125_3DSTATE_RASTER_length] = {};
    uint32_t vf = 0;
    uint32_t vf_cut_enabled = 0;
    uint32_t vf_cut_index = 0;
    uint32_t prim = 0;
    uint32_t prim_ext_present = 0;
    uint32_t prim_xp0 = 0;
    uint32_t prim_xp1 = 0;
    uint32_t cfe_state = 0;
    uint32_t compute_walker = 0;
    uint32_t walker_slm = 0;
    uint32_t walker_barriers = 0;
    uint32_t blt_copy = 0;
    uint32_t mi_flush_dw = 0;
    uint32_t pipe_control = 0;
    uint32_t pc_vf_inv = 0;
    uint32_t pc_vf_cs_stall = 0;
    uint32_t pc_rt_tile = 0;
    uint32_t pc_tex_inv = 0;
    uint32_t pc_heavy_flush = 0;
    uint32_t bb_end = 0;
    bool unknown = false;
};

#define NX_HDR_DW0(NAME) ([]() { struct NAME s = { NAME##_header }; uint32_t d[64]{}; NAME##_pack(nullptr, d, &s); return d[0]; }())

uint32_t hdr_of(uint32_t dw) { return dw & 0xffff0000u; }

uint32_t cmd_id_of(uint32_t dw)
{
    /* Type 3 3D/GPGPU: match CommandType (31:29), SubType (28:27), Opcode (26:24), SubOpcode (23:16). */
    return dw & 0xffff0000u;
}

uint32_t pkt_len(const uint32_t *dw, size_t remain)
{
    const uint32_t h = dw[0];
    const uint32_t type = h >> 29;
    if (type == 0) {
        const uint32_t op = (h >> 23) & 0x3fu;
        if (op == 0x00 || op == 0x0a) /* MI_NOOP / MI_BATCH_BUFFER_END */
            return 1;
        return (h & 0xffu) + 2u;
    }
    if (type == 2) {
        return (h & 0xffu) + 2u;
    }
    if (type == 3) {
        if (hdr_of(h) == hdr_of(NX_HDR_DW0(GFX125_PIPELINE_SELECT)))
            return GFX125_PIPELINE_SELECT_length;
        if (hdr_of(h) == hdr_of(NX_HDR_DW0(GFX125_3DSTATE_VF_STATISTICS)))
            return GFX125_3DSTATE_VF_STATISTICS_length;
        return (h & 0xffu) + 2u;
    }
    (void)remain;
    return 0;
}

CmdWalk walk_cmd(const nx_cmd_buf *c, bool expect_blt)
{
    static const uint32_t h_ps = hdr_of(NX_HDR_DW0(GFX125_PIPELINE_SELECT));
    static const uint32_t h_sba = hdr_of(NX_HDR_DW0(GFX125_STATE_BASE_ADDRESS));
    static const uint32_t h_btpa = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC));
    static const uint32_t h_urb_vs = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_URB_ALLOC_VS));
    static const uint32_t h_const_all = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_CONSTANT_ALL));
    static const uint32_t h_ms = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_MULTISAMPLE));
    static const uint32_t h_sm = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_SAMPLE_MASK));
    static const uint32_t h_hs = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_HS));
    static const uint32_t h_te = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_TE));
    static const uint32_t h_ds = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_DS));
    static const uint32_t h_so = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_STREAMOUT));
    static const uint32_t h_gs = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_GS));
    static const uint32_t h_clip = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_CLIP));
    static const uint32_t h_ps_blend = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_PS_BLEND));
    static const uint32_t h_sf = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_SF));
    static const uint32_t h_raster = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_RASTER));
    static const uint32_t h_vf = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_VF));
    static const uint32_t h_prim = hdr_of(NX_HDR_DW0(GFX125_3DPRIMITIVE));
    static const uint32_t h_prim_ext = hdr_of(NX_HDR_DW0(GFX125_3DPRIMITIVE_EXTENDED));
    static const uint32_t h_cfe = hdr_of(NX_HDR_DW0(GFX125_CFE_STATE));
    static const uint32_t h_walker = hdr_of(NX_HDR_DW0(GFX125_COMPUTE_WALKER));
    static const uint32_t h_blt = NX_HDR_DW0(GFX125_XY_BLOCK_COPY_BLT) & 0xffc00000u;
    static const uint32_t h_mi_flush = NX_HDR_DW0(GFX125_MI_FLUSH_DW) & 0xff800000u;
    static const uint32_t h_pc = hdr_of(NX_HDR_DW0(GFX125_PIPE_CONTROL));
    struct BitLoc { uint32_t dw, mask; };
    static const auto find_pc_bit = [](auto set_fn) -> BitLoc {
        struct GFX125_PIPE_CONTROL base = { GFX125_PIPE_CONTROL_header };
        struct GFX125_PIPE_CONTROL mod = base;
        set_fn(mod);
        uint32_t db[GFX125_PIPE_CONTROL_length]{}, dm[GFX125_PIPE_CONTROL_length]{};
        GFX125_PIPE_CONTROL_pack(nullptr, db, &base);
        GFX125_PIPE_CONTROL_pack(nullptr, dm, &mod);
        for (uint32_t k = 0; k < GFX125_PIPE_CONTROL_length; k++)
            if (db[k] ^ dm[k])
                return BitLoc{ k, db[k] ^ dm[k] };
        return BitLoc{ 0u, 0u };
    };
    static const BitLoc pc_vf = find_pc_bit([](auto &p) { p.VFCacheInvalidationEnable = true; });
    static const BitLoc pc_l3ro = find_pc_bit([](auto &p) { p.L3ReadOnlyCacheInvalidationEnable = true; });
    static const BitLoc pc_cs = find_pc_bit([](auto &p) { p.CommandStreamerStallEnable = true; });
    static const BitLoc pc_rt = find_pc_bit([](auto &p) { p.RenderTargetCacheFlushEnable = true; });
    static const BitLoc pc_tile = find_pc_bit([](auto &p) { p.TileCacheFlushEnable = true; });
    static const BitLoc pc_tex = find_pc_bit([](auto &p) { p.TextureCacheInvalidationEnable = true; });
    static const BitLoc pc_dc = find_pc_bit([](auto &p) { p.DCFlushEnable = true; });
    static const BitLoc pc_hdc = find_pc_bit([](auto &p) { p.HDCPipelineFlushEnable = true; });
    static const BitLoc pc_depth = find_pc_bit([](auto &p) { p.DepthCacheFlushEnable = true; });
    static const BitLoc pc_untyped = find_pc_bit([](auto &p) { p.UntypedDataPortCacheFlushEnable = true; });

    /* Extract exact bit positions via genxml packer (no hand-coded bit positions). */
    static const struct { uint32_t dw, mask; } so_disable = []() {
        struct GFX125_3DSTATE_STREAMOUT a = { GFX125_3DSTATE_STREAMOUT_header };
        struct GFX125_3DSTATE_STREAMOUT b = a;
        b.RenderingDisable = true;
        uint32_t da[GFX125_3DSTATE_STREAMOUT_length]{}, db[GFX125_3DSTATE_STREAMOUT_length]{};
        GFX125_3DSTATE_STREAMOUT_pack(nullptr, da, &a);
        GFX125_3DSTATE_STREAMOUT_pack(nullptr, db, &b);
        for (uint32_t k = 0; k < GFX125_3DSTATE_STREAMOUT_length; k++)
            if (da[k] ^ db[k]) return decltype(so_disable){ k, da[k] ^ db[k] };
        return decltype(so_disable){ 0u, 0u };
    }();
    static const struct { uint32_t dw, mask; } clip_np = []() {
        struct GFX125_3DSTATE_CLIP a = { GFX125_3DSTATE_CLIP_header };
        struct GFX125_3DSTATE_CLIP b = a;
        b.NonPerspectiveBarycentricEnable = true;
        uint32_t da[GFX125_3DSTATE_CLIP_length]{}, db[GFX125_3DSTATE_CLIP_length]{};
        GFX125_3DSTATE_CLIP_pack(nullptr, da, &a);
        GFX125_3DSTATE_CLIP_pack(nullptr, db, &b);
        for (uint32_t k = 0; k < GFX125_3DSTATE_CLIP_length; k++)
            if (da[k] ^ db[k]) return decltype(clip_np){ k, da[k] ^ db[k] };
        return decltype(clip_np){ 0u, 0u };
    }();
    static const struct { uint32_t dw, mask; } clip_xy = []() {
        struct GFX125_3DSTATE_CLIP a = { GFX125_3DSTATE_CLIP_header };
        struct GFX125_3DSTATE_CLIP b = a;
        b.ViewportXYClipTestEnable = true;
        uint32_t da[GFX125_3DSTATE_CLIP_length]{}, db[GFX125_3DSTATE_CLIP_length]{};
        GFX125_3DSTATE_CLIP_pack(nullptr, da, &a);
        GFX125_3DSTATE_CLIP_pack(nullptr, db, &b);
        for (uint32_t k = 0; k < GFX125_3DSTATE_CLIP_length; k++)
            if (da[k] ^ db[k]) return decltype(clip_xy){ k, da[k] ^ db[k] };
        return decltype(clip_xy){ 0u, 0u };
    }();
    static const struct { uint32_t dw, mask; } psb_a2c = []() {
        struct GFX125_3DSTATE_PS_BLEND a = { GFX125_3DSTATE_PS_BLEND_header };
        struct GFX125_3DSTATE_PS_BLEND b = a;
        b.AlphaToCoverageEnable = true;
        uint32_t da[GFX125_3DSTATE_PS_BLEND_length]{}, db[GFX125_3DSTATE_PS_BLEND_length]{};
        GFX125_3DSTATE_PS_BLEND_pack(nullptr, da, &a);
        GFX125_3DSTATE_PS_BLEND_pack(nullptr, db, &b);
        for (uint32_t k = 0; k < GFX125_3DSTATE_PS_BLEND_length; k++)
            if (da[k] ^ db[k]) return decltype(psb_a2c){ k, da[k] ^ db[k] };
        return decltype(psb_a2c){ 0u, 0u };
    }();
    static const uint32_t vf_cut_mask = []() {
        struct GFX125_3DSTATE_VF a = { GFX125_3DSTATE_VF_header };
        struct GFX125_3DSTATE_VF b = a;
        b.IndexedDrawCutIndexEnable = true;
        uint32_t da[GFX125_3DSTATE_VF_length]{}, db[GFX125_3DSTATE_VF_length]{};
        GFX125_3DSTATE_VF_pack(nullptr, da, &a);
        GFX125_3DSTATE_VF_pack(nullptr, db, &b);
        return da[0] ^ db[0];
    }();

    CmdWalk w{};
    const uint32_t *dw = nx_cmd_data(c);
    const size_t n = nx_cmd_len(c);
    size_t i = 0;
    while (i < n) {
        const uint32_t h = dw[i];
        const uint32_t len = pkt_len(dw + i, n - i);
        if (!len || i + len > n) {
            w.unknown = true;
            break;
        }
        const uint32_t cmd_id = cmd_id_of(h);
        if (cmd_id == h_ps)
            w.pipeline_select++;
        else if (cmd_id == h_sba)
            w.sba++;
        else if (cmd_id == h_btpa)
            w.btpa++;
        else if (cmd_id == h_urb_vs)
            w.urb_vs++;
        else if (cmd_id == h_const_all)
            w.const_all++;
        else if (cmd_id == h_ms)
            w.multisample++;
        else if (cmd_id == h_sm)
            w.sample_mask++;
        else if (cmd_id == h_hs)
            w.hs++;
        else if (cmd_id == h_te)
            w.te++;
        else if (cmd_id == h_ds)
            w.ds++;
        else if (cmd_id == h_so) {
            w.streamout++;
            if (so_disable.mask && len > so_disable.dw && (dw[i + so_disable.dw] & so_disable.mask))
                w.streamout_disabled++;
        } else if (cmd_id == h_gs)
            w.gs++;
        else if (cmd_id == h_clip) {
            w.clip++;
            if (clip_np.mask && len > clip_np.dw && (dw[i + clip_np.dw] & clip_np.mask))
                w.clip_nonpersp++;
            if (clip_xy.mask && len > clip_xy.dw && (dw[i + clip_xy.dw] & clip_xy.mask))
                w.clip_xy_test++;
        } else if (cmd_id == h_ps_blend) {
            w.ps_blend++;
            if (psb_a2c.mask && len > psb_a2c.dw && (dw[i + psb_a2c.dw] & psb_a2c.mask))
                w.ps_blend_a2c++;
        } else if (cmd_id == h_sf)
            w.sf++;
        else if (cmd_id == h_raster) {
            w.raster++;
            if (len == GFX125_3DSTATE_RASTER_length)
                memcpy(w.raster_dw, dw + i, sizeof(w.raster_dw));
        } else if (cmd_id == h_vf) {
            w.vf++;
            if (len >= 2 && (dw[i + 0] & vf_cut_mask))
                w.vf_cut_enabled++;
            if (len >= 2)
                w.vf_cut_index = dw[i + 1];
        } else if (cmd_id == h_prim || cmd_id == h_prim_ext) {
            w.prim++;
            /* GFX125_3DPRIMITIVE_EXTENDED: dw0 bit 11 = ExtendedParametersPresent, dw7 = XP0, dw8 = XP1 */
            if (len >= GFX125_3DPRIMITIVE_EXTENDED_length && (dw[i + 0] & (1u << 11))) {
                w.prim_ext_present++;
                w.prim_xp0 = dw[i + 7];
                w.prim_xp1 = dw[i + 8];
            }
        } else if (cmd_id == h_cfe)
            w.cfe_state++;
        else if (cmd_id == h_walker)
            w.compute_walker++;
        else if (cmd_id == h_pc) {
            w.pipe_control++;
            auto has_bit = [&](const BitLoc &b) {
                return b.mask && len > b.dw && (dw[i + b.dw] & b.mask) != 0;
            };
            const bool has_vf = has_bit(pc_vf);
            const bool has_l3 = has_bit(pc_l3ro);
            const bool has_cs = has_bit(pc_cs);
            if (has_vf && has_l3) {
                w.pc_vf_inv++;
                if (has_cs)
                    w.pc_vf_cs_stall++;
            }
            if (has_bit(pc_rt) && has_bit(pc_tile) && has_cs)
                w.pc_rt_tile++;
            if (has_bit(pc_tex))
                w.pc_tex_inv++;
            if (has_bit(pc_dc) || has_bit(pc_hdc) || has_bit(pc_depth) || has_bit(pc_untyped))
                w.pc_heavy_flush++;
        } else if (expect_blt && (h & 0xffc00000u) == h_blt)
            w.blt_copy++;
        else if ((h & 0xff800000u) == h_mi_flush)
            w.mi_flush_dw++;
        else if (h == 0x05000000u)
            w.bb_end++;
        i += len;
    }
    return w;
}

nx_cmd_draw_3d make_base_draw(nx_cmd_state_mem *state)
{
    nx_cmd_draw_3d d{};
    d.state = state;
    d.rt.addr = 0x400000ull;
    d.rt.width = 256;
    d.rt.height = 256;
    d.rt.pitch = 1024;
    d.rt.format = NX_CMD_RT_BGRA8;
    d.rt.levels = 1;
    d.pipe.vs_addr = 0x500000ull;
    d.pipe.vs_size = 4096;
    d.pipe.vs.max_threads_minus1 = 63;
    d.pipe.vs.urb_entry_size = 2;
    d.pipe.vs.urb_read_length = 1;
    d.pipe.vs.uses_vertexid = 1;
    d.pipe.ps_addr = 0x501000ull;
    d.pipe.ps_size = 4096;
    d.pipe.ps.max_threads_per_psd_minus1 = 63;
    d.pipe.ps.dispatch_16 = 1;
    d.pipe.ps.color_target_count = 1;
    d.width = 256;
    d.height = 256;
    d.vertex_count = 3;
    d.instance_count = 1;
    d.flip_y = 1;
    return d;
}

void test_render_invariants()
{
    std::vector<uint8_t> mem(2u << 20, 0);
    nx_cmd_state_mem st{};
    st.map = mem.data();
    st.gpu_addr = 0x1000000ull;
    st.pool_gpu_addr = 0x1000000ull;
    st.pool_size = 2u << 20;
    st.pool_offset = 0;
    st.pci_device = 0x7d51;
    st.urb_size_kb = 480;
    st.instr_base = 0x500000ull;
    st.instr_pages = 2;

    nx_cmd_buf *cb = nx_cmd_create(512);
    check(cb != nullptr, "nx_cmd_create");

    /* 1) Full draw (batch_flags = 0) */
    nx_cmd_draw_3d d = make_base_draw(&st);
    check(nx_cmd_render_draw(cb, &d) == 0, "full render draw returns 0");
    const size_t full_len = nx_cmd_len(cb);
    CmdWalk w_full = walk_cmd(cb, false);
    check(!w_full.unknown, "full draw packet walk valid");
    check(w_full.pipeline_select == 1, "full draw emits PIPELINE_SELECT");
    check(w_full.sba == 1 && w_full.btpa == 1, "full draw emits SBA + BTPA");
    check(w_full.urb_vs == 1, "full draw emits URB_ALLOC_VS");
    check(w_full.const_all == 1, "full draw emits CONSTANT_ALL");
    check(w_full.multisample == 1 && w_full.sample_mask == 1, "full draw emits MULTISAMPLE + SAMPLE_MASK");
    check(w_full.hs == 1 && w_full.te == 1 && w_full.ds == 1 && w_full.streamout == 1 && w_full.gs == 1,
          "full draw emits HS/TE/DS/STREAMOUT/GS");
    check(w_full.sf == 1 && w_full.raster == 1, "full draw emits SF + RASTER");
    check(w_full.prim == 1, "full draw emits 3DPRIMITIVE");
    check(w_full.prim_ext_present == 1 && w_full.prim_xp0 == 0 && w_full.prim_xp1 == 0,
          "m4-fix97 guard: non-indexed draw emits 3DPRIMITIVE_EXTENDED with XP0=0, XP1=0");
    check(w_full.clip == 1 && w_full.clip_nonpersp == 0, "full draw clip nonpersp=0");

    /* 2) m4-fix68/69 guard: ALL skip flags must still emit MULTISAMPLE + SAMPLE_MASK,
     * while skipping verified-safe invariant packets. */
    nx_cmd_reset(cb);
    d.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH | NX_CMD_DRAW_NO_PIPELINE_SELECT |
                    NX_CMD_DRAW_SKIP_SBA_BTPA | NX_CMD_DRAW_NO_END_STALL |
                    NX_CMD_DRAW_SKIP_URB_ALLOC;
    check(nx_cmd_render_draw(cb, &d) == 0, "skipped render draw returns 0");
    const size_t skip_len = nx_cmd_len(cb);
    CmdWalk w_skip = walk_cmd(cb, false);
    check(!w_skip.unknown, "skipped draw packet walk valid");
    check(skip_len < full_len, "batch skip flags shrink command stream");
    check(w_skip.multisample == 1 && w_skip.sample_mask == 1,
          "m4-fix68 guard: MULTISAMPLE + SAMPLE_MASK always emitted");
    check(w_skip.pipeline_select == 0 && w_skip.sba == 0 && w_skip.btpa == 0,
          "m4-fix69: skips PIPELINE_SELECT/SBA/BTPA");
    check(w_skip.urb_vs == 0 && w_skip.sf == 0 && w_skip.raster == 1 && w_skip.const_all == 0,
          "m4-fix69 + M4-T3: skips URB_ALLOC_VS/SF/CONSTANT_ALL while emitting dynamic RASTER");
    check(w_skip.hs == 0 && w_skip.te == 0 && w_skip.ds == 0 && w_skip.streamout == 0 && w_skip.gs == 0,
          "m4-fix69: skips HS/TE/DS/STREAMOUT/GS");

    /* 3) m3-fix20 guard: NonPerspectiveBarycentricEnable */
    nx_cmd_reset(cb);
    d.batch_flags = 0;
    d.pipe.ps.uses_nonperspective_interp_modes = 1;
    check(nx_cmd_render_draw(cb, &d) == 0, "nonpersp draw returns 0");
    CmdWalk w_np = walk_cmd(cb, false);
    check(w_np.clip == 1 && w_np.clip_nonpersp == 1,
          "m3-fix20 guard: 3DSTATE_CLIP.NonPerspectiveBarycentricEnable set");

    /* 4) m4-fix80 guard: CutIndex primitive restart for UInt16 & UInt32 */
    nx_cmd_reset(cb);
    d.pipe.ps.uses_nonperspective_interp_modes = 0;
    d.indices = { 0x600000ull, 64, 2, 0 };
    d.vertex_count = 6;
    check(nx_cmd_render_draw(cb, &d) == 0, "indexed16 draw returns 0");
    CmdWalk w_i16 = walk_cmd(cb, false);
    check(w_i16.vf == 1 && w_i16.vf_cut_enabled == 1 && w_i16.vf_cut_index == 0xffffu,
          "m4-fix80 guard: CutIndex=0xffff for UInt16");

    nx_cmd_reset(cb);
    d.indices = { 0x600000ull, 64, 4, 0 };
    check(nx_cmd_render_draw(cb, &d) == 0, "indexed32 draw returns 0");
    CmdWalk w_i32 = walk_cmd(cb, false);
    check(w_i32.vf == 1 && w_i32.vf_cut_enabled == 1 && w_i32.vf_cut_index == 0xffffffffu,
          "m4-fix80 guard: CutIndex=0xffffffff for UInt32");

    /* 5) m4-fix74 guard: 2-RT MRT binding table + blend state entries + null RT1 */
    nx_cmd_reset(cb);
    d.indices = {};
    d.vertex_count = 3;
    d.pipe.ps.color_target_count = 2;
    d.has_rt1 = 1;
    d.rt1.addr = 0x700000ull;
    d.rt1.width = 256;
    d.rt1.height = 256;
    d.rt1.pitch = 1024;
    d.rt1.format = NX_CMD_RT_BGRA8;
    d.rt1.levels = 1;
    d.blend1.enabled = 1;
    d.blend1.src_rgb = NX_BLEND_ONE;
    d.blend1.dst_rgb = NX_BLEND_INV_SRC_ALPHA;
    d.blend1.src_alpha = NX_BLEND_SRC_ALPHA;
    d.blend1.dst_alpha = NX_BLEND_INV_SRC_ALPHA;
    check(nx_cmd_render_draw(cb, &d) == 0, "2-RT MRT draw returns 0");
    const uint32_t *ps_bt = reinterpret_cast<const uint32_t *>(mem.data() + NX_CMD_OFF_BIND_TABLE);
    check(ps_bt[0] == 0x0000u && ps_bt[1] == 0x1a40u, "m4-fix74 guard: PS BT[0]=0 BT[1]=0x1a40");
    const uint32_t blend_hdr = *reinterpret_cast<const uint32_t *>(mem.data() + 0x0080u);
    const uint32_t iab_mask = []() {
        struct GFX125_BLEND_STATE a{}, b{};
        b.IndependentAlphaBlendEnable = true;
        uint32_t da = 0, db = 0;
        GFX125_BLEND_STATE_pack(nullptr, &da, &a);
        GFX125_BLEND_STATE_pack(nullptr, &db, &b);
        return da ^ db;
    }();
    check(iab_mask && (blend_hdr & iab_mask) != 0, "m4-fix74 guard: IndependentAlphaBlendEnable set for RT1");

    /* Null RT1 fallback (must use isl_null_fill_state_s: SURFTYPE_NULL + TILE4 + non-zero MOCS + RT size) */
    nx_cmd_reset(cb);
    d.rt1.addr = 0;
    check(nx_cmd_render_draw(cb, &d) == 0, "2-RT null RT1 draw returns 0");
    const uint32_t *rt1_ss = reinterpret_cast<const uint32_t *>(mem.data() + 0x1a40u);
    check(((rt1_ss[0] >> 29) & 0x7u) == SURFTYPE_NULL, "m4-fix74 guard: null RT1 writes SURFTYPE_NULL");
    check(((rt1_ss[0] >> 12) & 0x3u) == TILE4, "null RT1 uses TILE4 (isl_null_fill_state_s)");
    check(((rt1_ss[1] >> 24) & 0x7fu) != 0u, "null RT1 has non-zero MOCS (isl_null_fill_state_s)");
    check(rt1_ss[2] != 0u, "null RT1 encodes non-1x1 RT dimensions");

    /* 5b) M4 Track 2 guard: NX_CMD_DRAW_SKIP_VF_STALL eliminates per-draw CS_STALL on indexed draws
     * while preserving VF+L3RO invalidation at batch start (SBA) and nx_cmd_render_barrier. */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.indices = { 0x600000ull, 64, 2, 0 };
    d.vertex_count = 6;
    d.batch_flags = NX_CMD_DRAW_SKIP_VF_STALL | NX_CMD_DRAW_NO_END_STALL;
    check(nx_cmd_render_draw(cb, &d) == 0, "first draw with SKIP_VF_STALL returns 0");
    CmdWalk w_vf0 = walk_cmd(cb, false);
    check(w_vf0.pc_vf_inv == 1 && w_vf0.pc_vf_cs_stall == 0,
          "M4-T2 guard: batch-start SBA invalidates VF+L3RO once without per-draw VF CS stall");

    nx_cmd_reset(cb);
    d.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH | NX_CMD_DRAW_NO_PIPELINE_SELECT |
                    NX_CMD_DRAW_SKIP_SBA_BTPA | NX_CMD_DRAW_NO_END_STALL |
                    NX_CMD_DRAW_SKIP_URB_ALLOC | NX_CMD_DRAW_SKIP_VF_STALL |
                    NX_CMD_DRAW_SKIP_DS_BUF;
    check(nx_cmd_render_draw(cb, &d) == 0, "mid-batch indexed draw with SKIP_VF_STALL+SKIP_DS_BUF returns 0");
    CmdWalk w_vf1 = walk_cmd(cb, false);
    check(w_vf1.pipe_control == 0, "M4-T2 guard: mid-batch indexed draw emits 0 PIPE_CONTROL stalls");

    nx_cmd_reset(cb);
    check(nx_cmd_render_barrier(cb) == 0, "nx_cmd_render_barrier returns 0");
    CmdWalk w_bar = walk_cmd(cb, false);
    check(w_bar.pc_vf_inv == 1, "M4-T2 guard: render_barrier invalidates VF+L3RO cache");

    nx_cmd_reset(cb);
    check(nx_cmd_render_color_flush(cb) == 0, "nx_cmd_render_color_flush returns 0");
    CmdWalk w_cf = walk_cmd(cb, false);
    check(w_cf.pipe_control == 2 && w_cf.pc_rt_tile == 1 && w_cf.pc_tex_inv == 1 && w_cf.pc_heavy_flush == 0,
          "M4-T2 R2 guard: color_flush emits RT+Tile+CS_STALL then TexInv with 0 DC/HDC/Depth/Untyped");

    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH | NX_CMD_DRAW_NO_PIPELINE_SELECT |
                    NX_CMD_DRAW_SKIP_SBA_BTPA | NX_CMD_DRAW_SKIP_URB_ALLOC |
                    NX_CMD_DRAW_SKIP_VF_STALL | NX_CMD_DRAW_SKIP_DS_BUF |
                    NX_CMD_DRAW_COLOR_ONLY_FLUSH;
    check(nx_cmd_render_draw(cb, &d) == 0, "mid-batch draw with COLOR_ONLY_FLUSH returns 0");
    CmdWalk w_cdf = walk_cmd(cb, false);
    check(w_cdf.pipe_control == 2 && w_cdf.pc_rt_tile == 1 && w_cdf.pc_tex_inv == 1 && w_cdf.pc_heavy_flush == 0,
          "M4-T2 R2 guard: NX_CMD_DRAW_COLOR_ONLY_FLUSH emits light color flush only");

    /* 6b) Self-aliased texture rejected without NX_CMD_DRAW_ALLOW_SELF_READ, allowed with it */
    nx_cmd_reset(cb);
    d.indices = {};
    d.sampled_textures[0] = d.rt;
    d.texture_bti[0] = 1;
    d.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH;
    check(nx_cmd_render_draw(cb, &d) == -ENOTSUP, "self-aliased texture rejected without ALLOW_SELF_READ");
    nx_cmd_reset(cb);
    d.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH | NX_CMD_DRAW_ALLOW_SELF_READ;
    check(nx_cmd_render_draw(cb, &d) == 0, "self-aliased texture allowed with NX_CMD_DRAW_ALLOW_SELF_READ");
    d.sampled_textures[0] = {};
    d.texture_bti[0] = 0;

    /* 6) Invalid inputs rejected */
    nx_cmd_reset(cb);
    d.rt.addr = 0x400004ull; /* misaligned */
    check(nx_cmd_render_draw(cb, &d) == -EINVAL, "misaligned rt.addr rejected");
    d.rt.addr = 0x400000ull;
    st.pool_size = (3u << 20); /* > 2 MiB */
    check(nx_cmd_render_draw(cb, &d) == -EINVAL, "pool_size > 2 MiB rejected");
    st.pool_size = (2u << 20);
    d.indices = { 0x600000ull, 64, 3, 0 }; /* bad index size */
    check(nx_cmd_render_draw(cb, &d) == -EINVAL, "bad index_size rejected");

    nx_cmd_destroy(cb);
    printf("render invariants: ok (full=%zu dw, skipped=%zu dw, -%.0f%%)\n",
           full_len, skip_len, full_len ? 100.0 * (double)(full_len - skip_len) / (double)full_len : 0.0);
}

void test_blt_invariants()
{
    nx_cmd_buf *cb = nx_cmd_create(64);
    nx_cmd_blt_copy_params p{};
    p.src = { 0x100000ull, 2880, 1800, 11520, 0 };
    p.dst = { 0x2000000ull, 2880, 1800, 11520, 1 };
    p.width = 2880;
    p.height = 1800;
    p.bpp = 4;
    check(nx_cmd_blt_copy(cb, &p) == 0 && nx_cmd_blt_end(cb) == 0, "valid BLT LIN->Tile4 succeeds");
    check((nx_cmd_len(cb) & 1u) == 0, "I915_EXEC_BLT batch is 8-byte aligned");
    CmdWalk w = walk_cmd(cb, true);
    check(!w.unknown && w.blt_copy == 1 && w.mi_flush_dw == 1 && w.bb_end == 1,
          "BLT batch emits XY_BLOCK_COPY_BLT + MI_FLUSH_DW + BB_END");
    {
        /* Verify GFX125 XY_BLOCK_COPY_BLT HALIGN matches isl_gfx125_choose_image_alignment_el */
        const uint32_t *dw = nx_cmd_data(cb);
        check((dw[18] & 3u) == HALIGN_32, "BLT Tile4 32bpp dst uses HALIGN_32");
        check((dw[21] & 3u) == HALIGN_128, "BLT Linear 32bpp src uses HALIGN_128");
    }
    /* Tile4 8bpp (R8Unorm) -> HALIGN_32; Tile4 64bpp (RGBA16F) -> HALIGN_64 */
    {
        nx_cmd_reset(cb);
        nx_cmd_blt_copy_params p8{};
        p8.src = { 0x100000ull, 2048, 2048, 2048, 0 };
        p8.dst = { 0x2000000ull, 2048, 2048, 2048, 1 };
        p8.width = 64; p8.height = 64; p8.bpp = 1;
        check(nx_cmd_blt_copy(cb, &p8) == 0, "BLT 8bpp Linear->Tile4 succeeds");
        const uint32_t *dw8 = nx_cmd_data(cb);
        check((dw8[18] & 3u) == HALIGN_32, "BLT Tile4 8bpp dst uses HALIGN_32");
        check((dw8[21] & 3u) == HALIGN_128, "BLT Linear 8bpp src uses HALIGN_128");

        nx_cmd_reset(cb);
        nx_cmd_blt_copy_params p64{};
        p64.src = { 0x100000ull, 64, 64, 512, 1 };
        p64.dst = { 0x2000000ull, 64, 64, 512, 1 };
        p64.width = 64; p64.height = 64; p64.bpp = 8;
        check(nx_cmd_blt_copy(cb, &p64) == 0, "BLT 64bpp Tile4->Tile4 succeeds");
        const uint32_t *dw64 = nx_cmd_data(cb);
        check((dw64[18] & 3u) == HALIGN_64, "BLT Tile4 64bpp dst uses HALIGN_64");
        check((dw64[21] & 3u) == HALIGN_64, "BLT Tile4 64bpp src uses HALIGN_64");
    }

    /* Rejection tests incl. uint32 overflow */
    p.bpp = 3;
    check(nx_cmd_blt_copy(cb, &p) == -ENOTSUP, "BLT rejects bpp=3");
    p.bpp = 4;
    p.src_x = 0xffffffffu;
    p.width = 2;
    check(nx_cmd_blt_copy(cb, &p) == -EINVAL, "BLT rejects uint32 overflow in src_x+width");
    p.src_x = 0;
    p.dst_x = 0xffffffffu;
    check(nx_cmd_blt_copy(cb, &p) == -EINVAL, "BLT rejects uint32 overflow in dst_x+width");
    p.dst_x = 0;
    p.dst.addr = 0x2000080ull; /* not 4KB aligned for Tile4 */
    check(nx_cmd_blt_copy(cb, &p) == -EINVAL, "BLT rejects misaligned Tile4 addr");

    nx_cmd_destroy(cb);
    printf("blt invariants: ok\n");
}

void test_compute_invariants()
{
    nx_cmd_buf *cb = nx_cmd_create(128);
    nx_cmd_compute cs{};
    cs.code_addr = 0x800000ull;
    cs.code_size = 4096;
    cs.simd = 16;
    cs.threads = 4;
    cs.right_mask = 0xffffu;
    cs.local_size[0] = 64; cs.local_size[1] = 1; cs.local_size[2] = 1;
    cs.num_groups[0] = 16; cs.num_groups[1] = 1; cs.num_groups[2] = 1;
    cs.max_threads = 64;
    cs.generate_local_id = 1;
    cs.inline_data[0] = 0x12345678u;
    cs.inline_data[1] = 0u;
    cs.inline_dwords = 2;
    cs.slm_bytes = 4096;
    cs.uses_barrier = 1;
    check(nx_cmd_emit_compute(cb, &cs) == 0 && nx_cmd_batch_end(cb) == 0, "emit_compute succeeds");
    CmdWalk w = walk_cmd(cb, false);
    check(!w.unknown && w.pipeline_select == 2 && w.sba == 1 && w.cfe_state == 1 &&
          w.compute_walker == 1 && w.bb_end == 1,
          "compute emits PIPELINE_SELECT(3D+GPGPU) + SBA + CFE_STATE + COMPUTE_WALKER + BB_END");
    nx_cmd_destroy(cb);
    printf("compute invariants: ok\n");
}

struct NxTileRect { uint32_t tx0, ty0, tx1, ty1; };

static void pack_dirty_runs(const uint64_t dirtyRow[64], uint32_t nty0, uint32_t nty1,
                            uint64_t xMask, NxTileRect *copyTiles, unsigned *outN)
{
    constexpr unsigned kMaxDirtyRects = 8;
    unsigned nCopy = 0;
    for (uint32_t ty = nty0; ty <= nty1; ty++) {
        uint64_t rem = dirtyRow[ty] & xMask;
        while (rem) {
            const uint32_t rtx0 = (uint32_t)__builtin_ctzll(rem);
            const uint64_t shifted = rem >> rtx0;
            const uint32_t runLen = (shifted == ~0ull) ? (64u - rtx0) : (uint32_t)__builtin_ctzll(~shifted);
            const uint32_t rtx1 = rtx0 + runLen - 1u;
            rem &= (runLen >= 64u) ? 0ull : ~(((1ull << runLen) - 1ull) << rtx0);

            bool merged = false;
            for (int ci = (int)nCopy - 1; ci >= 0; ci--) {
                NxTileRect &prev = copyTiles[ci];
                if (prev.ty1 + 1u != ty)
                    continue;
                const bool same = (prev.tx0 == rtx0 && prev.tx1 == rtx1);
                const bool close = (rtx0 <= prev.tx1 + 1u && prev.tx0 <= rtx1 + 1u);
                const uint32_t ux0 = std::min(prev.tx0, rtx0);
                const uint32_t ux1 = std::max(prev.tx1, rtx1);
                const uint32_t newSpan = ux1 - ux0 + 1u;
                const uint32_t prevSpan = prev.tx1 - prev.tx0 + 1u;
                if (same || (close && newSpan <= prevSpan + 2u)) {
                    prev.tx0 = ux0;
                    prev.tx1 = ux1;
                    prev.ty1 = ty;
                    merged = true;
                    break;
                }
            }
            if (merged)
                continue;
            if (nCopy < kMaxDirtyRects) {
                copyTiles[nCopy++] = { rtx0, ty, rtx1, ty };
            } else {
                unsigned best = kMaxDirtyRects - 1u;
                uint32_t bestDelta = UINT32_MAX;
                for (unsigned ci = 0; ci < kMaxDirtyRects; ci++) {
                    const NxTileRect &cand = copyTiles[ci];
                    const uint32_t ux0 = std::min(cand.tx0, rtx0);
                    const uint32_t ux1 = std::max(cand.tx1, rtx1);
                    const uint32_t oldA = (cand.tx1 - cand.tx0 + 1u) * (cand.ty1 - cand.ty0 + 1u);
                    const uint32_t newA = (ux1 - ux0 + 1u) * (ty - cand.ty0 + 1u);
                    const uint32_t delta = newA > oldA ? (newA - oldA) : 0u;
                    if (delta < bestDelta) {
                        bestDelta = delta;
                        best = ci;
                    }
                }
                NxTileRect &dst = copyTiles[best];
                dst.tx0 = std::min(dst.tx0, rtx0);
                dst.tx1 = std::max(dst.tx1, rtx1);
                dst.ty1 = ty;
            }
        }
    }
    *outN = nCopy;
}

void test_dirty_runs()
{
    uint64_t dirty[64]{};
    NxTileRect out[8]{};
    unsigned n = 0;

    /* 1) Disjoint left & right runs on two adjacent rows must stay separate (no full-row band). */
    dirty[2] = (0x3ull << 1) | (0x3ull << 40);
    dirty[3] = (0x3ull << 1) | (0x3ull << 40);
    pack_dirty_runs(dirty, 0, 10, ~0ull, out, &n);
    check(n == 2, "disjoint runs produce 2 rects");
    check(out[0].tx0 == 1 && out[0].tx1 == 2 && out[0].ty0 == 2 && out[0].ty1 == 3, "left run merged vertically");
    check(out[1].tx0 == 40 && out[1].tx1 == 41 && out[1].ty0 == 2 && out[1].ty1 == 3, "right run merged vertically");

    /* 2) Full 64-bit row run must terminate cleanly with tx0=0, tx1=63. */
    memset(dirty, 0, sizeof(dirty));
    dirty[5] = ~0ull;
    pack_dirty_runs(dirty, 0, 10, ~0ull, out, &n);
    check(n == 1 && out[0].tx0 == 0 && out[0].tx1 == 63 && out[0].ty0 == 5 && out[0].ty1 == 5,
          "full 64-bit row run handled cleanly");

    /* 3) Overflow (> 8 rects) must cover every dirty tile bit. */
    memset(dirty, 0, sizeof(dirty));
    for (int r = 0; r < 12; r += 2) {
        dirty[r] = (1ull << 0) | (1ull << 30);
    }
    pack_dirty_runs(dirty, 0, 15, ~0ull, out, &n);
    check(n == 8, "overflow caps at 8 rects");
    for (uint32_t ty = 0; ty < 16; ty++) {
        for (uint32_t tx = 0; tx < 64; tx++) {
            if (!((dirty[ty] >> tx) & 1ull))
                continue;
            bool covered = false;
            for (unsigned i = 0; i < n; i++) {
                if (tx >= out[i].tx0 && tx <= out[i].tx1 && ty >= out[i].ty0 && ty <= out[i].ty1)
                    covered = true;
            }
            check(covered, "overflow merge covers all dirty tiles");
        }
    }
    printf("dirty runs: ok\n");
}

void test_track3_batch1()
{
    std::vector<uint8_t> mem(2u << 20, 0);
    nx_cmd_state_mem st{};
    st.map = mem.data();
    st.gpu_addr = 0x1000000ull;
    st.pool_gpu_addr = 0x1000000ull;
    st.pool_size = 2u << 20;
    st.pool_offset = 0;
    st.pci_device = 0x7d51;
    st.urb_size_kb = 480;
    st.instr_base = 0x500000ull;
    st.instr_pages = 2;

    nx_cmd_buf *cb = nx_cmd_create(512);
    check(cb != nullptr, "T3-B1: nx_cmd_create");

    /* 1) 3DSTATE_RASTER: cull_mode=BACK, front_ccw=1, fill_lines=1 */
    nx_cmd_draw_3d d = make_base_draw(&st);
    d.cull_mode = 2; /* MTLCullModeBack */
    d.front_ccw = 1; /* MTLWindingCounterClockwise */
    d.fill_lines = 1; /* MTLTriangleFillModeLines */
    d.alpha_to_coverage = 1;
    d.alpha_to_one = 1;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B1: raster/blend draw returns 0");
    CmdWalk w_r = walk_cmd(cb, false);
    check(w_r.raster == 1, "T3-B1: emits 3DSTATE_RASTER");
    {
        struct GFX125_3DSTATE_RASTER exp = { GFX125_3DSTATE_RASTER_header };
        exp.ScissorRectangleEnable = true;
        exp.ViewportZNearClipTestEnable = true;
        exp.ViewportZFarClipTestEnable = true;
        exp.CullMode = CULLMODE_BACK;
        exp.FrontWinding = CounterClockwise;
        exp.FrontFaceFillMode = FILL_MODE_WIREFRAME;
        exp.BackFaceFillMode = FILL_MODE_WIREFRAME;
        uint32_t exp_dw[GFX125_3DSTATE_RASTER_length]{};
        GFX125_3DSTATE_RASTER_pack(nullptr, exp_dw, &exp);
        check(memcmp(w_r.raster_dw, exp_dw, sizeof(exp_dw)) == 0,
              "T3-B1: 3DSTATE_RASTER matches BACK/CCW/WIREFRAME");
    }
    /* BLEND_STATE: AlphaToCoverageEnable + AlphaToOneEnable */
    {
        const uint32_t blend_hdr = *reinterpret_cast<const uint32_t *>(mem.data() + 0x0080u);
        struct GFX125_BLEND_STATE a{}, b{};
        b.AlphaToCoverageEnable = true;
        b.AlphaToOneEnable = true;
        uint32_t da = 0, db = 0;
        GFX125_BLEND_STATE_pack(nullptr, &da, &a);
        GFX125_BLEND_STATE_pack(nullptr, &db, &b);
        const uint32_t mask = da ^ db;
        check(mask != 0 && (blend_hdr & mask) == mask,
              "T3-B1: BLEND_STATE sets AlphaToCoverageEnable + AlphaToOneEnable");
    }

    /* 2) rasterization_disabled -> CULLMODE_BOTH */
    nx_cmd_reset(cb);
    d.rasterization_disabled = 1;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B1: rasterization_disabled draw returns 0");
    CmdWalk w_rd = walk_cmd(cb, false);
    {
        struct GFX125_3DSTATE_RASTER exp = { GFX125_3DSTATE_RASTER_header };
        exp.ScissorRectangleEnable = true;
        exp.ViewportZNearClipTestEnable = true;
        exp.ViewportZFarClipTestEnable = true;
        exp.CullMode = CULLMODE_BOTH;
        exp.FrontWinding = CounterClockwise;
        exp.FrontFaceFillMode = FILL_MODE_WIREFRAME;
        exp.BackFaceFillMode = FILL_MODE_WIREFRAME;
        uint32_t exp_dw[GFX125_3DSTATE_RASTER_length]{};
        GFX125_3DSTATE_RASTER_pack(nullptr, exp_dw, &exp);
        check(memcmp(w_rd.raster_dw, exp_dw, sizeof(exp_dw)) == 0,
              "T3-B1: rasterization_disabled emits CULLMODE_BOTH");
    }

    /* 3) SAMPLER_STATE ShadowFunction mapping (Less -> PREFILTEROP_LEQUAL, LessEqual -> PREFILTEROP_LESS) */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.samplers[0].present = 1;
    d.samplers[0].normalized = 1;
    d.samplers[0].max_anisotropy = 1;
    d.samplers[0].lod_max = 14.0f;
    d.samplers[0].compare_func = 1; /* MTLCompareFunctionLess */
    d.samplers[1] = d.samplers[0];
    d.samplers[1].compare_func = 3; /* MTLCompareFunctionLessEqual */
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B1: shadow sampler draw returns 0");
    {
        auto shadow_bits = [](uint32_t op) {
            struct GFX125_SAMPLER_STATE s{};
            s.ShadowFunction = op;
            uint32_t dw[4]{};
            GFX125_SAMPLER_STATE_pack(nullptr, dw, &s);
            return dw[1];
        };
        const uint32_t s_mask = shadow_bits(0x7u) ^ shadow_bits(0u);
        const uint32_t *s0 = reinterpret_cast<const uint32_t *>(mem.data() + NX_CMD_OFF_SAMPLERS);
        const uint32_t *s1 = reinterpret_cast<const uint32_t *>(mem.data() + NX_CMD_OFF_SAMPLERS + 16);
        check(s_mask != 0 && (s0[1] & s_mask) == shadow_bits(PREFILTEROP_LEQUAL),
              "T3-B1: sampler compare Less -> PREFILTEROP_LEQUAL");
        check((s1[1] & s_mask) == shadow_bits(PREFILTEROP_LESS),
              "T3-B1: sampler compare LessEqual -> PREFILTEROP_LESS");
    }

    /* 4) Full Metal 2 vertex formats, non-4B stride (3B & 6B), and constant step (stride=0) */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.pipe.vs.input_count = 4;
    d.vertex_buffer_count = 3;
    d.vertex_buffers[0] = { 0x800000ull, 256, 3, 0 };  /* unaligned 3-byte stride */
    d.vertex_buffers[1] = { 0x801000ull, 256, 6, 0 };  /* unaligned 6-byte stride */
    d.vertex_buffers[2] = { 0x802000ull, 16, 0, 0 };   /* MTLVertexStepFunctionConstant (stride=0) */
    d.attributes[0] = { 0, NX_VERTEX_UCHAR3_NORMALIZED, 0 };
    d.attributes[1] = { 0, NX_VERTEX_HALF3, 1 };
    d.attributes[2] = { 0, NX_VERTEX_UCHAR4_NORMALIZED_BGRA, 2 };
    d.attributes[3] = { 4, NX_VERTEX_INT1010102_NORMALIZED, 2 };
    check(nx_cmd_render_draw(cb, &d) == 0,
          "T3-B1: non-4B stride + constant step + new vertex formats accepted");

    /* Verify every single enum in nx_cmd_vertex_format is accepted */
    for (int f = NX_VERTEX_FLOAT1; f < NX_VERTEX_FORMAT_COUNT; f++) {
        nx_cmd_reset(cb);
        d = make_base_draw(&st);
        d.pipe.vs.input_count = 1;
        d.vertex_buffer_count = 1;
        d.vertex_buffers[0] = { 0x800000ull, 256, 16, 0 };
        d.attributes[0] = { 0, (nx_cmd_vertex_format)f, 0 };
        check(nx_cmd_render_draw(cb, &d) == 0, "T3-B1: every NX_VERTEX_* format emits cleanly");
    }

    nx_cmd_destroy(cb);
    printf("track3 batch1: ok\n");
}

void test_track3_batch2()
{
    std::vector<uint8_t> mem(2u << 20, 0);
    nx_cmd_state_mem st{};
    st.map = mem.data();
    st.gpu_addr = 0x1000000ull;
    st.pool_gpu_addr = 0x1000000ull;
    st.pool_size = 2u << 20;
    st.pool_offset = 0;
    st.pci_device = 0x7d51;
    st.urb_size_kb = 480;
    st.instr_base = 0x500000ull;
    st.instr_pages = 2;

    nx_cmd_buf *cb = nx_cmd_create(512);
    check(cb != nullptr, "T3-B2: nx_cmd_create");

    /* 1) 3DSTATE_PS_BLEND.AlphaToCoverageEnable mirrors BLEND_STATE & CLIP.ViewportXYClipTestEnable tracks fill_lines */
    nx_cmd_draw_3d d = make_base_draw(&st);
    d.alpha_to_coverage = 1;
    d.fill_lines = 1;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B2: a2c+wireframe draw returns 0");
    CmdWalk w_wf = walk_cmd(cb, false);
    check(w_wf.ps_blend == 1 && w_wf.ps_blend_a2c == 1,
          "T3-B2: 3DSTATE_PS_BLEND sets AlphaToCoverageEnable");
    check(w_wf.clip == 1 && w_wf.clip_xy_test == 0,
          "T3-B2: 3DSTATE_CLIP disables ViewportXYClipTestEnable in wireframe mode");

    nx_cmd_reset(cb);
    d.alpha_to_coverage = 0;
    d.fill_lines = 0;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B2: solid draw returns 0");
    CmdWalk w_sol = walk_cmd(cb, false);
    check(w_sol.ps_blend == 1 && w_sol.ps_blend_a2c == 0,
          "T3-B2: 3DSTATE_PS_BLEND clears AlphaToCoverageEnable");
    check(w_sol.clip == 1 && w_sol.clip_xy_test == 1,
          "T3-B2: 3DSTATE_CLIP enables ViewportXYClipTestEnable in solid mode");

    /* 2) SAMPLER_STATE sets U/V/R address filter rounding bits consistently for linear filtering */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.samplers[0].present = 1;
    d.samplers[0].normalized = 1;
    d.samplers[0].min_linear = 1;
    d.samplers[0].mag_linear = 1;
    d.samplers[0].max_anisotropy = 1;
    d.samplers[0].lod_max = 14.0f;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B2: linear sampler draw returns 0");
    {
        struct GFX125_SAMPLER_STATE base{}, mod{};
        mod.UAddressMinFilterRoundingEnable = true;
        mod.VAddressMinFilterRoundingEnable = true;
        mod.RAddressMinFilterRoundingEnable = true;
        mod.UAddressMagFilterRoundingEnable = true;
        mod.VAddressMagFilterRoundingEnable = true;
        mod.RAddressMagFilterRoundingEnable = true;
        uint32_t db[4]{}, dm[4]{};
        GFX125_SAMPLER_STATE_pack(nullptr, db, &base);
        GFX125_SAMPLER_STATE_pack(nullptr, dm, &mod);
        const uint32_t *s0 = reinterpret_cast<const uint32_t *>(mem.data() + NX_CMD_OFF_SAMPLERS);
        for (int dw = 0; dw < 4; dw++) {
            const uint32_t m = db[dw] ^ dm[dw];
            if (m)
                check((s0[dw] & m) == (dm[dw] & m),
                      "T3-B2: SAMPLER_STATE sets U/V/R min/mag rounding enables");
        }
    }

    /* 3) BLEND_STATE: IndependentAlphaBlendEnable precision & RT1 dual-src guard & MIN/MAX factor clamp */
    auto blend_hdr_bit = [](auto fn) -> uint32_t {
        struct GFX125_BLEND_STATE a{}, b{};
        fn(b);
        uint32_t da = 0, db = 0;
        GFX125_BLEND_STATE_pack(nullptr, &da, &a);
        GFX125_BLEND_STATE_pack(nullptr, &db, &b);
        return da ^ db;
    };
    const uint32_t indep_mask = blend_hdr_bit([](auto &x) { x.IndependentAlphaBlendEnable = true; });
    auto blend_entry_diff = [](auto fn, uint32_t out_dw[2]) {
        struct GFX125_BLEND_STATE_ENTRY a{}, b{};
        fn(b);
        uint32_t da[2]{}, db[2]{};
        GFX125_BLEND_STATE_ENTRY_pack(nullptr, da, &a);
        GFX125_BLEND_STATE_ENTRY_pack(nullptr, db, &b);
        out_dw[0] = da[0] ^ db[0];
        out_dw[1] = da[1] ^ db[1];
    };
    uint32_t cb_en_m[2]{};
    blend_entry_diff([](auto &x) { x.ColorBufferBlendEnable = true; }, cb_en_m);

    /* 3a) Identical RGB/Alpha blend equations -> IndependentAlphaBlendEnable == 0 */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.blend.enabled = 1;
    d.blend.rgb_op = NX_BLEND_ADD;
    d.blend.alpha_op = NX_BLEND_ADD;
    d.blend.src_rgb = d.blend.src_alpha = NX_BLEND_SRC_ALPHA;
    d.blend.dst_rgb = d.blend.dst_alpha = NX_BLEND_INV_SRC_ALPHA;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B2: unified blend draw returns 0");
    {
        const uint32_t hdr = *reinterpret_cast<const uint32_t *>(mem.data() + 0x0080u);
        check(indep_mask != 0 && (hdr & indep_mask) == 0,
              "T3-B2: IndependentAlphaBlendEnable=0 when RGB and Alpha equations match");
    }

    /* 3b) Distinct RGB/Alpha blend equations -> IndependentAlphaBlendEnable == 1 */
    nx_cmd_reset(cb);
    d.blend.src_alpha = NX_BLEND_ONE;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B2: independent blend draw returns 0");
    {
        const uint32_t hdr = *reinterpret_cast<const uint32_t *>(mem.data() + 0x0080u);
        check((hdr & indep_mask) == indep_mask,
              "T3-B2: IndependentAlphaBlendEnable=1 when RGB and Alpha equations differ");
    }

    /* 3c) RT1 with SRC1 dual-src factor must disable ColorBufferBlendEnable even if ps.dual_src_blend=1 */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.pipe.ps.color_target_count = 2;
    d.pipe.ps.dual_src_blend = 1;
    d.has_rt1 = 1;
    d.rt1 = d.rt;
    d.rt1.addr = 0x201000ull;
    d.blend1.enabled = 1;
    d.blend1.src_rgb = NX_BLEND_SRC1_COLOR;
    d.blend1.dst_rgb = NX_BLEND_INV_SRC1_COLOR;
    d.blend1.src_alpha = NX_BLEND_SRC1_ALPHA;
    d.blend1.dst_alpha = NX_BLEND_INV_SRC1_ALPHA;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B2: RT1 dual-src guard draw returns 0");
    {
        const uint32_t *e1 = reinterpret_cast<const uint32_t *>(
            mem.data() + 0x0080u + 4u + GFX125_BLEND_STATE_ENTRY_length * 4u);
        check(((e1[0] & cb_en_m[0]) | (e1[1] & cb_en_m[1])) == 0,
              "T3-B2: RT1 disables ColorBufferBlendEnable for SRC1 dual-source factors");
    }

    /* 3d) MIN/MAX forces BOTH Source and Destination factors to BLENDFACTOR_ONE */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.blend.enabled = 1;
    d.blend.rgb_op = NX_BLEND_MIN;
    d.blend.alpha_op = NX_BLEND_MAX;
    d.blend.src_rgb = NX_BLEND_ZERO;
    d.blend.dst_rgb = NX_BLEND_ZERO;
    d.blend.src_alpha = NX_BLEND_ZERO;
    d.blend.dst_alpha = NX_BLEND_ZERO;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B2: MIN/MAX blend draw returns 0");
    {
        struct GFX125_BLEND_STATE_ENTRY exp{};
        exp.PreBlendColorClampEnable = true;
        exp.PostBlendColorClampEnable = true;
        exp.ColorClampRange = COLORCLAMP_RTFORMAT;
        exp.ColorBufferBlendEnable = true;
        exp.ColorBlendFunction = BLENDFUNCTION_MIN;
        exp.AlphaBlendFunction = BLENDFUNCTION_MAX;
        exp.SourceBlendFactor = BLENDFACTOR_ONE;
        exp.DestinationBlendFactor = BLENDFACTOR_ONE;
        exp.SourceAlphaBlendFactor = BLENDFACTOR_ONE;
        exp.DestinationAlphaBlendFactor = BLENDFACTOR_ONE;
        uint32_t exp_dw[2]{};
        GFX125_BLEND_STATE_ENTRY_pack(nullptr, exp_dw, &exp);
        const uint32_t *e0 = reinterpret_cast<const uint32_t *>(mem.data() + 0x0080u + 4u);
        check(e0[0] == exp_dw[0] && e0[1] == exp_dw[1],
              "T3-B2: MIN/MAX clamps both SRC and DST factors to BLENDFACTOR_ONE");
    }

    nx_cmd_destroy(cb);
    printf("track3 batch2: ok\n");
}

void test_track3_batch3()
{
    std::vector<uint8_t> mem(2u << 20, 0);
    nx_cmd_state_mem st{};
    st.map = mem.data();
    st.gpu_addr = 0x1000000ull;
    st.pool_gpu_addr = 0x1000000ull;
    st.pool_size = 2u << 20;
    st.pool_offset = 0;
    st.pci_device = 0x7d51;
    st.urb_size_kb = 480;
    st.instr_base = 0x500000ull;
    st.instr_pages = 2;

    nx_cmd_buf *cb = nx_cmd_create(512);
    check(cb != nullptr, "T3-B3: nx_cmd_create");

    /* 1) Depth bias + DepthClipModeClamp */
    nx_cmd_draw_3d d = make_base_draw(&st);
    d.depth_clip_disable = 1;
    d.depth_bias_enable = 1;
    d.depth_bias = 2.0f;
    d.depth_bias_slope = 1.5f;
    d.depth_bias_clamp = 0.25f;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B3: depth bias+clamp draw returns 0");
    CmdWalk w_db = walk_cmd(cb, false);
    {
        struct GFX125_3DSTATE_RASTER exp = { GFX125_3DSTATE_RASTER_header };
        exp.ScissorRectangleEnable = true;
        exp.ViewportZNearClipTestEnable = false;
        exp.ViewportZFarClipTestEnable = false;
        exp.CullMode = CULLMODE_NONE;
        exp.GlobalDepthOffsetEnableSolid = true;
        exp.GlobalDepthOffsetEnableWireframe = true;
        exp.GlobalDepthOffsetEnablePoint = true;
        exp.GlobalDepthOffsetConstant = 2.0f;
        exp.GlobalDepthOffsetScale = 1.5f;
        exp.GlobalDepthOffsetClamp = 0.25f;
        uint32_t exp_dw[GFX125_3DSTATE_RASTER_length]{};
        GFX125_3DSTATE_RASTER_pack(nullptr, exp_dw, &exp);
        check(memcmp(w_db.raster_dw, exp_dw, sizeof(exp_dw)) == 0,
              "T3-B3: 3DSTATE_RASTER matches depth bias + DepthClipModeClamp");
    }

    /* 2) rasterization_disabled -> 3DSTATE_STREAMOUT.RenderingDisable (with FORCE_STREAMOUT mid-batch) */
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.rasterization_disabled = 1;
    d.batch_flags = NX_CMD_DRAW_NO_PIPELINE_SELECT | NX_CMD_DRAW_FORCE_STREAMOUT;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B3: force streamout disabled draw returns 0");
    CmdWalk w_so1 = walk_cmd(cb, false);
    check(w_so1.streamout == 1 && w_so1.streamout_disabled == 1,
          "T3-B3: FORCE_STREAMOUT emits 3DSTATE_STREAMOUT with RenderingDisable=1");

    nx_cmd_reset(cb);
    d.rasterization_disabled = 0;
    check(nx_cmd_render_draw(cb, &d) == 0, "T3-B3: force streamout re-enable draw returns 0");
    CmdWalk w_so0 = walk_cmd(cb, false);
    check(w_so0.streamout == 1 && w_so0.streamout_disabled == 0,
          "T3-B3: FORCE_STREAMOUT resets 3DSTATE_STREAMOUT RenderingDisable=0");

    nx_cmd_destroy(cb);
    printf("track3 batch3: ok\n");
}

void test_track3_batch4()
{
    /* 1) nx_cmd_depth_layout_msaa returns non-zero size & pitch for 1x and 4x MSAA D/S formats */
    const uint32_t dfmts[] = {
        NX_CMD_DS_DEPTH32_FLOAT,
        NX_CMD_DS_DEPTH16_UNORM,
        NX_CMD_DS_STENCIL8,
        NX_CMD_DS_DEPTH32_FLOAT_STENCIL8,
        NX_CMD_DS_DEPTH24_UNORM_STENCIL8,
    };
    for (uint32_t fmt : dfmts) {
        for (uint32_t samples : {1u, 4u}) {
            size_t dsz = 0, ssz = 0;
            uint32_t dp = 0, sp = 0;
            check(nx_cmd_depth_layout_msaa(0x7d51, fmt, 64, 64, samples,
                                           &dsz, &dp, &ssz, &sp) == 0,
                  "T3-B4: nx_cmd_depth_layout_msaa succeeds");
            const bool want_d = (fmt != NX_CMD_DS_STENCIL8);
            const bool want_s = (fmt == NX_CMD_DS_STENCIL8 ||
                                 fmt == NX_CMD_DS_DEPTH32_FLOAT_STENCIL8 ||
                                 fmt == NX_CMD_DS_DEPTH24_UNORM_STENCIL8);
            check((dsz > 0 && dp > 0) == want_d, "T3-B4: depth size/pitch matches format");
            check((ssz > 0 && sp > 0) == want_s, "T3-B4: stencil size/pitch matches format");
        }
    }

    std::vector<uint8_t> mem(2u << 20, 0);
    nx_cmd_state_mem st{};
    st.map = mem.data();
    st.gpu_addr = 0x1000000ull;
    st.pool_gpu_addr = 0x1000000ull;
    st.pool_size = 2u << 20;
    st.pool_offset = 0;
    st.pci_device = 0x7d51;
    st.urb_size_kb = 480;
    st.instr_base = 0x500000ull;
    st.instr_pages = 2;

    nx_cmd_buf *cb = nx_cmd_create(512);
    check(cb != nullptr, "T3-B4: nx_cmd_create");

    /* 2) R24_UNORM_X8 must be rejected as a color render target */
    nx_cmd_draw_3d d = make_base_draw(&st);
    d.rt.format = NX_CMD_FMT_R24_UNORM_X8;
    check(nx_cmd_render_draw(cb, &d) != 0, "T3-B4: R24_UNORM_X8 rejected as color RT");

    /* 3) Shadow sampling: Tile4 D24S8 depth plane (R24_UNORM_X8) + ShadowFunction */
    size_t dsz1 = 0, ssz1 = 0;
    uint32_t dp1 = 0, sp1 = 0;
    check(nx_cmd_depth_layout_msaa(0x7d51, NX_CMD_DS_DEPTH24_UNORM_STENCIL8, 64, 64, 1,
                                   &dsz1, &dp1, &ssz1, &sp1) == 0,
          "T3-B4: 1x D24S8 layout");
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.sampled_textures[0].addr = 0x500000ull;
    d.sampled_textures[0].width = 64;
    d.sampled_textures[0].height = 64;
    d.sampled_textures[0].pitch = dp1;
    d.sampled_textures[0].format = NX_CMD_FMT_R24_UNORM_X8;
    d.sampled_textures[0].levels = 1;
    d.sampled_textures[0].tiled = 1;
    d.sampled_textures[0].samples = 1;
    d.sampled_textures[0].is_depth = 1;
    d.texture_bti[0] = 2;
    d.samplers[0].present = 1;
    d.samplers[0].normalized = 1;
    d.samplers[0].max_anisotropy = 1;
    d.samplers[0].lod_max = 14.0f;
    d.samplers[0].compare_func = NX_CMP_LEQUAL;
    check(nx_cmd_render_draw(cb, &d) == 0,
          "T3-B4: shadow draw sampling Tile4 R24_UNORM_X8 succeeds");
    {
        struct GFX125_SAMPLER_STATE base{}, mod{};
        base.ShadowFunction = PREFILTEROP_ALWAYS;
        mod.ShadowFunction = PREFILTEROP_LESS; /* inverted+negated for LEQUAL */
        uint32_t db[4]{}, dm[4]{};
        GFX125_SAMPLER_STATE_pack(nullptr, db, &base);
        GFX125_SAMPLER_STATE_pack(nullptr, dm, &mod);
        const uint32_t *s0 = reinterpret_cast<const uint32_t *>(mem.data() + NX_CMD_OFF_SAMPLERS);
        for (int dw = 0; dw < 4; dw++) {
            const uint32_t m = db[dw] ^ dm[dw];
            if (m)
                check((s0[dw] & m) == (dm[dw] & m),
                      "T3-B4: SAMPLER_STATE.ShadowFunction matches PREFILTEROP_LESS for LEQUAL");
        }
    }

    /* 4) Combined 4x MSAA D32FS8 resolve draw: sample Tile64 depth + stencil, write computed D/S */
    size_t dsz4 = 0, ssz4 = 0;
    uint32_t dp4 = 0, sp4 = 0;
    check(nx_cmd_depth_layout_msaa(0x7d51, NX_CMD_DS_DEPTH32_FLOAT_STENCIL8, 64, 64, 4,
                                   &dsz4, &dp4, &ssz4, &sp4) == 0,
          "T3-B4: 4x D32FS8 layout");
    size_t dsz1f = 0, ssz1f = 0;
    uint32_t dp1f = 0, sp1f = 0;
    check(nx_cmd_depth_layout_msaa(0x7d51, NX_CMD_DS_DEPTH32_FLOAT_STENCIL8, 64, 64, 1,
                                   &dsz1f, &dp1f, &ssz1f, &sp1f) == 0,
          "T3-B4: 1x D32FS8 layout");
    nx_cmd_reset(cb);
    d = make_base_draw(&st);
    d.rt.width = 64;
    d.rt.height = 64;
    d.rt.pitch = 256;
    d.width = 64;
    d.height = 64;
    d.blend.disable_mask = 0xf;
    d.pipe.ps.computed_depth_mode = 1;
    d.pipe.ps.computed_stencil = 1;
    d.ds.format = NX_CMD_DS_DEPTH32_FLOAT_STENCIL8;
    d.ds.has_depth = 1;
    d.ds.has_stencil = 1;
    d.ds.depth_addr = 0x600000ull;
    d.ds.stencil_addr = 0x700000ull;
    d.ds.width = 64;
    d.ds.height = 64;
    d.ds.samples = 1;
    d.ds.depth_test = 1;
    d.ds.depth_write = 1;
    d.ds.depth_compare = NX_CMP_ALWAYS;
    d.ds.stencil_test = 1;
    d.ds.stencil_write = 1;
    d.ds.front = { NX_CMP_ALWAYS, NX_STENCIL_KEEP, NX_STENCIL_KEEP, NX_STENCIL_REPLACE, 0xff, 0xff };
    d.ds.back = d.ds.front;
    d.sampled_textures[0].addr = 0x800000ull;
    d.sampled_textures[0].width = 64;
    d.sampled_textures[0].height = 64;
    d.sampled_textures[0].pitch = dp4;
    d.sampled_textures[0].format = NX_CMD_TEX_R32F;
    d.sampled_textures[0].levels = 1;
    d.sampled_textures[0].tiled = 1;
    d.sampled_textures[0].samples = 4;
    d.sampled_textures[0].is_depth = 1;
    d.texture_bti[0] = 2;
    d.sampled_textures[1].addr = 0x900000ull;
    d.sampled_textures[1].width = 64;
    d.sampled_textures[1].height = 64;
    d.sampled_textures[1].pitch = sp4;
    d.sampled_textures[1].format = NX_CMD_FMT_R8_UINT;
    d.sampled_textures[1].levels = 1;
    d.sampled_textures[1].tiled = 1;
    d.sampled_textures[1].samples = 4;
    d.sampled_textures[1].is_stencil = 1;
    d.texture_bti[1] = 3;
    check(nx_cmd_render_draw(cb, &d) == 0,
          "T3-B4: combined 4x MSAA D32FS8 resolve draw succeeds");

    nx_cmd_destroy(cb);
    printf("track3 batch4: ok\n");
}

} // namespace

void test_render_dev_thread_safety()
{
    constexpr int kThreads = 16;
    std::atomic<int> ready{0};
    std::atomic<bool> go{false};
    std::atomic<int> failures{0};
    std::vector<std::thread> workers;
    workers.reserve(kThreads);
    for (int i = 0; i < kThreads; i++) {
        workers.emplace_back([&]() {
            ready.fetch_add(1, std::memory_order_release);
            while (!go.load(std::memory_order_acquire))
                std::this_thread::yield();
            for (int iter = 0; iter < 50; iter++) {
                size_t sz = 0, dsz = 0, ssz = 0;
                uint32_t pitch = 0, dp = 0, sp = 0;
                if (nx_cmd_tile4_layout(0x7d51, NX_CMD_RT_BGRA8, 128, 128, &sz, &pitch) != 0 ||
                    sz == 0 || pitch == 0)
                    failures.fetch_add(1, std::memory_order_relaxed);
                if (nx_cmd_depth_layout_msaa(0x7d51, NX_CMD_DS_DEPTH24_UNORM_STENCIL8,
                                             64, 64, 4, &dsz, &dp, &ssz, &sp) != 0 ||
                    dsz == 0 || dp == 0 || ssz == 0 || sp == 0)
                    failures.fetch_add(1, std::memory_order_relaxed);
            }
        });
    }
    while (ready.load(std::memory_order_acquire) < kThreads)
        std::this_thread::yield();
    go.store(true, std::memory_order_release);
    for (auto &t : workers)
        t.join();
    check(failures.load() == 0, "nx_render_dev concurrent cold-start layout queries");
    printf("render_dev thread safety: ok\n");
}

int main()
{
    test_render_dev_thread_safety();
    test_render_invariants();
    test_blt_invariants();
    test_compute_invariants();
    test_dirty_runs();
    test_track3_batch1();
    test_track3_batch2();
    test_track3_batch3();
    test_track3_batch4();
    if (g_fails) {
        fprintf(stderr, "m4_offline_checks: %d FAILURE(S)\n", g_fails);
        return 1;
    }
    puts("m4_offline_checks: PASS");
    return 0;
}
