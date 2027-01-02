// XeGfxIntelFramebuffer: Apple's IONDRVFramebuffer under a class name with "Intel" in it. CoreDisplay picks the GPU
// vendor from the IOFramebuffer class name, and IONDRVFramebuffer reads as no vendor, which turns IOPresentment off
// for WindowServer (I-108). Lives in the AuxKC because IONDRVSupport is in the system collection.
// <wtl> fork: nvgfx | author: watchthelight </wtl>
#include <IOKit/ndrvsupport/IONDRVFramebuffer.h>
#include <IOKit/ndrvsupport/IOMacOSVideo.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSData.h>
#include <pexpert/pexpert.h>
#include <sys/sysctl.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <mach/mach_time.h>
#include <kern/thread_call.h>
#include <kern/clock.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/graphics/IODisplay.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/IOPMpowerState.h>

#define XIFBLOG(fmt, ...) IOLog("XeGfxIntelFB: " fmt "\n", ##__VA_ARGS__)

// Boot guard as in NMIntelFB: each start counts in NVRAM, 120 s of uptime after start clears it, and two counted starts
// in a row make probe decline so IONDRVFramebuffer drives the panel again. Boot-arg -xeintelfboff declines always.
#define XIFB_GUARD_VAR "xeintelfb-starts"
// About This Mac shows "model" followed by the VRAM size; name the chip generation and graphics architecture
static const char *xifbModelName(uint16_t dev)
{
    switch (dev) {
    case 0x7d67: case 0x7d41: return "Intel Arrow Lake Xe-LPG";
    case 0x7d51: case 0x7dd1: return "Intel Arrow Lake Xe-LPG+";
    case 0x7d40: case 0x7d45: case 0x7d55: case 0x7dd5: return "Intel Meteor Lake Xe-LPG";
    default: return "Intel Xe Graphics";
    }
}
static unsigned xifbGuardStarts(IORegistryEntry *o)
{
    OSObject *v = o->copyProperty(XIFB_GUARD_VAR); OSData *d = OSDynamicCast(OSData, v);
    unsigned n = (d && d->getLength() >= 1) ? *(const unsigned char *)d->getBytesNoCopy() : 0;
    if (v) v->release();
    return n;
}
static bool xifbGuardTripped()
{
    IORegistryEntry *o = IORegistryEntry::fromPath("/options", gIODTPlane); if (!o) return false;
    bool t = xifbGuardStarts(o) >= 2; o->release(); return t;
}
static void xifbGuardCount()
{
    IORegistryEntry *o = IORegistryEntry::fromPath("/options", gIODTPlane); if (!o) return;
    unsigned char n = (unsigned char)(xifbGuardStarts(o) + 1);
    if (OSData *d = OSData::withBytes(&n, 1)) { if (o->setProperty(XIFB_GUARD_VAR, d)) XIFBLOG("boot guard: start %u without WindowServer so far (off after 2)", n); d->release(); }
    o->release();
}
static void xifbGuardClear()
{
    IORegistryEntry *o = IORegistryEntry::fromPath("/options", gIODTPlane); if (!o) return;
    // removeProperty did not reach NVRAM (N-283); a zero count does, the same way the count itself is written
    // every start arms its own clear: a once-per-boot clear left a second start of the same boot counted (I-141)
    unsigned char z = 0;
    if (OSData *d = OSData::withBytes(&z, 1)) { if (o->setProperty(XIFB_GUARD_VAR, d)) XIFBLOG("boot guard cleared: still up 120 s after start"); d->release(); }
    o->release();
}

// kmutil places a kext in a kernel collection only with a _kmod_info symbol (Xcode generates it; this build does not)
#include <mach/kmod.h>
extern "C" kern_return_t _start(kmod_info_t *ki, void *d); extern "C" kern_return_t _stop(kmod_info_t *ki, void *d);
extern "C" { KMOD_EXPLICIT_DECL(org.watchthelight.XeGfxIntelFB, "0.10.6", _start, _stop) }
static void xifbBlStart();
static void xifbBlStop();
static void xifbPmStart();
static void xifbPmStop();
extern "C" kern_return_t _start(kmod_info_t *ki, void *d) { xifbBlStart(); xifbPmStart(); return KERN_SUCCESS; }
extern "C" kern_return_t _stop(kmod_info_t *ki, void *d)  { xifbPmStop(); xifbBlStop(); return KERN_SUCCESS; }


