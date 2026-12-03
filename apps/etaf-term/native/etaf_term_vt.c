/* etaf_term_vt.c --- libghostty-vt native Emacs dynamic module for etaf-term
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Runs PTY I/O and libghostty-vt stream parsing on a dedicated worker thread,
 * signals Emacs over an optional non-blocking Unix domain socket, and serves
 * dirty-row runs + semantic prompt / progress / status / OSC events to Lisp
 * using libghostty-vt's two-phase lock-minimal RenderState API.
 */

#if defined(__APPLE__)
#  define _DARWIN_C_SOURCE 1
#else
#  define _GNU_SOURCE 1
#endif

#include <emacs-module.h>
#include <ghostty/vt.h>

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#if defined(__APPLE__)
#  include <util.h>
#else
#  include <pty.h>
#endif

int plugin_is_GPL_compatible;

#define ETAF_TERM_VT_ABI_VERSION 1
#define ETAF_TERM_MAX_EVENTS 256
#define ETAF_TERM_DEFAULT_SCROLLBACK_BYTES (32u * 1024u * 1024u)

/* ---- Event queue (protected by session mutex) ---- */

typedef enum {
  EVT_PROMPT = 1,
  EVT_PROGRESS = 2,
  EVT_STATUS = 3,
  EVT_NOTIFY = 4,
  EVT_OSC = 5,
  EVT_BELL = 6,
  EVT_RESET = 7,
} EtafTermEventKind;

typedef struct EtafTermEvent {
  struct EtafTermEvent *next;
  EtafTermEventKind kind;
  int a;
  int b;
  int c;
  bool flag;
  char *s1;
  char *s2;
  char *s3;
  char *s4;
} EtafTermEvent;

typedef struct {
  GhosttyTerminal term;
  GhosttyRenderState render_state;
  GhosttyRenderStateRowIterator row_iter;
  GhosttyRenderStateRowCells row_cells;
  GhosttyKeyEncoder key_encoder;
  GhosttyKeyEvent key_event;

  pthread_mutex_t mu;
  pthread_t worker;
  bool has_worker;
  bool closed;

  int pty_fd;
  pid_t child_pid;
  int stop_pipe[2];
  int wake_fd;
  atomic_bool wake_pending;

  bool alive;
  bool has_exit_code;
  int exit_code;
  bool render_hold;
  bool force_full;
  bool dirty_meta;

  char *title;
  char *pwd;

  size_t cmd_plain_start;
  bool has_cmd_start;

  EtafTermEvent *evt_head;
  EtafTermEvent *evt_tail;
  size_t evt_count;
} EtafTermSession;

/* ---- String & event helpers ---- */

static char *dup_gstr(GhosttyString s) {
  if (!s.ptr || s.len == 0) return NULL;
  char *out = (char *)malloc(s.len + 1);
  if (!out) return NULL;
  memcpy(out, s.ptr, s.len);
  out[s.len] = '\0';
  return out;
}

static void free_events(EtafTermEvent *e) {
  while (e) {
    EtafTermEvent *next = e->next;
    free(e->s1);
    free(e->s2);
    free(e->s3);
    free(e->s4);
    free(e);
    e = next;
  }
}

/* Caller must hold s->mu. */
static void push_event_locked(EtafTermSession *s, EtafTermEvent *ev) {
  if (!ev) return;
  if (s->evt_count >= ETAF_TERM_MAX_EVENTS && s->evt_head) {
    EtafTermEvent *old = s->evt_head;
    s->evt_head = old->next;
    if (!s->evt_head) s->evt_tail = NULL;
    old->next = NULL;
    free_events(old);
    s->evt_count--;
  }
  ev->next = NULL;
  if (s->evt_tail) {
    s->evt_tail->next = ev;
  } else {
    s->evt_head = ev;
  }
  s->evt_tail = ev;
  s->evt_count++;
  s->dirty_meta = true;
}

static void signal_emacs(EtafTermSession *s) {
  if (s->wake_fd < 0) return;
  bool expected = false;
  if (atomic_compare_exchange_strong(&s->wake_pending, &expected, true)) {
    uint8_t b = 1;
    ssize_t n = write(s->wake_fd, &b, 1);
    (void)n;
  }
}

static void write_all_nonblock_fd(int fd, const uint8_t *data, size_t len) {
  if (fd < 0 || !data || len == 0) return;
  size_t off = 0;
  int spins = 0;
  while (off < len && spins < 32) {
    ssize_t w = write(fd, data + off, len - off);
    if (w > 0) {
      off += (size_t)w;
      spins = 0;
    } else if (w < 0 && errno == EINTR) {
      continue;
    } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      struct pollfd pfd = { .fd = fd, .events = POLLOUT };
      poll(&pfd, 1, 5);
      spins++;
    } else {
      break;
    }
  }
}

/* ---- libghostty-vt callbacks (invoked synchronously inside vt_write under s->mu) ---- */

static void cb_write_pty(GhosttyTerminal term, void *ud, const uint8_t *data, size_t len) {
  (void)term;
  EtafTermSession *s = (EtafTermSession *)ud;
  if (s && s->pty_fd >= 0 && data && len > 0) {
    write_all_nonblock_fd(s->pty_fd, data, len);
  }
}

static void cb_bell(GhosttyTerminal term, void *ud) {
  (void)term;
  EtafTermSession *s = (EtafTermSession *)ud;
  EtafTermEvent *ev = (EtafTermEvent *)calloc(1, sizeof(*ev));
  if (ev) {
    ev->kind = EVT_BELL;
    push_event_locked(s, ev);
  }
}

static void cb_title_changed(GhosttyTerminal term, void *ud) {
  EtafTermSession *s = (EtafTermSession *)ud;
  GhosttyString str = {0};
  if (ghostty_terminal_get(term, GHOSTTY_TERMINAL_DATA_TITLE, &str) == GHOSTTY_SUCCESS) {
    free(s->title);
    s->title = dup_gstr(str);
    s->dirty_meta = true;
  }
}

static void cb_pwd_changed(GhosttyTerminal term, void *ud) {
  EtafTermSession *s = (EtafTermSession *)ud;
  GhosttyString str = {0};
  if (ghostty_terminal_get(term, GHOSTTY_TERMINAL_DATA_PWD, &str) == GHOSTTY_SUCCESS) {
    free(s->pwd);
    s->pwd = dup_gstr(str);
    s->dirty_meta = true;
  }
}

static void cb_render_hold(GhosttyTerminal term, void *ud, bool held) {
  (void)term;
  EtafTermSession *s = (EtafTermSession *)ud;
  s->render_hold = held;
  s->dirty_meta = true;
}

static uint8_t *format_plain_locked(GhosttyTerminal term, size_t *out_len) {
  *out_len = 0;
  GhosttyFormatter fmt = NULL;
  if (ghostty_formatter_terminal_new(NULL, &fmt, term) != GHOSTTY_SUCCESS) {
    return NULL;
  }
  bool unwrap = true;
  ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap);
  uint8_t *buf = NULL;
  size_t len = 0;
  if (ghostty_formatter_format_alloc(fmt, NULL, &buf, &len) != GHOSTTY_SUCCESS) {
    buf = NULL;
    len = 0;
  }
  ghostty_formatter_free(fmt);
  *out_len = len;
  return buf;
}

