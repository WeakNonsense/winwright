# Release & Base Image Sync

English | [简体中文](../zh/release.md)

[← Back to README](../../README.md)

## Image Tagging Rules

`.github/workflows/build.yml` builds and publishes `ghcr.io/weaknonsense/winwright` (`linux/amd64`):

| Trigger | Published tags |
| --- | --- |
| Push to `main` | `main`, `sha-<short>` |
| Push tag `v<base>-<rev>` (e.g. `v6.06-1`) | `<base>-<rev>`, `sha-<short>`; updates `<base>` if highest revision in that series, and `latest` if highest release tag in the repo |
| Pull request | Build validation only (not pushed) |
| Manual `workflow_dispatch` | Build validation only by default (`push: false`); `push: true` is allowed only from `main` or a valid release tag |

Release Git tags must follow `v<UPSTREAM_VERSION>-<revision>` (positive integer revision without leading zeros), where `<UPSTREAM_VERSION>` matches `ARG UPSTREAM_VERSION` in `Dockerfile` (for example, `v6.06-1`).

## Base Image Sync

The current base image component is configured via `ARG UPSTREAM_IMAGE` and `ARG UPSTREAM_VERSION` in `Dockerfile` (tracking `dockur/windows` releases).

`.github/workflows/upstream-sync.yml` keeps the pinned version up to date:

1. **Scheduled check**: Runs daily at `02:00 UTC` against `main`. When a strictly newer release is published with a valid `linux/amd64` manifest, the workflow updates `Dockerfile`, runs `shellcheck` and `docker buildx build --platform linux/amd64 .`, and opens or refreshes the `chore/upstream-<version>` PR.
2. **Manual trigger**: Run `Upstream Sync` via `workflow_dispatch` and optionally set `version` (e.g. `6.07` or `v6.07`). Providing an explicit `version` also supports pinning or rolling back to a specific tag.
3. **Manual commit protection**: If an open `chore/upstream-<version>` PR already contains manual commits or edits outside `Dockerfile`, automated sync skips force-pushing so custom changes are preserved.

## Publishing a Release

After reviewing and merging changes into `main`, tag and push the release:

```bash
git checkout main && git pull
git tag v<UPSTREAM_VERSION>-1
git push origin v<UPSTREAM_VERSION>-1
```

## One-Time Repository Permissions

In GitHub repository settings (**Settings → Actions → General → Workflow permissions**), enable **Allow GitHub Actions to create and approve pull requests** so `Upstream Sync` can open pull requests using `GITHUB_TOKEN`.

If you want `pull_request` workflows to trigger automatically on pull requests opened by `Upstream Sync`, add a repository secret named `SYNC_PR_TOKEN` with `contents: write` and `pull-requests: write` permissions.