// The panel's EDID over the eDP AUX channel (AUX A, display version 14 layout), which the firmware left powered for
// its own modeset. Without it macOS sees "Unknown Display" and none of the panel's overrides (name, HiDPI sizes) apply.
#define XIFB_AUX_CTL  0x64010
#define XIFB_AUX_DATA 0x64014
static volatile uint32_t *gRegs;
static uint32_t xr(uint32_t o) { return gRegs[o / 4]; }
static void xw(uint32_t o, uint32_t v) { gRegs[o / 4] = v; }
static volatile uint32_t *xifbMmio(IOMemoryMap *mmio, uint32_t lastRegister)
{
    if (!mmio || mmio->getLength() < lastRegister + sizeof(uint32_t)) return nullptr;
    return reinterpret_cast<volatile uint32_t *>(mmio->getVirtualAddress());
}
static int xifbAux(IOMemoryMap *mmio, const uint8_t *tx, int ntx, uint8_t *rx, int nrx)
{
    constexpr int capacity = 20; // five 32-bit AUX data registers
    auto *regs = xifbMmio(mmio, XIFB_AUX_DATA + capacity - sizeof(uint32_t));
    if (!regs || !tx || !rx || ntx < 1 || ntx > capacity || nrx < 1 || nrx > capacity) return -1;
    auto &control = regs[XIFB_AUX_CTL / 4];
    auto *data = regs + XIFB_AUX_DATA / 4;
    for (int i = 0; i < 100 && (control & (1u << 31)); i++) IODelay(100);
    if (control & (1u << 31)) return -1;
    for (int i = 0; i < ntx; i += 4) {
        uint32_t v = 0;
        for (int j = 0; j < 4 && i + j < ntx; j++) v |= (uint32_t)tx[i + j] << (24 - 8 * j);
        data[i / 4] = v;
    }
    // send busy, done, irq, timeout/receive error clears, max timeout, size, sync pulses 18 and 32, power request kept
    uint32_t ctl = (1u << 31) | (1u << 30) | (1u << 29) | (1u << 28) | (3u << 26) | (1u << 25) | ((uint32_t)ntx << 20) |
                   ((18u - 1) << 5) | (32u - 1) | (1u << 19);
    control = ctl;
    uint32_t st = 0;
    for (int i = 0; i < 200; i++) { st = control; if (!(st & (1u << 31))) break; IODelay(50); }
    control = st | (1u << 30) | (1u << 28) | (1u << 25);
    if ((st & (1u << 31)) || (st & ((1u << 28) | (1u << 25)))) return -1;
    int n = (st >> 20) & 0x1f; if (n > nrx) n = nrx;
    for (int i = 0; i < n; i++) rx[i] = (uint8_t)(data[i / 4] >> (24 - 8 * (i & 3)));
    return n;
}
// one I2C-over-AUX transfer to the EDID address 0x50, retried while the sink defers
static int xifbI2c(IOMemoryMap *mmio, uint8_t req, const uint8_t *data, int nd, uint8_t *rx, int nrx)
{
    uint8_t tx[20] = { (uint8_t)(req << 4), 0, 0x50, (uint8_t)(nd ? nd - 1 : (nrx > 1 ? nrx - 2 : 0)) };
    int ntx = (nd || nrx > 1) ? 4 : 3;
    for (int i = 0; i < nd; i++) tx[ntx++] = data[i];
    for (int t = 0; t < 7; t++) {
        int n = xifbAux(mmio, tx, ntx, rx, nrx);
        if (n >= 1 && !(rx[0] & 0xf0)) return n;
        IODelay(500);
    }
    return -1;
}
static bool xifbReadEdid(IOMemoryMap *mmio, uint8_t *edid, int *len)
{
    uint8_t off = 0, rx[17];
    if (xifbI2c(mmio, 0x4, &off, 1, rx, 1) < 1) return false;    // write, middle of transaction: offset 0
    int want = 128;
    for (int pos = 0; pos < want; pos += 16) {
        if (xifbI2c(mmio, 0x5, nullptr, 0, rx, 17) != 17) return false;
        bcopy(rx + 1, edid + pos, 16);
        if (pos == 112) want = edid[126] ? 256 : 128;       // base block plus at most one extension (no segment pointer)
    }
    xifbI2c(mmio, 0x1, nullptr, 0, rx, 1);                  // stop
    static const uint8_t hdr[8] = { 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0 };
    if (memcmp(edid, hdr, 8)) return false;
    for (int b = 0; b < want; b += 128) { uint8_t c = 0; for (int i = 0; i < 128; i++) c += edid[b + i]; if (c) return false; }
    *len = want;
    return true;
}
// pipe A's frame counter over about half a second: the refresh rate the firmware's mode runs at, in 16.16
static uint32_t xifbMeasureHz()
{
    const uint32_t fc = 0x70040;
    uint32_t a = xr(fc), b = a;
    for (int i = 0; i < 100 && (b = xr(fc)) == a; i++) IODelay(500);
    if (b == a) return 0;
    uint64_t t0 = mach_absolute_time(); IOSleep(500);
    uint32_t c = xr(fc); for (int i = 0; i < 100 && xr(fc) == c; i++) IODelay(100);
    uint64_t t1 = mach_absolute_time(), ns; absolutetime_to_nanoseconds(t1 - t0, &ns);
    uint32_t frames = xr(fc) - b;
    return ns ? (uint32_t)(((uint64_t)frames << 16) * 1000000000ull / ns) : 0;
}
// <bootvram+pipetiming> Build XeGfxAGDC's 13-word NVRMTiming from EDID DTD or directly from live Pipe A registers.
// Panels like Lenovo IdeaPad Pro 5i's Samsung ATNA40HQ01 OLED have no base EDID DTD; without NVRMTiming,
// XeGfxAGDC fell back to upstream's 2560x1600@165Hz Legion timing, causing CoreDisplay plane-size mismatches
// and a redundant per-frame GPUPass on 2880x1800 desktops.
#define XIFB_TIMING_TAG 0x4b350001u
static bool xifbEdidTiming(const uint8_t *e, int len, uint32_t t[13])
{
    if (len < 128) return false;
    const uint8_t *d = e + 54;
    uint32_t clk = (d[0] | d[1] << 8) * 10000u; if (!clk) return false;
    uint32_t ha = d[2] | (d[4] & 0xf0) << 4, hb = d[3] | (d[4] & 0x0f) << 8, va = d[5] | (d[7] & 0xf0) << 4, vb = d[6] | (d[7] & 0x0f) << 8;
    uint32_t hso = d[8] | (d[11] & 0xc0) << 2, hsw = d[9] | (d[11] & 0x30) << 4;
    uint32_t vso = (d[10] >> 4) | (d[11] & 0x0c) << 2, vsw = (d[10] & 15) | (d[11] & 3) << 4;
    if (!ha || !va || !hb || !vb || !hsw || !vsw) return false;
    uint64_t tot = (uint64_t)(ha + hb) * (va + vb);
    t[0] = XIFB_TIMING_TAG; t[1] = clk;
    t[2] = ha; t[3] = ha + hso; t[4] = ha + hso + hsw; t[5] = ha + hb;
    t[6] = va; t[7] = va + vso; t[8] = va + vso + vsw; t[9] = va + vb;
    t[10] = (uint32_t)((uint64_t)clk * 1000 / tot); t[11] = (d[17] >> 1) & 1; t[12] = (d[17] >> 2) & 1;
    return true;
}
static bool xifbPipeTiming(volatile uint32_t *r, uint32_t hz16, uint32_t t[13])
{
    if (!r || !hz16) return false;
    if (!(r[0x70008 / 4] & 0x80000000u)) return false;
    const uint32_t htReg = r[0x60000 / 4], hsReg = r[0x60008 / 4];
    const uint32_t vtReg = r[0x6000c / 4], vsReg = r[0x60014 / 4];
    const uint32_t vrrCtl = r[0x60420 / 4], vrrVmax = r[0x60424 / 4];
    const uint32_t hvis = (htReg & 0xffffu) + 1u, htot = ((htReg >> 16) & 0xffffu) + 1u;
    uint32_t hss = (hsReg & 0xffffu) + 1u, hse = ((hsReg >> 16) & 0xffffu) + 1u;
    const uint32_t vvis = (vtReg & 0xffffu) + 1u;
    uint32_t vtot = (vrrCtl & 0x80000000u) ? ((vrrVmax & 0xfffffu) + 1u) : (((vtReg >> 16) & 0xffffu) + 1u);
    uint32_t vss = (vsReg & 0xffffu) + 1u, vse = ((vsReg >> 16) & 0xffffu) + 1u;
    if (hvis < 640 || htot <= hvis + 4 || vvis < 480 || vtot <= vvis + 4) return false;
    if (hss < hvis || hse <= hss || hse > htot) { hss = hvis + 16; hse = hss + 16; if (hse > htot) hse = htot; }
    if (vss < vvis || vse <= vss || vse > vtot) { vss = vvis + 4;  vse = vss + 4;  if (vse > vtot) vse = vtot; }
    const uint32_t hzMhz = (uint32_t)(((uint64_t)hz16 * 1000ull + 32768ull) >> 16);
    const uint64_t pclk = ((uint64_t)htot * (uint64_t)vtot * (uint64_t)hzMhz) / 1000ull;
    if (!pclk || pclk > 0xffffffffull) return false;
    t[0] = XIFB_TIMING_TAG; t[1] = (uint32_t)pclk;
    t[2] = hvis; t[3] = hss; t[4] = hse; t[5] = htot;
    t[6] = vvis; t[7] = vss; t[8] = vse; t[9] = vtot;
    t[10] = hzMhz; t[11] = 1; t[12] = 0;
    return true;
}
// Optional boot-time native 120 Hz via Display 14 VRR timing generator (enabled ONLY with boot-arg -xe120hz).
// Switches doubled-vblank 2880x1800@60Hz (VTOTAL=3840) to 120Hz (VTOTAL=1920) BEFORE xifbMeasureHz & NVRMTiming
// so macOS, CoreDisplay, WindowServer, and Displays settings natively see 120.00 Hz from boot.
static bool xifbBoot120Hz()
{
    int on = 0;
    if (!PE_parse_boot_argn("-xe120hz", &on, sizeof on) || !gRegs) return false;
    if (!(xr(0x70008) & 0x80000000u)) return false;
    const uint32_t vrrCtl = xr(0x60420);
    if (!(vrrCtl & 0x80000000u)) return false;
    const uint32_t vtReg = xr(0x6000c), vsReg = xr(0x60014);
    const uint32_t vvis = (vtReg & 0xffffu) + 1u;
    const uint32_t vtot = (xr(0x60424) & 0xfffffu) + 1u;
    if (vvis != 1800 || vtot < 3600) return false;
    const uint32_t nv = 1920u;
    const uint32_t vss0 = (vsReg & 0xffffu) + 1u, vse0 = ((vsReg >> 16) & 0xffffu) + 1u;
    const uint32_t vsOff = vss0 > vvis ? vss0 - vvis : 8u;
    const uint32_t vsLen = vse0 > vss0 ? vse0 - vss0 : 8u;
    uint32_t vss = vvis + vsOff, vse = vss + vsLen;
    if (vse > nv) { vss = vvis + 4u; vse = vvis + 12u; }
    // Wait for vblank so the register update latches cleanly without a torn boot frame
    for (int i = 0; i < 5000; i++) { if ((xr(0x70000) & 0xfffffu) >= vvis) break; IODelay(5); }
    xw(0x6000c, (vvis - 1u) | ((nv - 1u) << 16));
    xw(0x60010, (vvis - 1u) | ((nv - 1u) << 16));
    xw(0x60014, (vss - 1u) | ((vse - 1u) << 16));
    const uint32_t gb = nv - vvis;
    xw(0x60420, (vrrCtl & ~0xffffu) | (gb & 0xffffu));
    xw(0x60424, nv - 1u); xw(0x60434, nv - 1u); xw(0x60438, nv - 1u);
    const uint32_t push = xr(0x60a70);
    if (push & 0x80000000u) xw(0x60a70, push | 0x40000000u);
    IOSleep(30);
    XIFBLOG("-xe120hz applied at boot: VTOTAL %u -> %u (guardband %u)", vtot, nv, gb);
    return true;
}
static uint32_t xifbSnapHz(const uint8_t *e, int len, uint32_t meas)
{
    uint32_t best = meas, bd = ~0u;
    auto dtd = [&](const uint8_t *d) {
        uint32_t clk = (d[0] | d[1] << 8) * 10000u; if (!clk) return;
        uint32_t ht = d[2] | (d[4] & 0xf0) << 4, hb = d[3] | (d[4] & 0x0f) << 8;
        uint32_t vt = d[5] | (d[7] & 0xf0) << 4, vb = d[6] | (d[7] & 0x0f) << 8;
        uint64_t tot = (uint64_t)(ht + hb) * (vt + vb); if (!tot) return;
        uint32_t hz = (uint32_t)(((uint64_t)clk << 16) / tot), d0 = hz > meas ? hz - meas : meas - hz;
        if (d0 < bd) { bd = d0; best = hz; }
    };
    for (int i = 0; i < 4; i++) dtd(e + 54 + 18 * i);
    if (len >= 256 && e[128] == 0x02) for (int o = e[130]; o >= 4 && o + 18 <= 127; o += 18) dtd(e + 128 + o);
    return (meas && bd > meas / 50) ? meas : best;    // more than 2 % off: keep the measurement
}
// <brightness> Built-in panel brightness (2026-12-21). The OLED panel on this XiaoXin Pro 14 IAH10 (83JK) is driven by
// VESA eDP Panel Luminance Control over DPCD AUX (0x703 bit4 capable, 0x721 bit7 enable, 0x734..0x736 target luminance
// in millinits, little endian), as on the XiaoXin 16 Pro GT 2025. If the panel does not advertise that, fall back to the
// south display PWM (BXT_BLC_PWM_CTL 0xc8250 / FREQ 0xc8254 / DUTY 0xc8258) Left by the firmware at 100%.
// Exposed through XeGfxBacklight (IODisplayParameterHandler on APP0002/PNLF) for the macOS slider and BrightnessKeys,
// and through sysctl debug.xegfx_backlight (percent 1-100) for scripts. Boot-arg -xeintelfbnobl turns all of it off,
// -xeintelfbnits=<n> sets the panel's luminance for 100% (default 400 nits).
#define XIFB_BL_MAX   1024
#define XIFB_BL_LMAX  65536
#define XIFB_BL_CTL   0xc8250
#define XIFB_BL_FREQ  0xc8254
#define XIFB_BL_DUTY  0xc8258
// The lock protects the retained BAR0 map, cached state and complete AUX transactions.
static IOLock *gBlLock;
static IOMemoryMap *gBlMmio;
static int gBlKind;                  // 0 none, 1 DPCD luminance, 2 south display PWM
static uint32_t gBlNitsMax = 400;
static uint32_t gBlCur = XIFB_BL_MAX;

