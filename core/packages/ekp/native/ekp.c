/*
 * ekp.c - Emacs Knuth-Plass module entry point
 *
 * Copyright (C) 2024-2026 Kinney Zhang
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * This file is part of emacs-kp, which is free software: you can
 * redistribute it and/or modify it under the terms of the GNU General
 * Public License as published by the Free Software Foundation, either
 * version 3 of the License, or (at your option) any later version.
 * It is distributed WITHOUT ANY WARRANTY; see the GNU General Public
 * License (COPYING) for details.
 *
 * This is the main entry file for the Emacs dynamic module.
 * Naming follows Emacs module convention: module name = file name.
 * (require 'ekp-c) loads ekp.so, entry point in ekp.c
 *
 * Bridges C implementation to Emacs Lisp. Keep the interface minimal:
 * pixel measurement callback from Emacs, everything else in C.
 */

#include "ekp_module.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

/* Required for Emacs modules */
int plugin_is_GPL_compatible;

/* Public array values are signed 32-bit pixels. The DP uses wider
 * intermediates; rejecting an out-of-range API value is safer than
 * silently changing it. */
static inline int32_t clamp32(intmax_t v)
{
    if (v > INT32_MAX) return INT32_MAX;
    if (v < INT32_MIN) return INT32_MIN;
    return (int32_t)v;
}

static inline bool ekp_has_exit(emacs_env *env)
{
    return env->non_local_exit_check(env) != emacs_funcall_exit_return;
}

static bool ekp_should_quit_cb(void *ctx)
{
    emacs_env *env = (emacs_env *)ctx;
    if (ekp_has_exit(env))
        return true;
    if ((size_t)env->size >= sizeof(struct emacs_env_26) &&
        env->should_quit(env)) {
        emacs_value Qquit = env->intern(env, "quit");
        emacs_value Qnil = env->intern(env, "nil");
        if (!ekp_has_exit(env))
            env->non_local_exit_signal(env, Qquit, Qnil);
        return true;
    }
    return false;
}

static bool lisp_predicate(emacs_env *env, const char *name, emacs_value value)
{
    if (ekp_has_exit(env))
        return false;
    emacs_value fn = env->intern(env, name);
    if (ekp_has_exit(env))
        return false;
    emacs_value result = env->funcall(
        env, fn, 1, (emacs_value[]){value});
    if (ekp_has_exit(env))
        return false;
    return env->is_not_nil(env, result);
}

static bool i32_value_p(emacs_env *env, emacs_value value)
{
    if (ekp_has_exit(env))
        return false;
    intmax_t integer = env->extract_integer(env, value);
    if (ekp_has_exit(env)) {
        env->non_local_exit_clear(env);
        return false;
    }
    return integer >= INT32_MIN && integer <= INT32_MAX;
}

static bool finite_number_p(emacs_env *env, emacs_value value)
{
    if (lisp_predicate(env, "floatp", value)) {
        double d = env->extract_float(env, value);
        if (ekp_has_exit(env)) {
            env->non_local_exit_clear(env);
            return false;
        }
        return isfinite(d);
    }
    return i32_value_p(env, value);
}

static emacs_value signal_invalid_input(emacs_env *env, const char *message)
{
    if (ekp_has_exit(env))
        return NULL;
    emacs_value text = env->make_string(env, message, (ptrdiff_t)strlen(message));
    if (ekp_has_exit(env))
        return NULL;
    emacs_value Qlist = env->intern(env, "list");
    if (ekp_has_exit(env))
        return NULL;
    emacs_value data = env->funcall(
        env, Qlist, 1, (emacs_value[]){text});
    if (ekp_has_exit(env))
        return NULL;
    emacs_value Qsym = env->intern(env, "ekp-c-invalid-input");
    if (ekp_has_exit(env))
        return NULL;
    env->non_local_exit_signal(env, Qsym, data);
    return NULL;
}

static bool i32_vector_p(emacs_env *env, emacs_value vector)
{
    ptrdiff_t length = env->vec_size(env, vector);
    if (ekp_has_exit(env))
        return false;
    for (ptrdiff_t i = 0; i < length; i++) {
        if ((i & 255) == 0 && ekp_should_quit_cb(env))
            return false;
        emacs_value elem = env->vec_get(env, vector, i);
        if (ekp_has_exit(env) || !i32_value_p(env, elem))
            return false;
    }
    return true;
}

static ptrdiff_t paragraph_field_length(int field, ptrdiff_t prefix_len)
{
    switch (field) {
    case 0: case 1: case 2: case 9: case 10: case 12:
        return prefix_len;
    case 3: case 4: case 5:
        return prefix_len - 1;
    default:
        return -1;
    }
}

