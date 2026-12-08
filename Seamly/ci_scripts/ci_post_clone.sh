#!/bin/bash
# Xcode Cloud runs this after cloning and before resolving packages. The app links the local
# Swift package Seamly/Rust/crates/stitch-bridge/dist/apple, which is generated rather than
# committed, so a fresh clone cannot resolve dependencies until it exists. The build image ships
# no Rust toolchain: install a minimal one, then generate the package the same way a developer
# does on a clean checkout.
set -euo pipefail

if ! command -v rustup >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path
fi
# shellcheck source=/dev/null
source "${CARGO_HOME:-$HOME/.cargo}/env"

"${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/../.." && pwd)}/scripts/build-rust-apple.sh"
