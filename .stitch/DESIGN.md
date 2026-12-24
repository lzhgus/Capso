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

Capso keeps the image visible from selection to export. A dark floating toolbar follows the capture. The active tool opens a second row of controls attached by a small pointer. A person reviewing a screenshot can inspect each mark against the original, then copy, save, pin or upload the result.

The annotation editor gives the capture a charcoal surround. Quick Access uses small translucent cards. The OCR Window pairs a capture with a single raised writing surface for the editable transcript. The typed translation window uses the same paper, text spacing and focus treatment. A soft shadow separates the paper from its cool gray surround. The illustrated workshop, desktop, presenter, water and sunset are sample content. Their lettering and colors belong to the examples.

Settings uses a pale translucent sidebar and grouped controls. Cloud Share guides the user through a focused dark sheet. During recording the controls stay outside the image whenever space allows. The video editor combines a large preview, a timeline and a persistent inspector. Its dark appearance is the reference for these boards.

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

Smart Screenshot supports window selection, dragging an area and full-screen capture. The standard bottom hint describes those choices. In quick-copy mode the hint explains how to hold Command to show tools. Keep the selected content clear, dim the outside, and put the dimension badge outside the selection whenever space permits. Label selection size in points and output size in pixels.

The magnifier uses 13 × 13 samples in 10 px cells with a black and white outline around the center. The panel has 7 px side insets, a coordinate row, a color swatch and the value. The third row shows the copy and format shortcuts while aiming. Omit that hint during a drag. Position the panel clear of the selection and dimension badge.

### Capture toolbar

Use a dark thin material surface with 13 px corners, a 0.5 px white edge at 16% opacity and a black shadow at 26% opacity, 9 px radius and 4 px downward offset. Place the 44 px toolbar beside the selection. Give the frozen row 8 px horizontal and 6 px vertical padding. Each markup slot is 30 × 30 px with 7.5 px corners and a 2 px gap. A 5 px corner triangle marks grouped tools.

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

After these eight slots, group Undo and Redo, then Long Capture, Capture Text, Beautify and More. End with Pin, Upload to Cloud, Save, Cancel and the blue Copy button. The last group uses 32 px targets. Long Capture opens Scrolling Capture and Subtitle Capture. More retains translation, Share to Cloud, the timer, recording and selection changes.

For a live selection, start with Annotate, Long Capture, Capture Text and More. Include the dimensions and preset, then Pin, Save, Cancel and Copy Live Selection. Omit the frozen drawing tools in this state.

### Upload to Cloud

In the frozen selection and full annotation editor, give Upload to Cloud its own slot between Pin and Save. Bind ⌘U to that action. During an upload, replace the button with a small progress indicator in the same 32 × 32 px selection slot or 30 × 28 px editor slot and suspend the shortcut. Keep neighboring actions in place. Preserve the live selection, inline editor and crop layouts.

Show a green check and “Link copied to clipboard.” for 1.5 seconds on success. Keep newer edits open if the image changed during upload. Use a single amber warning for 4 seconds when setup is missing, Offline Mode is on or the quota has been reached. Preserve the image on failure.

### Contextual toolbar

Leave a 4 px gap between the main row and its 48 px options row. Use an 11 px corner radius and a 12 × 6 px pointer aimed at the selected slot. Move the pointer with the slot when either row approaches the edge of the display. Flip the options row when space is tight.

- Arrow and Line share three stroke patterns. Arrow has a separate menu for standard, filled, double and tapered heads. The full editor shows all four choices inline.
- Shape tools offer a filled or hollow option. Freehand and Highlighter share a slot. Use three thickness buttons followed by the current value.
- Pixelate, Blur and Solid share the redaction control. Expose block size for Pixelate and Blur, color for Solid, and Auto-Redact alongside the mode.
- Text shows size controls, a palette and Fill, Box and Trace. Loupe offers 1.5×, 2×, 3× and 4×. Use 14 px swatches on the floating toolbar and 17 px in the editor.

### Timer, scrolling and subtitle capture

The self-timer floats in a 112 × 116 px panel with 18 px corners and a 74 px progress ring. Hover replaces the countdown with the cancellation affordance.

