# KsDrop changelog

## [Unreleased]

## [0.29.0] — 2026-12-15

- Make the copied agent command shorter and explain where to add file paths. Running it unchanged no longer looks for a dummy file.

- Use native sheets for expired requests, multi-file downloads, Cloudflare setup, and retention editing. Keep quick actions inline.

- Move New Request and Request Settings into native macOS sheets. The New Request sheet closes after copying the link and keeps your inputs if creation fails.

- Put File Request actions directly on each row as icons with hover labels, and move expired requests out of the active list.

- Copy one terminal command for any File Request. It verifies a helper in the selected public bucket and sends one or more files directly to unused slots in private R2. Browser links are unchanged.

- Replace the macOS app icon with the new Icon Composer design. The menu-bar K is unchanged.

## [0.28.18] — 2026-12-12

- Put Copy Link and Check for Files directly on request rows. Move routine upload-page maintenance below the list and show Check & Repair up front when the page needs attention.

- Request up to 20 files with one link. Set a saved default or override it per request; senders can return to fill unused slots.

- Show creation dates and times for file requests. Move expired links into a collapsed group without deleting history or hiding known downloadable files.

- Show progress, results, and errors beside the section title, with longer messages wrapping below it. Clipboard confirmations clear after four seconds; check results, warnings, and errors stay until the next action.

- Check and repair the shared upload page from File Requests without changing existing links or redoing private storage setup.

- Reuse Cloudflare sign-in across settings actions instead of reopening the browser each time.

- Create or reuse a predictable public R2 bucket from KsDrop, or connect an existing public bucket without changing its settings.

- Manage optional 7-, 30-, or 90-day retention for the public bucket and private received files separately. The Cloudflare R2 settings show each bucket’s last checked rule.

- Create short encrypted File Request links on your own public R2 address. Links are the same length for 1–20 files, and KsDrop copies after R2 confirms the record. Enable File Requests again after upgrading; old development links and history are not migrated.

- Simplify the menu-bar pop-up: move the File Request shortcut beside Settings and Quit, and keep History and File Requests management in the settings window.

- Use a bucket’s existing `r2.dev` URL or custom domain for public uploads. Private File Requests now sets up its own private bucket, with no custom domain or changes to public links.
- Add browser sign-in for Cloudflare R2 and automatic bucket-scoped credentials.

- Create a request link from the menu bar, or customize it in File Requests. Guests can use a web page or a curl command.
- Enable File Requests in one step. KsDrop configures a separate private intake bucket and verifies privacy and browser upload access.
- **Share → KsDrop** and Finder’s **Upload with KsDrop** now start or queue the upload without a second confirmation. Finder shares keep the original file or folder name.

## [0.27.0]

- Upload a file, image, or folder to one Cloudflare R2 bucket on Apple silicon Macs. Start from the clipboard (`⌘U`), Finder’s service, or the Share menu. Folders upload as a single ZIP.
- Copy the direct public link when an upload starts. Uploads run in order, support cancellation and retry, and never overwrite an existing object.
- See progress and five recent links in the menu bar. Search older links and manage the R2 connection and Launch at Login in one window.
- Require macOS 26.0 or later. The release script builds a signed and notarized DMG.