static bool strictly_increasing_positions_p(emacs_env *env, emacs_value vector,
                                             int32_t minimum, int32_t maximum)
{
    ptrdiff_t length = env->vec_size(env, vector);
    if (ekp_has_exit(env))
        return false;
    int32_t previous = minimum - 1;

    for (ptrdiff_t i = 0; i < length; i++) {
        emacs_value elem = env->vec_get(env, vector, i);
        if (ekp_has_exit(env))
            return false;
        intmax_t raw = env->extract_integer(env, elem);
        if (ekp_has_exit(env))
            return false;
        int32_t position = clamp32(raw);
        if (position < minimum || position > maximum || position <= previous)
            return false;
        previous = position;
    }
    return true;
}

static const char *validate_paragraph_shapes(emacs_env *env, emacs_value *args)
{
    static const int vectors[] = {0, 1, 2, 3, 4, 5, 6, 9, 10, 11, 12};

    for (size_t i = 0; i < sizeof(vectors) / sizeof(vectors[0]); i++) {
        if (!lisp_predicate(env, "vectorp", args[vectors[i]]))
            return "EKP C paragraph array fields must be vectors";
    }

    ptrdiff_t prefix_len = env->vec_size(env, args[0]);
    if (prefix_len <= 1 || prefix_len > INT32_MAX)
        return "EKP C prefix vectors must contain 2..INT32_MAX elements";

    for (int field = 0; field < 15; field++) {
        ptrdiff_t expected = paragraph_field_length(field, prefix_len);
        if (expected >= 0 && env->vec_size(env, args[field]) != expected)
            return "EKP C paragraph vector lengths are inconsistent";
    }
    return NULL;
}

static const char *validate_paragraph_values(emacs_env *env, emacs_value *args)
{
    static const int vectors[] = {0, 1, 2, 3, 4, 5, 6, 9, 10, 11, 12};
    static const int scalars[] = {7, 8, 13, 14};

    for (size_t i = 0; i < sizeof(vectors) / sizeof(vectors[0]); i++) {
        if (!i32_vector_p(env, args[vectors[i]]))
            return "EKP C paragraph vectors require signed 32-bit integers";
    }
    for (size_t i = 0; i < sizeof(scalars) / sizeof(scalars[0]); i++) {
        if (!i32_value_p(env, args[scalars[i]]))
            return "EKP C paragraph scalars require signed 32-bit integers";
    }

    if (env->extract_integer(env, args[8]) <= 0)
        return "EKP C line width must be positive";
    if (env->extract_integer(env, args[7]) < 0 ||
        env->extract_integer(env, args[13]) < 0)
        return "EKP C hyphen width and protrusion must be nonnegative";
    int32_t box_count = clamp32(env->vec_size(env, args[0]) - 1);
    if (!strictly_increasing_positions_p(env, args[6], 0, box_count - 1))
        return "EKP C hyphen positions must be unique sorted box indices";
    if (!strictly_increasing_positions_p(env, args[11], 1, box_count))
        return "EKP C forbidden positions must be unique sorted gap indices";
    return NULL;
}

static const char *validate_paragraph(emacs_env *env, emacs_value *args)
{
    const char *error = validate_paragraph_shapes(env, args);
    return error ? error : validate_paragraph_values(env, args);
}

/*
 * ekp-c-init: Initialize the module
 */
static emacs_value Fekp_c_init(emacs_env *env, ptrdiff_t nargs,
                                emacs_value *args, void *data)
{
    (void)nargs; (void)args; (void)data;

    if (ekp_init() != 0) {
        emacs_value signal = env->intern(env, "error");
        if (ekp_has_exit(env))
            return NULL;
        emacs_value msg = env->make_string(env, "Failed to initialize ekp-c", 26);
        if (ekp_has_exit(env))
            return NULL;
        emacs_value Qlist = env->intern(env, "list");
        if (ekp_has_exit(env))
            return NULL;
        emacs_value err_data = env->funcall(env, Qlist, 1, &msg);
        if (ekp_has_exit(env))
            return NULL;
        env->non_local_exit_signal(env, signal, err_data);
        return NULL;
    }

    return env->intern(env, "t");
}

/*
 * ekp-c-cleanup: Cleanup resources
 */
static emacs_value Fekp_c_cleanup(emacs_env *env, ptrdiff_t nargs,
                                   emacs_value *args, void *data)
{
    (void)nargs; (void)args; (void)data;
    ekp_cleanup();
    return env->intern(env, "t");
}

/*
 * ekp-c-set-penalties: Set K-P parameters
 */
typedef struct {
    int32_t line;
    int32_t hyphen;
    int32_t fitness;
    double last_ratio;
    int32_t consecutive;
    double last_short;
    int32_t extra_stretch;
    int32_t emergency_stretch;
} penalty_config_t;

