;;; ekp-tests.el --- Public API acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Test supported package inputs, outputs, errors and lifecycle.
;; Internal implementation details are outside this contract.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'ekp)

(defvar ekp-inline-code-policy nil)

(defvar ekp-hyphenation nil)

(defvar ekp-token-break-policies nil)

(defvar ekp-number-unit-suffixes nil)

(defvar ekp-kinsoku-profile nil)

(defvar ekp-overlong-token-policy nil)

(ert-deftest ekp-test-hyphen-lang-fallback ()
  "Short language codes resolve to a dictionary."
  (should (ekp-hyphen-create "en"))
  (dolist (locale '("zz_XX" "zz-XX"))
    (should-error (ekp-hyphen-create locale)
                  :type 'ekp-hyphen-dictionary-not-found)))

(ert-deftest ekp-test-hyphen-alternative-languages-fail-closed ()
  "Replacement-pattern dictionaries must not degrade to plain Liang breaks.
The golden forms are libhyphen outputs; EKP cannot safely emit them until its
DP represents break-specific replacement widths."
  (dolist (case '(("hu_HU" "asszony" "asz=szony")
                  ("ca" "paral·lel" "pa=ral=lel")
                  ("sq_AL" "adhem" "e")))
    (let ((lang (nth 0 case))
          (word (nth 1 case))
          (golden (nth 2 case)))
      (condition-case err
          (progn
            (ekp-hyphen-create lang)
            (ert-fail (format "%s incorrectly accepted; golden %s -> %s"
                              lang word golden)))
        (ekp-hyphen-unsupported-pattern
         (should (equal (cadr err) lang))
         (should (> (nth 3 err) 0))))))
  ;; Esperanto also contains slash-prefixed patterns whose libhyphen
  ;; meaning is not representable as an ordinary Liang pattern.
  (should-error (ekp-hyphen-create "eo")
                :type 'ekp-hyphen-unsupported-pattern)
  (should-error (ekp-hyphen-create "hu-HU")
                :type 'ekp-hyphen-unsupported-pattern))

(defun ekp-test--line-glue-widths (line)
  "Pixel widths of synthesized glue spaces in LINE, in order."
  (let (ws)
    (dotimes (i (length line))
      (let ((d (get-text-property i 'display line)))
        (when (and (consp d) (eq (car d) 'space)
                   (get-text-property i 'ekp-glue line))
          (push (car (plist-get (cdr d) :width)) ws))))
    (nreverse ws)))

(ert-deftest ekp-test-alignment-ragged-right ()
  "Ragged-right: lines fit, interior spacing stays at ideal."
  (let ((ekp-alignment 'ragged-right)
        (text "aaa bbb ccc ddd eee fff ggg hhh iii jjj kkk lll"))
    (let ((lines (split-string (ekp-pixel-justify text 12) "\n")))
      (should (> (length lines) 1))
      (dolist (line lines)
        (should (<= (string-pixel-width line) 12))
        ;; all interior glues at ideal (1px word space in batch);
        ;; only the trailing filler may be wider
        (let ((interior (butlast (ekp-test--line-glue-widths line))))
          (dolist (w interior) (should (<= w 1))))))))

(ert-deftest ekp-test-alignment-ragged-left ()
  "Ragged-left: every line is pushed flush to the right edge."
  (let ((ekp-alignment 'ragged-left)
        (text "aaa bbb ccc ddd eee fff ggg hhh iii jjj kkk lll"))
    (dolist (line (split-string (ekp-pixel-justify text 12) "\n"))
      (should (= (string-pixel-width line) 12)))))

(ert-deftest ekp-test-alignment-center ()
  "Center: leftover splits evenly between the two edges."
  (let ((ekp-alignment 'center)
        (text "aaa bbb ccc ddd eee fff ggg hhh iii jjj kkk lll"))
    (dolist (line (split-string (ekp-pixel-justify text 12) "\n"))
      (should (= (string-pixel-width line) 12))
      (let* ((len (length line))
             (lead (if (and (> len 0)
                            (get-text-property 0 'ekp-glue line))
                       (or (car (ekp-test--line-glue-widths line)) 0)
                     0))
             (trail (if (and (> len 0)
                             (get-text-property (1- len) 'ekp-glue line))
                        (or (car (last (ekp-test--line-glue-widths line))) 0)
                      0)))
        (should (<= (abs (- lead trail)) 1))))))

(ert-deftest ekp-test-first-line-indent ()
  "First line carries an indent spacer; all lines fill the measure."
  (let ((ekp-first-line-indent 6)
        (text "缩进段落的内容足够长可以断成好几行来验证首行缩进的正确表现"))
    (let ((lines (split-string (ekp-pixel-justify text 30) "\n")))
      (should (> (length lines) 2))
      (should (get-text-property 0 'ekp-glue (car lines)))
      (should-not (get-text-property 0 'ekp-glue (cadr lines)))
      (dolist (l (butlast lines))
        (should (= (string-pixel-width l) 30))))))

(ert-deftest ekp-test-parshape ()
  "Per-line (INDENT . WIDTH) specs shape the paragraph."
  (let ((ekp-parshape '((0 . 20) (6 . 24) (0 . 30)))
        (text "参差形状段落内容也要足够长以便验证每一行宽度设置都生效呢"))
    (let ((lines (split-string (ekp-pixel-justify text 30) "\n")))
      (should (>= (length lines) 3))
      (should (= (string-pixel-width (nth 0 lines)) 20))
      (should (= (string-pixel-width (nth 1 lines)) 30))
      (dolist (l (butlast (cddr lines)))
        (should (= (string-pixel-width l) 30))))))

(ert-deftest ekp-test-protrusion-hangs-line-end-punct ()
  "Protrusion lets line-final fullwidth punctuation hang past the edge."
  (let ((ekp-protrusion t)
        ;; periodic 5-char sentences: at 20px exactly two per line, so
        ;; every interior break lands right after 。
        (text (mapconcat #'identity (make-list 6 "四字一句。") "")))
    (let* ((lines (split-string (ekp-pixel-justify text 20) "\n")))
      (should (> (length lines) 1))
      ;; at least one non-last line hangs its punctuation
      (should (seq-some (lambda (l) (> (string-pixel-width l) 20))
                        (butlast lines)))
      ;; and never beyond the configured ratio (0.5 × 2px in batch)
      (dolist (l (butlast lines))
        (should (<= (string-pixel-width l) 21))))))

(ert-deftest ekp-test-protrusion-off-is-flush ()
  "With protrusion off (default), no line exceeds the target width."
  (let ((text "第一句话结束。第二句话继续写下去,内容足够长才会断行成很多行。"))
    (dolist (l (butlast (split-string (ekp-pixel-justify text 20) "\n")))
      (should (<= (string-pixel-width l) 20)))))

(ert-deftest ekp-test-no-break-span-atomic ()
  "An ekp-no-break span never splits, stretches, or hyphenates."
  (let* ((code (propertize "foo bar baz" 'ekp-no-break t))
         (text (concat "prefix words before " code " and after more words")))
    (dolist (w '(40 80 120 200))
      (let ((out (ekp-pixel-justify text w)))
        ;; contiguous, with literal single spaces — on one line
        (should (string-match-p "foo bar baz" out))))))

(ert-deftest ekp-test-no-break-overlong-atom ()
  "An atom wider than the line becomes a single emergency line."
  (let ((atom (propertize "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbb"
                          'ekp-no-break t)))
    (let ((out (ekp-pixel-justify (concat "x " atom " y") 30)))
      (should (string-match-p "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbb" out)))))

(ert-deftest ekp-test-no-break-suppresses-hyphenation ()
  "No soft hyphen appears inside a no-break span."
  (let ((word "internationalization"))
    ;; sanity: unmarked long word does hyphenate at narrow width
    (should (string-match-p "-\n" (ekp-pixel-justify
                                   (concat "pad " word " pad") 15)))
    (should-not (string-match-p "-\n"
                                (ekp-pixel-justify
                                 (concat "pad "
                                         (propertize word 'ekp-no-break t)
                                         " pad")
                                 15)))))

(ert-deftest ekp-test-nbsp-and-word-joiner ()
  "NBSP and WORD JOINER keep their neighbors on the same line."
  (let ((nbsp (string #x00A0)) (wj (string #x2060)))
    (dolist (w '(20 30 44 60 90))
      (let ((out (ekp-pixel-justify
                  (concat "甲乙丙丁" nbsp "戊己庚辛写更多字") w)))
        (should (string-match-p (concat "丁" nbsp "戊") out)))
      (let ((out (ekp-pixel-justify
                  (concat "甲乙丙" wj "丁戊己庚辛写更多字") w)))
        (should (string-match-p (concat "丙" wj "丁") out))))))

(ert-deftest ekp-test-kinsoku-rendered-output ()
  "No rendered line starts with a closer or ends with an opener."
  (let ((text "他说:「今天天气很好。」然后就离开了这里,再也没有回来过。"))
    (dolist (w (number-sequence 30 200 7))
      (dolist (line (split-string (ekp-pixel-justify text w) "\n"))
        (should-not (string-match-p "\\`[。、,;:」』)》!?]" line))
        (should-not (string-match-p "[「『(《]\\'" line))))))

(ert-deftest ekp-test-ideographic-zero-not-kinsoku ()
  "U+3007 ideographic number zero and Suzhou numerals are not punctuation.
In \"二〇二六年\" and \"二零〇年\", `〇' may begin a line, receives normal
inter-CJK glue rather than punctuation attachment, and never protrudes."
  (ekp-clear-caches)
  (let* ((plan (ekp-layout-plan "二〇二六年" 4))
         (lines (ekp-layout-plan-lines plan))
         (line-texts (mapcar (lambda (line)
                               (substring "二〇二六年"
                                          (ekp-layout-line-source-start line)
                                          (ekp-layout-line-source-end line)))
                             (append lines nil))))
    (should (equal line-texts '("二〇" "二六" "年"))))
  ;; 〇 at exact line-start boundary (width 4 = 2 CJK chars): must allow break
  ;; before 〇 instead of pulling 零 onto line 2 like punctuation 。 would.
  (let* ((plan (ekp-layout-plan "二零〇年" 4))
         (lines (ekp-layout-plan-lines plan))
         (line-texts (mapcar (lambda (line)
                               (substring "二零〇年"
                                          (ekp-layout-line-source-start line)
                                          (ekp-layout-line-source-end line)))
                             (append lines nil))))
    (should (equal line-texts '("二零" "〇年"))))
  ;; Suzhou numeral U+3021 is also Nl (number), not punctuation.
  (let* ((plan (ekp-layout-plan "二零〡年" 4))
         (lines (ekp-layout-plan-lines plan))
         (line-texts (mapcar (lambda (line)
                               (substring "二零〡年"
                                          (ekp-layout-line-source-start line)
                                          (ekp-layout-line-source-end line)))
                             (append lines nil))))
    (should (equal line-texts '("二零" "〡年"))))
  ;; Protrusion must never hang 〇 past the measure.
  (let ((ekp-protrusion t))
    (dolist (line (split-string (ekp-pixel-justify "二〇二六年二〇二六年" 10) "\n"))
      (should (<= (string-pixel-width line) 10)))))

(ert-deftest ekp-test-emoji-grapheme-clusters-atomic ()
  "Emoji skin-tone and ZWJ sequences stay atomic and never split mid-cluster."
  (ekp-clear-caches)
  (let* ((thumbs (string #x1F44D #x1F3FD))
         (family (string #x1F468 #x200D #x1F469 #x200D #x1F467))
         (cjk-thumbs (concat "甲乙" thumbs "丙丁" thumbs "戊己"))
         (mix-thumbs (concat "hello " thumbs " world " thumbs " end"))
         (cjk-family (concat "甲乙" family "丙丁" family "戊己"))
         (mix-family (concat "hello " family " world " family " end")))
    (dolist (w '(6 8 10 12 16 20))
      (dolist (text (list cjk-thumbs mix-thumbs))
        (let* ((plan (ekp-layout-plan text w))
               (parts (mapcar (lambda (line)
                                (substring text
                                           (ekp-layout-line-source-start line)
                                           (ekp-layout-line-source-end line)))
                              (append (ekp-layout-plan-lines plan) nil))))
          (should (= 2 (cl-loop for p in parts
                                sum (let ((pos 0) (cnt 0))
                                      (while (setq pos (string-search thumbs p pos))
                                        (setq cnt (1+ cnt)
                                              pos (+ pos (length thumbs))))
                                      cnt))))))
      (dolist (text (list cjk-family mix-family))
        (let* ((plan (ekp-layout-plan text w))
               (parts (mapcar (lambda (line)
                                (substring text
                                           (ekp-layout-line-source-start line)
                                           (ekp-layout-line-source-end line)))
                              (append (ekp-layout-plan-lines plan) nil))))
          (should (= 2 (cl-loop for p in parts
                                sum (let ((pos 0) (cnt 0))
                                      (while (setq pos (string-search family p pos))
                                        (setq cnt (1+ cnt)
                                              pos (+ pos (length family))))
                                      cnt)))))))))

(ert-deftest ekp-test-box-width-cache-isolates-display-context ()
  "Display-context changes never reuse stale cached box pixel widths."
  (ekp-clear-caches)
  (let ((plan-default (ekp-layout-plan "a b" 4)))
    (should (= 1 (length (ekp-layout-plan-lines plan-default)))))
  ;; Without calling `ekp-clear-caches', a display table widening `a' to 5 cells
  ;; must invalidate the box-width cache key and wrap `"a b"' across 2 lines.
  (with-temp-buffer
    (let ((dt (make-display-table)))
      (aset dt ?a [?x ?x ?x ?x ?x])
      (setq-local buffer-display-table dt)
      (let ((plan-wide (ekp-layout-plan "a b" 4)))
        (should (= 2 (length (ekp-layout-plan-lines plan-wide))))))))

;;;; Configurable break policy contracts

(ert-deftest ekp-test-break-policy-public-defaults ()
  "The selected policy variables expose the approved public defaults."
  (should (eq ekp-inline-code-policy 'no-hyphen))
  (should (eq ekp-hyphenation 'auto))
  (should (eq ekp-kinsoku-profile 'common))
  (should (eq ekp-overlong-token-policy 'emergency))
  (should (equal ekp-token-break-policies
                 '((url . no-hyphen)
                   (path . no-hyphen)
                   (identifier . no-hyphen)
                   (number-unit . no-break))))
  (dolist (unit '("px" "MB" "°C" "μm"))
    (should (member unit ekp-number-unit-suffixes))))

;;;; Cache correctness (M3 wave)

(ert-deftest ekp-test-dp-cache-looseness-isolation ()
  "Results cached at one looseness must not serve another.
Regression: after justifying at looseness 0, changing `ekp-looseness'
returned the stale looseness-0 layout for the same (string, width)."
  (ekp-clear-caches)
  (let* ((s "aaa bbb ccc ddd eee fff ggg hhh iii jjj")
         (r0 (ekp-pixel-justify s 12))
         (rm1 (let ((ekp-looseness -1)) (ekp-pixel-justify s 12))))
    (ekp-clear-caches)
    (let ((fm1 (let ((ekp-looseness -1)) (ekp-pixel-justify s 12)))
          (f0 (ekp-pixel-justify s 12)))
      (should (equal-including-properties rm1 fm1))
      (should (equal-including-properties r0 f0))
      ;; and the two targets genuinely differ on this input
      (should-not (equal r0 rm1)))))

(ert-deftest ekp-test-style-change-invalidates-fast-path ()
  "Changing a style variable must invalidate the same-string fast path.
Regression: with the same string object, (setq ekp-alignment ...)
kept returning the paragraph resolved under the previous style."
  (ekp-clear-caches)
  (let* ((s "style watcher 检查内容足够长断行几次的样子啊")
         (out-j (ekp-pixel-justify s 30))
         (out-c (let ((ekp-alignment 'center)) (ekp-pixel-justify s 30))))
    (ekp-clear-caches)
    (should (equal-including-properties
             out-c
             (let ((ekp-alignment 'center)) (ekp-pixel-justify s 30))))
    (ekp-clear-caches)
    (should (equal-including-properties out-j (ekp-pixel-justify s 30)))))

(ert-deftest ekp-test-layout-plan-readers-expose-lines-and-gaps ()
  "Public readers expose a plan's source, lines, breaks and glue targets."
  (ekp-clear-caches)
  (let* ((text "aaaa bbbb cccc dddd eeee ffff gggg")
         (plan (ekp-layout-plan text 30)))
    (should (eq (ekp-layout-plan-state plan) 'planned))
    (should (equal (ekp-layout-plan-string plan) text))
    (let ((lines (ekp-layout-plan-lines plan)))
      (should (> (length lines) 1))
      (let* ((line (aref lines 0))
             (start (ekp-layout-line-source-start line))
             (end (ekp-layout-line-source-end line)))
        (should (= 0 (ekp-layout-line-index line)))
        (should (integerp start))
        (should (integerp end))
        (should (<= start end))
        (should (string-match-p "\\`[a-z ]+\\'" (substring text start end)))
        (should (integerp (ekp-layout-line-leading-pixel line)))
        (should (integerp (ekp-layout-line-trailing-pixel line)))
        (should (memq (ekp-layout-line-hyphen-p line) '(nil t)))
        (let* ((gaps (ekp-layout-line-gaps line))
               (gap (and (> (length gaps) 0) (aref gaps 0))))
          (when gap
            (should (integerp (ekp-layout-gap-source-start gap)))
            (should (integerp (ekp-layout-gap-source-end gap)))
            (should (<= (ekp-layout-gap-source-start gap)
                        (ekp-layout-gap-source-end gap)))
            (should (numberp (ekp-layout-gap-natural-pixel gap)))
            (should (numberp (ekp-layout-gap-target-pixel gap))))))))
  ;; An overlong single token under the natural policy carries no lines.
  (let ((ekp-overlong-token-policy 'natural))
    (let ((natural (ekp-layout-plan (make-string 40 ?x) 10)))
      (should (eq (ekp-layout-plan-state natural) 'natural))
      (should (= 0 (length (ekp-layout-plan-lines natural))))))
  ;; Foreign values are rejected by the record readers.
  (should-error (ekp-layout-plan-lines 5) :type 'wrong-type-argument)
  (should-error (ekp-layout-gap-target-pixel 5) :type 'wrong-type-argument))

(ert-deftest ekp-test-text-metrics-public-primitives ()
  "Public `ekp-text-metrics-*' primitives cover CJK/kinsoku, clusters, measurement, and watching."
  (should (ekp-text-metrics-cjk-char-p ?汉))
  (should-not (ekp-text-metrics-cjk-char-p ?A))
  (should (ekp-text-metrics-cjk-fullwidth-punct-p ?。))
  (should-not (ekp-text-metrics-cjk-fullwidth-punct-p ?〇))
  (should (ekp-text-metrics-kinsoku-no-start-p ?。))
  (should (ekp-text-metrics-kinsoku-no-end-p ?（))
  (should (ekp-text-metrics-extension-char-p #x0301))
  (should (ekp-text-metrics-regional-indicator-p #x1F1E6))
  (should (ekp-text-metrics-zero-width-attaching-p #x200D))
  (should-not (ekp-text-metrics-zero-width-attaching-p #x200B))
  (let ((emoji (string #x1F44D #x1F3FD ?A)))
    (should (= (ekp-text-metrics-cluster-end emoji 0 (length emoji)) 2)))
  (should (memq 'face-remapping-alist (ekp-text-metrics-buffer-locals)))
  (should (= (ekp-text-metrics-string-pixel-width "") 0))
  (should (> (ekp-text-metrics-string-pixel-width "abc") 0))
  (let ((sz (ekp-text-metrics-string-pixel-size "abc")))
    (should (consp sz))
    (should (> (car sz) 0))
    (should (> (cdr sz) 0)))
  (should (integerp (ekp-text-metrics-window-usable-width (selected-window))))
  (let ((key 'ekp-test-watcher))
    (unwind-protect
        (progn
          (should (eq (ekp-text-metrics-watch-display key #'ignore 0.05) key))
          (should (ekp-text-metrics-unwatch-display key))
          (should-not (ekp-text-metrics-unwatch-display key)))
      (ekp-text-metrics-unwatch-display key))))

(ert-deftest ekp-test-hyphen-non-utf8-and-nextlevel-dictionaries ()
  "Non-UTF-8 charsets, NEXTLEVEL, and NOHYPHEN dictionaries hyphenate cleanly."
  (dolist (case '(("el_GR" "παράδειγμα" 6)
                  ("sr" "програм" 4)
                  ("pl_PL" "programowanie" 6)
                  ("lt" "programavimas" 6)
                  ("et_EE" "programmeerimine" 8)
                  ("fr" "internationalisation" 10)
                  ("ru_RU" "программирование" 8)
                  ("de_DE" "Dampfschifffahrt" 8)
                  ("de_DE" "Verantwortung" 6)))
    (let ((ekp-latin-lang (nth 0 case))
          (word (nth 1 case))
          (width (nth 2 case)))
      (ekp-clear-caches)
      (let ((out (ekp-pixel-justify (concat "x " word " y") width)))
        (should (string-match-p "-\n" (substring-no-properties out))))))
  ;; German NOHYPHEN suppresses soft hyphens adjacent to explicit '-'.
  (let ((ekp-latin-lang "de_DE"))
    (ekp-clear-caches)
    (let ((out (substring-no-properties
                (ekp-pixel-justify "x E-Mail y" 4))))
      (should-not (string-match-p "--" out)))))

(ert-deftest ekp-test-hyphen-punctuation-boundary-regex ()
  "Closing braces and brackets do not corrupt word hyphenation boundaries."
  (let ((ekp-latin-lang "en_US"))
    (ekp-clear-caches)
    (should (string-match-p
             "ta-\nble}"
             (substring-no-properties (ekp-pixel-justify "xx table} yy" 6))))
    (should (string-match-p
             "ta-\nble]"
             (substring-no-properties (ekp-pixel-justify "xx table] yy" 6))))
    (should (string-match-p
             "tion}"
             (substring-no-properties
              (ekp-pixel-justify "x internationalization} y" 12))))))

(ert-deftest ekp-test-dp-premature-hyphen-break-not-dropped ()
  "Wide hyphen overflow at syllable k must not drop unbroken fit at k+1."
  (with-temp-buffer
    (let ((dt (make-display-table))
          (ekp-latin-lang "en_US")
          (ekp-use-c-module nil))
      (aset dt ?- [?- ?- ?- ?-])
      (setq-local buffer-display-table dt)
      ;; 1D Elisp DP: "ta----" (6) > 5, but "table" (5) <= 5 fits on 1 line.
      (ekp-clear-caches)
      (let ((plan-1d (ekp-layout-plan "table" 5)))
        (should (= 1 (length (ekp-layout-plan-lines plan-1d)))))
      ;; 2D looseness/parshape DP also preserves the unbroken 1-line fit.
      (let ((ekp-parshape '((0 . 5))))
        (ekp-clear-caches)
        (let ((plan-2d (ekp-layout-plan "table" 5)))
          (should (= 1 (length (ekp-layout-plan-lines plan-2d)))))))))

(ert-deftest ekp-test-single-box-last-line-scoring ()
  "A single-box last line uses last-line scoring instead of forced crush."
  (let ((ekp-use-c-module nil)
        (ekp-hyphenation 'off))
    (ekp-clear-caches)
    (let* ((text "aaa bbb ccc ddd eee fff ggg hhh iii jjj")
           (plan (ekp-layout-plan text 12))
           (lines (ekp-layout-plan-lines plan)))
      ;; 4 lines (3+3+3+1) instead of crushing 4 words to 0px spaces.
      (should (= 4 (length lines)))
      (let ((last (aref lines 3)))
        (should (equal (substring text
                                  (ekp-layout-line-source-start last)
                                  (ekp-layout-line-source-end last))
                       "jjj"))))))

(ert-deftest ekp-test-double-spaces-and-zwsp-preserved ()
  "Multi-space runs keep all spaces and ZWSP/LRM/RLM stay zero-width."
  (ekp-clear-caches)
  ;; Double space between Latin words keeps both spaces (no 0px collapse).
  (let* ((s "foo  bar baz")
         (plan (ekp-layout-plan s 20))
         (line (aref (ekp-layout-plan-lines plan) 0)))
    (should (= 1 (length (ekp-layout-plan-lines plan))))
    (should (equal (substring s
                              (ekp-layout-line-source-start line)
                              (ekp-layout-line-source-end line))
                   s))
    (should-not (seq-some (lambda (g) (= 0 (ekp-layout-gap-target-pixel g)))
                          (append (ekp-layout-line-gaps line) nil)))
    (let ((out (ekp-pixel-justify s 20)))
      (should (string-search "foo  bar" (substring-no-properties out)))))
  ;; ZWSP, LRM, and RLM never turn into visible stretched Latin word spaces.
  (dolist (ch '(#x200B #x200E #x200F))
    (let* ((s (concat "foo" (string ch) "bar baz qux"))
           (plan (ekp-layout-plan s 20))
           (line (aref (ekp-layout-plan-lines plan) 0)))
      (should (= 1 (length (ekp-layout-plan-lines plan))))
      ;; Only the real ASCII spaces ("bar baz", "baz qux") produce gaps.
      (dolist (gap (append (ekp-layout-line-gaps line) nil))
        (let ((span (substring s
                               (ekp-layout-gap-source-start gap)
                               (ekp-layout-gap-source-end gap))))
          (should-not (string-search (string ch) span))))))
  ;; ZWSP remains a zero-width break opportunity on narrow measures.
  (let* ((s (concat "aaaa" (string #x200B) "bbbb"))
         (plan (ekp-layout-plan s 5)))
    (should (= 2 (length (ekp-layout-plan-lines plan))))))

(ert-deftest ekp-test-param-set-validation ()
  "ekp-param-set rejects negative, non-integer, or shrink > ideal values."
  (unwind-protect
      (progn
        (should-error (ekp-param-set -1 1 0 1 1 0 0 1 0) :type 'user-error)
        (should-error (ekp-param-set 2 1 3 1 1 0 0 1 0) :type 'user-error)
        (should-error (ekp-param-set 2 1 1 1 1 2 0 1 0) :type 'user-error)
        (should-error (ekp-param-set 2 1 1 1 1 0 0 1 1) :type 'user-error)
        (should-error (ekp-param-set 1.5 1 0 1 1 0 0 1 0) :type 'user-error)
        (ekp-param-set 2 2 1 1 1 0 0 2 0)
        (should (stringp (ekp-pixel-justify "aaa bbb ccc ddd" 12))))
    (ekp-param-reset)))

(ert-deftest ekp-test-text-metrics-tags-combining-and-zwj-space ()
  "Extension predicate covers tags and Mn/Mc; ZWJ never swallows whitespace."
  ;; Unicode Tag characters (subdivision flags) and Mn/Mc combining marks.
  (should (ekp-text-metrics-extension-char-p #xE0067))
  (should (ekp-text-metrics-extension-char-p #xE007F))
  (should (ekp-text-metrics-extension-char-p #x093E))
  (should (ekp-text-metrics-extension-char-p #x094D))
  (should (ekp-text-metrics-extension-char-p #x0E31))
  (should (ekp-text-metrics-extension-char-p #x064E))
  ;; Subdivision flag (England: black flag + tag sequence + cancel tag).
  (let ((flag (string #x1F3F4 #xE0067 #xE0062 #xE0065 #xE006E #xE0067 #xE007F ?x)))
    (should (= 7 (ekp-text-metrics-cluster-end flag 0 (length flag)))))
  ;; Stray ZWJ before space or newline must not swallow whitespace.
  (let ((s1 (string #x1F468 #x200D ?\s ?a))
        (s2 (string #x1F468 #x200D ?\n ?a)))
    (should (= 2 (ekp-text-metrics-cluster-end s1 0 (length s1))))
    (should (= 2 (ekp-text-metrics-cluster-end s2 0 (length s2))))))

(provide 'ekp-tests)
;;; ekp-tests.el ends here
