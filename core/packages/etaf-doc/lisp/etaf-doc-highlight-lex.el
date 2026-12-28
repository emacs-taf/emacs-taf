;;; etaf-doc-highlight-lex.el --- Built-in lexical highlighter fallback & shell enhancer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Zero-dependency lightweight lexical scanner used by `etaf-doc-highlight'
;; when no Emacs major mode or Tree-sitter grammar is installed for a fenced
;; language, plus a shell CLI enhancer that highlights prompts, commands, flags
;; and pipes in unstyled `sh-mode' spans.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defun etaf-doc-highlight--word-set (words)
  "Build an `equal' hash-table set from space-separated WORDS string."
  (let ((tbl (make-hash-table :test #'equal)))
    (dolist (w (split-string words "[ \t\n]+" t))
      (puthash w t tbl))
    tbl))

(defconst etaf-doc-highlight--lex-specs
  (let* ((go-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :strings '(double backtick char) :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var")
                :types (etaf-doc-highlight--word-set
                        "any bool byte comparable complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr")
                :constants (etaf-doc-highlight--word-set
                            "true false nil iota")
                :builtins (etaf-doc-highlight--word-set
                           "append cap clear close complex copy delete imag len make max min new panic print println real recover")))
         (rust-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :strings '(double char) :rust-lifetimes t :rust-macros t
                :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait type unsafe use where while")
                :types (etaf-doc-highlight--word-set
                        "bool char str i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize f32 f64 String Vec Option Result Box Arc Rc HashMap HashSet BTreeMap")
                :constants (etaf-doc-highlight--word-set
                            "true false Some None Ok Err")))
         (docker-spec
          (list :line-comment "#" :strings '(double single)
                :case-insensitive-kw t :vars t :flags t
                :keywords (etaf-doc-highlight--word-set
                           "FROM RUN CMD LABEL MAINTAINER EXPOSE ENV ADD COPY ENTRYPOINT VOLUME USER WORKDIR ARG ONBUILD STOPSIGNAL HEALTHCHECK SHELL AS")))
         (zig-spec
          (list :line-comment "//" :strings '(double char)
                :at-builtins t :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "addrspace align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable usingnamespace var volatile while")
                :types (etaf-doc-highlight--word-set
                        "bool f16 f32 f64 f80 f128 i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize c_char c_int c_long c_short c_uint c_ulong c_ushort comptime_float comptime_int anyerror anyopaque void noreturn type")
                :constants (etaf-doc-highlight--word-set
                            "true false null undefined")))
         (sfc-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :html-comment t :html-tags t
                :strings '(double single backtick)
                :keywords (etaf-doc-highlight--word-set
                           "as async await break case catch class const continue default delete do else export extends finally for from function if import in instanceof interface let new of return static switch this throw try type typeof var void while yield")
                :types (etaf-doc-highlight--word-set
                        "string number boolean any unknown never void object Record Array Promise")
                :constants (etaf-doc-highlight--word-set
                            "true false null undefined NaN Infinity")))
         (kotlin-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :strings '(double char) :at-builtins t :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "abstract actual annotation as break by catch class companion const constructor continue crossinline data do else enum expect external final finally for fun get if import in infix init inline inner interface internal is lateinit noinline object open operator out override package private protected public reified return sealed set super suspend tailrec this throw try typealias val var vararg when where while")
                :types (etaf-doc-highlight--word-set
                        "Any Boolean Byte Char Double Float Int Long Nothing Short String Unit List Map Set")
                :constants (etaf-doc-highlight--word-set "true false null")))
         (swift-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :strings '(double) :at-builtins t :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "actor as async await break case catch class continue default defer do else enum extension fallthrough fileprivate for func guard if import in init inout internal is let mutating nonmutating open operator override private protocol public repeat rethrows return self Self static struct subscript super switch throw throws try typealias var where while")
                :types (etaf-doc-highlight--word-set
                        "Any Bool Character Double Float Int Int64 String UInt Void Array Dictionary Set Optional")
                :constants (etaf-doc-highlight--word-set "true false nil")))
         (scala-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :strings '(double char) :at-builtins t :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "abstract case catch class def do else enum export extends final finally for given if implicit import lazy match new object override package private protected return sealed super then this throw trait try type using val var while with yield")
                :types (etaf-doc-highlight--word-set
                        "Any AnyVal Boolean Byte Char Double Float Int Long Nothing Short String Unit Option Either List Seq Map Set")
                :constants (etaf-doc-highlight--word-set "true false null None Some")))
         (dart-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :strings '(double single) :at-builtins t :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "abstract as assert async await base break case catch class const continue covariant default deferred do dynamic else enum export extends extension external factory final finally for get hide if implements import in interface is late library mixin new on operator part required rethrow return sealed set show static super switch sync this throw try typedef var void when while with yield")
                :types (etaf-doc-highlight--word-set
                        "bool double int num String Object Future Stream List Map Set Iterable")
                :constants (etaf-doc-highlight--word-set "true false null")))
         (haskell-spec
          (list :line-comment "--" :block-comment '("{-". "-}")
                :strings '(double char) :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "as case class data default deriving do else forall foreign hiding if import in infix infixl infixr instance let mdo module newtype of qualified then type where")
                :types (etaf-doc-highlight--word-set
                        "Bool Char Double Float Int Integer IO Maybe Either String Ordering")
                :constants (etaf-doc-highlight--word-set "True False Nothing Just Left Right")))
         (elixir-spec
          (list :line-comment "#" :strings '(double single) :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "after alias and case catch cond def defdelegate defexception defguard defimpl defmacro defmodule defp defprotocol defstruct do else end fn for if import in not or quote raise receive require rescue try unless unquote use when with")
                :constants (etaf-doc-highlight--word-set "true false nil")))
         (erlang-spec
          (list :line-comment "%" :strings '(double) :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "after and andalso band begin bnot bor bsl bsr bxor case catch cond div end fun if let not of or orelse receive rem try when xor")
                :constants (etaf-doc-highlight--word-set "true false ok error undefined")))
         (ocaml-spec
          (list :block-comment '("(*" . "*)") :strings '(double)
                :keywords (etaf-doc-highlight--word-set
                           "and as assert asr begin class constraint do done downto else end exception external for fun function functor if in include inherit initializer land lazy let lor lsl lsr lxor match method mod module mutable new nonrec object of open or private rec sig struct then to try type val virtual when while with")
                :types (etaf-doc-highlight--word-set "int float bool char string bytes unit list array option result")
                :constants (etaf-doc-highlight--word-set "true false None Some Ok Error")))
         (nix-spec
          (list :line-comment "#" :block-comment '("/*" . "*/")
                :strings '(double)
                :keywords (etaf-doc-highlight--word-set
                           "assert else if in inherit let or rec then with")
                :builtins (etaf-doc-highlight--word-set
                           "builtins derivation import fetchTarball fetchGit fetchurl map foldl' filter")
                :constants (etaf-doc-highlight--word-set "true false null")))
         (lua-spec
          (list :line-comment "--" :strings '(double single)
                :keywords (etaf-doc-highlight--word-set
                           "and break do else elseif end for function goto if in local not or repeat return then until while")
                :builtins (etaf-doc-highlight--word-set
                           "assert error ipairs next pairs pcall print require select tonumber tostring type xpcall")
                :constants (etaf-doc-highlight--word-set "true false nil")))
         (clojure-spec
          (list :line-comment ";" :strings '(double)
                :keywords (etaf-doc-highlight--word-set
                           "def defn defn- defmacro defprotocol defrecord defmulti defmethod deftype fn let loop recur if when cond case do dotimes doseq for ns require import use try catch finally throw quote")
                :constants (etaf-doc-highlight--word-set "true false nil")))
         (powershell-spec
          (list :line-comment "#" :strings '(double single)
                :vars t :case-insensitive-kw t :flags t
                :keywords (etaf-doc-highlight--word-set
                           "begin break catch class continue data do dynamicparam else elseif end enum exit filter finally for foreach from function if in param process return switch throw trap try until using while")
                :constants (etaf-doc-highlight--word-set "true false null")))
         (fish-spec
          (list :line-comment "#" :strings '(double single) :vars t :flags t
                :keywords (etaf-doc-highlight--word-set
                           "and begin break builtin case command continue else end eval exec for function if in not or return set switch while")))
         (graphql-spec
          (list :line-comment "#" :strings '(double) :at-builtins t :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "directive enum extend fragment implements input interface mutation on query repeatable scalar schema subscription type union")
                :types (etaf-doc-highlight--word-set "ID Int Float String Boolean")
                :constants (etaf-doc-highlight--word-set "true false null")))
         (proto-spec
          (list :line-comment "//" :block-comment '("/*" . "*/")
                :strings '(double single) :type-cap t
                :keywords (etaf-doc-highlight--word-set
                           "edition enum extend extensions import map message oneof option optional package public repeated required reserved returns rpc service stream syntax to weak")
                :types (etaf-doc-highlight--word-set
                        "bool bytes double fixed32 fixed64 float int32 int64 sfixed32 sfixed64 sint32 sint64 string uint32 uint64")
                :constants (etaf-doc-highlight--word-set "true false")))
         (hcl-spec
          (list :line-comment "#" :block-comment '("/*" . "*/")
                :strings '(double)
                :keywords (etaf-doc-highlight--word-set
                           "backend count data depends_on dynamic for for_each if in lifecycle locals module output provider required_providers resource terraform variable")
                :constants (etaf-doc-highlight--word-set "true false null")))
         (cmake-spec
          (list :line-comment "#" :strings '(double) :vars t :case-insensitive-kw t
                :keywords (etaf-doc-highlight--word-set
                           "add_custom_command add_custom_target add_definitions add_dependencies add_executable add_library add_subdirectory add_test break cmake_minimum_required configure_file else elseif endforeach endfunction endif endmacro endwhile fetchcontent_declare file find_library find_package find_path find_program foreach function if include install list macro message option project return set string target_compile_definitions target_compile_options target_include_directories target_link_libraries target_sources unset while")
                :constants (etaf-doc-highlight--word-set
                            "ON OFF TRUE FALSE PUBLIC PRIVATE INTERFACE STATIC SHARED REQUIRED")))
         (abnf-spec
          (list :line-comment ";" :strings '(double) :abnf t
                :builtins (etaf-doc-highlight--word-set
                           "ALPHA BIT CHAR CR CRLF CTL DIGIT DQUOTE HEXDIG HTAB LF LWSP OCTET SP VCHAR WSP OWS BWS RWS"))))
    (list (cons "go" go-spec) (cons "golang" go-spec)
          (cons "rust" rust-spec) (cons "rs" rust-spec)
          (cons "dockerfile" docker-spec) (cons "docker" docker-spec)
          (cons "zig" zig-spec)
          (cons "svelte" sfc-spec) (cons "vue" sfc-spec)
          (cons "kotlin" kotlin-spec) (cons "kt" kotlin-spec)
          (cons "swift" swift-spec)
          (cons "scala" scala-spec)
          (cons "dart" dart-spec) (cons "groovy" kotlin-spec)
          (cons "haskell" haskell-spec) (cons "hs" haskell-spec)
          (cons "elixir" elixir-spec) (cons "erlang" erlang-spec)
          (cons "ocaml" ocaml-spec) (cons "nix" nix-spec)
          (cons "lua" lua-spec) (cons "clojure" clojure-spec)
          (cons "powershell" powershell-spec) (cons "ps1" powershell-spec)
          (cons "fish" fish-spec)
          (cons "graphql" graphql-spec) (cons "gql" graphql-spec)
          (cons "protobuf" proto-spec) (cons "proto" proto-spec)
          (cons "hcl" hcl-spec) (cons "terraform" hcl-spec)
          (cons "cmake" cmake-spec)
          (cons "abnf" abnf-spec) (cons "abnf9110" abnf-spec)
          (cons "bnf" abnf-spec) (cons "ebnf" abnf-spec)))
  "Built-in zero-dependency lightweight lexer specs for fallback highlighting.")

