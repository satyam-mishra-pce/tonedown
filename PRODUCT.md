# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

The product itself is a native macOS app. `web` here covers its public website (in `portfolio-nextjs/public/apps/tonedown`).

## Stack

Website: static HTML, CSS and JavaScript, no build step. It lives in the maker's portfolio repo, `portfolio-nextjs/public/apps/tonedown`, and is published at https://www.satyx.dev/apps/tonedown. There is no tonedown domain.
App: Swift package (`Package.swift`), macOS 26 Tahoe or later, real-time core in C (`Sources/CToneDownDSP`).

## Users

- Parents whose kids are within earshot of YouTube, games, shows and movies playing on a Mac.
- Adults who would rather not hear swearing themselves: personal preference, faith, or a calmer evening at the desk.

## Product Purpose

ToneDown bleeps swearing out of everything a Mac plays, before the sound reaches the speakers. Success is watching or
listening to anything without hearing the words you chose to filter, and without having to pick "clean" content.

## Positioning

System-wide and live. ToneDown taps the audio of every app with a Core Audio process tap, holds it back 0.2 seconds,
and marks the stretch of each flagged word in the delay line so a beep replaces it as it plays. It finds the words the
best way it has: by listening to a local video or audio file ahead of the player, by following a YouTube video's
captions or a song's lyrics (opt-in), or by listening live with Apple's on-device speech model. Its audio driver reports
the delay to video players the way AirPlay speakers do, so they hold the picture back by the same amount and lip sync
stays right. It works with any app, not a single streaming service or pre-made filter files, and the sound never leaves
the Mac.

## Operating Context

- Runs on the Mac while the person watches or listens in any app: browsers, streaming apps, music, podcasts, games.
- Needs the "Screen & System Audio Recording" permission (System Settings, Privacy & Security).
- Picture sync needs ToneDown's Core Audio driver, installed once from Settings with an administrator password. While
  filtering is on, "ToneDown" is the Mac's sound output; the volume keys work as usual and reach the real speakers.
- Downloads Apple's on-device English speech model once.
- Plays through the current output device and restarts on its own when the output device changes (headphones, AirPods).
- FaceTime, Zoom, Microsoft Teams, Slack, Discord, Webex and VoiceOver bypass ToneDown by default, so calls and assistive
  speech are never delayed. People can add or remove apps in Settings > Apps.
- Lives in the menu bar: an on/off switch with a status line that says how it is finding words (listening live on the
  output device, read ahead, following captions), live captions of what's playing (caught words masked), counts of
  words bleeped and caught, and recently bleeped words. A welcome window handles the permission and the model download
  and offers the audio driver and the caption lookups. Settings has General, Detection, Words, Apps, Family and
  Advanced tabs.
- Apple silicon Macs only: releases are built for arm64.

## Capabilities and Constraints

- Delay: automatic timing holds sound 0.2 s behind. A delay set by hand (Settings > Detection) runs from 0.2 to 6 s,
  and more delay catches more. With the driver, Safari, Chrome, Firefox, QuickTime and other players hold the picture
  back to match; videos take the delay to start, and after a pause the buffered sound plays out. Without the driver the
  sound trails the picture by the delay.
- Three ways to find words, best first: reading a local file ahead (on by default; the file never leaves the Mac),
  following captions or lyrics (off by default; sends a YouTube video's ID, or a song's title, artist, album and length
  to LRCLIB, never audio), and listening live. "Identify other music with Shazam" is a further opt-in that sends Apple
  an audio fingerprint. Reading ahead and following captions usually bleep the whole word; listening live often lets
  the first sound through.
- Replacement: a beep (1 kHz by default; pitch and volume adjustable, with a preview) or silence.
- Word groups: strong profanity, moderate profanity, sexual terms and slurs are on by default; mild language
  ("damn", "hell", "crap", "bloody") and religious exclamations ("oh my God", "Jesus Christ") are off by default.
  People can add their own words and phrases, and words that are always allowed.
