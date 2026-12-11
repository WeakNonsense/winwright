# winwright

[English](README.md) | 简体中文

面向自动化工作负载的容器化 Windows 运行时，同时支持一次性与持久化 Windows 环境（如可批量部署的持久化 Windows Runner、软件测试与编译构建流水线等）。

## 容器镜像

镜像发布至 GitHub Container Registry（`linux/amd64`）：

```text
ghcr.io/weaknonsense/winwright
```

镜像标签规则、发版步骤及基础镜像自动跟踪配置，请参阅 [发版与基础镜像同步](docs/zh/release.md)。

## 目录结构

- `Dockerfile`：容器镜像定义。
- `cliff.toml`：变更日志生成配置（`git-cliff`）。
- `scripts/entrypoint.sh`：容器入口包装脚本。
- `.github/workflows/build.yml`：脚本校验、SemVer 发版标签验证、GHCR 镜像构建推送及自动创建 GitHub Release。
- `.github/workflows/upstream-sync.yml`：基础镜像版本的自动检测与手动同步。
- `docs/`：项目文档（`docs/en/`、`docs/zh/`）。

## 本地构建与检查

```bash
shellcheck scripts/*.sh
docker build -t winwright:dev .
```

如需在不修改 `Dockerfile` 的情况下测试指定基础镜像版本：

```bash
docker build --build-arg UPSTREAM_VERSION=6.06 -t winwright:dev .
```

## 文档

- [发版与基础镜像同步](docs/zh/release.md)

## 许可证

[MIT](LICENSE)
