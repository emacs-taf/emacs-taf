/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Native QuickJS typesetting module for etaf-doc (Mermaid via Pele + TeX math via MathJax).
 *
 * The dedicated background-thread QuickJS architecture, Emacs open_channel pipe
 * wakeup, memory/timeout sandbox, and CoreText/Pango/GDI label measurement are
 * directly inspired by LuciusChen/pele.el (https://github.com/LuciusChen/pele.el,
 * MIT License).
 */
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#  define _DARWIN_C_SOURCE
#endif
#include <emacs-module.h>
#include <limits.h>
#include <quickjs.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#  ifndef _WIN32_WINNT
#    define _WIN32_WINNT 0x0601
#  endif
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
#  include <io.h>
#  include <process.h>
#  define EXPORT __declspec(dllexport)
#else
#  include <fcntl.h>
#  include <pthread.h>
#  include <signal.h>
#  include <time.h>
#  include <unistd.h>
#  define EXPORT __attribute__((visibility("default")))
#endif
#ifdef ETAF_DOC_USE_PANGO_DLOPEN
#include <dlfcn.h>
#endif
#ifdef ETAF_DOC_USE_PANGO
#include <pango/pangocairo.h>
#endif
#ifdef ETAF_DOC_USE_FONTCONFIG
#include <pango/pangofc-fontmap.h>
#endif
#ifdef ETAF_DOC_USE_CORETEXT
#include <CoreText/CoreText.h>
#endif
#include "bundles.h"

#define MEMORY_LIMIT (256u * 1024u * 1024u)
#define INPUT_LIMIT (1024u * 1024u)
#define OPTIONS_LIMIT (64u * 1024u)
#define MAX_PENDING 128

#ifdef _WIN32
typedef SRWLOCK etaf_mutex_t;
typedef CONDITION_VARIABLE etaf_cond_t;
typedef HANDLE etaf_thread_t;
#  define ETAF_MUTEX_INIT SRWLOCK_INIT
#  define ETAF_COND_INIT CONDITION_VARIABLE_INIT
#  define etaf_mutex_lock(m) AcquireSRWLockExclusive(m)
#  define etaf_mutex_unlock(m) ReleaseSRWLockExclusive(m)
#  define etaf_cond_wait(c, m) SleepConditionVariableSRW((c), (m), INFINITE, 0)
#  define etaf_cond_signal(c) WakeConditionVariable(c)

/* `env->open_channel' returns a CRT file descriptor allocated by emacs.exe's
 * own C runtime (msvcrt.dll on official GNU Emacs builds, ucrtbase.dll on
 * MSYS2 UCRT64 builds).  Calling `_write'/`_close' from a different CRT DLL
 * triggers ucrtbase's invalid-parameter fast-fail (0xc0000409).  Resolve
 * `_write' and `_close' from whichever CRT emacs.exe itself imports. */
typedef int (__cdecl *etaf_win_write_fn)(int, const void *, unsigned int);
typedef int (__cdecl *etaf_win_close_fn)(int);
static etaf_win_write_fn g_win_write_fn;
static etaf_win_close_fn g_win_close_fn;
static INIT_ONCE g_win_crt_once = INIT_ONCE_STATIC_INIT;

static bool win_host_imports_ucrt(void) {
    const uint8_t *base = (const uint8_t *)GetModuleHandleW(NULL);
    if (!base) return false;
    const IMAGE_DOS_HEADER *dos = (const IMAGE_DOS_HEADER *)base;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return false;
    const IMAGE_NT_HEADERS *nt = (const IMAGE_NT_HEADERS *)(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return false;
    const IMAGE_DATA_DIRECTORY *dir =
        &nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
    if (!dir->VirtualAddress || !dir->Size) return false;
    const IMAGE_IMPORT_DESCRIPTOR *imp =
        (const IMAGE_IMPORT_DESCRIPTOR *)(base + dir->VirtualAddress);
    for (; imp->Name; imp++) {
        const char *name = (const char *)(base + imp->Name);
        if (_stricmp(name, "ucrtbase.dll") == 0
            || _strnicmp(name, "api-ms-win-crt-", 15) == 0) {
            return true;
        }
    }
    return false;
}

static BOOL CALLBACK win_resolve_crt_cb(PINIT_ONCE once, PVOID p, PVOID *ctx) {
    (void)once;
    (void)p;
    (void)ctx;
    bool use_ucrt = win_host_imports_ucrt();
    HMODULE crt = GetModuleHandleA(use_ucrt ? "ucrtbase.dll" : "msvcrt.dll");
    if (!crt) crt = GetModuleHandleA(use_ucrt ? "msvcrt.dll" : "ucrtbase.dll");
    if (crt) {
        FARPROC w = GetProcAddress(crt, "_write");
        FARPROC c = GetProcAddress(crt, "_close");
        if (w) memcpy(&g_win_write_fn, &w, sizeof(g_win_write_fn));
        if (c) memcpy(&g_win_close_fn, &c, sizeof(g_win_close_fn));
    }
    if (!g_win_write_fn) g_win_write_fn = _write;
    if (!g_win_close_fn) g_win_close_fn = _close;
    return TRUE;
}

static int etaf_write_fd(int fd, const void *buf, size_t n) {
    InitOnceExecuteOnce(&g_win_crt_once, win_resolve_crt_cb, NULL, NULL);
    return g_win_write_fn(fd, buf, (unsigned int)n);
}

static int etaf_close_fd(int fd) {
    InitOnceExecuteOnce(&g_win_crt_once, win_resolve_crt_cb, NULL, NULL);
    return g_win_close_fn(fd);
}
#else
typedef pthread_mutex_t etaf_mutex_t;
typedef pthread_cond_t etaf_cond_t;
typedef pthread_t etaf_thread_t;
#  define ETAF_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
#  define ETAF_COND_INIT PTHREAD_COND_INITIALIZER
#  define etaf_mutex_lock(m) pthread_mutex_lock(m)
#  define etaf_mutex_unlock(m) pthread_mutex_unlock(m)
#  define etaf_cond_wait(c, m) pthread_cond_wait((c), (m))
#  define etaf_cond_signal(c) pthread_cond_signal(c)
#  define etaf_write_fd(fd, buf, n) write((fd), (buf), (size_t)(n))
#  define etaf_close_fd(fd) close(fd)
#endif

EXPORT int plugin_is_GPL_compatible;

typedef struct job {
    intmax_t id;
    char *kind;
    char *source;
    char *options;
    size_t kind_len;
    size_t source_len;
    size_t options_len;
    int timeout;
    atomic_bool cancelled;
    struct result *output;
    struct job *next;
} job;

typedef struct result {
    intmax_t id;
    char *json;
    struct result *next;
} result;

static struct {
    etaf_mutex_t mutex;
    etaf_cond_t condition;
    etaf_cond_t exit_cond;
    etaf_thread_t thread;
    bool running;
    bool exited;
#if !defined(_WIN32) && !defined(__APPLE__)
    bool exit_cond_inited;
    bool exit_cond_monotonic;
#endif
    atomic_bool stopping;
    atomic_bool abandoned;
    job *head;
    job *tail;
    job *active;
    result *done_head;
    result *done_tail;
    int pending;
    double deadline;
    bool timed_out;
    int notify_fd;
} engine = {
    .mutex = ETAF_MUTEX_INIT,
    .condition = ETAF_COND_INIT,
    .exit_cond = ETAF_COND_INIT,
    .notify_fd = -1
};

static double milliseconds(void) {
#ifdef _WIN32
    LARGE_INTEGER freq, now;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&now);
    return (double)now.QuadPart * 1000.0 / (double)freq.QuadPart;
#else
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1000.0 + now.tv_nsec / 1000000.0;
#endif
}

