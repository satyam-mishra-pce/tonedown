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

ToneDown's public website is a visual system for the public website in `site/`, not the native macOS app UI. It treats the product's 2-second delay as a visible advantage: sound is flowing, words are being read and marked, and only then do they reach the listener. The page uses Apple product-page grammar—large, tightly set display type, quiet explanatory copy, pill actions, and alternating theatre-black and paper-light chapters—while remaining materially borderless.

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
**Label/Mono Font:** Geist Mono is available for measurement-oriented code, though the page's visible labels use the sans family.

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

The signature `How it works` chapter is a tall scroll track with a sticky viewport: scrolling scrubs four phases of one delay-line illustration. Spacing uses rounded control heights of 44px, large CTA heights of 54px, 20px desktop tile gaps, and smaller 14px mobile gaps. Responsive behavior hides secondary navigation links, reduces tile padding, and keeps controls pill-shaped rather than introducing alternate visual systems.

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
The signature component is a rounded raised panel containing a canvas waveform, Playing and Listening heads, masked captions, and a sound toggle. The 2-second gap is a filled band; caught stretches and replacement beeps use Signal Coral. The hero animates continuously while the How-it-works instance is scrubbed by scroll.

### Segmented Control and Switch
Segmented controls use a translucent elevation track with a pill-shaped selected fill. Switches are 51×31px pills with a white thumb; the active track is Signal Coral. Both communicate state through fill and motion, not borders.

## Do's and Don'ts

### Do:
- **Do** use the neutral black/white chapter rhythm and charcoal/light raised fills to establish depth.
- **Do** reserve `#ff6b57` for caught words, beeps, active states, and the swear-jar amount.
- **Do** make the 2-second delay visible through a waveform, heads, marked spans, and honest explanatory copy.
- **Do** preserve the 1200px maximum, fluid gutters, generous chapter spacing, and responsive single-column collapse.
- **Do** use rounded pills and concentric radii; use the one 2px focus outline for keyboard visibility.
- **Do** let motion arrive by un-blurring with the shared cubic-bezier ease and respect reduced-motion preferences.

### Don't:
- **Don't** add borders, hairlines, decorative rings, gradients in text, or generic outlined-card treatments.
- **Don't** spread coral across headings, backgrounds, or decoration; it is the intervention signal.
- **Don't** hide the delay, missed words, English-only scope, or on-device privacy claims behind marketing ornament.
- **Don't** replace the scroll-scrubbed delay line with a screenshot, generic hero metric, or a grid of icon feature cards.
- **Don't** use unmasked profanity in demonstrations; the website keeps listed words masked.
