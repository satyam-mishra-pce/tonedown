# Research report on cutting the delay

Experiments ran on 5 and 6 December 2026 on an Apple M4 with macOS 27.3, against an earlier version of ToneDown. Claude, the assistant that ran them, wrote this report, so "I" below is the assistant. The lab code that produced the numbers is not part of this repository.

## The question

ToneDown holds all sound back 2 seconds so the recognizer can find a swear before it plays, and it tells video players to hold the picture by the same amount. That design has three problems.

1. On YouTube, play and pause lag by the delay.
2. On Netflix, the sound arrived before the picture.
3. Games and emulators don't sync to audio latency, so they sound late.

The target was a delay of 0.1 to 0.2 s, which feels instant on play and pause. Today's range is 0.4 to 2 s. Partway through, the scope narrowed to content that isn't live, so games and calls are out.

## Findings in brief

1. No live detector can hide a whole word at 0.1 to 0.2 s. The recognizer names a swear a median of 238 ms after it starts.
2. Browser video doesn't need a delay at all. YouTube and Netflix both give the page unencrypted audio 20 to 50 s before it plays. Netflix uses Widevine for video only.
3. Recognizing that audio ahead of time is fast and good. A 79-minute Netflix title decoded in 11 s and transcribed in 57 s, and the recognizer found 117 of the 127 swears its captions list.
4. Captions are a second detector. They located every swear the recognizer missed on that title, and they left out seven that the recognizer heard. YouTube's auto captions mark swears as `[ __ ]` with a time per word.
5. A page can gate its own sound to the millisecond. Samples in a WebAudio graph on Netflix followed `video.currentTime` at a fixed offset that moved 0.8 ms.
6. For sources without look-ahead, acting on the word that is still being said brings 0.75 s close to what 2 s does today, on real speech.
7. ShazamKit's on-device catalog recognizes sound it has heard before. Three seconds of audio gave the position within 10 ms.
8. Lyrics matter for songs and can't be trusted alone. The recognizer heard 13 of the 30 swears in one song's lyrics. A lyric database had the clean text of another song whose video is explicit.
9. Four ideas failed or couldn't be tested. Apple's streaming recognizer is too slow, 1 s windows are worse than 2 s, isolating vocals before recognition halves the hits, and Shazam's public catalog needs an entitlement the lab binary doesn't have.
10. The word filter turns "who're" into "whore" and "he'll" into "hell".

## How I measured

### Test material

The synthetic clips come from `scripts/make-test-corpus.sh`, which builds them with `say`.

| Clip | Length | Scripted swears | What it is |
| --- | --- | --- | --- |
| dialog | 34.38 s | 14 | Eight voices, one sentence each |
| fast | 8.53 s | 4 | One fast sentence with no pauses |
| noisy | 34.38 s | 14 | The dialog under noise and tones |
| clean | 23.17 s | 0 | Near misses such as "Dickens" and "cockpit" |

The recognizer mishears five scripted words even with the whole sentence. It writes "prick" as "fridge", "clusterfuck" as "klostefa", "dumbass" as "don't ask", "Motherfucker" as "Mother, like her", and one "Fuck" as "Ha". `tonedown-cli check` finds 25 swears in the sources under the default categories.

The real material was this.

- "Ricky Gervais: Humanity" on Netflix. 78.7 minutes of stand-up with a live audience and English closed captions.
- A 42-minute sitcom episode on Netflix with English closed captions and almost no swearing. I used its first 10 minutes.
- A 4-minute Bill Burr podcast clip on YouTube with auto captions, video `TJ_A-JsUMbw`.
- Two official music videos on YouTube. CeeLo Green's "Fuck You" is video `pc0mxOXbWIU`. Olivia Rodrigo's "drivers license" is video `ZmDBbnmKpqQ`.

I deleted all downloaded audio, captions, lyrics and transcripts after scoring. Only counts and timings remain.

### Tools

- `td-lab` is a Swift command-line tool that links ToneDownKit. It uses the product's recognizer calls, word filter and C delay line.
- A page hook, installed at document start through the Chrome DevTools Protocol, wraps `MediaSource.addSourceBuffer`, `SourceBuffer.appendBuffer`, the EME entry points, `JSON.parse` and `XMLHttpRequest`, and logs media events. It never touches license messages or keys.
- Netflix ran in Brave 158, which is Chromium 158.0.8127.92, with a logged-in session. YouTube ran in a headed Chrome for Testing 156.
- Decoding used ffmpeg 9.0.2 and AudioToolbox through `afconvert`. yt-dlp fetched the YouTube audio.

