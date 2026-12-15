# ToneDown

ToneDown is a macOS menu bar app that bleeps swearing out of whatever your Mac plays: YouTube, Netflix, podcasts, games, local files. The listening happens on the Mac. No audio is recorded or uploaded.

## How it works

You can't un-play a sound, so ToneDown holds everything back for a fifth of a second and uses that moment to decide. Video players hold the picture back by the same amount, so lip sync stays right (see [Keeping video in sync](#keeping-video-in-sync)).

1. A Core Audio process tap captures the output of every app except ToneDown and the apps you exclude. The tap is created with `mutedWhenTapped`, so the originals go silent while ToneDown is reading them. If ToneDown quits or crashes, the tap disappears and sound goes back to normal.
2. The captured audio goes into a delay line, a lock-free ring buffer written in C. Playback reads it a fraction of a second behind the capture point. Tap and speakers sit in one private aggregate device driven by a single IOProc, so capture and playback share a clock and can't drift apart.
3. ToneDown finds the words to bleep in one of three ways, and uses the best one it has for what is playing:
   - [Reading a local file ahead](#reading-local-files-ahead). When a player opens a video or audio file, ToneDown listens to the file itself, long before the player gets there.
   - [Following captions or lyrics](#following-captions-and-lyrics). When it has the text for what is playing, it follows along and knows which word comes next.
   - [Listening live](#listening-live). Otherwise it recognizes each word as it is captured.
4. Each way flags frames in the delay line. The playback path swaps flagged frames for a 1 kHz tone or silence, using 4 ms ramps so the edges don't click. A frame stays flagged for as long as any of the three wants it (`MarkBoard`).

## Listening live

The detector downsamples the captured audio to 16 kHz and re-transcribes the most recent 1.5 seconds with Apple's on-device `SpeechTranscriber`, starting each pass as soon as the one before it has finished. A pass takes about 48 ms on an M4 and returns per-word times.

With a delay this short there is no time to wait for a word to end, so the detector acts on the word that is still being said (`CutoffTracker`):

- A filtered word counts even when it is the last thing heard. Its mark is held open past the end of the heard audio until the next pass.
- The newest pass decides the most recent stretch of audio, so a mark can be taken back before it plays. "Dick" is un-marked when the next pass hears "Dickens".
- A later pass that still hears the swear can move the mark's start earlier, never later.

How well this works depends on how fast the recognizer names a word, and it is slowest on fast, unstressed swearing. On one podcast clip it named 8 of 22 swears within 0.3 seconds of their start. Measured on eight real recordings with 133 swears between them (podcasts, stand-up, film and TV scenes):

| Delay | Some of the word bleeped | Bleep began within 80 ms of the word | Recognizer can still make the word out |
| --- | --- | --- | --- |
| 0.2 s, automatic | 96 | 45 | 14 |
| 0.25 s | 107 | 52 | 16 |
| 0.3 s | 108 | 61 | 11 |
| 0.4 s | 115 | 80 | 8 |
| 0.5 s | 126 | 93 | 8 |
| 0.75 s | 127 | 106 | 7 |

At the automatic 0.2 seconds, 96 of the 133 got some bleep and 37 played in full. Where ToneDown caught the word, its first sound usually got out: the bleep began a median 100 ms into the word, with 40% of the word played. So you hear "fu", then the beep. Longer delays catch more, and Settings > Detection has a slider for that. Automatic timing stays at 0.2 seconds so that play and pause feel immediate and sound stays close to the picture. On a clean TED talk the detector bleeped nothing at any of these delays.

Rows from 0.3 seconds up use a 2 second pass every 0.1 seconds, which is what a delay set by hand uses there. It catches as much as back-to-back passes with less work. Below 0.3 seconds the shorter, back-to-back passes matter: at 0.2 seconds they bleeped some of 96 swears, against 87 with 2 second passes every 0.1 seconds, and left 14 that the recognizer can still make out, against 41.

These numbers come from replaying recorded recognizer output through the real delay line (`tonedown-cli replay`), with each pass taking as long as it does on an M4. The truth is what the recognizer finds with the whole recording as context, so words it never hears aren't counted. "Can still make the word out" means a transcription of the output still finds it. Words that play in full mostly count, but not all, because the check transcribes the output only twice.

Hearing "fu" and then a beep is common at this delay. Hiding the whole word needs one of the two ways below.

## Reading local files ahead

A player keeps the file it is playing open, and macOS lets a process list the open files of the user's other processes. So once a second ToneDown looks at the apps that are making sound, and at the frontmost app, for open video and audio files (`MediaFileProbe`). It needs no help from the player and no extra permission.

1. ToneDown decodes the file's sound with AVFoundation and listens to all of it with the recognizer, nearest the player's position first (`LookaheadService`). A file gets four passes on different window grids, because the recognizer misses different words depending on where its windows start. Listening is far faster than playing: the research measured 57 seconds for one pass over a 79 minute title.
2. A waveform lock finds where the player is (`WaveformLock`). The player's output is the file's own audio, so a short stretch of it matches one place in the file. ToneDown compares the shape of the spectrum, 100 times a second, weighted towards the loud frames, so volume, noise and re-encoding don't matter.
3. With the place known, every mark has an exact position in the delay line before the word is even captured. The live detector is switched off while the file's upcoming sound has been listened to.
4. A pause or a seek breaks the match. The lock notices, searches the whole file with the sound that came after the break, and picks up again.

Measured without audio hardware (`tonedown-cli lock-test`, simulated seeks and pauses on four clips, 392 seeks and 155 pauses in all):

| Check | Result |
| --- | --- |
| Time to find the place after a seek | Median 140 to 210 ms by clip. 70 to 89% within 250 ms, 95 to 99% within 400 ms |
| Time to find it again after a pause | Median 102 to 115 ms |
| Error in the place found | Median 1 ms |
| Locks on the wrong place | 1 in 392 seeks, dropped within a quarter of a second |
| Same file at 30 dB lower volume, or re-encoded as 64 kbps AAC | Same results |
| Other speech mixed in 12 dB down | Median about 380 ms after a seek |
| Sound that isn't the file at all, 14 pairs of 3 minute clips | No lock in 13 pairs. Two false locks in one, lasting 0.36 s together |

And through the live audio path at the automatic 0.2 seconds, with the app's self-test recording ToneDown's own output:

- `afplay` playing a 75 second podcast clip: ToneDown was following the file 0.6 seconds in, and all 6 swears were bleeped whole.
- AVPlayer, which QuickTime Player is built on, playing a 4 minute AAC video straight through: 19 of the 22 swears were bleeped whole, and a transcription of the recording finds no swear. The other 3 are words the recognizer doesn't hear in that copy.
- AVPlayer with a 2 second pause and two seeks: ToneDown found its place again each time, and the 5 swears it had found in those stretches were bleeped whole.

Limits:

- Files AVFoundation can read: MP4, MOV, M4A, MP3, WAV, AIFF, FLAC and the like. MKV and WebM files aren't read yet.
- The player must run at normal speed. At another speed the lock doesn't hold and ToneDown listens live.
- A word the recognizer misses in every pass isn't bleeped, and compression makes it miss more. In a simulated run with a 128 kbps AAC copy of the same clip, 19 of the 22 were bleeped, all of them whole. One pass over that copy finds 16 to 19 of them, and eight passes together find 20.
- The first time a file sits in Desktop, Documents or Downloads, macOS asks whether ToneDown may read that folder.
- A swear within about 0.2 seconds after a seek can play before the place is found again.

## Following captions and lyrics

This is off until you turn on "Look up captions and lyrics". With it on, ToneDown asks the browser that is making sound for the addresses of its YouTube tabs, and asks Music or Spotify for the current track. macOS asks you to allow each of those apps once. Then it fetches:

- A YouTube video's captions, from YouTube. Auto-generated captions time every word and usually hide swears as `[ __ ]`.
- A song's lyrics, from [LRCLIB](https://lrclib.net), a free lyrics database. Some songs are timed per word, most per line.

ToneDown follows the text against what the live recognizer hears (`ScriptFollower`). It lines up the last few heard words with the text, so it knows where it is. For a swear that is coming up it then has three sources, best first:

1. The swear itself, once the recognizer has heard it in full.
2. Its neighbours. When the word before the swear has been heard, the bleep starts where that word ends, and it stops where the word after it starts.
3. The clock, when the text times every word. This is a wide guess, because two recognizers place the same word up to a quarter of a second apart. It covers the case where the words just before the swear aren't recognized in time.

A bleep that has started to play keeps its start, so a guess that shifts between passes isn't heard as a stutter.

Measured at the automatic 0.2 seconds on the four test clips whose YouTube captions hide swears, 55 swears in all:

| | Some of the word bleeped | Whole word bleeped |
| --- | --- | --- |
| Listening only | 46 | 19 |
| With the captions | 54 | 47 |

Word times for this comparison are the median over the live passes, because two transcriptions of the same audio place a word up to 150 ms apart. On a clean talk with captions, nothing was bleeped. On a song (CeeLo Green's "Fuck You", official video) the recognizer alone hears 10 of the swears. With the captions, 9 of those 10 were bleeped, 7 of them whole, against 5 and 2 listening alone. The captions mark 22 swears, and ToneDown also bleeps the ones the recognizer can't hear over the music, placed by their neighbours or the clock. Those guesses are wide: about 12 seconds of the 4 minute song were bleeped more than 0.8 seconds from any swear in the captions. Through the live audio path at 0.2 seconds, with the captions looked up by the app: following began 1.4 seconds into a 75 second clip, all 6 swears were bleeped whole, and a transcription of the recording finds none. Listening alone, the app bleeped some of all 6, one of them whole, and 2 could still be made out.

Limits, and what this sends:

- A lookup sends the video's ID to YouTube, or the song's title, artist, album and length to LRCLIB. No audio is sent. Only addresses of YouTube pages are read out of the browser.
- YouTube has no public API for another video's captions. ToneDown asks the way YouTube's iOS app does. That is unofficial, it is against YouTube's terms of service, and it can stop working when YouTube changes it.
- YouTube's newer auto captions leave swears out altogether instead of hiding them. Three of the seven captioned test videos are like that. For those the captions don't help, and ToneDown listens live as usual.
- Firefox doesn't answer questions about its tabs, so this works in Safari and in Chromium browsers.
- Reading the tabs and asking Music or Spotify need the user's consent in a macOS prompt, once per app. Reading Safari's tabs and Music's current track was tested with the prompt in a hardened build. Spotify hasn't been tested.
- Music doesn't say what is playing when it plays something from the iTunes Store that isn't in the library: it reports "playing" but has no current track. Songs in the library work.
- Films and series on paid services aren't covered. Subtitle databases need a key and an account, and no service finds a title from a line of dialogue.

"Identify music with Shazam" is a second switch. It sends a fingerprint of a few seconds of audio to Apple to name a song playing anywhere, then looks up its lyrics. It needs the ShazamKit App Service enabled for the App ID `dev.tonedown.ToneDown` in the Apple developer account, which is done. It needs no entitlement or provisioning profile. Without the App Service every match fails with ShazamCore error 102. To check a match from the signed app: `open -n -W build/ToneDown.app --args --test-shazam song.wav report.txt`.

## The delay

Timing is automatic unless you set a delay by hand in Settings > Detection. Automatic timing holds sound 0.2 seconds behind, whatever ToneDown knows about what is playing. That keeps play, pause and seek feeling immediate, and keeps sound close to the picture even without the audio driver. The cost is the first sound of a swear, when ToneDown can only listen.

A delay set by hand is fixed, from 0.2 to 6 seconds. A longer one lets the live detector hear more of each word before it plays (see the table in [Listening live](#listening-live)). From 1 second up ToneDown uses its older policy, which waits for each word to finish and re-transcribes 2.5 seconds every 0.3 seconds. Changing the delay skips or inserts a little sound, and players restart their audio when they are told the new latency.

## Keeping video in sync

Sound that runs 0.2 seconds behind its picture looks wrong. People start to notice at around a tenth of a second. So ToneDown makes the picture wait. Every video player on macOS asks the output device how much latency it has and holds the picture back by that much. That's how video stays in sync with AirPlay speakers (about 2 seconds) and AirPods. ToneDown ships a small Core Audio driver (`Driver/ToneDownDriver.c`) that publishes an output device called "ToneDown" and reports ToneDown's delay as its latency.

1. While filtering is on, the ToneDown device is the default output. Apps play into it and it throws the sound away. The tap still hears them, and ToneDown plays the delayed, censored copy on the real speakers at the moment the players expect it.
2. The reported latency is the delay plus one IO cycle of the aggregate device (two buffers plus both safety offsets), plus the speakers' own latency, minus 8.2 ms. The tap hands audio over 8.2 ms before the device's presentation time, measured the same for apps with 128 to 4096 frame buffers. On a MacBook Pro the sound lands within 0.1 ms of where players expect it.
3. The volume keys act on the ToneDown device. ToneDown copies the volume to the real speakers, or applies it in software when the output has no volume control of its own.
4. Excluded apps play into the ToneDown device too, so a second tap picks them up and plays them with no delay. While a call app uses the microphone, ToneDown hands the default output back to the real device, so the call's echo cancellation and video don't see the latency.
5. The device only exists while ToneDown sends its heartbeat, once a second. If ToneDown quits or crashes, the device disappears within 5 seconds and macOS falls back to the speakers.

Install the driver from the welcome window or from Settings > General > Video. It asks for an administrator password once, copies `ToneDown.driver` into `/Library/Audio/Plug-Ins/HAL` and restarts Core Audio, so sound drops out for a second. `make driver-install` does the same from a terminal. Without the driver, ToneDown works as before and sound trails the picture by the delay.

## Web video without delay

This part is experimental and off by default. It needs a browser extension that isn't in the Chrome Web Store. Its settings are hidden. Show them with `defaults write dev.tonedown.ToneDown ShowBrowserExtension -bool true`, then turn it on in Settings > Advanced > Browser extension.

A web player loads a video's sound 20 to 50 seconds before it plays. ToneDown's browser extension passes that audio to the app as the player loads it, so ToneDown listens ahead instead of holding the sound back. The bleeps happen inside the page, timed to the video's own clock. Nothing is delayed, so play, pause and seek respond at once.

1. A script in the page wraps `MediaSource.addSourceBuffer` and `SourceBuffer.appendBuffer`. It copies each audio append and sends it through the extension to a native messaging host, `tonedown-bridge`, which relays it to the app over a Unix socket. Nothing leaves the Mac.
2. ToneDown demuxes the bytes (WebM or fragmented MP4), decodes them with AudioToolbox (Opus, AAC, HE-AAC or xHE-AAC) and places the sound on the video's timeline.
3. It transcribes outward from the playhead: a short window at the playhead first, then 20 second windows ahead. A second pass hears the same sound through windows that start in other places, because the recognizer misses different words depending on where a window starts.
4. The page routes the video's sound through a WebAudio gain and schedules it from `currentTime`, so the audio thread silences or beeps each marked word. Sound ToneDown hasn't checked yet plays silent until it has. After a seek that's the first tenth of a second or so. If ToneDown falls more than 3 seconds behind, the page lets the sound through rather than stay silent.
5. With the system-wide filter on, ToneDown takes the browser off its delayed path, so the browser's sound plays through the pass-through tap with no delay. This isn't optional: Chrome doesn't hold back the picture of a video routed through WebAudio for the output's latency, so a routed video going through the delay would show its picture early by the delay. The extension reports, across every tab, which videos it gates and whether anything audible isn't gated (encrypted audio, plain files, browser pages it can't reach). The browser skips the delay only while nothing audible is ungated, and the page only routes a video while ToneDown can take the browser off the delay. If the browser comes off the delay while its video plays, ToneDown drops the buffered sound so it isn't heard twice.

To try it:

1. In Chrome, Brave, Edge or Arc, open the extensions page, turn on developer mode, choose Load unpacked and pick the `Extension` folder.
2. In ToneDown, open Settings > Advanced, turn on "Serve the browser extension" and click Set Up. From a terminal, `scripts/install-browser-host.sh` registers the helper.
3. Turn filtering on and play a video. The toolbar badge counts the words bleeped on the page.

Measured on YouTube with a 4 minute podcast clip (`TJ_A-JsUMbw`) in Chrome for Testing 156:

| Check | Result |
| --- | --- |
| How far ahead marks are known while playing | 10 to 50 s |
| One word, marked 4.340 to 4.720 s | Programme silent 4.341 to 4.721 s, beep 4.336 to 4.731 s |
| Silence at the new position after a seek (5 seeks) | 70 to 110 ms |
| First window at the playhead | 48 to 77 ms |
| Sound vs picture with the system filter on, browser off the delay | Sound 51 to 81 ms after the picture |
| The same with the browser left on a 2 s delay | Sound 2027 ms after the picture |

The bleep timings come from recording the gate's input and output inside the page and lining the recording up with the decoded audio, which agreed to within 3.5 ms. The sync rows come from a test clip with a white flash and a click at the same media time: the page logs when each flash frame is displayed (`requestVideoFrameCallback`) and ToneDown logs when each click leaves for the speaker (`--sync-test --with-bridge`). A simulated play of the same clip (`tonedown-cli lookahead --reference`) found 20 of the 21 swears that an offline pass in 60 second chunks finds, plus 3 that the offline pass missed, and none of them late.

Limits for now:

- Chromium browsers only. Safari and Firefox need their own builds.
- Encrypted audio can't be read. YouTube and Netflix send theirs unencrypted (see `RESEARCH.md`). The extension hasn't been tried on Netflix yet. A video it can't read keeps the whole browser on the delay while it plays.
- A routed video's sound trails its picture by the real output latency, because Chrome doesn't compensate for it: 51 to 81 ms on the built-in speakers with the system filter on. Bluetooth headphones add their own latency on top, often 150 ms or more, which nothing compensates.
- If a video ToneDown has already routed plays at the same time as sound it can't hear ahead, the browser goes back on the delay and that video runs out of sync by the delay until the other sound stops.
- Sound in another tab that the extension can't see (WebAudio, browser pages) puts the browser back on the delay once Chrome marks the tab audible, which takes about a second. Sound like that in the same tab as a playing covered video, and anything in incognito tabs where the extension isn't allowed, isn't counted and skips the delay unfiltered.
- Players that append in MSE's sequence mode, or play plain files without MSE, aren't covered.

## Requirements

- macOS 26 or later. `SpeechAnalyzer` is new in 26. Process taps need 14.2.
- English. The word lists are English, and the language picker offers the English variants Apple supports.
- The System Audio Recording permission. macOS asks the first time you switch ToneDown on.
- For picture sync, ToneDown's audio driver, installed once with an administrator password.
- For captions and lyrics, permission to ask your browser or music app what is playing. macOS asks once per app.

## Build and run

```sh
make app      # builds and signs build/ToneDown.app
make run      # builds, then opens it
```

A copy you build is a developer build: everything works except Family setup, and it never asks for a licence (see [Licence](#licence)).

`scripts/build-app.sh` signs with the first "Apple Development" identity in your keychain. A stable signature lets macOS remember the audio permission across rebuilds. Set `SIGN_IDENTITY=-` for ad-hoc signing, or pass any identity you like.

Every build uses the hardened runtime, the same as a release, so a missing entitlement shows up while you develop. The script signs the driver in `Contents/PlugIns`, then the bridge, then Sparkle in `Contents/Frameworks` (its Installer and Downloader services, Autoupdate and Updater.app, then the framework), then the app with `Resources/ToneDown.entitlements`. Its only entitlement is `com.apple.security.automation.apple-events`. ToneDown asks browsers and music apps what is playing through `/usr/bin/osascript`. macOS showed the "ToneDown wants to control" prompt even without the entitlement, but tccd logs that a hardened app needs it, so it is there. Process taps use the System Audio Recording permission, which has no hardened runtime entitlement, and ToneDown never opens the microphone. To check the Apple Events path from the signed app: `open -n -W build/ToneDown.app --args --test-apple-events report.txt com.apple.Safari com.apple.Music`.

On first launch a welcome window walks through the permission prompt and the one-time speech model download, and offers the audio driver and the caption lookups. After that, ToneDown lives in the menu bar.

## Releasing

Copies for other Macs need a Developer ID signature and Apple's notarization, or Gatekeeper refuses to open them. `scripts/release.sh` builds `build/release/ToneDown.app` (your development `build/ToneDown.app` is left alone) and signs it with a Developer ID Application certificate, a secure timestamp and the hardened runtime. It uploads the app to Apple's notary service, waits for the verdict and staples the ticket to the app. Then it writes:

- `dist/ToneDown-<version>.dmg`, the download for new users: the app next to a link to Applications, so installing is a drag. The disk image is signed, notarized and stapled too, so it takes two trips to the notary service. Each can take half an hour.

  `scripts/make-dmg.sh` lays out the window: a background drawn by `scripts/dmg-background.swift` at 1x and 2x, fixed icon positions, no toolbar or sidebar, and the app icon on the volume. It uses [dmgbuild](https://github.com/dmgbuild/dmgbuild) to write the window settings, so nothing scripts Finder and no Automation prompt appears. The first run makes a Python virtual environment in `.build/dmgbuild` and installs the versions pinned by hash in `scripts/dmg-requirements.txt`, which needs `python3` and a network connection. Finder shows its path and status bars at the bottom of the window if you have them turned on, whatever the disk image asks for, so the background keeps its line of text above the icons.
- `dist/updates/ToneDown-<version>.zip`, the same stapled app for Sparkle.
- `dist/updates/appcast.xml`, the update feed, written by Sparkle's `generate_appcast`, when an update feed is configured.

You need these first. Run `make release-check` at any time to see which ones are still missing.

1. A Developer ID Application certificate. Only the Account Holder of the Apple Developer team can create one. In Xcode, open Settings > Accounts, pick the team, click Manage Certificates, then + > Developer ID Application. Xcode makes the private key and puts the certificate in the login keychain. Without Xcode, use Keychain Access > Certificate Assistant > Request a Certificate From a Certificate Authority and save the request to disk. Upload it at developer.apple.com under Certificates > + > Developer ID Application, then double-click the downloaded certificate. `security find-identity -v -p codesigning` should then list `Developer ID Application: <name> (<team id>)`. Back up the private key. If you lose it, you need a new certificate.
2. Notary credentials in the keychain. Make an app-specific password at account.apple.com, under Sign-In and Security > App-Specific Passwords. Then run:

   ```sh
   xcrun notarytool store-credentials tonedown --apple-id <your Apple ID email> --team-id <team id>
   ```

   notarytool asks for the password and keeps it in the login keychain under the profile name `tonedown`. The repository never sees it.

3. Where updates are hosted, in `release.conf`: `TONEDOWN_FEED_URL` for the appcast and `TONEDOWN_DOWNLOAD_URL` for the folder the zips go in, both https. Environment variables with the same names override the file. Hosting isn't decided yet, so both are empty, and `release.sh` stops unless you run it with `NO_UPDATES=1`. That builds a copy that has no feed and never checks for updates.
4. The Sparkle EdDSA private key in the login keychain, under the account `tonedown` (see [Updates](#updates)).
5. A build number higher than the last release's. Run `scripts/bump-version.sh 1.1` to set the version to 1.1 and raise the build number by one, or `scripts/bump-version.sh` to raise only the build number, and commit the change.
6. The licence settings in `release.conf`: `TONEDOWN_LICENCE_API`, `TONEDOWN_LICENCE_PRODUCT` and `TONEDOWN_BUY_URL` (see [Licence](#licence)). They point at Dodo's test mode until the Dodo account is verified, and `release.sh` refuses test mode unless you run it with `ALLOW_TEST_LICENCES=1`. Leave all three empty and the release runs as a developer build, without Family setup.

Then release:

```sh
NOTARY_PROFILE=tonedown make release
```

The script stops before building if the certificate or the credentials are missing, and says how to get them. With more than one Developer ID certificate, pick one with `SIGN_IDENTITY="Developer ID Application: ..."`. `SKIP_NOTARIZE=1` makes a Developer ID build without uploading it. Gatekeeper blocks that build on any Mac that downloads it. If Apple rejects the upload, the script saves Apple's log to `dist/`.

After stapling, the script runs `spctl -a -vvv` on the app and `spctl -a -t open --context context:primary-signature -vv` on the disk image. Both should report `source=Notarized Developer ID`. At the end it lists what to upload: the zip to the download folder and `appcast.xml` to the feed address. Keep `dist/updates` between releases: `generate_appcast` adds each new version to the appcast already there and keeps the last three. Release notes go in a file named like the zip, such as `dist/updates/ToneDown-1.1.md`, before you run the release. A Developer ID copy has a different signature from your development builds, so macOS asks for the System Audio Recording permission again the first time it runs.

### Updates

ToneDown updates itself with [Sparkle 2](https://sparkle-project.org), added through SwiftPM. Settings > General > Updates has "Check automatically", the version and "Check Now". Builds without an update feed hide that section and show the version at the bottom of Advanced. Sparkle asks on the second launch whether to check automatically, and then checks once a day if allowed.

The feed address is written into the app's Info.plist as `SUFeedURL` by `build-app.sh`, from `UPDATE_FEED_URL`. `release.sh` sets that from `release.conf` and accepts only https. Development builds get no feed. A build without a feed never starts Sparkle and hides the update controls; Settings says "This copy of ToneDown doesn't check for updates."

Every update zip is signed with an EdDSA key, and Sparkle installs it only if the signature matches `SUPublicEDKey` in Info.plist and the new app has the same Developer ID signature. The private key lives in the login keychain under the account `tonedown`, where `generate_keys`, `generate_appcast` and `sign_update` find it. If it is lost, no copy already installed can be updated again. Its backup is an entry in the Passwords app, which syncs with iCloud Keychain:

- Title "ToneDown Sparkle update key", user name `tonedown`, password the private key (the text `generate_keys -x` writes, 44 characters).
- To restore it on a new Mac, copy the password from that entry, then:

  ```sh
  swift package resolve
  umask 077; d=$(mktemp -d); pbpaste > "$d/key"
  .build/artifacts/sparkle/Sparkle/bin/generate_keys --account tonedown -f "$d/key"
  rm -rf "$d"; pbcopy < /dev/null
  .build/artifacts/sparkle/Sparkle/bin/generate_keys --account tonedown -p   # should print SUPublicEDKey from Resources/Info.plist
  ```

`scripts/test-update.sh` checks the update path on this Mac. It builds a 1.0 and a 1.1, both signed with Developer ID but not notarized, under the test bundle ID `dev.tonedown.ToneDown.updatetest` and a feed on `http://127.0.0.1:8765`. It signs the 1.1 zip, serves it with `python3 -m http.server`, and runs the 1.0 copy from a temporary folder with `--update-test <report>`. That flag makes the app check at once, install what it finds and relaunch, and it works only when the feed is on 127.0.0.1 or localhost, which a release can't have. Then the script swaps the zip for one that doesn't match its signature and checks that Sparkle refuses it.

## Using it

The menu bar popover has the on/off switch, with an icon under the name for how ToneDown is finding the words right now (listening live, read ahead, or following captions). Then live captions synced to what you're hearing with bleeped words masked, words bleeped and caught, and the last few bleeps. A line about video sync shows only when sync isn't working. Settings adds:

- In General: on/off, open at login, captions in the menu, Beep or Silence with the beep's tone and volume, video sync, and updates.
- In Detection: the language; look ahead, with read local files ahead (on), look up captions and lyrics (off) and identify music with Shazam (off); a delay set by hand from 0.2 to 6 seconds; and padding around each word.
- Word categories. Strong, moderate, sexual and slurs are on by default. Mild language ("damn", "hell") and religious exclamations are off.
- Your own words to bleep, with `*` wildcards (`frick*`), and words that should never be bleeped.
- Apps that skip ToneDown. Zoom, FaceTime, Teams, Slack, Discord, Webex and VoiceOver are on the list by default so calls and screen reading stay live. Helper processes count too: excluding `com.google.Chrome` also excludes `com.google.Chrome.helper`. The list updates on the live tap as apps launch, without interrupting sound.
- In Advanced: [logs](#logs-and-privacy), diagnostics under Details, "Reset…" for all settings, and "Remove ToneDown".
- In Family: locking ToneDown in a child's account (see [Family setup](#family-setup)).

When another account takes over the screen with fast user switching, ToneDown pauses until its own account is back. A session in the background can't be heard, and its tap shouldn't touch the other account's sound.

## Logs and privacy

ToneDown always writes to the unified log under the subsystem `dev.tonedown`, which you can read in Console. Settings > Advanced > Logs has two switches, both off by default, and a button:

- **Keep a log** also writes ToneDown's lines to `~/Library/Logs/ToneDown/ToneDown.log`, readable only by your account. At 1 MB the file rolls over to `ToneDown.1.log` and so on, and ToneDown keeps 5 files, so the log never takes more than 5 MB. Turning the switch off deletes the files. The log covers filtering starting and stopping, output devices, the delay, read-ahead and caption or lyric sessions, permission problems, errors, a line about recognition timing once a minute, and update and family setup events.
- **Include words and titles** adds the words ToneDown heard and the names of what was playing: file names, song titles, video IDs. Without it, a bleeped word is masked the way the menu shows it (`f***`), titles are written as `[hidden]`, and captions aren't logged at all. Turning it off takes the words and titles out of the kept log too.
- **Save logs…** writes one text file wherever you choose. It has a short header (ToneDown's version, macOS, the Mac model, output devices, the timing mode, which features are on, the audio driver, family setup and the licence's state, never the key), then the kept log, then what this run of ToneDown can still read back from the unified log. Word lists appear only as counts. Unless words and titles are included, the file has none, even ones kept while the switch was on. Read it before you send it.

ToneDown never uploads logs. In a locked account the two switches are part of the locked settings, so only a parent can change them; saving logs still works there, because it only reads. The kept log lives in the child's own Library and isn't a record a parent can rely on: the [notes](#the-notes) are.

A saved file starts like this:

```
ToneDown log, saved 2026-05-01T12:05:41Z
Words heard are masked and the names of what was playing are hidden.

ToneDown            1.0 (5)
macOS               26.1 (Build 25B78)
Mac                 Mac16,1
Output devices      MacBook Pro Speakers (48000 Hz), default; ToneDown Sync (48000 Hz)
Timing              automatic (0.2 s)
On                  read local files ahead, look up captions and lyrics, keep video in sync, live captions
Audio driver        installed
Family setup        off; this account isn't locked
Licence             licensed

== Kept log ==
2026-05-01 14:02:10.481 [812] info engine: Engine running on MacBook Pro Speakers
2026-05-01 14:02:31.007 [812] info lookup: Lyrics for [hidden]: 412 words
2026-05-01 14:02:31.512 [812] info app: Method: following the words, [hidden]
2026-05-01 14:02:44.630 [812] notice app: Bleeped b**** (moderate) lead 0.45s latency 0.00s
```

## Installing

Open `ToneDown-<version>.dmg` and drag ToneDown onto Applications. On first launch a welcome window walks through the permissions and the speech model download.

## Family setup

Keeps ToneDown on and its settings locked in a child's standard account, and tells you if it was switched off.

It's a deterrent, not a security boundary. It stops a child from changing ToneDown with the means a standard account has: ToneDown's own controls, `defaults write`, files in their home folder, quitting it or killing it. It doesn't stop someone who knows an administrator's password, and [it doesn't stop everything else](#what-the-lock-doesnt-stop) either.

### Setting it up

From an administrator's account, with ToneDown in /Applications:

1. Settings > Family. Choose the child's account or accounts from the Mac's accounts.
2. If a chosen account is an administrator, ToneDown says so and won't lock until it is a standard account. An administrator could undo the lock. In System Settings > Users & Groups, click the info button next to the account and turn off "Allow this user to administer this computer".
3. Click "Lock ToneDown…". macOS asks for an administrator's password in its own prompt. The locked accounts get the settings you have in the other tabs at that moment. Family setup needs a licensed copy (see [Licence](#licence)).
4. Log in as the child once, or sit with them, and open ToneDown. System Audio Recording, and the Automation prompts for caption and lyric lookups, belong to each account, so only that account can allow them. Until it does, ToneDown's menu says "Ask a parent to finish setting up ToneDown", and after a minute that goes in the notes.

### What is locked

In a locked account, ToneDown ignores the account's own settings and uses the locked ones. Filtering is always on. Turning it off, every setting (words, skipped apps, timing, lookups, beep and the rest), quitting and "Remove ToneDown…" need an administrator. The menu still shows what is playing and what was bleeped.

ToneDown never sees or keeps an administrator's password. Every step that needs one shows macOS's own administrator prompt, which says what it is for:

- **Unlocking.** The Settings window has a padlock along the bottom, like System Settings, and the Family tab has an Unlock button. Either shows the prompt "ToneDown wants to unlock the family settings." macOS checks the password with Authorization Services: ToneDown asks for the `system.privilege.admin` right, whose rule needs a member of the admin group, so a standard account's own password is refused. The right isn't shared with the login session, and ToneDown destroys it straight away. All ToneDown keeps is that it's unlocked, and the administrator's name if macOS gives it.
- **Saving.** Click the padlock or "Save and Lock…" when you're done. If you changed something, macOS asks again ("ToneDown wants to save the family settings.") and the new settings are written as root. If you changed nothing, ToneDown locks without asking. If you cancel the prompt, ToneDown stays unlocked so you can try again.
- **Turning off family setup** and **"Remove ToneDown…"** show the prompt too. In a locked account, Remove is only available after unlocking, and then asks once more.

An unlock lasts until you lock again or close Settings, and at most 15 minutes. If Settings closes, or the 15 minutes run out, before you saved, ToneDown locks and throws your changes away. It never saves them without asking. It says so in Settings and in the menu: "Unsaved changes were thrown away when ToneDown locked." Quitting ToneDown while it's unlocked saves first, like the padlock, and leaves it off until the next login.

The notes are marked as read when a save succeeds. Reading them isn't a change, so if you only read them, click "Mark as Read", then "Save and Lock…".

To change the settings later, unlock ToneDown in the child's account and change them there, or unlock the Family tab in your account and click "Use My Settings". "Turn Off Family Setup…" removes the lock, the notes and the launch agent. Each account goes back to its own settings.

### Where things live

| What | Where | Who can change it |
| --- | --- | --- |
| The locked settings and the list of locked accounts | `/Library/Application Support/ToneDown/Family/policy.json`, root:wheel 644, in a root:wheel 755 folder | Root only. ToneDown writes it with `osascript` "with administrator privileges", the same path as the audio driver installer, so macOS shows its own password prompt. The script goes to osascript on standard input. File contents travel inside the script as base64, so nothing passes through a folder the child could write to. |
| The notes ("tamper record") | `Family/<account>.log`, root:wheel 666 with the system append-only flag (`chflags sappnd`) | Anyone can add a line. No one can shorten, rewrite, rename or delete it without root clearing the flag first. |
| The heartbeat | `Family/<account>.heartbeat`, owned by the account, 644 | The account can rewrite what it says, but can't delete or rename it (the folder is root's). ToneDown notes an emptied heartbeat at its next start, using a "started" line it keeps in the record (at most one every 10 minutes, not shown in the notes). A heartbeat rewritten with believable content isn't caught. |
| The launch agent | `/Library/LaunchAgents/dev.tonedown.family.plist`, root:wheel 644 | Root only. |
| The app | `/Applications/ToneDown.app` | Administrators. A standard account can't delete or change an app an administrator put there. |

Checked on macOS 27.3 with a root-owned file set up that way, from an account not using root. (It was an administrator's account without `sudo`; ownership and the flag decide here, not group membership, so a standard account gets the same answers.) Appending worked. Truncating (`: >`, `truncate()`), opening it for writing without append, deleting it, renaming it, `chmod`, replacing it with a symlink and `chflags nosappnd` were all refused with "Operation not permitted". Creating a file in the folder was refused. Root itself couldn't truncate or delete the file until it cleared the flag.

So the record is as strong as the administrator password: an administrator can clear the flag with `sudo chflags nosappnd` and edit it. Anyone can read it, including the child. Anyone can add to it, so a child could flood it with lines. Lines that aren't ToneDown's are counted and shown as such, but a child could also add lines that look like ToneDown's. Records are only marked as read in the root-owned policy, so a child can't hide notes by marking them read.

### Staying on

The launch agent loads in every account's login session, with `KeepAlive` set to `SuccessfulExit: false` and `ThrottleInterval` 5. Its program is a short shell gate: it reads the policy's account list with `plutil` and starts ToneDown only in a locked account, or when the policy can't be read, so ToneDown decides. Anywhere else it exits 0 and launchd leaves it alone. In a locked account:

- Quitting it (Quit in the menu is refused; Activity Monitor's Quit or `osascript` quit still work) makes it note the quit and exit with status 75, so launchd starts it again. It exits normally only when the quit comes from loginwindow, at logout, restart or shutdown. ToneDown checks the Apple event's sender process, which macOS fills in, so another app can't fake a logout quit.
- Killing it (`kill`, `kill -9`, Force Quit) also brings it back. The next start finds a heartbeat that never said it was stopping and notes it.
- launchd waits at least 5 seconds between starts, so a crash on launch can't spin.
- There is only ever one ToneDown per session. The login item, `open`, or a double-click find the agent loaded, ask launchd to start its copy and exit. If the agent is off, that copy notes it, turns the agent back on with `launchctl enable` and `launchctl bootstrap`, and hands over, or keeps running itself if it can't. The agent's copy asks any other ToneDown in the session to make way, for example one that was running before the parent locked the account. Locking an account that is logged in starts the agent there with `launchctl kickstart`.
- ToneDown also registers its login item in a locked account, as a second way to start at login.
- Updates: Sparkle doesn't run in a locked account, because installing an update needs an administrator. Update ToneDown from your own account. The child's copy notices the new version in /Applications within 30 seconds and restarts into it.

### The notes

Unlock the Family tab to see "While you were away", in the child's account or in yours. ToneDown notes:

- attempts to turn filtering off, quit or remove it while locked, and unlock prompts in a locked account that no administrator approved. macOS keeps a wrong password inside its prompt, so ToneDown only learns that the prompt was cancelled, not what was typed;
- changes to its preferences made from outside it, such as `defaults write` (checked every 30 seconds; ignored either way);
- being quit or killed while locked;
- not running for a stretch. Every 30 seconds ToneDown writes a heartbeat with the time, the boot session and how long the Mac has been awake. At the next start, more than 2 minutes of awake time since the last heartbeat is a gap. Sleep doesn't count. A clean logout doesn't count, but starting more than 2 minutes after login does. If the Mac restarted after ToneDown stopped without quitting normally, it says so and doesn't guess how long. A power cut or a crash looks the same;
- System Audio Recording missing, or turned off after it was allowed;
- the launch agent missing, or switched off in the account;
- the audio driver missing, if it was there when you locked;
- unlocks, with the administrator's name when macOS gives it.

From your own account, the Family tab also shows whether ToneDown is running in each locked account. If a locked account is logged in and ToneDown hasn't checked in for 2½ minutes, that goes in its notes too.

### What the lock doesn't stop

- Anyone with an administrator's password, or the child's account made an administrator.
- Another account: the Guest User, or any other account on the Mac that isn't locked. Turn off the Guest User in System Settings > Users & Groups.
- Starting the Mac in safe mode or recovery, or from another disk.
- `launchctl bootout gui/<uid>/dev.tonedown.family` in the child's own account stops ToneDown until something starts it again, and `launchctl disable` keeps the agent from loading at the next login. ToneDown notes both when it next runs, and turns the agent back on. If the child also turns off ToneDown's login item in System Settings, nothing starts it, and only the check from your account notices (while the child is logged in) or the late-start note at the next run.
- A program of the child's own that keeps killing ToneDown. launchd brings it back every 5 seconds, so most sound still goes through, and each kill is noted.
- Turning off System Audio Recording for ToneDown in System Settings. Filtering stops; ToneDown shows "Ask a parent" and notes it.
- Sound ToneDown never hears: headphones on another device, apps on the skipped list you set, a browser profile with a web player ToneDown can't cover, and so on.
- Changing the clock, which confuses the gap times.
- A modified copy of ToneDown. It wouldn't have the audio permission, but it could ignore the lock.

Later work, not in this version: configuration profiles or MDM, Screen Time, telling the parent's phone, and anything on a server.

## Licence

ToneDown is open source, and the official download is sold: $19 once, for up to 5 Macs, Family setup and updates included. [Dodo Payments](https://dodopayments.com) sells it as merchant of record, so the checkout, tax, refunds and the email with the licence key are theirs. The website's Download button asks for the $19 first, and "I'm a developer" points to the developer build on this repository's Releases page instead. `make release-developer` makes that build: no licence settings, named `ToneDown-Developer-<version>.dmg`, with its own update feed under `developer/` so Sparkle never swaps it for the paid build. Attach its DMG to a GitHub release.

There are three kinds of copy (`LicenceAccess` in `Sources/ToneDownKit/Family/Licence.swift`):

| Copy | What works |
| --- | --- |
| The official download, no key yet | Nothing filters. The menu, the welcome window and Settings > General ask for the licence key and offer Buy. |
| The official download with its key | Everything. |
| The developer build, or a build from source | Everything except Family setup. Settings > General says "Developer build". |

Which kind a copy is comes from its Info.plist. `scripts/release.sh` writes `TDLicenceAPI`, `TDLicenceProduct` and `TDBuyURL` from `release.conf`; `make app` doesn't, so `LicenceConfig` is nil and the copy is a developer build. Anyone can build one, or strip the check out of the source. That's fine, the source is GPL, and the download is for people who'd rather pay than build.

- A child's account locked by Family setup always filters, whatever the licence says. ToneDown never stops protecting a child over a licence.
- The licence is kept in the account where it was entered, and copied into `policy.json` when a parent locks accounts, so the locked accounts run as licensed and a parent can save changes from the child's account. `policy.json` is readable by every account, so the key is too. Entering a key in your own account while family setup is on asks for an administrator's password once, to copy it into the policy.
- Another adult account on the same Mac enters the key again, and that counts as another activation.
- In a copy that can't use Family setup, an existing lock keeps working. Locking accounts and saving changes to a lock need a licensed copy. Reading the notes, locking without saving and turning family setup off don't.

Entering a key sends one request to Dodo Payments' public licence endpoint, `POST https://live.dodopayments.com/licenses/activate`, with the key and a name for the activation: "ToneDown on" and the Mac's model, such as `Mac16,1`, never the computer's name. Nothing else goes with it. No API key ships in the app, because the endpoint doesn't need one. The answer's product ID must match `TDLicenceProduct`. ToneDown doesn't check the key again after that, so a refund doesn't switch off a copy that's already activated. Dodo counts activations, and a key stops activating after 5.

These commands test a key from a terminal with the same code the app uses. Each activation counts towards the 5.

```sh
.build/debug/tonedown-cli licence activate <key> --api https://test.dodopayments.com --product <pdt_…>
.build/debug/tonedown-cli licence validate <key> <lki_…> --api https://test.dodopayments.com --product <pdt_…>
```

To try the paid download's screens in a development build, build it with the test-mode settings: `LICENCE_API=https://test.dodopayments.com LICENCE_PRODUCT=<pdt_…> make app`.

## Uninstalling

Settings > Advanced > "Remove ToneDown…" asks first, then:

1. Removes the system-wide parts behind one administrator prompt: family setup (the launch agent, the policy, the notes and heartbeats in `/Library/Application Support/ToneDown`), then the audio driver, `/Library/Audio/Plug-Ins/HAL/ToneDown.driver`, which restarts Core Audio. If you cancel the password prompt, or this fails, ToneDown stops there and changes nothing else. In a locked account the button only works after a parent unlocks ToneDown, and then macOS asks for the password again. Removing family setup this way turns it off for every account. Other accounts keep their own ToneDown preferences until someone deletes them.
2. Deletes the browser extension's helper registration, `NativeMessagingHosts/dev.tonedown.bridge.json`, from each browser's folder in `~/Library/Application Support`.
3. Turns off the login item.
4. Resets the permissions you gave ToneDown, with `tccutil reset All dev.tonedown.ToneDown`.
5. Lets macOS delete the speech model if no other app is using it.
6. Deletes ToneDown's settings and files in `~/Library`: `Preferences/dev.tonedown.ToneDown.plist`, `Application Support/ToneDown`, `Caches/dev.tonedown.ToneDown` (which holds Sparkle's downloads), `HTTPStorages/dev.tonedown.ToneDown`, and the kept log in `Logs/ToneDown`.
7. Moves ToneDown.app to the Bin and quits. The last alert lists what it removed.

macOS keeps its own record of a login item after it is turned off, marked disabled, and `sfltool dumpbtm` still lists it. It doesn't open ToneDown. If ToneDown was opened straight from Downloads, macOS runs it from a hidden read-only copy (App Translocation); ToneDown finds the original and moves that to the Bin. If it runs from the disk image, there's nothing to move: it removes everything else and tells you to eject the disk image.

To do it by hand, quit ToneDown, then in Terminal:

```sh
sudo rm -f /Library/LaunchAgents/dev.tonedown.family.plist
sudo chflags -R nosappnd "/Library/Application Support/ToneDown" 2>/dev/null; sudo rm -rf "/Library/Application Support/ToneDown"
sudo rm -rf /Library/Audio/Plug-Ins/HAL/ToneDown.driver && sudo killall coreaudiod
rm -f ~/Library/Application\ Support/*/NativeMessagingHosts/dev.tonedown.bridge.json \
      ~/Library/Application\ Support/*/*/NativeMessagingHosts/dev.tonedown.bridge.json
tccutil reset All dev.tonedown.ToneDown
defaults delete dev.tonedown.ToneDown
rm -rf ~/Library/Application\ Support/ToneDown ~/Library/Caches/dev.tonedown.ToneDown \
       ~/Library/HTTPStorages/dev.tonedown.ToneDown ~/Library/Logs/ToneDown
```

Remove ToneDown from System Settings > General > Login Items & Extensions if it is listed there, and drag ToneDown.app to the Bin.

## Trade-offs

- With picture sync, a video takes the delay to start after you press play or seek: 0.2 seconds. Pausing freezes the picture right away, but the sound already in the delay line plays out.
- Games and other apps that don't sync to audio latency still sound late by the delay. Add them to the excluded apps. Apps set to a specific output device, rather than the system default, don't see the reported latency either.
- Without the driver, or with picture sync off, sound runs behind the picture by the delay. Players with an audio offset setting (VLC, IINA, mpv) can make up for it. Browsers can't.
- Listening live at 0.2 seconds, the first sound of a swear usually plays before the bleep, and fast swearing often plays in full: on eight real recordings, 96 of 133 swears got some bleep, and 45 were bleeped from within 80 ms of their start. Reading a file ahead and following captions don't have this problem. The recognizer also misses words outright, mostly fast, mumbled or sung ones.
- A mark the detector takes back after it began to play leaves a short blip. Across the eight recordings, 23 bleeps shorter than a tenth of a second fell away from any swear, against 11 at 0.4 seconds. In one run of the synthetic clean control a pass cut "Hitchcock" after "hitch", and part of it was bleeped.
- While sound is playing and ToneDown is listening live, its passes run back to back. In a 75 second test, Apple's recognizer service, the Neural Engine daemon and ToneDown together used about one core of an M4, most of it in the recognizer service. Following captions costs about the same, because the follower needs the live words. Reading a file ahead costs a burst while the file is first heard, then about 3% of a core, and the live detector rests while the file plays. Silent stretches are skipped.

## Measured results

The repo synthesizes test clips with `say` (several voices and accents, fast speech, a version mixed with noise and tones, and a clean control full of near misses like "Scunthorpe", "cocktail" and "Dickens"). `make e2e` plays each clip through the real delay line and detector in real time, writes what a listener would hear, then transcribes that output to count what got through.

At the automatic 0.2 seconds, listening live, one run bleeped some of every swear the recognizer hears in the three swearing clips. The recognizer could still make out 3 of 10 in the dialog clip, 2 of 4 in the fast one and 3 of 11 in the noisy one. In the clean control it bleeped part of "Hitchcock".

These are from the older policy, at a delay of 2 seconds set by hand:

| Clip | Swears the recognizer can hear in the source | Audible after ToneDown |
| --- | --- | --- |
| Dialog, 8 voices | 10 | 0 to 2 |
| Fast speech, 260 wpm | 4 | 0 |
| Dialog + noise and tones | 11 | 0 to 1 |
| Clean control | 0 | 0, and nothing bleeped |

The leftovers vary between runs, because they depend on where the window boundaries fall. Median detection time is about 0.5 seconds after a word ends, and the slowest seen is about 1.6 seconds. A 3.5 minute soak run kept memory flat at 25 to 60 MB, with 49 of 52 words caught before they played.

The same checks ran against the live audio path. The app's self-test plays a clip with `afplay`, records ToneDown's own output through a second process tap, and transcribes the recording. All 9 detected words were bleeped before playback.

The older policy needs that long. At 0.4 seconds it bleeped none of the 24 words it detected before they played, which is why delays under a second use the policy described in [Listening live](#listening-live).

Picture sync was measured end to end through the live path with a 2 second delay. A test video has a white flash and a click at the same instant. ToneDown's output probe logs when the click leaves for the speaker, and the player reports when the flash frame is on screen.

| Player | Sound vs picture |
| --- | --- |
| AVPlayer (QuickTime, TV, Safari `<video>`) | +0 ms |
| AVSampleBufferRenderSynchronizer (Safari MSE, e.g. YouTube) | +0 ms |
| Brave (Chromium, same audio code as Chrome and Edge) | +11 ms |
| Firefox | -23 ms |

Without sync the sound would have been 2000 ms late. People start to notice audio that lags video at around 45 to 125 ms.

At the automatic 0.2 seconds the device timing was checked again with `tonedown-cli click`, which plays clicks into the sync device the way a player does: the device reported 230.5 ms of latency, and all 5 clicks reached the speaker within 0.1 ms of where a player would show their frame. The players weren't re-measured at 0.2 seconds.

## Development

```
Sources/CToneDownDSP     real-time core: delay line, censor mask, beep synth, pass-through mix (C, no locks or allocation)
Sources/ToneDownKit      taps + aggregate device, sync device control, detector, filter, settings, engine
Sources/ToneDown         SwiftUI menu bar app
Sources/ToneDownKit/Speech     live detector: windowed recognition, the cut-off policy (CutoffTracker)
Sources/ToneDownKit/ReadAhead  local files: open-file probe, decoder, audio features, waveform lock
Sources/ToneDownKit/Script     captions and lyrics: parsers, the follower, its session
Sources/ToneDownKit/NowPlaying browser tabs, Music and Spotify, YouTube captions, LRCLIB lyrics, Shazam
Sources/ToneDownKit/Lookahead  listening ahead of a playhead (files, web video): demuxers, decoder, scheduler
Sources/ToneDownKit/Bridge     socket server for the browser extension, browser host registration
Sources/ToneDownKit/Family     family setup: policy, tamper record, heartbeat gaps, accounts, root scripts
Sources/tonedown-bridge  native messaging host: relays the extension's messages to the app
Sources/tonedown-cli     developer tool (simulate, check, truth, scan, replay, lock-test, simulate-file, lookup, tabs, playing, licence, ...)
Extension/               Chromium extension: page hook, WebAudio gate, service worker, popup
Driver/                  Core Audio driver for picture sync (C), plus an in-process test harness
Tests/ToneDownKitTests   unit tests
scripts/                 app and driver bundling, test corpus, end-to-end check
```

Useful commands:

```sh
make test                                              # unit tests
make e2e                                               # corpus through the real-time simulation
.build/release/tonedown-cli simulate clip.wav --out heard.wav --delay 1.5
.build/release/tonedown-cli check heard.wav --strict   # list any profanity left in a file
TONEDOWN_TRACE=1 tonedown-cli simulate clip.wav        # print every window's transcript
open build/ToneDown.app --args --self-test in.wav out.wav   # live-path check, writes out.wav and out.wav.txt
#   add --no-read-ahead to listen only, --script-url <YouTube address> to follow that video's captions, --delay 2 for a manual delay,
#   --player .build/release/tonedown-cli --schedule "0:25,p2,100:20" to play the file with AVPlayer, with a pause and a seek
.build/release/tonedown-cli truth clip.wav --out truth.json          # what the recognizer finds with full context
.build/release/tonedown-cli scan clip.wav --out scan.jsonl           # the recognizer's output cut off every 20 ms (slow, once per clip)
.build/release/tonedown-cli replay clip.wav --scan scan.jsonl --truth truth.json --delay 0.4 --audible   # score the live policy, fast
#   add --script captions.json3 (or .srt, .vtt, .lrc) to follow text as well
.build/release/tonedown-cli lock-test clip.wav --seeks 300           # waveform lock: time to lock, error, false locks
.build/release/tonedown-cli simulate-file movie.mp4 --audio movie.wav --play "0:30,95:20,p2,40:15"   # read-ahead with seeks and pauses
.build/release/tonedown-cli play movie.mp4 --schedule "0:30,p2,95:20"   # play a file with AVPlayer, the way QuickTime does
.build/release/tonedown-cli bench-pass clip.wav --window 1.5         # how long one recognizer pass takes
.build/release/tonedown-cli lookup https://www.youtube.com/watch?v=...   # what ToneDown would fetch for a video
.build/release/tonedown-cli playing                                  # which apps are making sound
make snapshots                                         # render all screens to build/snapshots
make driver                                            # build and sign build/ToneDown.driver
scripts/build-driver.sh --test                         # load the driver in-process under ASan/UBSan and check it
open -n build/ToneDown.app --args --sync-test report.txt   # run with picture sync (add --delay 2 for a manual delay), log output click times
.build/release/tonedown-cli click 5                    # play clicks into the default output, print when each was presented
.build/release/tonedown-cli decode audio.webm --out x.wav   # demux and decode a DASH audio file in small appends
.build/release/tonedown-cli lookahead audio.webm --speed 8 --reference   # simulated playback through the look-ahead path
.build/release/tonedown-cli serve --verbose            # serve the browser extension without the app
```

To check the sync numbers, start the sync test, wait for `READY` in `report.txt.partial`, then run `tonedown-cli click`. A player shows a click's frame at its presented time plus the reported latency. ToneDown's report says when the click left for the speaker; add the speaker latency it lists and the two should match.

`TONEDOWN_ALTERNATIVES=1` also checks the recognizer's alternative readings. In testing it didn't reduce leaks and added late duplicates, so it's off by default.

Logs go to the unified log under the `dev.tonedown` subsystem:

```sh
log stream --level info --predicate 'subsystem == "dev.tonedown"'
```

### Icon and glyph sources

The mark is quotation marks around a coral bar. The files in this repository are finished output:

- `Resources/AppIcon.icns` is the app icon, a 3D render. `scripts/build-app.sh` copies it into the app and stops if it is missing. Nothing in this repository can draw it again.
- `Sources/ToneDown/QuoteGlyph.swift` draws the menu bar glyph and the mark in the menu and the welcome window. It is generated.
- `Extension/icons/` holds the extension's icons, cut from the app icon.
- `portfolio-nextjs/public/apps/tonedown/img/app-icon.webp`, `portfolio-nextjs/public/apps/tonedown/favicon-16.png`, `portfolio-nextjs/public/apps/tonedown/favicon-32.png` and `portfolio-nextjs/public/apps/tonedown/apple-touch-icon.png` are the icon for the website. The `glyph` symbol in `portfolio-nextjs/public/apps/tonedown/index.html` holds the same paths as `QuoteGlyph.swift`.

The sources live in a folder called `tonedown-icons`, kept beside this repository and not checked in here. Its README says how to rebuild everything:

- `scenes/quote.py` is the 3D model, rendered with Blender by `node render3d.mjs quote`.
- `node build.mjs` cuts the render to the macOS icon shape and writes the `.icns`, the PNG sizes and the website files.
- `node menubar.mjs` writes the glyph as SVG, PDF, PNG and `QuoteGlyph.swift`.

To change the icon or the glyph, change it there, rebuild, and copy the output over the files above.

The swear jar on the website (www.satyx.dev/apps/tonedown, in the portfolio repo), `portfolio-nextjs/public/apps/tonedown/img/jar.webp`, is the exception: its source is in this repository. `scripts/site-jar.py` builds the jar, the lid and the coins in Blender with the icon's porcelain and coral glow, and `scripts/render-site-jar.sh` renders it and writes the WebP. It needs Blender 4.5 or later (it uses the copy in `tonedown-icons/tools/blender` if there is one), ImageMagick and cwebp, and takes about ten minutes.

### Testing family setup

The unit tests cover the settings precedence, the record format, heartbeat gaps, the account check, the launch agent, the root scripts and what a save writes. The rest needs a real standard account. `scripts/family-test-session.sh` runs the whole test with a throwaway account, `tonedown-kid`. The script itself asks for an administrator's password twice, to add the account and to remove it. The other prompts are ToneDown's, and they're part of the test.

1. `make app`, then `scripts/family-test-session.sh prepare`. It copies build/ToneDown.app to /Applications, puts `scripts/test-family-child.sh` in /Users/Shared/tonedown-test, and saves your ToneDown preferences.
2. `scripts/family-test-session.sh setup` adds the account and locks ToneDown there with the app's own lock script (`tonedown-cli family-script lock`), behind one administrator prompt.
3. Switch to ToneDown Kid. ToneDown starts by itself; allow System Audio Recording. Terminal opens and runs the test. It checks that filtering is on, quits ToneDown with an Apple event, `kill` and `kill -9` and checks it comes back each time, tries `defaults write`, tries to change the files the lock depends on, switches the launch agent off with `launchctl disable` and `bootout` and opens ToneDown by hand, and checks that Authorization Services refuses the account's own password. Then it asks you to try the padlock with that password, and checks that the refused attempt is in the record. Terminal asks once to control ToneDown. Log out when it's done.
4. `scripts/family-test-session.sh parent` opens ToneDown in your account with filtering off and the unlock shortened to 90 seconds (`TONEDOWN_UNLOCK_SECONDS`, which can only shorten it). Unlock, read the notes, Mark as Read, Save and Lock (cancel the first prompt, then save), then unlock again, click Use My Settings and wait: it locks and says the changes were thrown away. Quit ToneDown, and the script puts your preferences back.
5. `scripts/family-test-session.sh cleanup` deletes the account and its home, takes family setup off the Mac, removes /Applications/ToneDown.app and the test folder, and restores your preferences. It keeps the results, the record and the policy in ~/.tonedown-family-test.
