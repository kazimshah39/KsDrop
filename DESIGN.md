# KsDrop design rules

KsDrop is a quiet macOS menu-bar uploader. Make common actions quick, make failures easy to fix, and stay out of the user's way. Use this guide for app UI changes and keep it current when a shared pattern changes.

## Surfaces and navigation

- **Menu-bar pop-up:** Clicking the K opens only the pop-up. Keep **Paste and upload** and ⌘U as the main path. Show the active or queued work and no more than five recent links. Keep the size and the paste action stable as work starts or finishes. Never open the pop-up, a window, or a toast for an upload.
- **KsDrop window:** Use one resizable window with **History**, **File Requests**, **Cloudflare R2**, and **General** in the sidebar. Open it only by request and land on the requested section. Remember its size. Show the Dock icon only while the window is open, including when minimized.
- **File Requests:** The menu shortcut creates and copies a default link or opens File Requests if setup is needed. Keep overrides and defaults in File Requests. Let users set **Max files** to any whole number from 1 to 20, initially 1, and show **Size per file** separately. Use the saved defaults for the one-click menu shortcut. Keep **Active requests** directly below the primary **New Request…** and secondary **Request Settings…** buttons. New Request opens a native sheet prefilled with the saved defaults. **Create & Copy Link** closes it only after the link is copied; on failure, keep the sheet open with its inputs and error. Use direct icon buttons for Copy Link, Copy Agent Command, Check for Files, and Download when available. Give all actions native hover help and accessible names. Copy, check, and download a single file in one click. Choose from multiple received files in a scrollable sheet. From Expired Requests, show the chooser in the same sheet with a Back action. One command handles all slots. Start the copied block with plain-English instructions. Put the file arguments last, use no example filename, and explain missing paths before contacting the network. Show it only when the helper is verified for the selected public bucket; helper issues must not hide **Copy Link**. Distinguish “Not checked for files yet” from “No files found.” Put saved defaults, **Check & Repair**, and private storage checks in the Request Settings sheet. Show which selected public address setup and repair will publish to. If the upload page needs attention, point to Request Settings instead of offering a new request. Never show the internal object key as a label. Show progress and results in the sheet while it is open, not behind it. Copy only after R2 confirms the encrypted record. Keep the shortcut in the same place while it is busy. A failed write leaves the form values and clipboard unchanged. Show the local creation date and time on each history row and put the exact expiry in its help text. Keep only unexpired links in **Active requests**. Move all expired links to the scrollable **Expired Requests** sheet behind **Expired** in the section header, using the local clock without polling or deleting anything. Keep check and download actions available in the popover.

## Native sheets

- Use a native sheet attached to the existing workspace for a focused form, guided setup, a change that needs review, or a secondary list people need to scroll or act on. Use a menu only for a short list of actions, and a popover only for quick, lightweight interactions such as the K menu. Keep copy, read-only checks, and simple toggles inline. Do not add a sheet to the one-click menu-bar upload or File Request paths.
- Keep the title, progress, errors, and relevant scope inside the sheet. Use a clear primary action and Cancel or Done. Close on confirmed success. Don’t dismiss a sheet during a write or let an external navigation action interrupt it. Use Back for steps within a sheet, not another app sheet. The system save panel is separate.
- Cloudflare account, bucket, and active address choices stay in the **Cloudflare Setup** sheet. **Edit Retention** shows the exact bucket and deletion scope before saving. Keep bucket summaries and **Check Rules** in the Cloudflare R2 section.

## Actions and feedback

Use one status area in the fixed section header: short messages on the right of the title; longer ones wrap below without clipping. Don't reserve a blank row. Show only the latest message for each section, while that section is visible. These messages aren't a log.

| Feedback | How long it stays |
| --- | --- |
| Progress, such as “Checking upload page…” | While the action runs. Use a native spinner; replace it with the result or clear it when canceled. |
| Clipboard confirmation, such as “Request link copied.” | Four seconds. A later action replaces it immediately; its timer must not clear that newer result. |
| Check, repair, or save result, such as “Upload page is working.” | Until the next action in that section replaces it. No timer. |
| Warning or error | Until retry or another action in that section. Say what happened and what the user can do. No timer. |

Keep field help, scope, and warnings about deletion beside the controls they apply to. Ask for important decisions in context, not with routine alerts. A user cancellation isn't an error: no warning, badge, or error row. Use a short confirmation where it helps; don't repeat the action as instructions or add generic cautions.

Upload progress is separate from the window header. Keep it in the menu bar and pop-up. The K stays the same size and position, uses steady adaptive teal, and has an underline while busy. Respect macOS accessibility settings with a monochrome version. A new error can show one dot for up to 10 seconds or until the pop-up opens; the underlying error remains. Don't show the dot just because R2 isn't configured.

## Native style and accessibility

- Use native macOS controls, system type, semantic colors, and standard focus and keyboard behavior. Let one primary action stand out instead of making every button prominent.
- Pair status icons with text; don't use color alone. Announce new results to VoiceOver without moving focus or re-announcing an old result when the user switches sections.
- Make icon-only actions discoverable with an accessible label and help. Let error text wrap. Check light and dark appearance and the minimum window size when changing shared layout.

References: Apple Human Interface Guidelines for [feedback](https://developer.apple.com/design/human-interface-guidelines/feedback), [progress indicators](https://developer.apple.com/design/human-interface-guidelines/progress-indicators), and [alerts](https://developer.apple.com/design/human-interface-guidelines/alerts). See [AGENTS.md](AGENTS.md) for product and engineering rules and [CONTRIBUTING.md](CONTRIBUTING.md) for QA.
