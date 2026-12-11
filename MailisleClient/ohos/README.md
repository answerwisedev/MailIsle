# 信屿 HarmonyOS

在仓库根目录运行 `./scripts/build-harmony.sh --no-codesign`，然后在 DevEco Studio 打开 `MailisleClient/ohos`。首次构建会准备 ARM64 Flutter 工具链、插件和本地工程配置，并生成未签名 HAP。

保持真机通过 USB 连接，在 DevEco Studio 的「文件 → 项目结构 → 签名配置」为 `hm.answer.mailisle` 自动生成调试签名。再次运行 `./scripts/build-harmony.sh`，签名包生成在 `MailisleClient/ohos/entry/build/default/outputs/default/entry-default-signed.hap`，可用 DevEco SDK 的 `hdc install -r` 安装。

鸿蒙专用的 Flutter 依赖和工具链缓存在 `MailisleClient/ohos/.dart_tool`。调试签名配置保存在同一工程目录下 Git 忽略的 `build-profile.json5`。