static bool xifbBlOff() { int off = 0; return PE_parse_boot_argn("-xeintelfbnobl", &off, sizeof off); }
// one native DPCD read (0x9) or write (0x8) over AUX A, retried while the sink defers
static int xifbDpcdXfer(IOMemoryMap *mmio, uint8_t req, uint16_t addr, uint8_t *buf, int len)
{
    if (!mmio || !buf || (req != 0x8 && req != 0x9) || len < 1 || len > 16) return -1;
    uint8_t tx[20], rx[20];
    tx[0] = (uint8_t)((req << 4) | ((addr >> 16) & 0x0f));
    tx[1] = (uint8_t)(addr >> 8);
    tx[2] = (uint8_t)addr;
    tx[3] = (uint8_t)(len - 1);
    int ntx = 4;
    if (req == 0x8) { for (int i = 0; i < len; i++) tx[ntx++] = buf[i]; }
    for (int t = 0; t < 5; t++) {
        int n = xifbAux(mmio, tx, ntx, rx, (int)sizeof rx);
        if (n >= 1 && (rx[0] & 0xf0) == 0) {
            if (req == 0x9) { if (n < len + 1) return -1; for (int i = 0; i < len; i++) buf[i] = rx[i + 1]; }
            return 0;
        }
        IODelay(500);
    }
    return -1;
}
static bool xifbBlSetLocked(uint32_t v)
{
    if (!gBlMmio || !gBlKind) return false;
    if (v > XIFB_BL_MAX) v = XIFB_BL_MAX;
    if (gBlKind == 1) {
        uint32_t mcd = (uint32_t)((uint64_t)v * gBlNitsMax * 1000 / XIFB_BL_MAX);
        if (mcd < 1000) mcd = 1000;      // never ask for a fully dark panel
        uint8_t b[3] = { (uint8_t)(mcd & 0xff), (uint8_t)((mcd >> 8) & 0xff), (uint8_t)((mcd >> 16) & 0xff) };
        if (xifbDpcdXfer(gBlMmio, 0x8, 0x734, b, 3) < 0) return false;
        gBlCur = v;
        return true;
    }
    if (gBlKind == 2) {
        auto *regs = xifbMmio(gBlMmio, XIFB_BL_DUTY);
        if (!regs) return false;
        uint32_t f = regs[XIFB_BL_FREQ / 4];
        if (!f || !(regs[XIFB_BL_CTL / 4] & 0x80000000u)) return false;
        regs[XIFB_BL_DUTY / 4] = (uint32_t)((uint64_t)f * (10 + (uint64_t)v * 990 / XIFB_BL_MAX) / 1000);
        gBlCur = v;
        return true;
    }
    return false;
}
static bool xifbBlSet(uint32_t v)
{
    if (!gBlLock) return false;
    IOLockLock(gBlLock);
    const bool ok = xifbBlSetLocked(v);
    IOLockUnlock(gBlLock);
    return ok;
}
static void xifbBlBlank(bool blank)
{
    if (!gBlLock) return;
    IOLockLock(gBlLock);
    if (gBlMmio && gBlKind == 1) {
        if (blank) {
            uint8_t z[3] = { 0, 0, 0 };
            xifbDpcdXfer(gBlMmio, 0x8, 0x734, z, 3);
        } else if (gBlCur > 0) {
            xifbBlSetLocked(gBlCur);
        }
    } else if (gBlMmio && gBlKind == 2) {
        auto *regs = xifbMmio(gBlMmio, XIFB_BL_DUTY);
        if (regs) {
            uint32_t f = regs[XIFB_BL_FREQ / 4];
            if (f && (regs[XIFB_BL_CTL / 4] & 0x80000000u)) {
                if (blank) regs[XIFB_BL_DUTY / 4] = 0;
                else if (gBlCur > 0) xifbBlSetLocked(gBlCur);
            }
        }
    }
    IOLockUnlock(gBlLock);
}
static bool xifbBlState(uint32_t *value = nullptr, int *kind = nullptr)
{
    if (!gBlLock) return false;
    IOLockLock(gBlLock);
    const bool ready = gBlMmio && gBlKind;
    if (ready && value) *value = gBlCur;
    if (ready && kind) *kind = gBlKind;
    IOLockUnlock(gBlLock);
    return ready;
}
static void xifbBlProbeLocked()
{
    uint32_t nits = 0;
    if (PE_parse_boot_argn("-xeintelfbnits", &nits, sizeof nits) && nits >= 50 && nits <= 2000) gBlNitsMax = nits;
    uint8_t cap[4] = { 0, 0, 0, 0 };
    if (xifbDpcdXfer(gBlMmio, 0x9, 0x700, cap, 4) == 0) {
        XIFBLOG("backlight: DPCD 0x700 = %02x %02x %02x %02x%s", cap[0], cap[1], cap[2], cap[3],
                (cap[3] & 0x10) ? " (panel luminance control capable)" : "");
        if (cap[3] & 0x10) {
            uint8_t mode = 0x82;         // DPCD mode (2) + VESA eDP panel luminance control enable (bit 7)
            uint8_t en = 0, en1;
            bool ok = xifbDpcdXfer(gBlMmio, 0x8, 0x721, &mode, 1) == 0;
            if (ok) {
                ok = xifbDpcdXfer(gBlMmio, 0x9, 0x720, &en, 1) == 0;
                en1 = (uint8_t)(en | 0x01);
                if (ok) ok = xifbDpcdXfer(gBlMmio, 0x8, 0x720, &en1, 1) == 0;
            }
            if (ok) {
                uint8_t cur[3] = { 0, 0, 0 };
                xifbDpcdXfer(gBlMmio, 0x9, 0x734, cur, 3);
                uint32_t mcd = (uint32_t)cur[0] | ((uint32_t)cur[1] << 8) | ((uint32_t)cur[2] << 16);
                uint32_t maxm = gBlNitsMax * 1000;
                gBlKind = 1;
                if (mcd >= 1000 && mcd <= maxm * 2)
                    gBlCur = mcd >= maxm ? XIFB_BL_MAX : (uint32_t)((uint64_t)mcd * XIFB_BL_MAX / maxm);
                else { gBlCur = XIFB_BL_MAX; xifbBlSetLocked(gBlCur); }
                XIFBLOG("backlight: DPCD luminance control on, 100%% = %u nits, panel reports %u mcd -> %u/%u",
                        gBlNitsMax, mcd, gBlCur, XIFB_BL_MAX);
                return;
            }
        }
    }
    auto *regs = xifbMmio(gBlMmio, XIFB_BL_DUTY);
    if (regs && (regs[XIFB_BL_CTL / 4] & 0x80000000u) && regs[XIFB_BL_FREQ / 4]) {
        uint32_t f = regs[XIFB_BL_FREQ / 4];
        uint32_t pm = (uint32_t)((uint64_t)regs[XIFB_BL_DUTY / 4] * 1000 / f);
        gBlKind = 2;
        gBlCur = pm <= 10 ? 0 : pm >= 1000 ? XIFB_BL_MAX : (uint32_t)((pm - 10) * XIFB_BL_MAX / 990);
        XIFBLOG("backlight: south display PWM on, period %u, current %u/%u", f, gBlCur, XIFB_BL_MAX);
        return;
    }
    XIFBLOG("backlight: neither DPCD luminance control nor backlight PWM is available");
}
static void xifbBlAttach(IOMemoryMap *mmio)
{
    if (!gBlLock || !mmio) return;
    IOLockLock(gBlLock);
    if (!gBlMmio) {
        mmio->retain();
        gBlMmio = mmio;
        gBlNitsMax = 400;
        gBlCur = XIFB_BL_MAX;
        xifbBlProbeLocked();
    }
    IOLockUnlock(gBlLock);
}
static void xifbBlDetach(IOMemoryMap *owner)
{
    if (!gBlLock) return;
    IOMemoryMap *map = nullptr;
    IOLockLock(gBlLock);
    if (!owner || gBlMmio == owner) {
        map = gBlMmio;
        gBlMmio = nullptr;
        gBlKind = 0;
    }
    IOLockUnlock(gBlLock);
    if (map) map->release();
}
static int xegfx_backlight_sysctl SYSCTL_HANDLER_ARGS
{
    uint32_t current;
    if (!xifbBlState(&current)) return ENODEV;
    int pct = (int)((current * 100 + XIFB_BL_MAX / 2) / XIFB_BL_MAX);
    int err = sysctl_handle_int(oidp, &pct, 0, req);
    if (err || !req->newptr) return err;
    if (pct < 1) pct = 1;
    if (pct > 100) pct = 100;
    if (!xifbBlSet((uint32_t)((uint64_t)pct * XIFB_BL_MAX / 100))) return EIO;
    return 0;
}
SYSCTL_PROC(_debug, OID_AUTO, xegfx_backlight, CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY, 0, 0,
            xegfx_backlight_sysctl, "I", "XeGfx built-in panel brightness, percent 1-100");
static void xifbBlStart()
{
    if (xifbBlOff()) return;
    gBlLock = IOLockAlloc();
    if (gBlLock) sysctl_register_oid(&sysctl__debug_xegfx_backlight);
}
static void xifbBlStop()
{
    if (!gBlLock) return;
    sysctl_unregister_oid(&sysctl__debug_xegfx_backlight);
    xifbBlDetach(nullptr);
    IOLockFree(gBlLock);
    gBlLock = nullptr;
}
// </brightness>

