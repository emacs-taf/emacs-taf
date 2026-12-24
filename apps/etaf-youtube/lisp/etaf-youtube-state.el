;;; etaf-youtube-state.el --- Core state, formatting, and safe wrappers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared constants, formatting and timestamp/chapter parsers, reactive plist
;; accessors, async request tokens, session creation, state projection,
;; layout/appearance toggles, and typed ETAF runtime/video/store wrappers for
;; `etaf-youtube'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-images)
(require 'etaf-youtube-service)
(require 'etaf-youtube-store)

(defvar etaf-youtube-player-handle 'etaf-youtube-player
  "Base handle name registered by the mounted video Component.")

(defvar etaf-youtube-search-ref 'etaf-youtube-search-field
  "Ref of the top bar search field, used by the application's focus key.")

(defconst etaf-youtube-region-shell 'etaf-youtube-region-shell
  "Region id of the whole application shell.")

(defconst etaf-youtube-region-sidebar 'etaf-youtube-region-sidebar
  "Region id of the navigation sidebar, expanded or as the icon rail.")

(defconst etaf-youtube-region-content 'etaf-youtube-region-content
  "Region id of the scrollable content area.")

(defconst etaf-youtube-region-comments 'etaf-youtube-region-comments
  "Region id of the watch page comment section.")

(defconst etaf-youtube--quality-levels '(2160 1440 1080 720 480 360 240 144)
  "Video heights a quality choice may name, from high to low.")

(defconst etaf-youtube--speeds '(0.5 0.75 1 1.25 1.5 1.75 2)
  "Standard playback speed presets.")

(defconst etaf-youtube--resume-interval 15
  "Position change in seconds that persists a new resume point.")

(defconst etaf-youtube--resume-end-margin 15
  "Seconds before the end where a stored resume point is not restored.")

(defconst etaf-youtube--feed-views
  '(home shorts subscriptions history playlists watch-later liked live)
  "Routes that read one of the account's feed lists.")

(defconst etaf-youtube--hud-time-ref 'yt-watch-time)
(defconst etaf-youtube--hud-duration-ref 'yt-watch-duration)
(defconst etaf-youtube--hud-cinema-time-ref 'yt-watch-cinema-time)
(defconst etaf-youtube--hud-progress-fill-ref 'yt-watch-progress-fill)
(defconst etaf-youtube--hud-subtitle-ref 'yt-watch-subtitle)
(defconst etaf-youtube--hud-status-ref 'yt-watch-status)
(defconst etaf-youtube--hud-spinner-ref 'yt-watch-spinner)
(defconst etaf-youtube--pip-id 'etaf-youtube
  "Shared `etaf-pip' host identifier for YouTube.")
(defconst etaf-youtube--pip-time-ref 'yt-pip-time)
(defconst etaf-youtube--pip-subtitle-ref 'yt-pip-subtitle)
(defconst etaf-youtube--pip-progress-fill-ref 'yt-pip-progress-fill)

(defconst etaf-youtube--spinner-frames
  ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"]
  "Braille spinner glyphs rotated in place during loading and buffering.")

;;; ---------------------------------------------------------------------------
;;; Typed safe wrappers (zero silent error swallowers)
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--video-state (handle)
  "Return mounted video state plist for HANDLE, or nil when unmounted."
  (when (and handle (symbolp handle))
    (condition-case nil
        (etaf-video-state handle)
      (user-error nil))))

(defun etaf-youtube--video-call (handle fn &rest args)
  "Invoke video control FN on mounted HANDLE with ARGS."
  (when (and handle (symbolp handle))
    (condition-case nil
        (apply fn handle args)
      (user-error nil))))

(defun etaf-youtube--store-get-setting (store name)
  "Read STORE setting NAME safely, returning nil on SQLite errors."
  (when store
    (condition-case nil
        (etaf-youtube-store-setting store name)
      ((etaf-db-error sqlite-error file-error) nil))))

(defun etaf-youtube--store-put-setting (store name value)
  "Write STORE setting NAME to VALUE safely, ignoring SQLite errors."
  (when store
    (condition-case nil
        (etaf-youtube-store-set-setting store name value)
      ((etaf-db-error sqlite-error file-error) nil))))

(defun etaf-youtube--store-get-resume (store video-id)
  "Read STORE resume position for VIDEO-ID safely, returning nil on errors."
  (when (and store video-id)
    (condition-case nil
        (etaf-youtube-store-resume store video-id)
      ((etaf-db-error sqlite-error file-error) nil))))

(defun etaf-youtube--store-put-resume (store video-id position)
  "Write STORE resume POSITION for VIDEO-ID safely."
  (when (and store video-id (numberp position) (>= position 0))
    (condition-case nil
        (etaf-youtube-store-record-resume store video-id position)
      ((etaf-db-error sqlite-error file-error) nil))))

(defun etaf-youtube--runtime-viewport (runtime)
  "Return viewport cons for mounted RUNTIME, or nil."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (condition-case nil
        (etaf-runtime-viewport runtime)
      (etaf-runtime-error nil))))

(defun etaf-youtube--runtime-metrics (runtime)
  "Return display metrics plist for mounted RUNTIME, or nil."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (condition-case nil
        (etaf-display-metrics runtime)
      (etaf-runtime-error nil))))

