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

Click the other Mac’s icon in the Dock to switch. For example, on a MacBook, click the Mac mini icon to see its desktop. In the mini’s Dock, click the MacBook icon to return to the app you were using. The connection stays open.

Switching back from the shared Dock requires keyboard and mouse control and version 0.7.0 or later on both Macs. To open sharing controls instead, right-click the icon on the Secondary Mac and choose **Open Direct Screen Sharing**.

You can also swipe between desktops or use Mission Control. Press **Control-Command-F** to toggle full screen. The app remembers your choice.

Both Macs open the app at login and reconnect automatically. If the cable disconnects, the app covers the remote desktop and holds its Space for up to two minutes while the connection recovers.

| To | How |
| --- | --- |
| Hide the window and keep sharing | Choose **Window → Close** on the Main Mac. Reopen the viewer from the Dock or menu bar. |
| Stop sharing temporarily | Choose **Pause** in the menu bar, then **Resume** when ready. |
| Quit and keep the pairing | Choose **Quit Direct Screen Sharing** from its menu on the Main Mac. Reopen the app to reconnect. |
| Stop launching at login | Turn off **Open at Login** in the menu bar. |
| Pair with a different Mac | Choose **Forget Mac** on both Macs first. |

## Keyboard shortcuts

Click inside the remote desktop to give it keyboard focus. With **Forward App Shortcuts** on (the default), **Command-Q** quits the active app on the Secondary Mac and **Command-W** closes its window or tab. Switch to a local app or another desktop and shortcuts work on the Main Mac again. View-only sessions never forward input.

For global shortcuts such as search and screen capture, choose **Allow Global Shortcuts…** from the Main Mac’s Direct Screen Sharing menu bar or Dock menu. In **System Settings → Privacy & Security**, enable Direct Screen Sharing under **Accessibility** (called **Device Control and Data Access** on newer systems). The menu item disappears once access is granted. Ordinary app shortcuts such as **Command-Q** work without this permission.

The Secondary Mac uses its own shortcut assignments. For example, if you use Raycast and CleanShot on both Macs, set the same keys in each copy. **Command-Space** then opens search and **Shift-Command-4** starts an area capture on the focused Mac. Select the thumbnail’s pencil to edit the screenshot there.

**Command-Tab**, **Control-Arrow**, **Control-Command-F** and **Command-Comma** stay on the Main Mac for switching apps, changing Spaces, toggling full screen and opening Direct Screen Sharing settings. To keep global shortcuts and **Command-Q** and **Command-W** local, turn off **Forward App Shortcuts** in the Main Mac’s menu bar or Dock menu. Ordinary typing and in-app editing shortcuts still go to the remote window.

## Copy, paste and zoom

Copy text or an image on the Main Mac, switch to the other Mac and paste. The copy is sent when you switch, so nothing leaves the Main Mac while you work there. If macOS asks whether Direct Screen Sharing can paste from other apps, allow it on the Main Mac.

Only plain text and images are sent, up to 128 MB. Formatting, files and anything a password manager marks as secret stay on the Main Mac. Copies made on the Secondary Mac stay there. Both Macs need a version with this feature. View-only sharing doesn’t send the clipboard.

Pinch on a trackpad to zoom in the other Mac’s apps. This also needs the new version on both Macs.

The pointer changes shape with whatever is under it on the other Mac, such as a text field or a link. This needs the new version on both Macs and control turned on.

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

Desktop pixels, input and copied content stay on the cable. The optional update check contacts GitHub. There are no accounts, analytics, or cloud relays.

Each Mac advertises its name, role, readiness, device category, and public key on the bridge. It saves its private key, the paired public key, role, and control setting in the local Keychain. Connections use Curve25519 and separate AES-GCM keys for video and input. The initial pairing relies on your cable and approval. The other Mac supplies its own name, so keep other devices off the bridge. The protocol has not undergone an independent security audit.

The app expects the standard Thunderbolt interface `bridge0`. It creates a temporary 5120 × 2880 Retina desktop using an undocumented macOS API that may change. The desktop can appear as an additional display on a Mac with another monitor.

The Main Mac selects a display when it connects. With both Macs updated, the Secondary Mac requests a faster capture clock so a newer image can arrive before the next refresh. A 60 Hz viewer requests 120 Hz capture. A 120 Hz viewer requests 144 Hz. Capture requests are capped at 240 Hz and can fall back to a slower supported mode. Older versions use the earlier protocol. A faster capture clock can use more power while content moves.

A 60 Hz display can show at most 60 distinct images per second. Frame rate also depends on the source app, both Macs and how much changes between frames. Still desktops can stop sending images entirely. All transmitted changes preserve the original pixel values.

macOS can reserve some system shortcuts for the Main Mac. Audio, copying from the Secondary Mac to the Main Mac, file transfer, other multi-touch gestures, and control before login aren’t supported.

## Build from source

Install recent Xcode Command Line Tools and run these commands from the project folder.

```sh
make
make test
open build
```

The first build downloads a pinned, checksum-verified copy of [Sparkle](https://sparkle-project.org/). Local builds use ad hoc signing with automatic updates disabled. Run `make test-update` to test installation on a disposable app.

### Measure performance

- `make benchmark` compares encoding and decoding the same 100 synthetic 5K window moves, including a second run with simultaneous edits. It checks each decoded frame byte for byte. The timing excludes capture, encryption, transfer and presentation.
- `make benchmark-capture HZ=120` moves a small colored window across a temporary 5K display. It times both a full scan and a scan of the regions reported by macOS on the same 100 captured updates. It checks every reconstructed pixel, including areas the encoder skipped.
- `make benchmark-display` tests the viewer on a temporary 5K virtual display at 60 Hz. Use `make benchmark-display HZ=120` or `HZ=144` to try faster modes.

Run the capture and display tests from a terminal with Screen Recording access, one at a time on a Mac without an active Direct 5K virtual display. Each test captures only its own window and stores no images.

The display test counts distinct display timestamps and reports the median and 95th-percentile delay from a ready frame to that timestamp. It checks color, orientation and the last image after restoring and resizing the window. Physical panel response and the time from a mouse click to a ready image are outside this measurement.

[Publishing instructions](../Release/README.md) · [MIT license](../LICENSE)
