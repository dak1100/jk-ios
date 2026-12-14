# Jeep Key (iOS)

iPhone app for the Jeep WCM emulator key pod (DWM3001CDK running QANI-based firmware).
Version 0.1 is a bench test app: it finds the pod, bonds with it, starts UWB ranging
(background-capable) and shows a connection monitor. Lock / Unlock / Start buttons are
shown and grey out when the pod is out of range, but do not send commands yet.

## How it is built (no Mac needed)

* The Xcode project is generated from `project.yml` by [XcodeGen](https://github.com/yonaskolb/XcodeGen).
* GitHub Actions (`.github/workflows/build.yml`) builds an **unsigned** `.ipa` on a macOS runner
  for every push to `main`, and uploads it as a run artifact (`JeepKey-ipa-<run>`).
* You sign and install it from Linux with [Impactor](https://github.com/khcrysalis/impactor)
  using a free Apple ID. Free-account installs expire after 7 days: re-install to renew.

## Install on the iPhone from Linux

1. Install `usbmuxd` and `libimobiledevice-utils` (Debian/Ubuntu: `sudo apt install usbmuxd libimobiledevice-utils`).
2. Install Impactor (Flathub: `flatpak install flathub dev.khcrysalis.PlumeImpactor`, or a release from GitHub).
3. Plug the iPhone in by USB, unlock it and tap **Trust**. `idevice_id -l` should print its UDID.
4. Download the latest `JeepKey-ipa-<run>` artifact from the repo's **Actions** tab and unzip it.
5. In Impactor, sign in with your Apple ID, choose the `.ipa` and install.
6. On the iPhone: Settings > General > VPN & Device Management > your Apple ID > **Trust**.
   iOS 16+ also needs Settings > Privacy & Security > **Developer Mode** on (the phone restarts).

## Live logs

```
idevicesyslog -m JeepKey
```

The app also shows its last 60 log lines at the bottom of the screen.

## Bench test (v0.1)

1. Force-quit the Qorvo NI / NI Background apps first: the pod serves only one phone app at a time.
2. Open Jeep Key. Allow Bluetooth, then tap **Pair** when iOS asks (first time only;
   if the phone was already paired by the Qorvo app, the bond is reused).
3. Allow Nearby Interaction when asked. Distance should update within a few seconds.
4. Lock the phone and walk away and back. The pod's UART `0C2` lines show whether ranging continued.

If you remove the pod in iOS Settings > Bluetooth, the pod still holds the old bond:
erase only its Peer Manager pages (never a full chip erase, which wipes UWB calibration).

## Pod BLE protocol (from the pod firmware)

| Item | Value |
| --- | --- |
| QNIS service | `2E938FD0-6A61-11ED-A1EB-0242AC120002` (advertised) |
| RX (phone writes) | `2E93998A-6A61-11ED-A1EB-0242AC120002` |
| TX (pod notifies) | `2E939AF2-6A61-11ED-A1EB-0242AC120002` |
| ANIS service | `48FE3E40-0817-4BB2-8633-3073689C2DBA` |
| ACD characteristic | `95E8D9D5-D8EF-4721-9A4E-807375F53328` (encrypted read) |

Messages: `0x0A` init -> pod `0x01` + accessory config data; phone `0x0B` + Apple shareable
config -> pod `0x02` started; `0x0C` stop -> `0x03`; pod `0x2F` bubble notify; pod `0x30` own range `[dist_cm u16 LE][rssi i8][seq u8]` (needs pod firmware support; 0 cm ignored).
Max 97 bytes per packet. Bonding is Just Works.
