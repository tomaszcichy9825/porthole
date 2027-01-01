# Porthole desktop: design

Porthole becomes a Mac desktop app written in Blood. The Expo app is removed once this one covers it.

## Goal

Dragging through recordings must feel like dragging a local file. Target: a new frame on every display refresh inside footage that has been cached, for every visible camera at once.

## Window

One dark window, mostly video. All cameras sit in a grid; clicking one enlarges it. Below them is one shared timeline with a lane per camera showing recorded time, motion and events. The playhead stays in the centre and the timeline moves under it. Live is the right-hand end of the timeline, not a separate mode. There are no tabs.

## Parts

| Part | Job |
|---|---|
| `src/timeline.blood` | Zoom, time-to-pixel maths, labels, gaps in recordings |
| `src/api.blood` | Parse Frigate's JSON |
| `src/fmp4.blood` | Split the live stream into decodable samples |
| `src/lanes.blood` | Draw the timeline lanes into a texture |
| `src/app.blood` | State, messages and layout |
| `src/main.blood` | Event loop, requests, choosing which frame to show |
| `media/media.m` | Thin bridge to Apple's networking, Keychain and video decoder |

Apple's APIs for these jobs are Objective-C with delegates and blocks, so the bridge is Objective-C, as Blood's own `ui` package does. Decisions stay in Blood; the bridge only carries them out.

## Showing a moment in the past

1. **Dragging:** Frigate's hourly preview clips (180 px high, about one frame a second) are downloaded ahead and kept on disk. Their compressed samples stay in memory. A seek decodes at most one 40-frame group on a per-camera worker, which always jumps to the newest target and drops the ones in between.
2. **Stopping:** after a short pause the recording opens at that moment, paused, and its full-resolution frame replaces the preview.
3. **Playing:** 1x and 2x play the recording. Faster speeds step through the preview clips.

Frigate joins recordings without their gaps, so player time is mapped to clock time through the list of recorded segments.

## Live

Live uses go2rtc's fragmented MP4 over WebSocket (`/live/mse/api/ws`) through Frigate's own address. RTSP is not used: it needed a second port and failed under the Mac sandbox.

## Login

A native panel takes the address, user and password. The password goes to the Keychain and never enters Blood code. An expired session logs in again once.

## Left out

Mobile, PTZ, several servers, deleting events, two-way audio.

## Testing

`tools/mock_frigate.py` serves generated footage whose clock is encoded in the picture, so a test can read a frame and check that it is the moment that was asked for.
