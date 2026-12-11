# 移动后台推送

公开版默认关闭后台新邮件通知。无需推送账号、私有 SDK、构建凭据或中继服务即可构建、部署和使用收发信及前台同步。

## 启用自托管推送

在实例配置文件中设置以下选项，把实际密钥保存在部署环境中。

```properties
mailisle.push.enabled=true
mailisle.push.url=https://push.example.com/push
mailisle.push.key=<中继的服务端访问密钥>
mailisle.push.platforms=android,ios
mailisle.push.poll-ms=60000
```

`platforms` 可只填已开通的平台。服务器定期同步登记过设备的账号，为首次同步到的新未读收件创建通知。现有历史邮件和手动历史搜索不会产生提醒。设备登记绑定登录会话，服务器收到退出请求或清理过期会话后会移除登记。已交给厂商的通知可能仍在排队。

### Android

在 Firebase 里登记与构建相同的 Android application ID。官方包名是 `ac.answer.mailisle`，独立发行时修改 `MailisleClient/android/app/build.gradle.kts` 内的 `mailisleApplicationId` 并登记对应应用。把该项目的 Android 客户端配置保存到仓库外，再构建。

```sh
ORG_GRADLE_PROJECT_mailisleFirebaseConfig=/absolute/path/google-services.json \
  ./scripts/flutter.sh build apk --dart-define=MAILISLE_MOBILE_PUSH=true
```

这个配置是客户端文件。FCM HTTP v1 服务账号凭据由中继保管。默认 Android 构建不解析 Firebase Messaging 依赖。

### iOS

Apple Developer 的 App ID 需启用 Push Notifications，签名和描述文件需匹配。自行发行时使用自己的 Bundle ID。生产签名的本地配置示例写在 `MailisleClient/ios/Flutter/MobilePush.local.xcconfig`，此文件不会进入 Git。

```xcconfig
MAILISLE_MOBILE_PUSH = YES
MAILISLE_APNS_ENVIRONMENT = production
CODE_SIGN_ENTITLEMENTS = Runner/MobilePush.entitlements
```

执行 `./scripts/flutter.sh build ipa --dart-define=MAILISLE_MOBILE_PUSH=true`。用开发签名时将环境改成 `development`，并使用连接 APNs sandbox 的独立中继配置。Apple 的 APNs 私钥只在中继的服务端环境使用。

两端都在已登录且实例已开启对应平台时申请系统权限。部署自编译版时用与安装包相匹配的厂商项目和签名。官方签名 App 若要连接第三方自托管实例并接收通知，需要官方为该实例提供经授权的推送中继。

## 中继接口

MailisleServer 向配置的 HTTPS URL 发送 JSON POST，请求携带 `Authorization: Bearer <mailisle.push.key>`。请求体示例如下。

```json
{
  "id": "本次通知的稳定标识",
  "installationId": "客户端安装 UUID",
  "platform": "android",
  "token": "FCM 或 APNs 设备 token",
  "expiresAt": 1796896800000
}
```

中继按 `id` 去重，忽略已过期的通知，接受请求后返回 2xx。其他响应会在通知过期前重试。中继自行提供通用通知文案，例如「你有新邮件」。请求体只携带投递所需的字段，邮件主题、地址和正文留在 MailisleServer。
