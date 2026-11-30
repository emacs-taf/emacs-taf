/* egfx_providers_init.c --- Registers built-in L1 providers via public ABI v2.
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

void
egfx_register_builtin_providers (const egfx_host_api_t *host)
{
	egfx_core_set_text_measurer(egfx_text_measure);
	if (!host || !host->register_provider)
		return;
	host->register_provider(&egfx_provider_pixels_vtable);
	host->register_provider(&egfx_provider_2d_vtable);
}
