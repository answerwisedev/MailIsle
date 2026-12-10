# CNB 构建与自托管

`MailApp/` 和 `MailServer/` 共用一个 Git 仓库。推送到 `main` 时，CNB 会运行后端测试、Flutter 静态分析和测试，构建 Web，并为同一提交发布两个镜像。镜像地址由流水线的 CNB 仓库变量生成。

## 用镜像运行

1. 复制 `deploy/application-local.properties.example` 到同目录的 `application-local.properties`。为自己的域名和邮箱主机设置参数。
2. 将 `MAILISLE_SERVER_IMAGE` 和 `MAILISLE_WEB_IMAGE` 设为同一次成功构建的两个完整镜像地址，使用该构建的提交号标签。私有制品需要先向镜像仓库认证。
3. 使用 `docker compose -f deploy/compose.yml up -d` 启动。通过 HTTPS 反向代理把请求送到 Web 容器的 8080 端口。Web 容器将同源的 `/api/` 请求转发到后端。

Compose 默认只在容器网络里开放服务。部署平台应把反向代理接到该网络。本机调试可以使用仓库根目录的 [启动步骤](../README.md#本机启动)。

后端实例及其数据卷应一一对应。备份时保留数据库、加密密钥及私有配置，确保备份能够一致恢复。启用 OAuth 的实例应配置自己的应用和回调地址。 [OAuth 接入](oauth.md)
