;;; etaf-org-views-code.el --- Code block syntax highlighting, markers, results and Babel views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view rendering module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-theme)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-state)
(require 'etaf-org-assets)
(require 'etaf-org-model)
(require 'etaf-org-env)
(require 'etaf-org-views-inline)

(declare-function etaf-ui-color-legible "etaf-ui" (color background &optional ratio))
(declare-function etaf-ui-color-contrast "etaf-ui" (first second))

(defconst etaf-org--code-token-colors
  '((light . ((keyword . "#cf222e") (builtin . "#0550ae") (string . "#0a3069")
              (comment . "#6e7781") (function . "#8250df") (variable . "#953800")
              (type . "#953800") (constant . "#0550ae")
              (preprocessor . "#953800") (warning . "#9a6700")))
    (dark . ((keyword . "#ff7b72") (builtin . "#79c0ff") (string . "#a5d6ff")
             (comment . "#8b949e") (function . "#d2a8ff") (variable . "#ffa657")
             (type . "#ffa657") (constant . "#79c0ff")
             (preprocessor . "#ffa657") (warning . "#e3b341"))))
  "Syntax colours for source blocks on light and dark pages.")

(defun etaf-org--dark-page-p (env)
  "Return non-nil when ENV paints a dark page."
  (let ((background (or (plist-get env :background) (etaf-org--color env :bg))))
    (if (and (stringp background)
             (string-match-p "\\`#[0-9a-fA-F]\\{3,8\\}\\'" background))
        (> (or (etaf-org--contrast-ratio background "#ffffff") 0)
           (or (etaf-org--contrast-ratio background "#000000") 0))
      (eq (etaf-appearance) 'dark))))

(defun etaf-org--code-token-color (props env)
  "Return syntax color for PROPS in ENV."
  (let* ((dark (etaf-org--dark-page-p env))
         (role (plist-get props :role))
         (palette (alist-get (if dark 'dark 'light) etaf-org--code-token-colors))
         (surface (etaf-org--color env :panel)))
    (or (alist-get role palette)
        (etaf-ui-color-legible
         (or (plist-get props :color) (etaf-org--color env :ink))
         surface))))

(defun etaf-org--code-runs (language text env)
  "Return syntax-highlighted runs for TEXT in LANGUAGE."
  (when (and (stringp language) (not (string-empty-p language)))
    (when-let* ((runs (etaf-doc-highlight-code language text)))
      (mapcar
       (lambda (run)
         (let* ((props (copy-sequence (plist-get run :props)))
                (color (etaf-org--code-token-color props env)))
           (list :text (plist-get run :text)
                 :props (plist-put props :color color))))
       runs))))

(defun etaf-org--code-lines (text runs)
  "Split TEXT / highlighted RUNS into per-line run lists."
  (if (not runs)
      (mapcar (lambda (line) (list (list :text line :props nil)))
              (split-string text "\n"))
    (let ((lines nil) (current nil))
      (dolist (run runs)
        (let ((remaining (plist-get run :text))
              (props (plist-get run :props)))
          (while (not (string-empty-p remaining))
            (let ((newline (string-match "\n" remaining)))
              (if newline
                  (progn
                    (when (> newline 0)
                      (push (list :text (substring remaining 0 newline) :props props)
                            current))
                    (push (nreverse current) lines)
                    (setq current nil
                          remaining (substring remaining (1+ newline))))
                (push (list :text remaining :props props) current)
                (setq remaining ""))))))
      (push (nreverse current) lines)
      (nreverse lines))))

(defun etaf-org--code-first-line (switches)
  "Return starting line number requested by Org SWITCHES (`-n [N]'), or nil."
  (let ((tokens (and switches (split-string switches "[ \t]+" t))))
    (when (member "-n" tokens)
      (let ((rest (cdr (member "-n" tokens))))
        (if (and rest (string-match-p "\\`[0-9]+\\'" (car rest)))
            (string-to-number (car rest))
          1)))))

(defun etaf-org--parse-highlight-set (spec)
  "Parse `1,3-5' highlight SPEC into a hash table of 1-based line numbers."
  (let ((set (make-hash-table :test #'eql)))
    (when (stringp spec)
      (dolist (part (split-string (string-trim spec "[{} \t]+" "[{} \t]+") "[, \t]+" t))
        (cond
         ((string-match "\\`\\([0-9]+\\)-\\([0-9]+\\)\\'" part)
          (cl-loop for i from (string-to-number (match-string 1 part))
                   to (string-to-number (match-string 2 part))
                   do (puthash i t set)))
         ((string-match-p "\\`[0-9]+\\'" part)
          (puthash (string-to-number part) t set)))))
    set))

(defun etaf-org--extract-code-markers (raw-lines)
  "Inspect RAW-LINES for `[!code KIND]' markers.
Return `(CLEAN-LINES . MARKER-ALIST)' where MARKER-ALIST maps 1-based line
index to one of `highlight', `focus', `add', `remove', `warning', `error'."
  (let ((clean nil) (markers nil) (idx 0))
    (dolist (ln raw-lines)
      (cl-incf idx)
      (if (string-match "[ \t]*\\(?://\\|#\\|;+\\|--\\|/\\*\\)[ \t]*\\[!code[ \t]+\\(highlight\\|focus\\|\\+\\+\\|--\\|warning\\|error\\)\\][ \t]*\\(?:\\*/\\)?[ \t]*\\'" ln)
          (let ((kind (pcase (match-string 1 ln)
                        ("highlight" 'highlight)
                        ("focus" 'focus)
                        ("++" 'add)
                        ("--" 'remove)
                        ("warning" 'warning)
                        ("error" 'error))))
            (push (cons idx kind) markers)
            (push (substring ln 0 (match-beginning 0)) clean))
        (push ln clean)))
    (cons (nreverse clean) (nreverse markers))))

(defun etaf-org--highlight-word-in-segments (segments word env)
  "Split SEGMENTS to highlight literal WORD with accent-soft background."
  (if (or (null word) (string-empty-p word))
      segments
    (let ((out nil)
          (bg (etaf-org--color env :warn-soft)))
      (dolist (seg segments)
        (let ((txt (or (plist-get seg :text) ""))
              (props (plist-get seg :props))
              (pos 0)
              (q (regexp-quote word)))
          (while (string-match q txt pos)
            (let ((mb (match-beginning 0))
                  (me (match-end 0)))
              (when (> mb pos)
                (push (list :text (substring txt pos mb) :props props) out))
              (let ((hi-props (plist-put (plist-put (copy-sequence props)
                                                    :background-color bg)
                                         :font-weight 'bold)))
                (push (list :text (substring txt mb me) :props hi-props) out))
              (setq pos me)))
          (when (< pos (length txt))
            (push (list :text (substring txt pos) :props props) out))))
      (nreverse out))))

(defun etaf-org--render-results-view (results env &optional embedded)
  "Render paired `#+RESULTS:' block RESULTS in ENV.
When EMBEDDED is non-nil, draws as a flush sunken strip inside the enclosing
source card without repeating outer borders."
  (when results
    (let ((body-block (plist-get results :body-block))
          (text (plist-get results :text))
          (name (plist-get results :name)))
      (etaf-node 'column
                 (append
                  (list :width 'stretch
                        :translate 'no
                        :background-color (or (etaf-org--color env :sunken)
                                              (etaf-org--color env :panel2))
                        :padding '((lh 1) (ch 2))
                        :item-gap '(lh 0))
                  (if embedded
                      (list :border-top (etaf-org--hairline env))
                    (list :border-left (list '(px 3) 'solid (etaf-org--color env :ok)))))
                 (delq nil
                       (list
                        (etaf-node 'text (list :color (etaf-org--color env :ok)
                                               :font-weight 'bold)
                                   (list (if (and name (not (string-empty-p name)))
                                             (format "▸ 结果 · %s" name)
                                           "▸ 结果")))
                        (cond
                         (body-block (etaf-org--render-block body-block env))
                         ((and (stringp text) (not (string-empty-p text)))
                          (etaf-node 'box (list :width 'stretch :wrap-mode 'word
                                                :font-family (etaf-org--mono))
                                     (list (etaf-node 'text
                                                      (list :color (etaf-org--color env :ink))
                                                      (list text))))))))))))

(defun etaf-org--code-copy-button (env node-env session language clean-text)
  "Return the copy leaf button for a code block header in ENV."
  (let ((copied (etaf-org-block-state node-env :copied nil)))
    (etaf-org--leaf-button
     node-env (if copied " 已复 " " 复制 ")
     (lambda ()
       (etaf-org--copy-to-kill-ring clean-text (or language "代码"))
       (etaf-org-set-block-state node-env :copied t)
       (let ((tm (run-at-time
                  2.0 nil
                  (lambda ()
                    (when (and session
                               (or (null (plist-get session :buffer))
                                   (buffer-live-p (plist-get session :buffer))))
                      (etaf-org-set-block-state node-env :copied nil))))))
         (when (and session (fboundp 'etaf-org-assets--track-timer))
           (etaf-org-assets--track-timer session tm))))
     :color (if copied (etaf-org--color env :ok) (etaf-org--color env :accent))
     :help "把这段代码复制下来")))

(defun etaf-org--code-header-view (block env node-env language title clean-text opts)
  "Build the optional code card header flex bar for BLOCK in ENV."
  (let* ((session (plist-get env :session))
         (show-copy (if (plist-member opts :copy) (plist-get opts :copy) t))
         (label-color (or (plist-get opts :label-color) (etaf-org--color env :muted)))
         (header-args (plist-get block :header-args))
         (tangle (or (plist-get header-args :tangle)
                     (cdr (assoc ":tangle" header-args))))
         (can-babel (and etaf-org-allow-babel
                         (eq (plist-get block :type) 'src-block)
                         (plist-get block :line-start)
                         session))
         (header-left
          (delq nil
                (list
                 (cond
                  ((and title (not (string-empty-p title)))
                   (etaf-node 'text (list :color (etaf-org--color env :ink)
                                          :font-family (etaf-org--mono)
                                          :font-weight 'bold)
                              (list title)))
                  ((and language (not (string-empty-p language)))
                   (etaf-node 'text (list :color label-color
                                          :font-family (etaf-org--mono))
                              (list language))))
                 (when (and tangle (not (equal tangle "no")))
                   (etaf-org--chip env (format "tangle: %s" tangle) :muted :panel2)))))
         (header-right
          (delq nil
                (list
                 (when can-babel
                   (let ((lno (plist-get block :line-start)))
                     (etaf-org--leaf-button
                      node-env " ▶ 运行 "
                      (lambda () (etaf-org-assets-execute-babel session lno))
                      :color (etaf-org--color env :ok)
                      :bold t
                      :help "通过 Org Babel 执行此代码块")))
                 (when show-copy
                   (etaf-org--code-copy-button env node-env session language clean-text))))))
    (when (or header-left header-right)
      (etaf-node 'flex
                 (list :width 'stretch
                       :justify-content 'space-between
                       :align-items 'center
                       :border-bottom (etaf-org--hairline env)
                       :padding '((lh 0) (ch 2)))
                 (list
                  (etaf-node 'flex (list :gap '((lh 0) (ch 1)) :align-items 'center)
                             header-left)
                  (etaf-node 'flex (list :gap '((lh 0) (ch 1)) :align-items 'center)
                             header-right))))))

(defun etaf-org--code-process-segments (segs word show-ws indent-guides env)
  "Apply word highlighting, whitespace marks and indent guides to SEGS."
  (let ((s (if word (etaf-org--highlight-word-in-segments segs word env) segs)))
    (when show-ws
      (setq s (mapcar (lambda (seg)
                        (let ((t0 (or (plist-get seg :text) "")))
                          (setq t0 (replace-regexp-in-string " " "·" t0))
                          (setq t0 (replace-regexp-in-string "\t" "→   " t0))
                          (list :text t0 :props (plist-get seg :props))))
                      s)))
    (when (and indent-guides s)
      (let* ((first-seg (car s))
             (t0 (or (plist-get first-seg :text) "")))
        (when (string-match "\\`\\(  +\\)" t0)
          (let* ((n (/ (length (match-string 1 t0)) 2))
                 (guides (mapconcat (lambda (_) "│ ") (make-list n t) ""))
                 (rest-txt (substring t0 (* 2 n)))
                 (guide-seg (list :text guides
                                  :props (list :color (etaf-org--color env :faint)
                                               :font-family (etaf-org--mono)))))
            (setq s (cons guide-seg
                          (if (string-empty-p rest-txt)
                              (cdr s)
                            (cons (list :text rest-txt
                                        :props (plist-get first-seg :props))
                                  (cdr s)))))))))
    s))

(defun etaf-org--code-line-nodes (segs row-surface ink is-dim)
  "Build text ETAF nodes for processed line SEGS over ROW-SURFACE."
  (if segs
      (mapcar (lambda (seg)
                (let* ((p (copy-sequence (plist-get seg :props)))
                       (base-col (or (plist-get p :color) ink))
                       (seg-surf (or (plist-get p :background-color) row-surface))
                       (col (etaf-ui-color-legible
                             (if is-dim
                                 (etaf-ui-color-mix base-col seg-surf 0.55)
                               base-col)
                             seg-surf)))
                  (setq p (plist-put p :color col))
                  (etaf-node 'text p (list (or (plist-get seg :text) "")))))
              segs)
    (list (etaf-node 'text nil (list " ")))))

(defun etaf-org--code-render-line-row (idx segs ctx)
  "Render one code line IDX with SEGS using render plist CTX."
  (let* ((env (plist-get ctx :env))
         (mark (cdr (assq idx (plist-get ctx :markers))))
         (is-hi (or (eq mark 'highlight) (gethash idx (plist-get ctx :hi-set))))
         (is-dim (and (plist-get ctx :has-focus) (not (eq mark 'focus))))
         (code-surface (plist-get ctx :code-surface))
         (row-bg (pcase mark
                   ('add (etaf-ui-color-mix (etaf-org--color env :ok) code-surface 0.80))
                   ('remove (etaf-ui-color-mix (etaf-org--color env :danger) code-surface 0.80))
                   ('warning (etaf-ui-color-mix (etaf-org--color env :warn) code-surface 0.80))
                   ('error (etaf-ui-color-mix (etaf-org--color env :danger) code-surface 0.80))
                   (_ (when is-hi
                        (etaf-ui-color-mix (etaf-org--color env :accent) code-surface 0.82)))))
         (row-surface (or row-bg code-surface))
         (gutter-mark (pcase mark ('add "+ ") ('remove "- ") ('warning "! ") ('error "× ") (_ nil)))
         (processed (etaf-org--code-process-segments
                     segs (plist-get ctx :word) (plist-get ctx :show-ws)
                     (plist-get ctx :indent-guides) env))
         (nodes (etaf-org--code-line-nodes processed row-surface (plist-get ctx :ink) is-dim))
         (first-line (plist-get ctx :first-line))
         (any-marker (plist-get ctx :any-marker)))
    (if (and (null first-line) (not any-marker))
        (etaf-node 'box
                   (append (list :width 'stretch :padding-inline '(ch 2) :wrap-mode 'word)
                           (when row-bg (list :background-color row-bg)))
                   nodes)
      (etaf-node 'flex
                 (append (list :width 'stretch :align-items 'start :padding-inline '(ch 2))
                         (when row-bg (list :background-color row-bg)))
                 (delq nil
                       (list
                        (when first-line
                          (etaf-node 'box (list :padding-right '(ch 1) :flex-shrink 0)
                                     (list (etaf-node
                                            'text
                                            (list :font-family (etaf-org--mono)
                                                  :color (etaf-ui-color-legible
                                                          (etaf-org--color env :muted)
                                                          row-surface))
                                            (list (format (format "%%%dd" (plist-get ctx :num-width))
                                                          (+ first-line (1- idx))))))))
                        (when any-marker
                          (let ((mcol (if gutter-mark
                                          (etaf-ui-color-legible
                                           (pcase mark
                                             ('add (etaf-org--color env :ok))
                                             ('remove (etaf-org--color env :danger))
                                             ('warning (etaf-org--color env :warn))
                                             (_ (etaf-org--color env :danger)))
                                           row-surface)
                                        (etaf-org--color env :faint))))
                            (etaf-node 'text (list :font-family (etaf-org--mono) :color mcol)
                                       (list (or gutter-mark "  ")))))
                        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'word)
                                   nodes)))))))

(defun etaf-org--code-block-view (block env &optional label opts)
  "Return the code card for BLOCK in ENV with optional LABEL and OPTS.
OPTS accepts `:frame' (default t) and `:header' (default t) so container
widgets (`code-tabs', `code-tree', `demo', `include', `code-ref', `run')
can embed frameless syntax-highlighted code without double borders."
  (let* ((raw-text (or (plist-get block :text) ""))
         (language (or label (plist-get block :lang)))
         (node-env (or (plist-get opts :env) (etaf-org--make-node-env nil block env)))
         (frame (if (plist-member opts :frame) (plist-get opts :frame) t))
         (show-header (if (plist-member opts :header) (plist-get opts :header) t))
         (extracted (etaf-org--extract-code-markers (split-string raw-text "\n")))
         (clean-text (string-join (car extracted) "\n"))
         (markers (cdr extracted))
         (runs (etaf-org--code-runs language clean-text env))
         (all-line-runs (etaf-org--code-lines clean-text runs))
         (total-lines (length all-line-runs))
         (title (or (plist-get opts :title) (plist-get block :caption)))
         (first-line (or (etaf-org--code-first-line (plist-get block :switches))
                         (plist-get block :start-line)
                         (when (plist-get opts :line-numbers) 1)))
         (collapse-n (plist-get opts :collapsed-lines))
         (expanded (etaf-org-block-state node-env :code-expanded nil))
         (foldable (and (integerp collapse-n) (> total-lines collapse-n)))
         (visible-count (if (and foldable (not expanded)) collapse-n total-lines))
         (bg (or (and (plist-get opts :background)
                      (etaf-org-surface node-env (plist-get opts :background)))
                 (when frame (etaf-org--color env :panel))))
         (header-args (plist-get block :header-args))
         (exports (downcase (or (plist-get block :exports)
                                (plist-get header-args :exports)
                                "both")))
         (ink (etaf-org--color env :ink)))
    (cond
     ((and frame (equal exports "none")) nil)
     ((and frame (equal exports "results"))
      (when-let* ((res (plist-get block :results)))
        (etaf-org--render-results-view res env nil)))
     (t
      (let* ((header (when show-header
                       (etaf-org--code-header-view
                        block env node-env language title clean-text opts)))
             (row-ctx
              (list :env env
                    :markers markers
                    :hi-set (etaf-org--parse-highlight-set (plist-get opts :highlight))
                    :has-focus (cl-some (lambda (m) (eq (cdr m) 'focus)) markers)
                    :code-surface (or bg (etaf-org--color env :panel))
                    :ink ink
                    :word (plist-get opts :word)
                    :show-ws (plist-get opts :whitespace)
                    :indent-guides (plist-get opts :indent-guides)
                    :first-line first-line
                    :num-width (when first-line
                                 (length (number-to-string
                                          (+ first-line (max 0 (1- total-lines))))))
                    :any-marker (cl-some (lambda (m)
                                           (and (<= (car m) visible-count)
                                                (memq (cdr m) '(add remove warning error))))
                                         markers)))
             (row-views
              (cl-loop for i from 1 to visible-count
                       for segs in all-line-runs
                       collect (etaf-org--code-render-line-row i segs row-ctx))))
        (etaf-node 'column
                   (append (list :width 'stretch :item-gap '(lh 0) :translate 'no)
                           (when bg (list :background-color bg))
                           (when frame (list :border (etaf-org--hairline env))))
                   (delq nil
                         (list
                          header
                          (etaf-node 'column
                                     (list :width 'stretch :item-gap '(lh 0)
                                           :font-family (etaf-org--mono)
                                           :padding '((lh 1) (ch 0))
                                           :color ink)
                                     row-views)
                          (when foldable
                            (etaf-node 'box
                                       (list :width 'stretch :padding '((lh 0) (ch 2))
                                             :border-top (etaf-org--hairline env)
                                             :text-align 'center)
                                       (list
                                        (etaf-org--leaf-button
                                         node-env
                                         (if expanded
                                             (format " ▴ 收起代码（共 %d 行） " total-lines)
                                           (format " ▾ 展开全部 %d 行 " total-lines))
                                         (lambda ()
                                           (etaf-org-set-block-state
                                            node-env :code-expanded (not expanded)))
                                         :color (etaf-org--color env :accent)
                                         :bold t))))
                          (unless (equal exports "code")
                            (when-let* ((res (plist-get block :results)))
                              (etaf-org--render-results-view res env frame)))))))))))

;;; ---------------------------------------------------------------------------
;;; Drawers, Quotes, Verse, Special/Dynamic blocks, Directives
;;; ---------------------------------------------------------------------------

(setq etaf-org--code-block-view-fn #'etaf-org--code-block-view
      etaf-org--code-runs-fn #'etaf-org--code-runs
      etaf-org--code-lines-fn #'etaf-org--code-lines)

(provide 'etaf-org-views-code)
;;; etaf-org-views-code.el ends here
