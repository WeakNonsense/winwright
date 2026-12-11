# 发版与基础镜像同步

[English](../en/release.md) | 简体中文

[← 返回 README](../../README.zh.md)

## 版本规范与镜像标签

`winwright` 使用独立的[语义化版本](https://semver.org/)（`vMAJOR.MINOR.PATCH`，支持可选预发布后缀如 `v0.1.0-rc.1`）。

`.github/workflows/build.yml` 负责构建并推送 `ghcr.io/weaknonsense/winwright`（`linux/amd64`）：

| 触发方式 | 发布的镜像标签 |
| --- | --- |
| 推送至 `main` 分支 | `main`、`sha-<short>` |
| 推送正式标签 `vX.Y.Z`（如 `v0.0.1`） | `X.Y.Z`、`sha-<short>`；若为全仓最高正式版标签则同时更新 `latest` |
| 推送预发布标签 `vX.Y.Z-<pre>`（如 `v0.1.0-rc.1`） | `X.Y.Z-<pre>`、`sha-<short>`（不更新 `latest`） |
| Pull Request | 仅构建验证（不推送） |
| 手动 `workflow_dispatch` | 默认仅构建验证（`push: false`）；勾选 `push: true` 时仅允许在 `main` 或合法 SemVer 标签上推送 |

## 基础镜像依赖追踪

每个 `winwright` 版本在三个层面明确记录其依赖的基础镜像版本：

1. **源码层**：`Dockerfile` 中的 `ARG UPSTREAM_IMAGE` 与 `ARG UPSTREAM_VERSION` 在发版 commit 上精确锁定基础镜像版本。
2. **OCI 镜像元数据层**：每次 CI 构建自动写入 `org.opencontainers.image.version`、`org.opencontainers.image.base.name` 与 `org.opencontainers.image.base.digest`（`linux/amd64`）。
3. **GitHub Release**：推送 SemVer 标签构建成功后自动创建 GitHub Release（若已存在空白 Release 则自动补全正文），列出发布的镜像标签与 digest、依赖的基础镜像与 digest，以及由 `git-cliff` 基于 [Conventional Commits](https://www.conventionalcommits.org/) 自动归类生成的变更日志。

## 基础镜像同步

`.github/workflows/upstream-sync.yml` 负责跟进基础镜像组件（`dockur/windows`）的更新：

1. **定时检测**：每天 `02:00 UTC` 基于 `main` 运行。当检测到严格更新的发布版本且其 `linux/amd64` 镜像 manifest 已就绪时，自动更新 `Dockerfile`、执行 `shellcheck` 与 `docker buildx build --platform linux/amd64 .` 校验，并创建或刷新 `chore/upstream-<version>` PR。
2. **手动触发**：在 GitHub Actions 中手动运行 `Upstream Sync`（`workflow_dispatch`），可填写可选参数 `version`（例如 `6.07` 或 `v6.07`）。显式指定版本号时也支持固定或回退到指定版本。
3. **人工提交保护**：若已打开的 `chore/upstream-<version>` PR 分支上存在人工追加提交或 `Dockerfile` 以外的改动，自动同步会跳过强推以保留人工修改。

## 发布版本

审阅并将改动合并到 `main` 后，打下一个 SemVer 标签并推送即可触发镜像发布与 GitHub Release 创建：

```bash
git checkout main && git pull
git tag v0.0.1
git push origin v0.0.1
```

## 仓库一次性权限配置

在 GitHub 仓库的 **Settings → Actions → General → Workflow permissions** 中，勾选 **Allow GitHub Actions to create and approve pull requests**，使 `Upstream Sync` 能够使用 `GITHUB_TOKEN` 创建 PR。

若希望 `Upstream Sync` 创建的 PR 也能自动触发 `pull_request` 工作流，可新增名为 `SYNC_PR_TOKEN` 的仓库 Secret，并授予 `contents: write` 与 `pull-requests: write` 权限。
