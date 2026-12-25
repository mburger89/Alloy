#!/usr/bin/env bash
# Runs the host test suites natively on the alloy-linux VM (Swift 6.4.2 from swiftly, glibc), against the static musl alloy-host.
#
# Usage: scripts/linux-test.sh [--arch aarch64|x86_64] [--filter <regex>] [--skip <pattern>]... [--time-limit <minutes>] [-j <jobs>]
#   --arch        the architecture of the alloy-host (and AlloyLinuxSmoke) the tests run (default aarch64, the VM's own). x86_64
#                 builds the x86_64 musl programs; the test runner stays native, and the programs it starts run under Rosetta
#   --filter      swift test filter (default: AlloyRemoteTests|AlloyACPTests|AlloyTerminalTests|AlloyLinuxTests)
#   --skip        a test pattern passed to `swift test --skip` (repeatable); the skip list is printed at the start and the end
#   --time-limit  minutes for the whole remote build and test run (default 30); on expiry the run is killed and the last test
#                 that started is named. This bounds the harness only, no timeout inside a test is touched.
#   -j            build jobs on the VM (default: SwiftPM's; use 2 if the 4 GB VM runs out of memory)
# Steps: cross-builds the static musl alloy-host in debug (build-linux-host.sh <arch> --debug; the shipped one is release);
# syncs the git-tracked and not-ignored files (never .env*) of this checkout and ../MetalUI to ~/alloy-linux-ci/{Alloy,MetalUI}
# on the VM, deleting files that are gone locally; builds the tests there into the persistent ~/alloy-linux-ci/build cache (so
# reruns are incremental); puts the musl alloy-host beside the test bundle, where tests that spawn the daemon look for it; runs
# `swift test`. The in-process tests run on the native glibc build, the tests that spawn alloy-host run the musl binary.
# Per-run state (temp homes, the staged binary) lives in /tmp/alloy-linux-test-<random> on the VM, and every remote process of
# the run has TMPDIR there. On any exit (failure, time limit, Ctrl-C) those processes are killed and the directory removed; the
# build cache is never touched. Exits with the remote status (124 on the time limit).
# Test output is line-buffered (`stdbuf -oL`), so a hung run shows the test it is in. A watchdog on this side prints a line naming
# any test that has run for 3 minutes, and again every 3 minutes, and the first time the state of the test runner's threads and of
# the processes of this run on the VM. It only looks: nothing is killed or skipped. (LINUX_TEST_STALL_SECONDS and
# LINUX_TEST_POLL_SECONDS change the 180 s and the 5 s poll; the script's own tests use small values.)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=linux-toolchain.env
. "$root/scripts/linux-toolchain.env"
arch=aarch64; filter="AlloyRemoteTests|AlloyACPTests|AlloyTerminalTests|AlloyLinuxTests"; jobs=""; limit=30; skips=()
need() { [ $# -ge 2 ] || { echo "linux-test: $1 needs a value" >&2; exit 2; }; }
quotable() { case "$1" in *\'*) echo "linux-test: a value may not contain a single quote: $1" >&2; exit 2 ;; esac; }
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --arch) need "$@"; case "$2" in aarch64|x86_64) arch="$2" ;; *) echo "linux-test: --arch takes aarch64 or x86_64" >&2; exit 2 ;; esac; shift 2 ;;
    --filter) need "$@"; quotable "$2"; filter="$2"; shift 2 ;;
    --skip) need "$@"; quotable "$2"; skips+=("$2"); shift 2 ;;
    --time-limit) need "$@"; case "$2" in ''|*[!0-9]*) echo "linux-test: --time-limit takes whole minutes" >&2; exit 2 ;; esac; limit="$2"; shift 2 ;;
    -j) need "$@"; case "$2" in ''|*[!0-9]*) echo "linux-test: -j takes a number" >&2; exit 2 ;; esac; jobs="$2"; shift 2 ;;
    *) echo "linux-test: unknown argument '$1'" >&2; exit 2 ;;
  esac
