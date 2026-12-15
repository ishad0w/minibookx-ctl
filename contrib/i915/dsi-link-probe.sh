#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# dsi-link-probe.sh: time i915's DSI LINK_READY wait on a running stock kernel, without rebuilding
# anything. Read-only toward the hardware: it attaches kprobes and reads trace data. `cycles` and
# `suspends` only ask the desktop/system for ordinary screen-off and suspend operations.
#
# The gen11+ DSI enable sequence (gen11_dsi_pre_enable) polls DSI_TRANS_FUNC_CONF for LINK_READY
# (bit 20) through intel_de_wait_us() with a 2500 us deadline, and only logs "DSI link not ready"
# when it gives up. This records every poll read (time and value) and the wait's result. The
# interval (last read with the bit clear, first read with it set] contains the moment the link
# actually became ready.
#
# Needs: root through sudo (tracefs), CONFIG_KPROBE_EVENTS, no active kernel lockdown, gawk,
# objdump, zstd, xz or gzip for compressed modules; GNOME/Mutter on Wayland for `cycles`; rtcwake
# for `suspends`. x86-64 only: probe arguments are register names. Linux 7.1+ (out-of-line
# intel_de_wait_us), built so that the wait is a direct intel_de_wait_us call in
# gen11_dsi_pre_enable, as with Clang ThinLTO; on other builds `setup` stops. Run it as the desktop
# user: it calls sudo itself, and `cycles` needs the user's session bus.
#
# Usage: dsi-link-probe.sh setup | cycles N [off_s] [on_s] | suspends N [wake_s] | report [TRACE]
#        | save DIR | clear | teardown | sites
set -euo pipefail

T=/sys/kernel/tracing
I=$T/instances/dsiprobe
LOCKDOWN=/sys/kernel/security/lockdown
if [ "$(id -u)" -eq 0 ]; then SUDO=(); else SUDO=(sudo); fi

warn() { echo "dsi-link-probe: $*" >&2; }

die() {
  warn "$@"
  exit 1
}

command -v gawk > /dev/null || die "gawk is required"