### What the table columns mean

- Touched means some part of the word was bleeped.
- Whole means at most 20 ms of the word played.
- Early start means the bleep began within 80 ms of the word's start.
- Leak is how much of a word played, as a median over all words.
- Still audible counts the swears `tonedown-cli check` finds when it transcribes the output. It uses the default categories.
- False bleeps are bleeps on the clean clip.

For the synthetic clips the truth is the script, with word ends trimmed from the waveform because the recognizer folds trailing pauses into words. For real speech the truth is what the recognizer finds with the whole recording as context. Words it never finds don't count against any detector.

Simulations replay logged recognizer output. End-to-end runs push a clip through the real delay line in real time and inspect the output file.

## 1. How soon the recognizer can name a word

`td-lab scan` transcribes a clip cut off every 20 ms, with the last 2.0 s as the window, as if the capture head were at the cut. It logs what the recognizer says each time.

- One window takes a median of 52 to 60 ms to transcribe, and 62 to 69 ms at the 95th percentile.
- Some cut-off window names 28 of the 32 scripted swears. The other four are "clusterfuck" and "Motherfucker" in the dialog and noisy clips.
- 24 of the 28 were named before the word had finished.

| Time of first naming, measured from | p25 | Median | p75 | p90 | Max |
| --- | --- | --- | --- | --- | --- |
| The word's start | 100 ms | 238 ms | 407 ms | 467 ms | 599 ms |
| The word's end | -201 ms | -122 ms | -13 ms | +20 ms | |

A 120 ms "shit" was named 100 ms after it began. "ass" took 58 ms, a 180 ms "fucking" took 200 ms, and "goddamn" took 407 ms.

Two things make the cut-off reading unreliable.

- It flickers. Across consecutive cuts the swear reading held 52% of the time for "Fuck", 13% for "prick" and 62% for "ass". A newer window must be able to take a mark back.
- It reads the start of an innocent word as a swear. "Dickens" was "Dick" for 140 ms, "cockpit" was "cock" for 80 ms and "cocktails" was "cock" for 100 ms.

A 1.0 s window is cheaper, 1705 windows in 68.5 s against 88.8 s. It names only 25 of the 32, and gives 5 false alarms in 60 s of speech against 2. I kept 2.0 s.

Apple's streaming `SpeechTranscriber` is slower than re-transcribing. With `.fastResults` its volatile results arrive in bursts about once a second, and a swear first shows up 537 to 1040 ms after it starts. Without that option it takes 668 to 2981 ms. I didn't test `DictationTranscriber`.

The 238 ms median is a floor for any live detector, and people aren't faster. Marslen-Wilson's shadowing studies put human word recognition in context at about 200 ms. A delay of 0.1 to 0.2 s can only clip the end of a word.

## 2. Acting on the cut-off word

The shipping detector looks every 0.3 s and ignores a word that ends within 0.12 s of the window's end. The cut-off detector does this instead.

- It re-transcribes the last 2.0 s every 60 ms.
- A filtered word counts even when it is the last thing heard. Its mark stays open until the next result, which is the hop plus 100 ms.
- The newest window that can judge a stretch of audio decides it, so a later window can take a mark back before it plays. A window judges audio at least 0.9 s from its own start.
- In the second version, a later window that still hears the swear can't move the mark's start later. The first version let it, and a median of 70 ms of each word leaked at every delay from 0.5 s up.

Marks are padded 60 ms before and 80 ms after. The prototype was `FastPathDetector` in the lab. The policy names in the lab are `now` for shipping, `tail` for the first version and `tail2` for the second.

### Simulation on the synthetic clips

This replays the scan logs. Numbers are out of 32 scripted swears, averaged over every alignment of the detector's grid against the clip, 15 for shipping and 3 for cut-off.

