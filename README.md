[English](README.md) · [简体中文](README.zh-CN.md)

<p align="center">
  <img src="Resources/app_icon.png" width="128" height="128" alt="CellDock icon">
</p>

<h1 align="center">CellDock</h1>

Local automation: the optional [local call API](docs/LOCAL_CALL_API.md) lets
programs on this Mac query status, dial, answer, and hang up using CellDock's
existing call and audio pipeline. It is disabled by default and requires a token.

<p align="center">
  Use cellular network, SMS, and calls on your Mac.
</p>

<p align="center">
  <sub>Screenshots · click to view full size</sub>
</p>

| SMS | Calls |
| :---: | :---: |
| <a href="screenshot/1. sms.png"><img src="screenshot/1. sms.png" width="320" alt="SMS"></a> | <a href="screenshot/2. call.png"><img src="screenshot/2. call.png" width="320" alt="Calls"></a> |

| In-Call | In-Call |
| :---: | :---: |
| <a href="screenshot/2.1 calling.png"><img src="screenshot/2.1 calling.png" width="320" alt="In-Call"></a> | <a href="screenshot/2.2 calling.png"><img src="screenshot/2.2 calling.png" width="320" alt="In-Call"></a> |

| Recordings | Proxy |
| :---: | :---: |
| <a href="screenshot/3.records.png"><img src="screenshot/3.records.png" width="320" alt="Recordings"></a> | <a href="screenshot/4. proxy.png"><img src="screenshot/4. proxy.png" width="320" alt="Proxy"></a> |

| Device | Settings |
| :---: | :---: |
| <a href="screenshot/5. device.png"><img src="screenshot/5. device.png" width="320" alt="Device"></a> | <a href="screenshot/6. settings.png"><img src="screenshot/6. settings.png" width="320" alt="Settings"></a> |

| SMS Forwarding |
| :---: |
| <a href="screenshot/7. forwarding.png"><img src="screenshot/7. forwarding.png" width="320" alt="SMS Forwarding"></a> |

