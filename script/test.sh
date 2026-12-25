#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# The test runner starts without a locale. Keep Unicode filenames intact in du output.
export TEST_RUNNER_LC_CTYPE=UTF-8
# Xcode strips the prefix when passing these options to the test process.
for name in TOKENTICK_TEST_NODE TOKENTICK_TEST_SSH_CONFIG TOKENTICK_BENCHMARK; do
  if [ -n "${!name:-}" ]; then
    export "TEST_RUNNER_$name=${!name}"
  fi
done

args=(-workspace .swiftpm/xcode/package.xcworkspace -scheme TokenTick-Package
  -destination 'platform=macOS' -parallel-testing-enabled NO)
for selection in "$@"; do
  args+=("-only-testing:$selection")
done
exec xcodebuild "${args[@]}" test
