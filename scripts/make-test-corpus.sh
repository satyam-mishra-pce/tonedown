#!/bin/bash
# Generates spoken test clips with macOS `say` (+ ffmpeg for mixing) into build/corpus.
# Used by scripts/e2e.sh to verify detection end to end without audio hardware.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=build/corpus
mkdir -p "$OUT/parts"
command -v ffmpeg >/dev/null || { echo "ffmpeg is required (brew install ffmpeg)"; exit 1; }

line() { # line <name> <voice> <rate> <text>
  say -v "$2" -r "$3" -o "$OUT/parts/$1.aiff" "$4"
  ffmpeg -loglevel error -y -i "$OUT/parts/$1.aiff" -ar 48000 -ac 1 "$OUT/parts/$1.wav"
}

concat() { # concat <out> <gap seconds> <parts...>
  local out=$1 gap=$2; shift 2
  local list="$OUT/parts/$out.txt"; : > "$list"
  ffmpeg -loglevel error -y -f lavfi -i "anullsrc=r=48000:cl=mono" -t "$gap" "$OUT/parts/gap-$gap.wav"
  for p in "$@"; do
    echo "file '$(pwd)/$OUT/parts/$p.wav'" >> "$list"
    echo "file '$(pwd)/$OUT/parts/gap-$gap.wav'" >> "$list"
  done
  ffmpeg -loglevel error -y -f concat -safe 0 -i "$list" -c pcm_s16le "$OUT/$out.wav"
}

# 1. Multi-voice dialog with profanity in varied positions.
line d1 "Samantha" 185 "Honestly, I don't give a shit what he thinks about the budget."
line d2 "Daniel (English (UK))" 180 "Oh, bollocks. That bastard took the last biscuit again, didn't he?"
line d3 "Karen" 190 "Fuck. I left my keys in the car, and now the bloody thing is locked."
line d4 "Fred" 175 "Listen, you little prick, get your ass back here and clean this up."
line d5 "Moira" 185 "She said the meeting was a total clusterfuck, and frankly she was right."
line d6 "Albert" 170 "What a bunch of bullshit. Everyone knows that son of a bitch lied."
line d7 "Kathy" 200 "Holy shit, did you see that? He's such a dumbass, I swear to God."
line d8 "Ralph" 180 "Motherfucker! Who parked their goddamn truck in my driveway?"
concat dialog 0.35 d1 d2 d3 d4 d5 d6 d7 d8

# 2. Fast continuous speech, no pauses between sentences.
line f1 "Samantha" 260 "So I walked in and the whole fucking office was empty, like what the hell, where is everybody, and then my boss comes in and says some shit about a fire drill and I'm like are you kidding me right now, this is bullshit."
concat fast 0.0 f1

# 3. The dialog under background noise + a music-like tone bed (~ -18 dB).
ffmpeg -loglevel error -y -i "$OUT/dialog.wav" \
  -f lavfi -i "anoisesrc=color=pink:amplitude=0.06:r=48000" \
  -f lavfi -i "sine=frequency=220:sample_rate=48000,volume=0.05" \
  -f lavfi -i "sine=frequency=330:sample_rate=48000,volume=0.04" \
  -filter_complex "[0][1][2][3]amix=inputs=4:duration=first:normalize=0" -c pcm_s16le "$OUT/noisy.wav"

# 4. Clean control full of near-misses that must NOT be censored.
line c1 "Samantha" 185 "The class from Scunthorpe will assume the assessment is about passionate bass players."
line c2 "Daniel (English (UK))" 180 "We read Dickens by the cockpit, sipping cocktails with shiitake mushrooms and a peacock."
line c3 "Karen" 185 "Hello, she sells sea shells. The assistant passed the glass to the ambassador in Massachusetts."
line c4 "Fred" 175 "Graduating summa cum laude, the analyst grasped the classic hitchcock film about a shuttlecock."
concat clean 0.35 c1 c2 c3 c4

echo "Corpus written to $OUT:"; ls -1 "$OUT"/*.wav
