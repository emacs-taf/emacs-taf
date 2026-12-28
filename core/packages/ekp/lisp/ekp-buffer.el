;;; ekp-buffer.el --- Non-mutating buffer layout commands and auto mode -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Keywords: wp, convenience

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Public buffer-projection commands (`ekp-justify-region',
;; `ekp-unjustify-region', `ekp-justify-buffer', `ekp-unjustify-buffer',
;; `ekp-refill-paragraph', `ekp-diagnose'), session protection commands,
;; lazy visible-first reflow, and `ekp-auto-justify-mode'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'easymenu)
(require 'ekp-text-metrics)
(require 'ekp-params)
(require 'ekp-para)
(require 'ekp-layout)
(require 'ekp-project)
(require 'ekp-live)

(defvar ekp-auto-justify-mode)

;;;; Copy & Change Integrations

(defun ekp-buffer--release-marker-pairs (pairs)
  "Detach both markers in every element of PAIRS."
  (dolist (pair pairs)
    (set-marker (car pair) nil)
    (set-marker (cdr pair) nil)))

(defun ekp-buffer--cancel-pending ()
  "Cancel and discard lazy reflow state."
  (when (timerp ekp-buffer--chunk-timer)
    (cancel-timer ekp-buffer--chunk-timer))
  (when (timerp ekp-buffer--scroll-timer)
    (cancel-timer ekp-buffer--scroll-timer))
  (setq ekp-buffer--chunk-timer nil
        ekp-buffer--scroll-timer nil)
  (ekp-buffer--release-marker-pairs (cdr ekp-buffer--pending))
  (setq ekp-buffer--pending nil))

(defun ekp-buffer--before-change (beg end)
  "Prepare one stable dirty island for BEG through END."
  (unless ekp-buffer--inhibit
    (if ekp-auto-justify-mode
        (let ((bounds (ekp-buffer--para-bounds (cons beg end))))
          (ekp-buffer--cancel-pending)
          (ekp-buffer--prepare-live-edit beg end bounds)
          (cl-incf ekp-buffer--generation)
          (set-marker
           (ekp-buffer--live-edit-edit-end ekp-buffer--live-edit)
           end))
      (when (ekp-buffer--span-at beg end)
        (ekp-buffer--clear-projection beg end)))))

(defun ekp-buffer--after-layout-change (&rest _ignored)
  "Release manual integrations after the final projection disappears."
  (unless (or ekp-buffer--inhibit
              ekp-buffer--filtering
              ekp-auto-justify-mode
              ekp-buffer--spans)
    (ekp-buffer--remove-integrations)))

(defun ekp-buffer--filter-buffer-substring (beg end &optional delete)
  "Extract logical BEG through END, optionally DELETE, without projection."
  (let (extracted)
    (let ((filter-buffer-substring-function ekp-buffer--previous-filter)
          (ekp-buffer--filtering t))
      (setq extracted (filter-buffer-substring beg end delete)))
    (when delete
      (ekp-buffer--after-layout-change))
    (ekp-buffer--strip-owned-from-string extracted)))

(defun ekp-buffer--install-integrations ()
  "Install integrations needed by manual spans or auto mode."
  (add-hook 'before-change-functions #'ekp-buffer--before-change nil t)
  (add-hook 'after-change-functions
            #'ekp-buffer--after-layout-change nil t)
  (unless ekp-buffer--filter-installed
    (setq ekp-buffer--previous-filter-local-p
          (local-variable-p 'filter-buffer-substring-function)
          ekp-buffer--previous-filter filter-buffer-substring-function
          ekp-buffer--filter-installed t)
    (setq-local filter-buffer-substring-function
                #'ekp-buffer--filter-buffer-substring)))

(defun ekp-buffer--remove-integrations ()
  "Remove EKP integrations and restore the prior substring filter."
  (remove-hook 'before-change-functions #'ekp-buffer--before-change t)
  (remove-hook 'after-change-functions
               #'ekp-buffer--after-layout-change t)
  (when ekp-buffer--filter-installed
    (when (eq filter-buffer-substring-function
              #'ekp-buffer--filter-buffer-substring)
      (if ekp-buffer--previous-filter-local-p
          (setq-local filter-buffer-substring-function
                      ekp-buffer--previous-filter)
        (kill-local-variable 'filter-buffer-substring-function)))
    (setq ekp-buffer--previous-filter nil
          ekp-buffer--previous-filter-local-p nil
          ekp-buffer--filter-installed nil)))

;;;; Manual Justification Commands

(defun ekp-buffer--dwim-bounds ()
  "Return active region bounds or the hard paragraph at point."
  (if (use-region-p)
      (cons (region-beginning) (region-end))
    (ekp-buffer--para-bounds (cons (point) (point)))))

;;;###autoload
(defun ekp-justify-region (beg end &optional pixel)
  "Project BEG through END as KP layout at PIXEL without changing text."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (pcase-let ((`(,start . ,finish) (ekp-buffer--dwim-bounds)))
       (list start finish
             (and current-prefix-arg
                  (prefix-numeric-value current-prefix-arg))))))
  (setq pixel (or pixel (ekp-buffer--effective-width)))
  (ekp--validate-width pixel)
  (let ((start (min beg end))
        (finish (max beg end)))
    (setq beg start
          end finish))
  (when (and font-lock-mode
             (let ((context (ekp-buffer--policy-context pixel)))
               (or (plist-get context :block-faces)
                   (plist-get context :inline-faces)
                   ekp-buffer-skip-predicate)))
    (font-lock-ensure beg end))
  (let ((point-before (point))
        (mark-before (and (mark t) (copy-marker (mark t))))
        (mark-active-before mark-active)
        (ekp-buffer--inhibit t))
    (unwind-protect
        (progn
          (ekp-buffer--clear-projection beg end)
          (setq ekp-buffer--conflicts nil)
          (dolist (range (ekp-buffer--paragraph-ranges beg end))
            (ekp-buffer--layout-paragraph (car range) (cdr range) pixel))
          (if (or ekp-auto-justify-mode ekp-buffer--spans)
              (ekp-buffer--install-integrations)
            (ekp-buffer--remove-integrations))
          (goto-char point-before)
          (when mark-before
            (set-marker (mark-marker) (marker-position mark-before)))
          (setq mark-active mark-active-before))
      (when mark-before (set-marker mark-before nil)))))

