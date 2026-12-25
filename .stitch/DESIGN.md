---
name: Capso
colors:
  primary: '#007aff'
  on-primary: '#ffffff'
  background: '#f6f6f6'
  on-background: '#1f1f1f'
  surface: '#ffffff'
  on-surface: '#000000'
  surface-container: '#f1f1f1'
  surface-container-high: '#dddddd'
  ocr-paper-base: '#edeff2'
  ocr-paper-ink: '#1c1c1e'
  ocr-paper-dark: '#333538'
  ocr-paper-base-dark: '#26272a'
  on-surface-variant: '#494949'
  secondary: '#727272'
  outline: '#d8d8d8'
  outline-variant: '#e6e6e6'
  tertiary: '#b1b1b1'
  inverse-surface: '#1f1f1f'
  inverse-on-surface: '#ffffff'
  inverse-primary: '#0a84ff'
  capture-material: '#1b1f27'
  start-capture: '#30d158'
  warning: '#ff9400'
  warning-on-light: '#c76600'
  panel-close-ink: '#363c44'
  error: '#ff3b30'
  annotation-yellow: '#ffcc00'
  annotation-green: '#33c759'
  annotation-purple: '#b052de'
  settings-surface: '#eef1f6'
  setup-top: '#1a1a1f'
  setup-bottom: '#0f0f14'
  setup-accent: '#4d8cfa'
  setup-action-end: '#3373eb'
  record-action: '#c92633'
  record-status: '#ff7373'
  marker: '#ffd60a'
  video-preview: '#242528'
  video-timeline: '#303136'
  on-video-muted: '#b3b4bb'
  waveform: '#53dbff'
  trim: '#ff9f0a'
  subtitle-guide: '#00d6ff'
typography:
  toolbar-action:
    fontFamily: SF Pro
    fontSize: 12px
    fontWeight: '600'
    lineHeight: 16px
  tool-value:
    fontFamily: SF Mono
    fontSize: 11px
    fontWeight: '500'
    lineHeight: 14px
  shortcut:
    fontFamily: SF Mono
    fontSize: 9px
    fontWeight: '700'
    lineHeight: 14px
  countdown:
    fontFamily: SF Pro Rounded
    fontSize: 40px
    fontWeight: '600'
    lineHeight: 48px
  empty-title:
    fontFamily: SF Pro
    fontSize: 26px
    fontWeight: '700'
    lineHeight: 32px
  window-title:
    fontFamily: SF Pro
    fontSize: 13px
    fontWeight: '700'
    lineHeight: 16px
  transcript:
    fontFamily: SF Pro
    fontSize: 14px
    fontWeight: '400'
    lineHeight: 24px
  body:
    fontFamily: SF Pro
    fontSize: 13px
    fontWeight: '400'
    lineHeight: 16px
  button:
    fontFamily: SF Pro
    fontSize: 13px
    fontWeight: '500'
    lineHeight: 16px
  callout:
    fontFamily: SF Pro
    fontSize: 12px
    fontWeight: '400'
    lineHeight: 15px
  caption:
    fontFamily: SF Pro
    fontSize: 10px
    fontWeight: '400'
    lineHeight: 13px
  settings-title:
    fontFamily: SF Pro
    fontSize: 20px
    fontWeight: '700'
    lineHeight: 24px
  settings-group:
    fontFamily: SF Pro
    fontSize: 11px
    fontWeight: '600'
    lineHeight: 14px
  settings-detail:
    fontFamily: SF Pro
    fontSize: 11px
    fontWeight: '400'
    lineHeight: 14px
  setup-title:
    fontFamily: SF Pro
    fontSize: 22px
    fontWeight: '700'
    lineHeight: 26px
  script:
    fontFamily: SF Pro
    fontSize: 23px
    fontWeight: '400'
    lineHeight: 29px
  record-time:
    fontFamily: SF Mono
    fontSize: 13px
    fontWeight: '600'
    lineHeight: 16px
  key-display:
    fontFamily: SF Pro
    fontSize: 28px
    fontWeight: '600'
    lineHeight: 34px
  inspector-label:
    fontFamily: SF Pro
    fontSize: 12.5px
    fontWeight: '400'
    lineHeight: 16px
  inspector-tab:
    fontFamily: SF Pro
    fontSize: 9.5px
    fontWeight: '500'
    lineHeight: 12px
  track-label:
    fontFamily: SF Pro Rounded
    fontSize: 9.5px
    fontWeight: '600'
    lineHeight: 12px
  translation:
    fontFamily: SF Pro
    fontSize: 15px
    fontWeight: '500'
    lineHeight: 20px
rounded:
  sm: 3px
  DEFAULT: 6px
  md: 8px
  lg: 13px
  xl: 16px
  result: 14px
  ocr-paper: 12px
  close-control: 12px
  pinned-control: 16px
  options: 11px
  timer: 18px
  full: 9999px
  provider: 10px
  wizard-action: 7px
  key-display: 12px
  track: 4px
