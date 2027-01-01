<div align="center">

<img src="Docs/images/icon.png" width="112" alt="">

# DeskLink

**Turn your Mac laptop into an extra display, keyboard, and trackpad for your other Mac.**

[![Build](https://github.com/lucasmalaguti/DeskLink/actions/workflows/build.yml/badge.svg)](https://github.com/lucasmalaguti/DeskLink/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/lucasmalaguti/DeskLink)](https://github.com/lucasmalaguti/DeskLink/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

[Download](https://github.com/lucasmalaguti/DeskLink/releases/latest) · [Set up](#set-up) · [Known limits](#known-limits) · [Report a problem](https://github.com/lucasmalaguti/DeskLink/issues)

</div>

A Mac mini, Mac Studio, or Mac Pro has no screen, keyboard, or camera of its own. Your laptop has all of them. DeskLink lends them to the other Mac, over a cable or your local network, with no account and no server.

| The main Mac | The companion |
| :---: | :---: |
| <img src="Docs/images/main-mac.png" width="400" alt="DeskLink on the main Mac, showing its pairing code"> | <img src="Docs/images/companion.png" width="400" alt="DeskLink on the companion, ready to connect"> |

## Features

- **A real extra display**, not a copy of the screen, at up to 120 frames per second and full Retina resolution over a cable.
- **The laptop's keyboard and trackpad** control the main Mac, including scrolling and three-finger drag.
- **The laptop's microphone and camera**, in any call app on the main Mac. Both are optional and off by default.
- **Wakes the main Mac** from sleep with a key or click on the laptop.
- **Cable first, Wi‑Fi when needed.** Unplug the cable and the session continues over Wi‑Fi. Plug it in again and it goes back.
- **Lives in the menu bar**, with one shortcut to connect and disconnect.
- **Updates both Macs with one click**, and goes back by itself if the new version doesn't open.

## Requirements

- Two Macs with macOS 13 or later. So far, DeskLink has been used mainly on macOS 27.
- The same version of DeskLink on both.
- A Thunderbolt cable (recommended), Ethernet, or a shared Wi‑Fi network.

## Install

1. Download `DeskLink-x.y.z.zip` from [Releases](https://github.com/lucasmalaguti/DeskLink/releases/latest) on both Macs.
2. Open the ZIP and move **DeskLink** to **Applications**.
3. Open DeskLink. macOS says it can't verify the app, because DeskLink is not notarized by Apple. Choose **Done**.
4. In **System Settings → Privacy & Security**, scroll down and choose **Open Anyway**.

Versions installed by DeskLink itself don't need step 4 again. If you'd rather not trust a download, [build it yourself](#build-from-source).

## Set up

1. Choose **Main Mac** on the Mac you work on, and **Companion** on the laptop.
2. Allow the permissions shown in the window. macOS may ask you to reopen DeskLink.

   | | Main Mac | Companion |
   | --- | :---: | :---: |
   | Accessibility | ● | ● |
   | Screen Recording | ● | |
   | Input Monitoring | | ● |
   | Local Network, if asked | ● | ● |

   In macOS 27.3 and later, Accessibility is called **System & App Protection Override**. When macOS asks, choose **Override System Protections**, because the companion's keyboard and trackpad work in every app.

3. On the companion, pick your main Mac, type the six-digit code it shows, and choose **Connect**. Each companion needs a code only once.
4. On the main Mac, arrange the new display in **System Settings → Displays**.

From then on, the main Mac is ready as soon as you log in.

## Use

These shortcuts work on the companion, even with the window closed:

| Shortcut | What it does |
| --- | --- |
| <kbd>⌘</kbd><kbd>⌥</kbd><kbd>⇧</kbd><kbd>X</kbd> | Connects or disconnects. If the main Mac is asleep, wakes it first. |
| <kbd>⌘</kbd><kbd>⌥</kbd><kbd>⇧</kbd><kbd>P</kbd> | Pauses, so the keyboard and trackpad control the companion itself. |

Waking the main Mac needs **Wake for network access** in its System Settings → Energy, and both Macs on the same network.

<details>
<summary><b>Use the microphone</b></summary>

1. On the main Mac, open **Mic & Camera** and install the microphone component. It needs an administrator password and a restart. macOS may ask you to approve it in Privacy & Security, as it did for the app.
2. On the companion, turn on **Share this Mac's microphone**.
3. In your call app, choose **DeskLink Microphone**.

To remove it, delete `/Library/Audio/Plug-Ins/HAL/DeskLinkMicrophone.driver` and restart.

</details>

<details>
<summary><b>Use the camera</b></summary>

macOS only accepts a virtual camera from an approved extension, so DeskLink uses one from another app:

1. On the main Mac, install [TetherCam](https://github.com/Kanevry/tethercam/releases), open it once, and allow its camera in System Settings. It doesn't need to stay open.
2. On the companion, turn on **Share this Mac's camera**.
3. In your call app, choose **TetherCam**.

Without TetherCam, DeskLink uses the OBS virtual camera, which WhatsApp does not accept.

</details>

<details>
<summary><b>Update</b></summary>

When a new version is available, DeskLink says so in its window and menu. Choose **Update Both Macs** during a session, or **Update** to change only that Mac. Each Mac downloads the version and checks its certificate. They install it only when both are ready, and the session comes back in a few seconds. Permissions and pairing stay.

To stop the daily check, turn off **Settings → Check for updates every day**. **Check Now** still works.

**From 0.8.1 or earlier, by hand:** quit DeskLink on both Macs, then install the new version as above. If macOS asks for access to the Keychain, where DeskLink keeps the pairing, enter your Mac's password and choose **Always Allow**.

From 0.8.0, macOS also asks for the permissions one last time, because that version had no certificate. If one looks allowed but DeskLink still asks for it, remove DeskLink from that list in Privacy & Security and add it again.

</details>

## Privacy and security

- There is no account, server, or analytics. Your screen, input, sound, and camera go only to your other Mac.
- Once a day, DeskLink asks GitHub for the number of the latest version, and again every hour if GitHub doesn't answer. Like any website, GitHub sees your network address; nothing about you or your Macs is sent. You can turn this off in Settings.
- The camera turns on only while an app on the main Mac uses it. Audio and video are never recorded.
- Connections are encrypted with TLS, and the key is kept in each Mac's Keychain.
- Pairing resists someone who records the network or guesses codes: each code works once, and five wrong ones stop pairing. How it works, and its known weaknesses, are in [SECURITY.md](SECURITY.md).

## Known limits

- One companion at a time. Sound from the main Mac is not sent to the companion.
- Over Wi‑Fi, the pointer may stutter. A cable does not have this problem.
- Some system gestures, such as the Mission Control swipe, may not reach the main Mac.
- The extra display uses a private macOS interface, which a macOS update may break.
- DeskLink has been used with a desktop as the main Mac. With a laptop in that role, it may mistake Wi‑Fi for a cable.

## Build from source

You need Xcode 27. No Apple account is required.

```sh
git clone https://github.com/lucasmalaguti/DeskLink.git
cd DeskLink
open DeskLink.xcodeproj
```

Run the **DeskLink** scheme. macOS asks for the permissions again after each build, unless you set your own team: see [Config/Signing.xcconfig](Config/Signing.xcconfig).

[CONTRIBUTING.md](CONTRIBUTING.md) explains the tests, and [Docs/ARCHITECTURE.md](Docs/ARCHITECTURE.md) how DeskLink works.

## License

[MIT](LICENSE). DeskLink is an independent project, not affiliated with Apple, TetherCam, or OBS.
