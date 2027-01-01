<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/mark-dark.svg">
    <img src="assets/brand/mark.svg" width="96" height="96" alt="Porthole logo: a round window with an orange playhead">
  </picture>
</p>

<h1 align="center">Porthole</h1>

<p align="center"><strong>A fast Mac app for <a href="https://frigate.video">Frigate NVR</a>.</strong></p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/licence-MPL--2.0-383838" alt="MPL-2.0 licence"></a>
  <img src="https://img.shields.io/badge/status-pre--alpha-FF5230" alt="Pre-alpha status">
  <a href="https://github.com/sponsors/tomaszcichy9825"><img src="https://img.shields.io/badge/sponsor-%E2%9D%A4-A1A1A1" alt="Sponsor"></a>
</p>

Drag the timeline and every camera follows, without the browser's stutter. Live and recordings share one window and one timeline, and a list beside them shows what happened that day.

![Porthole with three cameras, the activity list and the timeline](assets/screenshot.png)

<p align="center"><sub>Shown with generated test footage.</sub></p>

**Status: pre-alpha.** It works, and things will still change.

## Install

Needs macOS 15 or later on Apple silicon, and a Frigate server.

Download the disk image from [Releases](https://github.com/tomaszcichy9825/porthole/releases), open it and drag Porthole to Applications. Or build it yourself: see [Development](#development).

## Using it

Open the app and enter your Frigate address. The user and password are optional; the password is kept in your Mac's Keychain.

| Do this | To |
|---|---|
| Drag or scroll the timeline | Move through time on all cameras |
| Click the timeline | Jump to that moment |
| Pinch, ⌘-scroll, or ↑ ↓ | Zoom the timeline |
| Click a camera | Enlarge it; click again or press Esc to go back |
| Scroll on an enlarged camera | Magnify it; drag to look around |
| Click something in the activity list | Play it |
| Click the date, or D | Choose a day; days without recordings are dim |
| Space | Play or pause |
| ← → | Step 10 seconds (with ⇧, one minute) |
| [ ] | Previous or next activity |
| S, C | Save a picture or a clip to Downloads |
| V | Hide, rename and arrange cameras |
| A, M, F | Activity list, sound of recordings, full screen |
| L | Back to live |
| ⌘, | Change server |

The gear button lists every shortcut.

Lanes show what was recorded, how much movement there was, and detections. Dark stretches have no recording. For cameras without detections, the activity list shows the day's busiest moments instead.

Live view has no sound yet.

## How it is fast

While you drag, Porthole shows Frigate's small preview clips, which it downloads ahead and decodes in hardware. When you stop, the full recording opens at that exact moment and replaces the preview. See [the design](docs/superpowers/specs/2027-01-01-blood-desktop-design.md).

Live view uses the live streams (go2rtc) configured in Frigate.

## Development

Needs macOS 15 or later on Apple silicon, Xcode's command line tools, and [Blood](https://github.com/anomalyco/blood) 0.0.30.

```sh
make run        # build and open the app
make install    # build it and put it in your Applications folder
make test       # unit tests
make mock       # a fake Frigate with generated footage on localhost:5055
make selfcheck  # drive the app against `make mock` and check every picture
```

`make app` signs with your Developer ID certificate if your keychain has one. Without one it signs ad hoc, and macOS asks again for Keychain access after every rebuild.

## Support

Porthole is free and open source, with no paywalls and no feature gating. If you find it useful, you can [sponsor development](https://github.com/sponsors/tomaszcichy9825).

## Licence

[MPL-2.0](LICENSE).

Porthole is an independent third-party client and is not affiliated with or endorsed by the Frigate project. Frigate is a trademark of its respective owners.