spacing:
  unit: 4px
  xs: 4px
  sm: 8px
  md: 12px
  lg: 16px
  xl: 24px
  paper-inset-x: 18px
  paper-inset-y: 17px
---

# Capso design system

## 1. Visual Theme & Atmosphere

Capso is organized around **four cohesive spatial containers** across a flat, single-level 11-item menu bar (zero submenus):

1. **One Smart Screenshot Box · Three Modes (`Still | Scroll | Subtitles`)**. The selection stays in place as the user switches modes. A single-row `44 px` dark-glass dock anchors to its leading edge. When live capture begins, a locked status pill replaces the mode switcher in the same space. Scroll and Subtitles share a Stitched Preview beside the selection. Both OCR and Translation docks include a `Pin` button to detach as standalone floating panels, and `Translate Text…` reuses the exact same panel component in `.compose` mode without a capture box.
2. **Smart Recording Cockpit & Minimal PiP**: Setup, active/paused controls, inline yellow marker badges, fused amber mic warnings, and the docked teleprompter live in one top-center Dynamic Island cockpit directly under the webcam, paired with a minimal hover-pill camera PiP.
3. **Unified Studio Workspaces (Image Studio & Video Editor)**: Single-row zero-scroll toolbars paired with persistent `286–310 px` right-hand inspectors (`Annotate | Crop | Beautify` for images; single-source `Frame | Effects | Audio | Subtitles | Motion` + timeline-header `Smart Cut…` + transport-exclusive export for video; local video subtitle stitching shares the same dark Studio chrome).
4. **Settings (7-Tab) + Adaptive Cloud Share (3-Step) + 3-Tier Feedback**: Vertically resizable `720 × 560` translucent Settings with seven sidebar destinations, a native light/dark adaptive three-step Cloud Share sheet, and a strict Toast / Inline Recovery / Window-Attached Sheet feedback contract.

Redundant intermediate shells (the standalone inline editor, live fallback toolbar, bare preview window, pre-flight guide modals, and separate typed-translation dialog) are retired. The illustrated workshop, desktop, presenter, water, and sunset are sample content.

## 2. Color Palette & Roles

### Primary Foundation

| Role | Light appearance | Use |
| --- | --- | --- |
| Paper white | #FFFFFF | Title bar, editor and action labels |
| Preview gray | #F6F6F6 | Space around the capture |
| Material gray | #F1F1F1 | OCR progress, empty and failure panels |
| Paper surround | #EDEFF2 | Ready OCR pane and typed translation window |
| Editing surface | #FFFFFF | OCR transcript and original text for translation, 12 px corners |
| Dark paper | #333538 on #26272A | Editing surface and surround in dark mode |
| Chip gray | #DDDDDD | Link capsule |
| Fine gray | #D8D8D8 | Dividers in grouped controls |
| Pale gray | #E6E6E6 | Title bar edge and central divider |
| Editor charcoal | #1F1F1F | Dark workspace around images and crops |
| Smoke gray | #1B1F27 | Static approximation of dark thin material at 83% opacity |
| Settings material | #EEF1F6 | Light reference for settings chrome |
| Setup gradient | #1A1A1F to #0F0F14 | Cloud Share sheet, top to bottom |
| Preview charcoal | #242528 | Recording Editor preview surround |
| Timeline charcoal | #303136 | Playback and effect tracks |
| Muted silver | #B3B4BB | Supporting text on the dark inspector |

### Accent & Interactive

Use system blue #007AFF for Copy, Retry and the insertion point. Paint the region outlines in blue at 55% opacity. The window buttons follow macOS close red #FF5C60, minimize yellow #FAC800 and zoom green #35C759.

On a dark capture surface use bright blue #0A84FF for selection and completion. Give a selected tool 45% accent fill and a 75% accent stroke. Use start green #30D158 for Start Capture with dark lettering. Use orange #FF9400 for a recoverable problem and red #FF3B30 for Discard. Keep an icon or label beside each state.

The annotation palette follows the app's eight swatches in order. Use tomato red #FF3B30, orange #FF9400, yellow #FFCC00, leaf green #33C759, blue #007AFF, violet #B052DE, white #FFFFFF and black #000000. A white ring marks the selected swatch. The color wheel opens the custom color, eyedropper and hexadecimal controls.

Cloud Share uses #4D8CFA for the current step and the top of the action gradient, fading to #3373EB. Recording starts and stops with cranberry #C92633. Coral #FF7373 indicates an active recording. Use yellow #FFD60A for paused status, markers and the video playhead, cyan #53DBFF for the waveform and orange #FF9F0A for trim ends. The subtitle strip guide uses bright cyan #00D6FF.

### Typography & Text Hierarchy

Use #1C1C1E for the ready transcript and its heading, #68686B for the counts and #33343A for links on #E3E3E5. Use near black #1F1F1F for the window title. In other states use charcoal #494949 for messages and #727272 for secondary text.

### Functional States

An eight-spoke gray progress indicator signals recognition. A soft gray #B1B1B1 viewfinder accompanies the empty state. An amber warning triangle and a short explanation identify recoverable failures. Retry is the sole action in the failed OCR pane. The native controls use the current macOS appearance and accent. These values describe the light reference.

Use a solid white edge for a still selection, blue dashes for long capture, and a cyan strip with two handles for subtitle adjustment. A visible outline, cursor or selection handle communicates each mode even when the capture beneath it has the same hue.

## 3. Typography Rules

### Hierarchy & Weights

Use the system sans serif, SF Pro on macOS, with Helvetica Neue and Arial as fallbacks. Its compact letter shapes keep the editor legible at 14 px. Use 13 px bold for both headings, 13 px medium for actions and 13 px regular for status copy. Reserve 26 px bold for the empty message.

### Spacing Principles

Set SF Pro Regular at 14 px with 24 px line height for both the OCR transcript and typed translation input. Set letter spacing to 0.005 em (0.07 px at 14 px). Use 12 px callouts for links and the shortcut. Use tabular digits at 11.5 px for the count and a 13 px semibold heading.

Use SF Mono for dimensions, zoom and color values. Set the magnifier readout at 10.5 px, its hint at 9.5 px, toolbar chips at 11 px and the live size at 12 px. Keep shortcut badges at 9 px bold. Display a 40 px semibold rounded numeral in the self-timer. Use 13 px medium for long capture actions and 12 px semibold for the selection's Copy button.

Use 20 px bold for a settings title. Group headings use 11 px semibold uppercase lettering with 0.8 px tracking. Pair 13 px labels with 11 px descriptions. Cloud Share steps use 22 px bold headings, with 24 px on the welcome page. The recording clock uses 13 px semibold SF Mono and the key overlay uses 28 px semibold SF Pro. The teleprompter illustration uses a 23 px script. Inspector controls use 12.5 px text with compact labels down to 9.5 px for tabs and segments.

## 4. Component Stylings

### Action icons

| Action | Symbol | Usage |
| --- | --- | --- |
| Copy | Two overlapping pages, doc.on.doc | Selection, live selection, OCR, quick actions, translation, Copy All and editors |
| Done | Checkmark | Finish a capture, confirm an edit or complete a sheet |
| Save | Down arrow into a tray, square.and.arrow.down | Save the selection, media, project, PNG or configuration |

Keep the symbol stable through hover, selection and upload progress. Use 12–16 px symbols for compact actions. Pair a symbol with its label where there is room. Preserve standard text-only menu items, system dialogs and recovery actions. A checkmark can also acknowledge a completed operation. Keep the primary action specific to the task.

### Floating close controls

Put Close in the upper right of custom floating results, sheets and panels. Draw a 12 px cross centered on a 24 px circle. Use #363C44 on translucent white with a fine edge over images, and white on a subtly lighter circle over dark surfaces. Keep the larger toolbar hit areas around the same circle. Preserve native window traffic lights and independent Cancel and Stop actions.

On a pinned screenshot, retain 32 px circles and a 16 px cross. Put Lock on the left and Close on the right. Use system blue for a filled pin or a closed lock. Keep the outline pin and the open lock neutral. Give Lock and Close the same hover background and keyboard focus ring. A closed lock stays blue on hover. A nested dismissal only clears its own message. Give the dismissal and the panel separate labels and non-overlapping targets.

### Errors and recovery

Use one amber warning triangle and a readable reason. Use #C76600 on light surfaces and #FF9400 on dark surfaces. Reserve red for destructive actions, recording indicators and critical states. Use one blue Retry action with white type and 6 px corners. Keep Open Settings, Save As…, Back and dismissal controls neutral. Give a failed connection test the same primary treatment for Re-test. Never add a retry action to a passive notification.

| Recovery action | Height | Corners | Spacing |
| --- | --- | --- | --- |
| Retry in OCR and translation | 24 px | 6 px | Keep the action row outside the scrolling text |
| Retry on a screenshot or recording | 23 px | 6 px | 5 px between buttons |
| Retry in an upload message | 23 px | 6 px | 6 px between controls |
| Re-test in Cloud Share | 32 px | 7 px | 8 px vertical and 14 px horizontal padding |

Keep Re-test the same size after success and failure. Use 12 px type with a 6 px gap between the icon and label. Use #007AFF after failure and a neutral fill after success.

**Upload failure.** Place the message 8 px above the bottom of the 268 × 142 px thumbnail. A short message fits a 36 px capsule with 10 px left padding, 6 px on the other sides and a 24 px circular Dismiss button. Wrap longer reasons within the capsule. Keep Retry and Dismiss together, moving them to the next line as needed. Let only the reason scroll. Leave the preview’s upper-right Close button unobstructed.