# Probe sites are build-specific, so they are derived from the installed module every time:
#   ready OFFSET REG   return site of a LINK_READY wait in gen11_dsi_pre_enable (REG = DSI_TRANS_FUNC_CONF)
#   poll OFFSET FETCH  instruction after the register read in intel_de_wait_us; FETCH holds the register
# Nothing is printed for a site that cannot be validated, and setup then stops.
sites() {
  local ko tmp
  ko=$(modinfo -n i915) || die "no i915 module"
  [ "$ko" != "(builtin)" ] || die "i915 is built into this kernel; probe offsets cannot be derived from a module"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"; trap - RETURN' RETURN
  case $ko in
    *.zst) zstd -dqc "$ko" > "$tmp/i915.ko" ;;
    *.xz) xz -dc "$ko" > "$tmp/i915.ko" ;;
    *.gz) gzip -dc "$ko" > "$tmp/i915.ko" ;;
    *) cp "$ko" "$tmp/i915.ko" ;;
  esac
  # A ready site is the return from a direct intel_de_wait_us call whose arguments, loaded since
  # the previous call, are DSI_TRANS_FUNC_CONF of DSI transcoder 0 or 1 (%esi), the LINK_READY mask
  # (%edx) and the 2500 us deadline (%r8d). Any other call or write to those registers resets them.
  objdump -d --no-show-raw-insn -r "$tmp/i915.ko" --disassemble=gen11_dsi_pre_enable | gawk '
    /<gen11_dsi_pre_enable>:$/ { start = strtonum("0x" $1); next }
    /^ +[0-9a-f]+:/ {
      if (want) printf "ready 0x%x %s\n", strtonum("0x" substr($1, 1, length($1) - 1)) - start, reg
      if (call) { reg = ""; mask = tmo = 0 }
      want = call = 0
      if (/,%[er]?si$/) { reg = ""; if (match($0, /mov +\$0x6b[08]30,%esi$/)) reg = substr($0, RSTART + RLENGTH - 12, 7) }
      if (/,%[er]?dx$/) mask = ($0 ~ /mov +\$0x100000,%edx$/)
      if (/,%r8[dwb]?$/) tmo = ($0 ~ /mov +\$0x9c4,%r8d$/)
      call = $2 == "call" || ($2 == "cs" && $3 == "call")
      next
    }
    /R_X86_64_PLT32[ \t]+intel_de_wait_us-0x4$/ { want = call && reg != "" && mask && tmo }'
  # The poll site follows the first indirect call, the MMIO read. It is used only if %esi was last
  # loaded from the register that saved the incoming reg argument, and that register is
  # callee-saved, so it still holds reg after the call.
  objdump -d --no-show-raw-insn -r "$tmp/i915.ko" --disassemble=intel_de_wait_us | gawk '
    function base(r) { sub(/^%/, "", r); if (r ~ /^[er]b[xp]$/) return substr(r, 2); sub(/d$/, "", r); return r }
    function read_call() { if (save == "" || esi != save) exit; want = 1 }
    /<intel_de_wait_us>:$/ { start = strtonum("0x" $1); next }
    /^ +[0-9a-f]+:/ {
      if (want) {
        printf "poll 0x%x %%%s\n", strtonum("0x" substr($1, 1, length($1) - 1)) - start, save
        exit
      }
      if (call) esi = "" # clobbered by the previous call
      if (save == "" && /mov +%[er]si,%(ebx|ebp|r1[2-5]d|rbx|rbp|r1[2-5])$/) save = base(substr($3, index($3, ",") + 1))
      else if (/,%[er]?si$/) esi = ($0 ~ /mov +%[a-z0-9]+,%[er]si$/) ? base(substr($3, 1, index($3, ",") - 1)) : ""
      call = $2 == "call" || ($2 == "cs" && $3 == "call")
      if (call && $0 ~ /call +\*/) read_call()
      next
    }
    /R_X86_64_PLT32[ \t]+__x86_indirect_thunk/ { if (call) read_call() }'
}

setup() {
  local s ev i=0 kind off arg regs="" lock
  "${SUDO[@]}" test -e "$T/kprobe_events" \
    || die "$T/kprobe_events is missing: tracefs is not mounted there, or the kernel lacks CONFIG_KPROBE_EVENTS"
  # Without the lockdown LSM the file is absent and nothing is locked down.
  if "${SUDO[@]}" test -e "$LOCKDOWN"; then
    lock=$("${SUDO[@]}" cat "$LOCKDOWN") || die "cannot read $LOCKDOWN"
    [[ $lock == "[none]"* ]] || die "kernel lockdown is active ($lock); kprobes are unavailable"
  fi
  s=$(sites)
  if ! grep -q '^ready ' <<< "$s" || ! grep -q '^poll ' <<< "$s"; then
    die "could not find the 2500 us LINK_READY wait (different driver build or changed deadline?): ${s:-no sites}"
  fi
  echo "$s"
  teardown quiet || die "could not remove an earlier probe session"
  ev='p:dsiprobe/dsi_pre_enable i915:gen11_dsi_pre_enable
p:dsiprobe/dsi_enable i915:gen11_dsi_enable
p:dsiprobe/dsi_disable i915:gen11_dsi_disable
p:dsiprobe/wait i915:intel_de_wait_us reg=%si:x32 mask=%dx:x32 timeout=%r8:u32'
  while read -r kind off arg; do
    case $kind in
      ready)
        ev+=$'\n'"p:dsiprobe/ready$i i915:gen11_dsi_pre_enable+$off ret=%ax:s32"
        regs+="${regs:+ || }reg == $arg"
        i=$((i + 1))
        ;;
      poll) ev+=$'\n'"p:dsiprobe/poll i915:intel_de_wait_us+$off reg=$arg:x32 val=%ax:x32" ;;
    esac
  done <<< "$s"
  if ! printf '%s\n' "$ev" | "${SUDO[@]}" tee -a "$T/kprobe_events" > /dev/null; then
    teardown quiet || true
    die "kprobe registration failed"
  fi
  # shellcheck disable=SC2016 # expanded by the inner shell, from its positional arguments
  if ! "${SUDO[@]}" sh -eu -c '
    mkdir "$1"
    echo mono > "$1/trace_clock"
    echo 4096 > "$1/buffer_size_kb"
    printf "%s\n" "mask == 0x100000 && timeout == 2500 && ($2)" > "$1/events/dsiprobe/wait/filter"
    printf "%s\n" "$2" > "$1/events/dsiprobe/poll/filter"
    echo 1 > "$1/events/dsiprobe/enable"
    : > "$1/trace"
    echo 1 > "$1/tracing_on"' _ "$I" "$regs"; then
    teardown quiet || true
    die "could not configure the trace instance $I"
  fi
  echo "probes armed in $I"
}