static const char *parse_penalties(emacs_env *env, ptrdiff_t nargs,
                                   emacs_value *args, penalty_config_t *out)
{
    if (!i32_value_p(env, args[0]) || !i32_value_p(env, args[1]) ||
        !i32_value_p(env, args[2]) || !finite_number_p(env, args[3]) ||
        (nargs > 4 && !i32_value_p(env, args[4])) ||
        (nargs > 5 && !finite_number_p(env, args[5])) ||
        (nargs > 6 && !i32_value_p(env, args[6])) ||
        (nargs > 7 && !i32_value_p(env, args[7])))
        return "EKP C penalties require finite signed 32-bit numbers";

    out->line = clamp32(env->extract_integer(env, args[0]));
    out->hyphen = clamp32(env->extract_integer(env, args[1]));
    out->fitness = clamp32(env->extract_integer(env, args[2]));
    out->last_ratio = lisp_predicate(env, "floatp", args[3])
        ? env->extract_float(env, args[3])
        : (double)env->extract_integer(env, args[3]);
    if (nargs > 4)
        out->consecutive = clamp32(env->extract_integer(env, args[4]));
    if (nargs > 5)
        out->last_short = lisp_predicate(env, "floatp", args[5])
            ? env->extract_float(env, args[5])
            : (double)env->extract_integer(env, args[5]);
    out->extra_stretch = nargs > 6
        ? clamp32(env->extract_integer(env, args[6])) : 0;
    out->emergency_stretch = nargs > 7
        ? clamp32(env->extract_integer(env, args[7])) : 0;

    if (ekp_has_exit(env))
        return NULL;

    if (out->line < 0 || out->hyphen < 0 || out->fitness < 0 ||
        out->consecutive < 0 ||
        out->last_ratio < 0.0 || out->last_ratio > 1.0 ||
        out->last_short < 0.0 || out->extra_stretch < 0 ||
        out->emergency_stretch < 0)
        return "EKP C penalties, ratios, and stretch values are outside valid ranges";
    return NULL;
}

static emacs_value Fekp_c_set_penalties(emacs_env *env, ptrdiff_t nargs,
                                         emacs_value *args, void *data)
{
    (void)data;

    if (!ekp_global || nargs < 4)
        return env->intern(env, "nil");

    penalty_config_t config = {
        .consecutive = ekp_global->consec_hyphen_penalty,
        .last_short = ekp_global->last_line_short_penalty
    };
    const char *error = parse_penalties(env, nargs, args, &config);
    if (ekp_has_exit(env))
        return NULL;
    if (error)
        return signal_invalid_input(env, error);

    ekp_global->line_penalty = config.line;
    ekp_global->hyphen_penalty = config.hyphen;
    ekp_global->fitness_penalty = config.fitness;
    ekp_global->last_line_ratio = config.last_ratio;
    ekp_global->consec_hyphen_penalty = config.consecutive;
    ekp_global->last_line_short_penalty = config.last_short;
    ekp_global->extra_stretch = config.extra_stretch;
    ekp_global->emergency_stretch = config.emergency_stretch;

    return env->intern(env, "t");
}

/*
 * ekp-c-version: Return module version
 */
static emacs_value Fekp_c_version(emacs_env *env, ptrdiff_t nargs,
                                   emacs_value *args, void *data)
{
    (void)nargs; (void)args; (void)data;

    char version[32];
    snprintf(version, sizeof(version), "%d.%d",
             EKP_VERSION_MAJOR, EKP_VERSION_MINOR);

    return env->make_string(env, version, strlen(version));
}

/*
 * ekp-c-thread-count: Return number of worker threads
 */
static emacs_value Fekp_c_thread_count(emacs_env *env, ptrdiff_t nargs,
                                        emacs_value *args, void *data)
{
    (void)nargs; (void)args; (void)data;
    /* Pool is created lazily; report its actual size once it exists,
     * else the size it will get. */
    if (ekp_global && ekp_global->pool)
        return env->make_integer(env, (intmax_t)ekp_global->pool->thread_count);
    return env->make_integer(env, (intmax_t)ekp_pool_default_threads());
}

/*
 * Extracted C arrays for one paragraph (owned by caller until freed).
 */
typedef struct {
    int32_t *ideal_prefix;
    int32_t *min_prefix;
    int32_t *max_prefix;
    int32_t *glue_ideals;
    int32_t *glue_shrinks;
    int32_t *glue_stretches;
    int32_t *hyph_pos;
    int32_t *lead_spaces;
    int32_t *trail_spaces;
    int32_t *forb_pos;
    int32_t *tail_pro;
    size_t n;
    ptrdiff_t hyph_count;
    ptrdiff_t forb_count;
    int32_t hyph_width;
    int32_t line_width;
    int32_t hyphen_protrude;
    int32_t first_line_width;
} ekp_extracted_para_t;

static void free_extracted_paragraph(ekp_extracted_para_t *p)
{
    free(p->ideal_prefix);
    free(p->min_prefix);
    free(p->max_prefix);
    free(p->glue_ideals);
    free(p->glue_shrinks);
    free(p->glue_stretches);
    free(p->hyph_pos);
    free(p->lead_spaces);
    free(p->trail_spaces);
    free(p->forb_pos);
    free(p->tail_pro);
    memset(p, 0, sizeof(*p));
}