// <pm> Live diagnostics and opt-in release of IOFramebuffer's state-1 kIOPMPreventSystemSleep hold (0x10)
// after kIOFBNotifyDidPowerOff, restored on kIOFBNotifyWillPowerOn. Default off (debug.xifb_pm_sleep=0) so boot
// behavior matches stock 0.10.6 until enabled via sysctl for testing.
static volatile int gXifbPmSleep = 0;
static volatile int gXifbPmBlank = 1;
static volatile uint32_t gXifbPmDriverState = 2;
static volatile uint32_t gXifbPmAttrCnt = 0, gXifbPmPwrCnt = 0;
static volatile uint32_t gXifbPmWillOff = 0, gXifbPmDidOff = 0, gXifbPmWillOn = 0, gXifbPmDidOn = 0;
static volatile uint32_t gXifbPmLastAttr = 0, gXifbPmLastState = 2;
static volatile int gXifbPmLastErr = 0, gXifbPmDidDrop = 0;
static volatile uint32_t gXifbPmRegCnt = 0, gXifbPmOrigN = 0;
static volatile uint32_t gXifbPmOrigCap[3] = { 0, 0, 0 };
static volatile uint32_t gXifbPmNewCap[3] = { 0, 0, 0 };
static IOPMPowerState gXifbPmStates[8];
static int xifb_pm_sysctl SYSCTL_HANDLER_ARGS
{
    char buf[320];
    snprintf(buf, sizeof buf,
             "sleep=%d blank=%d drv=%u state=%u dropped=%d reg=%u n=%u orig=%x/%x/%x new=%x/%x/%x attr=%u pwr=%u will_off=%u did_off=%u will_on=%u did_on=%u last_attr=%u err=0x%x",
             gXifbPmSleep, gXifbPmBlank, (unsigned)gXifbPmDriverState, (unsigned)gXifbPmLastState, gXifbPmDidDrop,
             (unsigned)gXifbPmRegCnt, (unsigned)gXifbPmOrigN,
             (unsigned)gXifbPmOrigCap[0], (unsigned)gXifbPmOrigCap[1], (unsigned)gXifbPmOrigCap[2],
             (unsigned)gXifbPmNewCap[0], (unsigned)gXifbPmNewCap[1], (unsigned)gXifbPmNewCap[2],
             (unsigned)gXifbPmAttrCnt, (unsigned)gXifbPmPwrCnt,
             (unsigned)gXifbPmWillOff, (unsigned)gXifbPmDidOff, (unsigned)gXifbPmWillOn, (unsigned)gXifbPmDidOn,
             (unsigned)gXifbPmLastAttr, (unsigned)gXifbPmLastErr);
    return SYSCTL_OUT(req, buf, strlen(buf));
}
static int xifb_pm_sleep_sysctl SYSCTL_HANDLER_ARGS
{
    int v = gXifbPmSleep;
    int err = sysctl_handle_int(oidp, &v, 0, req);
    if (err || !req->newptr) return err;
    gXifbPmSleep = v ? 1 : 0;
    XIFBLOG("pm: debug.xifb_pm_sleep = %d", gXifbPmSleep);
    return 0;
}
static int xifb_pm_blank_sysctl SYSCTL_HANDLER_ARGS
{
    int v = gXifbPmBlank;
    int err = sysctl_handle_int(oidp, &v, 0, req);
    if (err || !req->newptr) return err;
    gXifbPmBlank = v ? 1 : 0;
    XIFBLOG("pm: debug.xifb_pm_blank = %d", gXifbPmBlank);
    return 0;
}
SYSCTL_PROC(_debug, OID_AUTO, xifb_pm_blank, CTLTYPE_INT | CTLFLAG_RW, 0, 0,
            xifb_pm_blank_sysctl, "I", "XeGfxIntelFB blank plane 1 + zero luminance on sleep (0=off, 1=on)");
SYSCTL_PROC(_debug, OID_AUTO, xifb_pm, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_ANYBODY, 0, 0,
            xifb_pm_sysctl, "A", "XeGfxIntelFB power management state and counters");
SYSCTL_PROC(_debug, OID_AUTO, xifb_pm_sleep, CTLTYPE_INT | CTLFLAG_RW, 0, 0,
            xifb_pm_sleep_sysctl, "I", "XeGfxIntelFB drop power state 1->0 after DidPowerOff (0=off, 1=on)");
static bool gXifbPmReg = false;
static void xifbPmStart()
{
    if (gXifbPmReg) return;
    sysctl_register_oid(&sysctl__debug_xifb_pm);
    sysctl_register_oid(&sysctl__debug_xifb_pm_sleep);
    sysctl_register_oid(&sysctl__debug_xifb_pm_blank);
    gXifbPmReg = true;
}
static void xifbPmStop()
{
    if (!gXifbPmReg) return;
    sysctl_unregister_oid(&sysctl__debug_xifb_pm_blank);
    sysctl_unregister_oid(&sysctl__debug_xifb_pm_sleep);
    sysctl_unregister_oid(&sysctl__debug_xifb_pm);
    gXifbPmReg = false;
}
// </pm>

// <bootvram> Append stolen-memory GOP console range to GFX0 device memory so IONDRVFramebuffer comes online.
static bool xifbAddConsoleRange(IOService *pci)
{
    int off = 0;
    if (PE_parse_boot_argn("-xeintelfbnovram", &off, sizeof off)) { XIFBLOG("boot vram: off by boot-arg"); return false; }
    PE_Video v; bzero(&v, sizeof v);
    if (IOService::getPlatform()->getConsoleInfo(&v) != kIOReturnSuccess || !v.v_baseAddr || !v.v_rowBytes || !v.v_height) {
        XIFBLOG("boot vram: no console info"); return false;
    }
    uint64_t base = v.v_baseAddr, len = v.v_length ? v.v_length : (uint64_t)v.v_rowBytes * v.v_height;
    OSArray *mem = pci->getDeviceMemory(); unsigned n = mem ? mem->getCount() : 0;
    for (unsigned i = 0; i < n; i++) {
        IOMemoryDescriptor *m = OSDynamicCast(IOMemoryDescriptor, mem->getObject(i)); if (!m) continue;
        uint64_t a = m->getPhysicalAddress();
        if (base >= a && base + len <= a + m->getLength()) { XIFBLOG("boot vram: console %#llx already in device memory %u", base, i); return true; }
    }
    IODeviceMemory *c = IODeviceMemory::withRange((IOPhysicalAddress)base, (IOPhysicalLength)len); if (!c) return false;
    OSArray *nm = mem ? OSArray::withArray(mem, n + 1) : OSArray::withCapacity(1);
    bool added = nm && nm->setObject(c);
    if (added) {
        pci->setDeviceMemory(nm);
        XIFBLOG("boot vram: console %lux%lu rowbytes %lu at phys %#llx (%llu B) added as device memory %u", v.v_width,
                v.v_height, v.v_rowBytes, base, len, n);
    }
    OSSafeReleaseNULL(nm); c->release();
    return added;
}


// Hardware cursor on pipe A's cursor plane. Without one IOFramebuffer draws a software cursor, every move damages a
// rect around it, and WindowServer recomposites blurred window backdrops there (the I-119 square).
// The GOP maps a GGTT block for its framebuffer (0xff000000 on the Legion, 0xff600000 on another laptop's firmware, so
// the address is read from PLANE_SURF, not assumed). Our 64 pages at XIFB_CUR_GGTT lie in i915's reserved top of GGTT, so
// pointing them at our own pages leaves everything else alone as long as the GOP block ends below them (curSetup checks).
#define XIFB_CUR_DIM   256u
#define XIFB_CUR_GGTT  0xfffa0000u
#define XIFB_GSM       0x800000u                     // GGTT PTEs in BAR0
#define XIFB_CUR_CTL   0x70080
#define XIFB_CUR_BASE  0x70084
#define XIFB_CUR_POS   0x70088
#define XIFB_CUR_WM0   0x70140
#define XIFB_CUR_SAGV  0x70158
#define XIFB_CUR_BUF   0x7017c
#define XIFB_P1_BUF    0x7027c
#define XIFB_P1_SURF   0x7019c
// PLANE_CTL_1_A, PLANE_STRIDE_1_A and PLANE_SIZE_1_A (i915 intel_display_regs.h; same offsets as REG_PLANE_*_1A in
// shim/include/xg_fbreloc.h). Used only to find where the firmware framebuffer ends.
#define XIFB_P1_CTL    0x70180
#define XIFB_P1_STRIDE 0x70188
#define XIFB_P1_SIZE   0x70190

