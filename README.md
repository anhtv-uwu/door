# OurLock — IoT Door Lock

[![Build and deploy web](https://github.com/anhtv-uwu/door/actions/workflows/pages.yml/badge.svg)](https://github.com/anhtv-uwu/door/actions/workflows/pages.yml)

OurLock is an experimental, local-first companion app for BLE IoT
door locks. It runs on Android, iOS, and the web from a single
Flutter codebase, with no account and no application backend.

**Live web build:** <https://anhtv-uwu.github.io/door/>

> **Project scope:** OurLock is a personal, non-commercial research
> project. It is not affiliated with, sponsored by, or endorsed by
> any lock manufacturer. Use it only with devices you own and are
> authorized to administer.

## Screenshots

<p>
  <img src="docs/screenshots/02-home.png" width="250" alt="Home screen with saved lock and BLE scan">
  <img src="docs/screenshots/05-lock.png" width="250" alt="Lock controls and management options">
  <img src="docs/screenshots/04-pairing.png" width="250" alt="Guided pairing flow">
  <img src="docs/screenshots/07-share.png" width="250" alt="Encrypted lock transfer">
</p>

Additional screenshots are available in
[`docs/screenshots/`](docs/screenshots/).

## Features

- Discover nearby locks with live signal strength.
- Pair a reset lock through a guided checklist and set a new
  Master PIN.
- Lock, unlock, and read the lock/door state when reported.
- Change the Master PIN.
- Manage RFID cards by tapping them on the lock, reading a UID with
  phone NFC where supported, or entering the UID manually.
- Import shared credentials, link an address-only legacy record to
  a discovered device, or enter an admin key and password manually.
- Transfer administrative access with short-lived encrypted
  `OURLOCK2` tokens.
- Download activity-log pages, retain them in the encrypted local
  archive, and decode recognized formats into a local timeline.
- Read the firmware version reported by the lock.
- Rename, forget, or unpair a lock.

## How it works

The application is split into four layers:

| Layer | Responsibility |
| --- | --- |
| `lib/core/` | CBOR, GATT framing, P-256 ECDH, AES-CCM, the lock protocol, sharing tokens, and activity-log decoding |
| `lib/platform/` | BLE, vault, NFC, biometrics, sharing, and settings bridges for each platform |
| `lib/data/` | Lock records, credential persistence, and app-facing operations |
| `lib/ui/` | Material 3 interface, theme, flows, and state presentation |

Protocol work stays in portable Dart. Native Kotlin and Swift code
is limited to operating-system BLE, secure storage, NFC, biometrics,
and platform integration. The web build uses Web Bluetooth through
a small JavaScript bridge in [`web/ourlock_web.js`](web/ourlock_web.js).

## Credential storage

The physical lock retains its own pairing state, PINs, and cards.
OurLock stores the administrative credentials needed for later BLE
sessions:

| Platform | Storage |
| --- | --- |
| Android | AES-256-GCM ciphertext sealed by a non-exportable Android Keystore key |
| iOS | Device-only, non-synchronizing Keychain items |
| Web | AES-256-GCM ciphertext in `localStorage`, unlocked by a passkey-derived key or a scrypt-derived passphrase key |

On Android, the application does not request the `INTERNET`
permission. On the web, the decryption key exists only in page
memory after unlock. Clearing browser site data permanently
removes the web vault, so keep an `OURLOCK2` backup.

### Sharing and manual entry

`OURLOCK2` transfers are encrypted with scrypt and AES-256-GCM,
expire after 15 minutes, and use a one-time transfer code that
should travel separately from the token. Both devices display a
short SHA-256 fingerprint for comparison before the imported key is
trusted.

Older plaintext version-1 tokens can still be imported after an
explicit warning. Some contain only a MAC address and no Bluetooth
name. Android can use that address directly; Web Bluetooth and iOS
cannot. On those platforms, scan once, select the physical lock,
and use **Link** to bind it to the imported record. The same flow
also offers manual hex entry for a 16-byte admin key and password.
Existing records can be corrected from **Lock settings → Edit
admin credentials**.

If a web-vault passphrase or passkey is no longer available, the
unlock screen provides **Reset vault**. It requires typing
`RESET`, permanently deletes the credentials stored in that
browser, and returns to vault setup without changing the physical
lock.

## Activity logs

Downloaded log pages are archived in the encrypted vault before
decoding. The decoder handles recognized plaintext/fixed-record
layouts and authenticated AES-CCM containers that can be opened
with credentials already saved for that lock. Decoded events are
shown in a filterable timeline with sensitive PIN values redacted.

Some firmware stores its history as a sealed blob per page. The
lock maker's own app does not decode those blobs on the phone: it
uploads each page to the maker's cloud, which is the only decoder,
and reads the timeline back from the server. OurLock has no
account and no cloud, so it cannot reproduce that hosted decode.
For those locks it does not invent events: it downloads every page
in one session (keeping pages already received if the link drops
mid-download), archives them with the lock-reported entry-id
ranges, shows diagnostics such as byte count, entropy, and
SHA-256, supports pasted-hex inspection, and exports pages as hex
or Base64 for use elsewhere.

## Getting started

Requirements:

- Flutter 3.50.2 or a compatible stable release
- JDK 17+ and Android SDK 36 for Android builds
- macOS and Xcode for iOS builds

```bash
flutter pub get
flutter run
```

Release builds:

```bash
flutter build apk        # Android APK
flutter build appbundle  # Android App Bundle
flutter build ios        # iOS (macOS only)
flutter build web        # Static web bundle
```

### Android

- Display name: **OurLock**
- Application ID: `com.ourlock.app`
- Minimum SDK: 26 (Android 8+)
- Optional release signing is read from `android/key.properties`;
  without it, the local debug key is used.

### iOS

Open `ios/Runner.xcworkspace`, select your development team, and
build as usual. The bundle ID is `com.ourlock.app`. Bluetooth, NFC,
and Face ID usage descriptions are already declared. Enable the
**Near Field Communication Tag Reading** capability in Xcode only
if phone-NFC card reading is required; manual UID entry remains
available. iOS does not expose Bluetooth MAC addresses, so devices
are identified by advertised name and the system-assigned UUID.

### Web and Bluefy

Serve `build/web/` from an HTTPS static host. Web Bluetooth
requires a secure context and a user gesture:

- Chrome and Edge are supported on Android, Windows, macOS, and
  ChromeOS.
- Safari and Chrome on iOS do not provide Web Bluetooth because
  both use WebKit; open the same HTTPS URL in **Bluefy** on iPhone.
- The browser picker must be used once per page session before a
  lock can be connected.
- Bluefy may not provide passkeys; use a vault passphrase there.

For a project-site deployment, build with the repository path:

```bash
flutter build web --release --base-href /<repository>/
```

The workflow in [`.github/workflows/pages.yml`](.github/workflows/pages.yml)
runs analysis and tests on every push to `main`, builds the web
bundle, and deploys it to GitHub Pages. Set the repository Pages
source to **GitHub Actions**; generated files do not need to be
committed.

## Development

```bash
flutter analyze
flutter test
```

Regenerate the phone-size screenshots with:

```bash
OURLOCK_SCREENSHOTS=1 flutter test --update-goldens test/screenshots_test.dart
```

The visual system uses navy (`#0F172A`), royal blue (`#1E3A8A`),
and emerald (`#047857` / `#34D399`), with bundled Lexend headings
and Source Sans 3 body text. Theme tokens live in
[`lib/ui/theme.dart`](lib/ui/theme.dart); the longer design
reference is [`design-system/ourlock/MASTER.md`](design-system/ourlock/MASTER.md).

## Project layout

```text
.
├── .github/workflows/   # CI and GitHub Pages deployment
├── android/             # Android host and Kotlin bridges
├── assets/fonts/        # Bundled Lexend and Source Sans 3
├── design-system/       # Visual design reference
├── docs/screenshots/    # Generated screenshots
├── ios/                 # iOS host and Swift bridges
├── lib/
│   ├── core/            # Protocol, crypto, CBOR, sharing, logs
│   ├── data/            # Repository and application services
│   ├── platform/        # BLE, vault, and system abstractions
│   └── ui/              # Screens, theme, and app state
├── test/                # Unit, widget, and golden tests
└── web/                 # Web entry point and Bluetooth helper
```

## Known limitations

- This is experimental software and is not certified for
  safety-critical access control.
- The app reads a firmware version but does not download or
  install firmware.
- Safari and Chrome on iOS cannot use the web build for BLE
  control; use the native iOS build or Bluefy.
- Web-vault data is bound to one browser origin. Changing domain,
  browser, or site data requires re-importing credentials.
- Undocumented activity-log containers may remain unreadable until
  their format and key derivation are identified.

## Safety

Work only on locks and devices you own. Keep the door open and a
physical key available while pairing, resetting, changing a PIN,
or removing batteries. Change factory credentials after pairing,
revoke access you no longer control, and store an `OURLOCK2`
backup separately from the phone or browser that holds the vault.

## Project status

OurLock is a personal, non-commercial experiment provided for
technical study and use with one's own hardware.
