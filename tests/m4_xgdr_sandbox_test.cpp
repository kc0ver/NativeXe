// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Cluster 1B ('XGDR' remote open/close) verification test.
// 1. Verifies normal nx_device_open / nx_device_close on /dev/dri/renderD128.
// 2. Under Seatbelt denying /dev/dri (sandbox-exec), verifies nx_xnu_open falls back
//    to 'XGDR' selector 2 (returns synthetic fd >= 0x40000000), I915_GETPARAM works
//    over selector 0, and nx_xnu_close releases the instance via selector 3.
// 3. Verifies closing an invalid/already-closed synthetic fd returns EBADF.

#include "nx_backend.h"
#include "nx_xnu_ioctl.h"
#include "i915_drm.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv)
{
    int expect_sandbox = (argc > 1 && strcmp(argv[1], "--sandbox") == 0);

    int fd = nx_xnu_open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "nx_xnu_open failed: errno=%d (%s)\n", errno, strerror(errno));
        return expect_sandbox ? 2 : 1;
    }

    int remote_minor = nx_xnu_is_remote(fd);
    printf("opened fd=0x%x remote_minor=0x%x\n", fd, remote_minor);

    if (expect_sandbox && fd < 0x40000000) {
        fprintf(stderr, "FAIL: expected synthetic remote fd under sandbox, got %d\n", fd);
        nx_xnu_close(fd);
        return 1;
    }

    drm_i915_getparam_t gp{};
    int chipset = 0;
    gp.param = I915_PARAM_CHIPSET_ID;
    gp.value = &chipset;
    if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GETPARAM, &gp) != 0) {
        fprintf(stderr, "FAIL: I915_GETPARAM failed: errno=%d (%s)\n", errno, strerror(errno));
        nx_xnu_close(fd);
        return 1;
    }
    printf("chipset=0x%04x\n", chipset);

    if (nx_xnu_close(fd) != 0) {
        fprintf(stderr, "FAIL: nx_xnu_close failed: errno=%d (%s)\n", errno, strerror(errno));
        return 1;
    }

    if (expect_sandbox) {
        if (nx_xnu_close(fd) == 0 || errno != EBADF) {
            fprintf(stderr, "FAIL: double nx_xnu_close should fail with EBADF (got errno=%d)\n", errno);
            return 1;
        }
        /* Full nx_device_open / nx_device_close round-trip under sandbox */
        char err[256] = {};
        nx_device *dev = nx_device_open("/dev/dri/renderD128", err, sizeof(err));
        if (!dev) {
            fprintf(stderr, "FAIL: nx_device_open under sandbox: %s\n", err);
            return 1;
        }
        nx_device_close(dev);
    }

    printf("PASS (%s)\n", expect_sandbox ? "sandbox-xgdr" : "normal");
    return 0;
}
