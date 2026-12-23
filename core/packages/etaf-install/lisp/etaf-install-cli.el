;;; etaf-install-cli.el --- OS CLI catalog and install command helpers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Manual system CLI catalog, package-manager detection and copyable install
;; command builders used by `etaf-install'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar etaf-install--package-manager-override nil
  "Internal test override for `etaf-install--detect-package-manager'.
When set to a package manager symbol (such as `brew', `apt', `pacman' or
`winget'), forces that package manager; when `none', simulates none found.")

(defconst etaf-install--cli-catalog
  '((ffmpeg
     :name "ffmpeg" :label "ffmpeg" :binaries ("ffmpeg" "ffprobe")
     :packages ((brew . "ffmpeg") (apt . "ffmpeg") (dnf . "ffmpeg")
                (pacman . "ffmpeg") (zypper . "ffmpeg")
                (winget . "Gyan.FFmpeg") (scoop . "ffmpeg") (choco . "ffmpeg"))
     :purpose "Video decoding, ffprobe metadata and inline playback.")
    (mpv
     :name "mpv" :label "mpv" :binaries ("mpv")
     :packages ((brew . "mpv") (apt . "mpv") (dnf . "mpv")
                (pacman . "mpv") (zypper . "mpv")
                (winget . "shinchiro.mpv") (scoop . "mpv") (choco . "mpv"))
     :purpose "Audio playback engine.")
    (node
     :name "node" :label "Node.js" :binaries ("node")
     :packages ((brew . "node") (apt . "nodejs") (dnf . "nodejs")
                (pacman . "nodejs") (zypper . "nodejs22")
                (winget . "OpenJS.NodeJS.LTS") (scoop . "nodejs-lts")
                (choco . "nodejs-lts"))
     :purpose "Runs the package's bundled JavaScript backend (Node.js 22+).")
    (python3
     :name "python3" :label "Python 3" :binaries ("python3")
     :packages ((brew . "python") (apt . "python3") (dnf . "python3")
                (pacman . "python") (zypper . "python3")
                (winget . "Python.Python.3.12") (scoop . "python")
                (choco . "python"))
     :purpose "Runs Python helper scripts or game-engine virtual environments.")
    (rsvg-convert
     :name "rsvg-convert" :label "rsvg-convert" :binaries ("rsvg-convert")
     :extra-paths ("/opt/homebrew/bin/rsvg-convert"
                   "/usr/local/bin/rsvg-convert"
                   "/usr/bin/rsvg-convert")
     :packages ((brew . "librsvg") (apt . "librsvg2-bin")
                (dnf . "librsvg2-tools") (pacman . "librsvg")
                (zypper . "rsvg-convert") (scoop . "librsvg"))
     :purpose "Converts vector SVG pages to PDF (SVG/live preview need none).")
    (telega-server
     :name "telega-server" :label "telega-server" :binaries ("telega-server")
     :packages nil
     :custom-note
     "Install TDLib (e.g. brew install tdlib), then run M-x telega-server-build and ensure telega-server is on exec-path."
     :purpose "Native TDLib bridge required by Telega.")
    (qrencode
     :name "qrencode" :label "qrencode" :binaries ("qrencode")
     :packages ((brew . "qrencode") (apt . "qrencode") (dnf . "qrencode")
                (pacman . "qrencode") (zypper . "qrencode"))
     :purpose "Draws PNG QR codes for QR blocks and QR sign-in.")
    (git
     :name "git" :label "git" :binaries ("git")
     :packages ((brew . "git") (apt . "git") (dnf . "git")
                (pacman . "git") (zypper . "git")
                (winget . "Git.Git") (scoop . "git") (choco . "git"))
     :purpose "Powers git-log and git-diff live document widgets.")
    (rg
     :name "rg" :label "ripgrep (rg)" :binaries ("rg")
     :packages ((brew . "ripgrep") (apt . "ripgrep") (dnf . "ripgrep")
                (pacman . "ripgrep") (zypper . "ripgrep")
                (winget . "BurntSushi.ripgrep.MSVC") (scoop . "ripgrep")
                (choco . "ripgrep"))
     :purpose "Accelerates workspace backlink scans.")
    (dot
     :name "dot" :label "Graphviz (dot)" :binaries ("dot")
     :packages ((brew . "graphviz") (apt . "graphviz") (dnf . "graphviz")
                (pacman . "graphviz") (zypper . "graphviz")
                (winget . "Graphviz.Graphviz") (scoop . "graphviz")
                (choco . "graphviz"))
     :purpose "Renders Graphviz dot source blocks.")
    (plantuml
     :name "plantuml" :label "PlantUML" :binaries ("plantuml")
     :packages ((brew . "plantuml") (apt . "plantuml") (dnf . "plantuml")
                (pacman . "plantuml") (zypper . "plantuml")
                (scoop . "plantuml") (choco . "plantuml"))
     :purpose "Renders PlantUML source blocks.")
    (curl
     :name "curl" :label "curl" :binaries ("curl")
     :packages ((brew . "curl") (apt . "curl") (dnf . "curl")
                (pacman . "curl") (zypper . "curl")
                (winget . "cURL.cURL") (scoop . "curl") (choco . "curl"))
     :purpose "Calls HTTP APIs, translation engines and thumbnail/cover downloads.")
    (yt-dlp
     :name "yt-dlp" :label "yt-dlp" :binaries ("yt-dlp")
     :packages ((brew . "yt-dlp") (apt . "yt-dlp") (dnf . "yt-dlp")
                (pacman . "yt-dlp") (zypper . "yt-dlp")
                (winget . "yt-dlp.yt-dlp") (scoop . "yt-dlp") (choco . "yt-dlp"))
     :purpose "Resolves adaptive YouTube video/audio streams, chapters and subtitles."))
  "Catalog of external OS CLI tools users install themselves.