static void cb_semantic_prompt(GhosttyTerminal term, void *ud,
                               const GhosttyTerminalSemanticPrompt *p) {
  if (!p) return;
  EtafTermSession *s = (EtafTermSession *)ud;
  EtafTermEvent *ev = (EtafTermEvent *)calloc(1, sizeof(*ev));
  if (!ev) return;
  ev->kind = EVT_PROMPT;
  ev->a = (int)p->kind;
  ev->b = (int)p->prompt_kind;
  ev->flag = p->has_exit_code;
  ev->c = (int)p->exit_code;
  ev->s1 = dup_gstr(p->command);
  ev->s2 = dup_gstr(p->error);
  if (p->kind == GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START) {
    size_t len = 0;
    uint8_t *buf = format_plain_locked(term, &len);
    s->cmd_plain_start = len;
    s->has_cmd_start = true;
    if (buf) ghostty_free(NULL, buf, len);
  } else if (p->kind == GHOSTTY_SEMANTIC_PROMPT_COMMAND_END && s->has_cmd_start) {
    size_t len = 0;
    uint8_t *buf = format_plain_locked(term, &len);
    s->has_cmd_start = false;
    if (buf && len > 0) {
      size_t start = (s->cmd_plain_start <= len) ? s->cmd_plain_start : 0;
      size_t slice = len - start;
      if (slice > 262144) slice = 262144;
      char *copy = (char *)malloc(slice + 1);
      if (copy) {
        memcpy(copy, buf + start, slice);
        copy[slice] = '\0';
        ev->s3 = copy;
      }
    }
    if (buf) ghostty_free(NULL, buf, len);
  }
  push_event_locked(s, ev);
}

static void cb_progress(GhosttyTerminal term, void *ud,
                        const GhosttyTerminalProgressReport *rep) {
  (void)term;
  if (!rep) return;
  EtafTermSession *s = (EtafTermSession *)ud;
  EtafTermEvent *ev = (EtafTermEvent *)calloc(1, sizeof(*ev));
  if (!ev) return;
  ev->kind = EVT_PROGRESS;
  ev->a = (int)rep->state;
  ev->b = (int)rep->progress;
  push_event_locked(s, ev);
}

static void cb_program_status(GhosttyTerminal term, void *ud,
                              const GhosttyTerminalProgramStatus *st) {
  (void)term;
  if (!st) return;
  EtafTermSession *s = (EtafTermSession *)ud;
  EtafTermEvent *ev = (EtafTermEvent *)calloc(1, sizeof(*ev));
  if (!ev) return;
  ev->kind = EVT_STATUS;
  ev->a = (int)st->state;
  ev->b = (int)st->kind;
  ev->c = (int)st->progress;
  ev->s1 = dup_gstr(st->id);
  ev->s2 = dup_gstr(st->app);
  ev->s3 = dup_gstr(st->title);
  ev->s4 = dup_gstr(st->message);
  push_event_locked(s, ev);
}

static void cb_desktop_notify(GhosttyTerminal term, void *ud,
                              const GhosttyTerminalDesktopNotification *n) {
  (void)term;
  if (!n) return;
  EtafTermSession *s = (EtafTermSession *)ud;
  EtafTermEvent *ev = (EtafTermEvent *)calloc(1, sizeof(*ev));
  if (!ev) return;
  ev->kind = EVT_NOTIFY;
  ev->s1 = dup_gstr(n->title);
  ev->s2 = dup_gstr(n->body);
  push_event_locked(s, ev);
}

static void cb_unknown_seq(GhosttyTerminal term, void *ud,
                           const GhosttyTerminalUnknownSequence *seq) {
  (void)term;
  if (!seq || seq->tag != GHOSTTY_TERMINAL_UNKNOWN_SEQUENCE_OSC) return;
  EtafTermSession *s = (EtafTermSession *)ud;
  EtafTermEvent *ev = (EtafTermEvent *)calloc(1, sizeof(*ev));
  if (!ev) return;
  ev->kind = EVT_OSC;
  ev->s1 = dup_gstr(seq->value.osc.content);
  push_event_locked(s, ev);
}

static void cb_reset(GhosttyTerminal term, void *ud) {
  (void)term;
  EtafTermSession *s = (EtafTermSession *)ud;
  free(s->title);
  s->title = NULL;
  free(s->pwd);
  s->pwd = NULL;
  s->force_full = true;
  EtafTermEvent *ev = (EtafTermEvent *)calloc(1, sizeof(*ev));
  if (ev) {
    ev->kind = EVT_RESET;
    push_event_locked(s, ev);
  }
}

/* ---- Worker thread ---- */

static void *worker_main(void *arg) {
  EtafTermSession *s = (EtafTermSession *)arg;
  uint8_t buf[65536];
  struct pollfd fds[2];
  fds[0].fd = s->pty_fd;
  fds[0].events = POLLIN;
  fds[1].fd = s->stop_pipe[0];
  fds[1].events = POLLIN;

  for (;;) {
    int rc = poll(fds, 2, -1);
    if (rc < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (fds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
      break;
    }
    if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
      bool got_data = false;
      bool eof = false;
      for (int burst = 0; burst < 16; burst++) {
        ssize_t n = read(s->pty_fd, buf, sizeof(buf));
        if (n > 0) {
          pthread_mutex_lock(&s->mu);
          ghostty_terminal_vt_write(s->term, buf, (size_t)n);
          pthread_mutex_unlock(&s->mu);
          got_data = true;
        } else if (n == 0) {
          eof = true;
          break;
        } else {
          if (errno == EINTR) continue;
          if (errno == EAGAIN || errno == EWOULDBLOCK) break;
          eof = true;
          break;
        }
      }
      if (got_data) {
        signal_emacs(s);
      }
      if (eof) break;
    }
  }

  /* Reap child process if spawned. */
  if (s->child_pid > 0) {
    int status = 0;
    pid_t w = waitpid(s->child_pid, &status, WNOHANG);
    if (w == 0) {
      /* Give child a brief window to exit after PTY EOF. */
      for (int i = 0; i < 20 && w == 0; i++) {
        usleep(5000);
        w = waitpid(s->child_pid, &status, WNOHANG);
      }
    }
    pthread_mutex_lock(&s->mu);
    s->alive = false;
    if (w == s->child_pid) {
      s->has_exit_code = true;
      if (WIFEXITED(status)) {
        s->exit_code = WEXITSTATUS(status);
      } else if (WIFSIGNALED(status)) {
        s->exit_code = 128 + WTERMSIG(status);
      }
    }
    s->dirty_meta = true;
    pthread_mutex_unlock(&s->mu);
    signal_emacs(s);
  }
  return NULL;
}

/* ---- Session lifecycle ---- */

