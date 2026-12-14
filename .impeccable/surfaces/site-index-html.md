---
version: 1
slug: "site-index-html"
primary_target: "site/index.html"
related_targets: []
---

# ToneDown website: landing page

Scope: `site/index.html` (with `site/styles.css`, `site/main.js`). Visitor mode: Persuade.

Audience: parents with kids in earshot of a Mac, and adults who would rather not hear swearing. Job: decide in seconds
that ToneDown does what it says, trust it with their Mac's sound, download it. Action: Download for Mac (free).
Secondary: donate (swear jar), view source on GitHub.

Proof on hand: the mechanism itself (delay line, on-device speech, marked frames), the app's real figures, the
near-miss word list, open source. No testimonials or accuracy numbers exist; none may be invented.

Constraints: the page never prints a word on ToneDown's lists unmasked in its demos (category descriptions may quote the app's own mild and religious examples). Links for download, donation and GitHub are placeholders kept
in one config object in `main.js`. Honest about the delay and the misses.

Memorable moment: the hero's live delay line, where words are heard at one head, marked coral, and arrive as beeps at
the other head 2 s later; then a swear jar that fills with one coin for every word the page bleeped.

Real app assets in use: the app icon (a 3D render, `img/app-icon.webp`, with PNG favicons), the menu glyph (the paths of Sources/ToneDown/QuoteGlyph.swift as an SVG symbol) and the menu snapshot (build/snapshots, sample data, labeled). Unresolved: real links, maker's name.

## Direction contract

THESIS: The page owns the two-second head start. It shows sound being heard, read and marked before it plays, instead
of the category's headline, screenshot and three feature cards.

OWN-WORLD: Apple product-page grammar (huge tight display type, black theatre chapters alternating with light ones, grey
copy with bright lead phrases, pill actions, glass local nav over content) built in project-x's borderless system: depth
only as fill, no borders, rings or hairlines, concentric radii, one ease, things arrive by un-blurring. Neutrals plus
one signal, the app's bleep coral (#ff6b57), used only for caught words, beeps and "on".

STORY: It bleeps swearing in every app before it plays → here is exactly how → here is the real menu → you choose the words → it leaves
Scunthorpe alone → the sound stays on your Mac → honest answers → it's free, there's a swear jar → download.

FIRST VIEWPORT: Black. Two-line headline centred at up to 96px, one sentence under it, Download pill and a quiet "See
how it works" link, a line of fine print. Below, filling the width, a rounded raised panel holding the live delay
line: waveform flowing left, "Listening" head at right, "Playing" head 2 s behind, captions with masked coral words.

FORM: Apple product page, pinned by the user's brief (with project-x's borderless UI). No roll ran, so no seed key.
Signature interaction: scroll scrubs time through the delay line in the pinned "How it works" chapter.

FINISH: unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance
