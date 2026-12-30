# C3 alerts and adaptable desktops

In full screen, open Remote options and choose **Extend to Duo** on a compatible Mac. Choose **Open app on Duo…** to launch or activate an app and move its focused standard window onto the C3 Duo desktop. C3 lists apps in the Mac’s Applications, System Applications, Utilities and user Applications folders. When a window cannot move (for example, a system dialog or full-screen Space), use **Back to Mac desktop**. Opening apps through macOS itself can still put them on another display. Its resolution follows the space left by the keyboard, dock and hinge after half a second of stable geometry. **Larger text on Duo** reduces the target long edge from 1440 to 1080 points. **Refit Duo display** retries manually. Select the main display to return. This uses the existing experimental virtual display support, which depends on private macOS interfaces. Window placement may change when the virtual display disconnects.

**Fit active window** on Home or Mac frames the foreground window on the streamed display. It does not move the window. The host may have switched apps since the event. Always check the live dialog before clicking. Protected surfaces and other displays may be unavailable.

## Alerts

The Mac host recognizes visible windows belonging to selected system dialog processes. Home recognizes common polkit agent classes. Detection is best effort. The host checks every two seconds while connected or when push forwarding is armed. Other prompts, including in-app dialogs, can be missed.

Tap **Review** on a live banner to authenticate on the phone and fit the current foreground window. Authentication guards this shortcut only. C3 never approves a dialog on its own. The host menu's **Recent alerts** shows up to 40 events observed while connected, held in memory. Selecting a different host switches the session. The inbox does not fetch events from offline machines.

Run the helper locally with Python 3.9+ and the T3 CLI on PATH. Repeat --project for additional T3 projects. The first poll establishes a baseline. Later polls every five seconds report new top-level waiting, failed and completed states. Simultaneous events of the same kind coalesce. Only the last event per kind is kept on disk for display for up to one hour. The helper does not read thread messages. Other agent hooks can invoke the same helper directly.

```sh
tools/c3-alert watch --project "$PWD"
# From a separate terminal or agent hook
tools/c3-alert waiting
tools/c3-alert done
tools/c3-alert failed
tools/c3-alert clear
```

On Home the user service c3-alerts.service runs a single watcher from ~/.local/bin/c3-alert. Set C3_PROJECT in ~/.config/c3-alerts/project to the desired absolute project directory. Use systemctl --user restart c3-alerts.service after editing it. Stop the service before running a different watcher on that machine.

## Optional lock screen delivery

External delivery is off by default. To opt in, subscribe in the ntfy iPhone app to a new random 32–64 character topic (for example, generate one privately with openssl rand -hex 24). Treat this like a shared secret. Anyone with the topic can read or spoof a reminder. Supply the same topic privately through C3_NTFY_TOPIC and run the watcher with --push. Never commit the topic. Configure Watch notification mirroring in iOS if desired.

```sh
tools/c3-alert watch --project "$PWD" --push
```

The helper sends a generic reminder and a c3remote://alerts link to [ntfy.sh](https://docs.ntfy.sh/publish/). The provider can see the topic, sender address and timing. No desktop content, event details, host identifiers or action tokens are included. Push delivery depends on ntfy and iOS. Open C3 and select the correct host if tapping a notification does not open the app. The link cannot pair, approve or send input. Stop the watcher to stop forwarding.
