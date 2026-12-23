;;; etaf-youtube-login.el --- Sign in to YouTube from Emacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Runtime browsing and search talk directly to YouTube's InnerTube API over
;; HTTPS with zero browser processes.  Personal feeds (subscriptions, history,
;; playlists, watch later, liked) and account writes use a local 0600 cookie
;; session (`~/.local/share/etaf-youtube/auth.json') owned by the bundled
;; backend.  `etaf-youtube-login' obtains that session either through a
;; one-time isolated login window that closes immediately on completion, or
;; (with a prefix argument or from the account dialog) by importing cookies
;; directly from Firefox / Chromium browsers or a Netscape `cookies.txt' file.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-youtube-service)

(defcustom etaf-youtube-login-timeout 180
  "Seconds `etaf-youtube-login' waits for interactive sign-in to finish."
  :type 'number
  :group 'etaf-youtube)

(declare-function etaf-youtube-refresh "etaf-youtube-model" (app))
(declare-function etaf-youtube-check "etaf-youtube-model" (app))

(defvar etaf-youtube-login--service nil
  "Service used by the account commands outside a mounted application.")

(defun etaf-youtube--account-service (model)
  "Return the service for MODEL, or the standalone one when MODEL is nil."
  (or (and model (plist-get model :service))
      etaf-youtube-login--service
      (setq etaf-youtube-login--service (etaf-youtube-service-create))))

(defun etaf-youtube--signed-in (result)
  "Return the account payload of a successful RESULT, or nil."
  (let ((value (plist-get result :value)))
    (and (eq 'ok (plist-get result :status))
         (eq t (plist-get value :signed_in))
         value)))

(defun etaf-youtube--model-p (state)
  "Return non-nil when STATE looks like an `etaf-youtube' model plist."
  (and (consp state)
       (plist-get state :service)
       (plist-get state :route)
       (plist-get state :images)))

(defun etaf-youtube--refresh-open-sessions ()
  "Reload every mounted YouTube session so new permissions apply."
  (dolist (buffer (buffer-list))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((model (ignore-errors (etaf-app-state))))
          (when (etaf-youtube--model-p model)
            (condition-case nil (etaf-youtube-check model) (error nil))
            (condition-case nil (etaf-youtube-refresh model) (error nil))))))))

(defun etaf-youtube--login-report (model value)
  "Report VALUE as the signed-in account and refresh MODEL's session."
  (message "已登录 YouTube：%s（日常运行无需保留浏览器）"
           (or (plist-get value :name) "当前账号"))
  (if model
      (progn
        (condition-case nil (etaf-youtube-check model) (error nil))
        (condition-case nil (etaf-youtube-refresh model) (error nil)))
    (etaf-youtube--refresh-open-sessions)))

(defun etaf-youtube--login-with-args (model args status-msg)
  "Run backend login ARGS for MODEL with STATUS-MSG and an extended timeout."
  (let* ((svc (etaf-youtube--account-service model))
         (orig-timeout (etaf-youtube-service-timeout svc))
         (wait-timeout (max orig-timeout (+ etaf-youtube-login-timeout 15))))
    (message "%s" status-msg)
    (setf (etaf-youtube-service-timeout svc) wait-timeout)
    (unwind-protect
        (etaf-youtube-service-call
         svc args
         (lambda (result)
           (if-let* ((value (etaf-youtube--signed-in result)))
               (etaf-youtube--login-report model value)
             (message "YouTube 登录未完成：%s"
                      (or (plist-get result :message) "请重试或改用导入 Cookie"))))
         'etaf-youtube-login)
      (setf (etaf-youtube-service-timeout svc) orig-timeout))
    nil))

(defun etaf-youtube--login-import (model)
  "Interactively choose a zero-window cookie import source for MODEL."
  (let* ((choice (completing-read
                  "导入 YouTube 登录态方式: "
                  '("从 Firefox 导入（无窗口、免钥匙串）"
                    "从 Chrome 导入（macOS 钥匙串解密）"
                    "从 Edge 导入（macOS 钥匙串解密）"
                    "从 Brave 导入（macOS 钥匙串解密）"
                    "从旧受控 Chrome 导入（迁移）"
                    "从 cookies.txt 文件导入（Netscape 格式）")
                  nil t)))
    (cond
     ((string-prefix-p "从 Firefox" choice)
      (etaf-youtube--login-with-args
       model '("login" "--from-browser" "firefox")
       "正在从 Firefox 导入 YouTube 会话…"))
     ((string-prefix-p "从 Chrome" choice)
      (etaf-youtube--login-with-args
       model '("login" "--from-browser" "chrome")
       "正在从 Chrome 导入 YouTube 会话…"))
     ((string-prefix-p "从 Edge" choice)
      (etaf-youtube--login-with-args
       model '("login" "--from-browser" "edge")
       "正在从 Edge 导入 YouTube 会话…"))
     ((string-prefix-p "从 Brave" choice)
      (etaf-youtube--login-with-args
       model '("login" "--from-browser" "brave")
       "正在从 Brave 导入 YouTube 会话…"))
     ((string-prefix-p "从旧受控 Chrome" choice)
      (etaf-youtube--login-with-args
       model '("login" "--from-browser" "cdp")
       "正在从旧受控 Chrome 迁移 YouTube 会话…"))
     ((string-prefix-p "从 cookies.txt" choice)
      (let ((file (expand-file-name
                   (read-file-name "选择 Netscape cookies.txt 文件: " nil nil t))))
        (etaf-youtube--login-with-args
         model (list "login" "--cookies" file)
         "正在验证并导入 cookies.txt…"))))))

