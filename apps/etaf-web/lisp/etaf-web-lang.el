;;; etaf-web-lang.el --- 4-layer code block language identification -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Four-layer confidence funnel for identifying fenced code block languages
;; when compiling HTML `<pre>'/`<code>' blocks into Markdown:
;;
;; 1. Ancestor DOM + multi-framework metadata (data-language, lang, class
;;    prefixes on `<code>', `<pre>' and 1..3 enclosing wrappers, bare known
;;    language classes, sibling language badges and filename headers).
;; 2. Canonical language normalization aligned with `etaf-doc-highlight'.
;; 3. High-precision deterministic content anchors (shebang, JSON parse,
;;    unified diff, HTTP wire message, Python REPL, Dockerfile, Makefile,
;;    Emacs Lisp / Lisp S-exprs, HTML/XML, SQL, Shell command sessions, TOML).
;; 4. Margin-gated weighted feature scorer with an optional weak page-level
;;    prior that only breaks ties when a snippet carries genuine syntax cues;
;;    falls back honestly to "text" rather than guessing on prose or output.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'etaf-web-lang-score)

;;; ---------------------------------------------------------------------------
;;; Canonical language tables & alias normalization (Layer 2)
;;; ---------------------------------------------------------------------------

(defconst etaf-web-lang--plain-tokens
  '("text" "plain" "plaintext" "none" "txt" "raw" "nohighlight" "no-highlight"
    "ascii" "art-ascii-art" "art-text" "output" "ansi")
  "Explicit plain-text markers that lock a code block to \"text\".")

(defconst etaf-web-lang--human-lang-codes
  '("en" "zh" "ja" "ko" "fr" "de" "es" "pt" "it" "ru" "ar" "hi" "nl" "sv"
    "pl" "tr" "vi" "th" "id" "uk" "cs" "da" "fi" "no" "nb" "nn" "el" "he"
    "ro" "hu" "bg" "sk" "sl" "hr" "sr" "ca" "eu" "gl" "fa" "ur" "bn" "ta")
  "ISO 639-1 human language prefixes ignored on HTML `lang' attributes.")

(defconst etaf-web-lang--aliases
  '(("python3" . "python") ("py3" . "python") ("py" . "python")
    ("pycon" . "python") ("ipython" . "python") ("ipy" . "python")
    ("shell-session" . "sh") ("shellsession" . "sh")
    ("sh-session" . "sh") ("bash-session" . "sh")
    ("shell-script" . "sh") ("shellscript" . "sh") ("terminal" . "sh")
    ("source-shell" . "sh") ("source-bash" . "bash")
    ("rs" . "rust") ("source-rust" . "rust")
    ("golang" . "go") ("source-go" . "go")
    ("mjs" . "js") ("cjs" . "js") ("ecmascript" . "js") ("source-js" . "js")
    ("source-ts" . "ts") ("source-tsx" . "tsx") ("source-jsx" . "jsx")
    ("c++" . "cpp") ("cxx" . "cpp") ("cc" . "cpp") ("hpp" . "cpp")
    ("c#" . "csharp") ("cs" . "csharp")
    ("objective-c" . "objc") ("objectivec" . "objc") ("obj-c" . "objc")
    ("text-html-basic" . "html") ("html+django" . "html")
    ("html+jinja" . "html") ("html+handlebars" . "html") ("xhtml" . "html")
    ("template" . "html")
    ("text-xml" . "xml")
    ("yml" . "yaml")
    ("docker" . "dockerfile")
    ("gnumake" . "makefile") ("mk" . "makefile")
    ("ps1" . "powershell") ("pwsh" . "powershell")
    ("dos" . "bat") ("cmd" . "bat") ("batch" . "bat")
    ("el" . "elisp") ("emacs-lisp" . "elisp")
    ("common-lisp" . "lisp") ("commonlisp" . "lisp") ("clisp" . "lisp")
    ("rb" . "ruby") ("kt" . "kotlin") ("hs" . "haskell")
    ("ml" . "ocaml") ("ex" . "elixir") ("erl" . "erlang")
    ("clj" . "clojure") ("cljs" . "clojure") ("scm" . "scheme")
    ("proto" . "protobuf") ("gql" . "graphql") ("tf" . "hcl")
    ("terraform" . "hcl") ("md" . "markdown") ("gfm" . "markdown")
    ("tex" . "latex") ("patch" . "diff") ("cfg" . "ini") ("dosini" . "ini")
    ("properties" . "ini") ("dotenv" . "conf") ("env" . "conf")
    ("postgresql" . "sql") ("postgres" . "sql") ("mysql" . "sql")
    ("sqlite" . "sql") ("plsql" . "sql") ("tsql" . "sql")
    ("plain" . "text") ("plaintext" . "text") ("none" . "text")
    ("txt" . "text") ("nohighlight" . "text") ("raw" . "text")
    ("text-plain" . "text"))
  "Normalization map from framework/lexer aliases to canonical fence names.")

