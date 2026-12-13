# Session notes — BLE proxy over ttyS0 (discussion #146)

Date: 2026-08-24/25, updated 2026-09-09
Scope: implement the enhancement discussed in
https://github.com/jnilo1/rtl8196e-gateway/discussions/146 — an ESP32-C3
BLE proxy wired to ttyS0, with the EFR32 running standalone z3-router.
Initial constraint: **no kernel changes, no DTS changes** (bootloader +
userspace only). Relaxed 2026-08-30: DTS variant support added for
HOLD_RF_RESET to resolve the kernel console-on-ttyS0 blocker (see
"Kernel DTS changes" below).

## Design

```text
HA ── Ethernet ──> RTL8196E :6053 ── kernel uart_bridge (single instance,
                                     permanently ttyS0) ── ESP32-C3 (ESPHome native API / bluetooth_proxy)
HA ── Ethernet ──> RTL8196E :8888 ── serialgateway (userspace; day-to-day
                                     z3-router link AND EFR32 flashing path)
                                     ── ttyS1 ── EFR32MG13 (z3-router)
```

Key problem: the stage-2 bootloader polls ttyS0 for ESC; a powered
ESP32 on that pin injects framing garbage (one-byte coin flip per boot).
Solution: the loader holds the shared RF reset line LOW for the whole
boot; userspace releases it after taking the port over.

## Bootloader changes (`31-Bootloader`)

- `boards/<board>/board.h`: new mandatory `BOARD_RF_RESET_GPIO`
  (G4 = 11 / pad B3; Lidl = 12 / pad B4). Must be a port-B LED-shared
  pad (GPIO 10-14) — those are the only pads whose PIN_MUX_SEL2 field
  swCore touches and can therefore preserve. Contract: drive LOW to
  assert; release by input/open-drain; never drive HIGH.
- `boot/main.c`: `rf_reset_hold()` runs as the first instruction of
  `start_kernel()` — mux pad to GPIO (field shift = (gpio-10)*3), DATA
  low before DIR output (glitch-free). When built with HOLD_RF_RESET=1
  it also stamps an `"RFHD"` magic word (0x52464844) into the reserved
  boothold DRAM page at +0xFF0 (below IP_RAM 0xFF4, IP magic 0xFF8,
  HOLD 0xFFC) so userspace can derive that the hold is active; banner
  prints `[rf-hold gpioN]`.
- `boot/swCore.c`: both `PIN_MUX_SEL2` clobber sites (was line 442
  `REG32(PIN_MUX_SEL2) = 0;` and the PHY-LED block) preserve the reset
  pad's mux field under `#ifdef HOLD_RF_RESET`. Preservation mask is
  derived from BOARD_RF_RESET_GPIO (`RF_LED_CLEAR_MASK`, field shift
  (gpio-10)*3) — an earlier hardcoded mask was sengled-only and would
  have broken Lidl (GPIO 12).
- `build_bootloader.sh` + `boot/Makefile`: env `HOLD_RF_RESET`
  (1/true/yes/on, invalid rejected) → `-DHOLD_RF_RESET=1`. Builds
  without it are unchanged: `rf_reset_hold()` and its call site are
  compiled out entirely (verified preprocessed-output identical to HEAD).

Register facts established: PABCDCNR bit=0 → GPIO function; DIR 1=out;
the `_REG`-suffixed GPIO names are the ones visible via
`asm/rtl8196x.h`; PIN_MUX_SEL2 = SYS_BASE+0x44.

## Userspace changes (`33-Rootfs`, `34-Userdata`)

- `/etc/inittab` symlink is now **build-time conditional**: git keeps
  `skeleton/etc/inittab` as the regular stock file; `build_rootfs.sh`
  accepts the same `HOLD_RF_RESET` env as `build_bootloader.sh` and, when
  set, packages `/etc/inittab -> /userdata/etc/inittab` into the squashfs
  (stock file stashed/restored around mksquashfs via EXIT trap). Plain
  builds are unchanged. rcS is untouched (stock: no HUP, no quiet mode);
  the table reload (`kill -HUP 1`) lives solely in the S99 shim, gated on
  `/etc/inittab` being a symlink; altuart0's handover aborts with an
  error if it is not (its getty edits would be ineffective).
