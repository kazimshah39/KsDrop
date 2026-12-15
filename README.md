<h1 align="center">
  <img src="docs/readme-banner.svg" alt="KsDrop" width="900">
</h1>

<p align="center">
  Upload from your Mac’s menu bar to your Cloudflare R2 bucket and copy a shareable link.
</p>

<p align="center">
  <strong><a href="https://github.com/kazimshah39/KsDrop/releases/latest">Download for macOS</a></strong><br>
  macOS 26 or later · Apple silicon only
</p>

<p align="center">
  <a href="https://github.com/kazimshah39/KsDrop/actions/workflows/ci.yml"><img src="https://github.com/kazimshah39/KsDrop/actions/workflows/ci.yml/badge.svg" alt="CI build status"></a>
</p>

<p align="center">
  <a href="#set-up-and-upload">Quick start</a> ·
  <a href="#file-requests">File Requests</a> ·
  <a href="#build-and-test">Build from source</a>
</p>

## Install

Download the signed DMG from [GitHub Releases](https://github.com/kazimshah39/KsDrop/releases/latest). Open it and drag KsDrop to Applications. You can also [build from source](#build-and-test).

## Set up and upload

1. Choose **Connect Cloudflare…** from the KsDrop menu. Sign in and approve the requested permissions (including **Account API Tokens Write**).
2. Choose **Create Public Bucket** to set up `ksdrop-public-<account-id>` with a built-in `r2.dev` address. KsDrop can reuse that bucket on another Mac if its setup record is intact and its address is still enabled. Or choose **Use Existing Bucket…** to keep an existing `r2.dev` or custom address. KsDrop verifies the address and saves a bucket-only key. It never enables public access on an existing bucket or changes retention. Cloudflare rate-limits [development addresses](https://developers.cloudflare.com/r2/buckets/public-buckets/#public-development-url); you can choose a custom address that you attach in R2.
3. Copy a file, folder, or image, then press **⌘U** or click **Paste and upload** in the KsDrop menu. You can also use Finder’s **Upload with KsDrop** service or **Share → KsDrop** in apps that offer it. Both menu actions upload directly, without another confirmation or opening the KsDrop pop-up.

A folder becomes one ZIP and one public link, such as `https://files.example.com/Client-Photos-m7Q3pT8x.zip`. KsDrop keeps the visible folder structure, including empty subfolders, and skips hidden items, aliases, and symlinks. It leaves the original folder untouched. For a clipboard or Finder upload, you can cancel from the menu while KsDrop is creating the ZIP.

Click the gear in the KsDrop menu to open **General** in the same window. To start KsDrop automatically when you sign in to your Mac, turn on **Launch at Login**. If macOS asks for approval, use **Open Login Items** to allow it.

### Upload progress and queue

While preparing a file or uploading, the menu-bar K gains a short underline and uses a teal that adapts to the menu bar’s light or dark appearance. When macOS is set to differentiate without color or increase contrast, the K stays monochrome and keeps the underline. A small dot flags a new error for 10 seconds, or until you open the menu. Click the K for exact progress, errors, and controls. KsDrop does not open the menu on its own.

Submit more files one at a time to add them to the queue. KsDrop uploads them in order and copies each final URL when its upload starts. **Wait until the file appears in Upload history before sharing its link.** Finishing or retrying an upload does not replace your clipboard again. Cancel the current upload, remove waiting files, or retry failed files from the menu. The queue is cleared when KsDrop quits.

### Public links and history

New links put a cleaned-up filename directly after your public domain. KsDrop keeps capitalization, removes common accents, and turns runs of spaces or punctuation into one hyphen. For example, `Café + Menu.PDF` becomes `Cafe-Menu-m7Q3pT8x.PDF`. The code uses eight random letters or digits. If no letters or digits remain in the name, KsDrop uses `File` before the random code. KsDrop never overwrites an existing object or silently changes a URL it already copied. Files on your Mac and older links stay unchanged.

The KsDrop window remembers its size and adds a Dock icon while it’s open. Closing it removes the Dock icon without quitting KsDrop. Clicking the menu-bar K still opens only the upload pop-up. The menu shows up to five recent uploads. Open the **Settings** gear and choose **History** in the sidebar to search filenames, copy older links, or load more entries. History is stored on your Mac and browsing it doesn’t contact R2. A history entry means R2 confirmed the upload, not that the public domain was checked again. To check a URL, right-click its entry in **History** and choose **Check Public Link**. If your custom domain uses Cloudflare caching, [avoid caching `404` responses](https://developers.cloudflare.com/cache/how-to/configure-cache-status-code/) so opening a link early doesn’t keep it broken after the upload finishes.

The filename is visible in the link. Anyone with the link can download the file; don’t upload private material to a public bucket. R2 credentials are stored in the macOS Keychain. The app does not run a local server, collect telemetry, or check for updates.

## File Requests

Click the tray-and-arrow icon beside the Settings gear in the menu-bar pop-up to copy a link using **Request Settings… → Defaults for new links** (initially one file, one hour, 25 MB per file). Before setup, the icon opens **File Requests** instead. Set **Max files** to any whole number from **1 to 20** in Request Settings, or override it for one link in the **New Request…** sheet. Guests can select multiple files or return to the same link for unused slots. For a terminal or remote agent, click the terminal icon (**Copy Agent Command**) and append one or more quoted full file paths after `ks_send` on the last line. Run it where those files exist. If using Docker, use paths inside the container. The command checks the helper from the same public bucket and picks unused slots automatically. It needs `curl`, OpenSSL, and existing Node.js 18+ or Python 3 with `cryptography`. It installs nothing and sends files directly to private R2.

Choose **Enable File Requests** in **File Requests**, then approve access in Cloudflare. KsDrop creates or reuses a private intake bucket in the same account and verifies browser uploads from your public R2 address. No new domain, Worker, or database is needed. If you change your public address or intake settings, recheck File Requests setup. Don’t enable public access on the intake bucket.

File Requests setup publishes `/r` and a reusable, versioned agent helper in your chosen public bucket. A new bucket uses Cloudflare’s built-in `r2.dev` address; an existing bucket must already have an active public address. KsDrop never sets up a custom domain. **Create & Copy Link** saves a small encrypted record to your public bucket before copying the link. All requests use the same link length: 76 characters on `r2.dev` or 50 on `files.example.com`, even for 20 files and a title. The sender’s browser fetches the record and unlocks it using the secret after `#`. Share the full link only with the intended sender. If **Copy Agent Command** is missing after an update, run **Check & Repair** in **Request Settings…**.

Keep the `/r` object outside all automatic deletion rules. Setup also stops if a rule could remove active request records under `_ksdrop-requests-v3/`. KsDrop does not change existing rules or delete records after expiry. If you want cleanup, you can set a Cloudflare R2 age rule for that exact prefix (for example, seven days); upload permissions still expire at the original deadline. Keep the agent helper outside deletion rules, too. **Check & Repair** in the **Request Settings…** sheet verifies both sender files and restores them if missing without overwriting anything. If the helper is unavailable, **Copy Link** still works. Unexpired links work again if their encrypted records still exist.

The sender doesn’t need an account. **Check for Files** checks only the slots in that request; **Download** lets you save received files individually without making them public or deleting them. Open **Expired** beside **Active requests** to check for or download files from older requests in a separate sheet. Deleting a received object before the link expires can reopen its slot. The size setting applies per file in the browser, the agent command, and before download, not at R2 on arrival.

## Cloudflare sign-in

KsDrop reuses a valid Cloudflare sign-in for setup and retention settings. If Cloudflare allows session renewal, KsDrop remembers the sign-in on this Mac in Keychain. Use **Forget Cloudflare Sign-In on This Mac** in Cloudflare R2 settings to sign in again or approve a different account. Uploads and existing links keep working.

## Automatic deletion

In **Settings → Cloudflare R2 → Retention**, each bucket shows the last checked KsDrop rule. Use **Check Rules** to refresh it from Cloudflare or **Edit…** to review the bucket and change its rule in a sheet. Save a rule to delete objects after **7, 30, or 90 days**, or choose **No KsDrop rule** to remove only the rule KsDrop added. Other rules stay in effect and may delete files sooner.

- **Public uploads:** The rule covers the entire public bucket, including existing files, files uploaded outside KsDrop, the `/r` upload page, the agent helper, and encrypted request records. Saving a public rule disables new File Requests and can break existing request links. For automatic deletion alongside File Requests, use a Cloudflare prefix rule that leaves the upload page and agent helper alone and keeps encrypted records until their requests expire.
- **Private received files:** The rule applies only to received files, not to the expiry of the request link. Existing files that qualify can be deleted too.

KsDrop doesn’t change retention at setup. R2 typically removes objects within 24 hours after they reach their expiration age. Removing a rule won’t restore deleted files. See [R2 lifecycle rules](https://developers.cloudflare.com/r2/buckets/object-lifecycles/).

## Build and test

Install Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then run on an Apple silicon Mac with macOS 26 or later:

```bash
brew install xcodegen
xcodegen generate
xcodebuild test -project KsDrop.xcodeproj -scheme KsDrop -destination 'platform=macOS,arch=arm64' CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
```

Open `KsDrop.xcodeproj` and select a signing team to run the app and its Share extension locally. See [CONTRIBUTING.md](CONTRIBUTING.md) for releases and [SECURITY.md](SECURITY.md) for vulnerability reporting.

## License

[MIT](LICENSE)