**Save failure.** Keep a 288 × 200 px card, a 268 × 142 px preview and a 34 px footer for short labels. Place the reason on a dark label up to 222 px wide over the image, clear of Close. Wrap long paths and let the label scroll vertically. Below the image, group Save As…, Retry and Back in that order. If the translated labels need more room, move the group below the status, wrap the buttons as needed and increase the card height. Preserve the font size and preview dimensions.

**OCR and translation failures.** Break long paths within the error column. Scroll only the error text. Keep the source image visible at the 600 × 400 px OCR minimum. In a 420 × 240 px translation panel, keep Retry, Open Settings and the footer visible.

### Screenshot selection and magnifier

Smart Screenshot unifies area dragging, single-window snap, `⇧`-click multi-window selection, `F` fullscreen capture, and in-place mode switching (`Still | Scroll | Subtitles`) behind a single 38% exterior dim overlay. Keep the selected content clear, dim the outside, and place the dimension badge beside an inline active preset chip (`16:9 ▾`) that opens the shared grouped preset menu (`ASPECT RATIOS`, `FIXED SIZES`, `Manage Presets…`). Label selection size in points and output size in pixels. The menu bar is strictly **one level flat** (11 items, zero submenus) across four balanced groups: `Capture` (`Smart Screenshot ⇧⌘4`, `Translate Text…`), `Record` (`Smart Recording ⇧⌘5`, `Toggle Camera Overlay`), `Open & Edit` (`Edit Clipboard Image`, `Open Image…`, `Open Video / Project…`, `Stitch Video Subtitles…`), and `Workspace` (`Hide Desktop Icons`, `Settings… ⌘,`, `Quit Capso ⌘Q`).

The magnifier uses 13 × 13 samples in 10 px cells with a black and white outline around the center. The panel has 7 px side insets, a coordinate row, a color swatch and the value. The third row shows the copy and format shortcuts while aiming. Omit that hint during a drag. Position the panel clear of the selection and dimension badge.

### Capture toolbar & unified right-hand dock

Use the **B1 leading-anchored dock** for all three modes. Place one `44 px` row `10 px` below the selection, aligned with its leading edge. Keep a `12 px` screen margin and flip above the selection when space below runs out. Use dark thin material (`rgba(24,28,36,0.88)`), `13 px` continuous corners, a `0.5 px` white edge at 22% opacity and a soft drop shadow. Inset the row by `8 px` horizontally and `6 px` vertically.

Keep the leading slot fixed at the measured width of the localized three-mode switcher. Follow it with a `1 px` divider. Only the controls to the right change width, cross-gliding directionally inside the `44 px` bar while the leading mode well stays stationary at `0 pt` drift.

- During `.staging`, place `Still | Scroll | Subtitles` in a recessed `30 px` well with `8.5 px` corners, black at 28% opacity and a `0.5 px` white edge at 12%. Use `2 px` insets and gaps, `26 px` chips, `9 px` horizontal padding and `11.5 px` labels. The selected chip has `6.5 px` corners, a `#0A84FF` fill and semibold white text, sliding smoothly when switching modes. Keep the subtitle band drag hint attached directly to the cyan `#00D6FF` band overlay rather than stacking extra lines inside the `44 px` dock.
- During `.capturing`, lock mode switching and replace the chips in place with a centered `6 px` green `#30D158` dot, `Scrolling · N` or `Subtitles · N` in semibold tabular digits, and a closed lock. Keep the well and divider stationary as the count changes.
- When confirming discard of unsaved Still annotations, keep the leading mode well anchored on the left and morph only the right action tray into `Discard your edits? | Keep Editing | Discard`.

In **Still**, show eight `30 × 30 px` markup slots with a `5 px` lower-right triangle on grouped tools. Follow them with a divider, Undo and Redo, a divider, the OCR icon, `⋯` More and the Studio pill, then a divider and `Cancel | Pin · Upload ⌘U · Save · Copy`. Separate Cancel from Pin with a rule and fill Copy with `#0A84FF`. More contains Translate, Self-Timer and Record Selection.

| Slot | Initial tool | Other tool |
| --- | --- | --- |
| 1 | Select | |
| 2 | Rectangle | Ellipse |
| 3 | Arrow | Line |
| 4 | Freehand | Highlighter |
| 5 | Pixelate | Spotlight |
| 6 | Loupe | |
| 7 | Counter | |
| 8 | Text | |

Switching to Scroll or Subtitles preserves the selection coordinates. If the user has unsaved annotations, ask for confirmation inline before switching. Both the HUD and full Studio share the same eight-slot order, `UnifiedColorControl` (with editable `#HEX` input), `UnifiedSizeControl`, and `Fill / Outline / Trace` text effects.

### Upload to Cloud

In the frozen selection and full annotation editor, give Upload to Cloud its own slot between Pin and Save. Bind ⌘U to that action. During an upload, replace the button with a small progress indicator in the same 32 × 32 px selection slot or 30 × 28 px editor slot and suspend the shortcut. Keep neighboring actions in place. Preserve the live selection, inline editor and crop layouts.

