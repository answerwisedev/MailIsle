# 第三方许可与来源

本项目的原创代码采用 [Apache-2.0](../LICENSE)。以下依赖和随仓库发布的第三方文件保留各自的许可。

| 文件或组件 | 来源与许可 |
| --- | --- |
| `MailisleClient/assets/fonts/mailisle-ui-sc.otf`、`MailisleClient/web/assets/fonts/mailisle-mail-sc.woff2` | 由 [Noto Sans CJK Sans2.004](https://github.com/notofonts/noto-cjk/releases/tag/Sans2.004) 制作的子集。保留原版权及 [SIL OFL 1.1](../MailisleClient/assets/fonts/OFL.txt)。生成脚本位于 [scripts/subset-ui-font.py](../scripts/subset-ui-font.py)。 |
| `MailisleClient/web/sqlite3.wasm` | `sqflite_common_ffi_web` 工具使用的 SQLite WebAssembly 预编译文件。参见 [sqlite3.dart 发布页](https://github.com/simolus3/sqlite3.dart/releases) 与 [SQLite 公有领域声明](https://www.sqlite.org/copyright.html)。Dart 包装代码采用 [MIT](licenses/sqlite3-dart.txt)。 |
| `MailisleClient/web/sqflite_sw.js` | `sqflite_common_ffi_web` 生成的 Web Worker。该包采用 [BSD-2-Clause](licenses/sqflite-common-ffi-web.txt)。 |
| `MailisleServer/gradle/wrapper/gradle-wrapper.jar` | [Gradle Wrapper](https://docs.gradle.org/8.14.3/userguide/gradle_wrapper.html)，Gradle 使用 [Apache-2.0](https://github.com/gradle/gradle/blob/v8.14.3/LICENSE)。 |
| PDF 预览依赖 | Flutter 构建通过 [pdfrx 系列包](https://github.com/espresso3389/pdfrx) 接入 PDFium；PDFium 的原生二进制适用其 [许可证及第三方声明](https://pdfium.googlesource.com/pdfium/+/refs/heads/main/LICENSE)。 |
| 其他构建依赖 | 客户端版本见 [pubspec.lock](../MailisleClient/pubspec.lock)，后端声明见 [build.gradle.kts](../MailisleServer/build.gradle.kts)，Web 端声明见 [package.json](../MailisleWeb/package.json)。分发应用或镜像时，应保留随实际构建版本提供的第三方许可与声明。 |