static void session_stop_and_close(EtafTermSession *s) {
  if (!s || s->closed) return;
  s->closed = true;

  if (s->stop_pipe[1] >= 0) {
    uint8_t b = 1;
    ssize_t n = write(s->stop_pipe[1], &b, 1);
    (void)n;
  }
  if (s->child_pid > 0) {
    kill(-s->child_pid, SIGHUP);
    kill(s->child_pid, SIGHUP);
  }
  if (s->has_worker) {
    pthread_join(s->worker, NULL);
    s->has_worker = false;
  }
  if (s->child_pid > 0) {
    int status = 0;
    if (waitpid(s->child_pid, &status, WNOHANG) == 0) {
      usleep(20000);
      if (waitpid(s->child_pid, &status, WNOHANG) == 0) {
        kill(-s->child_pid, SIGKILL);
        waitpid(s->child_pid, &status, 0);
      }
    }
    s->child_pid = -1;
  }
  if (s->pty_fd >= 0) {
    close(s->pty_fd);
    s->pty_fd = -1;
  }
  if (s->stop_pipe[0] >= 0) {
    close(s->stop_pipe[0]);
    s->stop_pipe[0] = -1;
  }
  if (s->stop_pipe[1] >= 0) {
    close(s->stop_pipe[1]);
    s->stop_pipe[1] = -1;
  }
  if (s->wake_fd >= 0) {
    close(s->wake_fd);
    s->wake_fd = -1;
  }
  s->alive = false;
}

static void session_finalizer(void *ptr) {
  EtafTermSession *s = (EtafTermSession *)ptr;
  if (!s) return;
  session_stop_and_close(s);
  if (s->key_event) ghostty_key_event_free(s->key_event);
  if (s->key_encoder) ghostty_key_encoder_free(s->key_encoder);
  if (s->row_cells) ghostty_render_state_row_cells_free(s->row_cells);
  if (s->row_iter) ghostty_render_state_row_iterator_free(s->row_iter);
  if (s->render_state) ghostty_render_state_free(s->render_state);
  if (s->term) ghostty_terminal_free(s->term);
  free(s->title);
  free(s->pwd);
  free_events(s->evt_head);
  pthread_mutex_destroy(&s->mu);
  free(s);
}

static EtafTermSession *session_create_core(uint16_t cols, uint16_t rows,
                                            size_t scrollback_lines) {
  if (cols == 0) cols = 80;
  if (rows == 0) rows = 24;
  EtafTermSession *s = (EtafTermSession *)calloc(1, sizeof(*s));
  if (!s) return NULL;
  s->pty_fd = -1;
  s->child_pid = -1;
  s->stop_pipe[0] = -1;
  s->stop_pipe[1] = -1;
  s->wake_fd = -1;
  atomic_init(&s->wake_pending, false);
  pthread_mutex_init(&s->mu, NULL);

  if (ghostty_terminal_new(NULL, &s->term, cols, rows) != GHOSTTY_SUCCESS ||
      ghostty_render_state_new(NULL, &s->render_state) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_iterator_new(NULL, &s->row_iter) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_cells_new(NULL, &s->row_cells) != GHOSTTY_SUCCESS ||
      ghostty_key_encoder_new(NULL, &s->key_encoder) != GHOSTTY_SUCCESS ||
      ghostty_key_event_new(NULL, &s->key_event) != GHOSTTY_SUCCESS) {
    session_finalizer(s);
    return NULL;
  }

  size_t max_bytes = ETAF_TERM_DEFAULT_SCROLLBACK_BYTES;
  size_t max_lines = scrollback_lines > 0 ? scrollback_lines : 10000;
  size_t unknown_max = 2048;
  GhosttyString tn = { .ptr = (const uint8_t *)"xterm-256color", .len = 14 };

  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_USERDATA, s);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (const void *)cb_write_pty);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_BELL, (const void *)cb_bell);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, (const void *)cb_title_changed);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_PWD_CHANGED, (const void *)cb_pwd_changed);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, (const void *)cb_render_hold);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, (const void *)cb_semantic_prompt);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, (const void *)cb_progress);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, (const void *)cb_program_status);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, (const void *)cb_desktop_notify);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_UNKNOWN_MAX_BYTES, &unknown_max);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_UNKNOWN_SEQUENCE, (const void *)cb_unknown_seq);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_RESET, (const void *)cb_reset);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &max_bytes);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &max_lines);
  ghostty_terminal_set(s->term, GHOSTTY_TERMINAL_OPT_TERMINFO_NAME, &tn);

  s->force_full = true;
  return s;
}

/* ---- Emacs value helpers ---- */

static emacs_value Qnil, Qt;

static emacs_value sym(emacs_env *env, const char *name) {
  return env->intern(env, name);
}

static emacs_value make_str_or_nil(emacs_env *env, const char *s) {
  if (!s) return Qnil;
  return env->make_string(env, s, (ptrdiff_t)strlen(s));
}

static char *copy_emacs_str(emacs_env *env, emacs_value val, size_t *out_len) {
  if (!env->is_not_nil(env, val)) {
    if (out_len) *out_len = 0;
    return NULL;
  }
  ptrdiff_t size = 0;
  if (!env->copy_string_contents(env, val, NULL, &size)) return NULL;
  char *buf = (char *)malloc((size_t)size);
  if (!buf) return NULL;
  if (!env->copy_string_contents(env, val, buf, &size)) {
    free(buf);
    return NULL;
  }
  if (out_len) *out_len = size > 0 ? (size_t)(size - 1) : 0;
  return buf;
}

static emacs_value make_list(emacs_env *env, size_t n, emacs_value *items) {
  if (n == 0) return Qnil;
  return env->funcall(env, sym(env, "list"), (ptrdiff_t)n, items);
}

static EtafTermSession *get_session(emacs_env *env, emacs_value arg) {
  EtafTermSession *s = (EtafTermSession *)env->get_user_ptr(env, arg);
  if (!s) {
    emacs_value msg = env->make_string(env, "Invalid etaf-term-vt handle", 27);
    env->non_local_exit_signal(env, sym(env, "error"), make_list(env, 1, &msg));
  }
  return s;
}

/* Encode GhosttyStyleColor as a single fixnum:
 * -1 = default, 0..255 = palette index, 0x1000000 | RRGGBB = 24-bit RGB. */
static int64_t encode_style_color(GhosttyStyleColor c) {
  switch (c.tag) {
    case GHOSTTY_STYLE_COLOR_PALETTE:
      return (int64_t)c.value.palette;
    case GHOSTTY_STYLE_COLOR_RGB:
      return (int64_t)(0x1000000u |
                       ((uint32_t)c.value.rgb.r << 16) |
                       ((uint32_t)c.value.rgb.g << 8) |
                       (uint32_t)c.value.rgb.b);
    default:
      return -1;
  }
}

/* ---- Dynamic UTF-8 run accumulator ---- */

typedef struct {
  char *data;
  size_t len;
  size_t cap;
} StrBuf;

static void sb_append(StrBuf *sb, const char *p, size_t n) {
  if (n == 0) return;
  if (sb->len + n > sb->cap) {
    size_t ncap = sb->cap ? sb->cap * 2 : 256;
    while (ncap < sb->len + n) ncap *= 2;
    char *nd = (char *)realloc(sb->data, ncap);
    if (!nd) return;
    sb->data = nd;
    sb->cap = ncap;
  }
  memcpy(sb->data + sb->len, p, n);
  sb->len += n;
}

