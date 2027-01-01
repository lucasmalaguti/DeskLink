# DeskLink Microphone

An audio driver with one input: mono Float32 at 48 kHz. It implements Apple's public `AudioServerPlugInDriverInterface` with three objects: plug-in, device, and stream. It is not a kernel extension, and Core Audio hosts it outside the app.

- **Receiving audio.** The app writes to the Core Audio property `dlmc`. Its content is the format of `MicrophonePacket.swift`, at most 960 samples. Reading the property returns only the marker `DLM1`, never audio. There is no socket, shared file, or privileged helper.
- **Delivering audio.** The input callback reads a fixed ring buffer with absolute time tags and lock-free atomics. It never allocates, waits, or calls the network. Without recent audio for 250 ms, or after a stop, the device delivers silence. Several apps can read the same moment.
- **Building.** `build.sh` runs as part of the app's build and creates a package for `/Library/Audio/Plug-Ins/HAL/DeskLinkMicrophone.driver`. It never installs it or restarts a service. Installing needs the user's approval and a restart.
- **Testing.** `zsh Tests/run-microphone-driver.sh` tests the driver without installing it.

The design follows Apple's [Creating an Audio Server Driver Plug‑in](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in).
