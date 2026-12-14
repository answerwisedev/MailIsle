# 移动后台推送

信屿支持 **4 种后台推送方式**，均内置于 `MailisleServer`，无需部署额外中继服务：

1. **iOS 原生推送（直连 Apple APNs HTTP/2）**
2. **Android 原生推送（直连 Firebase Cloud Messaging HTTP v1）**
3. **鸿蒙原生推送（直连华为 HarmonyOS Push Kit REST v3）**
4. **通用即时推送（Bark / ntfy / 飞书·企微·自定义 HTTPS Webhook）** —— 零厂商证书门槛，登录客户端在「设置 → 后台推送与通知」中添加即可立即生效，内置私网/回环 SSRF 拦截，并支持一键测试推送。

通知栏默认显示**发件人与邮件主题**，可在客户端「设置 → 后台推送与通知」中随时切换为隐私模式（仅提示“信屿 MailIsle：收到一封新邮件”）。

---

## 一、iOS 直连 APNs 配置

### 1. Apple Developer 后台准备
1. 登录 [Apple Developer](https://developer.apple.com/account/) → **Certificates, Identifiers & Profiles** → **Identifiers**，确保 App ID（如 `ac.answer.mailisle`）勾选 **Push Notifications**。
2. 在 **Keys** 中点击 **+**，勾选 **Apple Push Notifications service (APNs)**，下载 `.p8` 私钥文件，记录 **Key ID** 与右上角 **Team ID**。

### 2. 服务端配置（环境变量或 `application-local.properties`）

```properties
mailisle.push.enabled=true
mailisle.push.apns.key-id=<10位 Key ID>
mailisle.push.apns.team-id=<10位 Team ID>
mailisle.push.apns.bundle-id=ac.answer.mailisle
mailisle.push.apns.private-key=<.p8 私钥全文，环境变量中可用 \n 转义换行>
# Debug/开发签名连接 sandbox 设为 true；TestFlight / App Store 正式包设为 false
mailisle.push.apns.sandbox=false
```

### 3. 客户端构建开启 APNs
在仓库外的 `MailisleClient/ios/Flutter/MobilePush.local.xcconfig` 中写入（不会进入 Git）：

```xcconfig
MAILISLE_MOBILE_PUSH = YES
MAILISLE_APNS_ENVIRONMENT = production
CODE_SIGN_ENTITLEMENTS = Runner/MobilePush.entitlements
```

构建时附带 `--dart-define=MAILISLE_MOBILE_PUSH=true`（开发真机调试时把 `MAILISLE_APNS_ENVIRONMENT` 改为 `development` 并设服务端 `mailisle.push.apns.sandbox=true`）。

---

## 二、Android 直连 FCM（HTTP v1）配置

### 1. Firebase 控制台准备
1. 在 [Firebase Console](https://console.firebase.google.com/) 打开或创建项目，注册 Android 应用（包名 `ac.answer.mailisle`），下载 **`google-services.json`**。
2. 将 `google-services.json` 放到 `MailisleClient/android/app/google-services.json`（已列入 `.gitignore`，不会进入 Git；也可通过 `-PmailisleFirebaseConfig=/path/to/google-services.json` 指定）。构建 release 包时会自动启用 `firebase-messaging` 并注册 `mailisle_new_mail` 通知渠道。
3. 在 **项目设置 → 服务账号 → Firebase Admin SDK** 点击「生成新的私钥」，下载服务账号 JSON。

### 2. 服务端配置（推荐单变量整份注入）

```properties
mailisle.push.enabled=true
# 支持直接填 JSON 原文，或填 Base64 编码后的单行字符串（适合 Coolify / Docker 环境变量）
mailisle.push.fcm.service-account-json=<服务账号 JSON 或其 Base64>
# 也可拆分为三个独立配置项：
# mailisle.push.fcm.project-id=<Firebase Project ID>
# mailisle.push.fcm.client-email=<firebase-adminsdk-...@...iam.gserviceaccount.com>
# mailisle.push.fcm.private-key=<PKCS#8 RSA 私钥，环境变量中可用 \n 转义换行>
```

---

## 三、鸿蒙直连 HarmonyOS Push Kit 配置

### 1. 华为 AppGallery Connect（AGC）准备
1. 登录 [AppGallery Connect](https://developer.huawei.com/consumer/cn/service/josp/agc/index.html)，创建/打开应用（包名 `hm.answer.mailisle`），在 **增长 → 推送服务** 中开通 **Push Kit**。
2. 在 **项目设置 → 常规** 记录 **项目 ID（Project ID）** 与 **Client ID**。
3. 在 **用户与访问 → 密钥管理 → API 密钥（项目级）** 生成**服务账号密钥 JSON**（包含 `sub_account`、`key_id`、`private_key`）；或使用应用的 `client_id` + `client_secret`。
4. 在本地 `MailisleClient/ohos/entry/src/main/module.json5` 的 `module` 下加入 `metadata`（切勿把生产签名文件提交到 Git）：

```json5
"metadata": [
  {
    "name": "client_id",
    "value": "<AGC 应用的 client_id>"
  }
]
```

并使用已在 AGC 登记 SHA256 指纹的鸿蒙调试/发布签名构建（附带 `--dart-define=MAILISLE_MOBILE_PUSH=true`）。

### 2. 服务端配置（推荐服务账号 JWT 方式）

```properties
mailisle.push.enabled=true
mailisle.push.ohos.project-id=<AGC Project ID>
mailisle.push.ohos.sub-account=<服务账号 JSON 中的 sub_account>
mailisle.push.ohos.key-id=<服务账号 JSON 中的 key_id>
mailisle.push.ohos.private-key=<服务账号 JSON 中的 private_key，可用 \n 转义换行>
# 或改用 OAuth2 模式：
# mailisle.push.ohos.client-id=<Client ID>
# mailisle.push.ohos.client-secret=<Client Secret>
```

---

## 三、通用推送（Bark / ntfy / Webhook）

无需配置任何服务端环境变量，直接打开客户端 **「设置 → 后台推送与通知」** 添加：
- **Bark（iOS）**：填写 `https://api.day.app/<你的Key>` 或自建 Bark HTTPS 地址；
- **ntfy（iOS / Android / 鸿蒙 / 桌面）**：填写 `https://ntfy.sh/<你的专属主题>` 或自建 ntfy HTTPS 地址；
- **Webhook**：支持飞书/企业微信群机器人及任意自定义 HTTPS 接收端。

---

## 四、外部中继模式（可选，兼容 Android FCM / 多租户官方中继）

如需继续使用独立 HTTPS 中继服务（例如 Android FCM），配置：

```properties
mailisle.push.enabled=true
mailisle.push.url=https://push.example.com/push
mailisle.push.key=<中继的服务端访问密钥>
mailisle.push.platforms=android,ios,ohos
mailisle.push.poll-ms=60000
```

MailisleServer 向中继发送仅含路由信息的 JSON POST（`id` / `installationId` / `platform` / `token` / `expiresAt`），中继按 `id` 去重并返回 2xx。