static inline int32_t ekp_vec_get_i32(emacs_env *env, emacs_value vec,
                                      ptrdiff_t idx, bool *ok)
{
    if (!*ok)
        return 0;
    emacs_value elem = env->vec_get(env, vec, idx);
    if (ekp_has_exit(env)) {
        *ok = false;
        return 0;
    }
    intmax_t v = env->extract_integer(env, elem);
    if (ekp_has_exit(env)) {
        *ok = false;
        return 0;
    }
    return clamp32(v);
}

static inline int32_t ekp_extract_i32(emacs_env *env, emacs_value val, bool *ok)
{
    if (!*ok)
        return 0;
    intmax_t v = env->extract_integer(env, val);
    if (ekp_has_exit(env)) {
        *ok = false;
        return 0;
    }
    return clamp32(v);
}

/*
 * Helper to extract paragraph data from Elisp vectors.
 */
static bool extract_paragraph_data(emacs_env *env, emacs_value *args,
                                   ekp_extracted_para_t *out)
{
    memset(out, 0, sizeof(*out));
    ptrdiff_t prefix_len = env->vec_size(env, args[0]);
    if (ekp_has_exit(env) || prefix_len <= 1 ||
        (size_t)prefix_len > SIZE_MAX / sizeof(int32_t))
        return false;

    out->n = (size_t)(prefix_len - 1);
    out->ideal_prefix = malloc((size_t)prefix_len * sizeof(int32_t));
    out->min_prefix = malloc((size_t)prefix_len * sizeof(int32_t));
    out->max_prefix = malloc((size_t)prefix_len * sizeof(int32_t));
    out->glue_ideals = malloc(out->n * sizeof(int32_t));
    out->glue_shrinks = malloc(out->n * sizeof(int32_t));
    out->glue_stretches = malloc(out->n * sizeof(int32_t));
    out->lead_spaces = malloc((size_t)prefix_len * sizeof(int32_t));
    out->trail_spaces = malloc((size_t)prefix_len * sizeof(int32_t));
    out->tail_pro = malloc((size_t)prefix_len * sizeof(int32_t));

    if (!out->ideal_prefix || !out->min_prefix || !out->max_prefix ||
        !out->glue_ideals || !out->glue_shrinks || !out->glue_stretches ||
        !out->lead_spaces || !out->trail_spaces || !out->tail_pro) {
        free_extracted_paragraph(out);
        return false;
    }

    bool ok = true;
    for (ptrdiff_t i = 0; i < prefix_len && ok; i++) {
        if ((i & 255) == 0 && ekp_should_quit_cb(env)) {
            ok = false;
            break;
        }
        out->ideal_prefix[i] = ekp_vec_get_i32(env, args[0], i, &ok);
        out->min_prefix[i] = ekp_vec_get_i32(env, args[1], i, &ok);
        out->max_prefix[i] = ekp_vec_get_i32(env, args[2], i, &ok);
        out->lead_spaces[i] = ekp_vec_get_i32(env, args[9], i, &ok);
        out->trail_spaces[i] = ekp_vec_get_i32(env, args[10], i, &ok);
        out->tail_pro[i] = ekp_vec_get_i32(env, args[12], i, &ok);
    }
    if (!ok) {
        free_extracted_paragraph(out);
        return false;
    }

    for (size_t i = 0; i < out->n && ok; i++) {
        if ((i & 255) == 0 && ekp_should_quit_cb(env)) {
            ok = false;
            break;
        }
        out->glue_ideals[i] = ekp_vec_get_i32(env, args[3], (ptrdiff_t)i, &ok);
        out->glue_shrinks[i] = ekp_vec_get_i32(env, args[4], (ptrdiff_t)i, &ok);
        out->glue_stretches[i] = ekp_vec_get_i32(env, args[5], (ptrdiff_t)i, &ok);
    }
    if (!ok) {
        free_extracted_paragraph(out);
        return false;
    }

    out->hyph_count = env->vec_size(env, args[6]);
    if (ekp_has_exit(env) || out->hyph_count < 0 ||
        (size_t)out->hyph_count > SIZE_MAX / sizeof(int32_t)) {
        free_extracted_paragraph(out);
        return false;
    }
    if (out->hyph_count > 0) {
        out->hyph_pos = malloc((size_t)out->hyph_count * sizeof(int32_t));
        if (!out->hyph_pos) {
            free_extracted_paragraph(out);
            return false;
        }
        for (ptrdiff_t i = 0; i < out->hyph_count && ok; i++)
            out->hyph_pos[i] = ekp_vec_get_i32(env, args[6], i, &ok);
        if (!ok) {
            free_extracted_paragraph(out);
            return false;
        }
    }

    out->forb_count = env->vec_size(env, args[11]);
    if (ekp_has_exit(env) || out->forb_count < 0 ||
        (size_t)out->forb_count > SIZE_MAX / sizeof(int32_t)) {
        free_extracted_paragraph(out);
        return false;
    }
    if (out->forb_count > 0) {
        out->forb_pos = malloc((size_t)out->forb_count * sizeof(int32_t));
        if (!out->forb_pos) {
            free_extracted_paragraph(out);
            return false;
        }
        for (ptrdiff_t i = 0; i < out->forb_count && ok; i++)
            out->forb_pos[i] = ekp_vec_get_i32(env, args[11], i, &ok);
        if (!ok) {
            free_extracted_paragraph(out);
            return false;
        }
    }

    out->hyph_width = ekp_extract_i32(env, args[7], &ok);
    out->line_width = ekp_extract_i32(env, args[8], &ok);
    out->hyphen_protrude = ekp_extract_i32(env, args[13], &ok);
    out->first_line_width = ekp_extract_i32(env, args[14], &ok);

    if (!ok || ekp_has_exit(env)) {
        free_extracted_paragraph(out);
        return false;
    }

    return true;
}

