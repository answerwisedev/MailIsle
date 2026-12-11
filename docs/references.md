# 参考与复用记录

## 开源参考

| 项目 | 许可证 | 参考用途 |
| --- | --- | --- |
| https://github.com/Enough-Software/enough_mail | MPL-2.0 | Flutter 直连邮件协议方案的候选；当前有后端，因此没有引入该依赖 |
| https://github.com/Enough-Software/enough_mail_app | GPL-3.0 | 多账号、统一收件箱、别名和工作草稿流程；未复制源码 |
| https://github.com/Enough-Software/maily | GPL-3.0 | 完整移动邮箱交互参考；未复制源码 |
| https://github.com/linagora/tmail-flutter | AGPL-3.0 | 自适应布局、模块组织、JMAP 方案参考；未复制源码 |
| https://github.com/thunderbird/thunderbird-android | Apache-2.0 | 账户、统一收件箱与复杂邮箱行为参考；未复制源码 |
| https://github.com/thunderbird/thunderbird-desktop | 本次检查的实现文件为 MPL-2.0 | 账号发现、邮件快速筛选、离线下载和后台索引；只借鉴设计 |
| https://eclipse-ee4j.github.io/angus-mail/ | 依赖自身的 LICENSE/NOTICE | 当前后端的邮件协议依赖 |
| https://eclipse-ee4j.github.io/angus-mail/docs/api/org.eclipse.angus.mail/org/eclipse/angus/mail/imap/IMAPMessage.html | Angus Mail 官方 API | 字面邮件头与忽略错误 BODYSTRUCTURE part 大小的流式读取兼容处理 |
| https://main.qcloudimg.com/raw/document/product/pdf/613_46019_cn.pdf | 腾讯云官方说明 | 腾讯企业邮箱 TLS IMAP/SMTP 端点配置；预设与个人 QQ 邮箱分开 |

第三方依赖由 Gradle / pub / npm 引入，版本见 `MailisleServer/build.gradle.kts`、`MailisleClient/pubspec.yaml`、`pubspec.lock` 与 `MailisleWeb/package.json`。原文阅读已改用 flutter_widget_from_html_core 0.17.4，替换原先缺少表格支持的 flutter_html。DOM 依赖沿用锁定的 html 0.15.6，本轮未混入其版本升级。

- [flutter_widget_from_html_core 官方文档](https://pub.dev/packages/flutter_widget_from_html_core)：共享 Flutter 的表格、字体和段落渲染；项目自定义图片策略，默认不请求外部图片。嵌套表格、窄屏、CID 和数据图片均有回归检查。


## 自动配置依据

- [Google Workspace 官方 MX 说明](https://knowledge.workspace.google.com/admin/domains/set-up-mx-records-for-google-workspace)：新式 `smtp.google.com` 与传统 `aspmx.l.google.com` / `alt1`–`alt4` MX。
- [Microsoft 官方邮件路由说明](https://learn.microsoft.com/en-us/exchange/mail-flow-best-practices/manage-mailboxes-using-microsoft-365-or-office-365)：`<domainKey>.mail.protection.outlook.com`。
- 腾讯企业邮箱匹配 `mxbiz1.qq.com` 和 `mxbiz2.qq.com`，返回独立于 QQ 个人邮箱的企业邮箱 TLS 预设。
- [飞书官方 DNS](https://www.feishu.cn/hc/zh-CN/articles/875569252485) 与 [IMAP/SMTP 设置](https://www.feishu.cn/hc/zh-CN/articles/902478147400)：匹配 `mx1.feishu.cn`、`mx2.feishu.cn`、`mx3.feishu.cn`，返回固定的 `imap.feishu.cn:993`、`smtp.feishu.cn:465`。
- [Purelymail 域名配置](https://purelymail.com/docs/domainDocs) 与 [客户端设置](https://purelymail.com/docs/setup/technical)：识别 `purelymail.com` 或匹配 `mailserver.purelymail.com`，返回固定的 `imap.purelymail.com:993`、`smtp.purelymail.com:465`。

MX 匹配只是配置建议，实际客户端协议权限与凭据仍在保存时检查。未知或混合记录不猜测服务器。

## Thunderbird Desktop 源码对照

参考的官方源码快照为 [b288d50bd0a1](https://github.com/thunderbird/thunderbird-desktop/tree/b288d50bd0a15affc3676010f7e52329c1a058c5)。

| 源码 | 信屿的取舍 |
| --- | --- |
| [FetchConfig](https://github.com/thunderbird/thunderbird-desktop/blob/b288d50bd0a15affc3676010f7e52329c1a058c5/mail/components/accountcreation/modules/FetchConfig.sys.mjs) | 借鉴“发现候选、验证、保存”的步骤。信屿由服务端连接邮箱，只返回固定且允许的预设；提前结束已确认保存的表单，后台再刷新列表和邮件。 |
| [QuickFilterManager](https://github.com/thunderbird/thunderbird-desktop/blob/b288d50bd0a15affc3676010f7e52329c1a058c5/mail/modules/QuickFilterManager.sys.mjs) | 在邮件视图组合当前列表的文字、未读和收藏筛选。文字包含发件人、收件人及抄送；历史搜索继续通过单独入口访问远端。 |
| [离线下载](https://github.com/thunderbird/thunderbird-desktop/blob/b288d50bd0a15affc3676010f7e52329c1a058c5/mailnews/imap/src/nsImapOfflineDownloader.cpp) 和 [Gloda 索引调度](https://github.com/thunderbird/thunderbird-desktop/blob/b288d50bd0a15affc3676010f7e52329c1a058c5/mailnews/db/gloda/modules/GlodaIndexer.sys.mjs) | 后续先测量首批列表和打开正文的耗时，再按账户与文件夹推进增量同步。离线正文需要单独的保留和容量规则，并处理退出、移除邮箱和多设备同步；全文索引应在后台更新，避免阻塞阅读。 |
| [归档处理](https://github.com/thunderbird/thunderbird-desktop/blob/b288d50bd0a15affc3676010f7e52329c1a058c5/mail/modules/MessageArchiver.sys.mjs) | 以原邮箱及其归档目标为准，分批执行并保留失败反馈。信屿已有安全的垃圾箱定位，后续做归档和移动时，需要先验证不同协议的文件夹角色及部分成功表现。 |
