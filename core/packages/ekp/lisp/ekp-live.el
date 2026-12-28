;;; ekp-live.el --- Incremental live-edit projection for EKP -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>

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

;; Live-edit transaction state, dirty-island isolation, baseline snapshot
;; restoration, IME composition deferral, and incremental semantic prefix
;; projection for `ekp-auto-justify-mode'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ekp-params)
(require 'ekp-utils)
(require 'ekp-policy)
(require 'ekp-dp)
(require 'ekp-layout)
(require 'ekp-project)

(defvar ekp-auto-justify-mode)

;;;; Live State & Edit Lifecycle

(defun ekp-buffer--release-live-edit ()
  "Detach markers owned by the current live edit transaction."
  (when ekp-buffer--live-edit
    (dolist (marker
             (delq nil
                   (list
                    (ekp-buffer--live-edit-old-beg ekp-buffer--live-edit)
                    (ekp-buffer--live-edit-old-end ekp-buffer--live-edit)
                    (ekp-buffer--live-edit-dirty-beg ekp-buffer--live-edit)
                    (ekp-buffer--live-edit-dirty-end ekp-buffer--live-edit)
                    (ekp-buffer--live-edit-row-start ekp-buffer--live-edit)
                    (ekp-buffer--live-edit-edit-end ekp-buffer--live-edit))))
      (set-marker marker nil))
    (setq ekp-buffer--live-edit nil)))

(defun ekp-buffer--detach-live-markers ()
  "Detach every marker owned by the current live state."
  (dolist (marker
           (list (ekp-buffer--live-state-beg ekp-buffer--live-state)
                 (ekp-buffer--live-state-end ekp-buffer--live-state)
                 (ekp-buffer--live-state-prefix-end ekp-buffer--live-state)))
    (set-marker marker nil)))

(defun ekp-buffer--discard-live-spans (spans)
  "Discard live SPANS and unregister them."
  (dolist (span spans)
    (setq ekp-buffer--spans (delq span ekp-buffer--spans))
    (ekp-buffer--discard-span span)))

(defun ekp-buffer--clear-live-projection (beg end)
  "Clear the current live prefix from BEG through END."
  (ekp-buffer--discard-live-spans
   (ekp-buffer--live-state-spans ekp-buffer--live-state))
  (setf (ekp-buffer--live-state-spans ekp-buffer--live-state) nil)
  (let ((ekp-buffer--inhibit t))
    (with-silent-modifications
      (save-restriction
        (widen)
        (ekp-buffer--remove-properties beg end)))))

(defun ekp-buffer--release-live-state ()
  "Detach markers and projection owned by the active live hard line."
  (when ekp-buffer--live-state
    (let ((beg (marker-position
                (ekp-buffer--live-state-beg ekp-buffer--live-state)))
          (end (marker-position
                (ekp-buffer--live-state-end ekp-buffer--live-state))))
      (when (and beg end)
        (ekp-buffer--clear-live-projection beg end)))
    (ekp-buffer--detach-live-markers)
    (setq ekp-buffer--live-state nil)))

(defun ekp-buffer--detach-live-state ()
  "Detach live state markers while preserving installed spans."
  (when ekp-buffer--live-state
    (ekp-buffer--detach-live-markers)
    (setq ekp-buffer--live-state nil)))

(defun ekp-buffer--live-state-contains-p (position)
  "Return non-nil if source POSITION is inside the live state."
  (when ekp-buffer--live-state
    (let ((beg (marker-position
                (ekp-buffer--live-state-beg ekp-buffer--live-state)))
          (end (marker-position
                (ekp-buffer--live-state-end ekp-buffer--live-state))))
      (and beg end (<= beg position end)))))

(defun ekp-buffer--activate-live-paragraph (beg end)
  "Make BEG through END the active hard line."
  (ekp-buffer--release-live-state)
  (ekp-buffer--clear-projection beg end)
  (setq ekp-buffer--live-state
        (ekp-buffer--live-state-create
         :beg (copy-marker beg)
         :end (copy-marker end t)
         :source (ekp-buffer--logical-substring beg end)
         :prefix-end (copy-marker beg))))

(defun ekp-buffer--live-edit-contains-p (beg end)
  "Return non-nil when BEG through END stay inside the dirty island."
  (when ekp-buffer--live-edit
    (let ((start (marker-position
                  (ekp-buffer--live-edit-dirty-beg ekp-buffer--live-edit)))
          (finish (marker-position
                   (ekp-buffer--live-edit-dirty-end ekp-buffer--live-edit))))
      (and start finish (<= start beg end finish)))))

(defun ekp-buffer--live-span-edit-hit-p (span beg end line-end)
  "Return non-nil when SPAN owns the edit from BEG through END.
LINE-END lets insertion at the hard-line end belong to its last span."
  (let ((start (marker-position (ekp-buffer--span-beg span)))
        (finish (marker-position (ekp-buffer--span-end span))))
    (and start finish
         (if (= beg end)
             (and (<= start beg)
                  (or (< beg finish)
                      (and (= beg line-end) (= finish line-end))))
           (and (< start end) (> finish beg))))))

(defun ekp-buffer--live-dirty-range (beg end)
  "Return the smallest committed island owning BEG through END."
  (let* ((state ekp-buffer--live-state)
         (line-beg (marker-position (ekp-buffer--live-state-beg state)))
         (line-end (marker-position (ekp-buffer--live-state-end state)))
         (prefix-end
          (marker-position (ekp-buffer--live-state-prefix-end state)))
         (targets
          (cl-remove-if-not
           (lambda (span)
             (ekp-buffer--live-span-edit-hit-p span beg end line-end))
           (ekp-buffer--live-state-spans state))))
    (if targets
        (cons (marker-position (ekp-buffer--span-beg (car targets)))
              (marker-position (ekp-buffer--span-end (car (last targets)))))
      (if (>= beg prefix-end)
          (cons prefix-end line-end)
        (cons line-beg prefix-end)))))

(defun ekp-buffer--naturalize-live-range (beg end)
  "Remove EKP-owned display properties from BEG through END."
  (let ((ekp-buffer--inhibit t))
    (with-silent-modifications
      (save-restriction
        (widen)
        (ekp-buffer--remove-properties beg end)))))

(defun ekp-buffer--live-state-owned-markers ()
  "Return all live-state and projection markers."
  (append
   (list (ekp-buffer--live-state-beg ekp-buffer--live-state)
         (ekp-buffer--live-state-end ekp-buffer--live-state)
         (ekp-buffer--live-state-prefix-end ekp-buffer--live-state))
   (cl-mapcan
    (lambda (span)
      (list (ekp-buffer--span-beg span) (ekp-buffer--span-end span)))
    (ekp-buffer--live-state-spans ekp-buffer--live-state))))

(defun ekp-buffer--live-marker-snapshot (base)
  "Return live marker offsets relative to BASE."
  (delq nil
        (mapcar
         (lambda (marker)
           (when-let* ((position (marker-position marker)))
             (cons marker (- position base))))
         (ekp-buffer--live-state-owned-markers))))

(defun ekp-buffer--start-live-edit (beg end bounds)
  "Start a stable edit transaction for BEG through END in BOUNDS."
  (let* ((state ekp-buffer--live-state)
         (base (marker-position (ekp-buffer--live-state-beg state)))
         (finish (marker-position (ekp-buffer--live-state-end state)))
         (range (ekp-buffer--live-dirty-range beg end))
         (dirty-beg (car range))
         (dirty-end (cdr range))
         (baseline (buffer-substring base finish)))
    (ekp-buffer--naturalize-live-range dirty-beg dirty-end)
    (setq ekp-buffer--live-edit
          (ekp-buffer--live-edit-create
           :old-beg (copy-marker (car bounds))
           :old-end (copy-marker (cdr bounds) t)
           :baseline-source baseline
           :baseline-plan (ekp-buffer--live-state-plan state)
           :baseline-signatures (ekp-buffer--live-state-signatures state)
           :baseline-spans (ekp-buffer--live-state-spans state)
           :baseline-key (ekp-buffer--live-state-key state)
           :baseline-active-index
           (ekp-buffer--live-state-active-index state)
           :baseline-markers (ekp-buffer--live-marker-snapshot base)
           :dirty-beg (copy-marker dirty-beg)
           :dirty-end (copy-marker dirty-end t)
           :dirty-start (- dirty-beg base)
           :dirty-finish (- dirty-end base)
           :row-start
           (copy-marker (or (ekp-buffer--native-row-start beg) dirty-beg))
           :edit-end (copy-marker end t)))))

;;;; Live Plan Cache & Prefix Projection

(defun ekp-buffer--current-live-source ()
  "Return the current logical source by replacing only the dirty island."
  (let* ((state ekp-buffer--live-state)
         (edit ekp-buffer--live-edit)
         (source (ekp-buffer--live-state-source state))
         (start (ekp-buffer--live-edit-dirty-start edit))
         (finish (ekp-buffer--live-edit-dirty-finish edit))
         (dirty-beg (marker-position (ekp-buffer--live-edit-dirty-beg edit)))
         (dirty-end (marker-position (ekp-buffer--live-edit-dirty-end edit))))
    (concat (substring source 0 start)
            (ekp-buffer--logical-substring dirty-beg dirty-end)
            (substring source finish))))

(defun ekp-buffer--live-context (width &optional context)
  "Return non-text layout context for a live plan at WIDTH.
Optional CONTEXT supplies a precomputed policy context."
  (let ((context (or context (ekp-buffer--policy-context width))))
    (ekp-buffer--with-policy-context context
      (ekp--copy-layout-context-value
       (list (ekp--dp-key width)
             (ekp--width-context)
             (mapcar (lambda (attribute)
                       (face-attribute 'default attribute nil t))
                     '(:family :height :width :weight :slant))
             ekp-latin-lang
             ekp-alignment
             ekp-ragged-stretch-pixel
             (and ekp-protrusion ekp-protrusion-ratios)
             ekp-parshape
             ekp-first-line-indent
             context
             (ekp--policy-signature)
             (ekp--spacing-signature))))))

(defun ekp-buffer--live-key-equal-p (left right)
  "Return non-nil when live cache keys LEFT and RIGHT are equivalent."
  (and (equal (cadr left) (cadr right))
       (equal-including-properties (car left) (car right))))

(defun ekp-buffer--live-cache-get (key)
  "Return cached plan for KEY and move it to the front."
  (when-let* ((cell
               (seq-find
                (lambda (entry)
                  (ekp-buffer--live-key-equal-p key (car entry)))
                ekp-buffer--live-plan-cache)))
    (setq ekp-buffer--live-plan-cache
          (cons cell (delq cell ekp-buffer--live-plan-cache)))
    (cdr cell)))

(defun ekp-buffer--live-cache-put (key plan)
  "Store PLAN under KEY in the bounded live cache."
  (setq ekp-buffer--live-plan-cache
        (cons (cons key plan)
              (cl-remove key ekp-buffer--live-plan-cache
                         :key #'car
                         :test #'ekp-buffer--live-key-equal-p)))
  (when (> (length ekp-buffer--live-plan-cache) 16)
    (setcdr (nthcdr 15 ekp-buffer--live-plan-cache) nil))
  plan)

(defun ekp-buffer--live-append-plan (key text width)
  "Extend the committed live plan for KEY to TEXT at WIDTH."
  (let ((old-key (and ekp-buffer--live-state
                      (ekp-buffer--live-state-key ekp-buffer--live-state)))
        (old-plan (and ekp-buffer--live-state
                       (ekp-buffer--live-state-plan ekp-buffer--live-state))))
    (when (and old-key old-plan (equal (cadr key) (cadr old-key)))
      (let* ((context (ekp-buffer--policy-context width))
             (planning-text (ekp-buffer--planning-text text context))
             (ekp--allow-native-live-append
              (and ekp-auto-justify-native-append ekp-c-module-loaded))
             (plan (ekp-buffer--with-policy-context context
                     (ekp--layout-plan-append old-plan planning-text width))))
        (when plan
          (setf (ekp-layout-plan-string plan) text))
        plan))))

(defun ekp-buffer--live-plan-entry (text width)
  "Return the cache entry for TEXT at WIDTH."
  (let* ((context (ekp-buffer--policy-context width))
         (key (list (copy-sequence text)
                    (ekp-buffer--live-context width context))))
    (cons key
          (or (ekp-buffer--live-cache-get key)
              (ekp-buffer--live-cache-put
               key (or (ekp-buffer--live-append-plan key text width)
                       (ekp-buffer--layout-plan text width context)))))))

(defun ekp-buffer--single-line-live-p (text width)
  "Return non-nil if TEXT is conservatively known to fit WIDTH."
  (and (= ekp-looseness 0)
       (not ekp-parshape)
       (not ekp-first-line-indent)
       (not (string-match-p "[\t]" text))
       (<= (ekp--measured-width text) width)))

(defun ekp-buffer--line-break-end (line)
  "Return LINE's semantic ownership end."
  (max (ekp-layout-line-source-end line)
       (or (ekp-layout-line-break-source-end line)
           (ekp-layout-line-source-end line))))

(defun ekp-buffer--active-line-index (plan offset)
  "Return the semantic line index owning OFFSET in PLAN."
  (let ((lines (ekp-layout-plan-lines plan))
        found)
    (dotimes (index (length lines))
      (let ((line (aref lines index)))
        (when (and (not found)
                   (<= (ekp-layout-line-source-start line) offset)
                   (or (< offset (ekp-buffer--line-break-end line))
                       (and (= index (1- (length lines)))
                            (<= offset (ekp-buffer--line-break-end line)))))
          (setq found index))))
    (or found (max 0 (1- (length lines))))))

(defun ekp-buffer--live-line-signature (line text)
  "Return a buffer projection signature for LINE in TEXT."
  (let* ((start (ekp-layout-line-source-start line))
         (end (ekp-buffer--line-break-end line))
         (owned (substring text start end)))
    (list line owned (ekp--key-intervals owned))))

(defun ekp-buffer--live-prefix-signatures (plan active)
  "Return signatures for semantic lines before ACTIVE in PLAN."
  (let ((text (ekp-layout-plan-string plan))
        signatures)
    (dotimes (index active)
      (push (ekp-buffer--live-line-signature
             (aref (ekp-layout-plan-lines plan) index)
             text)
            signatures))
    (nreverse signatures)))

(defun ekp-buffer--make-live-line-span (beg end)
  "Return one live line span from BEG through END."
  (let ((span (ekp-buffer--span-create
               :beg (copy-marker beg)
               :end (copy-marker end))))
    (push span ekp-buffer--spans)
    span))

(defun ekp-buffer--common-prefix-length (left right)
  "Return the equal prefix length shared by LEFT and RIGHT."
  (let ((count 0))
    (while (and left right (equal (car left) (car right)))
      (setq count (1+ count)
            left (cdr left)
            right (cdr right)))
    count))

(defun ekp-buffer--live-split-spans (count)
  "Keep COUNT live spans and return the dropped suffix."
  (let* ((spans (ekp-buffer--live-state-spans ekp-buffer--live-state))
         (keep-count (min count (length spans)))
         (keep (cl-subseq spans 0 keep-count))
         (drop (nthcdr keep-count spans)))
    (setf (ekp-buffer--live-state-spans ekp-buffer--live-state) keep)
    drop))

(defun ekp-buffer--live-prefix-end-after (beg count)
  "Return the buffer end of COUNT kept live lines, or BEG."
  (if (zerop count)
      beg
    (marker-position
     (ekp-buffer--span-end
      (nth (1- count)
           (ekp-buffer--live-state-spans ekp-buffer--live-state))))))

(defun ekp-buffer--live-prefix-present-p (beg active)
  "Return non-nil when ACTIVE prefix lines from BEG carry EKP ownership."
  (or (= active 0)
      (let ((prefix-end
             (marker-position
              (ekp-buffer--live-state-prefix-end ekp-buffer--live-state))))
        (and prefix-end
             (not (text-property-any beg prefix-end 'ekp-justified nil))))))

(defun ekp-buffer--unsupported-live-text-p (text)
  "Return non-nil for TEXT with whitespace live layout cannot project."
  (string-match-p "[\t]" text))

(defun ekp-buffer--live-prefix-current-p (beg plan active signatures)
  "Return non-nil when PLAN at BEG has ACTIVE installed SIGNATURES."
  (and (equal signatures
              (ekp-buffer--live-state-signatures ekp-buffer--live-state))
       (eq plan (ekp-buffer--live-state-plan ekp-buffer--live-state))
       (= active (or (ekp-buffer--live-state-active-index
                      ekp-buffer--live-state)
                     -1))
       (ekp-buffer--live-prefix-present-p beg active)))

(defun ekp-buffer--commit-live-state
    (source key plan signatures active prefix-end)
  "Commit SOURCE, KEY, PLAN, SIGNATURES, and ACTIVE through PREFIX-END."
  (setf (ekp-buffer--live-state-source ekp-buffer--live-state) source
        (ekp-buffer--live-state-key ekp-buffer--live-state) key
        (ekp-buffer--live-state-plan ekp-buffer--live-state) plan
        (ekp-buffer--live-state-signatures ekp-buffer--live-state) signatures
        (ekp-buffer--live-state-active-index ekp-buffer--live-state) active)
  (set-marker
   (ekp-buffer--live-state-prefix-end ekp-buffer--live-state)
   prefix-end))

(defun ekp-buffer--clear-live-suffix (beg end keep-count)
  "From BEG, keep KEEP-COUNT live lines and clear through END."
  (ekp-buffer--discard-live-spans
   (ekp-buffer--live-split-spans keep-count))
  (let ((clear-start (or (ekp-buffer--live-prefix-end-after beg keep-count)
                         beg))
        (ekp-buffer--inhibit t))
    (with-silent-modifications
      (save-restriction
        (widen)
        (ekp-buffer--remove-properties clear-start end)))
    clear-start))

(defun ekp-buffer--install-live-prefix (plan beg width start active)
  "Install PLAN semantic lines START through ACTIVE from BEG at WIDTH."
  (let ((lines (ekp-layout-plan-lines plan))
        spans
        prefix-end)
    (condition-case err
        (progn
          (with-silent-modifications
            (cl-loop for index from start below active
                     do
                     (let* ((line (aref lines index))
                            (line-beg
                             (+ beg (ekp-layout-line-source-start line)))
                            (finish
                             (+ beg (ekp-buffer--line-break-end line))))
                       (ekp-buffer--project-line line plan beg)
                       (put-text-property
                        line-beg finish 'ekp-justified width)
                       (push (ekp-buffer--make-live-line-span
                              line-beg finish)
                             spans)
                       (setq prefix-end finish))))
          (cons (nreverse spans) prefix-end))
      (error
       (ekp-buffer--discard-live-spans spans)
       (signal (car err) (cdr err))))))

(defun ekp-buffer--replace-live-prefix
    (key plan beg end width active signatures)
  "Replace PLAN prefix at BEG through END and commit KEY.
WIDTH, ACTIVE, and SIGNATURES describe the replacement."
  (let* ((old (ekp-buffer--live-state-signatures ekp-buffer--live-state))
         (common (min active
                      (length (ekp-buffer--live-state-spans
                               ekp-buffer--live-state))
                      (ekp-buffer--common-prefix-length old signatures)))
         (clear-start (ekp-buffer--clear-live-suffix beg end common))
         (installed
          (ekp-buffer--install-live-prefix plan beg width common active)))
    (setf (ekp-buffer--live-state-spans ekp-buffer--live-state)
          (append (ekp-buffer--live-state-spans ekp-buffer--live-state)
                  (car installed)))
    (ekp-buffer--commit-live-state
     (ekp-layout-plan-string plan)
     key plan signatures active (or (cdr installed) clear-start))))

(defun ekp-buffer--project-live-plan
    (key plan beg end width boundary complete)
  "Project PLAN before BOUNDARY and commit KEY.
When COMPLETE is non-nil, project every semantic line."
  (let* ((active
          (if complete
              (length (ekp-layout-plan-lines plan))
            (ekp-buffer--active-line-index plan (- boundary beg))))
         (signatures (ekp-buffer--live-prefix-signatures plan active)))
    (unless (ekp-buffer--live-prefix-current-p beg plan active signatures)
      (let ((ekp-buffer--inhibit t))
        (ekp-buffer--replace-live-prefix
         key plan beg end width active signatures)))))

(defun ekp-buffer--commit-natural-live-state (beg end text)
  "Commit a natural live state for TEXT from BEG through END."
  (ekp-buffer--clear-live-projection beg end)
  (ekp-buffer--commit-live-state text nil nil nil 0 beg))

(defun ekp-buffer--publish-semantic-prefix
    (beg end width text boundary complete)
  "Publish TEXT's stable prefix from BEG to END at WIDTH.
BOUNDARY identifies the native row left natural unless COMPLETE is non-nil."
  (let ((context (ekp-buffer--policy-context width)))
    (cond
     ((or (>= beg end) (ekp-buffer--skip-paragraph-p text context))
      (ekp-buffer--commit-natural-live-state beg end text))
     ((> (- end beg) ekp-auto-justify-paragraph-limit)
      (ekp-buffer--record-conflict
       beg end "paragraph exceeds the automatic paragraph limit")
      (ekp-buffer--commit-natural-live-state beg end text))
     ((and (not complete)
           (ekp-buffer--single-line-live-p text width))
      (ekp-buffer--commit-natural-live-state beg end text))
     ((ekp-buffer--unsupported-live-text-p text)
      (ekp-buffer--record-conflict beg end "unsupported whitespace shrink")
      (ekp-buffer--commit-natural-live-state beg end text))
     ((ekp-buffer--foreign-property beg end)
      (ekp-buffer--record-conflict beg end "foreign property in live line")
      (ekp-buffer--commit-natural-live-state beg end text))
     (t
      (let* ((entry (ekp-buffer--live-plan-entry text width))
             (key (car entry))
             (plan (cdr entry)))
        (cond
         ((eq (ekp-layout-plan-state plan) 'natural)
          (ekp-buffer--record-conflict beg end "overlong-token-natural")
          (ekp-buffer--commit-natural-live-state beg end text))
         ((ekp-buffer--unsupported-gap plan beg)
          (ekp-buffer--record-conflict
           beg end "unsupported live whitespace shrink")
          (ekp-buffer--commit-natural-live-state beg end text))
         (t
          (ekp-buffer--project-live-plan
           key plan beg end width boundary complete))))))))

(defun ekp-buffer--publish-live-prefix (&optional boundary complete)
  "Publish one stable live plan through BOUNDARY.
Keep BOUNDARY's semantic row natural unless COMPLETE is non-nil."
  (when ekp-buffer--live-state
    (let* ((beg (marker-position
                 (ekp-buffer--live-state-beg ekp-buffer--live-state)))
           (end (marker-position
                 (ekp-buffer--live-state-end ekp-buffer--live-state)))
           (width ekp-buffer--auto-width)
           (boundary
            (max beg
                 (min (or boundary
                          (and ekp-buffer--live-edit
                               (marker-position
                                (ekp-buffer--live-edit-edit-end
                                 ekp-buffer--live-edit)))
                          (point))
                      end)))
           (text
            (and beg end
                 (if ekp-buffer--live-edit
                     (ekp-buffer--current-live-source)
                   (ekp-buffer--logical-substring beg end)))))
      (when (and beg end width text)
        (condition-case err
            (ekp-buffer--publish-semantic-prefix
             beg end width text boundary complete)
          (error
           (ekp-buffer--clear-live-projection beg end)
           (signal (car err) (cdr err))))))))

(defun ekp-buffer--commit-live-paragraph ()
  "Commit the active hard line as one complete global plan."
  (when ekp-buffer--live-state
    (let ((end (marker-position
                (ekp-buffer--live-state-end ekp-buffer--live-state))))
      (when end
        (ekp-buffer--publish-live-prefix end t)))
    (ekp-buffer--release-live-edit)))

(defun ekp-buffer--finalize-live-paragraph ()
  "Commit and detach the active hard line while preserving projection."
  (when ekp-buffer--live-state
    (ekp-buffer--commit-live-paragraph)
    (ekp-buffer--detach-live-state)))

(defun ekp-buffer--prepare-live-paragraph (beg end)
  "Ensure BEG through END is active with a stable committed baseline."
  (unless (and (ekp-buffer--live-state-contains-p beg)
               (ekp-buffer--live-state-contains-p end))
    (when ekp-buffer--live-state
      (save-restriction
        (widen)
        (ekp-buffer--finalize-live-paragraph)))
    (ekp-buffer--activate-live-paragraph beg end)
    (ekp-buffer--publish-live-prefix end t)))

(defun ekp-buffer--prepare-live-edit (beg end bounds)
  "Reuse or create the live transaction for BEG through END in BOUNDS."
  (unless (ekp-buffer--live-edit-contains-p beg end)
    (if (and ekp-buffer--live-edit
             (ekp-buffer--live-state-contains-p beg)
             (ekp-buffer--live-state-contains-p end))
        (ekp-buffer--commit-live-paragraph)
      (when ekp-buffer--live-edit
        (ekp-buffer--finalize-live-paragraph)))
    (ekp-buffer--prepare-live-paragraph (car bounds) (cdr bounds))
    (ekp-buffer--start-live-edit beg end bounds))
  (setf (ekp-buffer--live-edit-old-fragment ekp-buffer--live-edit)
        (buffer-substring-no-properties beg end)))

(defun ekp-buffer--refresh-live-prefix (&optional boundary complete)
  "Restore live state after reflow at BOUNDARY.
Use point only for initial activation.  COMPLETE commits every row."
  (let ((position (or boundary (point))))
    (pcase-let ((`(,beg . ,end)
                 (ekp-buffer--para-bounds (cons position position))))
      (ekp-buffer--activate-live-paragraph beg end))
    (ekp-buffer--publish-live-prefix position complete)))