static const char *validate_extracted_paragraph(const ekp_extracted_para_t *p)
{
    if (p->line_width <= 0)
        return "EKP C line width must be positive";
    if (p->hyph_width < 0 || p->hyphen_protrude < 0)
        return "EKP C hyphen width and protrusion must be nonnegative";

    for (size_t i = 0; i <= p->n; i++) {
        if (p->lead_spaces[i] < 0)
            return "EKP C lead_spaces entries must be nonnegative";
        if (p->trail_spaces[i] < 0)
            return "EKP C trail_spaces entries must be nonnegative";
        if (p->tail_pro[i] < 0)
            return "EKP C tail_protrudes entries must be nonnegative";
        if (p->min_prefix[i] > p->ideal_prefix[i] ||
            p->ideal_prefix[i] > p->max_prefix[i])
            return "EKP C prefix arrays must satisfy min <= ideal <= max";
        if (i > 0 &&
            (p->min_prefix[i] < p->min_prefix[i - 1] ||
             p->ideal_prefix[i] < p->ideal_prefix[i - 1] ||
             p->max_prefix[i] < p->max_prefix[i - 1]))
            return "EKP C prefix arrays must be monotonically non-decreasing";
    }

    for (size_t i = 0; i < p->n; i++) {
        if (p->glue_ideals[i] < 0 ||
            p->glue_shrinks[i] < 0 ||
            p->glue_stretches[i] < 0)
            return "EKP C glue arrays must be nonnegative";
        if (p->glue_shrinks[i] > p->glue_ideals[i])
            return "EKP C glue shrink must not exceed glue ideal";
    }

    return NULL;
}

static emacs_value build_break_result(emacs_env *env, emacs_value cons_sym,
                                      ekp_result_t *r)
{
    if (!r)
        return ekp_has_exit(env) ? NULL : env->intern(env, "nil");

    if (ekp_has_exit(env)) {
        ekp_result_destroy(r);
        return NULL;
    }

    emacs_value breaks_list = env->intern(env, "nil");
    if (ekp_has_exit(env)) {
        ekp_result_destroy(r);
        return NULL;
    }
    for (size_t i = r->break_count; i > 0; i--) {
        emacs_value brk = env->make_integer(env, r->breaks[i - 1]);
        if (ekp_has_exit(env)) {
            ekp_result_destroy(r);
            return NULL;
        }
        emacs_value args2[2] = {brk, breaks_list};
        breaks_list = env->funcall(env, cons_sym, 2, args2);
        if (ekp_has_exit(env)) {
            ekp_result_destroy(r);
            return NULL;
        }
    }

    emacs_value cost = env->make_float(env, r->total_cost);
    if (ekp_has_exit(env)) {
        ekp_result_destroy(r);
        return NULL;
    }
    emacs_value args2[2] = {breaks_list, cost};
    emacs_value pair = env->funcall(env, cons_sym, 2, args2);
    ekp_result_destroy(r);
    return ekp_has_exit(env) ? NULL : pair;
}

/*
 * ekp-c-break-with-arrays: Pure DP with Elisp-provided prefix arrays
 *
 * Args: (ideal-prefix min-prefix max-prefix glue-ideals glue-shrinks
 *        glue-stretches hyphen-positions hyphen-width line-width
 *        lead-spaces trail-spaces forbidden-positions tail-protrudes
 *        hyphen-protrude first-line-width)
 *
 * Returns: (breaks . total-cost) where breaks is a list of box indices.
 */