(defun etaf-youtube--runtime-update-hosts (runtime updates)
  "Push Retained Host UPDATES to mounted RUNTIME."
  (when (and runtime updates (etaf-runtime-mounted-p runtime))
    (condition-case nil
        (etaf-runtime-update-host-contents runtime updates)
      (etaf-runtime-error nil))))

(defun etaf-youtube--runtime-flush (runtime)
  "Flush pending updates on mounted RUNTIME."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (condition-case nil
        (etaf-runtime-flush runtime)
      (etaf-runtime-error nil))))

;;; ---------------------------------------------------------------------------
;;; Formatting & timestamp/chapter helpers
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--clock (seconds)
  "Format SECONDS as `MM:SS' or `H:MM:SS'."
  (let ((secs (max 0 (round (or seconds 0)))))
    (if (>= secs 3600)
        (format "%d:%02d:%02d" (/ secs 3600) (/ (% secs 3600) 60) (% secs 60))
      (format "%02d:%02d" (/ secs 60) (% secs 60)))))

(defun etaf-youtube--nonempty-string (value)
  "Return VALUE when it is a non-empty string, otherwise nil."
  (and (stringp value) (not (string-empty-p (string-trim value))) value))

(defun etaf-youtube--parse-duration-seconds (value)
  "Parse DURATION VALUE (number or `MM:SS'/`H:MM:SS' string) to seconds."
  (save-match-data
    (cond
     ((numberp value) (max 0 (round value)))
     ((stringp value)
      (let ((tr (string-trim value)))
        (cond
         ((string-match "\\`\\([0-9]+\\):\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\)\\'" tr)
          (+ (* 3600 (string-to-number (match-string 1 tr)))
             (* 60 (string-to-number (match-string 2 tr)))
             (string-to-number (match-string 3 tr))))
         ((string-match "\\`\\([0-9]+\\):\\([0-9]\\{2\\}\\)\\'" tr)
          (+ (* 60 (string-to-number (match-string 1 tr)))
             (string-to-number (match-string 2 tr))))
         (t 0))))
     (t 0))))