Enclose long captures in a 2.5 px blue stroke at 80% opacity with a 6 px dash and 4 px gap. Keep the preview beside the capture and the action bar outside it. A single row has 8 px padding around 32 px controls. Cancel and the preview toggle lead. Start Capture is green and Done is blue. The scrolling preview reports stitched height and frame count.

In subtitle mode show the first frame above appended strips. Mark the selected strip with blue, with reorder and delete controls below. Support manual append and automatic scanning. For a local video use a 940 × 570 px content area with a 760 × 440 px minimum, a player on the left and a 264–340 px preview on the right. Keep Copy, Save PNG and Done together in the footer.

### Quick Access, pinned screenshots and translation

Quick Access uses a 288 × 200 px translucent card with 14 px corners. Fit the image inside 268 × 142 px with black letterboxing and 7 px corners. The 34 px footer swaps the captured status and metadata for controls on hover or focus. Use 29 × 28 px targets with 6 px corners. Keep the 24 px close button in the upper right and the stack index in the upper left.

Order the actions as Annotate, Copy, Save, Drag and Pin. Add Upload to Cloud when sharing is available. More contains Save As, Extract Text and Translate. Save is the primary action here. Compact mode uses a 180 × 101 px card and places two rows of controls over its 160 × 85 px preview. Keep at least 4 px between the compact grid and Close. A failed save uses the shared recovery footer.

Drag a screenshot preview into another app or double-click to enlarge it. With Swipe Gestures enabled, a swipe toward the screen edge closes a preview. An incomplete swipe springs back. Swiping down tucks the stack against the bottom edge, leaving a 22 px strip with a centered 36 × 4 px handle. Click the handle or swipe up to restore the stack.

Pinning leaves the image in an 8 px rounded frame. Inset the 32 px circular Lock and Close controls 12 px from the upper left and upper right respectively. Center a temporary 68 × 28 px zoom badge between them. Place an 8 px resize handle near the lower right corner.

The translation result is a 420 px wide translucent card with 14 px corners. Center the language pair in a 37 px header. Put Pin at left and Copy followed by the circular Close at right. Reserve a 30 px footer. Use a scrolling middle section for the translation and collapsible original, then a provider and shortcut footer. Size the result between 240 and 520 px high according to source length. The expanded sample uses 264 px to keep both the original and the footer readable. In the Original heading, center the 12 px Copy icon in a 24 × 20 px target. Keep that target separate from the disclosure control.

### Annotation editor, crop and beautify

Place a 16 px rounded, dark toolbar above the charcoal image canvas. By default show Select, Arrow, Line, Rectangle, Ellipse, Text, Freehand, Pixelate, Counter, Highlighter, Spotlight and Loupe. Use 29 × 38 px tool targets. Leave 1 px between adjacent tools and between swatches, with 4 px between groups. Follow the palette with a fixed 314 px style group containing a 76 px size slider. Keep presets, Crop, Beautify, Undo and Redo in the scrollable section. Keep Close, Drag, Extract Text, Copy, Pin, Upload to Cloud and Save fixed on the right. Highlight Save in blue.

Crop places ratio and pixel fields, rotate and flip at the top. Keep Cancel and Apply at the trailing edge. Dim the exterior by 45% and draw white thirds guides at 35% opacity. Use 18 px corner brackets with 3 px strokes and a small pixel-size badge. Keep edge snapping, output resize and Revert to Original below the image.

Beautify opens under the toolbar. Use 80 px setting labels and 8 px row gaps. Show background style, color or gradient, ratio, Auto Balance, padding, corners and shadow. The Dusk example blends slate purple #5A5C86 into lavender gray #B5A9BC. Its native settings use 40 px padding, 12 px corners and a 20 px shadow radius.

### OCR Window buttons

The blue Copy button is about 80 × 26 px with a two-page icon. Retry is a 24 px tall text button. Both use 6 px corners and white labels. Use native focus and pressed feedback. Disable Copy when the editor is empty. The native app owns keyboard handling and clipboard operations.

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

### Window selection, presets and inline editing

Use 30% black over the desktop and 30% system blue over each chosen window. Preserve 10 px rounded cutouts. The multi-window hint counts the selected windows and explains when to release Shift. The preset menu groups Freeform and four aspect ratios above three fixed sizes, then lists Manage Presets. Mark the current choice. Keep the ratio badge above the selection and the dimensions beside it.

