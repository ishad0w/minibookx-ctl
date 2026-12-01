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
# Needs: root through sudo (tracefs), CONFIG_KPROBE_EVENTS, kernel lockdown "none", gawk, objdump,
# zstd or xz for compressed modules; GNOME/Mutter on Wayland for `cycles`; rtcwake for `suspends`.
# x86-64 only: probe arguments are register names.
#
# Usage: dsi-link-probe.sh setup | cycles N [off_s] [on_s] | suspends N [wake_s] | report | save DIR
#        | teardown | sites
set -euo pipefail

T=/sys/kernel/tracing
I=$T/instances/dsiprobe
if [ "$(id -u)" -eq 0 ]; then SUDO=(); else SUDO=(sudo); fi

die() {
  echo "dsi-link-probe: $*" >&2
  exit 1
}

command -v gawk > /dev/null || die "gawk is required"

# Probe sites are build-specific, so they are derived from the installed module every time:
#   ready OFFSET REG   return site of a LINK_READY wait in gen11_dsi_pre_enable (REG = DSI_TRANS_FUNC_CONF)
#   poll OFFSET FETCH  instruction after the register read in intel_de_wait_us; FETCH holds the register
sites() {
  local ko tmp
  ko=$(modinfo -n i915) || die "no i915 module"
  [ "$ko" != "(builtin)" ] || die "i915 is built into this kernel; probe offsets cannot be derived from a module"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN
  case $ko in
    *.zst) zstd -dqc "$ko" > "$tmp/i915.ko" ;;
    *.xz) xz -dc "$ko" > "$tmp/i915.ko" ;;
    *) cp "$ko" "$tmp/i915.ko" ;;
  esac
  objdump -d --no-show-raw-insn -r "$tmp/i915.ko" --disassemble=gen11_dsi_pre_enable | gawk '
    /<gen11_dsi_pre_enable>:$/ { start = strtonum("0x" $1); next }
    /mov +\$0x6b[0-9a-f]+,%esi/ { match($0, /\$0x6b[0-9a-f]+/); reg = substr($0, RSTART + 1, RLENGTH - 1); mask = tmo = 0; next }
    /mov +\$0x100000,%edx/ { if (reg != "") mask = 1; next }
    /mov +\$0x9c4,%r8d/    { if (mask) tmo = 1; next }
    /R_X86_64_PLT32[ \t]+intel_de_wait_us-0x4/ { if (tmo) want = 1; next }
    want && /^ +[0-9a-f]+:/ {
      printf "ready 0x%x %s\n", strtonum("0x" substr($1, 1, length($1) - 1)) - start, reg
      want = tmo = mask = 0; reg = ""
    }'
  objdump -d --no-show-raw-insn -r "$tmp/i915.ko" --disassemble=intel_de_wait_us | gawk '
    /<intel_de_wait_us>:$/ { start = strtonum("0x" $1); next }
    !save && /mov +%esi,%[a-z0-9]+$/ { match($0, /%esi,%[a-z0-9]+$/); save = substr($0, RSTART + 6) }
    /__x86_indirect_thunk|call +\*/ { want = 1; next }
    want && /^ +[0-9a-f]+:/ {
      sub(/^e/, "", save); sub(/d$/, "", save)   # ebx -> bx, r12d -> r12
      printf "poll 0x%x %%%s\n", strtonum("0x" substr($1, 1, length($1) - 1)) - start, save
      exit
    }'
}

setup() {
  "${SUDO[@]}" cat /sys/kernel/security/lockdown 2> /dev/null | grep -q '^\[none\]' \
    || die "kernel lockdown is active or unreadable; kprobes are unavailable"
  local s ev i=0 kind off arg regs=""
  s=$(sites)
  grep -q '^ready ' <<< "$s" && grep -q '^poll ' <<< "$s" \
    || die "could not find the 2500 us LINK_READY wait (different driver build or changed deadline?): $s"
  echo "$s"
  teardown quiet || true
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
  printf '%s\n' "$ev" | "${SUDO[@]}" tee -a "$T/kprobe_events" > /dev/null || die "kprobe registration failed"
  "${SUDO[@]}" sh -c "
    mkdir -p $I
    echo mono > $I/trace_clock
    echo 4096 > $I/buffer_size_kb
    echo 'mask == 0x100000 && timeout == 2500' > $I/events/dsiprobe/wait/filter
    echo '$regs' > $I/events/dsiprobe/poll/filter
    echo 1 > $I/events/dsiprobe/enable
    echo > $I/trace
    echo 1 > $I/tracing_on"
  echo "probes armed in $I"
}

teardown() {
  "${SUDO[@]}" sh -c "
    if [ -d $I ]; then echo 0 > $I/tracing_on; echo 0 > $I/events/dsiprobe/enable 2>/dev/null; rmdir $I; fi
    grep '^p:dsiprobe/' $T/kprobe_events | sed -E 's/^p:([^ ]+).*/-:\1/' >> $T/kprobe_events
    true"
  [ "${1:-}" = quiet ] || echo "probes removed"
}

