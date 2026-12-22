;;; etaf-term-theme.el --- Theme palette, ANSI colors and pure ETAF row builder -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Adaptive dark/light semantic tokens (via `etaf-ui-host-theme-palette'),
;; ANSI 16/256/TrueColor mapping, and a pure ETAF View row builder that turns
;; libghostty-vt cell runs directly into native ETAF `text' nodes (colors,
;; weights, decorations, cursor cells, and clickable URL links) without raw
;; Emacs `propertize' string hacks.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)

(defgroup etaf-term nil
  "Native-feel terminal emulator and embeddable terminal surface for ETAF."
  :group 'applications
  :prefix "etaf-term-")

(etaf-ui-define-app-theme etaf-term
  :default 'tokyo-night
  :group 'etaf-term
  :title "终端")

(defcustom etaf-term-ansi-palette-dark
  ["#282C34" "#E97067" "#4DB759" "#D29922"
   "#58A6FF" "#A883EB" "#56D4DD" "#CDD6DF"
   "#5C6370" "#F28B82" "#6DD47A" "#E8B949"
   "#79C0FF" "#C3A4F5" "#7AE5EE" "#FFFFFF"]
  "16-color ANSI palette vector for dark appearance."
  :type '(vector (string :tag "Black") (string :tag "Red")
                 (string :tag "Green") (string :tag "Yellow")
                 (string :tag "Blue") (string :tag "Magenta")
                 (string :tag "Cyan") (string :tag "White")
                 (string :tag "Bright Black") (string :tag "Bright Red")
                 (string :tag "Bright Green") (string :tag "Bright Yellow")
                 (string :tag "Bright Blue") (string :tag "Bright Magenta")
                 (string :tag "Bright Cyan") (string :tag "Bright White"))
  :group 'etaf-term)

(defcustom etaf-term-ansi-palette-light
  ["#24292F" "#C0212B" "#187533" "#8E5F00"
   "#0861C9" "#784ACD" "#0E7490" "#6E7781"
   "#57606A" "#D93840" "#218C3F" "#A87000"
   "#2176DB" "#8E63DF" "#148BA8" "#1F2328"]
  "16-color ANSI palette vector for light appearance."
  :type '(vector (string :tag "Black") (string :tag "Red")
                 (string :tag "Green") (string :tag "Yellow")
                 (string :tag "Blue") (string :tag "Magenta")
                 (string :tag "Cyan") (string :tag "White")
                 (string :tag "Bright Black") (string :tag "Bright Red")
                 (string :tag "Bright Green") (string :tag "Bright Yellow")
                 (string :tag "Bright Blue") (string :tag "Bright Magenta")
                 (string :tag "Bright Cyan") (string :tag "Bright White"))
  :group 'etaf-term)

(defconst etaf-term--xterm-256-tail
  (let ((vec (make-vector 240 "#000000"))
        (steps [0 95 135 175 215 255]))
    (dotimes (i 216)
      (let* ((r (aref steps (/ i 36)))
             (g (aref steps (% (/ i 6) 6)))
             (b (aref steps (% i 6))))
        (aset vec i (format "#%02X%02X%02X" r g b))))
    (dotimes (i 24)
      (let ((v (+ 8 (* i 10))))
        (aset vec (+ 216 i) (format "#%02X%02X%02X" v v v))))
    vec)
  "Precomputed hex strings for xterm 256-color indices 16..255.")

;; Style flag bits matching GhosttyStyleFlags in <ghostty/vt/style.h>.
(defconst etaf-term--flag-bold          (ash 1 0))
(defconst etaf-term--flag-italic        (ash 1 1))
(defconst etaf-term--flag-faint         (ash 1 2))
;; Bit 3 (ash 1 3) is blink in GhosttyStyleFlags (unused by Emacs faces).
(defconst etaf-term--flag-inverse       (ash 1 4))
(defconst etaf-term--flag-invisible     (ash 1 5))
(defconst etaf-term--flag-strikethrough (ash 1 6))
(defconst etaf-term--flag-overline      (ash 1 7))
(defconst etaf-term--flag-ul-shift      8)
(defconst etaf-term--flag-ul-mask       (ash 7 8))

;; Row metadata bitmask emitted by `etaf-term-vt--poll'.
(defconst etaf-term--row-flag-prompt    1)
(defconst etaf-term--row-flag-wrap      2)
(defconst etaf-term--row-flag-wrap-cont 4)

