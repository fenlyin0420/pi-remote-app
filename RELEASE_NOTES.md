# Remote Pi 1.12.2

## What's new

- **A sync reply after a reconnect folds into the transcript instead of
  piling a second copy on it.** When a room had no stored sync frontier, a
  re-sync carried the live messages back and the copies landed below them —
  a doubled tail, with the tool cards missing from the second copy. The
  reply's rows now pair with the live rows by content and replace the ones
  they re-deliver.
- **An in-flight turn survives a fresh-session sync.** Opening a room whose
  new session had not persisted its first reply yet used to erase the rows
  the live turn had already written — the transcript ended on a tool card
  with no answer after it. Rows written after the session the replay
  describes now stay.

## Assets

- `remote-pi-1.12.2-arm64-signed.apk` — Android arm64
- `SHA256SUMS` — checksums for the assets above
- `latest.json` — auto-update manifest