static emacs_value Fekp_c_break_with_arrays(emacs_env *env, ptrdiff_t nargs,
                                             emacs_value *args, void *data)
{
    (void)data;

    if (!ekp_global || nargs < 15)
        return env->intern(env, "nil");

    if (ekp_should_quit_cb(env))
        return NULL;

    const char *validation_error = validate_paragraph(env, args);
    if (ekp_has_exit(env))
        return NULL;
    if (validation_error)
        return signal_invalid_input(env, validation_error);

    ekp_extracted_para_t para;
    if (!extract_paragraph_data(env, args, &para))
        return ekp_has_exit(env) ? NULL : env->intern(env, "nil");

    const char *semantic_error = validate_extracted_paragraph(&para);
    if (semantic_error) {
        free_extracted_paragraph(&para);
        return signal_invalid_input(env, semantic_error);
    }

    ekp_result_t *result = ekp_break_with_prefixes_cancelable(
        para.ideal_prefix, para.min_prefix, para.max_prefix,
        para.glue_ideals, para.glue_shrinks, para.glue_stretches,
        para.n,
        para.hyph_pos, para.hyph_count > 0 ? (size_t)para.hyph_count : 0,
        para.hyph_width, para.line_width,
        para.lead_spaces, para.trail_spaces,
        para.forb_pos, (para.forb_pos && para.forb_count > 0) ? (size_t)para.forb_count : 0,
        para.tail_pro, para.hyphen_protrude, para.first_line_width,
        ekp_should_quit_cb, env);

    free_extracted_paragraph(&para);
    if (ekp_has_exit(env)) {
        ekp_result_destroy(result);
        return NULL;
    }
    emacs_value cons_sym = env->intern(env, "cons");
    if (ekp_has_exit(env)) {
        ekp_result_destroy(result);
        return NULL;
    }
    return build_break_result(env, cons_sym, result);
}

/*
 * ekp-c-break-batch: Process multiple paragraphs in parallel
 *
 * Args: vector of 15-element paragraph vectors (same layout as
 * ekp-c-break-with-arrays args).
 * Returns vector of (breaks . total-cost) for each paragraph.
 */