| Policy | Delay | Touched | Whole | Leak | False bleeps |
| --- | --- | --- | --- | --- | --- |
| Shipping | 0.4 s | 7.1 | 0.3 | 401 ms | 0 |
| Shipping | 0.5 s | 11.7 | 1.4 | 385 ms | 0 |
| Shipping | 0.75 s | 20.5 | 9.2 | 259 ms | 0 |
| Shipping | 1.0 s | 22.1 | 16.0 | 67 ms | 0.1 |
| Shipping | 2.0 s | 22.9 | 21.0 | 0 ms | 0.1 |
| Cut-off | 0.1 s | 23.3 | 2.3 | 305 ms | 2.7 |
| Cut-off | 0.2 s | 27.0 | 6.3 | 215 ms | 2.7 |
| Cut-off | 0.3 s | 27.0 | 9.7 | 117 ms | 2.7 |
| Cut-off | 0.4 s | 27.0 | 14.0 | 80 ms | 1.0 |
| Cut-off | 0.5 s | 26.3 | 16.0 | 30 ms | 0.3 |
| Cut-off | 0.75 s | 24.0 | 18.3 | 0 ms | 0 |

### End to end on the synthetic clips

The first version, through the real delay line. The sources hold 25 swears the recognizer can hear.

| Delay | Shipping | Cut-off | Cut-off, false bleeps |
| --- | --- | --- | --- |
| 0.2 s | not run | 7 whole, 7 still audible | 4 |
| 0.3 s | not run | 7 whole, 4 still audible | 3 |
| 0.4 s | 0 whole, 24 still audible | 12 whole, 3 still audible | 2 |
| 0.5 s | 0 whole, 15 still audible | 14 whole, 5 still audible | 1 |
| 0.75 s | 6 whole, 12 still audible | 19 whole, 2 still audible | 0 |
| 1.0 s | 17 whole, 3 still audible | 19 whole, 2 still audible | 0 |
| 2.0 s | 23 whole, 2 still audible | not run | |

Each cell is one run, so a difference of one or two is noise.

### End to end on real speech

Five minutes of the stand-up special, from 1440 s to 1740 s. The recognizer finds 32 swears there with every category on, and 16 under the default categories.

| Detector | Delay | Touched | Whole | Early start | Leak | Still audible, of 16 |
| --- | --- | --- | --- | --- | --- | --- |
| Shipping | 2.0 s | 31 | 18 | 24 | 15 ms | 1 |
| Shipping | 0.75 s | 19 | 3 | 10 | 290 ms | 9 |
| Cut-off, first version | 1.0 s | 30 | 7 | 21 | 70 ms | 1 |
| Cut-off, first version | 0.75 s | 29 | 11 | 21 | 70 ms | 2 |
| Cut-off, first version | 0.5 s | 30 | 8 | 20 | 70 ms | 1 |
| Cut-off, first version | 0.3 s | 29 | 7 | 13 | 155 ms | 2 |
| Cut-off, second version | 0.75 s | 30 | 15 | 25 | 25 ms | 1 |
| Cut-off, second version | 0.5 s | 31 | 12 | 22 | 45 ms | 0 |
| Cut-off, second version | 0.3 s | 31 | 7 | 17 | 135 ms | 1 |

Every run also bleeped some audio outside the truth list. Shipping at 2 s bleeped 2.4 s of it, and the cut-off runs bleeped 2.3 to 2.7 s. I didn't inspect those stretches.

On real speech the second version at 0.75 s comes close to shipping at 2 s. At 0.5 s the recognizer can't make out any of the 16 in the output, and a median of 45 ms of each word leaks.

Five minutes of the clean sitcom, through the second version at 0.5 s with every category on, produced one bleep. It was "He'll", which is the filter bug in section 9.

### Cost

Transcribing 2 s windows back to back, which is about the load of a 60 ms hop, uses 70% of one core in `localspeechrecog` and 17% in `aned`. The shipping detector uses 25 to 35%.

## 3. Look-ahead in the browser

Players buffer ahead. If the page holds the coming audio unencrypted, ToneDown can transcribe it before it plays and needs no delay.

### YouTube

- The page appends unencrypted `audio/webm; codecs="opus"`. It asks for no key system and fires no `encrypted` event.
- 20 s of audio was in the page before playback began. That was 23 appends and 329,045 bytes within 1.6 s of load. During playback the buffer ran about 50 s ahead.
- `OfflineAudioContext.decodeAudioData` turned the first 20 s into PCM in 39 ms.

YouTube throttles automated browsers. In headless Chrome, or with `navigator.webdriver` set, the buffer stops at 60 s, a far seek never loads, and the caption track reports `is_servable: false`. The timings below come from a headed browser with no automation flag.

### Netflix

Netflix doesn't encrypt its audio.

