;;; etaf-video-player-model.el --- State, playlist and metadata model -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Core state struct, customization variables, source expansion, `.m3u'
;; playlist parsing, shuffle ordering, libmpv track/chapter parsers, and pure
;; projection helpers for `etaf-video-player'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-subtitle)
(require 'etaf-video-player-media)
(require 'etaf-video-player-history)
(require 'etaf-video-player-views)

(defconst etaf-video-player--buffer-name "*Video Player*"
  "Name of the single application buffer.")
(defconst etaf-video-player--hud-ref 'etaf-video-player-hud)
(defconst etaf-video-player--time-ref 'etaf-video-player-time)
(defconst etaf-video-player--duration-ref 'etaf-video-player-duration)
(defconst etaf-video-player--volume-ref 'etaf-video-player-volume-text)
(defconst etaf-video-player--progress-fill-ref 'etaf-video-player-progress-fill)
(defconst etaf-video-player--subtitle-ref 'etaf-video-player-subtitle)
(defconst etaf-video-player--context-ref 'etaf-video-player-context)
(defconst etaf-video-player--pip-id 'etaf-video-player
  "Shared `etaf-pip' host identifier for `etaf-video-player'.")
(defconst etaf-video-player--cinema-time-ref 'video-cinema-time)
(defconst etaf-video-player--pip-time-ref 'video-pip-time)
(defconst etaf-video-player--pip-subtitle-ref 'video-pip-subtitle)
(defconst etaf-video-player--pip-progress-fill-ref 'video-pip-progress-fill)

(defconst etaf-video-player--hint-line ": 命令面板 · ? 帮助"
  "Concise right-aligned footer hint for wide windows.")
(defconst etaf-video-player--hint-line-medium ": 命令 · ? 帮助"
  "Medium right-aligned footer hint for medium windows.")
(defconst etaf-video-player--hint-line-compact ": 命令 · ?"
  "Short footer hint for compact windows.")

(defconst etaf-video-player--hud-interval 0.25)
(defconst etaf-video-player--stage-top-fallback 1)
(defconst etaf-video-player--initial-columns 16)
(defconst etaf-video-player--initial-rows 9)
(defconst etaf-video-player--speeds '(0.5 0.75 1 1.25 1.5 2 3)
  "Playback rates offered by the speed controls.")
(defconst etaf-video-player--resume-min-seconds 5)
(defconst etaf-video-player--resume-end-margin 10)
(defconst etaf-video-player--history-interval 5)
(defconst etaf-video-player--volume-step 10)
(defconst etaf-video-player--subtitle-offset-step 0.5)
(defconst etaf-video-player--m3u-extensions '("m3u" "m3u8")
  "Playlist file extensions expanded by the player.")
(defconst etaf-video-player--sub-drop-extensions
  '("srt" "vtt" "lrc" "ass" "ssa" "sub")
  "Subtitle and lyric file extensions accepted on drag-and-drop.")

(defcustom etaf-video-player-default-layout 'auto
  "Initial drawer layout when opening a video source.
`auto' opens a single video in Cinema Theater mode and a multi-item playlist
with the left Media drawer expanded."
  :type '(choice (const :tag "Auto (theater for single, media for playlist)" auto)
                 (const :tag "Cinema theater (full-width video)" theater)
                 (const :tag "Media drawer" media)
                 (const :tag "Studio (media + controls drawers)" studio))
  :group 'etaf-video-player)

(defcustom etaf-video-player-grid-presets
  '((?1 . 64) (?2 . 96) (?3 . 128) (?4 . 176))
  "Grid width presets reached by the `M-1' to `M-4' keys."
  :type '(alist :key-type character :value-type integer)
  :group 'etaf-video-player)

(defcustom etaf-video-player-render-style 'image
  "Render mode of new players: `image', `ascii' or `color'."
  :type '(choice (const :tag "Image frames" image)
                 (const :tag "ASCII density ramp" ascii)
                 (const :tag "True-color half blocks" color))
  :group 'etaf-video-player)

(defcustom etaf-video-player-color-columns 32
  "Column limit applied while the render mode is `color'."
  :type '(choice (const :tag "Unlimited (fit window)" nil) integer)
  :group 'etaf-video-player)

(defcustom etaf-video-player-audio t
  "Whether new players play their source's audio track."
  :type 'boolean
  :group 'etaf-video-player)

(defcustom etaf-video-player-volume 100
  "Initial audio volume for new players, from 0 to 100."
  :type 'integer
  :group 'etaf-video-player)

(defcustom etaf-video-player-display-fps 24
  "Maximum presentation rate for a new player, in frames per second."
  :type '(integer :tag "Frames per second")
  :group 'etaf-video-player)

(defcustom etaf-video-player-device-pixel-ratio nil
  "Device pixels per logical pixel for image frames (nil follows frame)."
  :type '(choice (const :tag "Automatic from frame" nil) number)
  :group 'etaf-video-player)

(cl-defstruct (etaf-video-player--player (:constructor etaf-video-player--player--make))
  "Application state for one video player buffer."
  buffer handle pip-handle watch welcome
  spec-ref queue-ref index-ref columns-ref rows-ref mode-ref
  theme-ref layout-ref stage-ref subtitle-on-ref left-open-ref right-open-ref
  aspect-ref pip-active-ref fullscreen-ref
  speed-ref audio-ref volume-ref loop-ref shuffle-ref playing-ref progress-ref
  status-kind-ref ab-ref media-ref chapters-ref active-chapter-ref
  bookmarks-ref history-ref left-tab-ref right-tab-ref queue-filter-ref
  subtitle-file-ref subtitle-tracks-ref subtitle-offset-ref subtitle-scale-ref
  secondary-sid-ref engine-ref backend-ref hwdec-ref tracks-ref audio-delay-ref
  stop-after-ref rotate-ref mirror-ref deint-ref
  brightness-ref contrast-ref saturation-ref
  subtitle-vec shuffle-order history-at mpv-meta-at saved-drawers show-remaining
  ab-seek-at flash pip-return-pos
  hud-text clock-text duration-text volume-text subtitle-text context-text
  sample sample-fps explicit-grid scrubbing last-error)

(defun etaf-video-player--buffer-player ()
  "Return the player of the current buffer's application, or nil."
  (let ((state (etaf-app-state)))
    (and (etaf-video-player--player-p state) state)))

(defun etaf-video-player--current (&optional allow-welcome)
  "Return the current buffer's player, or signal `user-error'.
Unless ALLOW-WELCOME is non-nil, signal on the Welcome screen."
  (let ((player (or (etaf-video-player--buffer-player)
                    (user-error "Not an etaf-video-player buffer"))))
    (when (and (not allow-welcome) (etaf-video-player--player-welcome player))
      (user-error "No video loaded; press o to open a file or u for a URL"))
    player))

(defsubst etaf-video-player--spec (p) (etaf-value (etaf-video-player--player-spec-ref p)))
(defsubst etaf-video-player--queue (p) (etaf-value (etaf-video-player--player-queue-ref p)))
(defsubst etaf-video-player--index (p) (etaf-value (etaf-video-player--player-index-ref p)))
(defsubst etaf-video-player--mode (p) (etaf-value (etaf-video-player--player-mode-ref p)))
(defsubst etaf-video-player--loop (p) (etaf-value (etaf-video-player--player-loop-ref p)))
(defsubst etaf-video-player--shuffle (p) (etaf-value (etaf-video-player--player-shuffle-ref p)))
(defsubst etaf-video-player--speed (p) (etaf-value (etaf-video-player--player-speed-ref p)))
(defsubst etaf-video-player--audio (p) (etaf-value (etaf-video-player--player-audio-ref p)))
(defsubst etaf-video-player--volume (p) (etaf-value (etaf-video-player--player-volume-ref p)))
(defsubst etaf-video-player--subtitle-on (p) (etaf-value (etaf-video-player--player-subtitle-on-ref p)))
(defsubst etaf-video-player--subtitle-file (p) (etaf-value (etaf-video-player--player-subtitle-file-ref p)))
(defsubst etaf-video-player--subtitle-offset (p) (or (etaf-value (etaf-video-player--player-subtitle-offset-ref p)) 0.0))
(defsubst etaf-video-player--left-open (p) (etaf-value (etaf-video-player--player-left-open-ref p)))
(defsubst etaf-video-player--right-open (p) (etaf-value (etaf-video-player--player-right-open-ref p)))
(defsubst etaf-video-player--engine (p) (or (etaf-value (etaf-video-player--player-engine-ref p)) 'ffmpeg))
(defsubst etaf-video-player--mpv-p (p) (eq (etaf-video-player--engine p) 'mpv))
(defsubst etaf-video-player--columns (p)
  (or (etaf-value (etaf-video-player--player-columns-ref p)) etaf-video-player--initial-columns))
(defsubst etaf-video-player--rows (p)
  (or (etaf-value (etaf-video-player--player-rows-ref p)) etaf-video-player--initial-rows))

(defun etaf-video-player--clock (seconds)
  "Format SECONDS as a playback clock, or `--:--' when nil."
  (etaf-video-player--fmt-clock seconds))

(defun etaf-video-player--aspect (spec &optional override)
  "Return SPEC's effective video aspect ratio honoring OVERRIDE."
  (pcase override
    ("16:9" (/ 16.0 9))
    ("4:3" (/ 4.0 3))
    ("2.39:1" 2.39)
    (_ (let ((width (plist-get spec :width))
             (height (plist-get spec :height)))
         (if (and (numberp width) (numberp height) (> width 0) (> height 0))
             (/ (float width) height)
           (/ 16.0 9))))))

(defun etaf-video-player--active-handle (player)
  "Return PLAYER's mounted `etaf-video' handle (PiP when active, else main)."
  (if (and (etaf-video-player--player-pip-active-ref player)
           (etaf-value (etaf-video-player--player-pip-active-ref player)))
      (etaf-video-player--player-pip-handle player)
    (etaf-video-player--player-handle player)))

(defun etaf-video-player--state (player)
  "Return PLAYER's native video state as a detached plist."
  (etaf-video-state (etaf-video-player--active-handle player)))

(defun etaf-video-player--spec-target (spec)
  "Return the persistence/probe target (file path or URL) for SPEC, or nil."
  (pcase (plist-get spec :kind)
    ('file (plist-get spec :file))
    ('url (plist-get spec :url))))

(defun etaf-video-player--title (spec)
  "Return a short display title for normalized source SPEC."
  (or (let ((custom (plist-get spec :title)))
        (and (stringp custom) (not (string-empty-p custom)) custom))
      (pcase (plist-get spec :kind)
        ('file (file-name-nondirectory (or (plist-get spec :file) "")))
        ('url (or (plist-get spec :url) "stream"))
        (_ "内建演示"))))

(defun etaf-video-player--source-label (spec)
  "Return SPEC's one-line origin label."
  (pcase (plist-get spec :kind)
    ('file
     (let ((directory (file-name-directory (or (plist-get spec :file) ""))))
       (if (or (null directory) (string-empty-p directory))
           "本地文件"
         (let ((abbr (abbreviate-file-name (directory-file-name directory))))
           (if (<= (length abbr) 22)
               abbr
             (let* ((parts (split-string abbr "/" t))
                    (tail (last parts 2)))
               (concat "…/" (mapconcat #'identity tail "/"))))))))
    ('url (or (plist-get spec :url) "网络流"))
    (_ "内建演示")))

(defun etaf-video-player--url-p (value)
  "Return non-nil when VALUE is an HTTP(S) URL string."
  (and (stringp value) (string-match-p "\\`https?://[^[:space:]]+\\'" value)))

(defun etaf-video-player--spec-audio-p (spec &optional info)
  "Return non-nil when SPEC (or probed INFO) designates an audio-only item."
  (and spec
       (or (plist-get spec :audio-only)
           (plist-get spec :attached-pic)
           (and info (plist-get info :audio-only))
           (let* ((target (or (plist-get spec :file) (plist-get spec :url)))
                  (clean (and (stringp target) (car (split-string target "[?#]"))))
                  (ext (and clean (file-name-extension clean))))
             (and ext (member (downcase ext) etaf-media-audio-extensions))))
       t))

(defun etaf-video-player--video-file-p (path)
  "Return non-nil when PATH is a readable file with a supported media suffix."
  (and (file-regular-p path)
       (file-readable-p path)
       (let ((ext (file-name-extension path)))
         (and ext
              (member (downcase ext)
                      (mapcar #'downcase etaf-video-player-media-extensions))))))

(defun etaf-video-player--m3u-file-p (path)
  "Return non-nil when PATH is a readable local .m3u/.m3u8 playlist."
  (and (stringp path)
       (not (etaf-video-player--url-p path))
       (file-regular-p path)
       (file-readable-p path)
       (let ((ext (file-name-extension path)))
         (and ext (member (downcase ext) etaf-video-player--m3u-extensions)))))

(defun etaf-video-player--parse-m3u (file)
  "Parse local M3U/M3U8 playlist FILE into a list of source plists."
  (let ((base-dir (file-name-directory (expand-file-name file)))
        (pending-title nil)
        (entries nil))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (while (not (eobp))
        (let ((line (string-trim (buffer-substring-no-properties
                                  (line-beginning-position) (line-end-position)))))
          (cond
           ((string-empty-p line))
           ((string-prefix-p "#EXTINF:" line)
            (when (string-match ",\\(.+\\)\\'" line)
              (setq pending-title (string-trim (match-string 1 line)))))
           ((string-prefix-p "#" line))
           ((etaf-video-player--url-p line)
            (push (append (list :url line)
                          (when pending-title (list :title pending-title)))
                  entries)
            (setq pending-title nil))
           (t
            (let ((resolved (expand-file-name line base-dir)))
              (when (and (file-readable-p resolved) (not (file-directory-p resolved)))
                (push (append (list :file resolved)
                              (when pending-title (list :title pending-title)))
                      entries)))
            (setq pending-title nil))))
        (forward-line 1)))
    (unless entries
      (user-error "No playable entries found in playlist: %s" file))
    (nreverse entries)))

(defun etaf-video-player--directory-videos (directory)
  "Return sorted readable video files in DIRECTORY, or signal `user-error'."
  (let ((files (cl-remove-if-not
                #'etaf-video-player--video-file-p
                (directory-files (expand-file-name directory) t "\\`[^.]"))))
    (unless files
      (user-error "No media files found in directory: %s" directory))
    (sort files #'string-lessp)))

(defun etaf-video-player--expand-sources (sources)
  "Expand directory and .m3u/.m3u8 entries in SOURCES into individual items."
  (cl-mapcan
   (lambda (entry)
     (let ((path (cond ((and (stringp entry) (not (etaf-video-player--url-p entry)))
                        entry)
                       ((and (consp entry) (stringp (plist-get entry :file))
                             (not (plist-member entry :kind)))
                        (plist-get entry :file)))))
       (cond
        ((and path (file-directory-p path))
         (mapcar (lambda (file) (list :file file))
                 (etaf-video-player--directory-videos path)))
        ((and path (etaf-video-player--m3u-file-p path))
         (etaf-video-player--parse-m3u path))
        (t (list entry)))))
   sources))

(defun etaf-video-player--pick-plist (plist keys)
  "Return a fresh plist containing only KEYS present in PLIST."
  (cl-loop for key in keys
           for tail = (plist-member plist key)
           when tail append (list key (cadr tail))))

(defun etaf-video-player--prepare-source (source)
  "Validate SOURCE without running ffprobe for deferred playlist entries."
  (cond
   ((or (null source)
        (and (consp source) (or (plist-member source :kind)
                                (eq (car source) :demo)
                                (plist-get source :demo))))
    (etaf-video-source-info source))
   ((etaf-video-player--url-p source)
    (list :kind 'url :url source :target source :audio-target source :unprobed t))
   ((stringp source)
    (let ((file (expand-file-name source)))
      (unless (and (file-readable-p file) (not (file-directory-p file)))
        (user-error "Video file is not readable: %S" file))
      (list :kind 'file :file file :target file :audio-target file :unprobed t)))
   ((and (consp source) (or (plist-get source :url) (plist-get source :file)))
    (let* ((url (plist-get source :url))
           (raw-file (plist-get source :file))
           (file (and (not url) (stringp raw-file) (expand-file-name raw-file)))
           (audio-url (plist-get source :audio-url))
           (proxy (plist-get source :proxy)))
      (if url
          (unless (etaf-video-player--url-p url)
            (user-error "Video URL must be http or https: %S" url))
        (unless (and file (file-readable-p file) (not (file-directory-p file)))
          (user-error "Video file is not readable: %S" raw-file)))
      (when (and audio-url (not (etaf-video-player--url-p audio-url)))
        (user-error "Video audio URL must be http or https: %S" audio-url))
      (when (and proxy (not (etaf-video-player--url-p proxy)))
        (user-error "Video proxy must be an http or https URL: %S" proxy))
      (append (if url
                  (list :kind 'url :url url :target url :audio-target (or audio-url url))
                (list :kind 'file :file file :target file :audio-target (or audio-url file)))
              (etaf-video-player--pick-plist
               source '(:title :audio-url :headers :proxy :width :height :duration :fps :audio :start))
              (list :unprobed t))))
   (t (user-error "Unsupported etaf-video source: %S" source))))

(defun etaf-video-player--probe-entry (entry)
  "Probe deferred playlist ENTRY with `etaf-video-source-info', once."
  (if (not (plist-get entry :unprobed))
      entry
    (let* ((kind (plist-get entry :kind))
           (title (plist-get entry :title))
           (probed
            (etaf-video-source-info
             (pcase kind
               ((or 'file 'url)
                (append (list (if (eq kind 'file) :file :url)
                              (plist-get entry (if (eq kind 'file) :file :url)))
                        (etaf-video-player--pick-plist
                         entry '(:audio-url :headers :proxy :start))))
               (_ entry)))))
      (if (and title (not (plist-get probed :title)))
          (append probed (list :title title))
        probed))))

(defun etaf-video-player--ensure-probed (player index)
  "Ensure playlist item INDEX in PLAYER is probed and return its spec."
  (let* ((queue (etaf-video-player--queue player))
         (entry (nth index queue)))
    (if (not (plist-get entry :unprobed))
        entry
      (let ((probed (etaf-video-player--probe-entry entry))
            (updated (copy-sequence queue)))
        (setf (nth index updated) probed)
        (etaf-set-value (etaf-video-player--player-queue-ref player) updated)
        probed))))

(defun etaf-video-player--shuffle-list (items)
  "Return a fresh Fisher-Yates permutation of list ITEMS."
  (let* ((vec (vconcat items))
         (n (length vec)))
    (cl-loop for i from (1- n) downto 1 do
             (let* ((j (random (1+ i)))
                    (tmp (aref vec i)))
               (aset vec i (aref vec j))
               (aset vec j tmp)))
    (append vec nil)))

(defun etaf-video-player--rebuild-shuffle (player &optional keep-current avoid-first)
  "Build a fresh shuffle order over PLAYER's queue."
  (let* ((count (length (etaf-video-player--queue player)))
         (order (etaf-video-player--shuffle-list (number-sequence 0 (1- count)))))
    (cond
     ((and keep-current (> count 1))
      (let ((cur (etaf-video-player--index player)))
        (setq order (cons cur (delq cur order)))))
     ((and avoid-first (> count 1) (eql (car order) avoid-first))
      (setq order (append (cdr order) (list (car order))))))
    (setf (etaf-video-player--player-shuffle-order player) order)))

(defun etaf-video-player--shuffle-step (player delta wrap)
  "Return the index DELTA steps (+1 or -1) from current in shuffle order."
  (let* ((count (length (etaf-video-player--queue player)))
         (current (etaf-video-player--index player))
         (order (etaf-video-player--player-shuffle-order player)))
    (unless (and (= (length order) count) (memq current order))
      (setq order (etaf-video-player--rebuild-shuffle player t)))
    (let* ((pos (cl-position current order))
           (next-pos (+ pos delta)))
      (cond
       ((and (<= 0 next-pos) (< next-pos count)) (nth next-pos order))
       (wrap
        (let ((fresh (etaf-video-player--rebuild-shuffle player nil current)))
          (if (< delta 0) (car (last fresh)) (car fresh))))
       (t nil)))))

(defun etaf-video-player--caption-row-p (player)
  "Return non-nil when PLAYER reserves a bottom stage row for text captions."
  (and (etaf-video-player--subtitle-on player)
       (or (etaf-video-player--spec-audio-p
            (etaf-video-player--spec player)
            (etaf-value (etaf-video-player--player-media-ref player)))
           (not (etaf-video-player--mpv-p player)))))

(defun etaf-video-player--status-kind (state)
  "Return semantic status symbol for STATE."
  (cond ((plist-get state :error) 'error)
        ((plist-get state :ended) 'ended)
        ((plist-get state :buffering) 'buffering)
        ((plist-get state :playing) 'playing)
        (t 'paused)))

(defun etaf-video-player--hud (state)
  "Return the one-line status badge label for STATE."
  (pcase (etaf-video-player--status-kind state)
    ('error "✕ 出错")
    ('ended "已结束")
    ('buffering "◌ 缓冲中")
    ('playing "● 播放中")
    (_ "已暂停")))

(defun etaf-video-player--parse-mpv-tracks (raw-tracks &optional primary-sid)
  "Convert libmpv `track-list' node list RAW-TRACKS into normalized plists.
When PRIMARY-SID is an integer, only that subtitle id is marked `:selected'."
  (cl-loop for tr in raw-tracks
           for type-str = (cdr (assoc "type" tr))
           when (member type-str '("audio" "sub"))
           collect
           (let* ((id (cdr (assoc "id" tr)))
                  (is-sub (equal type-str "sub"))
                  (sel (if (and is-sub (integerp primary-sid))
                           (eql id primary-sid)
                         (and (cdr (assoc "selected" tr))
                              (or (not is-sub)
                                  (not (eql (cdr (assoc "main-selection" tr)) 1)))))))
             (list :id id
                   :type (if is-sub 'sub 'audio)
                   :lang (cdr (assoc "lang" tr))
                   :title (cdr (assoc "title" tr))
                   :codec (cdr (assoc "codec" tr))
                   :external (and (cdr (assoc "external" tr)) t)
                   :selected (and sel t)))))

(defun etaf-video-player--parse-mpv-chapters (raw-chapters duration)
  "Convert libmpv `chapter-list' node list RAW-CHAPTERS into normalized plists."
  (let ((count (length raw-chapters)))
    (cl-loop for idx from 0 below count
             for ch = (nth idx raw-chapters)
             for start = (float (or (cdr (assoc "time" ch)) 0.0))
             for next-start = (if (< (1+ idx) count)
                                  (float (or (cdr (assoc "time" (nth (1+ idx) raw-chapters))) start))
                                (float (or duration start)))
             for title = (or (cdr (assoc "title" ch)) (format "第 %d 章" (1+ idx)))
             collect (list :index idx :title (string-trim title)
                           :start start :end next-start))))

(defun etaf-video-player--active-chapters (player)
  "Return the active chapter list for PLAYER (libmpv live or ffprobe)."
  (or (etaf-value (etaf-video-player--player-chapters-ref player))
      (plist-get (etaf-value (etaf-video-player--player-media-ref player)) :chapters)))

(defun etaf-video-player--subtitle-display-text (player position)
  "Return the subtitle line PLAYER shows at POSITION on the ffmpeg backend."
  (let ((vec (etaf-video-player--player-subtitle-vec player)))
    (if (and vec (etaf-video-player--caption-row-p player))
        (or (etaf-video-player-subtitle-text-at
             vec (+ (or position 0) (etaf-video-player--subtitle-offset player)))
            "")
      "")))

(defun etaf-video-player--player-set-subtitle (player cues file)
  "Install CUES from FILE into PLAYER; empty or nil CUES clears the track."
  (let ((vec (and cues (> (length cues) 0) (vconcat cues))))
    (setf (etaf-video-player--player-subtitle-vec player) vec
          (etaf-video-player--player-subtitle-text player) nil)
    (etaf-batch
      (etaf-set-value (etaf-video-player--player-subtitle-file-ref player) (and vec file))
      (etaf-set-value (etaf-video-player--player-subtitle-offset-ref player) 0.0)
      (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) (and vec t)))))

(defun etaf-video-player--player-adopt-subtitle (player spec)
  "Load matching subtitle beside SPEC and record all sibling subtitle tracks."
  (let* ((file (and (eq (plist-get spec :kind) 'file) (plist-get spec :file)))
         (tracks (and file (etaf-video-player-media-subtitles-for file)))
         (chosen (or (and file (etaf-video-player-subtitle-beside file))
                     (car tracks)))
         (cues (and chosen
                    (condition-case _err
                        (etaf-video-player-subtitle-parse chosen)
                      (etaf-video-player-subtitle-error nil)))))
    (etaf-set-value (etaf-video-player--player-subtitle-tracks-ref player) tracks)
    (etaf-video-player--player-set-subtitle player cues chosen)))

(defun etaf-video-player--player-source-file (player)
  "Return the local file PLAYER is watching, or nil."
  (let ((spec (etaf-video-player--spec player)))
    (and (eq (plist-get spec :kind) 'file) (plist-get spec :file))))

(defun etaf-video-player--player-record-position (player state &optional force)
  "Save PLAYER's playback position from STATE (throttled unless FORCE)."
  (when-let* ((file (etaf-video-player--player-source-file player)))
    (let ((now (float-time))
          (position (or (plist-get state :position) 0)))
      (when (and (numberp position)
                 (>= position 0)
                 (or force
                     (and (> position 0)
                          (>= (- now (or (etaf-video-player--player-history-at player) 0))
                              etaf-video-player--history-interval))))
        (setf (etaf-video-player--player-history-at player) now)
        (etaf-video-player-history-record file position (plist-get state :duration))))))

(defun etaf-video-player--resume-position (spec)
  "Return a useful saved resume position for SPEC, or nil."
  (when (and (eq (plist-get spec :kind) 'file)
             (not (plist-member spec :start)))
    (when-let* ((file (plist-get spec :file))
                (record (etaf-video-player-history-position file))
                (position (car record))
                ((numberp position))
                ((> position etaf-video-player--resume-min-seconds)))
      (let ((duration (or (plist-get spec :duration) (cdr record))))
        (when (or (not (numberp duration))
                  (<= duration 0)
                  (< position (- duration etaf-video-player--resume-end-margin)))
          position)))))

(defun etaf-video-player--scrubbing-p (player &optional kind)
  "Return non-nil while PLAYER is actively scrubbing KIND (`seek' or `volume')."
  (let ((entry (etaf-video-player--player-scrubbing player)))
    (and (consp entry)
         (or (null kind) (eq (car entry) kind))
         (< (- (float-time) (cdr entry)) 3.0))))

(defun etaf-video-player--context-line (player position)
  "Return the left context-footer string for PLAYER at POSITION."
  (let* ((now (float-time))
         (flash (etaf-video-player--player-flash player)))
    (if (and flash (< now (cdr flash)))
        (car flash)
      (when flash (setf (etaf-video-player--player-flash player) nil))
      (let* ((ch (etaf-video-player-media-chapter-at
                  (etaf-video-player--active-chapters player) position))
             (ab (etaf-value (etaf-video-player--player-ab-ref player)))
             (ab-str (cond ((and (car ab) (cdr ab))
                            (format "A-B %s–%s"
                                    (etaf-video-player--clock (car ab))
                                    (etaf-video-player--clock (cdr ab))))
                           ((car ab)
                            (format "A 点 %s" (etaf-video-player--clock (car ab))))))
             (ch-str (when ch
                       (format "章节 %02d：%s" (1+ (plist-get ch :index))
                               (plist-get ch :title)))))
        (cond ((and ch-str ab-str) (format "%s · %s" ch-str ab-str))
              (ch-str ch-str)
              (ab-str (format "区间循环：%s" ab-str))
              (t (etaf-video-player--source-label (etaf-video-player--spec player))))))))

(defun etaf-video-player--duration-label (player position total)
  "Format the right timeline clock (total duration or remaining time)."
  (if (and (etaf-video-player--player-show-remaining player)
           (numberp total) (> total 0))
      (format "-%s" (etaf-video-player--clock (max 0 (- total (or position 0)))))
    (etaf-video-player--clock total)))

(defun etaf-video-player--sampled-fps (player state)
  "Update PLAYER's presented frame rate sample from STATE and return it."
  (let* ((now (float-time))
         (presented (plist-get state :presented))
         (sample (etaf-video-player--player-sample player))
         (fps (or (etaf-video-player--player-sample-fps player) 0.0)))
    (when (or (null sample) (>= (- now (car sample)) 0.5))
      (when sample
        (setq fps (/ (float (- presented (cdr sample)))
                     (max 0.001 (- now (car sample))))))
      (setf (etaf-video-player--player-sample player) (cons now presented)
            (etaf-video-player--player-sample-fps player) fps))
    fps))

(defun etaf-video-player--reset-track-picture-state (player)
  "Reset per-track A-B, audio delay and transform refs for PLAYER."
  (etaf-batch
    (etaf-set-value (etaf-video-player--player-ab-ref player) nil)
    (etaf-set-value (etaf-video-player--player-audio-delay-ref player) 0.0)
    (etaf-set-value (etaf-video-player--player-subtitle-scale-ref player) 1.0)
    (etaf-set-value (etaf-video-player--player-rotate-ref player) 0)
    (etaf-set-value (etaf-video-player--player-mirror-ref player) nil)
    (etaf-set-value (etaf-video-player--player-deint-ref player) nil)
    (etaf-set-value (etaf-video-player--player-brightness-ref player) 0)
    (etaf-set-value (etaf-video-player--player-contrast-ref player) 0)
    (etaf-set-value (etaf-video-player--player-saturation-ref player) 0)))

(defun etaf-video-player--playlist-entries (queue)
  "Return display entries for QUEUE with optional watched progress markers."
  (cl-loop for position from 0
           for item in queue
           for file = (and (eq (plist-get item :kind) 'file) (plist-get item :file))
           for rec = (and file (etaf-video-player-history-position file))
           for watched = (when (and rec (numberp (car rec)) (numberp (cdr rec)) (> (cdr rec) 0))
                           (let ((pct (min 100 (round (* 100.0 (/ (float (car rec)) (cdr rec)))))))
                             (when (>= pct 5)
                               (if (>= pct 95) "已看完" (format "%d%%" pct)))))
           collect (cons position
                         (list :title (etaf-video-player--title item)
                               :subtitle (etaf-video-player--source-label item)
                               :duration (etaf-video-player--clock (plist-get item :duration))
                               :watched watched))))

(defun etaf-video-player--queue-summary (queue index)
  "Return the bottom summary label for QUEUE at INDEX."
  (let ((count (length queue))
        (total (cl-loop for item in queue
                        for d = (plist-get item :duration)
                        when (numberp d) sum d)))
    (if (> total 0)
        (format "%d/%d · %s" (1+ index) count (etaf-video-player--clock total))
      (format "%d/%d" (1+ index) count))))

(defun etaf-video-player--details-canvas (columns rows frame mode &optional backend)
  "Return the canvas rows for COLUMNS by ROWS on FRAME in MODE.
Optional BACKEND names the active backend (`gpu', `kitty' or `image')."
  (let* ((caps (etaf-display-capabilities frame))
         (graphic (plist-get caps :graphic))
         (kitty (plist-get caps :kitty))
         (pixel-stream (plist-get caps :pixel-stream))
         (effective (if (and (eq mode 'image) (not pixel-stream)) 'ascii mode))
         (gpu-p (and (eq effective 'image) graphic
                     (or (eq backend 'gpu)
                         (and (null backend)
                              (boundp 'etaf-video-render-backend)
                              (memq etaf-video-render-backend '(gpu auto))
                              (fboundp 'etaf-video-gpu-available-p)
                              (etaf-video-gpu-available-p)))))
         (kitty-p (and (eq effective 'image) (not gpu-p)
                       (or (eq backend 'kitty) kitty)))
         (ratio (or etaf-video-player-device-pixel-ratio
                    (and graphic (fboundp 'frame-scale-factor)
                         (frame-scale-factor frame)))))
    (list (cons "渲染" (cond (gpu-p "图像 (GPU 零拷贝)")
                             (kitty-p "图像 (Kitty 像素流)")
                             ((eq effective 'image) "图像")
                             ((eq effective 'ascii) "字符")
                             ((eq effective 'color) "彩色字符")
                             (t (format "%s" effective))))
          (cons "画布" (format "%d × %d 格" columns rows))
          (cons "倍率" (cond ((not (eq effective 'image)) "—")
                             (gpu-p (if (numberp ratio) (format "%gx (Retina GPU)" ratio) "原生 GPU"))
                             ((numberp ratio) (format "%gx" ratio))
                             (t "自动")))
          (cons "帧率上限" (if gpu-p "源帧率 (GPU 直通)"
                             (format "%d fps" etaf-video-player-display-fps))))))

(defun etaf-video-player--initial-drawers (layout count)
  "Return (LEFT-OPEN . RIGHT-OPEN) for requested LAYOUT and queue COUNT."
  (pcase (or layout etaf-video-player-default-layout)
    ('theater '(nil . nil))
    ('studio '(t . t))
    ('media '(t . nil))
    (_ (if (> count 1) '(t . nil) '(nil . nil)))))

(defun etaf-video-player--parse-time-input (input &optional position duration)
  "Parse INPUT into seconds: `SS', `MM:SS', `H:MM:SS', `50%' or `+15'/`-10'."
  (let ((s (string-trim (format "%s" input))))
    (cond
     ((string-match "\\`\\([0-9]+\\(?:\\.[0-9]+\\)?\\)%\\'" s)
      (let ((pct (string-to-number (match-string 1 s))))
        (unless (and (numberp duration) (> duration 0))
          (user-error "Cannot jump by percentage when duration is unknown"))
        (* duration (/ (max 0.0 (min 100.0 pct)) 100.0))))
     ((string-match "\\`\\([+-]\\)\\(.+\\)\\'" s)
      (let* ((sign (if (string= (match-string 1 s) "-") -1 1))
             (mag (etaf-video-player--parse-time-input (match-string 2 s))))
        (max 0.0 (+ (or position 0.0) (* sign mag)))))
     ((string-match "\\`\\([0-9]+\\):\\([0-9]+\\):\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\'" s)
      (+ (* 3600 (string-to-number (match-string 1 s)))
         (* 60 (string-to-number (match-string 2 s)))
         (string-to-number (match-string 3 s))))
     ((string-match "\\`\\([0-9]+\\):\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\'" s)
      (+ (* 60 (string-to-number (match-string 1 s)))
         (string-to-number (match-string 2 s))))
     ((string-match "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\'" s)
      (string-to-number s))
     (t (user-error "Invalid time (use SS, MM:SS, H:MM:SS, 50%% or +15/-10): %s" s)))))

(defun etaf-video-player--screenshot-http-args (spec)
  "Return ffmpeg/ffprobe HTTP input arguments for stream SPEC."
  (when (eq (plist-get spec :kind) 'url)
    (let* ((headers (plist-get spec :headers))
           (proxy (plist-get spec :proxy))
           (pairs (cond ((stringp headers)
                         (cl-loop for line in (split-string headers "\r\n" t)
                                  when (string-match "\\`\\([^:]+\\):[ \t]*\\(.*\\)\\'" line)
                                  collect (cons (match-string 1 line) (match-string 2 line))))
                        ((hash-table-p headers)
                         (let (out)
                           (maphash (lambda (k v) (push (cons (format "%s" k) (format "%s" v)) out))
                                    headers)
                           (nreverse out)))
                        ((listp headers) headers)))
           user-agent rest)
      (dolist (pair pairs)
        (when (consp pair)
          (if (string= (downcase (car pair)) "user-agent")
              (setq user-agent (cdr pair))
            (push pair rest))))
      (append (when user-agent (list "-user_agent" user-agent))
              (when rest
                (list "-headers"
                      (mapconcat (lambda (p) (format "%s: %s\r\n" (car p) (cdr p)))
                                 (nreverse rest) "")))
              (when (and (stringp proxy) (not (string-empty-p proxy)))
                (list "-http_proxy" proxy))))))

(defun etaf-video-player--screenshot-output (spec)
  "Return a non-colliding default PNG path for SPEC's current frame."
  (let* ((file-p (eq (plist-get spec :kind) 'file))
         (base (if file-p (file-name-base (plist-get spec :file)) "stream"))
         (dir (if file-p (file-name-directory (plist-get spec :file))
                temporary-file-directory))
         (stamp (format-time-string "%Y%m%d-%H%M%S"))
         (candidate (expand-file-name (format "%s-%s.png" base stamp) dir))
         (suffix 1))
    (while (file-exists-p candidate)
      (setq candidate (expand-file-name (format "%s-%s-%d.png" base stamp suffix) dir)
            suffix (1+ suffix)))
    candidate))

(cl-defun etaf-video-player--player-create
    (queue &key initial-spec welcome speed audio volume columns rows index loop shuffle mode
           left-open right-open pip-view-fn pip-title-fn pip-theme-fn
           on-pip-close on-pip-return)
  "Create a player for QUEUE, or the Welcome screen when WELCOME is non-nil."
  (let* ((idx (or index 0))
         (spec (unless welcome (or initial-spec (nth idx queue))))
         (mode (or mode etaf-video-player-render-style))
         (init-engine (if (and (not welcome)
                               (not (eq (plist-get spec :kind) 'demo))
                               (eq mode 'image)
                               (plist-get (etaf-display-capabilities) :graphic)
                               (not (eq etaf-video-engine 'ffmpeg))
                               (etaf-video-mpv-available-p))
                          'mpv
                        'ffmpeg))
         (handle (make-symbol "etaf-video-player"))
         (pip-handle (make-symbol "etaf-video-player-pip"))
         (player-box (list nil))
         (watch (etaf-media-watch-create
                 :handle handle
                 :pip-handle pip-handle
                 :pip-id etaf-video-player--pip-id
                 :speeds etaf-video-player--speeds
                 :speed (or speed 1)
                 :volume (or volume 100)
                 :audio (and audio t)
                 :interval etaf-video-player--hud-interval
                 :save-interval etaf-video-player--history-interval
                 :time-ref etaf-video-player--time-ref
                 :duration-ref etaf-video-player--duration-ref
                 :cinema-time-ref etaf-video-player--cinema-time-ref
                 :pip-time-ref etaf-video-player--pip-time-ref
                 :subtitle-ref etaf-video-player--subtitle-ref
                 :pip-subtitle-ref etaf-video-player--pip-subtitle-ref
                 :status-ref nil
                 :subtitle-fn
                 (lambda (pos)
                   (if-let* ((p (car player-box))
                             ((not (etaf-video-player--player-welcome p))))
                       (let ((line (etaf-video-player--subtitle-display-text p pos)))
                         (setf (etaf-video-player--player-subtitle-text p) line)
                         line)
                     ""))
                 :pip-view-fn (when pip-view-fn
                                (lambda (w) (funcall pip-view-fn (car player-box) w)))
                 :pip-title-fn (when pip-title-fn
                                 (lambda () (funcall pip-title-fn (car player-box))))
                 :pip-theme-fn pip-theme-fn
                 :on-pip-close (when on-pip-close
                                 (lambda (_w) (funcall on-pip-close (car player-box))))
                 :on-pip-return (when on-pip-return
                                  (lambda (_w) (funcall on-pip-return (car player-box))))))
         (player
          (etaf-video-player--player--make
           :handle handle :pip-handle pip-handle :watch watch :welcome (and welcome t)
           :spec-ref (etaf-ref spec) :queue-ref (etaf-ref queue) :index-ref (etaf-ref idx)
           :columns-ref (etaf-ref columns) :rows-ref (etaf-ref rows) :mode-ref (etaf-ref mode)
           :theme-ref (etaf-ref (etaf-video-player-theme-defaults))
           :layout-ref (etaf-ref nil :test #'equal) :stage-ref (etaf-ref nil :test #'equal)
           :subtitle-on-ref (etaf-ref nil) :left-open-ref (etaf-ref (and left-open t))
           :right-open-ref (etaf-ref (and right-open t))
           :aspect-ref (etaf-ref 'auto :test #'equal)
           :pip-active-ref (etaf-media-watch-ref watch :pip-active)
           :fullscreen-ref (etaf-media-watch-ref watch :fullscreen)
           :speed-ref (etaf-media-watch-ref watch :speed)
           :audio-ref (etaf-media-watch-ref watch :audio)
           :volume-ref (etaf-media-watch-ref watch :volume)
           :loop-ref (etaf-ref (or loop 'none)) :shuffle-ref (etaf-ref (and shuffle t))
           :playing-ref (etaf-media-watch-ref watch :playing)
           :progress-ref (etaf-media-watch-ref watch :progress)
           :status-kind-ref (etaf-ref 'paused) :ab-ref (etaf-ref nil :test #'equal)
           :media-ref (etaf-ref nil :test #'equal) :chapters-ref (etaf-ref nil :test #'equal)
           :active-chapter-ref (etaf-ref nil) :bookmarks-ref (etaf-ref nil :test #'equal)
           :history-ref (etaf-ref (etaf-video-player-history-recent 40) :test #'equal)
           :left-tab-ref (etaf-ref 'queue) :right-tab-ref (etaf-ref 'controls)
           :queue-filter-ref (etaf-ref "") :subtitle-file-ref (etaf-ref nil)
           :subtitle-tracks-ref (etaf-ref nil :test #'equal)
           :subtitle-offset-ref (etaf-ref 0.0) :subtitle-scale-ref (etaf-ref 1.0)
           :secondary-sid-ref (etaf-ref nil) :engine-ref (etaf-ref init-engine)
           :backend-ref (etaf-ref (when (and (eq init-engine 'mpv)
                                             (fboundp 'etaf-video-gpu-available-p)
                                             (etaf-video-gpu-available-p)
                                             (memq etaf-video-render-backend '(gpu auto)))
                                    'gpu))
           :hwdec-ref (etaf-ref nil :test #'equal) :tracks-ref (etaf-ref nil :test #'equal)
           :audio-delay-ref (etaf-ref 0.0) :stop-after-ref (etaf-ref nil)
           :rotate-ref (etaf-ref 0) :mirror-ref (etaf-ref nil) :deint-ref (etaf-ref nil)
           :brightness-ref (etaf-ref 0) :contrast-ref (etaf-ref 0) :saturation-ref (etaf-ref 0)
           :hud-text "已暂停" :clock-text "00:00"
           :duration-text (etaf-video-player--clock (and spec (plist-get spec :duration)))
           :volume-text (format "%d%%" (round (or volume 100)))
           :context-text (if spec (etaf-video-player--source-label spec) "就绪"))))
    (setcar player-box player)
    (when (and shuffle queue)
      (etaf-video-player--rebuild-shuffle player t))
    player))

(provide 'etaf-video-player-model)
;;; etaf-video-player-model.el ends here
