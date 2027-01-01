# Contributing

Bug reports, ideas, and pull requests are welcome. For anything large, please open an issue first.

## Reporting a bug

Use the bug report form. Include both Mac models, both macOS versions, and how they are connected. Logs help a lot: **Settings → Show Logs in Finder**, on both Macs. Review them first, since they contain computer names and network addresses.

## Building

Open `DeskLink.xcodeproj` in Xcode 27 and run the **DeskLink** scheme. Signing is explained in [Config/Signing.xcconfig](Config/Signing.xcconfig). Keep only one copy of DeskLink open: two would share the same settings, port, and shortcuts.

## Testing

```sh
zsh Tests/run.sh                              # models, protocol, input, settings
zsh Tests/run-client-recovery.sh              # the companion, over local TLS
zsh Tests/run-receiver-power-integration.sh   # the main Mac, over local TLS
zsh Tests/run-menu-integration.sh             # first launch, menu, shortcuts
zsh Tests/run-camera.sh                       # camera, with a simulated one
zsh Tests/run-update.sh                       # updates, with small apps in a temporary folder
```

These simulate the keyboard, screen, camera, and sleep, and never touch yours. The other scripts in `Tests` cover one subject each. Two of them, `run-display-integration.sh` and `run-sharp-video.sh`, create a real temporary display, so run them without a session open. Scripts which measure timing may fail when several run at once.

To install a package on both Macs at once: `zsh Tools/install.sh both PACKAGE.zip USER@COMPANION`. `zsh Tools/package.sh FOLDER` builds the published package.

## Style

- Plain English in the interface, without names of Mac models: the two sides are the **main Mac** and the **companion**.
- Measurements and debugging belong in the log, not on the screen.
- Comments explain why, not what.
- A fix comes with a test which fails without it, whenever it can be simulated.
- New protocol messages are sent only when both sides announced them, because earlier versions reject unknown ones.
