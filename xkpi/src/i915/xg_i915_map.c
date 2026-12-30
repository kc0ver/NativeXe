// SPDX-License-Identifier: MIT
/*
 * XeGfx: mmap of GEM objects for a kext. XNU does not let a kext implement mmap(2) on a device node, so userspace
 * maps through two ioctls on the DRM node instead, with the layout and numbers of NullMoth's Darwin libdrm patch
 * (userland/patches/libdrm-macos.patch), which then works unchanged. The lookup follows i915_gem_mmap(); the
 * object's pages stay pinned for as long as the mapping lives, because nothing here can revoke a mapping.
 * <wtl> project: xegfx | author: watchthelight </wtl>
 */
#include <linux/list.h>
#include <linux/pci.h>
#include <linux/mutex.h>
#include <linux/scatterlist.h>
#include <linux/slab.h>

#include <drm/drm_file.h>
#include <drm/drm_gem.h>
#include <drm/drm_vma_manager.h>

#include "drm_internal.h"

#include "i915_drv.h"
#include "gem/i915_gem_mman.h"
#include "gem/i915_gem_object.h"

#include "xg_drm_sync.h"
#include "xg_i915.h"
#include "xg_vm_xnu.h"

struct xg_drm_mmap {
	u64	offset;	/* the fake offset from DRM_IOCTL_I915_GEM_MMAP_OFFSET */
	u64	size;
	u32	prot;
	u32	flags;
	u64	addr;	/* out */
};

struct xg_drm_munmap {
	u64	addr;
	u64	size;
};

#define XG_DRM_IOCTL_MMAP	_IOWR('N', 0x40, struct xg_drm_mmap)
#define XG_DRM_IOCTL_MUNMAP	_IOW('N', 0x41, struct xg_drm_munmap)
#define XG_DRM_IOCTL_GEM_FLINK	_IOWR('N', 0x44, struct drm_gem_flink)
#define XG_DRM_IOCTL_GEM_OPEN	_IOWR('N', 0x45, struct drm_gem_open)
#define XG_PROT_WRITE		0x2	/* PROT_WRITE on Darwin and FreeBSD */

struct xg_map {
	struct list_head		link;
	void				*key;
	u64				addr, size;
	xg_vm_xmem_t			xm;
	struct drm_i915_gem_object	*obj;
};

static LIST_HEAD(xg_maps);
static DEFINE_MUTEX(xg_maps_lock);

extern int (*xg_fd_map_ioctl)(void *lfile, void *key, unsigned long cmd, void *data);
extern void (*xg_fd_map_close)(void *key);
extern void (*xg_fd_map_post_close)(void);

static void
xg_map_free(struct xg_map *m)
{
	xg_vm_x_release(m->xm);
	i915_gem_object_unpin_pages(m->obj);
	i915_gem_object_put(m->obj);
	kfree(m);
}

/*
 * Backing IOBufferMemoryDescriptor segments for [skip, skip + size) of the object's pages,
 * coalescing adjacent slices that belong to the same underlying run/IOBMD.
 * Never falls back to kIOMemoryTypePhysical64 (device_pager) for managed RAM.
 */
static int
xg_map_descs(struct sg_table *sgt, u64 skip, u64 size, struct xg_vm_xseg **segsp, unsigned int *np)
{
	struct scatterlist *sg;
	struct xg_vm_xseg *segs;
	unsigned int i, n = 0;
	unsigned int max_segs;

	max_segs = (unsigned int)(size >> PAGE_SHIFT);
	if (max_segs == 0)
		return -EINVAL;
	segs = kvcalloc(max_segs, sizeof(*segs), GFP_KERNEL);
	if (segs == NULL)
		return -ENOMEM;

	for_each_sg(sgt->sgl, sg, sgt->orig_nents, i) {
		u64 p, l = sg->length;

		if (sg_page(sg) == NULL) {
			kvfree(segs);
			return -ENODEV;	/* stolen memory has no backing IOBMD pages */
		}
		p = page_to_phys(sg_page(sg)) + sg->offset;
		if (skip >= l) {
			skip -= l;
			continue;
		}
		p += skip;
		l -= skip;
		skip = 0;
		l = min(l, size);

		while (l > 0) {
			xg_vm_xmem_t bxm = NULL;
			unsigned long long boff = 0, rlen = 0, chunk;
			int err = xg_vm_backing_of_pa(p, &bxm, &boff, &rlen);
			if (err != 0 || bxm == NULL || boff >= rlen) {
				kvfree(segs);
				return -ENODEV;
			}
			chunk = min_t(unsigned long long, l, rlen - boff);
			if (n > 0 && segs[n - 1].xm == bxm && segs[n - 1].off + segs[n - 1].len == boff) {
				segs[n - 1].len += chunk;
			} else {
				if (n >= max_segs) {
					kvfree(segs);
					return -ENOMEM;
				}
				segs[n].xm = bxm;
				segs[n].off = boff;
				segs[n].len = chunk;
				n++;
			}
			p += chunk;
			l -= chunk;
			size -= chunk;
		}
		if (size == 0)
			break;
	}
	if (size != 0 || n == 0) {
		kvfree(segs);
		return -EINVAL;
	}
	*segsp = segs;
	*np = n;
	return 0;
}

