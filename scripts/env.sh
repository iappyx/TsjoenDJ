# Sourced by the other scripts. Keeps crates and cargo tools inside the project (.tools/).
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT
export CARGO_HOME="$ROOT/.tools/cargo"
export PATH="$CARGO_HOME/bin:$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=27.0
