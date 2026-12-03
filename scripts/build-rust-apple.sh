#!/usr/bin/env bash
# Generate the local Swift package before opening Seamly.xcodeproj on a clean checkout.
set -euo pipefail
cd "$(dirname "$0")/../Seamly/Rust/crates/stitch-bridge"
version=0.32.1
cli=boltffi
if [[ "$(boltffi --version 2>/dev/null || true)" != "boltffi $version" ]]; then
    tool_root="$PWD/../../target/boltffi-tools"
    cargo install --root "$tool_root" boltffi_cli --version "=$version" --locked
    cli="$tool_root/bin/boltffi"
fi
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
export IPHONEOS_DEPLOYMENT_TARGET=26.0
"$cli" pack apple --release --deny-skipped
# BoltFFI 0.32 emits Swift 5 bindings. Its SwiftPM 5.9 manifest cannot spell .iOS(.v26).
# The string form preserves our deployment floor with the generator's language mode.
sed -i '' 's/\.iOS(\.v26)/.iOS("26.0")/' dist/apple/Package.swift
