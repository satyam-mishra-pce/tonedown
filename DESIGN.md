---
name: ToneDown Website
description: An Apple-inspired, borderless product page that shows sound being caught before it plays.
colors:
  signal-coral: "#ff6b57"
  signal-coral-on: "#1d1d1f"
  dark-bg: "#000000"
  dark-raised: "#161617"
  dark-raised-2: "#232325"
  dark-fg: "#f5f5f7"
  dark-soft: "#d2d2d7"
  dark-muted: "#86868b"
  light-bg: "#ffffff"
  light-raised: "#f5f5f7"
  light-raised-2: "#e8e8ed"
  light-fg: "#1d1d1f"
  light-soft: "#424245"
  light-muted: "#6e6e73"
  success-green: "#30d158"
  light-success-green: "#1a7f37"
  desk-glow: "#2c2563"
  desk-night: "#120f2b"
  desk-black: "#07060f"
typography:
  display:
    fontFamily: "-apple-system, BlinkMacSystemFont, Geist, system-ui, sans-serif"
    fontSize: "clamp(46px, 6.6vw, 92px)"
    fontWeight: 600
    lineHeight: 1.03
    letterSpacing: "-0.026em"
  headline:
    fontFamily: "-apple-system, BlinkMacSystemFont, Geist, system-ui, sans-serif"
    fontSize: "clamp(40px, 5.4vw, 76px)"
    fontWeight: 600
    lineHeight: 1.05
    letterSpacing: "-0.024em"
  body:
    fontFamily: "-apple-system, BlinkMacSystemFont, Geist, system-ui, sans-serif"
    fontSize: "17px"
    fontWeight: 400
    lineHeight: 1.47
    letterSpacing: "-0.012em"
  label:
    fontFamily: "-apple-system, BlinkMacSystemFont, Geist, system-ui, sans-serif"
    fontSize: "14px"
    fontWeight: 500
    lineHeight: 1.3
    letterSpacing: "normal"
rounded:
  pill: "999px"
  control: "16px"
  tile: "32px"
  panel: "26px"
spacing:
  gutter: "clamp(20px, 4.5vw, 48px)"
  control: "44px"
  control-large: "54px"
  section: "clamp(104px, 13vw, 176px)"
components:
  button-primary:
    backgroundColor: "{colors.dark-fg}"
    textColor: "{colors.dark-bg}"
    rounded: "{rounded.pill}"
    padding: "0 22px"
    height: "44px"
  button-primary-large:
    backgroundColor: "{colors.dark-fg}"
    textColor: "{colors.dark-bg}"
    rounded: "{rounded.pill}"
    padding: "0 30px"
    height: "54px"
  button-quiet:
    backgroundColor: "transparent"
    textColor: "{colors.dark-fg}"
    rounded: "{rounded.pill}"
    padding: "0 22px"
    height: "44px"
  raised-tile:
    backgroundColor: "{colors.dark-raised}"
    textColor: "{colors.dark-fg}"
    rounded: "{rounded.tile}"
    padding: "36px"
---

# Design System: ToneDown Website

## Overview

**Creative North Star: "The Head Start"**

ToneDown's public website is a visual system for the public website in `site/`, not the native macOS app UI. It treats the product's 0.2 second delay as a visible advantage: sound is flowing, words are being read and marked, and only then do they reach the listener. The page uses Apple product-page grammar—large, tightly set display type, quiet explanatory copy, pill actions, and alternating theatre-black and paper-light chapters—while remaining materially borderless.

Depth is communicated by fill, not outlines. Raised charcoal or white surfaces sit inside larger fields, with a single signal color reserved for caught words, beeps, selected states, and the "on" state. Interaction arrives by un-blurring: the authored motion vocabulary combines blur, translation, opacity, and one exponential ease-out curve. The product's honest caveats remain part of the page's visual voice: delay, imperfect detection, on-device processing, and free/open-source status are stated without invented proof.

**Key Characteristics:**
- Apple-like, high-contrast display hierarchy with quiet supporting copy.
- Black/white tonal chapters and rounded fill-based surfaces.
- Signal coral is rare and functional: caught words, beeps, and active controls.
- Borderless controls and containers with one visible focus outline for keyboard access.

## Colors

The palette is neutral and theatrical, with one warm coral signal, the app's own bleep accent, that marks the exact moment ToneDown intervenes.

### Primary
- **Signal Coral** (`#ff6b57`): The only bright brand signal; marks caught words, waveform replacements, selected switches, and the swear-jar count.

