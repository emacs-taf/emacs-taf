;;; etaf-term-backend.el --- Native libghostty-vt backend and session state -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Loads the prebuilt `etaf-term-vt' dynamic module (linked against
;; libghostty-vt), owns PTY lifecycle, Unix-socket wakeup, 30-60 Hz dirty-row
;; coalescing, per-row retained refs, OSC 133 command blocks and live events.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-term-theme)

;; Native module functions provided by `etaf-term-vt'.
(declare-function etaf-term-vt--abi-version "etaf-term-vt" ())
(declare-function etaf-term-vt--version "etaf-term-vt" ())
(declare-function etaf-term-vt--create-headless "etaf-term-vt" (cols rows &optional scrollback))
(declare-function etaf-term-vt--spawn "etaf-term-vt" (cols rows program args cwd env scrollback wake-sock))
(declare-function etaf-term-vt--feed "etaf-term-vt" (handle bytes))
(declare-function etaf-term-vt--write "etaf-term-vt" (handle bytes))
(declare-function etaf-term-vt--resize "etaf-term-vt" (handle cols rows &optional cell-w cell-h))
(declare-function etaf-term-vt--scroll "etaf-term-vt" (handle kind &optional value))
(declare-function etaf-term-vt--encode-key "etaf-term-vt" (handle key-code mods &optional text unshifted-cp))
(declare-function etaf-term-vt--poll "etaf-term-vt" (handle &optional force-full))
(declare-function etaf-term-vt--format-plain "etaf-term-vt" (handle))
(declare-function etaf-term-vt--signal "etaf-term-vt" (handle sig))
(declare-function etaf-term-vt--close "etaf-term-vt" (handle))

