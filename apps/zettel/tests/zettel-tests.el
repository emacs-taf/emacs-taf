;;; zettel-tests.el --- Public-API acceptance tests for zettel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Public-behavior ERT suite verifying `zettel' storage invariants, SQLite
;; rebuild & self-healing, multi-store isolation, CRUD + lossless undo,
;; Google Keep + Heptabase Card Wall (`PINNED' / `OTHERS' two-zone grid,
;; collapsible left `#tag' sidebar, 1-click card open into configurable 5-way
;; Note Sheet, 1-click `★/☆' pin toggle, clickable `#tag' chips, borderless
;; paper `+ New n' composer, subtle backdrop dimming, and `C-g' / `Esc' dismiss).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'etaf)
(require 'etaf-ui)
(require 'zettel)

(defmacro zettel-test--with-temp-dir (var &rest body)
  "Bind VAR to a fresh temporary directory and delete it after BODY."
  (declare (indent 1))
  `(let ((,var (make-temp-file "zettel-test-" t)))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,var t))))

(ert-deftest zettel-tests-seed-tags-and-scopes ()
  "Empty store seeds starter cards, `#tags', pinned and untagged counts."
  (zettel-test--with-temp-dir dir
    (let ((session (zettel-create :directory dir :seed t)))
      (unwind-protect
          (let* ((st (zettel-state session))
                 (tags (mapcar (lambda (r) (plist-get r :tag))
                               (plist-get st :tags)))
                 (doc (zettel-doctor dir)))
            (should (= (plist-get st :total) 10))
            (should (= (plist-get st :pinned) 2))
            (should (= (plist-get st :untagged) 1))
            (should (plist-get st :sidebar-open))
            (should (member "#elisp" tags))
            (should (member "#elisp/etaf" tags))
            (should (= (plist-get doc :cards) 10))
            (should (file-exists-p (plist-get doc :db-file))))
        (zettel-destroy session)))))

(ert-deftest zettel-tests-incompatible-sqlite-cache-rebuilds-from-markdown ()
  "Broken or deleted `.zettel' SQLite cache rebuilds losslessly from `.md' files."
  (zettel-test--with-temp-dir dir
    (let ((s1 (zettel-create :directory dir :seed nil)))
      (zettel-model-add s1 "# First Card\n\nBody with #storage/sqlite and [[Second Card]].")
      (zettel-destroy s1))
    (let* ((db-path (expand-file-name ".zettel/index.sqlite3" dir))
           (_ (delete-file db-path))
           (handle (sqlite-open db-path)))
      (sqlite-execute handle "CREATE TABLE cards (legacy_col TEXT NOT NULL);")
      (sqlite-close handle))
    (let ((s2 (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (let* ((st (zettel-state s2))
                 (backups (directory-files (expand-file-name ".zettel" dir)
                                           nil "\\.rebuild-")))
            (should backups)
            (should (= (plist-get st :total) 1))
            (should (equal (plist-get (car (plist-get st :cards)) :title)
                           "First Card"))
            ;; Deleting `.zettel' while a session is open self-heals on write/sync.
            (delete-directory (expand-file-name ".zettel" dir) t)
            (zettel-model-add s2 "Second card after live index removal #storage/sqlite")
            (should (= (plist-get (zettel-state s2) :total) 2)))
        (zettel-destroy s2)))))

(ert-deftest zettel-tests-two-stores-stay-isolated ()
  "Two sessions over separate directories never leak cards across stores."
  (zettel-test--with-temp-dir dir-a
    (zettel-test--with-temp-dir dir-b
      (let ((sa (zettel-create :directory dir-a :seed nil))
            (sb (zettel-create :directory dir-b :seed nil)))
        (unwind-protect
            (progn
              (zettel-model-add sa "Note in store A #alpha")
              (zettel-model-add sb "First note in store B #beta")
              (zettel-model-add sb "Second note in store B #beta")
              (should (= (plist-get (zettel-state sa) :total) 1))
              (should (= (plist-get (zettel-state sb) :total) 2)))
          (zettel-destroy sa)
          (zettel-destroy sb))))))

(ert-deftest zettel-tests-new-edit-pin-archive-restore-and-undo ()
  "Inline composer, `# Title' parsing, edit, pin, trash, restore and undo."
  (zettel-test--with-temp-dir dir
    (let ((s (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (progn
            (zettel-model-begin-new s)
            (should (eq (plist-get (zettel-state s) :view) 'new))
            (zettel-model-cancel-new s)
            (should (eq (plist-get (zettel-state s) :view) 'wall))
            (zettel-model-begin-new s)
            (let ((id (zettel-model-add s "Initial quick thought #testing")))
              (should (eq (plist-get (zettel-state s) :view) 'wall))
              (should (= (plist-get (zettel-state s) :total) 1))
              (zettel-model-update-body s id "# Clear Heading\n\nUpdated body #notes")
              (zettel-model-toggle-pin s id)
              (let ((card (car (plist-get (zettel-state s) :cards))))
                (should (equal (plist-get card :title) "Clear Heading"))
                (should (plist-get card :pinned)))
              (zettel-model-archive s id)
              (should (= (plist-get (zettel-state s) :total) 0))
              (should (= (plist-get (zettel-state s) :trash) 1))
              (zettel-model-undo s)
              (should (= (plist-get (zettel-state s) :total) 1))
              (should (= (plist-get (zettel-state s) :trash) 0))
              (zettel-model-archive s id)
              (zettel-model-restore s id)
              (should (= (plist-get (zettel-state s) :total) 1))))
        (zettel-destroy s)))))

(ert-deftest zettel-tests-center-peek-links-and-breadcrumb-back ()
  "Center Peek opens card, follows `[[links]]', creates targets, steps back."
  (zettel-test--with-temp-dir dir
    (let ((s (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (let* ((id-a (zettel-model-add s "# Card Alpha\n\nPoints to [[Card Beta]]. #graph"))
                 (id-b (zettel-model-add s "# Card Beta\n\nPoints to [[Card Gamma]]. #graph")))
            (zettel-model-open-card s id-a)
            (should (eq (plist-get (zettel-state s) :view) 'detail))
            (should (equal (plist-get (zettel-state s) :detail-id) id-a))
            ;; Follow existing link -> moves to Beta inside Center Peek and records Alpha.
            (zettel-model-follow-link s "Card Beta")
            (should (equal (plist-get (zettel-state s) :detail-id) id-b))
            (should (equal (plist-get (zettel-state s) :trail) (list id-a)))
            ;; Follow missing link -> creates Card Gamma on disk and appends Beta to trail.
            (let ((id-g (zettel-model-follow-link s "Card Gamma")))
              (should id-g)
              (should (= (plist-get (zettel-state s) :total) 3))
              (should (equal (plist-get (zettel-state s) :trail) (list id-a id-b)))
              (zettel-model-link-two s id-g id-a))
            ;; Step back twice -> Beta -> Alpha -> third step closes Center Peek to Wall!
            (zettel-model-step-back s)
            (should (equal (plist-get (zettel-state s) :detail-id) id-b))
            (zettel-model-step-back s)
            (should (equal (plist-get (zettel-state s) :detail-id) id-a))
            (zettel-model-step-back s)
            (should (eq (plist-get (zettel-state s) :view) 'wall)))
        (zettel-destroy s)))))

(ert-deftest zettel-tests-keep-wall-five-way-sheet-and-viewports ()
  "Pure 3-column Wall, left sidebar, 5-way Note Sheet, and backdrop brightness."
  (zettel-test--with-temp-dir dir
    (let ((zettel-buffer-name "*Zettel-Test*")
          (zettel-sheet-placement 'right)
          (zettel-backdrop-brightness 0.88))
      (unwind-protect
          (dolist (vp '((144 . 34) (104 . 28) (74 . 22)))
            (setq zettel-sheet-placement 'right)
            (let ((buf (zettel-open dir (list :viewport-width (* (car vp) 8)
                                              :viewport-height (cdr vp)))))
              (should (buffer-live-p buf))
              (with-current-buffer buf
                (should mode-line-format)
                (should-not cursor-type)
                (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
                  (should-not (string-match-p "[┌┐└┘]" txt))
                  (should-not (string-match-p "Fleeting\\|Literature\\|Permanent" txt))
                  (should-not (string-match-p "Take a note" txt))
                  (should (string-match-p "\\+ New" txt))
                  (should (string-match-p "PINNED" txt))
                  (if (>= (cdr vp) 26)
                      (should (string-match-p "OTHERS" txt))
                    (zettel-next-row)
                    (should (string-match-p "OTHERS"
                                            (buffer-substring-no-properties
                                             (point-min) (point-max))))
                    (zettel-prev-row))
                  (when (>= (car vp) 96)
                    (should (string-match-p "TAGS" txt)))
                  (when (= (car vp) 144)
                    (should (string-match-p "save right onto the" txt))
                    (should (string-match-p "card wall\\." txt))))
                ;; Open right-docked Note Sheet -> Wall stays mounted underneath while LINKED NOTES renders!
                (zettel-activate)
                (let ((dtxt (buffer-substring-no-properties (point-min) (point-max))))
                  (when (>= (cdr vp) 26)
                    (should (string-match-p "LINKED NOTES" dtxt)))
                  (when (>= (car vp) 104)
                    (should (string-match-p "PINNED" dtxt)))
                  (should (string-match-p "Close Esc" dtxt))
                  (should (string-match-p "Emacs" dtxt)))
                ;; Cycle all 5 sheet placements (`right' -> `bottom' -> `top' -> `left' -> `center' -> `right').
                (when (= (car vp) 144)
                  (dolist (expected '(bottom top left center right))
                    (should (eq (zettel-cycle-placement) expected))
                    (let ((ptxt (buffer-substring-no-properties (point-min) (point-max))))
                      (should (string-match-p "Close Esc" ptxt)))))
                ;; Open borderless paper New Note sheet via `zettel-new', then dismiss back to Wall.
                (zettel-new)
                (let ((ntxt (buffer-substring-no-properties (point-min) (point-max))))
                  (should (string-match-p "New Note" ntxt))
                  (should (string-match-p "Save C-c C-c" ntxt))
                  (when (>= (car vp) 104)
                    (should (string-match-p "PINNED" ntxt))))
                (zettel-view-wall))))
        (when (get-buffer "*Zettel-Test*")
          (zettel-close)))))
  (zettel-test--with-temp-dir dir
    (let ((zettel-default-directory dir)
          (panel-model (zettel-panel-create))
          (buf (get-buffer-create " *zettel-panel-test*")))
      (unwind-protect
          (progn
            (etaf-mount buf (zettel-view panel-model)
                        '(:viewport-width 480 :viewport-height 15))
            (with-current-buffer buf
              (should (> (buffer-size) 20))))
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (when (etaf-runtime-mounted-p rt)
            (etaf-unmount rt)))
        (kill-buffer buf)
        (zettel-destroy panel-model)))))

(ert-deftest zettel-tests-single-click-open-pin-tags-sidebar-and-inputs ()
  "1-click card open, pin/tag chips, sidebar toggle, down arrow, and inputs."
  (zettel-test--with-temp-dir dir
    (let ((zettel-buffer-name "*Zettel-E2E*")
          (zettel-sheet-placement 'right))
      (unwind-protect
          (let* ((buf (zettel-open dir '(:viewport-width 1152 :viewport-height 34)))
                 (rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (cl-labels ((press (ref)
                            (etaf-runtime-flush rt)
                            (etaf-dispatch-event rt ref 'press)
                            (etaf-runtime-flush rt))
                          (snap ()
                            (zettel-state (etaf-app-state)))
                          (screen ()
                            (buffer-substring-no-properties (point-min) (point-max))))
                ;; 1. Single-clicking an UNFOCUSED card on the Wall opens Center Peek in 1 click!
                (let* ((vis (plist-get (snap) :visible-ids))
                       (first-id (nth 0 vis))
                       (third-id (nth 2 vis)))
                  (should (equal (plist-get (snap) :selected-id) first-id))
                  (press (intern (concat "zettel-wall-" third-id)))
                  (should (eq (plist-get (snap) :view) 'detail))
                  (should (equal (plist-get (snap) :detail-id) third-id))
                  ;; Pane `context' inside Note Sheet focuses `+ Link Note L` cleanly!
                  (etaf-pane-focus 'context rt)
                  (should (eq (etaf-focused-host-ref rt) 'zettel-btn-empty-link))
                  ;; Close Center Peek via `Close Esc' button -> returns to exact card on Wall!
                  (press 'zettel-btn-back)
                  (should (eq (plist-get (snap) :view) 'wall))
                  (should (equal (plist-get (snap) :selected-id) third-id))
                  ;; 2. Column-preserving vertical grid movement across PINNED (2 cards) -> OTHERS (col 0)!
                  (press 'zettel-nav-all)
                  (etaf-set-value (plist-get (etaf-app-state) :selected-id) first-id)
                  (zettel-next-row)
                  ;; Pinned Row 0 Col 0 (`first-id') moving down 1 row must land on Others Row 0 Col 0 (`third-id')!
                  (should (equal (plist-get (snap) :selected-id) third-id))
                  ;; 3. 1-click `☆` Pin button right on the card header pins it without opening Center Peek!
                  (press (intern (concat "zettel-card-pin-" third-id)))
                  (should (eq (plist-get (snap) :view) 'wall))
                  (should (= (plist-get (snap) :pinned) 3))
                  ;; Unpin it back with 1 click on `★`:
                  (press (intern (concat "zettel-card-pin-" third-id)))
                  (should (= (plist-get (snap) :pinned) 2)))
                ;; 4. Click `#architecture' directly in the left sidebar -> filters immediately!
                (press (intern "zettel-nav-tag-#architecture"))
                (should (equal (plist-get (snap) :filter) "#architecture"))
                (should (= (length (plist-get (snap) :visible-ids)) 2))
                ;; Click `All Notes' in left sidebar -> back to 10 notes.
                (press 'zettel-nav-all)
                (should (eq (plist-get (snap) :filter) 'all))
                (should (= (length (plist-get (snap) :visible-ids)) 10))
                ;; Toggle sidebar hide & show via `zettel-toggle-sidebar' (`\').
                (zettel-toggle-sidebar)
                (should-not (plist-get (snap) :sidebar-open))
                (zettel-toggle-sidebar)
                (should (plist-get (snap) :sidebar-open))
                ;; 5. Click top-right `+ New  n' button -> opens borderless paper sheet, test placement pill, Cancel & Save!
                (press 'zettel-btn-new)
                (should (eq (plist-get (snap) :view) 'new))
                (press 'zettel-btn-placement)
                (should (eq (plist-get (snap) :placement) 'bottom))
                (dotimes (_ 4)
                  (press 'zettel-btn-placement))
                (should (eq (plist-get (snap) :placement) 'right))
                (etaf-text-input-begin rt 'zettel-new-input)
                (should (etaf-text-input-active-p rt))
                (execute-kbd-macro "discarded draft")
                ;; Cycling placement (`P') or dismissing (`zettel-view-wall') while
                ;; editing must NEVER prematurely submit the draft!
                (zettel-cycle-placement)
                (should (eq (plist-get (snap) :view) 'new))
                (should (= (plist-get (snap) :total) 10))
                (zettel-cycle-placement)
                (zettel-cycle-placement)
                (zettel-cycle-placement)
                (zettel-cycle-placement)
                (should (eq (plist-get (snap) :placement) 'right))
                (press 'zettel-btn-cancel-new)
                (should-not (etaf-text-input-active-p rt))
                (should (eq (plist-get (snap) :view) 'wall))
                (should (= (plist-get (snap) :total) 10))
                (press 'zettel-btn-new)
                (etaf-text-input-begin rt 'zettel-new-input)
                (execute-kbd-macro "# Paper Sheet Note\n\nSaved from borderless New Note sheet #e2e")
                (press 'zettel-btn-save-new)
                (should-not (etaf-text-input-active-p rt))
                (should (eq (plist-get (snap) :view) 'wall))
                (should (= (plist-get (snap) :total) 11))
                ;; 6. Open new note in Center Peek -> Edit inline -> Save -> Trash -> Restore from sidebar Trash!
                (zettel-activate)
                (press 'zettel-btn-edit)
                (etaf-text-input-begin rt 'zettel-edit-input)
                (should (etaf-text-input-active-p rt))
                (execute-kbd-macro " + edited")
                (press 'zettel-btn-save-edit)
                (should-not (etaf-text-input-active-p rt))
                (let ((trashed-id (plist-get (snap) :detail-id)))
                  (press 'zettel-btn-trash)
                  (should (eq (plist-get (snap) :view) 'wall))
                  (should (= (plist-get (snap) :total) 10))
                  (should (= (plist-get (snap) :trash) 1))
                  (press 'zettel-nav-trash)
                  (press (intern (concat "zettel-wall-" trashed-id)))
                  (should (= (plist-get (snap) :total) 11))
                  (should (= (plist-get (snap) :trash) 0)))
                (press 'zettel-nav-all)
                (zettel-undo))))
        (when (get-buffer "*Zettel-E2E*")
          (zettel-close))))))

(ert-deftest zettel-tests-static-keymaps-liberated-keys-panes-and-action-menu ()
  "Static `zettel-wall-map' exposes real commands (`t', `w', `r', `1..4', `.'), `Tab' cycles panes, and `C-g' pops layers."
  (zettel-test--with-temp-dir dir
    (let ((zettel-buffer-name "*Zettel-Keys*"))
      (unwind-protect
          (let* ((buf (zettel-open dir '(:viewport-width 1152 :viewport-height 34)))
                 (rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              ;; 1. `C-h k` / `key-binding` sees real named command symbols directly:
              (should (eq (key-binding (kbd "t") t) #'zettel-filter))
              (should (eq (key-binding (kbd "w") t) #'zettel-copy-wiki-link))
              (should (eq (key-binding (kbd "r") t) #'zettel-sync))
              (should (eq (key-binding (kbd "1") t) #'zettel-filter-all))
              (should (eq (key-binding (kbd "2") t) #'zettel-filter-pinned))
              (should (eq (key-binding (kbd "3") t) #'zettel-filter-untagged))
              (should (eq (key-binding (kbd "4") t) #'zettel-filter-trash))
              (should (eq (key-binding (kbd ".") t) #'zettel-actions))
              ;; Resting root leaves `<escape>` unbound and `C-g` as native `keyboard-quit`:
              (should-not (key-binding (kbd "<escape>")))
              (should (eq (key-binding (kbd "C-g") t) #'keyboard-quit))
              ;; 2. `w` copies `[[Note Title]]` wiki-link of focused card:
              (let ((copied (call-interactively (key-binding (kbd "w") t))))
                (should (string-prefix-p "[[" copied))
                (should (equal copied (current-kill 0 t))))
              ;; 3. `2` filters to Pinned (2 notes), `1` returns to All Notes (10 notes):
              (call-interactively (key-binding (kbd "2") t))
              (should (eq (plist-get (zettel-state (etaf-app-state)) :filter) 'pinned))
              (should (= (length (plist-get (zettel-state (etaf-app-state)) :visible-ids)) 2))
              (call-interactively (key-binding (kbd "1") t))
              (should (eq (plist-get (zettel-state (etaf-app-state)) :filter) 'all))
              (should (= (length (plist-get (zettel-state (etaf-app-state)) :visible-ids)) 10))
              ;; 4. `Tab` cycles workspace `:pane` containers (`wall` <-> `sidebar`):
              (should (eq (etaf-active-pane rt) 'wall))
              (call-interactively (key-binding (kbd "TAB") t))
              (should (eq (etaf-active-pane rt) 'sidebar))
              (call-interactively (key-binding (kbd "TAB") t))
              (should (eq (etaf-active-pane rt) 'wall))
              ;; 5. `t` opens Filter Notes modal; interactive `C-g` (`pre-command-hook`) pops it:
              (call-interactively (key-binding (kbd "t") t))
              (should (eq (etaf-value (plist-get (etaf-app-state) :overlay)) 'tags))
              (should (eq (key-binding (kbd "C-g") t) #'keyboard-quit))
              (let ((this-command 'keyboard-quit))
                (run-hooks 'pre-command-hook)
                (call-interactively this-command))
              (should-not (etaf-value (plist-get (etaf-app-state) :overlay)))
              ;; 6. `.` opens mnemonic `etaf-action-menu` (`[e]`, `[w]`, `[p]`, `[d]`):
              (call-interactively (key-binding (kbd ".") t))
              (should (string-match-p "\\[w\\]"
                                      (buffer-substring-no-properties (point-min) (point-max))))
              (etaf-action-menu-close rt)))
        (when (get-buffer "*Zettel-Keys*")
          (zettel-close))))))

(ert-deftest zettel-tests-frontmatter-roundtrip-booleans-lists-and-extra-keys ()
  "Frontmatter preserves unknown keys, `:false', lists, and quoted titles across edits."
  (zettel-test--with-temp-dir dir
    (let* ((id "20261223-100000-fm1")
           (file (expand-file-name (concat id ".md") dir))
           (orig (concat
                  "---\n"
                  "id: 20261223-100000-fm1\n"
                  "title: \"YAML: Edge Cases #1\"\n"
                  "pinned: false\n"
                  "draft: false\n"
                  "aliases:\n"
                  "  - alpha\n"
                  "  - beta\n"
                  "extra_tags: [one, two]\n"
                  "custom_num: 42\n"
                  "created: 2026-12-23 10:00\n"
                  "updated: 2026-12-23 10:00\n"
                  "---\n\n"
                  "Initial body with #yaml/test.\n")))
      (with-temp-file file (insert orig))
      (let ((s (zettel-create :directory dir :seed nil)))
        (unwind-protect
            (let ((card (car (plist-get (zettel-state s) :cards))))
              (should (equal (plist-get card :title) "YAML: Edge Cases #1"))
              (should-not (plist-get card :pinned))
              (zettel-model-toggle-pin s id)
              (zettel-model-update-body
               s id "# YAML: Edge Cases #1\n\nUpdated body #yaml/test"))
          (zettel-destroy s)))
      (let ((disk (with-temp-buffer
                    (insert-file-contents file)
                    (buffer-string))))
        (should (string-match-p "^title: \"YAML: Edge Cases #1\"$" disk))
        (should (string-match-p "^pinned: true$" disk))
        (should (string-match-p "^draft: false$" disk))
        (should (string-match-p "^aliases: \\[alpha, beta\\]$" disk))
        (should (string-match-p "^extra_tags: \\[one, two\\]$" disk))
        (should (string-match-p "^custom_num: 42$" disk)))
      ;; Rebuild SQLite from scratch and confirm values reload cleanly.
      (delete-directory (expand-file-name ".zettel" dir) t)
      (let ((s2 (zettel-create :directory dir :seed nil)))
        (unwind-protect
            (let ((card (car (plist-get (zettel-state s2) :cards))))
              (should (equal (plist-get card :title) "YAML: Edge Cases #1"))
              (should (plist-get card :pinned)))
          (zettel-destroy s2))))))

(ert-deftest zettel-tests-indexed-search-tags-backlinks-and-lazy-bodies ()
  "Startup avoids eager `.md' body preloading; search, tags, and backlinks hit SQLite indexes."
  (zettel-test--with-temp-dir dir
    ;; 1. Seed once so disk files and SQLite index are populated.
    (let ((seed-s (zettel-create :directory dir :seed t)))
      (zettel-destroy seed-s))
    ;; 2. Reopen cold: ZERO `.md' files should be read on startup!
    (let ((md-reads 0)
          (tag-queries 0)
          (link-queries 0)
          (fts-queries 0)
          (orig-insert (symbol-function 'insert-file-contents))
          (orig-select (symbol-function 'etaf-db-select))
          (orig-fts (symbol-function 'etaf-db-fts-search)))
      (cl-letf (((symbol-function 'insert-file-contents)
                 (lambda (filename &rest args)
                   (when (and (stringp filename) (string-suffix-p ".md" filename))
                     (cl-incf md-reads))
                   (apply orig-insert filename args)))
                ((symbol-function 'etaf-db-select)
                 (lambda (db table &rest args)
                   (when (eq table 'card_tags) (cl-incf tag-queries))
                   (when (eq table 'card_links) (cl-incf link-queries))
                   (apply orig-select db table args)))
                ((symbol-function 'etaf-db-fts-search)
                 (lambda (db table query &rest args)
                   (when (eq table 'cards) (cl-incf fts-queries))
                   (apply orig-fts db table query args))))
        (let ((zettel-buffer-name "*Zettel-Idx*"))
          (unwind-protect
              (let* ((buf (zettel-open dir '(:viewport-width 1152 :viewport-height 34)))
                     (rt (etaf-runtime-for-buffer buf)))
                (with-current-buffer buf
                  ;; Cold Wall startup + render reads 0 `.md' files!
                  (should (= 0 md-reads))
                  ;; Tag filter projects purely from in-memory `:cards' (0 SQLite calls in render).
                  (etaf-dispatch-event rt (intern "zettel-nav-tag-#architecture") 'press)
                  (etaf-runtime-flush rt)
                  (should (= 0 tag-queries))
                  (should (= 2 (length (plist-get (zettel-state (etaf-app-state)) :visible-ids))))
                  ;; Reset filter and run search -> pure reactive computed projection (0 SQLite calls in render).
                  (etaf-dispatch-event rt 'zettel-nav-all 'press)
                  (etaf-set-value (plist-get (etaf-app-state) :search) "viewport")
                  (etaf-runtime-flush rt)
                  (should (= 0 fts-queries))
                  (should (>= (length (plist-get (zettel-state (etaf-app-state)) :visible-ids)) 1))
                  (etaf-set-value (plist-get (etaf-app-state) :search) "")
                  (etaf-runtime-flush rt)
                  ;; Opening a card in Note Sheet hits `card_links' index outside render and lazy-loads only needed bodies.
                  (zettel-activate)
                  (should (>= link-queries 1))
                  (should (> md-reads 0))
                  (should (< md-reads 10))))
            (when (get-buffer "*Zettel-Idx*")
              (zettel-close))))))))

(ert-deftest zettel-tests-padded-wikilinks-and-trailing-slash-tags-terminate ()
  "Padded wiki-links and trailing-slash tags parse cleanly without match-data loops."
  (zettel-test--with-temp-dir dir
    (let ((file (expand-file-name "20261224-010203-pad.md" dir)))
      (with-temp-file file
        (insert "---\nid: 20261224-010203-pad\ntitle: Pad\n---\n\n"
                "See [[ note1 ]] and [[  note2 | Alias ]].\n"
                "Check #foo/ and #bar/baz// tags.\n"))
      (let ((s (zettel-create :directory dir :seed nil)))
        (unwind-protect
            (let ((card (car (plist-get (zettel-state s) :cards))))
              (should (equal '("note1" "note2") (plist-get card :links)))
              (should (equal '("#foo" "#bar/baz") (plist-get card :tags))))
          (zettel-destroy s))))))

(ert-deftest zettel-tests-virtualized-large-wall-and-zero-query-navigation ()
  "Large Card Wall (> 20 rows) virtualizes via `etaf-ui-virtual-list' with `:pane' intact."
  (zettel-test--with-temp-dir dir
    (let ((s (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (dotimes (i 90)
            (zettel-model-add
             s (format "# Virtual Card %03d\n\nBody note %03d #vwall/group" i i)))
        (zettel-destroy s)))
    (let ((zettel-buffer-name "*Zettel-VWall*")
          (db-calls 0)
          (orig-select (symbol-function 'etaf-db-select))
          (orig-fts (symbol-function 'etaf-db-fts-search)))
      (unwind-protect
          (let* ((buf (zettel-open dir '(:viewport-width 1152 :viewport-height 28)))
                 (rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (should (eq (etaf-active-pane rt) 'wall))
              ;; Top of wall mounted, bottom of 30-row wall unmounted (O(viewport))
              (should (string-match-p "Virtual Card" (buffer-string)))
              (let ((initial-txt (buffer-substring-no-properties (point-min) (point-max))))
                (should (< (length (split-string initial-txt "Virtual Card ")) 35)))
              (cl-letf (((symbol-function 'etaf-db-select)
                         (lambda (&rest args)
                           (cl-incf db-calls)
                           (apply orig-select args)))
                        ((symbol-function 'etaf-db-fts-search)
                         (lambda (&rest args)
                           (cl-incf db-calls)
                           (apply orig-fts args))))
                (dotimes (_ 28)
                  (zettel-next-row))
                (etaf-runtime-flush rt)
                (should (= db-calls 0))
                (should (eq (etaf-active-pane rt) 'wall)))))
        (when (get-buffer "*Zettel-VWall*")
          (zettel-close))))))

(ert-deftest zettel-tests-folder-groups-move-undo-frontmatter-tags-and-rebuild ()
  "Subdirectory groups, empty group creation, move + undo, YAML tags, and rebuild."
  (zettel-test--with-temp-dir dir
    ;; Pre-create a disk note in a nested folder with YAML `tags:` frontmatter:
    (let ((sub-file (expand-file-name "reading/books/20261229-010000-bk1.md" dir)))
      (make-directory (file-name-directory sub-file) t)
      (with-temp-file sub-file
        (insert "---\n"
                "id: 20261229-010000-bk1\n"
                "title: Smart Notes Chapter\n"
                "tags: [literature, zettelkasten/history]\n"
                "created: 2026-12-29 01:00\n"
                "updated: 2026-12-29 01:00\n"
                "---\n\n"
                "Plain body with #notes.\n")))
    (let ((s (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (let* ((st0 (zettel-state s))
                 (gnames (mapcar (lambda (g) (plist-get g :group))
                                 (plist-get st0 :groups)))
                 (tnames (mapcar (lambda (r) (plist-get r :tag))
                                 (plist-get st0 :tags))))
            (should (= (plist-get st0 :total) 1))
            (should (= (plist-get st0 :ungrouped) 0))
            (should (equal gnames '("reading" "reading/books")))
            (should (member "#literature" tnames))
            (should (member "#zettelkasten" tnames))
            (should (member "#zettelkasten/history" tnames))
            (should (member "#notes" tnames))
            ;; Create an empty folder group on disk -> appears immediately in `:groups`:
            (should (equal (zettel-model-create-group s "emacs/etaf" t)
                           "emacs/etaf"))
            (should (file-directory-p (expand-file-name "emacs/etaf" dir)))
            (should (equal (plist-get (zettel-state s) :filter)
                           (zettel-group-scope "emacs/etaf")))
            ;; Add a root ungrouped note, then move it into `emacs/etaf` and verify links + undo:
            (let* ((root-id (zettel-model-add
                             s "# Root Idea\n\nLinks to [[Smart Notes Chapter]]."))
                   (root-path (expand-file-name (concat root-id ".md") dir))
                   (moved-path (expand-file-name
                                (concat "emacs/etaf/" root-id ".md") dir)))
              (should (file-exists-p root-path))
              (should (= (plist-get (zettel-state s) :ungrouped) 1))
              (zettel-model-move-group s root-id "emacs/etaf")
              (should-not (file-exists-p root-path))
              (should (file-exists-p moved-path))
              (should (= (plist-get (zettel-state s) :ungrouped) 0))
              (should (equal (plist-get (car (seq-filter
                                              (lambda (c)
                                                (equal (plist-get c :id) root-id))
                                              (plist-get (zettel-state s) :cards)))
                                        :group)
                             "emacs/etaf"))
              ;; Cross-group wiki-link follow still resolves cleanly:
              (zettel-model-open-card s root-id)
              (should (equal (zettel-model-follow-link s "Smart Notes Chapter")
                             "20261229-010000-bk1"))
              ;; Lossless `undo` moves file back to root directory cleanly:
              (should (zettel-model-undo s))
              (should (file-exists-p root-path))
              (should-not (file-exists-p moved-path))
              (should (= (plist-get (zettel-state s) :ungrouped) 1))
              ;; Move again so SQLite rebuild check verifies persisted disk layout:
              (zettel-model-move-group s root-id "emacs/etaf")))
        (zettel-destroy s)))
    ;; Delete `.zettel/` completely -> reopen rebuilds all groups from disk folders!
    (delete-directory (expand-file-name ".zettel" dir) t)
    (let ((s2 (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (let* ((st2 (zettel-state s2))
                 (g2 (mapcar (lambda (g) (plist-get g :group))
                             (plist-get st2 :groups))))
            (should (= (plist-get st2 :total) 2))
            (should (member "emacs/etaf" g2))
            (should (member "reading/books" g2)))
        (zettel-destroy s2)))))

(ert-deftest zettel-tests-wall-group-by-collapse-and-contextual-new-note ()
  "Wall `G' grouping, collapsible sections, and context-inheriting `+ New' notes."
  (zettel-test--with-temp-dir dir
    (let ((zettel-buffer-name "*Zettel-Groups*")
          (zettel-wall-group-by 'none))
      (unwind-protect
          (let* ((buf (zettel-open dir '(:viewport-width 1152 :viewport-height 34)))
                 (rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (cl-labels ((press (ref)
                            (etaf-runtime-flush rt)
                            (etaf-dispatch-event rt ref 'press)
                            (etaf-runtime-flush rt))
                          (snap ()
                            (zettel-state (etaf-app-state)))
                          (screen ()
                            (buffer-substring-no-properties (point-min) (point-max))))
                (should (eq (key-binding (kbd "m") t) #'zettel-move-group))
                (should (eq (key-binding (kbd "G") t) #'zettel-cycle-group-by))
                ;; 1. Move two cards into `emacs/etaf` and one into `reading`:
                (let* ((vis (plist-get (snap) :visible-ids))
                       (c1 (nth 2 vis))
                       (c2 (nth 3 vis))
                       (c3 (nth 4 vis)))
                  (zettel-model-move-group (etaf-app-state) c1 "emacs/etaf")
                  (zettel-model-move-group (etaf-app-state) c2 "emacs/etaf")
                  (zettel-model-move-group (etaf-app-state) c3 "reading")
                  (etaf-runtime-flush rt)
                  ;; Sidebar now renders `GROUPS` with `emacs`, `etaf`, and `reading`:
                  (should (string-match-p "GROUPS" (screen)))
                  (should (string-match-p "emacs" (screen)))
                  (should (string-match-p "reading" (screen)))
                  ;; 2. Click `emacs/etaf` in sidebar -> filters to 2 notes; `+ New` saves right into `emacs/etaf/`!
                  (press (intern "zettel-nav-grp-emacs/etaf"))
                  (should (equal (plist-get (snap) :filter)
                                 (zettel-group-scope "emacs/etaf")))
                  (should (= (length (plist-get (snap) :visible-ids)) 2))
                  (press 'zettel-btn-new)
                  (should (string-match-p "Group: emacs/etaf/" (screen)))
                  (etaf-text-input-begin rt 'zettel-new-input)
                  (execute-kbd-macro "# Contextual Group Card\n\nStays visible in group")
                  (press 'zettel-btn-save-new)
                  (should (eq (plist-get (snap) :view) 'wall))
                  (should (= (length (plist-get (snap) :visible-ids)) 3))
                  ;; 3. Filtering by `#architecture` and creating a note without typing `#architecture` auto-inherits the tag!
                  (press (intern "zettel-nav-tag-#architecture"))
                  (let ((before-cnt (length (plist-get (snap) :visible-ids))))
                    (press 'zettel-btn-new)
                    (should (string-match-p "Tag: #architecture" (screen)))
                    (etaf-text-input-begin rt 'zettel-new-input)
                    (execute-kbd-macro "# Contextual Tag Card\n\nAuto-tagged cleanly")
                    (press 'zettel-btn-save-new)
                    (should (= (length (plist-get (snap) :visible-ids))
                               (1+ before-cnt))))
                  ;; 4. Return to All Notes, scroll back to top (`c1`), and press `G` -> `group`:
                  (press 'zettel-nav-all)
                  (etaf-set-value (plist-get (etaf-app-state) :selected-id) c1)
                  (should (eq (zettel-cycle-group-by) 'group))
                  (etaf-runtime-flush rt)
                  (should (string-match-p "Group: Folder G" (screen)))
                  (should (string-match-p "▾ emacs/etaf" (screen)))
                  (should (string-match-p "▾ reading" (screen)))
                  ;; Collapse `grp:emacs/etaf` section -> switches to `▸ emacs/etaf` and hides its cards!
                  (press (intern "zettel-sec-grp:emacs/etaf"))
                  (should (member "grp:emacs/etaf"
                                  (plist-get (snap) :collapsed-sections)))
                  (etaf-scroll-into-view rt (intern "zettel-sec-grp:emacs/etaf"))
                  (etaf-runtime-flush rt)
                  (should (string-match-p "▸ emacs/etaf" (screen)))
                  (should-not (string-match-p "Contextual Group Card" (screen)))
                  ;; Expand it back, then cycle `G` -> `tag` -> `none`:
                  (press (intern "zettel-sec-grp:emacs/etaf"))
                  (should-not (member "grp:emacs/etaf"
                                      (plist-get (snap) :collapsed-sections)))
                  (should (eq (zettel-cycle-group-by) 'tag))
                  (etaf-runtime-flush rt)
                  (should (string-match-p "Group: #tag G" (screen)))
                  (should (eq (zettel-cycle-group-by) 'none))))))
        (when (get-buffer "*Zettel-Groups*")
          (zettel-close))))))

(ert-deftest zettel-tests-group-tag-full-crud-rename-delete-and-atomic-undo ()
  "Group rename/delete (ungroup & trash) and global `#tag' rename/delete + undo."
  (zettel-test--with-temp-dir dir
    (let ((s (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (let* ((c1 (zettel-model-add s "# Note One\n\nBody #old/sub #keep"
                                       :group "work/alpha"))
                 (c2 (zettel-model-add s "# Note Two\n\n`#old/sub` in code #old"
                                       :group "work/beta")))
            ;; 1. Rename parent group `work` -> `projects/work` while filtered on `work/alpha`:
            (etaf-set-value (plist-get s :filter) (zettel-group-scope "work/alpha"))
            (zettel-model-rename-group s "work" "projects/work")
            (should-not (file-directory-p (expand-file-name "work" dir)))
            (should (file-directory-p (expand-file-name "projects/work/alpha" dir)))
            (should (equal (plist-get (zettel-state s) :filter)
                           (zettel-group-scope "projects/work/alpha")))
            ;; Single `undo` restores `work/alpha`, `work/beta`, and the active filter!
            (should (zettel-model-undo s))
            (should (file-directory-p (expand-file-name "work/alpha" dir)))
            (should-not (file-directory-p (expand-file-name "projects" dir)))
            (should (equal (plist-get (zettel-state s) :filter)
                           (zettel-group-scope "work/alpha")))
            ;; 2. Delete group `work` with `ungroup` -> notes kept safely at root, folder removed!
            (zettel-model-delete-group s "work" 'ungroup)
            (should-not (file-directory-p (expand-file-name "work" dir)))
            (should (= (plist-get (zettel-state s) :total) 2))
            (should (= (plist-get (zettel-state s) :ungrouped) 2))
            (should (eq (plist-get (zettel-state s) :filter) 'all))
            ;; Single `undo` restores `work/alpha` and `work/beta` folders and file paths!
            (should (zettel-model-undo s))
            (should (= (plist-get (zettel-state s) :ungrouped) 0))
            (should (file-directory-p (expand-file-name "work/alpha" dir)))
            ;; 3. Delete group `work/beta` with `trash` -> `c2` moved to Trash, `work/beta` dir pruned!
            (zettel-model-delete-group s "work/beta" 'trash)
            (should-not (file-directory-p (expand-file-name "work/beta" dir)))
            (should (= (plist-get (zettel-state s) :total) 1))
            (should (= (plist-get (zettel-state s) :trash) 1))
            (should (zettel-model-undo s))
            (should (= (plist-get (zettel-state s) :total) 2))
            (should (= (plist-get (zettel-state s) :trash) 0))
            ;; 4. Global `#tag` rename `#old` -> `#new/topic` cascades subtags and skips inline code:
            (should (= (zettel-model-rename-tag s "#old" "#new/topic") 2))
            (let ((tlist (mapcar (lambda (r) (plist-get r :tag))
                                 (plist-get (zettel-state s) :tags))))
              (should-not (member "#old" tlist))
              (should (member "#new/topic" tlist))
              (should (member "#new/topic/sub" tlist)))
            (should (string-match-p "`#old/sub`" (zettel-model-body s c2)))
            ;; Global `#tag` delete strips `#new` without deleting notes, and `undo` restores it:
            (should (= (zettel-model-delete-tag s "#new") 2))
            (should-not (member "#new/topic"
                                (mapcar (lambda (r) (plist-get r :tag))
                                        (plist-get (zettel-state s) :tags))))
            (should (= (plist-get (zettel-state s) :total) 2))
            (should (zettel-model-undo s))
            (should (member "#new/topic/sub"
                            (mapcar (lambda (r) (plist-get r :tag))
                                    (plist-get (zettel-state s) :tags))))
            ;; Batch card tag modification on `[c1 c2]`:
            (zettel-model-modify-tags s (list c1 c2) '("#batch") '("#keep"))
            (dolist (cid (list c1 c2))
              (let ((c (seq-find (lambda (x) (equal (plist-get x :id) cid))
                                 (plist-get (zettel-state s) :cards))))
                (should (member "#batch" (plist-get c :tags)))
                (should-not (member "#keep" (plist-get c :tags)))))
            ;; 5. Hide group `work/beta` from `All Notes` -> excluded in `'all`, kept in `GROUPS`, persisted & undoable:
            (etaf-set-value (plist-get s :filter) 'all)
            (should (= (length (plist-get (zettel-state s) :visible-ids)) 2))
            (should (zettel-model-toggle-group-hidden s "work/beta"))
            (should (equal (plist-get (zettel-state s) :visible-ids) (list c1)))
            (should (= (plist-get (zettel-state s) :all-notes) 1))
            (should (= (plist-get (zettel-state s) :total) 2))
            (etaf-set-value (plist-get s :filter) (zettel-group-scope "work/beta"))
            (should (equal (plist-get (zettel-state s) :visible-ids) (list c2)))
            (etaf-set-value (plist-get s :filter) 'all)
            (should (zettel-model-undo s))
            (should (= (length (plist-get (zettel-state s) :visible-ids)) 2))
            (should (zettel-model-toggle-group-hidden s "work/beta")))
        (zettel-destroy s))
      ;; Reopening directory preserves `.zettel/prefs.eld` hidden group state:
      (let ((s2 (zettel-create :directory dir :seed nil)))
        (unwind-protect
            (progn
              (should (equal (plist-get (zettel-state s2) :hidden-groups)
                             '("work/beta")))
              (should (= (length (plist-get (zettel-state s2) :visible-ids)) 1)))
          (zettel-destroy s2))))))

(ert-deftest zettel-tests-backlink-refactor-batch-merge-checklist-sort-and-compile ()
  "Title rename refactors backlinks; checklists, marks, merge, orphans, sort & compile."
  (zettel-test--with-temp-dir dir
    (let ((s (zettel-create :directory dir :seed nil)))
      (unwind-protect
          (let* ((a (zettel-model-add s "# Original Concept\n\n- [ ] Step 1\n- [x] Step 2\n\n#core"))
                 (b (zettel-model-add s "# Consumer Card\n\nDepends on [[Original Concept]] and [[Original Concept|alias]].\n\n#app"))
                 (c (zettel-model-add s "# Lonely Orphan\n\nNo links in or out.")))
            ;; 1. Orphans count detects `c` alone (`a` and `b` are linked):
            (should (= (plist-get (zettel-state s) :orphans) 1))
            (etaf-set-value (plist-get s :filter) 'orphans)
            (should (equal (plist-get (zettel-state s) :visible-ids) (list c)))
            (etaf-set-value (plist-get s :filter) 'all)
            ;; 2. Checklist tally & in-place toggle + undo:
            (should (equal (zettel-model-toggle-checkbox s a) '(2 . 2)))
            (should (zettel-model-undo s))
            (let ((ca (seq-find (lambda (x) (equal (plist-get x :id) a))
                                (plist-get (zettel-state s) :cards))))
              (should (equal (plist-get ca :todo) '(1 . 2))))
            ;; 3. Rename `a`'s `# Title` -> automatically rewrites `b`'s `[[Original Concept]]`!
            (zettel-model-update-body
             s a "# Renamed Concept\n\n- [ ] Step 1\n- [x] Step 2\n\n#core")
            (let ((b-body (zettel-model-body s b)))
              (should (string-match-p "\\[\\[Renamed Concept\\]\\]" b-body))
              (should (string-match-p "\\[\\[Renamed Concept|alias\\]\\]" b-body)))
            ;; Single atomic `undo` reverts both `a`'s title and `b`'s wiki-links!
            (should (zettel-model-undo s))
            (should (string-match-p "\\[\\[Original Concept\\]\\]"
                                    (zettel-model-body s b)))
            ;; 4. Sort cycling (`updated` -> `created` -> `title` -> `links` -> `updated`):
            (should (eq (zettel-model-cycle-sort s) 'created))
            (should (eq (zettel-model-cycle-sort s) 'title))
            (should (equal (car (plist-get (zettel-state s) :visible-ids)) b))
            (should (eq (zettel-model-cycle-sort s) 'links))
            (should (eq (zettel-model-cycle-sort s) 'updated))
            ;; 5. Multi-select mark + compile manuscript + duplicate + merge + empty trash:
            (zettel-model-toggle-mark s a)
            (zettel-model-toggle-mark s c)
            (should (equal (plist-get (zettel-state s) :marked-ids) (list a c)))
            (let ((ms (zettel-model-compile-markdown s)))
              (should (string-match-p "Compiled Notes (2)" ms))
              (should (string-match-p "Original Concept" ms))
              (should (string-match-p "Lonely Orphan" ms)))
            (zettel-model-merge s (list c a))
            ;; Merging `a` into `c` redirects `b`'s link to `Lonely Orphan` and trashes `a`!
            (should (= (plist-get (zettel-state s) :trash) 1))
            (should (string-match-p "\\[\\[Lonely Orphan\\]\\]"
                                    (zettel-model-body s b)))
            (let ((dup-id (zettel-model-duplicate s c)))
              (should dup-id)
              (should (= (plist-get (zettel-state s) :total) 3)))
            (should (zettel-model-random-card s))
            (should (eq (plist-get (zettel-state s) :view) 'detail))
            (should (= (zettel-model-empty-trash s) 1))
            (should (= (plist-get (zettel-state s) :trash) 0))
            (should (zettel-model-undo s))
            (should (= (plist-get (zettel-state s) :trash) 1)))
        (zettel-destroy s)))))

(provide 'zettel-tests)
;;; zettel-tests.el ends here