(defconst etaf-web-lang--known-langs
  '("elisp" "emacs-lisp" "lisp" "scheme" "clojure"
    "python" "python3" "py" "pycon"
    "javascript" "js" "jsx" "mjs" "cjs"
    "typescript" "ts" "tsx"
    "json" "jsonc" "json5"
    "c" "cpp" "c++" "objc" "java" "csharp" "cs"
    "rust" "rs" "go" "golang" "ruby" "rb" "php" "perl" "lua"
    "sh" "bash" "zsh" "shell" "console" "shell-session" "fish" "powershell"
    "ps1" "bat" "batch" "dos"
    "sql" "yaml" "yml" "toml" "ini" "conf" "nginx" "hcl" "terraform"
    "xml" "html" "svg" "css" "scss" "less" "sass"
    "markdown" "md" "org" "diff" "patch" "make" "makefile"
    "dockerfile" "docker" "cmake" "latex" "tex"
    "haskell" "hs" "kotlin" "kt" "swift" "scala" "erlang" "elixir"
    "ocaml" "vim" "zig" "nix" "dart" "groovy" "svelte" "vue"
    "graphql" "gql" "protobuf" "proto" "http" "http-message"
    "abnf" "bnf" "ebnf" "awk" "asm" "wasm" "wat" "glsl" "wgsl" "solidity")
  "Whitelist of known programming/markup/config languages for bare class matching.")

(defconst etaf-web-lang--filename-exact
  '(("dockerfile" . "dockerfile")
    ("makefile" . "makefile") ("gnumakefile" . "makefile")
    ("cmakelists.txt" . "cmake")
    ("cargo.toml" . "toml") ("pyproject.toml" . "toml")
    ("go.mod" . "go") ("go.sum" . "text")
    ("package.json" . "json") ("tsconfig.json" . "jsonc")
    (".bashrc" . "bash") (".zshrc" . "zsh") (".profile" . "sh")
    (".gitignore" . "conf") (".editorconfig" . "ini")
    ("nginx.conf" . "nginx"))
  "Exact lowercased filenames mapped to canonical languages.")

(defconst etaf-web-lang--extension-map
  '(("el" . "elisp") ("lisp" . "lisp") ("cl" . "lisp") ("scm" . "scheme")
    ("clj" . "clojure") ("cljs" . "clojure")
    ("py" . "python") ("pyi" . "python")
    ("js" . "js") ("mjs" . "js") ("cjs" . "js") ("jsx" . "jsx")
    ("ts" . "ts") ("mts" . "ts") ("cts" . "ts") ("tsx" . "tsx")
    ("json" . "json") ("jsonc" . "jsonc")
    ("c" . "c") ("h" . "c") ("cpp" . "cpp") ("cc" . "cpp")
    ("cxx" . "cpp") ("hpp" . "cpp") ("hh" . "cpp")
    ("m" . "objc") ("mm" . "objc") ("java" . "java") ("cs" . "csharp")
    ("rs" . "rust") ("go" . "go") ("rb" . "ruby") ("php" . "php")
    ("pl" . "perl") ("pm" . "perl") ("lua" . "lua")
    ("sh" . "sh") ("bash" . "bash") ("zsh" . "zsh") ("fish" . "fish")
    ("ps1" . "powershell") ("bat" . "bat") ("cmd" . "bat")
    ("sql" . "sql") ("yaml" . "yaml") ("yml" . "yaml")
    ("toml" . "toml") ("ini" . "ini") ("cfg" . "ini") ("conf" . "conf")
    ("xml" . "xml") ("svg" . "xml") ("html" . "html") ("htm" . "html")
    ("css" . "css") ("scss" . "scss") ("less" . "less")
    ("md" . "markdown") ("markdown" . "markdown") ("org" . "org")
    ("diff" . "diff") ("patch" . "diff") ("mk" . "makefile")
    ("cmake" . "cmake") ("tex" . "latex")
    ("hs" . "haskell") ("kt" . "kotlin") ("kts" . "kotlin")
    ("swift" . "swift") ("scala" . "scala") ("erl" . "erlang")
    ("ex" . "elixir") ("exs" . "elixir") ("ml" . "ocaml") ("mli" . "ocaml")
    ("vim" . "vim") ("zig" . "zig") ("nix" . "nix") ("dart" . "dart")
    ("groovy" . "groovy") ("svelte" . "svelte") ("vue" . "vue")
    ("graphql" . "graphql") ("gql" . "graphql") ("proto" . "protobuf")
    ("tf" . "hcl") ("hcl" . "hcl") ("awk" . "awk") ("asm" . "asm")
    ("glsl" . "glsl") ("wgsl" . "wgsl") ("sol" . "solidity"))
  "Lowercased file extensions mapped to canonical languages.")

