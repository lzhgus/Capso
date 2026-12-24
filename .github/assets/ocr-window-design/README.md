# OCR Window design reference

These light-mode mockups document the layout for [#19](https://github.com/magenta9/Capso/issues/19). Each uses the same sample poster so the position of the source image can be compared across states. The failure and empty results are simulated. The [native screenshot](../ocr.png) shows the same poster in the editable OCR Window. An inactive window uses the macOS inactive control colors.

Start at 900 × 550 pt and support resizing down to 600 × 400 pt. Split the window into equal panes with a 1 pt divider. Fit the whole image in the left pane with 16 pt of padding. Keep it visible throughout the OCR Session.

## Ready

Draw passive blue outlines around recognized regions, with a 1 pt stroke and 3 pt corners. Place the editable transcript on a single raised sheet. Keep the count, links and Copy button outside the scrolling text. A printed URL and a QR code with the same destination share one link.

![Ready with a raised transcript editor, one link and a Copy button](ready.png)

Place the caret at the end of the transcript when it becomes ready. Update the character count as the user edits. Recognition leaves the clipboard unchanged. ⌘C copies the selection and keeps the window open. Copy or ⌘↩ copies the edited transcript and closes the window. Disable Copy when the transcript is empty.

### Editor appearance

Use a white sheet with 12 pt corners on `#EDEFF2`. Inset the sheet 15 pt from the sides and leave 16 pt below it. Use SF Pro Regular at 14 pt with 24 pt line height and 0.07 pt tracking. Inset text 18 pt horizontally, including line fragment padding, and 17 pt vertically.

At window widths of 670 pt or less, reduce the side margins to 12 pt, the bottom margin to 14 pt and the horizontal text inset to 15 pt.

Use a 0.7 pt outline in `#2C3540` at 10% opacity and three shadow layers. All offsets, blur radii and spreads are in points.

| Shadow | X | Y | Blur | Spread | Color with alpha |
| --- | ---: | ---: | ---: | ---: | --- |
| Contact | 0 | 1 | 2 | 0 | `#19223418` |
| Near | 0 | 4 | 9 | −3 | `#18293E21` |
| Diffuse | 0 | 11 | 24 | −9 | `#2130482B` |

When focused, keep the shadows. Use a 1 pt accent outline at 73% opacity, a 2 pt outer ring at 12% and an accent glow at 25% with a 6 pt downward offset, 20 pt blur and −5 pt spread. Follow the system accent and appearance in the native window.

## Recognizing

Center a 32 pt spinner and a short status label in the right pane. Wait for recognition results before drawing outlines or showing the editor.

![Recognition in progress with the poster still visible](recognizing.png)

## Empty

Show a neutral viewfinder and “No text detected” when recognition completes without any text. Omit the editor and Copy button.

![Empty result with a viewfinder and a short explanation](empty.png)

## Failed

Group an amber warning symbol, the reason and a blue Retry button with 16 pt gaps and 24 pt outer margins. Wrap long paths and let only the reason scroll. Keep the 24 pt tall Retry button visible at the minimum window size. Retry uses the same source image.

![Recoverable failure with a visible Retry button below the reason](failed.png)
