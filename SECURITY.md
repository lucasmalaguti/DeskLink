# Security

DeskLink controls a keyboard and pointer and carries a screen, a microphone, and a camera. Reports about its security are welcome.

## Reporting a problem

Please do not open a public issue. Use **Security → Report a vulnerability** on this repository. Only the latest release receives fixes.

## How a session is protected

- Every connection uses TLS 1.2 with a pre-shared key (`TLS_PSK_WITH_AES_128_GCM_SHA256`). A Mac without the key cannot connect.
- The key is random, has 32 bytes, and stays in each Mac's Keychain. A companion receives it once, by pairing.
- **Pairing** uses the six-digit code shown on the main Mac and [CPace](https://datatracker.ietf.org/doc/draft-irtf-cfrg-cpace/) (X25519, SHA-512, with key confirmation), a protocol made for short codes:
  - Recording the network doesn't help: the code can't be tested against the recording, and knowing the code later doesn't open it.
  - Taking part in it, or standing between the two Macs, gives one guess in a million per try. Both Macs must prove that they know the code.
  - Each code pairs one companion. After five wrong codes, pairing stops until someone at the main Mac asks for a new one; restarting the Mac is not enough. Paired companions still connect.
- Before a Mac proves that it has the key, the main Mac accepts only short pairing and connection messages from it.
- One companion at a time. The user can remove every paired companion in **Settings → Remove Access…**.
- The companion decides when its camera and microphone are on. A request for the camera is ignored unless sharing is on, allowed, and in an active session.

## How an update is protected

- DeskLink reads the number of the latest version from this repository, over HTTPS, and installs nothing until someone chooses to. A paired Mac can ask the other one to update during a session, but only by naming a version: each Mac downloads and checks its own copy.
- An update must be newer, intact, and signed with the project's certificate. The certificate is written in the app, so changing the release on GitHub, or its SHA-256, is not enough.
- It is checked again when it starts and when it is put in place. Files which changed meanwhile are refused.
- The new version replaces the old one in a single step. If it doesn't open within a minute, the previous version returns.
- The pairing keys go from the old version to the new one in memory. Each one first checks the signature of the process at the other end, as reported by the kernel.

## Known weaknesses

- **No forward secrecy in sessions.** Someone who records a session and *later* steals the key from a Keychain can read the recording.
- **Nobody outside has reviewed it.** CPace is still an Internet-Draft. DeskLink uses Apple's CryptoKit for the curve, hashes, and encryption, but has its own code for one step, the map from the code to a point, checked against the draft's test vectors.
- **The main Mac can be kept busy.** Anyone on the network can enter wrong codes until pairing stops, which takes one click on the main Mac to undo, or hold its few places for new connections, ten seconds at a time.
- **One key per main Mac.** All of its companions share it, so access is removed for all of them together.
- **Local announcements.** While it is on, the main Mac announces its name, addresses, and an identifier on the local network with Bonjour.
- **One certificate for every update.** Someone who steals the project's signing key and publishes a release here could update every DeskLink whose user accepts it. There is no way to revoke the certificate inside the app.
- **Packages are not notarized.** For the first installation, compare the download with the SHA-256 published in each release. From 0.8.1, they carry the project's own certificate, which Apple doesn't vouch for: `codesign -d -r- /Applications/DeskLink.app` must show `certificate leaf = H"d95638e01a413cecd2fab6b61c2d9ee62ac534e0"`.