class XeGfxIntelFramebuffer : public IONDRVFramebuffer {
    OSDeclareDefaultStructors(XeGfxIntelFramebuffer)
    uint8_t fEdid[256]; int fEdidLen = 0; uint32_t fHz16 = 0;
    IOMemoryMap *fMmio = nullptr; volatile uint32_t *fR = nullptr;
    IOBufferMemoryDescriptor *fCurMem = nullptr; IOMemoryMap *fCurMap = nullptr; uint32_t *fCurKva = nullptr;
    uint64_t fCurPte[128] = {};
    uint32_t fCurDim = XIFB_CUR_DIM, fCurGgtt = XIFB_CUR_GGTT, fCurMode = 0x23u;
    unsigned fCurPages = XIFB_CUR_DIM * XIFB_CUR_DIM * 4 / 4096;
    unsigned fCurSlots = 1, fCurFront = 0;
    IOSimpleLock *fCurLock = nullptr; bool fCurReady = false, fCurDdb = false, fCurOn = false;
    uint32_t curSlotGgtt(unsigned slot) const { return fCurGgtt + slot * (fCurPages * 4096u); }
    uint32_t rd(uint32_t o) { return fR[o / 4]; }
    void wr(uint32_t o, uint32_t v) { fR[o / 4] = v; }
    void waitFrame() { uint32_t a = rd(0x70040); for (int i = 0; i < 50 && rd(0x70040) == a; i++) IODelay(500); }
    // our PTEs, rewritten when anything else changed them; PAT index 2 (uncached) like i915 gives scanout on MTL
    void curPtes() {
        volatile uint64_t *g = (volatile uint64_t *)((volatile uint8_t *)fR + XIFB_GSM) + (fCurGgtt >> 12);
        const unsigned total = fCurSlots * fCurPages;
        bool chg = false;
        for (unsigned i = 0; i < total; i++) if (g[i] != fCurPte[i]) { g[i] = fCurPte[i]; chg = true; }
        if (chg) { wr(0x101008, 1); (void)rd(0x101008); }
    }
    static void flushRange(const void *va, size_t len) {
        // XNU keeps RAM write-back even when kIOMapWriteCombineCache is requested; Pipe A scans out via PAT index 2 (UC),
        // so sfence alone leaves dirty 64 B lines in CPU caches and tears/shatters the cursor image.
        const uintptr_t start = (uintptr_t)va & ~(uintptr_t)63u;
        const uintptr_t end = (uintptr_t)va + len;
        for (uintptr_t p = start; p < end; p += 64u)
            __asm__ __volatile__("clflush (%0)" :: "r"(p) : "memory");
        __asm__ __volatile__("mfence" ::: "memory");
    }
    bool curSetup() {
        int off = 0;
        if (PE_parse_boot_argn("-xeintelfbnohwc", &off, sizeof off) || !fR) return false;
        // Accept the GOP's framebuffer wherever the firmware put it, preferring multi-buffered slots above fbEnd
        // in i915's reserved top GGTT so setCursorImage never overwrites the buffer Pipe A is actively scanning out.
        const uint32_t surf = rd(XIFB_P1_SURF), pctl = rd(XIFB_P1_CTL);
        const uint64_t fbBytes = ((uint64_t)(rd(XIFB_P1_STRIDE) & 0x7ffu) * 64u) * (((rd(XIFB_P1_SIZE) >> 16) & 0xffffu) + 1u);
        const uint64_t fbEnd = (uint64_t)surf + ((fbBytes + 0xfffu) & ~0xfffull);
        const bool tiled = (pctl & (7u << 10)) != 0;                       // PLANE_CTL_TILED bits 12:10, 0 is linear
        if (fbBytes && fbEnd <= 0xfff80000ull) {
            fCurDim = 256u; fCurGgtt = 0xfff80000u; fCurMode = 0x23u; fCurPages = 64u; fCurSlots = 2u;
        } else if (fbBytes && fbEnd <= XIFB_CUR_GGTT) {
            fCurDim = 256u; fCurGgtt = XIFB_CUR_GGTT; fCurMode = 0x23u; fCurPages = 64u; fCurSlots = 1u;
        } else if (fbBytes && fbEnd <= 0xfffd0000ull) {
            fCurDim = 128u; fCurGgtt = 0xfffd0000u; fCurMode = 0x22u; fCurPages = 16u; fCurSlots = 3u;
        } else if (fbBytes && fbEnd <= 0xfffe0000ull) {
            fCurDim = 128u; fCurGgtt = 0xfffe0000u; fCurMode = 0x22u; fCurPages = 16u; fCurSlots = 2u;
        } else if (fbBytes && fbEnd <= 0xffff8000ull) {
            fCurDim = 64u;  fCurGgtt = 0xffff8000u; fCurMode = 0x27u; fCurPages = 4u;  fCurSlots = 2u;
        } else if (fbBytes && fbEnd <= 0xffff0000ull) {
            fCurDim = 64u;  fCurGgtt = 0xffff0000u; fCurMode = 0x27u; fCurPages = 4u;  fCurSlots = 1u;
        } else {
            fCurPages = 0; fCurSlots = 0;
        }
        const bool overlap = !fbBytes || !fCurPages;
        if (rd(XIFB_CUR_CTL) || !surf || (surf & 0xfffu) || tiled || overlap || rd(XIFB_P1_BUF) != 0x07ff0000u) {
            XIFBLOG("hw cursor off: display not as the GOP left it (cur %08x surf %08x end %llx buf %08x ctl %08x)", rd(XIFB_CUR_CTL),
                    surf, (unsigned long long)fbEnd, rd(XIFB_P1_BUF), pctl);
            return false;
        }
        const unsigned totalPages = fCurSlots * fCurPages;
        const size_t bytes = (size_t)fCurDim * fCurDim * 4;
        const size_t totalBytes = bytes * fCurSlots;
        fCurMem = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task, kIODirectionInOut, totalBytes, 0x7ffffff000ull);
        if (!fCurMem || fCurMem->prepare() != kIOReturnSuccess) { XIFBLOG("hw cursor off: no memory"); return false; }
        fCurMap = fCurMem->createMappingInTask(kernel_task, 0, kIOMapAnywhere | kIOMapWriteCombineCache);
        if (!fCurMap) { XIFBLOG("hw cursor off: no mapping"); return false; }
        fCurKva = (uint32_t *)fCurMap->getVirtualAddress();
        for (unsigned i = 0; i < totalPages; i++) {
            IOByteCount len = 0; addr64_t pa = fCurMem->getPhysicalSegment((IOByteCount)i * 4096, &len, kIOMemoryMapperNone);
            if (!pa || (pa & 0xfff)) { XIFBLOG("hw cursor off: page %u at %llx", i, (unsigned long long)pa); return false; }
            fCurPte[i] = pa | 1 | (1ull << 53);
        }
        bzero(fCurKva, totalBytes); flushRange(fCurKva, totalBytes);
        fCurFront = 0;
        fCurLock = IOSimpleLockAlloc();
        fCurReady = fCurLock != nullptr;
        XIFBLOG("hw cursor ready: %ux%u ARGB x%u (mode 0x%x) at GGTT %08x, firmware framebuffer %08x-%llx", fCurDim, fCurDim,
                fCurSlots, fCurMode, fCurGgtt, surf, (unsigned long long)fbEnd);
        return fCurReady;
    }
    // the GOP gave plane 1 all 2048 DBUF blocks; the cursor takes the last 32 (i915's single-pipe cursor share)
    void curDdb() {
        if (fCurDdb) return;
        wr(XIFB_P1_BUF, 0x07df0000u); wr(XIFB_P1_SURF, rd(XIFB_P1_SURF)); waitFrame(); waitFrame();
        wr(XIFB_CUR_BUF, 0x07ff07e0u);
        wr(XIFB_CUR_WM0, (1u << 31) | (3u << 14) | 8u);
        wr(XIFB_CUR_SAGV, (1u << 31) | (6u << 14) | 16u);
        fCurDdb = true;
    }
    void curRegs(SInt32 x, SInt32 y, bool on) {
        uint32_t pos = (x < 0 ? (1u << 15) | (uint32_t)(-x & 0xfff) : (uint32_t)(x & 0xfff)) |
                       (y < 0 ? (1u << 31) | ((uint32_t)(-y & 0xfff) << 16) : ((uint32_t)(y & 0xfff) << 16));
        wr(XIFB_CUR_POS, pos);
        wr(XIFB_CUR_CTL, on ? (1u << 14) | fCurMode : 0);  // trickle feed off, 256/128/64 ARGB
        wr(XIFB_CUR_BASE, curSlotGgtt(fCurFront));         // arms CTL, POS, WM and BUF_CFG at next vblank
    }
    SInt32 fCurX = 0, fCurY = 0; bool fCurVis = false, fCurImg = false;
    unsigned long fPmState = 2;
    unsigned fPmLog = 0;
    uint32_t fSavedP1Ctl = 0, fSavedP1Surf = 0;
    bool fPlaneBlanked = false;
    IONotifier *fPmNotifier = nullptr;
    thread_call_t fPmCall = nullptr;
    volatile int fPmTarget = -1;
    static void pmThunk(thread_call_param_t me, thread_call_param_t) {
        ((XeGfxIntelFramebuffer *)me)->pmApplyTarget();
    }
    void pmApplyTarget() {
        const int tgt = fPmTarget;
        fPmTarget = -1;
        if (tgt == 0) {
            IOReturn r1 = changePowerStateTo(0);
            IOReturn r2 = changePowerStateToPriv(0);
            gXifbPmDidDrop = 1;
            gXifbPmLastErr = (r1 != kIOReturnSuccess) ? r1 : r2;
            gXifbPmDriverState = getPowerState();
            XIFBLOG("pm: drop state -> 0 (to=0x%x priv=0x%x now=%u)", (unsigned)r1, (unsigned)r2, (unsigned)gXifbPmDriverState);
        } else if (tgt == 1) {
            IOReturn r1 = changePowerStateToPriv(1);
            IOReturn r2 = changePowerStateTo(1);
            gXifbPmDidDrop = 0;
            gXifbPmLastErr = (r1 != kIOReturnSuccess) ? r1 : r2;
            gXifbPmDriverState = getPowerState();
            XIFBLOG("pm: restore state -> 1 (priv=0x%x to=0x%x now=%u)", (unsigned)r1, (unsigned)r2, (unsigned)gXifbPmDriverState);
        }
    }
    static IOReturn fbPmNotify(OSObject *obj, void *ref, IOFramebuffer *fb, IOIndex event, void *info) {
        XeGfxIntelFramebuffer *self = (XeGfxIntelFramebuffer *)obj;
        if (!self) return kIOReturnSuccess;
        if (event == kIOFBNotifyWillPowerOff) {
            gXifbPmWillOff++;
            XIFBLOG("pm: notify WillPowerOff (drv=%u sleep=%d)", (unsigned)self->getPowerState(), gXifbPmSleep);
        } else if (event == kIOFBNotifyDidPowerOff) {
            gXifbPmDidOff++;
            gXifbPmDriverState = self->getPowerState();
            XIFBLOG("pm: notify DidPowerOff (drv=%u sleep=%d)", (unsigned)gXifbPmDriverState, gXifbPmSleep);
            if (gXifbPmSleep && self->fPmCall) {
                self->fPmTarget = 0;
                thread_call_enter(self->fPmCall);
            }
        } else if (event == kIOFBNotifyWillPowerOn) {
            gXifbPmWillOn++;
            XIFBLOG("pm: notify WillPowerOn (drv=%u dropped=%d)", (unsigned)self->getPowerState(), gXifbPmDidDrop);
            if (gXifbPmDidDrop && self->fPmCall) {
                self->fPmTarget = 1;
                thread_call_enter(self->fPmCall);
            }
        } else if (event == kIOFBNotifyDidPowerOn) {
            gXifbPmDidOn++;
            gXifbPmDriverState = self->getPowerState();
            XIFBLOG("pm: notify DidPowerOn (drv=%u)", (unsigned)gXifbPmDriverState);
        }
        return kIOReturnSuccess;
    }
