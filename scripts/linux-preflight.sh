#!/usr/bin/env bash
# Checks that this Mac can build the Linux server programs (alloy-host for aarch64 and x86_64) before a release starts building:
# swiftly with the pinned Swift toolchain, the pinned static Linux SDK (both named in scripts/linux-toolchain.env) and icupkg
# (Homebrew's icu4c, needed for the trimmed ICU data). Builds nothing.
#
# Usage: scripts/linux-preflight.sh
# Exit 0 when everything is there. Otherwise one line on stderr names everything that is missing, each with the command that
# installs it, and the exit status is 1.
set -euo pipefail
case "${1:-}" in
  -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  *) echo "linux-preflight: unknown argument $1" >&2; exit 2 ;;
esac
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=linux-toolchain.env
. "$root/scripts/linux-toolchain.env"

find_icupkg() {  # the same search as linux-icu-data.sh: PATH, then a Homebrew icu4c keg
  if command -v icupkg >/dev/null 2>&1; then return 0; fi
  local prefix keg
  prefix="$(brew --prefix 2>/dev/null || true)"
  if [ -n "$prefix" ]; then
    for keg in "$prefix"/opt/icu4c*/sbin/icupkg "$prefix"/opt/icu4c*/bin/icupkg; do
      [ -x "$keg" ] && return 0
    done
  fi
  return 1
}

missing=()
if ! command -v swiftly >/dev/null 2>&1; then
  missing+=("swiftly (installer: https://www.swift.org/install/macos/, then run scripts/linux-setup.sh)")
else
  if ! swiftly list 2>/dev/null | grep -q "Swift $LINUX_SWIFT_VERSION"; then
    missing+=("the Swift $LINUX_SWIFT_VERSION toolchain (run scripts/linux-setup.sh)")
  fi
  sdk_id="$(basename "$LINUX_SDK_URL" .tar.gz)"; sdk_id="${sdk_id%.artifactbundle}"
  if ! swiftly run swift sdk list "+$LINUX_SWIFT_VERSION" 2>/dev/null | grep -qx "$sdk_id"; then
    missing+=("the static Linux SDK $sdk_id (run scripts/linux-setup.sh)")
  fi
fi
find_icupkg || missing+=("icupkg (run: brew install icu4c)")

if [ ${#missing[@]} -gt 0 ]; then
  line="error: cannot build the Linux server programs, missing: ${missing[0]}"
  for ((i = 1; i < ${#missing[@]}; i++)); do line="$line; ${missing[$i]}"; done
  echo "$line" >&2
  exit 1
fi