# Returns non-zero without exiting, so setup can clean up after a partial registration.
teardown() {
  local events name
  # shellcheck disable=SC2016 # expanded by the inner shell, from its positional argument
  if "${SUDO[@]}" test -d "$I" && ! "${SUDO[@]}" sh -eu -c '
    echo 0 > "$1/tracing_on"
    if [ -e "$1/events/dsiprobe/enable" ]; then echo 0 > "$1/events/dsiprobe/enable"; fi
    rmdir "$1"' _ "$I"; then
    warn "could not remove $I (is its trace open elsewhere?)"
    return 1
  fi
  if ! events=$("${SUDO[@]}" cat "$T/kprobe_events"); then
    warn "could not read $T/kprobe_events"
    return 1
  fi
  # Names are collected first, so the file is not read and written in one pipeline.
  while read -r name; do
    if ! printf -- '-:%s\n' "$name" | "${SUDO[@]}" tee -a "$T/kprobe_events" > /dev/null; then
      warn "could not remove probe $name"
      return 1
    fi
  done < <(sed -nE 's|^p:(dsiprobe/[^ ]+) .*|\1|p' <<< "$events")
  [ "${1:-}" = quiet ] || echo "probes removed"
}

# One line per panel enable; times are from entry to the wait. Task names may contain spaces,
# so the timestamp is located by pattern rather than by field number. Poll and ready events count
# only inside a wait, so a truncated trace cannot pair them with a stale start time.
parse() {
  gawk '
    function ts() { match($0, / [0-9]+\.[0-9]+: /); return substr($0, RSTART + 1, RLENGTH - 3) + 0 }
    BEGIN { blo = bhi = -1 }
    / wait: / { inw = 1; ws = ts(); match($0, /reg=0x[0-9a-f]+/); r = substr($0, RSTART + 4, RLENGTH - 4); lo = hi = -1; reads = 0; next }
    / poll: / {
      if (!inw) next
      match($0, /val=0x[0-9a-f]+/); v = strtonum(substr($0, RSTART + 4, RLENGTH - 4)); dt = (ts() - ws) * 1e6; reads++
      if (and(v, 0x100000)) { if (hi < 0) hi = dt } else if (hi < 0) lo = dt
      next
    }
    / ready[0-9]+: / {
      if (!inw) next
      inw = 0
      t = ts(); match($0, /ret=-?[0-9]+/); ret = substr($0, RSTART + 4, RLENGTH - 4) + 0
      n++
      printf "enable %2d  t=%.3f  reg %s  wait %6.0f us, %d reads  ", n, t, r, (t - ws) * 1e6, reads
      if (ret == 0) {
        ok++
        if (hi < 0)      printf "ok     no read with the bit set was recorded\n"
        else if (lo < 0) printf "ok     ready by the first read at %6.0f us\n", hi
        else             printf "ok     ready in (%6.0f, %6.0f] us\n", lo, hi
        if (hi >= 0 && (bhi < 0 || hi < bhi)) bhi = hi
      } else if (lo < 0) printf "TIMEOUT  no read with the bit clear was recorded\n"
      else               printf "TIMEOUT  not ready at %6.0f us\n", lo
      if (ret != 0) to++
      if (lo > blo) blo = lo
    }
    END {
      if (n == 0) { print "no panel enables recorded"; exit }
      printf "summary: %d enables, %d ok, %d timed out", n, ok, to
      if (bhi >= 0 && blo < 0) printf "; all enables bound the ready time to at most %.0f us if it is constant", bhi
      else if (bhi >= 0 && blo < bhi) printf "; all enables bound the ready time to (%.0f, %.0f] us if it is constant", blo, bhi
      else if (bhi >= 0) printf "; no constant ready time fits all enables (bit clear at %.0f us in one, set at %.0f us in another): trace each configuration and path separately", blo, bhi
      else if (blo >= 0) printf "; the ready time is after %.0f us if it is constant", blo
      printf "\n"
    }'
}

