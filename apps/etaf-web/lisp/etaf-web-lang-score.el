;;; etaf-web-lang-score.el --- Content anchors & feature scorer for etaf-web-lang -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Layer 3 (deterministic content anchors) and Layer 4 (margin-gated weighted
;; feature scorer) for fenced code block language identification.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

;;; ---------------------------------------------------------------------------
;;; Layer 3: Deterministic high-precision content anchors
;;; ---------------------------------------------------------------------------

(defun etaf-web-lang--non-code-p (body)
  "Return non-nil when BODY is clearly non-code (keybindings, ASCII art, paths)."
  (let ((trimmed (string-trim body)))
    (or (string-empty-p trimmed)
        (< (length trimmed) 3)
        ;; Emacs keybinding notation like `C-x C-f /sudo::/etc/hosts' or `M-x ...'.
        (and (not (string-match-p "\n" trimmed))
             (string-match-p "\\`[CMS]-[a-zA-Z0-9-]" trimmed))
        ;; ASCII art diagrams with long repeated `===' / `---' / box borders.
        (and (string-match-p "===\\{3,\\}\\|---\\{5,\\}\\|\\+---\\+\\|[┌┐└┘├┤┬┴┼─│]\\{4,\\}" trimmed)
             (not (string-match-p "^\\(?:diff --git\\|--- a/\\|SELECT \\|CREATE \\)" trimmed)))
        ;; Short single-line plain file path or prose (`~/.emacs or ~/.emacs.d/init.el').
        (and (not (string-match-p "\n" trimmed))
             (string-match-p
              "\\`\\(?:[$%][ \t]+\\)?[~./a-zA-Z0-9_-]+ or [~./a-zA-Z0-9_-]+\\'"
              trimmed)))))

