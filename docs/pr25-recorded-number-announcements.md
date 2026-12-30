# PR25 — Recorded Persian number announcements

## Scope
Replace browser-generated Persian number speech with the 90 recorded call phrases in both practice and online games. This PR is isolated from the wallet top-up PR and must not be deployed to production before review.

## Storage assets
- Public Arianet Storage bucket: `daberna-number-audio`
- Verified objects: exactly 90 WAV files, `001.wav` through `090.wav`.
- All objects report MIME type `audio/wav` and non-zero size.
- The bucket is public and the client resolves each URL through the Supabase-compatible Storage SDK.
- `manifest.json` is not required by the runtime; numeric filename mapping is deterministic.

## Playback behavior implemented
1. The game commits and renders the called number before requesting its matching clip.
2. Number `n` maps to `String(n).padStart(3, '0') + '.wav'`.
3. Browser speech synthesis is replaced by the recorded WAV player.
4. Playback is queued. A new call never pauses or cuts off a phrase already playing.
5. Practice mode keeps the existing 7-second draw cadence and 30-second manual-marking window.
6. Online mode continues to use the server-authoritative call list; duplicate calls from polling/realtime updates are suppressed.
7. When joining a room already in progress, old calls are not replayed.
8. The Storage-only client disables auth persistence so it cannot interfere with the player's login session.

## Preview
Open `/audio-preview.html` on the Preview deployment. It provides 90 individual test buttons, plus sequential playback and stop controls.

## Validation still required
- [x] Confirm all 90 Storage objects exist, numbered 001–090, with WAV MIME type and non-zero size.
- [x] Add deterministic Storage URL mapping and queued audio playback.
- [x] Add a 90-button audio preview page.
- [x] Keep the 7-second cadence and 30-second marking behavior unchanged in code.
- [x] Deploy a Ready Preview build.
- [ ] Listen to all 90 clips and report any incorrect segmentation or numbering.
- [ ] Test on Android Chrome and desktop browsers, including playback permission behavior.
- [ ] Test a multi-player online room and confirm every player hears the same server-called number without duplicates or interruptions.

## Safety
This PR remains separate from PR24 wallet changes. No database migration is needed. No production deployment or merge is included in this work.