# Reads the live trace, or a saved trace.txt given as the argument.
report() {
  if [ $# -gt 0 ]; then
    [ -r "$1" ] || die "cannot read $1"
    parse < "$1"
  else
    "${SUDO[@]}" test -d "$I" || die "run setup first"
    "${SUDO[@]}" cat "$I/trace" | parse
  fi
}

# Facts that make a result comparable between units. No serials or machine identifiers.
info() {
  local p
  echo "kernel: $(uname -r)"
  echo "i915: $(modinfo -n i915)"
  p=$("${SUDO[@]}" cat /sys/module/i915/parameters/vbt_firmware 2> /dev/null || true)
  echo "vbt_firmware: ${p:-(stock VBT)}"
  # shellcheck disable=SC2016 # expanded by the inner shell
  p=$("${SUDO[@]}" sh -c 'for f in /sys/kernel/debug/dri/*/i915_vbt; do
      if [ "$(head -c 1 "$f" 2> /dev/null | wc -c)" -eq 1 ]; then sha256sum < "$f"; exit; fi
    done' 2> /dev/null | cut -d ' ' -f 1 || true)
  echo "vbt sha256: ${p:-(unreadable)}"
  # The first mode listed for the DSI connector is the panel's fixed mode, in the kernel's
  # DRM_MODE_FMT: "name": refresh clock_kHz ...
  p=$("${SUDO[@]}" sh -c 'cat /sys/kernel/debug/dri/*/i915_display_info' 2> /dev/null | gawk '
    /^\[CONNECTOR:[0-9]+:DSI-/ { dsi = 1; next }
    /^\[/ { dsi = 0 }
    dsi && match($0, /"[^"]*": [0-9]+ [0-9]+ /) {
      split(substr($0, RSTART, RLENGTH), a, " "); gsub(/"/, "", a[1])
      printf "%s %s Hz, pixel clock %s kHz\n", a[1], a[2], a[3]; exit
    }' || true)
  echo "panel mode: ${p:-(unreadable)}"
  echo "product: $(cat /sys/class/dmi/id/product_name 2> /dev/null) / BIOS $(cat /sys/class/dmi/id/bios_version 2> /dev/null)"
  echo "sleep: $(cat /sys/power/mem_sleep 2> /dev/null)"
}

dpms() { # 0 = on, 3 = off
  gdbus call --session --dest org.gnome.Mutter.DisplayConfig --object-path /org/gnome/Mutter/DisplayConfig \
    --method org.freedesktop.DBus.Properties.Set org.gnome.Mutter.DisplayConfig PowerSaveMode "<int32 $1>" > /dev/null
}

count() { report | grep -c '^enable' || true; }

whole() { [[ $1 =~ ^[0-9]+$ ]] || die "$2 must be a whole number of ${3:-}, not '$1'"; }

# Screen off/on N times through Mutter (the same full panel disable/enable as idle blanking).
cycles() {
  local n=${1:-10} off=${2:-2} on=${3:-4} rest i before last
  [ "$(id -u)" -ne 0 ] || die "run cycles as the desktop user, not root: it needs the session bus and calls sudo itself"
  whole "$n" N cycles
  [[ $off =~ ^[0-9]+([.][0-9]+)?$ ]] || die "off_s must be a number of seconds, not '$off'"
  [[ $on =~ ^[0-9]+([.][0-9]+)?$ ]] || die "on_s must be a number of seconds, not '$on'"
  rest=$(gawk -v s="$on" 'BEGIN { print (s > 1 ? s - 1 : 0) }') # 1 s of on_s is spent before reading
  "${SUDO[@]}" test -d "$I" || die "run setup first"
  trap 'dpms 0' EXIT INT TERM
  for i in $(seq 1 "$n"); do
    before=$(count)
    dpms 3
    sleep "$off"
    dpms 0
    sleep 1 # let the enable finish before reading the trace
    if [ "$(count)" -gt "$before" ]; then last=$(report | grep '^enable' | tail -1); else last="no panel enable recorded"; fi
    echo "cycle $i: $last"
    notify-send -a dsi-link-probe -t 4000 "DSI cycle $i/$n" "$last" 2> /dev/null || true
    case $last in *TIMEOUT*) sleep 6 ;; esac # leave a timed-out enable on screen long enough to look at
    sleep "$rest"
  done
  trap - EXIT INT TERM
}

# Suspend and wake by RTC alarm N times. Resume runs a full DSI enable too.
suspends() {
  local n=${1:-5} wake=${2:-25} i before ok bad last S=/sys/power/suspend_stats
  whole "$n" N suspends
  whole "$wake" wake_s seconds
  "${SUDO[@]}" test -d "$I" || die "run setup first"
  for i in $(seq 1 "$n"); do
    before=$(count)
    ok=$(cat "$S/success")
    bad=$(cat "$S/fail")
    "${SUDO[@]}" rtcwake -m no -s "$wake" > /dev/null || die "could not set the RTC alarm"
    systemctl suspend || die "suspend request failed"
    for _ in $(seq 1 180); do # sleep does not count suspended time; this only expires if suspend never happens
      if [ "$(cat "$S/success")" -gt "$ok" ] || [ "$(cat "$S/fail")" -gt "$bad" ]; then break; fi
      sleep 1
    done
    if [ "$(cat "$S/fail")" -gt "$bad" ]; then
      echo "wake $i: SUSPEND FAILED"
      continue
    fi
    if [ "$(cat "$S/success")" -le "$ok" ]; then
      "${SUDO[@]}" rtcwake -m disable > /dev/null || true
      die "wake $i: the system did not suspend within 180 s (is something inhibiting sleep?)"
    fi
    sleep 3
    if [ "$(count)" -gt "$before" ]; then last=$(report | grep '^enable' | tail -1); else last="no panel enable recorded"; fi
    echo "wake $i: $last"
    sleep 6
  done
}

# report.txt is made from the saved trace.txt, so the two always match.
save() {
  local d=$1
  "${SUDO[@]}" test -d "$I" || die "run setup first"
  mkdir -p "$d"
  info > "$d/info.txt"
  "${SUDO[@]}" cat "$I/trace" > "$d/trace.txt"
  report "$d/trace.txt" > "$d/report.txt"
  echo "saved $d"
}

# Empties the trace, to measure another configuration or path in the same session.
clear_trace() {
  "${SUDO[@]}" test -d "$I" || die "run setup first"
  # shellcheck disable=SC2016 # expanded by the inner shell, from its positional argument
  "${SUDO[@]}" sh -c ': > "$1/trace"' _ "$I"
  echo "trace cleared"
}

case ${1:-} in
  setup) setup ;;
  cycles) shift; cycles "$@" ;;
  suspends) shift; suspends "$@" ;;
  report) shift; report "$@" ;;
  save) save "${2:?save DIR}" ;;
  clear) clear_trace ;;
  teardown) teardown ;;
  sites) sites ;;
  *)
    echo "usage: $0 setup | cycles N [off_s] [on_s] | suspends N [wake_s] | report [TRACE] | save DIR | clear | teardown | sites" >&2
    exit 2
    ;;
esac
