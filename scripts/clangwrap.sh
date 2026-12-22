#!/bin/bash
# clang wrapper: force ld64.lld as the Mach-O linker on Linux
REAL_CLANG=${REAL_CLANG:-/usr/bin/clang}
LD64=${LD64:-/usr/bin/ld64.lld}
"$REAL_CLANG" --ld-path="$LD64" "$@" 2> >(tee -a /tmp/clang.err >&2)
exit "${PIPESTATUS[0]}"
