#!/bin/bash
# Format, lints and the license check of the Rust core. Needs cargo-deny for the license check.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$ROOT/core"
cargo fmt --all --check
cargo clippy --workspace -- -D warnings
if command -v cargo-deny >/dev/null; then cargo deny check; else echo "note: cargo-deny is missing, licenses were not checked"; fi