Show a green check and “Link copied to clipboard.” for 1.5 seconds on success. Keep newer edits open if the image changed during upload. Use a single amber warning for 4 seconds when setup is missing, Offline Mode is on or the quota has been reached. Preserve the image on failure.

### Contextual toolbar

Leave a 4 px gap between the main row and its 48 px options row. Use an 11 px corner radius and a 12 × 6 px pointer aimed at the selected slot. Move the pointer with the slot when either row approaches the edge of the display. Flip the options row when space is tight.

- Arrow and Line share three stroke patterns. Arrow has a separate menu for standard, filled, double and tapered heads. The full editor shows all four choices inline.
- Shape tools offer a filled or hollow option. Freehand and Highlighter share a slot. Use three thickness buttons followed by the current value.
- Pixelate, Blur and Solid share the redaction control. Expose block size for Pixelate and Blur, color for Solid, and Auto-Redact alongside the mode.
- Text shows size controls, a palette and Fill, Outline and Trace. Loupe offers 1.5×, 2×, 3× and 4×. Use 14 px swatches on the floating toolbar and 17 px in the editor.

### Timer, scrolling and subtitle capture

The self-timer floats in a 112 × 116 px panel with 18 px corners and a 74 px progress ring. Hover reveals the top-right `×` cancellation affordance (aligned with the recording countdown).

Scroll and Subtitles share a right-hand **Stitched Preview**. In the 1440 × 900 reference, use a `296 px` wide panel with `15 px` corners and `rgba(24,28,36,0.90)` material. Align its top and bottom edges with the capture frame. Highlight the `photo.stack` toggle while the preview is visible. Place the output dimensions above three equal footer actions, `Annotate | Copy | Save PNG`. When the preview is hidden, move those actions into More. Keep the blue `Done` button exclusively in the bottom dock.

- **Scroll** shows Cancel, Preview and Done after the locked frame count. Scrolling the page adds frames automatically. Confirm discard inline if the user cancels with stitched frames.
- **Subtitles** shows Cancel, Preview with the strip count, `Manual | Auto`, Subtitle Strip (crop), `⋯` More, `+ Append Subtitle` and Done. In Auto, Pause or Resume replaces Append Subtitle. Use Subtitle Strip to adjust the cyan `#00D6FF` band and More to retake the first frame. The preview stacks strips beneath the first frame and provides Move Up, Move Down and Delete for the selected strip.

### Quick Access, floating screenshots and translation

Quick Access uses a 288 × 200 px translucent card with 14 px corners and a 268 × 142 px draggable thumbnail (subtle drag grip on hover, retiring the redundant Drag icon button). The hover footer exposes six clean slots: `Annotate`, `Copy`, `Save` (primary blue), `Pin`, `Upload to Cloud`, and `⋯`. Both `⋯` and the right-click context menu are generated from one shared action model (`Save As… ⇧⌘S`, `Extract Text ⇧⌘O`, `Translate to <Lang> ⇧⌘T`, `Upload to Cloud`, `Show in Finder`). Compact mode (`180 × 101 px`) fits all six actions on a single bottom row clear of `Close`. Save and upload failures share one unified `DeliveryFailureBar` that pauses auto-dismiss while uploading or showing recovery actions.

Double-clicking a Quick Access thumbnail opens the unified `FloatingScreenshotWindow` (retiring the bare `Preview` window) in an **unpinned** inspection state with hover controls (unfilled `Pin`, zoom badge, `FloatingCloseButton`) and a bottom quick-action pill (`Annotate`, `OCR`, `Translate`, `Copy`, `Save`). Clicking `Pin` promotes the same window to a floating desktop pin with dark-mode-adaptive Lock and Close controls, checked `Opacity` levels (`100% / 75% / 50% / 25%`) preserved across lock/unlock cycles, and 8% hover click-through when locked.

The unified 420 px `TranslationPanel` retires both `CaptureGuideWindow` and `TypedTranslationInputWindow`, handling `.compose`, `.streaming`, `.done`, and `.failed` / OCR-empty states in place without window teardown. The header language-pair selector is available in `.compose` before submitting, opens a SwiftUI `.popover` anchored directly beneath the language button (with a clickable `Open Settings…` footer), and preserves Pin and window position when switching languages. Primary copy binds `⇧⌘C` so native `⌘C` stays free for partial text selection, and header `Copy` disables during `.loading` and `.failed`.

### Annotation Studio, crop and beautify

The full Annotation Studio uses a zero-scroll single-row dark toolbar sharing the exact eight-slot grouped order from the capture HUD, paired with a centered `Annotate | Crop | Beautify` mode switcher and pinned output actions (`Copy`, `Pin`, `Upload`, `Save`) on the right. Tool parameters, editable `#HEX` color input, style presets, `Crop` (aspect ratios, pixel dimensions, rotate/flip, edge snapping, output resize, revert), and `Beautify` (background style, Dusk gradient, ratio, Auto Balance, padding, corners, shadow) all live cleanly in a persistent `286 px` right-hand inspector (collapsible on narrow windows `<960 px`), maximizing vertical canvas height and matching the Recording Editor layout. Unsaved-change dismissal uses a non-modal window-attached confirmation sheet rather than an app-blocking modal alert.

