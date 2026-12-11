# Remote Pi 1.10.0

## What's new

- **The transcript no longer duplicates or reorders its last messages.**
  Two sync races could write the tail of a conversation twice — the same
  bubble appearing right after the reply that re-sent it — or move a row
  below the one it produced. A replayed message now replaces the copy
  already on screen instead of stacking next to it, and messages written
  while a sync is in flight keep their place.

- **Slow shell commands no longer pop a bogus "timeout".** A `!command`
  that runs longer than the action timeout used to raise a `timeout` toast
  while the command kept running happily on the Pi. The acknowledgement now
  means "accepted": the output still arrives on the command's tool card, and
  a real failure still says why.

- **You can stop a running command from the phone.** A `bash` card that is
  still running carries a stop button: tapping it terminates the process on
  the Pi — gracefully first, forcibly if it ignores that — and the card ends
  with whatever the command had printed before it died.

## Assets

- `remote-pi-1.10.0-arm64-signed.apk` — Android arm64
- `SHA256SUMS` — checksums for the assets above
- `latest.json` — auto-update manifest