# 验证

在仓库根目录运行 `./scripts/check.sh`，需要 Java 17+、Node 22+ 和 `MailisleClient/.fvmrc` 锁定的 Flutter 版本。

- 服务端使用本机的隔离邮箱服务与 HTTP 替身，验证邮件协议、附件、同步、授权和缓存。
- Flutter 使用隔离数据验证登录、对话、未读与历史分页、草稿和附件。
- CNB 在同一提交上运行测试并构建 Web 和后端镜像。
- 自托管后可以检查 Web 的 `/healthz`、后端的 `/api/v1/health`，再用测试邮箱确认收发。真机签名和邮箱服务商授权需要部署者独立配置。