- `/userdata/etc/inittab` is **generated, not tracked**: at image-build
  time `build_userdata.sh` derives it from the rootfs skeleton's stock
  inittab (single source of truth), stripping `::sysinit` and the rootfs
  comments. With `HOLD_RF_RESET` set it additionally pre-comments the
  getty line with S99's `#[altuart0]` marker. Path is gitignored; both
  images must still be built with the same HOLD_RF_RESET value
  (userspace cannot detect the bootloader flag).
- `rcS`: unchanged from stock (an earlier quiet-console mode keyed on
  `ENABLE_ALT_UART0` was reverted — boot output is normal again; the
  final `kill -HUP 1` moved into S99).
- **`altuart0` service + `S99enablealtuart0` shim** (split): ALL
  alt-uart0 functionality moved into `/etc/init.d/altuart0` — a
  service-style script (not named S??*, rcS/rcK never run it) with
  actions `chk_enabled`, `status`, `start` (full handover: disarm →
  stop getty → optional of_serial unbind/rebind → dmesg -n 1 → arm
  tcp://$ALT_PORT ↔ ttyS0 @ALT_BAUD flow none → consume RFHD marker →
  backgrounded 10 s-delayed nrst release), `stop`, `restart`,
  `console`, `enable`. It NEVER runs
  `kill -HUP 1`; failure paths restore the getty line only.
  `S99enablealtuart0` is now a thin boot shim: run `altuart0 start`
  last, then reload init's table — gated on `/etc/inittab` being a
  symlink (plain rootfs: regular file init already parsed, no HUP).
  Other subcommands are forwarded and followed by the same gated
  reload; status/chk_enabled exec through untouched.
- **Alt-uart0 mode is derived, not configured**: there is no
  `ENABLE_ALT_UART0` key anywhere. The single source of truth is the
  `#[altuart0] ttyS0::respawn:` marker in `/userdata/etc/inittab`
  (rf-hold userdata images ship with it present); scripts consult it
  via `"$(dirname "$0")/altuart0" chk_enabled`. Toggle via
  `S99enablealtuart0 enable` (marker + handover) / `console` (marker
  removed + getty back). Gotcha: the marker's brackets MUST be escaped
  in grep patterns (`#\[altuart0\]`) — unescaped, `[altuart0]` is a
  bracket expression and never matches; a round-trip test caught
  exactly this bug. `alt-uart0.conf.example` keeps tuning keys only:
  `ALT_BAUD` 230400, `ALT_PORT` 6053, `ALT_BIND`, `ALT_UNBIND`=0
  experimental.
- `flash_efr32.sh` alt-uart0 support:
  - Detection reads `BRIDGE_TTY` sysfs to identify alt-uart0 mode.
  - Takeover: stops serialgateway, reconfigures kernel bridge ttyS0→ttyS1,
    port→8888, starts at 115200 baud (safe Gecko Bootloader default; flash
    script changes baud itself).
  - Cleanup: restores ttyS0/port 6053/flow_control=0, restarts serialgateway.
  - `DETECTED_BAUD` captured before reconciliation for correct cleanup.

- `S08rfreset` (renamed from S10rfreset): when alt-uart0 mode is off (getty
  line active), reads the boothold page phys addr from DT
  (`/sys/firmware/devicetree/.../boothold@*/reg`, u32 BE via
  `xxd -p -l 4`), computes KSEG1 marker address (G4 0xa3ffeff0, Lidl
  0xa1ffeff0), and if "RFHD" is present: consume marker (one-shot) +
  release via bridge `nrst_pulse`. No marker (stock bootloader) → no-op.
- `S50uart_bridge`: skips arming in alt-uart0 mode (bridge is a single
  instance; S99 owns it). ttyS1 then serves standalone z3-router with
  no host link.
