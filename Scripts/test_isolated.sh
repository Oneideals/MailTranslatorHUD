#!/bin/bash
set -euo pipefail

# The existing tests use shared translation caches and UserDefaults.standard.
# Isolate their filesystem and deny external writes, preference-daemon access,
# network requests, and Apple Events before executing any tests. Build separately:
# SwiftPM's manifest sandbox cannot be nested inside the execution sandbox.
if [ "$(uname -s)" != "Darwin" ]; then
    printf 'This macOS test runner requires sandbox-exec.\n' >&2
    exit 1
fi
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
REAL_HOME="$HOME"
WORKSPACE="$(mktemp -d /tmp/mailtranslatorhud-isolated-tests.XXXXXX)"
WORKSPACE="$(cd "$WORKSPACE" && pwd -P)"
SYSTEM_TEMP="$(getconf DARWIN_USER_TEMP_DIR)"
SYSTEM_TEMP="$(cd "$SYSTEM_TEMP" && pwd -P)"
mkdir -p "$WORKSPACE/home/Library/Caches" "$WORKSPACE/home/Library/Preferences" "$WORKSPACE/tmp" "$WORKSPACE/module-cache"
SWIFT_BIN="$(xcrun --find swift)"
SWIFTC_BIN="$(xcrun --find swiftc)"
XCTEST_BIN="$(xcrun --find xctest)"
SDK_ROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
DEVELOPER_ROOT="${DEVELOPER_DIR:-$(xcode-select -p)}"
PROFILE="$WORKSPACE/tests.sb"
printf '%s\n' '(version 1)
(allow default)
(deny network*)
(deny appleevent-send)
(deny mach-lookup (global-name-regex "^com[.]apple[.]cfprefsd.*$"))
(deny file-write*)
(allow file-write*
  (subpath (param "WORKSPACE"))
  (subpath (param "SYSTEM_TEMP"))
  (literal "/dev/null"))
(deny file-read*
  (subpath (param "REAL_APP_CACHE"))
  (literal (param "REAL_APP_PREFERENCES")))' > "$PROFILE"
printf 'Isolated test workspace: %s\n' "$WORKSPACE"

run_isolated() {
    /usr/bin/sandbox-exec -f "$PROFILE" \
        -D "WORKSPACE=$WORKSPACE" -D "SYSTEM_TEMP=$SYSTEM_TEMP" \
        -D "REAL_APP_CACHE=$REAL_HOME/Library/Caches/com.vibecoding.MailTranslatorHUD" \
        -D "REAL_APP_PREFERENCES=$REAL_HOME/Library/Preferences/com.vibecoding.MailTranslatorHUD.plist" \
        /usr/bin/env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
        SDKROOT="$SDK_ROOT" DEVELOPER_DIR="$DEVELOPER_ROOT" LANG="en_US.UTF-8" \
        HOME="$WORKSPACE/home" CFFIXED_USER_HOME="$WORKSPACE/home" \
        TMPDIR="$WORKSPACE/tmp" CLANG_MODULE_CACHE_PATH="$WORKSPACE/module-cache" \
        MAILHUD_TEST_HOME="$WORKSPACE/home" \
        MAILHUD_OUTSIDE_WRITE_PROBE="$REAL_HOME/Library/Caches/mailhud-isolation-probe-$(uuidgen)" \
        "$@"
}

cd "$PROJECT_DIR"
run_isolated "$SWIFTC_BIN" -module-cache-path "$WORKSPACE/module-cache" \
    "$PROJECT_DIR/Scripts/TestIsolationProbe.swift" -o "$WORKSPACE/IsolationProbe"
run_isolated "$WORKSPACE/IsolationProbe"
if [ "${1:-}" = "--verify-isolation" ]; then
    exit 0
fi
# Compile only: the trusted Package.swift retains SwiftPM's normal manifest sandbox.
# No test code or application entry point executes in this build step.
/usr/bin/env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
    SDKROOT="$SDK_ROOT" DEVELOPER_DIR="$DEVELOPER_ROOT" LANG="en_US.UTF-8" \
    HOME="$WORKSPACE/home" CFFIXED_USER_HOME="$WORKSPACE/home" TMPDIR="$WORKSPACE/tmp" \
    CLANG_MODULE_CACHE_PATH="$WORKSPACE/module-cache" \
    "$SWIFT_BIN" build --build-tests --scratch-path "$WORKSPACE/build"
# New SwiftPM macOS toolchains may use the Xcode build engine; older ones use debug/.
shopt -s nullglob
TEST_BUNDLES=("$WORKSPACE/build"/out/Products/Debug/*.xctest "$WORKSPACE/build"/debug/*.xctest)
shopt -u nullglob
TEST_BUNDLE=""
for candidate in "${TEST_BUNDLES[@]}"; do
    canonical="$(cd "$candidate" && pwd -P)"
    if [ -n "$TEST_BUNDLE" ] && [ "$TEST_BUNDLE" != "$canonical" ]; then
        printf 'More than one distinct XCTest bundle was compiled. Workspace: %s\n' "$WORKSPACE" >&2
        exit 1
    fi
    TEST_BUNDLE="$canonical"
done
if [ -z "$TEST_BUNDLE" ]; then
    printf 'No compiled XCTest bundle found. Workspace: %s\n' "$WORKSPACE" >&2
    exit 1
fi
# Pass native XCTest selectors if desired: -XCTest ClassName/testMethod.
# Keep the workspace for inspecting logs/artifacts; never clear the user's caches.
run_isolated "$XCTEST_BIN" "$@" "$TEST_BUNDLE"
