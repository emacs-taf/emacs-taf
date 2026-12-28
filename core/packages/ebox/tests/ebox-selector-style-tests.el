;;; ebox-selector-style-tests.el --- Ebox selector and cascade tests -*- lexical-binding: t; -*-

(require 'ebox-test-support)

(ert-deftest ebox-selector-query-finds-type-id-class-attribute-and-state ()
  (ebox-test-with-mounted (buffer root
                           '(column
                             (box :id "primary" :class "action hot"
                                  :attributes ((role . "button"))
                                  :states (selected)
                                  "Go")
                             (box :id "secondary" :class "action" "Stop")))
    (should (equal (ebox-selector-query root "box")
                   (list (car (ebox-selector-query root "#primary"))
                         (car (ebox-selector-query root "#secondary")))))
    (should (= (length (ebox-selector-query root ".action")) 2))
    (should (= (length (ebox-selector-query root ".hot:selected")) 1))
    (should (= (length (ebox-selector-query-buffer buffer "[role=button]")) 1))
    (should (equal (ebox-selector-query root "[id=\"primary\"] ")
                   (ebox-selector-query root "#primary")))
    (should (ebox-selector-match-node-p (car (ebox-selector-query root "#primary"))
                                        "#primary.hot:selected"))))

(ert-deftest ebox-node-set-states-updates-selector-matches-and-styles ()
  (ebox-test-with-mounted (buffer root
                           '(column :ecss (("#tab:selected" :color "#ff0000"))
                                    (box :id "tab" "Tab")))
    (let ((tab (car (ebox-selector-query root "#tab"))))
      (should-not (ebox-selector-query root "#tab:selected"))
      (ebox-node-set-states tab '(selected))
      (should (equal (ebox-selector-query root "#tab:selected") (list tab)))
      (should (equal (get-text-property (point-min) 'face)
                     '(:foreground "#ff0000")))
      (ebox-node-set-states tab nil)
      (should-not (ebox-selector-query root "#tab:selected"))
      (should-error (ebox-node-set-states tab '(active)) :type 'ebox-error)
      (should-error (ebox-node-set-states tab '(focus)) :type 'ebox-error)
      (should-error (ebox-node-set-states tab '(disabled)) :type 'ebox-error))))

(ert-deftest ebox-inline-ecss-cascades-to-descendants ()
  (let* ((root (ebox-build
                '(column :ecss ((".accent" :color "#ff0000")
                                ("#plain" :color "#0000ff"))
                         (box :class "accent" "A")
                         (box :id "plain" "B"))))
         (rendered (ebox-render root)))
    (should (equal (substring-no-properties rendered) "A 
B "))
    (should (equal (get-text-property 0 'face rendered) '(:foreground "#ff0000")))
    (should (equal (get-text-property 3 'face rendered) '(:foreground "#0000ff")))))

(ert-deftest ebox-style-scope-membership-controls-rule-visibility ()
  (let* ((scope (ebox-style-scope-create '((".accent" :color "#ff0000"))))
         (root (ebox-build
                (list 'column :ecss-scope-roots (list scope)
                      (list 'box :class "accent" :ecss-scopes (list scope) "A")
                      '(box :class "accent" "B"))))
         (rendered (ebox-render root)))
    (should (equal (get-text-property 0 'face rendered) '(:foreground "#ff0000")))
    (should-not (get-text-property 3 'face rendered))))

(ert-deftest ebox-style-scope-with-rules-preserves-membership-identity ()
  (let* ((old (ebox-style-scope-create '((".accent" :color "#ff0000"))))
         (new (ebox-style-scope-with-rules old '((".accent" :color "#0000ff"))))
         (form (list 'column :ecss-scope-roots (list new)
                     (list 'box :class "accent" :ecss-scopes (list old) "A")))
         (rendered (ebox-render (ebox-build form))))
    (should (equal (get-text-property 0 'face rendered) '(:foreground "#0000ff")))))

(ert-deftest ebox-style-scope-create-rejects-invalid-rules-and-origins ()
  (should-error (ebox-style-scope-create '(("[" :color "#ff0000"))))
  (should-error (ebox-style-scope-create '(("&" :unknown t))))
  (should-error (ebox-style-scope-create nil :origin 'invalid)))

(ert-deftest ebox-inheritance-and-local-overrides-affect-faces ()
  (let* ((rendered (ebox-render
                    '(column :color "#111111"
                             (box "Inherited")
                             (box :color "#222222" "Local")))))
    (should (equal (get-text-property 0 'face rendered) '(:foreground "#111111")))
    (should (equal (get-text-property 11 'face rendered) '(:foreground "#222222")))))

(ert-deftest ebox-disabled-property-derives-disabled-selector-state ()
  (ebox-test-with-mounted (buffer root
                           '(column
                             (box :id "enabled" :tab-index 0 "Enabled")
                             (box :id "disabled" :tab-index 0 :disabled t "Disabled")))
    (should (= (length (ebox-selector-query root ":disabled")) 1))
    (should (equal (ebox-selector-query root "#disabled:disabled")
                   (ebox-selector-query-buffer buffer "#disabled:disabled")))
    (should-not (ebox-selector-query root "#enabled:disabled"))))

(ert-deftest ebox-physical-and-logical-edge-precedence-follows-cascade ()
  "Higher-specificity physical/logical edge declarations override lower ones, including zero."
  (let* ((rendered1
          (substring-no-properties
           (ebox-render
            '(column :ecss ((".padded" :padding ((lh 0) (ch 4))))
                     (box :id "a" :class "padded" :padding-left (ch 1) "X")))))
         (rendered2
          (substring-no-properties
           (ebox-render
            '(column :ecss ((".left" :padding-left (ch 4)))
                     (box :id "b" :class "left" :padding ((lh 0) (ch 0)) "Y"))))))
    (should (string-prefix-p " X" rendered1))
    (should-not (string-prefix-p "    X" rendered1))
    (should (string-prefix-p "Y" rendered2))))

(ert-deftest ebox-explicit-inherit-remains-local-to-its-mount ()
  "An explicit `inherit' rule in one mount does not poison other mounts."
  (let* ((inh-val (ecss-wide-value 'inherit))
         (with-inherit
          (ebox-render
           `(column :ecss ((".inh" :background-color ,inh-val))
                    :background-color "#112233"
                    (box :class "inh" "A"))))
         (plain
          (ebox-render
           '(column :color "#222222"
                    (box "B")
                    (box "C")))))
    (should (equal (plist-get (get-text-property 0 'face with-inherit) :background)
                   "#112233"))
    (should (equal (get-text-property 0 'face plain) '(:foreground "#222222")))))

(ert-deftest ebox-structural-and-sibling-selectors-track-mutations ()
  "Structural pseudo-classes and sibling combinators work across DOM mutations."
  (ebox-test-with-mounted
      (buffer root
       '(column :id "list"
                :ecss ((".item:first-child" :color "#111111")
                       (".item:last-child" :color "#222222")
                       (".item:nth-child(2n+1)" :background-color "#333333")
                       ("#a + .item" :color "#444444")
                       ("#a ~ .item" :background-color "#555555"))
                (box :id "a" :class "item" "A")
                (box :id "b" :class "item" "B")
                (box :id "c" :class "item" "C")
                (box :id "d" :class "item")))
    (cl-flet ((node (id) (car (ebox-selector-query root (concat "#" id))))
              (ids (sel) (mapcar #'ebox-node-id (ebox-selector-query root sel))))
      (should (equal (ids ".item:first-child") '("a")))
      (should (equal (ids ".item:last-child") '("d")))
      (should (equal (ids ".item:nth-child(2n+1)") '("a" "c")))
      (should (equal (ids ".item:nth-child(even)") '("b" "d")))
      (should (equal (ids ".item:empty") '("d")))
      (should (equal (ids "#a + .item") '("b")))
      (should (equal (ids "#a ~ .item") '("b" "c" "d")))
      ;; Check computed style application via :ecss.
      (should (equal (plist-get (plist-get (ebox-node-inspect-style (node "a")) :values) :color)
                     "#111111"))
      (should (equal (plist-get (plist-get (ebox-node-inspect-style (node "b")) :values) :color)
                     "#444444"))
      (should (equal (plist-get (plist-get (ebox-node-inspect-style (node "d")) :values) :color)
                     "#222222"))
      ;; Mutate DOM: insert before #a and move #c to index 0, verify selectors update.
      (let ((list-node (node "list"))
            (e (ebox-build '(box :id "e" :class "item" "E"))))
        (ebox-node-insert list-node e 0)
        (should (equal (ids ".item:first-child") '("e")))
        (should (equal (ids ".item:nth-child(2n+1)") '("e" "b" "d")))
        (should (equal (ids "#e + .item") '("a")))
        (should (equal (ids "#a + .item") '("b")))
        (should (equal (plist-get (plist-get (ebox-node-inspect-style e) :values) :color)
                       "#111111"))
        (ebox-node-move (node "c") 0)
        (should (equal (ids ".item:first-child") '("c")))
        (should (equal (ids "#c + .item") '("e")))
        (should (equal (ids "#a ~ .item") '("b" "d")))
        (ebox-node-remove (node "d"))
        (should (equal (ids ".item:last-child") '("b")))))))

(ert-deftest ebox-ancestor-selector-cache-matches-fresh-render-across-mutations ()
  "Ancestor/child ECSS scopes share styles across sibling subtrees and track ancestor mutations."
  (let ((rules '(("& > .row" :background-color "#112233")
                 (".row .lbl" :color "#ddeeff" :padding-left (ch 1))
                 (".row.selected .lbl" :color "#ffcc00")
                 (".row:is(.hot, .pinned) > .lbl:not(.muted)" :background-color "#224466"))))
    (cl-labels ((make-tree (sel-idx hot-idx)
                  `(column :id "list" :width (ch 30) :ecss ,rules
                     ,@(cl-loop for i from 1 to 6
                                collect
                                `(row :id ,(format "r%d" i)
                                      :key ,i
                                      :class ,(string-join
                                               (delq nil
                                                     (list "row"
                                                           (and (= i sel-idx) "selected")
                                                           (and (= i hot-idx) "hot")))
                                               " ")
                                      (box :id ,(format "l%d" i)
                                           :class ,(if (= i 5) "lbl muted" "lbl")
                                           ,(format "Item %d" i))))))
                (matches-fresh-p (buf tree)
                  (let ((actual (with-current-buffer buf (buffer-string)))
                        (expected (with-current-buffer (generate-new-buffer " *ebox-fresh*")
                                    (unwind-protect
                                        (progn
                                          (ebox-mount (current-buffer) tree :width 300 :height 10)
                                          (buffer-string))
                                      (kill-buffer)))))
                    (and (equal (substring-no-properties actual)
                                (substring-no-properties expected))
                         (cl-loop for pos below (length actual)
                                  always (cl-every
                                          (lambda (prop)
                                            (equal (get-text-property pos prop actual)
                                                   (get-text-property pos prop expected)))
                                          '(face display mouse-face pointer help-echo)))))))
      (ebox-test-with-mounted (buffer root (make-tree 2 4) :width 300 :height 10)
        (should (matches-fresh-p buffer (make-tree 2 4)))
        (let ((r2 (car (ebox-selector-query root "#r2")))
              (r3 (car (ebox-selector-query root "#r3")))
              (r4 (car (ebox-selector-query root "#r4")))
              (r5 (car (ebox-selector-query root "#r5"))))
          (ebox-with-batch
            (ebox-node-put r2 :class "row")
            (ebox-node-put r3 :class "row selected")
            (ebox-node-put r4 :class "row")
            (ebox-node-put r5 :class "row hot"))
          (should (matches-fresh-p buffer (make-tree 3 5))))))))

(ert-deftest ebox-nested-structural-pseudos-inside-is-and-not-stay-exact ()
  "Structural or sibling branches nested in `:is', `:where', or `:not' never over-cache."
  (let* ((rendered
          (ebox-render
           '(column :ecss ((".item:not(:first-child)" :color "#112233")
                           (":is(.lead, .lead + .item) > .lbl" :color "#445566"))
                    (box :class "item lead" (box :class "lbl" "First"))
                    (box :class "item" (box :class "lbl" "Second"))
                    (box :class "item" (box :class "lbl" "Third")))))
         (lines (let (acc (start 0))
                  (while (string-match "\n" rendered start)
                    (push (substring rendered start (match-beginning 0)) acc)
                    (setq start (match-end 0)))
                  (push (substring rendered start) acc)
                  (nreverse acc))))
    (should (equal (get-text-property 0 'face (nth 0 lines)) '(:foreground "#445566")))
    (should (equal (get-text-property 0 'face (nth 1 lines)) '(:foreground "#445566")))
    (should (equal (get-text-property 0 'face (nth 2 lines)) '(:foreground "#112233")))))

;;; ebox-selector-style-tests.el ends here
