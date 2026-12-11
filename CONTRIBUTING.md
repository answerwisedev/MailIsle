# 贡献指南 · Contributing to MailIsle

欢迎为信屿（MailIsle）提交问题反馈、文档改进和代码贡献。本仓库采用 [Apache-2.0](LICENSE) 许可证，提交代码即视为同意按该许可证贡献。

## 仓库结构

```text
MailisleServer/   Kotlin + Spring Boot 后端应用网关与协议接入（IMAP/SMTP/JMAP/OAuth）
MailisleWeb/      Nuxt 3 SSR 前端（官网、SEO 与分阶段迁入的 Web 客户端）
MailisleClient/   Flutter 多平台客户端（Android / iOS / macOS / Windows / Linux / HarmonyOS）
deploy/           Docker Compose、Nginx 及配置示例
docs/             架构、API、OAuth、自托管与移动推送文档
scripts/          本地启动、构建与一键校验脚本
```

## 本地开发环境

- **Java**: JDK 17+（`MailisleServer/` 内置 Gradle Wrapper）
- **Node.js**: Node 22+（用于 `MailisleWeb/`）
- **Flutter**: 版本锁定在 [MailisleClient/.fvmrc](MailisleClient/.fvmrc)

快速验证三端环境：

```sh
./scripts/check.sh
```

也可以按模块单独运行校验：

```sh
# 后端单元测试与打包（使用隔离的本地 GreenMail，不连真实邮箱）
(cd MailisleServer && ./gradlew test bootJar)

# Flutter 客户端静态分析与测试
./scripts/flutter.sh pub get
./scripts/flutter.sh analyze
./scripts/flutter.sh test

# Nuxt 3 Web 端构建与 SSR 测试
(cd MailisleWeb && npm install --legacy-peer-deps && NUXT_TELEMETRY_DISABLED=1 npm run build && npm test)
```

## 开发与安全规范

1. **禁止提交任何凭据与本机配置**：`application-local.properties`、`.env`、`*.key`、`*.mv.db`、`google-services.json`、签名证书等均已被 `.gitignore` 忽略，请勿强制入库。
2. **绝不记录邮箱凭据**：日志、API 响应、回调页面和异常信息中严禁输出密码、授权码、OAuth Token 或加密密钥。
3. **测试必须隔离**：协议与集成测试使用本地临时 GreenMail 或本地 HTTP 替身，严禁依赖真实个人邮箱或外部账号。
4. **SMTP 发信非幂等**：网络异常或超时结果不明确时，严禁自动重试重发邮件，必须保留请求标识供查询确认。
5. **保持架构边界**：`MailisleServer` 是认证应用网关而非 MX/SMTP 邮件服务器；新增传输实现遵循 `MailGateway` 边界；客户端 OS 差异放在 `platform/` 与 `storage/` 适配器后。
6. **开源基础设施解耦**：公开仓库的 CI（`.cnb.yml`）与脚本不得硬编码私有部署面板域名、私有构建镜像或私有密钥仓路径，确保任意 Fork 均可独立构建通过。

## 提交 Pull Request

- 保持单次 PR 聚焦一个明确的问题或特性，说明改动背景与验证方式。
- 提交前确保 `./scripts/check.sh` 全部通过；若修改了配置项、API 或部署流程，请同步更新对应 `docs/` 文档与 `.example` 文件。
- 涉及安全漏洞请参考 [SECURITY.md](SECURITY.md) 私密上报。