static emacs_value build_row_runs(emacs_env *env, GhosttyRenderStateRowCells cells) {
  emacs_value runs_rev = Qnil;
  emacs_value Fcons = sym(env, "cons");
  emacs_value Fnreverse = sym(env, "nreverse");
  emacs_value Flist = sym(env, "list");

  StrBuf sb = {0};
  bool have_run = false;
  int64_t cur_fg = -1, cur_bg = -1, cur_ul = -1;
  uint16_t cur_flags = 0;

  while (ghostty_render_state_row_cells_next(cells)) {
    GhosttyCell raw = 0;
    ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);

    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
    if (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL) {
      continue;
    }

    GhosttyStyle st;
    ghostty_style_default(&st);
    bool has_styling = false;
    ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &has_styling);
    if (has_styling) {
      ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &st);
    }

    int64_t fg = encode_style_color(st.fg_color);
    int64_t bg = encode_style_color(st.bg_color);
    int64_t ul = encode_style_color(st.underline_color);
    uint16_t flags = st.flags;

    /* Background-only cells carry bg inside the cell content tag. */
    GhosttyCellContentTag ctag = GHOSTTY_CELL_CONTENT_CODEPOINT;
    ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CONTENT_TAG, &ctag);
    if (ctag == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
      GhosttyColorPaletteIndex idx = 0;
      if (ghostty_cell_get(raw, GHOSTTY_CELL_DATA_COLOR_PALETTE, &idx) == GHOSTTY_SUCCESS) {
        bg = (int64_t)idx;
      }
    } else if (ctag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) {
      GhosttyColorRgb rgb = {0};
      if (ghostty_cell_get(raw, GHOSTTY_CELL_DATA_COLOR_RGB, &rgb) == GHOSTTY_SUCCESS) {
        bg = (int64_t)(0x1000000u | ((uint32_t)rgb.r << 16) | ((uint32_t)rgb.g << 8) | (uint32_t)rgb.b);
      }
    }

    /* Extract UTF-8 grapheme cluster or space for empty/spacer cell. */
    uint8_t utf8_stack[64];
    const char *glyph_ptr = " ";
    size_t glyph_len = 1;
    uint8_t *utf8_heap = NULL;

    if (wide != GHOSTTY_CELL_WIDE_SPACER_HEAD &&
        (ctag == GHOSTTY_CELL_CONTENT_CODEPOINT || ctag == GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME)) {
      GhosttyBuffer gbuf = { .ptr = utf8_stack, .cap = sizeof(utf8_stack), .len = 0 };
      GhosttyResult gr = ghostty_render_state_row_cells_get(
          cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &gbuf);
      if (gr == GHOSTTY_OUT_OF_SPACE && gbuf.len > 0) {
        utf8_heap = (uint8_t *)malloc(gbuf.len);
        if (utf8_heap) {
          gbuf.ptr = utf8_heap;
          gbuf.cap = gbuf.len;
          gr = ghostty_render_state_row_cells_get(
              cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &gbuf);
        }
      }
      if (gr == GHOSTTY_SUCCESS && gbuf.len > 0) {
        /* Sanitize NUL/control bytes that shouldn't break single-line Ebox text. */
        if (gbuf.len == 1 && (gbuf.ptr[0] == '\0' || gbuf.ptr[0] == '\n' ||
                              gbuf.ptr[0] == '\r' || gbuf.ptr[0] == '\t')) {
          glyph_ptr = " ";
          glyph_len = 1;
        } else {
          glyph_ptr = (const char *)gbuf.ptr;
          glyph_len = gbuf.len;
        }
      }
    }

    if (have_run && (fg != cur_fg || bg != cur_bg || ul != cur_ul || flags != cur_flags)) {
      emacs_value item_args[5] = {
        env->make_string(env, sb.data ? sb.data : "", (ptrdiff_t)sb.len),
        env->make_integer(env, cur_fg),
        env->make_integer(env, cur_bg),
        env->make_integer(env, cur_ul),
        env->make_integer(env, cur_flags),
      };
      emacs_value run = env->funcall(env, Flist, 5, item_args);
      emacs_value cargs[2] = { run, runs_rev };
      runs_rev = env->funcall(env, Fcons, 2, cargs);
      sb.len = 0;
    }

    have_run = true;
    cur_fg = fg;
    cur_bg = bg;
    cur_ul = ul;
    cur_flags = flags;
    sb_append(&sb, glyph_ptr, glyph_len);
    free(utf8_heap);
  }

  if (have_run && sb.len > 0) {
    emacs_value item_args[5] = {
      env->make_string(env, sb.data, (ptrdiff_t)sb.len),
      env->make_integer(env, cur_fg),
      env->make_integer(env, cur_bg),
      env->make_integer(env, cur_ul),
      env->make_integer(env, cur_flags),
    };
    emacs_value run = env->funcall(env, Flist, 5, item_args);
    emacs_value cargs[2] = { run, runs_rev };
    runs_rev = env->funcall(env, Fcons, 2, cargs);
  }

  free(sb.data);
  if (!env->is_not_nil(env, runs_rev)) return Qnil;
  return env->funcall(env, Fnreverse, 1, &runs_rev);
}

