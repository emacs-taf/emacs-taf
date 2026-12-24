;;; etaf-bili-parse.el --- Bilibili configuration, WBI signing, and parsers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure configuration, target parsing, WBI query signing, JSON helpers,
;; DASH stream selection, and response parsers for Bilibili web APIs.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url-util)

(define-error 'etaf-bili-error "Bilibili client error")

(defcustom etaf-bili-state-directory
  (locate-user-emacs-file "etaf-bili/")
  "Directory holding the client's cookie jar, cover cache and local state."
  :type 'directory
  :group 'etaf-bili)

(defcustom etaf-bili-request-timeout 20
  "Seconds before one backend request is abandoned."
  :type 'number
  :group 'etaf-bili)

(defcustom etaf-bili-curl-program "curl"
  "curl executable used for every request."
  :type 'string
  :group 'etaf-bili)

(defcustom etaf-bili-preferred-quality 80
  "Preferred Bilibili quality id when opening a video (80 = 1080P)."
  :type 'integer
  :group 'etaf-bili)

(defcustom etaf-bili-preferred-codecs '("avc" "hev" "av01")
  "Ordered video codec prefix preference when selecting a DASH track.
H.264 (`avc') is preferred first for broad hardware decoding and low CPU."
  :type '(repeat string)
  :group 'etaf-bili)

(defconst etaf-bili--api-root "https://api.bilibili.com"
  "Root of the web API endpoints this client calls.")

(defconst etaf-bili--referer "https://www.bilibili.com"
  "Referer sent with API and stream requests.")

(defconst etaf-bili--user-agent
  (concat "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
          "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
  "Browser user agent sent with every request.")

(defconst etaf-bili--cover-cache-limit 400
  "Maximum cached cover files kept under `etaf-bili-state-directory/covers/'.")

(defconst etaf-bili--mixin-key-tab
  [46 47 18 2 53 8 23 32 15 50 10 31 58 3 45 35
   27 43 5 49 33 9 42 19 29 28 14 39 12 38 41 13
   37 48 7 16 24 55 40 61 26 17 0 1 60 51 30 4
   22 25 54 21 56 59 6 63 57 62 11 36 20 34 44 52]
  "WBI permutation table: index i of the mixed key comes from TAB[i].")

(defconst etaf-bili-ranking-partitions
  '((0 . "全站") (188 . "科技") (36 . "知识") (4 . "游戏") (1 . "动画") (3 . "音乐"))
  "Ranking partition id and display name pairs.")

(defconst etaf-bili-search-orders
  '(("totalrank" . "综合") ("click" . "最多播放")
    ("pubdate" . "最新发布") ("dm" . "最多弹幕"))
  "Search sort order values and display labels.")

(defvar etaf-bili-client-factory nil
  "Function returning the backend client used by new sessions.
It is called with no arguments and must return a client built by
`etaf-bili-make-client', or any function accepting (REQUEST CALLBACK) as
`etaf-bili-client-call' documents.  Nil selects the default curl client;
tests bind this to a fake client.")

;;; Direct target parsing (BV / av / URL)

(defun etaf-bili-parse-target (input)
  "Parse INPUT as a direct Bilibili video target, or return nil.
Recognizes BV ids, av numbers, bilibili.com video URLs (including optional
`p=' part index and `t=' start seconds) and b23.tv short URLs.
Returns a plist with `:bvid', `:aid' or `:short-url' plus optional `:page'
and `:start'."
  (when (stringp input)
    (let* ((text (string-trim input))
           (page (when (string-match "[?&]p=\\([0-9]+\\)" text)
                   (string-to-number (match-string 1 text))))
           (start (when (string-match "[?&]t=\\([0-9]+\\(?:\\.[0-9]+\\)?\\)" text)
                    (string-to-number (match-string 1 text))))
           (base
            (cond
             ((string-match "\\(BV[0-9A-Za-z]\\{10\\}\\)" text)
              (list :bvid (match-string 1 text)))
             ((string-match
               "\\`\\(?:https?://\\(?:www\\|m\\)\\.bilibili\\.com/video/\\)?[aA][vV]\\([0-9]+\\)"
               text)
              (list :aid (string-to-number (match-string 1 text))))
             ((string-match "\\(https?://b23\\.tv/[0-9A-Za-z_-]+\\)" text)
              (list :short-url (match-string 1 text)))
             (t nil))))
      (when base
        (append base
                (when (and page (> page 0)) (list :page page))
                (when (and start (> start 0)) (list :start start)))))))

;;; WBI signing

(defun etaf-bili--mixin-key (img-key sub-key)
  "Return the WBI mixin key from IMG-KEY and SUB-KEY."
  (let* ((raw (concat img-key sub-key))
         (length (length raw)))
    (unless (> length 0)
      (signal 'etaf-bili-error (list "Empty WBI keys")))
    (substring
     (apply #'string
            (mapcar (lambda (index) (aref raw (min index (1- length))))
                    etaf-bili--mixin-key-tab))
     0 (min 32 length))))

(defun etaf-bili--urlencode (text)
  "Urlencode TEXT the way `encodeURIComponent' and Bilibili WBI expect."
  (url-hexify-string
   (or text "")
   (string-to-list
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")))

(defun etaf-bili-wbi-query (params mixin-key &optional wts)
  "Sign PARAMS with MIXIN-KEY and return the query string with `w_rid'.
PARAMS is an alist of string keys and values; a `wts' timestamp (defaulting
to the current time) is appended, the result is sorted by key and encoded
like `encodeURIComponent' before the MD5, and `w_rid' is appended to the
returned query."
  (unless mixin-key
    (signal 'etaf-bili-error (list "WBI keys are not available")))
  (let* ((params (append params
                         (list (cons "wts"
                                     (or wts
                                         (number-to-string
                                          (time-convert nil 'integer)))))))
         (sorted (sort (copy-sequence params)
                       (lambda (a b) (string< (car a) (car b)))))
         (query (mapconcat (lambda (pair)
                             (format "%s=%s"
                                     (etaf-bili--urlencode (car pair))
                                     (etaf-bili--urlencode (cdr pair))))
                           sorted "&"))
         (rid (secure-hash 'md5 (concat query mixin-key))))
    (concat query "&w_rid=" rid)))

;;; JSON helpers

(defun etaf-bili--get (alist key)
  "Return KEY's value in ALIST."
  (and (listp alist) (cdr (assq key alist))))

(defun etaf-bili--rows (value)
  "Return the elements of a JSON array VALUE in either json.el shape."
  (cond
   ((null value) nil)
   ((and (consp value) (eq (car value) 'list)) (cdr value))
   ((listp value) (append value nil))
   (t nil)))

(defun etaf-bili--get-in (alist keys)
  "Walk KEYS through nested ALISTs, returning nil when a step is missing."
  (let ((value alist))
    (while (and keys value)
      (setq value (and (listp value) (etaf-bili--get value (car keys)))
            keys (cdr keys)))
    value))

(defun etaf-bili--https-url (url)
  "Normalize protocol-relative or http URL to https, or return empty string."
  (cond
   ((not (stringp url)) "")
   ((string-prefix-p "//" url) (concat "https:" url))
   ((string-prefix-p "http://" url) (concat "https://" (substring url 7)))
   (t url)))

(defun etaf-bili--json (body)
  "Parse BODY as a JSON object alist, signaling on malformed data."
  (unless (stringp body)
    (signal 'etaf-bili-error (list "Bilibili returned a non-JSON response")))
  (condition-case nil
      (json-parse-string body :object-type 'alist :array-type 'list)
    ((json-parse-error json-error)
     (signal 'etaf-bili-error
             (list "Bilibili returned a non-JSON response")))))

;;; Presentation & video list parsers

(defun etaf-bili-clean-title (title)
  "Return TITLE without search highlighting markup and HTML entities."
  (when title
    (let ((text (replace-regexp-in-string "<[^>]*>" "" title)))
      (dolist (pair '(("&amp;" . "&") ("&lt;" . "<") ("&gt;" . ">")
                      ("&quot;" . "\"") ("&#39;" . "'") ("&apos;" . "'")))
        (setq text (replace-regexp-in-string
                    (regexp-quote (car pair)) (cdr pair) text)))
      text)))

(defun etaf-bili--seconds (duration)
  "Return DURATION in seconds from a number or `MM:SS'/`HH:MM:SS' string."
  (save-match-data
    (cond
     ((numberp duration) (round duration))
     ((stringp duration)
      (let ((parts (mapcar #'string-to-number (split-string duration ":" t))))
        (pcase (length parts)
          (3 (+ (* (nth 0 parts) 3600) (* (nth 1 parts) 60) (nth 2 parts)))
          (2 (+ (* (nth 0 parts) 60) (nth 1 parts)))
          (1 (car parts))
          (_ 0))))
     (t 0))))

(defun etaf-bili--parse-fps (rate)
  "Parse a Bilibili DASH frameRate string or number into a float, or nil."
  (cond
   ((and (numberp rate) (> rate 0)) (float rate))
   ((stringp rate)
    (cond
     ((string-match "\\`\\([0-9.]+\\)/\\([0-9.]+\\)\\'" rate)
      (let ((n (string-to-number (match-string 1 rate)))
            (d (string-to-number (match-string 2 rate))))
        (when (> d 0) (/ (float n) d))))
     ((string-match-p "\\`[0-9.]+\\'" rate)
      (let ((v (string-to-number rate)))
        (when (> v 0) (float v))))
     (t nil)))
   (t nil)))

(defun etaf-bili--date (value)
  "Return VALUE as a `YYYY-MM-DD' string."
  (cond
   ((and (numberp value) (> value 0))
    (format-time-string "%Y-%m-%d" (seconds-to-time value)))
   ((stringp value)
    (if (string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" value)
        (match-string 1 value)
      value))
   (t "")))

(defun etaf-bili--views (value)
  "Return a view count VALUE as a display string."
  (cond
   ((numberp value) (number-to-string value))
   ((stringp value) value)
   (t "")))

(defun etaf-bili--parse-video-extra (src entry dyn-author)
  "Extract optional metadata fields for one video from SRC, ENTRY, DYN-AUTHOR."
  (let* ((mid (or (etaf-bili--get src 'mid)
                  (etaf-bili--get-in src '(owner mid))
                  (etaf-bili--get-in src '(upper mid))
                  (etaf-bili--get dyn-author 'mid)
                  (etaf-bili--get entry 'author_mid)
                  0))
         (danmaku (etaf-bili--views
                   (or (etaf-bili--get-in src '(stat danmaku))
                       (etaf-bili--get-in src '(stat danmaku_text))
                       (etaf-bili--get src 'video_review)
                       "")))
         (likes (or (etaf-bili--get-in src '(stat like))
                    (etaf-bili--get src 'like)
                    0))
         (videos (or (etaf-bili--get src 'videos) (etaf-bili--get src 'page) 1))
         (prog (etaf-bili--get entry 'progress))
         (desc (or (etaf-bili--get src 'desc)
                   (etaf-bili--get src 'description)
                   (etaf-bili--get src 'intro)
                   ""))
         (tname (or (etaf-bili--get src 'tname) ""))
         (rcmd (or (etaf-bili--get-in src '(rcmd_reason content))
                   (let ((r (etaf-bili--get src 'rcmd_reason)))
                     (and (stringp r) r)))))
    (append
     (when (and (numberp mid) (> mid 0)) (list :mid mid))
     (when (and (stringp danmaku) (not (string-empty-p danmaku)))
       (list :danmaku danmaku))
     (when (and (numberp likes) (> likes 0)) (list :likes likes))
     (when (and (numberp videos) (> videos 1)) (list :videos videos))
     (when (and (numberp prog) (> prog 0)) (list :progress prog))
     (when (and (stringp desc) (not (string-empty-p desc))) (list :desc desc))
     (when (and (stringp tname) (not (string-empty-p tname))) (list :tname tname))
     (when (and (stringp rcmd) (not (string-empty-p rcmd)))
       (list :rcmd-reason rcmd)))))

(defun etaf-bili--parse-video (entry)
  "Parse one API video ENTRY into the application's row plist.
Handles popular, ranking, search, rcmd, dynamic, history, toview, fav,
space and related item shapes."
  (let* ((dyn-archive (etaf-bili--get-in entry '(modules module_dynamic major archive)))
         (dyn-author (etaf-bili--get-in entry '(modules module_author)))
         (hist (etaf-bili--get entry 'history))
         (src (or dyn-archive entry))
         (bvid (or (etaf-bili--get src 'bvid)
                   (etaf-bili--get src 'bv_id)
                   (etaf-bili--get hist 'bvid)
                   ""))
         (aid (or (etaf-bili--get src 'aid)
                  (etaf-bili--get src 'id)
                  (etaf-bili--get hist 'oid)
                  0))
         (title (or (etaf-bili-clean-title (etaf-bili--get src 'title)) ""))
         (author (or (etaf-bili--get src 'author)
                     (etaf-bili--get-in src '(owner name))
                     (etaf-bili--get-in src '(upper name))
                     (etaf-bili--get dyn-author 'name)
                     (etaf-bili--get entry 'author_name)
                     ""))
         (duration (etaf-bili--seconds
                    (or (etaf-bili--get src 'duration)
                        (etaf-bili--get src 'duration_text)
                        (etaf-bili--get src 'length)
                        0)))
         (views (etaf-bili--views
                 (or (etaf-bili--get src 'play)
                     (etaf-bili--get-in src '(stat view))
                     (etaf-bili--get-in src '(stat play))
                     (etaf-bili--get-in src '(cnt_info play))
                     "")))
         (date (etaf-bili--date
                (or (etaf-bili--get src 'pubdate)
                    (etaf-bili--get src 'created)
                    (etaf-bili--get src 'pubtime)
                    (etaf-bili--get entry 'view_at)
                    (etaf-bili--get dyn-author 'pub_ts)
                    "")))
         (cover (etaf-bili--https-url
                 (or (etaf-bili--get src 'pic)
                     (etaf-bili--get src 'cover)
                     (etaf-bili--get entry 'cover)
                     ""))))
    (append
     (list :bvid bvid
           :aid (if (numberp aid) aid (string-to-number (format "%s" aid)))
           :title title :author author :duration duration
           :views views :date date :cover cover)
     (etaf-bili--parse-video-extra src entry dyn-author))))

(defun etaf-bili-parse-videos (data)
  "Parse a video list response DATA into row plists.
Supports list, result, item, items, medias, list.vlist and bare list shapes."
  (let ((items
         (cond
          ((and (listp data) (consp (car data)) (symbolp (caar data))
                (or (assq 'list data) (assq 'result data) (assq 'item data)
                    (assq 'items data) (assq 'medias data)))
           (or (let ((lst (etaf-bili--get data 'list)))
                 (if (and (listp lst) (assq 'vlist lst))
                     (etaf-bili--rows (etaf-bili--get lst 'vlist))
                   (etaf-bili--rows lst)))
               (etaf-bili--rows (etaf-bili--get data 'result))
               (etaf-bili--rows (etaf-bili--get data 'item))
               (etaf-bili--rows (etaf-bili--get data 'items))
               (etaf-bili--rows (etaf-bili--get data 'medias))))
          ((listp data) (etaf-bili--rows data))
          (t nil))))
    (seq-filter
     (lambda (row)
       (and (stringp (plist-get row :bvid))
            (not (string-empty-p (plist-get row :bvid)))))
     (mapcar #'etaf-bili--parse-video items))))

;;; Quality, Codec & DASH Stream Selection

(defun etaf-bili--quality-label (id)
  "Return the site's quality name for numeric stream ID."
  (or (cdr (assq id '((16 . "360P") (32 . "480P") (64 . "720P")
                      (74 . "720P60") (80 . "1080P") (112 . "1080P+")
                      (116 . "1080P60") (120 . "4K") (125 . "HDR")
                      (126 . "杜比视界") (127 . "8K"))))
      (format "%s" id)))

(defun etaf-bili--codec-label (codec codecid)
  "Return concise human-readable codec name for CODEC string or CODECID."
  (let ((c (downcase (or codec ""))))
    (cond
     ((or (string-prefix-p "avc" c) (eq codecid 7)) "H.264")
     ((or (string-prefix-p "hev" c) (string-prefix-p "hvc" c) (eq codecid 12))
      "HEVC")
     ((or (string-prefix-p "av01" c) (eq codecid 13)) "AV1")
     ((not (string-empty-p c)) c)
     (t "H.264"))))

(defun etaf-bili--codec-rank (codec)
  "Return preference rank (lower is better) for CODEC string."
  (let ((c (downcase (or codec "")))
        (prefs etaf-bili-preferred-codecs)
        (idx 0)
        (found nil))
    (while (and prefs (not found))
      (if (string-prefix-p (car prefs) c)
          (setq found idx)
        (setq idx (1+ idx) prefs (cdr prefs))))
    (or found 99)))

(defun etaf-bili--cdn-rank (url)
  "Return CDN reliability rank for URL (lower is preferred).
Bilibili frequently places PCDN/MCDN endpoints as `baseUrl' while placing
official `upos-*.bilivideo.com' mirrors in `backupUrl'.  Official UPOS
mirrors are prioritized first."
  (let ((host (and (stringp url)
                   (string-match "\\`https?://\\([^/]+\\)" url)
                   (downcase (match-string 1 url)))))
    (cond
     ((not host) 99)
     ((or (string-match-p
           "mcdn\\.bilivideo\\|szbdyd\\.com\\|mountaintoys\\.cn\\|pcdn" host)
          (string-match-p ":[0-9]+\\'" host))
      3)
     ((string-match-p "\\`upos-.*\\.bilivideo\\.com\\'" host) 0)
     ((string-match-p "\\.bilivideo\\.com\\'" host) 1)
     (t 2))))

(defun etaf-bili--entry-urls (entry)
  "Return (PRIMARY . BACKUPS) URLs from DASH stream ENTRY, preferring UPOS."
  (let* ((primary (or (etaf-bili--get entry 'baseUrl)
                      (etaf-bili--get entry 'base_url)))
         (backups (or (etaf-bili--rows (etaf-bili--get entry 'backupUrl))
                      (etaf-bili--rows (etaf-bili--get entry 'backup_url))))
         (all (delete-dups
               (seq-filter (lambda (u)
                             (and (stringp u) (not (string-empty-p u))))
                           (cons primary backups))))
         (ranked (sort (copy-sequence all)
                       (lambda (a b) (< (etaf-bili--cdn-rank a)
                                        (etaf-bili--cdn-rank b))))))
    (cons (car ranked) (cdr ranked))))

(defun etaf-bili--dedup-streams (videos)
  "Convert DASH VIDEOS array into deduplicated, sorted stream plists.
Picks the best preferred codec per quality id while keeping backup URLs and
native geometry (`width', `height', `fps') so ffprobe is never needed."
  (let ((by-id (make-hash-table :test #'eql))
        (result nil))
    (dolist (entry videos)
      (let* ((id (or (etaf-bili--get entry 'id) 0))
             (urls (etaf-bili--entry-urls entry))
             (url (car urls))
             (codec (or (etaf-bili--get entry 'codecs) ""))
             (codecid (etaf-bili--get entry 'codecid))
             (rank (etaf-bili--codec-rank codec))
             (existing (gethash id by-id)))
        (when (and (stringp url) (not (string-empty-p url))
                   (or (null existing) (< rank (plist-get existing :codec-rank))))
          (puthash id
                   (list :id id
                         :label (etaf-bili--quality-label id)
                         :codec codec
                         :codec-label (etaf-bili--codec-label codec codecid)
                         :codec-rank rank
                         :url url
                         :backup-urls (cdr urls)
                         :width (etaf-bili--get entry 'width)
                         :height (etaf-bili--get entry 'height)
                         :fps (etaf-bili--parse-fps
                               (or (etaf-bili--get entry 'frameRate)
                                   (etaf-bili--get entry 'frame_rate)))
                         :bandwidth (or (etaf-bili--get entry 'bandwidth) 0))
                   by-id))))
    (maphash (lambda (_k v) (push v result)) by-id)
    (sort result (lambda (a b) (> (plist-get a :id) (plist-get b :id))))))

(defun etaf-bili--pick-stream (streams requested-qn)
  "Select the best stream from STREAMS matching REQUESTED-QN.
Prefers exact match, otherwise highest quality at or below REQUESTED-QN,
otherwise the highest available stream."
  (or (and requested-qn
           (cl-find requested-qn streams :key (lambda (s) (plist-get s :id))))
      (and requested-qn
           (cl-find-if (lambda (s) (<= (plist-get s :id) requested-qn)) streams))
      (car streams)))

(defun etaf-bili--audio-label (id bandwidth &optional flac-p)
  "Return a concise user-facing label for a DASH audio track."
  (let ((aid (or id 0))
        (bw (or bandwidth 0)))
    (cond
     ((or flac-p (= aid 30251)) "Hi-Res")
     ((= aid 30250) "杜比")
     ((or (= aid 30280) (>= bw 160000)) "192K")
     ((or (= aid 30232) (>= bw 100000)) "132K")
     ((> bw 0) "64K")
     (t nil))))

(defun etaf-bili--pick-audio (dash)
  "Select the highest-fidelity audio stream from Bilibili DASH payload.
Prefers Hi-Res lossless FLAC (`dash.flac.audio') when present, otherwise
picks the highest-bandwidth track in `dash.audio' (e.g. 192K AAC)."
  (let* ((flac-entry (etaf-bili--get-in dash '(flac audio)))
         (flac-urls (and flac-entry (etaf-bili--entry-urls flac-entry))))
    (if (car-safe flac-urls)
        (let ((id (or (etaf-bili--get flac-entry 'id) 30251))
              (bw (or (etaf-bili--get flac-entry 'bandwidth) 0)))
          (list :urls flac-urls :id id :bandwidth bw
                :label (etaf-bili--audio-label id bw t)))
      (let* ((audios (etaf-bili--rows (etaf-bili--get dash 'audio)))
             (best (car (sort (copy-sequence audios)
                              (lambda (a b)
                                (let ((ba (or (etaf-bili--get a 'bandwidth) 0))
                                      (bb (or (etaf-bili--get b 'bandwidth) 0)))
                                  (if (= ba bb)
                                      (> (or (etaf-bili--get a 'id) 0)
                                         (or (etaf-bili--get b 'id) 0))
                                    (> ba bb)))))))
             (urls (and best (etaf-bili--entry-urls best))))
        (when (car-safe urls)
          (let ((id (or (etaf-bili--get best 'id) 0))
                (bw (or (etaf-bili--get best 'bandwidth) 0)))
            (list :urls urls :id id :bandwidth bw
                  :label (etaf-bili--audio-label id bw nil))))))))

;;; Danmaku, Subtitles, Comments & Detail Parsers

(defun etaf-bili--parse-danmaku-xml (xml-text)
  "Parse Bilibili danmaku XML-TEXT into a sorted list of plists.
Each entry carries `:time' (float seconds), `:mode' (integer),
`:color' (`#RRGGBB'), and `:text'."
  (let (entries)
    (when (and (stringp xml-text) (not (string-empty-p xml-text)))
      (with-temp-buffer
        (insert xml-text)
        (goto-char (point-min))
        (while (re-search-forward
                "<d p=\"\\([^\"]+\\)\">\\([^<]*\\)</d>" nil t)
          (let* ((raw-attrs (match-string 1))
                 (raw-text (match-string 2))
                 (attrs (split-string raw-attrs ","))
                 (time (string-to-number (or (nth 0 attrs) "0")))
                 (mode (string-to-number (or (nth 1 attrs) "1")))
                 (rgb (string-to-number (or (nth 3 attrs) "16777215")))
                 (color (format "#%06X" (logand rgb #xffffff)))
                 (text (string-trim (etaf-bili-clean-title raw-text))))
            (unless (string-empty-p text)
              (push (list :time (float time) :mode mode
                          :color color :text text)
                    entries))))))
    (sort entries (lambda (a b) (< (plist-get a :time) (plist-get b :time))))))

(defun etaf-bili--parse-subtitle-json (body)
  "Parse Bilibili JSON subtitle BODY into sorted `(START END TEXT)' cues."
  (when (and (stringp body) (not (string-empty-p body)))
    (condition-case nil
        (let* ((payload (etaf-bili--json body))
               (rows (etaf-bili--rows (etaf-bili--get payload 'body)))
               cues)
          (dolist (row rows)
            (let ((from (etaf-bili--get row 'from))
                  (to (etaf-bili--get row 'to))
                  (text (string-trim (or (etaf-bili--get row 'content) ""))))
              (when (and (numberp from) (numberp to) (not (string-empty-p text)))
                (push (list (float from) (float to)
                            (replace-regexp-in-string "[\r\n]+" " " text))
                      cues))))
          (sort cues (lambda (a b) (< (car a) (car b)))))
      (etaf-bili-error nil))))

(defun etaf-bili--parse-comment (reply &optional top-p)
  "Parse one Bilibili comment REPLY alist into a plist."
  (when (listp reply)
    (let* ((member (etaf-bili--get reply 'member))
           (content (etaf-bili--get reply 'content))
           (sub (etaf-bili--rows (etaf-bili--get reply 'replies)))
           (msg (string-trim (or (etaf-bili--get content 'message) ""))))
      (unless (string-empty-p msg)
        (list :rpid (or (etaf-bili--get reply 'rpid) 0)
              :author (or (etaf-bili--get member 'uname) "用户")
              :likes (or (etaf-bili--get reply 'like) 0)
              :time (etaf-bili--date (etaf-bili--get reply 'ctime))
              :message msg
              :top (and top-p t)
              :replies (cl-loop for r in (seq-take sub 2)
                                for parsed = (etaf-bili--parse-comment r nil)
                                when parsed collect parsed))))))

(defun etaf-bili--parse-comments (data)
  "Parse `/x/v2/reply/wbi/main' DATA into a flat list of top + hot comments."
  (let* ((top-upper (etaf-bili--get-in data '(top upper)))
         (top-list (etaf-bili--rows (etaf-bili--get data 'top_replies)))
         (replies (etaf-bili--rows (etaf-bili--get data 'replies)))
         (seen (make-hash-table :test #'equal))
         (out nil))
    (dolist (entry (append (when top-upper (list top-upper)) top-list))
      (when-let* ((parsed (etaf-bili--parse-comment entry t)))
        (unless (gethash (plist-get parsed :rpid) seen)
          (puthash (plist-get parsed :rpid) t seen)
          (push parsed out))))
    (dolist (entry replies)
      (when-let* ((parsed (etaf-bili--parse-comment entry nil)))
        (unless (gethash (plist-get parsed :rpid) seen)
          (puthash (plist-get parsed :rpid) t seen)
          (push parsed out))))
    (nreverse out)))

(defun etaf-bili--parse-video-pages (pages-raw dw dh)
  "Parse PAGES-RAW into normalized part plists using default DW and DH."
  (cl-loop for p in pages-raw
           for idx from 1
           for pdim = (etaf-bili--get p 'dimension)
           collect (list :page (or (etaf-bili--get p 'page) idx)
                         :cid (etaf-bili--get p 'cid)
                         :part (or (etaf-bili-clean-title (etaf-bili--get p 'part))
                                   (format "P%d" idx))
                         :duration (etaf-bili--seconds (etaf-bili--get p 'duration))
                         :width (or (etaf-bili--get pdim 'width) dw)
                         :height (or (etaf-bili--get pdim 'height) dh))))

(defun etaf-bili--parse-video-season (sections)
  "Flatten UGC season SECTIONS into episode plists."
  (cl-loop for sec in sections
           append
           (cl-loop for ep in (etaf-bili--rows (etaf-bili--get sec 'episodes))
                    collect
                    (list :bvid (etaf-bili--get ep 'bvid)
                          :aid (etaf-bili--get ep 'aid)
                          :cid (etaf-bili--get ep 'cid)
                          :title (or (etaf-bili-clean-title
                                      (etaf-bili--get ep 'title))
                                     "")
                          :duration (etaf-bili--seconds
                                     (or (etaf-bili--get-in ep '(arc duration))
                                         (etaf-bili--get-in ep '(page duration))
                                         0))))))

(defun etaf-bili--parse-video-detail (data)
  "Parse `/x/web-interface/view' DATA into rich video metadata plist."
  (let* ((dim (etaf-bili--get data 'dimension))
         (dw (etaf-bili--get dim 'width))
         (dh (etaf-bili--get dim 'height))
         (pages (etaf-bili--parse-video-pages
                 (etaf-bili--rows (etaf-bili--get data 'pages)) dw dh))
         (season (etaf-bili--parse-video-season
                  (etaf-bili--rows
                   (etaf-bili--get-in data '(ugc_season sections)))))
         (first-page (car pages)))
    (list :bvid (or (etaf-bili--get data 'bvid) "")
          :aid (or (etaf-bili--get data 'aid) 0)
          :cid (or (plist-get first-page :cid) (etaf-bili--get data 'cid))
          :title (or (etaf-bili-clean-title (etaf-bili--get data 'title)) "")
          :description (or (etaf-bili--get data 'desc) "")
          :duration (etaf-bili--seconds (etaf-bili--get data 'duration))
          :author (or (etaf-bili--get-in data '(owner name)) "")
          :mid (or (etaf-bili--get-in data '(owner mid)) 0)
          :views (etaf-bili--views (or (etaf-bili--get-in data '(stat view)) ""))
          :danmaku (etaf-bili--views
                    (or (etaf-bili--get-in data '(stat danmaku)) ""))
          :likes (or (etaf-bili--get-in data '(stat like)) 0)
          :coins (or (etaf-bili--get-in data '(stat coin)) 0)
          :favorites (or (etaf-bili--get-in data '(stat favorite)) 0)
          :date (etaf-bili--date (etaf-bili--get data 'pubdate))
          :tname (or (etaf-bili--get data 'tname) "")
          :cover (etaf-bili--https-url (etaf-bili--get data 'pic))
          :dimension (when (and (numberp dw) (numberp dh) (> dw 0) (> dh 0))
                       (cons dw dh))
          :pages pages
          :season season)))

(provide 'etaf-bili-parse)
;;; etaf-bili-parse.el ends here