(defconst etaf-term--url-re
  "https?://[^ \t\r\n<>\"'`]+"
  "Regexp matching HTTP(S) URLs inside terminal output runs.")

(defvar etaf-term--props-cache (make-hash-table :test #'equal)
  "Cache mapping (PALETTE-SIG FG BG UL FLAGS) to interned ETAF `text' prop plists.")

(defconst etaf-term--props-cache-limit 4096
  "Upper bound on cached prop plists before clearing.")

(defvar etaf-term--palette-cache nil
  "Cached (CACHE-KEY . PALETTE-PLIST) to avoid per-frame theme allocations.")

(defun etaf-term--blend-hex (hex-a hex-b alpha)
  "Linearly blend HEX-A toward HEX-B by ALPHA in [0.0, 1.0]."
  (let* ((a (color-name-to-rgb hex-a))
         (b (color-name-to-rgb hex-b)))
    (if (and a b)
        (let ((r (+ (* (nth 0 a) (- 1.0 alpha)) (* (nth 0 b) alpha)))
              (g (+ (* (nth 1 a) (- 1.0 alpha)) (* (nth 1 b) alpha)))
              (bl (+ (* (nth 2 a) (- 1.0 alpha)) (* (nth 2 b) alpha))))
          (format "#%02X%02X%02X"
                  (max 0 (min 255 (truncate (* r 255))))
                  (max 0 (min 255 (truncate (* g 255))))
                  (max 0 (min 255 (truncate (* bl 255))))))
      hex-a)))

(defun etaf-term--palette (&optional appearance)
  "Return semantic theme plist for APPEARANCE (`auto', `dark', or `light')."
  (let* ((base (etaf-ui-dual-theme-palette
                :app 'etaf-term
                :appearance (and (memq appearance '(dark light)) appearance)))
         (mode (if (plist-get base :dark-p) 'dark 'light))
         (cache-key base))
    (if (and etaf-term--palette-cache
             (eq (car etaf-term--palette-cache) cache-key))
        (cdr etaf-term--palette-cache)
      (let* ((dark-p (plist-get base :dark-p))
             (ansi (if dark-p etaf-term-ansi-palette-dark etaf-term-ansi-palette-light))
             (term-bg (plist-get base :sunken))
             (accent (plist-get base :accent))
             (cursor-soft (etaf-term--blend-hex term-bg accent (if dark-p 0.28 0.22)))
             (pal (append base
                          (list :term-bg term-bg
                                :term-fg (plist-get base :ink-1)
                                :cursor-soft cursor-soft
                                :ansi ansi
                                :fg-only-cache (make-hash-table :test #'eql)
                                :sig (list mode
                                           term-bg
                                           (plist-get base :ink-1)
                                           (aref ansi 1)
                                           (aref ansi 4))))))
        (setq etaf-term--palette-cache (cons cache-key pal))
        pal))))

(defun etaf-term--theme-tokens (&optional appearance)
  "Return catalog `etaf-ui' Theme token plist for APPEARANCE."
  (let ((base (etaf-ui-dual-theme-palette
               :app 'etaf-term
               :appearance (and (memq appearance '(dark light)) appearance))))
    (etaf-ui-host-theme-tokens :palette base)))

(defun etaf-term--resolve-color (code ansi)
  "Resolve encoded color CODE via ANSI 16-color vector, or nil for default."
  (cond
   ((or (null code) (< code 0)) nil)
   ((< code 16) (aref ansi code))
   ((< code 256) (aref etaf-term--xterm-256-tail (- code 16)))
   ((>= code #x1000000)
    (format "#%06X" (logand code #xFFFFFF)))
   (t nil)))

(defun etaf-term--intern-run-props (palette fg-code bg-code ul-code flags)
  "Return an interned ETAF `text' prop plist for a terminal run, or nil."
  (cond
   ((and (= fg-code -1) (= bg-code -1) (= ul-code -1) (= flags 0))
    nil)
   ;; Fast zero-cons path for the dominant case: foreground color only.
   ((and (= bg-code -1) (= ul-code -1) (= flags 0)
         (plist-get palette :fg-only-cache))
    (let ((fg-cache (plist-get palette :fg-only-cache)))
      (or (gethash fg-code fg-cache)
          (progn
            (when (> (hash-table-count fg-cache) etaf-term--props-cache-limit)
              (clrhash fg-cache))
            (let ((fg (etaf-term--resolve-color fg-code (plist-get palette :ansi))))
              (puthash fg-code (and fg (list :color fg)) fg-cache))))))
   (t
    (let* ((sig (plist-get palette :sig))
           (key (list sig fg-code bg-code ul-code flags)))
      (or (gethash key etaf-term--props-cache)
          (progn
            (when (> (hash-table-count etaf-term--props-cache) etaf-term--props-cache-limit)
              (clrhash etaf-term--props-cache))
            (let* ((ansi (plist-get palette :ansi))
                   (def-fg (plist-get palette :term-fg))
                   (def-bg (plist-get palette :term-bg))
                   (fg (etaf-term--resolve-color fg-code ansi))
                   (bg (etaf-term--resolve-color bg-code ansi))
                   (ul (etaf-term--resolve-color ul-code ansi))
                   (inv (/= 0 (logand flags etaf-term--flag-inverse)))
                   (faint (/= 0 (logand flags etaf-term--flag-faint)))
                   (invis (/= 0 (logand flags etaf-term--flag-invisible)))
                   (ul-style (ash (logand flags etaf-term--flag-ul-mask)
                                  (- etaf-term--flag-ul-shift)))
                   (deco-lines nil)
                   (props nil))
              (when inv
                (let ((efg (or fg def-fg))
                      (ebg (or bg def-bg)))
                  (setq fg ebg bg efg)))
              (when faint
                (setq fg (etaf-term--blend-hex (or fg def-fg) (or bg def-bg) 0.42)))
              (when invis
                (setq fg (or bg def-bg)))
              (when fg (setq props (plist-put props :color fg)))
              (when bg (setq props (plist-put props :background-color bg)))
              (when (/= 0 (logand flags etaf-term--flag-bold))
                (setq props (plist-put props :font-weight 'bold)))
              (when (/= 0 (logand flags etaf-term--flag-italic))
                (setq props (plist-put props :font-style 'italic)))
              (when (> ul-style 0)
                (push 'underline deco-lines))
              (when (/= 0 (logand flags etaf-term--flag-strikethrough))
                (push 'line-through deco-lines))
              (when (/= 0 (logand flags etaf-term--flag-overline))
                (push 'overline deco-lines))
              (when deco-lines
                (setq props (plist-put props :text-decoration-line
                                       (if (cdr deco-lines)
                                           (nreverse deco-lines)
                                         (car deco-lines))))
                (when ul
                  (setq props (plist-put props :text-decoration-color ul)))
                (when (= ul-style 3)
                  (setq props (plist-put props :text-decoration-style 'wavy))))
              (puthash key props etaf-term--props-cache))))))))

(defun etaf-term--run-has-visible-paint-p (bg-code ul-code flags)
  "Return non-nil when a run paints a background or line decoration on spaces."
  (or (>= bg-code 0)
      (>= ul-code 0)
      (/= 0 (logand flags (logior etaf-term--flag-inverse
                                  etaf-term--flag-strikethrough
                                  etaf-term--flag-overline
                                  etaf-term--flag-ul-mask)))))

(defun etaf-term--trim-trailing-spaces (str)
  "Trim trailing ASCII spaces from STR without touching leading spaces."
  (let ((end (length str)))
    (while (and (> end 0) (= (aref str (1- end)) ?\s))
      (setq end (1- end)))
    (if (= end (length str)) str (substring str 0 end))))

(defun etaf-term--cursor-props (cursor-style focused-p palette &optional blank-p)
  "Return native ETAF `text' prop plist for the terminal cursor cell.
Only blank cursor cells carry `:translate no' so a cursor resting on a word
character never slices that word during translation."
  (let* ((accent (plist-get palette :accent))
         (accent-fg (plist-get palette :accent-fg))
         (soft (plist-get palette :cursor-soft))
         (base (cond
                ((not focused-p)
                 (list :background-color soft
                       :text-decoration-line 'underline
                       :text-decoration-color accent))
                ((eq cursor-style 'underline)
                 (list :text-decoration-line 'underline
                       :text-decoration-color accent))
                ((memq cursor-style '(bar hollow))
                 (list :background-color soft
                       :text-decoration-line 'underline
                       :text-decoration-color accent))
                (t
                 (list :background-color accent
                       :color accent-fg)))))
    (if blank-p (append base (list :translate 'no)) base)))

(defun etaf-term--linkify-nodes (txt props palette on-open-link)
  "Build native ETAF `text' node(s) for TXT with PROPS, linkifying URLs."
  (if (or (null on-open-link)
          (not (string-search "://" txt)))
      (list (etaf-node 'text props (list txt)))
    (let ((pos 0)
          (len (length txt))
          (accent (plist-get palette :accent))
          (out nil))
      (while (< pos len)
        (if (string-match etaf-term--url-re txt pos)
            (let* ((m0 (match-beginning 0))
                   (m1 (match-end 0))
                   (raw-url (substring txt m0 m1))
                   ;; Trim trailing sentence punctuation cleanly.
                   (url (replace-regexp-in-string "[.,;:!?)]+\\'" "" raw-url))
                   (uend (+ m0 (length url))))
              (when (> m0 pos)
                (push (etaf-node 'text props (list (substring txt pos m0))) out))
              (if (> (length url) 8)
                  (let* ((lprops (append (copy-sequence props)
                                         (list :role 'link
                                               :pointer 'hand
                                               :text-decoration-line 'underline
                                               :on-press (let ((u url))
                                                           (lambda ()
                                                             (funcall on-open-link u))))))
                         (lprops (if (plist-get props :color)
                                     lprops
                                   (plist-put lprops :color accent))))
                    (push (etaf-node 'text lprops (list url)) out))
                (push (etaf-node 'text props (list (substring txt m0 uend))) out))
              (setq pos uend))
          (push (etaf-node 'text props (list (substring txt pos))) out)
          (setq pos len)))
      (nreverse out))))

(defun etaf-term--build-row-model
    (runs row-flags cols palette &optional cursor-col cursor-style focused-p on-open-link _alt-p)
  "Convert RUNS into a pure ETAF row model plist without raw `propertize'.
Return `(:prompt-p BOOL :wrap-p BOOL :wrap-cont-p BOOL :plain STR :nodes LIST)'."
  (let* ((rf (or row-flags 0))
         (prompt-p (/= 0 (logand rf etaf-term--row-flag-prompt)))
         (wrap-p (/= 0 (logand rf etaf-term--row-flag-wrap)))
         (wrap-cont-p (/= 0 (logand rf etaf-term--row-flag-wrap-cont)))
         (has-cursor (and (integerp cursor-col) (>= cursor-col 0) (< cursor-col cols)))
         ;; Step 1: Resolve runs into (TXT PROPS PAINT-P WIDTH) and find last visible column.
         (resolved nil)
         (col 0)
         (last-col 0))
    (dolist (run runs)
      (let ((txt (nth 0 run)))
        (when (and (stringp txt) (> (length txt) 0))
          (let* ((fg (nth 1 run))
                 (bg (nth 2 run))
                 (ul (nth 3 run))
                 (flags (nth 4 run))
                 (paint-p (etaf-term--run-has-visible-paint-p bg ul flags))
                 (w (string-width txt))
                 (props (etaf-term--intern-run-props palette fg bg ul flags)))
            (if paint-p
                (setq last-col (max last-col (+ col w)))
              (let ((trimmed (etaf-term--trim-trailing-spaces txt)))
                (when (> (length trimmed) 0)
                  (setq last-col (max last-col (+ col (string-width trimmed)))))))
            (push (list txt props paint-p col w) resolved)
            (setq col (+ col w))))))
    (setq resolved (nreverse resolved))
    (when has-cursor
      (setq last-col (max last-col (1+ cursor-col))))
    (setq last-col (min cols last-col))
    ;; Step 2: Emit native ETAF `text' nodes up to last-col, splitting cursor cell inline.
    (let ((nodes nil)
          (plain-parts nil)
          (cur-emitted nil)
          (cur-props (and has-cursor (etaf-term--cursor-props cursor-style focused-p palette nil)))
          (blank-cur-props (and has-cursor (etaf-term--cursor-props cursor-style focused-p palette t)))
          (link-fn on-open-link)
          (emitted-col 0))
      (dolist (item resolved)
        (when (< emitted-col last-col)
          (let* ((txt (nth 0 item))
                 (props (nth 1 item))
                 (rstart (nth 3 item))
                 (rw (nth 4 item))
                 (limit-w (max 0 (- last-col rstart)))
                 (seg (if (> rw limit-w)
                          (truncate-string-to-width txt limit-w)
                        txt))
                 (seg-w (if (> rw limit-w) (string-width seg) rw)))
            (when (> (length seg) 0)
              (push seg plain-parts)
              (if (and has-cursor (not cur-emitted)
                       (>= cursor-col rstart) (< cursor-col (+ rstart seg-w)))
                  ;; Split this run at exact cursor column.
                  (let ((idx 0)
                        (c rstart)
                        (slen (length seg)))
                    (while (and (< idx slen) (< c cursor-col))
                      (setq c (+ c (max 1 (char-width (aref seg idx))))
                            idx (1+ idx)))
                    (when (> idx 0)
                      (dolist (n (etaf-term--linkify-nodes
                                  (substring seg 0 idx) props palette link-fn))
                        (push n nodes)))
                    (let ((cch (if (< idx slen) (substring seg idx (1+ idx)) " ")))
                      (push (etaf-node 'text
                                       (if (string-blank-p cch) blank-cur-props cur-props)
                                       (list cch))
                            nodes))
                    (when (< (1+ idx) slen)
                      (dolist (n (etaf-term--linkify-nodes
                                  (substring seg (1+ idx)) props palette link-fn))
                        (push n nodes)))
                    (setq cur-emitted t))
                (dolist (n (etaf-term--linkify-nodes seg props palette link-fn))
                  (push n nodes)))
              (setq emitted-col (+ rstart seg-w))))))
      ;; If cursor sits past the right end of existing runs, pad inline spaces + cursor cell.
      (when (and has-cursor (not cur-emitted))
        (when (> cursor-col emitted-col)
          (let ((pad (make-string (- cursor-col emitted-col) ?\s)))
            (push pad plain-parts)
            (push (etaf-node 'text nil (list pad)) nodes)))
        (push " " plain-parts)
        (push (etaf-node 'text blank-cur-props (list " ")) nodes))
      (let* ((final-nodes (or (nreverse nodes)
                              (list (etaf-node 'text nil (list " ")))))
             (plain (if plain-parts
                        (etaf-term--trim-trailing-spaces
                         (apply #'concat (nreverse plain-parts)))
                      "")))
        (list :prompt-p prompt-p
              :wrap-p wrap-p
              :wrap-cont-p wrap-cont-p
              :plain plain
              :nodes final-nodes)))))

(provide 'etaf-term-theme)
;;; etaf-term-theme.el ends here