### Neutral
- **Theatre Black** (`#000000`): Dark chapter background and page-level stage.
- **Charcoal Surface** (`#161617`): Raised tiles, panels, and navigation material in dark chapters.
- **Lifted Charcoal** (`#232325`): Stronger dark hover/fill state.
- **Cloud White** (`#f5f5f7`): Dark-theme foreground and primary action fill.
- **Soft White** (`#d2d2d7`): Secondary dark-theme text.
- **Muted Grey** (`#86868b`): Supporting copy and labels.
- **Paper White** (`#ffffff`): Light chapter background and light-theme inner surfaces.
- **Light Surface** (`#f5f5f7`): Light-theme raised containers.
- **Light Lift** (`#e8e8ed`): Light-theme secondary surface.
- **Ink** (`#1d1d1f`): Light-theme foreground and dark primary-action text.
- **Soft Ink** (`#424245`): Secondary light-theme text.
- **Light Muted Grey** (`#6e6e73`): Supporting copy in light chapters.
- **Success Green** (`#30d158`): Live-call status in dark contexts.
- **Light Success Green** (`#1a7f37`): Live-call status in light contexts.

### Named Rules
**The One Signal Rule.** Coral is reserved for caught words, beeps, active/on states, and the donation count; it is not a general decoration.

**The Fill-Only Depth Rule.** Surfaces separate by tonal fill. Do not add borders, hairlines, or decorative rings to manufacture hierarchy.

## Typography

**Display Font:** Geist, with `-apple-system`, BlinkMacSystemFont, system-ui, and sans-serif fallbacks.
**Body Font:** Geist, with the same system fallbacks.
**Labels:** The same sans family. There is no monospace face on the page.
**Loading:** Apple devices draw the page in their system font. Elsewhere Geist is preloaded and declared `font-display: optional`, so a late font never reflows the page.

**Character:** A compact, confident sans voice carries the product-page clarity. Large weights and negative tracking create the Apple-like headline scale; muted copy and bright lead phrases keep technical explanations calm and legible.

### Hierarchy
- **Display** (600, `clamp(46px, 6.6vw, 92px)`, 1.03): Hero and closing statements; tight, balanced, and limited to the page's largest claims.
- **Headline** (600, `clamp(40px, 5.4vw, 76px)`, 1.05): Chapter headings and product explanations.
- **Body** (400, 17px, 1.47): Explanatory copy, with `strong` phrases promoted to the foreground color and weight 600.
- **Label** (500, 14px, 1.3): Fine print, controls, tags, and compact status labels.

### Named Rules
**The Quiet Lead Rule.** Supporting text stays muted; emphasize the product's actual claim with weight and foreground color rather than gradient or ornamental treatment.

## Layout

The page uses a centered maximum content width of 1200px and fluid gutters (`clamp(20px, 4.5vw, 48px)`). Chapters are generous (`clamp(104px, 13vw, 176px)` vertical padding) and alternate dark and light backgrounds. The hero centers its headline and CTA, then gives the full-width delay-line stage a rounded raised container. Content grids use two- and three-column arrangements at desktop widths, collapse to one column below 1068px or 734px, and keep interactive stages readable on mobile.

The signature `How it works` chapter is a tall scroll track with a sticky viewport: scrolling scrubs four phases of one delay-line illustration. The two middle phases cover about a tenth of a second each, so scrolling slows time right down around the swear.

Chapter order: hero, every app (bento), How it works, "It reads ahead when it can" (the three ways ToneDown finds words), Scunthorpe, your words, family setup, privacy, the menu, FAQ, the swear jar, close. Each chapter answers the question the previous one raises (does it work on my apps, how, how well, will it bleep innocent words, can I choose, can kids turn it off, where does the sound go, what will I see). Dark and light chapters alternate; only the swear jar and the close share black. The bento sits between the hero and How it works so the two delay-line stages are never adjacent.

**Layout stability is a requirement.** Anything that changes after first paint keeps its box: text that swaps sits in a grid cell with its longest form (`.delay-hint`, `.jar-count`), controls never change size when their label changes, slider-driven visuals move by transform, translate and clip-path only, and every image carries width and height. The page measures CLS 0 at 360 to 1440 px wide. Spacing uses rounded control heights of 44px, large CTA heights of 54px, 20px desktop tile gaps, and smaller 14px mobile gaps. Responsive behavior hides secondary navigation links, reduces tile padding, and keeps controls pill-shaped rather than introducing alternate visual systems.

## Elevation & Depth

