# Remote Pi 1.12.0

## What's new

- **The persistent background notice is gone.** The silent "Remote Pi —
  Running in the background" notification no longer appears. It was the
  price of a foreground service whose only job was to keep the app alive
  in the background, and Android makes every foreground service carry one
  notice it cannot hide — so the service is gone, with it the notice.
- **Turn notifications are best-effort in the background.** When the agent
  finishes a turn — or waits on a question — the banner still arrives
  while the app is alive. Once Android freezes or stops it in the
  background the banners pause; nothing is lost: the turns are waiting in
  the chat when you come back, they just did not ring.
- **Settings → Background describes the new deal.** The switch is now
  "Background notifications" and gates the banners; the Battery row
  ("Unrestricted") is the one setting that reaches aggressive OEM battery
  managers, which are what freeze the app soonest; the notification
  permission row, the test-notification button and the OS readout stay as
  they were.

## Assets

- `remote-pi-1.12.0-arm64-signed.apk` — Android arm64
- `SHA256SUMS` — checksums for the assets above
- `latest.json` — auto-update manifest
