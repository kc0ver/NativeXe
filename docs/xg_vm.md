# VM shim design (xg_vm)

`shim/src/fbsd/xg_vm.c` gives drm-kmod, TTM, i915 GEM and LinuxKPI the FreeBSD VM they expect: `struct vm_page`, VM objects with radix tries of pages, a direct map, `pmap_qenter`, `pmap_mapdev_attr`, `kmem_alloc_contig` and the device pager. `shim/src/xnu/xg_vm.cpp` holds the IOKit half behind the C header `shim/include/xg_vm_xnu.h`. Nothing here has run yet.

## Pages

Consumers use FreeBSD's own `struct vm_page` (from `vm/vm_page.h`) and touch its fields directly through macros: `phys_addr`, `object`, `pindex`, `ref_count`, `busy_lock`, `flags`, `oflags`, `valid`, `dirty`, `md.pat_mode`. So the shim keeps real `struct vm_page` records and does not wrap them.

Every page the shim hands out belongs to a **run**: one IOKit allocation (an `IOBufferMemoryDescriptor`, physically contiguous, `kIOMemoryMapperNone`), or a registered fictitious range, with its `struct vm_page` array. Callers of `vm_page_alloc_noobj_contig` walk `m + i`, so the array has to follow physical order. Runs sit in a pctrie keyed by the physical address of their first page, and `PHYS_TO_VM_PAGE(pa)` is a less-or-equal lookup on it. A run is freed when its last page is freed.

Run kinds:

| kind | made by | CPU access |
|---|---|---|
| pages | `vm_page_alloc_noobj*`, object pages (`vm_page_grab*`) | DMAP (`PHYS_TO_DMAP`) |
| kmem | `kmem_alloc_contig` | the IOBMD's own kernel mapping, with the requested cache mode |
| fictitious | `vm_phys_fictitious_reg_range` (GTT aperture) | none; mapped on demand |

Physical limits: `low`, `high`, `alignment` and `boundary` are checked after the allocation. `high` and `alignment` become the IOBMD physical mask; a block that misses the other limits is released and the call fails.

Busy locking, wiring (`ref_count` with `VPRC_OBJREF`) and fake pages follow `vm_page.c`. There are no page queues and no page daemon: nothing is paged out, `vm_page_unwire` on the last wiring of an object page leaves it in its object, and the last reference frees it. `vm_page_reclaim_contig` reports ENOMEM and `vm_wait` sleeps one tick, so callers retry the way they do on FreeBSD.

The IOBMD per allocation is simple and costs a kernel map entry and an OSObject per page for single-page allocations. A chunked page pool (2 MB IOBMDs split into pages) is the planned change once GEM objects get large.

## Direct map

LinuxKPI's `page_address`, `kmap`, the scatterlist code and `memremap` reach RAM through `PHYS_TO_DMAP`. XNU gives kexts no direct map of RAM, so the shim's `machine/vmparam.h` turns the DMAP macros into lookups: `PHYS_TO_DMAP(pa)` returns the kernel address of the IOKit allocation backing the shim's page run, or, for a page the shim did not allocate, a one-page IOKit mapping made on first use and kept; `DMAP_TO_PHYS` goes through `pmap_kextract`, which finds both kinds in the kernel-address trie; `VIRT_IN_DMAP` is true for exactly those addresses. `kva_layout.dmap_low/high` are 0. Only public IOKit calls are used. `linux_free_kmem` sends page addresses to `kmem_free` (they lie in the kernel map range on XNU), which frees them as pages.

`kva_layout` is read by consumers before they call into the shim, so it must be set first. A kext constructor in `xg_vm.c` runs `xg_vm_init()`, and the kext start should call it as well (it is idempotent).

A page run's kernel mapping is write-back. `pmap_page_set_memattr` records the attribute in `md.pat_mode`, which later mappings use, and writes the page's lines back when it moves to WC or UC, as FreeBSD does when it changes the DMAP. Writes through `kmap` of a WC page still go through the write-back alias. That matches FreeBSD only up to the cache flushes drm does anyway; if it shows up as corruption, `kmap` needs a WC mapping per page.

## Kernel VA