For an inline edit keep the image in its original screen position. Darken the surround by 38%. The 14 px rounded toolbar sits next to the image and grows from 58 to 102 px high for text. Keep Select through Highlighter together, allow this group to scroll and keep Close, Copy, Pin and Save visible. The additional 44 px band exposes Fill, Outline and Trace. The separate Annotate window uses its own 12-tool layout described above. Right-clicking a tool changes visibility. Hidden tools sit in a dark chevron popover. Presets combine a color swatch, tool name and size. Use a 260 px sheet for adding a crop ratio.

### Result windows and delivery

Quick Access has both a small overflow menu and a full context menu. Include Show in Finder only for an existing file. Use a standard resizable window with a black image well for the larger Preview. Fit the image proportionally. Reserve the Upload slot for progress and success. Upload failure places a capsule with a warning, the reason, Retry and Dismiss over the thumbnail. Dismiss clears the message. Close in the top corner dismisses the preview.

Locking a pin disables resizing and passes mouse events through the content. Set image opacity to 72% and reduce it to 8% when the pointer passes over it. Keep the lock control reachable. Unlocked images have a separate opacity menu with 100%, 75%, 50% and 25% options.

While adjusting a subtitle strip, separate Reset and Apply from the capture actions. During automatic capture replace Append Subtitle with Pause or Resume. Keep the last stitched frame visible when the user chooses between Keep Editing and Discard. Retake First Frame, Copy and Save PNG live in the More menu.

### Settings navigation, cards and forms

Capso Settings uses a fixed 680 × 480 content area on a translucent sidebar material. Reserve 180 px for the sidebar. Give it 8 px horizontal and 12 px vertical padding with 2 px between destinations. Use a 20 px icon column, a 10 px gap, and a 6 px rounded selection. Preserve the nine destinations in order from General to Shortcuts. Only the detail pane scrolls.

Inset the detail column 28 px horizontally and 24 px vertically. Separate groups by 20 px. Keep the section heading 8 px from its card. Use an 8 px corner radius, a fine translucent outline and a divider between rows. Each row has a minimum height of 40 px, with 14 px horizontal and 10 px vertical padding. Align each control at the trailing edge, across from a label and optional two-line description. Favor short switches, segmented controls and compact menu pickers. Keep permission state legible with a dot, text and an action. The shortcut recorder pairs keycaps with action names.

In General, place Customize… beside Menu Bar Items. Use a 520 px wide sheet with 20 px padding and a 400 px scrolling list. Organize the 14 commands into All-in-One, Screenshots, Recording and More tools. Allow dragging, moving up or down and changing visibility within a group. Each group has Reset. Keep Reset All and Done outside the scrolling region.

In Quick Access, place Trackpad after the position and card controls and before Screenshot Previews. Show Swipe Gestures enabled by default, with a short hint for swiping toward the edge or down.

The Automation URLs sheet is 520 px wide, with a 360 px maximum list height. Keep Copy All and Done outside its scrolling region. Add Custom Preset is a 360 px sheet for aspect ratios and fixed sizes. The 300 px filename token popover pairs a monospace token with a sample value. A custom translation endpoint can expose API key, endpoint, model and connection rows. Render sample values and masks only.

### Cloud Share

The setup sheet always uses a dark appearance. Fit six steps inside 640 × 560 px. Place the setup title and circular Close control in the header. Inset each step by 24 px. The footer combines six progress dots, a numerical count and the relevant actions. Enlarge the current dot to 8 px from 6 px. Transition between steps over 180 ms when motion is enabled.

The introduction uses a 64 px cloud badge. Present the four providers as 10 px rounded rows with a 44 px badge and selection indicator. The reference follows Cloudflare R2 from preparation through masked credentials, the public URL and a connection test. Keep the sample share link visible during the test. Put a recovery action alongside validation errors. Show Save after a successful test and Done on completion. The unconfigured and offline states share the settings layout. Preserve the distinction between these two messages.

### Smart Recording and camera

Place the 630 × 48 mode selector at the top center, 24 px below the visible desktop edge. Area, Window, Full Screen, Last Area and Camera use A, W, F, R and C. On narrow displays let the title disappear before its icon and key. The area selection uses white corners and edge handles. The recording border is a 3 px red stroke with a 2 px gap outside the capture.