(defconst etaf-web-lang--wrapper-hint-classes
  '("hljs" "sourcecode" "highlight" "prism" "shiki" "code-block"
    "codeblock" "syntaxhighlighter" "mw-highlight" "chroma" "rouge")
  "Classes indicating a wrapper element is a syntax-highlighted code box.")

(defun etaf-web-lang--node-p (node)
  "Return non-nil when NODE is a DOM element cons cell."
  (and (consp node) (symbolp (car node))))

(defun etaf-web-lang--attr (node attr)
  "Return string attribute ATTR from DOM NODE, or nil."
  (when (etaf-web-lang--node-p node)
    (let ((val (dom-attr node attr)))
      (when (stringp val) val))))

(defun etaf-web-lang--class-list (node)
  "Return lowercased CSS class tokens of DOM NODE."
  (let ((cls (etaf-web-lang--attr node 'class)))
    (when (and cls (not (string-blank-p cls)))
      (split-string (downcase cls) "[ \t\n\r]+" t))))

(defun etaf-web-lang--clean-text (node)
  "Return collapsed plain text of DOM NODE."
  (string-trim
   (replace-regexp-in-string
    "[ \t\n\r]+" " "
    (cond
     ((stringp node) node)
     ((not (etaf-web-lang--node-p node)) "")
     (t (mapconcat #'etaf-web-lang--clean-text (dom-children node) " "))))))

(defun etaf-web-lang--normalize (raw)
  "Normalize RAW language identifier to a canonical tag, or nil if invalid."
  (when (stringp raw)
    (let* ((s (downcase (string-trim raw)))
           ;; Drop trailing line-highlight metadata (`ts {1,3}', `js;').
           (s (if (string-match "\\`\\([a-z0-9_+#.-]+\\)" s)
                  (match-string 1 s)
                ""))
           (s (replace-regexp-in-string "[.;:,]+\\'" "" s)))
      (when (and (not (string-empty-p s))
                 (<= (length s) 28))
        (cond
         ;; Strip `source-' / `text-' prefix from GitHub/TextMate scopes.
         ((string-prefix-p "source-" s)
          (let ((rest (substring s 7)))
            (or (cdr (assoc s etaf-web-lang--aliases))
                (cdr (assoc rest etaf-web-lang--aliases))
                rest)))
         ((string-prefix-p "text-" s)
          (or (cdr (assoc s etaf-web-lang--aliases))
              (let ((rest (substring s 5)))
                (when (member rest etaf-web-lang--known-langs)
                  (or (cdr (assoc rest etaf-web-lang--aliases)) rest)))))
         (t
          (or (cdr (assoc s etaf-web-lang--aliases)) s)))))))

(defun etaf-web-lang--from-filename (name)
  "Infer canonical language from filename or title string NAME, or nil."
  (when (and (stringp name) (not (string-blank-p name)) (<= (length name) 120))
    (let* ((trimmed (string-trim name))
           ;; Take last whitespace-delimited path token if there is a short label.
           (base (downcase (file-name-nondirectory
                            (replace-regexp-in-string "[ \t]+\\'" "" trimmed)))))
      (or (cdr (assoc base etaf-web-lang--filename-exact))
          (when (string-match "\\.[a-z0-9]+\\'" base)
            (let ((ext (substring base (1+ (match-beginning 0)))))
              (cdr (assoc ext etaf-web-lang--extension-map))))))))

(defun etaf-web-lang--human-lang-p (val)
  "Return non-nil when VAL looks like a BCP-47 human language tag (e.g. en-US)."
  (let ((low (downcase (string-trim (or val "")))))
    (or (member low etaf-web-lang--human-lang-codes)
        (and (string-match "\\`\\([a-z]\\{2\\}\\)-[a-z0-9-]+\\'" low)
             (member (match-string 1 low) etaf-web-lang--human-lang-codes)))))

(defun etaf-web-lang--build-parent-map (root)
  "Return `eq' hash-table mapping every DOM element under ROOT to its parent."
  (let ((map (make-hash-table :test #'eq)))
    (cl-labels
        ((walk (node)
           (when (etaf-web-lang--node-p node)
             (dolist (child (dom-children node))
               (when (etaf-web-lang--node-p child)
                 (puthash child node map)
                 (walk child))))))
      (walk root))
    map))

(defun etaf-web-lang--ancestors (node parent-map max-depth)
  "Return up to MAX-DEPTH enclosing wrapper elements above NODE via PARENT-MAP."
  (when parent-map
    (let ((cur (gethash node parent-map))
          (out nil)
          (depth 0))
      (while (and cur (< depth max-depth)
                  (not (memq (dom-tag cur) '(body html main article))))
        (push cur out)
        (setq cur (gethash cur parent-map)
              depth (1+ depth)))
      (nreverse out))))

;;; ---------------------------------------------------------------------------
;;; Layer 1: DOM & multi-framework metadata extraction
;;; ---------------------------------------------------------------------------

(defun etaf-web-lang--explicit-plain-node-p (node)
  "Return non-nil when DOM NODE explicitly marks plain text / ASCII art."
  (when (etaf-web-lang--node-p node)
    (let* ((dl (downcase (string-trim
                          (or (etaf-web-lang--attr node 'data-lang)
                              (etaf-web-lang--attr node 'data-language)
                              (etaf-web-lang--attr node 'data-code-lang)
                              ""))))
           (classes (etaf-web-lang--class-list node)))
      (or (member dl etaf-web-lang--plain-tokens)
          (cl-some
           (lambda (c)
             (or (member c etaf-web-lang--plain-tokens)
                 (and (string-match
                       "\\`\\(?:language-\\|lang-\\|highlight-\\|mw-highlight-lang-\\)\\([a-z0-9_-]+\\)\\'"
                       c)
                      (member (match-string 1 c) etaf-web-lang--plain-tokens))))
           classes)))))

(defun etaf-web-lang--extract-from-node (node is-code-or-pre)
  "Extract normalized language from DOM NODE's attributes/classes, or nil.
When IS-CODE-OR-PRE is non-nil, also checks HTML `lang' and bare known
language class names (such as Rustdoc's `<pre class=\"rust item-decl\">')."
  (when (etaf-web-lang--node-p node)
    (let ((found nil))
      ;; 1. Dedicated data-* language attributes.
      (dolist (attr '(data-lang data-language data-code-lang data-prism-lang
                                data-highlight data-syntax data-brush))
        (unless found
          (let ((v (etaf-web-lang--attr node attr)))
            (when (and v (not (string-blank-p v)))
              (let ((norm (etaf-web-lang--normalize v)))
                (when (and norm (not (equal norm "text")))
                  (setq found norm)))))))
      ;; 2. HTML `lang' attribute on `<pre>'/`<code>' (e.g. PyPI `<pre lang="python">').
      (when (and (not found) is-code-or-pre)
        (let ((v (etaf-web-lang--attr node 'lang)))
          (when (and v (not (string-blank-p v)) (not (etaf-web-lang--human-lang-p v)))
            (let ((norm (etaf-web-lang--normalize v)))
              (when (and norm (not (equal norm "text"))
                         (or (member (downcase (string-trim v)) etaf-web-lang--known-langs)
                             (member norm etaf-web-lang--known-langs)))
                (setq found norm))))))
      ;; 3. Class-list prefix patterns & bare language classes.
      (unless found
        (let* ((classes (etaf-web-lang--class-list node))
               (has-hl-marker (or is-code-or-pre
                                  (cl-some (lambda (c)
                                             (member c etaf-web-lang--wrapper-hint-classes))
                                           classes)))
               (rest classes))
          (while (and rest (not found))
            (let ((cls (pop rest)))
              (cond
               ;; `brush: js' split across two whitespace class tokens.
               ((and (equal cls "brush:") rest)
                (let ((norm (etaf-web-lang--normalize (car rest))))
                  (when (and norm (not (equal norm "text")))
                    (setq found norm))))
               ((string-match
                 "\\`\\(?:language-\\|lang-\\|mw-highlight-lang-\\|highlight-source-\\|highlight-text-\\|brush:\\|syntax-\\|code-lang-\\)\\([a-z0-9_+#.-]+\\)\\'"
                 cls)
                (let* ((raw (match-string 1 cls))
                       (norm (etaf-web-lang--normalize
                              (if (string-prefix-p "highlight-text-" cls)
                                  (concat "text-" raw)
                                raw))))
                  (when (and norm (not (equal norm "text")))
                    (setq found norm))))
               ;; Sphinx / Pygments `highlight-python3', `highlight-bash' (skip UI words).
               ((string-match "\\`highlight-\\([a-z0-9_+#.-]+\\)\\'" cls)
                (let* ((raw (match-string 1 cls))
                       (norm (etaf-web-lang--normalize raw)))
                  (when (and norm (not (equal norm "text"))
                             (or (member raw etaf-web-lang--known-langs)
                                 (member norm etaf-web-lang--known-langs)))
                    (setq found norm))))
               ;; Bare known language class on `<pre>'/`<code>' or highlighted wrapper.
               ((and has-hl-marker
                     (member cls etaf-web-lang--known-langs))
                (let ((norm (etaf-web-lang--normalize cls)))
                  (when (and norm (not (equal norm "text")))
                    (setq found norm)))))))))
      ;; 4. Filename attributes (`data-filename', `data-file', `data-title', `title').
      (unless found
        (dolist (attr '(data-filename data-file data-title title))
          (unless found
            (let ((v (etaf-web-lang--attr node attr)))
              (when v
                (let ((by-file (etaf-web-lang--from-filename v)))
                  (when (and by-file (not (equal by-file "text")))
                    (setq found by-file))))))))
      found)))

(defun etaf-web-lang--extract-from-wrapper-siblings (wrapper pre-node)
  "Inspect sibling language badges or captions inside WRAPPER for PRE-NODE."
  (when (etaf-web-lang--node-p wrapper)
    (let ((found nil))
      (dolist (child (dom-children wrapper))
        (when (and (not found)
                   (etaf-web-lang--node-p child)
                   (not (eq child pre-node))
                   (not (eq (dom-tag child) 'pre)))
          (let* ((tag (dom-tag child))
                 (classes (etaf-web-lang--class-list child))
                 (lang-badge
                  (and (memq tag '(span div figcaption p header))
                       (or (eq tag 'figcaption)
                           (cl-some
                            (lambda (c)
                              (string-match-p
                               "\\`\\(?:lang\\|code-lang\\|language\\|code-title\\|filename\\|file-name\\|code-header\\)\\'"
                               c))
                            classes)))))
            (when lang-badge
              (let* ((txt (etaf-web-lang--clean-text child))
                     (low (downcase txt)))
                (cond
                 ((and (<= (length low) 20)
                       (member low etaf-web-lang--known-langs))
                  (let ((norm (etaf-web-lang--normalize low)))
                    (when (and norm (not (equal norm "text")))
                      (setq found norm))))
                 ((<= (length txt) 80)
                  (let ((by-file (etaf-web-lang--from-filename txt)))
                    (when (and by-file (not (equal by-file "text")))
                      (setq found by-file))))))))))
      found)))

(defun etaf-web-lang--from-dom (pre-node code-node parent-map)
  "Layer 1+2: return canonical language or `explicit-plain' from DOM, or nil."
  (let* ((ancestors (etaf-web-lang--ancestors pre-node parent-map 3))
         (nodes (delq nil (append (list code-node pre-node) ancestors)))
         (explicit-plain nil)
         (found nil))
    (dolist (n nodes)
      (when (and (not found) (not explicit-plain))
        (let ((is-cp (or (eq n code-node) (eq n pre-node))))
          (setq found (etaf-web-lang--extract-from-node n is-cp))
          (when (and (not found) (etaf-web-lang--explicit-plain-node-p n))
            (setq explicit-plain t)))))
    (when (and (not found) (not explicit-plain))
      (dolist (w (cl-subseq ancestors 0 (min 2 (length ancestors))))
        (unless found
          (setq found (etaf-web-lang--extract-from-wrapper-siblings w pre-node)))))
    (cond
     (found found)
     (explicit-plain 'explicit-plain)
     (t nil))))

;;; ---------------------------------------------------------------------------
;;; Page-level weak prior (computed once per page)
;;; ---------------------------------------------------------------------------

(defun etaf-web-lang--url-or-title-prior (base-url title)
  "Return weak page-level language hint from BASE-URL or TITLE, or nil."
  (let ((u (downcase (or base-url "")))
        (tstr (downcase (or title ""))))
    (cond
     ((or (string-match-p "go\\.dev/doc\\|golang\\.org" u)
          (string-match-p "\\beffective go\\b" tstr))
      "go")
     ((string-match-p "doc\\.rust-lang\\.org\\|docs\\.rs/" u) "rust")
     ((string-match-p "docs\\.python\\.org\\|docs\\.pytest\\.org" u) "python")
     ((string-match-p "gnu\\.org/software/emacs/manual/html_node/elisp" u) "elisp")
     ((string-match-p "typescriptlang\\.org/docs" u) "ts")
     ((string-match-p "react\\.dev/learn\\|react\\.dev/reference" u) "jsx")
     ((string-match-p "vuejs\\.org/guide\\|vuejs\\.org/api" u) "js")
     ((string-match-p "svelte\\.dev/docs" u) "svelte")
     ((string-match-p "w3\\.org/tr/css-" u) "css")
     (t nil))))

(defun etaf-web-lang--page-prior (root parent-map base-url title)
  "Return weak page-level language prior from explicit blocks or URL/TITLE."
  (let ((counts (make-hash-table :test #'equal))
        (total 0))
    (cl-labels
        ((walk (n)
           (when (etaf-web-lang--node-p n)
             (if (eq (dom-tag n) 'pre)
                 (let* ((code-node (cl-find-if
                                    (lambda (c) (and (etaf-web-lang--node-p c)
                                                     (eq (dom-tag c) 'code)))
                                    (dom-children n)))
                        (lang (etaf-web-lang--from-dom n code-node parent-map)))
                   (when (and (stringp lang)
                              (not (member lang '("text" "sh" "bash" "console" "json" "yaml" "toml"))))
                     (puthash lang (1+ (gethash lang counts 0)) counts)
                     (setq total (1+ total))))
               (dolist (c (dom-children n)) (walk c))))))
      (walk root))
    (let ((best nil)
          (best-n 0))
      (maphash (lambda (k v)
                 (when (> v best-n) (setq best k best-n v)))
               counts)
      (if (and best (>= best-n 2) (>= (/ (float best-n) (max 1 total)) 0.60))
          best
        (etaf-web-lang--url-or-title-prior base-url title)))))

;;; ---------------------------------------------------------------------------
;;; Public entry for etaf-web-compile
;;; ---------------------------------------------------------------------------

(defun etaf-web-lang--detect (pre-node code-node body parent-map page-prior)
  "Identify canonical language for PRE-NODE / CODE-NODE holding BODY.
Runs the 4-layer funnel (DOM metadata -> alias normalization -> deterministic
content anchors -> margin-gated feature scoring with weak PAGE-PRIOR), falling
back to \"text\" when uncertain."
  (let ((dom-res (etaf-web-lang--from-dom pre-node code-node parent-map)))
    (cond
     ((eq dom-res 'explicit-plain) "text")
     ((stringp dom-res) dom-res)
     ((etaf-web-lang--non-code-p body) "text")
     ((etaf-web-lang--detect-anchor body))
     ((etaf-web-lang--detect-scored body page-prior))
     (t "text"))))

(provide 'etaf-web-lang)
;;; etaf-web-lang.el ends here