CellDock is a native macOS menu bar app supporting both **USB QDC507 cellular modules** and **wireless ZTE U60 Pro (MU5250) routers** (reached over Wi-Fi, USB NIC, or wired Ethernet via OpenUI's `zte-agent`). Once connected, you can use cellular data directly on your Mac — send and receive SMS, manage contacts, make calls, save call recordings, use VoWiFi, or share a module's cellular connection as a SOCKS5 proxy — no browser-based service or extra communication software required.

## Features

### Multi-Module, Wireless ZTE U60 Pro & Cellular Network

- Discovers and monitors multiple supported USB cellular modules at the same time alongside the wireless **ZTE U60 Pro (`.u60Wireless`)**, enabled by default.
- **Wireless U60 Pro dual-stack discovery**: automatically probes `http://[fd00:60::1]:9090` (IPv6 ULA) and `http://192.168.0.1:9090` (IPv4) with optional custom URL and `CELLDOCK_U60_URL` env override, stores router credentials in the macOS Keychain, and suppresses USB QDC507 first-launch onboarding when running purely wireless.
- **Instant Wi-Fi / network-switch disconnect & recovery**: observes `NWPathMonitor` and `SCDynamicStore` interface/route changes in real time; when you switch away from U60 Pro's Wi-Fi or turn Wi-Fi off, fast verification probes transition the session promptly to disconnected and reconnect cleanly upon return.
- **Relay priority & cellular-only throughput**: coordinates cellular mode changes with router `POST /api/voice/wan` (`prefer_cellular`) and macOS service order; recognizes router-side **`U60 Wired Relay` / `U60 Wi-Fi Relay`** priority; plots router cellular-only WAN speeds; and classifies Wi-Fi, USB, or wired Ethernet transport dynamically.
- Choose a separate module for calls and for data; only one module serves as the system's
  cellular-first egress at a time.
- Set each module to **Cellular First**, **Keep Connected**, or **Off**. Modules kept
  connected remain usable by bound SOCKS5 proxies but are not used as macOS's default
  network egress.
- Enabling automatically gives cellular priority over Wi-Fi; disabling restores the previous network order without affecting SMS or incoming calls.
- Each module remembers its cellular switch state; reconnecting a module restores its
  previous choice.
- Bounded automatic recovery when the ECM link, DHCP, or module restart misbehaves.
- Live display of carrier, IMS/VoLTE registration, network mode, signal strength, IP address, connection stage, plus remote U60 Pro network mode switching and read-only AT console.
- Optional real-time download/upload speeds in the menu bar (fixed width, two lines),
  off by default.

### SOCKS5 Proxy & VoWiFi

- The network tools window provides **`Proxy / VoWiFi`** segmented tabs:
  - **SOCKS5 Proxy**: create a separate SOCKS5 proxy per module so apps or LAN devices can select a specific cellular egress, listen on localhost or LAN (auto-assigned from `1080`), with optional or required (LAN) Keychain-backed authentication.
  - **VoWiFi**: integrates [`vowifi-go`](ThirdParty/vowifi-go/README.md) and the privileged helper for Wi-Fi Calling control over selected egress interfaces or upstream proxies.
- Each proxy starts and stops independently and reports connection count and status such as
  module offline, cellular off, link down, or port in use.
- Proxies bind to a stable module identity and re-resolve the network interface after the
  module is reinserted.

> A LAN proxy exposes the cellular egress to other devices on the same network. Use a
> strong password and make sure your firewall and network are trustworthy.

### SMS

- Receive SMS in the background with macOS notifications; for ZTE U60 Pro, parses ZTE comma timezone timestamps, decodes multi-line UCS-2 Hex carrier replies, and deduplicates locally sent router echoes.
- View full threads by conversation; copy text, reply, or compose new messages. Unread bubbles on an actively viewed conversation clear automatically on arrival/activation and sync to the router using numeric `u64` IDs (`/api/sms/read`, `/api/sms/delete`).
- Send Chinese text and long (concatenated) messages.
- Auto-detects verification codes; click to copy and mark as read.
- Messages are tagged with their source module; choose which available module sends each
  message.
- Deleted messages no longer appear in CellDock; if a message is still stored on the module,
  CellDock also tries to clear it.
- Optionally auto-delete verification-code messages 30 minutes after they are read.
- Forward incoming SMS to Bark, a Feishu custom bot, or a DingTalk custom bot (Settings →
  Cellular & Communications → SMS Forwarding), with per-channel enable toggles and a
  "Send Test" button. Endpoints and signing secrets are stored in the macOS Keychain.

### Calls & Recording

- Dial, answer, reject, mute, and hang up; ZTE U60 Pro bridges 8 kHz PCMU audio bidirectionally over UDP `:9091` (`U60A` framing) to your Mac's microphone and speakers.
- For U60 Pro: instant optimistic dialing state, in-call audio bridge recovery, post-hangup bounce suppression, serialized rapid hangup-to-redial waiting for `AT+CHUP`, and fast carrier-reject disarming.
- Incoming calls show a notification and floating window with Answer and Decline buttons.
- In-call keypad for navigating automated phone menus.
- Keeps recent and missed calls, noting which module was used.
- Manual and user-confirmed automatic recording captures both parties and saves as M4A.
- The recording library offers waveforms, playback, seeking, speed control, volume, rename,
  export, and Reveal in Finder.

> Before recording a call, get consent from all participants and follow local laws.

### SIM, eSIM & Contacts

- View SIM status, ICCID, IMSI, own number, carrier, network mode, and signal information.
- Configure per module whether it accepts incoming calls; operations that require a module
  restart are clearly flagged.
- Auto-detects physical SIM and eUICC.
- On supported eUICCs, view the EID and profiles; download, enable, disable, rename, or
  delete eSIM profiles.
- Reads the macOS Contacts database to match names on SMS and calls.
- Create, edit, delete contacts and manage contact groups in CellDock.

### Menu Bar, Sound & Interface

- Hot-plug USB modules and automatic U60 Pro wireless session connect/disconnect without restarting the app.
- The menu bar icon renders via a fixed-frame canvas showing calls, missed calls, unread SMS, active data module, or callable status; click once to open the panel and click the icon again to hide it, and closed windows/panels unload their hosting views to keep idle CPU and WindowServer overhead low.
- The menu bar panel lists unread SMS and missed calls per module and automatically hides
  empty sections.
- Customizable SMS sound and ringtone; defaults are `bleeps.wav` and `ring.mp3`.
- Simplified Chinese, English, 日本語, and Français, switchable instantly in Settings.
- Follows system, light, and dark themes.
- Presentation privacy mode hides contacts, numbers, message bodies, verification codes,
  and recording titles.
- Open a standard main window; closing it keeps the app running in the menu bar.
- Optionally hide the menu bar icon when no module is connected.
- Optionally launch at login, off by default.
- Built-in stable and beta update channels with automatic or manual update checks.

## Acknowledgments

Special thanks to the [moluncn/mavo](https://github.com/moluncn/mavo) project. CellDock
draws on mavo for its interface and feature design; we are grateful for the original
author's open-source work.

## Disclaimer

- CellDock is provided "as is", without any express or implied warranty. The author makes
  no guarantees about its suitability or performance for any particular purpose.
- The app modifies macOS network configuration (for example, making cellular the priority
  egress and installing a network helper), which may affect existing network connections.
  Make sure you understand these features before use.
- The availability of cellular data, SMS, calls, and eSIM features depends on module
  firmware, SIM card, carrier, and local network conditions. The author does not guarantee
  their availability or performance in every environment.
- Sharing a cellular connection to LAN devices through the SOCKS5 proxy exposes that egress
  to other devices on the same network. Assess the security risks yourself and configure
  authentication properly.
- Get consent from call participants before recording and follow local laws; also follow
  your carrier's terms of service when using features such as connection sharing.
- The author is not liable for any direct or indirect loss caused by using or being unable
  to use this software.

## License

CellDock's application code is licensed under a [non-commercial license](LICENSE): free to
use, modify, and distribute for personal and non-commercial purposes. **Any form of
commercial use is prohibited**; commercial use requires separate written authorization from
the author. Third-party components and their licenses are listed in
[THIRD_PARTY_NOTICES.md](docs/THIRD_PARTY_NOTICES.md).