static emacs_value build_events_list(emacs_env *env, EtafTermEvent *head) {
  emacs_value rev = Qnil;
  emacs_value Fcons = sym(env, "cons");
  emacs_value Fnreverse = sym(env, "nreverse");

  for (EtafTermEvent *e = head; e; e = e->next) {
    emacs_value item = Qnil;
    switch (e->kind) {
      case EVT_PROMPT: {
        const char *kname = "unknown";
        if (e->a == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START) kname = "prompt-start";
        else if (e->a == GHOSTTY_SEMANTIC_PROMPT_INPUT_START) kname = "input-start";
        else if (e->a == GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START) kname = "output-start";
        else if (e->a == GHOSTTY_SEMANTIC_PROMPT_COMMAND_END) kname = "command-end";
        const char *pkname = "primary";
        if (e->b == GHOSTTY_SEMANTIC_PROMPT_PROMPT_RIGHT) pkname = "right";
        else if (e->b == GHOSTTY_SEMANTIC_PROMPT_PROMPT_CONTINUATION) pkname = "continuation";
        else if (e->b == GHOSTTY_SEMANTIC_PROMPT_PROMPT_SECONDARY) pkname = "secondary";
        emacs_value a[15] = {
          sym(env, "prompt"),
          sym(env, ":kind"), sym(env, kname),
          sym(env, ":prompt-kind"), sym(env, pkname),
          sym(env, ":has-exit"), e->flag ? Qt : Qnil,
          sym(env, ":exit"), env->make_integer(env, e->c),
          sym(env, ":command"), make_str_or_nil(env, e->s1),
          sym(env, ":error"), make_str_or_nil(env, e->s2),
          sym(env, ":output"), make_str_or_nil(env, e->s3),
        };
        item = make_list(env, 15, a);
        break;
      }
      case EVT_PROGRESS: {
        const char *sname = "remove";
        if (e->a == GHOSTTY_TERMINAL_PROGRESS_STATE_SET) sname = "set";
        else if (e->a == GHOSTTY_TERMINAL_PROGRESS_STATE_ERROR) sname = "error";
        else if (e->a == GHOSTTY_TERMINAL_PROGRESS_STATE_INDETERMINATE) sname = "indeterminate";
        else if (e->a == GHOSTTY_TERMINAL_PROGRESS_STATE_PAUSE) sname = "pause";
        emacs_value a[5] = {
          sym(env, "progress"),
          sym(env, ":state"), sym(env, sname),
          sym(env, ":value"), env->make_integer(env, e->b),
        };
        item = make_list(env, 5, a);
        break;
      }
      case EVT_STATUS: {
        const char *sname = "idle";
        if (e->a == GHOSTTY_PROGRAM_STATUS_STATE_WORKING) sname = "working";
        else if (e->a == GHOSTTY_PROGRAM_STATUS_STATE_DONE) sname = "done";
        else if (e->a == GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED) sname = "blocked";
        else if (e->a == GHOSTTY_PROGRAM_STATUS_STATE_ERROR) sname = "error";
        else if (e->a == GHOSTTY_PROGRAM_STATUS_STATE_CLEAR) sname = "clear";
        const char *kname = "none";
        if (e->b == GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION) kname = "permission";
        else if (e->b == GHOSTTY_PROGRAM_STATUS_KIND_QUESTION) kname = "question";
        else if (e->b == GHOSTTY_PROGRAM_STATUS_KIND_AUTH) kname = "auth";
        emacs_value a[15] = {
          sym(env, "status"),
          sym(env, ":state"), sym(env, sname),
          sym(env, ":kind"), sym(env, kname),
          sym(env, ":progress"), env->make_integer(env, e->c),
          sym(env, ":id"), make_str_or_nil(env, e->s1),
          sym(env, ":app"), make_str_or_nil(env, e->s2),
          sym(env, ":title"), make_str_or_nil(env, e->s3),
          sym(env, ":message"), make_str_or_nil(env, e->s4),
        };
        item = make_list(env, 15, a);
        break;
      }
      case EVT_NOTIFY: {
        emacs_value a[5] = {
          sym(env, "notify"),
          sym(env, ":title"), make_str_or_nil(env, e->s1),
          sym(env, ":body"), make_str_or_nil(env, e->s2),
        };
        item = make_list(env, 5, a);
        break;
      }
      case EVT_OSC: {
        emacs_value a[3] = {
          sym(env, "osc"),
          sym(env, ":content"), make_str_or_nil(env, e->s1),
        };
        item = make_list(env, 3, a);
        break;
      }
      case EVT_BELL: {
        emacs_value a[1] = { sym(env, "bell") };
        item = make_list(env, 1, a);
        break;
      }
      case EVT_RESET: {
        emacs_value a[1] = { sym(env, "reset") };
        item = make_list(env, 1, a);
        break;
      }
    }
    if (env->is_not_nil(env, item)) {
      emacs_value cargs[2] = { item, rev };
      rev = env->funcall(env, Fcons, 2, cargs);
    }
  }
  if (!env->is_not_nil(env, rev)) return Qnil;
  return env->funcall(env, Fnreverse, 1, &rev);
}

/* ---- Exported Emacs functions ---- */

static emacs_value F_abi_version(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)nargs; (void)args; (void)data;
  return env->make_integer(env, ETAF_TERM_VT_ABI_VERSION);
}

static emacs_value F_version(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)nargs; (void)args; (void)data;
  const char *ver = "libghostty-vt 1.0.2";
  return env->make_string(env, ver, (ptrdiff_t)strlen(ver));
}

static emacs_value F_create_headless(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)data;
  int64_t cols = env->extract_integer(env, args[0]);
  int64_t rows = env->extract_integer(env, args[1]);
  int64_t sb = (nargs >= 3 && env->is_not_nil(env, args[2])) ? env->extract_integer(env, args[2]) : 10000;
  if (cols < 1) cols = 80;
  if (rows < 1) rows = 24;
  if (sb < 0) sb = 0;

  EtafTermSession *s = session_create_core((uint16_t)cols, (uint16_t)rows, (size_t)sb);
  if (!s) {
    emacs_value msg = env->make_string(env, "Failed to create libghostty-vt terminal", 39);
    env->non_local_exit_signal(env, sym(env, "error"), make_list(env, 1, &msg));
    return Qnil;
  }
  s->alive = true;
  return env->make_user_ptr(env, session_finalizer, s);
}

