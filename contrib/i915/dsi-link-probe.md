# DSI LINK_READY timing probe

[`dsi-link-probe.sh`](dsi-link-probe.sh) measures how long the panel link takes to
report ready on a **stock** kernel. Nothing is built or installed. It is a
measurement aid for the [RFC](README.md) and the [60 Hz guide](../../docs/guide/display.md),
not a fix. It is separate from the controller, and the installer never runs it.

## What it measures

`gen11_dsi_pre_enable` waits for `LINK_READY` (bit 20 of `DSI_TRANS_FUNC_CONF`)
through `intel_de_wait_us()` with a 2500 µs deadline. The helper polls with
doubling sleeps, so reads land at about 0, 20, 60, 140, 300, 620, 1260 and
~2500 µs. It fails only if a read taken after the deadline still sees the bit
clear. A link that becomes ready just after 2500 µs is therefore sometimes
accepted and sometimes logged as `DSI link not ready`, which explains why the
error is intermittent.

The probe attaches kprobes to that wait and records every poll read: its time
and value, plus the wait's return. For each panel enable, the report gives an
interval: the last read with the bit clear and the first read with it set. The
real ready moment lies inside that interval. The probe offsets are derived from
the installed `i915.ko` with `objdump` on every `setup`, so no offsets are
hard-coded for one build.

## Requirements

| Requirement | Why |
|---|---|
| Root through `sudo` | tracefs and kprobe registration |
| Kernel lockdown `none` | kprobes are unavailable under lockdown |
| `CONFIG_KPROBE_EVENTS`, i915 as a module, x86-64 | probe arguments are x86-64 register names |
| `gawk`, `objdump`, `zstd` or `xz` | offset derivation and the report |
| GNOME/Mutter on Wayland | `cycles` only: screen off/on through Mutter's `PowerSaveMode` |
| `rtcwake`, working S3 | `suspends` only |

The probe does not write display or EC registers. `cycles` and `suspends`
request ordinary screen-off and suspend operations. Run them while watching the
panel, so a timed-out enable can be matched to what you see.

## Running

```sh
./dsi-link-probe.sh setup        # derive offsets, register probes in a private trace instance
./dsi-link-probe.sh cycles 15    # 15 screen off/on cycles; one result line per wake
./dsi-link-probe.sh suspends 5   # 5 suspend/resume cycles by RTC alarm
./dsi-link-probe.sh report       # one line per panel enable, then a summary
./dsi-link-probe.sh save results # info.txt, trace.txt, report.txt for sharing
./dsi-link-probe.sh teardown     # remove the probes and trace instance
```

If `setup` cannot find the wait, the driver build differs: for example, a
changed deadline, a renamed helper or built-in i915. It stops instead of
guessing.

## Reading the report

```text
enable  1  t=2327.882  reg 0x6b030  wait   4458 us, 9 reads  ok     ready in (  2400,   4451] us
enable  7  t=2375.335  reg 0x6b030  wait   2569 us, 8 reads  TIMEOUT  not ready at   2561 us
summary: 16 enables, 10 ok, 6 timed out; all enables bound the ready time to (2646, 2840] us if it is constant
```

- `ok ... ready in (a, b]`: the link became ready after `a` and by `b` µs.
- `TIMEOUT not ready at x`: the read after the deadline still saw the bit
  clear. This is the case that logs `DSI link not ready`.
- `summary` intersects all intervals. The result holds only if the ready time is
  roughly constant for a configuration, which the runs below support.

## Results so far

One U300 (BIOS `ZW.RP11D.26060101.009`), CachyOS kernel 7.3.6, Mutter 51.1.
This is one unit: observed, not qualified for other panels.

| Configuration | Path | Enables | Timeouts | Ready time |
|---|---|---:|---:|---|
| Stock VBT, 50 Hz | Screen off/on | 16 | 6 | (2646, 2840] µs |
| 60 Hz VBT override | Screen off/on | 15 | 0 | (2232, 2260] µs |
| 60 Hz VBT override | S3 resume | 5 | 0 | (78, 151] µs |

Observations:
- **The ready time scales with the clock.** The 60 Hz pixel clock is 1.2 times
  the 50 Hz one, and 2246 µs × 1.2 ≈ 2695 µs, which falls inside the 50 Hz
  interval. That is consistent with link start-up taking a fixed number of
  link-clock cycles (see [panel timings](../../docs/hardware/panel.md)). At 60 Hz
  this leaves about 240 µs (10%) of margin under the deadline.
- **Resume leaves a large margin.** S3 resume reached ready in about 0.1 ms, far
  inside the deadline. This fits reports that sleep/wake clears the corruption.
- **Boot was not probed.** It happens before userspace can attach probes. The one
  60 Hz boot logged no `DSI link not ready`.
- **One limit on the 50 Hz run:** nobody watched the screen, so a timeout has not
  yet been matched to visible corruption on this unit.

## Reporting your unit

Please open an issue with your `save` directory (`info.txt` holds the kernel,
the VBT override in use, the product name, the BIOS version and the sleep mode;
no serials). Results from other panels and BIOS versions are what would turn
this into evidence for an upstream change. Include whether you saw corruption,
and on which cycle.