### OCR Window buttons

The blue Copy button (`⌘↩`) sits beside a secondary `Translate` (`⌘T`) handoff button that sends the (possibly edited) transcript straight into `TranslationPanel` without clipboard round-trips. Retry is a 24 px tall blue button in the failed state. Disable Copy and Translate when the editor is empty. Keep the source image visible across `ready`, `recognizing`, `empty`, and `failed` states.

### OCR source image and Recognized Regions

Fit the complete image inside 16 px of padding. Give it a soft black shadow at 14% opacity with a 2 px downward offset and 4 px radius. Scale the region coordinates with the image. Draw unfilled 1 px outlines with 3 px corners. Keep the outlines passive and show them only once recognition returns regions.

### OCR links

The window has one task. When links exist, place a 38 px horizontal scrolling strip under the paper with 14 px side and 10 px bottom insets. Give capsules 8 px of separation and each icon a 6 px gap from its label. Limit the URL to 186 px and truncate in the middle. A printed link and matching QR code share one capsule with a QR symbol and an outward arrow.

### Shared editing surface

Use one white sheet with continuous 12 px corners on #EDEFF2 for the ready transcript and for the original text in typed translation. In OCR, leave 15 px on each side, 1 px below the header and 16 px above the links or footer. Keep the recognizing, empty and failed states on their original panel. Keep the interior neutral and plain. Use a fine 0.7 px outline in #2C3540 at 10% with a -0.3 px outline offset, #B9D8FF text selection highlight, and three light shadow layers, expressed as x offset, y offset, blur, spread and color.

| Layer | X | Y | Blur | Spread | Color |
| --- | --- | --- | --- | --- | --- |
| Contact | 0 | 1 | 2 | 0 | #19223418 |
| Near | 0 | 4 | 9 | -3 | #18293E21 |
| Diffuse | 0 | 11 | 24 | -9 | #2130482B |

On focus, preserve the three shadows and use a 1 px accent outline at 73% opacity. Add a 2 px outer ring in system blue at 12% and a blue glow at 25% with a 6 px downward offset, 20 px blur and −5 px spread.

The OCR and typed translation boards show the verified light appearance. In dark mode, use #EFEFF2 text on #333538 paper over #26272A. Adapt the accent, edge and shadows to the native macOS appearance.

Keep one selectable, editable plain-text area. Text starts 18 px from each side including native line-fragment padding, and 17 px vertically. For OCR at window widths up to 670 px, reduce the side margins to 12 px, the lower margin to 14 px and the horizontal text inset to 15 px. Long text scrolls inside the paper. The native OCR editor focuses at the end and updates the character count on each edit.

### OCR recognition and recovery

Center a 32 px spinner and one short label while reading. With zero results, center a viewfinder above the empty message. On failure, group the amber warning, message and blue Retry with 16 px gaps and 24 px margins. Let long error details scroll. Keep the left pane visible through all four states.

### Settings navigation, cards and forms

Capso Settings uses a vertically resizable `720 × 560` default window (`min 680 × 480`) on a translucent `#EEF1F6` sidebar material. Reserve `180 px` for the sidebar and preserve the **seven** cohesive destinations in exact order: `General`, `Permissions`, `Screenshots`, `Recording`, `Delivery & Cloud`, `Text & Translation`, and `Shortcuts`. Only the detail pane scrolls.

- **`Permissions`** displays all six macOS privacy rows with **one** trailing action per row (`Open Settings` or `Request`), eliminating duplicate buttons.
- **`Screenshots`** absorbs Screenshot Format (`PNG | JPEG | HEIC`), Quality, Filename Template (with clickable `{date}` `{time}` `{app}` chips and live preview), and Opened Images behavior, and moves `Annotate Window Toolbar` behind a `Customize…` sheet matching `Menu Bar Items`.
- **`Recording`** absorbs Recording Export Quality and Video Codec (`H.264 | HEVC`).
- **`Delivery & Cloud`** combines Quick Access (Position, Card Size, Follow Pointer, Trackpad Swipe Gestures, Auto-Close), Save Location (Folder + Monthly Subfolders), and Cloud Share (inline connection test status replacing modal alerts + `Configure…`).

Secondary forms (`Menu Bar Items`, `Annotate Toolbar Customize…`, `Automation URLs`, `Add Custom Preset`, clickable `Filename Tokens`) live in focused sheets or popovers sized cleanly within the `560 px` window height.

### Cloud Share