static emacs_value Fekp_c_break_batch(emacs_env *env, ptrdiff_t nargs,
                                       emacs_value *args, void *data)
{
    (void)data;

    if (!ekp_global || nargs < 1)
        return env->intern(env, "nil");

    if (ekp_should_quit_cb(env))
        return NULL;

    if (!lisp_predicate(env, "vectorp", args[0]))
        return ekp_has_exit(env)
            ? NULL
            : signal_invalid_input(env, "EKP C batch input must be a vector");

    ptrdiff_t para_count = env->vec_size(env, args[0]);
    if (ekp_has_exit(env))
        return NULL;
    if (para_count <= 0) {
        emacs_value vec_sym = env->intern(env, "vector");
        if (ekp_has_exit(env))
            return NULL;
        return env->funcall(env, vec_sym, 0, NULL);
    }

    /* Validate the complete batch before allocating or extracting any
     * paragraph, so malformed input cannot leave a partial batch. */
    for (ptrdiff_t p = 0; p < para_count; p++) {
        if (ekp_should_quit_cb(env))
            return NULL;
        emacs_value para_vec = env->vec_get(env, args[0], p);
        if (ekp_has_exit(env))
            return NULL;
        if (!lisp_predicate(env, "vectorp", para_vec))
            return ekp_has_exit(env)
                ? NULL
                : signal_invalid_input(
                    env, "Each EKP C batch paragraph must contain 15 fields");
        ptrdiff_t field_count = env->vec_size(env, para_vec);
        if (ekp_has_exit(env))
            return NULL;
        if (field_count != 15)
            return signal_invalid_input(
                env, "Each EKP C batch paragraph must contain 15 fields");

        emacs_value para_args[15];
        for (int i = 0; i < 15; i++) {
            para_args[i] = env->vec_get(env, para_vec, i);
            if (ekp_has_exit(env))
                return NULL;
        }
        const char *validation_error = validate_paragraph(env, para_args);
        if (ekp_has_exit(env))
            return NULL;
        if (validation_error)
            return signal_invalid_input(env, validation_error);
    }

    ekp_batch_input_t *inputs = calloc((size_t)para_count, sizeof(ekp_batch_input_t));
    ekp_extracted_para_t *extracted = calloc((size_t)para_count, sizeof(ekp_extracted_para_t));
    if (!inputs || !extracted) {
        free(inputs);
        free(extracted);
        return env->intern(env, "nil");
    }

    for (ptrdiff_t p = 0; p < para_count; p++) {
        if (ekp_should_quit_cb(env)) {
            for (ptrdiff_t j = 0; j < p; j++)
                free_extracted_paragraph(&extracted[j]);
            free(inputs);
            free(extracted);
            return NULL;
        }
        emacs_value para_vec = env->vec_get(env, args[0], p);
        emacs_value para_args[15];
        bool vec_ok = !ekp_has_exit(env);
        for (int i = 0; i < 15 && vec_ok; i++) {
            para_args[i] = env->vec_get(env, para_vec, i);
            if (ekp_has_exit(env))
                vec_ok = false;
        }

        if (!vec_ok || !extract_paragraph_data(env, para_args, &extracted[p])) {
            for (ptrdiff_t j = 0; j < p; j++)
                free_extracted_paragraph(&extracted[j]);
            free(inputs);
            free(extracted);
            return ekp_has_exit(env) ? NULL : env->intern(env, "nil");
        }

        const char *semantic_error = validate_extracted_paragraph(&extracted[p]);
        if (semantic_error) {
            for (ptrdiff_t j = 0; j <= p; j++)
                free_extracted_paragraph(&extracted[j]);
            free(inputs);
            free(extracted);
            return signal_invalid_input(env, semantic_error);
        }

        inputs[p].ideal_prefix = extracted[p].ideal_prefix;
        inputs[p].min_prefix = extracted[p].min_prefix;
        inputs[p].max_prefix = extracted[p].max_prefix;
        inputs[p].glue_ideals = extracted[p].glue_ideals;
        inputs[p].glue_shrinks = extracted[p].glue_shrinks;
        inputs[p].glue_stretches = extracted[p].glue_stretches;
        inputs[p].n = extracted[p].n;
        inputs[p].hyphen_positions = extracted[p].hyph_pos;
        inputs[p].hyphen_count = extracted[p].hyph_count > 0 ? (size_t)extracted[p].hyph_count : 0;
        inputs[p].hyphen_width = extracted[p].hyph_width;
        inputs[p].line_width = extracted[p].line_width;
        inputs[p].lead_spaces = extracted[p].lead_spaces;
        inputs[p].trail_spaces = extracted[p].trail_spaces;
        inputs[p].forbidden_positions = extracted[p].forb_pos;
        inputs[p].forbidden_count =
            (extracted[p].forb_pos && extracted[p].forb_count > 0)
            ? (size_t)extracted[p].forb_count : 0;
        inputs[p].tail_protrudes = extracted[p].tail_pro;
        inputs[p].hyphen_protrude = extracted[p].hyphen_protrude;
        inputs[p].first_line_width = extracted[p].first_line_width;
    }

    ekp_result_t **results = ekp_break_batch_cancelable(
        inputs, (size_t)para_count, ekp_should_quit_cb, env);

    for (ptrdiff_t p = 0; p < para_count; p++)
        free_extracted_paragraph(&extracted[p]);
    free(inputs);
    free(extracted);

    if (ekp_has_exit(env)) {
        if (results) {
            for (ptrdiff_t p = 0; p < para_count; p++)
                ekp_result_destroy(results[p]);
            free(results);
        }
        return NULL;
    }

    if (!results)
        return env->intern(env, "nil");

    emacs_value make_vec_sym = env->intern(env, "make-vector");
    emacs_value count_val = ekp_has_exit(env) ? NULL : env->make_integer(env, para_count);
    emacs_value nil_val = ekp_has_exit(env) ? NULL : env->intern(env, "nil");
    emacs_value result_vec = ekp_has_exit(env)
        ? NULL
        : env->funcall(env, make_vec_sym, 2, (emacs_value[]){count_val, nil_val});
    emacs_value cons_sym = ekp_has_exit(env) ? NULL : env->intern(env, "cons");
    if (ekp_has_exit(env)) {
        for (ptrdiff_t p = 0; p < para_count; p++)
            ekp_result_destroy(results[p]);
        free(results);
        return NULL;
    }

    for (ptrdiff_t p = 0; p < para_count; p++) {
        if (ekp_has_exit(env)) {
            ekp_result_destroy(results[p]);
            continue;
        }
        emacs_value entry = build_break_result(env, cons_sym, results[p]);
        if (ekp_has_exit(env))
            continue;
        env->vec_set(env, result_vec, p, entry);
    }

    free(results);
    return ekp_has_exit(env) ? NULL : result_vec;
}

/*
 * Helper to define functions
 */
static void defun(emacs_env *env, const char *name,
                  ptrdiff_t min_arity, ptrdiff_t max_arity,
                  emacs_value (*func)(emacs_env *, ptrdiff_t, emacs_value *, void *),
                  const char *doc)
{
    if (ekp_has_exit(env))
        return;
    emacs_value fn = env->make_function(env, min_arity, max_arity, func, doc, NULL);
    if (ekp_has_exit(env))
        return;
    emacs_value sym = env->intern(env, name);
    if (ekp_has_exit(env))
        return;
    emacs_value fset_sym = env->intern(env, "fset");
    if (ekp_has_exit(env))
        return;
    emacs_value args[2] = {sym, fn};
    env->funcall(env, fset_sym, 2, args);
}

/*
 * Module entry point - required by Emacs dynamic module spec
 */
