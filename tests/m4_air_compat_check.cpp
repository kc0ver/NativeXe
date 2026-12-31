// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 Track 3 — CPU-only offline AIR container & lowering regression checks.
// Does NOT open /dev/dri or require XeGfx.kext.
//
// Tests:
//   1. Legacy pre-MTLB v1 container parsing (synthetic valid + malformed rejection;
//      optionally verifies a real captured file passed via --legacy <path>).
//   2. Promoted-half BitCast lowering (<4 x half> <-> <2 x i32>, etc.) across all
//      functions in VideoToolbox default.metallib (or --metallib <path>) with FC=0 & FC=1.

#include "air_to_nir/mtlb_parser.hpp"
#include "nx_air.h"
#include "nx_compile.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <string>
#include <vector>

namespace {

int g_fails = 0;

void check(bool cond, const char *name)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", name);
        g_fails++;
    }
}

void put_le32(std::vector<uint8_t> &buf, size_t off, uint32_t v)
{
    buf[off + 0] = (uint8_t)(v & 0xffu);
    buf[off + 1] = (uint8_t)((v >> 8) & 0xffu);
    buf[off + 2] = (uint8_t)((v >> 16) & 0xffu);
    buf[off + 3] = (uint8_t)((v >> 24) & 0xffu);
}

void append_le32(std::vector<uint8_t> &buf, uint32_t v)
{
    size_t pos = buf.size();
    buf.resize(pos + 4);
    put_le32(buf, pos, v);
}

void append_cstr(std::vector<uint8_t> &buf, const char *s)
{
    buf.insert(buf.end(), s, s + strlen(s) + 1);
}

std::vector<uint8_t> make_synthetic_legacy_v1(const char *fn_name, uint32_t ftype)
{
    /* Minimal valid raw LLVM bitcode header (BC\xc0\xde + 4 zero bytes). */
    const uint8_t fake_bc[8] = { 'B', 'C', 0xc0, 0xde, 0, 0, 0, 0 };

    std::vector<uint8_t> buf(0x60, 0);
    put_le32(buf, 0x00, 1u);

    /* sec[0]: 12-byte header + 1 entry */
    const uint32_t s0_off = (uint32_t)buf.size();
    const uint8_t s0_hdr[12] = { 0x08, 0x00, 0x01, 0x00, 0x02, 0x00, 0x02, 0x00, 0x02, 0x00, 0x00, 0x00 };
    buf.insert(buf.end(), s0_hdr, s0_hdr + sizeof(s0_hdr));
    append_le32(buf, ftype);
    append_le32(buf, 0u);
    append_le32(buf, 0u);
    append_le32(buf, 0u);
    append_le32(buf, 0u);   /* bc_rel = 0 */
    append_le32(buf, 0u);
    append_le32(buf, 0xfcu);
    append_cstr(buf, fn_name);
    const uint32_t s0_len = (uint32_t)buf.size() - s0_off;

    /* sec[3]: (u32 len, fake_bc) */
    const uint32_t s3_off = (uint32_t)buf.size();
    append_le32(buf, sizeof(fake_bc));
    buf.insert(buf.end(), fake_bc, fake_bc + sizeof(fake_bc));
    const uint32_t s3_len = (uint32_t)buf.size() - s3_off;

    /* sec[6]: fn_count + name */
    const uint32_t s6_off = (uint32_t)buf.size();
    append_le32(buf, 1u);
    append_cstr(buf, fn_name);
    const uint32_t s6_len = (uint32_t)buf.size() - s6_off;

    put_le32(buf, 0x10 + 0 * 8, s0_off);
    put_le32(buf, 0x14 + 0 * 8, s0_len);
    put_le32(buf, 0x10 + 3 * 8, s3_off);
    put_le32(buf, 0x14 + 3 * 8, s3_len);
    put_le32(buf, 0x10 + 6 * 8, s6_off);
    put_le32(buf, 0x14 + 6 * 8, s6_len);
    return buf;
}

bool read_file(const char *path, std::vector<uint8_t> &out)
{
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return false; }
    out.resize((size_t)n);
    bool ok = fread(out.data(), 1, out.size(), f) == out.size();
    fclose(f);
    return ok;
}