(defun etaf-youtube--extract-timestamps (text)
  "Extract unique `(SECONDS . LABEL)' timestamp markers from TEXT."
  (when (and (stringp text) (not (string-empty-p text)))
    (save-match-data
      (let ((pos 0)
            (seen (make-hash-table :test #'eql))
            (out nil)
            (re "\\(?:^\\|[^0-9:]\\)\\(\\(?:[0-9]+:\\)?[0-9]\\{1,2\\}:[0-5][0-9]\\)\\(?:$\\|[^0-9:]\\)"))
        (while (and (< pos (length text)) (string-match re text pos))
          (let* ((tok (match-string 1 text))
                 (end (match-end 1))
                 (sec (etaf-youtube--parse-duration-seconds tok)))
            (setq pos (max (1+ pos) end))
            (unless (gethash sec seen)
              (puthash sec t seen)
              (push (cons sec tok) out))))
        (nreverse out)))))

(defun etaf-youtube--chapters-from-description (description)
  "Parse YouTube-style timestamp chapter lines from DESCRIPTION."
  (when (and (stringp description) (not (string-empty-p description)))
    (let ((chapters nil)
          (re "\\`\\(\\(?:[0-9]+:\\)?[0-9]\\{1,2\\}:[0-5][0-9]\\)[ \t\\-–—:|]+\\(.+\\)\\'"))
      (dolist (line (split-string description "\n"))
        (let ((trimmed (string-trim line)))
          (when (string-match re trimmed)
            (let ((start (etaf-youtube--parse-duration-seconds (match-string 1 trimmed)))
                  (title (string-trim (match-string 2 trimmed))))
              (unless (string-empty-p title)
                (push (list :start start :title title) chapters))))))
      (when (>= (length chapters) 2)
        (sort (nreverse chapters)
              (lambda (a b) (< (plist-get a :start) (plist-get b :start))))))))

;;; ---------------------------------------------------------------------------
;;; Accessors & async tokens
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--set (app key value)
  "Set APP's KEY to VALUE, mutating the shared plist in place."
  (if (etaf-ref-p (plist-get app key))
      (setf (etaf-value (plist-get app key)) value)
    (setf (plist-get app key) value))
  value)

(defun etaf-youtube--read (app key)
  "Return APP's KEY value, following the ref when there is one."
  (let ((value (plist-get app key)))
    (if (etaf-ref-p value) (etaf-value value) value)))

(defun etaf-youtube--write (app key value)
  "Set APP's KEY to VALUE, following the ref when there is one."
  (etaf-youtube--set app key value))

(defun etaf-youtube--next-token (app key)
  "Return a fresh request token for APP's KEY."
  (let* ((tokens (plist-get app :tokens))
         (token (1+ (or (gethash key tokens) 0))))
    (puthash key token tokens)
    token))

(defun etaf-youtube--current-p (app key token)
  "Return non-nil when TOKEN is APP's newest token for KEY."
  (= token (or (gethash key (plist-get app :tokens)) 0)))

(defun etaf-youtube--dismiss-note (app)
  "Clear APP's transient toast notification."
  (when-let* ((timer (plist-get app :toast-timer)))
    (cancel-timer timer)
    (etaf-youtube--set app :toast-timer nil))
  (etaf-youtube--write app :message nil))

(defun etaf-youtube--note (app text &optional variant sticky)
  "Show TEXT as APP's transient message with VARIANT styling.
Auto-dismisses after 4.5s unless STICKY is non-nil (for warnings/errors)."
  (when-let* ((timer (plist-get app :toast-timer)))
    (cancel-timer timer)
    (etaf-youtube--set app :toast-timer nil))
  (let* ((var (or variant 'info))
         (stamp (float-time))
         (msg (list :text text :variant var :at stamp)))
    (etaf-youtube--write app :message msg)
    (unless (or sticky (memq var '(warning danger)))
      (etaf-youtube--set
       app :toast-timer
       (run-at-time
        4.5 nil
        (lambda ()
          (when (equal (plist-get (etaf-youtube--read app :message) :at) stamp)
            (etaf-youtube--set app :toast-timer nil)
            (etaf-youtube--write app :message nil))))))))

(defun etaf-youtube--request (app key args callback)
  "Run backend ARGS for APP under KEY and call CALLBACK with the result."
  (let ((token (etaf-youtube--next-token app key)))
    (etaf-youtube-service-call
     (plist-get app :service) args
     (lambda (result)
       (when (etaf-youtube--current-p app key token)
         (condition-case err
             (funcall callback result)
           (error
            (etaf-youtube--note app (error-message-string err) 'danger)))))
     key)))

(defun etaf-youtube--request-token (app key args callback)
  "Run ARGS and call CALLBACK with (RESULT TOKEN)."
  (let ((token (etaf-youtube--next-token app key)))
    (etaf-youtube-service-call
     (plist-get app :service) args
     (lambda (result)
       (condition-case err
           (funcall callback result token)
         (error
          (etaf-youtube--note app (error-message-string err) 'danger))))
     key)))

(defun etaf-youtube--apply-account (app result)
  "Record the account RESULT in APP."
  (if (eq (plist-get result :status) 'ok)
      (etaf-youtube--write app :account (plist-get result :value))
    (etaf-youtube--write app :account
                         (list :ok nil
                               :message (or (plist-get result :message)
                                            "Could not read the account")))))

;;; ---------------------------------------------------------------------------
;;; Session creation & state projection
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--setting-number (store name default)
  "Return STORE's numeric setting NAME, or DEFAULT."
  (let ((text (etaf-youtube--store-get-setting store name)))
    (if (and (stringp text) (string-match-p "\\`-?[0-9.]+\\'" text))
        (string-to-number text)
      default)))

(defun etaf-youtube--setting-bool (store name default)
  "Return STORE's boolean setting NAME, or DEFAULT."
  (let ((text (etaf-youtube--store-get-setting store name)))
    (cond
     ((equal text "t") t)
     ((equal text "nil") nil)
     (t default))))

(defun etaf-youtube--make-watch (app-box handle pip-handle store)
  "Create the active 4Hz `etaf-media-watch' controller for YouTube playback."
  (etaf-media-watch-create
   :handle handle :pip-handle pip-handle :pip-id etaf-youtube--pip-id
   :speeds etaf-youtube--speeds
   :speed (etaf-youtube--setting-number store "speed" 1)
   :volume (etaf-youtube--setting-number store "volume" 100)
   :audio t
   :interval 0.25
   :save-interval etaf-youtube--resume-interval
   :time-ref etaf-youtube--hud-time-ref
   :duration-ref etaf-youtube--hud-duration-ref
   :cinema-time-ref etaf-youtube--hud-cinema-time-ref
   :pip-time-ref etaf-youtube--pip-time-ref
   :subtitle-ref etaf-youtube--hud-subtitle-ref
   :pip-subtitle-ref etaf-youtube--pip-subtitle-ref
   :status-ref etaf-youtube--hud-status-ref
   :subtitle-fn
   (lambda (pos)
     (if-let* ((app (car app-box)))
         (let ((txt (or (etaf-youtube--caption-text-at app pos) "")))
           (etaf-youtube--set app :live-subtitle-text txt)
           txt)
       ""))
   :status-fn
   (lambda (_w _pos _dur _buf)
     (if-let* ((app (car app-box)))
         (or (plist-get app :live-status-text) "")
       ""))
   :pip-view-fn
   (lambda (w)
     (when-let* ((app (car app-box))
                 (fn (plist-get app :pip-view-fn)))
       (funcall fn app w)))
   :pip-title-fn
   (lambda ()
     (if-let* ((app (car app-box)))
         (or (plist-get (etaf-youtube--read app :video) :title)
             (plist-get (etaf-youtube--read app :media) :title)
             "YouTube 画中画")
       "YouTube 画中画"))
   :pip-theme-fn
   (lambda ()
     (when-let* ((app (car app-box))
                 (fn (plist-get app :pip-theme-fn)))
       (funcall fn app)))
   :on-pip-close
   (lambda (_w)
     (when-let* ((app (car app-box))
                 (fn (plist-get app :on-pip-close)))
       (funcall fn app)))
   :on-pip-return
   (lambda (_w)
     (when-let* ((app (car app-box))
                 (fn (plist-get app :on-pip-return)))
       (funcall fn app)))))

(defun etaf-youtube--initial-watch-slots (watch store handle pip-handle)
  "Return initial Watch/playback slots for a new session plist."
  (list
   :theater (etaf-ref nil :name 'etaf-youtube-theater)
   :fullscreen (etaf-media-watch-ref watch :fullscreen)
   :volume (etaf-media-watch-ref watch :volume)
   :speed (etaf-media-watch-ref watch :speed)
   :muted (etaf-media-watch-ref watch :muted)
   :audio-on (etaf-media-watch-ref watch :audio)
   :quality (etaf-ref (etaf-youtube--setting-number store "quality" 720)
                      :name 'etaf-youtube-quality)
   :captions-on (etaf-ref nil :name 'etaf-youtube-captions-on)
   :captions (etaf-ref nil :name 'etaf-youtube-captions)
   :caption-vec nil
   :caption-language (etaf-ref nil :name 'etaf-youtube-caption-language)
   :caption-filter (etaf-ref "" :name 'etaf-youtube-caption-filter)
   :chapters (etaf-ref nil :name 'etaf-youtube-chapters)
   :desc-expanded (etaf-ref nil :name 'etaf-youtube-desc-expanded)
   :watch-tab (etaf-ref 'info :name 'etaf-youtube-watch-tab)
   :watch-drawer (etaf-ref nil :name 'etaf-youtube-watch-drawer)
   :quality-menu (etaf-ref nil :name 'etaf-youtube-quality-menu)
   :audio-only (etaf-ref nil :name 'etaf-youtube-audio-only)
   :auto-next (etaf-ref (etaf-youtube--setting-bool store "auto-next" t)
                        :name 'etaf-youtube-auto-next)
   :buffering (etaf-media-watch-ref watch :buffering)
   :has-frame (etaf-ref nil :name 'etaf-youtube-has-frame)
   :poster-url (etaf-ref nil :name 'etaf-youtube-poster-url)
   :play-error (etaf-ref nil :name 'etaf-youtube-play-error)
   :queue (etaf-ref nil :name 'etaf-youtube-queue)
   :queue-index (etaf-ref nil :name 'etaf-youtube-queue-index)
   :comment-draft (etaf-ref "" :name 'etaf-youtube-comment-draft)
   :comments-sort (etaf-ref nil :name 'etaf-youtube-comments-sort)
   :position (etaf-ref 0 :name 'etaf-youtube-position)
   :progress-ref (etaf-media-watch-ref watch :progress)
   :resume (etaf-ref nil :name 'etaf-youtube-resume)
   :resume-recorded nil
   :scrub (etaf-ref nil :name 'etaf-youtube-scrub)
   :playing (etaf-media-watch-ref watch :playing)
   :duration (etaf-ref 0 :name 'etaf-youtube-duration)
   :message (etaf-ref nil :name 'etaf-youtube-message)
   :pending-seek (etaf-ref nil :name 'etaf-youtube-pending-seek)
   :use-alt-proto nil
   :live-position 0.0 :live-duration 0.0
   :live-time-text "00:00" :live-duration-text "00:00"
   :live-subtitle-text "" :live-status-text "" :live-spinner-text ""
   :spinner-index 0 :loading-reason nil :live-engine nil
   :bg-audio-proc nil :bg-audio-start-wall nil :bg-audio-base-pos 0.0
   :pip-active (etaf-media-watch-ref watch :pip-active)
   :pip-cc (etaf-ref nil :name 'etaf-youtube-pip-cc)
   :pip-handle pip-handle :pip-return-pos nil
   :pip-view-fn nil :pip-theme-fn nil :on-pip-close nil :on-pip-return nil
   :player-handle handle :toast-timer nil :buffer nil))

(defun etaf-youtube-check (app)
  "Request APP's account state and remember the reply."
  (etaf-youtube--request app :account (list "check")
                         (lambda (result) (etaf-youtube--apply-account app result)))
  app)

(cl-defun etaf-youtube-create (&key service images store)
  "Create the application model and return it.
SERVICE defaults to a real backend transport, IMAGES to the default thumbnail
cache and STORE to the SQLite store.  The account check starts immediately;
`etaf-youtube-state' reports everything a caller or a test needs."
  (let* ((service (or service (etaf-youtube-service-create)))
         (images (or images (etaf-youtube-images-create)))
         (store (if (eq store :none) nil (or store (etaf-youtube-store-open))))
         (mode (or (let ((text (etaf-youtube--store-get-setting store "theme")))
                     (and (stringp text) (memq (intern text) '(dark light))
                          (intern text)))
                   (if (memq etaf-youtube-theme '(dark light))
                       etaf-youtube-theme
                     (cdr (etaf-app-theme-spec 'etaf-youtube)))))
         (handle (make-symbol (symbol-name (or etaf-youtube-player-handle
                                               'etaf-youtube-player))))
         (pip-handle (make-symbol "etaf-youtube-pip-video"))
         (app-box (list nil))
         (watch (etaf-youtube--make-watch app-box handle pip-handle store))
         (app (append
               (list
                :watch watch :service service :images images :store store
                :tokens (make-hash-table :test #'eq)
                :media-cache (make-hash-table :test #'equal)
                :route (etaf-ref (list :view 'home :args nil) :name 'etaf-youtube-route)
                :history (etaf-ref nil :name 'etaf-youtube-history)
                :feed (etaf-ref nil :name 'etaf-youtube-feed)
                :feed-status (etaf-ref (list :state 'idle) :name 'etaf-youtube-feed-status)
                :feed-more (etaf-ref nil :name 'etaf-youtube-feed-more)
                :account (etaf-ref nil :name 'etaf-youtube-account)
                :account-menu (etaf-ref nil :name 'etaf-youtube-account-menu)
                :video (etaf-ref nil :name 'etaf-youtube-video)
                :media (etaf-ref nil :name 'etaf-youtube-media)
                :media-status (etaf-ref (list :state 'idle) :name 'etaf-youtube-media-status)
                :comments (etaf-ref nil :name 'etaf-youtube-comments)
                :comments-status (etaf-ref (list :state 'idle) :name 'etaf-youtube-comments-status)
                :comments-more (etaf-ref nil :name 'etaf-youtube-comments-more)
                :related-more (etaf-ref nil :name 'etaf-youtube-related-more)
                :replies (etaf-ref (make-hash-table :test #'equal) :name 'etaf-youtube-replies)
                :replies-version (etaf-ref 0 :name 'etaf-youtube-replies-version)
                :replies-collapsed (make-hash-table :test #'equal)
                :selected (etaf-ref nil :name 'etaf-youtube-selected)
                :query (etaf-ref "" :name 'etaf-youtube-query)
                :filter (etaf-ref "all" :name 'etaf-youtube-filter)
                :sidebar (etaf-ref t :name 'etaf-youtube-sidebar)
                :theme-mode (etaf-ref mode :name 'etaf-youtube-theme-mode)
                :palette (etaf-ref (etaf-youtube-theme-defaults mode)
                                   :name 'etaf-youtube-palette))
               (etaf-youtube--initial-watch-slots watch store handle pip-handle))))
    (setcar app-box app)
    (when-let* ((quality (etaf-youtube--read app :quality)))
      (unless (memq quality etaf-youtube--quality-levels)
        (etaf-youtube--write app :quality 720)))
    (etaf-youtube-check app)
    app))

(defun etaf-youtube-state (app)
  "Return APP's state as a detached plist."
  (let* ((route (etaf-youtube--read app :route))
         (feed (etaf-youtube--read app :feed))
         (video (etaf-youtube--read app :video))
         (comments (etaf-youtube--read app :comments))
         (live-pos (plist-get app :live-position))
         (ref-pos (etaf-youtube--read app :position))
         (pos (if (and (numberp live-pos) (> live-pos 0)) live-pos (or ref-pos 0)))
         (live-dur (plist-get app :live-duration))
         (ref-dur (etaf-youtube--read app :duration))
         (dur (if (and (numberp live-dur) (> live-dur 0)) live-dur (or ref-dur 0))))
    (list
     :view (plist-get route :view) :params (plist-get route :args)
     :account (etaf-youtube--read app :account)
     :feed-status (etaf-youtube--read app :feed-status)
     :title (plist-get feed :title) :items (length (plist-get feed :items))
     :next (plist-get feed :next) :selected (etaf-youtube--read app :selected)
     :video (and video (list :id (plist-get video :id)
                             :title (plist-get video :title)
                             :author (plist-get video :author)
                             :channel-id (plist-get video :channel_id)
                             :duration (plist-get video :duration)
                             :like-status (plist-get video :like_status)
                             :subscribed (plist-get video :subscribed)
                             :playability (plist-get video :playability)))
     :media-status (etaf-youtube--read app :media-status)
     :comments (and comments
                    (list :count (plist-get comments :count)
                          :can-comment (plist-get comments :can_comment)
                          :requires-channel (plist-get comments :requires_channel)
                          :next (plist-get comments :next)
                          :items (length (plist-get comments :items))))
     :playing (etaf-youtube--read app :playing)
     :buffering (etaf-youtube--read app :buffering)
     :has-frame (etaf-youtube--read app :has-frame)
     :position pos :duration dur :resume (etaf-youtube--read app :resume)
     :volume (etaf-youtube--read app :volume)
     :speed (etaf-youtube--read app :speed)
     :quality (etaf-youtube--read app :quality)
     :muted (etaf-youtube--read app :muted)
     :captions-on (etaf-youtube--read app :captions-on)
     :caption-language (etaf-youtube--read app :caption-language)
     :audio-only (etaf-youtube--read app :audio-only)
     :auto-next (etaf-youtube--read app :auto-next)
     :watch-tab (etaf-youtube--read app :watch-tab)
     :chapters (length (etaf-youtube--read app :chapters))
     :queue-count (length (etaf-youtube--read app :queue))
     :sidebar (etaf-youtube--read app :sidebar)
     :theater (etaf-youtube--read app :theater)
     :theme (etaf-youtube--read app :theme-mode)
     :message (etaf-youtube--read app :message))))

;;; ---------------------------------------------------------------------------
;;; Appearance, layout & quality choices
;;; ---------------------------------------------------------------------------

(defun etaf-youtube-set-theme (app mode)
  "Switch APP to the appearance MODE, `dark' or `light'."
  (unless (memq mode '(dark light))
    (signal 'etaf-youtube-error (list (format "Unknown appearance: %S" mode))))
  (etaf-batch
    (etaf-youtube--write app :theme-mode mode)
    (etaf-youtube--write app :palette (etaf-youtube-theme-defaults mode)))
  (etaf-youtube--store-put-setting
   (plist-get app :store) "theme" (symbol-name mode))
  app)

(defun etaf-youtube-cycle-theme (app)
  "Switch APP to the other appearance."
  (interactive)
  (etaf-youtube-set-theme
   app (if (eq (etaf-youtube--read app :theme-mode) 'dark) 'light 'dark)))

(defun etaf-youtube-toggle-sidebar (app)
  "Fold or unfold APP's sidebar."
  (interactive)
  (etaf-youtube--write app :sidebar (not (etaf-youtube--read app :sidebar)))
  app)

(defun etaf-youtube-exit-fullscreen (app)
  "Exit Pure Fullscreen for APP via `etaf-media-watch-toggle-fullscreen'."
  (let ((watch (plist-get app :watch)))
    (etaf-media-watch-configure watch :buffer (plist-get app :buffer))
    (etaf-media-watch-toggle-fullscreen watch 'exit))
  app)

(defun etaf-youtube-toggle-fullscreen (app &optional mode)
  "Toggle APP's Pure Fullscreen MODE (`window' or `frame')."
  (let ((watch (plist-get app :watch)))
    (etaf-media-watch-configure watch :buffer (plist-get app :buffer))
    (etaf-media-watch-toggle-fullscreen watch (or mode 'window)))
  app)

(defun etaf-youtube-toggle-theater (app)
  "Switch APP's watch page between two columns and one."
  (interactive)
  (if (etaf-youtube--read app :fullscreen)
      (progn
        (etaf-youtube-exit-fullscreen app)
        (etaf-youtube--write app :theater t))
    (etaf-youtube--write app :theater (not (etaf-youtube--read app :theater))))
  app)

(defun etaf-youtube-scrub (app value)
  "Preview APP's progress at VALUE seconds without seeking yet."
  (etaf-youtube--write app :scrub (and (numberp value) value))
  app)

(defun etaf-youtube-quality-choices (app)
  "Return the quality heights APP's current media offers for selection."
  (let* ((media (etaf-youtube--read app :media))
         (available (plist-get media :qualities))
         (choices (seq-filter (lambda (height)
                                (or (null available)
                                    (memq height available)))
                              etaf-youtube--quality-levels)))
    (or choices '(720))))

;;; ---------------------------------------------------------------------------
;;; Stream normalization, handles, resume & subtitle lookup
;;; ---------------------------------------------------------------------------

(defun etaf-youtube--merge-chapters (app)
  "Update APP's `:chapters' ref from media, video, or description timestamps."
  (let* ((media (etaf-youtube--read app :media))
         (video (etaf-youtube--read app :video))
         (ch (or (plist-get media :chapters)
                 (plist-get video :chapters)
                 (etaf-youtube--chapters-from-description
                  (plist-get video :description)))))
    (etaf-youtube--write app :chapters ch)))

(defun etaf-youtube--media-cache-valid-p (entry)
  "Return non-nil when cached media ENTRY is fresh and not near expiry."
  (when (and entry (plist-get entry :media))
    (let* ((now (float-time))
           (at (or (plist-get entry :at) 0))
           (exp-str (plist-get (plist-get entry :media) :expires))
           (exp (and (stringp exp-str) (string-match-p "\\`[0-9]+\\'" exp-str)
                     (string-to-number exp-str))))
      (and (< (- now at) 1800)
           (or (null exp) (< (+ now 300) exp))))))

(defun etaf-youtube--apply-stream-to-media (media stream &optional start-pos)
  "Return a copy of MEDIA switched to STREAM plist at optional START-POS."
  (let ((copy (copy-sequence media)))
    (setq copy (plist-put copy :video_url (plist-get stream :video_url)))
    (setq copy (plist-put copy :audio_url (plist-get stream :audio_url)))
    (setq copy (plist-put copy :alt_video_url (plist-get stream :alt_video_url)))
    (setq copy (plist-put copy :alt_audio_url (plist-get stream :alt_audio_url)))
    (setq copy (plist-put copy :width (plist-get stream :width)))
    (setq copy (plist-put copy :height (plist-get stream :height)))
    (setq copy (plist-put copy :fps (plist-get stream :fps)))
    (setq copy (plist-put copy :quality_label (plist-get stream :label)))
    (setq copy (plist-put copy :codec_label (plist-get stream :codec_label)))
    (setq copy (plist-put copy :protocol (plist-get stream :protocol)))
    (when (plist-get stream :headers)
      (setq copy (plist-put copy :headers (plist-get stream :headers))))
    (when (and (numberp start-pos) (> start-pos 0))
      (setq copy (plist-put copy :start-offset start-pos)))
    copy))

(defun etaf-youtube--header-alist (headers)
  "Return HEADERS as an alist of (NAME . VALUE) strings."
  (let (result)
    (while (and (consp headers) (cdr headers))
      (let ((name (car headers)))
        (push (cons (if (keywordp name)
                        (substring (symbol-name name) 1)
                      (format "%s" name))
                    (format "%s" (cadr headers)))
              result))
      (setq headers (cddr headers)))
    (nreverse result)))

(defun etaf-youtube-media-src (app)
  "Return APP's resolved media as a normalized `etaf-video' source, or nil.
Empty string `:audio_url' or `:proxy' are normalized to nil so `etaf-video'
never rejects direct routes or muxed streams."
  (when-let* ((media (etaf-youtube--read app :media))
              (url (etaf-youtube--nonempty-string (plist-get media :video_url))))
    (let* ((audio-url (etaf-youtube--nonempty-string (plist-get media :audio_url)))
           (proxy (etaf-youtube--nonempty-string (plist-get media :proxy)))
           (start (plist-get media :start-offset)))
      (append
       (list :kind 'url :url url :audio-url audio-url
             :headers (etaf-youtube--header-alist (plist-get media :headers))
             :proxy proxy :width (plist-get media :width)
             :height (plist-get media :height) :fps (plist-get media :fps)
             :duration (plist-get media :duration) :audio t)
       (when (and (numberp start) (> start 0))
         (list :start start))))))

(defun etaf-youtube--active-handle (app)
  "Return APP's mounted `etaf-video' handle (PiP when active, else Watch)."
  (if (etaf-youtube--read app :pip-active)
      (plist-get app :pip-handle)
    (plist-get app :player-handle)))

(defun etaf-youtube--player-state (app)
  "Return the mounted player's state, or nil when it is not mounted."
  (etaf-youtube--video-state (etaf-youtube--active-handle app)))

(defun etaf-youtube--record-resume (app &optional force position)
  "Persist APP's resume point for the current video."
  (let* ((video (etaf-youtube--read app :video))
         (id (or (plist-get video :id)
                 (and (eq (plist-get (etaf-youtube--read app :route) :view) 'watch)
                      (plist-get (plist-get (etaf-youtube--read app :route) :args) :id))))
         (store (plist-get app :store))
         (pos (or position
                  (and (numberp (plist-get app :live-position))
                       (> (plist-get app :live-position) 0)
                       (plist-get app :live-position))
                  (etaf-youtube--read app :position)))
         (recorded (plist-get app :resume-recorded)))
    (when (and store id (numberp pos)
               (or force
                   (null recorded)
                   (>= (abs (- pos recorded)) etaf-youtube--resume-interval)))
      (etaf-youtube--store-put-resume store id pos)
      (etaf-youtube--set app :resume-recorded pos)
      (etaf-youtube--write app :resume pos))))

(defun etaf-youtube--available-subtitle-tracks (app)
  "Return available subtitle tracks from resolved media or video payload."
  (or (plist-get (etaf-youtube--read app :media) :subtitles)
      (plist-get (etaf-youtube--read app :video) :captions)))

(defvar etaf-youtube--caption-vec-memo nil
  "Memoized `(CAPTIONS . VECTOR)' pair avoiding per-tick `vconcat' consing.")

(defun etaf-youtube--caption-text-at (app pos)
  "Return APP's subtitle text at POS via O(log N) search, or nil.
Cues are half-open intervals: active from `start' inclusive to `end' exclusive."
  (when (and (etaf-youtube--read app :captions-on) (numberp pos))
    (let* ((captions (etaf-youtube--read app :captions))
           (vec (or (plist-get app :caption-vec)
                    (when captions
                      (if (eq captions (car etaf-youtube--caption-vec-memo))
                          (cdr etaf-youtube--caption-vec-memo)
                        (let ((v (vconcat (plist-get captions :cues))))
                          (setq etaf-youtube--caption-vec-memo (cons captions v))
                          v))))))
      (when (and (vectorp vec) (> (length vec) 0))
        (let ((lo 0) (hi (1- (length vec))) (best -1))
          (while (<= lo hi)
            (let* ((mid (/ (+ lo hi) 2))
                   (start (or (plist-get (aref vec mid) :start) 0)))
              (if (<= start pos)
                  (setq best mid lo (1+ mid))
                (setq hi (1- mid)))))
          (when (>= best 0)
            (let* ((cue (aref vec best))
                   (end (or (plist-get cue :end) 0))
                   (text (plist-get cue :text)))
              (when (and (< pos end) (stringp text) (not (string-empty-p text)))
                text))))))))

(defun etaf-youtube-caption-text (app)
  "Return APP's subtitle text at current position via O(log N) search, or nil.
Cues are half-open intervals: active from `start' inclusive to `end' exclusive."
  (let ((pos (or (and (numberp (plist-get app :live-position))
                      (plist-get app :live-position))
                 (etaf-youtube--read app :position))))
    (etaf-youtube--caption-text-at app pos)))

(provide 'etaf-youtube-state)
;;; etaf-youtube-state.el ends here
