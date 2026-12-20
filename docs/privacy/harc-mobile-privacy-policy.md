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
files from device backups. It keeps the original audio on your iPhone while
your Mac is offline and checks a signed receipt from your Mac before
allowing you to remove that copy. After verification, use **Remove** in
the iPhone Library to remove local playback audio. Notes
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

**Access.** A relay invitation expires after two minutes or as soon as it
is used, whichever comes first. Each device approval authorizes a reusable
route for **366 days** unless revoked sooner. The separate Host credential
hash has no expiry. It lets the Mac reconnect even after a device route
expires.

**Sessions.** A session has a 24-hour time limit and a two-minute idle
timeout. The relay normally releases the session’s reservation when the
connection closes. If it misses that signal, the reservation lasts up to
24 hours from the start of the session. The relay’s scheduled cleanup of
individual session data can be delayed or retried.

**Cleanup.** Records can remain after access expires. A later route
authorization for the same Mac clears expired routes. A later session
request can clear expired reservations. These route and reservation records
have no guaranteed deletion date. If the Mac never uses the relay again,
records without a cleanup schedule can remain indefinitely.

**Recovery.** Even after removal, records may still be recoverable.
Cloudflare’s [database recovery feature](https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/)
can restore up to 30 days of history. This window does not limit how long
the relay keeps a record before removing it.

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