# One line per panel enable; times are from entry to the wait. Task names may contain spaces,
# so the timestamp is located by pattern rather than by field number.
report() {
  "${SUDO[@]}" cat "$I/trace" | gawk '
    function ts() { match($0, / [0-9]+\.[0-9]+: /); return substr($0, RSTART + 1, RLENGTH - 3) + 0 }
    / wait: / { ws = ts(); match($0, /reg=0x[0-9a-f]+/); r = substr($0, RSTART + 4, RLENGTH - 4); lo = -1; hi = -1; reads = 0; next }
    / poll: / {
      match($0, /val=0x[0-9a-f]+/); v = strtonum(substr($0, RSTART + 4, RLENGTH - 4)); dt = (ts() - ws) * 1e6; reads++
      if (and(v, 0x100000)) { if (hi < 0) hi = dt } else lo = dt
      next
    }
    / ready[0-9]+: / {
      t = ts(); match($0, /ret=-?[0-9]+/); ret = substr($0, RSTART + 4, RLENGTH - 4) + 0
      n++; us = (t - ws) * 1e6
      printf "enable %2d  t=%.3f  reg %s  wait %6.0f us, %d reads  ", n, t, r, us, reads
      if (ret == 0) printf "ok     ready in (%6.0f, %6.0f] us\n", lo, hi
      else          printf "TIMEOUT  not ready at %6.0f us\n", lo
      if (ret == 0) { ok++; if (lo > blo) blo = lo; if (bhi == 0 || hi < bhi) bhi = hi }
      else { to++; if (lo > blo) blo = lo }
    }
    END {
      if (n == 0) { print "no panel enables recorded"; exit }
      printf "summary: %d enables, %d ok, %d timed out", n, ok, to
      if (ok) printf "; all enables bound the ready time to (%.0f, %.0f] us if it is constant", blo, bhi
      printf "\n"
    }'
}

# Facts that make a result comparable between units. No serials or machine identifiers.
info() {
  local p
  echo "kernel: $(uname -r)"
  echo "i915: $(modinfo -n i915)"
  p=$("${SUDO[@]}" cat /sys/module/i915/parameters/vbt_firmware 2> /dev/null || true)
  echo "vbt_firmware: ${p:-(stock VBT)}"
  echo "product: $(cat /sys/class/dmi/id/product_name 2> /dev/null) / BIOS $(cat /sys/class/dmi/id/bios_version 2> /dev/null)"
  echo "sleep: $(cat /sys/power/mem_sleep 2> /dev/null)"
}

dpms() { # 0 = on, 3 = off
  gdbus call --session --dest org.gnome.Mutter.DisplayConfig --object-path /org/gnome/Mutter/DisplayConfig \
    --method org.freedesktop.DBus.Properties.Set org.gnome.Mutter.DisplayConfig PowerSaveMode "<int32 $1>" > /dev/null
}

count() { report | grep -c '^enable' || true; }

# Screen off/on N times through Mutter (the same full panel disable/enable as idle blanking).
cycles() {
  local n=${1:-10} off=${2:-2} on=${3:-4} i before last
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
    sleep "$((on > 1 ? on - 1 : 0))"
  done
  trap - EXIT INT TERM
}

# Suspend and wake by RTC alarm N times. Resume runs a full DSI enable too.
suspends() {
  local n=${1:-5} wake=${2:-25} i before ok bad last S=/sys/power/suspend_stats
  "${SUDO[@]}" test -d "$I" || die "run setup first"
  for i in $(seq 1 "$n"); do
    before=$(count)
    ok=$(cat $S/success)
    bad=$(cat $S/fail)
    "${SUDO[@]}" rtcwake -m no -s "$wake" > /dev/null || die "could not set the RTC alarm"
    systemctl suspend || die "suspend request failed"
    for _ in $(seq 1 180); do # sleep does not count suspended time; this only expires if suspend never happens
      if [ "$(cat $S/success)" -gt "$ok" ] || [ "$(cat $S/fail)" -gt "$bad" ]; then break; fi
      sleep 1
    done
    if [ "$(cat $S/fail)" -gt "$bad" ]; then
      echo "wake $i: SUSPEND FAILED"
      continue
    fi
    sleep 3
    if [ "$(count)" -gt "$before" ]; then last=$(report | grep '^enable' | tail -1); else last="no panel enable recorded"; fi
    echo "wake $i: $last"
    sleep 6
  done
}

case ${1:-} in
  setup) setup ;;
  cycles) shift; cycles "$@" ;;
  suspends) shift; suspends "$@" ;;
  report) report ;;
  save)
    d=${2:?save DIR}
    mkdir -p "$d"
    info > "$d/info.txt"
    "${SUDO[@]}" cat "$I/trace" > "$d/trace.txt"
    report > "$d/report.txt"
    echo "saved $d"
    ;;
  teardown) teardown ;;
  sites) sites ;;
  *)
    echo "usage: $0 setup | cycles N [off_s] [on_s] | suspends N [wake_s] | report | save DIR | teardown | sites" >&2
    exit 2
    ;;
esac
