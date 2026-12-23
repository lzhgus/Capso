# Capso

A macOS screenshot, screen recording, text recognition, and translation application.

## Text Recognition

**OCR Session**:
A single end-to-end text and QR code extraction flow—whether started by selecting a screen area or triggered from an existing capture—that presents its progress and editable result in the **OCR Window**.
_Avoid_: Instant OCR, Visual OCR

**OCR Window**:
The single-instance split-pane window for an **OCR Session**, presenting the source image with passive **Recognized Region** overlays on the left for visual reference and the recognition progress, editable text area, detected link/QR shortcuts, and explicit copy action on the right.
_Avoid_: OCR Overlay, Instant OCR Toast

**Recognized Region**:
A single block of printed text or QR code payload detected within an image, together with its location on the source image.
_Avoid_: Text block, OCR item