- The page calls `requestMediaKeySystemAccess` for `com.widevine.alpha` with video capabilities only. The granted configuration has an empty `audioCapabilities`.
- The manifest, which the page decrypts and passes through `JSON.parse`, lists four audio streams at 32, 64, 96 and 192 kbps with `contentProfile: "xheaac-dash"`, `isDrm: false` and `audioKey: null`. All four video streams have `isDrm` set.
- The audio init segment the page appends has an `mp4a` sample entry with no `sinf`. The video init segment has `encv`, `sinf`, `tenc` and `pssh`. No audio fragment has a `senc` box.
- The audio SourceBuffer is `audio/mp4;codecs=mp4a.40.42`, which is xHE-AAC, at 48 kHz stereo.

The page holds 30 to 40 s of audio ahead of the playhead in the SourceBuffer. The player has downloaded 225 to 232 s ahead of the playhead, and it appends one 9.5 s piece for every 9.5 s played. When an episode resumed at 49.5 s, the audio through 51.5 s was appended 307 ms before the player called `play()`, and the audio through 61 s was appended 128 ms before.

The manifest's stream URLs answer a plain HTTPS request. The whole 78.7-minute title at 32 kbps is 19.8 MB and arrived in 0.8 s. At 192 kbps it is 114.8 MB and arrived in 2.7 s. The product shouldn't fetch these itself. It can read what the page already downloaded.

### Decoding and transcribing

| Step | Result |
| --- | --- |
| AudioToolbox, 78.7 min at 192 kbps | Decoded in 11.2 s |
| AudioToolbox, 78.7 min at 32 kbps | Decoded in 8.4 s |
| ffmpeg 9.0.2, 192 kbps | Decodes, with an occasional skipped packet |
| ffmpeg 9.0.2, 32 kbps | Drops most packets. 1116 s of 4721 s came out |
| Chrome `decodeAudioData` | Fails with `EncodingError` |
| WebCodecs `AudioDecoder`, `mp4a.40.42` | Reports support, not exercised |
| Recognizer, 78.7 min | Transcribed in 57 s, which is 83× real time |

The app should decode. At 83× real time the recognizer runs about 1% of the time during playback, against the continuous load in section 2.

### Play, pause and seek

All times are measured from the call into the player. Warning is the gap between the audio for the new position reaching the page and playback resuming.

| Action | Site | Audio in the page | Playback resumes | Warning |
| --- | --- | --- | --- | --- |
| Resume from pause | Netflix | already there | 5 ms | |
| Resume from pause | YouTube | already there | 1 ms | |
| Seek inside the appended buffer | Netflix | already there | 104 ms | |
| Seek inside the appended buffer | YouTube | already there | 41 ms | |
| Seek to audio the player had downloaded | Netflix | 15 ms | 51 ms | 36 ms |
| Far seek, to 1500 s | Netflix | 86 ms | 178 ms | 92 ms |
| Far seek, to 900 s | Netflix | 85 ms | 221 ms | 136 ms |
| Far seek, to 190 s | YouTube | 349 ms | 372 ms | 23 ms |

One 2 s window transcribes in 52 to 60 ms, and decoding it adds a few more. After a seek the warning can be shorter than that, so the extension has to hold `play()` for a few tens of milliseconds until the first second is scanned.

### Bleeping inside the page

`AudioContext.createMediaElementSource` works on Netflix's video element. With the player unmuted, an analyser in the graph saw peaks of 0.10 to 0.99. I recorded 4 s through a `ScriptProcessorNode` and matched it against the decoded stream.

- The recorded samples matched the stream with a correlation of 0.91 to 0.99.
- Their position on the media timeline was `video.currentTime` minus 40.2 to 41.0 ms across 1.5 s. One 2048-frame buffer is 42.7 ms, so the real offset is near zero. I didn't record for longer than that.
- Muting the element silenced the graph within one buffer.

A gain node in that graph can duck a word at a time taken from `currentTime`. Marks then live in media time, so pause, seek and device latency need no handling.

## 4. Captions as a second detector

### Netflix

The manifest lists every subtitle track before playback, 24 languages on the special. Each has plain-text files in three formats, `imsc1.1`, `simplesdh` and `dfxp-ls-sdh`, with `isImage: false` and no key. The track the viewer has selected is fetched before `play()`. `setTimedTextVisibility(false)` on the player hides captions while the track stays loaded.

The manifest's keys are now `audioTracks` and `textTracks`. Older userscripts look for `timedtexttracks` and find nothing.