static char *failure(const char *code, const char *message) {
    if (!code) code = "engine";
    if (!message) message = "unknown native typeset error";
    size_t code_len = strlen(code);
    size_t msg_len = strlen(message);
    if (code_len > SIZE_MAX - 80u || msg_len > (SIZE_MAX - 80u - code_len) / 6u) {
        return NULL;
    }
    size_t size = msg_len * 6u + code_len + 80u;
    char *json = malloc(size);
    if (!json) return NULL;
    int prefix = snprintf(json, size, "{\"ok\":false,\"error\":{\"code\":\"%s\",\"message\":\"", code);
    if (prefix < 0 || (size_t)prefix >= size) {
        free(json);
        return NULL;
    }
    size_t at = (size_t)prefix;
    for (const unsigned char *p = (const unsigned char *)message; *p; p++) {
        if (*p == '"' || *p == '\\') {
            json[at++] = '\\';
            json[at++] = (char)*p;
        } else if (*p < 32) {
            int n = snprintf(json + at, size - at, "\\u%04x", *p);
            if (n < 0 || (size_t)n >= size - at) {
                free(json);
                return NULL;
            }
            at += (size_t)n;
        } else {
            json[at++] = (char)*p;
        }
    }
    memcpy(json + at, "\"}}", 4);
    return json;
}

static char *exception_message(JSContext *context) {
    JSValue exception = JS_GetException(context);
    const char *text = JS_ToCString(context, exception);
    char *copy = strdup(text ? text : "JavaScript engine failed");
    if (text) JS_FreeCString(context, text);
    JS_FreeValue(context, exception);
    return copy;
}

static int interrupted(JSRuntime *runtime, void *opaque) {
    (void)runtime;
    (void)opaque;
    if (atomic_load_explicit(&engine.stopping, memory_order_acquire)) return 1;
    if (engine.active && atomic_load_explicit(&engine.active->cancelled, memory_order_acquire)) return 1;
    if (milliseconds() >= engine.deadline) {
        engine.timed_out = true;
        return 1;
    }
    return 0;
}

#ifdef ETAF_DOC_USE_PANGO_DLOPEN
/* Runtime-loaded Pango/Cairo/Fontconfig ABI subset so one portable Linux .so
 * works across distributions without link-time soname coupling, falling back to
 * Pele's built-in estimator when Pango is absent on headless servers. */
enum {
    ETAF_PANGO_SCALE = 1024,
    ETAF_PANGO_WEIGHT_NORMAL = 400,
    ETAF_PANGO_WEIGHT_BOLD = 700,
    ETAF_PANGO_STYLE_NORMAL = 0,
    ETAF_PANGO_STYLE_ITALIC = 2,
    ETAF_CAIRO_HINT_METRICS_OFF = 1
};

typedef struct {
    int x;
    int y;
    int width;
    int height;
} etaf_pango_rect;

typedef struct {
    void *lib_pangocairo;
    void *lib_pango;
    void *lib_cairo;
    void *lib_gobject;
    void *lib_fontconfig;
    void *lib_pangoft2;
    void *(*pango_cairo_font_map_new)(void);
    void *(*pango_font_map_create_context)(void *);
    void (*pango_cairo_context_set_resolution)(void *, double);
    void (*pango_cairo_context_set_font_options)(void *, const void *);
    void (*pango_context_set_round_glyph_positions)(void *, int);
    void *(*pango_layout_new)(void *);
    void *(*pango_font_description_new)(void);
    void (*pango_font_description_set_family)(void *, const char *);
    void (*pango_font_description_set_absolute_size)(void *, double);
    void (*pango_font_description_set_weight)(void *, int);
    void (*pango_font_description_set_style)(void *, int);
    void (*pango_font_description_free)(void *);
    void (*pango_layout_set_font_description)(void *, const void *);
    void (*pango_layout_set_text)(void *, const char *, int);
    void (*pango_layout_get_extents)(void *, etaf_pango_rect *, etaf_pango_rect *);
    void *(*cairo_font_options_create)(void);
    void (*cairo_font_options_set_hint_metrics)(void *, int);
    void (*cairo_font_options_destroy)(void *);
    void (*g_object_unref)(void *);
    unsigned char *(*fc_config_filename)(const unsigned char *);
    void (*fc_str_free)(unsigned char *);
    void *(*fc_config_create)(void);
    int (*fc_config_parse_memory)(void *, const unsigned char *, int);
    int (*fc_config_build_fonts)(void *);
    void (*fc_config_destroy)(void *);
    void (*pango_fc_font_map_set_config)(void *, void *);
    void *fonts;
    void *context;
    void *layout;
    bool ready;
} text_engine;

static atomic_int pango_dlopen_state = 0;

static void close_pango_dlopen(text_engine *text) {
    if (text->layout && text->g_object_unref) text->g_object_unref(text->layout);
    if (text->context && text->g_object_unref) text->g_object_unref(text->context);
    if (text->fonts && text->g_object_unref) text->g_object_unref(text->fonts);
    text->layout = NULL;
    text->context = NULL;
    text->fonts = NULL;
    if (text->lib_pangoft2) dlclose(text->lib_pangoft2);
    if (text->lib_fontconfig) dlclose(text->lib_fontconfig);
    if (text->lib_pangocairo) dlclose(text->lib_pangocairo);
    if (text->lib_pango) dlclose(text->lib_pango);
    if (text->lib_cairo) dlclose(text->lib_cairo);
    if (text->lib_gobject) dlclose(text->lib_gobject);
    memset(text, 0, sizeof(*text));
}