/* (etaf-term-vt-spawn cols rows program args cwd env-list scrollback wake-sock) */
static emacs_value F_spawn(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)data;
  int64_t cols = env->extract_integer(env, args[0]);
  int64_t rows = env->extract_integer(env, args[1]);
  if (cols < 1) cols = 80;
  if (rows < 1) rows = 24;

  char *program = copy_emacs_str(env, args[2], NULL);
  if (!program || program[0] == '\0') {
    free(program);
    program = strdup("/bin/zsh");
  }

  /* Extract argv list. */
  emacs_value Flength = sym(env, "length");
  emacs_value Fnth = sym(env, "nth");
  int64_t arg_count = env->is_not_nil(env, args[3])
      ? env->extract_integer(env, env->funcall(env, Flength, 1, &args[3])) : 0;
  char **argv = (char **)calloc((size_t)arg_count + 2, sizeof(char *));
  argv[0] = strdup(program);
  for (int64_t i = 0; i < arg_count; i++) {
    emacs_value idx = env->make_integer(env, i);
    emacs_value call_args[2] = { idx, args[3] };
    emacs_value item = env->funcall(env, Fnth, 2, call_args);
    argv[i + 1] = copy_emacs_str(env, item, NULL);
    if (!argv[i + 1]) argv[i + 1] = strdup("");
  }
  argv[arg_count + 1] = NULL;

  char *cwd = (nargs >= 5) ? copy_emacs_str(env, args[4], NULL) : NULL;

  /* Extract extra env "KEY=VAL" list. */
  int64_t env_count = (nargs >= 6 && env->is_not_nil(env, args[5]))
      ? env->extract_integer(env, env->funcall(env, Flength, 1, &args[5])) : 0;
  char **extra_env = NULL;
  if (env_count > 0) {
    extra_env = (char **)calloc((size_t)env_count, sizeof(char *));
    for (int64_t i = 0; i < env_count; i++) {
      emacs_value idx = env->make_integer(env, i);
      emacs_value call_args[2] = { idx, args[5] };
      emacs_value item = env->funcall(env, Fnth, 2, call_args);
      extra_env[i] = copy_emacs_str(env, item, NULL);
    }
  }

  int64_t sb = (nargs >= 7 && env->is_not_nil(env, args[6])) ? env->extract_integer(env, args[6]) : 10000;
  char *wake_path = (nargs >= 8) ? copy_emacs_str(env, args[7], NULL) : NULL;

  EtafTermSession *s = session_create_core((uint16_t)cols, (uint16_t)rows, (size_t)(sb > 0 ? sb : 0));
  if (!s) goto fail_alloc;

  if (pipe(s->stop_pipe) != 0) goto fail_pipe;
  fcntl(s->stop_pipe[0], F_SETFL, O_NONBLOCK);
  fcntl(s->stop_pipe[1], F_SETFL, O_NONBLOCK);
  fcntl(s->stop_pipe[0], F_SETFD, FD_CLOEXEC);
  fcntl(s->stop_pipe[1], F_SETFD, FD_CLOEXEC);

  /* Optional Unix domain wakeup socket to Emacs server process. */
  if (wake_path && wake_path[0] != '\0') {
    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock >= 0) {
      struct sockaddr_un addr;
      memset(&addr, 0, sizeof(addr));
      addr.sun_family = AF_UNIX;
      strncpy(addr.sun_path, wake_path, sizeof(addr.sun_path) - 1);
      if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        fcntl(sock, F_SETFL, O_NONBLOCK);
        fcntl(sock, F_SETFD, FD_CLOEXEC);
        s->wake_fd = sock;
      } else {
        close(sock);
      }
    }
  }

  struct winsize ws;
  memset(&ws, 0, sizeof(ws));
  ws.ws_col = (unsigned short)cols;
  ws.ws_row = (unsigned short)rows;
  ws.ws_xpixel = (unsigned short)(cols * 9);
  ws.ws_ypixel = (unsigned short)(rows * 18);

  int master_fd = -1;
  pid_t pid = forkpty(&master_fd, NULL, NULL, &ws);
  if (pid < 0) goto fail_pipe;

  if (pid == 0) {
    /* Child process. */
    signal(SIGPIPE, SIG_DFL);
    signal(SIGINT, SIG_DFL);
    signal(SIGQUIT, SIG_DFL);
    signal(SIGCHLD, SIG_DFL);
    if (cwd && cwd[0] != '\0') {
      if (chdir(cwd) != 0) { /* ignore, stay in inherited cwd */ }
    }
    setenv("TERM", "xterm-256color", 1);
    setenv("COLORTERM", "truecolor", 1);
    setenv("TERM_PROGRAM", "etaf-term", 1);
    setenv("INSIDE_EMACS", "etaf-term", 1);
    for (int64_t i = 0; i < env_count; i++) {
      if (extra_env && extra_env[i]) {
        char *eq = strchr(extra_env[i], '=');
        if (eq) {
          *eq = '\0';
          setenv(extra_env[i], eq + 1, 1);
        }
      }
    }
    execvp(program, argv);
    _exit(127);
  }

  /* Parent process. */
  fcntl(master_fd, F_SETFL, O_NONBLOCK);
  fcntl(master_fd, F_SETFD, FD_CLOEXEC);
  s->pty_fd = master_fd;
  s->child_pid = pid;
  s->alive = true;

  if (pthread_create(&s->worker, NULL, worker_main, s) != 0) {
    session_finalizer(s);
    s = NULL;
    goto fail_alloc;
  }
  s->has_worker = true;

  free(program);
  for (int64_t i = 0; i < arg_count + 1; i++) free(argv[i]);
  free(argv);
  free(cwd);
  if (extra_env) {
    for (int64_t i = 0; i < env_count; i++) free(extra_env[i]);
    free(extra_env);
  }
  free(wake_path);
  return env->make_user_ptr(env, session_finalizer, s);

fail_pipe:
  session_finalizer(s);
fail_alloc:
  free(program);
  for (int64_t i = 0; i < arg_count + 1; i++) free(argv[i]);
  free(argv);
  free(cwd);
  if (extra_env) {
    for (int64_t i = 0; i < env_count; i++) free(extra_env[i]);
    free(extra_env);
  }
  free(wake_path);
  {
    emacs_value msg = env->make_string(env, "Failed to spawn etaf-term PTY session", 37);
    env->non_local_exit_signal(env, sym(env, "error"), make_list(env, 1, &msg));
  }
  return Qnil;
}

static emacs_value F_feed(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)nargs; (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s) return Qnil;
  size_t len = 0;
  char *bytes = copy_emacs_str(env, args[1], &len);
  if (bytes && len > 0) {
    pthread_mutex_lock(&s->mu);
    ghostty_terminal_vt_write(s->term, (const uint8_t *)bytes, len);
    pthread_mutex_unlock(&s->mu);
  }
  free(bytes);
  return Qt;
}

static emacs_value F_write(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)nargs; (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s || s->pty_fd < 0) return Qnil;
  size_t len = 0;
  char *bytes = copy_emacs_str(env, args[1], &len);
  if (bytes && len > 0) {
    write_all_nonblock_fd(s->pty_fd, (const uint8_t *)bytes, len);
  }
  free(bytes);
  return Qt;
}

static emacs_value F_resize(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s) return Qnil;
  int64_t cols = env->extract_integer(env, args[1]);
  int64_t rows = env->extract_integer(env, args[2]);
  int64_t cw = (nargs >= 4 && env->is_not_nil(env, args[3])) ? env->extract_integer(env, args[3]) : 9;
  int64_t ch = (nargs >= 5 && env->is_not_nil(env, args[4])) ? env->extract_integer(env, args[4]) : 18;
  if (cols < 2) cols = 2;
  if (rows < 2) rows = 2;
  if (cw < 1) cw = 9;
  if (ch < 1) ch = 18;

  pthread_mutex_lock(&s->mu);
  ghostty_terminal_resize(s->term, (uint16_t)cols, (uint16_t)rows, (uint32_t)cw, (uint32_t)ch);
  s->force_full = true;
  if (s->pty_fd >= 0) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    ws.ws_xpixel = (unsigned short)(cols * cw);
    ws.ws_ypixel = (unsigned short)(rows * ch);
    ioctl(s->pty_fd, TIOCSWINSZ, &ws);
  }
  pthread_mutex_unlock(&s->mu);
  return Qt;
}

static emacs_value F_scroll(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s) return Qnil;
  emacs_value kind = args[1];
  int64_t val = (nargs >= 3 && env->is_not_nil(env, args[2])) ? env->extract_integer(env, args[2]) : 0;

  GhosttyTerminalScrollViewport sv;
  memset(&sv, 0, sizeof(sv));
  if (env->eq(env, kind, sym(env, "top"))) {
    sv.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP;
  } else if (env->eq(env, kind, sym(env, "bottom"))) {
    sv.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM;
  } else if (env->eq(env, kind, sym(env, "row"))) {
    sv.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW;
    sv.value.row = val > 0 ? (size_t)val : 0;
  } else if (env->eq(env, kind, sym(env, "prompt"))) {
    sv.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT;
    sv.value.delta_prompt = (intptr_t)val;
  } else {
    sv.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA;
    sv.value.delta = (intptr_t)val;
  }

  pthread_mutex_lock(&s->mu);
  ghostty_terminal_scroll_viewport(s->term, sv);
  s->force_full = true;
  pthread_mutex_unlock(&s->mu);
  return Qt;
}