Cue times are loose.

| Title | First word starts after the cue appears, p10 | Median | p90 |
| --- | --- | --- | --- |
| Sitcom, first 10 minutes | -227 ms | +461 ms | +1370 ms |
| Stand-up special, whole | -520 ms | -120 ms | +280 ms |

Captions name the line. They can't place a bleep.

### Captions against the recognizer

The whole special, scored with the product's filter on both the caption text and the recognizer's transcript.

| | 192 kbps stream | 32 kbps stream |
| --- | --- | --- |
| Swears in the captions | 127 | 127 |
| Caption swears the recognizer also flagged | 117 | 119 |
| Caption swears it missed | 10 | 8 |
| Misses that sit between two words it got right | 10 | 8 |
| Median gap between those two words | 510 ms | 510 ms |
| Gaps under 2 s | 8 | 7 |

The recognizer found 92 to 94% on its own. Aligning the caption text to the recognized words places every miss in a gap, usually half a second long.

The captions have holes too. I read the recognizer's 16 extra hits on the 32 kbps stream. Four are a "fucking" the captions dropped, and three are an "Oh my God" they dropped. Two more are an "Oh my God" the captions shortened to "God". The filter counts each "Oh my God" twice, once as the whole phrase and once as "my God", which accounts for five of the 16. The last two are swears the captions do have, which my pairing missed.

On the sitcom the captions hold three filter hits in 1403 cues, and the recognizer's only hit in the first 10 minutes is "He'll".

### YouTube

YouTube's auto captions replace swears with `[ __ ]`, and the `json3` format gives most words their own time. The Bill Burr clip has 709 word tokens, 596 with their own offset, and 26 of them are `[ __ ]`.

| | Count |
| --- | --- |
| `[ __ ]` tokens | 26 |
| Recognizer hits on the same audio | 22 |
| `[ __ ]` with a recognizer hit within 1.5 s | 21 |
| `[ __ ]` with no recognizer hit | 5 |
| Recognizer hits YouTube left uncensored | 1, a "goddamn" |

YouTube's time minus the recognizer's word start had a median of +40 ms and stayed within 260 ms either way. For the five the recognizer missed, its transcript lacks the word. In one place it wrote "who the are you".

Getting the caption file is the fragile part. For about half an hour every caption request from this machine got HTTP 429. That covered yt-dlp, a `fetch` of the track URL from the page, and the player's own request. Later yt-dlp fetched the file, and in the browser the page hook captured the player's own response. The player's URL carries a `pot` token, so the extension should take the file from the player's request and not make its own.

Calling `loadModule('captions')` and `setOption('captions', 'track', ...)` on the player triggered the request. A CSS rule hid the caption window.

### Following the text when the audio can't be read ahead

Some sources will have captions or lyrics and no readable audio. I simulated a detector that knows each line's text and rough time, and still hears the audio live.

- When it has heard the word before a scripted swear, it opens the mark at the end of that word.
- When it has heard words on both sides of a scripted swear and not the swear, it marks the gap.
- It ignores a cut-off word that lines up with an innocent caption word, such as "Dick" under "Dickens".

On the synthetic clips, out of 32, with lines appearing 300 ms before speech.

| Delay | Touched | Whole | Leak | False bleeps |
| --- | --- | --- | --- | --- |
| 0 s | 29.3 | 5.0 | 163 ms | 0 |
| 0.1 s | 30.3 | 8.7 | 130 ms | 0.3 |
| 0.2 s | 31.7 | 12.0 | 97 ms | 0.3 |
| 0.3 s | 31.7 | 16.3 | 25 ms | 0.3 |
| 0.4 s | 31.7 | 18.0 | 0 ms | 0.3 |
| 0.75 s | 31.0 | 19.0 | 0 ms | 0 |

With the text, 0.3 s does what 0.5 s does without it, and the false bleeps on near misses go from 2.7 to 0.3. Opening the mark one word early raises Whole at 0.2 s from 12 to 14 and cuts the leak to 63 ms. The price is 1.5 s more audio bleeped outside the scripted words, across the four clips. This is simulation on synthetic voices only.

## 5. Sound heard before

ShazamKit's `SHCustomCatalog` matches audio against reference signatures on the device, with no network. I built a catalog from one recording and asked where windows of another copy sit in it.