(defun etaf-doc-highlight--push-run (runs slice props)
  "Prepend SLICE with PROPS onto reversed chunk-list RUNS in O(1)."
  (if (and runs (equal (caar runs) props))
      (progn
        (push slice (cdar runs))
        runs)
    (cons (cons props (list slice)) runs)))

(defun etaf-doc-highlight--finish-runs (runs)
  "Finalize reversed chunk-list RUNS into `(:text STRING :props PLIST)' list."
  (mapcar (lambda (entry)
            (let ((slices (cdr entry)))
              (list :text (if (cdr slices)
                              (apply #'concat (nreverse slices))
                            (car slices))
                    :props (car entry))))
          (nreverse runs)))

(defun etaf-doc-highlight--scan-quoted (text i len quote)
  "Return end index after a QUOTE-delimited string starting at I in TEXT."
  (let ((j (1+ i))
        (esc nil))
    (while (< j len)
      (let ((ch (aref text j)))
        (cond
         (esc (setq esc nil j (1+ j)))
         ((and (not (= quote ?`)) (= ch ?\\)) (setq esc t j (1+ j)))
         ((= ch quote) (setq j (1+ j)) (setq len j))
         ((and (not (= quote ?`)) (= ch ?\n)) (setq len j))
         (t (setq j (1+ j))))))
    j))

(defun etaf-doc-highlight--lex-comment (spec text i len)
  "Try matching a comment at I in TEXT per SPEC; return `(NEXT . ROLE)' or nil."
  (let ((html-cmt (plist-get spec :html-comment))
        (blk-cmt (plist-get spec :block-comment))
        (line-cmt (plist-get spec :line-comment)))
    (cond
     ((and html-cmt (<= (+ i 4) len)
           (string= (substring text i (+ i 4)) "<!--"))
      (let ((end (string-match "-->" text (+ i 4))))
        (cons (if end (+ end 3) len) 'comment)))
     ((and blk-cmt
           (let ((open (car blk-cmt)))
             (and (<= (+ i (length open)) len)
                  (string= (substring text i (+ i (length open))) open))))
      (let* ((open (car blk-cmt))
             (close (cdr blk-cmt))
             (end (string-match (regexp-quote close) text (+ i (length open)))))
        (cons (if end (+ end (length close)) len) 'comment)))
     ((and line-cmt
           (<= (+ i (length line-cmt)) len)
           (string= (substring text i (+ i (length line-cmt))) line-cmt))
      (cons (or (cl-position ?\n text :start i) len) 'comment)))))

(defun etaf-doc-highlight--lex-quote (spec text i len ch)
  "Try matching a string, char literal or lifetime at I in TEXT per SPEC."
  (let ((strings (plist-get spec :strings))
        (rust-lt (plist-get spec :rust-lifetimes)))
    (cond
     ((and (memq 'double strings) (= ch ?\"))
      (cons (etaf-doc-highlight--scan-quoted text i len ?\") 'string))
     ((and (memq 'backtick strings) (= ch ?`))
      (cons (etaf-doc-highlight--scan-quoted text i len ?`) 'string))
     ((and (= ch ?') (or (memq 'single strings) (memq 'char strings) rust-lt))
      (cond
       ((memq 'single strings)
        (cons (etaf-doc-highlight--scan-quoted text i len ?') 'string))
       ((and (memq 'char strings)
             (string-match "\\`'\\(?:\\\\.\\|[^'\\\n]\\)'"
                           (substring text i (min len (+ i 8)))))
        (cons (+ i (match-end 0)) 'string))
       ((and rust-lt (< (1+ i) len)
             (string-match "\\`'[a-zA-Z_][a-zA-Z0-9_]*"
                           (substring text i (min len (+ i 32)))))
        (cons (+ i (match-end 0)) 'type))
       (t (cons (1+ i) nil)))))))

(defun etaf-doc-highlight--lex-special (spec text i len ch at-bol)
  "Try matching language-specific syntax (tags, vars, flags, numbers) at I."
  (let ((rust-mac (plist-get spec :rust-macros))
        (html-tags (plist-get spec :html-tags))
        (abnf (plist-get spec :abnf))
        (vars (plist-get spec :vars))
        (at-bi (plist-get spec :at-builtins))
        (flags (plist-get spec :flags)))
    (cond
     ((and rust-mac (= ch ?#) (< (1+ i) len)
           (or (= (aref text (1+ i)) ?\[)
               (and (= (aref text (1+ i)) ?!)
                    (< (+ i 2) len)
                    (= (aref text (+ i 2)) ?\[))))
      (let ((close (cl-position ?\] text :start i)))
        (cons (if close (1+ close) (or (cl-position ?\n text :start i) len))
              'preprocessor)))
     ((and html-tags (= ch ?<) (< (1+ i) len)
           (string-match "\\`</?\\([a-zA-Z][a-zA-Z0-9_:-]*\\)"
                         (substring text i (min len (+ i 48)))))
      (cons (+ i (match-end 0)) 'function))
     ((and abnf (= ch ?<)
           (string-match "\\`<[^>\n]+>" (substring text i (min len (+ i 80)))))
      (cons (+ i (match-end 0)) 'string))
     ((and abnf (= ch ?%)
           (string-match "\\`%[bdxBDX][0-9a-fA-F.-]+"
                         (substring text i (min len (+ i 32)))))
      (cons (+ i (match-end 0)) 'constant))
     ((and vars (= ch ?$)
           (string-match "\\`\\$\\(?:{[^}\n]+}\\|[a-zA-Z_][a-zA-Z0-9_:]*\\)"
                         (substring text i (min len (+ i 48)))))
      (cons (+ i (match-end 0)) 'variable))
     ((and at-bi (= ch ?@)
           (string-match "\\`@[a-zA-Z_][a-zA-Z0-9_]*"
                         (substring text i (min len (+ i 40)))))
      (cons (+ i (match-end 0)) 'builtin))
     ((and flags (= ch ?-)
           (or at-bol (and (> i 0) (memq (aref text (1- i)) '(?\s ?\t))))
           (string-match "\\`--?[a-zA-Z][a-zA-Z0-9_-]*"
                         (substring text i (min len (+ i 40)))))
      (cons (+ i (match-end 0)) 'constant))
     ((and (>= ch ?0) (<= ch ?9)
           (or (= i 0)
               (not (string-match-p "[a-zA-Z0-9_]" (substring text (1- i) i)))))
      (string-match
       "\\`\\(?:0[xXbBoO][0-9a-fA-F_]+\\|[0-9][0-9_]*\\(?:\\.[0-9_]+\\)?\\(?:[eE][+-]?[0-9_]+\\)?\\)"
       (substring text i (min len (+ i 40))))
      (cons (+ i (match-end 0)) 'constant)))))

(defun etaf-doc-highlight--lex-ident (spec text i len ch at-bol)
  "Scan an identifier at I in TEXT and classify its role per SPEC."
  (let* ((abnf (plist-get spec :abnf))
         (rust-mac (plist-get spec :rust-macros))
         (kw-set (plist-get spec :keywords))
         (type-set (plist-get spec :types))
         (const-set (plist-get spec :constants))
         (builtin-set (plist-get spec :builtins))
         (ci-kw (plist-get spec :case-insensitive-kw))
         (type-cap (plist-get spec :type-cap))
         (j (1+ i)))
    (while (and (< j len)
                (let ((c (aref text j)))
                  (or (and (>= c ?a) (<= c ?z))
                      (and (>= c ?A) (<= c ?Z))
                      (and (>= c ?0) (<= c ?9))
                      (= c ?_)
                      (and abnf (= c ?-)))))
      (setq j (1+ j)))
    (when (and rust-mac (< j len) (= (aref text j) ?!))
      (setq j (1+ j)))
    (let* ((word (substring text i j))
           (key (if ci-kw (upcase word) word))
           (key-lo (if ci-kw (downcase word) word))
           (after-ws (let ((k j))
                       (while (and (< k len) (memq (aref text k) '(?\s ?\t)))
                         (setq k (1+ k)))
                       k))
           (role
            (cond
             ((and rust-mac (string-suffix-p "!" word)) 'preprocessor)
             ((and kw-set (or (gethash word kw-set)
                              (and ci-kw (or (gethash key kw-set)
                                             (gethash key-lo kw-set)))))
              'keyword)
             ((and const-set (or (gethash word const-set)
                                 (and ci-kw (gethash key const-set))))
              'constant)
             ((and type-set (gethash word type-set)) 'type)
             ((and builtin-set (gethash word builtin-set)) 'builtin)
             ((and abnf at-bol (< after-ws len) (= (aref text after-ws) ?=))
              'function)
             ((and (< j len) (= (aref text j) ?\()) 'function)
             ((and type-cap (>= ch ?A) (<= ch ?Z)
                   (string-match-p "[a-z]" word))
              'type))))
      (cons j role))))

(defun etaf-doc-highlight--lex (spec text)
  "Tokenize TEXT with lightweight SPEC into `(:text STRING :props PLIST)' runs."
  (let ((len (length text))
        (i 0)
        (runs nil)
        (case-fold-search nil)
        (at-bol t))
    (while (< i len)
      (let ((ch (aref text i))
            (next nil)
            (role nil))
        (cond
         ((= ch ?\n)
          (setq next (1+ i) at-bol t))
         ((or (= ch ?\s) (= ch ?\t))
          (let ((j (1+ i)))
            (while (and (< j len) (memq (aref text j) '(?\s ?\t)))
              (setq j (1+ j)))
            (setq next j)))
         ((when-let* ((tok (or (etaf-doc-highlight--lex-comment spec text i len)
                               (etaf-doc-highlight--lex-quote spec text i len ch)
                               (etaf-doc-highlight--lex-special spec text i len ch at-bol))))
            (setq next (car tok) role (cdr tok) at-bol nil)
            t))
         ((or (and (>= ch ?a) (<= ch ?z))
              (and (>= ch ?A) (<= ch ?Z))
              (= ch ?_))
          (let ((tok (etaf-doc-highlight--lex-ident spec text i len ch at-bol)))
            (setq next (car tok) role (cdr tok) at-bol nil)))
         (t
          (setq next (1+ i) at-bol nil)))
        (setq runs (etaf-doc-highlight--push-run
                    runs (substring text i next)
                    (when role (list :role role))))
        (setq i next)))
    (etaf-doc-highlight--finish-runs runs)))

(defconst etaf-doc-highlight--shell-langs
  '("sh" "bash" "zsh" "shell" "console" "shell-session")
  "Languages whose uncolored CLI runs receive prompt/command/flag enhancement.")

(defconst etaf-doc-highlight--shell-wrappers
  '("sudo" "doas" "env" "command" "exec" "nohup" "time" "xargs")
  "Shell command prefixes that keep the next word in command position.")

(defun etaf-doc-highlight--enhance-shell-step (txt i len at-bol expect-cmd)
  "Scan one shell token at I in TXT; return `(NEXT ROLE NEXT-BOL NEXT-CMD)'."
  (let ((ch (aref txt i)))
    (cond
     ((= ch ?\n) (list (1+ i) nil t t))
     ((or (= ch ?\s) (= ch ?\t))
      (let ((j (1+ i)))
        (while (and (< j len) (memq (aref txt j) '(?\s ?\t)))
          (setq j (1+ j)))
        (list j nil at-bol expect-cmd)))
     ((and at-bol (memq ch '(?$ ?% ?>))
           (< (1+ i) len) (memq (aref txt (1+ i)) '(?\s ?\t)))
      (list (1+ i) 'comment nil t))
     ((and (<= (+ i 2) len)
           (member (substring txt i (+ i 2)) '("&&" "||" ">>" "<<")))
      (let ((op (substring txt i (+ i 2))))
        (list (+ i 2) 'keyword nil (and (member op '("&&" "||")) t))))
     ((memq ch '(?| ?\; ?> ?<))
      (list (1+ i) 'keyword nil (and (memq ch '(?| ?\;)) t)))
     ((and (= ch ?-) (not expect-cmd)
           (or (= i 0) (memq (aref txt (1- i)) '(?\s ?\t)))
           (string-match "\\`--?[a-zA-Z0-9][a-zA-Z0-9_.-]*"
                         (substring txt i (min len (+ i 48)))))
      (list (+ i (match-end 0)) 'constant nil expect-cmd))
     ((and expect-cmd
           (string-match "\\`[a-zA-Z0-9_./~][a-zA-Z0-9_./~+-]*"
                         (substring txt i (min len (+ i 48)))))
      (let* ((end (+ i (match-end 0)))
             (tok (substring txt i end)))
        (cond
         ((and (< end len) (= (aref txt end) ?=))
          (list end 'variable nil nil))
         ((member tok etaf-doc-highlight--shell-wrappers)
          (list end 'builtin nil t))
         (t (list end 'function nil nil)))))
     (t
      (let ((j (1+ i)))
        (while (and (< j len)
                    (not (memq (aref txt j) '(?\s ?\t ?\n ?| ?\; ?> ?< ?&))))
          (setq j (1+ j)))
        (list j nil nil nil))))))

(defun etaf-doc-highlight--enhance-shell (runs)
  "Enhance uncolored spans in shell RUNS with prompt, command, flag and pipes.
Already-colored runs from `sh-mode' are preserved untouched, and concatenation
of all `:text' remains identical."
  (let ((out nil)
        (at-bol t)
        (expect-cmd t)
        (case-fold-search nil))
    (dolist (run runs)
      (let ((txt (plist-get run :text))
            (props (plist-get run :props)))
        (if props
            (progn
              (setq out (etaf-doc-highlight--push-run out txt props))
              (if (string-suffix-p "\n" txt)
                  (setq at-bol t expect-cmd t)
                (setq at-bol nil expect-cmd nil)))
          (let ((i 0)
                (len (length txt)))
            (while (< i len)
              (pcase-let ((`(,next ,role ,next-bol ,next-cmd)
                           (etaf-doc-highlight--enhance-shell-step
                            txt i len at-bol expect-cmd)))
                (setq out (etaf-doc-highlight--push-run
                           out (substring txt i next)
                           (when role (list :role role))))
                (setq i next at-bol next-bol expect-cmd next-cmd)))))))
    (etaf-doc-highlight--finish-runs out)))

(provide 'etaf-doc-highlight-lex)
;;; etaf-doc-highlight-lex.el ends here
