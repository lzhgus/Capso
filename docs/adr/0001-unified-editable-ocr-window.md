# Unified Editable OCR Window

Upstream Capso splits text recognition into two disconnected flows—an asynchronous "Instant OCR" that silently writes to the clipboard with a toast, and a read-only split-pane "Visual OCR" overlay for existing captures. We decided to unify every OCR entry point into a single **OCR Session** backed by one split-pane **OCR Window** that opens immediately in a recognizing state, displays the source image with passive recognition outlines on the left and an editable text editor on the right, and never writes to the clipboard until the user explicitly copies. This eliminates silent-failure ambiguity after area selection, preserves clipboard contents, and lets users inspect or fix OCR mistakes against the original image before copying.

## Considered Options

- **Keep upstream's dual Instant/Visual OCR paths**: Rejected because screen-area OCR gave no deterministic in-progress feedback, overwrote the clipboard without review, and forced two separate UIs and onboarding flows for the same user intent.
- **Compact text-only floating editor without source preview**: Rejected because comparing recognized text against the captured image makes spotting missed lines or misread characters much faster.
- **Auto-copy on completion alongside the editor**: Rejected to avoid silently clobbering the user's existing clipboard before they review or edit the extracted text.

## Consequences

- Future upstream syncs touching `App/Sources/OCR/` or `CaptureGuide` must preserve the unified editable **OCR Window** flow rather than restoring silent Instant OCR auto-copy or read-only text-block cards.
- `Keep Line Breaks` and `Detect Links` in Settings now apply uniformly to all OCR entry points instead of being split between Instant and Visual modes.