- `S70otbr`: skips otbr-agent start in alt-uart0 mode.
- `serialgateway` restored from v2.1.6 (userspace TCP<->serial bridge,
  sources + prebuilt static binary tracked in skeleton/usr/bin; defaults
  ttyS1, TCP :8888, options -p/-d/-b/-f/-D/-q). On HOLD_RF_RESET=1
  builds `build_userdata.sh` guarantees it ships: the kernel uart_bridge
  is a single instance owned by ttyS0 there, so ttyS1 needs a userspace
  bridge. Build-if-missing policy (dropbearmulti style); also part of
  --rebuild-components.
- **Busybox custom fallback inittab** (`910-init-builtin-fallback-
  inittab.patch`, applied ONLY on HOLD_RF_RESET=1 builds): replaces the
  hardcoded askfirst fallback (which spawned a root-shell prompt on
  ttyS0 during the dangling-symlink boot window — first newline from the
  ESP32 would have activated it) with a table generated by
  `build_busybox.sh` from skeleton/etc/inittab, respawn/askfirst lines
  filtered out. So the fallback = sysinit(rcS) + shutdown(rcK) only;
  getty strictly comes from /userdata/etc/inittab after the S99 reload.
  Gating: build script skips 910-* unless HOLD_RF_RESET=1, passes
  -DINITTAB_BUILTIN_FALLBACK via EXTRA_CFLAGS, regenerates
  init/builtin_inittab.h each rf-hold build, and re-extracts the source
  tree if the flag changed between builds (.rfhold_state marker).
  Verified: patch applies cleanly to pristine 1.37.0 init.c; parsing
  logic unit-tested (empty fields `::sysinit:` handled — initial version
  had an off-by-one on empty runlevel fields, caught by the test).
- `S60serialgateway` restored + rewritten for the new architecture:
  runs ONLY in alt-uart0 mode (chk_enabled via /etc/init.d/altuart0)
  where S50 skipped — it owns ttyS1:8888, giving HA direct network
  access to the coordinator AND carrying EFR32 flashing traffic
  (flash_efr32.sh talks socket://<gw>:8888; the kernel bridge is never
  retargeted — radio-flash-on/off actions were removed from altuart0).
  Baud follows radio.conf FIRMWARE_BAUD → legacy BRIDGE_BAUD → 460800
  (same resolution order as S50). Stock units exit silently (kernel
  bridge owns ttyS1); MODE=otbr still skips (UART shared with
  otbr-agent); missing binary → warning, boot continues.
- **RFHD marker handling consolidated** into `altuart0`:
  `rfmagic_check()` (DT lookup → /dev/mem read → magic compare; sets
  MARKER; diagnostics on stderr for missing node / unreadable page) and
  `consume_rfmagic()` (one-shot clear). Exposed as actions `chk_rfmagic`
  (quiet) and `consume_rfmagic`; do_start uses the same functions.
  `S08rfreset` shrank to pure policy: hold in alt-uart0 mode, else
  `chk_rfmagic` → `consume_rfmagic` → nrst_pulse release. No devmem/xxd
  logic left outside altuart0.
- Found & fixed while testing: `altuart0` ended with unconditional
  `exit 0`, clobbering every boolean action's status (`chk_enabled`,
  `chk_rfmagic`, ...). Now ends with `exit $?`.
- Found & fixed: `tr` not available in minimal BusyBox build — replaced
  `tr -d ' \n'` with `sed 's/ //g'` in `rfmagic_check()` (line 122).
- Found & fixed: KSEG1 address 0xA3FFEFF0 overflows 32-bit signed
  integers on BusyBox ash — shell arithmetic wraps to negative, causing
  both the devmem argument and comparison to fail. Fixed by reading the
  boothold physical address directly (devmem maps via /dev/mem which
  handles KSEG1 in the kernel) and comparing via `$((val))` =
  `$((RFHOLD_MAGIC))` (both < 2^31, safe for 32-bit shell).
