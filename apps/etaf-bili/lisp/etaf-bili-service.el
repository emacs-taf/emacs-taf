;;; etaf-bili-service.el --- Bilibili web API client -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The application's only outside world: the Bilibili web API, driven through
;; curl child processes.  Every call is asynchronous -- CALLBACK runs later in
;; the Emacs event loop with `(:ok DATA)' or `(:error MESSAGE :hint HINT)'.
;;
;; Requests are plists keyed by `:op':
;;   Discovery: :popular, :ranking, :rcmd, :dynamic, :toview, :history,
;;              :fav-folders, :fav-list, :space, :search, :related
;;   Video/Play: :video, :play, :resolve-url, :player-info, :subtitle-body,
;;               :danmaku, :comments, :cover
;;   Actions: :like, :coin, :toview-add, :fav-add, :heartbeat
;;
;; Cover downloads never send or write `cookies.txt', avoiding concurrent jar
;; corruption and unnecessary credential exposure to the image CDN.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-bili-parse)
(require 'etaf-bili-danmaku)

;;; Client & Cookie Jar

(defun etaf-bili--cookie-file (client)
  "Return CLIENT's cookie jar path, creating its directory."
  (let ((file (expand-file-name "cookies.txt" (plist-get client :state-directory))))
    (make-directory (file-name-directory file) t)
    file))

(defun etaf-bili--read-cookie (client cookie-name)
  "Return COOKIE-NAME's value from CLIENT's Netscape cookie jar, or nil."
  (let ((file (etaf-bili--cookie-file client)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (catch 'found
          (while (not (eobp))
            (let* ((line (buffer-substring-no-properties
                          (line-beginning-position) (line-end-position)))
                   (http-only (string-prefix-p "#HttpOnly_" line)))
              (when (or http-only (not (string-prefix-p "#" line)))
                (let* ((clean (if http-only
                                  (substring line (length "#HttpOnly_"))
                                line))
                       (fields (split-string clean "\t")))
                  (when (and (= (length fields) 7)
                             (equal (nth 5 fields) cookie-name))
                    (throw 'found (string-trim-right (nth 6 fields) "\r+"))))))
            (forward-line 1))
          nil)))))

(cl-defun etaf-bili-make-client (&key state-directory timeout)
  "Create the default curl-backed client.
STATE-DIRECTORY and TIMEOUT default to `etaf-bili-state-directory' and
`etaf-bili-request-timeout'."
  (let ((eff-timeout (or timeout etaf-bili-request-timeout)))
    (list :state-directory (or state-directory etaf-bili-state-directory)
          :timeout eff-timeout
          :cli-service (etaf-cli-service-create
                        :name "etaf-bili-curl"
                        :timeout-seconds (+ eff-timeout 5)
                        :decode-fn #'identity)
          :warmed nil
          :wbi nil)))

(defun etaf-bili--cli-service (client)
  "Return CLIENT's `etaf-cli-service', creating one lazily if missing."
  (or (plist-get client :cli-service)
      (let* ((to (or (plist-get client :timeout) etaf-bili-request-timeout))
             (svc (etaf-scope-run
                   (etaf-effect-scope :detached t :name 'etaf-bili-curl)
                   (lambda ()
                     (etaf-cli-service-create
                      :name "etaf-bili-curl"
                      :timeout-seconds (+ to 5)
                      :decode-fn #'identity)))))
        (plist-put client :cli-service svc)
        svc)))

(defun etaf-bili--cancel-job (handle)
  "Cancel a curl job HANDLE returned by `etaf-bili--run'."
  (cond
   ((and (consp handle) (etaf-cli-service-p (car handle)))
    (etaf-cli-service-cancel (car handle) (cdr handle)))
   ((etaf-process-live-p handle)
    (etaf-process-cancel handle))))

(defun etaf-bili--client-reset (client)
  "Reset CLIENT's cached WBI and warm flags after account state changes."
  (when (and (listp client) (plist-member client :warmed))
    (plist-put client :warmed nil)
    (plist-put client :wbi nil)))

(defun etaf-bili--curl-command (client arguments &optional cookie-mode)
  "Build one curl invocation for CLIENT with ARGUMENTS appended.
COOKIE-MODE is `:read' (default, passes `-b'), `:read-write' (passes `-b' and
`-c', reserved for cookie bootstrap only), or `:none' (for public image CDN)."
  (let ((mode (or cookie-mode :read)))
    (append (list etaf-bili-curl-program
                  "-sS" "-L" "--max-time"
                  (number-to-string (plist-get client :timeout))
                  "-A" etaf-bili--user-agent
                  "-e" etaf-bili--referer)
            (pcase mode
              (:read (list "-b" (etaf-bili--cookie-file client)))
              (:read-write (let ((jar (etaf-bili--cookie-file client)))
                             (list "-b" jar "-c" jar)))
              (_ nil))
            arguments)))

(defun etaf-bili--run (client arguments callback &optional cookie-mode _coding)
  "Run bounded curl ARGUMENTS for CLIENT, then deliver stdout to CALLBACK.
Return a cancellable job handle for `etaf-bili--cancel-job'."
  (let* ((svc (etaf-bili--cli-service client))
         (id (etaf-cli-service-call
              svc
              :args (etaf-bili--curl-command client arguments cookie-mode)
              :on-success (lambda (body)
                            (funcall callback (list :ok (or body ""))))
              :on-error
              (lambda (err)
                (if (eq (plist-get err :status) 'failed)
                    (funcall callback
                             (list :error (or (plist-get err :message)
                                              "curl 没有启动")))
                  (let ((failure (string-trim (or (plist-get err :stderr) "")))
                        (code (or (plist-get err :exit) 0)))
                    (funcall callback
                             (list :error "网络请求未完成，请重试"
                                   :hint (format "curl %s: %s" code failure)))))))))
    (cons svc id)))

(defun etaf-bili--deliver-api (reply callback)
  "Parse JSON REPLY from a Bilibili API call and forward to CALLBACK."
  (if (plist-get reply :error)
      (funcall callback reply)
    (condition-case problem
        (let* ((payload (etaf-bili--json (plist-get reply :ok)))
               (code (etaf-bili--get payload 'code)))
          (if (eq code 0)
              (funcall callback (list :ok (etaf-bili--get payload 'data)))
            (funcall callback
                     (list :error (format "Bilibili error %s: %s" code
                                          (or (etaf-bili--get payload 'message) ""))))))
      (etaf-bili-error
       (funcall callback (list :error (error-message-string problem)))))))

(defun etaf-bili--api-call (client path params callback &optional signed)
  "GET api PATH with PARAMS and call CALLBACK with the parsed payload."
  (let* ((wbi (plist-get client :wbi))
         (query (if (and signed wbi)
                    (etaf-bili-wbi-query params wbi)
                  (mapconcat (lambda (pair)
                               (format "%s=%s"
                                       (etaf-bili--urlencode (car pair))
                                       (etaf-bili--urlencode (cdr pair))))
                             params "&")))
         (url (concat etaf-bili--api-root path
                      (if (string-empty-p query) "" "?") query)))
    (etaf-bili--run client (list url)
                    (lambda (reply) (etaf-bili--deliver-api reply callback)))))

(defun etaf-bili--api-post (client path params callback)
  "POST form PARAMS with CSRF token to api PATH and deliver to CALLBACK."
  (let ((csrf (etaf-bili--read-cookie client "bili_jct")))
    (if (not (and (stringp csrf) (not (string-empty-p csrf))))
        (progn (funcall callback '(:error "请先扫码登录哔哩哔哩")) nil)
      (let* ((all-params (append params (list (cons "csrf" csrf))))
             (args (append (list "-X" "POST")
                           (cl-mapcan (lambda (pair)
                                        (list "--data-urlencode"
                                              (format "%s=%s" (car pair) (cdr pair))))
                                      all-params)
                           (list (concat etaf-bili--api-root path)))))
        (etaf-bili--run client args
                        (lambda (reply) (etaf-bili--deliver-api reply callback)))))))

(defun etaf-bili--warm (client then)
  "Make sure CLIENT has `buvid3' cookie and WBI keys, then call THEN.
Avoids overwriting `cookies.txt' once `buvid3' already exists, preventing
concurrent writes from clobbering freshly logged-in session cookies."
  (if (and (plist-get client :warmed) (plist-get client :wbi))
      (funcall then)
    (let ((fetch-nav
           (lambda ()
             (etaf-bili--run
              client (list (concat etaf-bili--api-root "/x/web-interface/nav"))
              (lambda (reply)
                (when-let* ((body (plist-get reply :ok))
                            (payload (condition-case nil
                                         (etaf-bili--json body)
                                       (etaf-bili-error nil)))
                            (data (etaf-bili--get payload 'data))
                            (img (etaf-bili--get-in data '(wbi_img img_url)))
                            (sub (etaf-bili--get-in data '(wbi_img sub_url))))
                  (plist-put client :wbi (etaf-bili--mixin-key
                                          (file-name-base img) (file-name-base sub)))
                  (plist-put client :warmed t))
                (funcall then))
              :read))))
      (if (etaf-bili--read-cookie client "buvid3")
          (funcall fetch-nav)
        (etaf-bili--run
         client (list "-o" null-device etaf-bili--referer)
         (lambda (_reply) (funcall fetch-nav))
         :read-write)))))

;;; Stream & Cover Helpers

(defun etaf-bili--stream-url (client bvid cid callback &optional qn)
  "Ask for BVID's playable stream at CID and call CALLBACK with the result.
CALLBACK receives (SELECTED AUDIO-INFO STREAMS REPLY).  Uses WBI-signed
`/x/player/wbi/playurl' with `fnval=4048' to unlock full logged-in quality."
  (let* ((want-qn (or qn etaf-bili-preferred-quality 80))
         (params (list (cons "bvid" bvid)
                       (cons "cid" (number-to-string cid))
                       (cons "qn" (number-to-string want-qn))
                       (cons "fnval" "4048")
                       (cons "fnver" "0")
                       (cons "fourk" "1")
                       (cons "try_look" "1")))
         (path (if (plist-get client :wbi)
                   "/x/player/wbi/playurl"
                 "/x/player/playurl")))
    (etaf-bili--api-call
     client path params
     (lambda (reply)
       (let* ((play (plist-get reply :ok))
              (dash (etaf-bili--get play 'dash))
              (videos (etaf-bili--rows (etaf-bili--get dash 'video)))
              (durl (etaf-bili--rows (etaf-bili--get play 'durl)))
              (streams (etaf-bili--dedup-streams videos))
              (chosen (etaf-bili--pick-stream streams want-qn))
              (audio-info (and dash (etaf-bili--pick-audio dash))))
         (cond
          ((and chosen (plist-get chosen :url))
           (funcall callback chosen audio-info streams reply))
          ((and durl (etaf-bili--get (car durl) 'url))
           (let ((d-entry (car durl))
                 (qual (or (etaf-bili--get play 'quality) 64)))
             (funcall callback
                      (list :id qual :label (etaf-bili--quality-label qual)
                            :codec-label "MP4"
                            :url (etaf-bili--get d-entry 'url)
                            :backup-urls
                            (etaf-bili--rows (etaf-bili--get d-entry 'backup_url)))
                      nil nil reply)))
          (t (funcall callback nil nil nil reply)))))
     t)))

(defun etaf-bili--safe-delete-file (path)
  "Delete PATH when it exists, ignoring filesystem races."
  (when (and (stringp path) (file-exists-p path))
    (condition-case nil
        (delete-file path)
      (file-error nil))))

(defun etaf-bili--prune-cover-cache (directory)
  "Keep at most `etaf-bili--cover-cache-limit' files in DIRECTORY."
  (when (and (stringp directory) (file-directory-p directory))
    (condition-case nil
        (let* ((files (cl-remove-if
                       (lambda (f)
                         (let ((base (file-name-nondirectory f)))
                           (or (string-prefix-p "." base)
                               (file-directory-p f))))
                       (directory-files directory t nil t)))
               (excess (- (length files) etaf-bili--cover-cache-limit)))
          (when (> excess 0)
            (let ((sorted
                   (sort files
                         (lambda (a b)
                           (time-less-p
                            (file-attribute-modification-time (file-attributes a))
                            (file-attribute-modification-time (file-attributes b)))))))
              (dolist (old (seq-take sorted excess))
                (etaf-bili--safe-delete-file old)))))
      (file-error nil))))

(defun etaf-bili--fetch-cover (client url callback)
  "Cache a public cover URL for CLIENT and deliver its local path to CALLBACK.
Only Bilibili's image CDN is accepted.  Never sends or writes cookies.
Returns `(JOB . TEMP-FILE)' or nil when resolved synchronously from cache."
  (if (not (and (stringp url)
                (string-match-p "\\`https?://[A-Za-z0-9.-]+\\.hdslb\\.com/" url)))
      (progn (funcall callback '(:error "封面地址不可用")) nil)
    (let* ((url (replace-regexp-in-string "\\`http:" "https:" url))
           (directory (expand-file-name "covers/" (plist-get client :state-directory)))
           (file (expand-file-name (concat (secure-hash 'sha256 url) ".img") directory)))
      (make-directory directory t)
      (if (file-exists-p file)
          (progn (funcall callback (list :ok file)) nil)
        (let* ((temporary (make-temp-file (expand-file-name ".cover-" directory)))
               (job
                (etaf-bili--run
                 client (list "--fail" "--proto" "=https" "--max-filesize" "2097152"
                              "--output" temporary "--" url)
                 (lambda (reply)
                   (if (and (plist-member reply :ok)
                            (file-exists-p temporary)
                            (> (or (file-attribute-size (file-attributes temporary)) 0) 0))
                       (progn
                         (rename-file temporary file t)
                         (when (zerop (random 25))
                           (etaf-bili--prune-cover-cache directory))
                         (funcall callback (list :ok file)))
                     (etaf-bili--safe-delete-file temporary)
                     (funcall callback (list :error "封面加载失败，仍可播放视频"))))
                 :none)))
          (cons job temporary))))))

;;; Curl Dispatch Helpers

(defun etaf-bili--api-videos (client path params callback &optional signed)
  "Warm CLIENT, GET PATH with PARAMS, and deliver parsed video rows to CALLBACK."
  (etaf-bili--warm
   client
   (lambda ()
     (etaf-bili--api-call
      client path params
      (lambda (reply)
        (if-let* ((data (plist-get reply :ok)))
            (funcall callback (list :ok (etaf-bili-parse-videos data)))
          (funcall callback reply)))
      signed))))

(defun etaf-bili--call-feed (client op request callback)
  "Dispatch discovery and feed operation OP for CLIENT and REQUEST."
  (pcase op
    (:popular
     (etaf-bili--api-videos
      client "/x/web-interface/popular"
      (list (cons "ps" "20")
            (cons "pn" (number-to-string (or (plist-get request :page) 1))))
      callback))
    (:ranking
     (etaf-bili--api-videos
      client "/x/web-interface/ranking/v2"
      (list (cons "rid" (number-to-string (or (plist-get request :rid) 0)))
            (cons "type" "all"))
      callback))
    (:rcmd
     (etaf-bili--api-videos
      client "/x/web-interface/wbi/index/top/feed/rcmd"
      (list (cons "ps" "20") (cons "fresh_type" "4")
            (cons "fresh_idx" (number-to-string (or (plist-get request :page) 1)))
            (cons "feed_version" "V8"))
      callback t))
    (:toview
     (etaf-bili--api-videos client "/x/v2/history/toview" nil callback))
    (:fav-list
     (etaf-bili--api-videos
      client "/x/v3/fav/resource/list"
      (list (cons "media_id" (number-to-string (or (plist-get request :media-id) 0)))
            (cons "pn" (number-to-string (or (plist-get request :page) 1)))
            (cons "ps" "20"))
      callback))
    (:space
     (etaf-bili--api-videos
      client "/x/space/wbi/arc/search"
      (list (cons "mid" (number-to-string (or (plist-get request :mid) 0)))
            (cons "pn" (number-to-string (or (plist-get request :page) 1)))
            (cons "ps" "20"))
      callback t))
    (:search
     (let ((params (append
                    (list (cons "search_type" "video")
                          (cons "keyword" (or (plist-get request :keyword) ""))
                          (cons "page" (number-to-string (or (plist-get request :page) 1))))
                    (when-let* ((order (plist-get request :order)))
                      (unless (equal order "totalrank")
                        (list (cons "order" order))))
                    (when-let* ((dur (plist-get request :duration)))
                      (when (and (numberp dur) (> dur 0))
                        (list (cons "duration" (number-to-string dur))))))))
       (etaf-bili--api-videos
        client "/x/web-interface/wbi/search/type" params callback t)))
    (:related
     (etaf-bili--api-videos
      client "/x/web-interface/archive/related"
      (list (cons "bvid" (or (plist-get request :bvid) "")))
      callback))))

(defun etaf-bili--call-cursor-feed (client op request callback)
  "Dispatch cursor-paginated feed or folder operation OP for CLIENT."
  (etaf-bili--warm
   client
   (lambda ()
     (pcase op
       (:dynamic
        (let ((params (append (list (cons "type" "video"))
                              (when-let* ((off (plist-get request :offset)))
                                (list (cons "offset" off))))))
          (etaf-bili--api-call
           client "/x/polymer/web-dynamic/v1/feed/all" params
           (lambda (reply)
             (if-let* ((data (plist-get reply :ok)))
                 (funcall callback
                          (list :ok (etaf-bili-parse-videos data)
                                :offset (etaf-bili--get data 'offset)
                                :has-more (etaf-bili--get data 'has_more)))
               (funcall callback reply))))))
       (:history
        (let ((params (append (list (cons "type" "archive") (cons "ps" "20"))
                              (when-let* ((m (plist-get request :max)))
                                (list (cons "max" (number-to-string m))))
                              (when-let* ((va (plist-get request :view-at)))
                                (list (cons "view_at" (number-to-string va)))))))
          (etaf-bili--api-call
           client "/x/web-interface/history/cursor" params
           (lambda (reply)
             (if-let* ((data (plist-get reply :ok)))
                 (let ((cursor (etaf-bili--get data 'cursor)))
                   (funcall callback
                            (list :ok (etaf-bili-parse-videos data)
                                  :max (etaf-bili--get cursor 'max)
                                  :view-at (etaf-bili--get cursor 'view_at))))
               (funcall callback reply))))))
       (:fav-folders
        (etaf-bili--api-call
         client "/x/v3/fav/folder/created/list-all"
         (list (cons "up_mid" (number-to-string (or (plist-get request :mid) 0))))
         (lambda (reply)
           (if-let* ((data (plist-get reply :ok)))
               (funcall
                callback
                (list :ok
                      (mapcar (lambda (f)
                                (list :id (etaf-bili--get f 'id)
                                      :title (or (etaf-bili--get f 'title) "默认收藏夹")
                                      :count (or (etaf-bili--get f 'media_count) 0)))
                              (etaf-bili--rows (etaf-bili--get data 'list)))))
             (funcall callback reply)))))))))

(defun etaf-bili--build-play-source (data page-entry bvid cid chosen audio-info streams)
  "Build normalized `etaf-video' source plist from resolved play metadata."
  (let* ((dim (plist-get data :dimension))
         (width (or (plist-get chosen :width) (plist-get page-entry :width)
                    (car-safe dim) 1280))
         (height (or (plist-get chosen :height) (plist-get page-entry :height)
                     (cdr-safe dim) 720))
         (fps (or (plist-get chosen :fps) 30.0))
         (dur (or (and page-entry (> (or (plist-get page-entry :duration) 0) 0)
                       (plist-get page-entry :duration))
                  (plist-get data :duration) 0))
         (audio-urls (plist-get audio-info :urls))
         (audio-primary (car-safe audio-urls)))
    (append
     (list :kind 'url :url (plist-get chosen :url)
           :bvid bvid :aid (plist-get data :aid) :cid cid
           :title (plist-get data :title)
           :part-title (and page-entry (plist-get page-entry :part))
           :part-index (or (and page-entry (plist-get page-entry :page)) 1)
           :duration dur :width width :height height :fps fps :audio t
           :quality-id (plist-get chosen :id)
           :quality-label (plist-get chosen :label)
           :codec-label (plist-get chosen :codec-label)
           :backup-urls (plist-get chosen :backup-urls)
           :headers (list (cons "Referer" etaf-bili--referer)
                          (cons "User-Agent" etaf-bili--user-agent))
           :description (plist-get data :description)
           :author (plist-get data :author) :mid (plist-get data :mid)
           :views (plist-get data :views) :danmaku (plist-get data :danmaku)
           :likes (plist-get data :likes) :coins (plist-get data :coins)
           :favorites (plist-get data :favorites) :date (plist-get data :date)
           :tname (plist-get data :tname) :cover (plist-get data :cover)
           :pages (plist-get data :pages) :season (plist-get data :season))
     (when audio-primary
       (append
        (list :audio-url audio-primary :audio-backup-urls (cdr audio-urls))
        (when-let* ((aid (plist-get audio-info :id))) (list :audio-id aid))
        (when-let* ((albl (plist-get audio-info :label)))
          (list :audio-label albl))))
     (when streams (list :streams streams)))))

(defun etaf-bili--call-play (client request callback)
  "Resolve full video metadata and DASH stream for `:play' REQUEST."
  (etaf-bili--warm
   client
   (lambda ()
     (let ((req-cid (plist-get request :cid))
           (req-qn (plist-get request :qn))
           (req-bvid (plist-get request :bvid))
           (req-aid (plist-get request :aid)))
       (etaf-bili-client-call
        client (if req-bvid (list :op :video :bvid req-bvid)
                 (list :op :video :aid req-aid))
        (lambda (info)
          (if-let* ((data (plist-get info :ok))
                    (bvid (plist-get data :bvid))
                    (pages (plist-get data :pages))
                    (page-entry
                     (or (and req-cid
                              (cl-find req-cid pages
                                       :key (lambda (p) (plist-get p :cid))))
                         (car pages)))
                    (cid (or req-cid (plist-get page-entry :cid)
                             (plist-get data :cid))))
              (etaf-bili--stream-url
               client bvid cid
               (lambda (chosen audio-info streams reply)
                 (if (and chosen (plist-get chosen :url))
                     (funcall callback
                              (list :ok (etaf-bili--build-play-source
                                         data page-entry bvid cid
                                         chosen audio-info streams)))
                   (funcall callback
                            (or (and (plist-get reply :error) reply)
                                (list :error "No stream URL in the reply")))))
               req-qn)
            (funcall callback
                     (or info (list :error "Video metadata missing"))))))))))

(defun etaf-bili--parse-player-info (data)
  "Parse `/x/player/wbi/v2' DATA into resume time, subtitles, and chapters."
  (let* ((lpt (or (etaf-bili--get data 'last_play_time) 0))
         (subs (mapcar (lambda (s)
                         (list :lan (or (etaf-bili--get s 'lan) "")
                               :label (or (etaf-bili--get s 'lan_doc)
                                          (etaf-bili--get s 'lan) "字幕")
                               :url (etaf-bili--https-url
                                     (etaf-bili--get s 'subtitle_url))))
                       (etaf-bili--rows
                        (etaf-bili--get-in data '(subtitle subtitles)))))
         (chapters (mapcar (lambda (vp)
                             (list :from (or (etaf-bili--get vp 'from) 0)
                                   :to (or (etaf-bili--get vp 'to) 0)
                                   :title (or (etaf-bili--get vp 'content) "")))
                           (etaf-bili--rows (etaf-bili--get data 'view_points)))))
    (list :last-play-time (if (and (numberp lpt) (> lpt 0))
                              (/ (float lpt) 1000.0)
                            0)
          :subtitles (seq-filter
                      (lambda (s) (not (string-empty-p (plist-get s :url))))
                      subs)
          :chapters chapters)))

(defun etaf-bili--call-watch-aux (client op request callback)
  "Dispatch video metadata, subtitle, danmaku, and comment operation OP."
  (pcase op
    (:resolve-url
     (etaf-bili--run
      client (list "-I" "-o" null-device "-w" "%{url_effective}"
                   (plist-get request :url))
      (lambda (reply)
        (if-let* ((resolved (plist-get reply :ok))
                  (target (etaf-bili-parse-target resolved)))
            (funcall callback (list :ok target))
          (funcall callback (list :error "无法解析短链接指向的视频"))))
      :none))
    (:video
     (etaf-bili--warm
      client
      (lambda ()
        (let ((params (if-let* ((bvid (plist-get request :bvid)))
                          (list (cons "bvid" bvid))
                        (list (cons "aid" (number-to-string
                                           (or (plist-get request :aid) 0)))))))
          (etaf-bili--api-call
           client "/x/web-interface/view" params
           (lambda (reply)
             (if-let* ((data (plist-get reply :ok)))
                 (funcall callback (list :ok (etaf-bili--parse-video-detail data)))
               (funcall callback reply))))))))
    (:player-info
     (etaf-bili--warm
      client
      (lambda ()
        (etaf-bili--api-call
         client "/x/player/wbi/v2"
         (list (cons "bvid" (or (plist-get request :bvid) ""))
               (cons "cid" (number-to-string (or (plist-get request :cid) 0))))
         (lambda (reply)
           (if-let* ((data (plist-get reply :ok)))
               (funcall callback (list :ok (etaf-bili--parse-player-info data)))
             (funcall callback reply)))
         t))))
    (:subtitle-body
     (let ((url (etaf-bili--https-url (plist-get request :url))))
       (if (string-empty-p url)
           (funcall callback '(:ok nil))
         (etaf-bili--run
          client (list url)
          (lambda (reply)
            (if-let* ((body (plist-get reply :ok)))
                (funcall callback (list :ok (etaf-bili--parse-subtitle-json body)))
              (funcall callback reply)))
          :none))))
    (:danmaku
     (let ((cid (plist-get request :cid)))
       (if (not (and (numberp cid) (> cid 0)))
           (funcall callback '(:ok nil))
         (etaf-bili--run
          client (list "--compressed"
                       (format "https://comment.bilibili.com/%d.xml" cid))
          (lambda (reply)
            (if-let* ((body (plist-get reply :ok)))
                (funcall callback (list :ok (etaf-bili--parse-danmaku-xml body)))
              (funcall callback reply)))
          :read))))
    (:comments
     (etaf-bili--warm
      client
      (lambda ()
        (etaf-bili--api-call
         client "/x/v2/reply/wbi/main"
         (list (cons "type" "1")
               (cons "oid" (number-to-string (or (plist-get request :aid) 0)))
               (cons "mode" "3")
               (cons "next" (number-to-string (or (plist-get request :page) 0))))
         (lambda (reply)
           (if-let* ((data (plist-get reply :ok)))
               (funcall callback (list :ok (etaf-bili--parse-comments data)))
             (funcall callback reply)))
         t))))))

(defun etaf-bili--call-action (client op request callback)
  "Dispatch authenticated POST action OP for CLIENT and REQUEST."
  (pcase op
    (:like
     (etaf-bili--api-post
      client "/x/web-interface/archive/like"
      (list (cons "bvid" (or (plist-get request :bvid) ""))
            (cons "like" (number-to-string (or (plist-get request :like) 1))))
      callback))
    (:coin
     (etaf-bili--api-post
      client "/x/web-interface/coin/add"
      (list (cons "bvid" (or (plist-get request :bvid) ""))
            (cons "multiply" (number-to-string (or (plist-get request :multiply) 1)))
            (cons "select_like" "1"))
      callback))
    (:toview-add
     (etaf-bili--api-post
      client "/x/v2/history/toview/add"
      (list (cons "bvid" (or (plist-get request :bvid) "")))
      callback))
    (:fav-add
     (etaf-bili--api-post
      client "/x/v3/fav/resource/deal"
      (list (cons "rid" (number-to-string (or (plist-get request :aid) 0)))
            (cons "type" "2")
            (cons "add_media_ids"
                  (number-to-string (or (plist-get request :folder-id) 0))))
      callback))
    (:heartbeat
     (etaf-bili--api-post
      client "/x/click-interface/web/heartbeat"
      (list (cons "aid" (number-to-string (or (plist-get request :aid) 0)))
            (cons "cid" (number-to-string (or (plist-get request :cid) 0)))
            (cons "played_time"
                  (number-to-string
                   (max 0 (round (or (plist-get request :played-time) 0))))))
      callback))))

;;; Public client dispatch

(defun etaf-bili-client-call (client request callback)
  "Perform one REQUEST through CLIENT and deliver the result to CALLBACK.
CLIENT is either the plist `etaf-bili-make-client' returns or a function
accepting (REQUEST CALLBACK); tests inject the function through
`etaf-bili-client-factory'.

CALLBACK receives `(:ok DATA)' or `(:error MESSAGE :hint HINT)'."
  (if (functionp client)
      (funcall client request callback)
    (etaf-bili--call-curl client request callback)))

(defun etaf-bili--call-curl (client request callback)
  "Perform REQUEST through the curl CLIENT implementation."
  (let ((op (plist-get request :op)))
    (cond
     ((eq op :cover)
      (let ((pair (etaf-bili--fetch-cover client (plist-get request :url) callback)))
        (if (consp pair) (car pair) pair)))
     ((eq op :cover-tracked)
      (etaf-bili--fetch-cover client (plist-get request :url) callback))
     ((eq op :play)
      (etaf-bili--call-play client request callback))
     ((memq op '(:popular :ranking :rcmd :toview :fav-list :space :search :related))
      (etaf-bili--call-feed client op request callback))
     ((memq op '(:dynamic :history :fav-folders))
      (etaf-bili--call-cursor-feed client op request callback))
     ((memq op '(:resolve-url :video :player-info :subtitle-body :danmaku :comments))
      (etaf-bili--call-watch-aux client op request callback))
     ((memq op '(:like :coin :toview-add :fav-add :heartbeat))
      (etaf-bili--call-action client op request callback))
     (t
      (funcall callback (list :error (format "Unknown operation: %S" op)))))))

(provide 'etaf-bili-service)
;;; etaf-bili-service.el ends here
