<p align="center"><img src="docs/icon.png" width="128" alt="Ember icon"></p>

# 🔥 Ember

**Your Mac is hot. Ember tells you who did it, and lets you stop them in one click.**

You know the feeling. You're on the couch, laptop on your lap, and it slowly turns into a panini press. The fans spin up like it's about to take off. Battery goes from 80% to 40% during one YouTube video. You open Activity Monitor, squint at 400 processes called `com.apple.something.agent`, give up, and just suffer.

Ember is a small desktop widget that answers one question: **what is eating my Mac right now?** And then it gives you a button to make it stop.

<p align="center"><img src="docs/large.png" width="364" alt="Ember large widget: list of apps by CPU with stop buttons"></p>

## Features

- **Lives on your desktop.** It sits on the wallpaper under your windows, like the Calendar or Weather widgets. No floating window following you around.
- **Three sizes.** Right-click for **Small**, **Medium** or **Large** (the same sizes as Apple's widgets). Drag it anywhere.
- **Apps, not process soup.** Safari's 20 web-content processes show up as one "Safari" row, with the app's real icon. Chrome's 47 helpers become one "Google Chrome". Your brain says thank you.
- **One-click stop.** Hit ⏹ and the app quits normally, the same as ⌘Q, so you still get "save changes?". Still alive after 3 seconds? The button turns into a red ⚡ for a force quit.
- **System processes too.** Spotlight indexing your entire life at 200% CPU? Ember asks for your password and stops it. The ones macOS really needs (WindowServer, kernel_task, launchd, loginwindow) get a 🔒 instead of a button, so you can't brick your session by accident.
- **Notifications when something runs hot.** If an app has been burning CPU for a while, you get a banner like "Discord is running hot — battery draining at 16 W", with a **Quit** button right on it. You also get one when macOS itself says the Mac is getting hot.
- **Battery drain in watts.** The header shows how fast your battery is actually draining, so you can watch the number drop after you kill the culprit. Very satisfying.
- **It doesn't become the problem.** A monitor that eats battery is a joke. Ember uses about 0.5% of one CPU core: it checks every 2 seconds only while you can see it, and every 6 seconds when it's covered.
- **One Swift file.** No Electron, no dependencies, no telemetry, no account, no "Pro" tier.

<p align="center">
  <img src="docs/small.png" width="170" alt="Small widget">
  &nbsp;
  <img src="docs/medium.png" width="364" alt="Medium widget">
</p>

## Install

You need macOS 15+ and the Xcode Command Line Tools (`xcode-select --install`). Then:

```bash
git clone https://github.com/hazy2go/ember.git
cd ember
./build.sh
open ~/Applications/Ember.app
```

macOS will ask whether Ember can send notifications. Say yes, that's half the point. To start it automatically, right-click the 🔥 in the menu bar and tick **Launch at Login**.

## Using it

| Where | What |
|---|---|
| Widget, ⏹ button | Quit that app (click again after 3 s to force quit) |
| Widget, right-click | Small / Medium / Large, Open Activity Monitor, Hide |
| Widget, drag | Move it |
| Menu bar 🔥, click | Show or hide the widget |
| Menu bar 🔥, right-click | Top 3 apps, Alert After, Notifications…, Launch at Login, Quit |

The menu bar flame changes color when something is running hot, so you know before your lap does.

**What counts as "hot"?** An app averaging 60% or more of one CPU core (a 20-second rolling average). A quick spike when you open a tab doesn't count; something chewing CPU nonstop does.

**When do I get notified?** Only after an app has *stayed* hot for a while: 1 minute by default. Pick 30 seconds, 1, 2 or 5 minutes under **Alert After** in the 🔥 menu. A brief dip doesn't reset the countdown, and each app alerts at most once every 10 minutes. Every alert is also written to `~/Library/Logs/Ember.log`, in case you want to know why it pinged you at 3 am.

## How it works (aka "is this sketchy?")

Fair question for an app with a kill button. Everything is in [`Ember.swift`](Ember.swift):

- Process stats come from the same public `libproc` calls Activity Monitor uses (`proc_pid_rusage`). Processes owned by root can't be read that way without privileges, so for those it reads `ps` instead.
- Grouping helpers under their app uses one private but widely used function, `responsibility_get_pid_responsible_for_pid`. It's only applied to XPC services, so a `node` you started in Terminal shows up as `node`. Hitting stop on it won't quit your terminal.
- Stopping an app calls `NSRunningApplication.terminate()`, which is exactly what ⌘Q does. Force quit sends `SIGKILL`. For system processes it shows the standard macOS admin prompt and runs `kill` with the pids. Nothing is installed, and no permission sticks around afterward.
- Stops are pinned to the exact process: every process is tracked by its pid **and** start time, and that's checked again right before the signal goes out (inside the admin shell, too). If a pid got reused by something else in the meantime, nothing happens.
- Apps with a root helper (VPNs, remote-desktop tools) just get a normal quit; Ember won't pop a password prompt for those. Core macOS daemons are locked; only ones macOS relaunches by itself (Spotlight's `mds_stores`/`mdworker`, Time Machine's `backupd`, Photos analysis...) can be stopped.
- It never phones home. There's no networking code at all.

**Heads-up:** because of that private function, this could never go on the App Store. It's a build-it-yourself app. `build.sh` signs it ad hoc, so after a rebuild macOS may ask again about notifications or Launch at Login.

## Uninstall

```bash
./uninstall.sh
```

That quits it, deletes the app and its settings. Ember doesn't install anything else.

## License

MIT. Do whatever you want. If your Mac still gets hot, it's probably Chrome.
