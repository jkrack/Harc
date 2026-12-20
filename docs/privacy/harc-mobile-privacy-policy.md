# Harc Mobile Privacy Policy

Last updated December 19, 2026

Harc saves recordings on your iPhone first. You can record without an account,
a Mac or an internet connection. If you pair a Mac, Harc syncs only with the
Mac you approve (your **Host**). The optional Harc Remote service can help
your devices connect. It keeps some connection details, but it cannot read
your recordings or other Library content.

## What stays on your devices

- Harc uses the microphone when you start a recording. Recording can continue
  when you lock your screen or switch apps. Optional transcript previews use
  Apple speech models on your iPhone. Harc does not send audio to a cloud
  transcription service, even when you download a model.
- The camera scans a short-lived pairing code. Local Network access helps
  Harc find and connect to your Mac. You can change these permissions in
  iPhone Settings.
- Your devices can store audio, transcripts, summaries, speaker information,
  tags, notes and sync status. Your Mac can process recordings and share
  Library items with paired devices you authorize. Harc’s developer has no
  access to your Library through this process.

Harc uses iOS Data Protection and excludes recording, transfer and cache
files from device backups. It keeps the original
audio on your iPhone while your Mac is offline and checks a signed receipt
from your Mac before allowing you to remove that copy. After verification,
use **Remove** in the iPhone Library to remove local playback audio. Notes
and the Mac copy remain. Manage the Mac copy in Harc on your Mac. Deleting
the iPhone app can erase recordings that have not transferred.

## What Harc Remote can see

Harc Remote is off by default on the Mac. When enabled, the Mac connects
to Cloudflare and can register a route even if you pair over local Wi-Fi.
Your iPhone tries a direct connection first. If that fails and it has a
route, it can automatically try Cloudflare’s relay for pairing or sync.

Your Library content is encrypted end to end between your devices. Neither
Cloudflare nor Harc’s developer gets the keys to read it. The relay forwards
encrypted data without saving recordings.

Cloudflare processes IP addresses, connection times and the amount of data
sent. Harc’s relay software uses route IDs to limit connection attempts and
does not put IP addresses in its route or session records. Cloudflare may
keep separate network and security records under its
[privacy policy](https://www.cloudflare.com/privacypolicy/).

To connect the right devices, check access and prevent abuse, Harc stores
these details on Cloudflare. Harc’s developer can access these records.

- **Routes.** The Mac has a random ID for remote connections. Pairing uses
  a one-time invitation. With Harc Remote on, the Mac creates a new random
  route ID for each pairing you approve. The relay can link repeat requests
  to the same approval and group routes under the same Mac.
- **Access checks.** The relay receives access codes and stores one-way
  checks of them (hashes). It records each route’s type, expiry, use status,
  remaining connection allowance and when it was last updated. A
  separate Host credential hash lets the Mac reconnect.
- **Sessions.** The relay keeps session IDs, the Mac’s route ID, access code
  hashes for both sides, which side has connected, and start and expiry
  times. It checks when data last moved to close idle connections.

Harc does not use this information for advertising or tracking across apps
or websites.

## How long connection details last

A pairing invitation works once for up to two minutes. An approved device
route can start new sessions for **366 days** from approval unless revoked
earlier. Records can remain after access expires. When that Mac authorizes
another route, the relay clears expired routes for that Mac. There is no
fixed deletion date for an expired route or the separate Host credential hash.

Each session has a 24-hour time limit and a two-minute idle timeout. The
relay tries to clear session data on disconnect or timeout. If that fails,
the relay may keep an expired entry on its list of active sessions until a
later session request for that Mac. Cloudflare also supports
[restoring database history for the past 30 days](https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/).
Removed records may still be recoverable during that window.

## How to stop remote access

On your Mac, open **Harc → Settings → Devices & Sync**.

- **Revoke one iPhone.** In **Manage Devices…**, choose **Revoke…** for
  the iPhone and confirm **Revoke Device**. This ends its permission to use
  your Mac, including over the local network. The Mac then tries to remove
  the relay route. Do this while Harc Remote is connected. If removal fails,
  use **Retry Remote Revocation** after reconnecting. The Mac needs the
  saved route to remove it. Removing a route blocks new sessions through
  it and does not itself close an existing tunnel or erase other records.
- **Turn off Harc Remote for this Mac.** Under **Harc Remote**, turn off
  **Reach my Host from other networks** and restart Harc. This leaves local
  pairing in place. A paired phone with a saved route may still contact
  Cloudflare when it cannot reach the Mac directly.

On iPhone, open **Setup & Sync → Advanced** and tap **Forget** next to
your Mac’s name. This removes the pairing on this phone only. The Mac
continues to trust the iPhone until you revoke its access there.
None of these controls deletes recordings or guarantees deletion of all
connection records.

## Sharing and support

**Export** lets you send a recording outside Harc using the iOS share sheet.
Harc warns you before sharing. If you export or paste copied text into
another app, that destination’s privacy practices apply.

For privacy questions or requests about your data, email
[support@cloudarchitech.com](mailto:support@cloudarchitech.com).
Please leave out recordings, transcripts, pairing codes and access credentials.
