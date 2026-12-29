/* SPDX-License-Identifier: BSD-2-Clause */
#ifndef _FB_IF_H_
#define _FB_IF_H_
extern struct kobjop_desc fb_getinfo_desc;
typedef struct fb_info * fb_getinfo_t(device_t dev);
#endif
