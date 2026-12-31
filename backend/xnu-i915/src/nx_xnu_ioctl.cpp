// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — XNU i915-on-XNU 用户态 ioctl 薄层（见 nx_xnu_ioctl.h）。

#include "nx_xnu_ioctl.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <IOKit/IOKitLib.h>

#define NX_FD_INST_FLAG 0x800000u
#define NX_XGDR_USER_CLIENT_TYPE 0x58474452u   /* 'XGDR' */
#define NX_SYNTH_FD_BASE 0x40000000
#define NX_SYNTH_FD_MAX  64

static io_connect_t nx_conn;
static pthread_once_t nx_conn_once = PTHREAD_ONCE_INIT;

static pthread_mutex_t g_remote_lock = PTHREAD_MUTEX_INITIALIZER;
struct nx_remote_fd_entry {
    int fd;
    int minor;
};
static struct nx_remote_fd_entry g_remote_fds[64];
static size_t g_remote_fd_count;

/* 合成远端 fd（无 POSIX fd，仅通过 'XGDR' selector 2/3 管理内核实例）。 */
static int g_synth_minors[NX_SYNTH_FD_MAX];
static int g_synth_inited;

static void nx_conn_open(void)
{
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                   IOServiceMatching("NMXAccel"));
    if (svc) {
        if (IOServiceOpen(svc, mach_task_self(), NX_XGDR_USER_CLIENT_TYPE, &nx_conn) != KERN_SUCCESS)
            nx_conn = 0;
        IOObjectRelease(svc);
    }
}

static int nx_xnu_clone_minor(int fd)
{
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISCHR(st.st_mode))
        return -1;
    if ((st.st_rdev & NX_FD_INST_FLAG) == 0)
        return -1;
    return (int)(st.st_rdev & 0xffffff);
}

static int nx_lookup_forced_remote(int fd)
{
    if (__atomic_load_n(&g_remote_fd_count, __ATOMIC_RELAXED) == 0)
        return -1;
    int found = -1;
    int cur_minor = nx_xnu_clone_minor(fd);
    pthread_mutex_lock(&g_remote_lock);
    for (size_t i = 0; i < g_remote_fd_count; i++) {
        if (g_remote_fds[i].fd == fd) {
            if (cur_minor >= 0 && g_remote_fds[i].minor == cur_minor) {
                found = cur_minor;
            } else {
                g_remote_fds[i] = g_remote_fds[g_remote_fd_count - 1];
                __atomic_store_n(&g_remote_fd_count, g_remote_fd_count - 1, __ATOMIC_RELEASE);
            }
            break;
        }
    }
    pthread_mutex_unlock(&g_remote_lock);
    return found;
}

