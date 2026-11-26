# TRACKpad

A macOS menu bar app that plays songs through your MacBook's trackpad. There's no speaker in a
trackpad, just the haptic motor that fakes the click. TRACKpad drives that motor fast enough to make
notes you can hear.

## Build and run

Needs a Force Touch trackpad (MacBook 2015 or later, or Magic Trackpad 2) and Xcode or the
Command Line Tools.

```sh
./build.sh
```

This builds `~/Applications/TRACKpad.app` and starts it. Click the ♪ in the menu bar.

Set the Mac on a table and keep your hands off the glass. It's quiet, and loudest that way.

## Features

- Play, pause, previous and next, with a position bar and 10-second skips
- Speed and volume sliders that change a song while it plays
- Import a MIDI file: pick a `.mid`, name it, optionally choose a starting bar, and it's saved as a song
- Remove songs from the list (song files go to the Trash)

## Song files

Songs live in `~/TrackpadSongs/songs/` as plain text:

```
title: Twinkle Twinkle Little Star
bpm: 100
C6 C6 G6 G6 A6 A6 G6:2     # ":2" = two beats (default 1), "R" = rest, " #" starts a comment
```

Notes are a name and an octave (`C6`, `F#6`, `Bb5`). Octave 6 is where the trackpad is loudest.
See `examples/` for a sample.

## Credits

The motor code is adapted from [NO SPEAKER](https://github.com/os6/nospeaker) by Cody Collier (MIT).
MultitouchSupport is a private macOS framework, so a macOS update could break this.
