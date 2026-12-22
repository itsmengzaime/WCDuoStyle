#!/bin/bash
REAL_CLANG=${REAL_CLANG:-/usr/bin/clang}
LD64=${LD64:-/usr/bin/ld64.lld}
echo "== CLANG: $*" >> /tmp/clang.args
"$REAL_CLANG" --ld-path="$LD64" "$@" 2>>/tmp/clang.err
exit $?
