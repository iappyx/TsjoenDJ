#!/bin/bash
# Builds the Rust core: the engine binary, the static library and the Swift bindings.
# Output: macos/Generated. Usage: scripts/build-core.sh [debug|release]
#
# REMAP=1 keeps build paths out of the binaries; release builds set it.
set -euo pipefail
source "$(dirname "$0")/env.sh"
PROFILE="${1:-release}"
OUT="$ROOT/macos/Generated"
FLAGS=()
[ "$PROFILE" = "release" ] && FLAGS=(--release)
if [ "${REMAP:-0}" = "1" ]; then
  # \x1f separates flags, so paths with spaces survive.
  CARGO_ENCODED_RUSTFLAGS="$(printf -- '--remap-path-prefix=%s=/cargo\x1f--remap-path-prefix=%s=/tsjoen' "$CARGO_HOME" "$ROOT")"
  export CARGO_ENCODED_RUSTFLAGS
fi
cd "$ROOT/core"
cargo build ${FLAGS[@]+"${FLAGS[@]}"} -p tsjoen-ffi -p tsjoen-engine-app
LIB="target/$PROFILE"
mkdir -p "$OUT/tmp" "$OUT/Swift" "$OUT/tsjoen_ffiFFI" "$OUT/TsjoenC"
cargo run -q -p tsjoen-ffi --features bindgen --bin uniffi-bindgen -- generate \
  --library "$LIB/libtsjoen_ffi.dylib" --language swift --out-dir "$OUT/tmp"

# Only touch what changed, so Swift does not rebuild for nothing.
put() { cmp -s "$1" "$2" || cp "$1" "$2"; }
put "$OUT/tmp/tsjoen_ffi.swift" "$OUT/Swift/tsjoen_ffi.swift"
put "$OUT/tmp/tsjoen_ffiFFI.h" "$OUT/tsjoen_ffiFFI/tsjoen_ffiFFI.h"
put "$OUT/tmp/tsjoen_ffiFFI.modulemap" "$OUT/tsjoen_ffiFFI/module.modulemap"
put crates/tsjoen-ffi/include/tsjoen.h "$OUT/TsjoenC/tsjoen.h"
printf 'module TsjoenC {\n    header "tsjoen.h"\n    export *\n}\n' > "$OUT/tmp/c.modulemap"
put "$OUT/tmp/c.modulemap" "$OUT/TsjoenC/module.modulemap"
put "$LIB/libtsjoen_ffi.a" "$OUT/libtsjoen_ffi.a"
put "$LIB/tsjoen-engine" "$OUT/tsjoen-engine"
chmod +x "$OUT/tsjoen-engine"
rm -rf "$OUT/tmp"
echo "Core ready in macos/Generated ($PROFILE)"
