#!/usr/bin/env bash
# Makes the trimmed ICU data object that the Linux alloy-host links in place of the Swift static SDK's 34 MB one.
#
# Usage: scripts/linux-icu-data.sh <arch>      (aarch64 or x86_64)
# Prints the path of the object (.build-linux/icu/<arch>/<key>/icudt76_dat.o) on its last line; progress goes to stderr.
# How: takes `icu_packaged_data.cpp.o` out of the SDK's lib_FoundationICU.a (read only), cuts the data array out of its .rodata,
# removes every item that scripts/linux-icu-keep.txt does not match with `icupkg`, checks the result (table of contents prefix,
# required items), and wraps it with `.incbin` in an object that defines `icudt76_dat`. The linker then does not extract the SDK's
# own member. The result is cached under .build-linux/icu by the SDK archive, the keep list and this script.
# Needs `icupkg` (a build-time tool of ICU, not shipped): in PATH, or in a Homebrew icu4c keg (`brew install icu4c`).
# Env: LINUX_SDK_DIR overrides the SDK folder (default ~/Library/org.swift.swiftpm/swift-sdks).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=linux-toolchain.env
. "$root/scripts/linux-toolchain.env"
fail() { echo "linux-icu-data: $*" >&2; exit 1; }
case "${1:-}" in -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; aarch64|x86_64) arch="$1" ;; *) fail "unsupported arch '${1:-}' (use aarch64 or x86_64)" ;; esac

find_icupkg() {
  if command -v icupkg >/dev/null 2>&1; then command -v icupkg; return; fi
  local prefix keg
  prefix="$(brew --prefix 2>/dev/null || true)"
  if [ -n "$prefix" ]; then
    for keg in "$prefix"/opt/icu4c*/sbin/icupkg "$prefix"/opt/icu4c*/bin/icupkg; do
      [ -x "$keg" ] && { echo "$keg"; return; }
    done
  fi
  return 1
}
icupkg="$(find_icupkg)" || fail "icupkg not found: install ICU's build tools with 'brew install icu4c' (or put icupkg in PATH)"

