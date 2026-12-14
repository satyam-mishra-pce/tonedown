# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

The product itself is a native macOS app. `web` here covers its public website in `site/`.

## Stack

Website: static HTML, CSS and JavaScript in `site/`, no build step. Deploys to any static host.
App: Swift package (`Package.swift`), macOS 26 Tahoe or later, real-time core in C (`Sources/CToneDownDSP`).

## Users

- Parents whose kids are within earshot of YouTube, games, shows and movies playing on a Mac.
- Adults who would rather not hear swearing themselves: personal preference, faith, or a calmer evening at the desk.

## Product Purpose

ToneDown bleeps swearing out of everything a Mac plays, before the sound reaches the speakers. Success is watching or
listening to anything without hearing the words you chose to filter, and without having to pick "clean" content.

## Positioning

System-wide and live. ToneDown taps the audio of every app with a Core Audio process tap, holds it back 2 seconds,
runs Apple's on-device speech model over it in that gap, and marks the exact stretch of each flagged word in the delay
line, so the word is replaced before it plays. Its audio driver reports the delay to video players the way AirPlay
speakers do, so they hold the picture back by the same amount and lip sync stays right. It works with any app, not a single streaming service or pre-made
filter files, and the sound never leaves the Mac.

## Operating Context

- Runs on the Mac while the person watches or listens in any app: browsers, streaming apps, music, podcasts, games.
- Needs the "Screen & System Audio Recording" permission (System Settings, Privacy & Security).
- Picture sync needs ToneDown's Core Audio driver, installed once from Settings with an administrator password. While
  filtering is on, "ToneDown" is the Mac's sound output; the volume keys work as usual and reach the real speakers.
- Downloads Apple's on-device English speech model once.
- Plays through the current output device and restarts on its own when the output device changes (headphones, AirPods).
- FaceTime, Zoom, Microsoft Teams, Slack, Discord, Webex and VoiceOver bypass ToneDown by default, so calls and assistive
  speech are never delayed. People can add or remove apps in Settings > Apps.
- Lives in the menu bar: an on/off switch, live captions of what's playing (caught words masked), counts of words
  bleeped and caught in time, and recently bleeped words. A welcome window handles the permission and model download.
  Settings has General, Detection, Words, Apps, Family and Advanced tabs.

## Capabilities and Constraints

- Delay: 2 s by default, adjustable from 0.4 to 6 s. More delay catches more. With the driver, Safari, Chrome, Firefox,
  QuickTime and other players hold the picture back to match (measured within 25 ms of the sound); videos take that
  long to start, and after a pause the buffered sound plays out. Without the driver the sound trails the picture by
  the delay. At 0.4 s almost nothing is caught in time: words are pinned down about 0.5 s after they end.
- Replacement: a beep (1 kHz by default; pitch and volume adjustable, with a preview) or silence.
- Word groups: strong profanity, moderate profanity, sexual terms and slurs are on by default; mild language
  ("damn", "hell", "crap", "bloody") and religious exclamations ("oh my God", "Jesus Christ") are off by default.
  People can add their own words and phrases, and words that are always allowed.
- Avoids the famous false positives: Scunthorpe, cocktail, cockpit, peacock, Dickens, Hitchcock, shiitake, hello.
- Detection: every 0.3 s the last 2.5 s of sound is re-transcribed; the on-device model finishes such a clip in tens of
  milliseconds and returns per-word timings; a word is usually pinned within about a second of being captured. Each
  flagged word gets 0.06 s of padding before and 0.08 s after.
- On screen, caught words are only ever shown masked: first letter, then asterisks ("s***").
- Optional live captions with caught words masked.
- Sound sits in an in-memory loop of about 20 seconds and is overwritten as it goes; nothing is recorded to disk.
- If ToneDown stops or crashes, the tap goes away and the Mac's sound returns to normal.
- English only, with regional variants (US, UK and others the speech model supports).
- Not perfect: mumbled words, loud music and very fast speech can slip through. The app records misses internally.
- Free. Open source on GitHub; the app ships as a DMG on GitHub Releases. Optional donations.
- Undecided: the donation destination, the GitHub repository URL, the download URL, the maker's name.

## Brand Commitments

- Name: ToneDown.
- The mark: quotation marks around a coral bar. What was said, with the word taken out.
- App icon: the mark as a 3D render on a graphite squircle, with white porcelain quotation marks and a glowing coral
  bleep bar (`Resources/AppIcon.icns`). Menu bar glyph: the same mark as a one-colour template, drawn in
  `Sources/ToneDown/QuoteGlyph.swift`. When filtering is off the bar is gone and the marks are dimmed. Sources for
  both are outside this repository (README, "Icon and glyph sources"). Bleep accent: coral `#FF6B57`.
- The app's own copy names YouTube, Netflix, podcasts and games as working sources.
- Free to use, with a request for donations. No ads, no account.
- Website look (binding, from the user): inspired by Apple's design, and by the borderless "depth is fill" UI of
  `../project-x` (no outlines, rings or hairlines; surfaces separate by fill).

## Evidence on Hand

- The app's own figures above, from the source in `Sources/`.
- `scripts/make-test-corpus.sh`: spoken test dialog, fast speech, noisy speech, and a clean control of near-miss words.
- No testimonials, user counts, press, ratings or measured accuracy rates exist. Do not invent them.
- Real UI renders with built-in sample data: `ToneDown --snapshot <dir>` writes them (see `build/snapshots/`). The
  sample numbers in them (for example "93% caught in time") are preview data, not measurements.

## Product Principles

1. Catch it before it plays: the delay is the product, so explain it rather than hide it.
2. The sound stays on the Mac.
3. Be honest about the trade-offs: the delay, the misses, English only.
4. Conversations are never delayed.
5. Free to use; support is voluntary and never nagged.
