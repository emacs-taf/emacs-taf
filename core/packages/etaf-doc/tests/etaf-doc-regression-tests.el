;;; etaf-doc-regression-tests.el --- Public-API security & regression tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Public-API ERT regression tests covering security hardening, parser
;; complexity bounds, registry/protocol invariants, live watch cleanup,
;; metrics/typography resolution, and highlight cache correctness in `etaf-doc'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc)

(defconst etaf-doc-reg--palette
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
  "Palette used across `etaf-doc' regression tests.")

;;; ---------------------------------------------------------------------------
;;; CRIT-18: QR code CLI argument injection
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-doc-reg-qrcode-passes-end-of-options-separator ()
  "CRIT-18: `qrencode' always receives `--' immediately before payload text."
  (let ((dir (make-temp-file "etaf-doc-reg-qr-" t))
        (seen-args nil))
    (unwind-protect
        (cl-letf (((symbol-function 'executable-find)
                   (lambda (cmd &rest _)
                     (when (equal cmd "qrencode") "/usr/bin/qrencode")))
                  ((symbol-function 'etaf-process-run)
                   (lambda (args &rest opts)
                     (push args seen-args)
                     (funcall (plist-get opts :callback)
                              '(:status exit :exit 1 :output ""))
                     'fake-qr)))
          (etaf-doc-qrcode-request-texts
           '("-r/etc/passwd" "-o/tmp/pwn") #'ignore dir)
          (should (= (length seen-args) 2))
          (dolist (args seen-args)
            (let ((tail (last args 2)))
              (should (equal (car tail) "--"))
              (should (member (cadr tail) '("-r/etc/passwd" "-o/tmp/pwn"))))))
      (delete-directory dir t))))

;;; ---------------------------------------------------------------------------
;;; CRIT-19: SVG path traversal, XML/DOM sanitizer, and remote cache hardening
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-doc-reg-write-svg-rejects-path-traversal-keys ()
  "CRIT-19: `etaf-doc-typeset-write-svg' rejects slashes, `..', and NUL bytes."
  (let ((dir (make-temp-file "etaf-doc-reg-svgkey-" t)))
    (unwind-protect
        (progn
          (dolist (bad '("../escape" "a/b" "a\\b" "bad\0key" "." ".." "" ".hidden" "a..b"))
            (should-error (etaf-doc-typeset-write-svg dir bad "<svg/>")))
          (let ((ok (etaf-doc-typeset-write-svg dir "safe_key-1.2" "<svg><rect/></svg>")))
            (should (file-exists-p ok))
            (should (file-in-directory-p ok dir))))
      (delete-directory dir t))))

(ert-deftest etaf-doc-reg-sanitize-svg-hardened-against-xss-and-xxe ()
  "CRIT-19: SVG sanitizer handles spaced close tags, nested tags, entities, and DTD."
  (let* ((dtd "<!DOCTYPE svg [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]><?xml-stylesheet href=\"evil.xsl\"?><svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"><script>alert(1)</script ><rect fill=\"blue\"/><iframe src=\"https://x\"/><object data=\"x\"/><embed src=\"x\"/><foreignObject><body onload=\"x()\"/></foreignObject><animate attributeName=\"href\" to=\"javascript:1\"/><set attributeName=\"onclick\" to=\"1\"/><feImage href=\"file:///etc/passwd\"/><a xlink:href=\"&#106;avascript:alert(1)\"><text>safe</text></a><a href=\"java&#x09;script:alert(2)\">b</a><a href=\"data:text/html,x\">c</a><a href=\"file:///etc/passwd\">d</a><use xlink:href=\"#glyph1\"/></svg>")
         (clean (etaf-doc-typeset-sanitize-svg dtd)))
    (should-not (string-match-p "DOCTYPE\\|ENTITY\\|xml-stylesheet" clean))
    (should-not (string-match-p "<script\\|<iframe\\|<object\\|<embed\\|<foreignObject\\|<animate\\|<set\\|<feImage" clean))
    (should-not (string-match-p "javascript:\\|data:\\|file:\\|onload=" clean))
    (should (string-match-p "<rect fill=\"blue\"/>" clean))
    (should (string-match-p "xlink:href=\"#glyph1\"" clean))
    (should (string-match-p "safe" clean)))
  ;; Unquoted event handlers and nested tag reconstruction fallback.
  (let* ((malformed "<svg><scr<script>ipt>alert(1)</script><rect onclick=alert(1) fill=\"red\"/><circle/onload=alert(2) r=\"5\"/></svg>")
         (clean (etaf-doc-typeset-sanitize-svg malformed)))
    (should-not (let ((case-fold-search t))
                  (string-match-p "<script\\|onclick\\|onload\\|alert" clean)))
    (should (string-match-p "fill=\"red\"" clean))
    (should (string-match-p "r=\"5\"" clean))))

(ert-deftest etaf-doc-reg-cache-hardens-curl-3xx-svg-cap-and-callbacks ()
  "CRIT-19: Image cache enforces curl proto, rejects 3xx/oversize, sanitizes SVG, fans out callbacks."
  (let* ((dir (make-temp-file "etaf-doc-reg-cache-" t))
         (tag (file-name-nondirectory dir))
         (redir-url (format "https://example.invalid/%s/r.png" tag))
         (big-url (format "https://example.invalid/%s/big.png" tag))
         (svg-url (format "https://example.invalid/%s/pic.svg" tag))
         (fan-url (format "https://example.invalid/%s/fan.png" tag))
         (calls nil)
         (pending nil)
         (cb1 0)
         (cb2 0))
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
           (list redir-url big-url svg-url fan-url)
           (lambda () (cl-incf cb1))
           (list :directory dir))
          ;; Second caller requests the same in-flight/queued URL.
          (etaf-doc-cache-request-urls
           (list fan-url)
           (lambda () (cl-incf cb2))
           (list :directory dir))
          ;; Verify curl protocol restrictions and `--' separator.
          (let ((args (cdr (assoc svg-url calls))))
            (should (equal (cadr (member "--proto" args)) "=http,https"))
            (should (equal (cadr (member "--proto-redir" args)) "=http,https"))
            (should (equal (car (last args 2)) "--")))
          ;; Deliver mocked responses.
          (dolist (item (nreverse pending))
            (let* ((url (car item))
                   (cb (cdr item))
                   (resp
                    (cond
                     ((equal url redir-url)
                      "HTTP/1.1 302 Found\r\nLocation: https://other\r\nContent-Type: image/png\r\n\r\nHTML")
                     ((equal url big-url)
                      (concat "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n"
                              (make-string (+ (* 5 1024 1024) 16) ?A)))
                     ((equal url svg-url)
                      "HTTP/1.1 200 OK\r\nContent-Type: image/svg+xml\r\n\r\n<svg><script>evil()</script ><rect fill=\"red\" onclick=\"x()\"/></svg>")
                     (t
                      "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\nPNGOK"))))
              (funcall cb (list :status 'exit :exit 0 :output resp))))
          ;; 302 and oversized responses rejected.
          (should-not (etaf-doc-cache-image-path redir-url))
          (should-not (etaf-doc-cache-image-path big-url))
          ;; Remote SVG sanitized before writing to disk.
          (let ((svg-path (etaf-doc-cache-image-path svg-url)))
            (should (and svg-path (file-exists-p svg-path)))
            (let ((body (with-temp-buffer
                          (insert-file-contents svg-path)
                          (buffer-string))))
              (should-not (string-match-p "<script\\|onclick=" body))
              (should (string-match-p "fill=\"red\"" body))))
          ;; Both callers notified when shared URL completes.
          (should (etaf-doc-cache-image-path fan-url))
          (should (>= cb1 2))
          (should (= cb2 1)))
      (delete-directory dir t))))

;;; ---------------------------------------------------------------------------
;;; CRIT-20: Code block backtracking DoS, empty word highlight, per-block state
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-doc-reg-code-mark-no-backtracking-and-empty-word-safe ()
  "CRIT-20: 800-space lines render fast and empty `[!code word: ]' preserves text."
  (let* ((spaces (make-string 800 ?\s))
         (md (concat "```text\n"
                     spaces "a\n"
                     "keep this line ; [!code word:   ]\n"
                     "```\n"))
         (t0 (float-time))
         (doc (etaf-doc-markdown-parse md))
         (env (list :palette etaf-doc-reg--palette
                    :features (plist-get doc :features)
                    :highlight-code nil))
         (views (etaf-doc-markdown-view-blocks (plist-get doc :children) env))
         (elapsed (- (float-time) t0))
         (buf (generate-new-buffer " *etaf-doc-reg-code*")))
    (unwind-protect
        (progn
          (should (< elapsed 0.5))
          (etaf-mount buf (etaf-node 'column '(:width (ch 80)) views))
          (with-current-buffer buf
            (should (string-match-p "keep this line" (buffer-string)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-doc-reg-collapsible-code-blocks-keep-independent-state ()
  "CRIT-20: Expanding one collapsible code block leaves sibling blocks collapsed."
  (let* ((src (concat "```text :collapsed-lines=1\n"
                      "first-visible\nfirst-hidden\n```\n\n"
                      "```text :collapsed-lines=1\n"
                      "second-visible\nsecond-hidden\n```\n"))
         (doc (etaf-doc-markdown-parse src))
         (state (etaf-ref nil))
         (buf (generate-new-buffer " *etaf-doc-reg-fold*")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 72)
              (expr
               (let* ((alist (etaf-value state))
                      (env (list :palette etaf-doc-reg--palette
                                 :features (plist-get doc :features)
                                 :highlight-code nil
                                 :block-state (lambda (k &optional d)
                                                (if-let* ((cell (assoc k alist)))
                                                    (cdr cell) d))
                                 :set-block-state (lambda (k v)
                                                    (let ((next (copy-alist (etaf-value state))))
                                                      (if-let* ((cell (assoc k next)))
                                                          (setcdr cell v)
                                                        (push (cons k v) next))
                                                      (etaf-set-value state next))))))
                 (etaf-doc-markdown-view-blocks (plist-get doc :children) env))))))
          (with-current-buffer buf
            (let ((before (buffer-substring-no-properties (point-min) (point-max))))
              (should-not (string-match-p "first-hidden" before))
              (should-not (string-match-p "second-hidden" before))
              (set-window-buffer (selected-window) (current-buffer))
              (goto-char (1+ (string-match "展开剩余" before)))
              (execute-kbd-macro (kbd "RET")))
            (let ((after (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "first-hidden" after))
              (should-not (string-match-p "second-hidden" after)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;; ---------------------------------------------------------------------------
;;; H6-H8: External diagram hardening & workspace assets safety/slicing
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-doc-reg-external-diagrams-block-unsafe-directives ()
  "H6: PlantUML !include and Graphviz image/shapefile are rejected before exec."
  (let ((dir (make-temp-file "etaf-doc-reg-ext-" t))
        (spawned nil)
        (errors nil))
    (unwind-protect
        (cl-letf (((symbol-function 'executable-find)
                   (lambda (cmd &rest _)
                     (when (member cmd '("dot" "plantuml"))
                       (concat "/usr/bin/" cmd))))
                  ((symbol-function 'etaf-process-run)
                   (lambda (args &rest opts)
                     (push (list args (plist-get opts :environment)) spawned)
                     (funcall (plist-get opts :callback)
                              '(:status exit :exit 1 :output ""))
                     'fake-job)))
          (etaf-doc-typeset-clear-failed)
          (etaf-doc-typeset-request-external
           "puml-bad" 'plantuml "@startuml\n!include /etc/passwd\n@enduml"
           etaf-doc-reg--palette dir nil
           (lambda (m) (push m errors)))
          (etaf-doc-typeset-request-external
           "dot-bad-img" 'dot "digraph { a [image=\"/etc/passwd\"] }"
           etaf-doc-reg--palette dir nil
           (lambda (m) (push m errors)))
          (etaf-doc-typeset-request-external
           "dot-bad-shape" 'dot "digraph { a [shapefile=\"/etc/passwd\"] }"
           etaf-doc-reg--palette dir nil
           (lambda (m) (push m errors)))
          (should-not spawned)
          (should (= (length errors) 3))
          ;; Valid PlantUML runs with SANDBOX security profile flag & env.
          (etaf-doc-typeset-request-external
           "puml-ok" 'plantuml "@startuml\nAlice -> Bob\n@enduml"
           etaf-doc-reg--palette dir nil #'ignore)
          (should (= (length spawned) 1))
          (should (member "-DPLANTUML_SECURITY_PROFILE=SANDBOX" (caar spawned)))
          (should (member "PLANTUML_SECURITY_PROFILE=SANDBOX" (cadar spawned))))
      (delete-directory dir t))))

(ert-deftest etaf-doc-reg-assets-symlink-nonexistent-crlf-utf8-and-run ()
  "H7/H8: Assets blocks non-existent symlink escapes, handles CRLF/UTF-8/empty regions, checks cwd."
  (let* ((root (make-temp-file "etaf-doc-reg-ws-" t))
         (outside (make-temp-file "etaf-doc-reg-out-" t))
         (link (expand-file-name "outlink" root))
         (dangling (expand-file-name "dangling" root))
         (sample (expand-file-name "sample.txt" root))
         (utf8-file (expand-file-name "utf8.txt" root)))
    (unwind-protect
        (progn
          (make-symbolic-link outside link)
          (make-symbolic-link (expand-file-name "missing-outside" outside) dangling)
          ;; Non-existent path through symlink escape must be rejected.
          (should-not (etaf-doc-assets-safe-path root "outlink/newfile.txt"))
          (should-not (etaf-doc-assets-safe-path root "outlink/sub/new.txt"))
          (should-not (etaf-doc-assets-safe-path root "dangling"))
          (should-not (etaf-doc-assets-safe-path root "ok\0bad"))
          ;; Non-existent path strictly inside workspace is allowed.
          (should (etaf-doc-assets-safe-path root "sub/newfile.txt"))
          ;; CRLF + empty #region + missing :region/:section.
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file sample
              (insert "#region empty\r\n#endregion\r\n# Intro\r\nhello\r\n")))
          (let ((empty-r (etaf-doc-assets-read-slice root "sample.txt" '(:region "empty")))
                (miss-r (etaf-doc-assets-read-slice root "sample.txt" '(:region "nope")))
                (miss-s (etaf-doc-assets-read-slice root "sample.txt" '(:section "Missing")))
                (sec-ok (etaf-doc-assets-read-slice root "sample.txt" '(:section "Intro"))))
            (should (plist-get empty-r :ok))
            (should (equal (plist-get empty-r :content) ""))
            (should-not (plist-get miss-r :ok))
            (should (stringp (plist-get miss-r :error)))
            (should-not (plist-get miss-s :ok))
            (should (stringp (plist-get miss-s :error)))
            (should (plist-get sec-ok :ok))
            (should-not (string-search "\r" (plist-get sec-ok :content))))
          ;; UTF-8 truncation at mid-character byte boundary produces clean UTF-8.
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file utf8-file (insert "你好世界")))
          (let ((cut (etaf-doc-assets-read-slice root "utf8.txt" '(:max-bytes 5))))
            (should (plist-get cut :ok))
            (should (equal (plist-get cut :content) "你")))
          ;; Runbook rejects non-directory cwd and sanitizes prompt control chars.
          (let ((states nil)
                (seen-prompt nil))
            (etaf-doc-assets-run-command
             root "echo hi" (lambda (st) (push st states))
             '(:cwd "sample.txt" :policy t))
            (should (eq (plist-get (car states) :status) 'error))
            (etaf-doc-assets-run-command
             root "echo a\nb\x1b[31m" #'ignore
             (list :confirm-fn (lambda (prompt _c _d)
                                 (setq seen-prompt prompt)
                                 nil)))
            (should (stringp seen-prompt))
            (should-not (string-search "\n" seen-prompt))
            (should-not (string-search "\x1b" seen-prompt))))
      (delete-directory root t)
      (delete-directory outside t))))

;;; ---------------------------------------------------------------------------
;;; H9-H18: Metrics, font-mono, parser, breadcrumbs, live watch, registry
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-doc-reg-cell-metrics-and-font-mono-resolution ()
  "H9/H10: Cell metrics read :char-width/:line-height and :font-mono resolves."
  (let ((buf (generate-new-buffer " *etaf-doc-reg-metrics*")))
    (unwind-protect
        (progn
          (etaf-mount buf (etaf-node 'text nil '("ok")))
          (with-current-buffer buf
            (cl-letf (((symbol-function 'etaf-display-metrics)
                       (lambda (&rest _) '(:char-width 11 :line-height 23 :ascent 82))))
              (should (equal (etaf-doc-theme-cell-metrics) '(11 . 23)))))
          ;; Palette :font-mono propagates to inline code View props.
          (let* ((pal (cons '(:font-mono . "JetBrains Mono") etaf-doc-reg--palette))
                 (doc (etaf-doc-markdown-parse "Use `foo` here."))
                 (views (etaf-doc-markdown-view-blocks
                         (plist-get doc :children)
                         (list :palette pal :features (plist-get doc :features)))))
            (should (string-match-p "JetBrains Mono" (format "%S" views)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-doc-reg-parser-bare-url-fenced-tables-and-linear-brackets ()
  "H11/H12: Bare URLs work at pos 0, respect word boundary, skip fenced defs, and stay linear."
  ;; Position 0 bare URL + mid-word rejection + CJK prefix acceptance.
  (let* ((d1 (etaf-doc-markdown-parse "https://example.com/start"))
         (d2 (etaf-doc-markdown-parse "foohttps://example.com/no"))
         (d3 (etaf-doc-markdown-parse "查看https://example.com/cjk"))
         (c1 (plist-get (car (plist-get d1 :children)) :children))
         (c2 (plist-get (car (plist-get d2 :children)) :children))
         (c3 (plist-get (car (plist-get d3 :children)) :children)))
    (should (eq (plist-get (car c1) :type) 'link))
    (should (equal (plist-get (car c1) :url) "https://example.com/start"))
    (should-not (cl-some (lambda (n) (eq (plist-get n :type) 'link)) c2))
    (should (cl-some (lambda (n)
                       (and (eq (plist-get n :type) 'link)
                            (equal (plist-get n :url) "https://example.com/cjk")))
                     c3)))
  ;; Definitions inside fenced code blocks must not leak globally.
  (let* ((md (concat "```markdown\n"
                     "[secret]: https://evil.invalid\n"
                     "*[LEAK]: Leaked Abbr\n"
                     "```\n\n"
                     "Use [secret] and LEAK here.\n"))
         (doc (etaf-doc-markdown-parse md))
         (para (cadr (plist-get doc :children)))
         (inlines (plist-get para :children)))
    (should-not (cl-some (lambda (n) (memq (plist-get n :type) '(link abbreviation)))
                         inlines)))
  ;; Unclosed `[' and CJK abbreviations stay linear-time.
  (let ((t0 (float-time)))
    (etaf-doc-markdown-parse (concat (make-string 3000 ?\[) "]]"))
    (etaf-doc-markdown-parse
     (concat (mapconcat (lambda (i) (format "*[词%d]: 解释%d" i i))
                        (number-sequence 1 20) "\n")
             "\n\n"
             (apply #'concat (make-list 300 "中文正文测试段落"))
             "词1"))
    (should (< (- (float-time) t0) 1.0))))

(ert-deftest etaf-doc-reg-org-breadcrumb-links-render-cleanly ()
  "H13: Org `[[url][label]]' breadcrumb items mount and trigger follow-link."
  (let* ((reg (etaf-doc-registry-create))
         (followed nil)
         (buf (generate-new-buffer " *etaf-doc-reg-bc*")))
    (etaf-doc-install-standard-catalog
     reg :dialect 'org :follow-link (lambda (u) (setq followed u)))
    (unwind-protect
        (let* ((def (etaf-doc-registry-get reg 'breadcrumb))
               (view (funcall (plist-get def :view)
                              (list :node '(:type breadcrumb
                                            :attrs (:items "[[https://etaf.top][Home]] > Guide"))
                                    :palette etaf-doc-reg--palette
                                    :width 60))))
          (etaf-mount buf view)
          (with-current-buffer buf
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "Home" txt))
              (should (string-match-p "Guide" txt))
              (set-window-buffer (selected-window) (current-buffer))
              (goto-char (1+ (string-match "Home" txt)))
              (execute-kbd-macro (kbd "RET"))))
          (should (equal followed "https://etaf.top")))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-doc-reg-live-unregister-after-symlink-deletion ()
  "H14: Deleting a symlinked watched file still unregisters watches and hooks."
  (let* ((dir (make-temp-file "etaf-doc-reg-live-" t))
         (real (expand-file-name "real.md" dir))
         (link (expand-file-name "link.md" dir))
         (hub (etaf-doc-live-create-hub :on-repaint #'ignore))
         (sess (list :id 'live-test))
         (save-before (length after-save-hook))
         (visit-before (length find-file-hook)))
    (unwind-protect
        (progn
          (with-temp-file real (insert "# hi\n"))
          (make-symbolic-link real link)
          (etaf-doc-live-register-file hub link sess)
          (should (eq (etaf-doc-live-lookup hub link) sess))
          (delete-file link)
          (delete-file real)
          (etaf-doc-live-unregister-file hub link sess)
          (let ((tbls (etaf-doc-live-hub-tables hub)))
            (should (= 0 (hash-table-count (plist-get tbls :sessions))))
            (should (= 0 (hash-table-count (plist-get tbls :watches))))
            (should (= 0 (hash-table-count (plist-get tbls :timers)))))
          (should (= (length after-save-hook) save-before))
          (should (= (length find-file-hook) visit-before)))
      (etaf-doc-live-unregister-file hub link sess)
      (delete-directory dir t))))

(ert-deftest etaf-doc-reg-registry-and-protocol-invariants ()
  "H15-H18: Bool false selector, atomic shipped define, set-view, resolve-attrs, undefine."
  (let ((reg (etaf-doc-registry-create)))
    (etaf-doc-registry-define reg 'panel :shipped t
      :attrs '((open :type boolean :default nil)
               (count :type number)
               (accent :type accent :default neutral))
      :view (lambda (_) 'v0))
    ;; 1. Failed shipped re-definition must NOT destroy existing working node.
    (should-error
     (etaf-doc-registry-define reg 'panel :shipped t
       :attrs '((bad :type nonexistent-type))))
    (should (etaf-doc-registry-get reg 'panel))
    (should (eq (funcall (plist-get (etaf-doc-registry-get reg 'panel) :view) nil) 'v0))
    ;; 2. Boolean nil matches [open=false]; invalid numbers do not equal each other;
    ;;    unknown selector values are not interned.
    (etaf-doc-registry-set-attr reg "panel[open=false]" '((:accent primary) (:extra "yes")))
    (etaf-doc-registry-set-attr reg "panel[count=notnum2]" '((:accent danger)))
    (let ((node '(:type panel :attrs (:open nil :count "notnum1"))))
      (should (eq (etaf-doc-registry-resolve-attr reg node :accent) 'primary))
      ;; 3. resolve-attrs includes rule-introduced `:extra' on non-strict registry.
      (let ((resolved (etaf-doc-registry-resolve-attrs reg node)))
        (should (eq (plist-get resolved :accent) 'primary))
        (should (equal (plist-get resolved :extra) "yes"))))
    (should-not (intern-soft "never-interned-etaf-reg-token-xyz"))
    (etaf-doc-registry-resolve-attr
     reg '(:type panel :attrs (:accent "never-interned-etaf-reg-token-xyz")) :accent)
    (should-not (intern-soft "never-interned-etaf-reg-token-xyz"))
    ;; 4. Multiple set-view calls preserve original v0 as :default-view.
    (etaf-doc-registry-set-view reg 'panel (lambda (_) 'v1))
    (etaf-doc-registry-set-view reg 'panel (lambda (_) 'v2))
    (etaf-doc-registry-set-view reg 'panel nil)
    (should (eq (funcall (plist-get (etaf-doc-registry-get reg 'panel) :view) nil) 'v0))
    ;; 5. Undefining shipped node removes user-installed style rules for that type.
    (should (etaf-doc-registry-styles reg))
    (etaf-doc-registry-undefine reg 'panel)
    (should-not (etaf-doc-registry-styles reg))))

;;; ---------------------------------------------------------------------------
;;; Medium: Highlight theme cache key, error fallback, and linear lexer
;;; ---------------------------------------------------------------------------

(ert-deftest etaf-doc-reg-highlight-theme-key-fallback-and-linear-lex ()
  "Highlight cache respects appearance, falls back to lexer on error, stays O(N)."
  (let ((mode-sym 'etaf-doc-reg--boom-rust-mode))
    (unwind-protect
        (progn
          (fset mode-sym
                (lambda ()
                  (setq major-mode mode-sym
                        font-lock-defaults
                        (list (list (list (lambda (_lim) (error "boom")) 0 'error)) t))))
          (let* ((etaf-doc-highlight-languages
                  (cons (cons "rust" mode-sym)
                        (cl-remove-if (lambda (e) (equal (car e) "rust"))
                                      etaf-doc-highlight-languages)))
                 (runs (etaf-doc-highlight-code "rust" "fn ok() { let a = 1; }")))
            (should runs)
            (should (cl-some (lambda (r)
                               (and (equal (plist-get r :text) "fn")
                                    (eq (plist-get (plist-get r :props) :role) 'keyword)))
                             runs))))
      (fmakunbound mode-sym)))
  ;; Theme/appearance change invalidates cache lookup.
  (let ((calls 0)
        (mode-sym 'etaf-doc-reg--theme-mode))
    (unwind-protect
        (progn
          (fset mode-sym
                (lambda ()
                  (cl-incf calls)
                  (setq major-mode mode-sym
                        font-lock-defaults '((("TOK" 0 'font-lock-keyword-face)) t))))
          (let ((etaf-doc-highlight-languages
                 (cons (cons "etaf-reg-theme-lang" mode-sym)
                       etaf-doc-highlight-languages)))
            (cl-letf (((symbol-function 'frame-parameter)
                       (lambda (_f p) (when (eq p 'background-mode) 'light))))
              (should (etaf-doc-highlight-code "etaf-reg-theme-lang" "TOK")))
            (cl-letf (((symbol-function 'frame-parameter)
                       (lambda (_f p) (when (eq p 'background-mode) 'dark))))
              (should (etaf-doc-highlight-code "etaf-reg-theme-lang" "TOK")))
            (should (= calls 2))))
      (fmakunbound mode-sym)))
  ;; Linear O(N) lexer on 10,000 punctuation chars.
  (let ((t0 (float-time))
        (runs (etaf-doc-highlight-code "zig" (make-string 10000 ?+))))
    (should runs)
    (should (< (- (float-time) t0) 0.5))))

(ert-deftest etaf-doc-reg-native-math-preserves-text-currentcolor-and-mermaid ()
  "Native QuickJS preserves literal `currentColor' in TeX text and renders Mermaid."
  (skip-unless (etaf-doc-typeset-available-p))
  (let* ((dir (make-temp-file "etaf-doc-reg-native-" t))
         (math-opts (etaf-doc-typeset-options-json
                     'math '(:ink "#123456") '(:pixels 16 :cell-height 20)))
         (merm-opts (etaf-doc-typeset-options-json
                     'mermaid etaf-doc-reg--palette '(:font-size 15 :scale 2)))
         (math-path nil)
         (merm-path nil)
         (err-msg nil))
    (unwind-protect
        (progn
          (should (equal (plist-get (etaf-doc-typeset-info) :engine) "quickjs"))
          (should (etaf-doc-typeset-request
                   "math-cc" 'math "\\href{https://example.com/currentColor}{x} + 1"
                   math-opts dir
                   (lambda (p) (setq math-path p))
                   (lambda (m _f) (setq err-msg m))))
          (should (etaf-doc-typeset-request
                   "merm-ok" 'mermaid "graph LR\n  A[你好] --> B[World]"
                   merm-opts dir
                   (lambda (p) (setq merm-path p))
                   (lambda (m _f) (setq err-msg m))))
          (let ((deadline (+ (float-time) 10.0)))
            (while (and (or (null math-path) (null merm-path))
                        (null err-msg)
                        (< (float-time) deadline))
              (sleep-for 0.05)))
          (should-not err-msg)
          (should (and math-path (file-readable-p math-path)))
          (should (and merm-path (file-readable-p merm-path)))
          (let ((msvg (with-temp-buffer
                        (insert-file-contents math-path)
                        (buffer-string))))
            (should (string-match-p "#123456" msvg))
            (should (string-match-p "https://example\\.com/currentColor" msvg)))
          (let ((dsvg (with-temp-buffer
                        (insert-file-contents merm-path)
                        (buffer-string))))
            (should (string-match-p "<svg\\b" dsvg))))
      (delete-directory dir t))))

(provide 'etaf-doc-regression-tests)
;;; etaf-doc-regression-tests.el ends here
