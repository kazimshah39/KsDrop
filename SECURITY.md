# Security policy

KsDrop stores its R2 credentials in macOS Keychain. It uses them only to sign requests to the Cloudflare R2 API. The public sharing domain never receives those credentials. KsDrop has no account, analytics, or background clipboard access.

Use a dedicated public R2 bucket and a credential scoped to that bucket. Anyone with an uploaded file's link can open it until you remove the object from R2. Use a separate domain from any site that needs to share cookies or account data. Files that browsers might run as pages are served as downloads.

## Report a vulnerability

Please [report vulnerabilities privately on GitHub](https://github.com/kazimshah39/KsDrop/security/advisories/new). If not, open an issue asking for a private contact without sharing exploit details, credentials, or private links. Use only accounts and files you control when testing. Avoid service disruption, data loss, and access to other people's data.

Security fixes apply to the latest released version of KsDrop.