;;;; Baseline Restoration & Live Edit Transitions

(defun ekp-buffer--apply-hard-boundary-edit (beg end)
  "Finalize hard paragraphs completed by the edit from BEG through END."
  (let* ((edit ekp-buffer--live-edit)
         (old-start (or (marker-position
                         (ekp-buffer--live-edit-old-beg edit))
                        beg))
         (old-end (or (and (ekp-buffer--live-edit-old-end edit)
                           (marker-position
                            (ekp-buffer--live-edit-old-end edit)))
                      end))
         (active-bounds (ekp-buffer--para-bounds (cons (point) (point))))
         (active-beg (car active-bounds))
         (active-end (cdr active-bounds))
         (span-bounds (ekp-buffer--para-bounds
                       (cons (min old-start active-beg beg)
                             (max old-end active-end end))))
         (span-beg (car span-bounds))
         (span-end (cdr span-bounds)))
    (ekp-buffer--release-live-state)
    (ekp-buffer--clear-projection span-beg span-end)
    (let ((ekp-buffer--automatic-pass t))
      (when (< span-beg active-beg)
        (dolist (range (ekp-buffer--paragraph-ranges span-beg active-beg))
          (ekp-buffer--layout-paragraph
           (car range) (cdr range) ekp-buffer--auto-width)))
      (when (< active-end span-end)
        (dolist (range (ekp-buffer--paragraph-ranges
                        (min (point-max) (1+ active-end)) span-end))
          (ekp-buffer--layout-paragraph
           (car range) (cdr range) ekp-buffer--auto-width))))
    (ekp-buffer--release-live-edit)
    (ekp-buffer--activate-live-paragraph active-beg active-end)
    (ekp-buffer--publish-live-prefix active-end t)))

