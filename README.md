<p align="center">
  <img src="design/brand/d1-plus/Mote-D1plus-iPhone.svg" width="88" height="88" alt="Mote logo">
</p>

<h1 align="center">Mote</h1>

<p align="center">
  <strong>Use your Mac the way you use your phone.</strong><br>
  Tap, swipe, scroll, and type just like you would in a mobile app.<br>
  Your Mac runs everything. Mote makes it feel natural on your phone.
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#your-first-session">First steps</a> ·
  <a href="#design-preview">Design</a> ·
  <a href="#how-mote-connects">Network</a> ·
  <a href="#self-host-a-relay">Relay</a> ·
  <a href="#license">Apache-2.0</a>
</p>

![A phone focuses on the main pane of a Mac note. Checking off the camera on the phone updates the same list on the Mac.](docs/assets/mote.svg)

Mote keeps your apps running on your Mac and puts their windows within thumb’s reach. Read a note, jump back to the list to pick another, or zoom out to see the whole window. Use **Terminal** to run a command and **Files** to browse your Mac.

Build the [macOS host](#mac) and [iPhone client](#iphone) from source. **Android is in development.**

## Install

You'll need an Apple silicon Mac running **macOS 14.2 or later** and an iPhone running **iOS 17 or later**. Start with both devices on the same Wi-Fi. The default setup works without a server of your own.

On the Mac, install [Xcode](https://developer.apple.com/xcode/) with iOS support, open it once to finish setup, and install stable Rust with [rustup](https://rustup.rs/). Get the source and run the remaining commands from the repository root.

```sh
git clone https://github.com/thunguo/Mote.git
cd Mote
```

### Mac

Build the host and launch the menu bar app.

```sh
./scripts/build-rust-macos.sh release
./scripts/build-mac-host.sh release
./scripts/bundle-mac-host.sh
open dist/macos/Mote.app
```

1. Click **Mote** in the menu bar and open **Settings → General**.
2. In **System Settings → Privacy & Security**, grant Mote **Screen Recording** for video and **Accessibility** for clicks and typing. On some macOS versions the recording permission is called **Screen & System Audio Recording**.
3. Allow **Local Network** access if prompted. Quit and reopen Mote if macOS requests it. Check that both permissions show **Granted** in Mote.

Use the same `Mote.app` bundle for everyday use. The bundler uses an available signing identity or falls back to ad hoc signing. After an ad hoc rebuild, macOS may ask for permissions again.

### iPhone

Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) with [Homebrew](https://brew.sh/), then build the device library and generate the Xcode project.

```sh
brew install xcodegen
rustup target add aarch64-apple-ios
./scripts/build-rust-ios.sh --device-only
(cd apps/ios && xcodegen generate && open MoteIOS.xcodeproj)
```

1. Connect your unlocked iPhone to the Mac and trust the computer. Follow Apple's [Developer Mode instructions](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) if prompted.
2. In Xcode, select the **MoteIOS** target and open **Signing & Capabilities**. Enable automatic signing, choose your own team and set a unique bundle identifier. Regenerating the project restores the values in [project.yml](apps/ios/project.yml).
3. Select your iPhone as the run destination and press **⌘R**. Xcode [installs and launches the app](https://developer.apple.com/documentation/xcode/running-your-app-in-simulator-or-on-a-device). Allow local network access when requested.

## Your first session

1. **Pair.** On the Mac, choose **Mote → Pair Device**. On the iPhone, tap **Scan pairing code**, allow camera access and scan the QR code. If you can't use the camera, choose **Copy Code** on the Mac and **Paste pairing details manually** on the phone.
2. **Open a window.** Try opening a note on the Mac. In **Apps** on your phone, tap its window title. To launch an app that isn't open yet, tap its icon in **Mac Dock**.
3. **Focus on the note.** When Mote detects multiple panes, tap the main pane in the bottom bar. Tap **Window** to see the full window and title bar. Tap the title at the top to switch windows.
4. **Pick up where you left off.** Return to **Apps**. **Continue** appears when Mote can still identify a window you visited. On later connections, select your saved Mac.

> Pair only devices you trust. The pairing code is short-lived and single-use. Keep it private. A paired phone can control your Mac, access files and run commands.

| To do this | On your iPhone |
| --- | --- |
| Click or right-click | Tap with one finger or tap with two fingers. |
| Hit a small target | Touch and hold, adjust your aim with the magnifier, then lift. |
| Scroll a document | Swipe with one finger over the content. |
| Move or zoom the view | Drag with two fingers or pinch. The Mac window keeps its size. |
| Type | Tap a text field. If the keyboard stays hidden, tap the keyboard icon in the toolbar. |
| Correct a pane boundary | Open **Layout and Controls → Edit Columns**, drag the dividers and select a default area. |

**Fit Portrait** changes the actual window on your Mac. Choose **Restore Original Mac Size** to undo the resize. For a closer look on the phone alone, pinch to zoom.

### Session controls

Tap the connection badge in **Apps** to open connection settings.

- **Clipboard** — Auto-sync starts off. You can paste manually or enable syncing and choose which direction new text and images travel.
- **Privacy Curtain** — Wait for the Mac to confirm that its displays are covered. To lift the curtain locally, press **Control + Option + Command + Esc** on the Mac.
- **Device access** — Open **Settings → Devices** on the Mac. **Disconnect** ends the connection but keeps the phone trusted, so it may reconnect. To remove access, choose **Revoke Trust** and confirm **Revoke & End** if the phone is online. It will need to pair again.

## Design preview

<p align="center">
  <img src="docs/assets/ios-apps.png" width="31%" alt="iPhone Apps tab with Continue, open windows and the Mac Dock">
  <img src="docs/assets/ios-window.png" width="31%" alt="iPhone focused on a note with Window, Sidebar, List and Main controls">
  <img src="docs/assets/android-terminal.png" width="31.7%" alt="Android terminal design with a command field and bottom navigation">
</p>

[iPhone Apps](docs/assets/ios-apps.png) · [Window](docs/assets/ios-window.png) · [Android Terminal](docs/assets/android-terminal.png)

These mockups use sample data. The Android design, launcher assets and Kotlin binding generation are in place. The native app is still in development.

<p align="center">
  <img src="docs/assets/mac-menu.png" width="39%" alt="Mac menu showing the connected phone, shared window, privacy curtain and pairing controls">
  <img src="docs/assets/mac-settings.png" width="50.6%" alt="General settings for Mac sleep, window restoration and permissions">
</p>

Use the [Mac menu bar](docs/assets/mac-menu.png) to check the active phone and shared window or pair a device. In [General settings](docs/assets/mac-settings.png), choose when Mote should restore windows after you disconnect.

## How Mote connects

![Pair by QR code, discover a route and exchange input, video and audio over encrypted QUIC. Solid lines show direct IP and iroh relays. The dashed route shows the planned Mote Home node.](docs/assets/network.svg)

**Finding the Mac.** The QR code gives the phone a one-time pairing token and the Mac’s connection details. On later visits, the devices use their saved identities. When the network policy permits, local mDNS and internet discovery help them find reachable addresses.

**Choosing a route.** [iroh](https://docs.iroh.computer/add-a-relay) can start a connection through a relay and switch to direct IP when a path becomes available. The route can change without changing which Mac you trust.

- **Direct IP** is the preferred path. It can cross the internet or stay on your local network.
- **Relay** means traffic goes through an eligible public or self-hosted relay. A Mac can be connected to a relay while your session uses direct IP.
- **Mote Home** is in the design stage. The plan is to pair an always-on Raspberry Pi, NAS, Mac mini or home server by scanning a code. When direct IP fails, Mote would try the home node before an eligible cloud relay. A Mac mini could host both roles. There is no Mote Home installer yet.

**Inside the session.** The phone sends taps, scrolls and keystrokes. The Mac sends back video and optional audio. Session control and window updates use separate streams from the media, all inside the same end-to-end encrypted QUIC connection. Relays forward ciphertext and can observe traffic timing and volume.

## Self-host a relay

A standard iroh relay works today. Use it if you want to choose where relayed traffic goes. Hosting one is optional, and a relay never needs permission to control the Mac.

### 1. Set up the server

This example uses **iroh-relay 1.7.0**, matching [Cargo.lock](Cargo.lock). Start with a server reachable by both devices, a DNS name pointing to its IPv4 address and a trusted TLS certificate for that name. Allow **TCP 8443** for HTTPS and **UDP 7842** for optional QUIC address discovery on the relay server. The Mac host needs no port forwarding.

<details>
<summary><strong>Install the relay, restrict access and test HTTPS</strong></summary>

On the server, use a non-root account with a current stable Rust toolchain and a native build toolchain.

```sh
cargo install iroh-relay --version 1.7.0 --locked --features server --bin iroh-relay
```

Pair the phone first using a network policy you trust. In the Mac app, open **Settings → Network → Endpoint ID** and click **Copy**. In **Settings → Devices**, hover over the paired phone's name to see its full endpoint ID. Use both public IDs in the [server allowlist](https://github.com/n0-computer/iroh/blob/main/iroh-relay/README.md#access-control). Keep device private keys on their devices.

Create `relay.toml` on the server. Replace the hostname, both IDs and certificate paths. The service account needs read access to the PEM files. Keep the private key restricted to that account and the certificate manager.

```toml
relay_urls = ["https://relay.example.com:8443/"]
access.allowlist = ["MAC_ENDPOINT_ID", "IPHONE_ENDPOINT_ID"]
http_bind_addr = "127.0.0.1:8080"
enable_metrics = false
enable_quic_addr_discovery = true

[tls]
cert_mode = "Manual"
https_bind_addr = "0.0.0.0:8443"
quic_bind_addr = "0.0.0.0:7842"
manual_cert_path = "/etc/iroh-relay/fullchain.pem"
manual_key_path = "/etc/iroh-relay/privkey.pem"
```

Start the server from the directory containing the file. Check the path first because the upstream server can fall back to defaults if the file is missing.

```sh
test -s "$PWD/relay.toml" && iroh-relay --config-path "$PWD/relay.toml"
```

From another machine, substitute your hostname and check that the HTTPS endpoint responds.

```sh
curl --fail --silent --show-error --output /dev/null --write-out '%{http_code}\n' \
  https://relay.example.com:8443/ping
```

A successful HTTP response confirms reachability and TLS. Test the actual session separately. For continuous operation, run the same command under a service manager with an absolute config path, arrange certificate renewal and restart the relay after renewal. If UDP 7842 is unavailable, set `enable_quic_addr_discovery = false` and expose only TCP 8443.

</details>

### 2. Configure both devices

- **Mac** — Open **Settings → Network → Relay settings**.
- **iPhone** — Tap the network icon on the pairing screen. If already connected, tap the connection badge in **Apps** and choose **Network and relays**.

Pick matching policies and enter the same base URL, such as `https://relay.example.com:8443/`. Save on both devices and reconnect.

| Mac | iPhone | Eligible relays |
| --- | --- | --- |
| Built-in | Default | Public relays. No custom URL needed. |
| Allow public | Custom and public | Your list and public relays. A public relay may be selected first. |
| Private only | Private only | Only the listed relays. Direct IP stays available. Public discovery and mDNS are off. |

Separate multiple URLs with commas or newlines. Omit credentials, query strings and fragments. **Private only** restricts the relays your devices may use. The server allowlist controls who may use your relay.

### 3. Verify the route

Try the phone on cellular with the Mac on Wi-Fi. Open a window and check the connection badge while scrolling. With **Private only** and a single configured URL, **Relay** indicates that your relay is carrying the session. **Direct IP** means the devices found a direct path. Switching networks alone doesn't guarantee relay use.

If reconnecting fails, check the URL, certificate, port and both endpoint IDs. After a relay address change, try a fresh pairing code. The [relay policy code](crates/mote-core/src/relay.rs) shows how Mote filters candidates.

## Development

The [Mac host](apps/mac-host) captures windows with ScreenCaptureKit and encodes video with VideoToolbox. The [iPhone client](apps/ios) renders the stream with Metal. A [shared Rust core](crates/mote-core) handles pairing, transport and rate control. [UniFFI](crates/mote-ffi) generates Swift and Kotlin bindings. The [protocol](proto/mote.proto) builds with `protox` and needs no system `protoc`.

<details>
<summary>Run tests, benchmark the video pipeline or build for the simulator</summary>

```sh
cargo test --workspace
./scripts/test-interactions.sh

# Build and run the Mac video loopback benchmark.
./scripts/build-rust-macos.sh debug
./scripts/build-mac-host.sh debug
./apps/mac-host/.build/direct/MoteBenchmark

# Include the Apple silicon simulator alongside the iPhone device library.
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
./scripts/build-rust-ios.sh
(cd apps/ios && xcodegen generate && open MoteIOS.xcodeproj)
```

</details>

[Wire format](crates/mote-proto/src/frame.rs) · [Transport](crates/mote-core/src/transport.rs) · [Interaction tests](tests) · [Brand assets](design/brand/d1-plus)

## License

Unless otherwise stated, Mote's original code, documentation and artwork in this repository are licensed under the [Apache License, Version 2.0](LICENSE). Third-party materials retain their own licenses. Section 6 covers the limits on trademark use.

[Attribution](NOTICE) · [Using and distributing Mote](docs/licensing.md) · [中文授权说明](docs/licensing.md#中文说明)
