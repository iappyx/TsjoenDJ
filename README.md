<p align="center"><img src="screenshots/icon.png" width="128" alt="Tsjoen DJ icon"></p>

# Tsjoen DJ

*Tsjoen (say "choon") comes from the Frisian* tsjoene, *to do magic.*

**A free, native Mac DJ app for your own music.** Two or four decks, a full mixer, effects and a sampler, with
software that knows where the drop is, who is singing, and what mixes well next, and that takes a track apart into
voice, drums and bass while it plays. And after the night, you can replay your set and fix what went wrong.

Great DJ software shouldn't cost you a subscription. Tsjoen DJ is free and open source: no monthly fee, no account,
nothing locked away. It runs on your Mac only, with no telemetry, and never changes your music files.

![Two synced tracks in Tsjoen DJ, with their waveforms, the mixer, the effects and the library](screenshots/playing.jpg)

> Version 1.0. What it can't do yet is listed [below](#not-there-yet).

## What's in it

**The music keeps playing**
- The sound runs in a program of its own. If the app crashes, the music goes on; if the sound engine crashes, it is
  started again where it was
- Quit the app and keep the music playing, if you like. Open it again and it takes over where the music is
- Music moves to another output when your audio device disappears
- Gig mode keeps your Mac awake, stops background work, shows the health of your set, and steps in when nothing is
  lined up. It has a panic button

**It understands your music**
- Beats, key, energy and sections of every track, found on your Mac, with a live countdown to the next drop or break.
  Point at the coloured strip under a waveform to see which part is which; ⌥-click a part to jump to it
- Beatgrids that follow tracks recorded from vinyl, and an editor for when one is wrong; right-click a track or the tempo on a deck and choose Analyse Again to start over
- **Take a track apart while it plays**: switch its voice, music, drums or bass off and on, or turn one down part of
  the way with the levels button next to them. The voice is split with what macOS has built in; drums and bass need a
  free model that the app offers to download once (146 MB). A track is split in the background in a few seconds, and
  the buttons work as soon as the part under the playhead is done

**Mixing**
- Beat sync, keylock, key shift, loops, loop rolls, eight hot cues, beat jump, slip, reverse, brake and scratching
- **Phrases**: a meter next to the countdown shows the bar of the eight-bar phrase each deck is at, and turns green when
  two decks are in step. ⇧ with Sync lines the phrases up. ⇧ with Play, a hot cue, a loop, a jump or a part waits for
  the next phrase and counts down to it; Esc calls it off
- **Cues at the sections**, if you like (Settings ▸ Mixing): empty pads get the intro, drops and breaks of a track for
  as long as it is on the deck, and right-click keeps one
- **Saved loops**: press an empty hot cue while a loop plays, and that pad starts the loop again later, also
  another night. ‹ Move and Move › shift a running loop by its own length
- **Slicer**: eight pads for the eight beats of the two bars that are playing. Hold one to repeat it; let go and the
  song carries on where it would have been
- Three-band EQ that can cut a band completely, automatic gain and a limiter. The filter knob of each channel can
  also be noise, crush, space or dub echo: click its name to choose
- Sixteen effects in time with the music, from echo and tape echo to wobble, spiral, vinyl, pump, pitch and compressor
- A sampler with 16 pads in four banks for your own sounds. **Grab** puts the last beats of the mix on a pad, as a
  loop that keeps time
- **A microphone** with talkover: the music goes down while you speak. Echo and reverb on your voice, in your recordings too
- Headphones on the same device or on a second one, kept in time with the speakers
- **A mixer outside the app**: with a club mixer or an audio interface of several outputs, each deck (and the stack,
  sampler and mic) goes to outputs of its own and the mixer does the mixing (Settings ▸ Audio ▸ Mixer)
- **MIDI clock out** for drum machines, grooveboxes and other software: 24 pulses a beat at the tempo of the decks,
  and CLOCK starts them on the next phrase
- **Preview** a track from the library in your headphones without loading it: the headphones button on its cover. With
  headphones on a second device it plays next to the mix; otherwise only while no deck plays