| Reference | Query | 3 s windows matched | Worst position error |
| --- | --- | --- | --- |
| Synthetic dialog | Same clip | 43 of 43 | 4 ms |
| Synthetic dialog | With noise | 43 of 43 | 6 ms |
| Synthetic dialog | Different speech | 0 of 28 | |
| 5 min of the special, 192 kbps | Same audio from the 32 kbps stream | 75 of 81 | 10 ms |
| Same | AAC at 64 kbps, 12 dB quieter | 81 of 81 | 5 ms |
| Same | With a music and effects bed mixed in | 81 of 81 | 6 ms |
| Same | Played at 1.05× with pitch kept | 18 of 77 | |
| Same | Played at 1.25× with pitch kept | 0 of 65 | |
| Same | A different 5 minutes of the same show | 0 of 81 | |
| The whole 78.7 minutes | 5 minutes from the other encode | 76 of 81 | 10 ms |

- A signature and a match take 2.9 ms for a 3 s window. Building the reference signature for a 34 s clip takes about 30 ms.
- 2 s windows match less often, 56 of 81 across encodes. 1 s windows match about half the time.
- A 10 s reference matched from the window that begins 1 s before it, with errors of 11 ms or less.
- The streaming call, `matchStreamingBuffer`, first matched 2.0 s into the stream. Its `predictedCurrentMatchOffset` trailed the true position by a median of 218 ms and by up to 539 ms. Explicit windows through `result(from:)` are the ones to use.

So ToneDown can keep signatures of the seconds before each swear it catches. The second play of a song, a rewatched scene or a looping short is then known 2 to 3 s in, for apps that offer no look-ahead. It stops working when the playback speed changes.

Shazam's public catalog is untested. From the unsigned lab binary `SHSession().result(from:)` fails with "Please check that you have enabled the ShazamKit App Service for this app identifier" and an HTTP 401. It needs the service enabled on ToneDown's app ID. It also sends an audio signature to Apple.

## 6. Music

LRCLIB returned 20 entries with line-timed lyrics for each of the two songs.

CeeLo Green, "Fuck You", official video.

- The lyrics hold 30 filter hits in 22 lines. 16 are "fuck", 10 are "shit", 2 are "ass" and 2 are a slur.
- The recognizer heard 13 of the 30 in the full mix. It got 11 of the 16 "fuck"s, both "ass"es and none of the "shit"s.
- Lyric lines start a median of 760 ms before the sung line, and up to 1.7 s before. A line lasts a median of 3.7 s.

Olivia Rodrigo, "drivers license", official video.

- All six LRCLIB entries I read have the clean line, so the filter finds nothing in the lyrics.
- The recognizer heard "fucking" at 166 s and at 193 s.

Running `AUSoundIsolation` first and recognizing the voice stem is worse. Hits fell from 13 to 6 on the first song and from 2 to 0 on the second.

Songs need both sources, and a lyric swear the recognizer can't hear is known only to its line. Placing it inside the line is unsolved.

## 7. Voice isolation

Apple's `AUSoundIsolation` unit, `aufx vois appl`, splits speech from everything else. This came up for games, which are now out of scope. The numbers are from 48 kHz stereo in 512-frame blocks, on a synthetic mix of the dialog clip over a bed of music and effects.

| Mode | Latency | Speed | Time per 10.7 ms block |
| --- | --- | --- | --- |
| Standard | 76 ms | 41× real time | Median 0.46 ms, worst 2.51 ms |
| High quality | 133 ms | 44× real time | Not measured |

- The voice and rest stems add back to the mix with an error 119.5 dB down.
- 90.6% of the dialog's amplitude lands in the voice stem. 88.3% of the bed stays in the rest stem.
- Voice left in the rest stem depends on the voice. It is 15 to 17 dB down for Samantha, Karen and Moira, 9 to 10 dB down for Daniel, Fred and Kathy, 7 dB down for Ralph, and not reduced at all for Albert, a robotic voice.
- The recognizer finds no swear in the rest stem. On the voice stem it loses two that it catches in the full mix.
- High quality mode separates no better.

## 8. What I'd build

In this order.

