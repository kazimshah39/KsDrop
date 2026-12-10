# KsDrop changelog

## [Unreleased]

- Add browser sign-in for Cloudflare R2 and automatic bucket credential and File Requests setup in OAuth-configured builds.

- Create a one-file request link from the menu bar, or customize it in File Requests. Guests can use a web page or a curl command, and the page is hosted separately from R2.
- File Requests setup now links to the right Cloudflare settings, copies the rules, and checks privacy and browser uploads separately.
- **Share → KsDrop** and Finder’s **Upload with KsDrop** now start or queue the upload without a second confirmation. Finder shares keep the original file or folder name.

## [0.27.0]

- Upload a file, image, or folder to one Cloudflare R2 bucket on Apple silicon Macs. Start from the clipboard (`⌘U`), Finder’s service, or the Share menu. Folders upload as a single ZIP.
- Copy the direct public link when an upload starts. Uploads run in order, support cancellation and retry, and never overwrite an existing object.
- See progress and five recent links in the menu bar. Search older links and manage the R2 connection and Launch at Login in one window.
- Require macOS 26.0 or later. The release script builds a signed and notarized DMG.