public:
    IOReturn registerPowerDriver(IOService *controllingDriver, IOPMPowerState *powerStates,
                                 unsigned long numberOfStates) override {
        gXifbPmRegCnt++;
        gXifbPmOrigN = (uint32_t)numberOfStates;
        int keepPm = 0;
        PE_parse_boot_argn("-xeintelfbkeeppm", &keepPm, sizeof keepPm);
        if (powerStates && numberOfStates > 0 && numberOfStates <= 8) {
            for (unsigned long i = 0; i < numberOfStates; i++) {
                gXifbPmStates[i] = powerStates[i];
                if (i < 3) gXifbPmOrigCap[i] = (uint32_t)powerStates[i].capabilityFlags;
                // Keep kIOPMPreventSystemSleep (0x10) only while display is usable (state >= 2).
                // States 0 and 1 (display off/doze) must not pin kPMChildPreventSystemSleep.
                if (!keepPm && i < 2)
                    gXifbPmStates[i].capabilityFlags &= ~kIOPMPreventSystemSleep;
                if (i < 3) gXifbPmNewCap[i] = (uint32_t)gXifbPmStates[i].capabilityFlags;
                XIFBLOG("pm: registerPowerDriver[%lu/%lu] cap=0x%lx->0x%lx out=0x%lx in=0x%lx",
                        i, numberOfStates,
                        (unsigned long)powerStates[i].capabilityFlags,
                        (unsigned long)gXifbPmStates[i].capabilityFlags,
                        (unsigned long)powerStates[i].outputPowerCharacter,
                        (unsigned long)powerStates[i].inputPowerRequirement);
            }
            return IONDRVFramebuffer::registerPowerDriver(controllingDriver, gXifbPmStates, numberOfStates);
        }
        XIFBLOG("pm: registerPowerDriver passthrough n=%lu", numberOfStates);
        return IONDRVFramebuffer::registerPowerDriver(controllingDriver, powerStates, numberOfStates);
    }
    IOReturn setAttribute(IOSelect attr, uintptr_t value) override {
        if (attr == kIOPowerAttribute) {
            gXifbPmAttrCnt++;
            gXifbPmLastAttr = (uint32_t)value;
            if (fPmLog < 64) {
                fPmLog++;
                XIFBLOG("pm: setAttribute(kIOPowerAttribute, %lu)", (unsigned long)value);
            }
        }
        return IONDRVFramebuffer::setAttribute(attr, value);
    }
    IOReturn setPowerState(unsigned long powerStateOrdinal, IOService *whatDevice) override {
        gXifbPmPwrCnt++;
        gXifbPmLastState = (uint32_t)powerStateOrdinal;
        if (powerStateOrdinal != fPmState && fPmLog < 64) {
            fPmLog++;
            XIFBLOG("pm: setPowerState %lu -> %lu", fPmState, powerStateOrdinal);
        }
        if (powerStateOrdinal < 2 && fPmState >= 2) {
            if (fCurReady && fR) {
                IOInterruptState is = IOSimpleLockLockDisableInterrupt(fCurLock);
                curRegs(fCurX, fCurY, false);
                IOSimpleLockUnlockEnableInterrupt(fCurLock, is);
            }
            fCurDdb = false;
            if (gXifbPmBlank && fR) {
                const uint32_t pctl = rd(XIFB_P1_CTL);
                if (pctl & 0x80000000u) {
                    fSavedP1Ctl = pctl;
                    fSavedP1Surf = rd(XIFB_P1_SURF);
                    wr(XIFB_P1_CTL, pctl & ~0x80000000u);
                    wr(XIFB_P1_SURF, fSavedP1Surf);
                    fPlaneBlanked = true;
                }
                xifbBlBlank(true);
                XIFBLOG("pm: panel blanked (plane1 %s, saved ctl=0x%x)", fPlaneBlanked ? "off" : "unchanged", fSavedP1Ctl);
            }
        }
        IOReturn r = IONDRVFramebuffer::setPowerState(powerStateOrdinal, whatDevice);
        if (powerStateOrdinal >= 2 && fPmState < 2) {
            if (fPlaneBlanked && fR) {
                const uint32_t curCtl = rd(XIFB_P1_CTL);
                const uint32_t curSurf = rd(XIFB_P1_SURF);
                if ((curCtl & 0x80000000u) == 0 && (fSavedP1Ctl & 0x80000000u)) {
                    wr(XIFB_P1_CTL, fSavedP1Ctl);
                    wr(XIFB_P1_SURF, curSurf ? curSurf : fSavedP1Surf);
                }
                fPlaneBlanked = false;
                XIFBLOG("pm: panel restored (ctl=0x%x)", rd(XIFB_P1_CTL));
            }
            if (gXifbPmBlank) xifbBlBlank(false);
            if (fCurReady && fR && fCurImg) {
                const uint32_t p1buf = rd(XIFB_P1_BUF);
                if (p1buf == 0x07ff0000u)
                    curDdb();
                else if (p1buf == 0x07df0000u)
                    fCurDdb = true;
                IOInterruptState is = IOSimpleLockLockDisableInterrupt(fCurLock);
                curPtes();
                if (fCurDdb)
                    curRegs(fCurX, fCurY, fCurVis);
                IOSimpleLockUnlockEnableInterrupt(fCurLock, is);
            }
        }
        fPmState = powerStateOrdinal;
        gXifbPmDriverState = getPowerState();
        return r;
    }
    IOReturn getAttribute(IOSelect attr, uintptr_t *value) override {
        if (attr == kIOHardwareCursorAttribute) { if (value) *value = fCurReady; return kIOReturnSuccess; }
        return IONDRVFramebuffer::getAttribute(attr, value);
    }
    IOReturn setCursorImage(void *img) override {
        if (!fCurReady) return IONDRVFramebuffer::setCursorImage(img);
        const size_t bytes = (size_t)fCurDim * fCurDim * 4;
        uint32_t *st = (uint32_t *)IOMalloc(bytes); if (!st) return kIOReturnNoMemory;
        bzero(st, bytes);
        IOHardwareCursorDescriptor d; bzero(&d, sizeof d);
        d.majorVersion = kHardwareCursorDescriptorMajorVersion; d.minorVersion = kHardwareCursorDescriptorMinorVersion;
        d.width = fCurDim; d.height = fCurDim; d.bitDepth = 32; d.supportedSpecialEncodings = kTransparentEncodedPixel;
        IOHardwareCursorInfo ci; bzero(&ci, sizeof ci);
        ci.majorVersion = kHardwareCursorInfoMajorVersion; ci.minorVersion = kHardwareCursorInfoMinorVersion;
        ci.hardwareCursorData = (UInt8 *)st;
        bool ok = convertCursorImage(img, &d, &ci) && ci.cursorWidth && ci.cursorHeight &&
                  ci.cursorWidth <= fCurDim && ci.cursorHeight <= fCurDim;
        const unsigned next = (fCurSlots > 1u) ? ((fCurFront + 1u) % fCurSlots) : 0u;
        if (ok) {
            // premultiplied ARGB into the inactive back slot, then flip CUR_BASE for atomic vblank latch
            uint32_t *dst = fCurKva + (size_t)next * fCurDim * fCurDim;
            for (unsigned y = 0; y < fCurDim; y++)
                for (unsigned x = 0; x < fCurDim; x++) {
                    uint32_t p = (y < ci.cursorHeight && x < ci.cursorWidth) ? st[y * ci.cursorWidth + x] : 0, a = p >> 24;
                    uint32_t r = (((p >> 16) & 255) * a + 127) / 255, g = (((p >> 8) & 255) * a + 127) / 255, b = ((p & 255) * a + 127) / 255;
                    dst[y * fCurDim + x] = (a << 24) | (r << 16) | (g << 8) | b;
                }
            flushRange(dst, bytes);
        }
        IOFree(st, bytes);
        static unsigned n; if (++n <= 4) XIFBLOG("hw cursor image %u: %s %ux%u", n, ok ? "ok" : "declined", (unsigned)ci.cursorWidth, (unsigned)ci.cursorHeight);
        if (!ok) return kIOReturnUnsupported;
        curDdb();   // once: waits two frames, so here (thread context) and not in setCursorState
        IOInterruptState is = IOSimpleLockLockDisableInterrupt(fCurLock);
        curPtes(); fCurFront = next; fCurImg = true; if (fCurDdb) curRegs(fCurX, fCurY, fCurVis);
        IOSimpleLockUnlockEnableInterrupt(fCurLock, is);
        return kIOReturnSuccess;
    }
    IOReturn setCursorState(SInt32 x, SInt32 y, bool visible) override {
        if (!fCurReady) return IONDRVFramebuffer::setCursorState(x, y, visible);
        IOInterruptState is = IOSimpleLockLockDisableInterrupt(fCurLock);
        fCurX = x; fCurY = y; fCurVis = visible;
        if (fCurDdb) curRegs(x, y, visible && fCurImg);
        IOSimpleLockUnlockEnableInterrupt(fCurLock, is);
        static unsigned n; if (++n <= 3) XIFBLOG("hw cursor state %u: %d,%d %s", n, (int)x, (int)y, visible ? "shown" : "hidden");
        return kIOReturnSuccess;
    }
    IOService *probe(IOService *provider, SInt32 *score) override {
        int off = 0;
        if (PE_parse_boot_argn("-xeintelfboff", &off, sizeof off)) { XIFBLOG("off by boot-arg"); return nullptr; }
        if (xifbGuardTripped()) { XIFBLOG("boot guard tripped (two starts without WindowServer): declining"); return nullptr; }
        return IONDRVFramebuffer::probe(provider, score);
    }
    bool start(IOService *provider) override {
        xifbGuardCount();
        // System Profiler names the GPU from the PCI device's "model"; without it About This Mac shows a bare "Display"
        if (!provider->getProperty("model")) {
            IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider);
            const char *model = xifbModelName(pci ? pci->configRead16(kIOPCIConfigDeviceID) : 0);
            if (OSData *m = OSData::withBytes(model, (unsigned)strlen(model) + 1)) { provider->setProperty("model", m); m->release(); }
        }
        // System Profiler shows VRAM,totalMB of an Intel PCI device as "VRAM (Dynamic, Max)", else the 15 MB GOP
        // framebuffer. Same size ANV gives its heap: 3/4 of RAM above 4 GB, half below. xeintelfbvram=<MB> overrides.
        if (!provider->getProperty("VRAM,totalMB")) {
            uint32_t mb = 0;
            if (!PE_parse_boot_argn("xeintelfbvram", &mb, sizeof mb)) {
                uint64_t ram = 0; size_t len = sizeof ram;
                if (!sysctlbyname("hw.memsize", &ram, &len, nullptr, 0) && ram)
                    mb = (uint32_t)((ram <= (4ull << 30) ? ram / 2 : ram / 4 * 3) >> 20);
            }
            if (mb) { provider->setProperty("VRAM,totalMB", (unsigned long long)mb, 32); XIFBLOG("VRAM,totalMB %u", mb); }
        }
        // the guard is for boots that hang: still running 120 s after start clears it. IOGraphics keeps the
        // WindowServer-active attribute and WindowServer's connection skips newUserClient here (N-282 to N-284)
        static thread_call_t tc;
        if (!tc) tc = thread_call_allocate([](thread_call_param_t, thread_call_param_t) { xifbGuardClear(); }, nullptr);
        if (tc) { uint64_t dl; clock_interval_to_deadline(120, kSecondScale, &dl); thread_call_enter_delayed(tc, dl); }
        if (IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider)) {
            int off = 0;
            if (!PE_parse_boot_argn("-xeintelfbnoedid", &off, sizeof off))
                if (IOMemoryMap *m = pci->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0)) {
                    auto *regs = xifbMmio(m, 0x70040); // Pipe A frame counter
                    if (regs) {
                        gRegs = regs;
                        if (xifbReadEdid(m, fEdid, &fEdidLen))
                            XIFBLOG("EDID %d B, maker %02x%02x product %02x%02x, %ux%u mm", fEdidLen, fEdid[8], fEdid[9], fEdid[11],
                                    fEdid[10], fEdid[21] * 10, fEdid[22] * 10);
                        else { fEdidLen = 0; XIFBLOG("EDID: AUX A read failed, the display stays unnamed"); }
                        bool boot120 = xifbBoot120Hz();
                        uint32_t meas = xifbMeasureHz();
                        fHz16 = (!boot120 && fEdidLen) ? xifbSnapHz(fEdid, fEdidLen, meas) : meas;
                        XIFBLOG("refresh measured %u.%02u Hz, reported %u.%02u Hz%s", meas >> 16, ((meas & 0xffff) * 100) >> 16,
                                fHz16 >> 16, ((fHz16 & 0xffff) * 100) >> 16, boot120 ? " (-xe120hz)" : "");
                        gRegs = nullptr; fMmio = m; fR = regs;
                        xifbBlAttach(fMmio);
                    } else {
                        m->release();
                    }
                }
        }
        if (!curSetup()) fCurReady = false;
        bool vram = OSDynamicCast(IOPCIDevice, provider) && xifbAddConsoleRange(provider);
        bool ok = IONDRVFramebuffer::start(provider);
        XIFBLOG("IONDRVFramebuffer start %s, name %s", ok ? "ok" : "FAILED", getName());
        if (!ok && fMmio) xifbBlDetach(fMmio);
        if (ok && vram && !getProperty("IOFBDependentIndex")) {
            setProperty("IOFBDependentID", provider->getRegistryEntryID(), 64);
            setProperty("IOFBDependentIndex", 0ULL, 32);
            XIFBLOG("IOFBDependentID %#llx, IOFBDependentIndex 0", provider->getRegistryEntryID());
        }
        uint32_t t[13];
        int boot120Arg = 0;
        const bool preferPipe = PE_parse_boot_argn("-xe120hz", &boot120Arg, sizeof boot120Arg);
        bool haveTiming = false, fromEdid = false;
        if (ok && vram && !getProperty("NVRMTiming")) {
            if (!preferPipe && fEdidLen && xifbEdidTiming(fEdid, fEdidLen, t)) { haveTiming = true; fromEdid = true; }
            else if (fR && xifbPipeTiming(fR, fHz16, t)) { haveTiming = true; }
            if (haveTiming) {
                if (OSData *d = OSData::withBytes(t, sizeof t)) {
                    setProperty("NVRMTiming", d); d->release();
                    XIFBLOG("NVRMTiming (%s) %ux%u, pixel clock %u Hz, totals %ux%u, %u.%03u Hz",
                            fromEdid ? "EDID" : "PipeA",
                            t[2], t[6], t[1], t[5], t[9], t[10] / 1000, t[10] % 1000);
                }
            }
        }
        if (ok) {
            if (!fPmCall) fPmCall = thread_call_allocate(pmThunk, this);
            if (!fPmNotifier)
                fPmNotifier = addFramebufferNotificationWithOptions(
                    fbPmNotify, this, nullptr, kIOFBNotifyGroupID_ThirdParty, 0, kIOFBNotifyEvent_PowerOnOff);
            gXifbPmDriverState = getPowerState();
            XIFBLOG("pm: notifier %s, drv=%u, debug.xifb_pm_sleep=%d",
                    fPmNotifier ? "ok" : "FAILED", (unsigned)gXifbPmDriverState, gXifbPmSleep);
        }
        return ok;
    }
    void stop(IOService *provider) override {
        if (fPmNotifier) { fPmNotifier->remove(); fPmNotifier = nullptr; }
        if (fPmCall) { thread_call_cancel(fPmCall); thread_call_free(fPmCall); fPmCall = nullptr; }
        if (fMmio) xifbBlDetach(fMmio);
        IONDRVFramebuffer::stop(provider);
    }
    IODeviceMemory *findVRAM() override {
        IODeviceMemory *m = IONDRVFramebuffer::findVRAM();
        static unsigned n; if (++n <= 2) XIFBLOG("findVRAM %u: %s", n, m ? "found" : "none");
        return m;
    }
    // <vbl> Pipe A frame-counter VBL interrupt with adaptive period tracking (follows 60 Hz <-> 120 Hz at runtime).
    // Without VBL, IOFramebuffer falls back to its 30 Hz stand-in (IOFBWaitCursorPeriod = 33.3 ms) capping desktop FPS!
    IOFBInterruptProc fVblProc = nullptr; OSObject *fVblTarget = nullptr; void *fVblRef = nullptr;
    volatile bool fVblEnabled = false, fVblStop = false; thread_call_t fVblCall = nullptr;
    uint32_t fVblCount = 0; uint64_t fVblLastAbs = 0, fVblPeriodAbs = 0, fVblPollAbs = 0, fVblEarlyAbs = 0;
    uint64_t fVblFired = 0, fVblSynthetic = 0; int fVblToken = 0;
    static void vblThunk(thread_call_param_t me, thread_call_param_t) { ((XeGfxIntelFramebuffer *)me)->vblTick(); }
    void vblTick() {
        if (fVblStop) return;
        const uint64_t now = mach_absolute_time();
        const uint32_t c = rd(0x70040);
        bool fire = false;
        if (c != fVblCount) {
            const uint32_t d = c - fVblCount;
            if (fVblLastAbs && d >= 1 && d <= 4) {
                const uint64_t sample = (now - fVblLastAbs) / d;
                if (sample > fVblPeriodAbs / 3 && sample < fVblPeriodAbs * 3) {
                    uint64_t np = (3 * fVblPeriodAbs + sample) / 4, lo, hi;
                    nanoseconds_to_absolutetime(4000000, &lo); nanoseconds_to_absolutetime(40000000, &hi);
                    fVblPeriodAbs = np < lo ? lo : np > hi ? hi : np;
                }
            }
            fVblCount = c; fVblLastAbs = now; fire = true;
        }
        else if (now - fVblLastAbs > 2 * fVblPeriodAbs) { fVblLastAbs = now; fire = true; fVblSynthetic++; }
        if (fire && fVblEnabled && fVblProc) {
            fVblProc(fVblTarget, fVblRef);
            if (++fVblFired == 600) XIFBLOG("VBL: 600 refreshes delivered (%llu synthetic)", fVblSynthetic);
        }
        const uint64_t next = fVblLastAbs + fVblPeriodAbs - fVblEarlyAbs;
        thread_call_enter_delayed(fVblCall, next > now + fVblPollAbs ? next : now + fVblPollAbs);
    }