(defun etaf-youtube--login-switch (model)
  "Open a one-time account chooser window for MODEL and auto-close after sign-in."
  (etaf-youtube--login-with-args
   model '("login" "--switch")
   "正在打开一次性登录窗口切换账号（登录完成后自动关闭浏览器）…"))

;;;###autoload
(defun etaf-youtube-login (&optional model)
  "Sign in to YouTube and refresh open sessions.
With MODEL, drive that session's transport and reload it afterwards; without
one, refresh every mounted session.  By default this reuses a valid local
session or opens a one-time isolated browser window that closes automatically
as soon as sign-in completes, storing only a 0600 session file in the
backend's XDG data directory (never in Emacs).  With a prefix argument
`\\[universal-argument]', prompt to import cookies directly from a local
browser or Netscape `cookies.txt' file with no browser window."
  (interactive)
  (if current-prefix-arg
      (etaf-youtube--login-import model)
    (etaf-youtube--login-with-args
     model '("login")
     "正在登录 YouTube（如需验证将打开一次性窗口，登完自动关闭）…")))

;;;###autoload
(defun etaf-youtube-logout (&optional model)
  "Sign out of YouTube by clearing the local 0600 session.
Deletes the backend's local session without launching a browser and reloads
open sessions into guest mode."
  (interactive)
  (when (yes-or-no-p "退出 YouTube 登录（清除本地会话，切回免登录游客模式）？")
    (etaf-youtube-service-call
     (etaf-youtube--account-service model)
     '("logout")
     (lambda (result)
       (if (eq 'ok (plist-get result :status))
           (progn
             (message "已退出 YouTube 登录，当前为免登录游客模式")
             (if model
                 (progn
                   (condition-case nil (etaf-youtube-check model) (error nil))
                   (condition-case nil (etaf-youtube-refresh model) (error nil)))
               (etaf-youtube--refresh-open-sessions)))
         (message "退出失败：%s" (or (plist-get result :message) "后端没有返回原因"))))
     'etaf-youtube-logout))
  nil)

;;;###autoload
(defun etaf-youtube-account (&optional model)
  "Report the active YouTube account, or guest mode when signed out.
MODEL selects a session's transport; without one the standalone transport is
used."
  (interactive)
  (etaf-youtube-service-call
   (etaf-youtube--account-service model)
   '("check")
   (lambda (result)
     (if-let* ((value (etaf-youtube--signed-in result)))
         (message "YouTube：%s" (or (plist-get value :name) "已登录"))
       (message "YouTube 游客模式：%s"
                (or (plist-get result :message) "运行 M-x etaf-youtube-login 登录"))))
   'etaf-youtube-account)
  nil)

(provide 'etaf-youtube-login)
;;; etaf-youtube-login.el ends here
