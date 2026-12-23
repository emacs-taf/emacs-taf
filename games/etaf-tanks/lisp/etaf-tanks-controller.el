;;; -*- lexical-binding: t; -*-
;;; etaf-tanks-controller.el --- Presentation state and user actions for tanks
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reactive UI state (`etaf-tanks--ui') and user-driven controller commands
;; (stage selection, battle flow, settings persistence, map editor file I/O
;; and frame-directory lifecycle).  Pure view components in
;; `etaf-tanks-views.el' delegate side effects here.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'etaf-ui)
(require 'etaf)
(require 'etaf-gamekit)
(require 'etaf-tanks-maps)
(require 'etaf-tanks-model)
(require 'etaf-tanks-editor)

(defvar etaf-tanks-difficulty)
(defvar etaf-tanks-map-directory)

(defconst etaf-tanks--difficulties '((easy . "简单") (normal . "普通") (hard . "困难"))
  "Difficulty names in menu order.")

(cl-defstruct (etaf-tanks--ui (:constructor etaf-tanks--ui-make) (:copier nil))
  "Presentation state of one tank battle; slots hold reactive refs."
  session metrics directory appearance appearance-override settings difficulty catalog tab selection
  progress origin
  draft cursor brush brush-size pen history dirty settings-open)

;;; Frame directory lifecycle

(defun etaf-tanks--make-frame-dir ()
  "Create a private temporary directory for native frame assets."
  (make-temp-file "etaf-tanks-" t))

(defun etaf-tanks--cleanup-frame-dir (directory)
  "Remove private temporary frame asset DIRECTORY when it still exists."
  (when (and (stringp directory) (file-directory-p directory))
    (delete-directory directory t)))

;;; Catalog and selection

(defun etaf-tanks--entries (ui)
  "Return UI's built-in and custom catalog entries."
  (let ((catalog (etaf-value (etaf-tanks--ui-catalog ui))))
    (append (plist-get catalog :builtin) (plist-get catalog :custom))))

(defun etaf-tanks--entry (ui &optional key)
  "Return UI's catalog entry for KEY, defaulting to the selection."
  (let ((key (or key (etaf-value (etaf-tanks--ui-selection ui)))))
    (cl-find key (etaf-tanks--entries ui) :key (lambda (entry) (plist-get entry :key)) :test #'equal)))

(defun etaf-tanks--builtin (ui number)
  "Return UI's campaign entry for stage NUMBER, looping after the last map."
  (let ((stages (plist-get (etaf-value (etaf-tanks--ui-catalog ui)) :builtin)))
    (nth (mod (1- number) (length stages)) stages)))

(defun etaf-tanks--menu-sync (ui)
  "Show UI's selected map as the menu preview."
  (when-let* ((entry (etaf-tanks--entry ui)))
    (etaf-tanks--send (etaf-tanks--ui-session ui) "menu" (list :map (plist-get entry :text)))))

(defun etaf-tanks--select (ui key)
  "Select catalog KEY in UI and preview it."
  (unless (equal key (etaf-value (etaf-tanks--ui-selection ui)))
    (setf (etaf-value (etaf-tanks--ui-selection ui)) key)
    (etaf-tanks--menu-sync ui)))

(defun etaf-tanks--refresh-catalog (ui &optional select)
  "Reread UI's custom maps and select SELECT when given."
  (let ((catalog (etaf-value (etaf-tanks--ui-catalog ui))))
    (setf (etaf-value (etaf-tanks--ui-catalog ui))
          (list :builtin (plist-get catalog :builtin) :custom (etaf-tanks--custom-maps))))
  (when select
    (setf (etaf-value (etaf-tanks--ui-tab ui)) (if (string-prefix-p "file:" select) "custom" "builtin")
          (etaf-value (etaf-tanks--ui-selection ui)) select)))

;;; Battle flow

(defun etaf-tanks--begin (ui text stage origin)
  "Start a fresh battle in UI on map TEXT as STAGE remembered as ORIGIN."
  (setf (etaf-value (etaf-tanks--ui-origin ui)) origin)
  (etaf-tanks--send (etaf-tanks--ui-session ui) "begin"
                    (list :map text :stage stage
                          :difficulty (symbol-name (etaf-value (etaf-tanks--ui-difficulty ui))))))

(defun etaf-tanks--start-selected (ui)
  "Start the selected stage or custom map."
  (when-let* ((entry (etaf-tanks--entry ui)))
    (etaf-tanks--begin ui (plist-get entry :text) (plist-get entry :number)
                       (if (plist-get entry :builtin) '(:kind campaign) (list :kind 'custom :key (plist-get entry :key))))))

(defun etaf-tanks--campaign-p (ui)
  "Whether UI's current battle belongs to the built-in campaign."
  (eq (plist-get (etaf-value (etaf-tanks--ui-origin ui)) :kind) 'campaign))

(defun etaf-tanks--advance (ui)
  "Carry lives, score and star into the next campaign stage."
  (let* ((session (etaf-tanks--ui-session ui))
         (stage (plist-get (etaf-gamekit-observation session) :stage)))
    (when (and (etaf-tanks--campaign-p ui) (equal (etaf-tanks--phase session) "cleared"))
      (etaf-tanks--send session "next" (list :map (plist-get (etaf-tanks--builtin ui (1+ stage)) :text)
                                             :stage (1+ stage))))))

(defun etaf-tanks--retry (ui)
  "Restart the current map from the stage's opening resources."
  (let ((session (etaf-tanks--ui-session ui)))
    (when (or (not (etaf-tanks--live-p session))
              (progn (etaf-tanks--pause-for-input session)
                     (etaf-ui-confirm-dialog "重新开始本关？当前进度会丢失。")))
      (etaf-tanks--send session "restart"))))

(defun etaf-tanks--leave-battle (ui)
  "Return from a battle to the editor for test plays, otherwise the menu."
  (let ((session (etaf-tanks--ui-session ui)))
    (when (or (not (etaf-tanks--live-p session))
              (progn (etaf-tanks--pause-for-input session)
                     (etaf-ui-confirm-dialog "放弃这场战斗并返回？")))
      (if (eq (plist-get (etaf-value (etaf-tanks--ui-origin ui)) :kind) 'draft)
          (etaf-tanks--editor-sync ui)
        (etaf-tanks--menu-sync ui)))))

(defun etaf-tanks--toggle-pause (ui)
  "Pause or resume UI's battle."
  (let ((session (etaf-tanks--ui-session ui)))
    (when (member (etaf-tanks--phase session) '("intro" "play"))
      (etaf-tanks--send session "pause"))))

(defun etaf-tanks--drive (ui direction)
  "Drive UI's tank toward DIRECTION, an ETAF direction symbol."
  (if (etaf-value (etaf-tanks--ui-settings-open ui))
      'release
    (etaf-tanks--send (etaf-tanks--ui-session ui) "drive"
                      (list :direction (pcase direction ('up "n") ('down "s") ('left "w") (_ "e"))))
    'handled))

(defun etaf-tanks--snapshot (ui operation)
  "Pause UI's battle and run snapshot OPERATION on a prompted path."
  (let ((session (etaf-tanks--ui-session ui)))
    (if (and (equal operation "save") (not (member (etaf-tanks--phase session) '("intro" "play"))))
        (message "坦克大战：只有战斗中才能存档")
      (etaf-tanks--pause-for-input session)
      (let ((path (etaf-call-with-input
                   (lambda ()
                     (read-file-name (if (equal operation "save") "保存战斗到：" "读取战斗：")
                                     nil nil (equal operation "load") "tanks.json")))))
        (when (and path (not (string-empty-p path)))
          (when (equal operation "load")
            (setf (etaf-value (etaf-tanks--ui-origin ui)) '(:kind loaded)))
          (etaf-tanks--send session operation (list :path (expand-file-name path))))))))

(defun etaf-tanks--record (ui phase)
  "Remember UI's result when the native PHASE ends a battle."
  (let* ((session (etaf-tanks--ui-session ui))
         (observation (etaf-gamekit-observation session))
         (stage (plist-get observation :stage))
         (origin (etaf-value (etaf-tanks--ui-origin ui)))
         (campaign (or (eq (plist-get origin :kind) 'campaign)
                       (and (eq (plist-get origin :kind) 'loaded)
                            (equal (plist-get observation :title)
                                   (plist-get (etaf-tanks--builtin ui stage) :name))))))
    (when campaign
      (when (eq (plist-get origin :kind) 'loaded)
        (setf (etaf-value (etaf-tanks--ui-origin ui)) '(:kind campaign)))
      (setf (etaf-value (etaf-tanks--ui-progress ui))
            (etaf-tanks--progress-record
             (etaf-value (etaf-tanks--ui-progress ui)) (intern (plist-get observation :difficulty))
             (and (equal phase "cleared") (1+ (mod (1- stage) 20)))
             (plist-get (plist-get observation :tally) :score))))))

;;; Settings

(defun etaf-tanks--apply-settings (ui settings)
  "Use SETTINGS for UI and send them to the native world."
  (setf (etaf-value (etaf-tanks--ui-settings ui)) settings)
  (etaf-tanks--send (etaf-tanks--ui-session ui) "settings" (etaf-tanks--native-settings settings)))

(defun etaf-tanks--set-setting (ui key value)
  "Change one setting KEY of UI to VALUE."
  (etaf-tanks--apply-settings ui (plist-put (copy-sequence (etaf-value (etaf-tanks--ui-settings ui))) key value)))

(defun etaf-tanks--save-defaults (ui)
  "Save UI's settings and difficulty as the defaults for new instances."
  (let ((settings (etaf-value (etaf-tanks--ui-settings ui))))
    (customize-save-variable 'etaf-tanks-game-speed (plist-get settings :speed))
    (customize-save-variable 'etaf-tanks-tank-speed (plist-get settings :tank-speed))
    (customize-save-variable 'etaf-tanks-sensitivity (plist-get settings :sensitivity))
    (customize-save-variable 'etaf-tanks-drive-style (plist-get settings :drive))
    (customize-save-variable 'etaf-tanks-frame-rate (plist-get settings :frame-rate))
    (customize-save-variable 'etaf-tanks-board-size (plist-get settings :board))
    (customize-save-variable 'etaf-tanks-difficulty (etaf-value (etaf-tanks--ui-difficulty ui)))
    (message "坦克大战：已保存为默认设置")))

(defun etaf-tanks--display-sync (ui display)
  "Point UI's native canvas at its frame directory with DISPLAY.
DISPLAY is (THEME DEVICE-BLOCK DEVICE-LINE) for the current board."
  (when (and (etaf-tanks--ui-directory ui) display)
    (let* ((tier (plist-get (etaf-tanks--ui-metrics ui) :tier))
           (fmt (if (memq tier '(gpu kitty)) "rgba" "strips")))
      (etaf-tanks--send (etaf-tanks--ui-session ui) "display"
                        (list :directory (etaf-tanks--ui-directory ui)
                              :theme (symbol-name (nth 0 display))
                              :block (nth 1 display) :line (nth 2 display)
                              :format fmt)))))

;;; Editor

(defun etaf-tanks--editor-sync (ui)
  "Send UI's draft and cursor to the native editor preview."
  (let ((draft (etaf-value (etaf-tanks--ui-draft ui))) (cursor (etaf-value (etaf-tanks--ui-cursor ui))))
    (etaf-tanks--send (etaf-tanks--ui-session ui) "edit"
                      (list :map (etaf-tanks--draft-text draft) :x (car cursor) :y (cdr cursor)
                            :size (if (memq (etaf-value (etaf-tanks--ui-brush ui)) etaf-tanks--marks) 2
                                    (etaf-value (etaf-tanks--ui-brush-size ui)))))))

(defun etaf-tanks--editor-open (ui draft)
  "Edit DRAFT in UI from a clean history."
  (setf (etaf-value (etaf-tanks--ui-draft ui)) draft
        (etaf-value (etaf-tanks--ui-history ui)) nil
        (etaf-value (etaf-tanks--ui-dirty ui)) nil
        (etaf-value (etaf-tanks--ui-pen ui)) t
        (etaf-value (etaf-tanks--ui-cursor ui)) (cons 0 0))
  (etaf-tanks--editor-sync ui))

(defun etaf-tanks--editor-edit-selected (ui)
  "Edit the selected custom map, or a copy of the selected stage."
  (when-let* ((entry (etaf-tanks--entry ui)) (map (etaf-tanks--map-parse (plist-get entry :text))))
    (etaf-tanks--editor-open
     ui (list :name (if (plist-get entry :builtin) (concat (plist-get map :name) " 改") (plist-get map :name))
              :counts (plist-get map :counts) :rows (plist-get map :rows)
              :file (and (not (plist-get entry :builtin)) (plist-get entry :file))))))

(defun etaf-tanks--editor-new (ui)
  "Edit a new empty map in UI."
  (etaf-tanks--editor-open ui (list :name "新地图" :counts (list 20 6 3 1) :rows (etaf-tanks--blank-rows 40 30))))

(defun etaf-tanks--editor-change (ui draft)
  "Replace UI's draft with DRAFT, keeping undo history."
  (let ((old (etaf-value (etaf-tanks--ui-draft ui))))
    (unless (equal old draft)
      (setf (etaf-value (etaf-tanks--ui-history ui)) (seq-take (cons old (etaf-value (etaf-tanks--ui-history ui))) 200)
            (etaf-value (etaf-tanks--ui-draft ui)) draft
            (etaf-value (etaf-tanks--ui-dirty ui)) t)
      (etaf-tanks--editor-sync ui))))

(defun etaf-tanks--editor-undo (ui)
  "Restore UI's previous draft."
  (when-let* ((history (etaf-value (etaf-tanks--ui-history ui))))
    (setf (etaf-value (etaf-tanks--ui-draft ui)) (car history)
          (etaf-value (etaf-tanks--ui-history ui)) (cdr history)
          (etaf-value (etaf-tanks--ui-dirty ui)) t)
    (etaf-tanks--editor-sync ui)))

(defun etaf-tanks--editor-paint (ui)
  "Paint UI's brush at its cursor."
  (let* ((cursor (etaf-value (etaf-tanks--ui-cursor ui)))
         (result (etaf-tanks--draft-paint (etaf-value (etaf-tanks--ui-draft ui)) (car cursor) (cdr cursor)
                                          (etaf-value (etaf-tanks--ui-brush ui))
                                          (etaf-value (etaf-tanks--ui-brush-size ui)))))
    (if (stringp result) (message "坦克大战：%s" result) (etaf-tanks--editor-change ui result))))

(defun etaf-tanks--editor-move (ui direction &optional move-only)
  "Move UI's cursor toward DIRECTION and paint unless MOVE-ONLY.
Painting is the default while the pen is on, so a held arrow draws a stroke;
MOVE-ONLY steps the cursor without changing the map."
  (if (etaf-value (etaf-tanks--ui-settings-open ui))
      'release
    (let* ((cursor (etaf-value (etaf-tanks--ui-cursor ui)))
           (size (etaf-tanks--draft-size (etaf-value (etaf-tanks--ui-draft ui))))
           (x (min (1- (car size)) (max 0 (+ (car cursor) (pcase direction ('left -1) ('right 1) (_ 0))))))
           (y (min (1- (cadr size)) (max 0 (+ (cdr cursor) (pcase direction ('up -1) ('down 1) (_ 0)))))))
      (setf (etaf-value (etaf-tanks--ui-cursor ui)) (cons x y))
      (if (and (etaf-value (etaf-tanks--ui-pen ui)) (not move-only))
          (etaf-tanks--editor-paint ui)
        (etaf-tanks--editor-sync ui))
      'handled)))

(defun etaf-tanks--editor-brush (ui brush)
  "Choose BRUSH for UI's editor."
  (setf (etaf-value (etaf-tanks--ui-brush ui)) brush)
  (etaf-tanks--editor-sync ui))

(defun etaf-tanks--default-map-filename (draft)
  "Return a sanitized default `.txt' filename for DRAFT."
  (let* ((trimmed (string-trim (or (plist-get draft :name) "")))
         (base (if (string-empty-p trimmed) "map" trimmed)))
    (concat (replace-regexp-in-string "[/\\\\:*?\"<>| ]+" "-" base) ".txt")))

(defun etaf-tanks--editor-save (ui &optional ask)
  "Write UI's draft to its file, asking for a file when ASK or new."
  (let* ((draft (etaf-value (etaf-tanks--ui-draft ui)))
         (default-name (etaf-tanks--default-map-filename draft))
         (file (or (and (not ask) (plist-get draft :file))
                   (let ((answer (etaf-call-with-input
                                  (lambda ()
                                    (make-directory etaf-tanks-map-directory t)
                                    (read-file-name
                                     "保存地图到："
                                     (file-name-as-directory etaf-tanks-map-directory)
                                     nil nil default-name)))))
                     (and answer (not (string-empty-p answer)) (expand-file-name answer))))))
    (when file
      (when (and (not (equal file (plist-get draft :file))) (file-exists-p file)
                 (not (etaf-ui-confirm-dialog (format "覆盖 %s？" (file-name-nondirectory file)))))
        (setq file nil))
      (when file
        (etaf-tanks--write-file file (etaf-tanks--draft-text draft))
        (setf (etaf-value (etaf-tanks--ui-draft ui)) (plist-put (copy-sequence draft) :file file)
              (etaf-value (etaf-tanks--ui-dirty ui)) nil)
        (etaf-tanks--refresh-catalog ui)
        (message "坦克大战：地图已保存到 %s" (abbreviate-file-name file))))))

(defun etaf-tanks--editor-load (ui)
  "Open a map file into UI's editor."
  (let ((file (etaf-call-with-input
               (lambda () (read-file-name "打开地图：" (file-name-as-directory etaf-tanks-map-directory) nil t)))))
    (when (and file (file-regular-p file))
      (let ((map (etaf-tanks--read-map-file file)))
        (if (not map) (message "坦克大战：%s 里没有 map: 段落" (abbreviate-file-name file))
          (etaf-tanks--editor-open ui (list :name (plist-get map :name) :counts (plist-get map :counts)
                                            :rows (plist-get map :rows) :file (expand-file-name file))))))))

(defun etaf-tanks--editor-close (ui)
  "Leave UI's editor for the menu, confirming unsaved changes."
  (when (or (not (etaf-value (etaf-tanks--ui-dirty ui)))
            (etaf-ui-confirm-dialog "地图尚未保存，仍然返回？"))
    (when-let* ((file (plist-get (etaf-value (etaf-tanks--ui-draft ui)) :file)))
      (etaf-tanks--refresh-catalog ui (concat "file:" file)))
    (etaf-tanks--menu-sync ui)))

(defun etaf-tanks--editor-test (ui)
  "Play UI's draft as a one-off battle unless the native world rejects it."
  (let ((problem (etaf-gamekit-view (etaf-tanks--ui-session ui) :map_error)))
    (if (and (stringp problem) (not (string-empty-p problem)))
        (message "坦克大战：%s" problem)
      (etaf-tanks--begin ui (etaf-tanks--draft-text (etaf-value (etaf-tanks--ui-draft ui))) 1 '(:kind draft)))))

(provide 'etaf-tanks-controller)
;;; etaf-tanks-controller.el ends here
