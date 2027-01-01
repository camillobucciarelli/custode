# Privacy Policy

**Application:** Custode Password Manager
**Data controller:** Camillo Bucciarelli
**Contact:** bucciarelli.camillo92@gmail.com
**Last updated:** 2027-01-01

## Summary

This application collects nothing. There is no account, no telemetry, no
analytics, no crash reporting, and no advertising. The developer receives no
data from your device. The only server the developer operates is a static file
host used by the optional, off-by-default update check described below; it
receives no identifiers and no vault data.

The same host serves the website, `custode.camillobucciarelli.dev`. The website,
unlike the application, has visit statistics and a security cookie, both from
Cloudflare: see "Website" below.

## Data stored on your device

| Data | Where | Purpose |
|---|---|---|
| Vault contents (entries, passwords, notes, TOTP secrets) | Encrypted `.kdbx` file in a location you choose | The core function of the application |
| Master password, only if you enable biometric unlock for a database | Platform keystore (Apple Keychain, Android Keystore, OS secure store on desktop), in an entry scoped to that database | Serving a biometric unlock of that same database. Removed immediately when you disable biometric unlock. Without biometric unlock the master password is never written to the keystore; it exists only in memory while the vault is unlocked. |
| Google OAuth tokens, only if you enable cloud sync | Platform keystore | Authenticating to your own cloud storage |
| Dropbox OAuth tokens, only if you connect Dropbox | Platform keystore | Authenticating to your own Dropbox. On mobile devices the same keystore also holds the data of a sign-in waiting for the browser, which is valid for ten minutes. |
| Preferences (theme, selected database path, update-check setting, the last version seen, and the sites for which you chose "Never for this site" in the browser) | Application preferences storage | Restoring your settings |

This data never leaves your device except through the cloud sync you explicitly
enable, described below. It is not accessible to the developer.

## Optional cloud sync

Cloud sync is off by default. You choose the provider, Google Drive or Dropbox,
for each database. A database is linked to one provider at a time, and different
databases may use different providers.

If you enable it with Google Drive:

- You authenticate directly with Google. The developer never sees your Google
  credentials.
- The application asks Google for full access to your Google Drive (the
  `https://www.googleapis.com/auth/drive` permission), which would allow it to
  see, change and delete all your files there. It uses this access only to list
  the files whose name contains `.kdbx`, shared drives included, with their name,
  size, modification date and checksum; to read and update the file you choose; and
  to create a new file when you ask for it. It never deletes a file from your
  Drive. On a phone or tablet, sign-in also gives the application your account
  details, of which it shows you only the email address. On a computer it does
  not ask for them.
- Only the **encrypted** `.kdbx` file is uploaded. Your master password is never
  uploaded, and the file cannot be decrypted without it. Google, and anyone who
  obtains the file, sees ciphertext.
- The file is stored in **your own** Google Drive, under your own account and
  your agreement with Google. The developer has no access to it.
- If you disconnect Google Drive, the application removes the sign-in from your
  device. On a phone or tablet it also asks Google to revoke its access. On a
  computer it does not. If the access is still listed in your Google Account,
  remove it there. Disconnecting does not delete any file.