Excludes prebuilt native dynamic modules (auto-downloaded via
`etaf-install-native'), bundled `backends/' scripts shipped inside package
tarballs, and ETAF-managed game engines (`etaf-gamekit-install-*').")

(defconst etaf-install--system-tools
  '((etaf-export       :required (rsvg-convert))
    (etaf-translate    :optional (curl))
    (etaf-md           :optional (ffmpeg qrencode git))
    (etaf-org          :optional (ffmpeg qrencode git rg dot plantuml))
    (etaf-video-player :required (ffmpeg))
    (etaf-telega       :required (telega-server))
    (etaf-weread       :required (node))
    (etaf-ncm          :required (node python3 mpv) :optional (qrencode))
    (etaf-bili         :required (curl) :optional (node ffmpeg mpv))
    (etaf-youtube      :required (node yt-dlp curl) :optional (ffmpeg mpv))
    (etaf-xiangqi      :required (python3)
                       :managed-engines (("OpenSpiel runtime" etaf-gamekit-install-openspiel)))
    (etaf-tanks        :managed-engines (("Godot runtime" etaf-gamekit-install-godot))))
  "Manual system CLI and managed-engine metadata for curated ETAF targets.
`:required' and `:optional' list ONLY external OS CLI tool keys from
`etaf-install--cli-catalog'.  Auto-downloaded prebuilt native modules and
bundled package backends are intentionally excluded from `System CLI'.")

(defun etaf-install--detect-package-manager ()
  "Return the OS package manager available on PATH, or nil."
  (cond
   ((eq etaf-install--package-manager-override 'none) nil)
   (etaf-install--package-manager-override)
   ((eq system-type 'darwin)
    (and (executable-find "brew") 'brew))
   ((eq system-type 'windows-nt)
    (cond ((executable-find "winget") 'winget)
          ((executable-find "scoop") 'scoop)
          ((executable-find "choco") 'choco)))
   (t
    (cond ((or (executable-find "apt") (executable-find "apt-get")) 'apt)
          ((executable-find "dnf") 'dnf)
          ((executable-find "pacman") 'pacman)
          ((executable-find "zypper") 'zypper)
          ((executable-find "brew") 'brew)))))

(defun etaf-install--preferred-package-manager ()
  "Return the detected OS package manager, or this OS's standard default."
  (or (etaf-install--detect-package-manager)
      (pcase system-type
        ('darwin 'brew)
        ('windows-nt 'winget)
        (_ 'apt))))

(defun etaf-install--cli-installed-p (tool)
  "Return non-nil when manual system CLI TOOL is installed on this machine."
  (let* ((spec (cdr (assq tool etaf-install--cli-catalog)))
         (binaries (plist-get spec :binaries))
         (extras (plist-get spec :extra-paths)))
    (and binaries
         (cl-every
          (lambda (bin)
            (or (executable-find bin)
                (and extras
                     (cl-some #'file-executable-p extras))))
          binaries))))

(defun etaf-install--pm-command (pm packages)
  "Format one copyable shell command for package manager PM and PACKAGES."
  (let ((pkgs (delete-dups (delq nil (copy-sequence packages)))))
    (when pkgs
      (pcase pm
        ('brew (concat "brew install " (mapconcat #'identity pkgs " ")))
        ('apt (concat "sudo apt install " (mapconcat #'identity pkgs " ")))
        ('dnf (concat "sudo dnf install " (mapconcat #'identity pkgs " ")))
        ('pacman (concat "sudo pacman -S " (mapconcat #'identity pkgs " ")))
        ('zypper (concat "sudo zypper install " (mapconcat #'identity pkgs " ")))
        ('scoop (concat "scoop install " (mapconcat #'identity pkgs " ")))
        ('choco (concat "choco install " (mapconcat #'identity pkgs " ")))
        ('winget (mapconcat (lambda (p) (concat "winget install " p)) pkgs " && "))
        (_ nil)))))

(defun etaf-install--cli-install-commands (tools &optional pm)
  "Return combined copyable install command(s) for TOOLS under PM.
Return a list of command strings (usually 1 string combining OS packages)."
  (let* ((pm (or pm (etaf-install--preferred-package-manager)))
         (pm-pkgs nil)
         (custom-cmds nil))
    (dolist (tool (delete-dups (copy-sequence tools)))
      (let* ((spec (cdr (assq tool etaf-install--cli-catalog)))
             (pkg (cdr (assq pm (plist-get spec :packages))))
             (custom (plist-get spec :custom-cmd)))
        (cond
         (pkg (push pkg pm-pkgs))
         (custom (push custom custom-cmds)))))
    (let ((pm-cmd (etaf-install--pm-command pm (nreverse pm-pkgs)))
          (extras (delete-dups (nreverse custom-cmds))))
      (if pm-cmd (cons pm-cmd extras) extras))))

(defun etaf-install--cli-combined-command (tools &optional pm)
  "Return a single copyable shell command installing TOOLS, or nil."
  (let ((cmds (etaf-install--cli-install-commands tools pm)))
    (when cmds
      (mapconcat #'identity cmds " && "))))

(defun etaf-install--cli-remedy (tool &optional optional-p)
  "Return a platform-aware remedy sentence for missing manual CLI TOOL."
  (let* ((spec (cdr (assq tool etaf-install--cli-catalog)))
         (label (or (plist-get spec :label) (symbol-name tool)))
         (purpose (plist-get spec :purpose))
         (custom-note (plist-get spec :custom-note))
         (cmd (etaf-install--cli-combined-command (list tool)))
         (prefix (if optional-p "Optional: " "")))
    (cond
     (custom-note (concat prefix custom-note))
     (cmd (format "%sInstall %s (%s).%s"
                  prefix label cmd
                  (if purpose (concat " " purpose) "")))
     (t (format "%sInstall %s with your system package manager.%s"
                prefix label (if purpose (concat " " purpose) ""))))))

(provide 'etaf-install-cli)
;;; etaf-install-cli.el ends here
