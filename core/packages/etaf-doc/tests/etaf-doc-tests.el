;;; -*- lexical-binding: t; -*-
;;; etaf-doc-tests.el --- Acceptance tests for etaf-doc shared infrastructure

(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-doc)

(defconst etaf-doc-test--palette
  '((:bg . "#ffffff")
    (:ink . "#1f2328")
    (:muted . "#59636e")
    (:faint . "#8c959f")
    (:panel . "#f6f8fa")
    (:panel2 . "#eaeef2")
    (:border . "#d1d9e0")
    (:accent . "#0969da")
    (:accent-soft . "#ddf4ff")
    (:ok . "#1a7f37")
    (:ok-soft . "#dafbe1")
    (:warn . "#9a6700")
    (:warn-soft . "#fff8c5")
    (:danger . "#cf222e")
    (:danger-soft . "#ffebe9")
    (:important . "#8250df")
    (:important-soft . "#fbefff"))
  "Representative palette used by `etaf-doc' tests.")

(ert-deftest etaf-doc-cache-urls-and-lru-warming ()
  "URL classification, disk warming and QR cache paths stay pure and deterministic."
  (should (etaf-doc-cache-http-url-p "https://example.com/a.png"))
  (should (etaf-doc-cache-image-url-p "https://example.com/a.webp?v=2"))
  (should-not (etaf-doc-cache-http-url-p "file:///tmp/a.png"))
  (should-not (etaf-doc-cache-image-url-p "https://example.com/page.html"))
  (let* ((dir (make-temp-file "etaf-doc-cache-test-" t))
         (url "https://example.invalid/unit-test-asset.png")
         (cached (expand-file-name (concat (secure-hash 'sha1 url) ".png") dir)))
    (unwind-protect
        (progn
          (with-temp-file cached (insert "PNGDATA"))
          (should (etaf-doc-cache-warm-urls (list url) dir))
          (should (equal (etaf-doc-cache-image-path url) cached))
          (let ((qr (etaf-doc-qrcode-file "https://etaf.top" dir)))
            (should (string-suffix-p ".png" qr))
            (should (equal qr (etaf-doc-qrcode-file "https://etaf.top" dir)))))
      (delete-directory dir t))))

(ert-deftest etaf-doc-cache-video-url-skip-and-animation-budget ()
  "Video URLs are skipped by image cache and animated GIF/WebP get the 16 MiB budget."
  (should (etaf-doc-cache-video-url-p "https://example.com/demo.mp4?t=1"))
  (should (etaf-doc-cache-video-url-p "http://example.com/clip.WEBM"))
  (should-not (etaf-doc-cache-video-url-p "https://example.com/anim.gif"))
  (should-not (etaf-doc-cache-video-url-p "/tmp/local.mp4"))
  ;; Verify public `etaf-doc-cache-request-urls' skips video URLs, applies the
  ;; 16 MiB vs 5 MiB size limit, and rejects video Content-Type responses.
  (let* ((dir (make-temp-file "etaf-doc-vid-cache-" t))
         (tag (file-name-nondirectory dir))
         (vid-url (format "https://example.invalid/%s/clip.mp4" tag))
         (stream-url (format "https://example.invalid/%s/stream" tag))
         (gif-url (format "https://example.invalid/%s/ok.gif" tag))
         (png-url (format "https://example.invalid/%s/ok.png" tag))
         (calls nil)
         (pending nil)
         (ready 0))
    (unwind-protect
        (cl-letf (((symbol-function 'executable-find)
                   (lambda (cmd &rest _)
                     (when (equal cmd "curl") "/usr/bin/curl")))
                  ((symbol-function 'etaf-process-run)
                   (lambda (args &rest opts)
                     (let ((url (car (last args)))
                           (cb (plist-get opts :callback)))
                       (push (cons url args) calls)
                       (push (cons url cb) pending)
                       (make-symbol "fake-job")))))
          (etaf-doc-cache-request-urls
           (list vid-url stream-url gif-url png-url)
           (lambda () (cl-incf ready))
           (list :directory dir))
          ;; Video extension URL must never be queued for image download.
          (should-not (assoc vid-url calls))
          ;; GIF requests allow 16 MiB; static PNG stays capped at 5 MiB.
          (let ((gif-args (cdr (assoc gif-url calls)))
                (png-args (cdr (assoc png-url calls))))
            (should (equal (cadr (member "--max-filesize" gif-args))
                           (number-to-string (* 16 1024 1024))))
            (should (equal (cadr (member "--max-filesize" png-args))
                           (number-to-string (* 5 1024 1024)))))
          ;; Deliver mocked HTTP responses: video/mp4 rejected, image/gif & image/png saved.
          (dolist (item (nreverse pending))
            (let* ((url (car item))
                   (cb (cdr item))
                   (resp (cond
                          ((equal url stream-url)
                           "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\n\r\nFAKEVIDEO")
                          ((equal url gif-url)
                           "HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\n\r\nGIF89a")
                          (t
                           "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\nPNGDATA"))))
              (funcall cb (list :status 'exit :exit 0 :output resp))))
          (should-not (etaf-doc-cache-image-path stream-url))
          (should (file-exists-p (etaf-doc-cache-image-path gif-url)))
          (should (file-exists-p (etaf-doc-cache-image-path png-url)))
          (should (>= ready 2)))
      (delete-directory dir t))))

(ert-deftest etaf-doc-typeset-options-and-header-dimensions ()
  "Typeset JSON options and SVG/PNG header inspection run without rasterization."
  (let* ((palette '(:page "#ffffff" :ink "#1f2328" :muted "#59636e"
                    :border "#d1d9e0" :panel "#f6f8fa" :panel2 "#eaeef2"
                    :accent "#0969da" :ok "#1a7f37" :warn "#9a6700"
                    :important "#8250df" :danger "#cf222e"))
         (m-json (etaf-doc-typeset-options-json 'mermaid palette '(:font-size 16 :scale 2)))
         (t-json (etaf-doc-typeset-options-json 'math palette '(:pixels 16 :cell-height 20)))
         (dir (make-temp-file "etaf-doc-svg-test-" t))
         (svg (expand-file-name "sample.svg" dir)))
    (unwind-protect
        (progn
          (should (string-match-p "\"--pele-accent\":\"#0969da\"" m-json))
          (should (string-match-p "\"ink\":\"#1f2328\"" t-json))
          (with-temp-file svg
            (insert "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 320 160\"></svg>"))
          (should (equal (etaf-doc-typeset-image-pixels svg) '(320 . 160)))
          ;; 2x Retina SVGs from QuickJS declare width=2W height=2H alongside 1x viewBox;
          ;; explicit numeric width/height must take precedence so callers dividing by scale=2
          ;; preserve full 1x logical size instead of shrinking to 1/4 area.
          (with-temp-file svg
            (insert "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 674 378\" width=\"1348\" height=\"756\"><rect width=\"100\" height=\"50\"/></svg>"))
          (should (equal (etaf-doc-typeset-image-pixels svg) '(1348 . 756)))
          ;; Percentage width falls back to viewBox; single numeric axis scales via viewBox ratio.
          (with-temp-file svg
            (insert "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100%\" viewBox=\"0 0 320 160\"></svg>"))
          (should (equal (etaf-doc-typeset-image-pixels svg) '(320 . 160)))
          (with-temp-file svg
            (insert "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"640px\" viewBox=\"0 0 320 160\"></svg>"))
          (should (equal (etaf-doc-typeset-image-pixels svg) '(640 . 320.0)))
          (let ((grid (etaf-doc-typeset-grid-for-pixels '(320 . 160) 60 20 '(8 . 16))))
            (should (equal grid '(40 . 10)))))
      (delete-directory dir t))))

(ert-deftest etaf-doc-assets-sandbox-slicing-symbol-and-tree ()
  "Workspace path confinement blocks escapes while slicing, symbol and tree reads succeed."
  (let* ((dir (make-temp-file "etaf-doc-assets-test-" t))
         (sample (expand-file-name "sample.el" dir)))
    (unwind-protect
        (progn
          (with-temp-file sample
            (insert ";; header\n(defun sample-fn (x)\n  (+ x 1))\n;; footer\n"))
          (should (equal (etaf-doc-assets-lang-for-path sample) "elisp"))
          (should (etaf-doc-assets-safe-path dir "sample.el"))
          (should-not (etaf-doc-assets-safe-path dir "../../etc/passwd"))
          (let ((slice (etaf-doc-assets-read-slice dir "sample.el" '(:symbol "sample-fn"))))
            (should (plist-get slice :ok))
            (should (= (plist-get slice :start-line) 2))
            (should (= (plist-get slice :end-line) 3))
            (should (string-match-p "defun sample-fn" (plist-get slice :content))))
          (let ((sym (etaf-doc-assets-inspect-symbol "etaf-doc-assets-safe-path" dir)))
            (should (plist-get sym :ok))
            (should (equal (plist-get sym :kind) "函数")))
          (let ((tree (etaf-doc-assets-project-tree dir "." '(:depth 2))))
            (should (plist-get tree :ok))
            (should (cl-some (lambda (it) (equal (plist-get it :name) "sample.el"))
                             (plist-get tree :items)))))
      (delete-directory dir t))))

(ert-deftest etaf-doc-protocol-conversion-validation-and-registry ()
  "Protocol converts types, validates bounds/tokens, and manages extends/replace/undefine."
  (should (equal (etaf-doc-protocol-convert 'length "12ch") '(ch 12)))
  (should (eq (etaf-doc-protocol-convert 'boolean "false") nil))
  (should (eq (etaf-doc-protocol-convert 'accent "Primary") 'primary))
  (should (etaf-doc-protocol-validate-value :color '(:type color) "#ff0000" 'document))
  (should-not (etaf-doc-protocol-validate-value :color '(:type color) "primary" 'document))
  (should (etaf-doc-protocol-validate-value :accent '(:type accent) "bogus" 'document 'en))
  (should-not (etaf-doc-protocol-validate-value :accent '(:type accent) "primary" 'document 'en))
  (should (etaf-doc-protocol-validate-value :surface '(:type surface) "invalid" 'document 'zh))
  (should (etaf-doc-protocol-validate-value :n '(:type number :min 1 :max 5 :integer t) 6 'document))
  (let ((reg (make-hash-table :test #'eq))
        (styles '(((card) (:accent primary)))))
    (etaf-doc-protocol-define-node
     reg 'card '(:name "card" :attrs ((title :type string :default "A")) :view identity)
     1 'error t)
    (should (gethash 'card reg))
    (etaf-doc-protocol-define-node
     reg 'card '(:extends t :attrs ((note :type string)))
     1 'error)
    (should (= (length (plist-get (gethash 'card reg) :attrs)) 2))
    (setq styles (etaf-doc-protocol-undefine-node reg styles 'card))
    (should (= (length (plist-get (gethash 'card reg) :attrs)) 1))
    (etaf-doc-protocol-define-node reg 'custom-box '(:attrs ((x :type number))) 1 'error)
    (setq styles (cons '((custom-box) (:x 1)) styles))
    (setq styles (etaf-doc-protocol-undefine-node reg styles 'custom-box))
    (should-not (gethash 'custom-box reg))
    (should (= (length styles) 1))))

(ert-deftest etaf-doc-widgets-mount-and-obey-hover-discipline ()
  "Editorial widgets mount cleanly and suppress hover on selected leaf buttons."
  (let ((buf (generate-new-buffer " *etaf-doc-widgets*"))
        (pressed 0))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 76) :item-gap '(lh 1)
              (expr (etaf-doc-widget-leaf-button
                     etaf-doc-test--palette "Active" (lambda () (cl-incf pressed))
                     :selected t :ref 'active-leaf))
              (expr (etaf-doc-widget-leaf-button
                     etaf-doc-test--palette "Idle" (lambda () (cl-incf pressed))
                     :ref 'idle-leaf))
              (expr (etaf-doc-widget-pill
                     etaf-doc-test--palette "Tab 1" nil (lambda () (cl-incf pressed)) "hint"))
              (expr (etaf-doc-widget-pill
                     etaf-doc-test--palette "Quiet" nil (lambda () (cl-incf pressed)) "quiet" nil))
              (expr (etaf-doc-widget-status-badge etaf-doc-test--palette "READY" 'success))
              (expr (etaf-doc-widget-notice etaf-doc-test--palette "Something failed" 'danger))
              (expr (etaf-doc-widget-progress-bars
                     etaf-doc-test--palette '(("Build" 80 100 80 "80%")) 72 '(:title "Status")))
              (expr (etaf-doc-widget-line-chart
                     etaf-doc-test--palette '(("A" . 10) ("B" . 25) ("C" . 18)) 64
                     '(:label "Trend" :height 4)))
              (expr (etaf-doc-widget-source-card
                     etaf-doc-test--palette "demo.el" "L1-2"
                     (etaf-node 'text nil '("(+ 1 2)")))))))
          (let ((rt (etaf-runtime-for-buffer buf))
                (text (with-current-buffer buf (buffer-substring-no-properties (point-min) (point-max)))))
            (should (string-match-p "Build" text))
            (should (string-match-p "Trend" text))
            (should (string-match-p "demo.el" text))
            (should-not (plist-get (etaf-runtime-host-props-for rt 'active-leaf) :hover-style))
            (should (plist-get (etaf-runtime-host-props-for rt 'idle-leaf) :hover-style))
            ;; Default hover-p in `etaf-doc-widget-pill' is t when omitted and nil when explicitly nil.
            (let* ((entries (etaf-runtime-host-props-entries rt))
                   (default-pill (cl-find-if (lambda (e) (equal (plist-get (cdr e) :help-echo) "hint")) entries))
                   (quiet-pill (cl-find-if (lambda (e) (equal (plist-get (cdr e) :help-echo) "quiet")) entries)))
              (should default-pill)
              (should quiet-pill)
              (should (plist-get (cdr default-pill) :hover-style))
              (should-not (plist-get (cdr quiet-pill) :hover-style)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-doc-typeset-sanitizes-unsafe-math-svg-links ()
  "MathJax SVGs written by `etaf-doc-typeset-request' strip unsafe href and handlers."
  (skip-unless (etaf-doc-typeset-available-p))
  (let* ((dir (make-temp-file "etaf-doc-math-safe-" t))
         (opts (etaf-doc-typeset-options-json
                'math '(:ink "#1f2328") '(:pixels 16 :cell-height 20)))
         (out-path nil)
         (err-msg nil))
    (unwind-protect
        (progn
          (should (etaf-doc-typeset-request
                   "unsafe-href" 'math
                   "\\href{javascript:alert(1)}{x} + 1"
                   opts dir
                   (lambda (path) (setq out-path path))
                   (lambda (msg _fatal) (setq err-msg msg))))
          (let ((deadline (+ (float-time) 8.0)))
            (while (and (null out-path) (null err-msg) (< (float-time) deadline))
              (sleep-for 0.05)))
          (should-not err-msg)
          (should (and out-path (file-readable-p out-path)))
          (let ((svg (with-temp-buffer
                       (insert-file-contents out-path)
                       (buffer-string))))
            (should (string-match-p "<svg\\b" svg))
            (should-not (let ((case-fold-search t))
                          (string-match-p "javascript:" svg)))
            (should-not (let ((case-fold-search t))
                          (string-match-p "\\bon[a-z]+=" svg)))))
      (delete-directory dir t))))

(ert-deftest etaf-doc-tests-theme-palettes-and-tokens ()
  "Theme palettes, contrast helpers, and 6-digit hex tokens hold across themes."
  (let* ((sepia (cdr (assq 'sepia etaf-doc-theme-palettes)))
         (dark (cdr (assq 'dark etaf-doc-theme-palettes))))
    (should-not (equal (cdr (assq :accent sepia))
                       (cdr (assq :warn sepia))))
    (should (> (etaf-doc-theme-contrast-ratio
                (cdr (assq :ink dark)) (cdr (assq :bg dark)))
               7.0))
    (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'"
                            (etaf-doc-theme-mix-color "#112233" "#ffffff" 0.3)))
    (dolist (th '(dark light sepia))
      (let ((toks (etaf-doc-theme-tokens th)))
        (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'"
                                (plist-get toks :ui-fg)))))))

(ert-deftest etaf-doc-tests-assets-security-and-slices ()
  "Open-ended slices work; symlink escapes and flag revs are rejected."
  (let* ((root (make-temp-file "etaf-doc-sec-" t))
         (outside (make-temp-file "etaf-doc-out-" t))
         (src (expand-file-name "sample.txt" root))
         (secret (expand-file-name "secret.txt" outside))
         (link (expand-file-name "escape" root))
         (diff-err nil))
    (unwind-protect
        (progn
          (with-temp-file src (insert "line1\nline2\nline3\nline4\n"))
          (with-temp-file secret (insert "top-secret\n"))
          (make-symbolic-link outside link)
          ;; Open-ended line ranges `-2' and `3-'
          (let ((head (etaf-doc-assets-read-slice root "sample.txt" '(:lines "-2")))
                (tail (etaf-doc-assets-read-slice root "sample.txt" '(:lines "3-"))))
            (should (equal (plist-get head :content) "line1\nline2"))
            (should (equal (string-trim-right (plist-get tail :content) "\n")
                           "line3\nline4")))
          ;; Symlink pointing outside workspace is excluded from project-tree.
          (let* ((tree (etaf-doc-assets-project-tree root "." 2))
                 (names (mapcar (lambda (e) (plist-get e :name))
                                (plist-get tree :entries))))
            (should (member "sample.txt" names))
            (should-not (member "escape" names)))
          ;; Flag-like revision `--output=...' is rejected before spawning git.
          (etaf-doc-assets-git-diff-async
           root
           (lambda (res) (setq diff-err (plist-get res :error)))
           '(:rev "--output=/tmp/pwn"))
          (should (stringp diff-err)))
      (delete-directory root t)
      (delete-directory outside t))))

(ert-deftest etaf-doc-tests-typeset-sanitize-and-tint-svg ()
  "SVG sanitizer strips active payloads and tinting adapts dark themes."
  (let* ((dirty "<svg><polygon fill=\"white\"/><script>alert(1)</script><rect stroke=\"black\" onclick=\"x()\"/><a href=\"javascript:bad\"><text fill=\"#000000\">ok</text></a></svg>")
         (clean (etaf-doc-typeset-sanitize-svg dirty))
         (tinted (etaf-doc-typeset-tint-svg clean "#e6edf3" "#0d1117")))
    (should-not (string-match-p "<script" clean))
    (should-not (string-match-p "onclick=" clean))
    (should-not (string-match-p "javascript:" clean))
    (should (string-match-p "<rect" clean))
    (should (string-match-p "fill=\"none\"" tinted))
    (should (string-match-p "#e6edf3" tinted))))

(ert-deftest etaf-doc-tests-widgets-diff-and-chart ()
  "Diff ops normalize del-before-add, cap huge inputs, and charts show X labels."
  (let* ((ops (etaf-doc-widget-diff-ops '("a" "old1" "old2" "b")
                                        '("a" "new1" "b")))
         (kinds (mapcar #'car ops))
         (pairs (etaf-doc-widget-diff-pair-rows ops)))
    (should (equal kinds '(same del del add same)))
    (should (= (length pairs) 4)))
  ;; Huge inputs (> 400 lines) use fast linear fallback without erroring.
  (let* ((big-a (mapcar #'number-to-string (number-sequence 1 420)))
         (big-b (cons "0" (cdr big-a)))
         (ops (etaf-doc-widget-diff-ops big-a big-b)))
    (should (> (length ops) 400)))
  ;; Progress bar uses crisp horizontal bars and line chart renders X labels.
  (let ((buf (generate-new-buffer " *etaf-doc-w*")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width 'stretch :item-gap '(lh 1)
              (expr (etaf-doc-widget-progress-bars
                     etaf-doc-test--palette '(("Core" 75 100 75 "75%")) 70 nil))
              (expr (etaf-doc-widget-line-chart
                     etaf-doc-test--palette
                     '(("Jan" . 10) ("Feb" . 20) ("Mar" . 15))
                     64 '(:label "Series" :height 4))))))
          (let ((txt (with-current-buffer buf
                       (buffer-substring-no-properties (point-min) (point-max)))))
            (should (string-match-p "━" txt))
            (should (string-match-p "Jan" txt))
            (should (string-match-p "Mar" txt))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-doc-tests-frontmatter-split-and-parse ()
  "Frontmatter splits bounds and parses typed values in exact key order."
  (let* ((doc (concat "---\n"
                      "# leading comment\n"
                      "title: \"Hello: World\"\n"
                      "published: true\n"
                      "draft: false\n"
                      "empty_val: null\n"
                      "tilde_val: ~\n"
                      "blank_val:\n"
                      "count: 42\n"
                      "ratio: -3.5\n"
                      "date: 2026-12-23\n"
                      "inline_tags: [elisp, \"a, b\", true, false]\n"
                      "block_tags:\n"
                      "  - alpha # inline comment\n"
                      "  - 'it''s quoted'\n"
                      "  - 7\n"
                      "---\n"
                      "# Body\n"))
         (split (etaf-doc-frontmatter-split doc))
         (parsed (etaf-doc-frontmatter-parse doc)))
    (should split)
    (should (equal (plist-get split :body) "# Body\n"))
    (should (equal (plist-get split :bounds) (cons 0 (- (length doc) 7))))
    (should (equal (mapcar #'car parsed)
                   '("title" "published" "draft" "empty_val" "tilde_val"
                     "blank_val" "count" "ratio" "date" "inline_tags" "block_tags")))
    (should (equal (cdr (assoc "title" parsed)) "Hello: World"))
    (should (eq (cdr (assoc "published" parsed)) t))
    (should (eq (cdr (assoc "draft" parsed)) :false))
    (should (eq (cdr (assoc "empty_val" parsed)) nil))
    (should (eq (cdr (assoc "tilde_val" parsed)) nil))
    (should (eq (cdr (assoc "blank_val" parsed)) nil))
    (should (equal (cdr (assoc "count" parsed)) 42))
    (should (equal (cdr (assoc "ratio" parsed)) -3.5))
    (should (equal (cdr (assoc "date" parsed)) "2026-12-23"))
    (should (equal (cdr (assoc "inline_tags" parsed)) '("elisp" "a, b" t :false)))
    (should (equal (cdr (assoc "block_tags" parsed)) '("alpha" "it's quoted" 7)))
    (should-not (etaf-doc-frontmatter-split "plain text\n---\n"))))

(ert-deftest etaf-doc-tests-frontmatter-patch-and-serialize ()
  "Frontmatter patch preserves key order, comments, formatting and round-trips."
  (let* ((doc (concat "---\n"
                      "# keep me\n"
                      "title: Original\n"
                      "draft: true # stay commented if untouched\n"
                      "tags:\n"
                      "  - old1\n"
                      "  - old2\n"
                      "author: 'Ada'\n"
                      "---\n"
                      "Body text.\n"))
         (patched (etaf-doc-frontmatter-patch
                   doc '(("title" . "Updated: 1")
                         ("tags" . :delete)
                         ("reviewed" . :false)
                         ("score" . 99)))))
    (should (string-match-p "# keep me" patched))
    (should (string-match-p "draft: true # stay commented if untouched" patched))
    (should (string-match-p "author: 'Ada'" patched))
    (should-not (string-match-p "old1" patched))
    (let ((parsed (etaf-doc-frontmatter-parse patched)))
      (should (equal (mapcar #'car parsed)
                     '("title" "draft" "author" "reviewed" "score")))
      (should (equal (cdr (assoc "title" parsed)) "Updated: 1"))
      (should (eq (cdr (assoc "draft" parsed)) t))
      (should (equal (cdr (assoc "author" parsed)) "Ada"))
      (should (eq (cdr (assoc "reviewed" parsed)) :false))
      (should (equal (cdr (assoc "score" parsed)) 99))))
  ;; Serialize round-trip and patching a document without frontmatter.
  (let* ((ser (etaf-doc-frontmatter-serialize
               '(("title" . "A: B") ("ok" . t) ("no" . :false) ("tags" . ("x" "y")))))
         (reparsed (etaf-doc-frontmatter-parse (concat ser "body"))))
    (should (equal reparsed
                   '(("title" . "A: B") ("ok" . t) ("no" . :false) ("tags" . ("x" "y"))))))
  (let ((added (etaf-doc-frontmatter-patch "Just body\n" '(("title" . "New")))))
    (should (equal (etaf-doc-frontmatter-parse added) '(("title" . "New"))))
    (should (equal (plist-get (etaf-doc-frontmatter-split added) :body) "Just body\n"))))

(ert-deftest etaf-doc-tests-span-provenance-and-wrapping ()
  "Markdown rendering stamps exact `etaf-doc-source-span' surviving Ebox wrap."
  (let* ((src "Hello **world** `code` test test.\n\n```elisp\n(foo 1)\n(foo 2)\n```\n")
         (doc (etaf-doc-markdown-parse src))
         (env (list :palette etaf-doc-test--palette :width 20 :highlight-code nil))
         (views (etaf-doc-markdown-view-blocks (plist-get doc :children) env))
         (buf (generate-new-buffer " *etaf-doc-span*")))
    (unwind-protect
        (progn
          (etaf-mount buf (etaf-node 'column (list :width '(ch 18)) views))
          (with-current-buffer buf
            (goto-char (point-min))
            (should (search-forward "world" nil t))
            (let ((off (etaf-doc-span-at buf (match-beginning 0))))
              (should (integerp off))
              (should (equal (substring src off (+ off 5)) "world")))
            ;; Distinguish first vs second duplicate "test"
            (should (search-forward "test" nil t))
            (let ((first-off (etaf-doc-span-at buf (match-beginning 0))))
              (should (search-forward "test" nil t))
              (let ((second-off (etaf-doc-span-at buf (match-beginning 0)))
                    (after-off (etaf-doc-span-at buf (match-end 0) t)))
                (should (< first-off second-off))
                (should (equal (substring src first-off (+ first-off 4)) "test"))
                (should (equal (substring src second-off (+ second-off 4)) "test"))
                (should (= after-off (+ second-off 4)))))
            ;; Code block line 2 points to "(foo 2)" not "(foo 1)"
            (should (search-forward "(foo 2)" nil t))
            (let ((code-off (etaf-doc-span-at buf (match-beginning 0))))
              (should (integerp code-off))
              (should (equal (substring src code-off (+ code-off 7)) "(foo 2)"))))
          ;; Tree shift advances all spans by delta
          (let* ((shifted (etaf-doc-span-shift-tree (plist-get doc :children) 100))
                 (orig-blk (car (plist-get doc :children)))
                 (shift-blk (car shifted)))
            (should (= (plist-get shift-blk :begin) (+ 100 (plist-get orig-blk :begin))))
            (should (= (car (plist-get (car (plist-get shift-blk :children)) :source-span))
                       (+ 100 (car (plist-get (car (plist-get orig-blk :children))
                                              :source-span)))))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(defun etaf-doc-test--make-ctx (&optional state-ref components)
  "Construct a public `etaf-doc-ctx' backed by optional STATE-REF and COMPONENTS."
  (let ((store (or state-ref (etaf-ref nil))))
    (etaf-doc-ctx-make
     :palette etaf-doc-test--palette
     :width 72
     :components components
     :attr-fn (lambda (k &optional child)
                (plist-get (or child '(:title "Demo" :mode "normal" :note "ready"
                                       :description "Card summary" :icon "check"
                                       :status "ok" :accent primary))
                           k))
     :children-fn (lambda (&optional child)
                    (plist-get child :children))
     :content-fn (lambda (_c) (etaf-node 'text nil '("Body content")))
     :child-view-fn (lambda (_c child)
                      (etaf-node 'text nil (list (or (plist-get child :body) "Item body"))))
     :state-get-fn (lambda (k &optional default)
                     (let ((cell (assq k (etaf-value store))))
                       (if cell (cdr cell) default)))
     :state-set-fn (lambda (k v)
                     (let ((next (copy-alist (etaf-value store))))
                       (if-let* ((cell (assq k next)))
                           (setcdr cell v)
                         (push (cons k v) next))
                       (etaf-set-value store next))))))

(ert-deftest etaf-doc-tests-headless-directives-without-etaf-ui ()
  "All document directives mount and interact cleanly with zero `etaf-ui' loaded."
  (should-not (featurep 'etaf-ui))
  (let* ((state (etaf-ref nil))
         (acc-state (etaf-ref nil))
         (ctx (etaf-doc-test--make-ctx))
         (tab-ctx (etaf-doc-test--make-ctx state))
         (acc-ctx (etaf-doc-test--make-ctx acc-state))
         (md-doc (etaf-doc-markdown-parse "Before\n\n---\n\nDone ::check::\n"))
         (md-env (list :palette etaf-doc-test--palette
                       :features (plist-get md-doc :features)))
         (buf (generate-new-buffer " *etaf-doc-headless*")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 76) :item-gap '(lh 1)
              (expr (etaf-doc-markdown-view-blocks (plist-get md-doc :children) md-env))
              (expr (etaf-doc-node-card-view ctx))
              (expr (etaf-doc-node-window-view ctx))
              (expr (etaf-doc-node-panel-view ctx))
              (expr (etaf-doc-node-form-view ctx
                                             '(("Host" . "localhost") ("Port" . "8080"))))
              (expr (etaf-doc-node-log-view ctx
                                            '((:time "10:00" :level "INFO" :message "Booted")
                                              (:time "10:01" :level "ERROR" :message "Fault"))
                                            '(:title "Events")))
              (expr (etaf-doc-node-statusbar-view ctx
                                                  '(("q" . "quit") ("r" . "reload"))))
              (expr (etaf-doc-node-steps-view ctx
                                              '((:key 0 :label "Step One" :content "Install")
                                                (:key 1 :label "Step Two" :content "Run"))))
              (expr (etaf-doc-node-timeline-view ctx
                                                 '((:title "Release" :time "2026-01"
                                                    :status success :body "Shipped"))))
              (expr (etaf-doc-node-stat-card-view ctx
                                                  '(:title "Latency" :value "12ms")
                                                  '(:simple-when-plain t)))
              (expr (etaf-doc-node-tabs-view tab-ctx
                                             '((:title "Alpha" :body "First pane")
                                               (:title "Beta" :body "Second pane"))))
              (expr (etaf-doc-node-tabs-view ctx
                                             '((:title "EdgeA" :body "Edge content"))
                                             '(:edge-p t)))
              (expr (etaf-doc-node-accordion-view acc-ctx
                                                  '((:title "FAQ-1" :body "Answer-1" :open t)
                                                    (:title "FAQ-2" :body "Answer-2"))
                                                  '(:has-body-fn (lambda (_) t))))
              (expr (etaf-doc-node-details-view ctx
                                                '(:has-body-fn (lambda () t))))
              (expr (etaf-doc-node-swiper-view ctx
                                               '((:title "Slide 1" :body "Carousel body"))))
              (expr (etaf-doc-widget-chart-view ctx
                                                'line '(("a" . 1) ("b" . 4) ("c" . 2))
                                                '(:line-style braille :label "Spark"
                                                  :width 20 :height 3))))))
          (let ((txt (with-current-buffer buf
                       (buffer-substring-no-properties (point-min) (point-max)))))
            (should (string-match-p "✓" txt))
            (should (string-match-p "Card summary" txt))
            (should (string-match-p "localhost" txt))
            (should (string-match-p "Booted" txt))
            (should (string-match-p "NORMAL" txt))
            (should (string-match-p "Step One" txt))
            (should (string-match-p "Release" txt))
            (should (string-match-p "12ms" txt))
            (should (string-match-p "First pane" txt))
            (should (string-match-p "Edge content" txt))
            (should (string-match-p "Answer-1" txt))
            (should-not (string-match-p "Answer-2" txt))
            (should (string-match-p "Carousel body" txt))
            (should (string-match-p "Spark" txt))
            (should (string-match-p "[⠀-⣿]" txt))
            ;; Activate second tab and second accordion header interactively.
            (with-current-buffer buf
              (set-window-buffer (selected-window) (current-buffer))
              (goto-char (1+ (string-match "Beta" txt)))
              (execute-kbd-macro (kbd "RET"))
              (let ((after-tab (buffer-substring-no-properties (point-min) (point-max))))
                (should (string-match-p "Second pane" after-tab))
                (goto-char (1+ (string-match "FAQ-2" after-tab)))
                (execute-kbd-macro (kbd "RET"))
                (should (string-match-p
                         "Answer-2"
                         (buffer-substring-no-properties (point-min) (point-max))))))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(etaf-define-component etaf-doc-test--custom-card
    (&key title status variant focus accent background width margin-top)
  "Test component verifying symbol registration in `etaf-doc-widget-components'."
  :render
  (progn
    (ignore status variant focus accent background width margin-top)
    (etaf-node 'text nil (list (format "SYM-CARD:%s" (or title ""))))))

(ert-deftest etaf-doc-tests-mdx-widget-component-registry ()
  "Global and per-context `:components' registries override and restore fallbacks."
  (let ((etaf-doc-widget-components nil)
        (buf (generate-new-buffer " *etaf-doc-mdx*")))
    (unwind-protect
        (progn
          ;; 1. Global function renderer + per-ctx override precedence + nil fallback.
          (should (eq 'card (etaf-doc-register-widget-component
                             'card (lambda (props _kids _ctx)
                                     (etaf-node 'text nil
                                                (list (format "GLOBAL-CARD:%s"
                                                              (plist-get props :title))))))))
          (should (assq 'card etaf-doc-widget-components))
          (etaf-doc-register-widget-component
           'log (lambda (_props _kids _ctx) nil))
          (etaf-doc-register-widget-component
           'status-bar (lambda (props _kids _ctx)
                         (etaf-node 'text nil
                                    (list (format "GLOBAL-STATUS:%s"
                                                  (plist-get props :mode))))))
          (let ((global-ctx (etaf-doc-test--make-ctx))
                (local-ctx (etaf-doc-test--make-ctx
                            nil
                            (list (cons 'card
                                        (lambda (props _kids _ctx)
                                          (etaf-node 'text nil
                                                     (list (format "LOCAL-CARD:%s"
                                                                   (plist-get props :title))))))
                                  (cons 'edge-panel 'etaf-doc-test--custom-card)))))
            (etaf-mount
             buf
             (etaf-view
              (column :width '(ch 64) :item-gap '(lh 0)
                (expr (etaf-doc-node-card-view global-ctx))
                (expr (etaf-doc-node-card-view local-ctx))
                (expr (etaf-doc-node-panel-view local-ctx))
                (expr (etaf-doc-node-log-view global-ctx
                                              '((:time "09:00" :level "INFO" :message "FallbackLog"))))
                (expr (etaf-doc-node-statusbar-view global-ctx nil)))))
            (let ((txt (with-current-buffer buf
                         (buffer-substring-no-properties (point-min) (point-max)))))
              (should (string-match-p "GLOBAL-CARD:Demo" txt))
              (should (string-match-p "LOCAL-CARD:Demo" txt))
              (should (string-match-p "SYM-CARD:Demo" txt))
              (should (string-match-p "FallbackLog" txt))
              (should (string-match-p "GLOBAL-STATUS:normal" txt))))
          ;; 2. Unregistering with nil restores built-in headless renderer.
          (etaf-doc-register-widget-component 'card nil)
          (should-not (assq 'card etaf-doc-widget-components))
          (let ((view (etaf-doc-node-card-view (etaf-doc-test--make-ctx))))
            (should-not (string-match-p "GLOBAL-CARD" (format "%S" view)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-doc-tests-theme-pulse-line-six-digit-hex ()
  "B-12: `etaf-doc-theme-pulse-line' emits 6-digit `#rrggbb', never 12-digit hex."
  (let ((buf (generate-new-buffer " *etaf-doc-pulse*"))
        (captured-timers nil))
    (unwind-protect
        (with-current-buffer buf
          (insert "line one\nline two\n")
          (goto-char (point-min))
          (let ((noninteractive nil))
            (cl-letf (((symbol-function 'face-background)
                       (lambda (face &rest _)
                         (if (eq face 'highlight) "#336699" "#ffffff")))
                      ((symbol-function 'run-with-timer)
                       (lambda (_sec _rep fn &rest args)
                         (let ((tm (cons fn args)))
                           (push tm captured-timers)
                           tm))))
              (etaf-doc-theme-pulse-line buf)))
          (let* ((ov (car (overlays-in (point-min) (point-max))))
                 (face (and ov (overlay-get ov 'face)))
                 (bg (plist-get face :background)))
            (should ov)
            (should (stringp bg))
            (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" bg))
            ;; Step the gradient callback and verify subsequent colors stay 6-digit hex.
            (should captured-timers)
            (funcall (caar captured-timers))
            (let ((next-bg (plist-get (overlay-get ov 'face) :background)))
              (should (stringp next-bg))
              (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" next-bg)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-doc-tests-typeset-webp-vp8-and-fast-header-first ()
  "P2: WebP `VP8 ' validates `#x9d #x01 #x2a' and header parser runs before `image-size'."
  (let* ((dir (make-temp-file "etaf-doc-hdr-" t))
         (png (expand-file-name "sample.png" dir))
         (vp8-ok (expand-file-name "good.webp" dir))
         (vp8-bad (expand-file-name "bad.webp" dir))
         (decode-calls 0))
    (unwind-protect
        (progn
          ;; Minimal 24-byte PNG header (width=320, height=200)
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file png
              (set-buffer-multibyte nil)
              (insert (unibyte-string
                       #x89 ?P ?N ?G #x0d #x0a #x1a #x0a
                       0 0 0 13 ?I ?H ?D ?R
                       0 0 1 64 0 0 0 200)))
            ;; Valid lossy WebP VP8 header with start code #x9d #x01 #x2a (w=640, h=480)
            (with-temp-file vp8-ok
              (set-buffer-multibyte nil)
              (insert (unibyte-string
                       ?R ?I ?F ?F 22 0 0 0 ?W ?E ?B ?P
                       ?V ?P ?8 ?\s 10 0 0 0
                       0 0 0
                       #x9d #x01 #x2a
                       #x80 #x02 #xe0 #x01)))
            ;; Corrupt/non-keyframe WebP VP8 lacking #x9d #x01 #x2a start code
            (with-temp-file vp8-bad
              (set-buffer-multibyte nil)
              (insert (unibyte-string
                       ?R ?I ?F ?F 22 0 0 0 ?W ?E ?B ?P
                       ?V ?P ?8 ?\s 10 0 0 0
                       0 0 0
                       #x00 #x00 #x00
                       #x80 #x02 #xe0 #x01))))
          (cl-letf (((symbol-function 'etaf-display-capabilities)
                     (lambda (&rest _) '(:graphic t :cell-width 8 :cell-height 16)))
                    ((symbol-function 'create-image)
                     (lambda (&rest _)
                       (cl-incf decode-calls)
                       (error "create-image must not run when header parses")))
                    ((symbol-function 'image-size)
                     (lambda (&rest _)
                       (cl-incf decode-calls)
                       (error "image-size must not run when header parses"))))
            (should (equal (etaf-doc-typeset-image-pixels png) '(320 . 200)))
            (should (equal (etaf-doc-typeset-image-pixels vp8-ok) '(640 . 480)))
            (should (= decode-calls 0))
            ;; Invalid VP8 start code fails fast header parsing and falls back.
            (should-not (etaf-doc-typeset-image-pixels vp8-bad))
            (should (= decode-calls 1))))
      (delete-directory dir t))))

(ert-deftest etaf-doc-tests-typeset-drain-timer-and-native-cancel ()
  "P2: Drain timer stops when idle and `etaf-doc-typeset-cancel' wires native cancel."
  (let* ((before-timers (copy-sequence timer-list))
         (orig-featurep (symbol-function 'featurep))
         (submitted nil)
         (cancelled nil)
         (poll-queue nil)
         (module-file-suffix ".so")
         (dir (make-temp-file "etaf-doc-ts-cancel-" t)))
    (cl-flet ((drain-timers ()
                (cl-remove-if-not #'timer--repeat-delay
                                  (cl-set-difference timer-list before-timers))))
      (unwind-protect
          (cl-letf (((symbol-function 'featurep)
                     (lambda (feat &optional sub)
                       (if (eq feat 'etaf-doc-typeset-native) t
                         (funcall orig-featurep feat sub))))
                    ((symbol-function 'etaf-doc--native-channel) #'ignore)
                    ((symbol-function 'etaf-doc--native-submit)
                     (lambda (id kind _src _opts _to)
                       (when (equal kind "fail")
                         (error "simulated submit failure"))
                       (push id submitted)
                       t))
                    ((symbol-function 'etaf-doc--native-poll)
                     (lambda () (pop poll-queue)))
                    ((symbol-function 'etaf-doc--native-cancel)
                     (lambda (id)
                       (push id cancelled)
                       (setq poll-queue
                             (nconc poll-queue
                                    (list (list id "{\"ok\":false,\"error\":{\"code\":\"cancelled\",\"message\":\"cancelled\"}}"))))
                       nil)))
            ;; 1. Failed submit must NOT start an idle drain timer.
            (let ((err-seen nil))
              (etaf-doc-typeset-request
               "fail-k" 'fail "x" "{}" dir #'ignore
               (lambda (msg _fatal) (setq err-seen msg)))
              (should (stringp err-seen))
              (should-not (drain-timers)))
            ;; 2. Active in-flight job runs drain timer; cancelling invokes native cancel
            ;;    and stops the drain timer immediately (zero idle polling).
            (let ((id1 (etaf-doc-typeset-request "k1" 'math "x" "{}" dir #'ignore)))
              (should (integerp id1))
              (should (member id1 submitted))
              (should (= 1 (length (drain-timers))))
              (should (= 1 (etaf-doc-typeset-cancel id1)))
              (should (member id1 cancelled))
              (should-not (drain-timers)))
            ;; 3. Stale `:live-p' job auto-cancels via `etaf-doc--native-cancel' and
            ;;    clears the drain timer on the next drain cycle.
            (let* ((alive t)
                   (id2 (etaf-doc-typeset-request
                         "k2" 'math "y" "{}" dir #'ignore nil (lambda () alive))))
              (should (integerp id2))
              (should (= 1 (length (drain-timers))))
              (setq alive nil)
              (let ((tm (car (drain-timers))))
                (apply (timer--function tm) (timer--args tm)))
              (should (member id2 cancelled))
              (should-not (drain-timers)))
            ;; 4. Normal completion drains queue and cancels drain timer immediately.
            (let* ((done-path nil)
                   (id3 (etaf-doc-typeset-request
                         "k3" 'math "z" "{}" dir
                         (lambda (p) (setq done-path p)))))
              (should (integerp id3))
              (should (= 1 (length (drain-timers))))
              (setq poll-queue
                    (nconc poll-queue
                           (list (list id3 "{\"ok\":true,\"svg\":\"<svg viewBox='0 0 10 10'></svg>\"}"))))
              (let ((tm (car (drain-timers))))
                (apply (timer--function tm) (timer--args tm)))
              (should-not (drain-timers))
              (let ((deadline (+ (float-time) 1.0)))
                (while (and (null done-path) (< (float-time) deadline))
                  (sleep-for 0.01)))
              (should (and done-path (file-exists-p done-path)))
              (should-not (drain-timers))))
        (etaf-doc-typeset-cancel 'all)
        (dolist (tm (drain-timers))
          (when (timerp tm) (cancel-timer tm)))
        (delete-directory dir t)))))

(ert-deftest etaf-doc-tests-dual-theme-plist-and-markdown-render ()
  "Dual-theme plists and compact plists render Markdown and widgets natively."
  (let* ((dual (etaf-dual-theme-palette :family 'everforest :appearance 'dark))
         (compact '(:canvas "#1e2326" :ink-1 "#d3c6aa" :ink-2 "#9da9a0"
                    :surface-1 "#272e33" :border-1 "#414b50" :accent "#a7c080"))
         (legacy-canvas '((:ink . "#1f2328") (:canvas . "#ffffff")
                          (:accent . "#0969da") (:border-1 . "#d0d7de")))
         (md (concat "# Dual Heading\n\n"
                     "Paragraph with `inline-code` and [link](https://etaf.top).\n\n"
                     "> [!TIP]\n> Native dual-theme alert!\n\n"
                     "| Col A | Col B |\n| --- | --- |\n| 1 | 2 |\n\n"
                     "```elisp\n(message \"ok\")\n```\n"))
         (doc (etaf-doc-markdown-parse md)))
    (dolist (pal (list dual compact legacy-canvas))
      (should (stringp (etaf-doc-theme-color pal :heading)))
      (should (stringp (etaf-doc-theme-color pal :quote-bg)))
      (should (stringp (etaf-doc-theme-color pal :table-header)))
      (should (consp (etaf-doc-theme-palette pal)))
      (should (consp (etaf-doc-theme-resolve pal)))
      (should (plist-get (etaf-doc-theme-tokens pal) :ui-accent))
      (let* ((blocks-views (etaf-doc-markdown-view-blocks
                            (plist-get doc :children)
                            (list :palette pal
                                  :features (plist-get doc :features))))
             (direct-view (etaf-doc-markdown-render md pal))
             (ctx (etaf-doc-ctx-make
                   :palette pal
                   :attr-fn (lambda (k &optional _)
                              (pcase k
                                (:title "Dual Card")
                                (:accent 'primary)))))
             (card-view (etaf-doc-node-card-view ctx))
             (buf (generate-new-buffer " *etaf-doc-dual-test*")))
        (unwind-protect
            (progn
              (should blocks-views)
              (should direct-view)
              (etaf-mount buf (etaf-node 'column '(:width (ch 72))
                                         (list direct-view card-view)))
              (with-current-buffer buf
                (let ((txt (buffer-string)))
                  (should (string-match-p "Dual Heading" txt))
                  (should (string-match-p "inline-code" txt))
                  (should (string-match-p "Native dual-theme alert!" txt))
                  (should (string-match-p "Dual Card" txt)))))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest etaf-doc-tests-registry-lifecycle-cascade-and-selectors ()
  "Registry supports define, CSS/Lisp selectors, cascade, validation & describe."
  (let ((reg (etaf-doc-registry-create :name "test-doc" :syntax-prefix ":::")))
    (etaf-doc-registry-define reg 'banner :shipped t
      :name "banner"
      :summary "Hero banner"
      :derived '((level :type number :integer t :min 1 :max 6))
      :attrs '((title :type string :required t)
               (accent :type accent :default neutral)
               (width :type length :default "40ch"))
      :accepts '((item :attrs ((grow :type number :default 1))))
      :view (lambda (_ctx) 'shipped-view))
    (should (equal (etaf-doc-registry-list reg) '(banner)))
    (should (equal (etaf-doc-registry-derived-attributes reg 'banner) '(level)))
    (should (etaf-doc-registry-get reg 'banner))
    (should (etaf-doc-registry-get reg "BANNER"))
    (should (eq (car (etaf-doc-registry-find-by-name reg "banner")) 'banner))
    ;; Cascade: tag -> .class -> #id -> [attr=val] -> :default
    (let ((rev0 (etaf-doc-registry-revision reg))
          (node '(:type banner :id "hero" :class "featured wide"
                  :derived (:level 2)
                  :attrs (:title "Welcome" :width "60ch"))))
      (etaf-doc-registry-set-attr reg "banner" '((:accent primary) (:width "50ch")))
      (should (> (etaf-doc-registry-revision reg) rev0))
      (should (eq (etaf-doc-registry-resolve-attr reg node :accent) 'primary))
      (should (equal (etaf-doc-registry-resolve-attr reg node :width) '(ch 50)))
      (etaf-doc-registry-set-attr reg ".featured" '((:accent success)))
      (should (eq (etaf-doc-registry-resolve-attr reg node :accent) 'success))
      (etaf-doc-registry-set-attr reg "#hero" '((:accent warning)))
      (should (eq (etaf-doc-registry-resolve-attr reg node :accent) 'warning))
      (etaf-doc-registry-set-attr reg "banner[level=2]" '((:accent danger)
                                                          (:width :default)))
      (let ((resolved (etaf-doc-registry-resolve-attrs reg node)))
        (should (eql (plist-get resolved :level) 2))
        (should (eq (plist-get resolved :accent) 'danger))
        (should (equal (plist-get resolved :width) '(ch 40)))
        (should (equal (plist-get resolved :title) "Welcome")))
      ;; Validation: valid node, parent :accepts child defaults, and error cases
      (should-not (etaf-doc-registry-validate reg node))
      (let ((child '(:type item :attrs nil))
            (bad-child '(:type bogus :attrs nil)))
        (should (eql (etaf-doc-registry-resolve-attr reg child :grow node) 1))
        (should (etaf-doc-registry-validate reg bad-child node)))
      (should (etaf-doc-registry-validate
               reg '(:type banner :attrs (:accent primary))))
      (should (etaf-doc-registry-validate
               reg '(:type banner :derived (:level 1)
                     :attrs (:title "Hi" :level 2))))
      (should (etaf-doc-registry-validate
               reg '(:type banner :attrs (:title "Hi" :unknown "x"))))
      ;; Describe, set-view, clear-attrs, extends/undefine restoration
      (let ((desc (etaf-doc-registry-describe reg 'banner)))
        (should (string-match-p ":::banner" desc))
        (should (string-match-p "Hero banner" desc))
        (should (string-match-p "level" desc)))
      (etaf-doc-registry-set-view reg 'banner (lambda (_ctx) 'custom-view))
      (should (eq (funcall (plist-get (etaf-doc-registry-get reg 'banner) :view) nil)
                  'custom-view))
      (etaf-doc-registry-set-view reg 'banner nil)
      (should (eq (funcall (plist-get (etaf-doc-registry-get reg 'banner) :view) nil)
                  'shipped-view))
      (etaf-doc-registry-clear-attrs reg)
      (should-not (etaf-doc-registry-styles reg))
      (etaf-doc-registry-define reg 'banner :extends t
        :attrs '((subtitle :type string)))
      (should (= 4 (length (plist-get (etaf-doc-registry-get reg 'banner) :attrs))))
      (etaf-doc-registry-undefine reg 'banner)
      (should (= 3 (length (plist-get (etaf-doc-registry-get reg 'banner) :attrs))))))
  ;; Strict-rules registry rejects writing derived or undeclared attrs eagerly
  (let ((strict (etaf-doc-registry-create :strict-rules t)))
    (etaf-doc-registry-define strict 'headline :shipped t
      :derived '((level :type number))
      :attrs '((prefix :type string :default "")))
    (should-error (etaf-doc-registry-set-attr strict '(headline) '((:level 1))))
    (should-error (etaf-doc-registry-set-attr strict '(headline) '((:nope "x"))))
    (etaf-doc-registry-set-attr strict '(headline :level 1) '((:prefix "§ ")))
    (should (equal (etaf-doc-registry-resolve-attr
                    strict '(:type headline :derived (:level 1)) :prefix)
                   "§ "))))

(ert-deftest etaf-doc-tests-standard-catalog-all-schemas-mount-cleanly ()
  "All 50 shared schemas in `etaf-doc-standard-catalog-types' install and mount."
  (let ((reg (etaf-doc-registry-create))
        (org-reg (etaf-doc-registry-create :syntax-prefix "#+begin_"))
        (pal (etaf-dual-theme-palette :family 'document :appearance 'light))
        (buf (generate-new-buffer " *etaf-doc-catalog-test*")))
    (etaf-doc-install-standard-catalog reg)
    (etaf-doc-install-standard-catalog org-reg :dialect 'org :include-child-nodes t)
    (should (= (length etaf-doc-standard-catalog-types) 50))
    (dolist (ty etaf-doc-standard-catalog-types)
      (let ((def (etaf-doc-registry-get reg ty)))
        (should def)
        (should (functionp (plist-get def :view)))
        (should (etaf-doc-registry-get org-reg ty))))
    (dolist (child-ty '(col step event stat collapse))
      (should (etaf-doc-registry-get org-reg child-ty)))
    (let* ((sample-node
            (lambda (ty)
              (pcase ty
                ('card '(:type card :attrs (:title "Card Title")
                         :children ("Body")))
                ('columns '(:type columns :attrs (:columns "2")
                            :children ((:type col :children ("Left"))
                                       (:type col :children ("Right")))))
                ('form '(:type form :raw-content "- Name: ETAF\n- Mode: Doc"))
                ('log '(:type log :raw-content "10:00:01 INFO Ready"))
                ('statusbar '(:type statusbar :attrs (:mode "DOC" :keys "q:Quit")))
                ('steps '(:type steps :children ((:type step :attrs (:title "S1")
                                                  :children ("Do 1")))))
                ('timeline '(:type timeline
                             :children ((:type event :attrs (:title "E1" :time "v1")
                                         :children ("Launch")))))
                ('stats '(:type stats
                          :children ((:type stat :attrs (:title "FPS" :value "60")))))
                ('field '(:type field :attrs (:name "palette" :type "plist")))
                ('file-tree '(:type file-tree :raw-content "lisp/\n  etaf-doc.el"))
                ('chat '(:type chat :raw-content "{:Today}\n{Alice}\nHello\n{.}\nHi"))
                ((or 'tabs 'code-tabs 'tab-panel)
                 (list :type ty
                       :children '((:type tab :attrs (:title "T1")
                                    :children ("Tab 1")))))
                ('accordion '(:type accordion
                              :children ((:type collapse :attrs (:title "C1" :open t)
                                          :children ("Body 1")))))
                ('swiper '(:type swiper
                           :children ((:type slide :attrs (:title "S1")
                                       :children ("Slide 1")))))
                ('code-tree '(:type code-tree
                              :children ((:type file :attrs (:title "a.el")
                                          :children ("(ok)")))))
                ('home-box '(:type home-box :attrs (:title "Hero" :href "#go")))
                ('link-card '(:type link-card :attrs (:title "Docs" :href "#docs")))
                ('image-card '(:type image-card :attrs (:src "demo.png" :title "Pic")))
                ('qrcode '(:type qrcode :attrs (:text "https://etaf.top" :title "QR")))
                ('chart '(:type chart :attrs (:type bar :values "A:10,B:20")))
                ('progress '(:type progress :attrs (:label "Build" :value 75)))
                ('keymap '(:type keymap :raw-content "- j: Next\n- k: Prev"))
                ('breadcrumb '(:type breadcrumb :attrs (:items "Home > Docs")))
                ('diff '(:type diff
                         :children ((:type before :children ("old"))
                                    (:type after :children ("new")))))
                ('pros-cons '(:type pros-cons
                              :children ((:type pro :children ("Fast"))
                                         (:type con :children ("None")))))
                ('demo '(:type demo :raw-content "Demo raw" :children ("Preview")))
                ('include '(:type include :attrs (:src "a.el")
                            :asset-data (:ok t :rel "a.el" :lang "elisp"
                                         :start-line 1 :end-line 1 :content "(x)")))
                ('code-ref '(:type code-ref :attrs (:src "a.el" :symbol "f")
                             :asset-data (:ok t :rel "a.el" :symbol "f" :lang "elisp"
                                          :start-line 1 :end-line 1 :content "(defun f ())")))
                ('symbol '(:type symbol :attrs (:name "car")
                           :asset-data (:ok t :name "car" :kind "函数"
                                        :signature "(car LIST)" :summary "Return car.")))
                ('project-tree '(:type project-tree :attrs (:path ".")
                                 :asset-data (:ok t :rel "."
                                              :items ((:name "etaf-doc.el" :rel "etaf-doc.el")))))
                ('git-log '(:type git-log
                            :asset-data (:ok t :commits ((:hash "abc1234" :date "2026-12-24"
                                                          :author "ETAF" :subject "Init")))))
                ('git-diff '(:type git-diff
                             :asset-data (:ok t :lines ("@@ -1 +1 @@" "-a" "+b"))))
                ('run '(:type run :raw-content "echo ok"))
                (_ (list :type ty :attrs '(:title "Sample") :children '("Content"))))))
           (views
            (mapcar
             (lambda (ty)
               (let* ((node (funcall sample-node ty))
                      (fn (plist-get (etaf-doc-registry-get reg ty) :view))
                      (v (funcall fn (list :node node :palette pal :width 76))))
                 (should v)
                 v))
             etaf-doc-standard-catalog-types)))
      (unwind-protect
          (progn
            (etaf-mount buf (etaf-node 'column '(:width (ch 76)) views))
            (with-current-buffer buf
              (let ((txt (buffer-string)))
                (should (string-match-p "Card Title" txt))
                (should (string-match-p "Pic" txt))
                (should (string-match-p "Hero" txt))
                (should (string-match-p "abc1234" txt)))))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest etaf-doc-tests-unified-cache-typeset-and-run-coordinator ()
  "Unified cache dirs, refresh coalescing, page-colors, failed-TTL, figure & run work."
  ;; 1. Cache directories and 0.12s refresh timer coalescing
  (let ((process-environment (cons "XDG_CACHE_HOME=/tmp/etaf-xdg-probe"
                                   process-environment)))
    (should (equal (etaf-doc-cache-directory) "/tmp/etaf-xdg-probe/etaf-doc/"))
    (should (equal (etaf-doc-cache-directory 'images)
                   "/tmp/etaf-xdg-probe/etaf-doc/images/"))
    (should (equal (etaf-doc-cache-directory 'typeset)
                   "/tmp/etaf-xdg-probe/etaf-doc/typeset/")))
  (let* ((hits 0)
         (session (list :id 'probe))
         (tm1 (etaf-doc-cache-schedule-refresh
               session (lambda (_s) (cl-incf hits)) :pending 0.02 :timer))
         (tm2 (etaf-doc-cache-schedule-refresh
               session (lambda (_s) (cl-incf hits)) :pending 0.02 :timer)))
    (should (timerp tm1))
    (should-not tm2)
    (sleep-for 0.06)
    (should (= hits 1)))
  ;; 2. 12-role page-colors & 120s failed-TTL helpers
  (let* ((dual (etaf-dual-theme-palette :family 'everforest :appearance 'dark))
         (colors (etaf-doc-typeset-page-colors dual)))
    (dolist (role '(:ink :panel :panel2 :border :muted :quote
                    :accent :ok :warn :important :danger :page))
      (should (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'"
                              (plist-get colors role)))))
  (etaf-doc-typeset-clear-failed)
  (etaf-doc-typeset-record-failure "bad-svg-key" "syntax error")
  (should (equal (etaf-doc-typeset-failed-p "bad-svg-key" 120) "syntax error"))
  (should-not (etaf-doc-typeset-failed-p "bad-svg-key" -1))
  (should-not (etaf-doc-typeset-failed-p "bad-svg-key" 120))
  ;; 3. Unified typeset figure view, external dot runner & L2 run-command
  (let* ((dir (make-temp-file "etaf-doc-coord-" t))
         (svg (etaf-doc-typeset-write-svg
               dir "fig1" "<svg viewBox=\"0 0 240 120\"></svg>"))
         (activated nil)
         (math-v (etaf-doc-typeset-figure-view
                  'math svg '(:width 60 :eq-number "(1.1)" :pixels (240 . 120))))
         (diag-v (etaf-doc-typeset-figure-view
                  'mermaid svg
                  (list :width 60 :pixels '(240 . 120)
                        :on-activate (lambda (p) (setq activated p)))))
         (buf (generate-new-buffer " *etaf-doc-fig-test*"))
         (ext-done nil)
         (run-states nil))
    (unwind-protect
        (progn
          (etaf-mount buf (etaf-node 'column '(:width (ch 64))
                                     (list math-v diag-v)))
          (with-current-buffer buf
            (should (string-match-p "(1.1)" (buffer-string)))
            (should (string-match-p "▲ mermaid" (buffer-string))))
          ;; External dot diagram runner retints and writes SVG
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (cmd &rest _)
                       (when (equal cmd "dot") "/usr/bin/dot")))
                    ((symbol-function 'etaf-process-run)
                     (lambda (_args &rest opts)
                       (funcall (plist-get opts :callback)
                                (list :status 'exit :exit 0
                                      :output "<svg viewBox='0 0 80 40'><path stroke='black'/></svg>"))
                       'fake-dot-job)))
            (etaf-doc-typeset-request-external
             "dot1" 'graphviz "digraph { a -> b }"
             (etaf-dual-theme-palette :family 'document :appearance 'dark)
             dir (lambda (p) (setq ext-done p)))
            (sleep-for 0.03)
            (should (and ext-done (file-exists-p ext-done))))
          ;; Sandboxed L2 run-command blocks workspace escapes and runs confirmed cmds
          (etaf-doc-assets-run-command
           dir "echo hi" (lambda (st) (push st run-states))
           '(:cwd "../../etc" :policy t))
          (should (eq (plist-get (car run-states) :status) 'error))
          (setq run-states nil)
          (cl-letf (((symbol-function 'etaf-process-run)
                     (lambda (_args &rest opts)
                       (funcall (plist-get opts :callback)
                                '(:status exit :exit 0 :output "hello\n"))
                       'fake-run-job)))
            (etaf-doc-assets-run-command
             dir "echo hello" (lambda (st) (push st run-states))
             (list :confirm-fn (lambda (_p _c _d) t)))
            (setq run-states (nreverse run-states))
            (should (eq (plist-get (nth 0 run-states) :status) 'running))
            (should (eq (plist-get (nth 1 run-states) :status) 'ok))
            (should (equal (plist-get (nth 1 run-states) :output) "hello")))
          (ignore activated))
      (when (buffer-live-p buf) (kill-buffer buf))
      (delete-directory dir t))))

(provide 'etaf-doc-tests)
;;; etaf-doc-tests.el ends here