(defun ekp-buffer--baseline-logical-source (&optional start finish)
  "Return the transaction baseline without EKP projection.
When START and FINISH are non-nil, copy only that source interval."
  (let ((source (ekp-buffer--live-edit-baseline-source ekp-buffer--live-edit)))
    (ekp-buffer--strip-owned-from-string
     (if start
         (substring source start finish)
       (copy-sequence source)))))

(defun ekp-buffer--live-baseline-restored-p ()
  "Return non-nil when source and foreign properties match the baseline."
  (let* ((edit ekp-buffer--live-edit)
         (beg (marker-position (ekp-buffer--live-edit-dirty-beg edit)))
         (end (marker-position (ekp-buffer--live-edit-dirty-end edit)))
         (start (ekp-buffer--live-edit-dirty-start edit))
         (finish (ekp-buffer--live-edit-dirty-finish edit)))
    (and beg end
         (equal-including-properties
          (buffer-substring beg end)
          (ekp-buffer--baseline-logical-source start finish)))))

(defun ekp-buffer--baseline-owned-properties (position)
  "Return EKP-owned properties at baseline string POSITION."
  (let* ((source (ekp-buffer--live-edit-baseline-source ekp-buffer--live-edit))
         (properties (text-properties-at position source))
         (display (plist-get properties 'ekp-buffer--display))
         (prefix (plist-get properties 'ekp-buffer--line-prefix))
         owned)
    (when (plist-member properties 'ekp-justified)
      (setq owned
            (list 'ekp-justified (plist-get properties 'ekp-justified))))
    (when display
      (setq owned
            (append owned
                    (list 'ekp-buffer--display display
                          'display (plist-get properties 'display)))))
    (when prefix
      (setq owned
            (append owned
                    (list 'ekp-buffer--line-prefix prefix
                          'line-prefix (plist-get properties 'line-prefix)))))
    owned))

(defun ekp-buffer--restore-baseline-properties (base start finish)
  "Restore baseline EKP properties at BASE from START through FINISH."
  (let ((source (ekp-buffer--live-edit-baseline-source ekp-buffer--live-edit))
        (position start))
    (ekp-buffer--naturalize-live-range (+ base start) (+ base finish))
    (let ((ekp-buffer--inhibit t))
      (with-silent-modifications
        (while (< position finish)
          (let* ((next (or (next-property-change position source finish)
                           finish))
                 (owned (ekp-buffer--baseline-owned-properties position)))
            (when owned
              (add-text-properties (+ base position) (+ base next) owned))
            (setq position next)))))))

(defun ekp-buffer--restore-baseline-markers (base)
  "Restore every committed marker to its baseline offset from BASE."
  (dolist (entry (ekp-buffer--live-edit-baseline-markers ekp-buffer--live-edit))
    (set-marker (car entry) (+ base (cdr entry)))))

(defun ekp-buffer--restore-live-baseline ()
  "Restore the exact committed projection and close the transaction."
  (let* ((edit ekp-buffer--live-edit)
         (state ekp-buffer--live-state)
         (base (marker-position (ekp-buffer--live-state-beg state))))
    (ekp-buffer--restore-baseline-properties
     base
     (ekp-buffer--live-edit-dirty-start edit)
     (ekp-buffer--live-edit-dirty-finish edit))
    (ekp-buffer--restore-baseline-markers base)
    (setf (ekp-buffer--live-state-source state)
          (ekp-buffer--baseline-logical-source)
          (ekp-buffer--live-state-key state)
          (ekp-buffer--live-edit-baseline-key edit)
          (ekp-buffer--live-state-plan state)
          (ekp-buffer--live-edit-baseline-plan edit)
          (ekp-buffer--live-state-signatures state)
          (ekp-buffer--live-edit-baseline-signatures edit)
          (ekp-buffer--live-state-active-index state)
          (ekp-buffer--live-edit-baseline-active-index edit)
          (ekp-buffer--live-state-spans state)
          (ekp-buffer--live-edit-baseline-spans edit))
    (ekp-buffer--release-live-edit)))

(defun ekp-buffer--live-row-crossed-p ()
  "Return non-nil when the edit endpoint crossed its native visual row."
  (let* ((edit ekp-buffer--live-edit)
         (start (marker-position (ekp-buffer--live-edit-row-start edit)))
         (end (marker-position (ekp-buffer--live-edit-edit-end edit)))
         (native (and end (ekp-buffer--native-row-start end))))
    (and start end
         (if native
             (> native start)
           (and (< start end)
                (> (ekp--measured-width
                    (ekp-buffer--logical-substring start end))
                   ekp-buffer--auto-width))))))

(defun ekp-buffer--ordinary-live-edit-finished (end)
  "Advance or retain the current live transaction ending at END."
  (cond
   ((ekp-buffer--live-baseline-restored-p)
    (ekp-buffer--restore-live-baseline))
   ((ekp-buffer--live-row-crossed-p)
    (ekp-buffer--publish-live-prefix end)
    (ekp-buffer--release-live-edit))))

(defun ekp-buffer--composing-p ()
  "Return non-nil while an input-method preedit is active."
  (or (and (bound-and-true-p quail-overlay)
           (overlayp quail-overlay)
           (overlay-buffer quail-overlay))
      (get-text-property (point) 'composition)
      (and (> (point) (point-min))
           (get-text-property (1- (point)) 'composition))))

(defun ekp-buffer--finish-live-edit (beg end)
  "Finish a deferred source edit from BEG through END."
  (let ((hard-p
         (or (string-match-p
              "\n" (ekp-buffer--live-edit-old-fragment ekp-buffer--live-edit))
             (string-match-p
              "\n" (buffer-substring-no-properties beg end)))))
    (if hard-p
        (ekp-buffer--apply-hard-boundary-edit beg end)
      (ekp-buffer--ordinary-live-edit-finished end))))

(defun ekp-buffer--retry-composition (buffer generation beg end)
  "Retry BUFFER's live edit GENERATION from BEG through END."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq ekp-buffer--composition-timer nil)
      (when (and ekp-auto-justify-mode
                 (= generation ekp-buffer--generation)
                 ekp-buffer--live-edit)
        (if (ekp-buffer--composing-p)
            (ekp-buffer--defer-composition beg end)
          (ekp-buffer--finish-live-edit beg end))))))

(defun ekp-buffer--defer-composition (beg end)
  "Defer the current live transaction from BEG through END."
  (when (timerp ekp-buffer--composition-timer)
    (cancel-timer ekp-buffer--composition-timer))
  (setq ekp-buffer--composition-timer
        (run-with-timer
         ekp-auto-justify-composition-delay nil
         #'ekp-buffer--retry-composition
         (current-buffer) ekp-buffer--generation beg end)))

(defun ekp-buffer--after-change (beg end _old-length)
  "Advance the stable live transaction after BEG through END changed."
  (when (and ekp-auto-justify-mode
             (not ekp-buffer--inhibit)
             ekp-buffer--live-edit)
    (set-marker (ekp-buffer--live-edit-edit-end ekp-buffer--live-edit) end)
    (let ((hard-p
           (or (string-match-p
                "\n" (ekp-buffer--live-edit-old-fragment ekp-buffer--live-edit))
               (string-match-p
                "\n" (buffer-substring-no-properties beg end)))))
      (cond
       ((ekp-buffer--composing-p)
        (ekp-buffer--defer-composition beg end))
       (hard-p
        (ekp-buffer--apply-hard-boundary-edit beg end))
       (t
        (ekp-buffer--ordinary-live-edit-finished end))))))

(provide 'ekp-live)

;;; ekp-live.el ends here
