;;; etaf-web-nav.el --- Session helpers, scroll/cursor motion & progress anim -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Session lookup, scroll/cursor movement across panes, link activation,
;; history ref sync, and retained-Host progress animation for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-cache)
(require 'etaf-web-adapter)
(require 'etaf-web-views)

(defcustom etaf-web-external-browser-function nil
  "Function called with URL when handing a page off to a pixel browser.
When nil, falls back to `browse-url'.  Set this to a function such as
`chromel' to open external or canvas-heavy pages inside an embedded browser."
  :type '(choice (const :tag "Use browse-url" nil)
                 function)
  :group 'etaf-web)

(defvar etaf-web--url-history nil
  "Global MRU list of visited URLs used for address-bar completion.")

(defconst etaf-web--anim-interval 0.06
  "Seconds between smooth progress-bar easing frames (retained span patch).")


(defvar-local etaf-web--goal-column nil
  "Preserved visual column across consecutive vertical cursor steps.")

(defconst etaf-web--toolbar-focus-refs
  '(web-back web-forward web-reload web-stop web-address
    web-address-input web-mode-button)
  "Toolbar Host references whose logical focus should not outlive navigation.")

;;; ---------------------------------------------------------------------------
;;; Session helpers
;;; ---------------------------------------------------------------------------

(defun etaf-web--current-session (&optional buffer)
  "Return the `etaf-web' browser session of BUFFER (default current), or error."
  (or (with-current-buffer (or buffer (current-buffer))
        (let ((st (ignore-errors (etaf-app-state))))
          (and (listp st) (eq (plist-get st :app) 'etaf-web) st)))
      (user-error "Not an ETAF Web browser buffer")))

(defun etaf-web--record-url-history (url)
  "Push URL to the front of `etaf-web--url-history', capped at 100 entries."
  (when (and (stringp url) (not (string-empty-p url)))
    (setq etaf-web--url-history
          (seq-take (cons url (delete url etaf-web--url-history)) 100))))

(defun etaf-web--buffer-name-for-source (canonical)
  "Generate a fresh unique buffer name `*Web: <host>*' for CANONICAL."
  (let* ((parts (etaf-web--url-parts canonical))
         (host (car parts))
         (path (cdr parts))
         (label (cond
                 ((and (not (string-empty-p host))
                       (not (equal host "file")))
                  host)
                 ((not (string-empty-p path))
                  (file-name-nondirectory path))
                 (t "page"))))
    (generate-new-buffer-name (format "*Web: %s*" label))))

(defun etaf-web--select-other-window ()
  "Select another window for `other-window' display, splitting if needed."
  (let ((target (if (one-window-p t)
                    (or (split-window-sensibly)
                        (ignore-errors (split-window-right))
                        (selected-window))
                  (next-window))))
    (when (window-live-p target)
      (select-window target))))

(defun etaf-web--current-scroll-offset (rt)
  "Return the current line scroll offset of `web-scroll' in RT, or 0."
  (if (and rt (etaf-runtime-mounted-p rt)
           (etaf-runtime-host-props-for rt 'web-scroll))
      (etaf-scroll-offset rt 'web-scroll)
    0))

(defun etaf-web--save-scroll-position (session)
  "Record viewport scroll offset and point on SESSION's active history item."
  (let* ((buf (plist-get session :buffer))
         (idx (plist-get session :history-index))
         (hist (plist-get session :history)))
    (when (and (buffer-live-p buf) (integerp idx) (>= idx 0) (< idx (length hist)))
      (let* ((entry (nth idx hist))
             (rt (etaf-runtime-for-buffer buf)))
        (with-current-buffer buf
          (plist-put entry :point (point))
          (plist-put entry :scroll-offset
                     (etaf-web--current-scroll-offset rt)))))))

(defun etaf-web--scroll-host-p (rt ref)
  "Return non-nil when Host REF in RT is an `:overflow scroll' viewport."
  (and rt ref
       (eq (plist-get (etaf-runtime-host-props-for rt ref) :overflow) 'scroll)))

(defun etaf-web--active-scroll-ref (rt &optional pos)
  "Return the scrollable Host ref at POS (default point) in RT, or `web-scroll'."
  (when (and rt (etaf-runtime-mounted-p rt))
    (or (etaf-host-ref-at rt (or pos (point))
                          (lambda (ref) (etaf-web--scroll-host-p rt ref)))
        (and (etaf-runtime-host-props-for rt 'web-scroll) 'web-scroll))))

(defun etaf-web--scroll-line-range (rt ref)
  "Return `(TOP-LINE . BOT-LINE)' painted line numbers of scroll Host REF in RT."
  (when-let* ((bounds (and rt ref (etaf-host-ref-bounds rt ref)))
              (beg (car bounds))
              (end (cdr bounds)))
    (cons (line-number-at-pos beg)
          (line-number-at-pos (max beg (1- end))))))

(defun etaf-web--pane-line-span (rt ref)
  "Return `(BEG . END)' on current line belonging to scroll Host REF in RT."
  (let ((bol (line-beginning-position))
        (eol (line-end-position)))
    (if (not (and rt ref (etaf-runtime-mounted-p rt)))
        (cons bol eol)
      (let* ((here (min (max (point) bol) (max bol (1- eol))))
             (pred (lambda (r) (eq r ref))))
        (if (not (eq (etaf-host-ref-at rt here pred) ref))
            (cons bol eol)
          (let ((left here)
                (right here))
            (while (and (> left bol)
                        (eq (etaf-host-ref-at rt (1- left) pred) ref))
              (setq left (1- left)))
            (while (and (< right eol)
                        (eq (etaf-host-ref-at rt right pred) ref))
              (setq right (1+ right)))
            (cons left right)))))))

(defun etaf-web--first-content-pos-in-pane (rt ref &optional from-end)
  "Return first (or last when FROM-END) non-blank position inside REF in RT."
  (when-let* ((bounds (and rt ref (etaf-host-ref-bounds rt ref)))
              (beg (car bounds))
              (end (cdr bounds)))
    (let ((pred (lambda (r) (eq r ref)))
          (found nil))
      (save-excursion
        (if from-end
            (let ((line-pos (save-excursion
                              (goto-char (max beg (1- end)))
                              (line-beginning-position))))
              (while (and (not found) (>= line-pos beg))
                (goto-char line-pos)
                (let ((p (line-beginning-position))
                      (leol (min end (line-end-position)))
                      (line-hit nil))
                  (while (< p leol)
                    (let ((ch (char-after p)))
                      (when (and ch (not (memq ch '(?\s ?\t ?\n)))
                                 (eq (etaf-host-ref-at rt p pred) ref))
                        (setq line-hit p p leol)))
                    (setq p (1+ p)))
                  (when line-hit (setq found line-hit)))
                (if (= line-pos (point-min))
                    (setq line-pos -1)
                  (goto-char line-pos)
                  (forward-line -1)
                  (setq line-pos (point)))))
          (let ((p beg))
            (while (and (not found) (< p end))
              (let ((ch (char-after p)))
                (when (and ch (not (memq ch '(?\s ?\t ?\n)))
                           (eq (etaf-host-ref-at rt p pred) ref))
                  (setq found p)))
              (setq p (1+ p))))))
      (or found beg))))

(defun etaf-web--body-initial-point (session)
  "Return initial body cursor position for SESSION's rendered page."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (if (buffer-live-p buf)
        (with-current-buffer buf
          (or (and rt (etaf-runtime-mounted-p rt)
                   (etaf-runtime-host-props-for rt 'web-scroll)
                   (etaf-web--first-content-pos-in-pane rt 'web-scroll nil))
              (save-excursion
                (goto-char (point-min))
                (if (zerop (forward-line 1)) (point) (point-min)))))
      1)))

(defun etaf-web--sync-window-point (&optional pos)
  "Keep displaying window point synced to POS (default point) with fixed top."
  (let ((pt (or pos (point))))
    (when-let* ((win (get-buffer-window (current-buffer) t)))
      (set-window-point win pt)
      (set-window-start win (point-min) t))))

(defun etaf-web--filter-buffer-substring (beg end &optional _delete)
  "Return property-free text from BEG..END, stripping Ebox layout margin padding."
  (let ((text (buffer-substring-no-properties beg end)))
    (if (not (string-match-p "\n" text))
        text
      (let* ((lines (split-string text "\n"))
             (trimmed (mapcar (lambda (ln)
                                (replace-regexp-in-string "[ \t]+\\'" "" ln))
                              lines))
             (non-empty (cl-remove-if #'string-empty-p trimmed))
             (at-bol (save-excursion (goto-char beg) (bolp)))
             (min-indent
              (when (and non-empty
                         (or at-bol
                             (string-prefix-p " " (car trimmed))))
                (cl-loop for ln in non-empty
                         minimize (if (string-match "\\` +" ln)
                                      (match-end 0)
                                    0)))))
        (mapconcat (lambda (ln)
                     (if (and min-indent (> min-indent 0)
                              (>= (length ln) min-indent))
                         (substring ln min-indent)
                       ln))
                   trimmed "\n")))))

(defun etaf-web--restore-scroll-position (session scroll-offset saved-point)
  "Restore viewport SCROLL-OFFSET and SAVED-POINT in SESSION's live buffer."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and rt (etaf-runtime-mounted-p rt)
                   (etaf-runtime-host-props-for rt 'web-scroll))
          (etaf-scroll-to rt 'web-scroll
                          (if (integerp scroll-offset)
                              (max 0 scroll-offset)
                            0)))
        (let* ((target (or saved-point (etaf-web--body-initial-point session)))
               (pt (max (point-min) (min (point-max) target))))
          (goto-char pt)
          (etaf-web--sync-window-point pt))))))

(defun etaf-web--bump-chrome-if-focused (session)
  "Bump SESSION's `:chrome-gen' when a toolbar Host holds stale logical focus.
Replacing the toolbar action group's `:key' releases stale toolbar focus via
ETAF's own lifecycle so subsequent `point + RET' on body links is never
redirected back to the toolbar."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (when (and rt (etaf-runtime-mounted-p rt)
               (memq (etaf-focused-host-ref rt) etaf-web--toolbar-focus-refs))
      (etaf-set-value (plist-get session :chrome-gen)
                      (1+ (or (etaf-value (plist-get session :chrome-gen)) 0))))))

(defun etaf-web--pressable-at-p (pos)
  "Return non-nil when POS carries a pointer-activatable Host keymap."
  (when (and (integer-or-marker-p pos)
             (<= (point-min) pos) (< pos (point-max))
             (not (eq (char-after pos) ?\n)))
    (let* ((km (get-text-property pos 'keymap))
           (cmd (and (keymapp km) (lookup-key km [mouse-1]))))
      (and (commandp cmd) t))))

(defun etaf-web--trigger-at (rt pos)
  "Trigger the innermost enabled `:on-press' Host at POS in RT.
Return non-nil when a Host handler fired."
  (when (and rt (etaf-runtime-mounted-p rt)
             (integer-or-marker-p pos)
             (<= (point-min) pos) (< pos (point-max))
             (not (eq (char-after pos) ?\n)))
    (let ((last-input-event ?\r))
      (cl-some (lambda (hid)
                 (etaf-runtime-trigger-host-press rt hid))
               (etaf-runtime-host-id-at rt pos)))))

(defun etaf-web--line-link-position ()
  "Return the nearest position on the current body line with a pressable Host.
Skips row 1 (the fixed toolbar) so padding spaces on the toolbar never trigger
accidental button activation, while leading/trailing padding on centered heading
links in the reading column resolves cleanly to the link run."
  (when (> (line-number-at-pos) 1)
    (let* ((here (point))
           (bol (line-beginning-position))
           (eol (line-end-position))
           (best nil)
           (best-dist most-positive-fixnum)
           (p bol))
      (while (< p eol)
        (let ((next (next-single-property-change p 'keymap nil eol)))
          (when (etaf-web--pressable-at-p p)
            (let ((dist (cond ((< here p) (- p here))
                              ((>= here next) (1+ (- here next)))
                              (t 0))))
              (when (< dist best-dist)
                (setq best p best-dist dist))))
          (setq p next)))
      best)))

(defun etaf-web--activate-at-point ()
  "Activate the link or control at point, or the link on the current body line.
When point rests on leading or trailing padding of a centered heading link
\(where the inner link run's hit box does not paint padding cells), resolves to
that line's link run instead of failing."
  (let* ((session (etaf-web--current-session))
         (buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf)))
         (focused (and rt (etaf-runtime-mounted-p rt) (etaf-focused-host-ref rt)))
         (at-focused (and focused
                          (eql (point) (etaf-host-ref-position rt focused)))))
    (cond
     (at-focused
      (etaf-activate rt))
     ((etaf-web--pressable-at-p (point))
      (when (memq focused etaf-web--toolbar-focus-refs)
        (etaf-web--bump-chrome-if-focused session)
        (when rt (etaf-runtime-flush rt)))
      (unless (etaf-web--trigger-at rt (point))
        (etaf-activate rt)))
     (t
      (if-let* ((target (etaf-web--line-link-position)))
          (progn
            (when (memq focused etaf-web--toolbar-focus-refs)
              (etaf-web--bump-chrome-if-focused session)
              (when rt (etaf-runtime-flush rt)))
            (goto-char target)
            (unless (etaf-web--trigger-at rt target)
              (etaf-activate rt)))
        (message "当前位置没有可激活的链接或控件"))))))

(defun etaf-web--vertical-command-p (cmd)
  "Return non-nil when CMD is a vertical cursor-movement command."
  (or (memq cmd '(etaf-web--cursor-next-line
                  etaf-web--cursor-previous-line
                  next-line previous-line))
      (and (symbolp cmd)
           (equal (symbol-name cmd) "etaf-key-direction"))))

(defun etaf-web--cursor-move-char (delta)
  "Move cursor horizontally by DELTA characters, clamping within buffer bounds."
  (setq etaf-web--goal-column nil)
  (let ((target (max (point-min) (min (point-max) (+ (point) delta)))))
    (goto-char target)
    (etaf-web--sync-window-point target)))

(defun etaf-web--cursor-step-line (delta)
  "Move cursor vertically by DELTA lines, auto-scrolling enclosing viewport."
  (let* ((rt (etaf-runtime-for-buffer (current-buffer)))
         (col (or goal-column
                  (and (etaf-web--vertical-command-p last-command)
                       etaf-web--goal-column)
                  (current-column)))
         (step (if (< delta 0) -1 1))
         (count (abs delta)))
    (setq etaf-web--goal-column col)
    (dotimes (_ count)
      (let* ((sref (and rt (etaf-runtime-mounted-p rt)
                        (etaf-host-ref-at
                         rt (point)
                         (lambda (r) (etaf-web--scroll-host-p rt r)))))
             (range (and sref (etaf-web--scroll-line-range rt sref)))
             (top-line (car range))
             (bot-line (cdr range))
             (cur-line (line-number-at-pos (point))))
        (cond
         ;; At bottom edge of scrollable pane: scroll pane down 1 row.
         ((and (> step 0) sref bot-line (>= cur-line bot-line))
          (condition-case _err (etaf-scroll-by rt sref 1) (etaf-runtime-error nil))
          (goto-char (point-min))
          (forward-line (max 0 (1- bot-line)))
          (move-to-column col))
         ;; Normal move down inside buffer.
         ((> step 0)
          (when (< (line-end-position) (point-max))
            (forward-line 1)
            (move-to-column col)))
         ;; At top edge of scrollable pane with scroll offset > 0: scroll up 1 row.
         ((and (< step 0) sref top-line (<= cur-line top-line)
               (> (or (condition-case _err
                          (etaf-scroll-offset rt sref)
                        (etaf-runtime-error nil))
                      0)
                  0))
          (condition-case _err (etaf-scroll-by rt sref -1) (etaf-runtime-error nil))
          (goto-char (point-min))
          (forward-line (max 0 (1- top-line)))
          (move-to-column col))
         ;; Normal move up inside buffer.
         ((< step 0)
          (when (> cur-line 1)
            (forward-line -1)
            (move-to-column col))))))
    (etaf-web--sync-window-point (point))))

(defun etaf-web--cursor-next-line (&optional arg)
  "Move cursor down ARG lines (default 1), scrolling the viewport at bottom."
  (handle-shift-selection)
  (etaf-web--cursor-step-line (or arg (prefix-numeric-value current-prefix-arg))))

(defun etaf-web--cursor-previous-line (&optional arg)
  "Move cursor up ARG lines (default 1), scrolling the viewport at top."
  (handle-shift-selection)
  (etaf-web--cursor-step-line (- (or arg (prefix-numeric-value current-prefix-arg)))))

(defun etaf-web--cursor-forward-char (&optional arg)
  "Move cursor forward ARG characters (default 1)."
  (handle-shift-selection)
  (etaf-web--cursor-move-char (or arg (prefix-numeric-value current-prefix-arg))))

(defun etaf-web--cursor-backward-char (&optional arg)
  "Move cursor backward ARG characters (default 1)."
  (handle-shift-selection)
  (etaf-web--cursor-move-char (- (or arg (prefix-numeric-value current-prefix-arg)))))

(defun etaf-web--cursor-beginning-of-line ()
  "Move cursor to first non-space char in current pane line, or line start."
  (handle-shift-selection)
  (setq etaf-web--goal-column nil)
  (let* ((rt (etaf-runtime-for-buffer (current-buffer)))
         (sref (and rt (etaf-runtime-mounted-p rt)
                    (etaf-host-ref-at
                     rt (point)
                     (lambda (r) (etaf-web--scroll-host-p rt r)))))
         (span (etaf-web--pane-line-span rt sref))
         (beg (car span))
         (end (cdr span))
         (first-nonws
          (save-excursion
            (goto-char beg)
            (skip-chars-forward " \t" end)
            (if (< (point) end) (point) beg)))
         (bol (line-beginning-position))
         (target (cond
                  ((not (= (point) first-nonws)) first-nonws)
                  ((not (= (point) beg)) beg)
                  (t bol))))
    (goto-char target)
    (etaf-web--sync-window-point target)))

(defun etaf-web--cursor-end-of-line ()
  "Move cursor after last non-space char in current pane line, or line end."
  (handle-shift-selection)
  (setq etaf-web--goal-column nil)
  (let* ((rt (etaf-runtime-for-buffer (current-buffer)))
         (sref (and rt (etaf-runtime-mounted-p rt)
                    (etaf-host-ref-at
                     rt (point)
                     (lambda (r) (etaf-web--scroll-host-p rt r)))))
         (span (etaf-web--pane-line-span rt sref))
         (beg (car span))
         (end (cdr span))
         (last-nonws
          (save-excursion
            (goto-char end)
            (skip-chars-backward " \t" beg)
            (if (> (point) beg) (point) end)))
         (eol (line-end-position))
         (target (cond
                  ((not (= (point) last-nonws)) last-nonws)
                  ((not (= (point) end)) end)
                  (t eol))))
    (goto-char target)
    (etaf-web--sync-window-point target)))

(defun etaf-web--beginning-of-page ()
  "Scroll active pane to the top and place cursor on its first content line."
  (handle-shift-selection)
  (setq etaf-web--goal-column nil)
  (let* ((rt (etaf-runtime-for-buffer (current-buffer)))
         (sref (etaf-web--active-scroll-ref rt)))
    (when sref
      (condition-case _err (etaf-scroll-to rt sref 'start)
        ((etaf-event-error etaf-runtime-error) nil)))
    (let ((pt (or (and sref (etaf-web--first-content-pos-in-pane rt sref nil))
                  (point-min))))
      (goto-char pt)
      (etaf-web--sync-window-point pt))))

(defun etaf-web--end-of-page ()
  "Scroll active pane to the bottom and place cursor on its last content line."
  (handle-shift-selection)
  (setq etaf-web--goal-column nil)
  (let* ((rt (etaf-runtime-for-buffer (current-buffer)))
         (sref (etaf-web--active-scroll-ref rt)))
    (when sref
      (condition-case _err (etaf-scroll-to rt sref 'end)
        ((etaf-event-error etaf-runtime-error) nil)))
    (let ((pt (or (and sref (etaf-web--first-content-pos-in-pane rt sref t))
                  (point-max))))
      (goto-char pt)
      (etaf-web--sync-window-point pt))))

(defun etaf-web--handle-direction (session direction)
  "Handle arrow DIRECTION in SESSION as normal Emacs cursor movement.
Releases control when a text input is active or a splitter/slider holds focus."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (if (or (not (and rt (etaf-runtime-mounted-p rt)))
            (etaf-text-input-active-p rt))
        'release
      (with-current-buffer buf
        (let* ((focused (etaf-focused-host-ref rt))
               (focused-props (and focused (etaf-runtime-host-props-for rt focused)))
               (focused-role (and focused-props (plist-get focused-props :role))))
          (if (and focused
                   (memq focused-role '(separator slider))
                   (eql (point) (etaf-host-ref-position rt focused)))
              'release
            (handle-shift-selection)
            (pcase direction
              ('right (etaf-web--cursor-move-char 1))
              ('left  (etaf-web--cursor-move-char -1))
              ('down  (etaf-web--cursor-step-line 1))
              ('up    (etaf-web--cursor-step-line -1)))
            'handled))))))

(defun etaf-web--copy-url-at-point ()
  "Copy link URL at point (if any) or the current page URL to the kill ring."
  (let* ((session (etaf-web--current-session))
         (help (get-text-property (point) 'help-echo))
         (link-url
          (when (stringp help)
            (cond
             ((string-match "https?://[^ \t\n\r\"'<>()（）]+" help)
              (match-string 0 help))
             ((string-match "file://[^ \t\n\r\"'<>()（）]+" help)
              (match-string 0 help)))))
         (url (or link-url (etaf-value (plist-get session :url)) "")))
    (if (string-empty-p url)
        (message "当前页面没有可复制的地址")
      (kill-new url)
      (message "已复制地址: %s" url))))

(defun etaf-web--scroll-page (step)
  "Scroll the active page viewport STEP screens in the current browser buffer."
  (when-let* ((buf (and (derived-mode-p 'fundamental-mode) (current-buffer)))
              (rt (and (etaf-app-state buf) (etaf-runtime-for-buffer buf)))
              (sref (etaf-web--active-scroll-ref rt)))
    (let* ((win (get-buffer-window buf t))
           (rows (if (window-live-p win) (window-body-height win) 24))
           (delta (* step (max 3 (- rows 3)))))
      (with-current-buffer buf
        (let ((pt (point)))
          (condition-case nil
              (etaf-scroll-by rt sref delta)
            (etaf-runtime-error nil))
          (goto-char (max (point-min) (min (point-max) pt)))
          (etaf-web--sync-window-point (point)))))))

(defun etaf-web-scroll-page-down ()
  "Scroll the page down by one screen."
  (etaf-web--scroll-page 1))

(defun etaf-web-scroll-page-up ()
  "Scroll the page up by one screen."
  (etaf-web--scroll-page -1))

(defun etaf-web--sync-history-refs (session)
  "Update reactive `:can-back' and `:can-forward' refs on SESSION."
  (let ((idx (or (plist-get session :history-index) -1))
        (len (length (plist-get session :history))))
    (etaf-batch
      (etaf-set-value (plist-get session :can-back) (> idx 0))
      (etaf-set-value (plist-get session :can-forward) (and (>= idx 0) (< idx (1- len)))))))

;;; ---------------------------------------------------------------------------
;;; Retained-Host smooth progress bar animation (zero full-view rerender)
;;; ---------------------------------------------------------------------------

(defun etaf-web--stop-anim (session)
  "Cancel any running inline progress easing timer on SESSION."
  (when-let* ((tm (plist-get session :anim-timer)))
    (when (timerp tm) (cancel-timer tm))
    (plist-put session :anim-timer nil)))

(defun etaf-web--patch-progress-hosts (session)
  "Update retained inline text-progress Host in-place without rerendering."
  (let* ((buf (plist-get session :buffer))
         (rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (when (and rt (etaf-runtime-mounted-p rt)
               (not (etaf-value (plist-get session :address-editing)))
               (etaf-runtime-host-props-for rt 'web-status))
      (let* ((vw (max 44 (or (etaf-value (plist-get session :viewport-width)) 96)))
             (narrow (< vw etaf-web--narrow-breakpoint))
             (prog (or (plist-get session :progress-display) 0.0))
             (phase (etaf-value (plist-get session :phase)))
             (stage (etaf-value (plist-get session :stage-label)))
             (elapsed (if (plist-get session :started-at)
                          (- (float-time) (plist-get session :started-at))
                        0.0))
             (page (etaf-value (plist-get session :page)))
             (mode-label (and (listp page) (plist-get page :mode-label)))
             (status-str (etaf-web--status-text
                          phase stage elapsed prog
                          (etaf-value (plist-get session :cached))
                          narrow mode-label)))
        (etaf-runtime-update-host-contents
         rt (list (cons 'web-status status-str)))))))

(defun etaf-web--anim-tick (session)
  "Advance inline text-progress easing via retained Host span-patch."
  (let ((buf (plist-get session :buffer)))
    (if (or (not (buffer-live-p buf))
            (not (eq (etaf-value (plist-get session :phase)) 'loading)))
        (etaf-web--stop-anim session)
      (let* ((cur (or (plist-get session :progress-display) 0.0))
             (target (or (plist-get session :progress-target) 0.15))
             ;; Ease smoothly toward target, with gentle creep up to 0.90 while waiting.
             (ceiling (max target (min 0.90 (+ target 0.35))))
             (step (if (< cur target)
                       (max 0.015 (* 0.22 (- target cur)))
                     (* 0.018 (- ceiling cur))))
             (next (min 0.96 (+ cur step))))
        (plist-put session :progress-display next)
        (etaf-web--patch-progress-hosts session)))))

(defun etaf-web--start-anim (session)
  "Start 60 ms retained-Host progress easing timer for SESSION."
  (etaf-web--stop-anim session)
  (plist-put session :started-at (float-time))
  (plist-put session :anim-timer
             (run-with-timer etaf-web--anim-interval etaf-web--anim-interval
                             #'etaf-web--anim-tick session)))

(defun etaf-web--finish-progress-bar (session)
  "Stop progress animation cleanly; idle header shows minimal status only."
  (etaf-web--stop-anim session)
  (plist-put session :progress-target 1.0)
  (plist-put session :progress-display 1.0))


(provide 'etaf-web-nav)
;;; etaf-web-nav.el ends here
