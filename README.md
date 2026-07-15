# android-auto-connect

Connect to an Android phone over Wi-Fi and mirror it with
[scrcpy](https://github.com/Genymobile/scrcpy) — no manual IP typing, no cables
after the first setup.

The script discovers your phone on the local network (most Android phones don't
advertise a hostname, so it scans for the open **adb port** and confirms the
device by its serial/model), connects via `adb` over TCP/IP, and launches
`scrcpy`. Every successful connection is remembered, so the next time you just
pick the device from a numbered list.

---

## Features

- 📇 **Self-building device database** — each successful connection is saved
  (serial, model, MAC history, IP history, timestamp) under
  `~/.cache/android-auto-connect/devices.tsv`. Pick a saved device by number.
- 🧭 **Remembers a phone across locations** — the same phone (matched by its
  hardware **serial**) keeps a **history of IPs and MACs**, so when you move to
  a different Wi-Fi the new address is added automatically and all known
  addresses are tried on the next connect.
- 🔎 **Multiple discovery methods**
  - Saved device (tries every known IP → every known MAC → serial scan)
  - Connect via **USB cable** (auto-switches to wireless so you can unplug)
  - Connect by **IP address** directly
  - Search by **model pattern**
  - Connect by **MAC address**
  - Scan for **any** device with wireless debugging / scrcpy enabled
- ✅ **Readiness check** — verifies the device is adb-*authorized* (the state
  scrcpy actually needs), not just reachable.
- 📦 **Dependency check** — offers to install missing tools (`adb`, `scrcpy`,
  `nmap`) via Homebrew, with confirmation.
- 🟥 **Clear guidance** — if nothing is found, a red box tells you exactly what
  to enable (Wireless Debugging) or to accept the authorization prompt.
- 🔁 **Stays in the menu** — any failure returns you to the main menu instead of
  quitting; close scrcpy to come back and pick another device.
- 🎛️ **Configurable scrcpy** — set resolution (`--max-size`), bitrate, and any
  extra flags from the settings block; the bitrate flag name is auto-detected.
- 🗑️ **Manage the list** — forget a saved device from the menu (`d`).
- 🤖 **Non-interactive mode** — when run without a terminal (e.g. cron), it
  auto-selects a known device / `TARGET_MAC` / model pattern.

---

## Requirements

| Tool | Purpose | Install |
| --- | --- | --- |
| `adb` | Android Debug Bridge | `brew install --cask android-platform-tools` |
| `scrcpy` | Screen mirroring | `brew install scrcpy` |
| `nmap` | Network scanning | `brew install nmap` |

`dns-sd`, `arp`, `route`, `ifconfig` are part of macOS. If a required tool is
missing, the script will offer to install it for you.

> macOS only (uses `route`, `ifconfig`, and macOS `arp` output format).

---

## One-time phone setup

1. On the phone: **Settings → About phone → tap “Build number” 7×** to unlock
   Developer options.
2. **Settings → Developer options → Wireless debugging → ON.**
3. The first time, enable adb over TCP/IP. Either:
   - Connect the phone via **USB** once and run `adb tcpip 5555`, **or**
   - Use **Wireless debugging → Pair device with pairing code** and
     `adb pair <ip>:<port>`.

After this, the phone keeps listening on port `5555` and the script can find it
wirelessly.

---

## Usage

```bash
# make it executable (first time only)
chmod +x con.sh

# run it
./con.sh
```

You'll see a menu like:

```
== Saved devices ==
  1) motorola edge 50 fusion       ip: 10.0.0.50 (+2 more)     seen: 2026-06-24 13:55
  ---
  u) Connect via USB cable
  i) Connect by IP address directly
  p) Search by model pattern
  m) Connect by MAC address
  s) Scan for ANY device (wireless debugging / scrcpy)
  d) Forget a saved device
  q) Quit
Select [1]:
```

- **A number** → connect to that saved device (tries every known IP, then every
  known MAC, then a serial-verified scan). `(+N more)` shows how many additional
  addresses are remembered for that phone.
- **`u`** → connect with a USB cable. If the phone is on Wi-Fi, it enables
  wireless adb and switches over so you can unplug; otherwise it mirrors over USB.
- **`i`** → type the phone's IP address directly.
- **`p`** → enter a model pattern (default `motorola|edge`) and scan.
- **`m`** → enter the phone's MAC address.
- **`s`** → scan and list every adb-enabled device, then pick one.
- **`d`** → forget a saved device (removes its row from the database).
- **`q`** → quit.

First run has no saved devices — plug in via **`u`**, or use **`s`** to scan;
once connected, the device is saved for next time. Any error just drops you back
to this menu, and closing scrcpy returns here too.

---

## Configuration

Edit the variables at the top of `con.sh`:

| Variable | Default | Meaning |
| --- | --- | --- |
| `MODEL_MATCH` | `motorola\|edge` | Default regex for the “search by pattern” option and non-interactive runs. |
| `TARGET_MAC` | *(empty)* | Optional MAC to match in non-interactive mode (e.g. `ce:a7:f3:04:44:ee`). |
| `ADB_PORT` | `5555` | adb-over-network port. |
| `DB_DIR` / `DB_FILE` | `~/.cache/android-auto-connect/` | Where the device database lives. |
| `DB_MAX_IPS` | `10` | Max past IPs/MACs remembered per phone. |
| `SCRCPY_MAX_SIZE` | *(empty)* | Limit resolution, e.g. `1024` → `--max-size 1024`. |
| `SCRCPY_BIT_RATE` | *(empty)* | Video bitrate, e.g. `8M` → `--video-bit-rate 8M`. |
| `SCRCPY_EXTRA_ARGS` | *(empty)* | Any extra scrcpy flags, e.g. `--turn-screen-off --stay-awake`. |

> The bitrate flag name is detected automatically (`--video-bit-rate` on
> scrcpy 2.0+, `--bit-rate` on older versions).

---

## Install system-wide

To run it from anywhere as `android-mirror-auto`:

```bash
sudo cp con.sh /usr/local/bin/android-mirror-auto
sudo chmod +x /usr/local/bin/android-mirror-auto

# then simply:
android-mirror-auto
```

---

## How discovery works

Android phones generally **don't** advertise a resolvable hostname on the LAN
(they show as `?` in the ARP table and don't answer mDNS), so name-based lookups
are unreliable. Instead this script:

1. Scans the current subnet for hosts with the **adb port open**
   (`nmap -p 5555 --open -Pn`). `-Pn` is used because Android often ignores
   ping/ARP discovery probes.
2. For each candidate, connects with `adb` and reads
   `ro.serialno` / `ro.product.*` to **confirm identity** and authorization.
3. Caches the result so future runs are instant when the IP hasn't changed —
   and appends new IPs to the phone's history, so changing networks/locations
   never loses the device.

---

## Troubleshooting

**“NO DEVICE FOUND”**
- Phone and Mac on the **same Wi-Fi**?
- **Wireless Debugging** is ON?
- Do the one-time `adb tcpip 5555` setup (see above).

**“Device … NOT AUTHORIZED / not ready for scrcpy”**
- A device was found but adb isn't allowed. On the phone, accept the
  *“Allow wireless debugging”* / authorization prompt, then re-run.

**Scan finds nothing but the phone is on**
- The phone may have dropped TCP/IP mode (after reboot). Re-run
  `adb tcpip 5555` once over USB, or re-pair via Wireless debugging.

**It connects to the wrong Motorola device**
- Use option **`m`** (MAC) or set `TARGET_MAC`, or pick the exact device by
  number from the saved list.

---

## Notes

- MAC matching is reliable **per Wi-Fi network** — modern Android randomizes its
  MAC per SSID, so the value is stable on a given network but differs across
  networks. Identity is therefore primarily verified by **serial**, and the
  database keeps a **list** of MACs/IPs per phone (newest first, capped by
  `DB_MAX_IPS`, default 10).
- The database is a plain TSV file with one row per phone:
  `serial⇥model⇥macs⇥ips⇥last_seen` (macs/ips are comma-separated histories).
  Delete a row to forget a device, or delete the whole file to reset.

