# Contributing

Please read our [Code of Conduct](CODE_OF_CONDUCT.md) before participating.

## Setup

Use an Apple silicon Mac running macOS 26 or later, with Xcode 26 or later selected and XcodeGen 2.45.1 or later.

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

The release client's public identity is `https://ksdrop.domainagelookup.com/`. It serves the product and privacy information from `publisher-page/public/` as Cloudflare Worker Static Assets, without a Worker script or R2 binding. Verify the publisher TXT record and test the public client from a different Cloudflare account before shipping. Enable `CloudflareOAuthOfflineAccess` in `project.yml` only after the public OAuth client accepts the `refresh_token` grant. In an isolated QA build, sign in once, reopen the app, and check retention without the browser to verify Keychain renewal. Forget the sign-in afterward; bucket keys must stay intact.

## Pull requests

- Keep PRs focused on one change.
- Never commit real credentials, certificates, or provisioning profiles,
  even in tests or fixtures - use obviously-fake placeholder values.
- Run `xcodebuild test -project KsDrop.xcodeproj -scheme KsDrop -destination 'platform=macOS,arch=arm64' CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO` before opening a PR.
- CI uses GitHub’s hosted [Apple silicon `macos-26` runner](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md). It also checks that the app and Share extension binaries each contain only `arm64` and declare macOS 26.0 as their minimum.
- Add a line under `[Unreleased]` in [CHANGELOG.md](CHANGELOG.md) for any
  user-facing change.

## Final verification

`CloudflareSetupTests/testLiveManagedPublicBucket` verifies bucket creation, the ownership record, and reuse against a disposable bucket. Set `TEST_RUNNER_KSDROP_PUBLIC_BUCKET_LIVE=1` and supply `TEST_RUNNER_KSDROP_PUBLIC_BUCKET_ACCOUNT`, `TEST_RUNNER_KSDROP_PUBLIC_BUCKET_TOKEN` (short-lived management token), and `TEST_RUNNER_KSDROP_PUBLIC_BUCKET_FIXTURE` (an unused `ksdrop-public-qa-*` name). Never run this test with a real sharing bucket. Delete the fixture afterward.

Use a disposable R2 bucket, not an existing sharing bucket. Both Debug and Release accept the bucket’s enabled `pub-….r2.dev` development URL for ordinary uploads. File Requests use a separate private bucket and support either public address. Supply the five `TEST_RUNNER_KSDROP_TEST_R2_*` variables through your shell or secret manager, then run:

```bash
TEST_RUNNER_KSDROP_REQUIRE_LIVE_R2=1 \
  xcodebuild test -project KsDrop.xcodeproj -scheme KsDrop \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:KsDropTests/UploadOnlyTests/testLiveR2SingleAndMultipartEndToEnd \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO
```

The variable suffixes are `ACCOUNT`, `BUCKET`, `DOMAIN`, `ACCESS_KEY`, and `SECRET`. With the live gate enabled, missing inputs fail the test rather than skipping it. The test uploads two new objects and downloads both without credentials to check their bytes. Clean up the test objects or delete the disposable bucket when you’re done.

For the macOS walkthrough, connect that bucket in KsDrop and upload a known file via Finder’s service and the Share menu in a compatible app. Both should start or queue the upload without asking for confirmation or opening the pop-up. Test both the menu’s Paste and upload button and the ⌘U shortcut with a copied file and screenshot. Open the copied link in a signed-out browser and compare the download with its source. While a larger upload runs, submit two more files separately and remove one from the queue. Check that the menu-bar busy tint appears and no upload window opens. Cancel the active file and verify the next one starts. Interrupt the network during another upload and check for the error badge; open the menu to see the failure, restore the network, then retry it. Check that the final link is copied at the start, and that finishing, failing, cancelling, or retrying the same upload does not replace it with a different link or overwrite anything the user copied afterward. Check that a pre-existing control object in the test bucket was not changed.

For a local window check, click the gear to close the pop-up and open General, then choose History in the same resizable window. The tray-and-arrow icon opens File Requests before setup and copies a new request link after setup. Before setup, **Connect Cloudflare…** should open the Cloudflare R2 section and start sign-in in a configured QA build. Try filename search, copying an older link, and **Load Older** with more than 50 local records; browsing must not make a network request. Check that the pop-up stays 320 × 300 pt and shows at most five recent links.

## File request page