static bool init_pango_dlopen(text_engine *text) {
    memset(text, 0, sizeof(*text));
    text->lib_pangocairo = dlopen("libpangocairo-1.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    text->lib_pango = dlopen("libpango-1.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    text->lib_cairo = dlopen("libcairo.so.2", RTLD_LAZY | RTLD_LOCAL);
    text->lib_gobject = dlopen("libgobject-2.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!text->lib_pangocairo || !text->lib_pango || !text->lib_cairo || !text->lib_gobject) {
        close_pango_dlopen(text);
        atomic_store(&pango_dlopen_state, -1);
        return false;
    }
#define LOAD_SYM(handle, field, sym)                                                  \
    do {                                                                              \
        *(void **)(&text->field) = dlsym(handle, sym);                                \
        if (!text->field) {                                                           \
            close_pango_dlopen(text);                                                 \
            atomic_store(&pango_dlopen_state, -1);                                    \
            return false;                                                             \
        }                                                                             \
    } while (0)
    LOAD_SYM(text->lib_pangocairo, pango_cairo_font_map_new, "pango_cairo_font_map_new");
    LOAD_SYM(text->lib_pangocairo, pango_cairo_context_set_resolution, "pango_cairo_context_set_resolution");
    LOAD_SYM(text->lib_pangocairo, pango_cairo_context_set_font_options, "pango_cairo_context_set_font_options");
    LOAD_SYM(text->lib_pango, pango_font_map_create_context, "pango_font_map_create_context");
    LOAD_SYM(text->lib_pango, pango_context_set_round_glyph_positions, "pango_context_set_round_glyph_positions");
    LOAD_SYM(text->lib_pango, pango_layout_new, "pango_layout_new");
    LOAD_SYM(text->lib_pango, pango_font_description_new, "pango_font_description_new");
    LOAD_SYM(text->lib_pango, pango_font_description_set_family, "pango_font_description_set_family");
    LOAD_SYM(text->lib_pango, pango_font_description_set_absolute_size, "pango_font_description_set_absolute_size");
    LOAD_SYM(text->lib_pango, pango_font_description_set_weight, "pango_font_description_set_weight");
    LOAD_SYM(text->lib_pango, pango_font_description_set_style, "pango_font_description_set_style");
    LOAD_SYM(text->lib_pango, pango_font_description_free, "pango_font_description_free");
    LOAD_SYM(text->lib_pango, pango_layout_set_font_description, "pango_layout_set_font_description");
    LOAD_SYM(text->lib_pango, pango_layout_set_text, "pango_layout_set_text");
    LOAD_SYM(text->lib_pango, pango_layout_get_extents, "pango_layout_get_extents");
    LOAD_SYM(text->lib_cairo, cairo_font_options_create, "cairo_font_options_create");
    LOAD_SYM(text->lib_cairo, cairo_font_options_set_hint_metrics, "cairo_font_options_set_hint_metrics");
    LOAD_SYM(text->lib_cairo, cairo_font_options_destroy, "cairo_font_options_destroy");
    LOAD_SYM(text->lib_gobject, g_object_unref, "g_object_unref");
#undef LOAD_SYM

    text->fonts = text->pango_cairo_font_map_new();
    if (!text->fonts) {
        close_pango_dlopen(text);
        atomic_store(&pango_dlopen_state, -1);
        return false;
    }
    /* Optional fontconfig fallback when system fonts.conf is missing. */
    text->lib_fontconfig = dlopen("libfontconfig.so.1", RTLD_LAZY | RTLD_LOCAL);
    text->lib_pangoft2 = dlopen("libpangoft2-1.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (text->lib_fontconfig && text->lib_pangoft2) {
        *(void **)(&text->fc_config_filename) = dlsym(text->lib_fontconfig, "FcConfigFilename");
        *(void **)(&text->fc_str_free) = dlsym(text->lib_fontconfig, "FcStrFree");
        *(void **)(&text->fc_config_create) = dlsym(text->lib_fontconfig, "FcConfigCreate");
        *(void **)(&text->fc_config_parse_memory) = dlsym(text->lib_fontconfig, "FcConfigParseAndLoadFromMemory");
        *(void **)(&text->fc_config_build_fonts) = dlsym(text->lib_fontconfig, "FcConfigBuildFonts");
        *(void **)(&text->fc_config_destroy) = dlsym(text->lib_fontconfig, "FcConfigDestroy");
        *(void **)(&text->pango_fc_font_map_set_config) = dlsym(text->lib_pangoft2, "pango_fc_font_map_set_config");
        if (text->fc_config_filename && text->fc_str_free && text->fc_config_create
            && text->fc_config_parse_memory && text->fc_config_build_fonts
            && text->fc_config_destroy && text->pango_fc_font_map_set_config) {
            unsigned char *filename = text->fc_config_filename(NULL);
            bool readable = false;
            if (filename) {
                readable = access((const char *)filename, R_OK) == 0;
                text->fc_str_free(filename);
            }
            if (!readable) {
                const unsigned char fallback[] =
                    "<fontconfig><dir>/usr/share/fonts</dir><dir>/usr/local/share/fonts</dir>"
                    "<dir prefix=\"xdg\">fonts</dir><dir>~/.fonts</dir>"
                    "<cachedir prefix=\"xdg\">fontconfig</cachedir>"
                    "<include ignore_missing=\"yes\" prefix=\"xdg\">fontconfig/fonts.conf</include>"
                    "<include ignore_missing=\"yes\" prefix=\"xdg\">fontconfig/conf.d</include>"
                    "<alias><family>sans-serif</family><prefer><family>DejaVu Sans</family></prefer></alias>"
                    "<alias><family>serif</family><prefer><family>DejaVu Serif</family></prefer></alias>"
                    "<alias><family>monospace</family><prefer><family>DejaVu Sans Mono</family></prefer></alias>"
                    "</fontconfig>";
                void *config = text->fc_config_create();
                if (config) {
                    if (text->fc_config_parse_memory(config, fallback, 1)
                        && text->fc_config_build_fonts(config)) {
                        text->pango_fc_font_map_set_config(text->fonts, config);
                    }
                    text->fc_config_destroy(config);
                }
            }
        }
    }
    text->context = text->pango_font_map_create_context(text->fonts);
    if (!text->context) {
        close_pango_dlopen(text);
        atomic_store(&pango_dlopen_state, -1);
        return false;
    }
    text->pango_cairo_context_set_resolution(text->context, 96.0);
    void *font_options = text->cairo_font_options_create();
    if (font_options) {
        text->cairo_font_options_set_hint_metrics(font_options, ETAF_CAIRO_HINT_METRICS_OFF);
        text->pango_cairo_context_set_font_options(text->context, font_options);
        text->cairo_font_options_destroy(font_options);
    }
    text->pango_context_set_round_glyph_positions(text->context, 0);
    text->layout = text->pango_layout_new(text->context);
    if (!text->layout) {
        close_pango_dlopen(text);
        atomic_store(&pango_dlopen_state, -1);
        return false;
    }
    text->ready = true;
    atomic_store(&pango_dlopen_state, 1);
    return true;
}
#endif

#ifdef ETAF_DOC_USE_PANGO
typedef struct {
    PangoFontMap *fonts;
    PangoContext *context;
    PangoLayout *layout;
} text_engine;

#ifdef ETAF_DOC_USE_FONTCONFIG
static void configure_fonts(PangoFontMap *fonts) {
    FcChar8 *filename = FcConfigFilename(NULL);
    if (filename) {
        bool readable = access((const char *)filename, R_OK) == 0;
        FcStrFree(filename);
        if (readable) return;
    }
    const FcChar8 fallback[] =
        "<fontconfig><dir>/usr/share/fonts</dir><dir>/usr/local/share/fonts</dir>"
        "<dir prefix=\"xdg\">fonts</dir><dir>~/.fonts</dir>"
        "<cachedir prefix=\"xdg\">fontconfig</cachedir>"
        "<include ignore_missing=\"yes\" prefix=\"xdg\">fontconfig/fonts.conf</include>"
        "<include ignore_missing=\"yes\" prefix=\"xdg\">fontconfig/conf.d</include>"
        "<alias><family>sans-serif</family><prefer><family>DejaVu Sans</family></prefer></alias>"
        "<alias><family>serif</family><prefer><family>DejaVu Serif</family></prefer></alias>"
        "<alias><family>monospace</family><prefer><family>DejaVu Sans Mono</family></prefer></alias>"
        "</fontconfig>";
    FcConfig *config = FcConfigCreate();
    if (config) {
        if (FcConfigParseAndLoadFromMemory(config, fallback, FcTrue) && FcConfigBuildFonts(config)) {
            pango_fc_font_map_set_config(PANGO_FC_FONT_MAP(fonts), config);
        }
        FcConfigDestroy(config);
    }
}
#endif
#endif

#ifdef ETAF_DOC_USE_CORETEXT
/* Preserve CSS font-family order for both the primary face and CJK fallbacks. */
static CTFontRef find_font(const char *family, double size, int32_t style) {
    if (!family) family = "sans-serif";
    CFStringRef names = CFStringCreateWithCString(NULL, family, kCFStringEncodingUTF8);
    if (!names) return NULL;
    CFArrayRef families = CFStringCreateArrayBySeparatingStrings(NULL, names, CFSTR(","));
    CFRelease(names);
    if (!families) return NULL;
    const void *key = kCTFontFamilyNameAttribute;
    CFSetRef mandatory = CFSetCreate(NULL, &key, 1, &kCFTypeSetCallBacks);
    CFMutableArrayRef cascade = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    CTFontSymbolicTraits traits =
        (style & 1 ? kCTFontBoldTrait : 0) | (style & 2 ? kCTFontItalicTrait : 0);
    CFNumberRef trait_number = CFNumberCreate(NULL, kCFNumberSInt32Type, &traits);
    CFDictionaryRef font_traits = NULL;
    if (trait_number) {
        const void *trait_key = kCTFontSymbolicTrait;
        const void *trait_value = trait_number;
        font_traits = CFDictionaryCreate(
            NULL, &trait_key, &trait_value, 1,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }
    CTFontRef font = NULL;
    if (mandatory && font_traits) {
        for (CFIndex i = 0; i < CFArrayGetCount(families); i++) {
            CFStringRef entry = (CFStringRef)CFArrayGetValueAtIndex(families, i);
            if (!entry) continue;
            CFMutableStringRef name = CFStringCreateMutableCopy(NULL, 0, entry);
            if (!name) continue;
            CFStringTrimWhitespace(name);
            CFStringRef resolved = name;
            if (CFStringCompare(name, CFSTR("sans-serif"), kCFCompareCaseInsensitive) == 0) {
                resolved = CFSTR("Helvetica");
            } else if (CFStringCompare(name, CFSTR("serif"), kCFCompareCaseInsensitive) == 0) {
                resolved = CFSTR("Times");
            } else if (CFStringCompare(name, CFSTR("monospace"), kCFCompareCaseInsensitive) == 0) {
                resolved = CFSTR("Menlo");
            }
            const void *keys[] = {kCTFontFamilyNameAttribute, kCTFontTraitsAttribute};
            const void *values[] = {resolved, font_traits};
            CFDictionaryRef attributes = CFDictionaryCreate(
                NULL, keys, values, 2,
                &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            if (attributes) {
                CTFontDescriptorRef request = CTFontDescriptorCreateWithAttributes(attributes);
                if (request) {
                    CTFontDescriptorRef match =
                        CTFontDescriptorCreateMatchingFontDescriptor(request, mandatory);
                    if (match) {
                        if (!font) font = CTFontCreateWithFontDescriptor(match, size, NULL);
                        if (cascade) CFArrayAppendValue(cascade, match);
                        CFRelease(match);
                    }
                    CFRelease(request);
                }
                CFRelease(attributes);
            }
            CFRelease(name);
        }
    }
    if (mandatory) CFRelease(mandatory);
    if (families) CFRelease(families);
    if (font_traits) CFRelease(font_traits);
    if (trait_number) CFRelease(trait_number);
    if (!font) font = CTFontCreateWithName(CFSTR("Helvetica"), size, NULL);
    if (font && traits) {
        CTFontRef variant = CTFontCreateCopyWithSymbolicTraits(font, size, NULL, traits, traits);
        if (variant) {
            CFRelease(font);
            font = variant;
        }
    }
    if (font && cascade && CFArrayGetCount(cascade) > 0) {
        const void *cascade_key = kCTFontCascadeListAttribute;
        const void *value = cascade;
        CFDictionaryRef attributes = CFDictionaryCreate(
            NULL, &cascade_key, &value, 1,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (attributes) {
            CTFontDescriptorRef descriptor = CTFontDescriptorCreateWithAttributes(attributes);
            if (descriptor) {
                CTFontRef combined = CTFontCreateCopyWithAttributes(font, size, NULL, descriptor);
                if (combined) {
                    CFRelease(font);
                    font = combined;
                }
                CFRelease(descriptor);
            }
            CFRelease(attributes);
        }
    }
    if (cascade) CFRelease(cascade);
    return font;
}
#endif

#ifdef ETAF_DOC_USE_WIN32_GDI
typedef struct {
    HDC hdc;
} text_engine;

static int CALLBACK win32_font_enum_cb(const LOGFONTW *lf, const TEXTMETRICW *tm,
                                       DWORD font_type, LPARAM lparam) {
    (void)lf;
    (void)tm;
    (void)font_type;
    *(bool *)lparam = true;
    return 0;
}

static bool win32_font_exists(HDC hdc, const wchar_t *face) {
    LOGFONTW query;
    memset(&query, 0, sizeof(query));
    query.lfCharSet = DEFAULT_CHARSET;
    wcsncpy(query.lfFaceName, face, LF_FACESIZE - 1);
    bool found = false;
    EnumFontFamiliesExW(hdc, &query, win32_font_enum_cb, (LPARAM)&found, 0);
    return found;
}

static void win32_find_face(HDC hdc, const char *family, wchar_t out[LF_FACESIZE]) {
    const char *p = family ? family : "";
    while (*p) {
        while (*p == ' ' || *p == '\t' || *p == ',' || *p == '"' || *p == '\'') p++;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != ',') p++;
        const char *end = p;
        while (end > start && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '"' || end[-1] == '\'')) {
            end--;
        }
        size_t len = (size_t)(end - start);
        if (len > 0) {
            wchar_t candidate[LF_FACESIZE];
            bool mapped = false;
            if (len == 10 && _strnicmp(start, "sans-serif", 10) == 0) {
                wcscpy(candidate, L"Segoe UI");
                mapped = true;
            } else if (len == 5 && _strnicmp(start, "serif", 5) == 0) {
                wcscpy(candidate, L"Georgia");
                mapped = true;
            } else if (len == 9 && _strnicmp(start, "monospace", 9) == 0) {
                wcscpy(candidate, L"Consolas");
                mapped = true;
            }
            if (!mapped) {
                int wlen = MultiByteToWideChar(CP_UTF8, 0, start, (int)len,
                                               candidate, LF_FACESIZE - 1);
                if (wlen <= 0) continue;
                candidate[wlen] = L'\0';
            }
            if (win32_font_exists(hdc, candidate)) {
                wcsncpy(out, candidate, LF_FACESIZE - 1);
                out[LF_FACESIZE - 1] = L'\0';
                return;
            }
        }
    }
    wcsncpy(out, L"Segoe UI", LF_FACESIZE - 1);
    out[LF_FACESIZE - 1] = L'\0';
}
#endif

#if defined(ETAF_DOC_USE_PANGO) || defined(ETAF_DOC_USE_PANGO_DLOPEN) || defined(ETAF_DOC_USE_CORETEXT) || defined(ETAF_DOC_USE_WIN32_GDI)
static double estimate_text_width(const char *label, size_t length, double size, int32_t style) {
    double units = 0.0;
    size_t i = 0;
    while (i < length) {
        unsigned char c = (unsigned char)label[i];
        if (c < 0x80) {
            units += (style & 4) ? 0.6 : 0.58;
            i += 1;
        } else if ((c & 0xE0) == 0xC0 && i + 1 < length) {
            units += 0.65;
            i += 2;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < length) {
            units += 1.0;
            i += 3;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < length) {
            units += 1.0;
            i += 4;
        } else {
            units += 0.6;
            i += 1;
        }
    }
    if (style & 1) units *= 1.05;
    return units * size;
}

static JSValue measure_text(JSContext *context, JSValueConst this_value,
                            int argc, JSValueConst *args) {
    (void)this_value;
    if (argc != 4) {
        return JS_ThrowTypeError(context, "Expected text, size, style and font family");
    }
    double size;
    int32_t style;
    if (JS_ToFloat64(context, &size, args[1]) || JS_ToInt32(context, &style, args[2])) {
        return JS_EXCEPTION;
    }
    if (!(size > 0 && size <= 4000)) {
        return JS_ThrowRangeError(context, "Invalid text size");
    }
    size_t length;
    const char *label = JS_ToCStringLen(context, &length, args[0]);
    if (!label) return JS_EXCEPTION;
    const char *family = JS_ToCString(context, args[3]);
    if (!family) {
        JS_FreeCString(context, label);
        return JS_EXCEPTION;
    }
    double width = -1.0;
    if (length == 0) {
        width = 0.0;
    } else {
#ifdef ETAF_DOC_USE_PANGO_DLOPEN
    text_engine *text = JS_GetContextOpaque(context);
    if (text && text->layout && length <= (size_t)INT_MAX) {
        void *font = text->pango_font_description_new();
        if (font) {
            text->pango_font_description_set_family(font, family);
            text->pango_font_description_set_absolute_size(font, size * ETAF_PANGO_SCALE);
            text->pango_font_description_set_weight(
                font, style & 1 ? ETAF_PANGO_WEIGHT_BOLD : ETAF_PANGO_WEIGHT_NORMAL);
            text->pango_font_description_set_style(
                font, style & 2 ? ETAF_PANGO_STYLE_ITALIC : ETAF_PANGO_STYLE_NORMAL);
            text->pango_layout_set_font_description(text->layout, font);
            text->pango_layout_set_text(text->layout, label, (int)length);
            etaf_pango_rect logical = {0, 0, 0, 0};
            text->pango_layout_get_extents(text->layout, NULL, &logical);
            text->pango_font_description_free(font);
            width = (double)logical.width / ETAF_PANGO_SCALE;
        }
    }
#elif defined(ETAF_DOC_USE_PANGO)
    text_engine *text = JS_GetContextOpaque(context);
    if (text && text->layout && length <= (size_t)INT_MAX) {
        PangoFontDescription *font = pango_font_description_new();
        if (font) {
            pango_font_description_set_family(font, family);
            pango_font_description_set_absolute_size(font, size * PANGO_SCALE);
            pango_font_description_set_weight(font, style & 1 ? PANGO_WEIGHT_BOLD : PANGO_WEIGHT_NORMAL);
            pango_font_description_set_style(font, style & 2 ? PANGO_STYLE_ITALIC : PANGO_STYLE_NORMAL);
            pango_layout_set_font_description(text->layout, font);
            pango_layout_set_text(text->layout, label, (int)length);
            PangoRectangle logical = {0, 0, 0, 0};
            pango_layout_get_extents(text->layout, NULL, &logical);
            pango_font_description_free(font);
            width = (double)logical.width / PANGO_SCALE;
        }
    }
#elif defined(ETAF_DOC_USE_WIN32_GDI)
    text_engine *text = JS_GetContextOpaque(context);
    if (text && text->hdc && length <= (size_t)INT_MAX) {
        int scale = (size <= 512.0) ? 16 : 1;
        LOGFONTW lf;
        memset(&lf, 0, sizeof(lf));
        lf.lfHeight = -(LONG)(size * (double)scale + 0.5);
        lf.lfWeight = (style & 1) ? FW_BOLD : FW_NORMAL;
        lf.lfItalic = (style & 2) ? TRUE : FALSE;
        lf.lfCharSet = DEFAULT_CHARSET;
        lf.lfQuality = DEFAULT_QUALITY;
        win32_find_face(text->hdc, family, lf.lfFaceName);
        HFONT hfont = CreateFontIndirectW(&lf);
        if (hfont) {
            wchar_t stack_buf[256];
            wchar_t *heap_buf = NULL;
            wchar_t *wbuf = stack_buf;
            int wlen = MultiByteToWideChar(CP_UTF8, 0, label, (int)length, NULL, 0);
            if (wlen > 0) {
                if (wlen > (int)(sizeof(stack_buf) / sizeof(stack_buf[0]))) {
                    heap_buf = malloc((size_t)wlen * sizeof(wchar_t));
                    wbuf = heap_buf;
                }
                if (wbuf && MultiByteToWideChar(CP_UTF8, 0, label, (int)length, wbuf, wlen) == wlen) {
                    HGDIOBJ old = SelectObject(text->hdc, hfont);
                    SIZE sz = {0, 0};
                    if (GetTextExtentPoint32W(text->hdc, wbuf, wlen, &sz)) {
                        width = (double)sz.cx / (double)scale;
                    }
                    SelectObject(text->hdc, old);
                }
                free(heap_buf);
            }
            DeleteObject(hfont);
        }
    }
#else
    CFStringRef string = CFStringCreateWithBytes(
        NULL, (const UInt8 *)label, (CFIndex)length, kCFStringEncodingUTF8, false);
    CTFontRef font = string ? find_font(family, size, style) : NULL;
    if (string && font) {
        const void *key = kCTFontAttributeName;
        const void *value = font;
        CFDictionaryRef attributes = CFDictionaryCreate(
            NULL, &key, &value, 1,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFAttributedStringRef attributed = attributes
            ? CFAttributedStringCreate(NULL, string, attributes)
            : NULL;
        CTLineRef line = attributed
            ? CTLineCreateWithAttributedString(attributed)
            : NULL;
        if (line) {
            width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
            CFRelease(line);
        }
        if (attributed) CFRelease(attributed);
        if (attributes) CFRelease(attributes);
    }
    if (font) CFRelease(font);
    if (string) CFRelease(string);
#endif
    }
    if (width < 0.0) {
        width = estimate_text_width(label, length, size, style);
    }
    JS_FreeCString(context, family);
    JS_FreeCString(context, label);
    return JS_NewFloat64(context, width);
}
#endif

static void free_job(job *item) {
    free(item->kind);
    free(item->source);
    free(item->options);
    free(item->output);
    free(item);
}

static void complete(job *item, char *json) {
    if (atomic_load_explicit(&engine.abandoned, memory_order_acquire)) {
        free(json);
        free_job(item);
        return;
    }
    result *output = item->output;
    item->output = NULL;
    output->id = item->id;
    output->json = json ? json : failure("memory", "Not enough memory for the render result");
    output->next = NULL;
    etaf_mutex_lock(&engine.mutex);
    engine.active = NULL;
    if (engine.done_tail) engine.done_tail->next = output;
    else engine.done_head = output;
    engine.done_tail = output;
    int notify_fd = atomic_load_explicit(&engine.stopping, memory_order_acquire)
        ? -1
        : engine.notify_fd;
    etaf_mutex_unlock(&engine.mutex);
    if (notify_fd >= 0) {
        ptrdiff_t written = (ptrdiff_t)etaf_write_fd(notify_fd, ".", 1);
        (void)written;
    }
    free_job(item);
}

static JSContext *init_js_context(JSRuntime *runtime, void *text_opaque,
                                  JSValue *render_out, char **error_out) {
    *render_out = JS_UNDEFINED;
    *error_out = NULL;
    if (!runtime) {
        *error_out = strdup("Could not create the JavaScript runtime");
        return NULL;
    }
    engine.timed_out = false;
    engine.deadline = milliseconds() + 15000;
    JSContext *context = JS_NewContext(runtime);
    if (!context) {
        *error_out = strdup("Could not create the JavaScript runtime");
        return NULL;
    }
#if defined(ETAF_DOC_USE_PANGO) || defined(ETAF_DOC_USE_PANGO_DLOPEN) || defined(ETAF_DOC_USE_WIN32_GDI)
    if (text_opaque) {
        JS_SetContextOpaque(context, text_opaque);
        JSValue global = JS_GetGlobalObject(context);
        JS_SetPropertyStr(
            context, global, "__etafDocMeasureText",
            JS_NewCFunction(context, measure_text, "__etafDocMeasureText", 4));
        JS_FreeValue(context, global);
    }
#elif defined(ETAF_DOC_USE_CORETEXT)
    (void)text_opaque;
    {
        JSValue global = JS_GetGlobalObject(context);
        JS_SetPropertyStr(
            context, global, "__etafDocMeasureText",
            JS_NewCFunction(context, measure_text, "__etafDocMeasureText", 4));
        JS_FreeValue(context, global);
    }
#else
    (void)text_opaque;
#endif
    if (!atomic_load_explicit(&engine.stopping, memory_order_acquire)) {
        JSValue value = JS_Eval(
            context, (const char *)etaf_doc_pele_bundle, etaf_doc_pele_bundle_len,
            "pele.global.js", JS_EVAL_TYPE_GLOBAL);
        if (JS_IsException(value)) *error_out = exception_message(context);
        JS_FreeValue(context, value);
    }
    if (!*error_out && !atomic_load_explicit(&engine.stopping, memory_order_acquire)) {
        JSValue value = JS_Eval(
            context, (const char *)etaf_doc_bridge_bundle, etaf_doc_bridge_bundle_len,
            "bridge.js", JS_EVAL_TYPE_GLOBAL);
        if (JS_IsException(value)) *error_out = exception_message(context);
        JS_FreeValue(context, value);
    }
    if (!*error_out && !atomic_load_explicit(&engine.stopping, memory_order_acquire)) {
        JSValue global = JS_GetGlobalObject(context);
        *render_out = JS_GetPropertyStr(context, global, "__etafDocRender");
        JS_FreeValue(context, global);
        if (!JS_IsFunction(context, *render_out)) {
            *error_out = strdup("etaf-doc render entry point is missing");
        }
    }
    return context;
}

static void run_worker(void) {
#ifndef _WIN32
    sigset_t signals;
    sigemptyset(&signals);
    sigaddset(&signals, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &signals, NULL);
#endif

    JSRuntime *runtime = JS_NewRuntime();
    JSContext *context = NULL;
#if defined(ETAF_DOC_USE_PANGO) || defined(ETAF_DOC_USE_PANGO_DLOPEN) || defined(ETAF_DOC_USE_WIN32_GDI)
    text_engine text = {0};
#endif
    void *text_opaque = NULL;
    JSValue render = JS_UNDEFINED;
    char *initialization_error = NULL;
    bool mathjax_loaded = false;
    char *mathjax_error = NULL;

    if (runtime) {
        JS_SetMemoryLimit(runtime, MEMORY_LIMIT);
        JS_SetMaxStackSize(runtime, 4u * 1024u * 1024u);
        JS_SetInterruptHandler(runtime, interrupted, NULL);
#ifdef ETAF_DOC_USE_PANGO_DLOPEN
        if (init_pango_dlopen(&text)) text_opaque = &text;
#elif defined(ETAF_DOC_USE_PANGO)
        text.fonts = pango_cairo_font_map_new();
        if (text.fonts) {
#ifdef ETAF_DOC_USE_FONTCONFIG
            configure_fonts(text.fonts);
#endif
            text.context = pango_font_map_create_context(text.fonts);
        }
        if (text.context) {
            pango_cairo_context_set_resolution(text.context, 96.0);
            cairo_font_options_t *font_options = cairo_font_options_create();
            if (font_options) {
                cairo_font_options_set_hint_metrics(font_options, CAIRO_HINT_METRICS_OFF);
                pango_cairo_context_set_font_options(text.context, font_options);
                cairo_font_options_destroy(font_options);
            }
            pango_context_set_round_glyph_positions(text.context, false);
            text.layout = pango_layout_new(text.context);
        }
        if (text.layout) text_opaque = &text;
#elif defined(ETAF_DOC_USE_WIN32_GDI)
        text.hdc = CreateCompatibleDC(NULL);
        if (text.hdc) text_opaque = &text;
#endif
    }
    context = init_js_context(runtime, text_opaque, &render, &initialization_error);

    for (;;) {
        if (atomic_load_explicit(&engine.abandoned, memory_order_acquire)) break;
        etaf_mutex_lock(&engine.mutex);
        while (!engine.head && !atomic_load_explicit(&engine.stopping, memory_order_acquire)) {
            etaf_cond_wait(&engine.condition, &engine.mutex);
        }
        if (atomic_load_explicit(&engine.stopping, memory_order_acquire)) {
            etaf_mutex_unlock(&engine.mutex);
            break;
        }
        job *item = engine.head;
        engine.head = item->next;
        if (!engine.head) engine.tail = NULL;
        engine.active = item;
        etaf_mutex_unlock(&engine.mutex);

        char *json = NULL;
        if (atomic_load_explicit(&engine.stopping, memory_order_acquire)
            || atomic_load_explicit(&item->cancelled, memory_order_acquire)) {
            json = failure("cancelled", "Rendering was cancelled");
        } else if (initialization_error) {
            json = failure("engine", initialization_error);
        } else {
            /* Lazily initialize MathJax only when the first math job arrives so
             * diagram-only documents pay zero startup cost for TeX tables. */
            if (strcmp(item->kind, "math") == 0 && !mathjax_loaded && !mathjax_error) {
                engine.timed_out = false;
                engine.deadline = milliseconds() + 15000;
                JSValue mj = JS_Eval(
                    context, (const char *)etaf_doc_mathjax_bundle, etaf_doc_mathjax_bundle_len,
                    "mathjax-tex-svg.global.js", JS_EVAL_TYPE_GLOBAL);
                if (JS_IsException(mj)) {
                    bool stopping = atomic_load_explicit(&engine.stopping, memory_order_acquire);
                    bool cancelled = atomic_load_explicit(&item->cancelled, memory_order_acquire);
                    if (!stopping && !cancelled) {
                        mathjax_error = exception_message(context);
                    } else {
                        JSValue ignored = JS_GetException(context);
                        JS_FreeValue(context, ignored);
                        if (!stopping) {
                            /* Recreate JSContext so partial MathJax eval never taints later jobs. */
                            JS_FreeValue(context, render);
                            render = JS_UNDEFINED;
                            JS_FreeContext(context);
                            context = NULL;
                            JS_RunGC(runtime);
                            free(initialization_error);
                            initialization_error = NULL;
                            context = init_js_context(
                                runtime, text_opaque, &render, &initialization_error);
                        }
                    }
                } else {
                    mathjax_loaded = true;
                }
                JS_FreeValue(context, mj);
            }
            if (atomic_load_explicit(&engine.stopping, memory_order_acquire)
                || atomic_load_explicit(&item->cancelled, memory_order_acquire)) {
                json = failure("cancelled", "Rendering was cancelled");
            } else if (initialization_error) {
                json = failure("engine", initialization_error);
            } else if (strcmp(item->kind, "math") == 0 && mathjax_error) {
                json = failure("engine", mathjax_error);
            } else {
                engine.timed_out = false;
                engine.deadline = milliseconds() + item->timeout;
                JSValue args[] = {
                    JS_NewStringLen(context, item->kind, item->kind_len),
                    JS_NewStringLen(context, item->source, item->source_len),
                    JS_NewStringLen(context, item->options, item->options_len)
                };
                JSValue value =
                    (JS_IsException(args[0]) || JS_IsException(args[1]) || JS_IsException(args[2]))
                    ? JS_EXCEPTION
                    : JS_Call(context, render, JS_UNDEFINED, 3, args);
                JS_FreeValue(context, args[0]);
                JS_FreeValue(context, args[1]);
                JS_FreeValue(context, args[2]);
                if (JS_IsException(value)) {
                    char *message = exception_message(context);
                    bool was_cancelled =
                        atomic_load_explicit(&engine.stopping, memory_order_acquire)
                        || atomic_load_explicit(&item->cancelled, memory_order_acquire);
                    const char *code = was_cancelled
                        ? "cancelled"
                        : (engine.timed_out ? "timeout" : "engine");
                    const char *err_text = was_cancelled
                        ? "Rendering was cancelled"
                        : (engine.timed_out
                           ? "Rendering exceeded its time limit"
                           : (message ? message : "JavaScript engine failed"));
                    json = failure(code, err_text);
                    free(message);
                } else {
                    const char *res_text = JS_ToCString(context, value);
                    if (res_text) {
                        json = strdup(res_text);
                        JS_FreeCString(context, res_text);
                    } else {
                        char *message = exception_message(context);
                        json = failure("engine", message ? message : "Could not read the result");
                        free(message);
                    }
                }
                JS_FreeValue(context, value);
                if (!atomic_load_explicit(&engine.stopping, memory_order_acquire)) {
                    engine.deadline = milliseconds() + 10000;
                    JS_RunGC(runtime);
                }
            }
        }
        complete(item, json);
    }

    if (context) {
        JS_FreeValue(context, render);
        JS_FreeContext(context);
    }
#ifdef ETAF_DOC_USE_PANGO_DLOPEN
    close_pango_dlopen(&text);
#elif defined(ETAF_DOC_USE_PANGO)
    if (text.layout) g_object_unref(text.layout);
    if (text.context) g_object_unref(text.context);
    if (text.fonts) g_object_unref(text.fonts);
#elif defined(ETAF_DOC_USE_WIN32_GDI)
    if (text.hdc) DeleteDC(text.hdc);
#endif
    if (runtime) JS_FreeRuntime(runtime);
    free(initialization_error);
    free(mathjax_error);

    if (!atomic_load_explicit(&engine.abandoned, memory_order_acquire)) {
        etaf_mutex_lock(&engine.mutex);
        engine.exited = true;
        etaf_cond_signal(&engine.exit_cond);
        etaf_mutex_unlock(&engine.mutex);
    }
}

#ifdef _WIN32
static unsigned __stdcall worker_entry(void *unused) {
    (void)unused;
    run_worker();
    return 0;
}
#else
static void *worker_entry(void *unused) {
    (void)unused;
    run_worker();
    return NULL;
}
#endif

static bool pending_exit(emacs_env *env) {
    return env->non_local_exit_check(env) != emacs_funcall_exit_return;
}

static emacs_value signal_error(emacs_env *env, const char *message) {
    if (pending_exit(env)) return NULL;
    emacs_value text = env->make_string(env, message, (ptrdiff_t)strlen(message));
    if (pending_exit(env)) return NULL;
    emacs_value list_sym = env->intern(env, "list");
    if (pending_exit(env)) return NULL;
    emacs_value data = env->funcall(env, list_sym, 1, &text);
    if (pending_exit(env)) return NULL;
    emacs_value err_sym = env->intern(env, "error");
    if (pending_exit(env)) return NULL;
    env->non_local_exit_signal(env, err_sym, data);
    return NULL;
}

static char *copy_string(emacs_env *env, emacs_value value, size_t limit, size_t *length) {
    ptrdiff_t size = 0;
    if (!env->copy_string_contents(env, value, NULL, &size) || pending_exit(env)) return NULL;
    if (size < 1 || (size_t)size > limit + 1) {
        signal_error(env, "etaf-doc typeset input exceeds its size limit");
        return NULL;
    }
    char *text = malloc((size_t)size);
    if (!text) {
        signal_error(env, "Not enough memory for the typeset request");
        return NULL;
    }
    if (!env->copy_string_contents(env, value, text, &size) || pending_exit(env)) {
        free(text);
        return NULL;
    }
    *length = (size_t)size - 1;
    return text;
}

static int start_worker(void) {
    if (atomic_load_explicit(&engine.abandoned, memory_order_acquire)) return 1;
    if (engine.running) return 0;
#if !defined(_WIN32) && !defined(__APPLE__)
    if (!engine.exit_cond_inited) {
        pthread_condattr_t attr;
        if (pthread_condattr_init(&attr) == 0) {
#ifdef CLOCK_MONOTONIC
            engine.exit_cond_monotonic =
                (pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) == 0);
#endif
            if (pthread_cond_init(&engine.exit_cond, &attr) == 0) {
                engine.exit_cond_inited = true;
            }
            pthread_condattr_destroy(&attr);
        }
    }
#endif
    etaf_mutex_lock(&engine.mutex);
    engine.exited = false;
    atomic_store_explicit(&engine.stopping, false, memory_order_release);
    etaf_mutex_unlock(&engine.mutex);
#ifdef _WIN32
    uintptr_t handle = _beginthreadex(NULL, 8u * 1024u * 1024u, worker_entry, NULL, 0, NULL);
    if (!handle) return 1;
    engine.thread = (HANDLE)handle;
    engine.running = true;
    return 0;
#else
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setstacksize(&attributes, 8u * 1024u * 1024u);
    int error = pthread_create(&engine.thread, &attributes, worker_entry, NULL);
    pthread_attr_destroy(&attributes);
    if (!error) engine.running = true;
    return error;
#endif
}

static emacs_value submit(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs;
    (void)data;
    intmax_t id = env->extract_integer(env, args[0]);
    if (pending_exit(env)) return NULL;
    intmax_t timeout = env->extract_integer(env, args[4]);
    if (pending_exit(env)) return NULL;
    if (id < 1 || timeout < 1 || timeout > 60000) {
        return signal_error(env, "Invalid etaf-doc typeset request id or timeout");
    }

    job *item = calloc(1, sizeof(*item));
    if (!item) return signal_error(env, "Not enough memory for the typeset request");
    item->output = calloc(1, sizeof(*item->output));
    if (!item->output) {
        free_job(item);
        return signal_error(env, "Not enough memory for the typeset result");
    }
    item->id = id;
    item->timeout = (int)timeout;
    atomic_init(&item->cancelled, false);
    item->kind = copy_string(env, args[1], 32, &item->kind_len);
    if (item->kind) item->source = copy_string(env, args[2], INPUT_LIMIT, &item->source_len);
    if (item->source) item->options = copy_string(env, args[3], OPTIONS_LIMIT, &item->options_len);
    if (!item->kind || !item->source || !item->options) {
        free_job(item);
        return pending_exit(env) ? NULL : env->intern(env, "nil");
    }
    if (start_worker()) {
        free_job(item);
        return signal_error(env, "Could not start the etaf-doc typeset worker thread");
    }

    etaf_mutex_lock(&engine.mutex);
    if (engine.pending >= MAX_PENDING) {
        etaf_mutex_unlock(&engine.mutex);
        free_job(item);
        return signal_error(env, "etaf-doc typeset request queue is full");
    }
    engine.pending++;
    if (engine.tail) engine.tail->next = item;
    else engine.head = item;
    engine.tail = item;
    etaf_cond_signal(&engine.condition);
    etaf_mutex_unlock(&engine.mutex);
    return env->intern(env, "t");
}

static emacs_value poll_result(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs;
    (void)args;
    (void)data;
    etaf_mutex_lock(&engine.mutex);
    result *item = engine.done_head;
    if (item) {
        engine.done_head = item->next;
        if (!engine.done_head) engine.done_tail = NULL;
        engine.pending--;
    }
    etaf_mutex_unlock(&engine.mutex);
    if (!item) return env->intern(env, "nil");
    const char *json = item->json
        ? item->json
        : "{\"ok\":false,\"error\":{\"code\":\"memory\",\"message\":\"Not enough memory\"}}";
    emacs_value id_val = env->make_integer(env, item->id);
    emacs_value json_val = pending_exit(env)
        ? NULL
        : env->make_string(env, json, (ptrdiff_t)strlen(json));
    free(item->json);
    free(item);
    if (pending_exit(env)) return NULL;
    emacs_value list_sym = env->intern(env, "list");
    if (pending_exit(env)) return NULL;
    emacs_value values[] = { id_val, json_val };
    return env->funcall(env, list_sym, 2, values);
}

static emacs_value cancel(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs;
    (void)data;
    intmax_t id = env->extract_integer(env, args[0]);
    if (pending_exit(env)) return NULL;
    etaf_mutex_lock(&engine.mutex);
    if (engine.active && engine.active->id == id) {
        atomic_store_explicit(&engine.active->cancelled, true, memory_order_release);
    }
    for (job *item = engine.head; item; item = item->next) {
        if (item->id == id) {
            atomic_store_explicit(&item->cancelled, true, memory_order_release);
        }
    }
    etaf_mutex_unlock(&engine.mutex);
    return env->intern(env, "nil");
}

static emacs_value set_channel(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs;
    (void)data;
    int fd = env->open_channel(env, args[0]);
    if (pending_exit(env)) return NULL;
    if (fd < 0) return signal_error(env, "Could not open the etaf-doc completion channel");
#ifndef _WIN32
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        etaf_close_fd(fd);
        return signal_error(env, "Could not configure the etaf-doc completion channel");
    }
#endif
    etaf_mutex_lock(&engine.mutex);
    if (engine.notify_fd >= 0) etaf_close_fd(engine.notify_fd);
    engine.notify_fd = fd;
    etaf_mutex_unlock(&engine.mutex);
    return env->intern(env, "t");
}

static void stop_worker_impl(bool bounded) {
    if (!engine.running) return;
    etaf_mutex_lock(&engine.mutex);
    atomic_store_explicit(&engine.stopping, true, memory_order_release);
    if (engine.active) {
        atomic_store_explicit(&engine.active->cancelled, true, memory_order_release);
    }
    etaf_cond_signal(&engine.condition);
    etaf_mutex_unlock(&engine.mutex);
#ifdef _WIN32
    DWORD wait_ms = bounded ? 1000u : INFINITE;
    if (WaitForSingleObject(engine.thread, wait_ms) == WAIT_OBJECT_0) {
        CloseHandle(engine.thread);
        engine.thread = NULL;
    } else {
        atomic_store_explicit(&engine.abandoned, true, memory_order_release);
        CloseHandle(engine.thread);
        engine.thread = NULL;
        engine.running = false;
        return;
    }
#else
    if (bounded) {
        etaf_mutex_lock(&engine.mutex);
        double limit_ms = milliseconds() + 1000.0;
        while (!engine.exited) {
            double rem_ms = limit_ms - milliseconds();
            if (rem_ms <= 0.0) break;
            int64_t rem_ns = (int64_t)(rem_ms * 1000000.0);
            if (rem_ns < 1000000LL) rem_ns = 1000000LL;
#ifdef __APPLE__
            struct timespec rel;
            rel.tv_sec = (time_t)(rem_ns / 1000000000LL);
            rel.tv_nsec = (long)(rem_ns % 1000000000LL);
            pthread_cond_timedwait_relative_np(&engine.exit_cond, &engine.mutex, &rel);
#else
            struct timespec until;
            clockid_t clk = engine.exit_cond_monotonic ? CLOCK_MONOTONIC : CLOCK_REALTIME;
            clock_gettime(clk, &until);
            until.tv_sec += (time_t)(rem_ns / 1000000000LL);
            until.tv_nsec += (long)(rem_ns % 1000000000LL);
            if (until.tv_nsec >= 1000000000L) {
                until.tv_sec += 1;
                until.tv_nsec -= 1000000000L;
            }
            pthread_cond_timedwait(&engine.exit_cond, &engine.mutex, &until);
#endif
        }
        bool joined = engine.exited;
        if (!joined) {
            atomic_store_explicit(&engine.abandoned, true, memory_order_release);
        }
        etaf_mutex_unlock(&engine.mutex);
        if (!joined) {
            /* Do not hang process teardown if an OS/font call blocks past the budget. */
            pthread_detach(engine.thread);
            engine.running = false;
            return;
        }
    }
    pthread_join(engine.thread, NULL);
#endif
    while (engine.head) {
        job *next = engine.head->next;
        free_job(engine.head);
        engine.head = next;
    }
    while (engine.done_head) {
        result *next = engine.done_head->next;
        free(engine.done_head->json);
        free(engine.done_head);
        engine.done_head = next;
    }
    engine.tail = NULL;
    engine.done_tail = NULL;
    engine.active = NULL;
    engine.pending = 0;
    engine.running = false;
}

static void stop_worker_atexit(void) {
    stop_worker_impl(true);
}

static emacs_value shutdown_engine(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs;
    (void)args;
    (void)data;
    stop_worker_impl(false);
    etaf_mutex_lock(&engine.mutex);
    if (engine.notify_fd >= 0) etaf_close_fd(engine.notify_fd);
    engine.notify_fd = -1;
    etaf_mutex_unlock(&engine.mutex);
    return env->intern(env, "nil");
}

static emacs_value engine_info(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
    (void)nargs;
    (void)args;
    (void)data;
#ifdef ETAF_DOC_USE_CORETEXT
    const char *backend = "coretext";
#elif defined(ETAF_DOC_USE_WIN32_GDI)
    const char *backend = "gdi";
#elif defined(ETAF_DOC_USE_PANGO_DLOPEN)
    int dl_state = atomic_load(&pango_dlopen_state);
    const char *backend = dl_state > 0 ? "pango" : (dl_state < 0 ? "estimate" : "pango-dlopen");
#elif defined(ETAF_DOC_USE_PANGO)
    const char *backend = "pango";
#else
    const char *backend = "estimate";
#endif
    static const char *const keys[4] = {
        ":engine", ":pele", ":mathjax", ":text-backend"
    };
    const char *vals[4] = { "quickjs", "1.13.0", "3.2.2", backend };
    emacs_value items[8];
    for (int i = 0; i < 4; i++) {
        items[i * 2] = env->intern(env, keys[i]);
        if (pending_exit(env)) return NULL;
        items[i * 2 + 1] = env->make_string(env, vals[i], (ptrdiff_t)strlen(vals[i]));
        if (pending_exit(env)) return NULL;
    }
    emacs_value list_sym = env->intern(env, "list");
    if (pending_exit(env)) return NULL;
    return env->funcall(env, list_sym, 8, items);
}

static void bind_function(emacs_env *env, const char *name, ptrdiff_t arity,
                          emacs_value (*function)(emacs_env *, ptrdiff_t, emacs_value *, void *),
                          const char *doc) {
    if (pending_exit(env)) return;
    emacs_value sym = env->intern(env, name);
    if (pending_exit(env)) return;
    emacs_value fn = env->make_function(env, arity, arity, function, doc, NULL);
    if (pending_exit(env)) return;
    emacs_value fset_sym = env->intern(env, "fset");
    if (pending_exit(env)) return;
    emacs_value args[] = { sym, fn };
    env->funcall(env, fset_sym, 2, args);
}

EXPORT int emacs_module_init(struct emacs_runtime *runtime) {
    if (runtime->size < (ptrdiff_t)sizeof(*runtime)) return 1;
    emacs_env *env = runtime->get_environment(runtime);
    if ((size_t)env->size < sizeof(*env)) return 2;
    bind_function(
        env, "etaf-doc--native-submit", 5, submit,
        "Submit ID, KIND (\"mermaid\" or \"math\"), SOURCE, OPTIONS-JSON and TIMEOUT-MS.");
    bind_function(
        env, "etaf-doc--native-poll", 0, poll_result,
        "Return the next (ID JSON) result, or nil without blocking.");
    bind_function(
        env, "etaf-doc--native-cancel", 1, cancel,
        "Cancel a queued or active native typeset request ID.");
    bind_function(
        env, "etaf-doc--native-channel", 1, set_channel,
        "Attach Emacs pipe PROCESS for completion wakeups without spawning a child process.");
    bind_function(
        env, "etaf-doc--native-shutdown", 0, shutdown_engine,
        "Stop the native worker thread and release queued work and JS runtime memory.");
    bind_function(
        env, "etaf-doc--native-info", 0, engine_info,
        "Return metadata plist describing the loaded native typesetting engine.");
    if (pending_exit(env)) return 1;
    emacs_value feature = env->intern(env, "etaf-doc-typeset-native");
    if (pending_exit(env)) return 1;
    emacs_value provide_sym = env->intern(env, "provide");
    if (pending_exit(env)) return 1;
    env->funcall(env, provide_sym, 1, &feature);
    if (pending_exit(env)) return 1;
    atexit(stop_worker_atexit);
    return 0;
}