- `kmem_alloc_contig` / `kmem_free`: a kmem run, returned through the IOBMD's kernel address.
- `pmap_mapdev_attr` / `pmap_unmapdev`: `IOMemoryDescriptor::withAddressRanges` over the physical range plus `createMappingInTask(kernel_task, kIOMapAnywhere | cache)`.
- `kva_alloc` reserves VA by mapping a pageable `IOBufferMemoryDescriptor` (`IOGuardPageMemoryDescriptor` is not in the kext KPI sets). `pmap_qenter(va, pages, n)` maps each group of pages with the same `pat_mode` over it with `kIOMapOverwrite`, which replaces the reservation's entries in place (fixed address, `vmf_overwrite` in `IOMemoryDescriptor::memoryReferenceMap`). `pmap_qremove` overwrites the range with a fresh mapping of the reservation's own backing (`kIOMapUnique`). `kva_free` releases the reservation, which unmaps the whole range. Overwrite mappings do not unmap when released (`doUnmap` skips them), so their IOKit objects can be dropped once their range is overwritten. Unlike FreeBSD, an empty slot reads as a zero page instead of faulting, so a stray access through a removed mapping is not caught. This path may block and must not run under a spin mutex.
- `pmap_kextract`: DMAP arithmetic, then the shim's own ranges (a pctrie keyed by kernel address), then IOKit (`withAddressRange` + `prepare` + `getPhysicalSegment`), which may block.

Unverified on hardware: overwrite mappings in `kernel_map` on Tahoe, and IOKit physical descriptors over managed RAM pages. Both are the first things to test at X3.

## Objects

`vm_pager_allocate` makes swap (shmem), phys and SG objects. Swap objects have no backing store, so a missing page is zero filled (`vm_page_grab_valid`). `cdev_pager_allocate` / `cdev_pager_lookup` keep device objects in a list by handle, under an sx lock that also covers the constructor and the final release, so a lookup never revives an object at refcount zero. `vm_object_deallocate` runs the pager destructor and frees the pages; wired pages lose the object reference and are freed by their last unwire. Object page tries are FreeBSD's `vm_radix`, and the pctrie code is FreeBSD's `kern/subr_pctrie.c` compiled in place (only its SMR lock-free lookups are cut out; nothing in the GPU stack uses them).

## User memory (X5 / M4)

User GEM mappings and userptr holds are active and verified on `8086:7D51` (macOS 26.7.3):

1. **Managed RAM GEM mmap (`xg_vm_x_map_user_descs`)**: Do **not** map managed RAM allocated by `IOBufferMemoryDescriptor` via `kIOMemoryTypePhysical64` (which uses XNU's `device_pager` without retaining the backing `vm_object`, leaving stale `pv_head_table` entries that panic in `_pmap_recycle_page`). Instead, `xg_vm_x_alloc` allocates with `kIOMemoryKernelUserShared`, `xg_vm_backing_of_pa` resolves each page's backing `IOBufferMemoryDescriptor`, and `xg_vm_x_map_user_descs` builds `IOSubMemoryDescriptor::withSubRange` + `IOMultiMemoryDescriptor::withDescriptors(..., asReference=false)` mapped with `createMappingInTask(current_task(), kIOMapAnywhere | cache)` over the real `vm_object`.
2. **Mapping lifetime & fd close draining**: Each `xg_vm_xmap` records `map_task`; `xg_map_munmap` verifies task ownership (`xg_vm_x_map_same_task`), and `xg_vm_x_release` explicitly calls `xm->map->unmap()` before `release()`. `xg_fd_dev_close` transitions the clone instance to `XI_CLOSING` and drains all active `xi_busy` ioctl callers before tearing down maps and calling `fdrop`.
3. **User page holds (`GEM_USERPTR`)**: `xg_vm_x_hold_user` pins user memory with `IOMemoryDescriptor::withAddressRange(addr, len, dir, current_task())` + `prepare()`. `XG_RUN_USER` tracks all overlapping holds in a per-run `holds` list (supporting cross-process / multi-fd `IOSurface` sharing). Because XNU has no `mmu_notifier`, `xg_gem_close()` waits for GPU completion on userptr BOs and synchronously calls `i915_gem_flush_free_objects()`, and `xg_fd_map_post_close` flushes pending frees synchronously on fd close / process exit before `exit1()` tears down `vm_map`.

## Known limits

- A thread sleeping on the busy lock of a page that gets freed wakes up on freed memory if its run is destroyed at the same time. FreeBSD avoids this with a permanent page array; here it relies on callers holding a reference, as FreeBSD's comments already require.
- `pmap_invalidate_cache` runs `wbinvd` on the current CPU only (`mp_rendezvous` is not in the SDK). drm reaches it only on CPUs without clflush.
- `copyin_nofault` / `copyout_nofault` copy with XNU's faulting copyin unless the thread is in a critical section, where they return EFAULT.
- `uma_zcache_create` is not implemented: cache zones need `uma_zalloc` to call the import function, which `xg_mem.c` zones do not do. Only LinuxKPI's `dma_pool` uses it.
- `vm_free_count` reports half of RAM minus what the shim holds; XNU's free count is not in the KPI.