int emacs_module_init(struct emacs_runtime *runtime)
{
    if ((size_t)runtime->size < sizeof(*runtime))
        return 1;

    emacs_env *env = runtime->get_environment(runtime);
    if ((size_t)env->size < sizeof(struct emacs_env_25))
        return 2;

    emacs_value error_name = env->intern(env, "ekp-c-invalid-input");
    emacs_value error_message = env->make_string(
        env, "Invalid EKP C module input", 26);
    env->funcall(env, env->intern(env, "define-error"), 2,
                 (emacs_value[]){error_name, error_message});

    /* Define functions */
    defun(env, "ekp-c-init", 0, 0, Fekp_c_init,
          "Initialize EKP C module with thread pool.");

    defun(env, "ekp-c-cleanup", 0, 0, Fekp_c_cleanup,
          "Cleanup EKP C module resources.");

    defun(env, "ekp-c-set-penalties", 4, 8, Fekp_c_set_penalties,
          "Set Knuth-Plass algorithm penalties.\n\n\
LINE-PENALTY: base penalty per line break (default 10)\n\
HYPHEN-PENALTY: penalty for hyphenated breaks (default 50)\n\
FITNESS-PENALTY: penalty for adjacent line tightness mismatch (default 100)\n\
LAST-LINE-RATIO: minimum fill ratio for last line (default 0.5)\n\
CONSEC-HYPHEN-PENALTY: multiplier for consecutive hyphen runs (default 100)\n\
LAST-LINE-SHORT-PENALTY: multiplier for short last lines (default 50.0)\n\
EXTRA-STRETCH: per-line non-justify flexibility in pixels (default 0)\n\
EMERGENCY-STRETCH: fixed final-pass emergency stretch in pixels (default 0)\n\n\
(fn LINE-PENALTY HYPHEN-PENALTY FITNESS-PENALTY LAST-LINE-RATIO \
&optional CONSEC-HYPHEN-PENALTY LAST-LINE-SHORT-PENALTY EXTRA-STRETCH \
EMERGENCY-STRETCH)");

    defun(env, "ekp-c-break-with-arrays", 15, 15, Fekp_c_break_with_arrays,
          "Break lines using Elisp's pre-computed prefix arrays (preferred API).\n\n\
IDEAL-PREFIX: vector of ideal width prefix sums (n+1 elements)\n\
MIN-PREFIX: vector of min width prefix sums (n+1 elements)\n\
MAX-PREFIX: vector of max width prefix sums (n+1 elements)\n\
GLUE-IDEALS: vector of glue ideal widths (n elements)\n\
GLUE-SHRINKS: vector of glue shrink amounts (n elements)\n\
GLUE-STRETCHES: vector of glue stretch amounts (n elements)\n\
HYPHEN-POS: vector of hyphenable box indices (sorted)\n\
HYPHEN-WIDTH: pixel width of hyphen character\n\
LINE-WIDTH: target line width in pixels\n\
LEAD-SPACES: vector (n+1) of space-box run widths starting at box i\n\
TRAIL-SPACES: vector (n+1) of space-box run widths ending at box k-1\n\
FORBIDDEN-POS: vector of gap indices where breaking is forbidden (sorted)\n\
TAIL-PROTRUDES: vector (n+1) of right-edge protrusion pixels per gap\n\
HYPHEN-PROTRUDE: protrusion pixels for the soft hyphen\n\
FIRST-LINE-WIDTH: width of line 0 (first-line indent); <=0 = LINE-WIDTH\n\n\
Returns (BREAKS . TOTAL-COST) where BREAKS is list of box indices.\n\
This API ensures C uses Elisp's font-dependent measurements.\n\n\
(fn IDEAL-PREFIX MIN-PREFIX MAX-PREFIX GLUE-IDEALS GLUE-SHRINKS GLUE-STRETCHES \
HYPHEN-POS HYPHEN-WIDTH LINE-WIDTH LEAD-SPACES TRAIL-SPACES FORBIDDEN-POS \
TAIL-PROTRUDES HYPHEN-PROTRUDE FIRST-LINE-WIDTH)");

    defun(env, "ekp-c-version", 0, 0, Fekp_c_version,
          "Return EKP C module version string.");

    defun(env, "ekp-c-thread-count", 0, 0, Fekp_c_thread_count,
          "Return number of worker threads in the thread pool.");

    defun(env, "ekp-c-break-batch", 1, 1, Fekp_c_break_batch,
          "Break multiple paragraphs in parallel.\n\n\
PARAGRAPHS: vector of paragraph data, each element a vector of the\n\
same 15 items `ekp-c-break-with-arrays' takes, in the same order.\n\n\
Returns vector of (BREAKS . COST) for each paragraph.\n\
This is the high-performance API for multi-paragraph processing.\n\n\
(fn PARAGRAPHS)");

    /* Provide feature */
    if (ekp_has_exit(env))
        return 1;
    emacs_value provide_sym = env->intern(env, "provide");
    if (ekp_has_exit(env))
        return 1;
    emacs_value provide_args[1] = {env->intern(env, "ekp-c")};
    if (ekp_has_exit(env))
        return 1;
    env->funcall(env, provide_sym, 1, provide_args);

    return ekp_has_exit(env) ? 1 : 0;
}
