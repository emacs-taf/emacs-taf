;;; etaf-doc-outline.el --- Shared independent TOC side-window controller -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared independent Table-of-Contents side-window component and lifecycle
;; controller for ETAF document applications (`etaf-md', `etaf-org').
;; Does not depend on `etaf-shell'; callers supply `:open-app-fn' (typically
;; `etaf-app-open') so `etaf-doc' preserves its minimal core dependency graph.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)

(defun etaf-doc-outline-clamp-width (width &optional min-w max-w default-w)
  "Clamp TOC side-window WIDTH to `[MIN-W..MAX-W]', defaulting to DEFAULT-W."
  (let ((lo (or min-w 18))
        (hi (or max-w 60))
        (def (or default-w 28)))
    (if (integerp width)
        (max lo (min hi width))
      def)))

(defun etaf-doc-outline-row-ref (key &optional prefix)
  "Return deterministic host `:ref' symbol for outline item KEY."
  (intern (format "%s-%s" (or prefix "etaf-doc-toc-row") key)))

(defun etaf-doc-outline--palette-color (palette key &optional fallback)
  "Return semantic color KEY from PALETTE (alist or plist), or FALLBACK."
  (or (cdr (assq key palette)) (plist-get palette key) fallback))

(defun etaf-doc-outline--clamp-point (win new-start)
  "Keep WIN's `window-point' inside its scrolled viewport from NEW-START."
  (when (and (window-live-p win)
             (eq (window-buffer win) (current-buffer)))
    (let ((pt (window-point win))
          (end (window-end win nil)))
      (when (or (< pt new-start) (and end (> end new-start) (> pt end)))
        (set-window-point win new-start)))))

(defun etaf-doc-outline--row-view (entry min-lv active-key config colors)
  "Build one TOC row View for ENTRY `(LEVEL TEXT KEY)'."
  (let* ((lv (nth 0 entry))
         (text (nth 1 entry))
         (key (nth 2 entry))
         (is-active (equal key active-key))
         (indent (* 2 (min 3 (max 0 (- lv min-lv)))))
         (ref-fn (plist-get config :ref-fn))
         (on-select (plist-get config :on-select))
         (accent (plist-get colors :accent))
         (accent-soft (plist-get colors :accent-soft))
         (ink (plist-get colors :ink))
         (muted (plist-get colors :muted))
         (rest-border (plist-get colors :rest-border))
         (hover (plist-get colors :hover)))
    (etaf-node
     'box
     (append
      (list :key key
            :ref (if (functionp ref-fn)
                     (funcall ref-fn key)
                   (etaf-doc-outline-row-ref key))
            :width 'stretch
            :box-sizing 'border-box
            :padding (list '(lh 0) '(ch 1) '(lh 0) (list 'ch (+ 2 indent)))
            :border-left (list '(px 2) 'solid
                               (if is-active accent rest-border))
            :wrap-mode 'word
            :color (cond (is-active accent)
                         ((= lv min-lv) ink)
                         (t muted))
            :font-weight (when (or is-active (= lv min-lv)) 'bold)
            :role 'link :tab-index 0
            :pointer (unless is-active 'hand)
            :aria-selected (when is-active t)
            :help-echo (format "跳转到 %s" text)
            :on-press (lambda ()
                        (when (functionp on-select)
                          (funcall on-select key entry))))
      (when is-active (list :background-color accent-soft))
      (when (and hover (not is-active))
        (list :hover-style (list :background-color hover))))
     (list (etaf-node 'box
                      (list :flex-grow 1 :flex-basis '(px 0)
                            :min-width '(px 0) :wrap-mode 'word)
                      (list (etaf-node 'text nil (list text))))))))

(etaf-define-component etaf-doc--outline-app (&key config)
  "Shared reactive TOC side-window component driven by plist CONFIG."
  :setup
  (when-let* ((tokens-fn (plist-get config :tokens-fn)))
    (etaf-theme-provide
     (etaf-computed (lambda () (funcall tokens-fn)))))
  :render
  (let* ((entries (funcall (plist-get config :entries-fn)))
         (palette (funcall (plist-get config :palette-fn)))
         (active-fn (plist-get config :active-key-fn))
         (active-key (or (and (functionp active-fn) (funcall active-fn entries))
                         (nth 2 (car entries))))
         (hover-p (if-let* ((hf (plist-get config :hover-p-fn)))
                      (funcall hf)
                    t))
         (bg-fn (plist-get config :background-fn))
         (bg (and (functionp bg-fn) (funcall bg-fn)))
         (ink (etaf-doc-outline--palette-color palette :ink "#1f2328"))
         (muted (etaf-doc-outline--palette-color palette :muted "#9198a1"))
         (faint (etaf-doc-outline--palette-color palette :faint muted))
         (border (etaf-doc-outline--palette-color palette :border "#d1d9e0"))
         (accent (etaf-doc-outline--palette-color palette :accent "#4493f8"))
         (accent-soft (etaf-doc-outline--palette-color palette :accent-soft))
         (hover (when hover-p
                  (etaf-doc-outline--palette-color
                   palette :panel2 (etaf-doc-outline--palette-color palette :panel))))
         (rest-border (or bg (etaf-doc-outline--palette-color palette :bg border)))
         (colors (list :ink ink :muted muted :accent accent
                       :accent-soft accent-soft :rest-border rest-border :hover hover))
         (min-lv (if entries (apply #'min (mapcar #'car entries)) 1))
         (count (length entries))
         (region (or (plist-get config :region)
                     '(:id doc-outline :label "文档目录" :key "w"
                       :direct t :number-mode activate))))
    (etaf-node
     'column
     (append
      (list :width '(vw 100)
            :color ink
            :item-gap '(lh 0)
            :aria-label "文档目录"
            :region region
            :on-direction
            (lambda (direction)
              (pcase direction
                ('down
                 (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                   (etaf-scroll-viewport rt 1))
                 'handled)
                ('up
                 (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                   (etaf-scroll-viewport rt -1))
                 'handled)
                (_ 'release))))
      (when bg (list :background-color bg)))
     (append
      (list
       (etaf-node
        'flex
        (list :width 'stretch :align-items 'center
              :padding '((lh 0) (ch 2))
              :border-bottom (list '(px 1) 'solid border))
        (delq nil
              (list
               (etaf-node 'text (list :font-weight 'bold :color ink) (list "目录"))
               (when (> count 0)
                 (etaf-node 'text (list :color faint) (list (format " · %d" count))))
               (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :min-width '(ch 1)) nil)
               (etaf-node 'text
                          (append
                           (list :color muted :role 'button :tab-index 0 :pointer 'hand
                                 :help-echo "关闭目录侧窗（c 或 q）"
                                 :on-press (lambda () (etaf-doc-outline-close config)))
                           (when hover (list :hover-style (list :background-color hover))))
                          (list "×")))))
       (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil))
      (if (null entries)
          (list (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 2)))
                           (list (etaf-node 'text (list :color muted)
                                            (list "（文档暂无标题）")))))
        (mapcar (lambda (entry)
                  (etaf-doc-outline--row-view entry min-lv active-key config colors))
                entries))))))

(defun etaf-doc-outline--apply-viewport (toc-buffer active-ref keep-viewport saved-line)
  "Position TOC-BUFFER's window for ACTIVE-REF.
When KEEP-VIEWPORT is non-nil, pin `window-start' to SAVED-LINE."
  (when (and (buffer-live-p toc-buffer) active-ref)
    (when-let* ((ort (etaf-runtime-for-buffer toc-buffer))
                ((etaf-runtime-mounted-p ort))
                (owin (get-buffer-window toc-buffer t))
                ((window-live-p owin))
                (pos (etaf-host-ref-position ort active-ref)))
      (with-current-buffer toc-buffer
        (cond
         (keep-viewport
          (set-window-point owin pos)
          (when (and (integerp saved-line) (> saved-line 0))
            (let ((start-pos (save-excursion
                               (goto-char (point-min))
                               (forward-line (1- saved-line))
                               (point))))
              (set-window-start owin start-pos t))))
         ((pos-visible-in-window-p pos owin)
          (set-window-point owin pos))
         (t
          (set-window-point owin pos)
          (with-selected-window owin
            (goto-char pos)
            (recenter))))))))

(defun etaf-doc-outline-sync-viewport (toc-buffer active-ref &optional keep-viewport still-active-fn)
  "Sync TOC-BUFFER's open outline window to ACTIVE-REF.
When KEEP-VIEWPORT is non-nil (e.g. clicking inside the outline), keeps
`window-start' pinned so the sidebar never jumps; otherwise preserves
`window-start' while ACTIVE-REF is visible and recenters only when off-screen.
When STILL-ACTIVE-FN is provided, re-applies on `etaf-next-tick' while it
returns non-nil."
  (when (and (buffer-live-p toc-buffer) active-ref)
    (when-let* ((ort (etaf-runtime-for-buffer toc-buffer))
                ((etaf-runtime-mounted-p ort)))
      (let* ((owin (get-buffer-window toc-buffer t))
             (saved-line (and (window-live-p owin)
                              (with-current-buffer toc-buffer
                                (line-number-at-pos (window-start owin))))))
        (etaf-doc-outline--apply-viewport toc-buffer active-ref keep-viewport saved-line)
        (etaf-runtime-flush ort)
        (etaf-doc-outline--apply-viewport toc-buffer active-ref keep-viewport saved-line)
        (etaf-next-tick
         (lambda ()
           (when (or (null still-active-fn) (funcall still-active-fn))
             (etaf-doc-outline--apply-viewport
              toc-buffer active-ref keep-viewport saved-line))))))))

(defun etaf-doc-outline-close (config)
  "Close and clean up the independent TOC side window described by CONFIG."
  (when config
    (let* ((preview-buf (funcall (plist-get config :get-preview-buffer)))
           (preview-win (and (buffer-live-p preview-buf)
                             (get-buffer-window preview-buf t)))
           (buf (funcall (plist-get config :get-toc-buffer)))
           (win (and (buffer-live-p buf) (get-buffer-window buf t)))
           (was-selected (and (window-live-p win) (eq win (selected-window)))))
      (funcall (plist-get config :set-toc-open) nil)
      (funcall (plist-get config :set-toc-buffer) nil)
      (when (buffer-live-p buf)
        (when (and (window-live-p win) (not (one-window-p t)))
          (delete-window win))
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (etaf-unmount rt))
        (when (buffer-live-p buf)
          (kill-buffer buf)))
      (when (and was-selected (window-live-p preview-win))
        (select-window preview-win)))))

(defun etaf-doc-outline-open (config)
  "Open or focus the independent TOC side window described by CONFIG."
  (let* ((preview-buf (funcall (plist-get config :get-preview-buffer)))
         (preview-win (or (and (buffer-live-p preview-buf)
                               (get-buffer-window preview-buf t))
                          (selected-window)))
         (side (if (eq (plist-get config :side) 'right) 'right 'left))
         (width (etaf-doc-outline-clamp-width (plist-get config :width)))
         (alist `((side . ,side) (slot . 0) (window-width . ,width)
                  (preserve-size . (t . nil))))
         (existing (funcall (plist-get config :get-toc-buffer)))
         (on-before (plist-get config :on-before-open)))
    (when (functionp on-before)
      (funcall on-before))
    (funcall (plist-get config :set-toc-open) t)
    (let* ((buf
            (if (buffer-live-p existing)
                (progn
                  (display-buffer-in-side-window existing alist)
                  existing)
              (let* ((name (generate-new-buffer-name
                            (or (plist-get config :buffer-name) "*ETAF Outline*")))
                     (keys (plist-get config :keys))
                     (view (etaf-view (etaf-doc--outline-app :config config :keys keys)))
                     (open-fn (plist-get config :open-app-fn))
                     (bg-fn (plist-get config :background-fn))
                     (b (if (functionp open-fn)
                            (funcall open-fn name view
                                     :state (plist-get config :state)
                                     :mode-line t
                                     :display (lambda (obuf)
                                                (display-buffer-in-side-window obuf alist))
                                     :background (or bg-fn (lambda () nil))
                                     :on-close (lambda ()
                                                 (funcall (plist-get config :set-toc-open) nil)
                                                 (funcall (plist-get config :set-toc-buffer) nil)))
                          (let ((nb (get-buffer-create name)))
                            (etaf-mount nb view)
                            (display-buffer-in-side-window nb alist)
                            nb))))
                (with-current-buffer b
                  (setq-local cursor-in-non-selected-windows nil)
                  (setq-local left-fringe-width 0)
                  (setq-local right-fringe-width 0)
                  (add-hook 'window-scroll-functions
                            #'etaf-doc-outline--clamp-point nil t)
                  (add-hook 'kill-buffer-hook
                            (lambda ()
                              (when (eq (funcall (plist-get config :get-toc-buffer)) b)
                                (funcall (plist-get config :set-toc-open) nil)
                                (funcall (plist-get config :set-toc-buffer) nil)))
                            nil t))
                (funcall (plist-get config :set-toc-buffer) b)
                b)))
           (owin (get-buffer-window buf t)))
      (when (window-live-p owin)
        (set-window-fringes owin 0 0))
      (when (window-live-p preview-win)
        (select-window preview-win))
      (when-let* ((active-fn (plist-get config :active-key-fn))
                  (entries (funcall (plist-get config :entries-fn)))
                  (active-key (or (funcall active-fn entries)
                                  (nth 2 (car entries)))))
        (let* ((ref-fn (plist-get config :ref-fn))
               (ref (if (functionp ref-fn)
                        (funcall ref-fn active-key)
                      (etaf-doc-outline-row-ref active-key))))
          (etaf-doc-outline-sync-viewport buf ref nil)))
      buf)))

(defun etaf-doc-outline-toggle (config &optional arg)
  "Toggle TOC side window for CONFIG; prefix ARG forces open (>0) or close.
Return non-nil when open and nil when closed."
  (let* ((effective (or arg current-prefix-arg))
         (tbuf (funcall (plist-get config :get-toc-buffer)))
         (open-p (and (funcall (plist-get config :get-toc-open))
                      (buffer-live-p tbuf)
                      (get-buffer-window tbuf t)))
         (next (if effective (> (prefix-numeric-value effective) 0) (not open-p))))
    (if next
        (progn
          (etaf-doc-outline-open config)
          (message "目录侧窗：已打开")
          t)
      (etaf-doc-outline-close config)
      (message "目录侧窗：已关闭")
      nil)))

(provide 'etaf-doc-outline)
;;; etaf-doc-outline.el ends here