static int
xg_map_mmap(struct file *filp, void *key, struct xg_drm_mmap *a)
{
	struct drm_file *priv = filp->private_data;
	struct drm_device *dev = priv->minor->dev;
	struct drm_vma_offset_node *node;
	struct drm_i915_gem_object *obj = NULL, *refused = NULL;
	struct i915_mmap_offset *mmo = NULL;
	struct xg_map *m;
	struct xg_vm_xseg *segs;
	unsigned int n;
	u64 skip;
	int cache, err;

	if (a->size == 0 || (a->offset | a->size) & ~PAGE_MASK)
		return -EINVAL;
	/*
	 * Lookup lock first, then RCU: the shim's rwlock_t sleeps when contended and an RCU reader here cannot sleep
	 * (N-286 panicked in exactly this spot). i915 takes them the other way round, which is fine where rwlock_t spins.
	 */
	drm_vma_offset_lock_lookup(dev->vma_offset_manager);
	rcu_read_lock();
	node = drm_vma_offset_lookup_locked(dev->vma_offset_manager, a->offset >> PAGE_SHIFT,
	    a->size >> PAGE_SHIFT);
	if (node && !node->driver_private) {
		mmo = container_of(node, struct i915_mmap_offset, vma_node);
		obj = i915_gem_object_get_rcu(mmo->obj);
	}
	rcu_read_unlock();
	/* the permission check takes the node's rwlock, which can sleep: not under RCU. The lookup lock keeps node alive */
	if (obj != NULL && !drm_vma_node_is_allowed(node, priv)) {
		refused = obj;	/* dropped after the unlock: the last put may free inline and take the lookup lock */
		obj = NULL;
	}
	drm_vma_offset_unlock_lookup(dev->vma_offset_manager);
	if (refused != NULL)
		i915_gem_object_put(refused);
	if (obj == NULL)
		return node ? -EACCES : -EINVAL;

	switch (mmo->mmap_type) {
	case I915_MMAP_TYPE_WB:
	case I915_MMAP_TYPE_FIXED:	/* system memory only on these parts, where FIXED means WB */
		cache = XG_VM_CACHE_WB;
		break;
	case I915_MMAP_TYPE_WC:
		cache = XG_VM_CACHE_WC;
		break;
	case I915_MMAP_TYPE_UC:
		cache = XG_VM_CACHE_UC;
		break;
	default:
		/* the GTT type needs fault-time fencing through the aperture */
		err = -ENODEV;
		goto put;
	}
	if (i915_gem_object_is_readonly(obj) && (a->prot & XG_PROT_WRITE)) {
		err = -EINVAL;
		goto put;
	}
	skip = (a->offset >> PAGE_SHIFT) - drm_vma_node_start(node);
	skip <<= PAGE_SHIFT;
	if (skip + a->size > obj->base.size) {
		err = -EINVAL;
		goto put;
	}
	if ((err = i915_gem_object_pin_pages_unlocked(obj)) != 0)
		goto put;
	if ((err = xg_map_descs(obj->mm.pages, skip, a->size, &segs, &n)) != 0)
		goto unpin;
	m = kzalloc(sizeof(*m), GFP_KERNEL);
	if (m == NULL) {
		err = -ENOMEM;
		goto descs;
	}
	m->xm = xg_vm_x_map_user_descs(segs, n, cache, (a->prot & XG_PROT_WRITE) != 0, &m->addr);
	if (m->xm == NULL) {
		kfree(m);
		err = -ENOMEM;
		goto descs;
	}
	kvfree(segs);
	m->key = key;
	m->size = a->size;
	m->obj = obj;	/* keeps the reference and the page pin */
	mutex_lock(&xg_maps_lock);
	list_add(&m->link, &xg_maps);
	mutex_unlock(&xg_maps_lock);
	a->addr = m->addr;
	return 0;
descs:
	kvfree(segs);
unpin:
	i915_gem_object_unpin_pages(obj);
put:
	i915_gem_object_put(obj);
	return err;
}

static int
xg_map_munmap(void *key, struct xg_drm_munmap *a)
{
	struct xg_map *m, *found = NULL;

	mutex_lock(&xg_maps_lock);
	list_for_each_entry(m, &xg_maps, link)
		if (m->key == key && m->addr == a->addr && m->size == a->size && xg_vm_x_map_same_task(m->xm)) {
			list_del(&m->link);
			found = m;
			break;
		}
	mutex_unlock(&xg_maps_lock);
	if (found == NULL)
		return -EINVAL;
	xg_map_free(found);
	return 0;
}

