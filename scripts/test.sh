#!/bin/bash
# Runs all tests. With only the Command Line Tools installed, repeated "swift test" runs lose track of
# the compiler plugin behind @Test, so this passes its location explicitly. The separate build folder
# keeps that extra flag from forcing a full rebuild of the app.
set -euo pipefail
cd "$(dirname "$0")/.."
plugins="$(dirname "$(xcrun --find swift)")/../lib/swift/host/plugins/testing"
swift test --scratch-path .build/tests -Xswiftc -plugin-path -Xswiftc "$plugins" "$@"
