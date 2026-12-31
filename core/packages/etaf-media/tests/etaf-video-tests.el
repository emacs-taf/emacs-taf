;;; etaf-video-tests.el --- Native video acceptance -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public scenarios for the `etaf-video' Component and its handle control
;; API.  The producer is the repository's fake ffmpeg fixture, so the suite
;; needs no real decoder, no network and no graphical frame; `image' mode
;; falls back to `ascii' in batch Emacs, and the graphical image path is
;; covered by the GUI workflow.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'etaf)
(require 'etaf-media)
(require 'egfx nil t)

(declare-function egfx-register-native-module "egfx" (init-fn))
(declare-function egfx-available-p "egfx" (&optional backend frame))
(declare-function egfx-capabilities "egfx" (&optional frame))

(defconst etaf-video-tests--fixtures
  (expand-file-name "fixtures"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Fixture directory beside the test source.")

(defconst etaf-video-tests--ffmpeg
  (expand-file-name "fake-ffmpeg.py" etaf-video-tests--fixtures)
  "Executable fixture standing in for ffmpeg.")

(defconst etaf-video-tests--ffprobe
  (expand-file-name "fake-ffprobe.py" etaf-video-tests--fixtures)
  "Executable fixture standing in for ffprobe.")

(defconst etaf-video-tests--ffplay
  (expand-file-name "fake-ffplay.py" etaf-video-tests--fixtures)
  "Executable fixture standing in for ffplay.")

(defconst etaf-video-tests--input
  (expand-file-name "fake-ffmpeg.py" etaf-video-tests--fixtures)
  "An existing file accepted as the video input; the fixture ignores it.")

(defun etaf-video-tests--log ()
  "Return a fresh log path for recorded fixture invocations."
  (make-temp-file "etaf-video-log-"))

(defun etaf-video-tests--runs (log)
  "Return the recorded fixture invocations in LOG as argument lists.
Each fixture writes one JSON array per invocation; ffplay also writes a
`pid=...' line that is skipped here."
  (when (file-exists-p log)
    (let (runs)
      (with-temp-buffer
        (insert-file-contents log)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties
                       (line-beginning-position) (line-end-position))))
            (unless (or (string-empty-p line) (string-prefix-p "pid=" line))
              (push (append (json-parse-string line) nil) runs)))
          (forward-line 1)))
      (nreverse runs))))

(defun etaf-video-tests--argument (arguments flag)
  "Return the value following FLAG in ARGUMENTS, or nil."
  (cadr (member flag arguments)))

(defun etaf-video-tests--wait (predicate &optional seconds)
  "Wait until PREDICATE is non-nil for at most SECONDS.
Return PREDICATE's final value."
  (let ((deadline (+ (float-time) (or seconds 5))))
    (while (and (< (float-time) deadline) (not (funcall predicate)))
      (accept-process-output nil 0.02)
      (sleep-for 0.005))
    (funcall predicate)))

