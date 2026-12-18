# Remote Pi 1.12.1

## What's new

- **A room opened from its notification leaves in one press.** When the
  app was already sitting in that room — you stepped out to the background,
  its banner arrived, you tapped it — the tap stacked a second copy of the
  room on top of the first. Back then landed in the same room again, and it
  took two presses to reach the home list. A tap now reuses the room that
  is already on screen, or replaces the chat of another session, so there
  is always exactly one room page and back behaves.
- **Update checks survive a cold start.** The first network request after
  launching often races the radio coming up, and that failure used to stay
  silent until the next time the app resumed — the 1.12.0 update card was
  missed on the home screen this way. A failed launch check now retries
  once after 30 seconds before going quiet.
- **The thinking-strength picker keeps it clean.** Selecting **Auto** no
  longer prints an explanatory line underneath the segments — the label
  says what Auto does on its own.

## Assets

- `remote-pi-1.12.1-arm64-signed.apk` — Android arm64
- `SHA256SUMS` — checksums for the assets above
- `latest.json` — auto-update manifest
