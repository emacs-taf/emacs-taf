;;; etaf-youtube.el --- Native YouTube client for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.2.7
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27") (etaf-data "0.1.0") (etaf-shell "0.1.0") (etaf-media "0.1.6") (etaf-ui "0.3.22") (etaf-db "0.1.6"))
;; Keywords: multimedia, hypermedia, ui
;; URL: https://github.com/emacs-taf/etaf-youtube

;;; Commentary:

;; Public API
;;
;; Load this package with (require 'etaf-youtube) after adding this
;; repository root and the ETAF, ETAF Media, ETAF UI, Ebox, ECSS and ETAF DB
;; roots to `load-path'.  This is a native YouTube client for ETAF: it browses the
;; signed-in account's home, Shorts, subscriptions, history, playlists,
;; watch later, liked videos and live pages, searches with filters or direct
;; URL/ID paste, opens channels and playlists, reads a video with its
;; chapters, multi-language searchable subtitles, comments and
;; recommendations, and plays adaptive 4K/2K/1080p60 video with zero-drift
;; hardware-accelerated `libmpv' (or `ffmpeg'/`ffplay' fallback) directly inside
;; the ETAF canvas.
;;
;; A session is the unit of state.  `etaf-youtube-create' builds one around an
;; injectable transport and thumbnail cache; the commands below drive it,
;; `etaf-youtube-state' reports it as plain data, and `etaf-youtube-view'
;; renders it into any ETAF Runtime.  `etaf-youtube-open' mounts the standard
;; buffer preserving the user's mode-line, `etaf-youtube-close' releases it,
;; and `etaf-youtube-doctor' inspects runtime prerequisites for
;; `etaf-install-doctor'.
;;
;; Account writes (like, dislike, subscribe, save, comment) are explicit:
;; the public command only submits when its YES argument is non-nil, and the
;; mounted application asks for confirmation first.  A write that the backend
;; reports as submitted but unverified is shown as a warning and is never
;; retried automatically; a comment on an account without a YouTube channel
;; reports the blocked state instead of pretending to succeed.
;;
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Symbols whose docstrings live in the lisp/
;; modules are the same interfaces; this list is the authoritative inventory.
;;
;; Function: etaf-youtube-open ()
;;;###autoload (autoload 'etaf-youtube-open "etaf-youtube" nil t)
;; Mount the application in its own buffer preserving the mode-line and return that buffer.
;;
;; Function: etaf-youtube-close ()
;;;###autoload (autoload 'etaf-youtube-close "etaf-youtube" nil t)
;; Unmount the application buffer, release its session and kill the buffer.
;;
;; Function: etaf-youtube-doctor ()
;;;###autoload (autoload 'etaf-youtube-doctor "etaf-youtube" nil nil)
;; Return capability facts matching `etaf-install-doctor' without mutating the environment.
;;
;; Variable: etaf-youtube-buffer-name
;; Buffer name of the mounted application, `"*YouTube*'" by default.
;;
;; Variable: etaf-youtube-region-shell
;; Region id of the whole application shell, for `etaf-pane-focus' and
;; pane navigation.
;;
;; Variable: etaf-youtube-region-sidebar
;; Region id of the navigation sidebar, expanded or as the icon rail.
;;
;; Variable: etaf-youtube-region-content
;; Region id of the scrollable content area.
;;
;; Variable: etaf-youtube-region-comments
;; Region id of the watch page comment section and workbench.
;;
;; The application key surface is declared on the View, so `?' lists it with
;; the region hints and an active text input keeps the keys.  In Watch mode:
;; SPC/k plays and pauses, f/F toggle window/frame fullscreen, j/l seek ±10s,
;; 0-9 jump to 0%-90%, ,/. step frames, +/- change speed, [ and ] change volume,
;; m mutes, Q opens quality and engine selection, c cycles captions, W
;; toggles theater,
;; i opens the narrow workbench drawer, A toggles zero-CPU audio-only mode,
;; v toggles floating PiP, N/P step the queue, L toggles auto-next,
;; M-n/M-p jump chapters, o opens external mpv, O opens the browser,
;; y copies an Org timestamp link, u visits the author channel and b goes back.
;;
;; Function: etaf-youtube-create (&key service images store)
;; Create a session and return it.
;; SERVICE defaults to the bundled backend transport, IMAGES to the thumbnail
;; cache and STORE to the SQLite store.  Pass `:store :none' for a session
;; without persistence, and an injected SERVICE or IMAGES for offline work.
;;
;; Function: etaf-youtube-destroy (app)
;; Cancel APP's requests, audio and downloads and release its timers and store.
;;
;; Function: etaf-youtube-state (app)
;; Return APP's state as a detached plist.
;; Keys include `:view', `:params', `:account', `:feed-status', `:title',
;; `:items', `:next', `:selected', `:video', `:media-status', `:comments',
;; `:playing', `:position', `:duration', `:resume', `:volume', `:speed',
;; `:quality', `:muted', `:captions-on', `:caption-language', `:audio-only',
;; `:auto-next', `:watch-tab', `:chapters', `:queue-count', `:sidebar',
;; `:theater', `:theme' and `:message'.  `:selected' is a zero-based index or
;; nil when no item has been selected; a fresh or replaced feed starts unselected.
;;
;; Function: etaf-youtube-locate (app view &optional args)
;; Navigate APP to VIEW with ARGS and load its content.
;; VIEW is `home', `shorts', `subscriptions', `history', `playlists',
;; `watch-later', `liked', `live', `search', `channel', `playlist' or
;; `watch'; `channel' takes `(:id ID :params PARAMS)' and `watch' takes
;; `(:id VIDEO-ID)'.
;;
;; Function: etaf-youtube-refresh (app)
;; Reload APP's current view.
;;
;; Function: etaf-youtube-load-more (app)
;; Append APP's next list page when the current payload has a cursor.
;;
;; Function: etaf-youtube-back (app)
;; Return APP to the previous view, or to the home feed.
;;
;; Function: etaf-youtube-search (app query &optional filter)
;; Search APP for QUERY and show the results.
;; FILTER is `"all"' (default), `"videos"', `"channels"', `"playlists"' or `"live"'.
;;
;; Function: etaf-youtube-set-filter (app filter)
;; Reload APP's search results with another FILTER.
;;
;; Function: etaf-youtube-apply-chip (app chip)
;; Follow CHIP from a payload's `:filters' or `:tabs' list.
;; A chip cursor reads the next list; chip params browse the channel tab.
;;
;; Function: etaf-youtube-open-video (app id)
;; Open video ID in APP: details, comments and a resolved media source.
;;
;; Function: etaf-youtube-select (app delta)
;; Move APP's list selection by DELTA, clamping at the ends.
;; Without a selection, negative DELTA selects the last item; zero or positive
;; DELTA selects the first.  An empty list remains unselected.
;;
;; Function: etaf-youtube-press-item (app index)
;; Activate APP's zero-based list item INDEX.
;;
;; Function: etaf-youtube-activate (app)
;; Activate APP's currently selected item, or do nothing when none is selected.
;;
;; Function: etaf-youtube-toggle-sidebar (app)
;; Fold or unfold APP's sidebar.
;;
;; Function: etaf-youtube-toggle-theater (app)
;; Switch APP's watch page between two columns and one.
;;
;; Function: etaf-youtube-toggle-fullscreen (app &optional mode)
;; Toggle APP's watch page fullscreen MODE (`window' or `frame').
;;
;; Function: etaf-youtube-exit-fullscreen (app)
;; Exit APP's watch page fullscreen, restoring mode-line, splits and frame.
;;
;; Function: etaf-youtube-set-theme (app mode)
;; Switch APP to the appearance MODE, `dark' or `light'.
;;
;; Function: etaf-youtube-cycle-theme (app)
;; Switch APP to the other appearance.
;;
;; Function: etaf-youtube-toggle-playback (app)
;; Toggle APP's video between playing and paused.
;;
;; Function: etaf-youtube-seek (app seconds)
;; Move APP's video to SECONDS.
;;
;; Function: etaf-youtube-seek-by (app delta)
;; Move APP's video DELTA seconds from its current position.
;;
;; Function: etaf-youtube-set-volume (app volume)
;; Set APP's volume to VOLUME between 0 and 100.
;;
;; Function: etaf-youtube-set-speed (app speed)
;; Set APP's playback rate to SPEED, a positive number.
;;
;; Function: etaf-youtube-set-quality (app quality)
;; Switch APP's video to QUALITY, one of `etaf-youtube-quality-choices'.
;;
;; Function: etaf-youtube-toggle-mute (app)
;; Toggle APP's audio.
;;
;; Function: etaf-youtube-toggle-captions (app)
;; Turn APP's subtitles on or off.
;;
;; Function: etaf-youtube-scrub (app value)
;; Preview APP's progress at VALUE seconds without seeking yet.
;;
;; Function: etaf-youtube-commit-scrub (app)
;; Seek APP's video to its scrubbed position and clear the preview.
;;
;; Function: etaf-youtube-media-src (app)
;; Return APP's resolved media as a normalized `etaf-video' source, or nil.
;;
;; Function: etaf-youtube-quality-choices (app)
;; Return the quality heights APP's current media offers for selection.
;;
;; Function: etaf-youtube-caption-text (app)
;; Return APP's subtitle text at the current position, or nil.
;;
;; Function: etaf-youtube-sort-comments (app cursor)
;; Read APP's comments in the order CURSOR names.
;;
;; Function: etaf-youtube-load-replies (app comment-id &optional cursor)
;; Load CURSOR's replies to COMMENT-ID in APP, or its first page.
;;
;; Function: etaf-youtube-replies (app comment-id)
;; Return APP's loaded replies for COMMENT-ID.
;;
;; Function: etaf-youtube-replies-cursor (app comment-id)
;; Return APP's stored replies cursor for COMMENT-ID, or nil.
;;
;; Function: etaf-youtube-like (app &optional yes)
;; Like APP's video; YES submits the write instead of its offline preview.
;;
;; Function: etaf-youtube-dislike (app &optional yes)
;; Dislike APP's video; YES submits the write.
;;
;; Function: etaf-youtube-unrate (app &optional yes)
;; Remove APP's rating; YES submits the write.
;;
;; Function: etaf-youtube-subscribe (app subscribe-p &optional yes)
;; Subscribe when SUBSCRIBE-P, otherwise unsubscribe; YES submits the write.
;;
;; Function: etaf-youtube-save (app &optional playlist yes)
;; Save APP's video to PLAYLIST, or the account's default list.
;; YES submits the write.
;;
;; Function: etaf-youtube-comment (app text &optional yes)
;; Post TEXT as a comment on APP's video; YES submits the write.
;;
;; Function: etaf-youtube-view (model)
;; Return the application View for MODEL.
;;
;; Function: etaf-youtube-service-create (&key runner timeout)
;; Create the backend transport.  RUNNER receives ARGV and a callback and
;; returns a cancel function, which is the injection point for offline tests.
;;
;; Function: etaf-youtube-service-call (service args callback &optional key)
;; Run backend ARGS through SERVICE and deliver the parsed result to CALLBACK.
;; The result plist has `:status' (`ok', `error' or `timeout'), `:value',
;; `:message' and `:hint'.  KEY supersedes earlier calls with the same key.
;;
;; Function: etaf-youtube-service-cancel (service &optional key)
;; Cancel SERVICE's in-flight request for KEY, or every request.
;;
;; Function: etaf-youtube-service-close (service)
;; Cancel every request of SERVICE and release its state.
;;
;; Function: etaf-youtube-images-create (&key directory fetcher proxy-fn)
;; Create a thumbnail cache.  FETCHER defaults to the curl downloader and is
;; the injection point for offline tests; PROXY-FN supplies an optional proxy.
;;
;; Function: etaf-youtube-images-request (images url)
;; Ensure URL is downloaded into IMAGES; return non-nil when it is new.
;;
;; Function: etaf-youtube-images-descriptor (images url)
;; Return URL's image descriptor from IMAGES, or nil while it is not ready.
;;
;; Function: etaf-youtube-images-version (images)
;; Return IMAGES's completion version ref.
;;
;; Function: etaf-youtube-images-cancel (images)
;; Cancel IMAGES's queued and in-flight downloads.
;;
;; Function: etaf-youtube-images-clear-error (images url)
;; Forget IMAGES's failed URL so a later request may retry it.
;;
;; Function: etaf-youtube-color (key &optional mode)
;; Return the palette color named KEY for MODE, defaulting to the dark theme.
;;
;; Function: etaf-youtube-colors (mode)
;; Return MODE's common palette as one plist for direct style use.
;;
;; Function: etaf-youtube-theme-defaults (&optional mode)
;; Return the ETAF UI token plist for MODE.
;;
;; Function: etaf-youtube-store-open ()
;; Open the local SQLite store, or return nil when SQLite is unavailable.
;;
;; Function: etaf-youtube-store-close (store)
;; Release STORE's Data Controller.
;;
;; Function: etaf-youtube-store-setting (store name)
;; Return STORE's string setting NAME, or nil.
;;
;; Function: etaf-youtube-store-set-setting (store name value)
;; Write STORE's setting NAME to VALUE.
;;
;; Function: etaf-youtube-store-resume (store video-id)
;; Return STORE's resume position for VIDEO-ID in seconds, or nil.
;;
;; Function: etaf-youtube-store-record-resume (store video-id position)
;; Record POSITION seconds as STORE's resume point for VIDEO-ID.
;;
;; Variable: etaf-youtube-theme
;; Unified per-application theme configuration (`dark' YouTube Cinema by
;; default; accepts `inherit', `auto', `dark', `light', `native', any
;; registered `etaf-ui' dual-theme family, or `(:family ... :appearance ...)').
;;
;; Function: etaf-youtube-login (&optional model)
;; Sign in to YouTube and refresh open sessions.
;; Reuses a valid local 0600 session or launches a one-time isolated browser
;; window that closes immediately after sign-in; with a prefix argument,
;; imports cookies directly from a local browser or Netscape `cookies.txt'
;; file with no browser window.  Emacs itself stores no credentials.
;;
;; Function: etaf-youtube-logout (&optional model)
;; Ask for confirmation, then clear the local 0600 session without launching
;; a browser and reload open sessions into guest mode.
;;
;; Function: etaf-youtube-account (&optional model)
;; Report the active signed-in YouTube account or guest mode status.
;;
;; Variable: etaf-youtube-node-program
;; Node.js executable that runs the bundled backend, `"node"' by default.
;;
;; Variable: etaf-youtube-backend-directory
;; Directory of the bundled YouTube backend (`backends/youtube' in this
;; repository); the backend speaks the versioned protocol 1 JSON interface
;; and needs only Node.js, so no external skill is involved.
;;
;; Variable: etaf-youtube-command
;; Command prefix overriding the bundled backend, nil by default; the public
;; suite injects a stand-in script through it.
;;
;; Variable: etaf-youtube-request-timeout
;; Seconds before an unfinished backend request is cancelled, 95 by default.
;;
;; Variable: etaf-youtube-images-directory
;; Directory holding cached thumbnail files.
;;
;; Variable: etaf-youtube-image-timeout
;; Seconds curl may spend on one thumbnail, 25 by default.
;;
;; Variable: etaf-youtube-image-workers
;; How many thumbnail downloads may run at once, 4 by default.
;;
;; Variable: etaf-youtube-store-file
;; SQLite file holding local preferences and resume positions.
;;
;; Variable: etaf-youtube-player-handle
;; Base handle name registered by the mounted video Component of the application.

;;; Code:

;; The archive compiles this entry from a script that is still being loaded, so
;; `load-file-name' names that script.  Prefer a directory that actually has
;; `lisp/', falling back to `byte-compile-current-file' and `locate-library'.
(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-youtube")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-youtube.el" dir))
                                (file-exists-p (expand-file-name "etaf-youtube.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf-media)
(require 'etaf-youtube-theme)
(require 'etaf-youtube-store)
(require 'etaf-youtube-images)
(require 'etaf-youtube-service)
(require 'etaf-youtube-state)
(require 'etaf-youtube-player)
(require 'etaf-youtube-model)
(require 'etaf-youtube-login)
(require 'etaf-youtube-watch-side)
(require 'etaf-youtube-pip)
(require 'etaf-youtube-watch)
(require 'etaf-youtube-cards)
(require 'etaf-youtube-views)
(require 'etaf-youtube-app)

;;;###autoload
(with-eval-after-load 'etaf-shell
  (etaf-app-register 'etaf-youtube
    :title "YouTube"
    :icon "YT"
    :category 'media
    :theme '(:family youtube :appearance dark)
    :feature 'etaf-youtube
    :open 'etaf-youtube-open
    :doctor 'etaf-youtube-doctor
    :hosts '(buffer desktop panel)
    :session '(:create etaf-youtube-create
               :view etaf-youtube-view
               :close etaf-youtube-destroy)
    :window '(:width 1120 :height 30 :min-width 480 :min-height 14)
    :panel '(:width 100 :height 24 :fill-height t :at frame-top-right :stack t)))

(provide 'etaf-youtube)
;;; etaf-youtube.el ends here
