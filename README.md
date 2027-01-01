<p align="center">
  <img src="assets/readme/hero.webp" alt="Porthole. Scrub every camera at once. A round ship's window shows a harbour, in daylight left of an orange playhead and at night right of it.">
</p>

<p align="center">
  <b>Every camera, one timeline, no stutter.</b><br>
  No browser, no Electron, no cloud. Just a 1.7 MB Mac app, and a little blood.
</p>

<p align="center">
  <a href="https://github.com/tomaszcichy9825/porthole/releases/latest"><img src="https://img.shields.io/badge/Download_for_Mac-FF5230?style=for-the-badge&logo=apple&logoColor=white" alt="Download for Mac"></a>
  <a href="https://github.com/anomalyco/blood"><img src="https://img.shields.io/badge/written_in-Blood-C4122F?style=for-the-badge&labelColor=1C1C1C" alt="Written in Blood"></a>
  <a href="https://frigate.video"><img src="https://img.shields.io/badge/works_with-Frigate-4FDB9A?style=for-the-badge&labelColor=1C1C1C" alt="Works with Frigate"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/licence-MPL--2.0-B794FF?style=for-the-badge&labelColor=1C1C1C" alt="MPL-2.0 licence"></a>
</p>

<p align="center">
  <img src="assets/readme/scrub.webp" alt="Dragging the timeline across an hour: on all four cameras the sun sets, the lights come on, and people, cars and boats pass">
</p>

<p align="center"><sub>The real app, dragging through an hour. The footage is drawn for this page, so nobody's home is on show.</sub></p>

## Why it exists

Looking for one moment across several cameras in a browser means dragging, waiting, and dragging again. Porthole is built around that one job: **grab the timeline and every camera moves with your hand.** Let go, and the full recording takes over at that exact second.

## What it does

| | |
|---|---|
| **Scrub everything** | All cameras follow one playhead, live and recorded, in one window |
| **See the day at a glance** | Each camera has its own lane: movement as a waveform, people, vehicles and animals in colour |
| **Jump to what happened** | The activity list shows every detection. Click one and it plays |
| **Get closer** | Enlarge a camera, then scroll to magnify and drag to look around |
| **Play at your pace** | 1×, 2×, 8× and 60×, stepping over gaps in the recording |
| **Keep the moment** | Save a picture, or a clip of up to 15 minutes, to Downloads |
| **Arrange it your way** | Hide, rename and lay out cameras; hover the timeline to see the time |
| **Stay private** | It talks to your Frigate server, and the password stays in your Mac's Keychain |

<table>
  <tr>
    <td width="50%"><img src="assets/readme/large.webp" alt="One large camera with three small ones beside it"><br><b>One large, the rest beside it</b></td>
    <td width="50%"><img src="assets/readme/focus.webp" alt="The harbour camera enlarged, with only its own activity listed"><br><b>One camera, all the room</b></td>
  </tr>
  <tr>
    <td><img src="assets/readme/date.webp" alt="A calendar in which days without recordings are dim"><br><b>Any day you have recordings for</b></td>
    <td><img src="assets/readme/save.webp" alt="Choosing a camera and a length for a clip"><br><b>Clips in two clicks</b></td>
  </tr>
</table>

## Install

1. Download the disk image from [the latest release](https://github.com/tomaszcichy9825/porthole/releases/latest).
2. Open it and drag **Porthole** to **Applications**.
3. Open Porthole and enter your Frigate address. User and password are optional.

It is signed and notarised by Apple, so it opens without warnings. You need an Apple silicon Mac with macOS 15 or later, and a Frigate server.

> **Porthole is pre-alpha.** It works, and things will still change. Live view has no sound yet.

## Controls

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

## How it is fast

1. **While you drag,** Porthole shows Frigate's small preview clips. They are downloaded ahead and decoded in hardware, so the pictures keep up with your hand.
2. **When you stop,** the full recording opens at that exact moment and replaces the preview.
3. **Live** comes straight from the go2rtc streams you already have in Frigate.

It is written in [Blood](https://github.com/anomalyco/blood), with a thin Objective-C layer for the parts only macOS offers, such as video decoding and the Keychain. `make selfcheck` drags across three cameras and fails below 60 updates a second. There is more in [the design](docs/superpowers/specs/2027-01-01-blood-desktop-design.md).

For cameras without detections, the activity list shows the day's busiest moments instead. Dark stretches in a lane have no recording.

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
