;;; egfx-code-canvas.el --- Pure-Elisp interactive GPU call-graph canvas -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Flagship demonstration of `egfx''s pure-Elisp high-level canvas API in
;; vanilla GNU Emacs (zero ETAF dependency):
;;
;; - Parses real Elisp `defun'/`cl-defun'/`defmacro' call graphs from any `.el'
;;   file and populates a retained `egfx-canvas' with `egfx-add' and
;;   `egfx-connect'.
;; - Built-in `:draggable t`, `:hover-style`, `:focus-style`, `:pan t`,
;;   `:zoom t`, and auto-routing Bezier `egfx-connect` arrows work out of the
;;   box with zero manual edge or camera math.
;; - Keyboard stays 100% native to Emacs (`TAB', `S-TAB', `RET', `s', `u' with
;;   spring `egfx-animate` undo, `+', `-', `0', `e', `q').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(declare-function etaf-posframe-show "etaf-posframe" (view &rest options))
(declare-function etaf-posframe-hide "etaf-posframe" (&optional panel))
(declare-function pulse-momentary-highlight-one-line "pulse" (point &optional face))

(defconst egfx-code-canvas--node-w 180.0)
(defconst egfx-code-canvas--node-h 54.0)

(defvar-local egfx-code-canvas--state nil
  "Plist storing live state for the current `egfx-code-canvas' buffer.")

;; ---------------------------------------------------------------------------
;; Elisp source parser & layered layout
;; ---------------------------------------------------------------------------