The Cloud Share setup attaches a **native light/dark adaptive 3-step sheet** (`600 × 520 px`) directly to `Delivery & Cloud` (`1. Provider → 2. Credentials & Test → 3. Done`). Step 2 combines provider-scoped Credentials, a collapsible `Need keys? Open Dashboard` helper, Public URL prefix with live link preview, and inline `Test Connection / Re-test` on one screen so fixing an error requires zero back-and-forth navigation. Re-opening setup prefills existing non-secret values from Keychain.

### Smart Recording cockpit and camera

Smart Recording consolidates setup, active/paused controls, inline yellow marker badges (`M2 · 00:16`), fused amber mic-muted warnings, and the docked teleprompter (edit & auto-scroll) into a single **top-center Dynamic Island cockpit** directly under the webcam, clearing the bottom desktop completely.

- **Pre-recording setup** pairs the mode/dimension chip, four source toggles, a compact `MP4 · 30fps · Preview ▾` output summary, and the cranberry `#C92633` Record button, with an inline docked teleprompter editor.
- **Active recording** fuses Stop, pulsing coral `REC`, monospaced clock, Pause/Resume, inline marker pill, fused amber audio warning strip, and auto-scrolling teleprompter with blue reading guide into one cohesive top unit.
- **Floating camera PiP** stays minimal in circle, square, landscape, or portrait framing with a hover-reveal quick pill (4 shapes + Mirror + `···`) and full context menu including camera device switching.
- **Recording preview card** aligns with Quick Access (`288 × 200` and compact parity, Play, Edit, Copy, Save, Upload to Cloud, inline Discard).

### Recording Editor

Open as a standard `NSWindow` at `1080 × 720` (`min 880 × 600`) with a `310 px` right-hand inspector, a `294 px` 5-lane timeline (`Cut / Speed / Freeze`, `Zoom & 3D`, `Blur & Spotlight`, `Subtitles`, `Motion & Stickers`), and `Save Project (⌘S)` in the window titlebar.

- **`Smart Cut…`** is promoted to the timeline header beside `Marker` and `Waveform`, replacing legacy one-click `Cut Silences`.
- **Single-source inspector tabs**: `Frame` keeps one `Aspect Ratio` (zero duplicate Export section); `Effects` keeps one `Cursor Size` slider (transport bar owns the canonical `Add` menu); `Audio` renders only `Track Mix` (`0–200%`), `Voice Ducking`, and `Loudness`; `Subtitles` renders only the canonical transcription/bilingual/SRT/style/cues panel; `Motion` lists built-in and custom HTML templates.
- **Transport-exclusive export**: The transport bar exclusively owns `Estimated Size`, `MP4 / GIF / M4A`, `Codec`, `Quality`, and standardized `[Copy] [Save]`. During export, only the 24%-dimmed preview shows progress (`Exporting MP4 · 64%` + `Cancel`) while the transport bar stays cleanly disabled without a second progress bar; completion appears as a non-blocking top-right banner (`Reveal in Finder` + `Dismiss`).

### Notifications and 3-tier recovery

Capso enforces a strict 3-tier feedback contract:

1. **Tier 1 — Passive Toast (`ToastPresenter.shared`)**: Single app-wide presenter (`50 px` above bottom edge, `1.5 s` default, Reduce Motion & VoiceOver aware) using adaptive `#C76600` amber on light glass and `#FF9400` on dark glass (never low-contrast system yellow).
2. **Tier 2 — Inline Recovery (`InlineRecoveryView` / `DeliveryFailureBar`)**: Persistent in-context amber warning, scrollable error reason, primary blue `#007AFF` `Retry`, and neutral secondary actions (`Open Settings`, `Open in OCR`, `Save As…`).
3. **Tier 3 — Confirmation Sheets & System Alerts**: Document-scoped confirmations (`Discard Edits`, `Save Opened Image`, `Save Recording`) attach via `beginSheetModal(for:)` to their owning window; standalone `NSAlert` is reserved for windowless system prompts (Automation URL consent, Input Monitoring / Camera permissions).

## 5. Layout Principles

### Grid & Structure

Open the OCR Window at 900 × 550 logical pixels. A 32 px title bar spans two equal panes separated by a 1 px rule. In the ready state use a 42 px header that can grow, the flexible paper editor, an optional link strip and a 50 px footer. Whitespace separates these rows. Keep all actions outside the scrolling editor.

Keep the settings sidebar fixed and scroll long detail panes. In the Recording Editor let the preview absorb changes in window size while the inspector and transport maintain their dimensions. Use the same time scale on all five tracks. Keep sheet footers visible while the content scrolls.

### Whitespace Strategy

In the OCR Window use 16 px horizontal and 12 px vertical header insets. Give the footer 12 px on every side and leave 10 px between the keyboard hint and Copy. In a toolbar, use narrow gaps within each tool family and a single divider between families.

### Alignment & Visual Balance

Center the capture, align the transcript to the leading edge and align the action group to the trailing edge. Keep the header title and counts on opposite sides. Allow a second line with a 3 px gap when the labels need more room.