- Removed: S55bleproxy, bleproxy.conf.example (superseded).
- Docs: `docs/ble-proxy.md` (wiring, HOLD_RF_RESET builds, sequences,
  limitations) + mkdocs.yml nav entry.

## Kernel DTS changes (`32-Kernel`)

The stage-2 blocker: the base DTS sets `console=ttyS0,38400` in the
`chosen` node, so BusyBox init spawns a getty on ttyS0 (bridge gets
`-EBUSY`), kernel printk corrupts ESPHome protobuf sessions, and PID 1
holds ttyS0 file descriptors for its entire lifetime (unbind/rebind
doesn't work). Verified on bench: `earlycon console=ttynull` in bootargs
+ `stdout-path` in the chosen node fixes it — `[ttynull0]` console
registered, bootconsole disabled, `cat /sys/class/tty/ttyS0/console` → N.

- `files-6.18/arch/mips/boot/dts/realtek/rtl8196e-sengled-e39-g8c-
  holdrfreset.dts` (new): G4 DTS variant for HOLD_RF_RESET=1 builds.
  Includes the base G4 DTS, then overrides the `chosen` node:

  ```dts
  / {
      chosen {
          bootargs = "earlycon console=ttynull loglevel=7 root=/dev/mtdblock2 rootfstype=squashfs";
          stdout-path = "serial@2000:115200n8";
      };
  };
  ```

  Path is `serial@2000` (not `/soc/serial@2000`) — `uart0` lives at the
  root level in `rtl819x.dtsi`, no `/soc` wrapper. DTS compiler merges
  properties at each node level — variant's `chosen` replaces inherited
  `bootargs` and adds `stdout-path`.

- `files-6.18/arch/mips/realtek/Kconfig`: new choice entry
  `DTB_RTL8196E_SENGLED_E39_G8C_HOLDRFRESET` (selects BUILTIN_DTB).

- `files-6.18/arch/mips/boot/dts/realtek/Makefile`: new dtb target
  `rtl8196e-sengled-e39-g8c-holdrfreset.dtb`.

- `build_kernel.sh`: BOARD case unchanged (lidl, sengled-e39-g8c).
  When `HOLD_RF_RESET=1`, automatically selects the matching
  `_HOLDRFRESET` Kconfig entry (e.g. `sengled-e39-g8c` →
  `CONFIG_DTB_RTL8196E_SENGLED_E39_G8C_HOLDRFRESET`). Also enables
  `CONFIG_NULL_TTY=y` dynamically in the .config (creates `/dev/ttynull`).

- Same changes applied to `files-7.1` (Kconfig, Makefile, DTS variant)
  for the 7.1 kernel line.

- **No change to `rtl8196e.dts` (base DTS)**: the variant is
  self-contained; standard builds unaffected.

- Build: `BOARD=sengled-e39-g8c HOLD_RF_RESET=1
  ./build_kernel.sh`

## Known issues / follow-ups

- On rf-hold builds with alt-uart0 mode NOT enabled, no getty ever
  starts: init stays on its built-in fallback defaults (busybox askfirst
  shell on console) until `S99enablealtuart0 enable` or `console` is
  run. Serial login as such is gone on those units by design.
- The earlier `of_serial` unbind panic (getty writing a freed port)
  should be gone now that the getty is stopped first, but ALT_UNBIND
  defaults to 0 until proven on hardware.
- ~~Kernel console stays registered on ttyS0 (no DTS/bootarg change)~~:
  Resolved by the HOLD_RF_RESET DTS variant: `console=ttynull` moves the
  console off ttyS0; early boot log preserved via `earlycon` +
  `stdout-path`. Non-HOLD_RF_RESET builds unchanged (early console from
  prom.c hardcoded setup).
- Bootloader not compiled here (Lexra toolchain absent in this
  checkout): run `HOLD_RF_RESET=1 BOARD=<board> ./build_bootloader.sh`
  on the build host and flash before using alt-uart0 mode. Same for
  serialgateway: the tracked prebuilt binary comes from v2.1.6; rebuild
  it on the build host if the source changed.
- Watch `grep ttyS0 /proc/tty/driver/serial` (`oe:` must stay 0)
  before raising ALT_BAUD above 230400.

## Verification done

- `sh -n` on all touched scripts; arithmetic forms for both boards tested.
- Host gcc syntax check of main.c/swCore.c in all four combos
  (lidl/sengled × hold on/off) with `-D__MIPSEB__` shim; non-hold
  builds verified preprocessed-output-identical to HEAD for main.c AND
  swCore.c; RF_LED_CLEAR_MASK compiled values checked per board
  (GPIO11 → 0x3b6c3, GPIO12 → 0x3b61b).
- Rootfs image builds both ways; symlink vs regular inittab verified
  inside the squashfs listing; working tree clean after build.
- Userdata image builds both ways with a stubbed mkfs.jffs2: generated
  userdata inittab has ::sysinit + rootfs comments stripped; rf-hold
  variant carries the #[altuart0] marker line.
- altuart0 derivation round-trip tested through the sourced common file
  (stock → disabled, marked → ENABLED, restored → disabled); S60
  dispatch exercised via fake binary (stock silent, enabled runs with
  radio.conf baud, MODE=otbr skips).
- Full sandbox simulation of the altuart0/S99 pair with a fake bridge
  sysfs: success path (bridge armed with conf values, getty stays
  commented, backgrounded nrst_pulse fires), failure path (arm fails →
  getty restored), `console` restore, `enable` marker+handover,
  chk_enabled passthrough; no `kill -HUP` outside the S99 shim.
- Busybox fallback-table work: patch verified to apply cleanly to
  pristine 1.37.0; embedded-table parser unit-tested on the real
  skeleton inittab (sysinit+shutdown parsed, getty filtered); awk
  generator output checked; gating logic exercised both ways.
- RFHD consolidation sandbox-tested with fake DT node + devmem stub:
  present → consume clears word + nrst_pulse fired; absent/garbage →
  quiet no-op; enabled mode → held for altuart0 start; exit statuses
  propagate correctly after the exit-$? fix.
- HOLD_RF_RESET DTS variant: Kconfig choice, Makefile target, and DTS
  file verified in both6.18 and 7.1 overlays; build_kernel.sh correctly
  selects `_HOLDRFRESET` Kconfig entry when `HOLD_RF_RESET=1` and
  enables `CONFIG_NULL_TTY=y`; base DTS untouched.

## ESP32-C3 BLE Proxy Firmware

- Created `4-Esphome-UART-Bridge/41-BLE-ESP32/` directory for ESP32-C3 BLE
  proxy firmware builds.
- Cloned `https://github.com/hlyi/esphome_uart_api` repository.
- Built firmware using ESPHome (v2026.8.2) with ESP-IDF framework for ESP32-C3.
- Fixed typo in `bleproxy_via_uart_esp32c3_super_mini_plus.yaml`: `WS6812`
  → `WS2812` (correct chipset name; upstream bug).
- Default YAML: `bleproxy_via_uart_esp32core.yaml`.
- Output firmware:
  - `firmware/bleproxy-esp32c3.factory.bin` (917K) — for USB flashing
  - `firmware/bleproxy-esp32c3.ota.bin` (853K) — for OTA updates
- Build script created: `build.sh` (supports build, clean, upload, ota)
- Flash script created: `flash_esphome.sh` (similar to flash_efr32.sh):
  1. Calls `toggle_ota.py` to trigger ESP32 into OTA mode (via TCP 6053)
  2. Reconfigures kernel bridge: port 6053 → port 3232
  3. Waits for ESP32 to enter OTA mode (port 3232)
  4. Flashes firmware via ESPHome OTA to port 3232
  5. Restores kernel bridge to original port 6053
- Configuration: ESP32-C3 DevKitM-1, UART TX=GPIO7/RX=GPIO6 @ 230400 baud,
  API port 6053, OTA port 3232, BLE proxy with 4 connection slots,
  passive scanning.
