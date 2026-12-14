# Direct Screen Sharing guide

[Download for Mac](../../../releases/latest/download/Direct-Screen-Sharing.zip) · [Quick setup](../README.md) · [Release notes](../../../releases/latest)

## Pair your Macs

Connect two Apple silicon Macs running macOS 14 or later with a Thunderbolt cable. Connect the cable directly between the Macs. A USB-C charging cable or a USB port on your display won’t create a Thunderbolt Bridge.

1. Unzip the app and move it to Applications on both Macs. Open it and allow Local Network access if asked.
2. Choose **Main Mac** on the Mac with your display, keyboard, and mouse. Choose **Secondary Mac** on the one you want to control.
3. On the Secondary Mac, allow **Screen Recording** to share the screen and **Accessibility** to use the keyboard and mouse. For viewing only, choose **View only instead**. Setup resumes if macOS asks you to **Quit & Reopen**.
4. Click **Connect** on the Main Mac. Click **Pair & Allow** on the Secondary Mac only if you just started the request.

For a Mac without a monitor, use a temporary display or Apple Screen Sharing in Standard mode for setup.

## Switch desktops

Swipe between desktops or open Mission Control and select Direct Screen Sharing. Press **Control-Command-F** to toggle full screen. The app remembers your choice.

Both Macs open the app at login and reconnect automatically. If the cable disconnects, the app covers the remote desktop and holds its Space for up to two minutes while the connection recovers.

| To | How |
| --- | --- |
| Hide the window and keep sharing | Press **Command-W**. Reopen it from the Dock or menu bar. |
| Stop sharing temporarily | Choose **Pause** in the menu bar, then **Resume** when ready. |
| Quit and keep the pairing | Press **Command-Q**. Reopen the app to reconnect. |
| Stop launching at login | Turn off **Open at Login** in the menu bar. |
| Pair with a different Mac | Choose **Forget Mac** on both Macs first. |

## Dock and menu bar

Choose **Settings…** from the app menu, the menu bar icon, or the Dock icon’s shortcut menu. You can also press **Command-Comma** in Direct Screen Sharing.

**Show in Dock** and **Show in menu bar** both start on. Turning either off keeps your connection running. If you hide both, reopen Direct Screen Sharing from Finder or Spotlight to get back to Settings.

**Match paired Mac** starts on. Pair a MacBook with a Mac mini and each Dock shows the other computer. The icon stays in place while the cable is unplugged. MacBook, Mac mini, and iMac are recognized automatically. Other models use the original app icon.

Click any icon to keep it fixed, including **Studio Display**. Turn **Match paired Mac** back on to resume automatic matching. Each Mac remembers its own choice. The icon in Finder stays the same.

## Troubleshooting

**The other Mac doesn’t appear.** Open the app on both Macs. In **System Settings → Network → Thunderbolt Bridge**, wait for an IPv4 address. Check the firewall and Local Network access. Sign in on both Macs and unlock both login Keychains.

**I can see the other Mac but can’t control it.** On the Secondary Mac, check **System Settings → Privacy & Security → Accessibility**. For a missing screen, check Screen Recording there too.

**A permission looks enabled but the app asks again.** After upgrading from a preview, macOS can still show the old app’s permission. Quit the app on the Secondary Mac. Under **Privacy & Security**, select Direct Screen Sharing in the affected permission list and remove it with the **−** button. Reopen the app and approve the new request.

## Updates

Signed releases check GitHub about once an hour. Both Macs verify the update and wait until the remote desktop is out of view before restarting. The connection resumes automatically. Choose **Check for Updates…** or turn off **Automatically Update** in the menu bar.

If you used an early preview, quit it and replace it on both Macs once. If Keychain asks, verify that Direct Screen Sharing is requesting its saved pairing and choose **Always Allow**. You may need to approve Screen Recording and Accessibility again on the Secondary Mac.

## Privacy and limits

Desktop pixels and input stay on the cable. The optional update check contacts GitHub. There are no accounts, analytics, or cloud relays.

Each Mac advertises its name, role, readiness, device category, and public key on the bridge. It saves its private key, the paired public key, role, and control setting in the local Keychain. Connections use Curve25519 and separate AES-GCM keys for video and input. The initial pairing relies on your cable and approval. The other Mac supplies its own name, so keep other devices off the bridge. The protocol has not undergone an independent security audit.

The app expects the standard Thunderbolt interface `bridge0`. It creates a temporary 5120 × 2880 Retina desktop using an undocumented macOS API that may change. The desktop can appear as an additional display on a Mac with another monitor. The app targets your display’s refresh rate up to 120 Hz. Actual frame rates depend on both Macs, the display, and what’s moving onscreen.

Some system shortcuts stay local. Audio, shared clipboard, file transfer, native multi-touch gestures, and control before login aren’t supported.

## Build from source

Install recent Xcode Command Line Tools and run these commands from the project folder.

```sh
make
make test
open build
```

The first build downloads a pinned, checksum-verified copy of [Sparkle](https://sparkle-project.org/). Local builds use ad hoc signing with automatic updates disabled. Run `make benchmark` to compare 100 synthetic 5K window moves with the earlier codec, or `make test-update` to test installation on a disposable app.

[Publishing instructions](../Release/README.md) · [MIT license](../LICENSE)

### Sending system shortcuts

With a control session focused, use **Send to Secondary Mac** to switch apps (Option-Command-1) or open Spotlight (Option-Command-2) without granting additional access.

For direct Command-Tab and Command-Space forwarding, enable **Forward System Shortcuts** on the Main Mac. This optional mode requires Accessibility access on the Main Mac. After granting access, refocus the viewer. macOS may reserve some shortcuts. While the control window has focus, the system hotkey mode affects other symbolic shortcuts too, except Universal Access shortcuts. Use Control-Command-F or the Window menu to leave full screen. Switching focus or disabling the option restores local handling.