toolchain="$(swiftly use --print-location 2>/dev/null || true)"
tool() {  # the toolchain's own tool when it has it, else one from PATH
  if [ -n "$toolchain" ] && [ -x "$toolchain/usr/bin/$1" ]; then echo "$toolchain/usr/bin/$1"; else command -v "$1" || fail "$1 not found (the swift.org toolchain has it)"; fi
}
sdkdir="${LINUX_SDK_DIR:-$HOME/Library/org.swift.swiftpm/swift-sdks}"
# The bundle of the pinned toolchain version (LINUX_SWIFT_VERSION), not whichever sorts first.
archive="$(find "$sdkdir" -path "*/swift-$LINUX_SWIFT_VERSION-RELEASE_static-linux-*.artifactbundle/*" -path "*/$arch/*" -name lib_FoundationICU.a -type f 2>/dev/null | sort | tail -1)"
[ -n "$archive" ] || fail "lib_FoundationICU.a for $arch not found in the swift-$LINUX_SWIFT_VERSION-RELEASE static Linux SDK bundle under $sdkdir (run scripts/linux-setup.sh)"
keep="$root/scripts/linux-icu-keep.txt"
[ -f "$keep" ] || fail "$keep is missing"

key="$( { shasum -a 256 "$archive" "$keep" "$0" | cut -d' ' -f1; } | shasum -a 256 | cut -c1-12)"
out="$root/.build-linux/icu/$arch/$key"
if [ -f "$out/icudt76_dat.o" ]; then echo "$out/icudt76_dat.o"; exit 0; fi

work="$(mktemp -d)"; stage=""; trap 'rm -rf "$work" ${stage:+"$stage"}' EXIT
(cd "$work" && "$(tool llvm-ar)" x "$archive" icu_packaged_data.cpp.o) || fail "cannot read icu_packaged_data.cpp.o from $archive"
symbol="$("$(tool llvm-nm)" "$work/icu_packaged_data.cpp.o" | awk '$2 ~ /^[RrDd]$/ && $3 ~ /^icudt[0-9]+_dat$/ {print $3}')"
[ -n "$symbol" ] || fail "no icudtNN_dat symbol in the SDK's ICU data object"
[ "$symbol" = icudt76_dat ] || fail "the SDK's ICU data is $symbol, not icudt76_dat: update scripts/linux-icu-data.sh and its keep list"
pkg="${symbol%_dat}l"   # icudt76l: the package name and the table of contents prefix
mkdir -p "$work/in" "$work/out"
"$(tool llvm-objcopy)" -O binary --only-section=.rodata "$work/icu_packaged_data.cpp.o" "$work/in/$pkg.dat"

"$icupkg" -l "$work/in/$pkg.dat" > "$work/items.txt" || fail "icupkg cannot read the SDK's ICU data"
patterns=()
while IFS= read -r line; do
  case "$line" in ''|'#'*) ;; *) patterns+=("$line") ;; esac
done < "$keep"
: > "$work/remove.txt"
while IFS= read -r item; do
  keepit=0
  for p in "${patterns[@]}"; do
    # shellcheck disable=SC2053
    if [[ "$item" == $p ]]; then keepit=1; break; fi
  done
  [ "$keepit" = 1 ] || printf '%s\n' "$item" >> "$work/remove.txt"
done < "$work/items.txt"
total="$(wc -l < "$work/items.txt" | tr -d ' ')"; removed="$(wc -l < "$work/remove.txt" | tr -d ' ')"
[ "$removed" -gt 0 ] && [ "$removed" -lt "$total" ] || fail "the keep list removes $removed of $total items"

# --auto_toc_prefix: without it icupkg names the table of contents after the output file and ICU finds nothing.
"$icupkg" --auto_toc_prefix -r "$work/remove.txt" "$work/in/$pkg.dat" "$work/out/$pkg.dat" >&2 || fail "icupkg failed to repackage the data"

# The trimmed set must load: its table of contents carries the package prefix, and the items ICU always needs are in it.
grep -aqF "$pkg/root.res" "$work/out/$pkg.dat" || fail "the repackaged data has no '$pkg/' table of contents prefix (ICU would find nothing)"
"$icupkg" -l "$work/out/$pkg.dat" > "$work/kept.txt" || fail "icupkg cannot list the repackaged data"
for need in root.res en.res res_index.res zoneinfo64.res coll/root.res coll/ucadata.icu; do
  grep -qxF "$need" "$work/kept.txt" || fail "the trimmed ICU data lacks $need"
done
bytes="$(wc -c < "$work/out/$pkg.dat" | tr -d ' ')"
echo "linux-icu-data: $arch: kept $((total - removed)) of $total ICU items, $bytes bytes" >&2

# Build in a folder beside the cache entry and rename it into place at the end: an interrupted run leaves no entry that counts as
# finished, and a run that loses the race to the same key keeps the winner's folder.
mkdir -p "$root/.build-linux/icu/$arch"
stage="$out.tmp.$$"; rm -rf "$stage"; mkdir -p "$stage"
cp "$work/out/$pkg.dat" "$stage/$pkg.dat"
# 16-byte aligned, read only, one global symbol: what the SDK's own object defines. (The object does not record the path.)
cat > "$stage/icudt76_dat.s" <<ASM
	.section .rodata,"a"
	.balign 16
	.globl icudt76_dat
	.type icudt76_dat,STT_OBJECT
icudt76_dat:
	.incbin "$stage/$pkg.dat"
	.size icudt76_dat, . - icudt76_dat
ASM
"$(tool clang)" -target "$arch-swift-linux-musl" -c "$stage/icudt76_dat.s" -o "$stage/icudt76_dat.o" || fail "cannot assemble the ICU data object"
if mv "$stage" "$out" 2>/dev/null; then :; elif [ -f "$out/icudt76_dat.o" ]; then rm -rf "$stage"; else fail "cannot move the ICU data into $out"; fi
stage=""
# Data of older keys (finished entries are 12 hex digits; other runs' staging folders have a suffix and are left alone).
find "$root/.build-linux/icu/$arch" -mindepth 1 -maxdepth 1 -type d -name '[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]' ! -name "$key" -exec rm -rf {} + 2>/dev/null || true
echo "$out/icudt76_dat.o"