done
skip_text="nothing (full run)"
if [ ${#skips[@]} -gt 0 ]; then skip_text="$(printf '%s, ' "${skips[@]}")"; skip_text="${skip_text%, }"; fi
echo "linux-test: arch: $arch; filter: $filter; time limit: $limit min; skipping: $skip_text"
cd "$root"

# A Linux-mode manifest has fewer dependencies, so SwiftPM prunes Package.resolved; put the macOS one back on exit.
resolved_backup=""
if [ -f Package.resolved ]; then resolved_backup="$(mktemp)"; cp Package.resolved "$resolved_backup"; fi
restore_resolved() { if [ -n "$resolved_backup" ]; then cp "$resolved_backup" Package.resolved; rm -f "$resolved_backup"; fi; }
ci="alloy-linux-ci"   # relative to the VM user's home
remote=""; scratch="$(mktemp -d)"
status_text="not run"
cleanup() {
  local s=$?
  trap - INT TERM
  restore_resolved
  kill $(jobs -p) 2>/dev/null || true
  if [ -n "$remote" ]; then
    # Kill what this run left behind (the build, the test runner and the daemons tests start all carry the run's TMPDIR), then
    # remove the run's directory. Nothing else on the VM matches.
    ssh -o BatchMode=yes "$LINUX_VM_HOST" "for p in /proc/[0-9]*; do if { tr '\\0' '\\n' < \$p/environ; } 2>/dev/null | grep -qx 'TMPDIR=$remote/tmp'; then kill -9 \${p#/proc/} 2>/dev/null; fi; done; rm -rf $remote" || true
  fi
  rm -rf "$scratch"
  echo "linux-test: finished ($status_text, exit $s); skipped: $skip_text"
  exit $s
}
trap cleanup EXIT
trap 'status_text="interrupted"; exit 130' INT
trap 'status_text="terminated"; exit 143' TERM

# A debug build: the DEBUG-only test hooks (ALLOY_HOST_TEST_HOOKS) that parts of the suite drive exist only there.
scripts/build-linux-host.sh "$arch" --debug
musl="$root/build/linux/$arch-debug/alloy-host"
# The test-only smoke binary, linked with the same trimmed ICU data: the tests run it under several LANG values.
scripts/build-linux-host.sh "$arch" --debug --product AlloyLinuxSmoke
smoke="$root/build/linux/$arch-debug/AlloyLinuxSmoke"

# What to copy: the files git knows (tracked, or untracked and not ignored: new sources count), never secrets or build output.
file_list() {  # <git checkout> <list file>
  git -C "$1" ls-files -z --cached --others --exclude-standard \
    | { grep -zvE '(^|/)\.env|^\.superpowers/|^build/|(^|/)\.build|(^|/)\.DS_Store' || true; } \
    | while IFS= read -r -d '' f; do [ -e "$1/$f" ] && printf '%s\0' "$f"; done > "$2" || true  # not tracked-but-deleted, nor dangling links
}
# One tree to the VM: copies the listed files, then removes what is on the VM and no longer in the list.
sync_tree() {  # <local dir> <remote dir relative to home>
  local list="$scratch/list-$(basename "$2")"
  file_list "$1" "$list"
  ssh -n -o BatchMode=yes "$LINUX_VM_HOST" "mkdir -p ~/$2"
  rsync -a --from0 --files-from="$list" "$1/" "$LINUX_VM_HOST:$2/"
  tr '\0' '\n' < "$list" | sort > "$list.sorted"
  ssh -n -o BatchMode=yes "$LINUX_VM_HOST" "cd ~/$2 && find . \( -name '.build*' -o -name .swiftpm \) -prune -o \( -type f -o -type l \) -print | sed 's|^\./||'" \
    | sort | comm -13 "$list.sorted" - > "$list.stale"
  if [ -s "$list.stale" ]; then
    tr '\n' '\0' < "$list.stale" | ssh -o BatchMode=yes "$LINUX_VM_HOST" "cd ~/$2 && xargs -0 rm -f --"
  fi
}
ssh -n -o BatchMode=yes "$LINUX_VM_HOST" "mkdir -p ~/$ci/build"
sync_tree "$root" "$ci/Alloy"
sync_tree "$root/../MetalUI" "$ci/MetalUI"

remote="/tmp/alloy-linux-test-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
ssh -n -o BatchMode=yes "$LINUX_VM_HOST" "mkdir -p $remote/tmp"
rsync -a "$musl" "$LINUX_VM_HOST:$remote/alloy-host"
rsync -a "$smoke" "$LINUX_VM_HOST:$remote/AlloyLinuxSmoke"

jflag=""; [ -z "$jobs" ] || jflag="-j $jobs"
skipflags=""; for k in ${skips[@]+"${skips[@]}"}; do skipflags="$skipflags --skip \"$k\""; done
cache="\$HOME/$ci/build"
inner=". ~/.local/share/swiftly/env.sh && cd ~/$ci/Alloy && export ALLOY_LINUX_HOST=1"
inner="$inner && swiftly run swift build +$LINUX_SWIFT_VERSION --build-tests --scratch-path $cache $jflag"
inner="$inner && bin=\$(swiftly run swift build +$LINUX_SWIFT_VERSION --build-tests --scratch-path $cache --show-bin-path | tail -1)"
inner="$inner && cp $remote/alloy-host \"\$bin/alloy-host\" && cp $remote/AlloyLinuxSmoke \"\$bin/AlloyLinuxSmoke\""
inner="$inner && stdbuf -oL -eL swiftly run swift test +$LINUX_SWIFT_VERSION --skip-build --no-parallel --scratch-path $cache --filter \"$filter\"$skipflags"
# The remote shell runs everything under `timeout`, with the run's TMPDIR exported first (the cleanup finds the run by it).
remote_cmd="export TMPDIR=$remote/tmp; timeout -k 20 $((limit * 60)) bash -c '$inner'"

# In the background so that Ctrl-C (the trap above) is handled at once, not after the remote command ends.
log="$scratch/remote.log"; rcfile="$scratch/remote.rc"
{ if ssh -n -o BatchMode=yes "$LINUX_VM_HOST" "$remote_cmd"; then echo 0 > "$rcfile"; else echo $? > "$rcfile"; fi; } 2>&1 | tee "$log" &
teepid=$!
# What the VM's processes of this run are doing (a marker comment names the call): the test runner's threads by state and what
# they wait in, then every process of the run with its parent and age.
stall_state_cmd() {
  cat <<EOS
# linux-test-stall-state
for p in /proc/[0-9]*; do
  { tr '\\0' '\\n' < \$p/environ; } 2>/dev/null | grep -qx 'TMPDIR=$remote/tmp' && printf '%s ' "\${p#/proc/}"
done > $remote/pids
echo "processes of this run: \$(cat $remote/pids)"
for pid in \$(cat $remote/pids); do
  { tr '\\0' ' ' < /proc/\$pid/cmdline; } 2>/dev/null | grep -q 'test-runner' || continue
  echo "test runner \$pid: \$(ls /proc/\$pid/task | wc -l) threads (count, state, wait channel, name):"
  for t in /proc/\$pid/task/*; do echo "\$(awk '/^State:/ {print \$2}' \$t/status) \$(cat \$t/wchan 2>/dev/null) \$(cat \$t/comm)"; done | sort | uniq -c | sort -rn | head -15
done
ps -o pid,ppid,stat,etime,args -p "\$(tr ' ' ',' < $remote/pids | sed 's/,\$//')" 2>/dev/null | cut -c1-200
EOS
}
watch_stalls() {
  local stall="${LINUX_TEST_STALL_SECONDS:-180}" poll="${LINUX_TEST_POLL_SECONDS:-5}"
  local line cur="" prev="" since=$SECONDS reports=0 elapsed
  while sleep "$poll"; do
    line="$(grep -E '^[^[:alnum:]]* ?Test .* (started\.|passed after|failed after|skipped)' "$log" 2>/dev/null | tail -1 || true)"
    case "$line" in *" started."*) cur="$(printf '%s' "$line" | sed -E 's/^[^T]*Test (.*) started\.?$/\1/')" ;; *) cur="" ;; esac
    if [ "$cur" != "$prev" ]; then prev="$cur"; since=$SECONDS; reports=0; continue; fi
    [ -n "$cur" ] || continue
    elapsed=$((SECONDS - since))
    if [ "$elapsed" -ge $(( stall * (reports + 1) )) ]; then
      reports=$((reports + 1))
      echo "linux-test: still running after ${elapsed} s (~$((elapsed / 60)) min): $cur"
      if [ "$reports" -eq 1 ]; then
        ssh -n -o BatchMode=yes "$LINUX_VM_HOST" "$(stall_state_cmd)" 2>&1 | sed 's/^/linux-test:   /' || true
      fi
    fi
  done
}
watch_stalls &
wait "$teepid" || true
rc="$(cat "$rcfile" 2>/dev/null || echo 1)"
status_text="remote status $rc"
if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
  last="$(grep -E '^[^[:alnum:]]* ?Test .* started' "$log" | tail -1 || true)"
  echo "linux-test: the remote run hit the ${limit}-minute time limit and was killed; last test started: ${last:-none (it was still building)}" >&2
  status_text="time limit"
  exit 124
fi
exit "$rc"
