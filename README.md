# KsDrop

<p align="center">
  <img src="Sources/KsDrop/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" alt="KsDrop logo: a mint K with a detached upper stroke on dark teal" width="120">
</p>

KsDrop is a macOS menu bar app that uploads a file to your Cloudflare R2 bucket and copies its public link to the clipboard. It requires **macOS 26 or later on Apple silicon**. Intel Macs are not supported.

[![CI](https://github.com/kazimshah39/KsDrop/actions/workflows/ci.yml/badge.svg)](https://github.com/kazimshah39/KsDrop/actions/workflows/ci.yml)

## Install

Download the signed DMG from [GitHub Releases](https://github.com/kazimshah39/KsDrop/releases) when one is available. Open it and drag KsDrop to Applications. Until the first signed release is published, you can [build from source](#build-and-test).

## Set up and upload

1. Have an R2 bucket with an [active public custom domain](https://developers.cloudflare.com/r2/buckets/public-buckets/#connect-a-bucket-to-a-custom-domain) in Cloudflare.
2. Open the KsDrop menu and choose **Connect Cloudflare…**. Sign in, approve the requested permissions (including **Account API Tokens Write**), and select your bucket and domain. KsDrop creates an upload key for that bucket, checks the public link, and sets up File Requests. There are no keys or rules to paste.
3. Copy a file, folder, or image, then press **⌘U** or click **Paste and upload** in the KsDrop menu. You can also use Finder’s **Upload with KsDrop** service or **Share → KsDrop** in apps that offer it. Both menu actions upload directly, without another confirmation or opening the KsDrop pop-up.

A folder becomes one ZIP and one public link, such as `https://files.example.com/Client-Photos-m7Q3pT8x.zip`. KsDrop keeps the visible folder structure, including empty subfolders, and skips hidden items, aliases, and symlinks. It leaves the original folder untouched. For a clipboard or Finder upload, you can cancel from the menu while KsDrop is creating the ZIP.

Click the gear in the KsDrop menu to open **General** in the same window. To start KsDrop automatically when you sign in to your Mac, turn on **Launch at Login**. If macOS asks for approval, use **Open Login Items** to allow it.

While preparing a file or uploading, the menu-bar K gains a short underline and uses a teal that adapts to the menu bar’s light or dark appearance. When macOS is set to differentiate without color or increase contrast, the K stays monochrome and keeps the underline. A small dot flags a new error for 10 seconds, or until you open the menu. Click the K for exact progress, errors, and controls. KsDrop does not open the menu on its own.

Submit more files one at a time to add them to the queue. KsDrop uploads them in order and copies each final URL when its upload starts. **Wait until the file appears in Upload history before sharing its link.** Finishing or retrying an upload does not replace your clipboard again. Cancel the current upload, remove waiting files, or retry failed files from the menu. The queue is cleared when KsDrop quits.

New links put a cleaned-up filename directly after your public domain. KsDrop keeps capitalization, removes common accents, and turns runs of spaces or punctuation into one hyphen. For example, `Café + Menu.PDF` becomes `Cafe-Menu-m7Q3pT8x.PDF`. The code uses eight random letters or digits. If no letters or digits remain in the name, KsDrop uses `File` before the random code. KsDrop never overwrites an existing object or silently changes a URL it already copied. Files on your Mac and older links stay unchanged.

The KsDrop window remembers its size and adds a Dock icon while it’s open. Closing it removes the Dock icon without quitting KsDrop. Clicking the menu-bar K still opens only the upload pop-up. The menu shows up to five recent uploads. Choose **View History…** to search filenames, copy older links, or load more entries. History is stored on your Mac and browsing it doesn’t contact R2. A history entry means R2 confirmed the upload, not that the public domain was checked again. To check a URL, right-click its entry in **History** and choose **Check Public Link**. If your custom domain uses Cloudflare caching, [avoid caching `404` responses](https://developers.cloudflare.com/cache/how-to/configure-cache-status-code/) so opening a link early doesn’t keep it broken after the upload finishes.

The filename is visible in the link. Anyone with the link can download the file; don’t upload private material to a public bucket. R2 credentials are stored in the macOS Keychain. The app does not run a local server, collect telemetry, or check for updates.

## File Requests

**Copy File Request Link** in the menu bar uses your saved defaults (one file, one hour, 25 MB). In **File Requests**, use **New request** to change the expiry, size limit, or optional title for one link. For an agent or script, choose **Copy Upload Command** and replace the example file path. The page and command use the same upload slot.

KsDrop blocks access to `/_ksdrop-incoming/` on the bucket’s attached public domains and adds a CORS rule for the [request page](https://ksdrop-request.kazimshah39.workers.dev/). Normal uploads stay public. If `r2.dev` is on, KsDrop asks before turning it off because existing links that use it will stop working. Do not use a bucket that a public Worker or another gateway serves independently. After changing bucket access or domains, run **Manage Cloudflare Setup** before issuing more links.

The page is not stored in your bucket. The sender uploads straight to R2 and doesn't need an account or your credentials. **Refresh Status** checks the specific upload; **Download** saves it locally without making it public. Share links only with intended senders: the upload URL stays valid until expiry, and deleting the received object early can reopen the slot. The size setting is enforced by the page and by KsDrop before download, not by R2 on arrival. R2’s existing deletion rules still apply to received files, so download anything you need before it’s removed.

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
