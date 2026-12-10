# CNB 构建与自托管

`MailApp/` 和 `MailServer/` 共用一个 Git 仓库。推送到 `main` 时，CNB 会运行后端测试、Flutter 静态分析和测试，构建 Web，并为同一提交发布两个镜像。镜像地址由流水线的 CNB 仓库变量生成。

## 用镜像运行

1. 复制 `deploy/application-local.properties.example` 到同目录的 `application-local.properties`。为自己的域名和邮箱主机设置参数。
2. 将 `MAILISLE_SERVER_IMAGE` 和 `MAILISLE_WEB_IMAGE` 设为同一次成功构建的两个完整镜像地址，使用该构建的提交号标签。私有制品需要先向镜像仓库认证。
3. 使用 `docker compose -f deploy/compose.yml up -d` 启动。通过 HTTPS 反向代理把请求送到 Web 容器的 8080 端口。Web 容器将同源的 `/api/` 请求转发到后端。

Compose 默认只在容器网络里开放服务。部署平台应把反向代理接到该网络。本机调试可以使用仓库根目录的 [启动步骤](../README.md#本机启动)。

后端实例及其数据卷应一一对应。备份时保留数据库、加密密钥及私有配置，确保备份能够一致恢复。启用 OAuth 的实例应配置自己的应用和回调地址。 [OAuth 接入](oauth.md)

## 从源码构建并在本机运行

需要 JDK 17、`MailApp/.fvmrc` 中指定的 Flutter，以及 Docker Compose。以下命令在仓库根目录执行。首次执行前创建自己的 `deploy/application-local.properties`。

```sh
(cd MailServer && ./gradlew bootJar)
./scripts/flutter.sh pub get --enforce-lockfile
./scripts/flutter.sh build web --release --no-pub --no-web-resources-cdn
docker build -f MailServer/Dockerfile.release -t mailisle-server:local .
docker build -f MailApp/Dockerfile.release -t mailisle-web:local .

export MAILISLE_SERVER_IMAGE=mailisle-server:local
export MAILISLE_WEB_IMAGE=mailisle-web:local
docker compose -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

打开 `http://127.0.0.1:8080`。首次创建管理员账号时，从后端容器的 `/app/data/setup-token` 读取初始化口令，并在本机填写。生产部署使用前面的 HTTPS 反向代理方式。

## 官网与应用入口

`website/` 是独立静态官网，可直接部署至 `mailisle.com`。官方应用规划使用 `app.mailisle.com`，Web 和 API 由同一 HTTPS 域名服务。配置新域名时先验证首页、隐私说明、应用健康和 Google 回调，再开放邀请入口。已有实例切换时，应保留原数据卷、加密密钥和私有配置。