### Responsive Behavior & Touch

Keep both OCR panes at the 600 × 400 minimum. The native window can grow with the available display. Controls target desktop pointers and keyboards. On narrower screens scroll the annotation tools while keeping the output group visible. Long capture uses compact spacing below 840 px of available width and moves the subtitle mode picker to a second row below 560 px.

## 6. Design System Notes for Stitch Generation

### Language to Use

Describe a native macOS capture utility. Preserve the area under review, place transient controls beside it and give each operation a clear primary action.

### Color References

Use paper white #FFFFFF over #EDEFF2 for multiline editing, material gray #F1F1F1 for controls and system blue #007AFF for the primary action.

### Component Prompts

- Keep the source centered. Place an editable transcript beside it, with a small character count above and Copy at the bottom right.
- Preserve the source image during recognition. Center the progress indicator and its caption in the right pane.
- Keep the window size fixed. Replace the transcript with an amber warning triangle, a short explanation and a blue Retry button.
- Place the selection toolbar outside a frozen screenshot. Activate the Arrow slot and attach its stroke and color controls below.
- Show the captured card in its hover state. Keep the image fixed and replace the caption with the action row.
- Open the editor with Beautify expanded. Keep output actions visible while the main tool group scrolls.
- Show the Permissions pane with the six access rows. Give each row a readable state and direct action.
- Show Smart Recording with MP4 selected and the camera and microphone enabled. Keep the red recording button separate from the source selectors.
- Place a selected blur segment under the video playhead and show the matching adjustable region in the preview.
- Show a failed Cloud Share test with a specific reason and Re-test. Preserve the public URL and example link.

### Incremental Iteration

Compare the ready, recognizing, empty and failed states at the same dimensions. Check the minimum window next. Preserve the source image position and leave space for localized counts and longer recovery text. Check both the frozen and live selection toolbars when changing an action.

Verify keyboard focus, ongoing work, errors and completed operations in the same shell. Compare camera-only, GIF and MP4 toolbars. Check the long settings panes at the native size. Keep the available primary action legible in a narrowed inspector.

### Canvas index (grouped by 6 spatial product containers)

| Container Row | Spatial Container Group | Screens (42 total, left-to-right flow) |
| --- | --- | --- |
| **Row 0 · Entry & Tokens** (`y = 0`) | **Design System & Flat Menu Bar Entry** (1 screen + `DESIGN.md`) | `DESIGN.md`, `/capture/menu` |
| **Row 1 · Container 1** (`y = 1520`) | **Smart Screenshot Stage** *(B1 Single-Row 44 px Leading-Anchored Dock)* (6) | `/capture/selection`, `/capture/presets`, `/capture/timer`, `/capture/toolbar`, `/capture/scrolling`, `/capture/subtitles` |
| **Row 2 · Container 2** (`y = 2780`) | **Smart Recording Cockpit & Minimal PiP** *(Top-Center Dynamic Island)* (5) | `/recording/setup`, `/recording/countdown`, `/recording/active`, `/recording/preview`, `/recording/camera` |
| **Row 3 · Container 3** (`y = 4040`) | **Image & Subtitle Studio** *(Unified `#1F1F1F` Dark Studio + 286 px Inspector)* (4) | `/editor/annotate`, `/editor/crop`, `/editor/beautify`, `/capture/subtitle-editor` |
| **Row 4 · Container 4** (`y = 5300`) | **Video Recording Editor** *(310 px Single-Source Inspector + 294 px 5-Lane Timeline)* (7) | `/video/frame`, `/video/effects`, `/video/audio`, `/video/subtitles`, `/video/motion`, `/video/smart-cut`, `/video/export` |
| **Row 5 · Container 5** (`y = 6560`) | **Post-Capture: Quick Access, Floating Pin, OCR & Translation** (7) | `/results/quick-access`, `/results/gestures`, `/results/pin`, `/ocr/ready`, `/ocr/states`, `/translation/panel`, `/translation/states` |
| **Row 6 · Container 6** (`y = 7820`) | **Settings (7-Tab), Adaptive Cloud Share (3-Step) & 3-Tier Feedback** (12) | `/settings/general`, `/settings/permissions`, `/settings/screenshots`, `/settings/recording`, `/settings/delivery-cloud`, `/settings/text-translation`, `/settings/shortcuts`, `/settings/panels`, `/cloud/setup`, `/cloud/done`, `/feedback/status`, `/feedback/dialogs` |

The unified Capso Stitch canvas contains **42 active desktop boards** + **`DESIGN.md`** (43 nodes total, pruned from 77 legacy boards), arranged into Row 0 (`DESIGN.md` + `/capture/menu`) and **6 horizontal product container rows** from top (`y = 0`) to bottom (`y = 7820`). All 42 boards are self-contained desktop stages (`1440 × 900` / `1024` canvas height, or `1560 × 975` for all 7 high-density Video Editor boards) with pure inline CSS + SVG and zero external dependencies.