/* the PCI identity libdrm reads on the BSDs and Darwin to enumerate devices (drmParsePciBusInfo) */
static int
xg_pciinfo(struct file *filp, struct drm_pciinfo *pi)
{
	struct drm_file *priv = filp->private_data;
	struct pci_dev *pdev = to_pci_dev(priv->minor->dev->dev);

	pi->domain = pci_domain_nr(pdev->bus);
	pi->bus = pdev->bus->number;
	pi->dev = PCI_SLOT(pdev->devfn);
	pi->func = PCI_FUNC(pdev->devfn);
	pi->vendor_id = pdev->vendor;
	pi->device_id = pdev->device;
	pi->subvendor_id = pdev->subsystem_vendor;
	pi->subdevice_id = pdev->subsystem_device;
	pi->revision_id = pdev->revision;
	return 0;
}

/*
 * Synchronous userptr flush on GEM_CLOSE: XNU has no mmu_notifier, so leaving userptr
 * objects on i915->mm.free_work lets userspace unmap/destroy an IOSurface before the
 * kernel workqueue calls md->complete() (UPL commit). Wait for active GPU work and
 * flush free_list synchronously on the closing thread.
 */
static int
xg_gem_close(struct file *filp, struct drm_gem_close *args)
{
	struct drm_file *priv = filp->private_data;
	struct drm_device *dev = priv->minor->dev;
	struct drm_i915_gem_object *obj;
	bool is_userptr = false;
	int err;

	obj = i915_gem_object_lookup(priv, args->handle);
	if (obj != NULL) {
		is_userptr = i915_gem_object_is_userptr(obj);
		if (is_userptr)
			(void)i915_gem_object_wait(obj, I915_WAIT_ALL, msecs_to_jiffies(5000));
		i915_gem_object_put(obj);
	}
	err = drm_gem_close_ioctl(dev, args, priv);
	if (err == 0 && is_userptr)
		i915_gem_flush_free_objects(to_i915(dev));
	return err;
}

static void
xg_map_post_close(void)
{
	struct pci_dev *pdev = NULL;
	struct drm_i915_private *i915 = NULL;

	while ((pdev = lkpi_pci_get_device(PCI_VENDOR_ID_INTEL, PCI_ANY_ID, pdev)) != NULL) {
		if (pdev_to_i915(pdev) != NULL) {
			i915 = pdev_to_i915(pdev);
			break;
		}
	}
	if (i915 != NULL) {
		i915_gem_flush_free_objects(i915);
		pci_dev_put(pdev);
	}
}

static int
xg_map_ioctl(void *lfile, void *key, unsigned long cmd, void *data)
{
	int err;

	if (cmd == XG_DRM_IOCTL_MMAP)
		err = xg_map_mmap(lfile, key, data);
	else if (cmd == XG_DRM_IOCTL_MUNMAP)
		err = xg_map_munmap(key, data);
	else if (cmd == DRM_IOCTL_GET_PCIINFO)
		err = xg_pciinfo(lfile, data);
	else if (cmd == DRM_IOCTL_GEM_CLOSE)
		err = xg_gem_close(lfile, data);
	else if (cmd == XG_DRM_IOCTL_BO_EXPORT_FENCE || cmd == XG_DRM_IOCTL_BO_IMPORT_FENCE)
		err = xg_drm_bo_fence(((struct file *)lfile)->private_data, cmd == XG_DRM_IOCTL_BO_EXPORT_FENCE, data);
	else if (cmd == XG_DRM_IOCTL_GEM_FLINK) {
		struct drm_file *priv = ((struct file *)lfile)->private_data;
		err = drm_gem_flink_ioctl(priv->minor->dev, data, priv);
	} else if (cmd == XG_DRM_IOCTL_GEM_OPEN) {
		struct drm_file *priv = ((struct file *)lfile)->private_data;
		err = drm_gem_open_ioctl(priv->minor->dev, data, priv);
	} else
		return ENOTTY;	/* not ours: the drm ioctl path gets it */
	return -err;		/* the shim speaks FreeBSD errno */
}

static void
xg_map_close(void *key)
{
	struct xg_map *m, *t;
	LIST_HEAD(dead);

	mutex_lock(&xg_maps_lock);
	list_for_each_entry_safe(m, t, &xg_maps, link)
		if (m->key == key)
			list_move(&m->link, &dead);
	mutex_unlock(&xg_maps_lock);
	list_for_each_entry_safe(m, t, &dead, link)
		xg_map_free(m);
}

void
xg_i915_map_init(void)
{
	xg_fd_map_close = xg_map_close;
	xg_fd_map_post_close = xg_map_post_close;
	xg_fd_map_ioctl = xg_map_ioctl;
}