(defun etaf-web-lang--shebang-lang (body)
  "Return canonical language from a leading `#!' shebang line, or nil."
  (when (string-match
         "\\`#![ \t]*\\(?:/usr/bin/env[ \t]+\\(?:-S[ \t]+\\)?\\|/[^ \t\n]*/\\)\\([a-zA-Z0-9_.-]+\\)"
         body)
    (let ((interp (downcase (match-string 1 body))))
      (cond
       ((string-prefix-p "python" interp) "python")
       ((equal interp "bash") "bash")
       ((member interp '("sh" "dash" "ash" "ksh")) "sh")
       ((equal interp "zsh") "zsh")
       ((equal interp "fish") "fish")
       ((member interp '("node" "nodejs" "deno" "bun")) "js")
       ((string-prefix-p "ruby" interp) "ruby")
       ((string-prefix-p "perl" interp) "perl")
       ((string-prefix-p "php" interp) "php")
       ((string-prefix-p "lua" interp) "lua")
       ((member interp '("awk" "gawk" "mawk")) "awk")
       ((equal interp "pwsh") "powershell")
       (t nil)))))

(defun etaf-web-lang--valid-json-p (trimmed)
  "Return non-nil when TRIMMED is a valid JSON object or array literal."
  (and (>= (length trimmed) 6)
       (or (and (string-prefix-p "{" trimmed) (string-suffix-p "}" trimmed)
                (string-match-p "\"[^\"]+\"[ \t]*:" trimmed))
           (and (string-prefix-p "[" trimmed) (string-suffix-p "]" trimmed)
                (string-match-p "[{\"]" trimmed)))
       (fboundp 'json-parse-string)
       (condition-case _err
           (progn (ignore (json-parse-string trimmed)) t)
         (json-parse-error nil))))

(defun etaf-web-lang--balanced-parens-p (text)
  "Return non-nil when TEXT has balanced parens outside strings/comments."
  (let ((depth 0)
        (opens 0)
        (in-str nil)
        (in-cmt nil)
        (esc nil)
        (i 0)
        (len (length text))
        (ok t))
    (while (and ok (< i len))
      (let ((ch (aref text i)))
        (cond
         (in-cmt (when (= ch ?\n) (setq in-cmt nil)))
         (in-str
          (cond
           (esc (setq esc nil))
           ((= ch ?\\) (setq esc t))
           ((= ch ?\") (setq in-str nil))))
         (t
          (cond
           ((= ch ?\;) (setq in-cmt t))
           ((= ch ?\") (setq in-str t))
           ((= ch ?\() (setq depth (1+ depth) opens (1+ opens)))
           ((= ch ?\))
            (setq depth (1- depth))
            (when (< depth 0) (setq ok nil)))))))
      (setq i (1+ i)))
    (and ok (> opens 0) (= depth 0) (not in-str))))

(defun etaf-web-lang--shell-command-p (body)
  "Return non-nil when BODY is a shell prompt session or CLI invocation."
  (let* ((lines (cl-remove-if #'string-blank-p (split-string body "\n")))
         (first (and lines (string-trim (car lines)))))
    (when first
      (cond
       ;; Explicit `$ cmd' or `% cmd' shell prompt session.
       ((string-match-p "\\`[$%][ \t]+[a-zA-Z0-9_./~-]" first)
        t)
       ;; Short CLI invocation block (1..8 lines) starting with known CLI tool.
       ((and (<= (length lines) 8)
             (not (string-match-p "[{};]\\|\\bfunction \\|\\bdef \\|\\bfn \\|\\btype \\|\\bstruct " body))
             (string-match-p
              (concat
               "\\`\\(?:\\(?:sudo\\|doas\\)[ \t]+\\)?"
               "\\(?:git\\|cargo\\|rustup\\|rustc\\|npm\\|pnpm\\|yarn\\|npx\\|bun\\|deno\\|"
               "pip3?\\|uv\\|poetry\\|conda\\|brew\\|port\\|apt\\(?:-get\\)?\\|dnf\\|yum\\|"
               "pacman\\|yay\\|apk\\|nix\\(?:-env\\)?\\|flox\\|guix\\|emerge\\|zypper\\|"
               "pkg\\(?:_add\\|in\\|man\\)?\\|xbps-install\\|choco\\|scoop\\|winget\\|"
               "subscription-manager\\|docker\\|podman\\|kubectl\\|helm\\|terraform\\|"
               "curl\\|wget\\|make\\|cmake\\|ninja\\|python3?\\|pytest\\|node\\|ruby\\|gem\\|"
               "bundle\\|php\\|composer\\|emacs\\|emacsclient\\|jj\\|jjosh\\|rg\\|fd\\|"
               "systemctl\\|journalctl\\|chmod\\|chown\\|mkdir\\|export\\|tar\\|ssh\\|scp\\|rsync\\|pushd\\)"
               "\\(?:[ \t]+\\|\\'\\)"
               "\\|\\`go[ \t]+\\(?:get\\|run\\|build\\|test\\|install\\|mod\\|fmt\\|vet\\|doc\\)\\b")
              first))
        t)
       (t nil)))))

(defun etaf-web-lang--html-markup-p (trimmed)
  "Return non-nil when TRIMMED is standalone HTML markup (not JSX/CSS grammar)."
  (or (let ((case-fold-search t))
        (string-match-p "\\`<!doctype[ \t]+html\\b\\|\\`<html\\b" trimmed))
      (and (string-prefix-p "<" trimmed)
           (string-suffix-p ">" trimmed)
           ;; Exclude JS/TS/JSX modules & CSS value grammar (`<visual-box> = ...').
           (not (string-match-p "\\b\\(?:function\\|const\\|let\\|import\\|export\\|return\\)\\b" trimmed))
           (not (string-match-p "\\`<[a-z-]+>[ \t]*=" trimmed))
           (let ((case-fold-search t))
             (string-match-p
              "\\`<\\(?:div\\|span\\|p\\|a\\|ul\\|ol\\|li\\|nav\\|header\\|footer\\|main\\|article\\|section\\|form\\|input\\|button\\|table\\|tr\\|td\\|th\\|h[1-6]\\|img\\|script\\|style\\|link\\|meta\\|head\\|body\\|template\\|label\\|select\\|figure\\|pre\\|code\\)\\(?:[ \t\n/>]\\)"
              trimmed))
           (string-match-p "</[a-zA-Z][a-zA-Z0-9-]*>\\|/>\\'" trimmed))))

(defun etaf-web-lang--detect-anchor (body)
  "Layer 3: detect unmistakable language via deterministic content anchors."
  (let ((trimmed (string-trim body)))
    (cond
     ((etaf-web-lang--shebang-lang trimmed))
     ;; Python interactive REPL (`>>> ...').
     ((string-match-p "\\`>>>[ \t]+\\S-" trimmed)
      "python")
     ;; Unified diff.
     ((or (string-match-p "^diff --git " trimmed)
          (and (string-match-p "^--- " trimmed)
               (string-match-p "^\\+\\+\\+ " trimmed)
               (string-match-p "^@@ " trimmed)))
      "diff")
     ;; HTTP wire message.
     ((and (string-match-p
            "\\`\\(?:\\(?:GET\\|POST\\|PUT\\|PATCH\\|DELETE\\|HEAD\\|OPTIONS\\)[ \t]+/[^ \t\n]*[ \t]+HTTP/[12]\\|HTTP/[12]\\(?:\\.[01]\\)?[ \t]+[1-5][0-9][0-9]\\)"
            trimmed)
           (string-match-p "\n[A-Za-z][A-Za-z0-9-]+:[ \t]+" trimmed))
      "http")
     ;; Valid JSON object or array.
     ((etaf-web-lang--valid-json-p trimmed)
      "json")
     ;; Dockerfile.
     ((and (string-match-p "^FROM[ \t]+[^ \t\n]+" trimmed)
           (string-match-p "^\\(?:RUN\\|COPY\\|ADD\\|WORKDIR\\|ENV\\|EXPOSE\\|CMD\\|ENTRYPOINT\\|ARG\\)[ \t]+" trimmed))
      "dockerfile")
     ;; Makefile.
     ((or (string-match-p "^\\.PHONY:" trimmed)
          (and (string-match-p "^[A-Za-z0-9_./%-]+:[ \t]*[^\n]*\n\t" trimmed)
               (not (string-match-p "[{}]" trimmed))))
      "makefile")
     ;; Emacs Lisp / Common Lisp S-expressions.
     ((and (string-match-p "\\`\\(?:;[^\n]*\n[ \t]*\\)*(" trimmed)
           (etaf-web-lang--balanced-parens-p trimmed)
           (or (string-match-p
                "(\\(?:defun\\|defvar\\|defcustom\\|defconst\\|defmacro\\|cl-defun\\|setq\\|setq-default\\|add-hook\\|add-to-list\\|load\\|autoload\\|use-package\\|require\\|provide\\|global-set-key\\|keymap-set\\|define-key\\|with-eval-after-load\\|set-face-\\(?:background\\|foreground\\|attribute\\)\\|custom-set-\\(?:variables\\|faces\\)\\|let\\*?\\|progn\\|when-let\\*?\\|if-let\\*?\\|dolist\\|interactive\\|ert-deftest\\|defparameter\\|defclass\\|in-package\\)\\(?:[ \t\n)]\\)"
                trimmed)))
      (if (string-match-p "(\\(?:defparameter\\|defclass\\|in-package\\)\\b" trimmed)
          "lisp"
        "elisp"))
     ;; XML / SVG.
     ((let ((case-fold-search t))
        (string-match-p "\\`<\\?xml\\b\\|\\`<svg\\b" trimmed))
      "xml")
     ;; Standalone HTML or JSX snippet.
     ((etaf-web-lang--html-markup-p trimmed)
      (if (string-match-p "\\b\\(?:className\\|htmlFor\\|onClick\\|onChange\\|onSubmit\\)=" trimmed)
          "jsx"
        "html"))
     ;; SQL statements.
     ((and (not (string-match-p "[{}]" trimmed))
           (let ((case-fold-search t))
             (string-match-p
              (concat
               "\\`\\(?:--[^\n]*\n\\|[ \t\n]\\)*"
               "\\(?:SELECT\\b[^;]+\\bFROM\\b\\|"
               "SELECT[ \t]+\\(?:json_object\\|json_array\\|count\\|sum\\|avg\\|min\\|max\\|coalesce\\|version\\)("
               "\\|INSERT[ \t]+INTO\\b\\|"
               "UPDATE[ \t]+[a-zA-Z0-9_.\"`]+[ \t]+SET\\b\\|"
               "DELETE[ \t]+FROM\\b\\|"
               "CREATE[ \t]+\\(?:OR[ \t]+REPLACE[ \t]+\\)?\\(?:TABLE\\|VIEW\\|INDEX\\|DATABASE\\|SCHEMA\\|FUNCTION\\|TRIGGER\\)\\b\\|"
               "ALTER[ \t]+TABLE\\b\\|"
               "DROP[ \t]+\\(?:TABLE\\|VIEW\\|INDEX\\|DATABASE\\)\\b\\|"
               "WITH[ \t]+[a-zA-Z0-9_]+[ \t]+AS[ \t]*(\\|"
               "WAIT[ \t]+FOR[ \t]+LSN\\b\\)")
              trimmed)))
      "sql")
     ;; Bash script constructs (`if [[ ... ]]; then ... fi`).
     ((and (string-match-p "\\bif[ \t]+\\[\\[.+\\]\\];?[ \t\n]+then\\b" trimmed)
           (string-match-p "^[ \t]*fi\\b" trimmed))
      "bash")
     ;; Shell prompt sessions & CLI commands.
     ((etaf-web-lang--shell-command-p trimmed)
      "sh")
     ;; TOML / INI configuration.
     ((and (string-match-p "^\\[[a-zA-Z0-9_. \"-]+\\][ \t]*$" trimmed)
           (string-match-p "^[ \t]*[a-zA-Z0-9_.-]+[ \t]*=[ \t]*[^ \t\n]" trimmed)
           (not (string-match-p "[{};]" trimmed)))
      (if (string-match-p "^[ \t]*[a-zA-Z0-9_.-]+[ \t]*=[ \t]*\\(?:\"\\|\\[\\|true\\|false\\|[0-9]+\\(?:\\.[0-9]+\\)?[ \t]*$\\)" trimmed)
          "toml"
        "ini"))
     (t nil))))

;;; ---------------------------------------------------------------------------
;;; Layer 4: Margin-gated weighted feature scorer + weak page prior
;;; ---------------------------------------------------------------------------

(defun etaf-web-lang--count-matches (regexp text &optional cap)
  "Count non-overlapping matches of REGEXP in TEXT, capped at CAP (default 5)."
  (let ((limit (or cap 5))
        (count 0)
        (pos 0)
        (case-fold-search nil))
    (while (and (< count limit)
                (string-match regexp text pos))
      (setq count (1+ count)
            pos (max (1+ pos) (match-end 0))))
    count))

(defun etaf-web-lang--score-rules (body rules)
  "Sum weights in RULES `(REGEXP . WEIGHT)' that match BODY."
  (let ((score 0.0))
    (dolist (rule rules)
      (when (string-match-p (car rule) body)
        (setq score (+ score (cdr rule)))))
    score))

(defconst etaf-web-lang--go-rules
  '(("^package[ \t]+[a-z_][a-z0-9_]*" . 4.5)
    ("\\bfunc[ \t]+\\(?:([^)\n]+)[ \t]+\\)?[A-Za-z_][A-Za-z0-9_]*(" . 3.5)
    ("\\btype[ \t]+[A-Za-z_][A-Za-z0-9_]*[ \t]+\\(?:struct\\|interface\\)\\b" . 4.0)
    ("\\btype[ \t]+[A-Z][A-Za-z0-9_]*[ \t]+\\(?:\\[\\|float64\\|float32\\|int\\|uint\\|string\\|byte\\|rune\\|func\\)" . 3.5)
    (":=" . 2.5)
    ("\\bdefer[ \t]+" . 2.5)
    ("\\bchan\\b\\|<-[ \t]*[a-zA-Z_]" . 2.5)
    ("\\bfmt\\.[A-Z]\\|\\bos\\.[A-Z]\\|\\bhttp\\.[A-Z]\\|\\bruntime\\.[A-Z]" . 3.0)
    ("\\berr[ \t]*!=[ \t]*nil\\b" . 3.0)
    ("\\binterface{}" . 3.0)
    ("^import[ \t]+(\\|^import[ \t]+\\(?:_[ \t]+\\)?\"" . 3.5)
    ("^\\(?:var\\|const\\)[ \t]+(" . 3.5)
    ("\\bvar[ \t]+_[ \t]+[A-Za-z0-9_.]+[ \t]*=" . 3.5)
    ("\\bvar[ \t]+[a-zA-Z_][a-zA-Z0-9_]*[ \t]+\\(?:int\\|bool\\|string\\|byte\\|error\\|float64\\)\\b" . 2.5)
    ("\\bmap\\[" . 2.5)
    ("\\[\\]\\(?:byte\\|int\\|string\\|rune\\|float64\\)" . 2.5)
    ("&[A-Z][A-Za-z0-9_]*{" . 2.5)
    ("\\b\\(?:make\\|append\\|cap\\|len\\)(" . 1.5)
    ("\\bfor[ \t]+[^;{\n]+:=[ \t]*range\\b" . 3.5)
    ("\\bgo[ \t]+\\(?:func(\\|[a-zA-Z_][a-zA-Z0-9_.]*(\\)\\b" . 3.0)
    ("\\b\\(?:string\\|int\\|int64\\|uint\\|byte\\|rune\\|bool\\|error\\)\\b" . 0.8)
    ("\\b\\(?:def\\|fn\\|class\\|self\\.\\|function\\)\\b" . -3.0))
  "Weighted feature rules for Go.")

(defconst etaf-web-lang--rust-rules
  '(("\\b\\(?:pub[ \t]+\\)?\\(?:async[ \t]+\\)?fn[ \t]+[a-z_][a-z0-9_]*" . 3.5)
    ("\\blet[ \t]+mut[ \t]+" . 3.5)
    ("\\bimpl\\(?:<[^>\n]+>\\)?[ \t]+[A-Z]" . 3.5)
    ("\\bpub[ \t]+\\(?:struct\\|enum\\|trait\\|mod\\|type\\|const\\)[ \t]+" . 3.5)
    ("\\buse[ \t]+[a-z_][a-z0-9_]*::" . 3.5)
    ("\\b\\(?:println\\|eprintln\\|format\\|vec\\|assert_eq\\|assert\\|panic\\|dbg\\)!" . 3.5)
    ("#\\[\\(?:derive\\|cfg\\|test\\|allow\\|inline\\)" . 3.5)
    ("->[ \t]*\\(?:Result\\|Option\\|Self\\|bool\\|usize\\|i32\\|u32\\|u64\\|String\\|Vec\\|&\\)" . 3.0)
    ("&\\(?:mut[ \t]+\\)?\\(?:self\\|str\\|\\[\\)" . 2.5)
    ("\\bmatch[ \t]+[^({\n]+{" . 2.5)
    ("::[a-zA-Z_]" . 1.2)
    ("\\b\\(?:func\\|def\\|function\\)\\b\\|:=" . -3.0))
  "Weighted feature rules for Rust.")

(defconst etaf-web-lang--python-rules
  '(("^[ \t]*\\(?:async[ \t]+\\)?def[ \t]+[a-zA-Z_][a-zA-Z0-9_]*(" . 4.0)
    ("^[ \t]*class[ \t]+[A-Z][a-zA-Z0-9_]*\\(?:([^)\n]*)\\)?:" . 3.5)
    ("^[ \t]*from[ \t]+[a-zA-Z0-9_.]+[ \t]+import[ \t]+" . 3.5)
    ("^[ \t]*import[ \t]+[a-zA-Z_][a-zA-Z0-9_.]*\\(?:[ \t]+as[ \t]+\\|[ \t]*$\\)" . 2.5)
    ("\\belif\\b" . 3.0)
    ("\\bself\\.[a-zA-Z_]" . 3.0)
    ("if[ \t]+__name__[ \t]*==[ \t]*['\"]__main__['\"]:" . 4.5)
    ("^[ \t]*@[a-zA-Z_][a-zA-Z0-9_.]*\\(?:(\\|[ \t]*$\\)" . 2.0)
    ("\\b\\(?:None\\|True\\|False\\)\\b" . 1.5)
    ("\\blambda[ \t]+[^:\n]+:" . 2.5)
    ("\\bprint(" . 1.5)
    ("{\\s-*$" . -2.5)
    ("\\b\\(?:func\\|fn\\|function\\|const\\|var\\)\\b" . -2.5))
  "Weighted feature rules for Python.")

(defconst etaf-web-lang--js-rules
  '(("\\b\\(?:export[ \t]+default[ \t]+\\|export[ \t]+\\)?\\(?:async[ \t]+\\)?function\\*?[ \t]+[A-Za-z_$][A-Za-z0-9_$]*[ \t]*(" . 3.0)
    ("\\b\\(?:const\\|let\\|var\\)[ \t]+[{[A-Za-z_$]" . 2.0)
    ("=>[ \t]*[{(\n]" . 2.5)
    ("\\bconsole\\.\\(?:log\\|error\\|warn\\|info\\)(" . 3.0)
    ("^[ \t]*import[ \t]+.+[ \t]+from[ \t]+['\"]" . 3.5)
    ("\\bmodule\\.exports\\b\\|\\brequire(['\"]" . 3.0)
    ("\\bdocument\\.\\(?:querySelector\\|getElementById\\|createElement\\)" . 3.0)
    ("\\b\\(?:useState\\|useEffect\\|useRef\\|useMemo\\|useCallback\\|useContext\\)(" . 3.5)
    ("===" . 1.5)
    ("\\b\\(?:def\\|fn\\|func\\|pub\\)\\b\\|:=" . -3.5)
    ("^[ \t]*#include\\b" . -4.0))
  "Weighted feature rules for JavaScript.")

(defconst etaf-web-lang--ts-rules
  '(("\\b\\(?:export[ \t]+\\)?interface[ \t]+[A-Z][A-Za-z0-9_]*" . 4.0)
    ("\\b\\(?:export[ \t]+\\)?type[ \t]+[A-Z][A-Za-z0-9_]*\\(?:<[^>\n]+>\\)?[ \t]*=" . 4.0)
    (":[ \t]*\\(?:string\\|number\\|boolean\\|void\\|unknown\\|never\\|any\\|Record<\\|Promise<\\|Array<\\)\\b" . 3.0)
    ("\\bas[ \t]+const\\b\\|\\breadonly[ \t]+[a-zA-Z_]" . 2.5)
    ("\\benum[ \t]+[A-Z][A-Za-z0-9_]*[ \t]*{" . 2.5))
  "Weighted feature rules for TypeScript annotations.")

(defconst etaf-web-lang--java-rules
  '(("\\bpublic[ \t]+\\(?:static[ \t]+\\)?\\(?:final[ \t]+\\)?\\(?:class\\|interface\\|enum\\|record\\)[ \t]+[A-Z]" . 4.0)
    ("\\bpublic[ \t]+static[ \t]+void[ \t]+main\\b" . 4.5)
    ("\\bSystem\\.out\\.print" . 4.0)
    ("^[ \t]*import[ \t]+java\\." . 4.0)
    ("@Override\\b" . 3.0))
  "Weighted feature rules for Java.")

(defconst etaf-web-lang--csharp-rules
  '(("^[ \t]*using[ \t]+System\\b" . 4.0)
    ("\\bConsole\\.Write" . 4.0)
    ("\\bpublic[ \t]+\\(?:async[ \t]+\\)?Task<" . 3.5)
    ("{\\s-*get;\\s-*set;\\s-*}" . 3.5))
  "Weighted feature rules for C#.")

(defconst etaf-web-lang--css-rules
  '(("^[ \t]*@\\(?:media\\|keyframes\\|import\\|layer\\|theme\\|supports\\|font-face\\|property\\)\\b" . 4.0)
    ("--[a-z][a-z0-9-]*:[ \t]*[^;\n]+;" . 3.5)
    ("[.#a-zA-Z*][^{}\n]\\{0,50\\}{[ \t\n]*[a-z-]+:[ \t]*[^;{}\n]+" . 3.0)
    ("\\b\\(?:function\\|func\\|def\\|fn\\|class\\|import\\|SELECT\\|struct\\)\\b" . -4.5))
  "Weighted feature rules for CSS.")

(defun etaf-web-lang--score-js-ts (body has-jsx)
  "Score JavaScript/JSX/TypeScript/TSX features in BODY; return `(LANG . SCORE)'."
  (let ((js (etaf-web-lang--score-rules body etaf-web-lang--js-rules))
        (ts (etaf-web-lang--score-rules body etaf-web-lang--ts-rules)))
    (cond
     ((and has-jsx (or (> (+ js ts) 2.5)
                       (string-match-p "\\`[ \t\n]*return[ \t]*(" body)))
      (cons (if (>= ts 3.0) "tsx" "jsx") (+ (max js 2.0) ts 2.5)))
     ((>= ts 3.0)
      (cons "ts" (+ js ts)))
     ((> js 0.0)
      (cons "js" js)))))

(defun etaf-web-lang--score-c-cpp (body)
  "Score C and C++ features in BODY; return `(LANG . SCORE)' or nil."
  (let ((c 0.0)
        (cpp 0.0))
    (when (string-match-p "^[ \t]*#include[ \t]*[<\"][^>\"\n]+[>\"]" body)
      (setq c (+ c 4.0) cpp (+ cpp 4.0)))
    (when (string-match-p "\\bint[ \t]+main[ \t]*(" body)
      (setq c (+ c 3.0) cpp (+ cpp 3.0)))
    (when (string-match-p "\\b\\(?:printf\\|fprintf\\|malloc\\|calloc\\|free\\|sizeof\\)(" body)
      (setq c (+ c 2.5)))
    (when (string-match-p "\\btypedef[ \t]+struct\\b" body)
      (setq c (+ c 3.5)))
    (when (string-match-p "\\bstd::[a-zA-Z_]" body) (setq cpp (+ cpp 4.5)))
    (when (string-match-p "\\btemplate[ \t]*<[^>\n]+>" body) (setq cpp (+ cpp 4.0)))
    (when (string-match-p "\\bnamespace[ \t]+[a-zA-Z_]" body) (setq cpp (+ cpp 3.0)))
    (when (string-match-p "\\bconstexpr\\b\\|\\bnullptr\\b\\|\\bstd::vector\\b" body)
      (setq cpp (+ cpp 3.5)))
    (cond
     ((> cpp c) (cons "cpp" cpp))
     ((and (> c 0.0) (>= c cpp)) (cons "c" c)))))

(defun etaf-web-lang--score-ruby-php (body)
  "Return score cells for Ruby and PHP in BODY."
  (let ((out nil)
        (rb 0.0)
        (php 0.0))
    (when (and (string-match-p "^[ \t]*def[ \t]+[a-z_][a-z0-9_?!]*" body)
               (string-match-p "^[ \t]*end\\b" body))
      (setq rb (+ rb 4.0)))
    (when (string-match-p "\\bdo[ \t]+|[a-z_]" body) (setq rb (+ rb 3.5)))
    (when (string-match-p "\\battr_\\(?:reader\\|writer\\|accessor\\)\\b" body) (setq rb (+ rb 4.0)))
    (when (string-match-p "\\belsif\\b" body) (setq rb (+ rb 3.5)))
    (when (string-match-p "^[ \t]*puts[ \t]+" body) (setq rb (+ rb 2.0)))
    (when (> rb 0.0) (push (cons "ruby" rb) out))
    (when (string-match-p "<\\?php\\b" body) (setq php (+ php 5.0)))
    (when (and (string-match-p "\\$[a-zA-Z_][a-zA-Z0-9_]*[ \t]*=" body)
               (string-match-p "->[a-zA-Z_]" body))
      (setq php (+ php 4.0)))
    (when (> php 0.0) (push (cons "php" php) out))
    out))

(defun etaf-web-lang--score-css-yaml (body)
  "Return score cells for CSS and YAML in BODY."
  (let* ((out nil)
         (prop-hits
          (etaf-web-lang--count-matches
           "\\b\\(?:display\\|margin\\|padding\\|color\\|background\\(?:-color\\)?\\|font-\\(?:size\\|family\\|weight\\)\\|border\\(?:-radius\\)?\\|flex\\|grid\\|position\\|width\\|height\\|align-items\\|justify-content\\|appearance\\|gap\\):[ \t]*[^;\n}]+"
           body 4))
         (css (+ (etaf-web-lang--score-rules body etaf-web-lang--css-rules)
                 (* 1.5 prop-hits))))
    (when (> css 0.0) (push (cons "css" css) out))
    (when (and (not (string-match-p "[{};]" body))
               (not (string-match-p "\\b\\(?:SELECT\\|FROM\\|HTTP/\\)\\b" body)))
      (let ((kv-lines (etaf-web-lang--count-matches
                       "^[ \t]*[a-zA-Z_][a-zA-Z0-9_.-]*:[ \t]*\\(?:[^ \t\n].*\\)?$"
                       body 6))
            (list-lines (etaf-web-lang--count-matches "^[ \t]*-[ \t]+[a-zA-Z0-9_\"']" body 4)))
        (when (and (>= kv-lines 3)
                   (or (>= list-lines 1)
                       (string-match-p "^  [a-zA-Z_][a-zA-Z0-9_.-]*:" body)
                       (string-match-p "\\`---[ \t]*\n" body)))
          (push (cons "yaml" (+ 2.5 (* 0.5 kv-lines) (* 0.5 list-lines))) out))))
    out))

(defun etaf-web-lang--score-all (body)
  "Return alist of `(LANG . SCORE)' from weighted syntax features in BODY."
  (let* ((scores nil)
         (semi-lines (etaf-web-lang--count-matches ";[ \t]*$" body 6))
         (has-jsx (and (string-match-p "<[A-Za-z][A-Za-z0-9.]*\\(?:[ \t\n/>]\\)" body)
                       (string-match-p "</[A-Za-z][A-Za-z0-9.]*>\\|/>" body)
                       (string-match-p "\\b\\(?:return\\|function\\|const\\|export\\)\\b" body)))
         (go (- (etaf-web-lang--score-rules body etaf-web-lang--go-rules)
                (if (>= semi-lines 3) 2.0 0.0)))
         (rust (etaf-web-lang--score-rules body etaf-web-lang--rust-rules))
         (py (- (etaf-web-lang--score-rules body etaf-web-lang--python-rules)
                (if (>= semi-lines 2) 3.5 0.0)))
         (java (etaf-web-lang--score-rules body etaf-web-lang--java-rules))
         (cs (etaf-web-lang--score-rules body etaf-web-lang--csharp-rules)))
    (when (> go 0.0) (push (cons "go" go) scores))
    (when (> rust 0.0) (push (cons "rust" rust) scores))
    (when (> py 0.0) (push (cons "python" py) scores))
    (when-let* ((cell (etaf-web-lang--score-js-ts body has-jsx)))
      (push cell scores))
    (when-let* ((cell (etaf-web-lang--score-c-cpp body)))
      (push cell scores))
    (when (> java 0.0) (push (cons "java" java) scores))
    (when (> cs 0.0) (push (cons "csharp" cs) scores))
    (dolist (cell (etaf-web-lang--score-ruby-php body))
      (push cell scores))
    (dolist (cell (etaf-web-lang--score-css-yaml body))
      (push cell scores))
    scores))

(defun etaf-web-lang--detect-scored (body page-prior)
  "Layer 4: pick language from BODY via margin-gated scoring and PAGE-PRIOR."
  (let ((scores (etaf-web-lang--score-all body)))
    (when (and page-prior (stringp page-prior))
      (let ((cell (or (assoc page-prior scores)
                      (and (equal page-prior "jsx") (assoc "js" scores))
                      (and (equal page-prior "tsx") (assoc "ts" scores)))))
        ;; Weak prior ONLY boosts a candidate with real syntax evidence (>= 2.0).
        (when (and cell (>= (cdr cell) 2.0))
          (setcdr cell (+ (cdr cell) 1.5)))))
    (setq scores (sort scores (lambda (a b) (> (cdr a) (cdr b)))))
    (let* ((top (car scores))
           (second (cadr scores))
           (best-score (if top (cdr top) 0.0))
           (second-score (if second (cdr second) 0.0)))
      (when (and top
                 (>= best-score 4.0)
                 (>= (- best-score second-score) 2.0)
                 (>= best-score (* 1.45 (max 0.5 second-score))))
        (car top)))))

(provide 'etaf-web-lang-score)
;;; etaf-web-lang-score.el ends here
