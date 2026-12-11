# winwright

English | [简体中文](README.zh.md)

Containerized Windows runtime for automated workloads, supporting both ephemeral and persistent environments—such as batch-deployed Windows CI runners, software testing, and build/compile pipelines.

## Container Image

Published to GitHub Container Registry (`linux/amd64`):

```text
ghcr.io/weaknonsense/winwright
```

See [Release & Base Image Sync](docs/en/release.md) for image tag conventions, release steps, and automated base image updates.

## Repository Layout

- `Dockerfile`: Container image definition.
- `cliff.toml`: Changelog generation configuration (`git-cliff`).
- `scripts/entrypoint.sh`: Container entrypoint wrapper.
- `.github/workflows/build.yml`: Lint, SemVer tag validation, GHCR image build/publish, and automated GitHub Releases.
- `.github/workflows/upstream-sync.yml`: Automated and manual base image version tracking.
- `docs/`: Documentation (`docs/en/`, `docs/zh/`).

## Local Build & Checks

```bash
shellcheck scripts/*.sh
docker build -t winwright:dev .
```

To test with a specific base image version without editing `Dockerfile`:

```bash
docker build --build-arg UPSTREAM_VERSION=6.06 -t winwright:dev .
```

## Documentation

- [Release & Base Image Sync](docs/en/release.md)

## License

[MIT](LICENSE)