public:
    IOReturn registerForInterruptType(IOSelect type, IOFBInterruptProc proc, OSObject *target, void *ref, void **iref) override {
        int off = 0;
        if (type != kIOFBVBLInterruptType || !fR || !fHz16 || PE_parse_boot_argn("-xeintelfbnovbl", &off, sizeof off))
            return IONDRVFramebuffer::registerForInterruptType(type, proc, target, ref, iref);
        if (fVblProc) return kIOReturnBusy;
        if (!fVblCall) fVblCall = thread_call_allocate(vblThunk, this);
        if (!fVblCall) return IONDRVFramebuffer::registerForInterruptType(type, proc, target, ref, iref);
        const uint64_t periodNs = (65536ull * 1000000000ull) / fHz16;
        nanoseconds_to_absolutetime(periodNs, &fVblPeriodAbs);
        nanoseconds_to_absolutetime(250000, &fVblPollAbs);
        nanoseconds_to_absolutetime(1000000, &fVblEarlyAbs);
        fVblProc = proc; fVblTarget = target; fVblRef = ref; fVblEnabled = true; fVblStop = false;
        fVblCount = rd(0x70040); fVblLastAbs = mach_absolute_time();
        thread_call_enter_delayed(fVblCall, fVblLastAbs + fVblPollAbs);
        if (iref) *iref = &fVblToken;
        XIFBLOG("VBL: from pipe A's frame counter, %u.%02u Hz (period %llu us)", fHz16 >> 16, ((fHz16 & 0xffff) * 100) >> 16, periodNs / 1000);
        return kIOReturnSuccess;
    }
    IOReturn unregisterInterrupt(void *iref) override {
        if (iref != &fVblToken) return IONDRVFramebuffer::unregisterInterrupt(iref);
        fVblStop = true; fVblEnabled = false;
        if (fVblCall) thread_call_cancel(fVblCall);
        fVblProc = nullptr; fVblTarget = nullptr; fVblRef = nullptr;
        XIFBLOG("VBL: handler removed after %llu refreshes", fVblFired);
        return kIOReturnSuccess;
    }
    IOReturn setInterruptState(void *iref, UInt32 state) override {
        if (iref != &fVblToken) return IONDRVFramebuffer::setInterruptState(iref, state);
        fVblEnabled = state != kDisabledInterruptState;
        return kIOReturnSuccess;
    }
    bool hasDDCConnect(IOIndex ci) override { return fEdidLen ? true : IONDRVFramebuffer::hasDDCConnect(ci); }
    IOReturn getDDCBlock(IOIndex ci, UInt32 block, IOSelect type, IOOptionBits opt, UInt8 *data, IOByteCount *len) override {
        if (!fEdidLen) return IONDRVFramebuffer::getDDCBlock(ci, block, type, opt, data, len);
        if (!data || !len || block < 1 || (int)(block * 128) > fEdidLen) return kIOReturnUnsupported;
        IOByteCount n = *len < 128 ? *len : 128; bcopy(fEdid + (block - 1) * 128, data, n); *len = n;
        return kIOReturnSuccess;
    }
    IOReturn getAttributeForConnection(IOIndex ci, IOSelect attr, uintptr_t *value) override {
        if (fEdidLen && attr == kConnectionSupportsHLDDCSense) return kIOReturnSuccess;
        IOReturn r = IONDRVFramebuffer::getAttributeForConnection(ci, attr, value);
        // <brightness> report the panel as built-in so AppleBacklightDisplay drives it (needs SSDT-PNLF in the EFI)
        if (attr == kConnectionFlags && value && xifbBlState()) {
            if (r != kIOReturnSuccess) { *value = 0; r = kIOReturnSuccess; }
            *value |= kIOConnectionBuiltIn;
        }
        return r;
    }
    // <brightness> and a TFT panel, the other half of AppleBacklightDisplay's probe
    IOReturn getAppleSense(IOIndex ci, UInt32 *senseType, UInt32 *primary, UInt32 *extended, UInt32 *displayType) override {
        if (!xifbBlState()) return IONDRVFramebuffer::getAppleSense(ci, senseType, primary, extended, displayType);
        if (senseType) *senseType = 0;
        if (primary) *primary = 0;
        if (extended) *extended = 0;
        if (displayType) *displayType = kPanelTFTConnect;
        return kIOReturnSuccess;
    }
    // the panel's size and refresh, and ValidForHiRes so the 2x sizes reach Displays settings (I-059 on NVRMFB)
    IOReturn getInformationForDisplayMode(IODisplayModeID mode, IODisplayModeInformation *info) override {
        IOReturn r = IONDRVFramebuffer::getInformationForDisplayMode(mode, info);
        if (r != kIOReturnSuccess || !info) return r;
        if (fHz16) info->refreshRate = fHz16;
        if (fEdidLen && fEdid[21] && fEdid[22]) { info->imageWidth = fEdid[21] * 10; info->imageHeight = fEdid[22] * 10; }
        info->flags |= kDisplayModeValidForHiResFlag;
        return r;
    }
};