- Avoids the famous false positives: Scunthorpe, cocktail, cockpit, peacock, Dickens, Hitchcock, shiitake, hello.
- Listening live at 0.2 s: the last 1.5 s is transcribed again in back-to-back passes of about 48 ms (on an M4), and a
  flagged word counts while it is still being said (`CutoffTracker`); its mark can be taken back if the next pass hears
  a longer innocent word. A delay set by hand from 1 s up uses the older policy: 2.5 s every 0.3 s, waiting for each
  word to end. Each flagged word gets 0.06 s of padding before and 0.08 s after.
- Measured on eight real recordings with 133 swears (README): at 0.2 s listening live, 96 got some bleep and 18 the
  whole word. On four captioned clips with 55 swears, following the captions bleeped 54, 47 of them whole.
- Family setup: locks ToneDown in a child's standard account. Filtering stays on, changes and quitting need an
  administrator's password in macOS's own prompt, it restarts on its own if it is quit or killed, and it keeps notes a
  parent reads in the Family tab ("While you were away"). A deterrent, not a security boundary.
- Licence: the official download is $19 once, for up to 5 Macs, sold through Dodo Payments. It filters nothing until
  its licence key is entered, then everything works. Builds from source run without a licence but without Family
  setup. A child's account locked by Family setup always filters (README, "Licence").
- Updates through Sparkle, from a feed on GitHub Pages. Logs are off by default and never uploaded.
- On screen, caught words are only ever shown masked: first letter, then asterisks ("s***").
- Optional live captions with caught words masked.
- Sound sits in an in-memory loop of about 20 seconds and is overwritten as it goes; nothing is recorded to disk.
- If ToneDown stops or crashes, the tap goes away and the Mac's sound returns to normal.
- English only, with regional variants (US, UK and others the speech model supports).
- Not perfect: mumbled words, loud music and very fast speech can slip through. The app records misses internally.
- Open source under the GPL-3.0, sold as a $19 download. The DMG and the update feed are on GitHub Pages
  (`satyam-mishra-pce.github.io/tonedown-releases`), the source is `github.com/satyam-mishra-pce/tonedown`,
  and the licence is sold through Dodo Payments (LAUNCH.md).
- Undecided: the maker's name.

## Brand Commitments

- Name: ToneDown.
- The mark: quotation marks around a coral bar. What was said, with the word taken out.
- App icon: the mark as a 3D render on a graphite squircle, with white porcelain quotation marks and a glowing coral
  bleep bar (`Resources/AppIcon.icns`). Menu bar glyph: the same mark as a one-colour template, drawn in
  `Sources/ToneDown/QuoteGlyph.swift`. When filtering is off the bar is gone and the marks are dimmed. Sources for
  both are outside this repository (README, "Icon and glyph sources"). Bleep accent: coral `#FF6B57`.
- The app's own copy names YouTube, Netflix, podcasts and games as working sources.
- $19 once, open source. Developers can build it free, without Family setup. No ads, no account, no subscription.
- Website look (binding, from the user): inspired by Apple's design, and by the borderless "depth is fill" UI of
  `../project-x` (no outlines, rings or hairlines; surfaces separate by fill).

## Evidence on Hand

- The app's own figures above, from the source in `Sources/`.
- `scripts/make-test-corpus.sh`: spoken test dialog, fast speech, noisy speech, and a clean control of near-miss words.
- Measured results from test recordings, in README.md ("Listening live", "Following captions and lyrics", "Reading
  local files ahead"). Quote them exactly, with what they were measured on.
- No testimonials, user counts, press or ratings exist. Do not invent them.
- Real UI renders with built-in sample data: `ToneDown --snapshot <dir>` writes them (see `build/snapshots/`). The
  sample numbers in them (for example "93% caught in time") are preview data, not measurements.

## Product Principles

1. Catch it before it plays: the delay is the product, so explain it rather than hide it.
2. The sound stays on the Mac.
3. Be honest about the trade-offs: the delay, the misses, English only.
4. Conversations are never delayed.
5. Paid download, open source. The website asks for $19 once, as you download, with a plain way for developers to build it instead. The app asks for the key once, and never nags after that.
