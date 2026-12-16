# Remote Pi 1.11.1

## What's new

- **Model replies stay whole.** A history re-sync landing while a reply
  was still being finalized could render the same answer twice, or leave
  a truncated fragment of it below the full one; overlapping turns could
  drop the earlier reply's text entirely. Replies now persist exactly
  once, in the order the Pi wrote them.
- **Rooms open on the newest message.** Entering a chat anchors to the
  bottom on the first frame — the history replay no longer paints a
  passing scroll-down through older messages.
- **Selection highlights stay visible.** Inline code no longer draws its
  background over the selected text.
- **Quick actions read cleanly.** The model row shows its provider from
  the first frame, and rows that stay hidden keep their dividers.

## Assets

- `remote-pi-1.11.1-arm64-signed.apk` — Android arm64
- `SHA256SUMS` — checksums for the assets above
- `latest.json` — auto-update manifest
