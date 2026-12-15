---
version: 1
slug: "site-index-html"
primary_target: "site/index.html"
related_targets: []
---

# ToneDown website: landing page

Scope: `site/index.html` (with `site/styles.css`, `site/main.js`). Visitor mode: Persuade.

Audience: parents with kids in earshot of a Mac, and adults who would rather not hear swearing. Job: decide in seconds
that ToneDown does what it says, trust it with their Mac's sound, download it. Action: Download for Mac (free; every Download button opens a pay-what-you-want dialog with a quieter "Download without paying").
Secondary: donate (swear jar), view source on GitHub.

Proof on hand: the mechanism itself (delay line, on-device speech, marked frames), the app's real figures, the
near-miss word list, open source. No testimonials, user counts or ratings exist; none may be invented. The README has
measured results from test recordings; quote them exactly or not at all (the FAQ's "about three in four" is 96 of 133).

Constraints: the page never prints a word on ToneDown's lists unmasked in its demos (category descriptions may quote the
app's own mild and religious examples). Links live in one config object in `main.js`: the download is the DMG on GitHub
Pages (satyam-mishra-pce/tonedown-releases), donations go to GitHub Sponsors, the source to satyam-mishra-pce/tonedown.
Honest about the delay and the misses. Requirements: Apple silicon and macOS Tahoe 26. Layout must not shift: CLS 0.

Memorable moment: the hero's live delay line, where words are heard at one head, marked coral, and arrive as beeps at
the other head 0.2 s later. Then the swear jar, a still 3D render in the app icon's materials, beside a live count of
the words the page bleeped. The jar is never animated.

Real app assets in use: the app icon (a 3D render, `img/app-icon.webp`, with PNG favicons), the menu glyph (the paths of
Sources/ToneDown/QuoteGlyph.swift as an SVG symbol), the menu snapshot (build/snapshots, sample data, labeled) and the
swear jar (`img/jar.webp`, rendered from `scripts/site-jar.py`). The Family notes are an HTML recreation using the app's
own sample notes, labeled. Unresolved: maker's name.

## Direction contract

THESIS: The page owns the head start. It shows sound being heard, read and marked before it plays, 0.2 s ahead of the
speakers, instead of the category's headline, screenshot and three feature cards.

OWN-WORLD: Apple product-page grammar (huge tight display type, black theatre chapters alternating with light ones, grey
copy with bright lead phrases, pill actions, glass local nav over content) built in project-x's borderless system: depth
only as fill, no borders, rings or hairlines, concentric radii, one ease, things arrive by un-blurring. Neutrals plus
one signal, the app's bleep coral (#ff6b57), used only for caught words, beeps and "on".

STORY: It bleeps swearing in every app before it plays → yes, the apps you use (every app) → here is exactly how →
it reads ahead when it can (files, captions and lyrics, or listening live, and what each costs) → and it leaves
Scunthorpe alone → you choose the words → kids can't just switch it off → the sound stays on your Mac → here is the
real menu → honest answers → it's free, there's a swear jar → download. Each chapter answers the question the one
before it raises, and dark and light chapters alternate until the closing pair.

FIRST VIEWPORT: Black. Two-line headline centred at up to 96px, one sentence under it, Download pill and a quiet "See
how it works" link, a line of fine print with the requirements. Below, filling the width, a rounded raised panel holding
the live delay line: waveform flowing left, the 0.2 s band between the Playing and Listening heads near the right,
captions with masked coral words.

FORM: Apple product page, pinned by the user's brief (with project-x's borderless UI). No roll ran, so no seed key.
Signature interaction: scroll scrubs time through the delay line in the pinned "How it works" chapter.

FINISH: unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance
