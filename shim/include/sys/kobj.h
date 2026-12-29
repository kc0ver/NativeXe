/* SPDX-License-Identifier: BSD-2-Clause */
#include_next <sys/kobj.h>
#undef KOBJOPLOOKUP
#define KOBJOPLOOKUP(OPS, OP) do { \
	kobjop_desc_t _desc = &OP##_##desc; \
	kobj_method_t **_cep = &(OPS)->cache[_desc->id & (KOBJ_CACHE_SIZE-1)]; \
	kobj_method_t *_ce = *_cep; \
	if (_ce->desc != _desc) \
		_ce = kobj_lookup_method((OPS)->cls, _cep, _desc); \
	_m = _ce->func; \
} while (0)
