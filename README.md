# PS4 Transfer

Sends `.pkg` files from a direct URL to a PS4 running GoldHEN. Intended for homebrew and your own backups.

## Get the IPA (no Mac needed)

1. Create a GitHub repository and upload the contents of this folder, including the hidden `.github` folder, to the `main` branch.
2. Open the **Actions** tab, then **Build unsigned IPA**. Run it if it has not started.
3. Download the `PS4Transfer-unsigned-ipa` artifact and unzip it.
4. Install with AltStore, Sideloadly or TrollStore. Allow **Local Network** access on first launch.

macOS runner minutes are billed at a higher rate on private repositories.

## PS4 setup

- **FTP Copy:** enable the FTP server in GoldHEN settings (port 2121). Files land in `/data/pkg` by default; install them with GoldHEN's Package Installer.
- **Direct Install:** install and open flatz's Remote Package Installer (port 12800). Use a plain `http://` URL that supports Range requests; the PS4 may not handle HTTPS or redirects.

## Behaviour and limits

- Streaming keeps at most two chunks (4 to 16 MB) in memory and writes nothing to the phone.
- iOS suspends FTP sockets soon after the app leaves the screen. Retries resume when you return; keep the app in front for large files.
- "Download to iPhone first" uses a background URLSession, then uploads in the foreground. It needs space for the whole file.
- Unfinished uploads are named `<file>.pkg.<size>.part` and are renamed when complete. Resume uses APPE, then REST + STOR.
- FTP uses passive mode only, without TLS. Use it on a trusted network.
- The speed limit applies to the upload, which also slows the download through back-pressure. It does not apply to Direct Install.
- One direct URL per queue item. Links that need a login, cookies or a CAPTCHA will not work.

## First-run test

1. Check connection on the PS4 tab.
2. Send a small homebrew `.pkg`.
3. Stop a larger transfer halfway, start again, and confirm the log says "Resuming at".
