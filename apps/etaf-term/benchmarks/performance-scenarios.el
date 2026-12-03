;;; performance-scenarios.el --- Terminal streaming and repaint workloads -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Registers `etaf-term' dirty-row streaming and full-screen ANSI repaint
;; workloads with the workspace performance driver.  All operations use public
;; APIs exclusively.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-term)
(declare-function taf-benchmark-register "performance-driver" (id &rest properties))

(taf-benchmark-register
 "etaf-term.dirty-row.stream" :version 1 :modes '(batch gui) :budget-ms 16
 :impact 'local :isolation 'series
 :description "Single-row and 20%-dirty incremental terminal updates through retained row refs"
 :setup
 (lambda (_mode)
   (let* ((session (etaf-term-create :headless t :cols 100 :rows 30))
          (sink nil)
          (buffer (etaf-mount "*TAF etaf-term dirty-row*"
                              (etaf-term-view session t)
                              (list :viewport-width 960 :viewport-height 30
                                    :observer (lambda (report)
                                                (when sink (funcall sink report)))))))
     (etaf-term-feed session "\e[2J\e[1;1H")
     (list
      :buffer buffer
      :invoke
      (lambda (sample)
        (let ((r (1+ (% sample 20))))
          (etaf-term-feed
           session
           (format "\e[%d;1H\e[38;2;88;166;255m[%05d]\e[0m stream tick line %d ok\e[K"
                   r sample r))))
      :verify
      (lambda ()
        (with-current-buffer buffer
          (if (string-match-p "stream tick line" (buffer-string))
              t
            "Dirty-row update did not reach mounted terminal buffer")))
      :observe
      (lambda (observer)
        (setq sink observer)
        (lambda () (setq sink nil)))
      :cleanup
      (lambda ()
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (etaf-term-close-session session))))))

(taf-benchmark-register
 "etaf-term.fullscreen.tui" :version 1 :modes '(batch gui) :budget-ms 25
 :impact 'local :isolation 'series
 :description "Full-screen TrueColor Alt-Screen frame repaint (TUI workload)"
 :setup
 (lambda (_mode)
   (let* ((session (etaf-term-create :headless t :cols 100 :rows 30))
          (sink nil)
          (buffer (etaf-mount "*TAF etaf-term fullscreen*"
                              (etaf-term-view session t)
                              (list :viewport-width 960 :viewport-height 30
                                    :observer (lambda (report)
                                                (when sink (funcall sink report)))))))
     (etaf-term-feed session "\e[?1049h\e[2J")
     (list
      :buffer buffer
      :invoke
      (lambda (sample)
        (let ((payload
               (with-output-to-string
                 (princ "\e[?2026h\e[1;1H")
                 (dotimes (row 24)
                   (princ (format "\e[%d;1H\e[38;2;%d;180;240mROW %02d\e[0m sample=%04d cpu=%02d%% mem=%02d%%\e[K"
                                  (1+ row)
                                  (+ 60 (% (* (+ row sample) 9) 180))
                                  row sample (% (+ sample row) 99) (% (+ 30 row) 99))))
                 (princ "\e[?2026l"))))
          (etaf-term-feed session payload)))
      :verify
      (lambda ()
        (with-current-buffer buffer
          (if (and (plist-get (etaf-term-state session) :alt-screen)
                   (string-match-p "ROW 00" (buffer-string)))
              t
            "Full-screen Alt-Screen frame did not render")))
      :observe
      (lambda (observer)
        (setq sink observer)
        (lambda () (setq sink nil)))
      :cleanup
      (lambda ()
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (etaf-term-close-session session))))))

(provide 'performance-scenarios)
;;; performance-scenarios.el ends here
