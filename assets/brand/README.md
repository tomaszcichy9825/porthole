# Porthole brand

The SVG files are the originals. `desktop/icon.icns` is made from `icon.svg` with `make icon`.

## The mark

A round window with the playhead in it. Left of the line is what is recorded, in full strength; right of it what is still to come, faint. The app draws the same line through its timeline.

| File | Use |
|---|---|
| `mark.svg` | Light backgrounds |
| `mark-dark.svg` | Dark backgrounds |
| `mark-mono.svg` | One colour (uses `currentColor`) |
| `wordmark.svg`, `wordmark-dark.svg` | Mark and name, with the letters drawn as paths |
| `icon.svg` | App icon (1024 by 1024) |

## Colours

The same values are in `desktop/src/look.blood`. Everything is neutral grey, so that the pictures are the only thing with colour. One accent marks the present, and each kind of activity has a colour.

| Name | Hex | Role |
|---|---|---|
| Back | `#0E0E0E` | window |
| Card | `#1C1C1C` | groups of buttons, hovered rows |
| Lift | `#383838` | chosen button |
| White | `#F7F7F7` | text, play button, chosen filter and day |
| Grey | `#A1A1A1` | secondary text, movement |
| Accent | `#FF5230` | playhead, live dot |
| Live | `#DB3818` | the accent, dark enough to carry white text |
| Person | `#FFC245` | people |
| Vehicle | `#B794FF` | vehicles |
| Animal | `#4FDB9A` | animals |

## Type

The app uses the Mac's own typeface, with equal-width digits for every clock. The name in the wordmark is drawn for this project: one line of even width with round ends, built from the same circle as the mark.