- **Any MIDI controller**: Settings ▸ Controllers asks you to press or move each control once. Jog wheels scratch and
  nudge, buttons light up, and knobs only take over once they reach the value on screen
- Next Up: suggestions from your own library, with the reasons
- **Find a Way There**: right-click a track and get a route to it from what is playing, in steps that each mix well in
  tempo and key. Swap any step, save the route as a crate, or let Automix follow it
- **Plan the Set**: see a crate as a set on a timeline, with its length, energy and tempo, and a green, orange or red
  dot for every change. Drag tracks to reorder, fill a clashing gap with a track that fits both sides, and let Automix
  play the set in order
- A Mix button with seven transitions. They let one person sing at a time, and Acapella Mix puts the singer of one track
  over the music of the next
- Automix, for when you want to dance too

**Your library**
- MP3, AAC, FLAC, ALAC, WAV, AIFF, Ogg Vorbis and Opus
- Instant search, for example `bpm:120-126 key:8A`, and one click for tracks that mix well with what is playing
- Star ratings, eight colours, comments and your own tags, all searchable: `rating:4-5 color:teal tag:warm-up`
- Crates, and **smart crates** that fill themselves from rules such as "4 stars or more, 120 to 126 BPM, not played
  for a month"
- Playlists in and out (M3U), and a history of your sets with tracklists
- **Undo** (⌘Z) and Redo for ratings, colours, tags, comments, crates, smart crates and hot cues, also a crate you
  deleted or a set you reordered
- A backup of your library on every day you use the app, and Settings ▸ Library ▸ Restore Backup… to go back to one
- Moved or renamed files are found again with their ratings, tags and cues; for the rest there is Locate… in the
  track's menu
- Recording to 24-bit WAV

![Stem Lanes: drums, bass, voice and the rest of each track in rows of their own, with the drums of deck A switched off](screenshots/stems.jpg)

![Four decks, each with its own colour, and the sampler](screenshots/four-decks.jpg)

**Four layouts** (View menu, ⌘⌥1 to ⌘⌥4): Standard; Performance, with bigger waveforms and the effects and
sampler but no library; Prep, with small decks and a big library; and Stack, below. **Three themes**: Dark, Midnight (pure black)
and Daylight (easier to read in a bright room). **Seven waveform styles**: Moonlight, Moonlight with Stems, Stem
Lanes (one row each for drums, bass, voice and the rest), Bass Below (bass grows down, highs grow up), Beat Blocks
(snapped to the beatgrid), Body and Peaks, and Neon Lines; in deck colours, spectrum colours or white. **Every deck
can have its own colour**: click its letter next to the waveform to pick one, or set them in Settings.

![The Prep layout: small decks and a big library with ratings, colours, tags and smart crates](screenshots/library.jpg)

## The Stack: mash tracks up live

View ▸ Layout ▸ Stack (⌘⌥4) keeps the decks and the mixer on top and puts the Stack below them. Click a part of a
playing deck (the whole track, its drums, bass or voice, or the rest of the music) and its next bars become a loop
that plays on in time, also after the deck stops. Layer up to eight loops from different tracks into something new.

- Catch 1, 2, 4 or 8 bars at a time. A loop is cut to the tempo of the stack and keeps the key it was played in
- A caught part leaves its deck, so it is not heard twice. Choose Keep to leave it playing there as well, or hold ⇧
  for one catch
- Per loop: on or off on the next bar, solo, half or double, reverse, key up or down (with a ✓ when it fits the
  others), echo, roll, filter, level, and a 16-step pattern to rearrange its slices
- Scenes on F1 to F4 (Build, Drop, Break and Outro), **Bounce** to record everything that plays into one new loop,
  **Drop** to keep a single loop for as long as you hold it, and **Clear** to start again
- Catch the next beat onto a sampler pad, or the next bars of your microphone
- The **MASH** channel in the mixer is the fader of the stack. While the stack plays, the crossfader runs from A
  through the stack to B, with only the stack in the middle. With the stack quiet it is the usual crossfader