static emacs_value F_encode_key(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s) return Qnil;
  int64_t key_code = env->extract_integer(env, args[1]);
  int64_t mods = env->extract_integer(env, args[2]);
  size_t text_len = 0;
  char *text = (nargs >= 4) ? copy_emacs_str(env, args[3], &text_len) : NULL;
  int64_t unshifted = (nargs >= 5 && env->is_not_nil(env, args[4]))
      ? env->extract_integer(env, args[4]) : 0;

  uint8_t out_buf[128];
  size_t written = 0;
  GhosttyResult gr;

  pthread_mutex_lock(&s->mu);
  ghostty_key_encoder_set_from_terminal(s->key_encoder, s->term);
  GhosttyOptionAsAlt opt_alt = GHOSTTY_OPTION_AS_ALT_TRUE;
  ghostty_key_encoder_set(s->key_encoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &opt_alt);
  ghostty_key_event_set_action(s->key_event, GHOSTTY_KEY_ACTION_PRESS);
  ghostty_key_event_set_key(s->key_event, (GhosttyKey)key_code);
  ghostty_key_event_set_mods(s->key_event, (GhosttyMods)mods);
  ghostty_key_event_set_unshifted_codepoint(s->key_event, (uint32_t)unshifted);
  GhosttyString utf8 = { .ptr = (const uint8_t *)text, .len = text_len };
  ghostty_key_event_set_utf8(s->key_event, utf8);
  gr = ghostty_key_encoder_encode(s->key_encoder, s->key_event, out_buf, sizeof(out_buf), &written);
  pthread_mutex_unlock(&s->mu);

  free(text);
  if (gr != GHOSTTY_SUCCESS || written == 0) return Qnil;
  return env->make_unibyte_string(env, (const char *)out_buf, (ptrdiff_t)written);
}

static emacs_value F_poll(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s) return Qnil;
  bool force_full = (nargs >= 2 && env->is_not_nil(env, args[1]));

  atomic_store(&s->wake_pending, false);

  GhosttyTerminalScreen active_screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
  bool mouse_tracking = false;
  bool bracketed_paste = false;
  GhosttyKittyKeyFlags kitty_kbd = 0;
  GhosttyTerminalScrollbar sb = {0};
  bool render_hold = false;
  bool alive = false;
  bool has_exit_code = false;
  int exit_code = 0;
  bool dirty_meta = false;
  char *title_copy = NULL;
  char *pwd_copy = NULL;
  EtafTermEvent *events = NULL;

  /* Phase 1: short lock to snapshot terminal state into render_state. */
  pthread_mutex_lock(&s->mu);
  if (s->force_full) {
    force_full = true;
    s->force_full = false;
  }
  ghostty_render_state_begin_update(s->render_state, s->term);
  ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &active_screen);
  ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &mouse_tracking);
  {
    GhosttyTerminalModeConfig bp_cfg = { .mode = GHOSTTY_MODE_BRACKETED_PASTE, .value = false };
    if (ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_MODE, &bp_cfg) == GHOSTTY_SUCCESS) {
      bracketed_paste = bp_cfg.value;
    }
  }
  ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &kitty_kbd);
  ghostty_terminal_get(s->term, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb);
  render_hold = s->render_hold;
  alive = s->alive;
  has_exit_code = s->has_exit_code;
  exit_code = s->exit_code;
  dirty_meta = s->dirty_meta;
  s->dirty_meta = false;
  if (s->title) title_copy = strdup(s->title);
  if (s->pwd) pwd_copy = strdup(s->pwd);
  events = s->evt_head;
  s->evt_head = NULL;
  s->evt_tail = NULL;
  s->evt_count = 0;
  pthread_mutex_unlock(&s->mu);

  /* Phase 2: complete render state outside lock. */
  ghostty_render_state_end_update(s->render_state);

  GhosttyRenderStateDirty dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE;
  ghostty_render_state_get(s->render_state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty);
  uint16_t cols = 0, rows = 0;
  ghostty_render_state_get(s->render_state, GHOSTTY_RENDER_STATE_DATA_COLS, &cols);
  ghostty_render_state_get(s->render_state, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows);

  GhosttyRenderStateCursor cur = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
  ghostty_render_state_get(s->render_state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cur);

  bool any_dirty = force_full || (dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE);
  bool is_full = force_full || (dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL);

  emacs_value rows_rev = Qnil;
  if (any_dirty) {
    emacs_value Fcons = sym(env, "cons");
    ghostty_render_state_get(s->render_state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &s->row_iter);
    if (is_full) {
      uint16_t y = 0;
      while (ghostty_render_state_row_iterator_next(s->row_iter)) {
        ghostty_render_state_row_get(s->row_iter, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &s->row_cells);
        GhosttyRow raw_row = 0;
        int64_t rflags = 0;
        if (ghostty_render_state_row_get(s->row_iter, GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &raw_row) == GHOSTTY_SUCCESS) {
          GhosttyRowSemanticPrompt sp = GHOSTTY_ROW_SEMANTIC_NONE;
          bool wrap = false;
          bool wrap_cont = false;
          if (ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_SEMANTIC_PROMPT, &sp) == GHOSTTY_SUCCESS &&
              sp != GHOSTTY_ROW_SEMANTIC_NONE) {
            rflags |= 1;
          }
          if (ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_WRAP, &wrap) == GHOSTTY_SUCCESS && wrap) {
            rflags |= 2;
          }
          if (ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_WRAP_CONTINUATION, &wrap_cont) == GHOSTTY_SUCCESS && wrap_cont) {
            rflags |= 4;
          }
        }
        emacs_value runs = build_row_runs(env, s->row_cells);
        emacs_value meta_args[2] = { env->make_integer(env, rflags), runs };
        emacs_value payload = env->funcall(env, Fcons, 2, meta_args);
        emacs_value pair_args[2] = { env->make_integer(env, y), payload };
        emacs_value pair = env->funcall(env, Fcons, 2, pair_args);
        emacs_value cargs[2] = { pair, rows_rev };
        rows_rev = env->funcall(env, Fcons, 2, cargs);
        y++;
      }
    } else {
      uint16_t y = 0;
      while (ghostty_render_state_row_iterator_next_dirty(s->row_iter, &y)) {
        ghostty_render_state_row_get(s->row_iter, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &s->row_cells);
        GhosttyRow raw_row = 0;
        int64_t rflags = 0;
        if (ghostty_render_state_row_get(s->row_iter, GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &raw_row) == GHOSTTY_SUCCESS) {
          GhosttyRowSemanticPrompt sp = GHOSTTY_ROW_SEMANTIC_NONE;
          bool wrap = false;
          bool wrap_cont = false;
          if (ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_SEMANTIC_PROMPT, &sp) == GHOSTTY_SUCCESS &&
              sp != GHOSTTY_ROW_SEMANTIC_NONE) {
            rflags |= 1;
          }
          if (ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_WRAP, &wrap) == GHOSTTY_SUCCESS && wrap) {
            rflags |= 2;
          }
          if (ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_WRAP_CONTINUATION, &wrap_cont) == GHOSTTY_SUCCESS && wrap_cont) {
            rflags |= 4;
          }
        }
        emacs_value runs = build_row_runs(env, s->row_cells);
        emacs_value meta_args[2] = { env->make_integer(env, rflags), runs };
        emacs_value payload = env->funcall(env, Fcons, 2, meta_args);
        emacs_value pair_args[2] = { env->make_integer(env, y), payload };
        emacs_value pair = env->funcall(env, Fcons, 2, pair_args);
        emacs_value cargs[2] = { pair, rows_rev };
        rows_rev = env->funcall(env, Fcons, 2, cargs);
      }
    }
    ghostty_render_state_clean(s->render_state);
  }

  emacs_value rows_data = env->is_not_nil(env, rows_rev)
      ? env->funcall(env, sym(env, "nreverse"), 1, &rows_rev) : Qnil;

  const char *cstyle = "block";
  if (cur.visual_style == GHOSTTY_CURSOR_STYLE_BAR) cstyle = "bar";
  else if (cur.visual_style == GHOSTTY_CURSOR_STYLE_UNDERLINE) cstyle = "underline";
  else if (cur.visual_style == GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW) cstyle = "hollow";

  emacs_value cur_items[14] = {
    sym(env, ":visible"), cur.visible ? Qt : Qnil,
    sym(env, ":in-viewport"), cur.viewport_has_value ? Qt : Qnil,
    sym(env, ":x"), env->make_integer(env, cur.viewport_has_value ? cur.viewport_x : 0),
    sym(env, ":y"), env->make_integer(env, cur.viewport_has_value ? cur.viewport_y : 0),
    sym(env, ":style"), sym(env, cstyle),
    sym(env, ":blinking"), cur.blinking ? Qt : Qnil,
    sym(env, ":password"), cur.password_input ? Qt : Qnil,
  };
  emacs_value cursor_pl = make_list(env, 14, cur_items);

  emacs_value sb_items[6] = {
    sym(env, ":total"), env->make_integer(env, (int64_t)sb.total),
    sym(env, ":offset"), env->make_integer(env, (int64_t)sb.offset),
    sym(env, ":len"), env->make_integer(env, (int64_t)sb.len),
  };
  emacs_value sb_pl = make_list(env, 6, sb_items);

  emacs_value ev_list = build_events_list(env, events);
  free_events(events);

  emacs_value res_items[34] = {
    sym(env, ":dirty"), (any_dirty || dirty_meta || env->is_not_nil(env, ev_list)) ? Qt : Qnil,
    sym(env, ":full"), is_full ? Qt : Qnil,
    sym(env, ":cols"), env->make_integer(env, cols),
    sym(env, ":rows"), env->make_integer(env, rows),
    sym(env, ":rows-data"), rows_data,
    sym(env, ":cursor"), cursor_pl,
    sym(env, ":alt-screen"), (active_screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE) ? Qt : Qnil,
    sym(env, ":mouse-tracking"), mouse_tracking ? Qt : Qnil,
    sym(env, ":bracketed-paste"), bracketed_paste ? Qt : Qnil,
    sym(env, ":kitty-kbd"), env->make_integer(env, kitty_kbd),
    sym(env, ":render-hold"), render_hold ? Qt : Qnil,
    sym(env, ":scrollbar"), sb_pl,
    sym(env, ":title"), make_str_or_nil(env, title_copy),
    sym(env, ":pwd"), make_str_or_nil(env, pwd_copy),
    sym(env, ":events"), ev_list,
    sym(env, ":alive"), alive ? Qt : Qnil,
    sym(env, ":exit-code"), has_exit_code ? env->make_integer(env, exit_code) : Qnil,
  };
  free(title_copy);
  free(pwd_copy);
  return make_list(env, 34, res_items);
}

