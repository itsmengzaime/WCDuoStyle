#!/bin/bash
# ld wrapper: forward to ld64.lld while capturing linker diagnostics
LOG=${LD_WRAP_LOG:-/tmp/ld.err}
LD64=$(command -v ld64.lld || command -v ld.lld || command -v lld)
{ echo "== LD CALL: $*"; "$LD64" "$@"; } 2>&1 | tee -a "$LOG"
exit "${PIPESTATUS[0]}"
