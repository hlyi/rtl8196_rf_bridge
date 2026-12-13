# RTL8196E Gateway — BLE Proxy & ESPHome Bridge Fork

> This repository is a **hardware and software modification fork** of the
> excellent **[jnilo1/rtl8196e-gateway](https://github.com/jnilo1/rtl8196e-gateway)**
> project. The original project replaces the cloud firmware on RTL8196E-based
> smart-home gateways (Lidl Silvercrest, Sengled Smart Hub G4) with a fully
> local Linux system supporting Zigbee coordinator, Thread Border Router, and
> standalone Zigbee router modes.
>
> **This fork extends the gateway with an additional ESPHome UART bridge** —
> primarily to add **BLE proxy functionality using an ESP32-C3** wired to the
> gateway's unused UART (ttyS0). The ESP32 speaks ESPHome's native API over
> UART, and the gateway's kernel bridge exposes it as a TCP socket for Home
> Assistant integration.
>
> ⭐ If this project is useful to you, please also consider
> [giving the original project a GitHub star](https://github.com/jnilo1/rtl8196e-gateway).

## What This Fork Adds

The original gateway supports one UART link to the EFR32 radio. This fork
adds a **second UART bridge** for ESPHome-based devices, enabling:

- **BLE Proxy** via ESP32-C3 (bluetooth_proxy + ESPHome native API)
- **Wired Ethernet** instead of Wi-Fi for BLE proxy (no 2.4 GHz interference
  next to Zigbee)
- **Additional ESPHome devices** on the same UART bridge (sensors, switches,
  etc.)

Supported boards include the **Lidl Silvercrest / Tuya gateway** and its
[compatible boards](./0-Hardware/README.md#compatible-boards), such as the NEO
NAS-ZW05B0, plus the **Sengled Smart Hub G4 (E39-G8C)**. Pre-built images are
included; rebuilding from source is optional.

> **First installation requires hardware access.** A stock Lidl/Tuya gateway
> must be opened and connected to a **3.3 V USB-to-UART adapter**. The serial
> connection is normally needed only once. Later upgrades use Ethernet and SSH.

## Start here

Choose the path that describes your gateway now:

| Your situation | Read this |
| --- | --- |
| Stock Lidl/Silvercrest gateway with Tuya firmware | **[First installation](./docs/getting-started.md)** |
| Stock Sengled Smart Hub G4 | [Sengled hardware notes](./0-Hardware/sengled-e39-g8c/README.md), then [first installation](./docs/getting-started.md) |
| Gateway already running this project | **[Upgrade guide](./docs/upgrading.md)** |
| Unsure which Zigbee or Thread firmware to use | **[Choose a radio mode](./docs/radio-options.md)** |
| Something is not working | **[Troubleshooting](./docs/troubleshooting.md)** |
| Want to modify or rebuild the firmware | [Developer path](#for-developers) |

If this is your first embedded-Linux project, follow the first-installation
guide in order. It explains the physical connection, backup, serial terminal,
network setup, flashing, and post-install checks. Experienced users can use the
short checklist at the top of that page.

## What the project provides

- **Local Zigbee coordinator** for Zigbee2MQTT or ZHA, with no vendor cloud
- **Thread Border Router** with `otbr-agent` running on the gateway
- **Modern host-side Zigbee stack** (EmberZNet 8.2 / EZSP 18) using RCP, `cpcd`,
  and `zigbeed` — with experimental same-channel Zigbee + Thread on one radio
- **Standalone Zigbee router** to extend an existing mesh
- **SSH access** to BusyBox Linux with persistent configuration
- **Network updates** for both the Linux system and the EFR32 radio
- **Pre-built firmware** plus reproducible build recipes

For most people who want to use Zigbee2MQTT or ZHA, the recommended setup is
the **NCP firmware**. It exposes the radio at:

```text
Home Assistant ── Ethernet ──> RTL8196E :6053
                                 │  kernel rtl8196e_uart_bridge (ttyS0)
                                 │  TCP <-> /dev/ttyS0 (230400 8N1)
                            ESP32-C3  (bluetooth_proxy, uart_api)

Home Assistant ── Ethernet ──> RTL8196E :8888
                                 │  serialgateway (userspace daemon)
                                 │  TCP <-> /dev/ttyS1
                            EFR32MG13  (standalone z3-router firmware)
```

## Hardware Modifications

The ESP32-C3 is wired to the RTL8196E's ttyS0 (J1 header):

| Gateway            | ESP32-C3            | Note                          |
| ------------------ | ------------------- | ----------------------------- |
| ttyS0 TX (J1)      | RX (GPIO6)          | 3.3 kΩ series resistor        |
| ttyS0 RX (J1)      | TX (GPIO7)          | 3.3 kΩ series resistor        |
| EFR32 nRST net     | CHIP_EN             | shared active-low reset line  |
| 5 V                | VCC (board LDO out) | common ground                 |

See [BLE proxy documentation](./docs/ble-proxy.md) for wiring details,
reset line handling, and hardware considerations.

## Software Modifications

### Bootloader Changes

- **`HOLD_RF_RESET=1` build flag**: Holds the ESP32 in reset during boot
  to prevent UART garbage from interfering with the bootloader's ESC poll.
- **`BOARD_RF_RESET_GPIO`**: Per-board GPIO for reset control (G4: GPIO 11,
  Lidl: GPIO 12).
- **RFHD magic marker**: Stamped in reserved DRAM so userspace can detect
  the hold is active.

### Kernel Changes

- **DTS variant**: `rtl8196e-sengled-e39-g8c-holdrfreset.dts` moves the
  console to `ttynull` (frees ttyS0 for the ESP32 bridge).
- **`CONFIG_NULL_TTY=y`**: Creates `/dev/ttynull` for the console redirect.
- **`rtl8196e_uart_bridge`**: Single-instance kernel bridge (ttyS0 ↔ TCP
  port 6053).

| Board | `BOARD` value | Default kernel | Notes |
| --- | --- | --- | --- |
| Lidl Silvercrest / Tuya reference board | `lidl` | Linux 6.18 | Default; do not set `BOARD`. Also covers the [compatible boards](./0-Hardware/README.md#compatible-boards) (other Lidl revisions, LIVARNOLUX HG06322, MEGOS 141M100GW, NEO NAS-ZW05B0) |
| Sengled Smart Hub G4 (E39-G8C) | `sengled-e39-g8c` | Linux 6.18 | Board-specific bootloader, kernel, and radio images |

Linux 7.3 is also available as an alternate kernel line. New users should keep
the production default, Linux 6.18. Board and kernel choices are explained in
the [install and upgrade reference](./3-Main-SoC-Realtek-RTL8196E/35-Migration/README.md).

### Userspace Changes

- **`altuart0` service**: Manages the ESP32 UART bridge (arm/disarm, baud
  configuration, RFHD marker consumption, reset release).
- **`S08rfreset`**: Releases the RF reset after bridge takeover.
- **`S60serialgateway`**: Userspace bridge for ttyS1 (EFR32 radio) on port
  8888.
- **BusyBox fallback inittab**: Prevents ESP32 garbage from activating a
  getty shell during boot.

## Building

### Prerequisites

- Docker or native Ubuntu/WSL2 with build tools
- ESPHome (`pip install esphome`) for ESP32 firmware
- Silicon Labs SDK (for EFR32 firmware, optional)

### Build Commands

```bash
# Build bootloader with RF reset hold
HOLD_RF_RESET=1 BOARD=sengled-e39-g8c ./build_bootloader.sh

# Build kernel with DTS variant
BOARD=sengled-e39-g8c HOLD_RF_RESET=1 ./build_kernel.sh

# Build rootfs/userdata with alt-uart0 support
HOLD_RF_RESET=1 BOARD=sengled-e39-g8c ./build_rootfs.sh
HOLD_RF_RESET=1 BOARD=sengled-e39-g8c ./build_userdata.sh

# Build EFR32 z3-router firmware
BOARD=sengled-e39-g8c ./flash_efr32.sh -y router

# Build ESP32-C3 BLE proxy firmware
cd 4-Esphome-UART-Bridge/41-BLE-ESP32 && ./build.sh
```

### Flashing

```bash
# Flash Linux system (first time, via serial)
./flash_install_rtl8196e.sh

# Flash EFR32 radio firmware
./flash_efr32.sh -y router

# Flash ESP32-C3 BLE proxy firmware
./flash_esphome.sh -y
```

## Directory Structure

```
├── 0-Hardware/                    # PCB photos, pinouts, case mods
├── 1-Build-Environment/           # Docker/native build setup
├── 2-Zigbee-Radio-Silabs-EFR32/  # EFR32 firmware (NCP, RCP, OT-RCP, Router)
├── 3-Main-SoC-Realtek-RTL8196E/   # Bootloader, kernel, rootfs, userdata
├── 4-Esphome-UART-Bridge/         # ESPHome UART bridge firmware
│   └── 41-BLE-ESP32/             # ESP32-C3 BLE proxy firmware
├── docs/                          # User documentation
├── lib/                           # Shared build helpers
├── flash_efr32.sh                 # EFR32 firmware flasher
├── flash_esphome.sh               # ESP32-C3 ESPHome flasher
└── flash_install_rtl8196e.sh      # First-installation flasher
```

## Credits

This fork builds on the original **[rtl8196e-gateway](https://github.com/jnilo1/rtl8196e-gateway)**
project by **[@jnilo1](https://github.com/jnilo1)** and contributors. Original
project contributors are listed in the
[original README](https://github.com/jnilo1/rtl8196e-gateway#credits-and-license).

## License

This fork retains the [MIT License](./LICENSE) from the original project.
