#!/usr/bin/env bash
# Idempotent setup of the Linux cross-build: pinned swift.org toolchain (swiftly), pinned static SDK, and the
# alloy-linux test VM check. Pins live in scripts/linux-toolchain.env.
#
# Usage: scripts/linux-setup.sh [--help]
set -euo pipefail
case "${1:-}" in
  -h|--help) sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  *) echo "linux-setup: unknown argument $1" >&2; exit 2 ;;
esac
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=linux-toolchain.env
. "$root/scripts/linux-toolchain.env"
UTMCTL="${UTMCTL:-/Applications/UTM.app/Contents/MacOS/utmctl}"

command -v swiftly >/dev/null || { echo "linux-setup: swiftly is not installed (https://www.swift.org/install/macos/)" >&2; exit 1; }
if ! swiftly list 2>/dev/null | grep -q "Swift $LINUX_SWIFT_VERSION"; then
  echo "installing Swift $LINUX_SWIFT_VERSION"
  swiftly install --use "$LINUX_SWIFT_VERSION"
fi
sdk_id="$(basename "$LINUX_SDK_URL" .tar.gz)"; sdk_id="${sdk_id%.artifactbundle}"
if swiftly run swift sdk list "+$LINUX_SWIFT_VERSION" 2>/dev/null | grep -qx "$sdk_id"; then
  echo "static SDK already installed"
else
  echo "installing static Linux SDK"
  swiftly run swift sdk install "$LINUX_SDK_URL" --checksum "$LINUX_SDK_CHECKSUM" "+$LINUX_SWIFT_VERSION"
fi
state="$("$UTMCTL" status "$LINUX_VM_NAME" 2>/dev/null || true)"
[ "$state" = "started" ] || { echo "linux-setup: VM $LINUX_VM_NAME is '$state', expected 'started' ($UTMCTL start $LINUX_VM_NAME)" >&2; exit 1; }
ssh -o BatchMode=yes "$LINUX_VM_HOST" true || { echo "linux-setup: ssh $LINUX_VM_HOST (key-only) failed" >&2; exit 1; }
echo "linux-setup: ok (Swift $LINUX_SWIFT_VERSION, static SDK, VM $LINUX_VM_NAME)"