static emacs_value F_format_plain(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)nargs; (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s) return Qnil;

  uint8_t *buf = NULL;
  size_t len = 0;
  pthread_mutex_lock(&s->mu);
  buf = format_plain_locked(s->term, &len);
  pthread_mutex_unlock(&s->mu);

  if (!buf || len == 0) {
    if (buf) ghostty_free(NULL, buf, len);
    return env->make_string(env, "", 0);
  }
  emacs_value out = env->make_string(env, (const char *)buf, (ptrdiff_t)len);
  ghostty_free(NULL, buf, len);
  return out;
}

static emacs_value F_signal_child(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)nargs; (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s || s->child_pid <= 0) return Qnil;
  int sig = (int)env->extract_integer(env, args[1]);
  if (sig <= 0) sig = SIGINT;
  kill(-s->child_pid, sig);
  return Qt;
}

static emacs_value F_close(emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data) {
  (void)nargs; (void)data;
  EtafTermSession *s = get_session(env, args[0]);
  if (!s) return Qnil;
  session_stop_and_close(s);
  return Qt;
}

static void defun(emacs_env *env, const char *name, ptrdiff_t min_arity,
                  ptrdiff_t max_arity,
                  emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *),
                  const char *doc) {
  emacs_value f = env->make_function(env, min_arity, max_arity, fn, doc, NULL);
  emacs_value args[2] = { sym(env, name), f };
  env->funcall(env, sym(env, "fset"), 2, args);
}

int emacs_module_init(struct emacs_runtime *runtime) {
  emacs_env *env = runtime->get_environment(runtime);
  Qnil = env->make_global_ref(env, env->intern(env, "nil"));
  Qt = env->make_global_ref(env, env->intern(env, "t"));

  defun(env, "etaf-term-vt--abi-version", 0, 0, F_abi_version,
        "Return native module ABI version integer.");
  defun(env, "etaf-term-vt--version", 0, 0, F_version,
        "Return linked libghostty-vt version string.");
  defun(env, "etaf-term-vt--create-headless", 2, 3, F_create_headless,
        "Create an in-memory libghostty-vt terminal (COLS ROWS &optional SCROLLBACK).");
  defun(env, "etaf-term-vt--spawn", 4, 8, F_spawn,
        "Spawn a PTY-backed libghostty-vt session.");
  defun(env, "etaf-term-vt--feed", 2, 2, F_feed,
        "Feed raw VT bytes directly into terminal HANDLE.");
  defun(env, "etaf-term-vt--write", 2, 2, F_write,
        "Write raw input bytes to terminal HANDLE's PTY.");
  defun(env, "etaf-term-vt--resize", 3, 5, F_resize,
        "Resize terminal HANDLE to COLS ROWS and optional CELL-W CELL-H pixels.");
  defun(env, "etaf-term-vt--scroll", 2, 3, F_scroll,
        "Scroll terminal HANDLE viewport by KIND (`top', `bottom', `delta', `row', `prompt').");
  defun(env, "etaf-term-vt--encode-key", 3, 5, F_encode_key,
        "Encode GhosttyKey KEY-CODE with MODS and optional TEXT / UNSHIFTED-CP.");
  defun(env, "etaf-term-vt--poll", 1, 2, F_poll,
        "Poll dirty rows, cursor, scrollbar, metadata and events from HANDLE.");
  defun(env, "etaf-term-vt--format-plain", 1, 1, F_format_plain,
        "Format terminal HANDLE content as UTF-8 plain text.");
  defun(env, "etaf-term-vt--signal", 2, 2, F_signal_child,
        "Send POSIX signal SIG to terminal HANDLE's foreground process group.");
  defun(env, "etaf-term-vt--close", 1, 1, F_close,
        "Stop worker thread and close PTY for terminal HANDLE.");

  emacs_value feat = sym(env, "etaf-term-vt");
  env->funcall(env, sym(env, "provide"), 1, &feat);
  return 0;
}