Use a 506 px wide toolbar with 15 px side insets, 12 px vertical insets, 11 px between rows and 8 px between controls. The first row pairs output dimensions with audio sources, camera, teleprompter and cancel. The second row has format, resolution, rate and codec. GIF omits codec and marks audio unavailable. Camera Only removes the format and system audio controls. The last row pairs After Recording with the red 32 px high Start Recording button and its 9 px white dot.

Recording uses the same 112 × 116 countdown as the self-timer with a red ring. The active strip starts with Stop and a status column, followed by Pause or Resume, marker, restart and delete. Keep the 13 px monospaced clock stable between states. A small flag panel acknowledges a new marker. Float a 340 px wide microphone warning 8 px from the controls. Center the key overlay on a 78% black surface with 12 px corners. Use 28 px semibold type with 14 px side and 10 px vertical padding.

A floating camera supports circle, square, landscape and portrait framing. Its context menu controls the device, shape, size, mirroring, hover fade and click-through. The sample portrait is an illustration. Unsaved video previews share the 288 × 200 card and 268 × 142 image well. Overlay a 34 px play control, then reveal Edit, Copy and Save on hover. Keep the discard decision within the card.

### Teleprompter

Use a 540 × 220 panel near the top-center camera, resizable down to 380 × 150. Give the black background an initial opacity of 78% and 13 px corners. The toolbar has play or pause, reset, Edit or Done, three sliders, snap and close. At compact widths move the sliders to a settings popover. Support 14–48 pt script type, 10–150 pt per second and 30–95% opacity. Use a thin blue reading guide during playback.

### Recording Editor

Open at 1080 × 720 with an 880 × 600 minimum. The reference uses a larger window with the same fixed controls. A 310 px wide inspector runs the full height. The preview fits the composite frame in 16 px of padding. Keep playback controls and the timeline in a 294 px high region underneath. Reserve the right side of the transport for estimated size, MP4, GIF or M4A, codec when available, quality, Copy and Save. Collapse export options to a menu before reducing the output controls to icons.

The timeline header summarizes edits, markers, waveform visibility and effective duration. Use a 16 px marker ruler above a 44 px filmstrip with a cyan waveform and orange trim ends. Keep five aligned 24 px lanes separated by 4 px. Their order is Cut / Speed / Freeze, Zoom & 3D, Blur & Spotlight, Subtitles, Motion & Stickers. Pair colored segments with short text or icons and show handles on the active one. Align the yellow playhead across tracks. Keep times monospaced to tenths of a second.

The inspector uses five equal tabs with icons above 9.5 px labels and a 6 px rounded accent selection. Inset the scrolling column 14 px and allow 18 px between groups. Frame holds scene presets, background, device frame, cropping, camera and export. Effects holds segments, pointer and keystrokes. Audio includes track mix, voice ducking, loudness and audio tools. Subtitles includes transcription, Smart Cut, translation, SRT, caption styles and cue editing. Motion uses two columns with 8 px gaps for six built-in templates, then custom import and the selected overlay.

The 560 × 480 Smart Cut sheet lets the user select and audition detected pauses, fillers and repeated takes. Keep the selection count and time saved beside Cancel and Apply. During export dim just the preview by 24% and center a 220 px progress indicator, status and Cancel. After completion, use an inset 10 px rounded banner with Reveal in Finder and Dismiss. Preserve access to the timeline.

### Translation and guidance

First-use guides are 480 px wide with 24 px padding. Group three steps around blue 20 px symbols in a 32 × 34 px column. Show the shortcut or menu route when relevant. The area and existing-image paths have distinct first steps. Translation of selected text explains the Accessibility permission. Distinguish on-device, online and custom providers in the second step.

The 460 × 300 typed translation panel has 20 px outer insets. Use the shared raised paper for Original with 18 px horizontal and 17 px vertical text insets, SF Pro 14 px on 24 px lines, and a blue focus edge. Keep Cancel and Translate outside the scrolling field. The language popover is 260 px wide with a 320 px maximum list height. Each row pairs the language and code, with a check on the selected language. Preserve the result shell during initial progress, streaming, pinning, copying and recoverable failure. A partial translation keeps a small progress label beneath the text. Failure offers a blue Retry button and a neutral Open Settings button.

