#!/bin/sh
# Build the optional cross-platform libmpv dynamic module for etaf-media.
# Pure portable C11: requires only emacs-module.h (and optional egfx_abi.h
# when building with egfx GPU provider support); libmpv is loaded dynamically
# at runtime on macOS (.dylib), Linux (.so) and Windows (.dll).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
emacs=${EMACS:-emacs}
include=${EMACS_MODULE_INCLUDE:-${EMACS_INCLUDE:-$("$emacs" -Q --batch --eval \
  '(princ (file-name-directory (or (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")) "./emacs-module.h")))' 2>/dev/null)}}
if [ -n "${EGFX_INCLUDE:-}" ]; then
  egfx_include=$EGFX_INCLUDE
elif [ -f "$root/../../../../emacs-gfx/packages/egfx/native/include/egfx_abi.h" ]; then
  egfx_include="$root/../../../../emacs-gfx/packages/egfx/native/include"
elif [ -f "$root/native/egfx_abi.h" ]; then
  egfx_include="$root/native"
else
  egfx_include="$root/../egfx/native/include"
fi
extension=so
extra_flags=""
arch_flags=""
extra_srcs=""
case "$(uname -s)" in
  Darwin)
    extension=dylib
    arch_flags="-Wl,-install_name,etaf-video-mpv.dylib"
    if [ "${PORTABLE:-0}" = "1" ]; then
      arch_flags="$arch_flags -mmacosx-version-min=12.0"
    fi
    if [ -n "${ARCH:-}" ]; then
      arch_flags="$arch_flags -arch $ARCH"
    fi
    if [ -f "$egfx_include/egfx_abi.h" ]; then
      extra_srcs="$root/native/etaf-video-mpv-macos.m"
      extra_flags="-fobjc-arc -framework Foundation -framework QuartzCore -framework IOSurface"
    fi
    ;;
  MINGW*|CYGWIN*|MSYS*)
    extension=dll
    extra_flags="-ld3d11 -ldxgi"
    if [ "${PORTABLE:-0}" = "1" ]; then
      extra_flags="-static-libgcc $extra_flags"
    fi
    ;;
  Linux)
    extra_flags="-ldl -lpthread -lm"
    ;;
  *) extra_flags="-ldl -lpthread" ;;
esac
if [ -f "$egfx_include/egfx_abi.h" ]; then
  set -- -DETAF_HAS_EGFX_ABI=1 -I "$egfx_include"
else
  set --
fi
canvas_flag=""
if [ "${PORTABLE:-0}" != "1" ] && [ -f "$include/emacs-module.h" ] && grep -q "canvas_data" "$include/emacs-module.h"; then
  canvas_flag="-DETAF_EMACS_HAS_CANVAS=1"
  if grep -q "canvas_width" "$include/emacs-module.h" && grep -q "canvas_height" "$include/emacs-module.h"; then
    canvas_flag="$canvas_flag -DETAF_EMACS_HAS_CANVAS_DIMS=1"
  fi
fi
"${CC:-cc}" -std=c11 -shared -fPIC -O2 -Wall -Wextra \
  $arch_flags \
  $canvas_flag \
  "$@" \
  -I "$include" \
  -I "$root/native" \
  "$root/native/etaf-video-mpv.c" \
  $extra_srcs \
  $extra_flags \
  -o "$root/native/etaf-video-mpv.$extension"
printf 'built %s\n' "$root/native/etaf-video-mpv.$extension"