Depth is primarily tonal layering: black or white chapters contain charcoal or light-grey raised surfaces, and inner controls use translucent elevation fills. A soft ambient shadow is reserved for floating marks, menus, the sticky mobile transcript, and the toast; it is never a hard offset shadow. The nav uses a specific Apple-like local glass effect (saturation and 20px backdrop blur) to remain legible over chapters, not as general decoration.

### Shadow Vocabulary
- **Floating mark:** `0 18px 44px -14px rgb(0 0 0 / 0.38), 0 6px 14px -6px rgb(0 0 0 / 0.22)`; used for the closing brand mark.
- **Transient surface:** soft diffuse shadows on menus, toast, and the mobile sticky screen; used only when a surface must visibly float above content.

### Named Rules
**The Flat-at-Rest Rule.** Most tiles, panels, buttons, and chapters rely on fill alone; elevation is a restrained exception for floating or sticky surfaces.

## Shapes

The form language is concentric and fully rounded: pills use `999px`, controls and inner rows use 12–20px radii, panels use 26px, and major tiles use 32px. Borders are absent from the visual language. Rounded clipping controls overflow inside stages and tiles. The only line-like treatment is the 2px `:focus-visible` outline required for keyboard access; it is a state indicator, not a decorative ring.

## Components

### Buttons
- **Shape:** Fully rounded pill (`999px`), borderless.
- **Primary:** Foreground fill with inverse text; standard height 44px and 22px horizontal padding, or 54px and 30px for hero/closing CTAs.
- **Hover / Focus:** Primary fill becomes pure white in dark chapters; quiet controls gain a tonal elevation fill. Keyboard focus uses a single 2px foreground outline with a 3px offset.
- **Secondary / Ghost:** Transparent at rest, tonal fill on hover; links use an underline on hover and a small chevron translation.

### Cards / Containers
- **Corner Style:** Major tiles and stages use 32px; panels use 26px; inner rows use 16–20px.
- **Background:** Dark chapters use charcoal fills; light chapters use light-grey or white fills.
- **Shadow Strategy:** Flat by default; soft shadows only for floating/sticky surfaces.
- **Border:** None.
- **Internal Padding:** 36px for desktop tiles, 24–28px on mobile, and 10–16px for nested stages.

### Inputs / Fields
- **Style:** Borderless white pill, 44px high, 18px horizontal padding; placeholder text is muted.
- **Focus:** A single 2px foreground outline; the add-word group uses the same outline on `:focus-within`.
- **Behavior:** The input supports the custom-word demonstration and remains paired with a compact primary Add button.

### Navigation
- **Style:** Fixed 52px local nav with a compact wordmark, quiet section links, Donate, and Download.
- **Surface:** Dark translucent charcoal or light translucent white with saturation and 20px backdrop blur; it changes with the chapter beneath it.
- **States:** Links increase opacity on hover; Download is a small primary pill. Secondary links disappear at 1068px, and Donate is hidden below 734px.

### Delay-Line Stage
The signature component is a rounded raised panel containing a canvas waveform, Playing and Listening heads, masked captions, and a sound toggle. The 0.2 second head start is a filled band, drawn about 46 to 110 px wide, so the time scale zooms in until it is legible. The two heads flank the band: the Playing tag ends at the play head, the Listening tag starts just right of the listening head, and "0.2 s" sits between them. Space right of the listening head stays empty, because that sound has not arrived yet. Timing follows the app's defaults: a 1.5 second window read again in back-to-back passes of about 48 ms, padding of 0.06 s before and 0.08 s after a word, and a mark that can start mid-word and grows with the word until a pass hears it end. Caught stretches and replacement beeps use Signal Coral. The hero animates continuously while the How-it-works instance is scrubbed by scroll and labels each catch with its margin ("caught 53 ms before it played"). The tags sit in their own strip above the waveform: the waveform starts 58 px down, so neither the band nor the 1.5 s reading window (6 px larger than the band on each side) ever runs under a tag. A coral mark has the band's own height and 12 px radius, so it fills the band instead of sitting inside a grey ring. A caught word's label is centred under the part heard so far, which keeps it under its mark while the word is still arriving. In "You hear", a bleep that has been read but not played yet is a coral tint with coral text; it turns solid as it plays.

### Ways Panel
One raised panel of three white rows: files read ahead, captions and lyrics followed, listening live. Each row pairs a short explanation with a status chip in the menu's own words and icons, and a strip of "what the f*** was that" drawn as bars. The beep covers the whole word in the first two rows and starts after the first sound in the third, so the honest trade-off is a picture, not a footnote. Rows are 22px radius inside the 32px panel: inner radius is the outer radius minus the padding.

