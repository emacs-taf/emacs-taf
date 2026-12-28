;;; etaf-doc-highlight.el --- Colour fenced code with Emacs' own faces  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A fenced code block names its language, and Emacs already knows how to read
;; that language: `font-lock' gives every token a face, whether it comes from a
;; major mode's keywords or from a tree-sitter grammar.  This module runs the
;; language's own mode over the block's text in a scratch buffer and turns the
;; resulting faces into runs, so the painter draws the same colours the source
;; buffer would show.
;;
;; Nothing here loads a third-party package: a language prefers its installed
;; Emacs major mode or ready Tree-sitter mode, and falls back to the built-in
;; lightweight lexical scanner in `etaf-doc-highlight-lex' when no mode is
;; available.  Shell sessions also highlight prompts, commands, flags and pipes
;; that `sh-mode' leaves unstyled.  Unknown languages and oversized blocks stay
;; plain code, never slowing the page.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf-doc-highlight-lex)

(defvar treesit-auto-install-grammar)
(defvar warning-minimum-level)
(declare-function treesit-parser-list "treesit.c" (&optional buffer language))
(declare-function tty-color-canonicalize "term/tty-colors" (color))
(declare-function tty-color-standard-values "term/tty-colors" (color))

(defconst etaf-doc-highlight--max-lines 400
  "Lines a code block may have and still be highlighted.
A page repaints after every keystroke, so a pasted file-long block is left in
one colour instead of turning typing into a fontification run.")

(defconst etaf-doc-highlight--max-chars 20000
  "Characters a code block may have and still be highlighted.")

(defconst etaf-doc-highlight--cache-size 256
  "Code blocks kept in the highlight cache.")

(defconst etaf-doc-highlight--max-buffers 6
  "Maximum reusable scratch mode buffers kept alive in interactive sessions.")

(defvar etaf-doc-highlight--cache (make-hash-table :test #'equal)
  "Highlighted runs keyed by language, text, and active appearance.")

(defvar etaf-doc-highlight--buffers (make-hash-table :test #'eq)
  "Reusable hidden scratch buffers keyed by major mode.")

(defvar etaf-doc-highlight--buffer-order nil
  "LRU-ordered list of major modes with live cached scratch buffers.")

(defconst etaf-doc-highlight-languages
  '(("elisp" . emacs-lisp-mode) ("emacs-lisp" . emacs-lisp-mode)
    ("el" . emacs-lisp-mode) ("lisp" . emacs-lisp-mode)
    ("common-lisp" . lisp-mode) ("clisp" . lisp-mode)
    ("scheme" . scheme-mode) ("clojure" . clojure-mode)
    ("python" . python-mode) ("python3" . python-mode)
    ("py" . python-mode) ("py3" . python-mode) ("pycon" . python-mode)
    ("javascript" . js-mode) ("js" . js-mode) ("mjs" . js-mode) ("cjs" . js-mode)
    ("jsx" . js-jsx-mode)
    ("typescript" . typescript-mode) ("ts" . typescript-mode)
    ("tsx" . tsx-ts-mode)
    ("json" . js-mode) ("jsonc" . js-mode) ("json5" . js-mode)
    ("c" . c-mode) ("h" . c-mode)
    ("cpp" . c++-mode) ("c++" . c++-mode) ("cxx" . c++-mode) ("cc" . c++-mode)
    ("objc" . objc-mode) ("java" . java-mode)
    ("csharp" . csharp-mode) ("cs" . csharp-mode)
    ("rust" . rust-mode) ("rs" . rust-mode)
    ("go" . go-mode) ("golang" . go-mode)
    ("ruby" . ruby-mode) ("rb" . ruby-mode)
    ("php" . php-mode) ("perl" . perl-mode) ("lua" . lua-mode)
    ("sh" . sh-mode) ("bash" . sh-mode) ("zsh" . sh-mode) ("shell" . sh-mode)
    ("console" . sh-mode) ("shell-session" . sh-mode)
    ("fish" . fish-mode) ("powershell" . powershell-mode) ("ps1" . powershell-mode)
    ("bat" . bat-mode) ("dos" . bat-mode) ("cmd" . bat-mode)
    ("awk" . awk-mode) ("asm" . asm-mode)
    ("sql" . sql-mode) ("yaml" . yaml-mode) ("yml" . yaml-mode)
    ("toml" . conf-toml-mode) ("ini" . conf-mode) ("conf" . conf-mode)
    ("properties" . conf-javaprop-mode) ("dotenv" . conf-unix-mode)
    ("env" . conf-unix-mode) ("nginx" . nginx-mode)
    ("http" . conf-colon-mode) ("http-message" . conf-colon-mode)
    ("xml" . nxml-mode) ("html" . html-mode) ("svg" . nxml-mode)
    ("css" . css-mode) ("scss" . scss-mode) ("less" . css-mode)
    ("markdown" . markdown-mode) ("md" . markdown-mode)
    ("org" . org-mode) ("diff" . diff-mode) ("patch" . diff-mode)
    ("make" . makefile-mode) ("makefile" . makefile-mode)
    ("dockerfile" . dockerfile-mode) ("docker" . dockerfile-mode)
    ("cmake" . cmake-mode)
    ("latex" . latex-mode) ("tex" . latex-mode)
    ("haskell" . haskell-mode) ("hs" . haskell-mode)
    ("kotlin" . kotlin-mode) ("kt" . kotlin-mode)
    ("swift" . swift-mode) ("scala" . scala-mode)
    ("erlang" . erlang-mode) ("elixir" . elixir-mode)
    ("ocaml" . tuareg-mode) ("vim" . vimrc-mode)
    ("zig" . zig-mode) ("nix" . nix-mode) ("dart" . dart-mode)
    ("groovy" . groovy-mode) ("svelte" . svelte-mode) ("vue" . vue-mode)
    ("graphql" . graphql-mode) ("gql" . graphql-mode)
    ("protobuf" . protobuf-mode) ("proto" . protobuf-mode)
    ("hcl" . hcl-mode) ("terraform" . terraform-mode))
  "Fence language names and the major mode that reads each one.
Only a mode whose library is already loaded or loadable is used; the entry
keeps the name a document writes, which is not always the mode's name.")

(defconst etaf-doc-highlight--ts-modes
  '(("rust" rust-ts-mode . rust) ("rs" rust-ts-mode . rust)
    ("go" go-ts-mode . go) ("golang" go-ts-mode . go)
    ("typescript" typescript-ts-mode . typescript)
    ("ts" typescript-ts-mode . typescript)
    ("tsx" tsx-ts-mode . tsx)
    ("javascript" js-ts-mode . javascript) ("js" js-ts-mode . javascript)
    ("jsx" tsx-ts-mode . tsx)
    ("json" json-ts-mode . json) ("jsonc" json-ts-mode . json)
    ("python" python-ts-mode . python) ("python3" python-ts-mode . python)
    ("py" python-ts-mode . python)
    ("yaml" yaml-ts-mode . yaml) ("yml" yaml-ts-mode . yaml)
    ("toml" toml-ts-mode . toml)
    ("bash" bash-ts-mode . bash) ("sh" bash-ts-mode . bash)
    ("c" c-ts-mode . c) ("cpp" c++-ts-mode . cpp) ("c++" c++-ts-mode . cpp)
    ("java" java-ts-mode . java)
    ("csharp" csharp-ts-mode . c-sharp) ("cs" csharp-ts-mode . c-sharp)
    ("css" css-ts-mode . css) ("html" html-ts-mode . html)
    ("dockerfile" dockerfile-ts-mode . dockerfile)
    ("docker" dockerfile-ts-mode . dockerfile)
    ("cmake" cmake-ts-mode . cmake)
    ("ruby" ruby-ts-mode . ruby) ("rb" ruby-ts-mode . ruby)
    ("php" php-ts-mode . php) ("elixir" elixir-ts-mode . elixir)
    ("lua" lua-ts-mode . lua))
  "Built-in Emacs 29+ Tree-sitter modes paired with their grammar symbols.")

(defconst etaf-doc-highlight--fallback-modes
  '(("tsx" . js-jsx-mode)
    ("typescript" . js-mode) ("ts" . js-mode)
    ("yaml" . conf-colon-mode) ("yml" . conf-colon-mode)
    ("nginx" . conf-space-mode))
  "Built-in fallback modes when neither classic nor Tree-sitter modes load.")

(defun etaf-doc-highlight--try-mode (mode)
  "Return MODE if it is callable or its library loads cleanly, else nil."
  (when mode
    (let ((library (intern (replace-regexp-in-string "-mode\\'" "" (symbol-name mode)))))
      (when (or (fboundp mode)
                (require mode nil t)
                (require library nil t))
        (and (fboundp mode) mode)))))

(defun etaf-doc-highlight--try-ts-mode (language)
  "Return a ready built-in Tree-sitter mode for LANGUAGE, or nil."
  (when-let* ((entry (assoc language etaf-doc-highlight--ts-modes))
              (mode (cadr entry))
              (ts-lang (cddr entry)))
    (when (and (fboundp 'treesit-ready-p)
               (treesit-ready-p ts-lang t))
      (etaf-doc-highlight--try-mode mode))))

(defun etaf-doc-highlight--mode (language)
  "Return the major mode that reads LANGUAGE, or nil when none is available.
Tries the primary classic mode, then an Emacs 29+ Tree-sitter mode only when
its grammar is ready, and finally any built-in syntax fallback."
  (when-let* ((language (and (stringp language) (downcase language))))
    (let* ((primary (cdr (assoc language etaf-doc-highlight-languages)))
           (primary-is-ts (and primary
                               (string-suffix-p "-ts-mode" (symbol-name primary)))))
      (or (and (not primary-is-ts)
               (etaf-doc-highlight--try-mode primary))
          (etaf-doc-highlight--try-ts-mode language)
          (etaf-doc-highlight--try-mode
           (cdr (assoc language etaf-doc-highlight--fallback-modes)))))))

(defconst etaf-doc-highlight-roles
  '((font-lock-keyword-face . keyword)
    (font-lock-builtin-face . builtin)
    (font-lock-string-face . string)
    (font-lock-doc-face . string)
    (font-lock-comment-face . comment)
    (font-lock-comment-delimiter-face . comment)
    (font-lock-function-name-face . function)
    (font-lock-function-call-face . function)
    (font-lock-variable-name-face . variable)
    (font-lock-variable-use-face . variable)
    (font-lock-property-name-face . variable)
    (font-lock-property-use-face . variable)
    (font-lock-type-face . type)
    (font-lock-constant-face . constant)
    (font-lock-number-face . constant)
    (font-lock-escape-face . constant)
    (font-lock-operator-face . keyword)
    (font-lock-preprocessor-face . preprocessor)
    (font-lock-warning-face . warning))
  "The token role each font-lock face paints.")

(defconst etaf-doc-highlight-palettes
  '((light . ((keyword . "#cf222e") (builtin . "#0550ae") (string . "#0a3069")
              (comment . "#57606a") (function . "#8250df") (variable . "#953800")
              (type . "#953800") (constant . "#0550ae") (preprocessor . "#953800")
              (warning . "#926000")))
    (dark . ((keyword . "#ff7b72") (builtin . "#79c0ff") (string . "#a5d6ff")
             (comment . "#8b949e") (function . "#d2a8ff") (variable . "#ffa657")
             (type . "#ffa657") (constant . "#79c0ff") (preprocessor . "#ffa657")
             (warning . "#e3b341"))))
  "Syntax colours a code block takes on a light and on a dark page.")

(defun etaf-doc-highlight-color (props dark)
  "Return the colour the run PROPS takes on a page of DARK appearance, or nil.
PROPS comes from `etaf-doc-highlight--face-props'; a run whose face has
no role answers nil, and its caller decides what to paint."
  (when-let* ((role (plist-get props :role))
              (palette (alist-get (if dark 'dark 'light)
                                  etaf-doc-highlight-palettes)))
    (alist-get role palette)))

(defun etaf-doc-highlight--normalize-color (color)
  "Return COLOR as `#rrggbb' or nil, avoiding batch 8-color quantization."
  (when (and (stringp color)
             (not (member color '("unspecified" "default"))))
    (cond
     ((string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" color)
      (downcase color))
     ((and (not (display-graphic-p))
           (require 'term/tty-colors nil t)
           (fboundp 'tty-color-standard-values))
      (let* ((canon (if (fboundp 'tty-color-canonicalize)
                        (tty-color-canonicalize color)
                      color))
             (rgb (tty-color-standard-values canon)))
        (if (and (consp rgb) (= (length rgb) 3))
            (format "#%02x%02x%02x"
                    (ash (nth 0 rgb) -8)
                    (ash (nth 1 rgb) -8)
                    (ash (nth 2 rgb) -8))
          color)))
     (t color))))

(defun etaf-doc-highlight--normalize-face (face)
  "Flatten Emacs FACE property into a list of face symbols and face plists.
Handles named symbols, anonymous attribute plists, nested lists, quoted
symbols `(quote FACE)', and legacy `(foreground-color . COLOR)' pairs."
  (cond
   ((null face) nil)
   ((symbolp face) (list face))
   ((and (consp face) (eq (car face) 'quote) (consp (cdr face)) (null (cddr face)))
    (etaf-doc-highlight--normalize-face (cadr face)))
   ((and (consp face) (eq (car face) 'foreground-color) (stringp (cdr face)))
    (list (list :foreground (cdr face))))
   ((and (consp face) (eq (car face) 'background-color) (stringp (cdr face)))
    (list (list :background (cdr face))))
   ((and (consp face) (keywordp (car face)))
    (list face))
   ((consp face)
    (let (acc)
      (dolist (item face)
        (setq acc (nconc acc (etaf-doc-highlight--normalize-face item))))
      acc))
   (t nil)))

(defun etaf-doc-highlight--face-role (face &optional visited)
  "Resolve semantic token role of FACE, walking its `:inherit' chain.
FACE may be a symbol, a face plist, or a list of them.  VISITED guards
against cyclic `:inherit' definitions."
  (cond
   ((null face) nil)
   ((and (consp face) (keywordp (car face)))
    (when-let* ((parent (plist-get face :inherit)))
      (unless (eq parent 'unspecified)
        (etaf-doc-highlight--face-role parent visited))))
   ((consp face)
    (cl-some (lambda (item) (etaf-doc-highlight--face-role item visited)) face))
   ((not (symbolp face)) nil)
   ((memq face visited) nil)
   ((cdr (assq face etaf-doc-highlight-roles)))
   ((facep face)
    (let ((parent (face-attribute face :inherit nil nil)))
      (unless (or (null parent) (eq parent 'unspecified))
        (etaf-doc-highlight--face-role parent (cons face visited)))))))

(defun etaf-doc-highlight--entry-attr (entry attr)
  "Read face attribute ATTR from normalized face ENTRY (symbol or plist)."
  (cond
   ((and (consp entry) (keywordp (car entry)))
    (plist-get entry attr))
   ((and (symbolp entry) (facep entry))
    (face-attribute entry attr nil t))
   (t nil)))

(defun etaf-doc-highlight--face-props (face)
  "Return the drawing props of FACE as an Ebox style plist.
Only what a text run can express is kept: colour, weight, slant, underline and
strike-through.  Accepts all Emacs `face' property forms including anonymous
plists and resolves `:role' through `:inherit'."
  (let* ((entries (etaf-doc-highlight--normalize-face face))
         (props nil))
    (when entries
      (when-let* ((role (etaf-doc-highlight--face-role entries)))
        (setq props (plist-put props :role role)))
      (when-let* ((raw-fg (cl-some (lambda (e)
                                     (let ((v (etaf-doc-highlight--entry-attr e :foreground)))
                                       (and (stringp v)
                                            (not (member v '("unspecified" "default")))
                                            v)))
                                   entries))
                  (fg (etaf-doc-highlight--normalize-color raw-fg)))
        (setq props (plist-put props :color fg)))
      (when-let* ((weight (cl-some (lambda (e)
                                     (let ((v (etaf-doc-highlight--entry-attr e :weight)))
                                       (and (memq v '(bold semi-bold extra-bold ultra-bold light))
                                            v)))
                                   entries)))
        (setq props (plist-put props :font-weight weight)))
      (when-let* ((slant (cl-some (lambda (e)
                                    (let ((v (etaf-doc-highlight--entry-attr e :slant)))
                                      (and (memq v '(italic oblique reverse-oblique reverse-italic))
                                           v)))
                                  entries)))
        (setq props (plist-put props :font-style slant)))
      (let ((underline (cl-some (lambda (e)
                                  (let ((v (etaf-doc-highlight--entry-attr e :underline)))
                                    (and v (not (memq v '(unspecified nil))))))
                                entries))
            (strike (cl-some (lambda (e)
                               (let ((v (etaf-doc-highlight--entry-attr e :strike-through)))
                                 (and v (not (memq v '(unspecified nil))))))
                             entries)))
        (cond
         ((and underline strike)
          (setq props (plist-put props :text-decoration-line '(underline line-through))))
         (underline
          (setq props (plist-put props :text-decoration-line '(underline))))
         (strike
          (setq props (plist-put props :text-decoration-line '(line-through)))))))
    props))

(defun etaf-doc-highlight--runs (text)
  "Return TEXT as runs of `(:text STRING :props PLIST)' by its faces.
The runs follow the face changes in order, so a stretch of one token stays one
run: a page of code is a handful of text nodes, not one per character."
  (let ((runs nil)
        (index 0)
        (end (length text))
        (face-cache (make-hash-table :test #'equal)))
    (while (< index end)
      (let* ((face (get-text-property index 'face text))
             (cached (gethash face face-cache 'miss))
             (props (if (eq cached 'miss)
                        (puthash face
                                 (etaf-doc-highlight--face-props face)
                                 face-cache)
                      cached))
             (next (or (next-single-property-change index 'face text end) end)))
        (when (> next index)
          (setq runs (etaf-doc-highlight--push-run
                      runs (substring-no-properties text index next) props)))
        (setq index next)))
    (etaf-doc-highlight--finish-runs runs)))

(defun etaf-doc-highlight--cache-key (lang plain-text)
  "Build appearance-sensitive cache key for LANG and PLAIN-TEXT."
  (list lang
        plain-text
        (frame-parameter nil 'background-mode)
        (and (facep 'default) (face-foreground 'default nil t))
        (and (facep 'font-lock-keyword-face)
             (face-foreground 'font-lock-keyword-face nil t))))

(defun etaf-doc-highlight--clear-buffers ()
  "Kill all cached highlight scratch buffers and clear the pool."
  (maphash (lambda (_mode buf)
             (when (buffer-live-p buf)
               (kill-buffer buf)))
           etaf-doc-highlight--buffers)
  (clrhash etaf-doc-highlight--buffers)
  (setq etaf-doc-highlight--buffer-order nil))

(add-hook 'kill-emacs-hook #'etaf-doc-highlight--clear-buffers)

(defun etaf-doc-highlight-code (language text)
  "Return runs colouring TEXT as LANGUAGE, or nil when it cannot be coloured.
The answer is a list of `(:text STRING :props PLIST)' covering TEXT in order,
with PLIST an Ebox style plist; nil means paint the block in one colour."
  (when (and (stringp text)
             (stringp language)
             (<= (length text) etaf-doc-highlight--max-chars)
             (<= (cl-count ?\n text) etaf-doc-highlight--max-lines))
    (let* ((lang (downcase language))
           (plain-text (substring-no-properties text))
           (key (etaf-doc-highlight--cache-key lang plain-text))
           (cached (gethash key etaf-doc-highlight--cache 'miss)))
      (if (not (eq cached 'miss))
          cached
        (let* ((res (etaf-doc-highlight--compute lang plain-text))
               (errored (eq res 'etaf-doc-highlight--error))
               (runs (unless errored res)))
          (unless errored
            (when (> (hash-table-count etaf-doc-highlight--cache)
                     etaf-doc-highlight--cache-size)
              (clrhash etaf-doc-highlight--cache))
            (puthash key runs etaf-doc-highlight--cache))
          runs)))))

(defun etaf-doc-highlight--ts-shell-p ()
  "Return non-nil when the current buffer is a Tree-sitter mode with no parser."
  (and (string-suffix-p "-ts-mode" (symbol-name major-mode))
       (or (not (fboundp 'treesit-parser-list))
           (null (treesit-parser-list)))))

(defun etaf-doc-highlight--create-mode-buffer (mode)
  "Create and initialize a hidden scratch buffer in MODE, or return nil."
  (let ((buf (generate-new-buffer (format " *etaf-doc-md-hl-%s*" mode)))
        (inhibit-message t)
        (message-log-max nil)
        (warning-minimum-level :emergency)
        (mode-ok nil))
    (with-current-buffer buf
      (setq-local buffer-undo-list t)
      (condition-case err
          (let ((treesit-auto-install-grammar 'never))
            (delay-mode-hooks (funcall mode))
            (setq mode-ok (and (not (eq major-mode 'fundamental-mode))
                               (not (etaf-doc-highlight--ts-shell-p)))))
        (error (setq mode-ok (and err nil))))
      (if mode-ok
          (progn
            (setq-local font-lock-verbose nil)
            (set-buffer-modified-p nil)
            buf)
        (kill-buffer buf)
        nil))))

(defun etaf-doc-highlight--evict-buffers ()
  "Keep cached highlight buffers within `etaf-doc-highlight--max-buffers'."
  (while (> (length etaf-doc-highlight--buffer-order)
            etaf-doc-highlight--max-buffers)
    (let* ((oldest (car (last etaf-doc-highlight--buffer-order)))
           (old-buf (gethash oldest etaf-doc-highlight--buffers)))
      (setq etaf-doc-highlight--buffer-order
            (delq oldest etaf-doc-highlight--buffer-order))
      (remhash oldest etaf-doc-highlight--buffers)
      (when (buffer-live-p old-buf)
        (kill-buffer old-buf)))))

(defun etaf-doc-highlight--buffer (mode)
  "Return a live hidden scratch buffer initialized in MODE, or nil.
In interactive sessions caches up to `etaf-doc-highlight--max-buffers' LRU
buffers; in batch mode creates a temporary buffer for the caller to kill."
  (if noninteractive
      (etaf-doc-highlight--create-mode-buffer mode)
    (let ((existing (gethash mode etaf-doc-highlight--buffers)))
      (if (and (buffer-live-p existing)
               (with-current-buffer existing
                 (and (not (eq major-mode 'fundamental-mode))
                      (not (etaf-doc-highlight--ts-shell-p)))))
          (progn
            (setq etaf-doc-highlight--buffer-order
                  (cons mode (delq mode etaf-doc-highlight--buffer-order)))
            existing)
        (when (buffer-live-p existing)
          (remhash mode etaf-doc-highlight--buffers)
          (setq etaf-doc-highlight--buffer-order
                (delq mode etaf-doc-highlight--buffer-order))
          (kill-buffer existing))
        (when-let* ((buf (etaf-doc-highlight--create-mode-buffer mode)))
          (puthash mode buf etaf-doc-highlight--buffers)
          (setq etaf-doc-highlight--buffer-order
                (cons mode (delq mode etaf-doc-highlight--buffer-order)))
          (etaf-doc-highlight--evict-buffers)
          buf)))))

(defvar-local etaf-doc-highlight--last-text nil
  "Last source text fontified in this scratch highlight buffer.")

(defun etaf-doc-highlight--line-prefix (old new)
  "Return the line-start index of the first difference between OLD and NEW."
  (let* ((common (min (length old) (length new)))
         (cmp (compare-strings old 0 common new 0 common))
         (diff (if (eq cmp t) common (1- (abs cmp)))))
    (if (<= diff 0)
        0
      (let ((nl (cl-position ?\n new :from-end t :end diff)))
        (if nl (1+ nl) 0)))))

(defun etaf-doc-highlight--fontify-buffer (buf text)
  "Fontify TEXT inside scratch buffer BUF and return highlight runs."
  (let ((inhibit-message t)
        (message-log-max nil)
        (warning-minimum-level :emergency))
    (with-current-buffer buf
      (widen)
      (let* ((inhibit-read-only t)
             (last etaf-doc-highlight--last-text)
             (prefix (if (and (stringp last)
                              (= (1- (point-max)) (length last)))
                         (etaf-doc-highlight--line-prefix last text)
                       0)))
        (if (> prefix 0)
            (let ((edit-pos (1+ prefix)))
              (delete-region edit-pos (point-max))
              (goto-char edit-pos)
              (insert (substring text prefix))
              (when (fboundp 'syntax-ppss-flush-cache)
                (syntax-ppss-flush-cache edit-pos))
              (condition-case nil
                  (let* ((ppss (and (fboundp 'syntax-ppss)
                                    (syntax-ppss edit-pos)))
                         (start (if (and ppss (or (nth 3 ppss) (nth 4 ppss))
                                         (integerp (nth 8 ppss)))
                                    (nth 8 ppss)
                                  edit-pos)))
                    (font-lock-ensure start (point-max))
                    (setq etaf-doc-highlight--last-text text)
                    (set-buffer-modified-p nil)
                    (etaf-doc-highlight--runs (buffer-string)))
                (error
                 (setq etaf-doc-highlight--last-text nil)
                 (set-buffer-modified-p nil)
                 'etaf-doc-highlight--error)))
          (delete-all-overlays)
          (erase-buffer)
          (insert text)
          (when (fboundp 'syntax-ppss-flush-cache)
            (syntax-ppss-flush-cache (point-min)))
          (condition-case nil
              (progn
                (font-lock-ensure)
                (setq etaf-doc-highlight--last-text text)
                (set-buffer-modified-p nil)
                (etaf-doc-highlight--runs (buffer-string)))
            (error
             (setq etaf-doc-highlight--last-text nil)
             (set-buffer-modified-p nil)
             'etaf-doc-highlight--error)))))))

(defun etaf-doc-highlight--compute (language text)
  "Return highlighted runs of TEXT as LANGUAGE, nil, or an error token."
  (let* ((lang (and (stringp language) (downcase language)))
         (mode (and lang (etaf-doc-highlight--mode lang)))
         (buf (and mode (etaf-doc-highlight--buffer mode)))
         (ephemeral (and buf noninteractive))
         (mode-res (unwind-protect
                       (when buf (etaf-doc-highlight--fontify-buffer buf text))
                     (when (and ephemeral (buffer-live-p buf))
                       (kill-buffer buf))))
         (fontify-err (eq mode-res 'etaf-doc-highlight--error))
         (runs
          (cond
           ((and mode-res (not fontify-err)) mode-res)
           ((when-let* ((spec (cdr (assoc lang etaf-doc-highlight--lex-specs))))
              (etaf-doc-highlight--lex spec text)))
           (fontify-err 'etaf-doc-highlight--error)
           (t nil))))
    (if (and (consp runs) (member lang etaf-doc-highlight--shell-langs))
        (etaf-doc-highlight--enhance-shell runs)
      runs)))

(provide 'etaf-doc-highlight)

;;; etaf-doc-highlight.el ends here
