# Security

DeskLink controls a keyboard and pointer and carries a screen, a microphone, and a camera. Reports about its security are welcome.

## Reporting a problem

Please do not open a public issue. Use **Security → Report a vulnerability** on this repository. Only the latest release receives fixes.

## How a session is protected

- Every connection uses TLS 1.2 with a pre-shared key (`TLS_PSK_WITH_AES_128_GCM_SHA256`). A Mac without the key cannot connect.
- The first connection uses the six-digit code shown on the main Mac. After it, both Macs keep a random 32-byte key in the Keychain and the code is no longer used. A new code is created each time DeskLink is turned on.
- One companion at a time. The user can remove every paired companion in **Settings → Remove Access…**.
- The companion decides when its camera and microphone are on. A request for the camera is ignored unless sharing is on, allowed, and in an active session.

## Known weaknesses

- **First pairing.** The code has only a million possibilities and this cipher has no forward secrecy. Someone who records the network traffic of the *first* pairing can find the code offline, and with it the permanent key. Pair over a direct cable or a network you trust. If in doubt, choose **Remove Access…** and pair again over a cable.
- **One key per main Mac.** All of its companions share it, so access is removed for all of them together.
- **Local announcements.** While it is on, the main Mac announces its name, addresses, and an identifier on the local network with Bonjour.
- **Packages are not notarized.** Compare the download with the SHA-256 published in each release.