### Family Notes
A recreation of the Family tab in the site's own language: a locked line, then "While you were away" with three sample notes in the app's wording, muted alert icons and tabular times. Neutral colors only; coral stays for bleeps.

### Word Pills
Suggested words in "Also bleep" are toggle pills (`aria-pressed`): grey with a plus at rest, coral when on, the plus turning into a cross. They switch in place, so nothing around them moves. Typed words become coral chips after them.

### Swear Jar
A still image, `img/jar.webp`: a glass jar of silver coins with a porcelain lid whose coin slot glows coral, path-traced in Blender from `scripts/site-jar.py` with the app icon's materials. It is not animated in any way, not even a scroll reveal. The render's background is pure black and fades to black at the bottom edge, so it sits on the jar chapter with no visible edge. Only the count beside it changes.

### Download Dialog
Every Download button opens a pay-what-you-want dialog before the DMG downloads; links with a modifier key, links marked `data-direct`, and pages without JavaScript go straight to the file. A centred charcoal sheet (32px radius, the floating-surface shadow) on a dimmed, blurred page arrives by un-blurring. On phones (734px and below) it is a sheet from the bottom edge with a grip, and it closes when dragged down past a third of its height or flicked. The ask step shows the swear jar render (`mix-blend-mode: lighten` drops its black background into the charcoal), "Pay what you want.", the same $3 / $5 / $10 / $25 control as the swear jar (one shared amount), a full-width primary "Pay $5 and download", then a quieter text button, "Download without paying", in muted 14px. It is quieter, but never hidden: it stays legible, focusable and in the tab order. "Pay $5 and download" is a link to GitHub Sponsors for that amount, opened in a new tab; pressing it changes the button to "Download Now" with the download icon, and the second press starts the download and moves to the done step: "Thank you. ToneDown is downloading.", a star card (one line on `--elev` with a small white "Star" button to the repo), Done and "Try again". Reopening the sheet resets the button. The swear jar's Donate button links to the same Sponsors page. "Download without paying" leads to a star step instead: a chevron back button (top left, mirroring the close button) returns to the ask step, a star badge on `--elev`, "Then leave a star.", a full-width primary "Star on GitHub and download" and a quiet "Download without starring". The star button opens the repo in a new tab and moves to "Thanks for the star." with "ToneDown starts downloading when you come back to this tab.", a primary "Download ToneDown" and a quiet Done; the download starts when the tab regains focus, so it never competes with GitHub opening. "Download without starring" goes straight to the done step, without the star card. There is no fine print under the ask step, and no install steps after the download. Steps change with a crossover: the old step fades out with a slight blur (140ms), the sheet eases to the new height and the new step slides in from the side it comes from (420ms, `--ease`); forward moves come from the right, Back from the left. Reduced motion swaps instantly.

### Family Download Prompt
The Family chapter ends with a large primary Download button and one line of fine print saying where family setup lives (Settings > Family, from an administrator account). It is the page's only mid-page Download button, placed where a parent's interest peaks.

### Segmented Control and Switch
Segmented controls use a translucent elevation track with a pill-shaped selected fill. Switches are 51×31px pills with a white thumb; the active track is Signal Coral. Both communicate state through fill and motion, not borders.

## Do's and Don'ts

### Do:
- **Do** use the neutral black/white chapter rhythm and charcoal/light raised fills to establish depth.
- **Do** reserve `#ff6b57` for caught words, beeps, active states, and the swear-jar amount.
- **Do** make the 0.2 second delay visible through a waveform, heads, marked spans, and honest explanatory copy.
- **Do** keep every box stable after first paint: reserve room for swapped text, size controls for their longest label, and move slider visuals by transform.
- **Do** preserve the 1200px maximum, fluid gutters, generous chapter spacing, and responsive single-column collapse.
- **Do** use rounded pills and concentric radii; use the one 2px focus outline for keyboard visibility.
- **Do** let motion arrive by un-blurring with the shared cubic-bezier ease and respect reduced-motion preferences.

### Don't:
- **Don't** add borders, hairlines, decorative rings, gradients in text, or generic outlined-card treatments.
- **Don't** spread coral across headings, backgrounds, or decoration; it is the intervention signal.
- **Don't** hide the delay, missed words, English-only scope, or on-device privacy claims behind marketing ornament.
- **Don't** replace the scroll-scrubbed delay line with a screenshot, generic hero metric, or a grid of icon feature cards.
- **Don't** use unmasked profanity in demonstrations; the website keeps listed words masked.
- **Don't** animate the swear jar or drop coins into it. That was tried and looked cheap; the jar is a still render.
