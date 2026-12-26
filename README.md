<div align="center">

<img src="docs/brand/c3.svg" alt="C3" width="112" height="112">

# C3

**Control your Mac or Omarchy desktop from your iPhone or iPad.**

Use a trackpad, type, switch displays or talk to Skydive while you watch your Mac’s screen.

[Build from source](#run-from-source) · [Performance](docs/PERFORMANCE.md) · [MIT license](LICENSE)

</div>

C3 is an independent fork by **Marcus Gibson**, based on [Otoni](https://github.com/ayush-goyal/otoni) by **Ayush Goyal and the Otoni contributors**. The original MIT copyright notice and Git history are preserved.

**[C3 Phone](Apps/Phone/README.md)** is a separate experimental iPhone voice-control target based on Skydive iOS, distributed under Apache 2.0. Its local VPN can disconnect Tailscale.

## Use the native app with Omarchy

[Install C3 Home](Apps/Linux/README.md) on Hyprland, run `c3-home pair` and scan the private QR from the C3 computer menu. Home and the Mac can stay paired side by side over Tailscale.

### Fullscreen shortcuts

Tap the switch button to cycle windows. Drag it sideways to choose a workspace on Home or browse apps on an updated Mac. Lift to select. The Mac releases Command after two seconds without movement as a safety fallback. The Duo keyboard toolbar scrolls horizontally. Mac and Omarchy keep separate shortcut pins.

On Home, open **Workspaces and windows** to focus an app or move it from its row menu. Only the open map requests application names. Choose **Desktop Only** when unfolded to hide the lower panel and collapse the dock.

**Password** opens a masked iOS field. Focus the intended remote password input first and verify the destination. C3 types the chosen text without Return into whichever field has focus. It cannot verify the remote site or guarantee that an app will accept simulated typing. Use the iOS password picker when available. Manual paste reads your existing clipboard only on request.

These controls were inspired by [MiniBook](https://github.com/sreejithraman/MiniBook) by Sreejith Raman and its contributors, based on Marionette by Turing Software. C3 implements them independently over its existing connection.

## Use Safari on your iPhone

This experimental browser client skips the iOS build. You still need the C3 Mac host. On the Mac, install macOS 26+, Xcode 26+ and Node.js 24+. Install [Tailscale](https://tailscale.com/docs/reference/tailscale-cli/serve) on both devices. Connect both devices to the same tailnet. Reserve HTTPS port 8443 on this Mac for C3.

1. From this checkout on the Mac, run `bash tools/browser-mac.sh --build`. This builds and opens a Debug host, installs the locked browser dependencies and runs Tailscale Serve in the foreground. **For everyday use, run `bash tools/browser-mac.sh` without `--build`** to reuse the existing app.
2. Follow any Tailscale HTTPS setup prompt. Grant C3 Screen Recording for viewing and Accessibility for clicking and typing. For voice, set up C3 Microphone and open Skydive on the Mac.
3. In setup or **C3 → Home → Pair a device**, select **Safari**. It’s selected automatically when the helper is detected. Open the displayed HTTPS address in iPhone Safari (include `:8443`), or scan the short address with Camera. Enter the eight digits shown on the Mac, tap **Pair with Mac**, then approve **C3 Browser** on the Mac. Only approve requests you started. This grants control of the Mac.
4. Choose a display, turn on **Tap to click**, or use **Type** to send reviewed text without Return. **Talk** sends microphone audio to the Mac. **Camera** shows a floating preview on the Mac, visible to anyone or any app able to see its screen. Rotate to landscape for side controls.
5. Tap **End** to disconnect. Keep the helper running for remote access. Stop it with Control-C when you want to stop browser access.

**Approve your own phone once.** On a private device, check **Remember this device** before pairing. Wait for **Device remembered**, then reopen the same address in the same browser or Home Screen app and tap **Connect to Mac**. Test this before leaving home. Keep the Mac awake, C3 and the helper running, and both devices on Tailscale. If you plan to use the Home Screen app, install it before pairing.

C3 saves non-exportable authentication keys in this browser’s IndexedDB after approval. Anyone who can use this browser profile could control the Mac. Leave the box unchecked on shared devices. Private browsing, clearing site data, or switching browser profiles may require pairing again. **End** disconnects without deleting saved access. Choose **Forget this Mac** on the connection page to clear local keys. Revoke access on the Mac by removing the corresponding **C3 Browser** entry in **Devices**. Remove older unused browser entries there too.

**Full screen on iPhone.** Tap **Full screen** to keep the display selector and all controls alongside the Mac screen. Rotate for side controls. If Safari keeps its toolbars, open the helper address in Safari before pairing, choose **Share → Add to Home Screen**, enable **Open as Web App** if offered, and launch **C3** from the Home Screen. Pair there with a fresh code. The Home Screen app opens in the compact layout automatically. **Exit full screen** restores the regular layout.

**If Camera says “No usable data”**, skip the QR and type the HTTPS address shown by the helper in Safari. Select **Safari** in C3 on the Mac to see the number. If you only see the old QR, quit C3, stop the helper, update your checkout and run the build command again. The **C3 iPhone app** code uses a custom link that needs the installed app. If necessary, use **Copy Safari link** and paste it into Safari on your own iPhone using Universal Clipboard. Keep the helper running and the pairing screen open until you approve the connection. Never post or send the private link.

The browser uses the existing C3 pairing handshake and encrypted WebSocket messages. WebRTC carries direct video when available. A slow or unavailable direct link can fall back to acknowledged JPEG snapshots. The helper listens on loopback port 7431 and forwards only to C3 on port 7420. Use ordinary Tailscale Serve, never public Funnel. The Safari QR contains only the helper address. The eight-digit code expires in two minutes, after five incorrect attempts or upon use. The Mac app writes the code and invite to an owner-only temporary file in its Application Support folder. The helper exchanges the code for the invite over HTTPS and deletes the file on redemption. The separate **Copy Safari link** option contains a private invite in the URL fragment. The client removes that fragment from browser history on load.

Browser recovery retries up to five times while the page stays open. Camera and microphone stop on backgrounding or connection loss and require a fresh tap. Check the Mac if Skydive’s mute state is unclear. Other apps using the Mac’s default input may hear the audio. The phone camera preview is low-rate, with one frame awaiting acknowledgement at a time.

The browser workflow and camera sharing were inspired by [Pocketdive](https://github.com/Samraaj/Pocketdive) by @akhchandan and @Samraaj. C3 implements these features independently using its own protocol.

### If Mac permissions keep repeating

1. Before rebuilding, run `bash tools/browser-mac.sh --diagnose` in a second terminal. This checks the existing Debug build’s signature without starting anything or changing permissions. A matching Finder path alone cannot verify the signature.
2. In C3, **Check again** shows the running app’s permission results. If screen access is missing, click **Test screen**. This may trigger a macOS prompt. C3 captures and discards one small frame locally. A successful test lets you continue to pairing even if the initial screen check still says false. It lasts only for this launch and clears on capture failure.
3. For clicks and typing, click **Allow** under Control or Accessibility. macOS may call this **Device Control and Data Access**. Viewing works without it. Voice is optional.
4. If macOS requests a relaunch, keep the helper running and choose **Quit C3** in its menu bar menu. Use `bash tools/browser-mac.sh --reopen` in a second terminal to open the same build.

The build helper respects a configured `DEVELOPMENT_TEAM` in `Config/Local.xcconfig`. Otherwise it prefers a single valid Apple Development signing identity. With multiple identities you can supply `C3_SIGN_IDENTITY` explicitly. With no identity, a first build uses ad hoc signing. The helper stops before replacing an existing app with another ad hoc build unless you explicitly set `C3_SIGN_IDENTITY=-`. See [Apple’s explanation of code identity](https://developer.apple.com/forums/thread/739988).

### Screen test returns -3801 with the switch on

macOS denied capture to the running process. A verified ad hoc signature can still differ from the one previously granted access. Run `bash tools/browser-mac.sh --diagnose` on the current build. Keep using that binary for recovery, or first create an Apple Development certificate in Xcode’s account settings and rebuild once with it. Check for `Signing: certificate` after that build.

Quit C3 from the menu bar. For the default bundle ID only, the following optional [Apple permission resets](https://developer.apple.com/documentation/xcode/resetting-access-to-protected-resources-in-macos) clear C3’s screen and Accessibility decisions for your user. Skip any permission that already works. Use the running app’s bundle ID if customized.

```bash
tccutil reset ScreenCapture com.creedants.c3.mac
tccutil reset Accessibility com.creedants.c3.mac
bash tools/browser-mac.sh --reopen
```

Request Screen and Control again inside C3. If macOS requires a relaunch, use `--reopen` again. If the reset fails or capture remains denied, stop and check device management restrictions before changing any more settings.

## What changed in this fork

C3 adds one-handed Mac controls and improves microphone handling on iPhone and iPad.

- The Mac starts its voice session only after the phone has permission and the microphone starts. Stopping or switching Macs cancels a pending request.
- A call or Siri interruption ends the voice session. Tap the mic to start again. If access is denied, the mic control opens Settings.
- For local Mac assistance, install [Skyfall](https://github.com/PycKamil/skyfall) separately, complete setup and leave its default Control–Space shortcut enabled. With Skyfall running, choose **Remote options → Ask Skyfall** or pin it under **Customize dock**. Check that its request field is visible before typing, then press Return. If Skyfall is closed, macOS may use that shortcut to switch input sources. Skyfall manages its own approvals.
- In fullscreen, the mic stays visible while you talk and Stop stays within reach while Skydive works.

### Control your Mac without speaking

On the unfolded Duo, tap **Keys** or the fullscreen keyboard icon to open the laptop keyboard below the Mac display. Fold the Duo halfway with the hinge horizontal to align it to the fold. Switch between **Keyboard** and **Trackpad** above the lower panel. Trackpad fills the panel with a large pad and keeps the shortcut row available. Tap the sliders to select **Full**, **Code**, **Trackpad Left** or **Trackpad Right** for the keyboard. C3 remembers this choice. You can also set it under **Connection & Controls → Laptop keyboard**. The default is Trackpad Right unless you already chose a layout. Select **Use iPhone keyboard** in the layout menu for dictation, or turn off **Use when unfolded** to restore the system keyboard on flat screens. With a side trackpad, the upper screen still accepts direct taps. The Code layout adds a row of shortcuts, including Tab and Enter.

**Swipe typing** works across the laptop keyboard layouts. Slide through the letters of an English word and lift to type it on the Mac. Consecutive swipes insert a space between words. Tap Shift first to capitalize. Tap individual keys for code, names, acronyms and words outside the [offline dictionary](docs/SWIPE-WORDS.md). Turn swipe typing off in the sliders menu.

On the custom laptop keyboards, tap **⌫** once for a single backspace. Hold to repeat, then delete whole words with Mac Option-Delete. Lift or slide off the key to stop. Word boundaries depend on the active Mac app.

**⌘Tab** switches apps from the fullscreen dock, laptop controls, or Home trackpad. Tap repeatedly within 550 ms to advance through the Mac app switcher, then pause to select. In Focus Window mode the desktop briefly appears and the selected app’s front window fills the Duo. For another window in the same app, choose **Next Window in App** from the fullscreen menu.

**Focus Window** fits the window under the pointer to the Duo without resizing anything on the Mac. Tap the window icon in the fullscreen dock or choose **… → Focus Window**. While active, a left click or direct tap focuses the window at that point. Tap the minus magnifier to see the desktop and pick another window. Tap the window icon again to exit. The view follows window movement and resizing, keeps the whole visible portion in proportion, and returns to the desktop when the window disappears. This is a crop of the live desktop, so overlapping windows remain visible.

Fullscreen reserves space for three groups of controls. Collapse them to reclaim the space. With an updated Mac host, the menu offers three optional features.

- **Play Mac audio** streams system sound to the iPhone over the encrypted session. The Mac continues to play sound. For two-way audio, use the mic and headphones to reduce feedback. Leaving fullscreen or backgrounding C3 stops playback.
- **Follow text field** uses Mac Accessibility geometry while zoomed or typing. Apps that omit text field and caret positions may require manual zoom.
- **Extend to Duo** creates a temporary second desktop sized for the current viewport. Move windows onto C3 Duo on the Mac. Select the original screen in Display to return. The extra display closes at disconnect. This experimental feature uses private macOS display APIs and may be unavailable on some systems.

In fullscreen, swipe up on the floating dock to open the keyboard or down to collapse the dock. Use **… → Customize dock** to choose pinned keys. Switch to trackpad mode to move the pointer anywhere on the video. Scroll with two fingers or pinch to zoom. Swipe up with three fingers for the keyboard. Swipe left or right with three fingers to switch Mac desktops using macOS Control–Arrow shortcuts.

Choose **… → Fill screen** to crop the desktop to the phone without changing the Mac’s resolution. Turn it off to fit the entire desktop. The folded keyboard keeps the video above the hinge.

In fullscreen or laptop mode, tap the magnifier to zoom around the last tap or pointer position. Move the trackpad pointer toward an edge to pan. Tap the magnifier again to fit the entire desktop. In direct touch mode you can also pinch and pan.

Connect to your Mac and choose **Trackpad** or **Keys** below the screen. The Mac needs Accessibility permission. These controls work with the existing Mac host and relay.

- **Trackpad** starts with a ring in the center of the display. Slide one finger to move it, tap to click, or hold and move to drag. Slide two fingers to scroll or tap with two fingers to right-click.
- **Keys** lets you review text before tapping **Type**. It types into the focused Mac app without pressing Return. Swipe the key row for arrows, editing shortcuts, app switching and Spotlight. Paste (⌘V) uses the Mac clipboard.
- **Voice** returns to the microphone. End a live voice session before switching modes. Tap the screen for direct touch in fullscreen.

Tap the **scope** on the trackpad for precision movement. In **Keys**, open the sliders menu to choose General, Terminal, Browser or Editor. Hold a key to pin it to the front. **Forward physical keyboard** sends supported keystrokes immediately while that control has focus. Tap the live banner to stop forwarding. System shortcuts can stay on the iPad. In fullscreen, a connected pointer can hover, right-click and scroll.

While Skydive is working, tap **Stop** before taking manual control. On the updated Mac, Stop, Escape and Control-C cancel any remaining text insertion and its pending Return. Already typed characters stay in the app.

The layout takes inspiration from [Nimvo](https://nimvo.cwb.sh/).

### Tune a session

Tap the Mac name, then **Connection & Controls**. See authentication and first-frame timing, network round trip and permissions. Adjust pointer speed or move the precision button to the left. With both apps updated, changing displays keeps the authenticated session. Older hosts use the reconnect path. Choose **Share camera with Mac** here for a live preview. Closing the sheet or leaving the app stops capture.

- **Direct Only** skips the relay and Cloudflare tunnel on the next connection. Wi-Fi and Tailscale still work.
- **Low Data** starts directly in JPEG snapshot mode. **Adaptive relay video** adjusts the H.264 bitrate and number of frames in flight on an updated Mac. Switch it off for fixed limits.
- **20 ms voice packets** is opt-in. Smaller packets reduce buffering before send and increase message frequency. Default packets are 40 ms.
- After an unexpected connection loss, the phone retries up to five times. Talk must be restarted explicitly. Choose **Disconnect** for a deliberate stop.

[Performance checks and limitations](docs/PERFORMANCE.md) · [Roadmap](docs/ROADMAP.md)

## What it does

- **Say it.** Tap and talk on your iPhone, from the couch, the car or across town.
- **Your Mac moves.** Skydive by OpenAI opens apps, clicks and types for you.
- **Watch it work.** A live view of your Mac on your phone, so you always know what it’s doing.
- **Stop anytime.** Tap Stop to interrupt Skydive from the phone.
- **Works from anywhere.** Same Wi‑Fi, Tailscale or an encrypted relay. Everything between your iPhone and your Mac is end‑to‑end encrypted.

**Links:** [Web setup](web/README.md) · [Relay](server/README.md) · [Relay protocol](server/PROTOCOL.md)

## Try it

Start with both devices on the same Wi-Fi network. C3 runs on macOS 26 and iOS or iPadOS 26 or later. This fork is distributed as source code. No beta invitation or hosted account is required.

## Run from source

You need a Mac with macOS 26 and Xcode 26 or later. Node.js 24 and pnpm 12.18.0 are only needed for the [relay](server/README.md) and the [website](web/README.md).

```sh
git clone https://github.com/creedants/c3.git && cd c3
swift test --package-path Packages/OtoniKit
open C3.xcodeproj
```

1. Copy [the local config example](Config/Local.xcconfig.example) to `Config/Local.xcconfig`. Set `DEVELOPMENT_TEAM` to your Apple team ID and `OTONI_BUNDLE_PREFIX` to a unique reverse-domain prefix. Leave iCloud off for QR pairing.
2. In Xcode, select **C3Mac** and **My Mac**, then Run. Follow the setup prompts to grant screen recording and Accessibility access.
3. Connect your iPhone to the Mac, trust the computer and enable Developer Mode if prompted. Select **C3IOS** and your iPhone in Xcode, then Run.
4. Scan the Mac’s pairing QR code in C3 on the phone. Allow local network access and approve the pairing on the Mac. For voice, set up **C3 Microphone** on the Mac and allow microphone access on the phone.

C3 has separate bundle IDs and keychain entries. Pair again if you previously used Otoni. The in-app scanner also reads legacy Otoni codes. New codes use `c3remote://`. C3 keeps the Otoni wire protocol, package names and build variable names for compatibility.

- **Optional accounts.** Both Debug and Release default to local pairing. See [web setup](web/README.md) for self-hosted sign-in.
- **Preview without a Mac.** Run `C3IOS` in Simulator with the launch argument `-C3Preview working`. Other states: `empty`, `session`, `listening`, `connecting`, `fullscreen`.
- **Use your own relay.** Builds from source have no relay set, so the phone reaches the Mac over the same Wi‑Fi or Tailscale. Run [server/](server/README.md) locally or deploy your own, then set `OTONI_RELAY_HOST` in `Config/Local.xcconfig` or enter its URL in the Mac app's relay setting.
- **Project file.** `C3.xcodeproj` is generated from [project.yml](project.yml). If you add files or change settings there, run `xcodegen generate` and commit both.

| Path | What it is |
| --- | --- |
| `Apps/Mac`, `Apps/iOS`, `Apps/Shared` | The Mac host and the iPhone/iPad client |
| `Packages/OtoniKit` | Wire protocol, pairing crypto and WebRTC helpers, with tests and a headless `otoni-cli` |
| `server/` | The relay: a Cloudflare Worker with one Durable Object per Mac |
| `web/` | C3 website and optional self-hosted account service |

## Contributing

Small pull requests are welcome. Include a test or a screenshot with sample data. Keep pairing links, credentials and invite codes out of Git.

## License

The code is under the [MIT license](LICENSE). The Otoni name, logo and app icons are not covered by it; please use your own name and artwork if you ship a fork.

C3 is not affiliated with or endorsed by OpenAI. Skydive and ChatGPT are trademarks of OpenAI.
