#!/usr/bin/env bash
# Cross-builds a product for Linux (static musl) and copies the stripped binary to build/linux/<arch>/<name>.
#
# Usage: scripts/build-linux-host.sh <arch...> [--product <name>] [--debug]
#   arch      aarch64 or x86_64 (one or both)
#   --product defaults to alloy-host
#   --debug   debug configuration (has the DEBUG-only test hooks) compiled with -O, copied to build/linux/<arch>-debug/<name>; for the
#             VM test run. Optimised because the host hashes its own binary at every start, and an unoptimised build needs 1.5 s for it.
#             Under -O plain assert() and assertionFailure() are not evaluated, so this build does not exercise them
# The ICU data is trimmed (scripts/linux-icu-data.sh, keep list scripts/linux-icu-keep.txt) and linked in place of the SDK's 34 MB one,
# in debug and release alike. Release also builds with -Osize and links with --icf=safe. A release alloy-host over
# LINUX_HOST_SIZE_CEILING (linux-toolchain.env) fails the build; debug builds and other products are exempt.
# Prints one line per arch: <arch> <bytes> <sha256>.
# Env: LLVM_STRIP overrides the strip tool (default: the SDK's llvm-strip, else the toolchain's llvm-strip or llvm-objcopy).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=linux-toolchain.env
. "$root/scripts/linux-toolchain.env"
archs=(); product=alloy-host; config=release; outsuffix=""; extra=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --debug) config=debug; outsuffix="-debug"; extra=(-Xswiftc -O); shift ;;
    --product) [ $# -ge 2 ] || { echo "build-linux-host: --product needs a name" >&2; exit 2; }; product="$2"; shift 2 ;;
    aarch64|x86_64) archs+=("$1"); shift ;;
    *) echo "build-linux-host: unsupported arch or argument '$1' (use aarch64 or x86_64)" >&2; exit 2 ;;
  esac
done
[ ${#archs[@]} -gt 0 ] || { echo "build-linux-host: no arch given (aarch64 or x86_64)" >&2; exit 2; }
cd "$root"

# A Linux-mode manifest has fewer dependencies, so SwiftPM prunes Package.resolved; put the macOS one back on exit.
resolved_backup=""
if [ -f Package.resolved ]; then resolved_backup="$(mktemp)"; cp Package.resolved "$resolved_backup"; fi
restore_resolved() { if [ -n "$resolved_backup" ]; then cp "$resolved_backup" Package.resolved; rm -f "$resolved_backup"; fi; }
tmpbin=""
cleanup() { restore_resolved; if [ -n "$tmpbin" ]; then rm -f "$tmpbin"; fi; }
trap cleanup EXIT
case "$LINUX_HOST_SIZE_CEILING" in ''|*[!0-9]*) echo "build-linux-host: LINUX_HOST_SIZE_CEILING must be a number of bytes, got '$LINUX_HOST_SIZE_CEILING'" >&2; exit 2 ;; esac

find_strip() {
  if [ -n "${LLVM_STRIP:-}" ]; then echo "$LLVM_STRIP"; return; fi
  local sdkdir="$HOME/Library/org.swift.swiftpm/swift-sdks" c
  c="$(find "$sdkdir" -name llvm-strip -type f 2>/dev/null | head -1 || true)"
  if [ -z "$c" ]; then
    local tc; tc="$(swiftly use --print-location 2>/dev/null || true)"
    for n in llvm-strip llvm-objcopy; do [ -x "$tc/usr/bin/$n" ] && { c="$tc/usr/bin/$n"; break; }; done
  fi
  echo "$c"
}

if [ "$config" = release ]; then extra=(-Xswiftc -Osize -Xlinker --icf=safe); fi

export ALLOY_LINUX_HOST=1
for arch in "${archs[@]}"; do
  # Fails the build (never falls back to the full or an empty data set) when icupkg is missing or the trimmed data would not load.
  ALLOY_ICU_OBJECT="$("$root/scripts/linux-icu-data.sh" "$arch" | tail -1)"; export ALLOY_ICU_OBJECT
  [ -f "$ALLOY_ICU_OBJECT" ] || { echo "build-linux-host: no ICU data object for $arch" >&2; exit 1; }
  args=(build "+$LINUX_SWIFT_VERSION" -c $config ${extra[@]+"${extra[@]}"} --swift-sdk "$arch-swift-linux-musl" --scratch-path .build-linux --product "$product")
  swiftly run swift "${args[@]}"
  bin="$(swiftly run swift "${args[@]}" --show-bin-path | tail -1)/$product"
  [ -f "$bin" ] || { echo "build-linux-host: $bin was not produced" >&2; exit 1; }
  out="build/linux/$arch$outsuffix"; mkdir -p "$out"
  # Copy, strip and check in a temporary file beside the target; only a binary that passes replaces the one there (a failure,
  # the ceiling included, leaves an earlier good binary alone and nothing else behind).
  tmpbin="$out/.$product.tmp.$$"
  cp "$bin" "$tmpbin"
  strip="$(find_strip)"
  if [ -n "$strip" ]; then "$strip" --strip-all "$tmpbin"; else echo "build-linux-host: no llvm-strip found, binary left unstripped" >&2; fi
  size="$(wc -c < "$tmpbin" | tr -d ' ')"
  if [ "$product" = alloy-host ] && [ "$config" = release ] && [ "$size" -gt "$LINUX_HOST_SIZE_CEILING" ]; then
    echo "build-linux-host: $product for $arch is $size bytes, over the ceiling of $LINUX_HOST_SIZE_CEILING (LINUX_HOST_SIZE_CEILING in scripts/linux-toolchain.env)" >&2
    exit 1
  fi
  mv -f "$tmpbin" "$out/$product"; tmpbin=""
  printf '%s %s %s\n' "$arch" "$size" "$(shasum -a 256 "$out/$product" | cut -d' ' -f1)"
done
