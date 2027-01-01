# Contributing to Porthole

Thanks for your interest. The project is at a very early stage, so the most useful contributions right now are issues: bug reports, Frigate version quirks, and feature discussion.

## Ground rules

- Open an issue before starting any non-trivial PR, so we can agree on the approach first.
- `main` is protected; all changes land via pull request.
- Keep PRs focused: one change per PR.
- Run `make test` before pushing. For anything that touches video or the timeline, also run `make mock` in one terminal and `make selfcheck` in another.

## Commit style

Conventional Commits (`feat:`, `fix:`, `chore:`, `docs:`, ...). Subject line 50 characters or fewer.

## Releases

Releases are cut with `make release V=X.Y.Z` (tags `vX.Y.Z` on `main`). The tag triggers a workflow that builds, signs and notarises the Mac app and attaches it to a GitHub release as a disk image. The secrets it needs are listed in `.github/workflows/release.yml`.

## Licence

By contributing you agree that your contributions are licensed under MPL-2.0.
