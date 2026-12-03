#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sozvon-diagnostics-test.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc "$ROOT_DIR/Sources/CallListenerApp/Diagnostics.swift" \
  "$ROOT_DIR/Sources/CallListenerApp/AudioSessionRecorder.swift" \
  "$ROOT_DIR/Sources/CallListenerApp/SystemAudioRecovery.swift" \
  "$ROOT_DIR/Tests/DiagnosticsSmoke.swift" -o "$TEST_DIR/check"
SOZVON_DIAGNOSTICS_DIR="$TEST_DIR/logs" "$TEST_DIR/check"
