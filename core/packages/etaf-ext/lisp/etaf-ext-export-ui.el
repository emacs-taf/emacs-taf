;;; etaf-ext-export-ui.el --- Compact export popup & extension registration -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Provides the compact floating export popup (`etaf-ext-export--popup-view'),
;; lifecycle handlers and declarative `etaf-ext' extension registration
;; (`etaf-ext-export-register') for the built-in vector PDF/SVG export feature.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-ext-core)
(require 'etaf-ext-runtime)
(require 'etaf-ext-export-color)
(require 'etaf-ext-export-snapshot)
(require 'etaf-ext-export-svg)
(require 'etaf-ext-export-pdf)
(require 'etaf-ext-export-preview)

;;;; Compact Floating Popup

(defun etaf-ext-export--popup-estimate-pages (snap opts)
  "Compute page count for SNAP under OPTS without re-snapshotting."
  (if snap
      (length (plist-get (etaf-ext-export--paginate
                          snap
                          (plist-get opts :page-mode)
                          (plist-get opts :margin)
                          (plist-get opts :page-numbers))
                         :pages))
    1))

(defun etaf-ext-export--popup-run-export (ctx state-ref format)
  "Hide popup on CTX, prompt for path and run FORMAT export from STATE-REF."
  (let* ((rt (etaf-ext-ctx-runtime ctx))
         (st (etaf-value state-ref))
         (ext (if (eq format 'svg) "svg" "pdf")))
    (etaf-ext-hide-popup ctx)
    (let* ((dest (etaf-ext-export--prompt-output-path rt ext))
           (res (if (eq format 'svg)
                    (etaf-ext-export-svg dest
                                         :runtime rt
                                         :page-mode (plist-get st :page-mode)
                                         :theme (plist-get st :theme)
                                         :page-numbers (plist-get st :page-numbers)
                                         :margin (plist-get st :margin))
                  (etaf-ext-export-pdf dest
                                       :runtime rt
                                       :page-mode (plist-get st :page-mode)
                                       :theme (plist-get st :theme)
                                       :page-numbers (plist-get st :page-numbers)
                                       :margin (plist-get st :margin)))))
      (etaf-ext-export--notify-exported ctx res)
      res)))

(defun etaf-ext-export--popup-options-view (st muted set-opt)
  "Build compact four-row segmented options block for ST using SET-OPT."
  (let ((single-p (eq (plist-get st :page-mode) 'single)))
    (etaf-node
     'column '(:width stretch :item-gap (lh 0) :padding ((lh 0) (ch 0)))
     (list
      (etaf-node
       'flex '(:align-items center :gap ((lh 0) (ch 1)))
       (list (etaf-node 'text (list :color muted) '("分页"))
             (etaf-view
              (etaf-ui-segmented
               :value (plist-get st :page-mode)
               :options '((a4 . "A4") (letter . "Letter") (single . "单页"))
               :on-change (lambda (v) (funcall set-opt :page-mode v))))))
      (etaf-node
       'flex '(:align-items center :gap ((lh 0) (ch 1)))
       (list (etaf-node 'text (list :color muted) '("配色"))
             (etaf-view
              (etaf-ui-segmented
               :value (plist-get st :theme)
               :options '((current . "跟随主题") (light . "亮色打印"))
               :on-change (lambda (v) (funcall set-opt :theme v))))))
      (etaf-node
       'flex '(:align-items center :gap ((lh 0) (ch 1)))
       (list (etaf-node 'text (list :color muted) '("边距"))
             (etaf-view
              (etaf-ui-segmented
               :value (plist-get st :margin)
               :options '((16 . "紧凑") (28 . "标准") (40 . "宽松"))
               :on-change (lambda (v) (funcall set-opt :margin v))))))
      (etaf-node
       'flex '(:align-items center :gap ((lh 0) (ch 1)))
       (list (etaf-node 'text (list :color muted) '("页码"))
             (etaf-view
              (etaf-ui-segmented
               :value (plist-get st :page-numbers)
               :disabled single-p
               :options '((t . "显示") (nil . "隐藏"))
               :on-change (lambda (v) (funcall set-opt :page-numbers v))))))))))

(defun etaf-ext-export--popup-keys (ctx state-ref st set-opt do-preview
                                        do-close)
  "Build keybinding alist for the compact export popup."
  (let ((page-mode (plist-get st :page-mode))
        (theme-opt (plist-get st :theme))
        (margin (plist-get st :margin))
        (page-nums (plist-get st :page-numbers))
        (rsvg-ok (plist-get st :rsvg-ok))
        (single-p (eq (plist-get st :page-mode) 'single)))
    (list (list "p" (lambda ()
                      (when rsvg-ok
                        (etaf-ext-export--popup-run-export
                         ctx state-ref 'pdf)))
                "导出 PDF")
          (list "s" (lambda ()
                      (etaf-ext-export--popup-run-export
                       ctx state-ref 'svg))
                "导出 SVG")
          (list "v" do-preview "打开预览")
          (list "m" (lambda ()
                      (funcall set-opt :page-mode
                               (etaf-ext-export--cycle-ring
                                page-mode etaf-ext-export--page-mode-ring)))
                "切换分页")
          (list "t" (lambda ()
                      (funcall set-opt :theme
                               (if (eq theme-opt 'current) 'light 'current)))
                "切换配色")
          (list "b" (lambda ()
                      (funcall set-opt :margin
                               (etaf-ext-export--cycle-ring
                                margin etaf-ext-export--margin-presets)))
                "切换页边距")
          (list "#" (lambda ()
                      (unless single-p
                        (funcall set-opt :page-numbers (not page-nums))))
                "开关页码")
          (list "n" (lambda ()
                      (unless single-p
                        (funcall set-opt :page-numbers (not page-nums))))
                "开关页码")
          (list "q" do-close "关闭面板"))))

(etaf-define-component etaf-ext-export--popup-component
    (&key ctx state-ref theme-ref snap title)
  "Reactive compact floating export popup (in-place updates, zero flicker)."
  :render
  (let* ((st (etaf-value state-ref))
         (theme (etaf-value theme-ref))
         (pages (or (plist-get st :pages) 1))
         (rsvg-ok (plist-get st :rsvg-ok))
         (bg (plist-get theme :ext-panel))
         (fg (plist-get theme :ext-fg))
         (muted (plist-get theme :ext-muted))
         (danger (plist-get theme :ext-danger))
         (danger-bg (plist-get theme :ext-danger-soft))
         (set-opt
          (lambda (k v)
            (let* ((next (plist-put (copy-sequence (etaf-value state-ref)) k v))
                   (pg (etaf-ext-export--popup-estimate-pages snap next)))
              (setq next (plist-put next :pages pg))
              (etaf-ext-export--save-prefs ctx next)
              (etaf-ext-ctx-set-state ctx (list :opts next :theme-ref theme-ref))
              (etaf-set-value state-ref next))))
         (do-close (lambda () (etaf-ext-hide-popup ctx)))
         (do-preview (lambda ()
                       (etaf-ext-hide-popup ctx)
                       (etaf-ext-export--open-preview
                        (etaf-ext-ctx-runtime ctx) ctx)))
         (header
          (etaf-node
           'flex '(:width stretch :justify-content space-between
                   :align-items center)
           (list
            (etaf-node
             'flex '(:align-items center :gap ((lh 0) (ch 1)))
             (list
              (etaf-node 'text (list :color fg :font-weight 'bold) '("页面导出"))
              (etaf-view
               (etaf-ui-badge
                :text (if rsvg-ok (format "预计 %d 页" pages) "缺 rsvg-convert")
                :variant (if rsvg-ok 'info 'danger)))))
            (etaf-view
             (etaf-ui-button :label "[×]" :variant 'ghost :pointer 'hand
                          :color muted :padding '((lh 0) (ch 0))
                          :on-press do-close)))))
         (actions
          (etaf-node
           'flex '(:width stretch :justify-content space-between
                   :align-items center :gap ((lh 0) (ch 1)))
           (list
            (etaf-view
             (etaf-ui-button :label "预览 (v)" :variant 'ghost :pointer 'hand
                          :on-press do-preview))
            (etaf-node
             'flex '(:align-items center :gap ((lh 0) (ch 1)))
             (list
              (etaf-view
               (etaf-ui-button
                :label "导出 SVG (s)" :variant 'secondary :pointer 'hand
                :on-press (lambda ()
                            (etaf-ext-export--popup-run-export
                             ctx state-ref 'svg))))
              (etaf-view
               (etaf-ui-button
                :label "导出 PDF (p)" :variant 'primary
                :disabled (not rsvg-ok) :pointer (when rsvg-ok 'hand)
                :on-press (lambda ()
                            (etaf-ext-export--popup-run-export
                             ctx state-ref 'pdf))))))))))
    (etaf-node
     'column
     (list :width 'stretch :background-color bg :color fg
           :padding '((lh 1) (ch 2)) :item-gap '(lh 0)
           :focus-scope 'modal :on-dismiss do-close
           :keys (etaf-ext-export--popup-keys
                  ctx state-ref st set-opt do-preview do-close))
     (delq
      nil
      (list
       header
       (etaf-node 'text (list :color muted) (list (format "目标：%s" title)))
       (etaf-view (etaf-ui-divider :orientation 'horizontal))
       (etaf-ext-export--popup-options-view st muted set-opt)
       (unless rsvg-ok
         (etaf-node
          'box (list :width 'stretch :background-color danger-bg
                     :padding '((lh 0) (ch 1)))
          (list (etaf-node
                 'text (list :color danger)
                 (list (format "缺 rsvg-convert（%s；SVG 可用）"
                               (etaf-ext-export--rsvg-install-hint)))))))
       (etaf-view (etaf-ui-divider :orientation 'horizontal))
       actions
       (etaf-node 'box '(:padding-top (lh 1))
                  (list (etaf-node
                         'text (list :color muted)
                         '("v 预览 · p 导 PDF · s 导 SVG · q 关闭")))))))))

(defun etaf-ext-export--popup-view (ctx)
  "Build compact reactive popup View for `etaf-ext-open-popup' on CTX."
  (let* ((rt (etaf-ext-ctx-runtime ctx))
         (meta (etaf-ext-ctx-meta ctx))
         (buf (etaf-runtime-buffer rt))
         (title (truncate-string-to-width
                 (or (plist-get meta :title) (buffer-name buf)) 36 nil nil "…"))
         (prefs (etaf-ext-export--load-prefs ctx))
         (snap (when (and rt (etaf-runtime-mounted-p rt) (buffer-live-p buf))
                 (etaf-ext-export--snapshot-runtime
                  rt :theme (plist-get prefs :theme)
                  :font-family etaf-ext-export-font-family)))
         (pages (etaf-ext-export--popup-estimate-pages snap prefs))
         (rsvg-ok (and (plist-get (etaf-ext-export--doctor-report) :ready) t))
         (init (append (copy-sequence prefs)
                       (list :pages pages :rsvg-ok rsvg-ok)))
         (state-ref (etaf-ref init))
         (theme-ref (etaf-ref (etaf-ext-theme))))
    (etaf-ext-ctx-set-state ctx (list :opts init :theme-ref theme-ref))
    (etaf-node
     'etaf-ext-export--themed-root
     (list :theme theme-ref
           :render (lambda ()
                     (etaf-node 'etaf-ext-export--popup-component
                                (list :ctx ctx :state-ref state-ref
                                      :theme-ref theme-ref :snap snap
                                      :title title)
                                nil)))
     nil)))

(defun etaf-ext-export--on-theme (ctx)
  "Sync live Emacs theme changes into any active export popup on CTX."
  (when-let* ((st (etaf-ext-ctx-state ctx))
              (tref (and (listp st) (plist-get st :theme-ref))))
    (when (etaf-ref-p tref)
      (etaf-set-value tref (etaf-ext-theme)))))

(defun etaf-ext-export--on-detach (ctx)
  "Hide any open export popup cleanly on CTX detach."
  (when (etaf-ext-context-p ctx)
    (etaf-ext-hide-popup ctx)))

;;;; `etaf-ext' Command Handlers & Registration

(defun etaf-ext-export--cmd-preview (ctx)
  "Open the live vector Export Preview workspace for CTX's Runtime."
  (etaf-ext-export--open-preview (etaf-ext-ctx-runtime ctx) ctx))

(defun etaf-ext-export--cmd-pdf (ctx)
  "Prompt for destination path and export CTX's Runtime as PDF."
  (let* ((rt (etaf-ext-ctx-runtime ctx))
         (prefs (etaf-ext-export--load-prefs ctx))
         (dest (etaf-ext-export--prompt-output-path rt "pdf"))
         (res (etaf-ext-export-pdf dest
                                   :runtime rt
                                   :page-mode (plist-get prefs :page-mode)
                                   :theme (plist-get prefs :theme)
                                   :page-numbers (plist-get prefs :page-numbers)
                                   :margin (plist-get prefs :margin))))
    (etaf-ext-export--notify-exported ctx res)
    res))

(defun etaf-ext-export--cmd-svg (ctx)
  "Prompt for destination path and export CTX's Runtime as SVG."
  (let* ((rt (etaf-ext-ctx-runtime ctx))
         (prefs (etaf-ext-export--load-prefs ctx))
         (dest (etaf-ext-export--prompt-output-path rt "svg"))
         (res (etaf-ext-export-svg dest
                                   :runtime rt
                                   :page-mode (plist-get prefs :page-mode)
                                   :theme (plist-get prefs :theme)
                                   :page-numbers (plist-get prefs :page-numbers)
                                   :margin (plist-get prefs :margin))))
    (etaf-ext-export--notify-exported ctx res)
    res))

(defun etaf-ext-export-register ()
  "Register the built-in `etaf-ext-export' extension inside `etaf-ext'."
  (etaf-ext-define etaf-ext-export
    :name "页面导出 PDF / SVG"
    :version "0.2.5"
    :icon "导"
    :tone 'info
    :prefix-hint "x"
    :description "将任意已挂载 ETAF 渲染页面零浏览器实时预览并导出为真矢量 PDF 或 SVG，支持 A4/Letter 分页、单页长图与强制亮色打印。"
    :activation 'on-command
    :matches (list :apps t
                   :predicate (lambda (_rt meta _buf)
                                (not (memq (plist-get meta :app)
                                           '(etaf-ext-manager
                                             etaf-ext-export-preview)))))
    :priority 70
    :debounce 0.1
    :permissions '(keys popup notify storage)
    :commands '((preview :subkey "x" :label "打开导出预览工作台"
                         :fn etaf-ext-export--cmd-preview)
                (pdf     :subkey "p" :label "导出当前页面为 PDF"
                         :fn etaf-ext-export--cmd-pdf)
                (svg     :subkey "s" :label "导出当前页面为矢量 SVG"
                         :fn etaf-ext-export--cmd-svg))
    :popup #'etaf-ext-export--popup-view
    :on-theme #'etaf-ext-export--on-theme
    :on-detach #'etaf-ext-export--on-detach))

(etaf-ext-export-register)

(provide 'etaf-ext-export-ui)
;;; etaf-ext-export-ui.el ends here