;;;###autoload
(defun ekp-unjustify-region (beg end)
  "Remove EKP display projection intersecting BEG through END."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (pcase-let ((`(,start . ,finish) (ekp-buffer--dwim-bounds)))
       (list start finish))))
  (ekp-buffer--clear-projection (min beg end) (max beg end))
  (unless (or ekp-auto-justify-mode ekp-buffer--spans)
    (ekp-buffer--remove-integrations)))

;;;###autoload
(defun ekp-justify-buffer (&optional pixel)
  "Project the accessible buffer as KP layout at PIXEL."
  (interactive
   (progn
     (barf-if-buffer-read-only)
     (list (and current-prefix-arg
                (prefix-numeric-value current-prefix-arg)))))
  (ekp-justify-region (point-min) (point-max) pixel))

;;;###autoload
(defun ekp-unjustify-buffer ()
  "Remove EKP projection from the accessible buffer."
  (interactive "*")
  (ekp-unjustify-region (point-min) (point-max)))

;;;; Lazy Visible-First Reflow & Policy Watchers

(defun ekp-buffer--make-chunks (beg end)
  "Split BEG through END into whole-paragraph marker chunks."
  (let (chunks)
    (save-excursion
      (goto-char beg)
      (while (< (point) end)
        (let ((start (point))
              (count 0))
          (while (and (< (point) end)
                      (< count ekp-auto-justify-chunk-size))
            (if (search-forward "\n" end 'move)
                (setq count (1+ count))
              (goto-char end)))
          (when (< start (point))
            (push (cons (copy-marker start) (copy-marker (point) t))
                  chunks)))))
    (nreverse chunks)))

(defun ekp-buffer--visible-span ()
  "Return the visible buffer span."
  (let ((window (get-buffer-window (current-buffer))))
    (if window
        (cons (window-start window)
              (or (window-end window t) (point-max)))
      (cons (point-min) (point-max)))))

(defun ekp-buffer--prioritize-visible ()
  "Move pending chunks intersecting the visible span to the front."
  (when (cdr ekp-buffer--pending)
    (pcase-let ((`(,beg . ,end) (ekp-buffer--visible-span)))
      (let* ((chunks (cdr ekp-buffer--pending))
             (visible (cl-remove-if-not
                       (lambda (chunk)
                         (and (< (car chunk) end) (> (cdr chunk) beg)))
                       chunks)))
        (setcdr ekp-buffer--pending
                (nconc visible
                       (cl-set-difference chunks visible :test #'eq)))))))

(defun ekp-buffer--process-one-chunk ()
  "Project and remove the next pending chunk."
  (let ((chunk (cadr ekp-buffer--pending))
        (width (car ekp-buffer--pending)))
    (save-restriction
      (widen)
      (let ((ekp-buffer--automatic-pass t))
        (ekp-justify-region (car chunk) (cdr chunk) width)))
    (setcdr ekp-buffer--pending (cddr ekp-buffer--pending))
    (ekp-buffer--release-marker-pairs (list chunk))))

(defun ekp-buffer--process-chunk (buffer)
  "Process lazy reflow work for BUFFER within the tick budget."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq ekp-buffer--chunk-timer nil)
      (if (or (not ekp-auto-justify-mode)
              (null ekp-buffer--pending)
              (not (eql (car ekp-buffer--pending) ekp-buffer--auto-width)))
          (ekp-buffer--cancel-pending)
        (let ((deadline (+ (float-time) ekp-auto-justify-tick-budget))
              (first t))
          (while (and (cdr ekp-buffer--pending)
                      (or first
                          (and (< (float-time) deadline)
                               (not (input-pending-p)))))
            (setq first nil)
            (ekp-buffer--process-one-chunk))
          (if (cdr ekp-buffer--pending)
              (setq ekp-buffer--chunk-timer
                    (run-with-timer
                     0.02 nil #'ekp-buffer--process-chunk buffer))
            (setq ekp-buffer--pending nil)))))))

(defun ekp-buffer--enqueue-chunks (chunks)
  "Queue CHUNKS for lazy processing at the authoritative width."
  (when chunks
    (ekp-buffer--cancel-pending)
    (setq ekp-buffer--pending (cons ekp-buffer--auto-width chunks)
          ekp-buffer--chunk-timer
          (run-with-timer 0.02 nil
                          #'ekp-buffer--process-chunk (current-buffer)))))

(defun ekp-buffer--layout-outside-active
    (beg end width active-beg active-end)
  "Project BEG through END at WIDTH, excluding the active hard line."
  (let ((left-end (min end active-beg))
        (right-beg (max beg (if (< active-end (point-max))
                                (1+ active-end)
                              active-end))))
    (when (< beg left-end)
      (ekp-justify-region beg left-end width))
    (when (< right-beg end)
      (ekp-justify-region right-beg end width))))

(defun ekp-buffer--lazy-reflow (width active-beg active-end)
  "Reflow visible text at WIDTH and queue text outside the active paragraph."
  (pcase-let* ((`(,visible-beg . ,visible-end) (ekp-buffer--visible-span))
               (`(,beg . ,end)
                (ekp-buffer--para-bounds (cons visible-beg visible-end)))
               (active-after
                (if (< active-end (point-max)) (1+ active-end) active-end))
               (ranges (list (cons end (point-max)) (cons (point-min) beg)))
               (chunks nil))
    (ekp-buffer--layout-outside-active
     beg end width active-beg active-end)
    (dolist (range ranges)
      (let ((start (car range))
            (finish (cdr range)))
        (when (< start (min finish active-beg))
          (setq chunks
                (nconc chunks
                       (ekp-buffer--make-chunks
                        start (min finish active-beg)))))
        (when (< (max start active-after) finish)
          (setq chunks
                (nconc chunks
                       (ekp-buffer--make-chunks
                        (max start active-after) finish))))))
    (ekp-buffer--enqueue-chunks chunks)))

(defun ekp-buffer--reflow (buffer width &optional _generation)
  "Reflow BUFFER to authoritative WIDTH."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when ekp-auto-justify-mode
        (let* ((complete (and ekp-buffer--live-state t))
               (saved-boundary
                (or (and ekp-buffer--live-edit
                         (marker-position
                          (ekp-buffer--live-edit-edit-end
                           ekp-buffer--live-edit)))
                    (and ekp-buffer--live-state
                         (marker-position
                          (ekp-buffer--live-state-prefix-end
                           ekp-buffer--live-state)))
                    (point)))
               (boundary (max (point-min)
                              (min saved-boundary (point-max)))))
          (setq ekp-buffer--auto-width width)
          (ekp-buffer--cancel-pending)
          (ekp-buffer--release-live-edit)
          (ekp-buffer--detach-live-state)
          (save-restriction
            (widen)
            (pcase-let ((`(,active-beg . ,active-end)
                         (ekp-buffer--para-bounds (cons boundary boundary))))
              (ekp-buffer--clear-all)
              (let ((ekp-buffer--automatic-pass t))
                (if (< (buffer-size) ekp-auto-justify-lazy-threshold)
                    (ekp-buffer--layout-outside-active
                     (point-min) (point-max) width active-beg active-end)
                  (ekp-buffer--lazy-reflow width active-beg active-end)))))
          (setq ekp-buffer--policy-context-snapshot
                (copy-tree (ekp-buffer--policy-context)))
          (ekp-buffer--refresh-live-prefix boundary complete))))))

(defun ekp-buffer--reflow-for-policy-change (buffer &optional force)
  "Bump BUFFER generation and reflow once after a policy change.
When FORCE is non-nil, reflow even if the global policy context is
unchanged."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when ekp-auto-justify-mode
        (when (timerp ekp-buffer--policy-reflow-timer)
          (cancel-timer ekp-buffer--policy-reflow-timer))
        (let ((before-context ekp-buffer--policy-reflow-context)
              (after-context (ekp-buffer--policy-context)))
          (setq-local ekp-buffer--policy-reflow-timer nil)
          (setq-local ekp-buffer--policy-reflow-context nil)
          (if (and (not force) (equal before-context after-context))
              (setq-local ekp-buffer--policy-context-snapshot
                          (copy-tree after-context))
            (let ((point-before (point))
                  (mark-before (and (mark t) (copy-marker (mark t))))
                  (mark-active-before mark-active)
                  (modified-before (buffer-modified-p))
                  (undo-before buffer-undo-list))
              (unwind-protect
                  (progn
                    (cl-incf ekp-buffer--generation)
                    (setq ekp-buffer--live-plan-cache nil)
                    (ekp-buffer--reflow
                     buffer (ekp-buffer--effective-width buffer))
                    (goto-char (min point-before (point-max)))
                    (when mark-before
                      (set-marker (mark-marker)
                                  (marker-position mark-before)))
                    (setq mark-active mark-active-before)
                    (set-buffer-modified-p modified-before)
                    (setq buffer-undo-list undo-before))
                (when mark-before (set-marker mark-before nil))))))))))

(defun ekp-buffer--schedule-policy-reflow (buffer before-context)
  "Schedule one post-set policy reflow for BUFFER from BEFORE-CONTEXT."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when ekp-auto-justify-mode
        (unless (timerp ekp-buffer--policy-reflow-timer)
          (setq-local ekp-buffer--policy-reflow-context
                      (copy-tree before-context)))
        (when (timerp ekp-buffer--policy-reflow-timer)
          (cancel-timer ekp-buffer--policy-reflow-timer))
        (setq-local
         ekp-buffer--policy-reflow-timer
         (run-with-timer
          0 nil #'ekp-buffer--reflow-for-policy-change buffer))))))

(defun ekp-buffer--watched-raw-noop-p (symbol new-value operation where)
  "Return non-nil when OPERATION on SYMBOL to NEW-VALUE in WHERE is a no-op."
  (and (eq operation 'set)
       (not (bufferp where))
       (default-boundp symbol)
       (equal (default-value symbol) new-value)))

(defun ekp-buffer--policy-variable-changed (symbol new-value operation where)
  "Schedule reflow after SYMBOL is set to NEW-VALUE by OPERATION in WHERE."
  (when (memq operation '(set makunbound))
    (unless (ekp-buffer--watched-raw-noop-p symbol new-value operation where)
      (if (bufferp where)
          (when (buffer-live-p where)
            (with-current-buffer where
              (when ekp-auto-justify-mode
                (ekp-buffer--schedule-policy-reflow
                 where (or ekp-buffer--policy-context-snapshot
                           (ekp-buffer--policy-context))))))
        (dolist (buffer (buffer-list))
          (with-current-buffer buffer
            (when ekp-auto-justify-mode
              (ekp-buffer--schedule-policy-reflow
               buffer (or ekp-buffer--policy-context-snapshot
                          (ekp-buffer--policy-context))))))))))

(dolist (variable ekp-buffer--policy-variables)
  (unless (memq #'ekp-buffer--policy-variable-changed
                (get-variable-watchers variable))
    (add-variable-watcher variable #'ekp-buffer--policy-variable-changed)))

;;;; Protection Commands

(defvar ekp-break-policy nil
  "Text property controlling regional break policy.
`normal' clears automatic token or face restrictions, `hyphenate'
enables discretionary hyphenation, and `no-hyphen' suppresses it.
This property is not a hard no-break switch; rigid atoms remain
owned by the separate `ekp-no-break' text property.")

(defun ekp-buffer--interactive-protection-args ()
  "Return region arguments for an interactive protection command."
  (barf-if-buffer-read-only)
  (list (region-beginning) (region-end) t))

(defun ekp-buffer--after-region-policy-mutation (beg end)
  "Refresh projections between BEG and END after a region policy mutation."
  (if ekp-auto-justify-mode
      (ekp-buffer--reflow-for-policy-change (current-buffer) t)
    (ekp-buffer--clear-projection (min beg end) (max beg end))
    (unless ekp-buffer--spans
      (ekp-buffer--remove-integrations))))

(defun ekp-buffer--set-protection (beg end property enabled label announce)
  "Set PROPERTY to ENABLED from BEG to END and optionally ANNOUNCE LABEL."
  (let ((start (min beg end))
        (finish (max beg end))
        (ekp-buffer--inhibit t))
    (with-silent-modifications
      (if enabled
          (add-text-properties start finish (list property t))
        (remove-text-properties start finish (list property nil))))
    (ekp-buffer--after-region-policy-mutation start finish)
    (when announce
      (message "EKP: %s on %d characters; current buffer session only"
               label (- finish start)))))

(defun ekp-buffer--set-break-policy (beg end policy label announce)
  "Set `ekp-break-policy' POLICY from BEG to END."
  (let ((start (min beg end))
        (finish (max beg end))
        (ekp-buffer--inhibit t))
    (with-silent-modifications
      (if policy
          (put-text-property start finish 'ekp-break-policy policy)
        (remove-text-properties start finish '(ekp-break-policy nil))))
    (ekp-buffer--after-region-policy-mutation start finish)
    (when announce
      (message "EKP: %s on %d characters; current buffer session only"
               label (- finish start)))))

(defun ekp-buffer--normal-break-region (beg end &optional announce)
  "Mark BEG through END as ordinary break policy; ANNOUNCE reports it."
  (ekp-buffer--set-break-policy
   beg end 'normal "Marked normal break policy" announce))

(defun ekp-buffer--enable-hyphenation-region (beg end &optional announce)
  "Enable discretionary hyphenation in BEG through END; ANNOUNCE reports it."
  (ekp-buffer--set-break-policy
   beg end 'hyphenate "Enabled hyphenation" announce))

(defun ekp-buffer--disable-hyphenation-region (beg end &optional announce)
  "Disable discretionary hyphenation in BEG through END; ANNOUNCE reports it."
  (ekp-buffer--set-break-policy
   beg end 'no-hyphen "Disabled hyphenation" announce))

(defun ekp-buffer--clear-break-policy-region (beg end &optional announce)
  "Clear `ekp-break-policy' from BEG through END; ANNOUNCE reports it."
  (ekp-buffer--set-break-policy
   beg end nil "Cleared break policy" announce))

;;;###autoload
(defun ekp-no-break-region (beg end &optional announce)
  "Mark BEG through END as an unbreakable session-local atom.
ANNOUNCE requests interactive feedback."
  (interactive (ekp-buffer--interactive-protection-args))
  (ekp-buffer--set-protection
   beg end 'ekp-no-break t "Marked no-break" announce))

;;;###autoload
(defun ekp-allow-break-region (beg end &optional announce)
  "Clear session-local `ekp-no-break' from BEG through END.
ANNOUNCE requests interactive feedback."
  (interactive (ekp-buffer--interactive-protection-args))
  (ekp-buffer--set-protection
   beg end 'ekp-no-break nil "Cleared no-break" announce))

;;;###autoload
(defun ekp-verbatim-region (beg end &optional announce)
  "Keep paragraphs intersecting BEG through END verbatim this session.
ANNOUNCE requests interactive feedback."
  (interactive (ekp-buffer--interactive-protection-args))
  (ekp-buffer--set-protection
   beg end 'ekp-verbatim t "Marked verbatim" announce))

;;;###autoload
(defun ekp-clear-verbatim-region (beg end &optional announce)
  "Clear session-local `ekp-verbatim' from BEG through END.
ANNOUNCE requests interactive feedback."
  (interactive (ekp-buffer--interactive-protection-args))
  (ekp-buffer--set-protection
   beg end 'ekp-verbatim nil "Cleared verbatim" announce))

;;;; Display Watcher, Native Wrap, Auto Mode, and Diagnostics

(defun ekp-buffer--watch-key (buffer)
  "Return the display-watcher registry key for BUFFER."
  (cons 'ekp-buffer buffer))

(defun ekp-buffer--on-display-change (buffer reasons)
  "Handle debounced display-change REASONS for BUFFER."
  (if (not (buffer-live-p buffer))
      (ekp--tm-unwatch-display (ekp-buffer--watch-key buffer))
    (with-current-buffer buffer
      (when ekp-auto-justify-mode
        (if (or (memq 'theme reasons)
                (memq 'font reasons)
                (memq 'text-scale reasons))
            (progn
              (ekp-clear-caches)
              (setq ekp-buffer--live-plan-cache nil)
              (ekp-buffer--reflow
               buffer (ekp-buffer--effective-width buffer)))
          (let ((width (ekp-buffer--effective-width buffer)))
            (when (and ekp-buffer--auto-width
                       (/= width ekp-buffer--auto-width))
              (ekp-buffer--reflow buffer width))))))))

(defun ekp-buffer--on-scroll (_window _start)
  "Prioritize visible lazy work after scrolling."
  (when ekp-buffer--pending
    (when (timerp ekp-buffer--scroll-timer)
      (cancel-timer ekp-buffer--scroll-timer))
    (let ((buf (current-buffer)))
      (setq ekp-buffer--scroll-timer
            (run-with-timer
             0 nil
             (lambda ()
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (setq ekp-buffer--scroll-timer nil)
                   (ekp-buffer--prioritize-visible)))))))))

(defun ekp-buffer--enable-native-wrap ()
  "Make native soft wrapping an owned auto-mode precondition."
  (unless ekp-buffer--wrap-state
    (setq ekp-buffer--wrap-state
          (list (local-variable-p 'truncate-lines)
                truncate-lines
                (local-variable-p 'truncate-partial-width-windows)
                truncate-partial-width-windows)))
  (setq-local truncate-lines nil)
  (setq-local truncate-partial-width-windows nil))

(defun ekp-buffer--restore-native-wrap ()
  "Restore display variables saved by `ekp-buffer--enable-native-wrap'."
  (when ekp-buffer--wrap-state
    (pcase-let ((`(,lines-local ,lines ,partial-local ,partial)
                 ekp-buffer--wrap-state))
      (if lines-local
          (setq-local truncate-lines lines)
        (kill-local-variable 'truncate-lines))
      (if partial-local
          (setq-local truncate-partial-width-windows partial)
        (kill-local-variable 'truncate-partial-width-windows)))
    (setq ekp-buffer--wrap-state nil)))

;;;###autoload
(defun ekp-refill-paragraph ()
  "Apply a complete KP layout to the hard paragraph at point."
  (interactive "*")
  (ekp-buffer--release-live-edit)
  (ekp-buffer--release-live-state)
  (pcase-let ((`(,beg . ,end)
               (ekp-buffer--para-bounds (cons (point) (point)))))
    (ekp-justify-region
     beg end (or ekp-buffer--auto-width
                 (ekp-buffer--effective-width)))))

(defvar-keymap ekp-auto-justify-mode-map
  :doc "Keymap for `ekp-auto-justify-mode'."
  "<remap> <fill-paragraph>" #'ekp-refill-paragraph)

(easy-menu-define nil ekp-auto-justify-mode-map
  "Menu for `ekp-auto-justify-mode'."
  '("EKP"
    ["Justify Region or Paragraph" ekp-justify-region t]
    ["Unjustify Region or Paragraph" ekp-unjustify-region t]
    ["Justify Buffer" ekp-justify-buffer t]
    ["Unjustify Buffer" ekp-unjustify-buffer t]
    "--"
    ["Mark Region Normal Break"
     (lambda () (interactive)
       (apply #'ekp-buffer--normal-break-region
              (ekp-buffer--interactive-protection-args)))
     (use-region-p)]
    ["Enable Region Hyphenation"
     (lambda () (interactive)
       (apply #'ekp-buffer--enable-hyphenation-region
              (ekp-buffer--interactive-protection-args)))
     (use-region-p)]
    ["Disable Region Hyphenation"
     (lambda () (interactive)
       (apply #'ekp-buffer--disable-hyphenation-region
              (ekp-buffer--interactive-protection-args)))
     (use-region-p)]
    ["Clear Region Break Policy"
     (lambda () (interactive)
       (apply #'ekp-buffer--clear-break-policy-region
              (ekp-buffer--interactive-protection-args)))
     (use-region-p)]
    "--"
    ["Mark Region No-Break" ekp-no-break-region (use-region-p)]
    ["Clear No-Break Region" ekp-allow-break-region (use-region-p)]
    ["Mark Region Verbatim" ekp-verbatim-region (use-region-p)]
    ["Clear Verbatim Region" ekp-clear-verbatim-region (use-region-p)]
    "--"
    ["Diagnose Layout" ekp-diagnose t]))

(defun ekp-buffer--set-auto-hooks (enable)
  "Install auto-mode hooks when ENABLE is non-nil; otherwise remove them."
  (dolist (entry
           '((window-scroll-functions . ekp-buffer--on-scroll)
             (after-change-functions . ekp-buffer--after-change)
             (change-major-mode-hook . ekp-buffer--teardown)
             (kill-buffer-hook . ekp-buffer--teardown)))
    (if enable
        (add-hook (car entry) (cdr entry) nil t)
      (remove-hook (car entry) (cdr entry) t)))
  (let ((buf (current-buffer)))
    (if enable
        (ekp--tm-watch-display
         (ekp-buffer--watch-key buf)
         (lambda (reasons) (ekp-buffer--on-display-change buf reasons))
         ekp-auto-justify-resize-delay)
      (ekp--tm-unwatch-display (ekp-buffer--watch-key buf)))))

(defun ekp-buffer--teardown ()
  "Cancel asynchronous work and remove every EKP projection."
  (ekp--tm-unwatch-display
   (ekp-buffer--watch-key (current-buffer)))
  (when (timerp ekp-buffer--composition-timer)
    (cancel-timer ekp-buffer--composition-timer))
  (when (timerp ekp-buffer--policy-reflow-timer)
    (cancel-timer ekp-buffer--policy-reflow-timer))
  (ekp-buffer--cancel-pending)
  (ekp-buffer--release-live-edit)
  (ekp-buffer--release-live-state)
  (setq ekp-buffer--composition-timer nil
        ekp-buffer--policy-reflow-timer nil
        ekp-buffer--policy-reflow-context nil
        ekp-buffer--policy-context-snapshot nil
        ekp-buffer--auto-width nil
        ekp-buffer--live-plan-cache nil)
  (ekp-buffer--clear-all)
  (ekp-buffer--remove-integrations)
  (ekp-buffer--restore-native-wrap))

(defun ekp-buffer--disable-auto-mode ()
  "Remove auto-mode hooks and restore the buffer's prior display state."
  (ekp-buffer--set-auto-hooks nil)
  (ekp-buffer--teardown))

(defun ekp-buffer--enable-auto-mode ()
  "Install the complete auto-mode lifecycle or roll it back on error."
  (let (enabled)
    (unwind-protect
        (progn
          (ekp-buffer--enable-native-wrap)
          (setq ekp-buffer--auto-width (ekp-buffer--effective-width))
          (ekp-buffer--reflow (current-buffer) ekp-buffer--auto-width)
          (ekp-buffer--set-auto-hooks t)
          (ekp-buffer--install-integrations)
          (setq enabled t))
      (unless enabled
        (setq ekp-auto-justify-mode nil)
        (ekp-buffer--disable-auto-mode)))))

;;;###autoload
(define-minor-mode ekp-auto-justify-mode
  "Maintain a non-mutating KP display projection.
Completed paragraphs use the effective `ekp-buffer-measure': narrowest
window by default, a fixed width, or a `(max . N)' cap.
Manual no-break and verbatim properties last only for the current buffer
session."
  :lighter " EKP"
  :keymap ekp-auto-justify-mode-map
  (if ekp-auto-justify-mode
      (ekp-buffer--enable-auto-mode)
    (ekp-buffer--disable-auto-mode)))

;;;###autoload
(defun ekp-diagnose ()
  "Report the authoritative width and any skipped projection conflicts."
  (interactive)
  (let* ((measure (ekp-buffer--measure-report))
         (width (plist-get measure :effective))
         (conflicts (length ekp-buffer--conflicts))
         (policy (ekp-buffer--policy-context width)))
    (message
     (concat "EKP: requested %S, narrowest %d, effective %d, "
             "overflow risk %s, %d conflict%s; "
             "inline-code %S, hyphenation %S, kinsoku %S, overlong %S")
     (plist-get measure :requested)
     (plist-get measure :narrowest)
     width
     (if (plist-get measure :overflow-risk) "yes" "no")
     conflicts (if (= conflicts 1) "" "s")
     (plist-get policy :inline-code-policy)
     (plist-get policy :hyphenation)
     (plist-get policy :kinsoku-profile)
     (plist-get policy :overlong-token-policy))
    (append measure
            (list :width width
                  :policy policy
                  :conflicts ekp-buffer--conflicts))))

(provide 'ekp-buffer)

;;; ekp-buffer.el ends here