(defcustom etaf-term-shell (or (getenv "SHELL") "/bin/zsh")
  "Default login/interactive shell program for new `etaf-term' sessions."
  :type 'string
  :group 'etaf-term)

(defcustom etaf-term-scrollback-limit 20000
  "Maximum scrollback lines retained per terminal session in libghostty-vt."
  :type 'integer
  :group 'etaf-term)

(defcustom etaf-term-shell-integration t
  "When non-nil, inject bundled shell integration scripts for OSC 7 and OSC 133."
  :type 'boolean
  :group 'etaf-term)

(defcustom etaf-term-frame-interval 0.016
  "Seconds to coalesce dirty-row updates before polling the native backend."
  :type 'number
  :group 'etaf-term)

(defvar etaf-term--session-seq 0
  "Monotonic sequence counter for terminal session IDs.")

(defun etaf-term--package-root ()
  "Locate `etaf-term' package root cleanly across checkout and archive installs."
  (let ((candidates
         (delq nil
               (list (when-let* ((lib (locate-library "etaf-term")))
                       (file-name-directory lib))
                     (when-let* ((f (or load-file-name buffer-file-name)))
                       (let ((d (file-name-directory f)))
                         (if (string-suffix-p "lisp/" d)
                             (file-name-directory (directory-file-name d))
                           d)))))))
    (cl-find-if (lambda (dir)
                  (and (file-directory-p dir)
                       (or (file-exists-p (expand-file-name "etaf-term.el" dir))
                           (file-exists-p (expand-file-name "backends/shell-integration/zsh.zsh" dir)))))
                candidates)))

(defun etaf-term--native-module-candidates ()
  "Return ordered candidate paths for the `etaf-term-vt' dynamic module."
  (let* ((ext (or (and (boundp 'module-file-suffix) module-file-suffix)
                  (pcase system-type
                    ('darwin ".dylib")
                    ((or 'windows-nt 'cygwin 'ms-dos) ".dll")
                    (_ ".so"))))
         (xdg-cache (or (getenv "XDG_CACHE_HOME") (expand-file-name "~/.cache")))
         (root (etaf-term--package-root))
         (cache-dir (expand-file-name "emacs-taf/native/etaf-term/1" xdg-cache))
         (arch (pcase (car (split-string system-configuration "-"))
                 ((or "aarch64" "arm64") "arm64")
                 (_ "x86_64")))
         (os (pcase system-type
               ('darwin "darwin")
               ((or 'windows-nt 'cygwin 'ms-dos) "windows")
               (_ "linux")))
         (plat-file (format "etaf-term-vt-v1-%s-%s%s" os arch ext))
         (plain-file (format "etaf-term-vt%s" ext)))
    (delq nil
          (list (expand-file-name plain-file cache-dir)
                (expand-file-name plat-file cache-dir)
                (and root (expand-file-name (concat "native/" plain-file) root))
                (and root (expand-file-name (concat "native/" plat-file) root))))))

(defun etaf-term--native-available-p ()
  "Return non-nil when `etaf-term-vt' dynamic module is loaded or loadable."
  (or (featurep 'etaf-term-vt)
      (and (fboundp 'module-load)
           (cl-some #'file-exists-p (etaf-term--native-module-candidates)))))

(defun etaf-term--load-native ()
  "Load the `etaf-term-vt' native module if needed and return t, or signal."
  (unless (featurep 'etaf-term-vt)
    (unless (fboundp 'module-load)
      (error "Emacs was built without dynamic module support (`module-load')"))
    (let ((file (cl-find-if #'file-exists-p (etaf-term--native-module-candidates))))
      (unless file
        (error "Native module `etaf-term-vt' not found; run apps/etaf-term/native/build-term-vt-module.sh or M-x etaf-install-native"))
      (module-load file)))
  t)

(defun etaf-term--native-version ()
  "Return loaded native VT version string, or nil when unavailable."
  (when (ignore-errors (etaf-term--load-native))
    (etaf-term-vt--version)))

;; ---- Command record model (OSC 133) ----

(cl-defstruct (etaf-term--block (:constructor etaf-term--block-make)
                                (:copier nil))
  "One semantic command execution captured via OSC 133 for history and alerts."
  command cwd started-at duration-ms exit-code
  (output ""))           ; plain output text snapshot

;; ---- Terminal pane instance ----

(cl-defstruct (etaf-term--pane (:constructor etaf-term--pane-make)
                               (:copier nil))
  "One live terminal instance (PTY + libghostty-vt + reactive row refs)."
  id name host-label project-dir
  handle
  wake-server wake-sock-path wake-clients
  zdotdir-temp
  poll-timer
  (cols 80)
  (rows 24)
  (cell-w 9)
  (cell-h 18)
  ;; Raw cached runs and row metadata flags per row for instant theme re-render.
  raw-rows
  row-flags
  ;; Retained per-row pure ETAF row-model refs for O(dirty) row component updates.
  row-refs
  ;; Reusable per-row dirty bitmap to avoid per-frame hash-table allocations.
  dirty-flags
  ;; Reactive pane metadata.
  (size-ref nil)          ; (cols . rows)
  (pwd-ref nil)
  (cursor-ref nil)
  (alt-screen-ref nil)
  (mouse-tracking-ref nil)
  (bracketed-paste-ref nil)
  (scrollbar-ref nil)
  (alive-ref nil)
  (exit-code-ref nil)
  (mode-ref nil)          ; semi-char | char | nav | composer
  (status-ref nil)        ; idle | working | blocked | done | error
  (progress-ref nil)      ; nil or (:state SYM :value INT)
  (active-block nil)
  (output-capture-start nil)
  (focused-p t)
  (palette-fn nil)
  (on-event nil)
  (on-open-link nil)
  (headless-p nil)
  (closed-p nil))

(defun etaf-term--blank-row-model ()
  "Return a default empty pure-ETAF row model plist."
  (list :prompt-p nil :wrap-p nil :wrap-cont-p nil :plain ""
        :nodes (list (etaf-node 'text nil (list " ")))))

(defun etaf-term--ensure-row-storage (pane _cols rows)
  "Ensure PANE's `raw-rows', `row-flags' and `row-refs' vectors match ROWS."
  (unless (and (vectorp (etaf-term--pane-row-refs pane))
               (= (length (etaf-term--pane-row-refs pane)) rows))
    (let ((refs (make-vector rows nil))
          (raws (make-vector rows nil))
          (flags (make-vector rows 0))
          (old-refs (etaf-term--pane-row-refs pane))
          (old-raws (etaf-term--pane-raw-rows pane))
          (old-flags (etaf-term--pane-row-flags pane))
          (blank (etaf-term--blank-row-model)))
      (dotimes (r rows)
        (aset refs r
              (if (and old-refs (< r (length old-refs)))
                  (aref old-refs r)
                (etaf-ref blank
                          :name (intern (format "etaf-term-%s-r%d"
                                                (etaf-term--pane-id pane) r)))))
        (aset raws r
              (if (and old-raws (< r (length old-raws)))
                  (aref old-raws r)
                nil))
        (aset flags r
              (if (and old-flags (< r (length old-flags)))
                  (aref old-flags r)
                0)))
      (setf (etaf-term--pane-row-refs pane) refs
            (etaf-term--pane-raw-rows pane) raws
            (etaf-term--pane-row-flags pane) flags
            (etaf-term--pane-dirty-flags pane) (make-bool-vector rows nil)))))

(defun etaf-term--parse-osc7-path (raw)
  "Decode local path from OSC 7 URI or bare path RAW."
  (when (and (stringp raw) (not (string-empty-p raw)))
    (if (string-match "\\`file://[^/]*\\(/.*\\)\\'" raw)
        (url-unhex-string (match-string 1 raw))
      raw)))

(defun etaf-term--pane-capture-block-output (pane)
  "Extract clean output text for PANE's active OSC 133 command block."
  (when-let* ((h (etaf-term--pane-handle pane)))
    (let* ((plain (ignore-errors (etaf-term-vt--format-plain h)))
           (start-len (or (etaf-term--pane-output-capture-start pane) 0)))
      (if (and (stringp plain) (>= (length plain) start-len))
          (string-trim (substring plain start-len))
        (string-trim (or plain ""))))))

(defun etaf-term--pane-handle-events (pane events)
  "Process drained native VT EVENTS on PANE."
  (dolist (ev events)
    (let ((kind (car ev))
          (pl (cdr ev)))
      (pcase kind
        ('prompt
         (let ((pkind (plist-get pl :kind)))
           (pcase pkind
             ('prompt-start
              (when (memq (etaf-value (etaf-term--pane-status-ref pane)) '(working blocked))
                (etaf-set-value (etaf-term--pane-status-ref pane) 'idle)
                (etaf-set-value (etaf-term--pane-progress-ref pane) nil)))
             ('output-start
              (etaf-set-value (etaf-term--pane-status-ref pane) 'working)
              (let* ((cmd (or (plist-get pl :command) ""))
                     (plain-now (or (ignore-errors
                                      (etaf-term-vt--format-plain (etaf-term--pane-handle pane)))
                                    ""))
                     (blk (etaf-term--block-make
                           :command (if (string-empty-p cmd) "(command)" cmd)
                           :cwd (or (etaf-value (etaf-term--pane-pwd-ref pane))
                                    default-directory)
                           :started-at (float-time))))
                (setf (etaf-term--pane-active-block pane) blk
                      (etaf-term--pane-output-capture-start pane) (length plain-now))))
             ('command-end
              (let* ((has-rc (plist-get pl :has-exit))
                     (rc (if has-rc (plist-get pl :exit) 0))
                     (blk (etaf-term--pane-active-block pane)))
                (etaf-set-value (etaf-term--pane-progress-ref pane) nil)
                (etaf-set-value (etaf-term--pane-status-ref pane)
                                (if (= rc 0) 'idle 'error))
                (when blk
                  (let* ((elapsed-ms (truncate (* 1000.0 (- (float-time)
                                                            (or (etaf-term--block-started-at blk)
                                                                (float-time))))))
                         (raw-out (plist-get pl :output))
                         (out (if (stringp raw-out)
                                  (string-trim raw-out)
                                (etaf-term--pane-capture-block-output pane))))
                     (setf (etaf-term--block-exit-code blk) rc
                           (etaf-term--block-duration-ms blk) elapsed-ms
                           (etaf-term--block-output blk) out
                           (etaf-term--pane-active-block pane) nil)
                     (when-let* ((cb (etaf-term--pane-on-event pane)))
                       (funcall cb pane 'command-finished blk)))))))))
        ('progress
         (let ((st (plist-get pl :state))
               (val (plist-get pl :value)))
           (if (eq st 'remove)
               (etaf-set-value (etaf-term--pane-progress-ref pane) nil)
             (etaf-set-value (etaf-term--pane-progress-ref pane)
                             (list :state st :value val)))
           (when-let* ((cb (etaf-term--pane-on-event pane)))
             (funcall cb pane 'progress pl))))
        ('status
         (let ((st (plist-get pl :state)))
           (etaf-set-value (etaf-term--pane-status-ref pane)
                           (if (eq st 'clear) 'idle st))
           (when-let* ((cb (etaf-term--pane-on-event pane)))
             (funcall cb pane 'status pl))))
        ('notify
         (when-let* ((cb (etaf-term--pane-on-event pane)))
           (funcall cb pane 'notify pl)))
        ('osc
         (when-let* ((cb (etaf-term--pane-on-event pane)))
           (funcall cb pane 'osc pl)))
        ('reset
         (setf (etaf-term--pane-active-block pane) nil)
         (etaf-set-value (etaf-term--pane-progress-ref pane) nil))))))

(defun etaf-term--pane-recolor-all (pane)
  "Re-render all cached rows of PANE using the current palette (for theme switch)."
  (unless (etaf-term--pane-closed-p pane)
    (let* ((palette (funcall (etaf-term--pane-palette-fn pane)))
           (cols (etaf-term--pane-cols pane))
           (rows (etaf-term--pane-rows pane))
           (raws (etaf-term--pane-raw-rows pane))
           (rflags (etaf-term--pane-row-flags pane))
           (refs (etaf-term--pane-row-refs pane))
           (cur (etaf-value (etaf-term--pane-cursor-ref pane)))
           (cur-vis (and (plist-get cur :visible) (plist-get cur :in-viewport)))
           (cur-x (plist-get cur :x))
           (cur-y (plist-get cur :y))
           (cur-style (plist-get cur :style))
           (focused (etaf-term--pane-focused-p pane))
           (alt-p (etaf-value (etaf-term--pane-alt-screen-ref pane)))
           (link-fn (etaf-term--pane-on-open-link pane)))
      (etaf-call-with-batch
       (lambda ()
         (dotimes (r rows)
           (let ((model (etaf-term--build-row-model
                         (aref raws r) (and rflags (aref rflags r)) cols palette
                         (and cur-vis (= r cur-y) cur-x)
                         cur-style focused link-fn alt-p)))
             (etaf-set-value (aref refs r) model))))))))

(defun etaf-term--pane-poll-now (pane &optional force-full)
  "Poll PANE's native libghostty-vt backend and flush dirty rows in one batch."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (etaf-term--pane-handle pane))
    (let* ((snap (etaf-term-vt--poll (etaf-term--pane-handle pane) force-full))
           (dirty-p (or force-full (plist-get snap :dirty)))
           (events (plist-get snap :events))
           (raw-pwd (plist-get snap :pwd))
           (alive-now (plist-get snap :alive))
           (alt-now (plist-get snap :alt-screen))
           (mt-now (plist-get snap :mouse-tracking))
           (bp-now (plist-get snap :bracketed-paste))
           (has-meta (or events raw-pwd
                         (not (eq alive-now (etaf-value (etaf-term--pane-alive-ref pane))))
                         (not (eq alt-now (etaf-value (etaf-term--pane-alt-screen-ref pane))))
                         (not (eq mt-now (etaf-value (etaf-term--pane-mouse-tracking-ref pane))))
                         (not (eq bp-now (etaf-value (etaf-term--pane-bracketed-paste-ref pane)))))))
      (when (or dirty-p has-meta)
        (let* ((cols (plist-get snap :cols))
               (rows (plist-get snap :rows))
               (rows-data (and dirty-p (plist-get snap :rows-data)))
               (new-cur (plist-get snap :cursor))
               (old-cur (etaf-value (etaf-term--pane-cursor-ref pane)))
               (palette (and dirty-p (funcall (etaf-term--pane-palette-fn pane))))
               (focused (etaf-term--pane-focused-p pane))
               (link-fn (etaf-term--pane-on-open-link pane))
               (cur-vis (and (plist-get new-cur :visible) (plist-get new-cur :in-viewport)))
               (cur-x (plist-get new-cur :x))
               (cur-y (plist-get new-cur :y))
               (cur-style (plist-get new-cur :style))
               (old-cur-y (and (plist-get old-cur :visible)
                               (plist-get old-cur :in-viewport)
                               (plist-get old-cur :y)))
               (dirty-flags nil))
          (when dirty-p
            (setf (etaf-term--pane-cols pane) cols
                  (etaf-term--pane-rows pane) rows)
            (etaf-term--ensure-row-storage pane cols rows)
            (setq dirty-flags (etaf-term--pane-dirty-flags pane))
            (fillarray dirty-flags nil)
            (let ((raws (etaf-term--pane-raw-rows pane))
                  (rflags (etaf-term--pane-row-flags pane)))
              (dolist (pair rows-data)
                (let* ((y (car pair))
                       (payload (cdr pair))
                       (rf (if (and (consp payload) (integerp (car payload)))
                               (car payload)
                             0))
                       (runs (if (and (consp payload) (integerp (car payload)))
                                 (cdr payload)
                               payload)))
                  (when (and (>= y 0) (< y rows))
                    (aset raws y runs)
                    (aset rflags y rf)
                    (aset dirty-flags y t))))
              ;; Ensure old and new cursor rows repaint even when only cursor moved.
              (unless (equal old-cur new-cur)
                (when (and (integerp old-cur-y) (>= old-cur-y 0) (< old-cur-y rows))
                  (aset dirty-flags old-cur-y t))
                (when (and cur-vis (integerp cur-y) (>= cur-y 0) (< cur-y rows))
                  (aset dirty-flags cur-y t)))))
          (etaf-call-with-batch
           (lambda ()
             (when dirty-p
               (let ((sz (cons cols rows))
                     (raws (etaf-term--pane-raw-rows pane))
                     (rflags (etaf-term--pane-row-flags pane))
                     (refs (etaf-term--pane-row-refs pane)))
                 (unless (equal (etaf-value (etaf-term--pane-size-ref pane)) sz)
                   (etaf-set-value (etaf-term--pane-size-ref pane) sz))
                 (dotimes (y rows)
                   (when (aref dirty-flags y)
                     (let ((model (etaf-term--build-row-model
                                   (aref raws y) (aref rflags y) cols palette
                                   (and cur-vis (= y cur-y) cur-x)
                                   cur-style focused link-fn alt-now)))
                       (etaf-set-value (aref refs y) model))))
                 (unless (equal old-cur new-cur)
                   (etaf-set-value (etaf-term--pane-cursor-ref pane) new-cur))
                 (unless (equal (etaf-value (etaf-term--pane-scrollbar-ref pane))
                                (plist-get snap :scrollbar))
                   (etaf-set-value (etaf-term--pane-scrollbar-ref pane)
                                   (plist-get snap :scrollbar)))))
             (unless (eq (etaf-value (etaf-term--pane-alt-screen-ref pane)) alt-now)
               (etaf-set-value (etaf-term--pane-alt-screen-ref pane) alt-now))
             (unless (eq (etaf-value (etaf-term--pane-mouse-tracking-ref pane)) mt-now)
               (etaf-set-value (etaf-term--pane-mouse-tracking-ref pane) mt-now))
             (unless (eq (etaf-value (etaf-term--pane-bracketed-paste-ref pane)) bp-now)
               (etaf-set-value (etaf-term--pane-bracketed-paste-ref pane) bp-now))
             (when-let* ((decoded (and raw-pwd (etaf-term--parse-osc7-path raw-pwd))))
               (unless (equal decoded (etaf-value (etaf-term--pane-pwd-ref pane)))
                 (etaf-set-value (etaf-term--pane-pwd-ref pane) decoded)))
             (unless (eq (etaf-value (etaf-term--pane-alive-ref pane)) alive-now)
               (etaf-set-value (etaf-term--pane-alive-ref pane) alive-now)
               (etaf-set-value (etaf-term--pane-exit-code-ref pane)
                               (plist-get snap :exit-code))
               (unless alive-now
                 (etaf-set-value (etaf-term--pane-status-ref pane)
                                 (if (eql (plist-get snap :exit-code) 0) 'done 'error))
                 (when-let* ((cb (etaf-term--pane-on-event pane)))
                   (funcall cb pane 'exited (plist-get snap :exit-code)))))
             (when events
               (etaf-term--pane-handle-events pane events)))))))))

(defun etaf-term--pane-schedule-poll (pane)
  "Coalesce dirty updates for PANE on a bounded timer."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (null (etaf-term--pane-poll-timer pane)))
    (setf (etaf-term--pane-poll-timer pane)
          (run-at-time
           etaf-term-frame-interval nil
           (lambda ()
             (setf (etaf-term--pane-poll-timer pane) nil)
             (unless (etaf-term--pane-closed-p pane)
               (etaf-term--pane-poll-now pane)))))))

(defun etaf-term--prepare-shell-env (program extra-env)
  "Prepare shell integration environment list and optional temp ZDOTDIR.
Return (ENV-LIST . TEMP-DIR-OR-NIL)."
  (let* ((root (etaf-term--package-root))
         (integ-dir (and etaf-term-shell-integration root
                         (expand-file-name "backends/shell-integration" root)))
         (base (file-name-nondirectory program))
         (env (copy-sequence extra-env))
         (temp-zdot nil))
    (when (and integ-dir (file-directory-p integ-dir))
      (cond
       ((string-match-p "zsh" base)
        (let ((zsh-script (expand-file-name "zsh.zsh" integ-dir))
              (orig-zdot (or (getenv "ZDOTDIR") (expand-file-name "~"))))
          (when (file-exists-p zsh-script)
            (setq temp-zdot (make-temp-file "etaf-term-zdot-" t))
            (dolist (rc '(".zshenv" ".zprofile" ".zlogin"))
              (let ((target (expand-file-name rc orig-zdot)))
                (when (file-exists-p target)
                  (write-region (format "source %s\n" (shell-quote-argument target))
                                nil (expand-file-name rc temp-zdot) nil 'silent))))
            (write-region
             (concat
              (format "export ZDOTDIR=%s\n" (shell-quote-argument orig-zdot))
              (format "[ -f %s ] && source %s\n"
                      (shell-quote-argument (expand-file-name ".zshrc" orig-zdot))
                      (shell-quote-argument (expand-file-name ".zshrc" orig-zdot)))
              (format "source %s\n" (shell-quote-argument zsh-script)))
             nil (expand-file-name ".zshrc" temp-zdot) nil 'silent)
            (push (format "ZDOTDIR=%s" temp-zdot) env))))
       ((string-match-p "bash" base)
        (let ((bash-script (expand-file-name "bash.sh" integ-dir)))
          (when (file-exists-p bash-script)
            (push (format "ETAF_TERM_BASH_INTEGRATION=%s" bash-script) env)
            (push (format "BASH_ENV=%s" bash-script) env))))
       ((string-match-p "fish" base)
        (let ((fish-script (expand-file-name "fish.fish" integ-dir)))
          (when (file-exists-p fish-script)
            (push (format "ETAF_TERM_FISH_INTEGRATION=%s" fish-script) env))))))
    (cons env temp-zdot)))

(cl-defun etaf-term--pane-create
    (&key name (cols 80) (rows 24) (cwd default-directory)
          program args env (host-label "local") project-dir
          headless palette-fn on-event on-open-link)
  "Create a new terminal pane backed by libghostty-vt."
  (etaf-term--load-native)
  (let* ((id (format "term-%d" (cl-incf etaf-term--session-seq)))
         (prog (or program etaf-term-shell "/bin/zsh"))
         (dir (expand-file-name (or cwd default-directory "~")))
         (label (or name (file-name-nondirectory (directory-file-name dir)) "shell"))
         (pane (etaf-term--pane-make
                :id id
                :name label
                :host-label host-label
                :project-dir (or project-dir dir)
                :cols cols :rows rows
                :size-ref (etaf-ref (cons cols rows)
                                    :name (intern (format "etaf-term-%s-size" id)))
                :pwd-ref (etaf-ref dir :name (intern (format "etaf-term-%s-pwd" id)))
                :cursor-ref (etaf-ref '(:visible t :in-viewport t :x 0 :y 0 :style block)
                                      :name (intern (format "etaf-term-%s-cursor" id)))
                :alt-screen-ref (etaf-ref nil :name (intern (format "etaf-term-%s-alt" id)))
                :mouse-tracking-ref (etaf-ref nil :name (intern (format "etaf-term-%s-mt" id)))
                :bracketed-paste-ref (etaf-ref nil :name (intern (format "etaf-term-%s-bp" id)))
                :scrollbar-ref (etaf-ref (list :total rows :offset 0 :len rows)
                                         :name (intern (format "etaf-term-%s-sb" id)))
                :alive-ref (etaf-ref t :name (intern (format "etaf-term-%s-alive" id)))
                :exit-code-ref (etaf-ref nil :name (intern (format "etaf-term-%s-rc" id)))
                :mode-ref (etaf-ref 'semi-char :name (intern (format "etaf-term-%s-mode" id)))
                :status-ref (etaf-ref 'idle :name (intern (format "etaf-term-%s-status" id)))
                :progress-ref (etaf-ref nil :name (intern (format "etaf-term-%s-prog" id)))
                :palette-fn (or palette-fn (lambda () (etaf-term--palette 'auto)))
                :on-event on-event
                :on-open-link on-open-link
                :headless-p (and headless t))))
    (etaf-term--ensure-row-storage pane cols rows)
    (if headless
        (setf (etaf-term--pane-handle pane)
              (etaf-term-vt--create-headless cols rows etaf-term-scrollback-limit))
      (let* ((sock-path (make-temp-name
                         (expand-file-name "etaf-term-wake-" temporary-file-directory)))
             (server (ignore-errors
                       (make-network-process
                        :name (format "etaf-term-wake-%s" id)
                        :family 'local
                        :server t
                        :service sock-path
                        :noquery t
                        :coding 'binary
                        :log (lambda (_srv client _msg)
                               (push client (etaf-term--pane-wake-clients pane)))
                        :filter (lambda (_proc _chunk)
                                  (etaf-term--pane-schedule-poll pane)))))
             (shell-prep (etaf-term--prepare-shell-env prog env))
             (final-env (car shell-prep))
             (temp-zdot (cdr shell-prep)))
        (setf (etaf-term--pane-wake-server pane) server
              (etaf-term--pane-wake-sock-path pane) (and server sock-path)
              (etaf-term--pane-zdotdir-temp pane) temp-zdot
              (etaf-term--pane-handle pane)
              (etaf-term-vt--spawn cols rows prog args dir final-env
                                   etaf-term-scrollback-limit
                                   (and server sock-path)))))
    (etaf-term--pane-poll-now pane t)
    pane))

(defun etaf-term--pane-write (pane bytes)
  "Send raw BYTES string to PANE's PTY (or feed directly if headless)."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (etaf-term--pane-handle pane) (stringp bytes) (> (length bytes) 0))
    (if (etaf-term--pane-headless-p pane)
        (progn
          (etaf-term-vt--feed (etaf-term--pane-handle pane) bytes)
          (etaf-term--pane-poll-now pane))
      (etaf-term-vt--write (etaf-term--pane-handle pane)
                           (encode-coding-string bytes 'utf-8)))))

(defun etaf-term--pane-feed (pane bytes)
  "Feed VT BYTES directly into PANE's terminal emulator and refresh immediately."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (etaf-term--pane-handle pane) (stringp bytes))
    (etaf-term-vt--feed (etaf-term--pane-handle pane)
                        (if (multibyte-string-p bytes)
                            (encode-coding-string bytes 'utf-8)
                          bytes))
    (etaf-term--pane-poll-now pane)))

(defun etaf-term--pane-resize (pane cols rows &optional cell-w cell-h)
  "Resize PANE to integer COLS by ROWS if dimensions changed."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (etaf-term--pane-handle pane)
             (integerp cols) (integerp rows))
    (let ((c (max 10 cols))
          (r (max 3 rows))
          (cw (or cell-w (etaf-term--pane-cell-w pane) 9))
          (ch (or cell-h (etaf-term--pane-cell-h pane) 18)))
      (unless (and (= c (etaf-term--pane-cols pane))
                   (= r (etaf-term--pane-rows pane))
                   (= cw (etaf-term--pane-cell-w pane))
                   (= ch (etaf-term--pane-cell-h pane)))
        (setf (etaf-term--pane-cell-w pane) cw
              (etaf-term--pane-cell-h pane) ch)
        (etaf-term-vt--resize (etaf-term--pane-handle pane) c r cw ch)
        (etaf-term--pane-poll-now pane t)))))

(defun etaf-term--pane-scroll (pane kind &optional value)
  "Scroll PANE's libghostty-vt viewport by KIND and VALUE, then repaint."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (etaf-term--pane-handle pane))
    (etaf-term-vt--scroll (etaf-term--pane-handle pane) kind value)
    (etaf-term--pane-poll-now pane t)))

(defun etaf-term--pane-signal (pane sig)
  "Send POSIX signal SIG (e.g. 2 for SIGINT) to PANE's process group."
  (when (and pane (not (etaf-term--pane-closed-p pane))
             (etaf-term--pane-handle pane))
    (etaf-term-vt--signal (etaf-term--pane-handle pane) sig)))

(defun etaf-term--pane-plain-text (pane)
  "Return plain UTF-8 text of PANE's screen and scrollback."
  (if (and pane (not (etaf-term--pane-closed-p pane))
           (etaf-term--pane-handle pane))
      (etaf-term-vt--format-plain (etaf-term--pane-handle pane))
    ""))

(defun etaf-term--pane-close (pane)
  "Stop PTY, worker thread, wakeup server and temp files for PANE."
  (when (and pane (not (etaf-term--pane-closed-p pane)))
    (setf (etaf-term--pane-closed-p pane) t)
    (when-let* ((tm (etaf-term--pane-poll-timer pane)))
      (cancel-timer tm)
      (setf (etaf-term--pane-poll-timer pane) nil))
    (when-let* ((h (etaf-term--pane-handle pane)))
      (ignore-errors (etaf-term-vt--close h)))
    (dolist (cl (etaf-term--pane-wake-clients pane))
      (when (process-live-p cl) (ignore-errors (delete-process cl))))
    (setf (etaf-term--pane-wake-clients pane) nil)
    (when-let* ((srv (etaf-term--pane-wake-server pane)))
      (when (process-live-p srv) (ignore-errors (delete-process srv)))
      (setf (etaf-term--pane-wake-server pane) nil))
    (when-let* ((sp (etaf-term--pane-wake-sock-path pane)))
      (when (file-exists-p sp) (ignore-errors (delete-file sp)))
      (setf (etaf-term--pane-wake-sock-path pane) nil))
    (when-let* ((zd (etaf-term--pane-zdotdir-temp pane)))
      (when (file-directory-p zd) (ignore-errors (delete-directory zd t)))
      (setf (etaf-term--pane-zdotdir-temp pane) nil))))

(provide 'etaf-term-backend)
;;; etaf-term-backend.el ends here
