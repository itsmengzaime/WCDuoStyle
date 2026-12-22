#!/bin/bash
# clang wrapper for Linux -> Mach-O builds: force ld64.lld and inject target when missing
REAL_CLANG=${REAL_CLANG:-/usr/bin/clang}
LD64=${LD64:-/usr/bin/ld64.lld}
SDK=${SDKROOT:-}
arch=arm64
hastarget=0
for a in "$@"; do
  case "$a" in */arm64e/*) arch=arm64e ;; esac
  if [ "$a" = "-target" ]; then hastarget=1; fi
done
extra=()
if [ $hastarget -eq 0 ]; then
  extra+=(-target "${arch}-apple-ios15.0")
  if [ -n "$SDK" ]; then extra+=(-isysroot "$SDK"); fi
fi
echo "== CLANG($arch): $*" >> /tmp/clang.args
"$REAL_CLANG" --ld-path="$LD64" "${extra[@]}" "$@" 2>>/tmp/clang.err
exit $?