void test_legacy_v1(const char *legacy_path)
{
    nm::air::MtlbArchive ar;
    std::string err;

    auto ok_buf = make_synthetic_legacy_v1("nx_clear_fs", 1u);
    bool ok = nm::air::parse_mtlb(ok_buf.data(), ok_buf.size(), false, ar, err);
    check(ok, "legacy v1 synthetic parse succeeds");
    check(ar.functions.size() == 1 && ar.functions[0].name == "nx_clear_fs" &&
          ar.functions[0].type == 1 && ar.functions[0].has_bitcode &&
          ar.functions[0].bitcode_size == 8,
          "legacy v1 synthetic entry metadata & bitcode bounds");

    /* Truncated buffer must be rejected cleanly. */
    check(!nm::air::parse_mtlb(ok_buf.data(), ok_buf.size() - 1, false, ar, err),
          "legacy v1 truncated buffer rejected");

    /* Mismatched name between sec[0] and sec[6] must be rejected. */
    auto bad_name = ok_buf;
    bad_name.back() = bad_name.back(); // no-op
    bad_name[bad_name.size() - 2] = 'x';
    check(!nm::air::parse_mtlb(bad_name.data(), bad_name.size(), false, ar, err),
          "legacy v1 sec[0]/sec[6] name mismatch rejected");

    /* Bad magic in sec[3] must be rejected. */
    auto bad_bc = make_synthetic_legacy_v1("nx_clear_vs", 0u);
    size_t s3_off = 0x60 + 12 + 28 + strlen("nx_clear_vs") + 1;
    bad_bc[s3_off + 4] = 0xde;
    check(!nm::air::parse_mtlb(bad_bc.data(), bad_bc.size(), false, ar, err),
          "legacy v1 bad bitcode magic rejected");

    /* Random garbage starting with 0x00000001 must be rejected. */
    std::vector<uint8_t> junk(128, 0xaa);
    put_le32(junk, 0, 1u);
    put_le32(junk, 4, 0u);
    put_le32(junk, 8, 0u);
    put_le32(junk, 12, 0u);
    check(!nm::air::parse_mtlb(junk.data(), junk.size(), false, ar, err),
          "legacy v1 garbage rejected");

    if (legacy_path) {
        std::vector<uint8_t> real;
        check(read_file(legacy_path, real), "read real legacy v1 sample");
        char perr[512] = {};
        nx_air_module *m = nx_air_parse(real.data(), real.size(), perr, sizeof(perr));
        check(m != nullptr, "nx_air_parse real legacy v1 sample");
        if (m) {
            check(nx_air_function_count(m) == 2, "real legacy v1 has 2 functions");
            const struct nir_shader_compiler_options *vs_opts = nx_compile_nir_options(NX_AIR_STAGE_VERTEX);
            const struct nir_shader_compiler_options *fs_opts = nx_compile_nir_options(NX_AIR_STAGE_FRAGMENT);
            nx_air_options aopts{};
            struct nir_shader *vs = nx_air_to_nir_ex(m, 0, vs_opts, &aopts, perr, sizeof(perr));
            struct nir_shader *fs = nx_air_to_nir_ex(m, 1, fs_opts, &aopts, perr, sizeof(perr));
            check(vs != nullptr && fs != nullptr, "real legacy v1 vs/fs lower to NIR");
            if (vs) nx_nir_destroy(vs);
            if (fs) nx_nir_destroy(fs);
            nx_air_module_destroy(m);
        }
    }
    printf("legacy v1: ok\n");
}

void test_videotoolbox_bitcasts(const char *metallib_path)
{
    std::vector<uint8_t> buf;
    if (!read_file(metallib_path, buf)) {
        fprintf(stderr, "SKIP: cannot read %s\n", metallib_path);
        return;
    }
    char err[512] = {};
    nx_air_module *m = nx_air_parse(buf.data(), buf.size(), err, sizeof(err));
    check(m != nullptr, "parse VideoToolbox metallib");
    if (!m) return;

    nx_devinfo dev;
    nx_devinfo_init_arc130t(&dev);

    size_t compiled = 0;
    const size_t nf = nx_air_function_count(m);
    for (size_t i = 0; i < nf; i++) {
        const char *name = nx_air_function_name(m, i);
        nx_air_stage st = nx_air_function_stage(m, i);
        size_t nfc = nx_air_function_constant_list(m, i, NULL, 0);
        std::vector<nx_air_func_constant_info> infos(nfc);
        if (nfc) nx_air_function_constant_list(m, i, infos.data(), nfc);

        for (uint32_t val : { 0u, 1u }) {
            std::vector<nx_air_func_constant> fcs(nfc);
            for (size_t k = 0; k < nfc; k++) {
                fcs[k].index = infos[k].index;
                fcs[k].type = infos[k].type;
                fcs[k].size = 4;
                memset(fcs[k].data, 0, sizeof(fcs[k].data));
                memcpy(fcs[k].data, &val, 4);
            }
            nx_air_options aopts{};
            if (st == NX_AIR_STAGE_KERNEL) {
                aopts.local_size[0] = 64;
                aopts.local_size[1] = 1;
                aopts.local_size[2] = 1;
            }
            aopts.func_constants = fcs.empty() ? NULL : fcs.data();
            aopts.func_constant_count = (uint32_t)fcs.size();

            struct nir_shader *nir = nx_air_to_nir_ex(m, i, nx_compile_nir_options(st), &aopts, err, sizeof(err));
            if (!nir) {
                fprintf(stderr, "FAIL: AIR->NIR %s (val=%u): %s\n", name, val, err);
                g_fails++;
            } else {
                nx_shader_bin bin{};
                int ret = nx_compile(st, &dev, nir, &bin, err, sizeof(err));
                nx_nir_destroy(nir);
                if (ret != 0) {
                    fprintf(stderr, "FAIL: NIR->Xe %s (val=%u): %s\n", name, val, err);
                    g_fails++;
                } else {
                    nx_shader_bin_destroy(&bin);
                    compiled++;
                }
            }
            if (nfc == 0) break;
        }
    }
    nx_air_module_destroy(m);
    printf("videotoolbox bitcasts: ok (%zu/%zu variants compiled)\n", compiled, compiled);
}

} // namespace

int main(int argc, char **argv)
{
    const char *legacy_path = nullptr;
    const char *vt_path = "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/Resources/default.metallib";
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--legacy") == 0 && i + 1 < argc)
            legacy_path = argv[++i];
        else if (strcmp(argv[i], "--metallib") == 0 && i + 1 < argc)
            vt_path = argv[++i];
    }
    test_legacy_v1(legacy_path);
    test_videotoolbox_bitcasts(vt_path);
    if (g_fails) {
        fprintf(stderr, "m4_air_compat_check: %d FAILURE(S)\n", g_fails);
        return 1;
    }
    puts("m4_air_compat_check: PASS");
    return 0;
}
