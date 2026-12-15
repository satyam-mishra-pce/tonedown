# Contributing

Thanks for wanting to help. Bug reports, measurements and pull requests are all welcome.

## Before you open a pull request

- Sign the contributor licence agreement, [CLA.md](CLA.md). CLA Assistant asks you to on your first pull request, with one click through your GitHub account. A pull request can't be merged until it's signed.
- Run `make test`. For changes to detection or timing, run `make e2e` too and say what changed in the numbers.
- For changes to the menu, Settings or Welcome, run `make snapshots` and attach the screens that changed, light and dark.
- Keep the README's measured numbers honest. If a change moves them, update them with the command that produced them.

## Why there's a CLA

ToneDown is GPL-3.0, and it stays that way. The official download is also sold, with a licence key (README, "Licence"). Selling it, or offering ToneDown under other terms later, needs permission from everyone whose code is in it. The CLA gives that permission once. You keep the copyright to what you wrote, and you can use your contribution however you like.

## Recordings

Don't add audio or video to the repository. Clips from films, TV and podcasts are copyrighted. Describe the clip and how to get it instead, or use `make corpus` for spoken test clips.
