# 发版与基础镜像同步

[English](../en/release.md) | 简体中文

[← 返回 README](../../README.zh.md)

## 镜像标签规则

`.github/workflows/build.yml` 负责构建并推送 `ghcr.io/weaknonsense/winwright`（`linux/amd64`）：

| 触发方式 | 发布的镜像标签 |
| --- | --- |
| 推送至 `main` 分支 | `main`、`sha-<short>` |
| 推送 `v<base>-<rev>` 标签（如 `v6.06-1`） | `<base>-<rev>`、`sha-<short>`；若为该基础版本系列最高修订号则同时更新 `<base>`，若为全仓最高发版标签则同时更新 `latest` |
| Pull Request | 仅构建验证（不推送） |
| 手动 `workflow_dispatch` | 默认仅构建验证（`push: false`）；勾选 `push: true` 时仅允许在 `main` 或合法发版标签上推送 |

发版 Git 标签必须符合 `v<UPSTREAM_VERSION>-<revision>` 格式（`<revision>` 为不含前导零的正整数），其中 `<UPSTREAM_VERSION>` 须与 `Dockerfile` 中的 `ARG UPSTREAM_VERSION` 一致（例如 `v6.06-1`）。

## 基础镜像同步

当前基础镜像组件通过 `Dockerfile` 中的 `ARG UPSTREAM_IMAGE` 与 `ARG UPSTREAM_VERSION` 声明（跟踪 `dockur/windows` 发布版本）。

`.github/workflows/upstream-sync.yml` 负责自动或手动跟进该基础镜像版本：

1. **定时检测**：每天 `02:00 UTC` 基于 `main` 运行。当检测到严格更新的发布版本且其 `linux/amd64` 镜像 manifest 已就绪时，自动更新 `Dockerfile`、执行 `shellcheck` 与 `docker buildx build --platform linux/amd64 .` 校验，并创建或刷新 `chore/upstream-<version>` PR。
2. **手动触发**：在 GitHub Actions 中手动运行 `Upstream Sync`（`workflow_dispatch`），可填写可选参数 `version`（例如 `6.07` 或 `v6.07`）。显式指定版本号时也支持固定或回退到指定版本。
3. **人工提交保护**：若已打开的 `chore/upstream-<version>` PR 分支上存在人工追加提交或 `Dockerfile` 以外的改动，自动同步会跳过强推以保留人工修改。

## 发布版本

审阅并将改动合并到 `main` 后，打发版标签并推送即可触发正式发布：

```bash
git checkout main && git pull
git tag v<UPSTREAM_VERSION>-1
git push origin v<UPSTREAM_VERSION>-1
```

## 仓库一次性权限配置

在 GitHub 仓库的 **Settings → Actions → General → Workflow permissions** 中，勾选 **Allow GitHub Actions to create and approve pull requests**，使 `Upstream Sync` 能够使用 `GITHUB_TOKEN` 创建 PR。

若希望 `Upstream Sync` 创建的 PR 也能自动触发 `pull_request` 工作流，可新增名为 `SYNC_PR_TOKEN` 的仓库 Secret，并授予 `contents: write` 与 `pull-requests: write` 权限。