1. The browser path. An extension script in the page's main world, at document start, captures the audio appends and the caption text and sends them to ToneDown over native messaging. ToneDown decodes with AudioToolbox, transcribes ahead of the playhead, runs the filter on the transcript and on the captions, aligns the two, and returns marks in media time. A gain node in the page does the bleeping. The extension holds `play()` after a seek until the first second is scanned, with a cap near 150 ms. `TapPlaybackSession` already keeps an excluded-process list, so the browser can leave the delayed path while every audible tab is covered. A tab whose audio the hook can't read stays on the tap.
2. The cut-off detector, second version, beside the current pass in `SpeechWindowDetector`, with a default delay of 0.75 s. It needs `CensorCore.unmark`, which the working tree has.
3. The heard-before cache, with `SHCustomCatalog` and explicit 3 s windows.
4. Text following for sources with captions or lyrics and no readable audio.
5. A fix for `ProfanityFilter.normalize`.
6. A regression set built from captioned titles. The lab had scripts that scored a title's recognized swears against its captions.

## 9. Bugs and side findings

- `ProfanityFilter.normalize` drops every character that isn't a letter or digit. "who're" becomes "whore" and matches the Sexual category, which is on by default. "he'll" becomes "hell" and matches Mild, which is off by default. I confirmed both with the product's filter.
- The filter counts "Oh, my God" twice, as the phrase and as "my God". The two marks overlap, so the listener hears one bleep.
- Apple's recognizer sometimes leaves a swear out of its transcript. See the YouTube results in section 4.
- Netflix plays in one tab per browser. A second tab gets error M7020.
- The lab's first end-to-end masks were off by one IO block of 512 frames. The lab's scoring corrects for it.

## 10. Limits and open questions

- The real-speech numbers come from one comedian in one room, one sitcom and one podcast clip.
- Netflix can start encrypting audio or change its player at any time. Hooking its page stands on the same ground as other Netflix extensions, and its terms may not allow it. The fallback is the cut-off detector with captions.
- I tested no other paid service. Prime Video, Disney+, Max, Apple TV+ and Spotify's web player may encrypt audio. The hook can tell from the init segment.
- Safari is untested.
- The extension, the bridge into ToneDown and the hold on `play()` aren't built. Only their parts were measured.
- The WebCodecs decoder was only asked whether it supports xHE-AAC.
- Text following was simulated on synthetic voices only.
- Sung vocals are hard for the recognizer, and I didn't measure how well `AUSoundIsolation` separates singing.
- Lyric databases can be wrong, and their licences weren't checked. Looking a song up tells a server what is playing.
- Now-playing metadata, podcast files and local video files weren't tested. All three could give look-ahead without a browser.
- A cache keyed by title ID, shared between users, wasn't explored.

## 11. Follow-up: what building it measured

Added on 9 December 2026, after the cut-off detector, read-ahead for local files and caption following went into the product. The test set is eight real recordings with 133 swears by the recognizer's own full-context count: two podcasts, three stand-up sets, a film scene and two TV drama compilations, plus a TED talk as a clean control. Tools are `tonedown-cli truth`, `scan`, `replay`, `lock-test` and `simulate-file`. The clips and scans lived in `/tmp/td-auto` and aren't kept.

### The cut-off detector on more speech

Section 2 said 0.75 s comes close to 2 s, from one comedian. With eight recordings the knee is at 0.4 s. Replayed through the real delay line, with 2 s passes every 0.1 s from 0.3 s up and 1.5 s passes back to back below that (see below):

| Delay | Touched | Early start | Still audible, of 133 |
| --- | --- | --- | --- |
| 0.2 s | 96 | 45 | 14 |
| 0.25 s | 107 | 52 | 16 |
| 0.3 s | 108 | 61 | 11 |
| 0.4 s | 115 | 80 | 8 |
| 0.5 s | 126 | 93 | 8 |
| 0.75 s | 127 | 106 | 7 |

- The 238 ms median in section 1 doesn't hold for fast, unstressed swearing. On the podcast clip the recognizer named 8 of 22 swears within 300 ms of their start and 15 within 420 ms. While it waits it prints the words before the swear with an ellipsis, "what the...", and stretches the last one to the cut.
- `AnalysisContext.contextualStrings` with the swear list changed nothing. Alternative readings named 3 more of the 22 by 420 ms. `DictationTranscriber` was much worse: 7 of 22 by 420 ms.
- A pass every 0.06 s instead of 0.1 s gave the same counts from 0.3 s up.
- Two transcriptions of the same audio place the same word up to 150 ms apart. For the caption comparison below, which turns on where a word starts, I re-took the truth times as the median over the live windows.