- Custode's use of information received from Google APIs will adhere to the
  Google API Services User Data Policy
  (https://developers.google.com/terms/api-services-user-data-policy), including
  the Limited Use requirements. Data from Google Drive is used only to sync the
  vault you choose. It is not transferred to third parties, nor used for
  advertising, nor to train artificial intelligence models. The developer does
  not receive it.
- Google's handling of that data is governed by the Google Privacy Policy:
  https://policies.google.com/privacy

If you enable it with Dropbox:

- You sign in on Dropbox's own page, in your system browser. The application and
  the developer never see your Dropbox password. The application then talks to
  Dropbox directly, with no server of the developer in between.
- The application asks for access to its own app folder only, the one Dropbox
  creates for it inside the Apps folder of your Dropbox. It cannot see or change
  the rest of your Dropbox.
- Within that limit it requests four permissions: read your account information
  (`account_info.read`), read file details (`files.metadata.read`), read file
  contents (`files.content.read`), and write files (`files.content.write`).
- Of your account information, the application uses only the email address, to
  show you which account is connected. The address is read from Dropbox when it
  is needed, is not saved by the application, and is never sent to the
  developer.
- The application lists the `.kdbx` files in its app folder, with their name,
  size and modification date, so that you can choose one.
- Only the **encrypted** `.kdbx` file is uploaded, with its file name and a
  checksum of the encrypted file. Your master password is never uploaded, and
  the file cannot be decrypted without it. Dropbox, and anyone who obtains the
  file, sees ciphertext.
- The file is stored in **your own** Dropbox, under your own account and your
  agreement with Dropbox. The developer has no access to it.
- If you disconnect Dropbox, or switch to another Dropbox account, the
  application asks Dropbox to revoke its access and deletes the tokens from your
  device. The tokens are deleted even when Dropbox cannot be reached, for
  example offline. In that case the access may still be listed in your Dropbox
  account: remove it on the Dropbox website, under Settings, Apps. Disconnecting
  does not delete any file.
- Dropbox's handling of that data is governed by the Dropbox Privacy Policy:
  https://www.dropbox.com/privacy

Unlinking a database stops its sync, but leaves the account connected.
Disconnecting a provider signs this device out of it for every database. Each
database keeps the link to its cloud file, so its sync can resume if you sign in
again.

Disabling sync stops all uploads. Deleting the file from your Google Drive or
Dropbox removes the cloud copy; the developer cannot do this for you because the
developer has no access.

## Optional update check

The update check is not available, and is never shown, in builds installed from
Google Play or on iPhone, iPad and Mac. Updates there are delivered by the
store or, for the Mac app downloaded from the site, as described in "Updates of
the Mac app from the site". It exists only on Android outside Google Play,
Windows and Linux.

The update check is off by default, and the application makes no request for it
until you turn on "Check automatically" in Settings or tap "Check for updates"
there. A manual tap makes a single request and does not turn the automatic check
on. If you enable the automatic check:

- The application sends one HTTPS GET request per day (and one when you turn the
  setting on) to `https://custode.camillobucciarelli.dev`, for a static file
  hosted on Cloudflare R2 and operated by the developer. The file is
  `latest.json`, or `version.json` in the folder of your platform and release
  channel, for example `android/latest/version.json`.
- The request carries no identifiers and no vault data; its address tells at
  most the platform and the channel, release or beta, of your copy. As with any
  web request, the server sees your IP address and standard HTTP request
  metadata. The developer does not use these to profile you.
- The file contains only the latest version, its build number and its download
  address. The application compares it with its own version and, if a newer one
  exists, shows a link to the download page, which opens in your system browser
  only when you tap it.

Turning the setting off stops all such requests. The web build never performs
this check.

## Updates of the Mac app from the site

The Mac app downloaded from the site updates itself with Sparkle, an open source
component that is not in the Mac App Store app. It asks for your permission
before it checks for updates automatically, and until you agree it connects only
when you choose "Check for Updates…" in the application menu. It then downloads
the list of versions and, if you accept an update, the new version, both from
`https://custode.camillobucciarelli.dev`. The request carries no identifiers and
no vault data; the server sees your IP address and standard HTTP request
metadata, which include the version of the application.

## Autofill

The autofill integrations (Android autofill service, Apple credential provider,
desktop browser extension with native messaging host) run locally on your
device. Credentials are passed from the vault to the requesting application or
browser through operating system channels. Nothing is sent over the network, and
no record of autofill usage is transmitted anywhere.

If you turn on the in-page overlay of the browser extension and then agree to let
it offer to save logins (from version 1.1.2; off until you accept, and you can
turn it off again in the extension), it reads the user name and password of a login form when you submit it on an
HTTPS page, and passes them to the Custode application on the same computer, which
may offer to save or update that account. The application keeps them in memory for
at most five minutes and writes them to your database only if you choose Save or
Update. While the database is locked, nothing is passed on.

## Camera

On mobile devices the application asks for camera access only when you choose
to scan a TOTP QR code while editing an entry. The camera feeds a barcode
decoder that runs on the device (the open-source ZXing library on Android,
Apple's Vision framework on iOS, with no Google ML Kit or other third-party
analytics component) that reads the `otpauth://` code on your
device and shows the camera preview on screen. Camera frames and images are not
saved and are not sent over the network by the application. If you deny the
permission, you can type the OTP URI by hand instead. The camera is not used
for anything else.

## Network connections

The application connects only to:

- `accounts.google.com` and `oauth2.googleapis.com` — sign-in, only when you
  enable cloud sync
- `www.googleapis.com` — Google Drive upload and download, only when you enable
  cloud sync
- `api.dropboxapi.com`: Dropbox sign-in, account email, file list and file
  details, and revoking access, only when you connect Dropbox. The sign-in page
  itself, on `www.dropbox.com`, opens in your system browser.
- `content.dropboxapi.com`: Dropbox upload and download, only when you connect
  Dropbox
- `custode.camillobucciarelli.dev` — the update check, only when you enable
  "Check automatically" or tap "Check for updates"; on the Mac app from the
  site, its updates, only when you allow or ask for them
- `127.0.0.1` on a local port — detecting the desktop native messaging host for
  browser autofill. This connection never leaves your computer.

On desktop, while a cloud sign-in is open, the application also listens on a
local port of your computer, so that your browser can hand the result back to it.

Opening the browser extension page, the native host download or the download
page uses links handed to your system browser; the application itself makes no
request to those sites.

The only connection to a server operated by the developer is the optional
update check above, or the updates of the Mac app from the site. Both are off
unless you turn them on.

## Website

This section concerns only the website `custode.camillobucciarelli.dev`, not the
application. The website and the downloads are hosted on Cloudflare, which
receives the technical data of each request, such as the IP address and the
browser type, and keeps it as described in its privacy policy
(`www.cloudflare.com/privacypolicy`). The website has no advertising. Cloudflare adds two things to its pages:

- **Statistics.** The Cloudflare Web Analytics script, loaded from
  `static.cloudflareinsights.com`, counts visits and measures loading times. The
  developer sees only aggregate data, for the last six months. According to
  Cloudflare, the script uses no cookies, stores nothing in the browser, does not
  fingerprint the device, and the IP address is not kept in the statistics.
- **Security cookie.** Cloudflare checks that the visit does not come from an
  automated program and saves the result in the `cf_clearance` cookie. The cookie
  lasts at most one year and is valid for all websites under
  `camillobucciarelli.dev`. You can delete it at any time in your browser
  settings.

If you change the language of the website, the choice is saved only in your
browser. The legal basis is the legitimate interest in offering the website and
the downloads, protecting them, and knowing how much they are used.

## Third parties

The application has no analytics providers, advertising networks, or data
processors, and no data from it is sold, shared, or disclosed, because none is
collected. The only third parties involved are Google and Dropbox, each only for
the cloud sync you choose to enable under your own account, and Cloudflare, which
hosts the files of the optional update check and of the Mac updates, the website
and the downloads.

## Your rights

Because the application sends no personal data to the developer, there is
no application data to access, correct, export, or erase on the developer's side. All your
data is under your direct control:

- **Export:** your vault is a standard `.kdbx` file, readable by KeePass and
  compatible clients.
- **Erase:** delete the `.kdbx` file and uninstall the application. Uninstalling
  removes the keystore entries. Delete any cloud copy from your own
  Drive or Dropbox.

Under the GDPR the developer is the data controller for the website only, as
described under "Website"; the application involves no processing by the
developer. For the website you can ask for access, rectification, erasure and
restriction, and object to the processing, by writing to the contact address
above. You can also lodge a complaint with your data protection authority.

## Children

The application is not directed at children under 13 and collects no data from
any user regardless of age.

## Changes

Changes to this policy are published in this file in the public repository, with
the "Last updated" date revised. The Git history is the authoritative record of
every revision.
