# T1000-E HomePing

Custom Meshtastic firmware for the Seeed SenseCAP T1000-E so its one button sends text DMs to a "home" node. Built for a tracker carried by someone without a phone: home sends "dinner", she taps back "ok"; she taps twice, home gets "Come get me" plus her position.

| press | what happens | feedback |
|---|---|---|
| tap | DM `ok` to home | 1 beep sent · 2 beeps home ACKed · low boop failed |
| double tap | DM `Come get me` + stock position broadcast | combo tune |
| triple tap | DM `I need some help!` (replaces the stock GPS on/off toggle) | combo tune |
| hold ~4 s | power off (unchanged) | |

Texts are prompted for. Everything else about the firmware is stock: same version, same variant, GPS untouched, config/keys/node DB survive the flash.

## Why custom firmware

Stock 2.7.x screenless builds give you double-tap = position broadcast and nothing else. The Detection Sensor module (the usual "button → message" hack) is compiled out of the T1000-E, only broadcasts, and refuses to send on the default channel. A direct, ACKed DM with chosen text needs ~100 lines in two files.

## No toolchain: build it on GitHub Actions

Fork this repo → **Actions → build → Run workflow** → fill in your home node id and texts → download the `homeping-…` artifact → put the tracker in DFU (`meshtastic --port COMx --enter-dfu`, or hold the button and connect the cable twice) → drag the `.uf2` onto the `T1000-E` drive. No Python, no PlatformIO, works from any OS. The node id and texts are compiled in, so everyone builds their own.

Every push to the patch also runs this workflow as a compile check against the verified tag.

## Windows: `T1000E-HomePing.ps1`

Requirements: Windows 10/11, Python 3.9+, Git for Windows, the tracker's stock magnetic USB cable (it carries data), a home node reachable over TCP (WiFi/ethernet node or meshtasticd), tracker on Meshtastic 2.7.x.

```powershell
powershell -ExecutionPolicy Bypass -File .\T1000E-HomePing.ps1
```

Eight steps, each asks first: preflight (private `.venv` with PlatformIO + meshtastic CLI) → home (learns the home node id over TCP) → device (COM port, checks the tracker has home's public key, config backup) → source (clone at the verified tag) → patch → build → flash (DFU over USB, UF2 copy) → test (listens on home while you press). Answers are remembered; `-Steps patch,build,flash,test` to change texts later.

Files it creates next to itself: `.venv\`, `homeping_helper.py`, `homeping-state.json`, `homeping-backup-*.yaml` (**contains your channel keys, never share**), `homeping-<tag>.uf2`. All of them are in `.gitignore`, so running the script from a clone is safe.

## macOS / Linux (by hand)

```sh
git clone --depth 1 --branch v2.7.26.54e0d8d --recurse-submodules https://github.com/meshtastic/firmware.git
cd firmware
git apply /path/to/homeping-v2.7.26.patch
cp /path/to/homeping_config.example.h variants/nrf52840/tracker-t1000-e/homeping_config.h   # edit node id + texts
pio run -e tracker-t1000-e
meshtastic --port /dev/tty.usbmodem* --enter-dfu      # then copy .pio/build/tracker-t1000-e/*.uf2 to the T1000-E drive
```

## How the patch works

`homeping_config.h` (generated) carries the home node number and texts. `SystemCommandsModule.cpp` gets a `homePingSend()` that builds a `TEXT_MESSAGE_APP` packet with `want_ack` and hands it to `service->sendToMesh()`; the single/double/triple press cases call it. `RoutingModule.cpp` watches incoming routing packets for ACK/NAK of the last four button-message ids and beeps. Without the header present the patch compiles to nothing.

## Known limits (read these)

- **Pinned to `v2.7.26.54e0d8d`.** Upstream moves these files. Other tags are allowed via `-Tag`; every anchor is checked and the script refuses to patch a file that moved, so it fails safe, but you'll have to adjust snippets for 2.8+. Updating the tracker later via the web flasher or app removes the patch.
- **Home's public key must be in the tracker's node DB** — 2.7.x won't send legacy DMs. The device step checks; if it fails, have home DM the tracker once and retry.
- **ACK beeps need the ACK to come back decryptable**, i.e. a shared primary channel key. Different primaries = DM arrives, tracker still boops after retries.
- Beeps need `buzzer_mode` ALL_ENABLED or SYSTEM_ONLY.
- A tap must be under ~0.5 s (longer is a long press, ignored). Pocket presses and the power-on press can send an "ok".
- Triple-tap in text mode means the button can no longer turn GPS on or off; use the app/CLI (`--set position.gps_mode ENABLED`) if it's ever found off.
- Windows only for the script (WMI for COM ports and the UF2 drive). The patch itself is portable.
- The Actions workflow is the compile proof; the Windows script's `pio run` and USB steps were logic-tested, not run on hardware by the author. Build failures stop the script before anything is flashed. A stalled UF2 copy leaves the device in the bootloader (drive still mounted) — just copy again; it can't brick.

MIT. You're flashing firmware you built yourself; no warranty.