So a fixed 0.25 s, which I proposed after this report, isn't enough to hide whole words when ToneDown can only listen. The product runs at 0.2 s anyway, by choice: the first sound of a swear may get out, "fu" and then the beep, as long as the rest is bleeped. At 0.2 s, 37 of the 133 played in full, and where a word was caught, a median 100 ms of it (40%) played first.

### Tuning for 0.2 s

At 0.2 s every millisecond between a word and its mark counts, so I timed the recognizer on an M4, one pass at a time:

| Audio per pass | 1 s | 1.5 s | 2 s | 2.5 s |
| --- | --- | --- | --- | --- |
| Median pass | 42 ms | 48 ms | 55 ms | 61 ms |

About 30 ms of every pass is fixed cost. Preparing the next analyzer ahead of time (`prepareToAnalyze`), a higher task priority, and `ignoresResourceLimits` changed nothing. Passes in parallel slow each other down: four at once took about 105 ms each.

So below 0.3 s each pass hears 1.5 s and starts as soon as the last one ends. Against 2 s passes every 0.1 s at 0.2 s, that touched 96 swears instead of 87 and left 14 that the recognizer can still make out instead of 41. Nothing was bleeped on the TED talk or on the synthetic near-miss clip in replay. In one real-time run of the near-miss clip a pass cut "Hitchcock" after "hitch" and bleeped part of it. Marks taken back after they began to play leave blips: 23 bleeps under 0.1 s away from any swear on the eight recordings, against 11 at 0.4 s. Back-to-back passes keep the recognizer busy whenever there is sound.

### Text following, built

Section 4's simulation becomes `ScriptFollower`. At 0.2 s on the four clips whose YouTube captions mark swears as `[ __ ]`, 55 swears: listening alone touched 46 and hid 19 whole, with the captions 54 and 47. Nothing was bleeped on the TED talk.

- YouTube's caption times alone aren't precise enough. They sit up to 260 ms from the recognizer's, so a bleep placed by the clock has to be wide. The follower uses the clock as a safety net and lets the words heard around the swear trim it.
- YouTube has two kinds of auto captions. The older, unpunctuated kind marks swears. The newer, punctuated kind drops them with no trace: "passes the out". Three of the seven captioned test videos are the newer kind, and captions don't help there.
- I tried to infer a dropped swear from a gap in the caption timing. A clean three minutes had 61 such gaps, so that idea is dead.
- Captions can be fetched without a browser by asking the way YouTube's iOS app does. The watch page's caption addresses return empty bodies without a token. This is unofficial and against YouTube's terms.
- On a song, CeeLo Green's "Fuck You", the recognizer hears 10 swears. With YouTube's captions at 0.2 s, 9 were touched and 7 hidden whole, against 5 and 2 listening alone. The captions mark 22, and bleeps placed for the ones the recognizer can't hear are wide: about 12 s of the song were bleeped more than 0.8 s from any captioned swear. LRCLIB has word-timed lyrics for it, with 28 swears, but they follow the album cut and helped less on the video: 7 touched.

### Sound heard before, done with the file itself

Section 5 suggested fingerprints for sound heard before. For a local file ToneDown has the audio itself, so it matches the live sound against the file: spectrum shape in 19 bands every 10 ms, weighted towards the loud frames.

- After a seek it finds the place in a median of 140 to 210 ms by clip, within 400 ms in 95 to 99% of 392 seeks, with a median error of 1 ms.
- Unrelated sound almost never locks: two short false locks in 14 pairs of three minute clips.
- A player's open file is visible to other processes of the same user through `proc_pidinfo`, so no player integration is needed. Checked with QuickTime Player and `afplay`.
- Through the live path, with `afplay` playing a four minute clip: following 0.7 s after playback began, and all 22 swears bleeped before they played. Again at 0.2 s, with AVPlayer playing an AAC copy straight through: 19 of 22 bleeped whole, the other 3 never heard by the recognizer in that copy. With a pause and two seeks, it found its place each time.

### Still open

- The specialist listener from the ideas list isn't built. It is the only route left to hiding whole words at 0.2 s when ToneDown can only listen.
- Subtitles for films on paid services: OpenSubtitles needs a key and a login, and no service maps a quoted line to a title.
- Shazam needs its service enabled on the App ID. Untested.
- Reading browser tabs and the Music app through Apple Events needs a consent click. Untested.

## The lab

The experiments ran from a separate lab: `td-lab`, a Swift command-line tool that links ToneDownKit, plus Python scoring scripts and browser probes driven over the DevTools protocol. It isn't published with ToneDown.