static void nx_remember_forced_remote(int fd, int minor)
{
    if (minor < 0)
        return;
    pthread_mutex_lock(&g_remote_lock);
    for (size_t i = 0; i < g_remote_fd_count; i++) {
        if (g_remote_fds[i].fd == fd) {
            g_remote_fds[i].minor = minor;
            pthread_mutex_unlock(&g_remote_lock);
            return;
        }
    }
    if (g_remote_fd_count < sizeof(g_remote_fds) / sizeof(g_remote_fds[0])) {
        g_remote_fds[g_remote_fd_count].fd = fd;
        g_remote_fds[g_remote_fd_count].minor = minor;
        __atomic_store_n(&g_remote_fd_count, g_remote_fd_count + 1, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&g_remote_lock);
}

static void nx_synth_init_locked(void)
{
    if (g_synth_inited)
        return;
    for (int i = 0; i < NX_SYNTH_FD_MAX; i++)
        g_synth_minors[i] = -1;
    g_synth_inited = 1;
}

static int nx_synth_lookup(int fd)
{
    if (fd < NX_SYNTH_FD_BASE || fd >= NX_SYNTH_FD_BASE + NX_SYNTH_FD_MAX)
        return -1;
    int minor = -1;
    pthread_mutex_lock(&g_remote_lock);
    nx_synth_init_locked();
    minor = g_synth_minors[fd - NX_SYNTH_FD_BASE];
    pthread_mutex_unlock(&g_remote_lock);
    return minor;
}

static int nx_synth_alloc(int minor)
{
    int slot = -1;
    pthread_mutex_lock(&g_remote_lock);
    nx_synth_init_locked();
    for (int i = 0; i < NX_SYNTH_FD_MAX; i++) {
        if (g_synth_minors[i] < 0) {
            g_synth_minors[i] = minor;
            slot = i;
            break;
        }
    }
    pthread_mutex_unlock(&g_remote_lock);
    return slot >= 0 ? (NX_SYNTH_FD_BASE + slot) : -1;
}

static int nx_synth_take(int fd)
{
    if (fd < NX_SYNTH_FD_BASE || fd >= NX_SYNTH_FD_BASE + NX_SYNTH_FD_MAX)
        return -1;
    int minor = -1;
    pthread_mutex_lock(&g_remote_lock);
    nx_synth_init_locked();
    minor = g_synth_minors[fd - NX_SYNTH_FD_BASE];
    g_synth_minors[fd - NX_SYNTH_FD_BASE] = -1;
    pthread_mutex_unlock(&g_remote_lock);
    return minor;
}

static void nx_forget_forced_remote(int fd)
{
    if (__atomic_load_n(&g_remote_fd_count, __ATOMIC_RELAXED) == 0)
        return;
    pthread_mutex_lock(&g_remote_lock);
    for (size_t i = 0; i < g_remote_fd_count; i++) {
        if (g_remote_fds[i].fd == fd) {
            g_remote_fds[i] = g_remote_fds[g_remote_fd_count - 1];
            __atomic_store_n(&g_remote_fd_count, g_remote_fd_count - 1, __ATOMIC_RELEASE);
            break;
        }
    }
    pthread_mutex_unlock(&g_remote_lock);
}

static int nx_parse_render_num(const char *path, unsigned int *num_out)
{
    if (!path || !num_out)
        return -1;
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    if (strncmp(base, "renderD", 7) != 0 || base[7] == '\0')
        return -1;
    char *end = NULL;
    unsigned long v = strtoul(base + 7, &end, 10);
    if (!end || *end != '\0' || v < 128ul || v > 191ul)
        return -1;
    *num_out = (unsigned int)v;
    return 0;
}

static int nx_remote_open(unsigned int render_num, int *minor_out)
{
    pthread_once(&nx_conn_once, nx_conn_open);
    if (!nx_conn) {
        errno = ENOTTY;
        return -1;
    }
    uint64_t in[1] = { (uint64_t)render_num };
    uint64_t out[2] = { 0, 0 };
    uint32_t n = 2;
    kern_return_t kr = IOConnectCallScalarMethod(nx_conn, 2, in, 1, out, &n);
    if (kr != KERN_SUCCESS || n < 2) {
        errno = ENOTSUP;
        return -1;
    }
    if (out[0] != 0) {
        errno = (int)out[0];
        return -1;
    }
    if ((out[1] & NX_FD_INST_FLAG) == 0) {
        errno = EIO;
        return -1;
    }
    *minor_out = (int)(out[1] & 0xffffffu);
    return 0;
}

static int nx_remote_close(int minor)
{
    pthread_once(&nx_conn_once, nx_conn_open);
    if (!nx_conn) {
        errno = ENOTTY;
        return -1;
    }
    uint64_t in[1] = { (uint64_t)(uint32_t)minor };
    uint64_t out = 0;
    uint32_t n = 1;
    kern_return_t kr = IOConnectCallScalarMethod(nx_conn, 3, in, 1, &out, &n);
    if (kr != KERN_SUCCESS || n < 1) {
        errno = EIO;
        return -1;
    }
    if (out != 0) {
        errno = (int)out;
        return -1;
    }
    return 0;
}

extern "C" int nx_xnu_is_remote(int fd)
{
    if (fd >= NX_SYNTH_FD_BASE)
        return nx_synth_lookup(fd);
    int fl = fcntl(fd, F_GETFL);
    if (fl == -1 || (fl & O_ACCMODE) != O_RDONLY)
        return -1;
    return nx_xnu_clone_minor(fd);
}

static int nx_remote_ioctl(int minor, unsigned long request, void *arg)
{
    uint64_t in[3] = { (uint64_t)minor, (uint64_t)request, (uint64_t)(uintptr_t)arg };
    uint64_t out = 0;
    uint32_t n = 1;

    pthread_once(&nx_conn_once, nx_conn_open);
    if (!nx_conn) {
        errno = ENOTTY;
        return -1;
    }
    do {
        if (IOConnectCallScalarMethod(nx_conn, 0, in, 3, &out, &n) != KERN_SUCCESS) {
            errno = EIO;
            return -1;
        }
    } while (out == EINTR || out == EAGAIN);
    if (out != 0) {
        errno = (int)out;
        return -1;
    }
    return 0;
}

extern "C" int nx_xnu_open(const char *path, int flags)
{
    int fd = open(path, flags);
    if (fd < 0 && (errno == EPERM || errno == EACCES) && (flags & O_ACCMODE) == O_RDWR) {
        int rflags = (flags & ~O_ACCMODE) | O_RDONLY;
        fd = open(path, rflags);
    }
    if (fd < 0 && (errno == EPERM || errno == EACCES)) {
        int orig_errno = errno;
        unsigned int render_num = 0;
        int minor = -1;
        if (nx_parse_render_num(path, &render_num) == 0 &&
            nx_remote_open(render_num, &minor) == 0) {
            int sfd = nx_synth_alloc(minor);
            if (sfd >= 0)
                return sfd;
            (void)nx_remote_close(minor);
            errno = EMFILE;
            return -1;
        }
        errno = orig_errno;
    }
    return fd;
}

extern "C" int nx_xnu_close(int fd)
{
    if (fd >= NX_SYNTH_FD_BASE) {
        int minor = nx_synth_take(fd);
        if (minor < 0) {
            errno = EBADF;
            return -1;
        }
        return nx_remote_close(minor);
    }
    nx_forget_forced_remote(fd);
    return close(fd);
}

extern "C" int nx_xnu_ioctl(int fd, unsigned long request, void *arg)
{
    if (fd >= NX_SYNTH_FD_BASE) {
        int sminor = nx_synth_lookup(fd);
        if (sminor < 0) {
            errno = EBADF;
            return -1;
        }
        return nx_remote_ioctl(sminor, request, arg);
    }

    int ret, minor = nx_xnu_is_remote(fd);
    if (minor >= 0)
        return nx_remote_ioctl(minor, request, arg);

    minor = nx_lookup_forced_remote(fd);
    if (minor >= 0)
        return nx_remote_ioctl(minor, request, arg);

    do {
        ret = ioctl(fd, request, arg);
    } while (ret == -1 && (errno == EINTR || errno == EAGAIN));

    /* Seatbelt may allow open(O_RDWR) on /dev/dri/renderD128 while denying
     * file-ioctl (e.g. NotificationCenter). Fall back to 'XGDR' on the same
     * clone minor and remember this fd so subsequent ioctls skip ioctl(2). */
    if (ret == -1 && (errno == EPERM || errno == EACCES)) {
        int orig_errno = errno;
        int cminor = nx_xnu_clone_minor(fd);
        if (cminor >= 0) {
            int rret = nx_remote_ioctl(cminor, request, arg);
            int rerrno = errno;
            if (rret == 0 || (rerrno != ENOTTY && rerrno != EBADF && rerrno != EIO)) {
                nx_remember_forced_remote(fd, cminor);
                errno = rerrno;
                return rret;
            }
        }
        errno = orig_errno;
    }
    return ret;
}

extern "C" int nx_xnu_ws_surface_mark(uint32_t surface_id, int pending)
{
    pthread_once(&nx_conn_once, nx_conn_open);
    if (!nx_conn)
        return -ENOTSUP;
    uint64_t in[2] = { (uint64_t)surface_id, pending ? 1ull : 0ull };
    kern_return_t kr = IOConnectCallScalarMethod(nx_conn, 1, in, 2, NULL, NULL);
    return kr == KERN_SUCCESS ? 0 : -ENOTSUP;
}