`request-page/public/` is bundled with the Mac app. Setup publishes and verifies one extensionless `r` object as HTML plus an immutable, versioned agent helper. Both are written only if missing. Deletion rules covering the helper disable only agent copy; rules that endanger links still block setup. Creation signs each slot locally and makes one create-only write of a small AES-GCM record under `_ksdrop-requests-v3/`. The 22-character fragment is a 128-bit secret. Swift and JavaScript use HKDF-SHA256 to derive separate lookup and encryption keys; only the lookup ID goes to R2. The original signing deadline is inside the record. There’s no separate sender deployment. Run `node scripts/build-agent-runner.mjs --check` and `KSDROP_TEST_REQUIRE_PYTHON=1 node --test request-page/test/*.test.mjs` to check both senders. If your Python with `cryptography` is not on PATH, set `KSDROP_TEST_PYTHON` to its executable. When changing an already published helper, use a new versioned key rather than changing the bytes at that key.

For a live request walkthrough, keep the ordinary upload bucket untouched. Connect a disposable public bucket, then let File Requests create a private intake bucket. Check that public access and existing public links stay unchanged. Generate one single-slot and one multi-slot request. Fill a slot in the browser, then use **Copy Agent Command** to send multiple named fixtures from one command. Leave a slot to fill by reopening the browser link. Compare the owner’s downloads byte for byte, confirm unsigned reads fail and occupied slots can’t be overwritten, and verify that checking or downloading doesn’t reopen slots. Clean up both disposable buckets and their test keys. Check Settings defaults and one-off overrides in the isolated QA app. Do not use a personal file or the daily app for a test upload.

`FileRequestLiveTests/testLiveAgentCommandIsPrivateAndCreateOnly` exercises the emitted command and private download against R2. Pass `TEST_RUNNER_KSDROP_REQUEST_QA_*` values `ACCOUNT`, `BUCKET`, `ACCESS_KEY`, and `SECRET` for private intake; `PUBLIC_BUCKET`, `DOMAIN` (the `r2.dev` address), `PUBLIC_ACCESS_KEY`, and `PUBLIC_SECRET` for the public bucket. Use distinct disposable QA buckets and set `TEST_RUNNER_KSDROP_REQUIRE_LIVE_REQUEST=1` to fail if any configuration is missing. Delete the fixtures and revoke their keys afterward.

## Retention QA

Never test lifecycle changes on real uploads. `R2RetentionTests` checks preservation of other rules, bucket identity, policy changes, and readback. For `testLiveRulesOnDisposableBuckets`, provide `TEST_RUNNER_KSDROP_RETENTION_LIVE=1` and the `TEST_RUNNER_KSDROP_RETENTION_` variables `ACCOUNT`, `TOKEN`, `PUBLIC_BUCKET`, `ORIGIN`, `PRIVATE_BUCKET`, and `INTAKE_ID`. Use a short-lived management token, two disposable `ksdrop-retention-qa-*` buckets, and the public bucket’s enabled address. The test adds, changes, and removes the app’s rule on each bucket and checks that the original policy is restored. Delete both disposable buckets after the test.

## Local app updates

Run command-line checks without interacting with the working desktop. Use a disposable **KsDrop QA** app in headless Tart for desktop UI checks, with separate QA accounts, app and Share bundle IDs, Finder service name, Keychain entry, and test files and storage. Never use the daily app in `/Applications` or its data for QA. Remove the QA app and registrations afterward.

After QA passes, update the existing `/Applications/KsDrop.app` in the same task without asking for a separate request. Use the Developer ID-signed, notarized build. Keep the normal bundle IDs, settings, Keychain entries, and history. If KsDrop is running, stage and install automatically after the user quits; never quit or reopen it for them. Keep a verified rollback archive outside app discovery and check the installed signature, Gatekeeper, and Share extension before telling the user to reopen. Back up data before any migration. A local update is not a public release.

## App icon

Edit `Sources/KsDrop/KsDrop.icon` in Icon Composer. Keep the package name in sync
with `ASSETCATALOG_COMPILER_APPICON_NAME` in `project.yml`. Xcode compiles the
icon at build time. When the artwork changes, export the default macOS appearance
as `docs/app-icon-preview.png`, then refresh the embedded copy in the README banner:

```bash
ICON=$(base64 -i docs/app-icon-preview.png | tr -d '\n')
ICON="$ICON" perl -pi -e 's{data:image/png;base64,[^"]+}{data:image/png;base64,$ENV{ICON}}' docs/readme-banner.svg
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