### Notifications and decisions

A transient toast has 16 px horizontal and 10 px vertical padding, a 16 px icon and up to four lines of 13 px medium type. Position it 50 px above the visible bottom edge. The default dismissal delay is 1.5 seconds. Keep actions in persistent panels when a person must decide. Permission, save and discard examples use the app icon, a concise question, consequences and specific action labels. The native system owns these dialogs and their keyboard defaults.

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

### Canvas index

| Group | Screens |
| --- | --- |
| OCR Window | `/ocr/ready`, `/ocr/recognizing`, `/ocr/empty`, `/ocr/failed` |
| Selection and controls | `/capture/controls`, `/capture/menu`, `/capture/selection`, `/capture/toolbar`, `/capture/redact`, `/capture/timer`, `/capture/upload` |
| Long capture | `/capture/scrolling`, `/capture/subtitles`, `/capture/subtitle-editor` |
| Results | `/results/quick-access`, `/results/gestures`, `/results/pin`, `/results/translation` |
| Image editor | `/editor/annotate`, `/editor/crop`, `/editor/beautify` |
| Settings | `/settings/general`, `/settings/permissions`, `/settings/screenshots`, `/settings/recording`, `/settings/quick-access`, `/settings/cloud-share`, `/settings/export`, `/settings/text-translation`, `/settings/shortcuts` |
| Cloud Share setup | `/cloud/welcome`, `/cloud/provider`, `/cloud/prepare`, `/cloud/credentials`, `/cloud/connection`, `/cloud/done` |
| Recording setup | `/recording/mode`, `/recording/toolbar`, `/recording/options` |
| Recording controls | `/recording/countdown`, `/recording/active`, `/recording/paused`, `/recording/audio-warning` |
| Video results and camera | `/recording/preview`, `/recording/camera` |
| Teleprompter | `/recording/prompter-edit`, `/recording/prompter-play`, `/recording/prompter-settings` |
| Video inspector | `/video/frame`, `/video/effects`, `/video/audio`, `/video/subtitles`, `/video/motion` |
| Timeline and export | `/video/timeline`, `/video/smart-cut`, `/video/progress`, `/video/done` |
| Window selection and presets | `/capture/window`, `/capture/multi-window`, `/capture/presets` |
| Inline editing and options | `/editor/inline`, `/editor/options` |
| Preview and sharing | `/results/preview`, `/results/sharing`, `/results/pin-options` |
| Guidance and typed translation | `/ocr/guide`, `/translation/guide`, `/translation/input` |
| Translation results | `/translation/language`, `/translation/progress`, `/translation/failed` |
| Subtitle controls | `/capture/subtitle-options` |
| Settings sheets | `/settings/panels`, `/settings/menu-bar-items` |
| Feedback and dialogs | `/feedback/status`, `/feedback/dialogs` |

The private Capso canvas contains 76 desktop boards and one design system. In the left group the four OCR states sit above capture, results and image editing. Below them are window selection, inline editing, delivery, guidance and translation. The last row of the left group shows Menu Bar Items, Quick Access gestures and Upload to Cloud, from left to right. The right group starts with Settings, Cloud Share, supporting panels and feedback. Recording, camera, teleprompter and video editing follow beneath.

The four original OCR boards target 1800 × 1100 Retina frames at twice the 900 × 550 logical size. The split view also fits a 1024 px tall Stitch frame by adjusting the scrollable center, keeping the footer visible. The three full image editor boards and nine video editor boards use a 1560 × 975 desktop. The other boards target 1440 × 900. At the 1024 px desktop height, extend the backdrop to the edges and preserve the scale of controls. Some compact windows are enlarged for inspection. Listed component dimensions are native layout points. A page showing several samples together is a component reference. It represents separate app states.

All screens are static HTML references. The ready OCR transcript and typed translation example accept local edits. Scrolling areas and the advanced shortcuts disclosure remain accessible. The examples do not record, run recognition, access accounts, execute automation URLs or send text. They contain illustrated media, demonstration values and masked fields. Font metrics, system symbols, alerts, glass and shadows can vary by renderer.
