# GlobeSwitch

Instant keyboard-layout switching on the 🌐 Globe (fn) key for macOS — without the random delay.

## The problem

On macOS the Globe key switches input sources through `TextInputSwitcher.app`. Its launchd job has
`EnablePressuredExit = 1`, so the system kills it when it has been idle for a while or memory is tight.
The next Globe press then waits for a cold relaunch, and the layout changes noticeably late — typically
"when I haven't switched for a while". The launchd plist is protected by SIP, so it can't be changed.

## What GlobeSwitch does

A tiny resident helper (one Swift file, no dependencies) listens to the keyboard and calls
`TISSelectInputSource` directly, bypassing `TextInputSwitcher`. Switching takes 2–8 ms.

- **Globe position is auto-detected.** It reads System Settings → Keyboard → Keyboard Shortcuts →
  Modifier Keys for every connected keyboard (re-checked every 5 s):
  - **default** — Globe sends fn. The layout switches on key *down*, so a letter typed before Globe is
    released (fast typing) already lands in the new layout. fn shortcuts are left alone: fn+arrows,
    Home/End, PgUp/PgDn, Delete, F-keys revert immediately; fn+letter pressed and released inside a longer
    hold, or fn+click, revert on release;
  - **remapped** — Globe was swapped with another modifier (e.g. Control). A lone tap of the physical
    Globe key switches on release; any key or click in between (Ctrl+C, Ctrl+click) is a shortcut and
    does nothing. fn keeps switching wherever it was moved to.
- **No double switching.** If macOS also reacts to the Globe key and switches back within 3 s,
  GlobeSwitch re-applies its choice.
- **Contact bounce** (a re-press within 30 ms, or a < 30 ms blip) is ignored.
- Cycles through enabled keyboard layouts / input modes in System Settings order (two layouts = toggle).
  Dictation, emoji & symbols and press-and-hold are skipped.

## Install

Requires macOS 13+ and the Xcode command line tools (`xcode-select --install`).

```bash
git clone https://github.com/Stranger087/GlobeSwitch.git
cd GlobeSwitch
./install.sh
```

This builds `GlobeSwitch.app` into `~/Applications` and adds a LaunchAgent
(`~/Library/LaunchAgents/local.globeswitch.plist`) that starts it at login and restarts it if it exits.

Then:

1. **System Settings → Privacy & Security → Input Monitoring** — allow **GlobeSwitch** (a prompt appears
   on first launch). The helper notices the permission and restarts by itself.
2. **System Settings → Keyboard → "Press 🌐 key to"** — choose **Do Nothing**. Not strictly required
   (macOS's own switch would be undone), but avoids a visible flicker.

## Uninstall

```bash
./uninstall.sh
```

Then set "Press 🌐 key to" back to "Change Input Source".

## Logs and debugging

`~/Library/Logs/GlobeSwitch.log` records start-up, the detected Globe layout, switches slower than 30 ms,
re-applied switches and input-source changes made by something else. For a detailed log of every modifier
event and decision, reinstall with `./install.sh --debug` (key codes of letters are never logged).

## Notes

- The app is ad-hoc signed. Every rebuild changes its signature, so macOS asks for Input Monitoring again;
  remove the old GlobeSwitch entry with "−" if it does not work after a rebuild.
- If the built-in keyboard has Globe remapped to Control and an external keyboard is connected,
  a lone tap of that external keyboard's Control key switches the layout too: key events don't say
  which keyboard they came from.