(defun egfx-code-canvas--parse-file (file)
  "Parse top-level `defun'/`cl-defun'/`defmacro' nodes and call edges in FILE."
  (let ((defs (make-hash-table :test #'equal))
        (order nil))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (while (re-search-forward
              "^(\\(?:cl-\\)?def\\(?:un\\|macro\\)\\s-+\\([^ \t\n()]+\\)\\s-*\\(([^)]*)\\)?"
              nil t)
        (let* ((name (match-string-no-properties 1))
               (args (or (match-string-no-properties 2) "()"))
               (beg (match-beginning 0))
               (line (line-number-at-pos beg))
               (end (save-excursion
                      (goto-char beg)
                      (or (ignore-errors (forward-sexp 1) (point))
                          (line-end-position 20))))
               (body (buffer-substring-no-properties beg end))
               (doc (when (string-match "\"\\([^\n\"]+\\)" body)
                      (match-string 1 body)))
               (public-p (not (string-match-p "--" name))))
          (unless (gethash name defs)
            (puthash name
                     (list :id name :name name :args args :line line
                           :pos beg :doc (or doc "") :public public-p
                           :body body :in 0 :out 0)
                     defs)
            (push name order)))))
    (let ((all-names (nreverse order))
          (edges nil))
      (dolist (from all-names)
        (let* ((info (gethash from defs))
               (body (plist-get info :body)))
          (dolist (to all-names)
            (when (and (not (string= from to))
                       (string-match-p
                        (concat "\\(?:(\\|#'\\)" (regexp-quote to) "\\(?:[ \t\n)]\\|$\\)")
                        body))
              (push (cons from to) edges)
              (plist-put info :out (1+ (plist-get info :out)))
              (let ((ti (gethash to defs)))
                (plist-put ti :in (1+ (plist-get ti :in))))))))
      (let* ((scored
              (sort (mapcar (lambda (n) (gethash n defs)) all-names)
                    (lambda (a b)
                      (let ((sa (+ (* 4 (+ (plist-get a :in) (plist-get a :out)))
                                   (if (plist-get a :public) 3 0)))
                            (sb (+ (* 4 (+ (plist-get b :in) (plist-get b :out)))
                                   (if (plist-get b :public) 3 0))))
                        (if (= sa sb)
                            (< (plist-get a :line) (plist-get b :line))
                          (> sa sb))))))
             (picked (cl-subseq scored 0 (min 12 (length scored))))
             (kept (make-hash-table :test #'equal)))
        (dolist (n picked) (puthash (plist-get n :id) n kept))
        (list :file file
              :nodes picked
              :edges (cl-remove-if-not
                      (lambda (e) (and (gethash (car e) kept) (gethash (cdr e) kept)))
                      (nreverse edges)))))))

(defun egfx-code-canvas--layout (parsed)
  "Assign 3-column world `(X . Y)' coordinates for PARSED nodes."
  (let ((cols (list nil nil nil))
        (pos-table (make-hash-table :test #'equal)))
    (dolist (n (plist-get parsed :nodes))
      (let* ((in (plist-get n :in))
             (out (plist-get n :out))
             (col (cond
                   ((and (plist-get n :public) (> out 0)) 0)
                   ((and (= in 0) (> out 0)) 0)
                   ((and (> in 0) (= out 0)) 2)
                   (t 1))))
        (push n (nth col cols))))
    (let ((col-x '(36.0 296.0 556.0)))
      (dotimes (c 3)
        (let ((items (sort (nth c cols)
                           (lambda (a b) (< (plist-get a :line) (plist-get b :line)))))
              (y 64.0))
          (dolist (n items)
            (puthash (plist-get n :id) (cons (nth c col-x) y) pos-table)
            (setq y (+ y 82.0))))))
    pos-table))

;; ---------------------------------------------------------------------------
;; Emacs actions (jump to source, spring undo, posframe preview)
;; ---------------------------------------------------------------------------

(defun egfx-code-canvas--jump-to-node (state id)
  "Open STATE's source file in a sibling Emacs window at node ID's line."
  (when-let* ((node (cl-find id (plist-get state :nodes)
                             :key (lambda (n) (plist-get n :id))
                             :test #'equal))
              (file (plist-get state :file))
              (line (plist-get node :line)))
    (let* ((canvas-win (selected-window))
           (src-buf (find-file-noselect file))
           (other (or (get-buffer-window src-buf)
                      (next-window canvas-win 'no-minibuf))))
      (when (eq other canvas-win)
        (setq other (split-window-right)))
      (set-window-buffer other src-buf)
      (with-selected-window other
        (goto-char (point-min))
        (forward-line (1- line))
        (recenter)
        (when (require 'pulse nil t)
          (pulse-momentary-highlight-one-line (point))))
      (select-window canvas-win)
      (message "已跳转 %s %s  (%s:%d)"
               (plist-get node :name) (plist-get node :args)
               (file-name-nondirectory file) line))))

(defun egfx-code-canvas--hide-posframe (state)
  "Hide any open `etaf-posframe' source preview in STATE."
  (when-let* ((panel (plist-get state :posframe)))
    (when (fboundp 'etaf-posframe-hide)
      (ignore-errors (etaf-posframe-hide panel)))
    (plist-put state :posframe nil)))

(defun egfx-code-canvas--toggle-posframe (state)
  "Toggle an `etaf-posframe' source card for the focused node."
  (if (plist-get state :posframe)
      (egfx-code-canvas--hide-posframe state)
    (let* ((cv (plist-get state :canvas))
           (id (or (egfx-focused cv)
                   (plist-get (car (plist-get state :nodes)) :id)))
           (node (cl-find id (plist-get state :nodes)
                          :key (lambda (n) (plist-get n :id))
                          :test #'equal)))
      (cond
       ((null node) (message "没有可预览的节点"))
       ((not (and (require 'etaf nil t) (require 'etaf-posframe nil t)))
        (message "%s %s: %s"
                 (plist-get node :name) (plist-get node :args) (plist-get node :doc)))
       (t
        (let* ((lines (split-string (plist-get node :body) "\n"))
               (snippet (mapconcat #'identity
                                   (cl-subseq lines 0 (min 10 (length lines)))
                                   "\n"))
               (panel
                (etaf-posframe-show
                 (eval `(etaf-view
                         (column :padding '((lh 1) (ch 2)) :item-gap '(lh 1)
                           (text :font-weight 'bold
                                 ,(format "%s %s  (L%d)"
                                          (plist-get node :name)
                                          (plist-get node :args)
                                          (plist-get node :line)))
                           (text ,snippet))))
                 :key 'egfx-code-canvas-inspect
                 :title (format "源码预览 · %s" (plist-get node :name))
                 :width 60 :height 14
                 :at '(pixels 160 . 140)
                 :draggable t
                 :focusable nil
                 :on-close (lambda (_p) (plist-put state :posframe nil)))))
          (plist-put state :posframe panel)))))))

;; ---------------------------------------------------------------------------
;; Populate canvas using pure-Elisp `egfx-add' and `egfx-connect'
;; ---------------------------------------------------------------------------

(defun egfx-code-canvas--populate (state)
  "Build all nodes and auto-routing connectors in STATE's `egfx-canvas'."
  (let ((cv (plist-get state :canvas))
        (nodes (plist-get state :nodes))
        (edges (plist-get state :edges))
        (positions (plist-get state :positions))
        (drag-origins (make-hash-table :test #'equal)))
    (egfx-batch cv
      (egfx-add cv 'hud-title :text
                :at '(36 16)
                :text (format "Elisp 调用图 · %s  (拖拽节点 / 点击跳源码 / TAB 焦点 / s 搜索 / u 弹性撤销)"
                              (file-name-nondirectory (plist-get state :file)))
                :size 13.0 :color "#e2e8f0" :align 'left :valign 'top
                :interactive nil :z 0)
      (dolist (n nodes)
        (let* ((id (plist-get n :id))
               (xy (gethash id positions))
               (pub (plist-get n :public))
               (short (if (> (length id) 22) (concat (substring id 0 21) "…") id)))
          (when xy
            (egfx-add cv id :box
                      :at (list (car xy) (cdr xy))
                      :size (list egfx-code-canvas--node-w egfx-code-canvas--node-h)
                      :radius 10.0
                      :fill "#111827"
                      :stroke (if pub "#38bdf866" "#a78bfa66")
                      :line-width 1.6
                      :text short
                      :text-size 12.0
                      :text-color "#e2e8f0"
                      :subtext (format "L%d · %s · 入%d/出%d"
                                       (plist-get n :line)
                                       (if pub "公开" "内部")
                                       (plist-get n :in)
                                       (plist-get n :out))
                      :subtext-size 10.0
                      :subtext-color "#94a3b8"
                      :data n
                      :z 5
                      :draggable t
                      :focusable t
                      :hover-style '(:fill "#1e3a5f" :stroke "#38bdf8" :line-width 2.4
                                           :text-color "#f8fafc")
                      :focus-style '(:fill "#1e293b" :stroke "#f59e0b" :line-width 2.8
                                           :text-color "#f8fafc" :subtext-color "#fbbf24")
                      :on-hover (lambda (ev)
                                  (when (eq (plist-get ev :type) 'hover-enter)
                                    (when-let* ((d (plist-get ev :data)))
                                      (message "%s %s  (L%d)  %s"
                                               (plist-get d :name) (plist-get d :args)
                                               (plist-get d :line) (plist-get d :doc)))))
                      :on-click (lambda (ev)
                                  (egfx-focus cv (plist-get ev :id))
                                  (egfx-code-canvas--jump-to-node state (plist-get ev :id)))
                      :on-drag-start (lambda (ev)
                                       (when-let* ((cur (egfx-get cv (plist-get ev :id))))
                                         (puthash (plist-get ev :id)
                                                  (cons (plist-get cur :x) (plist-get cur :y))
                                                  drag-origins)))
                      :on-drag-end (lambda (ev)
                                     (when-let* ((orig (gethash (plist-get ev :id) drag-origins)))
                                       (push (list (plist-get ev :id) (car orig) (cdr orig))
                                             (plist-get state :undo-stack))
                                       (remhash (plist-get ev :id) drag-origins)))))))
      ;; Live auto-routing curved connectors with arrowheads!
      (dolist (e edges)
        (egfx-connect cv (format "edge:%s->%s" (car e) (cdr e))
                      (car e) (cdr e)
                      :curve t :arrow t
                      :stroke "#475569" :line-width 1.6
                      :highlight-on-related t
                      :highlight-stroke "#38bdf8" :highlight-width 2.5
                      :z 1)))))

;; ---------------------------------------------------------------------------
;; Interactive entry points & native Emacs keymap
;; ---------------------------------------------------------------------------

(defun egfx-code-canvas--make-keymap ()
  "Build local Emacs keymap controlling the canvas via standard keys."
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "TAB")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state))
          (egfx-focus-next (plist-get st :canvas)))))
    (define-key map (kbd "<backtab>")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state))
          (egfx-focus-next (plist-get st :canvas) t))))
    (define-key map (kbd "RET")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state)
                    (id (egfx-focused (plist-get st :canvas))))
          (egfx-code-canvas--jump-to-node st id))))
    (define-key map (kbd "u")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state))
          (let ((rec (pop (plist-get st :undo-stack))))
            (if (not rec)
                (message "没有可撤销的节点拖拽记录")
              (egfx-animate (plist-get st :canvas) (nth 0 rec)
                            :at (list (nth 1 rec) (nth 2 rec))
                            :duration 0.28 :easing 'spring)
              (message "已弹性撤销 %s 的拖拽位置" (nth 0 rec)))))))
    (define-key map (kbd "s")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state))
          (let* ((cv (plist-get st :canvas))
                 (names (mapcar (lambda (n) (plist-get n :id)) (plist-get st :nodes)))
                 (choice (completing-read "定位函数节点: " names nil t)))
            (egfx-focus cv choice)
            (egfx-camera cv :center-on choice)))))
    (define-key map (kbd "+")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state)
                    (cv (plist-get st :canvas)))
          (egfx-camera cv :zoom (* (plist-get (egfx-camera cv) :zoom) 1.15)))))
    (define-key map (kbd "-")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state)
                    (cv (plist-get st :canvas)))
          (egfx-camera cv :zoom (/ (plist-get (egfx-camera cv) :zoom) 1.15)))))
    (define-key map (kbd "0")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state))
          (egfx-camera (plist-get st :canvas) :x 0.0 :y 0.0 :zoom 1.0))))
    (define-key map (kbd "e")
      (lambda () (interactive)
        (when-let* ((st egfx-code-canvas--state))
          (egfx-code-canvas--toggle-posframe st))))
    (define-key map (kbd "q") #'kill-current-buffer)
    map))

