#!/bin/sh
# Build the libghostty-vt Emacs dynamic module for etaf-term.
# Installs into ${XDG_CACHE_HOME:-~/.cache}/emacs-taf/native/etaf-term/1/
# by default so the Git tree remains binary-free.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
emacs=${EMACS:-emacs}
include=${EMACS_MODULE_INCLUDE:-${EMACS_INCLUDE:-$("$emacs" -Q --batch --eval \
  '(princ (file-name-directory (or (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")) "./emacs-module.h")))' 2>/dev/null)}}

ghostty_ver=${LIBGHOSTTY_VT_VERSION:-1.0.2}
cache_base=${XDG_CACHE_HOME:-$HOME/.cache}
ghostty_cache="$cache_base/emacs-taf/build/libghostty-vt/$ghostty_ver"
out_dir=${ETAF_TERM_NATIVE_OUT:-"$cache_base/emacs-taf/native/etaf-term/1"}
mkdir -p "$out_dir"

case "$(uname -s)" in
  Darwin)
    ext=dylib
    xc="$ghostty_cache/ghostty-vt.xcframework/macos-arm64_x86_64"
    if [ ! -f "$xc/libghostty-vt.a" ]; then
      mkdir -p "$ghostty_cache"
      (
        cd "$ghostty_cache"
        curl -fsSL "https://release.files.ghostty.org/libghostty-vt/$ghostty_ver/SHA256SUMS" -o SHA256SUMS
        curl -fsSL "https://release.files.ghostty.org/libghostty-vt/$ghostty_ver/ghostty-vt-$ghostty_ver.xcframework.zip" -o "ghostty-vt-$ghostty_ver.xcframework.zip"
        grep "ghostty-vt-$ghostty_ver.xcframework.zip" SHA256SUMS | shasum -a 256 -c -
        unzip -qo "ghostty-vt-$ghostty_ver.xcframework.zip"
      )
    fi
    ghostty_inc=${LIBGHOSTTY_VT_INCLUDE:-"$xc/Headers"}
    ghostty_lib=${LIBGHOSTTY_VT_LIB:-"$xc/libghostty-vt.a"}
    extra_flags="-Wl,-install_name,etaf-term-vt.dylib -lpthread"
    ;;
  Linux)
    ext=so
    ghostty_inc=${LIBGHOSTTY_VT_INCLUDE:-/usr/local/include}
    ghostty_lib=${LIBGHOSTTY_VT_LIB:--lghostty-vt}
    extra_flags="-lutil -lpthread"
    ;;
  *)
    echo "Unsupported host OS: $(uname -s)" >&2
    exit 1
    ;;
esac

out_file="$out_dir/etaf-term-vt.$ext"
"${CC:-cc}" -std=c11 -shared -fPIC -O2 -Wall -Wextra -Werror \
  -I "$include" \
  -I "$ghostty_inc" \
  "$root/native/etaf_term_vt.c" \
  "$ghostty_lib" \
  $extra_flags \
  -o "$out_file"

printf 'built %s\n' "$out_file"
