# Release & Base Image Sync

English | [简体中文](../zh/release.md)

[← Back to README](../../README.md)

## Versioning & Image Tags

`winwright` uses independent [Semantic Versioning](https://semver.org/) (`vMAJOR.MINOR.PATCH`, with optional `-prerelease` suffixes such as `v0.1.0-rc.1`).

`.github/workflows/build.yml` builds and publishes `ghcr.io/weaknonsense/winwright` (`linux/amd64`):

| Trigger | Published tags |
| --- | --- |
| Push to `main` | `main`, `sha-<short>` |
| Push tag `vX.Y.Z` (e.g. `v0.0.1`) | `X.Y.Z`, `sha-<short>`; updates `latest` when it is the highest stable release tag in the repository |
| Push prerelease tag `vX.Y.Z-<pre>` (e.g. `v0.1.0-rc.1`) | `X.Y.Z-<pre>`, `sha-<short>` (does not update `latest`) |
| Pull request | Build validation only (not pushed) |
| Manual `workflow_dispatch` | Build validation only by default (`push: false`); `push: true` is allowed only from `main` or a valid SemVer tag |

## Base Image Dependency Tracking

Each `winwright` release records its exact base image dependency across three layers:

1. **Source**: `ARG UPSTREAM_IMAGE` and `ARG UPSTREAM_VERSION` in `Dockerfile` pin the base image at the tagged commit.
2. **OCI image metadata**: Every CI-built image carries `org.opencontainers.image.version`, `org.opencontainers.image.base.name`, and `org.opencontainers.image.base.digest` (`linux/amd64`).
3. **GitHub Release**: Pushing a SemVer tag automatically creates a GitHub Release containing the published image tag/digest, the base image reference/digest, and the generated changelog.

## Base Image Sync

`.github/workflows/upstream-sync.yml` tracks updates to the base image component (`dockur/windows`):

1. **Scheduled check**: Runs daily at `02:00 UTC` against `main`. When a strictly newer release publishes a `linux/amd64` manifest, the workflow updates `Dockerfile`, runs `shellcheck` and `docker buildx build --platform linux/amd64 .`, and opens or refreshes the `chore/upstream-<version>` PR.
2. **Manual trigger**: Run `Upstream Sync` via `workflow_dispatch` and optionally specify `version` (e.g. `6.07` or `v6.07`). Providing an explicit `version` also supports pinning or rolling back to a specific tag.
3. **Manual commit protection**: If an open `chore/upstream-<version>` PR already contains manual commits or edits outside `Dockerfile`, automated sync skips force-pushing so custom changes are preserved.

## Publishing a Release

After reviewing and merging changes into `main`, tag and push the next SemVer release:

```bash
git checkout main && git pull
git tag v0.0.1
git push origin v0.0.1
```

## One-Time Repository Permissions

In GitHub repository settings (**Settings → Actions → General → Workflow permissions**), enable **Allow GitHub Actions to create and approve pull requests** so `Upstream Sync` can open pull requests using `GITHUB_TOKEN`.

If you want `pull_request` workflows to trigger automatically on pull requests opened by `Upstream Sync`, add a repository secret named `SYNC_PR_TOKEN` with `contents: write` and `pull-requests: write` permissions.
