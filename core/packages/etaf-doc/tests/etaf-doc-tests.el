;;; -*- lexical-binding: t; -*-
;;; etaf-doc-tests.el --- Acceptance tests for etaf-doc shared infrastructure

(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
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

(provide 'etaf-doc-tests)
;;; etaf-doc-tests.el ends here
