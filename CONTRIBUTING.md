# Contributing

Please read our [Code of Conduct](CODE_OF_CONDUCT.md) before participating.

## Setup

Use an Apple silicon Mac running macOS 26 or later, with Xcode 26 or later selected.

```bash
brew install xcodegen gitleaks pre-commit
xcodegen generate
pre-commit install
```

XcodeGen generates `KsDrop.xcodeproj` and both targets’ `Info.plist` files
from `project.yml`. Git ignores the generated files. Run `xcodegen generate`
again any time you add, move, or remove a source file,
or after pulling changes that touch `project.yml`.

`pre-commit install` activates the gitleaks hook, which scans staged changes
for hardcoded secrets before each commit.

`project.yml` supplies the public KsDrop OAuth client ID, callback, and scopes. These values are public metadata; authorization uses PKCE S256 and no client secret. To test a separate QA client, override `KSDROP_CLOUDFLARE_CLIENT_ID`, `KSDROP_CLOUDFLARE_REDIRECT_URI`, and `KSDROP_CLOUDFLARE_SCOPES` as Xcode build settings. Do not ship a private client.

The release client's public identity is `https://ksdrop.domainagelookup.com/`. It serves the product and privacy information from `publisher-page/public/` as Cloudflare Worker Static Assets, without a Worker script or R2 binding. Verify the publisher TXT record and test the public client from a different Cloudflare account before shipping.

## Pull requests

- Keep PRs focused on one change.
- Never commit real credentials, certificates, or provisioning profiles,
  even in tests or fixtures - use obviously-fake placeholder values.
- Run `xcodebuild test -project KsDrop.xcodeproj -scheme KsDrop -destination 'platform=macOS,arch=arm64' CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO` before opening a PR.
- CI uses GitHub’s hosted [Apple silicon `macos-26` runner](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md). It also checks that the app and Share extension binaries each contain only `arm64` and declare macOS 26.0 as their minimum.
- Add a line under `[Unreleased]` in [CHANGELOG.md](CHANGELOG.md) for any
  user-facing change.

## Final verification

Use a disposable R2 bucket, not an existing sharing bucket. Debug builds accept the bucket’s Cloudflare `pub-….r2.dev` development URL; Release builds still require a public custom domain. Supply the five `TEST_RUNNER_KSDROP_TEST_R2_*` variables through your shell or secret manager, then run:

```bash
TEST_RUNNER_KSDROP_REQUIRE_LIVE_R2=1 \
  xcodebuild test -project KsDrop.xcodeproj -scheme KsDrop \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:KsDropTests/UploadOnlyTests/testLiveR2SingleAndMultipartEndToEnd \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
```

The variable suffixes are `ACCOUNT`, `BUCKET`, `DOMAIN`, `ACCESS_KEY`, and `SECRET`. With the live gate enabled, missing inputs fail the test rather than skipping it. The test uploads two new objects and downloads both without credentials to check their bytes. Clean up the test objects or delete the disposable bucket when you’re done.

For the macOS walkthrough, connect that bucket in KsDrop and upload a known file via Finder’s service and the Share menu in a compatible app. Both should start or queue the upload without asking for confirmation or opening the pop-up. Test both the menu’s Paste and upload button and the ⌘U shortcut with a copied file and screenshot. Open the copied link in a signed-out browser and compare the download with its source. While a larger upload runs, submit two more files separately and remove one from the queue. Check that the menu-bar busy tint appears and no upload window opens. Cancel the active file and verify the next one starts. Interrupt the network during another upload and check for the error badge; open the menu to see the failure, restore the network, then retry it. Check that the final link is copied at the start, and that finishing, failing, cancelling, or retrying the same upload does not replace it with a different link or overwrite anything the user copied afterward. Check that a pre-existing control object in the test bucket was not changed.

For a local window check, open the gear and **View History…** from the KsDrop menu. Verify they close the pop-up and open General and History in the same resizable window. Before setup, **Connect Cloudflare…** should open the Cloudflare R2 section and start sign-in in a configured QA build. Try filename search, copying an older link, and **Load Older** with more than 50 local records; browsing must not make a network request. Check that the pop-up stays 320 × 300 pt and shows at most five recent links.

## File request page

The HTML/CSS/JavaScript in `request-page/public/` is published as static assets at `https://ksdrop-request.kazimshah39.workers.dev/`. There is no Worker script or API. Run `node --test request-page/test/*.test.mjs` and, when authorized to deploy, run `npx wrangler@4 deploy --config request-page/wrangler.jsonc` from the repository root. Keep the v1 URL fragment format backward compatible so existing links keep working until expiry.

For a live request walkthrough, keep the ordinary upload bucket untouched. Configure a disposable `ksdrop-…qa…` bucket as described in the README. Verify the app's setup, generate two requests, send a named fixture on one in a browser and on the other with the copied curl command, compare the owner's downloads byte for byte, and confirm public reads get blocked and a second upload is rejected. Check Settings defaults and one-off overrides in the isolated QA app. Do not use a personal file or the daily app for a test upload.

`FileRequestLiveTests/testLiveRequestCommandIsPrivateAndCreateOnly` exercises the emitted shell command and the private download against R2. Pass the five `TEST_RUNNER_KSDROP_REQUEST_QA_*` values (`ACCOUNT`, `BUCKET`, `DOMAIN`, `ACCESS_KEY`, `SECRET`) through your shell or secret manager and set `TEST_RUNNER_KSDROP_REQUIRE_LIVE_REQUEST=1` to make missing configuration fail the test. Remove the disposable bucket and its objects afterward.

## Local app updates

Run command-line checks without interacting with the working desktop. Use a disposable **KsDrop QA** app in headless Tart for desktop UI checks, with separate QA accounts, app and Share bundle IDs, Finder service name, Keychain entry, and test files and storage. Never use the daily app in `/Applications` or its data for QA. Remove the QA app and registrations afterward.

After QA passes, update the existing `/Applications/KsDrop.app` in place using the Developer ID-signed, notarized build. Keep the normal bundle IDs, settings, Keychain entry, and history. Quit cleanly, keep a rollback copy outside app discovery, and verify the updated app launches from `/Applications`. Restore the old app if launch fails. Back up data before any migration and leave the daily app alone if updating would interrupt active work or rollback is not safe. A local update is not a public release.

## App icon

The app icon set is generated from `docs/app-icon-artwork.png`. To update it:

```bash
swift scripts/render_brand_artwork.swift \
  Sources/KsDrop/Assets.xcassets/KsDropMark.imageset/ksdrop-mark.svg docs/app-icon-artwork.png
scripts/make_iconset.sh docs/app-icon-artwork.png
```

## Releasing (maintainers)

`scripts/release.sh` builds, signs with a Developer ID certificate, notarizes,
and packages a distributable DMG in `dist/`. One-time setup on the release
machine:

```bash
security find-identity -v -p codesigning   # confirm a "Developer ID Application" cert exists
xcrun notarytool store-credentials ksdrop-notarization \
  --key <path-to-AuthKey.p8> --key-id <key-id> --issuer <issuer-id>
```

After verifying the public OAuth client end to end, run:

```bash
TEAM_ID=YOUR_APPLE_TEAM_ID ./scripts/release.sh
```

Publish `dist/KsDrop-<version>.dmg` after the script finishes. It checks the
architecture and minimum OS of the app and extension, then signs, notarizes,
staples, and verifies the release. No update feed is generated. Users install
new versions by downloading the new DMG.

The signing certificate and notarization credentials only ever live in the
local Keychain - never commit them, and never add them as CI secrets without
re-reading the tradeoffs first.