(defmacro etaf-video-tests--with-fixture (log settings &rest body)
  "Run BODY with the fake decoder fixtures and SETTINGS bound.
LOG receives the recorded ffmpeg invocations.  SETTINGS is a list of
ENV=VALUE strings for the fixtures."
  (declare (indent 2))
  `(let ((process-environment
          (append (cons (concat "FAKE_FFMPEG_LOG=" ,log) ,settings)
                  process-environment))
         (etaf-video-engine 'ffmpeg)
         (etaf-video-ffmpeg-program etaf-video-tests--ffmpeg)
         (etaf-video-ffprobe-program etaf-video-tests--ffprobe)
         (etaf-video-ffplay-program etaf-video-tests--ffplay))
     ,@body))

(defun etaf-video-tests--mount (name props)
  "Mount an `etaf-video' with PROPS in buffer NAME and return its handle."
  (let ((handle (make-symbol "etaf-video-test")))
    (etaf-mount
     name
     (lambda ()
       (etaf-node 'etaf-video (append (list :handle handle) props) nil)))
    handle))

(defun etaf-video-tests--cleanup (name)
  "Release any Runtime in buffer NAME and kill the buffer."
  (when-let* ((buffer (get-buffer name)))
    (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
      (ignore-errors (etaf-unmount runtime)))
    (kill-buffer buffer)))

(defun etaf-video-tests--visible (line)
  "Return LINE's active characters without EBox display padding.
EBox pads each row to its owner width with a `space' display character for
background painting; those characters are not video pixels."
  (let ((position 0) (end (length line)) cut)
    (while (< position end)
      (let ((display (get-text-property position 'display line)))
        (when (and (null cut) (consp display) (eq (car display) 'space))
          (setq cut position))
        (setq position (or (next-property-change position line end) end))))
    (substring-no-properties line 0 (or cut end))))

(defun etaf-video-tests--grid (name rows)
  "Return the first ROWS visible canvas lines of buffer NAME."
  (with-current-buffer name
    (let ((lines (split-string (buffer-string) "\n")))
      (mapconcat #'identity
                 (cl-subseq lines 0 (min rows (length lines)))
                 "\n"))))

(defun etaf-video-tests--columns-grid (columns rows)
  "Return the expected fixture grid for the `columns' pattern."
  (let* ((ramp etaf-video-density-ramp)
         (last (1- (length ramp)))
         (span (max 1 (1- columns))))
    (mapconcat
     (lambda (_row)
       (apply #'string
              (cl-loop for x below columns
                       for value = (floor (* x 255) span)
                       for index = (floor (+ (* value last) 127) 255)
                       collect (aref ramp index))))
     (number-sequence 1 rows) "\n")))

(defun etaf-video-tests--state (handle)
  "Return HANDLE's detached video state."
  (etaf-video-state handle))

(defun etaf-video-tests--presented (handle)
  "Return HANDLE's presented frame count."
  (plist-get (etaf-video-tests--state handle) :presented))

(defun etaf-video-tests--ffplay-pid (log)
  "Return the last recorded ffplay process id in LOG, or nil."
  (when (file-exists-p log)
    (with-temp-buffer
      (insert-file-contents log)
      (goto-char (point-max))
      (when (re-search-backward "^pid=\\([0-9]+\\)$" nil t)
        (string-to-number (match-string 1))))))

(defun etaf-video-tests--ffplay-arguments (log)
  "Return the last recorded ffplay argument list in LOG, or nil."
  (car (last (cl-remove-if-not (lambda (arguments) (member "-nodisp" arguments))
                               (etaf-video-tests--runs log)))))

(ert-deftest etaf-video-tests-renders-ascii-ramp-frames ()
  "Every canvas pixel is the ramp character of its grayscale byte.
The producer receives the documented gray scale and read rate, and the
displayed canvas matches the fixture's column pattern."
  (let ((name " *etaf-video-ascii*")
        (log (etaf-video-tests--log))
        (columns 16)
        (rows 4))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=40" "FAKE_FFMPEG_INTERVAL=0.01")
          (let ((handle (etaf-video-tests--mount
                         name (list :src etaf-video-tests--input :mode 'ascii
                                    :columns columns :rows rows :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (should (equal (etaf-video-tests--columns-grid columns rows)
                           (etaf-video-tests--grid name rows)))
            (let ((arguments (car (last (etaf-video-tests--runs log)))))
              (should (equal "gray" (etaf-video-tests--argument arguments "-pix_fmt")))
              (should (member (format "scale=%d:%d:flags=area" columns rows)
                              arguments))
              (should (equal "1" (etaf-video-tests--argument arguments "-readrate"))))
            (etaf-video-pause handle)
            (should-not (plist-get (etaf-video-tests--state handle) :playing))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-renders-color-half-blocks ()
  "Color mode publishes one half-block cell per two full-color pixels.
The fixture's even scanline becomes the cell foreground and its odd scanline
the background, and the producer receives RGB24 pixels at double height."
  (let ((name " *etaf-video-color*")
        (log (etaf-video-tests--log))
        (columns 8)
        (rows 3))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=40" "FAKE_FFMPEG_INTERVAL=0.01")
          (let ((handle (etaf-video-tests--mount
                         name (list :src etaf-video-tests--input :mode 'color
                                    :columns columns :rows rows :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (with-current-buffer name
              (let ((text (buffer-string)))
                (should (= (* columns rows) (cl-count ?▀ text)))
                (should (member '(:foreground "#000000" :background "#ff0000")
                                (get-text-property 0 'face text)))))
            (let ((arguments (car (last (etaf-video-tests--runs log)))))
              (should (equal "rgb24" (etaf-video-tests--argument arguments "-pix_fmt")))
              (should (member (format "scale=%d:%d:flags=area" columns (* 2 rows))
                              arguments)))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-image-canvas-uses-one-line-per-row ()
  "An image canvas publishes one display cell per character row.
A frame image is many character rows tall while a buffer line holds one row,
so publishing it whole would push every line below the canvas past the
window edge.  The canvas must occupy exactly the rows it declares, which is
what lets a caller place chrome under it."
  (skip-unless (and (fboundp 'font-info) (fboundp 'image-size)))
  (let ((name " *etaf-video-image-rows*")
        (log (etaf-video-tests--log))
        (columns 16)
        (rows 4))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=40" "FAKE_FFMPEG_INTERVAL=0.01")
          (cl-letf (((symbol-function 'display-graphic-p)
                     (lambda (&optional _frame) t))
                    ((symbol-function 'image-type-available-p)
                     (lambda (_type) nil)))
            (let ((handle (etaf-video-tests--mount
                           name (list :src etaf-video-tests--input :mode 'image
                                      :columns columns :rows rows :autoplay t))))
              (should (etaf-video-tests--wait
                       (lambda () (>= (etaf-video-tests--presented handle) 1))))
              (should (eq 'image (plist-get (etaf-video-tests--state handle) :mode)))
              (with-current-buffer name
                (let ((text (buffer-string))
                      (position 0)
                      sliced)
                  (while (< position (length text))
                    (let ((display (get-text-property position 'display text)))
                      (when (and (consp display)
                                 (eq (car-safe (car display)) 'slice))
                        (setq sliced (1+ (or sliced 0)))))
                    (setq position (or (next-property-change position text)
                                       (length text))))
                  (should (= rows sliced)))
                (should (= rows (line-number-at-pos (point-max))))))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-live-control-sources-survive-resize ()
  "Reactive sound, volume and speed control playback without losing state."
  (let ((name " *etaf-video-controlled*") (log (etaf-video-tests--log))
        (volume (etaf-ref 70)) (audio (etaf-ref nil)) (speed (etaf-ref 1))
        (columns (etaf-ref 16)) (handle (make-symbol "controlled-video")))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.01")
          (etaf-mount name
            (etaf-view
             (etaf-video :src etaf-video-tests--input :handle handle :mode 'ascii
                         :columns (etaf-value columns) :rows 4 :display-fps 24
                         :volume volume :audio audio :speed speed)))
          (should (etaf-video-tests--wait
                   (lambda () (> (plist-get (etaf-video-state handle) :presented) 0))))
          (etaf-batch
            (etaf-set-value volume 35)
            (etaf-set-value audio t)
            (etaf-set-value speed 1.5))
          (should (= 1.5 (plist-get (etaf-video-state handle) :speed)))
          (should (= 24 (plist-get (etaf-video-state handle) :display-fps)))
          (should (plist-get (etaf-video-state handle) :playing))
          (etaf-set-value columns 18)
          (should (= 18 (plist-get (etaf-video-state handle) :width)))
          (should (= 1.5 (plist-get (etaf-video-state handle) :speed)))
          (etaf-video-pause handle)
          (should-not (plist-get (etaf-video-state handle) :playing))
          (etaf-set-value volume 60)
          (etaf-set-value audio nil)
          (etaf-video-play handle)
          (should (plist-get (etaf-video-state handle) :playing)))
      (etaf-video-tests--cleanup name)
      (delete-file log))))

(ert-deftest etaf-video-tests-image-mode-falls-back-on-terminal ()
  "`image' mode renders ASCII when the buffer is not in a graphical frame.
The session reports the effective mode and decodes grayscale instead of
JPEG, so a layout built for a graphical frame still works in a terminal."
  (let ((name " *etaf-video-fallback*")
        (log (etaf-video-tests--log))
        (columns 8)
        (rows 2))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=40" "FAKE_FFMPEG_INTERVAL=0.01")
          (let ((handle (etaf-video-tests--mount
                         name (list :src etaf-video-tests--input :mode 'image
                                    :columns columns :rows rows :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (should (eq 'ascii (plist-get (etaf-video-tests--state handle) :mode)))
            (should (eq 'gray (plist-get (etaf-video-tests--state handle) :format)))
            (should (equal (etaf-video-tests--columns-grid columns rows)
                           (etaf-video-tests--grid name rows)))
            (should (equal "gray"
                           (etaf-video-tests--argument
                            (car (last (etaf-video-tests--runs log))) "-pix_fmt")))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-controls-pause-step-seek-speed ()
  "Pause, step, seek and speed keep the reported state honest.
A paused position freezes, a step presents exactly one more frame, a paused
seek presents the frame at its target, and the next producer starts with the
documented seek, rate and read-rate arguments."
  (let ((name " *etaf-video-controls*")
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.01")
          (let ((handle (etaf-video-tests--mount
                         name (list :src etaf-video-tests--input :mode 'ascii
                                    :columns 16 :rows 4 :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (etaf-video-pause handle)
            (let ((paused (plist-get (etaf-video-tests--state handle) :position))
                  (presented (etaf-video-tests--presented handle)))
              (etaf-video-tests--wait (lambda () nil) 0.15)
              (should (= paused (plist-get (etaf-video-tests--state handle) :position)))
              (etaf-video-step handle)
              (should (etaf-video-tests--wait
                       (lambda () (> (etaf-video-tests--presented handle) presented))))
              (should-not (plist-get (etaf-video-tests--state handle) :playing))
              ;; A step closes its producer deliberately; that is not the end.
              (should-not (plist-get (etaf-video-tests--state handle) :ended)))
            (let ((presented (etaf-video-tests--presented handle)))
              (etaf-video-seek handle 1.0)
              (should (= 1.0 (plist-get (etaf-video-tests--state handle) :position)))
              ;; A paused seek shows the frame at its new position.
              (should (etaf-video-tests--wait
                       (lambda () (> (etaf-video-tests--presented handle) presented))))
              (should (equal "1.0" (etaf-video-tests--argument
                                    (car (last (etaf-video-tests--runs log))) "-ss")))
              (should-not (plist-get (etaf-video-tests--state handle) :playing)))
            (etaf-video-seek handle 1.0)
            (etaf-video-toggle-playback handle)
            (should (plist-get (etaf-video-tests--state handle) :playing))
            (should (etaf-video-tests--wait
                     (lambda ()
                       (equal "1.0"
                              (etaf-video-tests--argument
                               (car (last (etaf-video-tests--runs log))) "-ss")))
                     3))
            (etaf-video-set-speed handle 2)
            (should (= 2 (plist-get (etaf-video-tests--state handle) :speed)))
            (should (etaf-video-tests--wait
                     (lambda ()
                       (equal "2"
                              (etaf-video-tests--argument
                               (car (last (etaf-video-tests--runs log))) "-readrate")))
                     3))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-finishes-and-restarts ()
  "A producer that runs out of frames ends the video and keeps its picture.
Toggling playback afterwards restarts from the beginning."
  (let ((name " *etaf-video-ended*")
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=2" "FAKE_FFMPEG_INTERVAL=0.01")
          (let ((handle (etaf-video-tests--mount
                         name (list :src etaf-video-tests--input :mode 'ascii
                                    :columns 8 :rows 2 :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (plist-get (etaf-video-tests--state handle) :ended))))
            (should-not (plist-get (etaf-video-tests--state handle) :playing))
            (should (equal (etaf-video-tests--columns-grid 8 2)
                           (etaf-video-tests--grid name 2)))
            (etaf-video-toggle-playback handle)
            (should (plist-get (etaf-video-tests--state handle) :playing))
            (should-not (plist-get (etaf-video-tests--state handle) :ended))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-audio-sidecar-follows-playback ()
  "Audio playback runs one ffplay sidecar while playing and releases it.
A source that reports an audio stream starts the sidecar with the documented
arguments; pausing terminates it."
  (let ((name " *etaf-video-audio*")
        (log (etaf-video-tests--log))
        (audio-log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list "FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.01"
                      "FAKE_FFPROBE_AUDIO=1"
                      (concat "FAKE_FFPLAY_LOG=" audio-log))
          (let ((handle (etaf-video-tests--mount
                         name (list :src etaf-video-tests--input :mode 'ascii
                                    :columns 8 :rows 2 :autoplay t :audio t))))
            (should (etaf-video-tests--wait
                     (lambda () (etaf-video-tests--ffplay-pid audio-log))
                     5))
            (let ((arguments (etaf-video-tests--ffplay-arguments audio-log)))
              (should (member "-nodisp" arguments))
              (should (member "-autoexit" arguments))
              (should (equal "100" (etaf-video-tests--argument arguments "-volume"))))
            (let ((pid (etaf-video-tests--ffplay-pid audio-log)))
              (etaf-video-pause handle)
              (should (etaf-video-tests--wait
                       (lambda () (null (process-attributes pid))) 5)))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log))
      (ignore-errors (delete-file audio-log)))))

(ert-deftest etaf-video-tests-streams-http-url ()
  "An HTTP(S) source reaches ffmpeg as a reconnecting stream.
A paused video still presents its first frame, and a non-HTTP scheme is
rejected before any process starts."
  (let ((name " *etaf-video-url*")
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=40" "FAKE_FFMPEG_INTERVAL=0.01")
          (let ((handle (etaf-video-tests--mount
                         name (list :src "http://example.test/stream.mp4"
                                    :mode 'ascii :columns 8 :rows 2
                                    :autoplay nil))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (should-not (plist-get (etaf-video-tests--state handle) :playing))
            (let ((arguments (car (last (etaf-video-tests--runs log)))))
              (should (equal "1" (etaf-video-tests--argument arguments "-reconnect")))
              (should (equal "1"
                             (etaf-video-tests--argument arguments "-reconnect_streamed")))
              (should (equal "5"
                             (etaf-video-tests--argument arguments "-reconnect_delay_max")))
              (should (member "http://example.test/stream.mp4" arguments)))
            (should-error (etaf-video-tests--mount
                           " *etaf-video-bad-url*"
                           (list :src "ftp://example.test/stream.mp4"
                                 :mode 'ascii :autoplay nil))
                          :type 'user-error)))
      (etaf-video-tests--cleanup name)
      (etaf-video-tests--cleanup " *etaf-video-bad-url*")
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-normalizes-separate-audio-stream ()
  "A split audio stream and network options survive source normalization.
The video URL is probed with the headers and proxy, the audio URL becomes
`:audio-target', and a present audio URL implies audio even though ffprobe
reports no audio stream."
  (let ((probe-log (etaf-video-tests--log))
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list (concat "FAKE_FFPROBE_LOG=" probe-log)
                      "FAKE_FFPROBE_DURATION=12.5")
          (let ((info (etaf-video-source-info
                       (list :url "https://media.test/video.m4s"
                             :audio-url "https://media.test/audio.m4s"
                             :headers "User-Agent: EtAfTest/1.0\r\nAccept-Language: zh-CN"
                             :proxy "http://127.0.0.1:7890"))))
            (should (equal "https://media.test/video.m4s" (plist-get info :url)))
            (should (equal "https://media.test/audio.m4s"
                           (plist-get info :audio-url)))
            (should (equal "https://media.test/audio.m4s"
                           (plist-get info :audio-target)))
            (should (equal "https://media.test/video.m4s" (plist-get info :target)))
            (should (equal "http://127.0.0.1:7890" (plist-get info :proxy)))
            (should (plist-get info :audio))
            (should (= 12.5 (plist-get info :duration)))
            (should-not (etaf-video-tests--runs log))
            (let ((runs (etaf-video-tests--runs probe-log)))
              (should (= 1 (length runs)))
              (dolist (arguments runs)
                (should (member "https://media.test/video.m4s" arguments))
                (should-not (member "https://media.test/audio.m4s" arguments))
                (should (equal "EtAfTest/1.0"
                               (etaf-video-tests--argument arguments "-user_agent")))
                (should (equal "Accept-Language: zh-CN\r\n"
                               (etaf-video-tests--argument arguments "-headers")))
                (should (equal "http://127.0.0.1:7890"
                               (etaf-video-tests--argument arguments "-http_proxy")))))
            ;; A hash table is accepted the way JSON objects usually arrive.
            (let ((headers (make-hash-table :test #'equal)))
              (puthash "User-Agent" "Hash/1.0" headers)
              (let ((normalized (etaf-video-source-info
                                 (list :kind 'url
                                       :url "https://media.test/video.m4s"
                                       :audio-url "https://media.test/audio.m4s"
                                       :headers headers :audio t))))
                (should (plist-get normalized :audio))
                (should (equal "https://media.test/audio.m4s"
                               (plist-get normalized :audio-target)))))))
      (ignore-errors (delete-file probe-log))
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-streams-separate-audio-with-network-options ()
  "A split HTTP(S) source feeds video to ffmpeg and audio to ffplay.
Both decoders receive the same User-Agent, extra headers and proxy, the
producer never opens the audio URL, and the sidecar follows playback."
  (let ((name " *etaf-video-split-stream*")
        (log (etaf-video-tests--log))
        (audio-log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list "FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.01"
                      (concat "FAKE_FFPLAY_LOG=" audio-log))
          (let ((handle (etaf-video-tests--mount
                         name (list :src (list :kind 'url
                                               :url "https://stream.test/video.m4s"
                                               :audio-url "https://stream.test/audio.m4s"
                                               :headers '(("User-Agent" . "EtAfTest/1.0")
                                                          ("Referer" . "https://example.test/"))
                                               :proxy "http://127.0.0.1:7890"
                                               :audio t :width 640 :height 360
                                               :fps 30 :duration 60)
                                    :audio t
                                    :mode 'ascii :columns 8 :rows 2 :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (etaf-video-tests--ffplay-pid audio-log)) 5))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (let ((arguments (car (last (etaf-video-tests--runs log)))))
              (should (member "https://stream.test/video.m4s" arguments))
              (should-not (member "https://stream.test/audio.m4s" arguments))
              (should (equal "EtAfTest/1.0"
                             (etaf-video-tests--argument arguments "-user_agent")))
              (should (equal "Referer: https://example.test/\r\n"
                             (etaf-video-tests--argument arguments "-headers")))
              (should (equal "http://127.0.0.1:7890"
                             (etaf-video-tests--argument arguments "-http_proxy"))))
            (let ((arguments (etaf-video-tests--ffplay-arguments audio-log)))
              (should (equal "https://stream.test/audio.m4s"
                             (car (last arguments))))
              (should (equal "EtAfTest/1.0"
                             (etaf-video-tests--argument arguments "-user_agent")))
              (should (equal "Referer: https://example.test/\r\n"
                             (etaf-video-tests--argument arguments "-headers")))
              (should (equal "http://127.0.0.1:7890"
                             (etaf-video-tests--argument arguments "-http_proxy")))
              (should (equal "1"
                             (etaf-video-tests--argument arguments "-reconnect"))))
            (etaf-video-pause handle)))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log))
      (ignore-errors (delete-file audio-log)))))

(ert-deftest etaf-video-tests-restarts-on-input-change ()
  "Changing the canvas size restarts the producer at the same position.
The Component republishes the new canvas first and then rebuilds its session
with the documented scale, keeping paused playback paused."
  (let ((name " *etaf-video-resize*")
        (log (etaf-video-tests--log))
        (columns (etaf-ref 16))
        (rows (etaf-ref 4))
        (handle (make-symbol "etaf-video-resize-test")))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.01")
          (etaf-mount
           name
           (lambda ()
             (etaf-node 'etaf-video
                        (list :handle handle :src etaf-video-tests--input
                              :mode 'ascii
                              :columns (etaf-value columns)
                              :rows (etaf-value rows)
                              :autoplay t)
                        nil)))
          (should (etaf-video-tests--wait
                   (lambda () (>= (etaf-video-tests--presented handle) 1))))
          (etaf-video-pause handle)
          (let ((position (plist-get (etaf-video-tests--state handle) :position)))
            (etaf-set-value columns 32)
            (etaf-set-value rows 8)
            (should (etaf-video-tests--wait
                     (lambda ()
                       (cl-some (lambda (arguments)
                                  (member "scale=32:8:flags=area" arguments))
                                (etaf-video-tests--runs log)))
                     5))
            (let ((arguments (car (last (etaf-video-tests--runs log)))))
              (should (equal (number-to-string position)
                             (etaf-video-tests--argument arguments "-ss"))))
            (should (= 32 (plist-get (etaf-video-tests--state handle) :width)))
            (should (= 8 (plist-get (etaf-video-tests--state handle) :height)))
            (should-not (plist-get (etaf-video-tests--state handle) :playing))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-ended-video-redraws-at-new-size ()
  "Resizing an ended video presents its last frame at the new canvas size.
The rebuilt producer starts one source frame before the end, so the canvas
never keeps a picture of the old size."
  (let ((name " *etaf-video-ended-resize*")
        (log (etaf-video-tests--log))
        (columns (etaf-ref 8))
        (handle (make-symbol "etaf-video-ended-resize-test")))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=2" "FAKE_FFMPEG_INTERVAL=0.01")
          (etaf-mount
           name
           (lambda ()
             (etaf-node 'etaf-video
                        (list :handle handle :src etaf-video-tests--input
                              :mode 'ascii :columns (etaf-value columns) :rows 2
                              :autoplay t)
                        nil)))
          (should (etaf-video-tests--wait
                   (lambda () (plist-get (etaf-video-tests--state handle) :ended))))
          (etaf-set-value columns 12)
          (should (etaf-video-tests--wait
                   (lambda () (equal (etaf-video-tests--columns-grid 12 2)
                                     (etaf-video-tests--grid name 2)))))
          (should (equal "1.96" (etaf-video-tests--argument
                                 (car (last (etaf-video-tests--runs log))) "-ss")))
          (should-not (plist-get (etaf-video-tests--state handle) :playing)))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-unmount-releases-runtime-and-handle ()
  "Unmounting stops the producer, audio and the handle registration.
State queries for the released handle signal an error instead of addressing
a stale session."
  (let ((name " *etaf-video-unmount*")
        (log (etaf-video-tests--log))
        (handle nil))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.01")
          (setq handle (etaf-video-tests--mount
                        name (list :src etaf-video-tests--input :mode 'ascii
                                   :columns 8 :rows 2 :autoplay t)))
          (should (etaf-video-tests--wait
                   (lambda () (>= (etaf-video-tests--presented handle) 1))))
          (with-current-buffer name
            (etaf-unmount (etaf-runtime-for-buffer (current-buffer))))
          (should-error (etaf-video-state handle) :type 'user-error)
          (should (etaf-video-tests--wait
                   (lambda ()
                     (null (cl-remove-if-not
                            (lambda (process)
                              (string-prefix-p "etaf-video"
                                               (process-name process)))
                            (process-list))))
                   5)))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-expands-local-file-names ()
  "A local source reaches ffprobe as an absolute file name.
`read-file-name' returns names unexpanded, so a `~' name or one relative to
`default-directory' is resolved before the decoder sees it."
  (let ((probe-log (etaf-video-tests--log))
        (log (etaf-video-tests--log))
        (absolute etaf-video-tests--input)
        (directory (file-name-directory etaf-video-tests--input)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list "FAKE_FFPROBE_DURATION=3.0"
                      (concat "FAKE_FFPROBE_LOG=" probe-log))
          (let ((default-directory directory))
            (let ((info (etaf-video-source-info
                         (file-relative-name absolute directory))))
              (should (equal absolute (plist-get info :file)))
              (should (equal absolute (plist-get info :target)))
              (should (= 3.0 (plist-get info :duration)))))
          (let ((info (etaf-video-source-info (abbreviate-file-name absolute))))
            (should (equal absolute (plist-get info :file)))
            (should (equal absolute (plist-get info :target))))
          (let ((runs (etaf-video-tests--runs probe-log)))
            (should (= 2 (length runs)))
            (dolist (arguments runs)
              (should (member absolute arguments)))))
      (ignore-errors (delete-file log))
      (ignore-errors (delete-file probe-log)))))

(ert-deftest etaf-video-tests-normalized-source-skips-second-probe ()
  "A metadata plist from `etaf-video-source-info' mounts without probing.
The normalized result stays authoritative, so an application that probes
once can resize or restart its video without repeating the metadata call."
  (let ((name " *etaf-video-normalized*")
        (probe-log (etaf-video-tests--log))
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list "FAKE_FFMPEG_FRAMES=40" "FAKE_FFMPEG_INTERVAL=0.01"
                      "FAKE_FFPROBE_DURATION=7.5"
                      (concat "FAKE_FFPROBE_LOG=" probe-log))
          (let* ((info (etaf-video-source-info etaf-video-tests--input))
                 (probes (length (etaf-video-tests--runs probe-log)))
                 (handle (etaf-video-tests--mount
                          name (list :src info :mode 'ascii
                                     :columns 8 :rows 2 :autoplay t))))
            (should (= 7.5 (plist-get info :duration)))
            (should (equal 640 (plist-get info :width)))
            (should (= probes (length (etaf-video-tests--runs probe-log))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (should (= 7.5 (plist-get (etaf-video-tests--state handle) :duration)))
            (should (= probes (length (etaf-video-tests--runs probe-log))))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log))
      (ignore-errors (delete-file probe-log)))))

(ert-deftest etaf-video-tests-embeds-in-a-layout-and-drives-by-interaction ()
  "A video sits in a layout as one box and drives from its own gestures.
The canvas keeps its fixed cell size next to ordinary siblings, and the
consumer's `:on-press' turns a click into a handle control."
  (let ((name " *etaf-video-embed*")
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.02"
                  "FAKE_FFPROBE_DURATION=4.0" "FAKE_FFPROBE_FPS=50/1")
          (etaf-mount
           name
           (etaf-view
            (column
             (text "desk")
             (etaf-video :src etaf-video-tests--input :mode 'ascii
                         :columns 12 :rows 3 :autoplay nil
                         :handle 'embedded :ref 'embedded-video
                         :on-press (lambda () (etaf-video-toggle-playback 'embedded)))
             (text "footer"))))
          (should (etaf-video-tests--wait
                   (lambda () (>= (plist-get (etaf-video-state 'embedded) :presented) 1))))
          (should-not (plist-get (etaf-video-state 'embedded) :playing))
          (with-current-buffer name
            (should (string-match-p "desk" (buffer-string)))
            (should (string-match-p "footer" (buffer-string))))
          (etaf-dispatch-event (etaf-runtime-for-buffer name) 'embedded-video 'press)
          (should (plist-get (etaf-video-state 'embedded) :playing))
          (etaf-video-pause 'embedded))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-rejects-invalid-inputs ()
  "Invalid props and unknown handles are reported before publication.
A Component call error names the offending property and no video is left
behind."
  (let ((name " *etaf-video-invalid*"))
    (unwind-protect
        (progn
          (should-error
           (etaf-mount name (lambda ()
                              (etaf-node 'etaf-video (list :mode 'bogus) nil)))
           :type 'etaf-component-call-error)
          (should-error
           (etaf-mount name (lambda ()
                              (etaf-node 'etaf-video (list :columns 0) nil)))
           :type 'etaf-component-call-error)
          (should-error (etaf-video-state (make-symbol "etaf-video-missing"))
                        :type 'user-error)
          (should-error
           (etaf-video-source-info
            (list :url "https://media.test/video.m4s"
                  :audio-url "ftp://media.test/audio.m4s"))
           :type 'user-error)
          (should-error
           (etaf-video-source-info
            (list :url "https://media.test/video.m4s"
                  :proxy "socks5://127.0.0.1:1080"))
           :type 'user-error)
          (should-error
           (etaf-video-source-info
            (list :url "https://media.test/video.m4s"
                  :headers '(("X-Test" . "line\nbreak"))))
           :type 'user-error))
      (etaf-video-tests--cleanup name))))

(ert-deftest etaf-video-tests-seek-and-speed-stop-playing-audio ()
  "Seeking or changing speed while playing stops the active ffplay sidecar immediately."
  (let ((name " *etaf-video-seek-audio*")
        (log (etaf-video-tests--log))
        (audio-log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list "FAKE_FFMPEG_FRAMES=200" "FAKE_FFMPEG_INTERVAL=0.02"
                      "FAKE_FFPROBE_AUDIO=1"
                      (concat "FAKE_FFPLAY_LOG=" audio-log))
          (let ((handle (etaf-video-tests--mount
                         name (list :src etaf-video-tests--input :mode 'ascii
                                    :columns 8 :rows 2 :autoplay t :audio t))))
            (should (etaf-video-tests--wait
                     (lambda () (etaf-video-tests--ffplay-pid audio-log)) 5))
            (let ((pid1 (etaf-video-tests--ffplay-pid audio-log)))
              (etaf-video-seek handle 2.0)
              (should (etaf-video-tests--wait
                       (lambda () (null (process-attributes pid1))) 5))
              (should (etaf-video-tests--wait
                       (lambda ()
                         (let ((p2 (etaf-video-tests--ffplay-pid audio-log)))
                           (and p2 (/= p2 pid1))))
                       5)))
            (let ((pid2 (etaf-video-tests--ffplay-pid audio-log)))
              (etaf-video-set-speed handle 1.5)
              (should (etaf-video-tests--wait
                       (lambda () (null (process-attributes pid2))) 5))
              (should (etaf-video-tests--wait
                       (lambda ()
                         (let ((args (etaf-video-tests--ffplay-arguments audio-log)))
                           (member "atempo=1.5" args)))
                       5)))
            (etaf-video-pause handle)))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log))
      (ignore-errors (delete-file audio-log)))))

(ert-deftest etaf-video-tests-normalized-source-honors-start-offset ()
  "A pre-normalized source with `:start' mounts at that offset with zero ffprobe calls."
  (let ((name " *etaf-video-start-offset*")
        (probe-log (etaf-video-tests--log))
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list "FAKE_FFMPEG_FRAMES=40" "FAKE_FFMPEG_INTERVAL=0.01"
                      (concat "FAKE_FFPROBE_LOG=" probe-log))
          (let* ((src (list :kind 'url
                            :url "https://stream.test/video.m4s"
                            :width 640 :height 360 :fps 30 :duration 120
                            :audio t :start 42.5))
                 (handle (etaf-video-tests--mount
                          name (list :src src :mode 'ascii
                                     :columns 8 :rows 2 :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (should-not (etaf-video-tests--runs probe-log))
            (let ((first-run (car (etaf-video-tests--runs log))))
              (should (equal "42.5" (etaf-video-tests--argument first-run "-ss"))))
            (should (>= (plist-get (etaf-video-tests--state handle) :position) 42.5))
            (etaf-video-pause handle)))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log))
      (ignore-errors (delete-file probe-log)))))

(ert-deftest etaf-video-tests-engine-controls-and-mpv-backend ()
  "Public engine controls degrade cleanly on ffmpeg and drive libmpv when available."
  (let ((name " *etaf-video-engine-ctl*")
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=20" "FAKE_FFMPEG_INTERVAL=0.01")
          (let* ((etaf-video-engine 'ffmpeg)
                 (handle (etaf-video-tests--mount
                          name '(:src nil :mode ascii :columns 8 :rows 2 :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1))))
            (should (eq 'ffmpeg (plist-get (etaf-video-state handle) :engine)))
            (should-not (etaf-video-set-property handle "brightness" 10))
            (should-not (etaf-video-get-property handle "brightness" 'int))
            (should-not (etaf-video-command handle "frame-step"))
            (should (etaf-video-step-back handle))))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log))))
  (when (and (etaf-video-mpv-available-p) (executable-find "ffmpeg"))
    (let* ((name " *etaf-video-mpv-real*")
           (clip (make-temp-file "etaf-mpv-test-" nil ".mp4")))
      (unwind-protect
          (when (zerop (call-process "ffmpeg" nil nil nil
                                     "-y" "-loglevel" "error"
                                     "-f" "lavfi" "-i" "testsrc2=size=160x90:rate=15:duration=2"
                                     "-c:v" "libx264" "-pix_fmt" "yuv420p" clip))
            (let* ((etaf-video-engine 'mpv)
                   (handle (etaf-video-tests--mount
                            name (list :src clip :mode 'ascii
                                       :columns 16 :rows 6 :audio nil :autoplay t))))
              (should (etaf-video-tests--wait
                       (lambda () (>= (etaf-video-tests--presented handle) 1)) 5))
              (should (eq 'mpv (plist-get (etaf-video-state handle) :engine)))
              (should (etaf-video-set-property handle "video-rotate" 90))
              (should (eql 90 (etaf-video-get-property handle "video-rotate" 'int)))
              (should (etaf-video-set-property handle "brightness" 15))
              (should (eql 15 (etaf-video-get-property handle "brightness" 'int)))
              (should (etaf-video-step-back handle))
              (should-not (plist-get (etaf-video-state handle) :playing))))
        (etaf-video-tests--cleanup name)
        (ignore-errors (delete-file clip))))))

(ert-deftest etaf-video-tests-master-clock-holds-video-until-audio-ready ()
  "Video presents Frame 0 and holds until ffplay's live audio clock starts.
Once numeric `-stats' samples arrive, playback unlocks and reports the audio
clock's media position instead of drifting ahead during ffplay cold start."
  (let ((name " *etaf-video-av-sync*")
        (log (etaf-video-tests--log))
        (audio-log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log (list "FAKE_FFMPEG_FRAMES=80" "FAKE_FFMPEG_INTERVAL=0.01"
                      "FAKE_FFPROBE_AUDIO=1" "FAKE_FFPROBE_DURATION=60"
                      "FAKE_FFPLAY_STATS=1" "FAKE_FFPLAY_NAN_MS=250"
                      "FAKE_FFPLAY_START=10.0"
                      (concat "FAKE_FFPLAY_LOG=" audio-log))
          (let* ((etaf-video-engine 'ffmpeg)
                 (src (list :kind 'url
                            :url "https://stream.test/video.m4s"
                            :audio-url "https://stream.test/audio.m4s"
                            :width 640 :height 360 :fps 30 :duration 60
                            :audio t :start 10.0))
                 (handle (etaf-video-tests--mount
                          name (list :src src :mode 'ascii :audio t
                                     :columns 8 :rows 2 :autoplay t))))
            ;; Frame 0 preview renders promptly while ffplay is still reporting nan.
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented handle) 1)) 3))
            ;; Hold on Frame 0 during the nan window: position stays pinned at 10.0
            ;; and video does not run ahead of audio.
            (etaf-video-tests--wait (lambda () nil) 0.12)
            (should (= 1 (etaf-video-tests--presented handle)))
            (should (< (abs (- (plist-get (etaf-video-tests--state handle) :position) 10.0)) 0.05))
            ;; Once ffplay's live numeric clock starts (~250 ms), video unlocks and
            ;; advances smoothly in lockstep with the audio clock.
            (should (etaf-video-tests--wait
                     (lambda ()
                       (and (>= (etaf-video-tests--presented handle) 5)
                            (>= (plist-get (etaf-video-tests--state handle) :position) 10.15)))
                     3))
            (etaf-video-pause handle)))
      (etaf-video-tests--cleanup name)
      (ignore-errors (delete-file log))
      (ignore-errors (delete-file audio-log)))))

(ert-deftest etaf-video-tests-mpv-loads-split-audio-url-and-headers ()
  "libmpv loads split HTTP `:audio-url' without splitting on `:' or `,'."
  (when (and (etaf-video-mpv-available-p)
             (executable-find "ffmpeg")
             (executable-find "python3"))
    (let* ((name " *etaf-video-mpv-split-audio*")
           (dir (make-temp-file "etaf-mpv-split-" t))
           (video-file (expand-file-name "video.mp4" dir))
           (audio-file (expand-file-name "audio.m4a" dir))
           (req-log (expand-file-name "requests.jsonl" dir))
           (srv-script (expand-file-name "server.py" dir))
           (srv-buf (generate-new-buffer " *etaf-mpv-split-srv*"))
           (srv-proc nil))
      (unwind-protect
          (when (and (zerop (call-process "ffmpeg" nil nil nil
                                          "-y" "-loglevel" "error"
                                          "-f" "lavfi"
                                          "-i" "testsrc2=size=160x90:rate=15:duration=2"
                                          "-an" "-c:v" "libx264"
                                          "-pix_fmt" "yuv420p" video-file))
                     (zerop (call-process "ffmpeg" nil nil nil
                                          "-y" "-loglevel" "error"
                                          "-f" "lavfi"
                                          "-i" "sine=frequency=440:duration=2"
                                          "-vn" "-c:a" "aac" audio-file)))
            (with-temp-file srv-script
              (insert
               "import functools, http.server, json, sys\n"
               "root, log_path = sys.argv[1], sys.argv[2]\n"
               "class H(http.server.SimpleHTTPRequestHandler):\n"
               "    def log_message(self, *a): pass\n"
               "    def do_GET(self):\n"
               "        with open(log_path, 'a', encoding='utf-8') as f:\n"
               "            f.write(json.dumps({'path': self.path,\n"
               "                'referer': self.headers.get('Referer'),\n"
               "                'ua': self.headers.get('User-Agent')}) + '\\n')\n"
               "        super().do_GET()\n"
               "srv = http.server.ThreadingHTTPServer(\n"
               "    ('127.0.0.1', 0), functools.partial(H, directory=root))\n"
               "print(f'PORT={srv.server_address[1]}', flush=True)\n"
               "srv.serve_forever()\n"))
            (setq srv-proc (make-process
                            :name "etaf-mpv-split-srv"
                            :command (list (executable-find "python3")
                                           "-u" srv-script dir req-log)
                            :buffer srv-buf :noquery t))
            (let ((port nil))
              (should (etaf-video-tests--wait
                       (lambda ()
                         (with-current-buffer srv-buf
                           (goto-char (point-min))
                           (when (re-search-forward "^PORT=\\([0-9]+\\)$" nil t)
                             (setq port (string-to-number (match-string 1))))))
                       5))
              (let* ((video-url (format "http://127.0.0.1:%d/video.mp4" port))
                     (audio-url (format "http://127.0.0.1:%d/audio.m4a" port))
                     (referer "https://media.test/watch?a=1,2")
                     (ua "etaf-split-test/1.0")
                     (src (list :kind 'url
                                :url video-url
                                :audio-url audio-url
                                :headers (list (cons "Referer" referer)
                                               (cons "User-Agent" ua))
                                :width 160 :height 90 :fps 15 :duration 2.0
                                :audio t))
                     (etaf-video-engine 'mpv)
                     (handle (etaf-video-tests--mount
                              name (list :src src :mode 'ascii
                                         :columns 16 :rows 6
                                         :audio nil :autoplay t))))
                (should (etaf-video-tests--wait
                         (lambda ()
                           (and (>= (etaf-video-tests--presented handle) 1)
                                (eql 2 (etaf-video-get-property
                                        handle "track-list/count" 'int))))
                         8))
                (should (eq 'mpv (plist-get (etaf-video-state handle) :engine)))
                (should (equal (list audio-url)
                               (etaf-video-get-property handle "audio-files" 'node)))
                (let ((types (list (etaf-video-get-property
                                    handle "track-list/0/type" 'string)
                                   (etaf-video-get-property
                                    handle "track-list/1/type" 'string))))
                  (should (member "video" types))
                  (should (member "audio" types)))
                (should-not (equal "no" (etaf-video-get-property handle "aid" 'string)))
                (let ((reqs (when (file-exists-p req-log)
                              (with-temp-buffer
                                (insert-file-contents req-log)
                                (mapcar (lambda (line)
                                          (json-parse-string line :object-type 'plist))
                                        (split-string (buffer-string) "\n" t))))))
                  (let ((vreq (cl-find "/video.mp4" reqs
                                       :key (lambda (r) (plist-get r :path))
                                       :test #'equal))
                        (areq (cl-find "/audio.m4a" reqs
                                       :key (lambda (r) (plist-get r :path))
                                       :test #'equal)))
                    (should vreq)
                    (should areq)
                    (should (equal referer (plist-get vreq :referer)))
                    (should (equal referer (plist-get areq :referer)))
                    (should (equal ua (plist-get vreq :ua)))
                    (should (equal ua (plist-get areq :ua)))))
                (etaf-video-pause handle))))
        (etaf-video-tests--cleanup name)
        (when (process-live-p srv-proc) (delete-process srv-proc))
        (when (buffer-live-p srv-buf) (kill-buffer srv-buf))
        (ignore-errors (delete-directory dir t))))))

(ert-deftest etaf-video-tests-mpv-async-tiff-file-ring-and-cleanup ()
  "libmpv `image' mode writes file-backed TIFF ring frames and removes them on unmount."
  (when (and (etaf-video-mpv-available-p) (executable-find "ffmpeg"))
    (let* ((name " *etaf-video-mpv-tiff-ring*")
           (tmp-dir (make-temp-file "etaf-mpv-ring-test-" t))
           (clip (expand-file-name "clip.mp4" tmp-dir))
           (temporary-file-directory (file-name-as-directory tmp-dir))
           (etaf-video-engine 'mpv)
           (etaf-video-display-fps 20)
           (handle nil))
      (unwind-protect
          (when (zerop (call-process "ffmpeg" nil nil nil
                                     "-y" "-loglevel" "error"
                                     "-f" "lavfi"
                                     "-i" "testsrc2=size=320x180:rate=24:duration=2"
                                     "-c:v" "libx264" "-pix_fmt" "yuv420p" clip))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                      ((symbol-function 'image-type-available-p)
                       (lambda (type) (eq type 'tiff)))
                      ((symbol-function 'frame-scale-factor) (lambda (&optional _f) 2.0))
                      ((symbol-function 'frame-char-width) (lambda (&optional _f) 10))
                      ((symbol-function 'frame-char-height) (lambda (&optional _f) 20))
                      ((symbol-function 'image-flush) (lambda (&rest _args) nil)))
              (setq handle (etaf-video-tests--mount
                            name (list :src clip :mode 'image
                                       :columns 32 :rows 9 :audio nil :autoplay t)))
              (should (etaf-video-tests--wait
                       (lambda () (>= (etaf-video-tests--presented handle) 3)) 6))
              (let ((state (etaf-video-state handle)))
                (should (eq 'mpv (plist-get state :engine)))
                (should (eq 'image (plist-get state :render-backend)))
                (should (eq 'tiff-file (plist-get state :format)))
                (should (= 20 (plist-get state :display-fps))))
              (with-current-buffer name
                (let* ((disp (get-text-property (point-min) 'display))
                       (img (cadr disp))
                       (file (and (consp img) (plist-get (cdr img) :file))))
                  (should (eq 'image (car-safe img)))
                  (should (eq 'tiff (plist-get (cdr img) :type)))
                  (should (integerp (plist-get (cdr img) :id)))
                  (should (and (stringp file) (file-exists-p file)))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file nil 0 4)
                    (should (equal (buffer-string) "II*\0")))))
              (etaf-video-tests--cleanup name)
              (should-not (directory-files tmp-dir nil "\\`etaf-mpv-.*\\.tif\\'"))))
        (etaf-video-tests--cleanup name)
        (ignore-errors (delete-directory tmp-dir t))))))

(ert-deftest etaf-video-tests-render-backend-and-gpu-probe ()
  "`etaf-video-state' reports `:render-backend' and `etaf-video-gpu-available-p' is safe."
  (should (memq (etaf-video-gpu-available-p) '(nil t)))
  (let* ((name " *etaf-video-backend-state*")
         (log (etaf-video-tests--log))
         (etaf-video-render-backend 'image)
         (handle nil))
    (unwind-protect
        (etaf-video-tests--with-fixture log nil
          (setq handle (etaf-video-tests--mount
                        name (list :src nil :mode 'ascii
                                   :columns 16 :rows 6 :autoplay nil)))
          (let ((state (etaf-video-state handle)))
            (should (eq 'ffmpeg (plist-get state :engine)))
            (should (eq 'image (plist-get state :render-backend)))
            (should (eq 'ascii (plist-get state :mode)))))
      (etaf-video-tests--cleanup name)
      (when (file-exists-p log) (delete-file log)))))

(ert-deftest etaf-video-kitty-backend-falls-back-cleanly-in-batch ()
  "Requesting the `kitty' render backend degrades cleanly in batch sessions."
  (let ((etaf-video-render-backend 'kitty)
        (log (etaf-video-tests--log))
        (name "*etaf-video-test-kitty-fallback*")
        handle)
    (unwind-protect
        (etaf-video-tests--with-fixture log nil
          (setq handle (etaf-video-tests--mount
                        name (list :src nil :mode 'image
                                   :columns 16 :rows 6 :autoplay nil)))
          (let ((state (etaf-video-state handle)))
            (should (eq 'ffmpeg (plist-get state :engine)))
            (should (eq 'image (plist-get state :render-backend)))
            (should (eq 'ascii (plist-get state :mode)))))
      (etaf-video-tests--cleanup name)
      (when (file-exists-p log) (delete-file log)))))

(ert-deftest etaf-media-tests-probe-and-fit-grid ()
  "`etaf-media-probe', `etaf-media-kind' and `etaf-media-fit-grid' cover all media."
  (let* ((gif (expand-file-name "anim.gif" etaf-video-tests--fixtures))
         (svg (make-temp-file "etaf-media-probe-" nil ".svg"))
         (webp (make-temp-file "etaf-media-probe-" nil ".webp"))
         (static-gif (make-temp-file "etaf-media-probe-" nil ".gif")))
    (unwind-protect
        (progn
          (with-temp-file svg
            (insert "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 320 160\"></svg>"))
          ;; Minimal WebP VP8X with ANIM flag (bit 1 = 0x02) and 100x50 canvas (stored as N-1).
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file webp
              (set-buffer-multibyte nil)
              (insert "RIFF" "\x16\x00\x00\x00" "WEBP"
                      "VP8X" "\x0a\x00\x00\x00"
                      "\x02\x00\x00\x00"
                      "\x63\x00\x00" "\x31\x00\x00"))
            ;; Minimal 1-frame 8x6 GIF89a.
            (with-temp-file static-gif
              (set-buffer-multibyte nil)
              (insert "GIF89a" "\x08\x00\x06\x00" "\x00\x00\x00"
                      "\x2c\x00\x00\x00\x00\x08\x00\x06\x00\x00\x02\x01\x00\x00\x3b")))
          ;; Multi-frame GIF fixture.
          (let ((p (etaf-media-probe gif)))
            (should (eq 'animation (plist-get p :kind)))
            (should (eq t (plist-get p :animated)))
            (should (eq t (plist-get p :exists)))
            (should (eql 16 (plist-get p :width)))
            (should (eql 12 (plist-get p :height)))
            (should (eql 3 (plist-get p :frame-count)))
            (should (= 3 (length (plist-get p :delays))))
            (should (< (abs (- (aref (plist-get p :delays) 0) 0.06)) 0.001))
            (should (< (abs (- (aref (plist-get p :delays) 1) 0.08)) 0.001))
            (should (< (abs (- (aref (plist-get p :delays) 2) 0.10)) 0.001)))
          ;; Explicit video override wins over .gif extension.
          (should (eq 'video (etaf-media-kind gif 'video)))
          ;; Single-frame GIF stays `image'.
          (let ((sp (etaf-media-probe static-gif)))
            (should (eq 'image (plist-get sp :kind)))
            (should-not (plist-get sp :animated))
            (should (eql 8 (plist-get sp :width)))
            (should (eql 6 (plist-get sp :height))))
          ;; Animated WebP VP8X ANIM bit.
          (let ((wp (etaf-media-probe webp)))
            (should (eq 'animation (plist-get wp :kind)))
            (should (eql 100 (plist-get wp :width)))
            (should (eql 50 (plist-get wp :height))))
          ;; SVG viewBox fallback.
          (let ((vp (etaf-media-probe svg)))
            (should (eq 'image (plist-get vp :kind)))
            (should (eql 320 (plist-get vp :width)))
            (should (eql 160 (plist-get vp :height))))
          ;; Remote URLs perform no network I/O.
          (let ((rv (etaf-media-probe "https://example.invalid/demo.mp4?t=1"))
                (ri (etaf-media-probe "https://example.invalid/photo.png")))
            (should (eq 'video (plist-get rv :kind)))
            (should (plist-get rv :remote))
            (should (eq 'image (plist-get ri :kind)))
            (should (plist-get ri :remote)))
          ;; Grid fitting preserves aspect ratio and honors declared bounds.
          (let ((g1 (etaf-media-fit-grid '(800 . 400) 50 20 :cell-width 8 :cell-height 16))
                (g2 (etaf-media-fit-grid '(800 . 400) 80 20
                                         :declared-width 160 :cell-width 8 :cell-height 16)))
            (should (equal g1 '(50 . 12)))
            (should (equal g2 '(20 . 5)))))
      (dolist (f (list svg webp static-gif))
        (when (file-exists-p f) (ignore-errors (delete-file f)))))))

(ert-deftest etaf-media-tests-animated-image-lifecycle-and-controls ()
  "`etaf-animated-image' advances frames on the shared clock, steps, ends and unmounts cleanly."
  (let* ((gif (expand-file-name "anim.gif" etaf-video-tests--fixtures))
         (name " *etaf-anim-test*")
         (handle (make-symbol "etaf-anim-handle"))
         (ended-count 0)
         (etaf-animation-enabled t)
         (etaf-animation-paused nil)
         (etaf-animation-speed 1))
    (unwind-protect
        (progn
          ;; Non-looping run advances across all 3 frames and fires :on-ended once.
          (etaf-mount
           name
           (lambda ()
             (etaf-node 'etaf-animated-image
                        (list :src gif :columns 16 :rows 6
                              :autoplay t :loop nil :speed 3
                              :handle handle
                              :on-ended (lambda () (cl-incf ended-count)))
                        nil)))
          (let ((st0 (etaf-animated-image-state handle)))
            (should (eq t (plist-get st0 :playing)))
            (should (memq (plist-get st0 :backend) '(gpu stream disk-cache image tty)))
            (should (eql 3 (plist-get st0 :frame-count)))
            (should (eql 16 (plist-get st0 :width)))
            (should (eql 12 (plist-get st0 :height))))
          (let ((deadline (+ (float-time) 3.0)))
            (while (and (< (float-time) deadline)
                        (not (plist-get (etaf-animated-image-state handle) :ended)))
              (sleep-for 0.03)))
          (let ((st-end (etaf-animated-image-state handle)))
            (should (eq t (plist-get st-end :ended)))
            (should-not (plist-get st-end :playing))
            (should (eql 2 (plist-get st-end :frame)))
            (should (eql 1 ended-count)))
          ;; Manual step-back and step wrap cleanly while staying paused.
          (etaf-animated-image-step-back handle)
          (should (eql 1 (plist-get (etaf-animated-image-state handle) :frame)))
          (etaf-animated-image-step handle)
          (should (eql 2 (plist-get (etaf-animated-image-state handle) :frame)))
          (etaf-animated-image-step handle)
          (should (eql 0 (plist-get (etaf-animated-image-state handle) :frame)))
          ;; Toggle starts playing, toggle again pauses.
          (etaf-animated-image-toggle handle)
          (should (eq t (plist-get (etaf-animated-image-state handle) :playing)))
          (etaf-animated-image-toggle handle)
          (should-not (plist-get (etaf-animated-image-state handle) :playing))
          ;; Unmount releases handle.
          (etaf-video-tests--cleanup name)
          (should-error (etaf-animated-image-state handle) :type 'user-error)
          ;; `:inset' accepts nil or (TOP . BOTTOM) non-negative pixels and
          ;; rejects malformed values cleanly.
          (let ((inset-handle (make-symbol "etaf-anim-inset-handle")))
            (etaf-mount
             name
             (lambda ()
               (etaf-node 'etaf-animated-image
                          (list :src gif :columns 16 :rows 6
                                :autoplay nil :inset '(5 . 5)
                                :handle inset-handle)
                          nil)))
            (should (eql 3 (plist-get (etaf-animated-image-state inset-handle) :frame-count)))
            (etaf-video-tests--cleanup name))
          (should-error
           (etaf-mount
            name
            (lambda ()
              (etaf-node 'etaf-animated-image
                         (list :src gif :columns 16 :rows 6
                               :autoplay nil :inset '(-1 . 4))
                         nil)))
           :type 'etaf-component-call-error)
          (should-error
           (etaf-mount
            name
            (lambda ()
              (etaf-node 'etaf-animated-image
                         (list :src gif :columns 16 :rows 6
                               :autoplay nil :inset 5)
                         nil)))
           :type 'etaf-component-call-error))
      (etaf-video-tests--cleanup name))))

(ert-deftest etaf-video-tests-loop-restarts-at-eof ()
  "`etaf-video' with `:loop t' restarts seamlessly at EOF until loop is disabled."
  (let* ((log (etaf-video-tests--log))
         (name " *etaf-video-loop*")
         (handle nil))
    (unwind-protect
        (etaf-video-tests--with-fixture log
            '("FAKE_FFMPEG_FRAMES=3" "FAKE_FFPROBE_FPS=30/1" "FAKE_FFPROBE_DURATION=0.2")
          (setq handle (etaf-video-tests--mount
                        name (list :src etaf-video-tests--input :mode 'ascii
                                   :columns 8 :rows 4 :audio nil
                                   :autoplay t :loop t)))
          ;; Presented frames must exceed one 3-frame pass while remaining playing.
          (should (etaf-video-tests--wait
                   (lambda () (>= (plist-get (etaf-video-state handle) :presented) 5))
                   5))
          (let ((st (etaf-video-state handle)))
            (should (eq t (plist-get st :loop)))
            (should (eq t (plist-get st :playing)))
            (should-not (plist-get st :ended)))
          ;; Turning loop off lets the current pass finish naturally.
          (etaf-video-set-loop handle nil)
          (should (etaf-video-tests--wait
                   (lambda () (plist-get (etaf-video-state handle) :ended))
                   5))
          (should-not (plist-get (etaf-video-state handle) :loop)))
      (etaf-video-tests--cleanup name)
      (when (file-exists-p log) (delete-file log)))))

(ert-deftest etaf-video-tests-gpu-overlay-occlusion-and-root-modal-exemption ()
  "Normal-flow GPU video hides on modal overlay; root-overlay video avoids self-occlusion.
A video in normal flow hides its GPU layer when a `:focus-scope modal' overlay
activates in the same runtime.  A video mounted inside a root-layer modal
overlay (`:position absolute :layer root :z-index >= 1000 :focus-scope modal')
stays visible instead of self-occluding, and still hides when an even higher
overlay overwrites cells of its canvas."
  ;; Initialize any real native module before shadowing native primitives.
  (ignore-errors (etaf-video-mpv-available-p))
  (let* ((src (list :kind 'file
                    :file etaf-video-tests--input
                    :target etaf-video-tests--input
                    :width 320 :height 180 :fps 30 :duration 5.0))
         (etaf-video-engine 'mpv)
         (etaf-video-render-backend 'gpu)
         (buf-a (generate-new-buffer " *etaf-video-gpu-normal*"))
         (buf-b (generate-new-buffer " *etaf-video-gpu-overlay*"))
         (active-buf nil)
         (gpu-calls nil))
    (unwind-protect
        (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                  ((symbol-function 'frame-visible-p) (lambda (&optional _f) t))
                  ((symbol-function 'get-buffer-window)
                   (lambda (buf &optional _all)
                     (when (eq buf active-buf) (selected-window))))
                  ((symbol-function 'window-inside-pixel-edges)
                   (lambda (&optional _w) '(0 0 800 600)))
                  ((symbol-function 'window-body-width)
                   (lambda (&optional _w pixelwise) (if pixelwise 800 80)))
                  ((symbol-function 'window-body-height)
                   (lambda (&optional _w pixelwise) (if pixelwise 600 30)))
                  ((symbol-function 'frame-char-width) (lambda (&optional _f) 10))
                  ((symbol-function 'frame-char-height) (lambda (&optional _f) 20))
                  ((symbol-function 'frame-pixel-width) (lambda (&optional _f) 800))
                  ((symbol-function 'frame-pixel-height) (lambda (&optional _f) 600))
                  ((symbol-function 'frame-edges)
                   (lambda (&optional _f _type) '(0 0 800 600)))
                  ((symbol-function 'posn-at-point)
                   (lambda (pos &optional w)
                     (list (or w (selected-window)) pos '(10 . 20) 0)))
                  ((symbol-function 'etaf-video-mpv--native-available-p)
                   (lambda (&optional _lib) t))
                  ((symbol-function 'etaf-video-mpv--native-register-egfx)
                   (lambda (_abi) t))
                  ((symbol-function 'etaf-video-mpv--native-create-egfx)
                   (lambda (&optional _opts) (cons (make-symbol "mock-mpv-ctx") "1")))
                  ((symbol-function 'etaf-video-mpv--native-destroy)
                   (lambda (_ctx) nil))
                  ((symbol-function 'etaf-video-mpv--native-command)
                   (lambda (_ctx _args) 0))
                  ((symbol-function 'etaf-video-mpv--native-poll-events)
                   (lambda (_ctx) nil))
                  ((symbol-function 'etaf-video-mpv--native-get-property)
                   (lambda (_ctx _name &optional _type) nil))
                  ((symbol-function 'etaf-video-mpv--native-set-property)
                   (lambda (_ctx _name _val) t))
                  ((symbol-function 'egfx-available-p)
                   (lambda (&optional _backend _frame) t))
                  ((symbol-function 'egfx-register-native-module)
                   (lambda (fn) (funcall fn (make-symbol "mock-egfx-abi"))))
                  ((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (let* ((in (plist-get args :in))
                            (rect-fn (and (listp in) (plist-get in :rect-fn))))
                       (list 'mock-egfx-surf t rect-fn))))
                  ((symbol-function 'egfx-live-p)
                   (lambda (surf) (and (consp surf) (eq (car surf) 'mock-egfx-surf) (cadr surf))))
                  ((symbol-function 'egfx-canvas-info)
                   (lambda (_surf) (list :backend 'native-gpu :frames 0)))
                  ((symbol-function 'egfx-close)
                   (lambda (surf)
                     (when (consp surf) (setcar (cdr surf) nil))
                     t))
                  ((symbol-function 'egfx-refresh)
                   (lambda (&optional surf)
                     (when (and (consp surf) (eq (car surf) 'mock-egfx-surf))
                       (let* ((rect-fn (nth 2 surf))
                              (geom (and (functionp rect-fn) (funcall rect-fn))))
                         (push (list (and geom (plist-get geom :visible) t)
                                     (and geom (plist-get geom :w))
                                     (and geom (plist-get geom :h)))
                               gpu-calls)))
                     t)))
          (let ((noninteractive nil))
            ;; Case A: normal-flow video is occluded by a modal overlay in the same runtime.
            (setq active-buf buf-a
                  gpu-calls nil)
            (let ((modal-open (etaf-ref nil)))
              (etaf-mount
               buf-a
               (etaf-view
                (column :width '(ch 60) :height '(lh 20)
                  (etaf-video :src src :mode 'image :columns 12 :rows 4
                              :autoplay nil :handle 'gpu-normal-vid)
                  (box :if (etaf-value modal-open)
                       :position 'absolute :layer 'root
                       :left '(ch 20) :top '(lh 10) :width '(ch 20) :height '(lh 4)
                       :z-index 1002 :focus-scope 'modal :background-color "#111111"
                    (text "Modal"))))
               (list :viewport-width 800 :viewport-height 30))
              (let ((rt (etaf-runtime-for-buffer buf-a))
                    (backend (plist-get (etaf-video-state 'gpu-normal-vid) :render-backend)))
                (should (eq 'gpu backend))
                (should-not (etaf-runtime-overlay-active-p rt))
                (should gpu-calls)
                (should (eq t (caar gpu-calls)))
                ;; Activating a non-overlapping modal overlay hides the normal-flow GPU layer.
                (setq gpu-calls nil)
                (etaf-set-value modal-open t)
                (should (etaf-runtime-overlay-active-p rt))
                (should gpu-calls)
                (should (null (caar gpu-calls)))
                ;; Dismissing the modal overlay restores GPU visibility.
                (setq gpu-calls nil)
                (etaf-set-value modal-open nil)
                (should-not (etaf-runtime-overlay-active-p rt))
                (should gpu-calls)
                (should (eq t (caar gpu-calls)))))
            (etaf-video-tests--cleanup buf-a)

            ;; Case B: video inside a root-layer modal overlay is not self-occluded,
            ;; but still hides if an even higher overlay overwrites canvas cells.
            (setq active-buf buf-b
                  gpu-calls nil)
            (let ((higher-open (etaf-ref nil)))
              (etaf-mount
               buf-b
               (etaf-view
                (column :width '(ch 60) :height '(lh 20)
                  (box :position 'absolute :layer 'root
                       :left '(px 0) :top '(lh 0) :width '(ch 40) :height '(lh 12)
                       :z-index 1002 :focus-scope 'modal :background-color "#111111"
                    (etaf-video :src src :mode 'image :columns 12 :rows 4
                                :autoplay nil :handle 'gpu-overlay-vid))
                  (box :if (etaf-value higher-open)
                       :position 'absolute :layer 'root
                       :left '(ch 4) :top '(lh 1) :width '(ch 4) :height '(lh 2)
                       :z-index 1010 :background-color "#222222"
                    (text "Top"))))
               (list :viewport-width 800 :viewport-height 30))
              (let ((rt (etaf-runtime-for-buffer buf-b))
                    (backend (plist-get (etaf-video-state 'gpu-overlay-vid) :render-backend)))
                (should (eq 'gpu backend))
                ;; Modal focus scope is active, yet the video inside it stays visible.
                (should (etaf-runtime-overlay-active-p rt))
                (should gpu-calls)
                (should (eq t (caar gpu-calls)))
                ;; An even higher overlay overwriting part of the canvas cells occludes it.
                (setq gpu-calls nil)
                (etaf-set-value higher-open t)
                (should gpu-calls)
                (should (null (caar gpu-calls)))
                ;; Removing the higher overlay restores GPU visibility.
                (setq gpu-calls nil)
                (etaf-set-value higher-open nil)
                (should gpu-calls)
                (should (eq t (caar gpu-calls)))))
            (etaf-video-tests--cleanup buf-b)))
      (etaf-video-tests--cleanup buf-a)
      (etaf-video-tests--cleanup buf-b))))

(ert-deftest etaf-video-tests-egfx-provider-registration ()
  "Register the native `etaf-mpv' renderer into `egfx' via `egfx-register-native-module'."
  (skip-unless (and (featurep 'egfx)
                    (fboundp 'egfx-register-native-module)
                    (plist-get (egfx-capabilities) :native-module-loaded)
                    (etaf-video-mpv-available-p)))
  (let ((noninteractive nil))
    (cl-letf (((symbol-function 'egfx-available-p)
               (lambda (&optional _backend _frame) t)))
      (should (eq t (etaf-video-gpu-available-p)))))
  (should (memq 'etaf-mpv (plist-get (egfx-capabilities) :native-renderers))))

(ert-deftest etaf-video-tests-wayland-gpu-requires-subsurface-capability ()
  "On Wayland, `etaf-video-gpu-available-p' requires `:subsurface' from `egfx-capabilities'."
  (let ((noninteractive nil)
        (subsurf nil))
    (cl-letf (((symbol-function 'etaf-video-mpv-available-p)
               (lambda () t))
              ((symbol-function 'etaf-video-mpv--native-create-egfx)
               (lambda (&optional _opts) nil))
              ((symbol-function 'etaf-video-mpv--native-register-egfx)
               (lambda (_abi) t))
              ((symbol-function 'egfx-canvas)
               (lambda (&rest _args) nil))
              ((symbol-function 'egfx-available-p)
               (lambda (&optional _backend _frame) t))
              ((symbol-function 'egfx-capabilities)
               (lambda (&optional _frame)
                 (list :platform 'linux :display 'wayland :subsurface subsurf)))
              ((symbol-function 'egfx-register-native-module)
               (lambda (_fn) t)))
      (should-not (etaf-video-gpu-available-p))
      (setq subsurf t)
      (should (etaf-video-gpu-available-p)))))

(ert-deftest etaf-video-tests-probe-video-only-index-and-slow-atempo-chain ()
  "Video-only `index=0' stays silent, and `speed < 0.5' chains `atempo'."
  (skip-unless (not (eq system-type 'windows-nt)))
  (let* ((dir (make-temp-file "etaf-video-probe-atempo-" t))
         (probe-script (expand-file-name "video-only-probe.sh" dir))
         (ffplay-log (expand-file-name "ffplay.log" dir))
         (name " *etaf-video-slow-atempo*")
         (handle 'etaf-video-tests-slow-atempo))
    (unwind-protect
        (progn
          (with-temp-file probe-script
            (insert "#!/bin/sh\n"
                    "printf 'codec_type=video\\nindex=0\\nwidth=320\\n"
                    "height=180\\nr_frame_rate=24/1\\nduration=5.0\\n'\n"))
          (set-file-modes probe-script #o755)
          ;; Video-only file with index=0 must report :audio nil.
          (let ((etaf-video-ffprobe-program probe-script))
            (let ((info (etaf-video-source-info etaf-video-tests--input)))
              (should-not (plist-get info :audio))
              (should (= (plist-get info :width) 320))))
          ;; Speed 0.25 must chain atempo=0.5,atempo=0.5 for ffplay.
          (let* ((src (list :kind 'file :file etaf-video-tests--input
                            :target etaf-video-tests--input
                            :width 320 :height 180 :fps 25 :duration 2.0 :audio t))
                 (etaf-video-engine 'ffmpeg)
                 (etaf-video-ffmpeg-program etaf-video-tests--ffmpeg)
                 (etaf-video-ffplay-program etaf-video-tests--ffplay)
                 (process-environment
                  (append (list (concat "FAKE_FFPLAY_LOG=" ffplay-log)
                                "FAKE_FFMPEG_FRAMES=4"
                                "FAKE_FFMPEG_INTERVAL=0.02")
                          process-environment)))
            (etaf-mount
             (get-buffer-create name)
             (etaf-view (etaf-video :src src :mode 'ascii :columns 8 :rows 2
                                    :audio t :speed 0.25 :autoplay t
                                    :handle handle))
             '(:viewport-width 200 :viewport-height 10))
            (should (etaf-video-tests--wait
                     (lambda () (and (file-exists-p ffplay-log)
                                     (> (file-attribute-size (file-attributes ffplay-log)) 0)))
                     3))
            (let ((logged (with-temp-buffer
                            (insert-file-contents ffplay-log)
                            (buffer-string))))
              (should (string-search "atempo=0.5,atempo=0.5" logged)))))
      (etaf-video-tests--cleanup name)
      (delete-directory dir t))))

(ert-deftest etaf-video-tests-mjpeg-exif-thumbnail-framing ()
  "MJPEG marker framing skips EXIF APP1 thumbnails without truncating frames."
  (skip-unless (not (eq system-type 'windows-nt)))
  (let* ((dir (make-temp-file "etaf-video-mjpeg-exif-" t))
         (exif-ffmpeg (expand-file-name "exif-mjpeg.py" dir))
         (name " *etaf-video-exif-mjpeg*")
         (handle 'etaf-video-tests-exif-mjpeg)
         (src (list :kind 'file :file etaf-video-tests--input
                    :target etaf-video-tests--input
                    :width 16 :height 16 :fps 25 :duration 1.0 :audio nil)))
    (unwind-protect
        (progn
          ;; Emit ONE JPEG containing an APP1 segment with an embedded
          ;; SOI..EOI thumbnail (\xff\xd8...\xff\xd9) before SOS + real EOI.
          (with-temp-file exif-ffmpeg
            (insert "#!/usr/bin/env python3\n"
                    "import sys\n"
                    "thumb = b'\\xff\\xd8thumb\\xff\\xd9'\n"
                    "app1_payload = b'Exif\\x00\\x00' + thumb\n"
                    "app1 = b'\\xff\\xe1' + (len(app1_payload) + 2).to_bytes(2, 'big') + app1_payload\n"
                    "sos_hdr = b'\\xff\\xda' + (4).to_bytes(2, 'big') + b'\\x00\\x00'\n"
                    "scan = b'\\x11\\xff\\x00\\x22'\n"
                    "frame = b'\\xff\\xd8' + app1 + sos_hdr + scan + b'\\xff\\xd9'\n"
                    "sys.stdout.buffer.write(frame)\n"
                    "sys.stdout.buffer.flush()\n"))
          (set-file-modes exif-ffmpeg #o755)
          (let ((seen-frames nil))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                      ((symbol-function 'image-type-available-p) (lambda (type) (eq type 'jpeg)))
                      ((symbol-function 'create-image)
                       (lambda (data type data-p &rest props)
                         (when (and data-p (eq type 'jpeg))
                           (push data seen-frames))
                         (append (list 'image :type type :data data :data-p data-p) props))))
              (let ((etaf-video-engine 'ffmpeg)
                    (etaf-video-render-backend 'image)
                    (etaf-video-ffmpeg-program exif-ffmpeg))
                (etaf-mount
                 (get-buffer-create name)
                 (etaf-view (etaf-video :src src :mode 'image :columns 8 :rows 2
                                        :autoplay t :handle handle))
                 '(:viewport-width 200 :viewport-height 10))
                (should (etaf-video-tests--wait
                         (lambda () (plist-get (etaf-video-state handle) :ended))
                         3))
                ;; Must frame as 1 complete 33-byte JPEG, not split on thumbnail EOI.
                (should (= (plist-get (etaf-video-state handle) :presented) 1))
                (should (= (length seen-frames) 1))
                (should (= (length (car seen-frames)) 33))
                (should (string-suffix-p "\x11\xff\x00\x22\xff\xd9" (car seen-frames)))))))
      (etaf-video-tests--cleanup name)
      (delete-directory dir t))))

(ert-deftest etaf-video-tests-probe-distinguishes-audio-only-and-attached-pic ()
  "`etaf-video-source-info' distinguishes coverless audio, album-art audio and video."
  (skip-unless (not (eq system-type 'windows-nt)))
  (let* ((dir (make-temp-file "etaf-video-audio-probe-" t))
         (pure-probe (expand-file-name "pure-audio-probe.sh" dir))
         (pic-probe (expand-file-name "pic-audio-probe.sh" dir)))
    (unwind-protect
        (progn
          (with-temp-file pure-probe
            (insert "#!/bin/sh\n"
                    "printf 'codec_type=audio\\nr_frame_rate=0/0\\n"
                    "DISPOSITION:attached_pic=0\\nduration=18.5\\n'\n"))
          (set-file-modes pure-probe #o755)
          (with-temp-file pic-probe
            (insert "#!/bin/sh\n"
                    "printf 'codec_type=audio\\nr_frame_rate=0/0\\n"
                    "DISPOSITION:attached_pic=0\\n"
                    "codec_type=video\\nwidth=500\\nheight=500\\n"
                    "r_frame_rate=90000/1\\nDISPOSITION:attached_pic=1\\n"
                    "duration=24.0\\n'\n"))
          (set-file-modes pic-probe #o755)
          (let ((etaf-video-ffprobe-program pure-probe))
            (let ((info (etaf-video-source-info etaf-video-tests--input)))
              (should (plist-get info :audio))
              (should (plist-get info :audio-only))
              (should-not (plist-get info :attached-pic))))
          (let ((etaf-video-ffprobe-program pic-probe))
            (let ((info (etaf-video-source-info etaf-video-tests--input)))
              (should (plist-get info :audio))
              (should (plist-get info :attached-pic))
              (should-not (plist-get info :audio-only))
              (should (= 500 (plist-get info :width)))
              (should (= 500 (plist-get info :height)))
              (should-not (= 90000 (plist-get info :fps))))))
      (delete-directory dir t))))

(ert-deftest etaf-video-tests-ffmpeg-audio-only-and-attached-pic-playback ()
  "ffmpeg engine plays `:audio-only' without spawning ffmpeg and holds `:attached-pic' past frame 1."
  (let ((name-pure " *etaf-video-pure-audio*")
        (name-pic " *etaf-video-pic-audio*")
        (log (etaf-video-tests--log)))
    (unwind-protect
        (etaf-video-tests--with-fixture
            log '("FAKE_FFMPEG_FRAMES=1" "FAKE_FFMPEG_INTERVAL=0.01")
          ;; 1. Coverless `:audio-only' spawns zero ffmpeg video pipes and clears `:buffering'.
          (let* ((pure-src (list :kind 'file
                                 :file etaf-video-tests--input
                                 :target etaf-video-tests--input
                                 :duration 0.35 :audio t :audio-only t))
                 (h1 (etaf-video-tests--mount
                      name-pure (list :src pure-src :mode 'ascii
                                      :columns 8 :rows 2
                                      :audio nil :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda ()
                       (let ((st (etaf-video-state h1)))
                         (and (plist-get st :playing)
                              (not (plist-get st :buffering))
                              (> (plist-get st :position) 0.05))))
                     3))
            (should-not (etaf-video-tests--runs log))
            (should (etaf-video-tests--wait
                     (lambda () (plist-get (etaf-video-state h1) :ended))
                     3)))
          ;; 2. `:attached-pic' presents the 1 cover frame and stays playing until duration!
          (let* ((pic-src (list :kind 'file
                                :file etaf-video-tests--input
                                :target etaf-video-tests--input
                                :width 64 :height 64 :duration 0.45
                                :audio t :attached-pic t))
                 (h2 (etaf-video-tests--mount
                      name-pic (list :src pic-src :mode 'ascii
                                     :columns 8 :rows 2
                                     :audio nil :autoplay t))))
            (should (etaf-video-tests--wait
                     (lambda () (>= (etaf-video-tests--presented h2) 1))
                     3))
            ;; Even though FAKE_FFMPEG_FRAMES=1 exited immediately, playback continues!
            (sleep-for 0.08)
            (let ((st (etaf-video-state h2)))
              (should (plist-get st :playing))
              (should-not (plist-get st :ended))
              (should-not (plist-get st :buffering)))
            (should (etaf-video-tests--wait
                     (lambda () (plist-get (etaf-video-state h2) :ended))
                     3))))
      (etaf-video-tests--cleanup name-pure)
      (etaf-video-tests--cleanup name-pic)
      (ignore-errors (delete-file log)))))

(ert-deftest etaf-video-tests-mpv-exact-seek-and-audio-only-buffering ()
  "libmpv seeks with `absolute+exact' and clears `:buffering' on pure-audio tracks."
  (when (and (etaf-video-mpv-available-p) (executable-find "ffmpeg"))
    (let* ((name-aud " *etaf-video-mpv-audio*")
           (name-vid " *etaf-video-mpv-exact*")
           (mp3 (make-temp-file "etaf-mpv-aud-" nil ".mp3"))
           (mp4 (make-temp-file "etaf-mpv-exact-" nil ".mp4")))
      (unwind-protect
          (progn
            (when (zerop (call-process "ffmpeg" nil nil nil
                                       "-y" "-loglevel" "error"
                                       "-f" "lavfi"
                                       "-i" "sine=frequency=440:duration=1.2"
                                       "-vn" mp3))
              (let* ((etaf-video-engine 'mpv)
                     (h (etaf-video-tests--mount
                         name-aud (list :src mp3 :mode 'ascii
                                        :columns 8 :rows 2
                                        :audio nil :autoplay t))))
                (should (etaf-video-tests--wait
                         (lambda ()
                           (let ((st (etaf-video-state h)))
                             (and (eq 'mpv (plist-get st :engine))
                                  (plist-get st :playing)
                                  (not (plist-get st :buffering))
                                  (> (plist-get st :position) 0.05))))
                         5))
                (etaf-video-pause h)))
            ;; Video with single keyframe at t=0 (`-g 300`): exact 1.2s seek must land ~1.2s,
            ;; not snap back to keyframe 0.0s.
            (when (zerop (call-process "ffmpeg" nil nil nil
                                       "-y" "-loglevel" "error"
                                       "-f" "lavfi"
                                       "-i" "testsrc2=size=160x90:rate=15:duration=3"
                                       "-c:v" "libx264" "-g" "300"
                                       "-pix_fmt" "yuv420p" mp4))
              (let* ((etaf-video-engine 'mpv)
                     (h (etaf-video-tests--mount
                         name-vid (list :src mp4 :mode 'ascii
                                        :columns 16 :rows 6
                                        :audio nil :autoplay nil))))
                (should (etaf-video-tests--wait
                         (lambda () (>= (etaf-video-tests--presented h) 1))
                         5))
                (etaf-video-seek h 1.2)
                (should (etaf-video-tests--wait
                         (lambda ()
                           (let ((pos (plist-get (etaf-video-state h) :position)))
                             (and (numberp pos) (>= pos 1.05) (<= pos 1.45))))
                         5)))))
        (etaf-video-tests--cleanup name-aud)
        (etaf-video-tests--cleanup name-vid)
        (ignore-errors (delete-file mp3))
        (ignore-errors (delete-file mp4))))))

(ert-deftest etaf-animated-image-placeholder-properties-stay-compact-without-print-circle ()
  "Animated image placeholder text properties stay compact with `print-circle' nil."
  (let* ((buf (generate-new-buffer " *etaf-anim-print-test*"))
         (gif (expand-file-name "anim.gif" etaf-video-tests--fixtures))
         (runtime nil))
    (unwind-protect
        (progn
          (etaf-mount buf
                      (etaf-view
                       (etaf-animated-image :src gif :columns 8 :rows 2
                                            :autoplay nil))
                      (list :viewport-width 40 :viewport-height 6))
          (setq runtime (etaf-runtime-for-buffer buf))
          (let ((print-circle nil)
                (print-length nil)
                (print-level nil))
            (with-current-buffer buf
              (cl-loop for (_k val) on (text-properties-at (point-min)) by #'cddr
                       do (should (< (length (format "%S" val)) 2048))))))
      (when (and runtime (etaf-runtime-mounted-p runtime))
        (etaf-unmount runtime))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(provide 'etaf-video-tests)
;;; etaf-video-tests.el ends here
