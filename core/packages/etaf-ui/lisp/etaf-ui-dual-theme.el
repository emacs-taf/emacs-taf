;;; etaf-ui-dual-theme.el --- Unified Light/Dark dual-theme & per-app theme engine -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Unified two-axis Light/Dark dual-theme architecture for ETAF applications:
;;   1. Theme Family (`etaf-ui-theme-family'): paired `(:light ... :dark ...)'
;;      design systems (18 curated built-in families covering general UI,
;;      editorial reading, and brand palettes, `native' Emacs face sampling,
;;      plus user-defined families in `etaf-ui-custom-themes').
;;   2. Appearance (`etaf-ui-theme-appearance'): `auto' (match host surface or
;;      Emacs frame light/dark background), `light', or `dark'.
;;   3. Automatic Per-App Theme Provisioning (`etaf-ui-define-app-theme',
;;      `etaf-ui-register-app-theme', hooked to `etaf-app-register-functions'):
;;      every registered ETAF application `<app>' automatically receives a
;;      standardized `<app>-theme' user option (`inherit' global theme, pin any
;;      family, pin `light'/`dark'/`auto'/`sepia', or `(:family F :appearance A)')
;;      plus reactive two-tier `:derive' domain token derivation and unified
;;      interactive switching via `M-x etaf-ui-select-theme'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui-style)
(require 'etaf-ui-host-theme)

(defvar etaf-ui-dual-theme--family-ref
  (etaf-ref 'paper :name 'etaf-ui-theme-family)
  "Reactive ref mirroring `etaf-ui-theme-family'.")

(defvar etaf-ui-dual-theme--appearance-ref
  (etaf-ref 'auto :name 'etaf-ui-theme-appearance)
  "Reactive ref mirroring `etaf-ui-theme-appearance'.")

(defvar etaf-ui-dual-theme--custom-epoch
  (etaf-ref 0 :name 'etaf-ui-custom-themes-epoch)
  "Reactive counter bumped when custom or app theme metadata changes.")

(defvar etaf-ui-dual-theme--custom-counter 0
  "Monotonic integer backing `etaf-ui-dual-theme--custom-epoch'.")

(defvar etaf-ui-dual-theme--cache (make-hash-table :test #'equal)
  "Cache mapping `(FAMILY MODE EPOCH DERIVE-FN)' to resolved palette plists.")

(defvar etaf-ui-dual-theme--mode-cache (make-hash-table :test #'equal)
  "Cache mapping `(FAMILY MODE EPOCH)' to `(EXTRA-SEEDS . BASE-PALETTE)'.")

(defvar etaf-ui-dual-theme--native-cache nil
  "Cached `(HOST-PALETTE . ENRICHED-PALETTE)' pair for `native' family.")

(defvar etaf-ui-dual-theme--app-registry (make-hash-table :test #'eq)
  "Registry mapping application ID symbols to per-app theme metadata plists.")

(defvar etaf-ui-dual-theme--var-to-app (make-hash-table :test #'eq)
  "Reverse map from `<app>-theme' variable symbol to application ID symbol.")

(defvar etaf-ui-dual-theme--watched-vars (make-hash-table :test #'eq)
  "Set of theme variable symbols with an active variable watcher.")

(defvar etaf-ui-dual-theme--in-setter nil
  "Non-nil while synchronizing a theme variable and its reactive ref.")

(defconst etaf-ui-dual-theme--builtin-specs
  '((linear
     :label "Linear (Porcelain / Graphite)"
     :light-label "Porcelain"
     :dark-label "Graphite"
     :light (:bg "#FCFCFD" :fg "#181B22"
             :sidebar "#F3F4F7" :surface-1 "#F0F2F7" :surface-2 "#E5E8F0" :surface-3 "#DADEE8"
             :sunken "#F3F4F7" :track "#DADEE8"
             :ink-2 "#4A5365" :ink-3 "#636D80"
             :border "#DCE0EA" :border-subtle "#E6E9F0" :border-strong "#C5CBD8"
             :select "#E6EDFF" :hover "#ECEFF6"
             :accent "#3B5BDB" :accent-fg "#FFFFFF" :accent-soft "#E4EBFF"
             :ok "#157A4E" :ok-soft "#E0F5EB"
             :warn "#A65B0A" :warn-soft "#FDF0DE"
             :danger "#C92A3E" :danger-soft "#FCE8EB"
             :info "#0B6E87" :info-soft "#E1F3F8"
             :violet "#6741D9" :violet-soft "#EFEAFF")
     :dark  (:bg "#1E222A" :fg "#EAEFF7"
             :sidebar "#171A20" :surface-1 "#262B35" :surface-2 "#2F3643" :surface-3 "#394150"
             :sunken "#171A20" :track "#394150"
             :ink-2 "#A3ADC0" :ink-3 "#838DA0"
             :border "#323947" :border-subtle "#292F3B" :border-strong "#465063"
             :select "#25324C" :hover "#252A34"
             :accent "#789EFF" :accent-fg "#0F1523" :accent-soft "#223152"
             :ok "#4CC38A" :ok-soft "#1C382C"
             :warn "#F0A43C" :warn-soft "#3B2E1D"
             :danger "#F57684" :danger-soft "#3F232A"
             :info "#56C2E6" :info-soft "#1C3542"
             :violet "#AC92FF" :violet-soft "#2C2547"))

    (paper
     :label "Paper (Warm Paper / Espresso)"
     :light-label "Warm Paper"
     :dark-label "Espresso"
     :light (:bg "#FAF8F4" :fg "#221F1A"
             :sidebar "#F1EEE7" :surface-1 "#ECE8DF" :surface-2 "#E2DDD2" :surface-3 "#D6D0C3"
             :sunken "#F1EEE7" :track "#D6D0C3"
             :ink-2 "#575147" :ink-3 "#6E675C"
             :border "#DDD7CA" :border-subtle "#E6E1D5" :border-strong "#C8C0B0"
             :select "#E1ECF7" :hover "#EFECE4"
             :accent "#2864A6" :accent-fg "#FFFFFF" :accent-soft "#DFECF8"
             :ok "#1F754D" :ok-soft "#E0F2E8"
             :warn "#A15C0D" :warn-soft "#F9ECDA"
             :danger "#C23232" :danger-soft "#FBE6E6"
             :info "#166E80" :info-soft "#E0F0F3"
             :violet "#6540BA" :violet-soft "#EDE7FA")
     :dark  (:bg "#201F1C" :fg "#ECE7DF"
             :sidebar "#181715" :surface-1 "#292723" :surface-2 "#33302B" :surface-3 "#3D3933"
             :sunken "#181715" :track "#3D3933"
             :ink-2 "#AAA396" :ink-3 "#8C8579"
             :border "#36332D" :border-subtle "#2D2A25" :border-strong "#4B463E"
             :select "#27313E" :hover "#272521"
             :accent "#72ACEB" :accent-fg "#121820" :accent-soft "#233345"
             :ok "#58B881" :ok-soft "#1F3629"
             :warn "#E6A145" :warn-soft "#3A2E1E"
             :danger "#EE7D77" :danger-soft "#3D2524"
             :info "#5CC0D0" :info-soft "#1E3438"
             :violet "#B597F2" :violet-soft "#2E2640"))

    (github
     :label "GitHub Primer (Daylight / Dimmed)"
     :light-label "Daylight"
     :dark-label "Dimmed"
     :light (:bg "#FFFFFF" :fg "#1F2328"
             :sidebar "#F4F6F9" :surface-1 "#EEF2F6" :surface-2 "#E3E8EF" :surface-3 "#D6DEE8"
             :sunken "#F4F6F9" :track "#D6DEE8"
             :ink-2 "#4D5560" :ink-3 "#636C76"
             :border "#D8E0E8" :border-subtle "#E5EAF0" :border-strong "#BCC6D2"
             :select "#E4F0FE" :hover "#EFF3F8"
             :accent "#0969DA" :accent-fg "#FFFFFF" :accent-soft "#DDF4FF"
             :ok "#1A7F37" :ok-soft "#DAFBE1"
             :warn "#9A6700" :warn-soft "#FFF5D6"
             :danger "#CF222E" :danger-soft "#FFEBE9"
             :info "#056D82" :info-soft "#E0F4F8"
             :violet "#8250DF" :violet-soft "#F3ECFF")
     :dark  (:bg "#22272E" :fg "#E6EDF3"
             :sidebar "#1B2026" :surface-1 "#2B313A" :surface-2 "#343B46" :surface-3 "#3E4754"
             :sunken "#1B2026" :track "#3E4754"
             :ink-2 "#A2ABB8" :ink-3 "#87919E"
             :border "#373E47" :border-subtle "#2E353E" :border-strong "#4C5663"
             :select "#253852" :hover "#292F38"
             :accent "#58A6FF" :accent-fg "#0D1520" :accent-soft "#203655"
             :ok "#57AB5A" :ok-soft "#1F3A28"
             :warn "#E3A33B" :warn-soft "#3D301D"
             :danger "#F47067" :danger-soft "#422426"
             :info "#56C2DB" :info-soft "#1E3842"
             :violet "#B083F0" :violet-soft "#2F2646"))

    (catppuccin
     :label "Catppuccin (Latte / Mocha)"
     :light-label "Latte"
     :dark-label "Mocha"
     :light (:bg "#EFF1F5" :fg "#303446"
             :sidebar "#E6E9EF" :surface-1 "#E2E6EE" :surface-2 "#D5DAE5" :surface-3 "#C7CDDC"
             :sunken "#E6E9EF" :track "#C7CDDC"
             :ink-2 "#4C4F69" :ink-3 "#5E627A"
             :border "#CCD0DA" :border-subtle "#DCE0E8" :border-strong "#B5BBD0"
             :select "#D8E4FC" :hover "#E4E8F1"
             :accent "#195DE6" :accent-fg "#FFFFFF" :accent-soft "#D8E5FD"
             :ok "#1D7838" :ok-soft "#D8F0DF"
             :warn "#9C5708" :warn-soft "#F7E7D2"
             :danger "#C81038" :danger-soft "#F9D9E1"
             :info "#04728D" :info-soft "#D7EEF4"
             :violet "#7C34E0" :violet-soft "#EAE0FC")
     :dark  (:bg "#1E1E2E" :fg "#E2E7FA"
             :sidebar "#181825" :surface-1 "#27283D" :surface-2 "#313244" :surface-3 "#3D3F56"
             :sunken "#181825" :track "#3D3F56"
             :ink-2 "#A6ADC8" :ink-3 "#878FA8"
             :border "#36384F" :border-subtle "#2C2E42" :border-strong "#4B4E6B"
             :select "#2A3252" :hover "#25263A"
             :accent "#89B4FA" :accent-fg "#111422" :accent-soft "#243252"
             :ok "#74D986" :ok-soft "#1E382B"
             :warn "#F9B872" :warn-soft "#3D2F23"
             :danger "#F38BA8" :danger-soft "#402330"
             :info "#74C7EC" :info-soft "#1E3645"
             :violet "#CBA6F7" :violet-soft "#31264A"))

    (rose-pine
     :label "Rosé Pine (Dawn / Moon)"
     :light-label "Dawn"
     :dark-label "Moon"
     :light (:bg "#FAF4ED" :fg "#2E2A44"
             :sidebar "#F2E9E1" :surface-1 "#EDE3DA" :surface-2 "#E3D8CE" :surface-3 "#D6C9BD"
             :sunken "#F2E9E1" :track "#D6C9BD"
             :ink-2 "#4C476B" :ink-3 "#635E82"
             :border "#DFD5CB" :border-subtle "#EAE1D8" :border-strong "#C8BCB0"
             :select "#DDE9EC" :hover "#EFE6DD"
             :accent "#22657E" :accent-fg "#FFFFFF" :accent-soft "#DAE9EF"
             :ok "#237354" :ok-soft "#DCEFE6"
             :warn "#9C5B16" :warn-soft "#F7E7D4"
             :danger "#B23650" :danger-soft "#F8DFE5"
             :info "#286983" :info-soft "#DCEBF0"
             :violet "#714DA1" :violet-soft "#EAE3F5")
     :dark  (:bg "#232136" :fg "#EAE8F8"
             :sidebar "#1B192B" :surface-1 "#2D2A44" :surface-2 "#393552" :surface-3 "#464163"
             :sunken "#1B192B" :track "#464163"
             :ink-2 "#B2AECB" :ink-3 "#908CAA"
             :border "#3C3856" :border-subtle "#312E48" :border-strong "#524D72"
             :select "#2E3952" :hover "#2A2740"
             :accent "#9CCFD8" :accent-fg "#151824" :accent-soft "#263B47"
             :ok "#72C99A" :ok-soft "#223B34"
             :warn "#F6C177" :warn-soft "#3F332A"
             :danger "#EB6F92" :danger-soft "#422536"
             :info "#86C5D8" :info-soft "#233946"
             :violet "#C4A7E7" :violet-soft "#342B4D"))

    (everforest
     :label "Everforest (Meadow / Forest)"
     :light-label "Meadow"
     :dark-label "Forest"
     :light (:bg "#FAF6E4" :fg "#2D363B"
             :sidebar "#EFEBD4" :surface-1 "#ECE7CE" :surface-2 "#E1DCC1" :surface-3 "#D4CEB0"
             :sunken "#EFEBD4" :track "#D4CEB0"
             :ink-2 "#4A565C" :ink-3 "#5E6B70"
             :border "#DDD7BC" :border-subtle "#E6E1C8" :border-strong "#C6BFA2"
             :select "#DCEBE1" :hover "#EFEAD2"
             :accent "#23705C" :accent-fg "#FFFFFF" :accent-soft "#D8ECE5"
             :ok "#347322" :ok-soft "#E0EFD8"
             :warn "#995C0C" :warn-soft "#F6E7CF"
             :danger "#C03430" :danger-soft "#FADFDA"
             :info "#206C7E" :info-soft "#DAEBF0"
             :violet "#804682" :violet-soft "#EFE1F0")
     :dark  (:bg "#272E33" :fg "#E4DEC9"
             :sidebar "#1E2326" :surface-1 "#2F383E" :surface-2 "#384349" :surface-3 "#435057"
             :sunken "#1E2326" :track "#435057"
             :ink-2 "#AEB8AE" :ink-3 "#8D9890"
             :border "#3D484D" :border-subtle "#333D42" :border-strong "#515F65"
             :select "#2C403E" :hover "#2D363B"
             :accent "#7FBBB3" :accent-fg "#141C1E" :accent-soft "#253D3C"
             :ok "#A7C080" :ok-soft "#2B3C2B"
             :warn "#DBBC7F" :warn-soft "#3D3727"
             :danger "#E67E80" :danger-soft "#43282B"
             :info "#7AC2C8" :info-soft "#243C40"
             :violet "#D699B6" :violet-soft "#3E2C39"))

    (nord
     :label "Nord (Snow Storm / Polar Night)"
     :light-label "Snow Storm"
     :dark-label "Polar Night"
     :light (:bg "#F5F7FA" :fg "#242933"
             :sidebar "#E9EDF3" :surface-1 "#E6EBF2" :surface-2 "#DAE1EC" :surface-3 "#CCD5E3"
             :sunken "#E9EDF3" :track "#CCD5E3"
             :ink-2 "#465063" :ink-3 "#5D687D"
             :border "#D4DCE8" :border-subtle "#E0E6F0" :border-strong "#BCC7D8"
             :select "#DCE7F7" :hover "#EAEFF6"
             :accent "#335F91" :accent-fg "#FFFFFF" :accent-soft "#DAE7F6"
             :ok "#217549" :ok-soft "#DCF0E5"
             :warn "#9A5B10" :warn-soft "#F7E9D5"
             :danger "#B53543" :danger-soft "#F8DFE3"
             :info "#1E6B82" :info-soft "#DAEBF1"
             :violet "#744A94" :violet-soft "#EBE2F3")
     :dark  (:bg "#292F3B" :fg "#ECEFF4"
             :sidebar "#212630" :surface-1 "#323947" :surface-2 "#3B4353" :surface-3 "#465063"
             :sunken "#212630" :track "#465063"
             :ink-2 "#B6C0D1" :ink-3 "#929DB0"
             :border "#3F4758" :border-subtle "#343C4A" :border-strong "#545E73"
             :select "#2E4057" :hover "#303745"
             :accent "#88C0D0" :accent-fg "#141A22" :accent-soft "#2A414E"
             :ok "#A3BE8C" :ok-soft "#2D3E31"
             :warn "#EBCB8B" :warn-soft "#3F3A2C"
             :danger "#F0858F" :danger-soft "#462C33"
             :info "#81B8D0" :info-soft "#293F4D"
             :violet "#C59EC0" :violet-soft "#3D3044"))

    (tokyo-night
     :label "Tokyo Night (Day / Storm)"
     :light-label "Day"
     :dark-label "Storm"
     :light (:bg "#F4F6FA" :fg "#1F2335"
             :sidebar "#E9ECF2" :surface-1 "#E5E9F1" :surface-2 "#D9DFEB" :surface-3 "#CBD3E3"
             :sunken "#E9ECF2" :track "#CBD3E3"
             :ink-2 "#464D6A" :ink-3 "#5D6582"
             :border "#D3D9E6" :border-subtle "#DFE4EE" :border-strong "#BAC3D6"
             :select "#DCE6FC" :hover "#EAEFF7"
             :accent "#2463EB" :accent-fg "#FFFFFF" :accent-soft "#DCE7FE"
             :ok "#1D784E" :ok-soft "#DCF2E7"
             :warn "#9B5A0A" :warn-soft "#F8EBD6"
             :danger "#C42847" :danger-soft "#FADEE4"
             :info "#0C6E8A" :info-soft "#DBF0F6"
             :violet "#6E42C9" :violet-soft "#EAE2FB")
     :dark  (:bg "#1F2335" :fg "#E4E8F7"
             :sidebar "#181B29" :surface-1 "#282D42" :surface-2 "#323852" :surface-3 "#3E4563"
             :sunken "#181B29" :track "#3E4563"
             :ink-2 "#A6B0CE" :ink-3 "#858FAD"
             :border "#353B56" :border-subtle "#2B3047" :border-strong "#4B5375"
             :select "#283659" :hover "#262B40"
             :accent "#7AA2F7" :accent-fg "#111524" :accent-soft "#243356"
             :ok "#73DACA" :ok-soft "#1E3B3C"
             :warn "#E0AF68" :warn-soft "#3B3226"
             :danger "#F7768E" :danger-soft "#422431"
             :info "#7DCFFF" :info-soft "#20394E"
             :violet "#BB9AF7" :violet-soft "#31294E"))

    (gruvbox
     :label "Gruvbox Soft (Light / Dark)"
     :light-label "Gruvbox Light"
     :dark-label "Gruvbox Dark"
     :light (:bg "#F9F5D7" :fg "#282828"
             :sidebar "#EFE8C4" :surface-1 "#ECE4BE" :surface-2 "#E1D7AC" :surface-3 "#D4C898"
             :sunken "#EFE8C4" :track "#D4C898"
             :ink-2 "#4A443C" :ink-3 "#635B50"
             :border "#DCD2A8" :border-subtle "#E6DEC0" :border-strong "#C4B88A"
             :select "#E3E7C2" :hover "#F0E9C6"
             :accent "#076678" :accent-fg "#FFFFFF" :accent-soft "#D8EAE8"
             :ok "#427B14" :ok-soft "#E2EDD0"
             :warn "#9D5806" :warn-soft "#F6E6C6"
             :danger "#AF251C" :danger-soft "#F8DDD6"
             :info "#076678" :info-soft "#D8EAE8"
             :violet "#8F3F71" :violet-soft "#EFE0E6")
     :dark  (:bg "#282828" :fg "#EBDBB2"
             :sidebar "#1F1E1D" :surface-1 "#32302F" :surface-2 "#3C3836" :surface-3 "#4A4542"
             :sunken "#1F1E1D" :track "#4A4542"
             :ink-2 "#BDAE93" :ink-3 "#998C77"
             :border "#423E3B" :border-subtle "#363331" :border-strong "#57514D"
             :select "#383D32" :hover "#302E2D"
             :accent "#83A598" :accent-fg "#181818" :accent-soft "#2B3835"
             :ok "#B8BB26" :ok-soft "#353720"
             :warn "#FABD2F" :warn-soft "#3F341E"
             :danger "#FB6B5B" :danger-soft "#452623"
             :info "#8EC07C" :info-soft "#2B3929"
             :violet "#D3869B" :violet-soft "#3E2B33"))

    (solarized
     :label "Solarized Refined (Light / Dark)"
     :light-label "Solar Light"
     :dark-label "Solar Dark"
     :light (:bg "#FDF6E3" :fg "#1D2C36"
             :sidebar "#EEE8D5" :surface-1 "#EFE9D6" :surface-2 "#E4DEC9" :surface-3 "#D7D0B8"
             :sunken "#EEE8D5" :track "#D7D0B8"
             :ink-2 "#445660" :ink-3 "#596B75"
             :border "#DDD6C1" :border-subtle "#E7E1CE" :border-strong "#C6BEA5"
             :select "#DCEAF2" :hover "#F2ECDA"
             :accent "#1B69A1" :accent-fg "#FFFFFF" :accent-soft "#D9EAF6"
             :ok "#237547" :ok-soft "#DDF0E3"
             :warn "#985F06" :warn-soft "#F6E9CE"
             :danger "#C02E2B" :danger-soft "#FADEDB"
             :info "#15707A" :info-soft "#D8ECEE"
             :violet "#5E50AD" :violet-soft "#E6E3F6")
     :dark  (:bg "#152E38" :fg "#E6F0EE"
             :sidebar "#10242D" :surface-1 "#1C3945" :surface-2 "#244452" :surface-3 "#2D5161"
             :sunken "#10242D" :track "#2D5161"
             :ink-2 "#A4B8BC" :ink-3 "#859CA1"
             :border "#274856" :border-subtle "#1F3D4A" :border-strong "#386070"
             :select "#1F465C" :hover "#1A3642"
             :accent "#5EB0EA" :accent-fg "#0C1B24" :accent-soft "#1B435C"
             :ok "#64C48C" :ok-soft "#1A4036"
             :warn "#E5AC46" :warn-soft "#3A3925"
             :danger "#F27B75" :danger-soft "#432B2F"
             :info "#54C4BE" :info-soft "#194246"
             :violet "#A896EC" :violet-soft "#2B3254"))

    (document
     :label "Editorial Document (Page / Slate)"
     :light-label "Page"
     :dark-label "Slate"
     :light (:bg "#ffffff" :fg "#1f2328"
             :sidebar "#f3f5f8" :surface-1 "#f6f8fa" :surface-2 "#e6ebf1" :surface-3 "#d9e0e8"
             :sunken "#eaeef2" :track "#d9e0e8"
             :ink-2 "#525b65" :ink-3 "#656d76"
             :border "#d1d9e0" :border-subtle "#e4e9ee" :border-strong "#b8c3ce"
             :select "#ddf4ff" :hover "#e9eef5"
             :accent "#0969da" :accent-fg "#ffffff" :accent-soft "#ddf4ff"
             :ok "#1a7f37" :ok-soft "#dafbe1"
             :warn "#9a6700" :warn-soft "#fff5d6"
             :danger "#cf222e" :danger-soft "#ffebe9"
             :info "#056d82" :info-soft "#e0f4f8"
             :important "#6e40c9" :important-soft "#f3ecff"
             :violet "#6e40c9" :violet-soft "#f3ecff")
     :dark  (:bg "#191a1c" :fg "#e6edf3"
             :sidebar "#141517" :surface-1 "#212328" :surface-2 "#282b31" :surface-3 "#32363e"
             :sunken "#121316" :track "#32363e"
             :ink-2 "#9ca4ae" :ink-3 "#848d97"
             :border "#303338" :border-subtle "#26292e" :border-strong "#444952"
             :select "#1a2f4a" :hover "#25272b"
             :accent "#4493f8" :accent-fg "#0b1320" :accent-soft "#152c4d"
             :ok "#56d364" :ok-soft "#193622"
             :warn "#e3b341" :warn-soft "#382d18"
             :danger "#ff6b6b" :danger-soft "#3d1f22"
             :info "#58a6ff" :info-soft "#182e46"
             :important "#a371f7" :important-soft "#2b2140"
             :violet "#a371f7" :violet-soft "#2b2140"))

    (bookshop
     :label "Bookshop Sand (Ivory / Onyx)"
     :light-label "Ivory"
     :dark-label "Onyx"
     :light (:bg "#f9f9f8" :fg "#21201c"
             :sidebar "#f1f0ee" :surface-1 "#ffffff" :surface-2 "#f1f0ef" :surface-3 "#e5e4e1"
             :sunken "#f1f0ee" :track "#e5e4e1"
             :ink-2 "#52504a" :ink-3 "#68655e"
             :border "#dfdedb" :border-subtle "#eae9e6" :border-strong "#c7c5c0"
             :select "#dce6ff" :hover "#efeeec"
             :accent "#3e63dd" :accent-fg "#ffffff" :accent-soft "#e1e9ff"
             :ok "#1f7a54" :ok-soft "#e3f5ec"
             :warn "#9a650a" :warn-soft "#faf0cd"
             :danger "#c62a2f" :danger-soft "#feebec"
             :info "#186888" :info-soft "#e1f0f6"
             :violet "#6550b9" :violet-soft "#f4f0fe")
     :dark  (:bg "#111110" :fg "#eeeeec"
             :sidebar "#161615" :surface-1 "#191918" :surface-2 "#222221" :surface-3 "#2c2c2a"
             :sunken "#161615" :track "#2c2c2a"
             :ink-2 "#a8a6a0" :ink-3 "#86847e"
             :border "#2c2c2a" :border-subtle "#232321" :border-strong "#3e3e3b"
             :select "#263a75" :hover "#1e1e1d"
             :accent "#8da4ef" :accent-fg "#0e1326" :accent-soft "#1d2e62"
             :ok "#4fbf8b" :ok-soft "#132d21"
             :warn "#f3d673" :warn-soft "#3f3618"
             :danger "#ff9592" :danger-soft "#3b1219"
             :info "#70c1e8" :info-soft "#162d3c"
             :violet "#baa7ff" :violet-soft "#291f43"))

    (amber
     :label "Editorial Amber (Day / Night)"
     :light-label "Amber Day"
     :dark-label "Amber Night"
     :light (:bg "#FFFFFF" :fg "#1B2431"
             :sidebar "#F3F5F8" :surface-1 "#F7F8FA" :surface-2 "#EDF0F4" :surface-3 "#E2E7ED"
             :sunken "#F3F5F8" :track "#E2E7ED"
             :ink-2 "#4D5868" :ink-3 "#647080"
             :border "#DAE0E8" :border-subtle "#E6EBF1" :border-strong "#C3CCD8"
             :select "#F0F2F6" :hover "#EEF1F6"
             :accent "#9E5E0B" :accent-fg "#FFFFFF" :accent-soft "#FBF0DD"
             :ok "#1F7A55" :ok-soft "#E0F3EB"
             :warn "#9A610D" :warn-soft "#FBF0DD"
             :danger "#C0392B" :danger-soft "#FCE8E6"
             :info "#1E68A0" :info-soft "#E1EFFA"
             :violet "#6E44C7" :violet-soft "#EFE7FC")
     :dark  (:bg "#0E1116" :fg "#E9EDF3"
             :sidebar "#0A0C10" :surface-1 "#141920" :surface-2 "#1A212B" :surface-3 "#222B37"
             :sunken "#0A0C10" :track "#222B37"
             :ink-2 "#98A3B3" :ink-3 "#7D8898"
             :border "#232C38" :border-subtle "#1B222C" :border-strong "#354152"
             :select "#1E2733" :hover "#171D26"
             :accent "#E8A33D" :accent-fg "#140E05" :accent-soft "#2B2317"
             :ok "#4FBF8B" :ok-soft "#152F24"
             :warn "#E8A33D" :warn-soft "#2E2517"
             :danger "#FF7A85" :danger-soft "#381C22"
             :info "#6FB4E8" :info-soft "#172B3C"
             :violet "#B392F0" :violet-soft "#261F3A"))

    (bili
     :label "Bilibili Rose (Day / Night)"
     :light-label "Rose Day"
     :dark-label "Rose Night"
     :light (:bg "#F1F3F7" :fg "#181C24"
             :sidebar "#E6E9F0" :surface-1 "#FFFFFF" :surface-2 "#F7F8FB" :surface-3 "#E9ECF2"
             :sunken "#E6E9F0" :track "#E9ECF2"
             :ink-2 "#4A5262" :ink-3 "#5F687A"
             :border "#D8DEE8" :border-subtle "#E3E8F0" :border-strong "#C0C8D6"
             :select "#FCE8F0" :hover "#E8ECF3"
             :accent "#B52B5C" :accent-fg "#FFFFFF" :accent-soft "#FCE8F0"
             :ok "#1D7548" :ok-soft "#DFF2E7"
             :warn "#945E06" :warn-soft "#FAF0DA"
             :danger "#BA2630" :danger-soft "#FCE6E8"
             :info "#1B649B" :info-soft "#E0EEF8"
             :violet "#6B3EC4" :violet-soft "#EDE5FC")
     :dark  (:bg "#0B0E14" :fg "#ECF0F6"
             :sidebar "#080A0F" :surface-1 "#131720" :surface-2 "#191E29" :surface-3 "#212836"
             :sunken "#080A0F" :track "#212836"
             :ink-2 "#A4AEBF" :ink-3 "#828D9F"
             :border "#242C3B" :border-subtle "#1B212D" :border-strong "#364156"
             :select "#2B1B27" :hover "#161B26"
             :accent "#FB7299" :accent-fg "#1A080E" :accent-soft "#341C28"
             :ok "#4FB477" :ok-soft "#162E22"
             :warn "#E8B45C" :warn-soft "#332818"
             :danger "#FF7A7A" :danger-soft "#381C20"
             :info "#6FB4E8" :info-soft "#182B3C"
             :violet "#B695F8" :violet-soft "#27203D"))

    (ncm
     :label "NetEase Crimson (Day / Night)"
     :light-label "Crimson Day"
     :dark-label "Crimson Night"
     :light (:bg "#FFFFFF" :fg "#1B1F24"
             :sidebar "#F3F4F7" :surface-1 "#F6F7F9" :surface-2 "#EFF1F4" :surface-3 "#E4E7EB"
             :sunken "#F3F4F7" :track "#E4E7EB"
             :ink-2 "#4E5560" :ink-3 "#666E7A"
             :border "#DCE0E6" :border-subtle "#E7EAEE" :border-strong "#C5CBD4"
             :select "#FBE9EA" :hover "#F1F3F6"
             :accent "#C81E24" :accent-fg "#FFFFFF" :accent-soft "#FBE9EA"
             :ok "#1F7848" :ok-soft "#E0F3E8"
             :warn "#9E6408" :warn-soft "#FBF0DA"
             :danger "#C0292B" :danger-soft "#FCE7E7"
             :info "#1B68A1" :info-soft "#E1EFFA"
             :violet "#7042C9" :violet-soft "#EEE6FC")
     :dark  (:bg "#121315" :fg "#E9ECF1"
             :sidebar "#0D0E10" :surface-1 "#202225" :surface-2 "#25272B" :surface-3 "#2B2E33"
             :sunken "#0D0E10" :track "#2B2E33"
             :ink-2 "#A4ABB6" :ink-3 "#858C97"
             :border "#2F3238" :border-subtle "#24272C" :border-strong "#434850"
             :select "#2E1C1F" :hover "#1E2024"
             :accent "#EC4141" :accent-fg "#0F0607" :accent-soft "#2A1619"
             :ok "#4FB477" :ok-soft "#1A3325"
             :warn "#E8B45C" :warn-soft "#362C1B"
             :danger "#FF7A7A" :danger-soft "#3B2023"
             :info "#6FB4E8" :info-soft "#1C2E3D"
             :violet "#B594F6" :violet-soft "#2B233D"))

    (youtube
     :label "YouTube Cinema (Studio / Theater)"
     :light-label "Studio"
     :dark-label "Theater"
     :light (:bg "#F2F3F7" :fg "#11141B"
             :sidebar "#E8EBF1" :surface-1 "#FFFFFF" :surface-2 "#F7F8FB" :surface-3 "#E8EBF1"
             :sunken "#E8EBF1" :track "#E8EBF1"
             :ink-2 "#49505E" :ink-3 "#5F6777"
             :border "#D8DCE5" :border-subtle "#E3E6EE" :border-strong "#BFC6D4"
             :select "#FDEAEB" :hover "#E9ECF2"
             :accent "#C81B16" :accent-fg "#FFFFFF" :accent-soft "#FDEAEB"
             :ok "#1D7548" :ok-soft "#DFF2E7"
             :warn "#945D06" :warn-soft "#FAF0DA"
             :danger "#C22026" :danger-soft "#FCE7E8"
             :info "#0969DA" :info-soft "#DDF4FF"
             :violet "#6B3EC4" :violet-soft "#EDE5FC")
     :dark  (:bg "#0B0C0F" :fg "#ECEFF4"
             :sidebar "#08090B" :surface-1 "#12141A" :surface-2 "#181B23" :surface-3 "#222632"
             :sunken "#08090B" :track "#222632"
             :ink-2 "#A3ABB8" :ink-3 "#828B9A"
             :border "#232834" :border-subtle "#1A1E27" :border-strong "#363D4E"
             :select "#2D181C" :hover "#161922"
             :accent "#FF5C5C" :accent-fg "#180606" :accent-soft "#31161A"
             :ok "#4CC38A" :ok-soft "#162F24"
             :warn "#F0A43C" :warn-soft "#332718"
             :danger "#FF6B72" :danger-soft "#381B1E"
             :info "#58A6FF" :info-soft "#162A42"
             :violet "#B494F8" :violet-soft "#27203C"))

    (cinema
     :label "Cinema Obsidian (Alabaster / Obsidian)"
     :light-label "Alabaster"
     :dark-label "Obsidian"
     :light (:bg "#F7F8FA" :fg "#161922"
             :sidebar "#EEF1F6" :surface-1 "#F2F4F8" :surface-2 "#FFFFFF" :surface-3 "#E9EDF4"
             :sunken "#EEF1F6" :track "#D8DEE8"
             :ink-2 "#4A5262" :ink-3 "#616A7C"
             :border "#DCE1EB" :border-subtle "#E6EAF2" :border-strong "#C3CBD9"
             :select "#E3ECFF" :hover "#ECEFF6"
             :accent "#2563EB" :accent-fg "#FFFFFF" :accent-soft "#E3ECFF"
             :ok "#1A7F4B" :ok-soft "#DFF3E8"
             :warn "#9A5C08" :warn-soft "#FBF0DA"
             :danger "#C82834" :danger-soft "#FCE7E9"
             :info "#0F6B8A" :info-soft "#E0F2F8"
             :violet "#6841C9" :violet-soft "#EEE6FC"
             :stage "#ECEFF4")
     :dark  (:bg "#111216" :fg "#F1F3F8"
             :sidebar "#0C0D10" :surface-1 "#16181D" :surface-2 "#1B1D23" :surface-3 "#22252D"
             :sunken "#0C0D10" :track "#2C303A"
             :ink-2 "#A6AEBF" :ink-3 "#848D9F"
             :border "#252933" :border-subtle "#1D2028" :border-strong "#383E4C"
             :select "#1C2B4B" :hover "#191C23"
             :accent "#6EA1FF" :accent-fg "#0B1222" :accent-soft "#162542"
             :ok "#3DD68C" :ok-soft "#153024"
             :warn "#F5B942" :warn-soft "#352A17"
             :danger "#FF6B72" :danger-soft "#3A1C20"
             :info "#5CC2E8" :info-soft "#172E3B"
             :violet "#B295FA" :violet-soft "#27213E"
             :stage "#08090C"))

    (telegram
     :label "Telegram Sky (Day / Night)"
     :light-label "Sky Day"
     :dark-label "Sky Night"
     :light (:bg "#ffffff" :fg "#111827"
             :sidebar "#eff2f6" :surface-1 "#f3f5f8" :surface-2 "#e9eef4" :surface-3 "#dde4ed"
             :sunken "#e9eef4" :track "#dde4ed"
             :ink-2 "#4b5563" :ink-3 "#646e7d"
             :border "#e3e8ee" :border-subtle "#eef2f6" :border-strong "#c7d0dc"
             :select "#d9ecfb" :hover "#edf1f6"
             :accent "#196fb3" :accent-fg "#ffffff" :accent-soft "#dbeafe"
             :ok "#167c42" :ok-soft "#dcfce7"
             :warn "#9c6008" :warn-soft "#fef3c7"
             :danger "#c8232c" :danger-soft "#fee2e2"
             :info "#196fb3" :info-soft "#dbeafe"
             :violet "#6d41c7" :violet-soft "#ede9fe")
     :dark  (:bg "#191a1c" :fg "#e9eef4"
             :sidebar "#141517" :surface-1 "#202225" :surface-2 "#26292e" :surface-3 "#2f3339"
             :sunken "#17181a" :track "#2f3339"
             :ink-2 "#9aa8b8" :ink-3 "#8492a2"
             :border "#303338" :border-subtle "#26282b" :border-strong "#444950"
             :select "#2b5278" :hover "#23262a"
             :accent "#5eacef" :accent-fg "#0b1622" :accent-soft "#2b5278"
             :ok "#4fbf67" :ok-soft "#193322"
             :warn "#f0ae46" :warn-soft "#382c19"
             :danger "#ff7373" :danger-soft "#3b1e20"
             :info "#5eacef" :info-soft "#1c3146"
             :violet "#b896f7" :violet-soft "#2b233d")))
  "Built-in curated Light/Dark dual-theme family specifications.")

(defun etaf-ui-dual-theme--emit-ref (ref value)
  "Update reactive REF to VALUE safely from custom setters or watchers."
  (when (and (etaf-ref-p ref) (not (equal (etaf-value ref) value)))
    (condition-case nil
        (etaf-set-value ref value)
      (error
       (run-at-time 0 nil (lambda () (ignore-errors (etaf-set-value ref value))))))))

(defun etaf-ui-dual-theme--invalidate ()
  "Clear cached dual-theme palettes and notify reactive subscribers."
  (clrhash etaf-ui-dual-theme--cache)
  (clrhash etaf-ui-dual-theme--mode-cache)
  (setq etaf-ui-dual-theme--native-cache nil)
  (when (etaf-ref-p etaf-ui-dual-theme--custom-epoch)
    (let ((next (cl-incf etaf-ui-dual-theme--custom-counter)))
      (etaf-ui-dual-theme--emit-ref etaf-ui-dual-theme--custom-epoch next))))

(defun etaf-ui-dual-theme--normalize-family (value)
  "Normalize theme family VALUE into a symbol."
  (cond ((symbolp value) (or value 'paper))
        ((stringp value) (intern (downcase (string-trim value))))
        (t 'paper)))

(defun etaf-ui-dual-theme--set-family-custom (symbol value)
  "Custom `:set' handler for SYMBOL (`etaf-ui-theme-family') and VALUE."
  (let ((sym (etaf-ui-dual-theme--normalize-family value))
        (etaf-ui-dual-theme--in-setter t))
    (set-default symbol sym)
    (etaf-ui-dual-theme--emit-ref etaf-ui-dual-theme--family-ref sym)))

(defun etaf-ui-dual-theme--set-appearance-custom (symbol value)
  "Custom `:set' handler for SYMBOL (`etaf-ui-theme-appearance') and VALUE."
  (let ((mode (if (memq value '(auto light dark)) value 'auto))
        (etaf-ui-dual-theme--in-setter t))
    (set-default symbol mode)
    (etaf-ui-dual-theme--emit-ref etaf-ui-dual-theme--appearance-ref mode)))

(defun etaf-ui-dual-theme--set-custom-themes (symbol value)
  "Custom `:set' handler for SYMBOL (`etaf-ui-custom-themes') and VALUE."
  (let ((etaf-ui-dual-theme--in-setter t))
    (set-default symbol value)
    (etaf-ui-dual-theme--invalidate)))

(defun etaf-ui-dual-theme--watch-var (symbol newval operation where)
  "Synchronize reactive theme refs when SYMBOL is mutated via `setq'."
  (when (and (not etaf-ui-dual-theme--in-setter)
             (eq operation 'set)
             (null where))
    ;; Emacs `add-variable-watcher' runs BEFORE SYMBOL holds NEWVAL; commit
    ;; NEWVAL under `etaf-ui-dual-theme--in-setter' first so synchronous
    ;; reactive effects reading `(symbol-value SYMBOL)' see NEWVAL immediately.
    (let ((etaf-ui-dual-theme--in-setter t))
      (set-default symbol newval))
    (cond
     ((eq symbol 'etaf-ui-theme-family)
      (etaf-ui-dual-theme--emit-ref
       etaf-ui-dual-theme--family-ref
       (etaf-ui-dual-theme--normalize-family newval)))
     ((eq symbol 'etaf-ui-theme-appearance)
      (etaf-ui-dual-theme--emit-ref
       etaf-ui-dual-theme--appearance-ref
       (if (memq newval '(auto light dark)) newval 'auto)))
     ((eq symbol 'etaf-ui-custom-themes)
      (etaf-ui-dual-theme--invalidate))
     (t
      (when-let* ((app (gethash symbol etaf-ui-dual-theme--var-to-app))
                  (entry (gethash app etaf-ui-dual-theme--app-registry))
                  (ref (plist-get entry :ref)))
        (etaf-ui-dual-theme--emit-ref ref newval))))))

(defun etaf-ui-dual-theme--ensure-watcher (symbol)
  "Install `etaf-ui-dual-theme--watch-var' on SYMBOL once."
  (when (and (fboundp 'add-variable-watcher)
             (not (gethash symbol etaf-ui-dual-theme--watched-vars)))
    (puthash symbol t etaf-ui-dual-theme--watched-vars)
    (add-variable-watcher symbol #'etaf-ui-dual-theme--watch-var)))

(defcustom etaf-ui-theme-family 'paper
  "Default dual-theme family used across ETAF applications.
Each family pairs a curated `:light' palette and `:dark' palette (selected
automatically or pinned according to `etaf-ui-theme-appearance').  Defaults to
`paper' (Warm Paper / Espresso) for calm, glare-free contrast in both light
and dark environments.  Set to `native' to sample raw Emacs faces, or to any
user-defined family symbol registered in `etaf-ui-custom-themes'."
  :type '(choice (const :tag "Linear (Porcelain / Graphite)" linear)
                 (const :tag "Paper (Warm Paper / Espresso)" paper)
                 (const :tag "GitHub Primer (Daylight / Dimmed)" github)
                 (const :tag "Catppuccin (Latte / Mocha)" catppuccin)
                 (const :tag "Rosé Pine (Dawn / Moon)" rose-pine)
                 (const :tag "Everforest (Meadow / Forest)" everforest)
                 (const :tag "Nord (Snow Storm / Polar Night)" nord)
                 (const :tag "Tokyo Night (Day / Storm)" tokyo-night)
                 (const :tag "Gruvbox Soft (Light / Dark)" gruvbox)
                 (const :tag "Solarized Refined (Light / Dark)" solarized)
                 (const :tag "Editorial Document (Page / Slate)" document)
                 (const :tag "Bookshop Sand (Ivory / Onyx)" bookshop)
                 (const :tag "Editorial Amber (Day / Night)" amber)
                 (const :tag "Bilibili Rose (Day / Night)" bili)
                 (const :tag "NetEase Crimson (Day / Night)" ncm)
                 (const :tag "YouTube Cinema (Studio / Theater)" youtube)
                 (const :tag "Cinema Obsidian (Alabaster / Obsidian)" cinema)
                 (const :tag "Telegram Sky (Day / Night)" telegram)
                 (const :tag "Emacs Native Theme" native)
                 (symbol :tag "Custom theme family symbol"))
  :set #'etaf-ui-dual-theme--set-family-custom
  :group 'etaf)

(defcustom etaf-ui-theme-appearance 'auto
  "Light/dark appearance policy for `etaf-ui-theme-family'.
`auto' matches whether the active surface or Emacs frame is light or dark;
`light' and `dark' pin the active family's light or dark sub-palette."
  :type '(choice (const :tag "Auto (match host or Emacs light/dark)" auto)
                 (const :tag "Always Light" light)
                 (const :tag "Always Dark" dark))
  :set #'etaf-ui-dual-theme--set-appearance-custom
  :group 'etaf)

(defcustom etaf-ui-custom-themes nil
  "Alist of user-defined (or overridden) Light/Dark dual-theme families.
Each element has the form:
  `(FAMILY-SYMBOL
    :label \"Display Name\"
    :light (:bg \"#RRGGBB\" :fg \"#RRGGBB\" :accent \"#RRGGBB\" ...)
    :dark  (:bg \"#RRGGBB\" :fg \"#RRGGBB\" :accent \"#RRGGBB\" ...))'

Only `:bg', `:fg' and `:accent' are needed per mode; omitted surfaces, text
tiers, borders, status colors, jewel roles and heatmap steps are derived
automatically with WCAG AA contrast guarantees."
  :type '(alist :key-type symbol :value-type plist)
  :set #'etaf-ui-dual-theme--set-custom-themes
  :group 'etaf)

(etaf-ui-dual-theme--ensure-watcher 'etaf-ui-theme-family)
(etaf-ui-dual-theme--ensure-watcher 'etaf-ui-theme-appearance)
(etaf-ui-dual-theme--ensure-watcher 'etaf-ui-custom-themes)

(defun etaf-ui-dual-theme--known-family-p (sym)
  "Return non-nil when SYM names `native' or a registered theme family."
  (and (symbolp sym)
       (or (eq sym 'native)
           (assq sym etaf-ui-custom-themes)
           (assq sym etaf-ui-dual-theme--builtin-specs))))

;;;###autoload
(defun etaf-ui-theme-families ()
  "Return ordered alist of all available dual-theme families and metadata.
Each item is `(FAMILY . (:label S :light-label L :dark-label D :custom-p B))'.
User entries in `etaf-ui-custom-themes' override built-in families of the
same symbol while appending new custom families before `native'."
  (etaf-value etaf-ui-dual-theme--custom-epoch)
  (let ((out nil)
        (seen (make-hash-table :test #'eq)))
    (dolist (spec etaf-ui-dual-theme--builtin-specs)
      (let* ((sym (car spec))
             (custom (cdr (assq sym etaf-ui-custom-themes)))
             (merged (append custom (cdr spec))))
        (puthash sym t seen)
        (push (cons sym
                    (list :label (or (plist-get merged :label) (symbol-name sym))
                          :light-label (or (plist-get merged :light-label) "Light")
                          :dark-label (or (plist-get merged :dark-label) "Dark")
                          :custom-p (not (null custom))))
              out)))
    (dolist (entry etaf-ui-custom-themes)
      (let ((sym (car-safe entry))
            (pl (cdr-safe entry)))
        (when (and (symbolp sym) (not (eq sym 'native)) (not (gethash sym seen)))
          (puthash sym t seen)
          (push (cons sym
                      (list :label (or (plist-get pl :label) (symbol-name sym))
                            :light-label (or (plist-get pl :light-label) "Light")
                            :dark-label (or (plist-get pl :dark-label) "Dark")
                            :custom-p t))
                out))))
    (push (cons 'native
                (list :label "Emacs Native Theme"
                      :light-label "Native"
                      :dark-label "Native"
                      :custom-p nil))
          out)
    (nreverse out)))

(defun etaf-ui-dual-theme--validate-mode-seeds (family mode seeds)
  "Validate SEEDS plist for FAMILY's MODE (`:light' or `:dark')."
  (when seeds
    (unless (and (listp seeds) (zerop (% (length seeds) 2)))
      (signal 'wrong-type-argument (list 'plistp seeds)))
    (let ((tail seeds))
      (while tail
        (let ((k (pop tail))
              (v (pop tail)))
          (unless (keywordp k)
            (signal 'wrong-type-argument (list 'keywordp k)))
          (cond
           ((memq k '(:bg :fg :accent :sidebar :violet :violet-soft
                      :surface-1 :surface-2 :surface-3 :sunken
                      :ink-2 :ink-3 :border :border-subtle :border-strong
                      :select :hover :track :accent-fg :accent-soft
                      :ok :ok-soft :warn :warn-soft :danger :danger-soft
                      :info :info-soft :important :important-soft))
            (unless (and (stringp v) (etaf-ui-host-theme--hex v))
              (error "Invalid color %S for %s in theme `%s' (%s)"
                     v k family mode)))
           ((stringp v)
            (unless (etaf-ui-host-theme--hex v)
              (error "Invalid domain color %S for %s in theme `%s' (%s)"
                     v k family mode)))))))))

;;;###autoload
(defun etaf-ui-register-theme (family &rest spec)
  "Register or update dual-theme FAMILY with plist SPEC.
SPEC accepts `:label', `:light' and `:dark'.  Returns FAMILY and triggers
live reactive repaint across open ETAF views."
  (unless (and (symbolp family) (not (null family)) (not (eq family 'native)))
    (signal 'wrong-type-argument (list 'symbolp family)))
  (etaf-ui-dual-theme--validate-mode-seeds family :light (plist-get spec :light))
  (etaf-ui-dual-theme--validate-mode-seeds family :dark (plist-get spec :dark))
  (let ((etaf-ui-dual-theme--in-setter t)
        (existing (assq family etaf-ui-custom-themes)))
    (if existing
        (setcdr existing spec)
      (setq etaf-ui-custom-themes
            (append etaf-ui-custom-themes (list (cons family spec))))))
  (etaf-ui-dual-theme--invalidate)
  family)

;;;###autoload
(defun etaf-ui-dual-theme-set (&rest args)
  "Update `:family' and/or `:appearance' in a single reactive batch.
Returns `(FAMILY . APPEARANCE)'."
  (let ((has-fam (plist-member args :family))
        (fam (plist-get args :family))
        (has-app (plist-member args :appearance))
        (app (plist-get args :appearance)))
    (when (and has-app (not (memq app '(auto light dark))))
      (signal 'wrong-type-argument (list '(member auto light dark) app)))
    (when (and has-fam (not (symbolp fam)))
      (signal 'wrong-type-argument (list 'symbolp fam)))
    (etaf-batch
     (when has-fam
       (etaf-ui-dual-theme--set-family-custom 'etaf-ui-theme-family fam))
     (when has-app
       (etaf-ui-dual-theme--set-appearance-custom 'etaf-ui-theme-appearance app)))
    (cons etaf-ui-theme-family etaf-ui-theme-appearance)))

;;;; Automatic per-application theme provisioning

(defconst etaf-ui-dual-theme--app-custom-type
  '(choice (const :tag "Inherit global etaf-ui-theme-family" inherit)
           (const :tag "Auto (match host or Emacs light/dark)" auto)
           (const :tag "Always Light" light)
           (const :tag "Always Dark" dark)
           (const :tag "Sepia (Warm Paper Light)" sepia)
           (const :tag "Linear (Porcelain / Graphite)" linear)
           (const :tag "Paper (Warm Paper / Espresso)" paper)
           (const :tag "GitHub Primer (Daylight / Dimmed)" github)
           (const :tag "Catppuccin (Latte / Mocha)" catppuccin)
           (const :tag "Rosé Pine (Dawn / Moon)" rose-pine)
           (const :tag "Everforest (Meadow / Forest)" everforest)
           (const :tag "Nord (Snow Storm / Polar Night)" nord)
           (const :tag "Tokyo Night (Day / Storm)" tokyo-night)
           (const :tag "Gruvbox Soft (Light / Dark)" gruvbox)
           (const :tag "Solarized Refined (Light / Dark)" solarized)
           (const :tag "Editorial Document (Page / Slate)" document)
           (const :tag "Bookshop Sand (Ivory / Onyx)" bookshop)
           (const :tag "Editorial Amber (Day / Night)" amber)
           (const :tag "Bilibili Rose (Day / Night)" bili)
           (const :tag "NetEase Crimson (Day / Night)" ncm)
           (const :tag "YouTube Cinema (Studio / Theater)" youtube)
           (const :tag "Cinema Obsidian (Alabaster / Obsidian)" cinema)
           (const :tag "Telegram Sky (Day / Night)" telegram)
           (const :tag "Emacs Native Theme" native)
           (symbol :tag "Custom theme family symbol")
           (plist :tag "Explicit (:family FAMILY :appearance APPEARANCE)"
                  :options ((:family symbol)
                            (:appearance (choice (const auto)
                                                 (const light)
                                                 (const dark))))))
  "Unified Custom `:type' shared by every auto-generated `<app>-theme'.")

(defun etaf-ui-dual-theme--set-app-var (symbol value)
  "Custom `:set' handler for per-application theme variable SYMBOL."
  (let ((etaf-ui-dual-theme--in-setter t))
    (set-default symbol value)
    (when-let* ((app (gethash symbol etaf-ui-dual-theme--var-to-app))
                (entry (gethash app etaf-ui-dual-theme--app-registry))
                (ref (plist-get entry :ref)))
      (etaf-ui-dual-theme--emit-ref ref value))))

(defun etaf-ui-dual-theme--initialize-app-var (symbol exp)
  "Initialize per-app theme SYMBOL preserving pre-bound or saved values."
  (let ((val (cond
              ((get symbol 'saved-value)
               (eval (car (get symbol 'saved-value)) t))
              ((default-boundp symbol)
               (default-value symbol))
              (t
               (eval exp t)))))
    (etaf-ui-dual-theme--set-app-var symbol val)))

;;;###autoload
(defun etaf-ui-register-app-theme (app &rest props)
  "Provision or update unified per-app theme configuration for APP.
PROPS accepts `:default' (initial theme spec, default `inherit'), `:group'
(Custom group symbol, default APP), `:title' (display name), `:derive'
(`(lambda (palette) ...)' returning domain role plist) and `:variable'
(Custom variable symbol, default `<app>-theme').  Returns the variable."
  (unless (and (symbolp app) app (not (keywordp app)))
    (signal 'wrong-type-argument (list 'symbolp app)))
  (let* ((prev (gethash app etaf-ui-dual-theme--app-registry))
         (var (or (plist-get props :variable)
                  (plist-get prev :variable)
                  (intern (format "%s-theme" app))))
         (has-def (plist-member props :default))
         (def-val (cond (has-def (plist-get props :default))
                        (prev (plist-get prev :default))
                        (t 'inherit)))
         (group (or (plist-get props :group)
                    (plist-get prev :group)
                    app))
         (title (or (plist-get props :title)
                    (plist-get prev :title)
                    (symbol-name app)))
         (derive (if (plist-member props :derive)
                     (plist-get props :derive)
                   (plist-get prev :derive)))
         (had-bound (default-boundp var))
         (user-prebound (if prev
                            (plist-get prev :user-prebound)
                          had-bound))
         (ref (or (plist-get prev :ref)
                  (etaf-ref (if had-bound (default-value var) def-val)
                            :name var)))
         (doc (format "Theme configuration for `%s' (%s).
Set to `inherit' to follow `etaf-ui-theme-family' and
`etaf-ui-theme-appearance', a paired Light/Dark family symbol (`linear',
`paper', `github', `catppuccin', `rose-pine', `everforest', `nord',
`tokyo-night', `gruvbox', `solarized', `bili', `ncm', `youtube', `amber',
`cinema', `telegram', `document', `bookshop', `native', or a custom family
in `etaf-ui-custom-themes'), `auto'/`light'/`dark'/`sepia', or a plist
`(:family FAMILY :appearance APPEARANCE)'."
                      app title)))
    (when (and derive (not (functionp derive)))
      (signal 'wrong-type-argument (list 'functionp derive)))
    (puthash var app etaf-ui-dual-theme--var-to-app)
    (puthash app (list :app app
                       :variable var
                       :default def-val
                       :group group
                       :title title
                       :derive derive
                       :user-prebound user-prebound
                       :ref ref)
             etaf-ui-dual-theme--app-registry)
    (unless (custom-variable-p var)
      (custom-declare-variable
       var (list 'quote def-val) doc
       :type etaf-ui-dual-theme--app-custom-type
       :initialize #'etaf-ui-dual-theme--initialize-app-var
       :set #'etaf-ui-dual-theme--set-app-var
       :group group))
    ;; If a more specific `:default' arrived after an implicit `inherit'
    ;; registration and the user had not customized or set the variable,
    ;; upgrade its default value cleanly.
    (when (and has-def
               prev
               (eq (plist-get prev :default) 'inherit)
               (not (eq def-val 'inherit))
               (not user-prebound)
               (not (get var 'saved-value))
               (eq (default-value var) 'inherit))
      (put var 'standard-value (list (list 'quote def-val)))
      (etaf-ui-dual-theme--set-app-var var def-val))
    (etaf-ui-dual-theme--ensure-watcher var)
    (when (and prev (not (eq derive (plist-get prev :derive))))
      (etaf-ui-dual-theme--invalidate))
    var))

;;;###autoload
(defmacro etaf-ui-define-app-theme (app &rest props)
  "Declare and register unified per-application `<app>-theme' for APP.
Emits a compile-time `(defvar <app>-theme)' declaration and registers PROPS
with `etaf-ui-register-app-theme'."
  (declare (indent 1))
  (let* ((sym (if (and (consp app) (eq (car app) 'quote)) (cadr app) app))
         (var (or (plist-get props :variable)
                  (intern (format "%s-theme" sym)))))
    `(progn
       (defvar ,var)
       (etaf-ui-register-app-theme ',sym ,@props))))

;;;###autoload
(defun etaf-ui-app-theme-variable (app)
  "Return the Custom theme variable symbol for APP, registering it if needed."
  (let ((entry (gethash app etaf-ui-dual-theme--app-registry)))
    (if entry
        (plist-get entry :variable)
      (etaf-ui-register-app-theme app))))

(defun etaf-ui-dual-theme--apply-spec (spec base-fam base-app)
  "Overlay theme SPEC onto `(BASE-FAM . BASE-APP)'."
  (cond
   ((or (null spec) (eq spec 'inherit))
    (cons 'inherit 'inherit))
   ((eq spec 'sepia)
    (cons 'paper 'light))
   ((memq spec '(auto light dark))
    (cons base-fam spec))
   ((memq spec '(warm-light))
    (cons 'paper 'light))
   ((memq spec '(warm-dark))
    (cons 'paper 'dark))
   ((symbolp spec)
    (cons spec base-app))
   ((and (listp spec) (zerop (% (length spec) 2)))
    (let ((f (plist-get spec :family))
          (a (plist-get spec :appearance)))
      (cons (or f base-fam) (or a base-app))))
   (t
    (cons base-fam base-app))))

;;;###autoload
(defun etaf-ui-app-theme-spec (app &optional override)
  "Resolve `(FAMILY . APPEARANCE)' for APP and optional runtime OVERRIDE."
  (etaf-value etaf-ui-dual-theme--family-ref)
  (etaf-value etaf-ui-dual-theme--appearance-ref)
  (let* ((entry (and app (or (gethash app etaf-ui-dual-theme--app-registry)
                             (progn
                               (etaf-ui-register-app-theme app)
                               (gethash app etaf-ui-dual-theme--app-registry)))))
         (ref (and entry (plist-get entry :ref)))
         (var (and entry (plist-get entry :variable)))
         (def-spec (if entry (plist-get entry :default) 'inherit)))
    (when ref (etaf-value ref))
    (pcase-let* ((`(,def-fam . ,def-app)
                  (etaf-ui-dual-theme--apply-spec def-spec 'inherit 'inherit))
                 (val (if (and var (boundp var)) (symbol-value var) def-spec))
                 (`(,var-fam . ,var-app)
                  (if (or (null val) (eq val 'inherit))
                      (cons 'inherit 'inherit)
                    (etaf-ui-dual-theme--apply-spec val def-fam 'inherit)))
                 (`(,ov-fam . ,ov-app)
                  (if (or (null override) (eq override 'inherit))
                      (cons var-fam var-app)
                    (etaf-ui-dual-theme--apply-spec
                     override
                     (if (eq var-fam 'inherit) def-fam var-fam)
                     (if (eq var-app 'inherit) def-app var-app))))
                 (final-fam (if (or (null ov-fam) (eq ov-fam 'inherit))
                                etaf-ui-theme-family
                              ov-fam))
                 (final-app (if (or (null ov-app) (eq ov-app 'inherit))
                                etaf-ui-theme-appearance
                              ov-app)))
      (cons final-fam final-app))))

;;;###autoload
(defun etaf-ui-set-app-theme (app value)
  "Set APP's `<app>-theme' option to VALUE and repaint live views."
  (let ((var (etaf-ui-app-theme-variable app)))
    (etaf-ui-dual-theme--set-app-var var value)
    value))

(defun etaf-ui-dual-theme--on-app-register (id manifest)
  "Hook function provisioning `<id>-theme' on `etaf-app-register'."
  (let ((th (plist-get manifest :theme))
        (title (plist-get manifest :title)))
    (cond
     ((and (listp th) th (keywordp (car th)))
      (if (or (plist-member th :family) (plist-member th :appearance))
          (etaf-ui-register-app-theme id :title title :default th)
        (apply #'etaf-ui-register-app-theme id :title title th)))
     ((symbolp th)
      (if th
          (etaf-ui-register-app-theme id :title title :default th)
        (etaf-ui-register-app-theme id :title title)))
     (t
      (etaf-ui-register-app-theme id :title title)))))

(add-hook 'etaf-app-register-functions #'etaf-ui-dual-theme--on-app-register)
(when (fboundp 'etaf-app-list)
  (dolist (manifest (etaf-app-list))
    (when-let* ((id (plist-get manifest :id)))
      (etaf-ui-dual-theme--on-app-register id manifest))))

;;;; Palette construction and two-tier derivation

(defun etaf-ui-dual-theme--enrich (p family appearance &optional sidebar violet violet-soft)
  "Enrich host palette P with `:sidebar', `:violet' and heatmap steps."
  (let* ((bg (plist-get p :surface-0))
         (ink (plist-get p :ink-1))
         (ok (plist-get p :ok))
         (dark-p (plist-get p :dark-p))
         (sb (or sidebar
                 (plist-get p :sunken)
                 (if dark-p
                     (etaf-ui-color-mix bg "#000000" 0.22)
                   (etaf-ui-color-mix bg ink 0.04))))
         (raw-vio (or violet (plist-get p :important) (plist-get p :accent)))
         (vio (etaf-ui-color-legible raw-vio bg 4.5))
         (vsoft (or violet-soft
                    (etaf-ui-color-mix bg vio (if dark-p 0.22 0.12))))
         (ink2 (etaf-ui-color-legible (plist-get p :ink-2) bg 5.2))
         (ink3 (etaf-ui-color-legible (plist-get p :ink-3) bg 4.5)))
    (append
     (list :family family
           :appearance appearance
           :effective-mode (if dark-p 'dark 'light)
           :sidebar sb
           :violet vio
           :violet-soft vsoft
           :ink-2 ink2
           :muted ink2
           :ink-3 ink3
           :dim ink3
           :faint ink3
           :bar-track (etaf-ui-color-mix bg ink (if dark-p 0.16 0.13))
           :heat-empty (etaf-ui-color-mix bg ink (if dark-p 0.06 0.05))
           :heat0 (etaf-ui-color-mix bg ink (if dark-p 0.16 0.12))
           :heat0-sel (etaf-ui-color-mix (plist-get p :select) ink (if dark-p 0.24 0.20))
           :heat1 (etaf-ui-color-mix bg ok (if dark-p 0.34 0.28))
           :heat2 (etaf-ui-color-mix bg ok (if dark-p 0.64 0.56))
           :heat3 ok)
     p)))

(defun etaf-ui-dual-theme--build-mode (family mode seeds)
  "Build `(EXTRA-KVS . ENRICHED-PALETTE)' for FAMILY and MODE from SEEDS."
  (let ((host-opts nil)
        (extra-kvs nil)
        (sidebar nil)
        (violet nil)
        (violet-soft nil)
        (tail seeds))
    (while tail
      (let ((k (pop tail))
            (v (pop tail)))
        (cond
         ((eq k :sidebar) (setq sidebar (etaf-ui-host-theme--hex v)))
         ((eq k :violet) (setq violet (etaf-ui-host-theme--hex v)))
         ((eq k :violet-soft) (setq violet-soft (etaf-ui-host-theme--hex v)))
         ((memq k etaf-ui-host-theme--palette-options)
          (push k host-opts)
          (push v host-opts))
         (t
          (push k extra-kvs)
          (push v extra-kvs)))))
    (let* ((full-curated-p (and (plist-get seeds :surface-1)
                                (plist-get seeds :ink-2)
                                (plist-get seeds :ink-3)))
           (p (apply #'etaf-ui-host-theme-palette
                     :mode mode
                     :curated full-curated-p
                     :aliases t
                     (nreverse host-opts))))
      (cons (nreverse extra-kvs)
            (etaf-ui-dual-theme--enrich
             p family mode sidebar violet violet-soft)))))

(defun etaf-ui-dual-theme--family-spec (family)
  "Return merged `(:light ... :dark ...)' plist for FAMILY."
  (let* ((custom (cdr (assq family etaf-ui-custom-themes)))
         (builtin (cdr (assq family etaf-ui-dual-theme--builtin-specs)))
         (fallback (cdr (assq 'paper etaf-ui-dual-theme--builtin-specs))))
    (cond
     ((and custom builtin)
      (list :label (or (plist-get custom :label) (plist-get builtin :label))
            :light (or (plist-get custom :light) (plist-get builtin :light))
            :dark (or (plist-get custom :dark) (plist-get builtin :dark))))
     (custom
      (list :label (or (plist-get custom :label) (symbol-name family))
            :light (or (plist-get custom :light) (plist-get fallback :light))
            :dark (or (plist-get custom :dark) (plist-get fallback :dark))))
     (builtin builtin)
     (t fallback))))

(defun etaf-ui-dual-theme--auto-mode (&optional frame)
  "Resolve `auto' appearance from host `etaf-appearance-provide' or FRAME."
  (let ((injected (etaf-inject 'appearance nil)))
    (cond
     ((or (etaf-ref-p injected) (etaf-computed-p injected))
      (let ((resolved (etaf-value injected)))
        (if (memq resolved '(light dark))
            resolved
          (if (plist-get (etaf-ui-host-theme-palette :mode 'auto :frame frame)
                         :dark-p)
              'dark
            'light))))
     ((memq injected '(light dark))
      injected)
     (t
      (if (plist-get (etaf-ui-host-theme-palette :mode 'auto :frame frame)
                     :dark-p)
          'dark
        'light)))))

;;;###autoload
(defun etaf-ui-dual-theme-palette (&rest options)
  "Return the resolved dual-theme semantic palette plist.
OPTIONS accepts `:app' (registered app symbol resolving `<app>-theme' and
registered `:derive'), `:family' (symbol or `inherit'), `:appearance'
(`auto', `light', `dark', `sepia' or `inherit'), `:derive'
(`(lambda (palette) ...)' returning domain role plist), `:frame' and `:extras'."
  (etaf-value etaf-ui-dual-theme--family-ref)
  (etaf-value etaf-ui-dual-theme--appearance-ref)
  (etaf-value etaf-ui-dual-theme--custom-epoch)
  (let* ((app (plist-get options :app))
         (raw-fam (plist-get options :family))
         (raw-app (plist-get options :appearance))
         (override (cond
                    ((and raw-fam (not (eq raw-fam 'inherit))
                          raw-app (not (eq raw-app 'inherit)))
                     (list :family raw-fam :appearance raw-app))
                    ((and raw-fam (not (eq raw-fam 'inherit))) raw-fam)
                    ((and raw-app (not (eq raw-app 'inherit))) raw-app)
                    (t nil)))
         (pair (if app
                   (etaf-ui-app-theme-spec app override)
                 (etaf-ui-dual-theme--apply-spec
                  override etaf-ui-theme-family etaf-ui-theme-appearance)))
         (family (let ((f (car pair)))
                   (if (or (null f) (eq f 'inherit)) etaf-ui-theme-family f)))
         (appearance (let ((a (cdr pair)))
                       (if (or (null a) (eq a 'inherit))
                           etaf-ui-theme-appearance
                         a)))
         (derive-fn (or (plist-get options :derive)
                        (and app
                             (plist-get (gethash app etaf-ui-dual-theme--app-registry)
                                        :derive))))
         (frame (plist-get options :frame))
         (extras (plist-get options :extras))
         (mode (pcase appearance
                 ('light 'light)
                 ('dark 'dark)
                 ('sepia 'light)
                 (_ (etaf-ui-dual-theme--auto-mode frame)))))
    (let ((resolved
           (if (eq family 'native)
               (let* ((p (etaf-ui-host-theme-palette
                          :mode (if (eq appearance 'auto) mode appearance)
                          :frame frame :aliases t))
                      (enriched
                       (if (eq p (car-safe etaf-ui-dual-theme--native-cache))
                           (cdr etaf-ui-dual-theme--native-cache)
                         (let ((e (etaf-ui-dual-theme--enrich p 'native appearance)))
                           (setq etaf-ui-dual-theme--native-cache (cons p e))
                           e))))
                 (if derive-fn
                     (append (funcall derive-fn enriched) enriched)
                   enriched))
             (let* ((eff-fam (if (etaf-ui-dual-theme--known-family-p family)
                                 family
                               'paper))
                    (full-key (list eff-fam mode
                                    etaf-ui-dual-theme--custom-counter
                                    derive-fn)))
               (or (gethash full-key etaf-ui-dual-theme--cache)
                   (let* ((mkey (list eff-fam mode
                                      etaf-ui-dual-theme--custom-counter))
                          (pair-cell
                           (or (gethash mkey etaf-ui-dual-theme--mode-cache)
                               (let* ((spec (etaf-ui-dual-theme--family-spec eff-fam))
                                      (seeds (plist-get spec
                                                        (if (eq mode 'dark)
                                                            :dark
                                                          :light))))
                                 (puthash mkey
                                          (etaf-ui-dual-theme--build-mode
                                           eff-fam mode seeds)
                                          etaf-ui-dual-theme--mode-cache))))
                          (seed-extras (car pair-cell))
                          (core-pal (cdr pair-cell))
                          (seed-pal (if seed-extras
                                        (append seed-extras core-pal)
                                      core-pal))
                          (out (if derive-fn
                                   (append seed-extras
                                           (funcall derive-fn seed-pal)
                                           core-pal)
                                 seed-pal)))
                     (puthash full-key out etaf-ui-dual-theme--cache)))))))
      (if extras (append extras resolved) resolved))))

;;;###autoload
(defun etaf-ui-dual-theme-ref (&rest options)
  "Return a reactive `etaf-computed' of tokens from `etaf-ui-dual-theme-palette'.
Accepts `:app', `:derive', `:family-ref', `:appearance-ref', `:family',
`:appearance', `:frame', `:overrides', `:transform' and `:name'."
  (let* ((app-id (plist-get options :app))
         (derive (plist-get options :derive))
         (fam-ref (plist-get options :family-ref))
         (app-ref (plist-get options :appearance-ref))
         (fam-const (plist-get options :family))
         (app-const (plist-get options :appearance))
         (frame (plist-get options :frame))
         (overrides (plist-get options :overrides))
         (transform (plist-get options :transform))
         (name (or (plist-get options :name)
                   (and app-id (intern (format "%s-theme-tokens" app-id)))
                   'etaf-ui-dual-theme)))
    (when (and transform (not (functionp transform)))
      (signal 'wrong-type-argument (list 'functionp transform)))
    (etaf-computed
     (lambda ()
       (let* ((fam (if fam-ref (etaf-value fam-ref) fam-const))
              (app (if app-ref (etaf-value app-ref) app-const))
              (pal (etaf-ui-dual-theme-palette
                    :app app-id :derive derive
                    :family fam :appearance app :frame frame))
              (ov (if (functionp overrides) (funcall overrides pal) overrides))
              (tokens (etaf-ui-host-theme-tokens :palette pal :overrides ov)))
         (if transform
             (funcall transform pal tokens)
           tokens)))
     :test #'equal
     :name name)))

;;;###autoload
(defun etaf-ui-select-theme (&optional app)
  "Interactively switch global or per-application paired Light/Dark theme.
Inside an open ETAF application buffer, detects APP via `etaf-app-id' so
you can switch either `<app>-theme' (including `inherit') or global
`etaf-ui-theme-family' and `etaf-ui-theme-appearance'."
  (interactive)
  (let* ((target-app (or app (and (fboundp 'etaf-app-id) (etaf-app-id))))
         (fams (etaf-ui-theme-families))
         (choices nil))
    (when target-app
      (let* ((var (etaf-ui-app-theme-variable target-app))
             (cur (and (boundp var) (symbol-value var))))
        (push (cons (format "App (%s): Inherit Global Theme%s"
                            target-app (if (eq cur 'inherit) " *" ""))
                    (list :scope 'app :app target-app :value 'inherit))
              choices)
        (dolist (entry fams)
          (let* ((sym (car entry))
                 (lbl (plist-get (cdr entry) :label))
                 (mark (if (or (eq cur sym)
                               (and (listp cur) (eq (plist-get cur :family) sym)))
                           " *" "")))
            (push (cons (format "App (%s): %s%s" target-app lbl mark)
                        (list :scope 'app :app target-app :value sym))
                  choices)))
        (dolist (ap '((auto . "Auto (match host/frame)")
                      (light . "Always Light")
                      (dark . "Always Dark")))
          (push (cons (format "App (%s) Appearance: %s" target-app (cdr ap))
                      (list :scope 'app-appearance :app target-app :value (car ap)))
                choices))))
    (dolist (entry fams)
      (let* ((sym (car entry))
             (lbl (plist-get (cdr entry) :label))
             (tag (if (plist-get (cdr entry) :custom-p) " [custom]" ""))
             (mark (if (eq sym etaf-ui-theme-family) " *" "")))
        (push (cons (format "Global Theme: %s%s%s" lbl tag mark)
                    (list :scope 'global-family :value sym))
              choices)))
    (dolist (ap '((auto . "Auto (match Emacs light/dark)")
                  (light . "Always Light")
                  (dark . "Always Dark")))
      (let ((mark (if (eq (car ap) etaf-ui-theme-appearance) " *" "")))
        (push (cons (format "Global Appearance: %s%s" (cdr ap) mark)
                    (list :scope 'global-appearance :value (car ap)))
              choices)))
    (setq choices (nreverse choices))
    (let* ((prompt (if target-app
                       (pcase-let ((`(,f . ,a) (etaf-ui-app-theme-spec target-app)))
                         (format "Theme [%s: %s/%s | global: %s/%s]: "
                                 target-app f a
                                 etaf-ui-theme-family etaf-ui-theme-appearance))
                     (format "Global Theme [%s/%s]: "
                             etaf-ui-theme-family etaf-ui-theme-appearance)))
           (picked (completing-read prompt (mapcar #'car choices) nil t))
           (action (cdr (assoc picked choices))))
      (pcase (plist-get action :scope)
        ('app
         (etaf-ui-set-app-theme (plist-get action :app) (plist-get action :value)))
        ('app-appearance
         (let* ((a (plist-get action :app))
                (cur-fam (car (etaf-ui-app-theme-spec a))))
           (etaf-ui-set-app-theme
            a (list :family cur-fam :appearance (plist-get action :value)))))
        ('global-family
         (etaf-ui-dual-theme-set :family (plist-get action :value)))
        ('global-appearance
         (etaf-ui-dual-theme-set :appearance (plist-get action :value)))))))

(provide 'etaf-ui-dual-theme)
;;; etaf-ui-dual-theme.el ends here