OSDefineMetaClassAndStructors(XeGfxIntelFramebuffer, IONDRVFramebuffer)

// <brightness> The brightness parameter of the built-in panel's IODisplay. Matches the PNLF device (APP0002), so
// IODisplay finds it under the "backlight" service; it serves only displays on XeGfxIntelFramebuffer.
class XeGfxBacklight : public IODisplayParameterHandler {
    OSDeclareDefaultStructors(XeGfxBacklight)
    IODisplay *fDisplay = nullptr;
public:
    IOService *probe(IOService *provider, SInt32 *score) override {
        // The PNLF (APP0002) device may probe before or after GFX0's framebuffer; only the boot-arg declines here.
        return xifbBlOff() ? nullptr : IODisplayParameterHandler::probe(provider, score);
    }
    bool start(IOService *provider) override {
        if (!IODisplayParameterHandler::start(provider)) return false;
        registerService();
        XIFBLOG("backlight: parameter handler on %s", provider->getName());
        return true;
    }
    bool setDisplay(IODisplay *display) override {
        IODisplayConnect *c = display ? display->getConnection() : nullptr;
        if (!c || !OSDynamicCast(XeGfxIntelFramebuffer, c->getFramebuffer())) return false;
        uint32_t current;
        int kind;
        if (!xifbBlState(&current, &kind)) return false;
        const int cur = (int)current;
        OSObject *old = display->copyProperty(gIODisplayParametersKey);
        OSDictionary *params = OSDynamicCast(OSDictionary, old) ? OSDictionary::withDictionary((OSDictionary *)old)
                                                                : OSDictionary::withCapacity(2);
        OSSafeReleaseNULL(old);
        if (!params) return false;
        IODisplay::addParameter(params, gIODisplayBrightnessKey, 0, XIFB_BL_MAX);
        IODisplay::setParameter(params, gIODisplayBrightnessKey, cur);
        // CoreBrightness drives the built-in panel through the linear keys, not "brightness"; samwu07 measured that
        // CoreBrightness keeps rewriting linear-brightness (65536) on every move, so the linear keys are left alone
        // and brightness / brightness-probe drive the panel. The sysctl debug.xegfx_backlight is the scripted path.
        const SInt32 lin = (SInt32)((int64_t)cur * XIFB_BL_LMAX / XIFB_BL_MAX);
        IODisplay::addParameter(params, gIODisplayLinearBrightnessKey, 0, XIFB_BL_LMAX);
        IODisplay::setParameter(params, gIODisplayLinearBrightnessKey, lin);
        IODisplay::addParameter(params, gIODisplayUsableLinearBrightnessKey, 0, XIFB_BL_LMAX);
        IODisplay::setParameter(params, gIODisplayUsableLinearBrightnessKey, lin);
        IODisplay::addParameter(params, gIODisplayBrightnessProbeKey, 0, XIFB_BL_MAX);
        IODisplay::setParameter(params, gIODisplayBrightnessProbeKey, cur);
        IODisplay::addParameter(params, gIODisplayLinearBrightnessProbeKey, 0, XIFB_BL_LMAX);
        IODisplay::setParameter(params, gIODisplayLinearBrightnessProbeKey, lin);
        display->setProperty(gIODisplayParametersKey, params);
        params->release();
        fDisplay = display;
        XIFBLOG("backlight: display %s brightness %d of %d (%s)", display->getName(), cur, XIFB_BL_MAX,
                 kind == 1 ? "DPCD luminance" : "PWM");
        return true;
    }
    bool doIntegerSet(OSDictionary *params, const OSSymbol *name, UInt32 value) override {
        if (!xifbBlState()) return false;
        if (name == gIODisplayBrightnessKey || name == gIODisplayBrightnessProbeKey) {
            uint32_t v = value > XIFB_BL_MAX ? XIFB_BL_MAX : value;
            static unsigned n; if (n++ < 20 || n % 200 == 0) XIFBLOG("backlight: %s = %u -> %u/%u [%u]",
                                                                      name->getCStringNoCopy(), (unsigned)value, v, XIFB_BL_MAX, n);
            return xifbBlSet(v);
        }
        if (name == gIODisplayLinearBrightnessKey || name == gIODisplayUsableLinearBrightnessKey
            || name == gIODisplayLinearBrightnessProbeKey) {
            static unsigned l; if (l++ < 6 || l % 1000 == 0) XIFBLOG("backlight: %s = %u kept, panel unchanged [%u]",
                                                                      name->getCStringNoCopy(), (unsigned)value, l);
            return true;
        }
        return false;
    }
    bool doDataSet(const OSSymbol *name, OSData *value) override { return false; }
    bool doUpdate() override { return true; }
};
OSDefineMetaClassAndStructors(XeGfxBacklight, IODisplayParameterHandler)
// </brightness>