- **Into A** or **Into B** starts that deck on the next bar, in time with the stack, and hands everything over to it
  in four steps while the crossfader slides across

![The Stack layout: a loop from each deck under the decks and the mixer, with the MASH channel between the deck channels](screenshots/stack.jpg)

## Replay and fix your sets

Tsjoen DJ writes down everything you do while you play. Afterwards you can play the set again on the decks, with every
fader and knob moving as you moved it, and fix the moments that went wrong.

- **The whole night on one timeline**: the tracks on each deck, the transitions with their names, and the music itself
- **Tips**: two basslines at once, beats out of step, two singers at once, too loud, silence. Each with a Listen
  button, and most with a fix that you hear right away
- **Every action in plain words**, per track: “Fader A down, over 8 bars”, “B Low off”, “Echo on”
- **Take over**: touch any control during the replay and play that part again yourself. Hand back, and the rest of the
  set goes on as you played it
- Move a transition a bar earlier or later, or put a transition of the Mix button in its place
- **Before and after**: the original is never changed, and everything can be undone
- **Save as Recording**: a WAV file of the fixed set with a CUE sheet and a track list

Open a set from History in the library and choose **Replay and Fix**.

![A set being replayed, with its timeline and a tip about two basslines at once](screenshots/replay.jpg)

## Keys

| | Deck A | Deck B |
|---|---|---|
| Cue, play, sync, loop | Q W E R | I O P U |
| Nudge back, forward | A S | K L |
| Voice on or off | D | J |
| Hot cues 1 to 4 | 1 2 3 4 | 7 8 9 0 |
| Load the selected track | ⌘1 | ⌘2 |

With four decks, Tab moves these keys to C and D, and ⌘3 and ⌘4 load them. In the Stack layout ⇧1 to ⇧8 switch
the loops on and off, and F1 to F4 call up the scenes. The sampler is on Z X C V B N M and the
comma. ⌘K finds every track and most actions, ⌘F searches the library and ⌘R records. The list is also in the app:
Help ▸ Keyboard Shortcuts.

## Settings

Tsjoen DJ ▸ Settings (⌘,) has a search field and the theme, layout, waveform style and deck colours, the audio devices and buffer, where
recordings go, the tempo range, how the Mix button behaves, splitting voices and the drums and bass model, your music
folders and how much disk space prepared tracks may use.

<img src="screenshots/settings.png" width="560" alt="The Mixing page of Settings">

Something not right? Help ▸ Report a Problem (⇧⌘R) keeps that moment in a folder on your Mac: your note, the state of
the decks, the last messages and every move of the set, so it can be played back exactly.

## Not there yet

- The Stack in replays: a replayed set does not bring back the loops of the stack
- Ready-made layouts for particular controller models, and controllers that use HID instead of MIDI

## Download

Get the latest zip from [**Releases**](../../releases/latest). For Macs with Apple Silicon, macOS 27 or newer.

1. Unzip it and drag **Tsjoen DJ** to your **Applications** folder.
2. Open it. macOS says that it can't verify the developer, because the app is not notarised by Apple, which needs a paid
   developer account. Click **Done**.
3. Open **System Settings ▸ Privacy & Security**, scroll down to **Security** and click **Open Anyway**. You only do
   this once.

No music at hand? File ▸ Add Demo Tracks makes a few.

## Build

Needs Xcode 27 and Rust. Downloaded crates stay inside the project folder.

```bash
scripts/build-app.sh release --run   # build "build/Tsjoen DJ.app" and open it
scripts/check.sh                     # formatting, lints and license check; needs cargo-deny
```

The sound engine, analysis and library are written in Rust (`core/`), the app in Swift with SwiftUI and Metal (`macos/`).

## License

MIT, see [LICENSE](LICENSE). Software by others in the app: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), also under
About ▸ Acknowledgements.

Drums and bass are separated with the 4-stem model of [Spleeter](https://github.com/deezer/spleeter) by Deezer
Research (MIT License, © Deezer SA). The model is not part of this repository or the app: the app downloads it from
Deezer's release page when you ask for it, checks its SHA-256, and keeps the license next to it.
