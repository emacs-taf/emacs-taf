;;; etaf-media-sdk-tests.el --- Public API tests for etaf-media SDK primitives -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Black-box ERT tests exercising `etaf-media-image-cache-*',
;; `etaf-media-history-*', `etaf-media-bg-audio-*', `etaf-media-pip-*',
;; `etaf-media-publish-activity', and `etaf-media-card' zero-playback-overhead
;; static image rendering through public `etaf-media' interfaces only.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)

(defconst etaf-media-sdk-test--tiny-png-b64
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
  "Base64-encoded 1x1 valid PNG image for cache and card tests.")

(defun etaf-media-sdk-test--wait (pred &optional timeout)
  "Spin `accept-process-output' until PRED returns non-nil or TIMEOUT elapses."
  (let ((deadline (+ (float-time) (or timeout 5.0))))
    (while (and (< (float-time) deadline) (not (funcall pred)))
      (accept-process-output nil 0.02))
    (funcall pred)))

(defun etaf-media-sdk-test--write-png (path)
  "Write a valid 1x1 PNG file to PATH."
  (let ((coding-system-for-write 'no-conversion))
    (with-temp-file path
      (set-buffer-multibyte nil)
      (insert (base64-decode-string etaf-media-sdk-test--tiny-png-b64)))))

;;;; 1. Bounded Async HTTP + LRU Memory/Disk Image Cache

(ert-deftest etaf-media-image-cache-coalescing-config-ttl-and-negative-ttl ()
  "Image cache coalesces duplicate downloads, caches proxy/headers TTL, and suppresses retry storms."
  (skip-unless (not (eq system-type 'windows-nt)))
  (let* ((root (make-temp-file "etaf-img-cache-test-" t))
         (cache-dir (expand-file-name "thumbs" root))
         (log-file (expand-file-name "curl.log" root))
         (fake-curl (expand-file-name "fake-curl.sh" root))
         (src-png (expand-file-name "source.png" root))
         (hdr-calls 0)
         (proxy-calls 0))
    (unwind-protect
        (progn
          (etaf-media-sdk-test--write-png src-png)
          (with-temp-file fake-curl
            (insert "#!/bin/sh\n"
                    (format "echo \"$@\" >> %s\n" (shell-quote-argument log-file))
                    "out=\"\"\nlast=\"\"\n"
                    "for arg in \"$@\"; do\n"
                    "  if [ \"$prev\" = \"-o\" ]; then out=\"$arg\"; fi\n"
                    "  prev=\"$arg\"\n"
                    "  last=\"$arg\"\n"
                    "done\n"
                    "sleep 0.05\n"
                    "case \"$last\" in\n"
                    "  *fail*) exit 22 ;;\n"
                    "esac\n"
                    (format "cp %s \"$out\"\n" (shell-quote-argument src-png))))
          (set-file-modes fake-curl #o755)
          (let* ((cache (etaf-media-image-cache-create
                         :cache-dir cache-dir
                         :max-memory-entries 2
                         :max-disk-files 3
                         :config-ttl 30.0
                         :curl-program fake-curl
                         :timeout 5
                         :default-ext "png"
                         :headers-fn (lambda ()
                                       (cl-incf hdr-calls)
                                       '(("Referer" . "https://www.bilibili.com")))
                         :proxy-fn (lambda ()
                                     (cl-incf proxy-calls)
                                     "http://127.0.0.1:7890")))
                 (u1 "https://cdn.example.org/cover-1.png?w=320")
                 (u2 "https://cdn.example.org/cover-2")
                 (ufail "https://cdn.example.org/fail.png")
                 (expected-p1 (etaf-media-image-cache-file cache u1))
                 (ready-a nil)
                 (ready-b nil)
                 (ready-2 nil))
            ;; `etaf-media-image-cache-file' performs zero disk I/O.
            (should (string-suffix-p ".png" expected-p1))
            (should-not (file-directory-p cache-dir))
            (should-not (etaf-media-image-cache-image cache u1 :max-width 120))
            ;; Two concurrent requests for u1 coalesce into a single curl run.
            (should-not (etaf-media-image-cache-get
                         cache u1 (lambda (p) (setq ready-a p))))
            (should-not (etaf-media-image-cache-get
                         cache u1 (lambda (p) (setq ready-b p))))
            (should (etaf-media-sdk-test--wait (lambda () (and ready-a ready-b))))
            (should (equal ready-a expected-p1))
            (should (equal ready-b expected-p1))
            (should (file-exists-p expected-p1))
            ;; Immediate disk hit returns path synchronously without spawning curl.
            (should (equal (etaf-media-image-cache-get cache u1) expected-p1))
            ;; Second URL reuses memoized headers/proxy config within 30s TTL.
            (should-not (etaf-media-image-cache-get
                         cache u2 (lambda (p) (setq ready-2 p))))
            (should (etaf-media-sdk-test--wait (lambda () ready-2)))
            (should (= hdr-calls 1))
            (should (= proxy-calls 1))
            ;; Check curl received proxy and header arguments and ran twice total.
            (let ((lines (with-temp-buffer
                           (insert-file-contents log-file)
                           (split-string (buffer-string) "\n" t))))
              (should (= (length lines) 2))
              (should (string-search "-x http://127.0.0.1:7890" (car lines)))
              (should (string-search "Referer: https://www.bilibili.com" (car lines))))
            ;; Failed download activates 60s negative TTL preventing retry storms.
            (should-not (etaf-media-image-cache-get cache ufail))
            (sleep-for 0.12)
            (accept-process-output nil 0.05)
            (let ((count-after-fail
                   (with-temp-buffer
                     (insert-file-contents log-file)
                     (length (split-string (buffer-string) "\n" t)))))
              (should (= count-after-fail 3))
              ;; Repeat calls during negative TTL do NOT spawn another curl process.
              (should-not (etaf-media-image-cache-get cache ufail))
              (should-not (etaf-media-image-cache-get cache ufail))
              (sleep-for 0.08)
              (accept-process-output nil 0.02)
              (with-temp-buffer
                (insert-file-contents log-file)
                (should (= (length (split-string (buffer-string) "\n" t)) 3))))
            ;; Bounded LRU image descriptor cache returns identical object on hit
            ;; and evicts oldest entry beyond `:max-memory-entries' (2).
            (let ((img1 (etaf-media-image-cache-image cache u1 :max-width 100))
                  (img1-again (etaf-media-image-cache-image cache u1 :max-width 100)))
              (should (eq (car-safe img1) 'image))
              (should (eq img1 img1-again))
              (should (etaf-media-image-cache-image cache u2 :max-width 100))
              ;; Touch img1 so u2 becomes LRU victim when a 3rd variant enters.
              (should (eq img1 (etaf-media-image-cache-image cache u1 :max-width 100)))
              (should (etaf-media-image-cache-image cache u1 :max-width 200))
              (should (eq img1 (etaf-media-image-cache-image cache u1 :max-width 100))))
            ;; Clear with delete-disk removes cached files.
            (etaf-media-image-cache-clear cache t)
            (should-not (file-exists-p expected-p1))))
      (delete-directory root t))))

(ert-deftest etaf-media-image-cache-prune-evicts-oldest-by-mtime ()
  "`etaf-media-image-cache-prune' evicts oldest files beyond `:max-disk-files'."
  (let* ((dir (make-temp-file "etaf-img-prune-" t))
         (cache (etaf-media-image-cache-create
                 :cache-dir dir :max-disk-files 2 :default-ext "png"))
         (f1 (etaf-media-image-cache-file cache "https://example.org/1.png"))
         (f2 (etaf-media-image-cache-file cache "https://example.org/2.png"))
         (f3 (etaf-media-image-cache-file cache "https://example.org/3.png"))
         (f4 (etaf-media-image-cache-file cache "https://example.org/4.png")))
    (unwind-protect
        (progn
          (make-directory dir t)
          (dolist (pair (list (cons f1 1000)
                              (cons f2 2000)
                              (cons f3 3000)
                              (cons f4 4000)))
            (etaf-media-sdk-test--write-png (car pair))
            (set-file-times (car pair) (seconds-to-time (cdr pair))))
          (should (= (etaf-media-image-cache-prune cache) 2))
          (should-not (file-exists-p f1))
          (should-not (file-exists-p f2))
          (should (file-exists-p f3))
          (should (file-exists-p f4))
          (should (= (etaf-media-image-cache-prune cache) 0)))
      (delete-directory dir t))))

;;;; 2. Unified Playback Progress & Media Preference Store

(ert-deftest etaf-media-history-progress-upsert-prune-namespaces-and-prefs ()
  "`etaf-media-history-*' persists progress, metadata, pruning, namespaces, and prefs."
  (let* ((dir (make-temp-file "etaf-media-hist-" t))
         (db-file (expand-file-name "history.sqlite" dir))
         (bili (etaf-media-history-open db-file :namespace "bili" :max-entries 3))
         (yt (etaf-media-history-open db-file :namespace "youtube" :max-entries 5)))
    (unwind-protect
        (progn
          ;; Save, upsert, metadata round-trip, and namespace isolation.
          (etaf-media-history-save-position
           bili "BV1alpha" 42.5 180.0 '(:title "Alpha" :page 1))
          (etaf-media-history-save-position
           yt "yt-vid-1" 99.0 300.0 '(:channel "Tech"))
          (should-not (etaf-media-history-get-position bili "yt-vid-1"))
          (let ((rec (etaf-media-history-get-position bili "BV1alpha")))
            (should (equal (plist-get rec :item-id) "BV1alpha"))
            (should (= (plist-get rec :position) 42.5))
            (should (= (plist-get rec :duration) 180.0))
            (should (equal (plist-get rec :metadata) '(:title "Alpha" :page 1))))
          ;; Upsert updates existing item in place and refreshes recency.
          (etaf-media-history-save-position bili "BV2beta" 10.0 60.0)
          (etaf-media-history-save-position bili "BV3gamma" 20.0 60.0)
          (etaf-media-history-save-position
           bili "BV1alpha" 120.0 180.0 '(:title "Alpha" :page 2))
          ;; Saving a 4th distinct item prunes the oldest ("BV2beta") beyond :max-entries 3.
          (etaf-media-history-save-position bili "BV4delta" 5.0 90.0)
          (should-not (etaf-media-history-get-position bili "BV2beta"))
          (let ((recent (etaf-media-history-recent bili)))
            (should (= (length recent) 3))
            (should (equal (mapcar (lambda (r) (plist-get r :item-id)) recent)
                           '("BV4delta" "BV1alpha" "BV3gamma")))
            (should (equal (plist-get (nth 1 recent) :metadata)
                           '(:title "Alpha" :page 2))))
          (should (= (length (etaf-media-history-recent bili 2)) 2))
          ;; Remove deletes one item cleanly.
          (should (etaf-media-history-remove bili "BV3gamma"))
          (should-not (etaf-media-history-remove bili "BV3gamma"))
          (should (= (length (etaf-media-history-recent bili)) 2))
          ;; JSON-encoded preferences support plists, numbers, booleans, and defaults.
          (should (eq (etaf-media-history-get-pref bili :quality '1080p) '1080p))
          (etaf-media-history-put-pref bili :quality "4K")
          (etaf-media-history-put-pref bili "autoplay" nil)
          (etaf-media-history-put-pref bili "danmaku" '(:opacity 0.8 :speed 1.2))
          (should (equal (etaf-media-history-get-pref bili :quality) "4K"))
          (should (null (etaf-media-history-get-pref bili "autoplay" t)))
          (should (equal (etaf-media-history-get-pref bili "danmaku")
                         '(:opacity 0.8 :speed 1.2)))
          ;; Other namespace keeps its own isolated prefs & progress.
          (should (equal (etaf-media-history-get-pref yt :quality "auto") "auto"))
          (should (= (length (etaf-media-history-recent yt)) 1)))
      (etaf-media-history-close bili)
      (etaf-media-history-close yt)
      (delete-directory dir t))))

;;;; 3. Background Audio Supervisor, PiP Kit & Quantized Activity Bridge

(ert-deftest etaf-media-bg-audio-supervisor-mpv-and-ffplay-fallback ()
  "`etaf-media-bg-audio-start' launches `mpv --no-video', falls back to `ffplay', and stops cleanly."
  (skip-unless (not (eq system-type 'windows-nt)))
  (let* ((dir (make-temp-file "etaf-bg-audio-" t))
         (fake-mpv (expand-file-name "fake-mpv.sh" dir))
         (fake-ffplay (expand-file-name "fake-ffplay.sh" dir))
         (mpv-log (expand-file-name "mpv.log" dir))
         (ffplay-log (expand-file-name "ffplay.log" dir))
         (exited nil))
    (unwind-protect
        (progn
          (with-temp-file fake-mpv
            (insert "#!/bin/sh\n"
                    (format "echo \"$@\" > %s\n" (shell-quote-argument mpv-log))
                    "sleep 10\n"))
          (with-temp-file fake-ffplay
            (insert "#!/bin/sh\n"
                    (format "echo \"$@\" > %s\n" (shell-quote-argument ffplay-log))
                    "exit 0\n"))
          (set-file-modes fake-mpv #o755)
          (set-file-modes fake-ffplay #o755)
          ;; 1. Primary path: mpv --no-video with :audio-url, :headers, :proxy, :volume, :speed.
          (let ((handle
                 (cl-letf (((symbol-function 'executable-find)
                            (lambda (prog &rest _)
                              (when (equal prog "mpv") fake-mpv))))
                   (etaf-media-bg-audio-start
                    :url "https://example.org/video.m4s"
                    :audio-url "https://example.org/audio.m4s"
                    :headers '(("Referer" . "https://example.org"))
                    :proxy "http://127.0.0.1:7890"
                    :start-seconds 15.5
                    :volume 80
                    :speed 1.25))))
            (should (etaf-media-bg-audio-live-p handle))
            (should (etaf-media-sdk-test--wait
                     (lambda () (file-exists-p mpv-log))))
            (let ((args (with-temp-buffer
                          (insert-file-contents mpv-log)
                          (buffer-string))))
              (should (string-search "--no-video" args))
              (should (string-search "--volume=80" args))
              (should (string-search "--speed=1.25" args))
              (should (string-search "--http-proxy=http://127.0.0.1:7890" args))
              (should (string-search "Referer: https://example.org" args))
              (should (string-search "https://example.org/audio.m4s" args)))
            (should (etaf-media-bg-audio-stop handle))
            (should-not (etaf-media-bg-audio-live-p handle))
            (should-not (etaf-media-bg-audio-stop handle)))
          ;; 2. Fallback path: ffplay -nodisp -autoexit + :on-exit callback.
          (let ((handle
                 (cl-letf (((symbol-function 'executable-find)
                            (lambda (prog &rest _)
                              (when (equal prog "ffplay") fake-ffplay))))
                   (etaf-media-bg-audio-start
                    :file (expand-file-name "song.mp3" dir)
                    :volume 65
                    :on-exit (lambda (res) (setq exited res))))))
            (should (etaf-media-sdk-test--wait (lambda () exited)))
            (should (eq (plist-get exited :status) 'exit))
            (should-not (etaf-media-bg-audio-live-p handle))
            (let ((args (with-temp-buffer
                          (insert-file-contents ffplay-log)
                          (buffer-string))))
              (should (string-search "-nodisp" args))
              (should (string-search "-autoexit" args))
              (should (string-search "-volume 65" args)))))
      (delete-directory dir t))))

(ert-deftest etaf-media-pip-kit-dimensions-keys-shell-and-quantized-activity ()
  "PiP kit dimensions/keys/shell mount cleanly and `etaf-media-publish-activity' quantizes 2s buckets."
  ;; 1. PiP dimensions and standard keybindings.
  (let ((compact (etaf-media-pip-dimensions 'compact))
        (def (etaf-media-pip-dimensions))
        (large (etaf-media-pip-dimensions 'large)))
    (should (< (car compact) (car def) (car large)))
    (should (< (cdr compact) (cdr def) (cdr large))))
  (let* ((events nil)
         (keys (etaf-media-pip-standard-keys
                :on-toggle (lambda () (push 'toggle events))
                :on-close (lambda () (push 'close events))
                :on-restore (lambda () (push 'restore events))
                :on-seek-back (lambda () (push 'back events))
                :on-seek-forward (lambda () (push 'fwd events))
                :on-mute (lambda () (push 'mute events))
                :on-prev (lambda () (push 'prev events))
                :on-next (lambda () (push 'next events)))))
    (dolist (k '("SPC" "q" "RET" "<left>" "<right>" "m" "[" "]"))
      (should (assoc k keys))
      (funcall (cadr (assoc k keys))))
    (should (equal (nreverse events)
                   '(toggle close restore back fwd mute prev next))))
  ;; 2. Pure-Host `etaf-media-pip-shell' renders without `etaf-ui'.
  (with-temp-buffer
    (let ((playing (etaf-ref t))
          (toggled 0))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (etaf-media-pip-shell
               :title "Lo-Fi Radio"
               :subtitle "Channel 4"
               :playing playing
               :position 65
               :duration 180
               :video-view (etaf-view (text "[STAGE]"))
               :on-toggle (lambda ()
                            (cl-incf toggled)
                            (etaf-set-value playing (not (etaf-value playing))))
               :on-restore #'ignore
               :on-close #'ignore))
             '(:viewport-width 480 :viewport-height 16))
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-search "Lo-Fi Radio" txt))
              (should (string-search "Channel 4" txt))
              (should (string-search "[STAGE]" txt))
              (should (string-search "1:05 / 3:00" txt))))
        (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount rt)))))
  ;; 3. 2-second position-quantized `etaf-media-publish-activity'.
  (etaf-activity-list)
  (let ((publish-calls 0)
        (act-id 'etaf-media-sdk-test-activity)
        (orig-pub (symbol-function 'etaf-activity-publish)))
    (unwind-protect
        (cl-letf (((symbol-function 'etaf-activity-publish)
                   (lambda (id plist)
                     (cl-incf publish-calls)
                     (funcall orig-pub id plist))))
          (etaf-media-publish-activity
           act-id :playing t :title "Track 1" :subtitle "Artist"
           :position 0.2 :duration 200)
          (should (= publish-calls 1))
          ;; Ticks within the same [0.0, 2.0) bucket with unchanged metadata skip publish!
          (etaf-media-publish-activity
           act-id :playing t :title "Track 1" :subtitle "Artist"
           :position 0.75 :duration 200)
          (etaf-media-publish-activity
           act-id :playing t :title "Track 1" :subtitle "Artist"
           :position 1.95 :duration 200)
          (should (= publish-calls 1))
          ;; Crossing into [2.0, 4.0) bucket publishes once.
          (etaf-media-publish-activity
           act-id :playing t :title "Track 1" :subtitle "Artist"
           :position 2.1 :duration 200)
          (should (= publish-calls 2))
          ;; Toggling `:playing' within the same bucket publishes immediately.
          (etaf-media-publish-activity
           act-id :playing nil :title "Track 1" :subtitle "Artist"
           :position 2.4 :duration 200)
          (should (= publish-calls 3))
          (should (eq (plist-get (etaf-activity-get act-id) :state) 'paused))
          ;; `:clear t' removes the live activity.
          (should (etaf-media-publish-activity act-id :clear t))
          (should-not (etaf-activity-get act-id)))
      (etaf-activity-remove act-id))))

;;;; 4. Static Image `etaf-media-card' Zero-Playback-Overhead Guarantee

(ert-deftest etaf-media-card-static-image-allocates-zero-playback-refs-or-timers ()
  "Mounting a static image `etaf-media-card' allocates zero playback timers, computeds, or transport refs."
  (let* ((tmp-png (make-temp-file "etaf-static-card-" nil ".png"))
         (ref-names nil)
         (computed-count 0)
         (orig-ref (symbol-function 'etaf-ref))
         (orig-comp (symbol-function 'etaf-computed)))
    (unwind-protect
        (progn
          (etaf-media-sdk-test--write-png tmp-png)
          (with-temp-buffer
            (let ((timers-before (copy-sequence timer-list)))
              (unwind-protect
                  (progn
                    (cl-letf (((symbol-function 'etaf-ref)
                               (lambda (initial &rest args)
                                 (when-let* ((nm (plist-get args :name)))
                                   (push (format "%s" nm) ref-names))
                                 (apply orig-ref initial args)))
                              ((symbol-function 'etaf-computed)
                               (lambda (getter &rest args)
                                 (cl-incf computed-count)
                                 (apply orig-comp getter args))))
                      (etaf-mount
                       (current-buffer)
                       (etaf-view
                        (etaf-media-card
                         :src tmp-png :kind 'image :exists t :playable nil
                         :source-size '(320 . 180) :alt "Zero Overhead Diagram"))))
                    (should (string-search "Zero Overhead Diagram"
                                           (buffer-substring-no-properties
                                            (point-min) (point-max))))
                    ;; Zero timers started.
                    (should (null (cl-set-difference timer-list timers-before :test #'eq)))
                    ;; Zero `etaf-computed' clocks or progress ratios allocated.
                    (should (= computed-count 0))
                    ;; Zero transport / video / audio / animation playback refs allocated.
                    (dolist (nm ref-names)
                      (should-not (string-match-p
                                   "media-tr-\\|vid\\|audio\\|anim\\|poster\\|playing"
                                   nm))))
                (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                  (etaf-unmount rt))))))
      (when (file-exists-p tmp-png)
        (delete-file tmp-png)))))

(ert-deftest etaf-media-image-cache-sensitive-headers-crlf-and-clear-cancels ()
  "Sensitive headers use curl stdin `-K -', CR/LF is rejected, and clear cancels."
  (skip-unless (not (eq system-type 'windows-nt)))
  (let* ((root (make-temp-file "etaf-img-sec-" t))
         (cache-dir (expand-file-name "thumbs" root))
         (argv-log (expand-file-name "argv.log" root))
         (stdin-log (expand-file-name "stdin.log" root))
         (fake-curl (expand-file-name "fake-curl.sh" root))
         (src-png (expand-file-name "source.png" root))
         (headers-val nil))
    (unwind-protect
        (progn
          (etaf-media-sdk-test--write-png src-png)
          (with-temp-file fake-curl
            (insert "#!/bin/sh\n"
                    (format "echo \"$@\" >> %s\n" (shell-quote-argument argv-log))
                    "out=\"\"\nlast=\"\"\nuse_k=0\n"
                    "for arg in \"$@\"; do\n"
                    "  if [ \"$prev\" = \"-o\" ]; then out=\"$arg\"; fi\n"
                    "  if [ \"$prev\" = \"-K\" ] && [ \"$arg\" = \"-\" ]; then use_k=1; fi\n"
                    "  prev=\"$arg\"\n"
                    "  last=\"$arg\"\n"
                    "done\n"
                    (format "if [ \"$use_k\" = \"1\" ]; then cat >> %s; fi\n"
                            (shell-quote-argument stdin-log))
                    "case \"$last\" in\n"
                    "  *slow*) sleep 5 ;;\n"
                    "esac\n"
                    (format "cp %s \"$out\"\n" (shell-quote-argument src-png))))
          (set-file-modes fake-curl #o755)
          (let* ((cache (etaf-media-image-cache-create
                         :cache-dir cache-dir
                         :curl-program fake-curl
                         :timeout 5
                         :config-ttl 0
                         :default-ext "png"
                         :headers-fn (lambda () headers-val)))
                 (u-sec "https://cdn.example.org/secret.png")
                 (u-slow "https://cdn.example.org/slow.png")
                 (ready nil))
            ;; 1. CR/LF injection in header value signals error without wedging inflight.
            (setq headers-val '(("X-Test" . "ok\r\nX-Injected: bad")))
            (should-error (etaf-media-image-cache-get cache u-sec) :type 'user-error)
            ;; 2. Sensitive headers go via `-K -' stdin config, never CLI argv.
            (setq headers-val '(("Referer" . "https://example.org")
                                ("Authorization" . "Bearer top-secret-token")
                                ("Cookie" . "session=abc123")))
            (should-not (etaf-media-image-cache-get
                         cache u-sec (lambda (p) (setq ready p))))
            (should (etaf-media-sdk-test--wait (lambda () ready)))
            (let ((argv-txt (with-temp-buffer
                              (insert-file-contents argv-log)
                              (buffer-string)))
                  (stdin-txt (with-temp-buffer
                               (insert-file-contents stdin-log)
                               (buffer-string))))
              (should (string-search "-K -" argv-txt))
              (should (string-search "Referer: https://example.org" argv-txt))
              (should-not (string-search "top-secret-token" argv-txt))
              (should-not (string-search "session=abc123" argv-txt))
              (should (string-search "Authorization: Bearer top-secret-token" stdin-txt))
              (should (string-search "Cookie: session=abc123" stdin-txt)))
            ;; 3. Clearing cache cancels in-flight downloads and removes .part files.
            (should-not (etaf-media-image-cache-get cache u-slow))
            (etaf-media-image-cache-clear cache t)
            (accept-process-output nil 0.05)
            (should-not (directory-files cache-dir nil "\\.part-"))))
      (delete-directory root t))))

(ert-deftest etaf-media-history-independent-memory-stores-and-tx-prune ()
  "Independent `:memory:' stores stay isolated on close and prune atomically."
  (let ((s1 (etaf-media-history-open ":memory:" :namespace "a" :max-entries 2))
        (s2 (etaf-media-history-open ":memory:" :namespace "a" :max-entries 2)))
    (unwind-protect
        (progn
          (etaf-media-history-save-position s1 "v1" 10.0 100.0)
          (etaf-media-history-save-position s1 "v2" 20.0 100.0)
          (etaf-media-history-save-position s1 "v3" 30.0 100.0)
          ;; s1 pruned oldest item "v1", and s2 remains completely independent.
          (should-not (etaf-media-history-get-position s1 "v1"))
          (should (= (length (etaf-media-history-recent s1)) 2))
          (should-not (etaf-media-history-get-position s2 "v2"))
          ;; Closing s1 does not close or break s2.
          (should (etaf-media-history-close s1))
          (etaf-media-history-save-position s2 "k1" 5.0 50.0)
          (should (= (plist-get (etaf-media-history-get-position s2 "k1") :position)
                     5.0)))
      (etaf-media-history-close s1)
      (etaf-media-history-close s2))))

(provide 'etaf-media-sdk-tests)
;;; etaf-media-sdk-tests.el ends here
