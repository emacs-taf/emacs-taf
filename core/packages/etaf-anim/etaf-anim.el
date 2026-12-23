;;; etaf-anim.el --- Time-driven reactive animations for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27"))
;; Keywords: ui, tools, convenience
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Shared-clock reactive transitions, damped springs, frame sequences,
;; tick subscriptions and declarative timelines built over ETAF refs.
;;
;; Public API
;;
;; Load this package with (require 'etaf-anim) after adding the repository
;; root to load-path.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.
;;
;; Function: etaf-transition (source &key (duration 0.2) (easing 'ease-out) (delay 0) name on-complete)
;;;###autoload (autoload 'etaf-transition "etaf-anim" nil nil)
;; Return a ref that follows reactive SOURCE over DURATION seconds.
;; SOURCE is a ref, computed or zero-argument function as in `etaf-watch'; the
;; returned ref starts at SOURCE's current value.  Every later SOURCE change
;; restarts the interpolation from the value currently shown, so interruption
;; never jumps.  DURATION of zero with zero DELAY applies the target at once.
;; DELAY waits that many seconds on the shared clock before interpolating.
;; EASING is a name from `etaf-animation-easings' or a function.  ON-COMPLETE
;; runs after a run reaches SOURCE.  Read the returned ref with `etaf-value'
;; wherever the display follows it.  Created during Component setup or
;; `:bindings', the animation belongs to its Scope and stops on disposal;
;; otherwise call `etaf-animation-stop'.  NAME labels diagnostics, and invalid
;; inputs signal `etaf-animation-error'.
;;
;; Function: etaf-spring (source &key stiffness damping mass (precision 0.01) preset name on-complete)
;;;###autoload (autoload 'etaf-spring "etaf-anim" nil nil)
;; Return a ref that follows reactive SOURCE with damped spring physics.
;; Unlike `etaf-transition', changing SOURCE mid-flight preserves the current
;; velocity so rapid retargeting carries natural momentum.  PRESET names a
;; bundle in `etaf-animation-spring-presets'; explicit STIFFNESS, DAMPING or
;; MASS override the preset (or defaults 180, 22, 1).  PRECISION is the
;; positive settling threshold.  Supports numbers, color strings and equal-shape
;; lists or vectors containing them.  Scope ownership, ON-COMPLETE and
;; `etaf-animation-error' validation follow `etaf-transition'.
;;
;; Function: etaf-animation-frames (frames &key (interval 0.1) (loop t) name on-complete)
;;;###autoload (autoload 'etaf-animation-frames "etaf-anim" nil nil)
;; Return a ref cycling through FRAMES every INTERVAL seconds.
;; FRAMES is a nonempty list or vector shown in order; LOOP nil stops on the
;; last frame and runs ON-COMPLETE.  Read the returned ref with `etaf-value'
;; wherever the display follows it.  Scope ownership and `etaf-animation-error'
;; validation follow `etaf-transition'.
;;
;; Function: etaf-animation-tick (callback &key (interval 0) name)
;;;###autoload (autoload 'etaf-animation-tick "etaf-anim" nil nil)
;; Subscribe CALLBACK (DT ELAPSED) to the shared clock and return an elapsed
;; ref.  INTERVAL is a nonnegative minimum spacing in animation seconds between
;; invocations; zero runs on every tick.  The returned ref holds elapsed
;; animation seconds and accepts `etaf-animation-stop', `etaf-animation-finish'
;; and `etaf-animation-active-p'.  Scope ownership follows `etaf-transition'.
;;
;; Function: etaf-animation-timeline (steps &key loop name on-complete)
;;;###autoload (autoload 'etaf-animation-timeline "etaf-anim" nil nil)
;; Run declarative STEPS on the shared clock and return its step-index ref.
;; STEPS is a nonempty list of step plists: `(:delay SECONDS)', `(:call FN)',
;; `(:run FN :duration SECONDS [:easing EASING])' and `(:parallel STEP-LIST)'.
;; LOOP non-nil repeats from the first step; otherwise ON-COMPLETE runs after
;; the final step.  `etaf-animation-finish' completes remaining steps in order
;; and runs ON-COMPLETE; when `etaf-animation-enabled' is nil, a non-looping
;; timeline resolves its steps immediately.  Scope ownership follows
;; `etaf-transition'.
;;
;; Function: etaf-animation-stop (source)
;;;###autoload (autoload 'etaf-animation-stop "etaf-anim" nil nil)
;; Stop animating SOURCE, a ref returned by `etaf-transition', `etaf-spring',
;; `etaf-animation-frames', `etaf-animation-tick' or `etaf-animation-timeline', and keep
;; its value where it is.  Later writes to a transition or spring target no
;; longer animate it.  A non-animated SOURCE signals `etaf-animation-error'.
;;
;; Function: etaf-animation-finish (source)
;;;###autoload (autoload 'etaf-animation-finish "etaf-anim" nil nil)
;; Stop animating SOURCE by applying its final value now.
;; A transition or spring applies its current target and runs its completion
;; callback when running; a running timeline finishes its remaining steps in
;; order and runs its completion callback; a frame sequence or tick keeps its
;; current value.
;;
;; Function: etaf-animation-active-p (source)
;;;###autoload (autoload 'etaf-animation-active-p "etaf-anim" nil nil)
;; Return non-nil while SOURCE's animation is subscribed to the shared clock.
;; A resting transition or spring and an unknown source return nil.
;;
;; Function: etaf-animation-interpolate (from to progress)
;;;###autoload (autoload 'etaf-animation-interpolate "etaf-anim" nil nil)
;; Return the value at PROGRESS (0 to 1) between FROM and TO.
;; PROGRESS 1 returns TO unchanged.  Numbers convert arithmetically, color
;; strings blend in `etaf-animation-color-space', and equal-length lists or
;; vectors convert element-wise while equal non-numbers stand still, so Ebox
;; length values such as `(lh 2)' interpolate in place.  Entries in
;; `etaf-animation-interpolators' run first.
;;
;; Function: etaf-animation-quantize (value step)
;;;###autoload (autoload 'etaf-animation-quantize "etaf-anim" nil nil)
;; Snap numeric elements of VALUE to multiples of positive STEP.
;; Lists and vectors quantize element-wise while non-numbers stay unchanged,
;; preventing fine-grained face or image cache churn.  Non-positive STEP
;; signals `etaf-animation-error'.
;;
;; Variable: etaf-animation-enabled
;; Whether animations interpolate over time.  When nil, new transitions and
;; springs apply their target immediately, running transitions and springs snap
;; to their target, non-looping timelines finish immediately, and frame
;; sequences or ticks hold their current value.  Setting it back to t does not
;; restart stopped runs.
;;
;; Variable: etaf-animation-frame-rate
;; Display clock rate in frames per second for running animations.
;; A positive upper bound; one clock serves every running animation.  Changing it
;; applies to the running clock.
;;
;; Each publication yields a full period before the next sample.  Keyboard input
;; does not suppress sampling; elapsed time advances without catch-up frames.
;; Lisp and redisplay still share Emacs's main thread, so expensive scenes must
;; use a lower rate and bounded per-frame work.
;;
;; Variable: etaf-animation-paused
;; While non-nil the shared clock stops advancing: running animations hold
;; their displayed value and keep their progress, and clearing it resumes
;; exactly where they stopped.  Unlike `etaf-animation-enabled', pausing does
;; not resolve or stop a run.
;;
;; Variable: etaf-animation-speed
;; Animation speed multiplier, a positive number.  2 advances every animation
;; twice as fast and 0.5 half as fast; a change applies from the next tick
;; without moving a run's progress.
;;
;; Variable: etaf-animation-color-space
;; Color space used by `etaf-animation-interpolate': `rgb' (default) or `oklab'.
;;
;; Variable: etaf-animation-pause-hidden
;; When non-nil, animations owned by a mounted Runtime hold their progress
;; while that Runtime's buffer has no visible window, resuming seamlessly once
;; shown again.  Default nil.
;;
;; Variable: etaf-animation-spring-presets
;; Alist of (NAME . PLIST) spring presets (`snappy', `gentle', `bouncy',
;; `stiff') supplying `:stiffness', `:damping' and `:mass' for `etaf-spring'.
;;
;; Variable: etaf-animation-easings
;; Alist of (NAME . FUNCTION) easing curves mapping progress 0..1 to eased
;; progress.  `etaf-transition' accepts a name from this alist or a function.
;;
;; Variable: etaf-animation-interpolators
;; Ordered ((PREDICATE . FUNCTION) ...) consulted before built-in conversion.
;; PREDICATE takes FROM and TO; FUNCTION takes FROM, TO and PROGRESS.
;;
;; Error: etaf-animation-error
;; Invalid ETAF animation operation
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-animation-example-open ()
;;;###autoload (autoload 'etaf-animation-example-open "etaf-anim" nil t)
;; Mount the twenty-panel animation theatre and return its buffer; display it
;; when called interactively.  Includes pause, speed, frame-rate, theme and
;; native editing controls.  Cards reflow from four columns to one, controls
;; wrap, and content scrolls vertically.  Use at least 28 columns by 12 lines;
;; smaller windows clip the minimum canvas.  Only one theatre
;; owns the shared clock controls; unmount restores the previous clock settings.
;;
;;; Code:

;;;###autoload
(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-anim")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-anim.el" dir))
                                (file-exists-p (expand-file-name "etaf-anim.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(defconst etaf-anim--root
  (or (catch 'found
        (dolist (file (list (and load-file-name
                                 (not (string-suffix-p ".eln" load-file-name))
                                 load-file-name)
                            (locate-library "etaf-anim")
                            buffer-file-name))
          (when (stringp file)
            (let ((dir (file-name-directory file)))
              (when (and dir
                         (or (file-exists-p (expand-file-name "etaf-anim.el" dir))
                             (file-exists-p (expand-file-name "etaf-anim.elc" dir))))
                (throw 'found dir))))))
      default-directory)
  "Directory of the `etaf-anim' package entry.")

(require 'etaf)
(require 'etaf-animation)

(defun etaf-anim--load-example (rel-path sym)
  "Load example REL-PATH under `etaf-anim--root' and verify SYM is redefined."
  (let ((before (symbol-function sym)))
    (load (expand-file-name rel-path etaf-anim--root) nil t)
    (when (eq (symbol-function sym) before)
      (error "%s did not redefine %s" rel-path sym))))

(defun etaf-animation-example-open ()
  "Mount the animation theatre and return its buffer."
  (interactive)
  (etaf-anim--load-example "examples/etaf-animation-example" #'etaf-animation-example-open)
  (if (called-interactively-p 'interactive)
      (call-interactively #'etaf-animation-example-open)
    (etaf-animation-example-open)))

(provide 'etaf-anim)
;;; etaf-anim.el ends here
