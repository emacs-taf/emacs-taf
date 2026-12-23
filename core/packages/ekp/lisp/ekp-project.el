;;; ekp-project.el --- Buffer policy, geometry, and text-property projection -*- lexical-binding: t; -*-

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

;; Buffer-layer configuration, mode policy resolution, usable window width,
;; conflict checking, and non-mutating text-property projection for EKP.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'etaf-text-metrics)
(require 'ekp-params)
(require 'ekp-policy)
(require 'ekp-para)
(require 'ekp-layout)

(defvar ekp-auto-justify-mode)

(defgroup ekp-buffer nil
  "Non-mutating buffer layout built on ekp."
  :group 'ekp
  :prefix "ekp-")

(defcustom ekp-buffer-margin-pixel 2
  "Pixels reserved inside the window body width."
  :type 'natnum)

(defcustom ekp-auto-justify-resize-delay 0.15
  "Seconds to debounce window resize reflows."
  :type 'number)

(defcustom ekp-auto-justify-composition-delay 0.05
  "Seconds before retrying a live layout deferred by IME composition."
  :type 'number)

(defcustom ekp-auto-justify-native-append t
  "Use the loaded native module for automatic live append DP.
This affects only the already prepared live append path.  Explicit string
layout and full buffer layout still obey `ekp-use-c-module' directly; when
the native module is unavailable, live append falls back to Elisp."
  :type 'boolean
  :group 'ekp-buffer)

(defcustom ekp-auto-justify-paragraph-limit 2048
  "Maximum hard-paragraph characters planned automatically.
Longer paragraphs stay natural so enabling the mode, pasting, and
ordinary editing cannot enter an unbounded paragraph-wide planning
operation.  `ekp-refill-paragraph' remains the explicit full-quality
command and is not limited by this value."
  :type 'natnum)

(defcustom ekp-auto-justify-lazy-threshold 20000
  "Buffer size beyond which whole-buffer reflows run visible-first."
  :type 'natnum)

(defcustom ekp-auto-justify-chunk-size 10
  "Hard paragraphs processed in one lazy reflow chunk."
  :type 'natnum)

(defcustom ekp-auto-justify-tick-budget 0.005
  "Seconds of work allowed in one lazy reflow tick."
  :type 'number)

(defconst ekp-buffer--org-block-faces
  '(org-block org-block-begin-line org-block-end-line
    org-table org-meta-line)
  "Org block faces whose paragraphs stay verbatim.")

(defconst ekp-buffer--org-inline-faces
  '(org-code org-verbatim)
  "Org inline faces that receive automatic inline break policy.")

(defconst ekp-buffer--markdown-block-faces
  '(markdown-code-face markdown-pre-face markdown-table-face)
  "Markdown block faces whose paragraphs stay verbatim.")

(defconst ekp-buffer--markdown-inline-faces
  '(markdown-inline-code-face)
  "Markdown inline faces that receive automatic inline break policy.")

(defun ekp-buffer--safe-symbol-list-p (value)
  "Return non-nil when VALUE is a closed list of symbols."
  (and (proper-list-p value) (seq-every-p #'symbolp value)))

(defun ekp-buffer--safe-measure-p (value)
  "Return non-nil when VALUE is a documented measure mode."
  (or (eq value 'narrowest-window)
      (and (integerp value) (> value 0))
      (and (consp value) (eq (car value) 'max)
           (integerp (cdr value)) (> (cdr value) 0))))

(defun ekp-buffer--safe-mode-policy-entry-p (entry)
  "Return non-nil when ENTRY is a closed mode profile entry."
  (and (consp entry)
       (symbolp (car entry))
       (proper-list-p (cdr entry))
       (seq-every-p
        (lambda (setting)
          (and (consp setting)
               (pcase (car setting)
                 ('ekp-inline-code-policy
                  (ekp--safe-break-policy-value-p (cdr setting)))
                 ('ekp-hyphenation
                  (ekp--safe-hyphenation-value-p (cdr setting)))
                 ('ekp-overlong-token-policy
                  (memq (cdr setting) '(emergency overflow natural)))
                 ('ekp-emergency-stretch-pixel
                  (ekp--safe-emergency-stretch-pixel-p (cdr setting)))
                 ('ekp-kinsoku-profile
                  (memq (cdr setting) '(common zh ja off custom)))
                 ('ekp-cjk-no-line-start-extra (stringp (cdr setting)))
                 ('ekp-cjk-no-line-end-extra (stringp (cdr setting)))
                 ('ekp-number-unit-suffixes
                  (and (proper-list-p (cdr setting))
                       (seq-every-p #'stringp (cdr setting))))
                 ('ekp-token-break-policies
                  (ekp--safe-token-break-policies-p (cdr setting)))
                 ('ekp-buffer-skip-faces
                  (ekp-buffer--safe-symbol-list-p (cdr setting)))
                 ('ekp-buffer-inline-faces
                  (ekp-buffer--safe-symbol-list-p (cdr setting)))
                 ('ekp-buffer-measure
                  (ekp-buffer--safe-measure-p (cdr setting)))
                 (_ nil))))
        (cdr entry))))

(defun ekp-buffer--safe-mode-policy-alist-p (value)
  "Return non-nil when VALUE is a safe mode policy alist."
  (and (proper-list-p value)
       (seq-every-p #'ekp-buffer--safe-mode-policy-entry-p value)))

(defcustom ekp-buffer-skip-faces nil
  "Faces whose paragraphs stay verbatim."
  :type '(repeat face)
  :safe #'ekp-buffer--safe-symbol-list-p)

(defcustom ekp-buffer-inline-faces nil
  "Faces whose exact spans use `ekp-inline-code-policy'."
  :type '(repeat face)
  :safe #'ekp-buffer--safe-symbol-list-p)

(defcustom ekp-buffer-mode-policy-alist
  `((org-mode . ((ekp-buffer-skip-faces . ,ekp-buffer--org-block-faces)
                 (ekp-buffer-inline-faces . ,ekp-buffer--org-inline-faces)))
    (markdown-mode
     . ((ekp-buffer-skip-faces . ,ekp-buffer--markdown-block-faces)
        (ekp-buffer-inline-faces . ,ekp-buffer--markdown-inline-faces))))
  "Mode profiles consulted by automatic and manual buffer layout."
  :type '(alist :key-type symbol :value-type sexp)
  :safe #'ekp-buffer--safe-mode-policy-alist-p)

(defcustom ekp-buffer-measure 'narrowest-window
  "Measure used for automatic and default manual buffer layout.
`narrowest-window' uses the narrowest live window displaying the
buffer.  A positive integer is a fixed pixel width.  `(max . N)'
caps the narrowest live window at N pixels."
  :type '(choice (const narrowest-window) (integer :tag "Fixed pixels")
                 (cons (const max) (integer :tag "Maximum pixels")))
  :safe #'ekp-buffer--safe-measure-p)

(defvar-local ekp-buffer-skip-predicate nil
  "Function called with a paragraph string that should stay verbatim.")

(defvar ekp-buffer--inhibit nil
  "Non-nil while EKP changes projection properties.")

(defvar ekp-buffer--filtering nil
  "Non-nil while EKP delegates substring extraction to a prior filter.")

(defvar ekp-buffer--automatic-pass nil
  "Non-nil while an automatic operation lays out stable paragraphs.")

(defvar-local ekp-buffer--previous-filter nil)
(defvar-local ekp-buffer--previous-filter-local-p nil)
(defvar-local ekp-buffer--filter-installed nil)
(defvar-local ekp-buffer--auto-width nil)
(defvar-local ekp-buffer--composition-timer nil)
(defvar-local ekp-buffer--policy-reflow-timer nil)
(defvar-local ekp-buffer--policy-reflow-context nil)
(defvar-local ekp-buffer--policy-context-snapshot nil)
(defvar-local ekp-buffer--pending nil)
(defvar-local ekp-buffer--chunk-timer nil)
(defvar-local ekp-buffer--scroll-timer nil)
(defvar-local ekp-buffer--generation 0)
(defvar-local ekp-buffer--live-edit nil)
(defvar-local ekp-buffer--live-state nil)
(defvar-local ekp-buffer--live-plan-cache nil)
(defvar-local ekp-buffer--wrap-state nil
  "Prior soft-wrap variable values and local-binding ownership.")
(defvar-local ekp-buffer--spans nil
  "Installed projections as `ekp-buffer--span' records.")
(defvar-local ekp-buffer--conflicts nil
  "Most recent skipped paragraph conflicts as (BEG END REASON).")

(cl-defstruct (ekp-buffer--span (:constructor ekp-buffer--span-create))
  beg end)

(cl-defstruct
    (ekp-buffer--live-edit (:constructor ekp-buffer--live-edit-create))
  old-beg old-fragment
  baseline-source baseline-plan baseline-signatures baseline-spans
  baseline-key baseline-active-index baseline-markers
  dirty-beg dirty-end dirty-start dirty-finish row-start edit-end)

(cl-defstruct
    (ekp-buffer--live-state (:constructor ekp-buffer--live-state-create))
  beg end source key plan signatures active-index prefix-end spans)

(defconst ekp-buffer--owned-properties
  '(ekp-justified ekp-buffer--display ekp-buffer--line-prefix)
  "Text properties that identify EKP's buffer projection.")

(defconst ekp-buffer--non-ascii-whitespace-regexp
  "[\t\n\r\v\f\u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]"
  "Unicode whitespace that cannot use the ASCII-space projection path.")

(dolist (property ekp-buffer--owned-properties)
  (ekp--make-text-property-default-nonsticky property))

;;;; Mode Policy Context & Setup

(defconst ekp-buffer--policy-variables
  '(ekp-inline-code-policy ekp-hyphenation ekp-token-break-policies
    ekp-number-unit-suffixes
    ekp-overlong-token-policy ekp-kinsoku-profile
    ekp-emergency-stretch-pixel
    ekp-cjk-no-line-start-extra ekp-cjk-no-line-end-extra
    ekp-buffer-skip-faces ekp-buffer-inline-faces
    ekp-buffer-mode-policy-alist ekp-buffer-measure)
  "Variables that affect buffer layout policy or measure.")

(defun ekp-buffer--matching-mode-profile ()
  "Return the first matching mode policy profile for the current buffer."
  (seq-some
   (lambda (entry)
     (and (derived-mode-p (car entry))
          (cdr entry)))
   ekp-buffer-mode-policy-alist))

(defun ekp-buffer--profile-value (profile variable)
  "Return VARIABLE's value from PROFILE, or nil if absent."
  (assq variable profile))

(defun ekp-buffer--effective-scalar (profile variable)
  "Return VARIABLE for PROFILE after local, mode-profile, then global."
  (if (local-variable-p variable)
      (symbol-value variable)
    (let ((current (symbol-value variable))
          (default (default-value variable))
          (profile-value (ekp-buffer--profile-value profile variable)))
      (cond
       ((not (equal current default)) current)
       (profile-value (cdr profile-value))
       (t default)))))

(defun ekp-buffer--merge-token-policies (profile)
  "Return effective token policies after merging global, PROFILE, and local."
  (let ((merged (copy-tree (default-value 'ekp-token-break-policies)))
        (current ekp-token-break-policies)
        (default (default-value 'ekp-token-break-policies)))
    (dolist (entry (cdr (ekp-buffer--profile-value
                         profile 'ekp-token-break-policies)))
      (setf (alist-get (car entry) merged) (cdr entry)))
    (when (or (local-variable-p 'ekp-token-break-policies)
              (not (equal current default)))
      (dolist (entry current)
        (setf (alist-get (car entry) merged) (cdr entry))))
    merged))

(defun ekp-buffer--policy-context (&optional width)
  "Return the effective policy context for the current buffer at WIDTH."
  (let* ((profile (ekp-buffer--matching-mode-profile))
         (emergency-stretch
          (ekp-buffer--effective-scalar
           profile 'ekp-emergency-stretch-pixel))
         (resolved-emergency-stretch
          (let ((ekp-emergency-stretch-pixel emergency-stretch))
            (ekp--resolved-emergency-stretch-pixel))))
    (ekp--copy-layout-context-value
     (list :inline-code-policy
           (ekp-buffer--effective-scalar profile 'ekp-inline-code-policy)
           :hyphenation
           (ekp-buffer--effective-scalar profile 'ekp-hyphenation)
           :token-break-policies (ekp-buffer--merge-token-policies profile)
           :number-unit-suffixes
           (ekp-buffer--effective-scalar profile 'ekp-number-unit-suffixes)
           :overlong-token-policy
           (ekp-buffer--effective-scalar profile 'ekp-overlong-token-policy)
           :emergency-stretch-pixel resolved-emergency-stretch
           :kinsoku-profile
           (ekp-buffer--effective-scalar profile 'ekp-kinsoku-profile)
           :cjk-no-line-start-extra
           (ekp-buffer--effective-scalar
            profile 'ekp-cjk-no-line-start-extra)
           :cjk-no-line-end-extra
           (ekp-buffer--effective-scalar profile 'ekp-cjk-no-line-end-extra)
           :block-faces
           (ekp-buffer--effective-scalar profile 'ekp-buffer-skip-faces)
           :inline-faces
           (ekp-buffer--effective-scalar profile 'ekp-buffer-inline-faces)
           :measure
           (ekp-buffer--effective-scalar profile 'ekp-buffer-measure)
           :width width))))

(defmacro ekp-buffer--with-policy-context (context &rest body)
  "Run BODY with CONTEXT bound as EKP's core policy environment."
  (declare (indent 1))
  `(let ((ekp-inline-code-policy
          (plist-get ,context :inline-code-policy))
         (ekp-hyphenation (plist-get ,context :hyphenation))
         (ekp-token-break-policies
          (plist-get ,context :token-break-policies))
         (ekp-number-unit-suffixes
          (plist-get ,context :number-unit-suffixes))
         (ekp-overlong-token-policy
          (plist-get ,context :overlong-token-policy))
         (ekp-emergency-stretch-pixel
          (plist-get ,context :emergency-stretch-pixel))
         (ekp-kinsoku-profile (plist-get ,context :kinsoku-profile))
         (ekp-cjk-no-line-start-extra
          (plist-get ,context :cjk-no-line-start-extra))
         (ekp-cjk-no-line-end-extra
          (plist-get ,context :cjk-no-line-end-extra)))
     ,@body))

(defun ekp-buffer--face-member-p (face faces)
  "Return non-nil when FACE intersects FACES."
  (if (listp face)
      (seq-intersection face faces)
    (memq face faces)))

;;;###autoload
(defun ekp-org-setup ()
  "Protect common Org structural faces in the current buffer."
  (setq-local ekp-buffer-skip-faces ekp-buffer--org-block-faces)
  (setq-local ekp-buffer-inline-faces ekp-buffer--org-inline-faces))

;;;###autoload
(defun ekp-markdown-setup ()
  "Protect common Markdown code faces in the current buffer."
  (setq-local ekp-buffer-skip-faces ekp-buffer--markdown-block-faces)
  (setq-local ekp-buffer-inline-faces ekp-buffer--markdown-inline-faces))

;;;; Window Width Calculation

(defun ekp-buffer--protrusion-reserve ()
  "Return the right-edge pixel reserve for hanging punctuation."
  (if ekp-protrusion
      (max 2 (ceiling (* (alist-get 'cjk-close ekp-protrusion-ratios 0.5)
                         (ekp--measured-width "。"))))
    0))

(defun ekp-buffer--window-pixel (&optional window)
  "Return usable text width in pixels for WINDOW."
  (max 1 (- (or (etaf-text-metrics-window-usable-width window) 0)
            ekp-buffer-margin-pixel
            (ekp-buffer--protrusion-reserve))))

(defun ekp-buffer--authoritative-window ()
  "Return the narrowest live window displaying the current buffer."
  (car
   (sort (seq-filter
          #'window-live-p
          (get-buffer-window-list (current-buffer) nil t))
         (lambda (left right)
           (< (ekp-buffer--window-pixel left)
              (ekp-buffer--window-pixel right))))))

(defun ekp-buffer--native-row-start (position)
  "Return native visual-row start containing POSITION, or nil in batch."
  (when-let* ((window (ekp-buffer--authoritative-window)))
    (save-excursion
      (goto-char position)
      (vertical-motion 0 window)
      (point))))

(defun ekp-buffer--effective-width (&optional buffer)
  "Return BUFFER's effective `ekp-buffer-measure' width."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((windows (get-buffer-window-list (current-buffer) nil t))
           (narrowest (if windows
                          (apply #'min
                                 (mapcar #'ekp-buffer--window-pixel windows))
                        (ekp-buffer--window-pixel)))
           (measure (plist-get (ekp-buffer--policy-context) :measure)))
      (cond
       ((eq measure 'narrowest-window) narrowest)
       ((and (integerp measure) (> measure 0)) measure)
       ((and (consp measure) (eq (car measure) 'max)
             (integerp (cdr measure)) (> (cdr measure) 0))
        (min narrowest (cdr measure)))
       (t (error "Invalid ekp-buffer-measure: %S" measure))))))

(defun ekp-buffer--measure-report (&optional buffer)
  "Return measure diagnostics for BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((windows (get-buffer-window-list (current-buffer) nil t))
           (narrowest (if windows
                          (apply #'min
                                 (mapcar #'ekp-buffer--window-pixel windows))
                        (ekp-buffer--window-pixel)))
           (context (ekp-buffer--policy-context))
           (requested (plist-get context :measure))
           (effective (ekp-buffer--effective-width)))
      (list :requested requested
            :narrowest narrowest
            :effective effective
            :overflow-risk (and (integerp effective)
                                (> effective narrowest))))))

;;;; Paragraphs, Conflicts, and Property Ownership

(defun ekp-buffer--face-hit-p (string faces)
  "Return non-nil when STRING carries one of FACES."
  (let ((pos 0) (length (length string)) hit)
    (while (and (< pos length) (not hit))
      (let ((face (get-text-property pos 'face string)))
        (setq hit (ekp-buffer--face-member-p face faces))
        (setq pos (or (next-single-property-change
                       pos 'face string length)
                      length))))
    hit))

(defun ekp-buffer--skip-paragraph-p (paragraph &optional context)
  "Return non-nil when PARAGRAPH must stay verbatim under CONTEXT."
  (let* ((context (or context (ekp-buffer--policy-context)))
         (faces (plist-get context :block-faces)))
    (or (string-blank-p paragraph)
        (text-property-not-all 0 (length paragraph)
                               'ekp-verbatim nil paragraph)
        (text-property-not-all 0 (length paragraph) 'field nil paragraph)
        (text-property-not-all 0 (length paragraph) 'read-only nil paragraph)
        (and faces (ekp-buffer--face-hit-p paragraph faces))
        (and ekp-buffer-skip-predicate
             (funcall ekp-buffer-skip-predicate paragraph)))))

(defun ekp-buffer--foreign-property-at-p (position property)
  "Return non-nil when PROPERTY at POSITION is not owned by EKP."
  (let ((value (get-text-property position property)))
    (and value
         (pcase property
           ('display
            (not (eq value
                     (get-text-property position 'ekp-buffer--display))))
           ('line-prefix
            (not (eq value
                     (get-text-property position 'ekp-buffer--line-prefix))))
           (_ t)))))

(defun ekp-buffer--foreign-property (beg end)
  "Return the first uncomposable foreign property in BEG through END."
  (seq-find
   (lambda (property)
     (let ((position beg)
           found)
       (while (and (< position end) (not found))
         (setq found (ekp-buffer--foreign-property-at-p position property)
               position (or (next-single-property-change
                             position property nil end)
                            end)))
       found))
   '(display line-prefix wrap-prefix composition invisible)))

(defun ekp-buffer--ascii-space-range-p (beg end)
  "Return non-nil when BEG through END contain only ASCII spaces."
  (and (< beg end)
       (let ((position beg))
         (while (and (< position end) (= (char-after position) ?\s))
           (setq position (1+ position)))
         (= position end))))

(defun ekp-buffer--unsupported-gap (plan _base)
  "Return the first gap in PLAN that cannot be projected."
  (let ((string (ekp-layout-plan-string plan)))
    (when (string-match-p ekp-buffer--non-ascii-whitespace-regexp string)
      (catch 'unsupported
        (cl-loop
         for line across (ekp-layout-plan-lines plan)
         do
         (cl-loop
          for gap across (ekp-layout-line-gaps line)
          for start = (ekp-layout-gap-source-start gap)
          for end = (ekp-layout-gap-source-end gap)
          when (and (< start end)
                    (< (ekp-layout-gap-target-pixel gap)
                       (ekp-layout-gap-natural-pixel gap)))
          do
          (while (and (< start end) (= (aref string start) ?\s))
            (setq start (1+ start)))
          (when (< start end)
            (throw 'unsupported gap))))))))

(defun ekp-buffer--record-conflict (beg end reason)
  "Record that BEG through END stayed verbatim because of REASON."
  (push (list beg end reason) ekp-buffer--conflicts))

(defun ekp-buffer--projectable-p (plan base beg end)
  "Return non-nil when PLAN can be installed at BASE from BEG to END."
  (if-let* ((property (ekp-buffer--foreign-property beg end)))
      (progn
        (ekp-buffer--record-conflict beg end
                                     (format "foreign `%s' property" property))
        nil)
    (if (ekp-buffer--unsupported-gap plan base)
        (progn
          (ekp-buffer--record-conflict
           beg end "non-ASCII whitespace would require shrinking")
          nil)
      t)))

(defun ekp-buffer--put-owned (beg end property owner value)
  "Put PROPERTY VALUE on BEG through END and record it in OWNER."
  (when (< beg end)
    (add-text-properties beg end (list property value owner value))))

(defun ekp-buffer--remove-owned (beg end property owner)
  "Remove EKP-owned PROPERTY spans identified by OWNER from BEG to END."
  (let ((pos beg))
    (while (< pos end)
      (let* ((value (get-text-property pos owner))
             (next (or (next-single-property-change pos owner nil end) end)))
        (when value
          (remove-text-properties
           pos next
           (if (eq (get-text-property pos property) value)
               (list property nil owner nil)
             (list owner nil))))
        (setq pos next)))))

(defun ekp-buffer--put-display (beg end value)
  "Install EKP-owned display VALUE from BEG to END."
  (ekp-buffer--put-owned beg end 'display 'ekp-buffer--display value))

(defun ekp-buffer--put-line-prefix (beg end value)
  "Install EKP-owned line-prefix VALUE from BEG to END."
  (ekp-buffer--put-owned
   beg end 'line-prefix 'ekp-buffer--line-prefix value))

(defun ekp-buffer--remove-properties (beg end)
  "Remove only EKP-owned projection properties from BEG to END."
  (ekp-buffer--remove-owned beg end 'display 'ekp-buffer--display)
  (ekp-buffer--remove-owned beg end 'line-prefix 'ekp-buffer--line-prefix)
  (remove-text-properties beg end '(ekp-justified nil)))

(defun ekp-buffer--clean-property-list (properties)
  "Return PROPERTIES with EKP-owned projection properties removed."
  (let ((display (plist-get properties 'ekp-buffer--display))
        (prefix (plist-get properties 'ekp-buffer--line-prefix))
        clean)
    (while properties
      (let ((property (pop properties))
            (value (pop properties)))
        (unless (or (memq property ekp-buffer--owned-properties)
                    (and (eq property 'display) (eq value display))
                    (and (eq property 'line-prefix) (eq value prefix)))
          (setq clean (plist-put clean property value)))))
    clean))

(defun ekp-buffer--strip-owned-from-string (string)
  "Remove EKP projection properties from copied STRING."
  (let ((pos 0) (length (length string)))
    (while (< pos length)
      (let ((next (or (next-property-change pos string length) length)))
        (set-text-properties
         pos next
         (ekp-buffer--clean-property-list
          (text-properties-at pos string))
         string)
        (setq pos next)))
    string))

(defun ekp-buffer--logical-substring (beg end)
  "Return BEG through END with EKP projection properties removed."
  (ekp-buffer--strip-owned-from-string (buffer-substring beg end)))

;;;; Display Specs & Plan Projection

(defun ekp-buffer--min-width (pixel)
  "Return an independently identified absolute PIXEL `min-width' spec."
  (list 'min-width (list (list pixel))))

(defun ekp-buffer--space-display (natural target)
  "Return exact ASCII-space display for NATURAL and TARGET pixels."
  (if (= target 0)
      (make-string 0 0)
    (list (list 'space-width (/ (float target) (max 1 natural)))
          (ekp-buffer--min-width target))))

(defun ekp-buffer--prefix-display (pixel)
  "Return a display-only line prefix of PIXEL width."
  (propertize " " 'display `(space :width (,pixel))))

(defun ekp-buffer--tail-grapheme-range (plan box-index base)
  "Return buffer range of BOX-INDEX's final grapheme in PLAN at BASE."
  (let* ((offset (aref (ekp-layout-plan-offsets plan) box-index))
         (box (aref (ekp-layout-plan-boxes plan) box-index))
         (glyphs (string-glyph-split box))
         (length (length (car (last glyphs))))
         (end (+ base (cdr offset))))
    (cons (- end length) end)))

(defun ekp-buffer--clean-display-copy (beg end)
  "Return BEG through END for use inside a replacing display string."
  (let ((copy (buffer-substring beg end)))
    (remove-text-properties
     0 (length copy)
     '(display nil line-prefix nil wrap-prefix nil
       ekp-justified nil ekp-buffer--display nil
       ekp-buffer--line-prefix nil)
     copy)
    copy))

(defun ekp-buffer--break-display (beg end hyphen-p)
  "Return a display string for source grapheme BEG through END.
HYPHEN-P adds a discretionary hyphen before the visual newline."
  (let* ((grapheme (ekp-buffer--clean-display-copy beg end))
         (props (and (> (length grapheme) 0)
                     (text-properties-at (1- (length grapheme)) grapheme)))
         (hyphen (if hyphen-p (apply #'propertize "-" props) "")))
    (when (> (length grapheme) 0)
      (put-text-property 0 (length grapheme) 'cursor 1 grapheme))
    (concat grapheme hyphen "\n")))

(defun ekp-buffer--project-source-gap (gap base)
  "Project a source-backed GAP at BASE."
  (let* ((beg (+ base (ekp-layout-gap-source-start gap)))
         (end (+ base (ekp-layout-gap-source-end gap)))
         (target (ekp-layout-gap-target-pixel gap))
         (natural (ekp-layout-gap-natural-pixel gap)))
    (cond
     ((ekp-buffer--ascii-space-range-p beg end)
      (ekp-buffer--put-display
       beg end (ekp-buffer--space-display natural target)))
     ((= target 0)
      (ekp-buffer--put-display beg end (make-string 0 0)))
     ((> target natural)
      (ekp-buffer--put-display
       beg end (ekp-buffer--min-width target))))))

(defun ekp-buffer--project-zero-source-gap (gap plan base)
  "Project a zero-source GAP from PLAN at BASE."
  (let ((target (ekp-layout-gap-target-pixel gap)))
    (when (> target 0)
      (pcase-let ((`(,beg . ,end)
                   (ekp-buffer--tail-grapheme-range
                    plan (ekp-layout-gap-left-box gap) base)))
        (ekp-buffer--put-display
         beg end
         (ekp-buffer--min-width
          (+ (ekp-layout-gap-natural-pixel gap) target)))))))

(defun ekp-buffer--project-gap (gap plan base)
  "Project GAP from PLAN at buffer BASE."
  (if (< (ekp-layout-gap-source-start gap)
         (ekp-layout-gap-source-end gap))
      (ekp-buffer--project-source-gap gap base)
    (ekp-buffer--project-zero-source-gap gap plan base)))

(defun ekp-buffer--project-break-space (beg end)
  "Project a chosen visual break over source characters BEG through END."
  (ekp-buffer--put-display beg (1+ beg) (copy-sequence "\n"))
  (when (< (1+ beg) end)
    (ekp-buffer--put-display (1+ beg) end (make-string 0 0))))

(defun ekp-buffer--project-break (line plan base)
  "Project LINE's chosen break from PLAN at BASE."
  (when (ekp-layout-line-break-kind line)
    (let ((beg (+ base (ekp-layout-line-break-source-start line)))
          (end (+ base (ekp-layout-line-break-source-end line))))
      (if (< beg end)
          (ekp-buffer--project-break-space beg end)
        (pcase-let ((`(,owner-beg . ,owner-end)
                     (ekp-buffer--tail-grapheme-range
                      plan (1- (ekp-layout-line-box-end line)) base)))
          (ekp-buffer--put-display
           owner-beg owner-end
           (ekp-buffer--break-display
            owner-beg owner-end (ekp-layout-line-hyphen-p line))))))))

(defun ekp-buffer--project-line (line plan base &optional natural-p)
  "Project one LINE from PLAN at BASE.
NATURAL-P leaves source gaps at their ordinary display widths."
  (let ((beg (+ base (ekp-layout-line-source-start line)))
        (end (+ base (ekp-layout-line-source-end line)))
        (indent (ekp-layout-line-leading-pixel line)))
    (when (> indent 0)
      (ekp-buffer--put-line-prefix
       beg end (ekp-buffer--prefix-display indent)))
    (unless natural-p
      (cl-loop for gap across (ekp-layout-line-gaps line)
               do (ekp-buffer--project-gap gap plan base)))
    (ekp-buffer--project-break line plan base)))

(defun ekp-buffer--project-edges (plan base)
  "Hide stripped paragraph edges from PLAN at BASE."
  (let ((lines (ekp-layout-plan-lines plan))
        (length (length (ekp-layout-plan-string plan))))
    (when (> (length lines) 0)
      (let ((first (aref lines 0))
            (last (aref lines (1- (length lines)))))
        (when (> (ekp-layout-line-source-start first) 0)
          (ekp-buffer--put-display
           base (+ base (ekp-layout-line-source-start first))
           (make-string 0 0)))
        (when (< (ekp-layout-line-source-end last) length)
          (ekp-buffer--put-display
           (+ base (ekp-layout-line-source-end last)) (+ base length)
           (make-string 0 0)))))))

;;;; Projection Spans & Paragraph Planning

(defun ekp-buffer--register-span (beg end)
  "Register a projection span from BEG to END."
  (push (ekp-buffer--span-create
         :beg (copy-marker beg)
         :end (copy-marker end t))
        ekp-buffer--spans))

(defun ekp-buffer--install-plan (beg end width plan)
  "Install PLAN from BEG to END at WIDTH."
  (let ((base beg))
    (with-silent-modifications
      (ekp-buffer--project-edges plan base)
      (cl-loop for line across (ekp-layout-plan-lines plan)
               do (ekp-buffer--project-line line plan base))
      (put-text-property beg end 'ekp-justified width))
    (ekp-buffer--register-span beg end)))

(defun ekp-buffer--span-overlaps-p (span beg end)
  "Return non-nil when SPAN intersects BEG through END."
  (let ((start (marker-position (ekp-buffer--span-beg span)))
        (finish (marker-position (ekp-buffer--span-end span))))
    (and start finish
         (if (= beg end)
             (<= start beg finish)
           (and (< start end) (> finish beg))))))

(defun ekp-buffer--span-at (beg end)
  "Return the projection span intersecting BEG through END."
  (seq-find
   (lambda (span) (ekp-buffer--span-overlaps-p span beg end))
   ekp-buffer--spans))

(defun ekp-buffer--discard-span (span)
  "Remove SPAN's markers."
  (set-marker (ekp-buffer--span-beg span) nil)
  (set-marker (ekp-buffer--span-end span) nil))

(defun ekp-buffer--clear-projection (beg end)
  "Clear complete projected spans intersecting BEG through END."
  (let ((targets (cl-remove-if-not
                  (lambda (span)
                    (ekp-buffer--span-overlaps-p span beg end))
                  ekp-buffer--spans)))
    (when targets
      (let ((ekp-buffer--inhibit t))
        (with-silent-modifications
          (dolist (span targets)
            (let ((start (marker-position (ekp-buffer--span-beg span)))
                  (finish (marker-position (ekp-buffer--span-end span))))
              (when (and start finish)
                (ekp-buffer--remove-properties start finish)))
            (setq ekp-buffer--spans (delq span ekp-buffer--spans))
            (ekp-buffer--discard-span span)))))))

(defun ekp-buffer--clear-all ()
  "Remove every EKP projection from the widened buffer."
  (save-restriction
    (widen)
    (ekp-buffer--clear-projection (point-min) (point-max))))

(defun ekp-buffer--para-bounds (marker-pair)
  "Return hard paragraph bounds containing MARKER-PAIR."
  (let ((beg (if (markerp (car marker-pair))
                 (marker-position (car marker-pair))
               (car marker-pair)))
        (end (if (markerp (cdr marker-pair))
                 (marker-position (cdr marker-pair))
               (cdr marker-pair))))
    (save-excursion
      (goto-char (max (point-min) (min beg (point-max))))
      (setq beg (line-beginning-position))
      (goto-char (max (point-min) (min end (point-max))))
      (setq end (line-end-position))
      (cons beg end))))

(defun ekp-buffer--paragraph-ranges (beg end)
  "Return hard paragraph ranges inside BEG through END."
  (let (ranges)
    (save-excursion
      (goto-char beg)
      (while (< (point) end)
        (let ((start (point))
              (finish (if (search-forward "\n" end t)
                          (1- (point))
                        end)))
          (push (cons start finish) ranges)
          (if (< finish end)
              (goto-char (1+ finish))
            (goto-char end)))))
    (nreverse ranges)))

(defun ekp-buffer--annotate-inline-faces (text context)
  "Annotate inline face spans on TEXT using CONTEXT."
  (let ((faces (plist-get context :inline-faces))
        (policy (plist-get context :inline-code-policy))
        (pos 0)
        (length (length text))
        annotated)
    (when (and faces (not (eq policy 'normal)))
      (while (< pos length)
        (let* ((face (get-text-property pos 'face text))
               (next (or (next-single-property-change pos 'face text length)
                         length)))
          (when (ekp-buffer--face-member-p face faces)
            (unless annotated
              (setq annotated (copy-sequence text)))
            (put-text-property
             pos next 'ekp--face-break-policy policy annotated))
          (setq pos next))))
    (or annotated text)))

(defun ekp-buffer--planning-text (text context)
  "Return TEXT annotated with transient inline policy from CONTEXT."
  (ekp-buffer--annotate-inline-faces text context))

(defun ekp-buffer--layout-plan (text pixel context)
  "Return layout plan for TEXT at PIXEL under CONTEXT."
  (let ((planning-text (ekp-buffer--planning-text text context)))
    (ekp-buffer--with-policy-context context
      (let ((plan (ekp-layout-plan planning-text pixel)))
        (setf (ekp-layout-plan-string plan) text)
        plan))))

(defun ekp-buffer--layout-paragraph (beg end pixel)
  "Project one hard paragraph from BEG to END at PIXEL."
  (if (and ekp-buffer--automatic-pass
           (> (- end beg) ekp-auto-justify-paragraph-limit))
      (ekp-buffer--record-conflict
       beg end "paragraph exceeds the automatic paragraph limit")
    (let* ((paragraph (buffer-substring beg end))
           (context (ekp-buffer--policy-context pixel)))
      (unless (ekp-buffer--skip-paragraph-p paragraph context)
        (let ((plan (ekp-buffer--layout-plan paragraph pixel context)))
          (if (eq (ekp-layout-plan-state plan) 'natural)
              (ekp-buffer--record-conflict beg end "overlong-token-natural")
            (when (ekp-buffer--projectable-p plan beg beg end)
              (ekp-buffer--install-plan beg end pixel plan))))))))

(provide 'ekp-project)

;;; ekp-project.el ends here
