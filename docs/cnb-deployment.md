# CNB 构建与自托管部署

`MailisleServer/`（Kotlin Spring Boot）、`MailisleWeb/`（Nuxt 3 SSR）和 `MailisleClient/`（Flutter 多端客户端）共用同一个 Git 仓库。推送到 `main` 时，CNB 流水线会运行后端测试与打包、Web 构建与 SSR 测试，并在冒烟测试通过后发布 `server-<rev>` / `server-latest` 与 `web-<rev>` / `web-latest` 镜像。

## Coolify 双服务自托管架构

推荐使用前后端分离的两个独立 Docker Image Application，由反向代理（如 Coolify 内置 Traefik + Let's Encrypt）按域名路由并提供 HTTPS：

- **`MailisleServer`**（后端 API）：
  - 镜像：`<你的镜像仓库>:server-latest`（官方公开仓库示例：`docker.cnb.cool/answer/mailisle:server-latest`）
  - 域名：`https://api.example.com`
  - 端口：`8086`，健康检查：`/api/v1/system/status`
  - 持久化挂载：`/data/mailisle/data` → `/app/data`（含 `mailisle.mv.db`、`credentials.key`、`setup-token`），`/data/mailisle/data/config` → `/app/config`（含私有 `application-local.properties`）。
  - 使用本地嵌入式 H2 数据库时，建议在 Coolify 的 **Advanced** 中开启 **Consistent Container Name**（先停旧容器再启新容器），避免滚动更新时因 H2 文件锁冲突导致重启失败；若改用独立 MySQL 数据库则无此限制。
  - 若服务器可直接访问 Google，无需配置 `mailisle.oauth.google-token-proxy` / `mailisle.gmail-mail-proxy`。
- **`MailisleWeb`**（Nuxt 3 SSR 前端）：
  - 镜像：`<你的镜像仓库>:web-latest`（官方公开仓库示例：`docker.cnb.cool/answer/mailisle:web-latest`）
  - 域名：`https://mail.example.com,https://www.mail.example.com`
  - 端口：`3000`，健康检查：`/healthz`
  - 运行环境变量：
    - `NUXT_PUBLIC_SITE_URL=https://mail.example.com`
    - `NUXT_PUBLIC_API_BASE=https://api.example.com`
    - `NUXT_API_SERVER_BASE=https://api.example.com`

## 可选：自动触发 Coolify 部署

公开仓库的 `.cnb.yml` 只负责测试、构建和发布镜像，不包含任何私有部署地址或凭据。自托管运维者可按需通过以下方式接入自动部署：

- 在镜像仓库/制品推送事件配置 Webhook，通知 Coolify 或你的私有运维流水线拉取最新镜像；
- 或在私有运维环境中使用 [scripts/deploy-coolify.mjs](../scripts/deploy-coolify.mjs)，提供以下环境变量后调用 Coolify API 触发双应用部署：
  - `COOLIFY_URL`（如 `https://coolify.example.com`）
  - `COOLIFY_DEPLOY_TOKEN`（仅具部署权限的 Coolify API Token）
  - `MAILISLE_COOLIFY_SERVER_UUID`
  - `MAILISLE_COOLIFY_WEB_UUID`

## 数据备份与迁移

后端实例及其数据目录应一一对应。迁移或备份前先停止后端以保证 H2 数据库一致性，并同时保留 `mailisle.mv.db`、`credentials.key` 和 `application-local.properties`（文件属主为容器 UID `10001:10001`）。域名变更时需同步更新 `mailisle.cors-origins` 与 OAuth 回调地址（[OAuth 接入](oauth.md)）。

## 使用预构建镜像快速启动（Docker Compose）

```sh
cp deploy/.env.example deploy/.env
cp deploy/application-local.properties.example deploy/application-local.properties
# 按需修改 deploy/.env 中的镜像标签与站点地址，以及 deploy/application-local.properties 中的 CORS 与 OAuth 配置
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

## 本地从源码构建并运行

需要 JDK 17、Node 22 和 Docker Compose。首次执行前复制 `deploy/application-local.properties.example` 为 `deploy/application-local.properties`。

```sh
(cd MailisleServer && ./gradlew test bootJar)
docker build -f MailisleServer/Dockerfile.release -t mailisle-server:local .
docker build -f MailisleWeb/Dockerfile -t mailisle-web:local MailisleWeb

export MAILISLE_SERVER_IMAGE=mailisle-server:local
export MAILISLE_WEB_IMAGE=mailisle-web:local
docker compose -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

打开 `http://127.0.0.1:3000` 访问 Web，后端位于 `http://127.0.0.1:8086`。
