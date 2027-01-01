# How DeskLink works

One app runs on both Macs, in one of two roles (`MacRole`):

- **Main Mac** (`ReceiverController`): creates a virtual display, captures and encodes it, and injects the input it receives.
- **Companion** (`ClientController`): shows that display full screen, and captures its own keyboard and trackpad to send them.

`AppModel` owns both controllers, the window, the menu, and the global shortcuts. Controllers run on the main queue; capture, encoding, and audio have queues of their own. Never block the main queue while waiting for the network or a display.

| Folder | Contents |
| --- | --- |
| `DeskLink/App`, `UI` | Launch, role, window, menu, welcome screen |
| `DeskLink/Controllers` | The session on each side |
| `DeskLink/Networking` | Bonjour, TLS, messages, queues, recovery, wake |
| `DeskLink/Input` | Capture and injection with Core Graphics |
| `DeskLink/Video` | Virtual display, capture, encoding, presentation |
| `DeskLink/Audio`, `AudioDriver` | Microphone capture and transport; the virtual device |
| `DeskLink/Camera` | Camera capture, transport, and delivery to a virtual camera |
| `DeskLink/Update` | Checking for, verifying, and installing new versions |
| `DeskLink/Support` | Settings, pairing, permissions, sleep, log, crash recovery |

## Connection

- The main Mac listens on TCP port **45831** and announces `_desklink._tcp` with Bonjour. Thunderbolt comes first, then Ethernet, then Wi‑Fi.
- Each message is a four-byte big-endian length, a one-byte type (`WireKind`), and its content, up to 16 MiB. Input, video, audio, and control share one connection.
- The protocol version is **7**. Optional fields in `hello` and its acknowledgement announce newer features. Older versions close the connection on an unknown message type, so send new types only when both sides announced them.
- A ping every 2 s; more than 8 s of silence ends the connection. The companion gives the keyboard back at once and tries again. The main Mac keeps the display for 30 s, so windows stay where they were.
- Pairing is in `Networking/Pairing.swift` (messages) and `Networking/CPace.swift` (mathematics). What it protects, and its limits, are in [SECURITY.md](../SECURITY.md).

`PeerConnection` sends everything through one queue. Each message has an order: drags may be merged with the one still waiting; receipts, pings, and audio may pass a waiting drag; camera frames go only when nothing else waits; keys and buttons never change places.

**Cable and Wi‑Fi.** When the saved cable is missing, `ClientController` uses the same Mac over Wi‑Fi and keeps the cable as the saved choice. When it is back, the companion proves that the same main Mac answers through it, waits until nobody is typing or dragging, and moves the session.

## Video

- The display comes from `CGVirtualDisplay`, a **private** macOS class reached through `VirtualDisplayBridge.m`. A macOS update may break it.
- ScreenCaptureKit captures it, VideoToolbox encodes it in hardware, and AVFoundation shows it.
- `VideoFlow` limits the frames in transit by the receipts of the companion, not by what TCP accepted. Without it, old frames pile up and the pointer lags.
- **Full resolution** uses a HiDPI display, sent as HEVC. One encoder can't sustain 120 frames per second at that size, so the image is split into two halves encoded in parallel and joined on the companion. A frame is shown only when both halves arrived.
- `captureFrameInterval` is slightly shorter than the exact interval. With the exact one, jitter skips updates and the rate drops.

## Input

- Events are captured and injected at the session level, not through a virtual HID device. Some system gestures are therefore not available.
- During a session the companion's pointer is hidden and locked. macOS ignores both requests while an app is in the background, without an error, so `LocalPointer.swift` checks the result from the events themselves.

## Sleep and wake

A Wake‑on‑LAN packet only causes a *dark wake*: the network is up, the screens are off, and the Mac sleeps again. The packet is followed by a connection with `hello.wake`, and the main Mac completes the wake with `IOPMAssertionDeclareUserActivity`. No virtual display is created before the Mac is fully awake.

Apps receive a masked hardware address (`02:00:00:00:00:00`) from `getifaddrs`. `WakeOnLAN` reads the real one with SystemConfiguration.

## Microphone and camera

- The microphone is sent as 48 kHz mono in 20 ms blocks to an audio driver, described in [AudioDriver/README.md](../AudioDriver/README.md).
- The camera is sent as H.264, at most two images in transit, and handed to a virtual camera from another app (`VirtualCameraModel.known`). A camera extension of our own needs a paid Apple account.
- Only the companion turns its camera on, and only after the main Mac reports that an app is using it.

## Updates

`Updater` decides, `UpdateInstaller` works in the running version, and `UpdateHelper` is the new version before it is installed.

1. `UpdateSource` asks for `releases/latest` and reads the version from the redirection. It never uses GitHub's API, which limits requests by address.
2. Each Mac downloads the package and checks that it is newer and carries the project's certificate (`UpdatePackage`). It then starts the new app as a helper, which checks again and copies itself beside the installed app. The file could change in between, so `GenuineProcess` checks the process too, and starts it without the permissions which macOS gives to the children of an app.
3. In a session, the Mac where the user clicked leads: `prepare` → `ready` → `install` → `installing`. Until `install`, anything that goes wrong leaves both Macs as they were.
4. The old app quits. The helper checks both apps once more, swaps them in one step (`renamex_np`), opens the new one, and waits for its confirmation. Without it, the helper swaps them back. Meanwhile it holds a lock (`Update.lock`), so a launch by anyone else, such as `FailureGuard`, knows that the previous version is still needed.

- **Keychain.** Without an Apple team, a Keychain item belongs to one exact build: the next version can't read it without the user's password. So the old version gives the keys to the new one (`KeyHandover`), which saves them again. Both ends check each other with the audit token which the kernel adds to Mach messages. If Keychain would ask about the main Mac's own key, the update is refused before anything changes.
- **A power failure** in the minute between the swap and the confirmation leaves the new version in place, with the previous one in `/Applications/.DeskLink-update.app`. The next normal launch removes it.
- **Old and new versions meet here.** A version in use today talks to one written years later: `UpdateMessage`, `UpdateOrder`, and the arguments and files in `UpdateHelper` may gain fields, but never lose or change them.
- An app built from source has another signature, so it only points to the download.

## Things which are easy to break

- **Replacing the app while it is open** makes macOS refuse to capture the screen until it is reopened. `AppRelocation` detects it, and `Tools/install.sh` quits first.
- **`FailureGuard`** reopens the app on the main Mac after a crash, because the companion may be its only keyboard. It works only from `/Applications`.
- **The role** changes only through `AppModel.choose(_:)`, never during a session.

## Logs

`~/Library/Logs/DeskLink/DeskLink.log`, in UTC. `Video rate` shows what was captured, encoded, sent, and how long delivery took. To show measurements over the companion's screen:

```sh
defaults write com.desklink.app showVideoDiagnostics -bool YES
```
