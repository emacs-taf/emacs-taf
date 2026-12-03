;;; etaf-term-keys.el --- Complete terminal key encoding and passthrough keymaps -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Encodes every Emacs keyboard event into native terminal bytes via
;; libghostty-vt's key encoder (legacy xterm, DECCKM application cursor keys,
;; and Kitty Keyboard Protocol) with exact handling of Emacs's ASCII control
;; aliases (`RET'=13, `TAB'=9, `ESC'=27, `DEL'=127), uppercase/shifted ASCII,
;; direct UTF-8/CJK IME input, and mouse wheel forwarding.

;;; Code:

(require 'cl-lib)
(require 'etaf-term-backend)

(declare-function etaf-term-vt--encode-key "etaf-term-vt"
                  (handle key-code mods &optional text unshifted-cp))

(defcustom etaf-term-semi-char-exceptions
  '("C-x" "M-x" "C-h" "C-g" "M-:" "M-o")
  "Key prefixes or commands kept by Emacs in `semi-char' terminal mode."
  :type '(repeat string)
  :group 'etaf-term)

(defcustom etaf-term-char-escape-key "C-q"
  "Escape key that returns from `char' mode to `semi-char' mode."
  :type 'string
  :group 'etaf-term)

;; GhosttyMods bitmask matching <ghostty/vt/key/event.h>.
(defconst etaf-term--mod-shift (ash 1 0))
(defconst etaf-term--mod-ctrl  (ash 1 1))
(defconst etaf-term--mod-alt   (ash 1 2))
(defconst etaf-term--mod-super (ash 1 3))

;; GhosttyKey constants matching <ghostty/vt/key/event.h>.
(defconst etaf-term--ghostty-key-table
  '((backspace . 53) (DEL . 53)
    (return . 58) (kp-enter . 97)
    (tab . 64) (iso-lefttab . 64) (backtab . 64)
    (escape . 120)
    (delete . 68) (deletechar . 68)
    (end . 69) (home . 71) (insert . 72)
    (next . 73) (prior . 74)
    (down . 75) (left . 76) (right . 77) (up . 78)
    (f1 . 121) (f2 . 122) (f3 . 123) (f4 . 124)
    (f5 . 125) (f6 . 126) (f7 . 127) (f8 . 128)
    (f9 . 129) (f10 . 130) (f11 . 131) (f12 . 132))
  "Alist mapping Emacs key symbols to GhosttyKey integer codes.")

(defun etaf-term--char-to-ghostty-key (ch)
  "Return GhosttyKey integer for ASCII character CH, or 0 if unidentified."
  (cond
   ((and (>= ch ?a) (<= ch ?z)) (+ 20 (- ch ?a)))
   ((and (>= ch ?A) (<= ch ?Z)) (+ 20 (- ch ?A)))
   ((and (>= ch ?0) (<= ch ?9)) (+ 6 (- ch ?0)))
   ((= ch ?\s) 63)
   ((= ch ?`) 1) ((= ch ?\\) 2) ((= ch ?\[) 3) ((= ch ?\]) 4)
   ((= ch ?,) 5) ((= ch ?=) 16) ((= ch ?-) 46) ((= ch ?.) 47)
   ((= ch ?') 48) ((= ch ?\;) 49) ((= ch ?/) 50)
   ((= ch ?\r) 58) ((= ch ?\t) 64) ((= ch 27) 120) ((= ch 127) 53)
   (t 0)))

(defun etaf-term--event-to-bytes (pane event)
  "Encode Emacs input EVENT into native terminal bytes for PANE."
  (let* ((handle (etaf-term--pane-handle pane))
         (mods-list (event-modifiers event))
         (basic (event-basic-type event))
         (mods 0))
    (when (memq 'shift mods-list) (setq mods (logior mods etaf-term--mod-shift)))
    (when (memq 'control mods-list) (setq mods (logior mods etaf-term--mod-ctrl)))
    (when (memq 'meta mods-list) (setq mods (logior mods etaf-term--mod-alt)))
    (when (memq 'super mods-list) (setq mods (logior mods etaf-term--mod-super)))
    (cond
     ;; 1. Exact ASCII control-key aliases BEFORE `event-basic-type' misreads
     ;;    RET(13) as C-m, TAB(9) as C-i, ESC(27) as C-[.
     ((eql event 13)
      (or (etaf-term-vt--encode-key handle 58 0 "" 13) "\r"))
     ((eql event 9)
      (or (etaf-term-vt--encode-key handle 64 0 "" 9) "\t"))
     ((eql event 27)
      (or (etaf-term-vt--encode-key handle 120 0 "" 27) "\e"))
     ((eql event 127)
      (or (etaf-term-vt--encode-key handle 53 0 "" 127) "\x7f"))
     ((eql event 0)
      "\x00")
     ;; 2. Plain printable characters: uppercase A-Z, shifted punctuation, space,
     ;;    and all UTF-8 / CJK / IME characters.  Use EVENT directly (not BASIC,
     ;;    which strips Shift and lowercases uppercase ASCII!).
     ((and (characterp event) (>= event 32) (/= event 127))
      (encode-coding-string (char-to-string event) 'utf-8))
     ;; 3. Backtab / S-TAB
     ((memq basic '(backtab iso-lefttab))
      (or (etaf-term-vt--encode-key handle 64 (logior mods etaf-term--mod-shift) "" 9)
          "\e[Z"))
     ;; 4. Special / navigation / function keys (respects DECCKM & Kitty KBD)
     ((symbolp basic)
      (let ((gkey (cdr (assq basic etaf-term--ghostty-key-table))))
        (when gkey
          (or (etaf-term-vt--encode-key handle gkey mods "" 0)
              (pcase basic
                ('return "\r")
                ('kp-enter "\r")
                ('tab "\t")
                ('escape "\e")
                ((or 'backspace 'DEL)
                 (if (/= 0 (logand mods etaf-term--mod-alt)) "\e\x7f" "\x7f")))))))
     ;; 5. Control / Meta / Ctrl+Meta character combinations
     ((integerp basic)
      (let* ((has-ctrl (/= 0 (logand mods etaf-term--mod-ctrl)))
             (has-alt (/= 0 (logand mods etaf-term--mod-alt)))
             (gkey (etaf-term--char-to-ghostty-key basic))
             (unshifted (if (and (>= basic 32) (< basic 127)) (downcase basic) 0))
             ;; Never pass printable UTF-8 text when Ctrl is held.
             (txt (if (and (not has-ctrl) (>= basic 32) (< basic 127))
                      (char-to-string basic)
                    ""))
             (encoded (and (> gkey 0)
                           (etaf-term-vt--encode-key handle gkey mods txt unshifted))))
        (or encoded
            (cond
             ((and has-ctrl (>= (downcase basic) ?a) (<= (downcase basic) ?z))
              (let ((c (unibyte-string (1+ (- (downcase basic) ?a)))))
                (if has-alt (concat "\e" c) c)))
             ((and has-ctrl (= basic ?\s))
              (if has-alt "\e\x00" "\x00"))
             ((and has-alt (= basic 127))
              "\e\x7f")
             (has-alt
              (concat "\e" (encode-coding-string (char-to-string basic) 'utf-8)))
             ((and (integerp event) (>= event 0) (< event 32))
              (unibyte-string event))
             (t (encode-coding-string (char-to-string basic) 'utf-8))))))
     (t nil))))

(defun etaf-term--send-bracketed-paste (pane text)
  "Send TEXT to PANE, wrapping in DEC 2004 markers iff bracketed paste is active."
  (when (and pane (stringp text) (> (length text) 0))
    (if (etaf-value (etaf-term--pane-bracketed-paste-ref pane))
        (etaf-term--pane-write pane (concat "\e[200~" text "\e[201~"))
      (etaf-term--pane-write pane text))))

(defun etaf-term--handle-wheel (pane dir &optional runtime)
  "Scroll PANE by DIR (`up' or `down').
When an enclosing ETAF scroll container has overflow (e.g. expanded bilingual
`etaf-translate' companions), scroll that container first; otherwise forward
SGR wheel to mouse-tracking TUIs, arrow keys in Alt-Screen, or libghostty-vt
scrollback."
  (when (and pane (not (etaf-term--pane-closed-p pane)))
    (let* ((delta (if (eq dir 'up) -3 3))
           (rt (or runtime (etaf-runtime-for-buffer (current-buffer))))
           (etaf-scrolled nil))
      (when (and rt (etaf-runtime-mounted-p rt))
        (ignore-errors
          (let* ((old (etaf-scroll-offset rt 'active-term-scroll))
                 (now (etaf-scroll-by rt 'active-term-scroll delta)))
            (when (and (integerp old) (integerp now) (/= now old))
              (setq etaf-scrolled t)))))
      (unless etaf-scrolled
        (let ((alt-p (etaf-value (etaf-term--pane-alt-screen-ref pane)))
              (mouse-p (etaf-value (etaf-term--pane-mouse-tracking-ref pane))))
          (cond
           ((and alt-p mouse-p)
            (let ((btn (if (eq dir 'up) 64 65)))
              (etaf-term--pane-write pane (format "\e[<%d;1;1M" btn))))
           (alt-p
            (let ((seq (if (eq dir 'up) "\e[A\e[A\e[A" "\e[B\e[B\e[B")))
              (etaf-term--pane-write pane seq)))
           (t
            (etaf-term--pane-scroll pane 'delta delta))))))))

(defun etaf-term--handle-tui-mouse-click (pane event button)
  "Forward Emacs mouse click EVENT on BUTTON as SGR mouse press/release to PANE."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (etaf-value (etaf-term--pane-mouse-tracking-ref pane)))
    (when-let* ((posn (event-start event))
                (win (posn-window posn))
                ((window-live-p win))
                (xy (posn-x-y posn)))
      (let* ((cw (max 1 (or (window-font-width win) 8)))
             (ch (max 1 (or (with-selected-window win (default-line-height)) 16)))
             (col (max 1 (min (etaf-term--pane-cols pane) (1+ (/ (car xy) cw)))))
             (row (max 1 (min (etaf-term--pane-rows pane) (1+ (/ (cdr xy) ch))))))
        (etaf-term--pane-write pane (format "\e[<%d;%d;%dM\e[<%d;%d;%dm"
                                            button col row button col row))))))

(defun etaf-term--build-passthrough-keymap (get-pane mode on-mode-change &optional on-action)
  "Build a raw passthrough keymap for MODE (`semi-char' or `char').
GET-PANE returns the active `etaf-term--pane'; ON-MODE-CHANGE switches modes;
ON-ACTION dispatches optional `C-c' workbench actions."
  (let* ((map (make-keymap))
         (send-self
          (lambda ()
            (interactive)
            (when-let* ((pane (funcall get-pane)))
              (let ((bytes (etaf-term--event-to-bytes pane last-command-event)))
                (when (and (stringp bytes) (> (length bytes) 0))
                  ;; Snap back to active prompt when typing during scrollback.
                  (let* ((sb (etaf-value (etaf-term--pane-scrollbar-ref pane)))
                         (total (or (plist-get sb :total) 0))
                         (offset (or (plist-get sb :offset) 0))
                         (len (or (plist-get sb :len) 0)))
                    (when (< (+ offset len) total)
                      (etaf-term--pane-scroll pane 'bottom)))
                  (etaf-term--pane-write pane bytes))))))
         (yank-cmd
          (lambda ()
            (interactive)
            (when-let* ((pane (funcall get-pane))
                        (text (current-kill 0 t)))
              (etaf-term--send-bracketed-paste pane text))))
         (wheel-up-cmd
          (lambda ()
            (interactive)
            (when-let* ((pane (funcall get-pane)))
              (etaf-term--handle-wheel pane 'up))))
         (wheel-down-cmd
          (lambda ()
            (interactive)
            (when-let* ((pane (funcall get-pane)))
              (etaf-term--handle-wheel pane 'down)))))
    ;; Route all printable/Unicode/IME, ASCII control, and special keys to PTY.
    ;; Skip ASCII 27 (ESC) so ESC stays a valid prefix for Meta combinations;
    ;; graphical [escape] and ESC ESC still forward literal ESC cleanly.
    ;; Bind U+0080..(max-char) directly in the keymap's char-table because
    ;; `ebox-buffer-mode' installs `ebox-buffer-mode-map' which calls
    ;; `(suppress-keymap map t)' (suppressing `self-insert-command'), so
    ;; `[remap self-insert-command]' alone would miss direct CJK/UTF-8 IME
    ;; characters.
    (define-key map [remap self-insert-command] send-self)
    (dotimes (ch 128)
      (unless (= ch 27)
        (define-key map (vector ch) send-self)))
    (set-char-table-range (nth 1 map) (cons 128 (max-char)) send-self)
    (dolist (sym '(return kp-enter backspace tab backtab iso-lefttab escape
                          delete deletechar home end prior next insert
                          left right up down
                          f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12))
      (define-key map (vector sym) send-self)
      (dolist (mod '(control meta shift))
        (define-key map (vector (list mod sym)) send-self)))
    ;; Meta + printable ASCII, M-DEL, M-backspace, Ctrl+Meta, and ESC ESC.
    (define-key map (kbd "ESC ESC")
      (lambda ()
        (interactive)
        (when-let* ((pane (funcall get-pane)))
          (etaf-term--pane-write pane "\e"))))
    (define-key map (kbd "M-DEL")
      (lambda ()
        (interactive)
        (when-let* ((pane (funcall get-pane)))
          (etaf-term--pane-write pane "\e\x7f"))))
    (define-key map [M-backspace]
      (lambda ()
        (interactive)
        (when-let* ((pane (funcall get-pane)))
          (etaf-term--pane-write pane "\e\x7f"))))
    ;; Shift+PgUp / Shift+PgDn scroll scrollback on normal screen (standard terminal UX).
    (define-key map [S-prior]
      (lambda ()
        (interactive)
        (when-let* ((pane (funcall get-pane)))
          (if (etaf-value (etaf-term--pane-alt-screen-ref pane))
              (when-let* ((bytes (etaf-term--event-to-bytes pane last-command-event)))
                (etaf-term--pane-write pane bytes))
            (etaf-term--pane-scroll pane 'delta (- (max 4 (/ (etaf-term--pane-rows pane) 2))))))))
    (define-key map [S-next]
      (lambda ()
        (interactive)
        (when-let* ((pane (funcall get-pane)))
          (if (etaf-value (etaf-term--pane-alt-screen-ref pane))
              (when-let* ((bytes (etaf-term--event-to-bytes pane last-command-event)))
                (etaf-term--pane-write pane bytes))
            (etaf-term--pane-scroll pane 'delta (max 4 (/ (etaf-term--pane-rows pane) 2)))))))
    (cl-loop for ch from 32 to 126 do
             (define-key map (vector (list 'meta ch)) send-self))
    (cl-loop for ch from ?a to ?z do
             (define-key map (vector (list 'control 'meta ch)) send-self))
    ;; Bracketed paste via C-y / s-v.
    (define-key map (kbd "C-y") yank-cmd)
    (define-key map (kbd "s-v") yank-cmd)
    ;; Native terminal mouse-wheel scrolling.
    (define-key map [wheel-up] wheel-up-cmd)
    (define-key map [wheel-down] wheel-down-cmd)
    (define-key map [double-wheel-up] wheel-up-cmd)
    (define-key map [double-wheel-down] wheel-down-cmd)
    (define-key map [triple-wheel-up] wheel-up-cmd)
    (define-key map [triple-wheel-down] wheel-down-cmd)
    ;; Forward SGR clicks ONLY when TUI enables mouse-tracking (e.g. nvim, btop);
    ;; otherwise leave mouse clicks unbound for selection, URL links, tabs, and splits.
    (dolist (ev '([down-mouse-1] [drag-mouse-1]
                  [mouse-2] [mouse-3] [mouse-movement]))
      (define-key map ev nil))
    (define-key map [mouse-1]
      (list 'menu-item ""
            (lambda (ev)
              (interactive "e")
              (when-let* ((pane (funcall get-pane)))
                (etaf-term--handle-tui-mouse-click pane ev 0)))
            :filter (lambda (cmd)
                      (when-let* ((pane (funcall get-pane)))
                        (when (etaf-value (etaf-term--pane-mouse-tracking-ref pane))
                          cmd)))))
    (if (eq mode 'char)
        (progn
          ;; Char mode: every key goes straight to TUI; `etaf-term-char-escape-key'
          ;; returns immediately to `semi-char'.
          (define-key map (kbd "C-g") nil)
          (define-key map (kbd etaf-term-char-escape-key)
            (lambda ()
              (interactive)
              (funcall on-mode-change 'semi-char))))
      ;; Semi-char mode: preserve essential Emacs prefixes & C-c terminal actions.
      (dolist (exc etaf-term-semi-char-exceptions)
        (define-key map (kbd exc) nil))
      (let ((cc (make-sparse-keymap)))
        (define-key cc (kbd "C-c")
          (lambda ()
            (interactive)
            (when-let* ((pane (funcall get-pane)))
              (etaf-term--pane-write pane "\x03"))))
        (define-key cc (kbd "C-t")
          (lambda () (interactive) (funcall on-mode-change 'nav)))
        (define-key cc (kbd "C-k")
          (lambda () (interactive) (funcall on-mode-change 'char)))
        (define-key cc (kbd "C-i")
          (lambda () (interactive) (funcall on-mode-change 'composer)))
        (when on-action
          (define-key cc (kbd "C-f")
            (lambda () (interactive) (funcall on-action :open-dialog 'search)))
          (define-key cc (kbd "C-r")
            (lambda () (interactive) (funcall on-action :open-dialog 'history)))
          (define-key cc (kbd "C-p")
            (lambda () (interactive) (funcall on-action :jump-prompt -1)))
          (define-key cc (kbd "C-n")
            (lambda () (interactive) (funcall on-action :jump-prompt 1)))
          (define-key cc (kbd "t")
            (lambda () (interactive) (funcall on-action :new-tab)))
          (define-key cc (kbd "|")
            (lambda () (interactive) (funcall on-action :split 'horizontal)))
          (define-key cc (kbd "-")
            (lambda () (interactive) (funcall on-action :split 'vertical)))
          (define-key cc (kbd "o")
            (lambda () (interactive) (funcall on-action :other-pane)))
          (define-key cc (kbd "z")
            (lambda () (interactive) (funcall on-action :toggle-zoom)))
          (define-key cc (kbd "x")
            (lambda () (interactive) (funcall on-action :close-pane))))
        ;; Leave C-c C-e untouched for etaf-ext (translate / highlight / hints / export).
        (define-key cc (kbd "C-e") nil)
        (define-key map (kbd "C-c") cc)))
    map))

(provide 'etaf-term-keys)
;;; etaf-term-keys.el ends here