;;;###autoload
(defun egfx-code-canvas (&optional file)
  "Open an interactive pure-Elisp GPU call-graph canvas for Elisp FILE."
  (interactive
   (list (or (and buffer-file-name
                  (string-suffix-p ".el" buffer-file-name)
                  buffer-file-name)
             (read-file-name "Elisp file to visualize: " nil nil t))))
  (let* ((target (expand-file-name
                  (or file
                      (locate-library "egfx-canvas.el")
                      (locate-library "egfx.el"))))
         (parsed (egfx-code-canvas--parse-file target))
         (positions (egfx-code-canvas--layout parsed))
         (buf (get-buffer-create
               (format "*egfx-code-canvas: %s*" (file-name-nondirectory target)))))
    (switch-to-buffer buf)
    (when egfx-code-canvas--state
      (egfx-code-canvas--hide-posframe egfx-code-canvas--state)
      (when-let* ((old (plist-get egfx-code-canvas--state :canvas)))
        (egfx-close old)))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (format "egfx 交互式 Elisp 调用图 · %s\n" (file-name-nondirectory target))
              "TAB/S-TAB 切焦点 · RET 跳源码 · s 搜索定位 · u 弹性撤销 · +/-/0 缩放 · e 浮窗预览 · q 退出\n"))
    (setq-local buffer-read-only t)
    (use-local-map (egfx-code-canvas--make-keymap))
    (let* ((cv (egfx-canvas
                :in (selected-window)
                :margins '(44 6 6 6)
                :background "#0b1120"
                :corner-radius 8
                :pan t
                :zoom t
                :min-zoom 0.4
                :max-zoom 3.0
                :on-focus-change
                (lambda (ev)
                  (when-let* ((d (plist-get ev :data)))
                    (message "焦点: %s %s  (按 RET 跳源码，e 浮窗预览)"
                             (plist-get d :name) (plist-get d :args))))))
           (state (list :file target
                        :nodes (plist-get parsed :nodes)
                        :edges (plist-get parsed :edges)
                        :positions positions
                        :canvas cv
                        :undo-stack nil
                        :posframe nil)))
      (setq egfx-code-canvas--state state)
      (add-hook 'kill-buffer-hook
                (lambda ()
                  (when egfx-code-canvas--state
                    (egfx-code-canvas--hide-posframe egfx-code-canvas--state)))
                nil t)
      (egfx-code-canvas--populate state)
      (egfx-focus-next cv)
      (egfx-refresh cv)
      state)))

;;;###autoload
(defun egfx-code-canvas-demo ()
  "Launch `egfx-code-canvas' on `egfx-canvas.el' as an interactive demo."
  (interactive)
  (let* ((egfx-dir (file-name-directory (or (locate-library "egfx") default-directory)))
         (sample (expand-file-name "lisp/egfx-canvas.el" egfx-dir)))
    (egfx-code-canvas (if (file-exists-p sample) sample (locate-library "egfx.el")))))

(provide 'egfx-code-canvas)
;;; egfx-code-canvas.el ends here
