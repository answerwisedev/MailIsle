import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api_client.dart';
import '../app_state.dart';
import '../mail_media.dart';
import '../models.dart';
import 'attachment_preview.dart';
import 'compose_dialog.dart';
import 'contact_history_panel.dart';
import 'theme.dart';
import 'chat_text.dart';
import 'mail_html_body.dart';

void showMailAction(BuildContext context, String text, String? token) {
  final state = context.read<AppState>();
  final version = state.sessionVersion;
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(
    behavior: SnackBarBehavior.floating,
    persist: false,
    duration: Duration(seconds: token == null ? 2 : 5),
    content: Text(text),
    action: token == null ? null : SnackBarAction(
      label: trCode(state.localeCode, '撤销', 'Undo'),
      onPressed: () async {
        if (version != state.sessionVersion) return;
        var notice = trCode(
          state.localeCode,
          '已撤销，邮件已移回原位置',
          'Undone. Message moved back',
        );
        try {
          await state.undoMove(token);
        } catch (error) {
          notice = error is ApiFailure
              ? error.message
              : trCode(
                  state.localeCode,
                  '撤销结果未知，请刷新核对',
                  'Undo status unknown. Please refresh to verify',
                );
        }
        if (messenger.mounted && version == state.sessionVersion) {
          messenger.showSnackBar(SnackBar(content: Text(notice)));
        }
      },
    ),
  ));
}

Future<bool?> confirmPermanentDelete(
  BuildContext context,
  MailSummary summary,
) => showDialog<bool>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(trLocale('永久删除这封邮件？', 'Delete this message forever?')),
    content: Text(
      trLocale(
        '「${summary.subject}」将从 ${summary.accountEmail} 的垃圾箱永久删除，无法恢复。',
        '"${summary.subject}" will be permanently deleted from Trash in ${summary.accountEmail} and cannot be recovered.',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: Text(trLocale('取消', 'Cancel')),
      ),
      FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
        onPressed: () => Navigator.pop(context, true),
        child: Text(trLocale('永久删除', 'Delete forever')),
      ),
    ],
  ),
);

class MessageReader extends StatefulWidget {
  const MessageReader({
    super.key,
    required this.future,
    this.initialDetail,
    this.allowPermanentDelete = false,
    this.onDeleted,
    this.translateTrigger,
  });
  final Future<MailDetail> future;
  final MailDetail? initialDetail;
  final bool allowPermanentDelete;
  final VoidCallback? onDeleted;
  final Listenable? translateTrigger;
  @override
  State<MessageReader> createState() => _MessageReaderState();
}

class _MessageReaderState extends State<MessageReader> {
  bool _html = true;
  bool _forceLightCanvas = false;
  bool _deleting = false;
  bool _unsubscribing = false;
  bool _rsvping = false;
  bool _loadingRaw = false;
  bool _showHistoryPane = false;
  bool _threadExpanded = false;
  bool _quickSending = false;
  bool _translating = false;
  bool _showTranslated = true;
  bool _summarizing = false;
  bool _draftingAiReply = false;
  bool _downloadingZip = false;
  String? _historyEmailOverride;
  final Set<String> _downloadingParts = <String>{};
  String? _translateError;
  String? _aiSummaryError;
  String _translateTargetLang = 'zh-CN';
  MailTranslation? _translation;
  MailAiSummary? _aiSummary;
  MailDetail? _displayedMail;
  Future<MailDetail>? _overrideFuture;
  final List<MailDetail> _historyBackStack = [];
  final _quickReply = TextEditingController();
  final _downloadLifetime = Completer<void>();

  static const _translateLanguages = <({String code, String label})>[
    (code: 'zh-CN', label: '简体中文'),
    (code: 'zh-TW', label: '繁體中文'),
    (code: 'en', label: 'English'),
    (code: 'ja', label: '日本語'),
    (code: 'ko', label: '한국어'),
    (code: 'fr', label: 'Français'),
    (code: 'de', label: 'Deutsch'),
    (code: 'es', label: 'Español'),
  ];

  @override
  void initState() {
    super.initState();
    widget.translateTrigger?.addListener(_handleExternalTranslateTrigger);
  }

  void _handleExternalTranslateTrigger() {
    final mail = _displayedMail;
    if (!mounted || mail == null || _translating) return;
    if (_translation != null) {
      setState(() => _showTranslated = !_showTranslated);
    } else {
      unawaited(_translateCurrent(mail));
    }
  }

  @override
  void didUpdateWidget(MessageReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.translateTrigger != widget.translateTrigger) {
      oldWidget.translateTrigger?.removeListener(
        _handleExternalTranslateTrigger,
      );
      widget.translateTrigger?.addListener(_handleExternalTranslateTrigger);
    }
    if (!identical(oldWidget.future, widget.future)) {
      _overrideFuture = null;
      _historyBackStack.clear();
      _historyEmailOverride = null;
      _threadExpanded = false;
      _translation = null;
      _translateError = null;
      _translating = false;
      _showTranslated = true;
      _aiSummary = null;
      _aiSummaryError = null;
      _summarizing = false;
      _quickReply.clear();
    }
  }

  @override
  void dispose() {
    widget.translateTrigger?.removeListener(_handleExternalTranslateTrigger);
    _quickReply.dispose();
    _downloadLifetime.complete();
    super.dispose();
  }

  static AppState? _maybeState(BuildContext context) {
    try {
      return Provider.of<AppState>(context, listen: false);
    } on ProviderNotFoundException {
      return null;
    }
  }

  void _openHistoryEmail(
    MailDetail current,
    ContactHistoryItem item,
    String conversationId,
  ) {
    final state = _maybeState(context);
    if (state == null) return;
    setState(() {
      _historyBackStack.add(current);
      _overrideFuture = state.openHistoryEntry(conversationId, item);
      _threadExpanded = false;
      _translation = null;
      _translateError = null;
      _translating = false;
    });
  }

  void _openThreadSummary(MailDetail current, MailSummary summary) {
    final state = _maybeState(context);
    if (state == null) return;
    setState(() {
      _historyBackStack.add(current);
      _overrideFuture = state.openMessage(summary);
      _threadExpanded = false;
      _translation = null;
      _translateError = null;
      _translating = false;
    });
  }

  void _popHistoryEmail() {
    if (_historyBackStack.isEmpty) return;
    final previous = _historyBackStack.removeLast();
    setState(() {
      _overrideFuture = _historyBackStack.isEmpty
          ? null
          : Future.value(previous);
      _displayedMail = previous;
      _threadExpanded = false;
      _translation = null;
      _translateError = null;
      _translating = false;
    });
  }

  String _pickSmartTargetLang(MailDetail mail, String uiLocale) {
    final sample = '${mail.summary.subject}\n${mailBodyDocument(mail).text}';
    final cjkCount = RegExp(r'[\u4e00-\u9fff]').allMatches(sample).length;
    final latinCount = RegExp(r'[A-Za-z]').allMatches(sample).length;
    final looksChinese = cjkCount >= 6 && cjkCount * 3 >= latinCount;
    if (looksChinese) return 'en';
    return uiLocale == 'en' ? 'en' : 'zh-CN';
  }

  Future<void> _translateCurrent(MailDetail mail, {String? targetLang}) async {
    final state = _maybeState(context);
    if (state == null || _translating) return;
    final chosen = targetLang ?? _pickSmartTargetLang(mail, state.localeCode);
    final bodyText = mailBodyDocument(mail).text.trim().isNotEmpty
        ? mailBodyDocument(mail).text.trim()
        : mail.bodyText.trim();
    setState(() {
      _translateTargetLang = chosen;
      _translating = true;
      _translateError = null;
    });
    try {
      final result = await state.translateMail(
        subject: mail.summary.subject,
        text: bodyText,
        html: mail.bodyHtml,
        targetLang: chosen,
      );
      if (!mounted) return;
      setState(() {
        _translation = result;
        _showTranslated = true;
        _translating = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _translateError = e.toString();
        _translating = false;
      });
    }
  }

  Widget _buildTranslationBar(
    BuildContext context,
    MailDetail mail,
    String localeCode,
  ) {
    final result = _translation;
    final accent = accentColor(context);
    final selectedCode =
        _translateLanguages.any((l) => l.code == _translateTargetLang)
        ? _translateTargetLang
        : _translateLanguages.first.code;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: softAccentBg(context),
        border: Border.all(color: accent.withValues(alpha: 0.22)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (_translating) ...[
            const SizedBox.square(
              dimension: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            Text(
              trCode(localeCode, '正在翻译当前邮件…', 'Translating email…'),
              style: TextStyle(fontSize: 12, color: inkColor(context)),
            ),
          ] else if (_translateError != null) ...[
            Icon(
              Icons.error_outline_rounded,
              size: 16,
              color: Theme.of(context).colorScheme.error,
            ),
            Text(
              _translateError!,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.error,
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: () => unawaited(
                _translateCurrent(mail, targetLang: _translateTargetLang),
              ),
              child: Text(trCode(localeCode, '重试', 'Retry')),
            ),
          ] else if (result != null) ...[
            Icon(Icons.translate_rounded, size: 16, color: accent),
            Text(
              _showTranslated
                  ? trCode(localeCode, '已译为', 'Translated to')
                  : trCode(localeCode, '当前为原文', 'Original'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: accent,
              ),
            ),
            DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: selectedCode,
                isDense: true,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: inkColor(context),
                ),
                items: [
                  for (final lang in _translateLanguages)
                    DropdownMenuItem<String>(
                      value: lang.code,
                      child: Text(lang.label),
                    ),
                ],
                onChanged: _translating
                    ? null
                    : (next) {
                        if (next == null || next == _translateTargetLang) {
                          return;
                        }
                        unawaited(_translateCurrent(mail, targetLang: next));
                      },
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: () =>
                  setState(() => _showTranslated = !_showTranslated),
              child: Text(
                _showTranslated
                    ? trCode(localeCode, '查看原文', 'Show original')
                    : trCode(localeCode, '查看译文', 'Show translation'),
                style: const TextStyle(fontSize: 12),
              ),
            ),
            if (result.truncated)
              Text(
                trCode(localeCode, '已译前 16,000 字', 'First 16,000 chars'),
                style: TextStyle(fontSize: 11, color: mutedColor(context)),
              ),
          ],
          IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            tooltip: trCode(localeCode, '关闭翻译并恢复原文', 'Close translation'),
            icon: const Icon(Icons.close_rounded, size: 16),
            onPressed: () => setState(() {
              _translation = null;
              _translateError = null;
              _translating = false;
              _showTranslated = true;
            }),
          ),
        ],
      ),
    );
  }

  Future<void> _summarizeCurrent(MailDetail mail) async {
    final state = _maybeState(context);
    if (state == null || _summarizing) return;
    final bodyText = mailBodyDocument(mail).text.trim().isNotEmpty
        ? mailBodyDocument(mail).text.trim()
        : mail.bodyText.trim();
    setState(() {
      _summarizing = true;
      _aiSummaryError = null;
    });
    try {
      final result = await state.summarizeMail(
        subject: mail.summary.subject,
        from: mail.summary.from.name.isEmpty
            ? mail.summary.from.email
            : '${mail.summary.from.name} <${mail.summary.from.email}>',
        text: bodyText,
      );
      if (!mounted) return;
      setState(() {
        _aiSummary = result;
        _summarizing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _aiSummaryError = e.toString();
        _summarizing = false;
      });
    }
  }

  Future<void> _generateAiReply(
    MailDetail mail,
    String tone, {
    String instruction = '',
  }) async {
    final state = _maybeState(context);
    if (state == null || _draftingAiReply) return;
    final bodyText = mailBodyDocument(mail).text.trim().isNotEmpty
        ? mailBodyDocument(mail).text.trim()
        : mail.bodyText.trim();
    setState(() => _draftingAiReply = true);
    try {
      final draft = await state.draftAiReply(
        subject: mail.summary.subject,
        from: mail.summary.from.email,
        text: bodyText,
        tone: tone,
        instruction: instruction,
      );
      if (!mounted) return;
      if (draft.isNotEmpty) {
        _quickReply.text = draft;
        _quickReply.selection = TextSelection.collapsed(offset: draft.length);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(
              trCode(
                state.localeCode,
                '已生成 AI 回复草稿，确认后点击发送',
                'AI reply draft ready — review before sending',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _draftingAiReply = false);
    }
  }

  Future<void> _pickAiReplyTone(MailDetail mail) async {
    final state = _maybeState(context);
    if (state == null || _draftingAiReply) return;
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final picked = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Row(
          children: [
            Icon(Icons.auto_fix_high_outlined, color: accentColor(dialogContext)),
            const SizedBox(width: 8),
            Text(t('AI 智能回复草稿', 'AI Reply Draft')),
          ],
        ),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, 'POLITE_CONFIRM'),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.thumb_up_alt_outlined),
              title: Text(t('礼貌确认收到并配合', 'Polite confirmation')),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, 'ASK_DETAILS'),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.help_outline_rounded),
              title: Text(t('礼貌询问更多细节 / 时间', 'Ask for details')),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, 'DECLINE'),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.do_not_disturb_on_outlined),
              title: Text(t('委婉谢绝', 'Politely decline')),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, 'BRIEF'),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.bolt_outlined),
              title: Text(t('一句话简短回应', 'Brief acknowledgment')),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, 'CUSTOM'),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.edit_note_rounded),
              title: Text(t('自定义回复要求…', 'Custom instruction…')),
            ),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == 'CUSTOM') {
      final ctrl = TextEditingController();
      final custom = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(t('告诉 AI 你想怎么回复', 'Describe your reply')),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            maxLines: 3,
            decoration: InputDecoration(
              hintText: t(
                '例如：告知对方下周三下午 3 点有空，请发会议链接',
                'e.g. Say I am free Wed 3pm and ask for a meeting link',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(t('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, ctrl.text.trim()),
              child: Text(t('生成草稿', 'Draft')),
            ),
          ],
        ),
      );
      ctrl.dispose();
      if (custom == null || custom.isEmpty || !mounted) return;
      await _generateAiReply(mail, 'CUSTOM', instruction: custom);
      return;
    }
    await _generateAiReply(mail, picked);
  }

  Future<void> _exportPrintableHtml(MailDetail mail) async {
    String esc(String s) => s
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;');
    final m = mail.summary;
    final body = mail.bodyHtml?.trim().isNotEmpty == true
        ? mail.bodyHtml!
        : '<pre style="white-space:pre-wrap;font-family:inherit">${esc(mail.bodyText)}</pre>';
    final html = '''<!doctype html>
<html><head><meta charset="utf-8"><title>${esc(m.subject)}</title>
<style>body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;max-width:820px;margin:32px auto;padding:0 20px;color:#142e2a;line-height:1.65}
.hdr{border-bottom:1px solid #d4ded5;padding-bottom:14px;margin-bottom:20px;font-size:13px;color:#52635c}
h1{font-size:22px;margin:0 0 10px;color:#142e2a}@media print{.no-print{display:none}}</style></head>
<body><div class="hdr"><h1>${esc(m.subject)}</h1>
<div><strong>From:</strong> ${esc(m.from.name)} &lt;${esc(m.from.email)}&gt;</div>
<div><strong>To:</strong> ${esc(mail.to.map((e) => e.email).join(', '))}</div></div>
<div>$body</div></body></html>''';
    final safeName = m.subject
        .replaceAll(RegExp(r'[^a-zA-Z0-9\u4e00-\u9fa5._-]+'), '_')
        .trim();
    final fileName =
        '${safeName.isEmpty ? 'email' : safeName.substring(0, safeName.length > 44 ? 44 : safeName.length)}-print.html';
    await saveMailAttachment(
      context,
      Uint8List.fromList(utf8.encode(html)),
      fileName,
      'text/html',
    );
  }

  Widget _buildAiSummaryCard(
    BuildContext context,
    MailDetail mail,
    String localeCode,
  ) {
    final accent = accentColor(context);
    final summary = _aiSummary;
    String t(String zh, String en) => trCode(localeCode, zh, en);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
      decoration: BoxDecoration(
        color: softAccentBg(context),
        border: Border.all(color: accent.withValues(alpha: 0.25)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 16, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  t('AI 邮件摘要', 'AI Summary'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                tooltip: t('收起摘要', 'Close summary'),
                icon: const Icon(Icons.close_rounded, size: 16),
                onPressed: () => setState(() {
                  _aiSummary = null;
                  _aiSummaryError = null;
                  _summarizing = false;
                }),
              ),
            ],
          ),
          if (_summarizing) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                const SizedBox.square(
                  dimension: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Text(
                  t('正在提炼邮件要点与待办…', 'Summarizing key points…'),
                  style: TextStyle(fontSize: 12, color: mutedColor(context)),
                ),
              ],
            ),
          ] else if (_aiSummaryError != null) ...[
            const SizedBox(height: 6),
            Text(
              _aiSummaryError!,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.error,
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: () => unawaited(_summarizeCurrent(mail)),
              child: Text(t('重试摘要', 'Retry')),
            ),
          ] else if (summary != null) ...[
            const SizedBox(height: 6),
            SelectableText(
              summary.summary,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                height: 1.55,
                color: inkColor(context),
              ),
            ),
            if (summary.keyPoints.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final point in summary.keyPoints)
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('• ', style: TextStyle(color: accent, fontWeight: FontWeight.w700)),
                      Expanded(
                        child: SelectableText(
                          point,
                          style: TextStyle(
                            fontSize: 12.5,
                            height: 1.45,
                            color: inkColor(context),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            if (summary.actionItems.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final item in summary.actionItems)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: surfaceBg(context),
                        border: Border.all(color: borderLine(context)),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.check_circle_outline, size: 13, color: accent),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              item,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: inkColor(context),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }

  Future<void> _createRuleFromSender(MailSummary summary) async {
    final state = _maybeState(context);
    if (state == null) return;
    if (state.labels.isEmpty) {
      await state.loadLabels().catchError((_) {});
    }
    if (!mounted) return;
    final senderEmail = summary.from.email.trim();
    if (senderEmail.isEmpty) return;
    final matchCtrl = TextEditingController(text: senderEmail);
    final nameCtrl = TextEditingController(
      text: trLocale(
        '来自 ${summary.from.name.isNotEmpty ? summary.from.name : senderEmail}',
        'From ${summary.from.name.isNotEmpty ? summary.from.name : senderEmail}',
      ),
    );
    var markRead = false;
    var archive = true;
    var trash = false;
    var runNow = true;
    String? labelId;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          title: Text(trLocale('为此发件人创建自动规则', 'Create Rule from Sender')),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: InputDecoration(
                      labelText: trLocale('规则名称', 'Rule name'),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: matchCtrl,
                    decoration: InputDecoration(
                      labelText: trLocale(
                        '匹配发件人（邮箱或 @域名）',
                        'Match sender (email or @domain)',
                      ),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: markRead,
                    title: Text(trLocale('自动标为已读', 'Mark as read')),
                    onChanged: (v) => setDialogState(() => markRead = v == true),
                  ),
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: archive,
                    title: Text(trLocale('自动归档（跳过收件箱）', 'Auto-archive (skip inbox)')),
                    onChanged: (v) => setDialogState(() {
                      archive = v == true;
                      if (archive) trash = false;
                    }),
                  ),
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: trash,
                    title: Text(trLocale('自动移入垃圾箱', 'Move to Trash')),
                    onChanged: (v) => setDialogState(() {
                      trash = v == true;
                      if (trash) archive = false;
                    }),
                  ),
                  if (state.labels.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    DropdownButtonFormField<String?>(
                      initialValue: labelId,
                      decoration: InputDecoration(
                        labelText: trLocale('自动添加标签（可选）', 'Apply label (optional)'),
                        isDense: true,
                      ),
                      items: [
                        DropdownMenuItem<String?>(
                          value: null,
                          child: Text(trLocale('不添加标签', 'No label')),
                        ),
                        for (final l in state.labels)
                          DropdownMenuItem<String?>(
                            value: l.id,
                            child: Text(l.name),
                          ),
                      ],
                      onChanged: (v) => setDialogState(() => labelId = v),
                    ),
                  ],
                  const SizedBox(height: 6),
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: runNow,
                    title: Text(
                      trLocale('同时立即对现有收件箱生效', 'Also apply to existing inbox now'),
                      style: const TextStyle(fontSize: 12),
                    ),
                    onChanged: (v) => setDialogState(() => runNow = v == true),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, false),
              child: Text(trLocale('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () {
                if (matchCtrl.text.trim().isEmpty ||
                    (!markRead && !archive && !trash && labelId == null)) {
                  return;
                }
                Navigator.pop(dialogCtx, true);
              },
              child: Text(trLocale('创建规则', 'Create rule')),
            ),
          ],
        ),
      ),
    );
    final ruleName = nameCtrl.text.trim();
    final matchFrom = matchCtrl.text.trim();
    nameCtrl.dispose();
    matchCtrl.dispose();
    if (confirmed != true || !mounted || matchFrom.isEmpty) return;
    try {
      await state.createRule({
        'name': ruleName.isEmpty ? matchFrom : ruleName,
        'enabled': true,
        'matchFrom': matchFrom,
        'matchSubject': '',
        'matchBody': '',
        'matchHasAttachment': false,
        'actionMarkRead': markRead,
        'actionArchive': archive,
        'actionSpam': false,
        'actionTrash': trash,
        'actionLabelId': ?labelId,
      });
      if (runNow) {
        final res = await state.runRulesNow();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(
              trLocale(
                '规则已创建并执行：匹配 ${res.matched} 封，处理 ${res.applied} 封',
                'Rule created & applied: matched ${res.matched}, applied ${res.applied}',
              ),
            ),
          ),
        );
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(trLocale('已创建发件人自动规则', 'Sender rule created')),
          ),
        );
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _sendQuickReply(MailDetail mail) async {
    final state = _maybeState(context);
    final text = _quickReply.text.trim();
    if (state == null || text.isEmpty || _quickSending) return;
    setState(() => _quickSending = true);
    try {
      await state.sendQuickReply(replyTo: mail, bodyText: text);
      if (!mounted) return;
      _quickReply.clear();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(trLocale('已发送回复', 'Reply sent'))));
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _quickSending = false);
    }
  }

  Future<void> _downloadAllZip(MailDetail mail) async {
    if (_downloadingZip) return;
    setState(() => _downloadingZip = true);
    try {
      final bytes = await context.read<AppState>().api.attachmentsZip(
        mail.summary.id,
        abortTrigger: _downloadLifetime.future,
      );
      if (!mounted || ModalRoute.of(context)?.isActive == false) return;
      final slug = mail.summary.subject
          .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]+'), ' ')
          .trim();
      final baseName = slug.isEmpty
          ? 'mail'
          : (slug.length > 40 ? slug.substring(0, 40) : slug);
      await saveMailAttachment(
        context,
        bytes,
        '$baseName-attachments.zip',
        'application/zip',
      );
    } catch (e) {
      if (mounted && ModalRoute.of(context)?.isActive != false) {
        showError(context, e);
      }
    } finally {
      if (mounted) setState(() => _downloadingZip = false);
    }
  }

  Future<void> _download(MailDetail mail, MailAttachment attachment) async {
    if (_downloadingParts.contains(attachment.part)) return;
    setState(() => _downloadingParts.add(attachment.part));
    try {
      final bytes = await context
          .read<AppState>()
          .mediaSession(mail)
          .fileForSave(attachment, lifetime: _downloadLifetime);
      if (!mounted || ModalRoute.of(context)?.isActive == false) return;
      await saveMailAttachment(
        context,
        bytes,
        attachment.name,
        attachment.contentType,
      );
    } catch (e) {
      if (mounted && ModalRoute.of(context)?.isActive != false) {
        showError(context, e);
      }
    } finally {
      if (mounted) setState(() => _downloadingParts.remove(attachment.part));
    }
  }

  Future<void> _markUnread(MailSummary summary) async {
    try {
      await context.read<AppState>().markSeen(summary, false);
      if (mounted) showError(context, trLocale('已标记为未读', 'Marked as unread'));
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _unsubscribe(MailSummary summary) async {
    if (_unsubscribing) return;
    setState(() => _unsubscribing = true);
    try {
      final result = await context.read<AppState>().unsubscribeMessage(
        summary.id,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(result.message)));
      final target = result.target;
      if (!result.performed &&
          result.method == 'URL' &&
          target != null &&
          (target.startsWith('https://') || target.startsWith('http://'))) {
        final uri = Uri.tryParse(target);
        if (uri != null) {
          unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
        }
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _unsubscribing = false);
    }
  }

  Future<void> _rsvp(MailDetail mail, String status) async {
    if (_rsvping) return;
    setState(() => _rsvping = true);
    final statusLabel = switch (status) {
      'ACCEPTED' => trLocale('接受', 'Accepted'),
      'TENTATIVE' => trLocale('待定', 'Tentative'),
      _ => trLocale('拒绝', 'Declined'),
    };
    try {
      await context.read<AppState>().sendCalendarRsvp(mail.summary.id, status);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            trLocale(
              '已$statusLabel并发送标准日历回执 (.ics)',
              '$statusLabel and sent calendar RSVP (.ics)',
            ),
          ),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      final invite = mail.calendarInvite;
      final replyTo = mail.summary.replyTo.isNotEmpty
          ? mail.summary.replyTo.first.email
          : mail.summary.from.email;
      await showCompose(
        context,
        initialTo: replyTo,
        initialSubject:
            '$statusLabel: ${invite?.summary ?? mail.summary.subject}',
        initialBody: trLocale(
          '您好，我已$statusLabel会议邀请「${invite?.summary ?? mail.summary.subject}」'
          '${invite?.start != null ? '（时间：${invite!.start}）' : ''}。',
          'Hi, I have $statusLabel the meeting invite "${invite?.summary ?? mail.summary.subject}"'
          '${invite?.start != null ? ' (Time: ${invite!.start})' : ''}.',
        ),
      );
    } finally {
      if (mounted) setState(() => _rsvping = false);
    }
  }

  Future<void> _exportRaw(MailSummary summary) async {
    if (_loadingRaw) return;
    setState(() => _loadingRaw = true);
    try {
      final bytes = await context.read<AppState>().downloadRawMessage(
        summary.id,
      );
      if (!mounted) return;
      final safeName = summary.subject
          .replaceAll(RegExp(r'[^a-zA-Z0-9\u4e00-\u9fa5._-]+'), '_')
          .trim();
      final fileName =
          '${safeName.isEmpty ? 'message' : safeName.substring(0, safeName.length > 48 ? 48 : safeName.length)}.eml';
      await saveMailAttachment(context, bytes, fileName, 'message/rfc822');
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _loadingRaw = false);
    }
  }

  Future<void> _showRawSource(MailSummary summary) async {
    if (_loadingRaw) return;
    setState(() => _loadingRaw = true);
    try {
      final bytes = await context.read<AppState>().downloadRawMessage(
        summary.id,
        inline: true,
      );
      if (!mounted) return;
      final text = utf8.decode(bytes, allowMalformed: true);
      final preview = text.length > 120000
          ? '${text.substring(0, 120000)}\n\n${trLocale('…（内容过长，请使用“导出 .eml”查看完整源码）', '...(Content too long; use "Export .eml" to view full source)')}'
          : text;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(trLocale('原始邮件源码 (RFC 822)', 'Original Message Source (RFC 822)')),
          content: SizedBox(
            width: 640,
            height: 460,
            child: SingleChildScrollView(
              child: SelectableText(
                preview,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                unawaited(Clipboard.setData(ClipboardData(text: preview)));
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(trLocale('已复制原始源码', 'Copied raw source'))),
                );
              },
              child: Text(trLocale('复制', 'Copy')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(trLocale('关闭', 'Close')),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _loadingRaw = false);
    }
  }

  Future<void> _manageLabels(MailSummary summary) async {
    final state = context.read<AppState>();
    if (state.labels.isEmpty) {
      try {
        await state.loadLabels();
      } catch (_) {}
    }
    if (!mounted) return;
    if (state.labels.isEmpty) {
      showError(
        context,
        trCode(
          state.localeCode,
          '请先在“设置 → 标签 / 规则 / 模板”中创建标签',
          'Create a label in Settings → Labels / Rules / Templates first',
        ),
      );
      return;
    }
    final selected = Set<String>.from(
      state.labelAssignments[summary.id] ?? const [],
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setLocal) => AlertDialog(
          title: Text(trCode(state.localeCode, '管理邮件标签', 'Manage Labels')),
          content: SizedBox(
            width: 340,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final label in state.labels)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    secondary: CircleAvatar(
                      radius: 6,
                      backgroundColor: parseHexColor(label.color),
                    ),
                    title: Text(label.name),
                    value: selected.contains(label.id),
                    onChanged: (checked) => setLocal(() {
                      if (checked == true) {
                        selected.add(label.id);
                      } else {
                        selected.remove(label.id);
                      }
                    }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(trCode(state.localeCode, '取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(trCode(state.localeCode, '保存', 'Save')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await state.setMessageLabels(summary.id, selected.toList());
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(trCode(state.localeCode, '已更新邮件标签', 'Labels updated'))),
        );
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _runMutation(
    Future<String?> Function() action,
    String successMessage,
  ) async {
    setState(() => _deleting = true);
    try {
      final onDeleted = widget.onDeleted;
      final token = await action();
      if (mounted) showMailAction(context, successMessage, token);
      onDeleted?.call();
    } catch (e) {
      if (mounted && ModalRoute.of(context)?.isCurrent != false) {
        showError(context, e);
      }
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Future<void> _moveToFolder(MailSummary summary) async {
    final state = context.read<AppState>();
    setState(() => _deleting = true);
    List<Json> folders;
    try {
      folders = await state.fetchAccountFolders(summary.accountId);
    } catch (e) {
      if (mounted) {
        setState(() => _deleting = false);
        showError(context, e);
      }
      return;
    }
    if (!mounted) return;
    setState(() => _deleting = false);
    final candidates = folders
        .where((f) => (f['path'] as String? ?? '') != summary.folder)
        .toList();
    if (candidates.isEmpty) {
      showError(
        context,
        trCode(state.localeCode, '该邮箱暂无其他可移动的文件夹', 'No other folders available in this mailbox'),
      );
      return;
    }
    final picked = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(trCode(state.localeCode, '移动到文件夹', 'Move to Folder')),
        children: [
          for (final folder in candidates)
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.pop(dialogContext, folder['path'] as String),
              child: Text(
                (folder['name'] as String?)?.isNotEmpty == true
                    ? folder['name'] as String
                    : folder['path'] as String,
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await _runMutation(
      () => state.moveMessage(summary, picked),
      trCode(state.localeCode, '已移动到 $picked', 'Moved to $picked'),
    );
  }

  Future<void> _permanentlyDelete(MailSummary summary) async {
    setState(() => _deleting = true);
    try {
      final confirmed = await confirmPermanentDelete(context, summary);
      if (confirmed != true || !mounted) return;
      final onDeleted = widget.onDeleted;
      await context.read<AppState>().permanentlyDelete(summary);
      onDeleted?.call();
    } catch (e) {
      if (mounted && ModalRoute.of(context)?.isCurrent != false) {
        showError(
          context,
          e is ApiFailure &&
                  (e.connectionUnavailable || e.temporarilyUnavailable)
              ? trLocale('永久删除结果待确认，请刷新并检查原邮箱', 'Permanent delete result is unconfirmed. Please refresh and check the original mailbox')
              : e,
        );
      }
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Widget _readingWidth(Widget child) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 860),
      child: child,
    ),
  );

  IconData _attachmentIcon(MailAttachment attachment) =>
      switch (attachmentKind(attachment)) {
        AttachmentKind.image => Icons.image_outlined,
        AttachmentKind.pdf => Icons.picture_as_pdf_outlined,
        AttachmentKind.text => Icons.description_outlined,
        AttachmentKind.document => Icons.article_outlined,
        AttachmentKind.other => Icons.insert_drive_file_outlined,
      };

  Widget _attachmentRow(MailDetail mail, MailAttachment attachment) {
    final downloading = _downloadingParts.contains(attachment.part);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
          shape: RoundedRectangleBorder(
            side: BorderSide(color: borderLine(context)),
            borderRadius: BorderRadius.circular(12),
          ),
          leading: Icon(_attachmentIcon(attachment), color: accent),
          title: Text(attachment.name),
          subtitle: Text(
            attachment.size < 0
                ? attachment.contentType
                : attachmentSize(attachment.size),
          ),
          onTap: () => showAttachmentPreview(
            context,
            context.read<AppState>().mediaSession(mail),
            attachment: attachment,
          ),
          trailing: downloading
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : IconButton(
                  onPressed: () => _download(mail, attachment),
                  tooltip: trLocale('下载或保存附件', 'Download or save attachment'),
                  icon: const Icon(Icons.download_outlined),
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<MailDetail>(
    future: _overrideFuture ?? widget.future,
    initialData: _overrideFuture == null ? widget.initialDetail : _displayedMail,
    builder: (context, snapshot) {
      final dismissing = ModalRoute.of(context)?.isActive == false;
      final failure = dismissing ? null : snapshot.error;
      final cached = failure is ApiFailure && failure.temporarilyUnavailable
          ? widget.initialDetail
          : null;
      // A shared request can finish while the reader animates out.
      if (!dismissing) {
        final previous = _displayedMail;
        final next = snapshot.data ?? cached;
        if (previous != null && next != null && !identical(previous, next)) {
          reuseMailBodyDocument(next, from: previous);
        }
        _displayedMail = next;
      }
      if (failure != null && cached == null) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.cloud_off_outlined, size: 40, color: muted),
                const SizedBox(height: 16),
                Text(failure.toString(), textAlign: TextAlign.center),
              ],
            ),
          ),
        );
      }
      final mail = _displayedMail;
      if (mail == null) {
        return const Center(child: CircularProgressIndicator());
      }
      final m = mail.summary;
      final attachments = mail.attachments.where((a) => !a.inline).toList();
      final showingTranslation = _translation != null && _showTranslated;
      final displayedSubject =
          showingTranslation &&
              _translation!.translatedSubject.trim().isNotEmpty
          ? _translation!.translatedSubject.trim()
          : m.subject;
      final translatedHtml = showingTranslation
          ? _translation!.translatedHtml
          : null;
      final displayMail = showingTranslation
          ? mail.withTranslatedContent(
              bodyText: _translation!.translatedText.isNotEmpty
                  ? _translation!.translatedText
                  : mail.bodyText,
              bodyHtml: translatedHtml ?? mail.bodyHtml,
            )
          : mail;
      final useHtmlBody =
          _html &&
          displayMail.bodyHtml != null &&
          (!showingTranslation || translatedHtml != null);
      final plain = useHtmlBody
          ? null
          : (showingTranslation
                ? _translation!.translatedText
                : mailBodyDocument(mail).text);
      final otp = extractVerificationCode(m.subject, mail.bodyText);
      final time = DateTime.fromMillisecondsSinceEpoch(m.receivedAt)
          .toLocal()
          .toString()
          .substring(0, 16);
      final state = _maybeState(context);
      final participants = state == null
          ? const <SenderIdentity>[]
          : extractHistoryParticipants(mail, state.ownAddresses);
      final primaryHistoryEmail =
          _historyEmailOverride ??
          (participants.isNotEmpty ? participants.first.email : m.from.email);
      final subjectKey = AppState.normalizeSubjectKey(m.subject);
      final threadSiblings = state == null || subjectKey.isEmpty
          ? const <MailSummary>[]
          : state.messages
                .where(
                  (other) =>
                      other.id != m.id &&
                      AppState.normalizeSubjectKey(other.subject) == subjectKey,
                )
                .toList(growable: false);
      final readerBody = ColoredBox(
        color: surfaceBg(context),
        child: Column(
          children: [
            if ((snapshot.connectionState == ConnectionState.waiting &&
                    _overrideFuture != null) ||
                _loadingRaw)
              const LinearProgressIndicator(minHeight: 2),
            if (_historyBackStack.isNotEmpty)
              Material(
                color: softAccentBg(context),
                child: InkWell(
                  onTap: _popHistoryEmail,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.arrow_back_rounded,
                          size: 17,
                          color: accentColor(context),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            trLocale(
                              '返回上一封：${_historyBackStack.last.summary.subject}',
                              'Back to previous: ${_historyBackStack.last.summary.subject}',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: accentColor(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            if (cached != null)
              Container(
                width: double.infinity,
                color: warningBg(context),
                padding: const EdgeInsets.symmetric(
                  horizontal: 22,
                  vertical: 8,
                ),
                child: Text(
                  trLocale('正在显示本机缓存。$failure', 'Showing local cache. $failure'),
                  style: const TextStyle(fontSize: 12, color: muted),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 8, 10),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 480;
                  final ready =
                      !_deleting &&
                      !snapshot.hasError &&
                      snapshot.connectionState == ConnectionState.done;
                  return Row(
                    children: [
                      Expanded(
                        child: Text(
                          m.accountName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: muted, fontSize: 12),
                        ),
                      ),
                      if (widget.allowPermanentDelete && m.inTrash)
                        IconButton(
                          tooltip: trLocale('永久删除', 'Delete forever'),
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.delete_forever_outlined,
                            size: 20,
                          ),
                          onPressed: ready ? () => _permanentlyDelete(m) : null,
                        ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed:
                            !snapshot.hasError &&
                                snapshot.connectionState == ConnectionState.done
                            ? () => _markUnread(m)
                            : null,
                        tooltip: trLocale('标记未读', 'Mark as unread'),
                        icon: const Icon(
                          Icons.mark_email_unread_outlined,
                          size: 20,
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: mail.bodyHtml == null
                            ? null
                            : () => setState(() => _html = !_html),
                        tooltip: _html
                            ? trLocale('查看纯文本', 'View plain text')
                            : trLocale('查看排版', 'View rich HTML'),
                        icon: Icon(
                          _html ? Icons.subject : Icons.article_outlined,
                          size: 20,
                        ),
                      ),
                      if (Theme.of(context).brightness == Brightness.dark &&
                          mail.bodyHtml != null &&
                          _html)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () => setState(
                            () => _forceLightCanvas = !_forceLightCanvas,
                          ),
                          tooltip: _forceLightCanvas
                              ? trLocale('恢复深色背景', 'Return to dark canvas')
                              : trLocale('浅色底阅读原文', 'Read on light canvas'),
                          icon: Icon(
                            _forceLightCanvas
                                ? Icons.dark_mode_outlined
                                : Icons.wb_sunny_outlined,
                            size: 19,
                          ),
                        ),
                      if (state != null && wide)
                        PopupMenuButton<double>(
                          tooltip: trCode(
                            state.localeCode,
                            '调整阅读字号',
                            'Reading text size',
                          ),
                          padding: const EdgeInsets.all(4),
                          constraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 34,
                          ),
                          icon: const Icon(Icons.format_size_rounded, size: 19),
                          onSelected: (scale) =>
                              unawaited(state.setReaderFontScale(scale)),
                          itemBuilder: (ctx) {
                            final current = state.readerFontScale;
                            final lc = state.localeCode;
                            final options = <({double scale, String label})>[
                              (scale: 0.9, label: trCode(lc, '小 (90%)', 'Small (90%)')),
                              (scale: 1.0, label: trCode(lc, '标准 (100%)', 'Default (100%)')),
                              (scale: 1.15, label: trCode(lc, '大 (115%)', 'Large (115%)')),
                              (scale: 1.3, label: trCode(lc, '特大 (130%)', 'Extra Large (130%)')),
                            ];
                            return [
                              for (final opt in options)
                                PopupMenuItem<double>(
                                  value: opt.scale,
                                  child: Row(
                                    children: [
                                      SizedBox(
                                        width: 18,
                                        child: (current - opt.scale).abs() < 0.03
                                            ? Icon(
                                                Icons.check_rounded,
                                                size: 16,
                                                color: accentColor(ctx),
                                              )
                                            : null,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(opt.label),
                                    ],
                                  ),
                                ),
                            ];
                          },
                        ),
                      if (state != null && state.authenticated && wide)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: _summarizing
                              ? null
                              : () {
                                  if (_aiSummary != null) {
                                    setState(() {
                                      _aiSummary = null;
                                      _aiSummaryError = null;
                                    });
                                  } else {
                                    unawaited(_summarizeCurrent(mail));
                                  }
                                },
                          tooltip: trCode(
                            state.localeCode,
                            _aiSummary != null ? '收起 AI 摘要' : 'AI 一键摘要',
                            _aiSummary != null ? 'Hide AI summary' : 'AI Summary',
                          ),
                          icon: _summarizing
                              ? const SizedBox.square(
                                  dimension: 17,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Icon(
                                  Icons.auto_awesome_outlined,
                                  size: 20,
                                  color: _aiSummary != null
                                      ? accentColor(context)
                                      : null,
                                ),
                        ),
                      if (state != null && state.authenticated)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: _translating
                              ? null
                              : () {
                                  if (_translation != null) {
                                    setState(
                                      () => _showTranslated = !_showTranslated,
                                    );
                                  } else {
                                    unawaited(_translateCurrent(mail));
                                  }
                                },
                          tooltip: trCode(
                            state.localeCode,
                            showingTranslation ? '查看原文' : '翻译邮件',
                            showingTranslation
                                ? 'Show original'
                                : 'Translate email',
                          ),
                          icon: _translating
                              ? const SizedBox.square(
                                  dimension: 17,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Icon(
                                  Icons.translate_rounded,
                                  size: 20,
                                  color: showingTranslation
                                      ? accentColor(context)
                                      : null,
                                ),
                        ),
                      if (state != null && state.authenticated)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            final wideReader =
                                MediaQuery.sizeOf(context).width >= 1080;
                            if (wideReader) {
                              setState(
                                () => _showHistoryPane = !_showHistoryPane,
                              );
                            } else {
                              unawaited(
                                showContactHistorySheet(
                                  context,
                                  mail: mail,
                                  initialEmail: primaryHistoryEmail,
                                  participants: participants,
                                  onSelectEntry: (item, cid) =>
                                      _openHistoryEmail(mail, item, cid),
                                ),
                              );
                            }
                          },
                          tooltip: trLocale('往来历史', 'Contact history'),
                          icon: Icon(
                            Icons.history_rounded,
                            size: 20,
                            color: _showHistoryPane
                                ? accentColor(context)
                                : null,
                          ),
                        ),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => showCompose(context, reply: mail),
                        icon: const Icon(Icons.reply_rounded, size: 19),
                        label: Text(trLocale('回复', 'Reply')),
                      ),
                      if (wide) ...[
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () => showCompose(
                            context,
                            reply: mail,
                            replyAll: true,
                          ),
                          tooltip: trLocale('回复全部', 'Reply all'),
                          icon: const Icon(Icons.reply_all_rounded, size: 20),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () => showCompose(context, forward: mail),
                          tooltip: trLocale('转发', 'Forward'),
                          icon: const Icon(Icons.forward_rounded, size: 20),
                        ),
                      ],
                      PopupMenuButton<String>(
                        tooltip: trLocale('更多操作', 'More actions'),
                        padding: const EdgeInsets.all(4),
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 36,
                        ),
                        onSelected: (value) {
                          if (value == 'replyAll') {
                            unawaited(
                              showCompose(context, reply: mail, replyAll: true),
                            );
                            return;
                          }
                          if (value == 'forward') {
                            unawaited(showCompose(context, forward: mail));
                            return;
                          }
                          if (value == 'aiSummary') {
                            unawaited(_summarizeCurrent(mail));
                            return;
                          }
                          if (value == 'printHtml') {
                            unawaited(_exportPrintableHtml(mail));
                            return;
                          }
                          if (!ready) return;
                          final state = context.read<AppState>();
                          switch (value) {
                            case 'archive':
                              unawaited(
                                _runMutation(
                                  () => state.archiveMessage(m),
                                  trCode(state.localeCode, '已归档', 'Archived'),
                                ),
                              );
                            case 'spam':
                              unawaited(
                                _runMutation(
                                  () => state.spamMessage(m),
                                  trCode(state.localeCode, '已标记为垃圾邮件', 'Reported as spam'),
                                ),
                              );
                            case 'move':
                              unawaited(_moveToFolder(m));
                            case 'labels':
                              unawaited(_manageLabels(m));
                            case 'senderRule':
                              unawaited(_createRuleFromSender(m));
                            case 'exportRaw':
                              unawaited(_exportRaw(m));
                            case 'showRaw':
                              unawaited(_showRawSource(m));
                            case 'trash':
                              unawaited(
                                _runMutation(
                                  () => state.trashMessage(m),
                                  trCode(state.localeCode, '已移入垃圾箱', 'Moved to Trash'),
                                ),
                              );
                          }
                        },
                        itemBuilder: (_) => [
                          if (!wide) ...[
                            PopupMenuItem(
                              value: 'replyAll',
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.reply_all_rounded,
                                    size: 19,
                                    color: muted,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(trLocale('回复全部', 'Reply all')),
                                ],
                              ),
                            ),
                            PopupMenuItem(
                              value: 'forward',
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.forward_rounded,
                                    size: 19,
                                    color: muted,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(trLocale('转发', 'Forward')),
                                ],
                              ),
                            ),
                          ],
                          PopupMenuItem(
                            value: 'archive',
                            enabled: ready && !m.isArchived && !m.inTrash,
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.archive_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(trLocale('归档', 'Archive')),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'spam',
                            enabled: ready,
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.report_gmailerrorred_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(trLocale('标记垃圾邮件', 'Report spam')),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'move',
                            enabled: ready,
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.drive_file_move_outline,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(trLocale('移动到文件夹…', 'Move to folder...')),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'labels',
                            enabled: ready,
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.label_outline,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(trLocale('设置标签…', 'Manage labels...')),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'senderRule',
                            enabled: ready && m.from.email.isNotEmpty,
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.auto_fix_high_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(
                                  trLocale('为发件人建规则…', 'Rule from sender...'),
                                ),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'exportRaw',
                            enabled: ready && !_loadingRaw,
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.download_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(trLocale('导出 .eml', 'Export .eml')),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'showRaw',
                            enabled: ready && !_loadingRaw,
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.code_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(trLocale('查看原始源码', 'View raw source')),
                              ],
                            ),
                          ),
                          if (state != null && state.authenticated && !wide)
                            PopupMenuItem(
                              value: 'aiSummary',
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.auto_awesome_outlined,
                                    size: 19,
                                    color: muted,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(trLocale('AI 一键摘要', 'AI Summary')),
                                ],
                              ),
                            ),
                          PopupMenuItem(
                            value: 'printHtml',
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.print_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                const SizedBox(width: 10),
                                Text(trLocale('导出打印版 (HTML)', 'Export printable (HTML)')),
                              ],
                            ),
                          ),
                          if (!m.inTrash)
                            PopupMenuItem(
                              value: 'trash',
                              enabled: ready,
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.delete_outline,
                                    size: 19,
                                    color: muted,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(trLocale('移入垃圾箱', 'Move to Trash')),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ),
            const Divider(),
            if (otp != null)
              Container(
                width: double.infinity,
                color: softAccentBg(context),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.key_outlined,
                      size: 17,
                      color: accentColor(context),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        trLocale('检测到验证码：$otp', 'Verification code detected: $otp'),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: accentColor(context),
                        ),
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () {
                        unawaited(Clipboard.setData(ClipboardData(text: otp)));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              trLocale('已复制验证码：$otp', 'Copied code: $otp'),
                            ),
                          ),
                        );
                      },
                      child: Text(trLocale('复制验证码', 'Copy code')),
                    ),
                  ],
                ),
              ),
            if (mail.unsubscribe != null)
              Container(
                width: double.infinity,
                color: subtleBg(context),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.unsubscribe_outlined,
                      size: 16,
                      color: muted,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        trLocale('发件方提供了标准退订通道', 'Sender provides a standard unsubscribe link'),
                        style: const TextStyle(fontSize: 12, color: muted),
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _unsubscribing ? null : () => _unsubscribe(m),
                      child: Text(
                        _unsubscribing
                            ? trLocale('提交中…', 'Submitting...')
                            : mail.unsubscribe!.oneClick
                            ? trLocale('一键退订', 'One-click unsubscribe')
                            : trLocale('退订', 'Unsubscribe'),
                      ),
                    ),
                  ],
                ),
              ),
            if (mail.calendarInvite case final invite?)
              Container(
                width: double.infinity,
                color: softAccentBg(context),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 10,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      trLocale('会议邀请：${invite.summary}', 'Meeting invite: ${invite.summary}'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: accentColor(context),
                      ),
                    ),
                    if (invite.start != null)
                      Text(
                        trLocale(
                          '时间：${invite.start}${invite.end != null ? ' — ${invite.end}' : ''}',
                          'Time: ${invite.start}${invite.end != null ? ' — ${invite.end}' : ''}',
                        ),
                        style: const TextStyle(fontSize: 12),
                      ),
                    if (invite.location != null)
                      Text(
                        trLocale('地点：${invite.location}', 'Location: ${invite.location}'),
                        style: const TextStyle(fontSize: 12),
                      ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonal(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: _rsvping
                              ? null
                              : () => _rsvp(mail, 'ACCEPTED'),
                          child: Text(
                            _rsvping
                                ? trLocale('发送中…', 'Sending...')
                                : trLocale('接受', 'Accept'),
                          ),
                        ),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: _rsvping
                              ? null
                              : () => _rsvp(mail, 'TENTATIVE'),
                          child: Text(trLocale('待定', 'Maybe')),
                        ),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: _rsvping
                              ? null
                              : () => _rsvp(mail, 'DECLINED'),
                          child: Text(trLocale('拒绝', 'Decline')),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (mail.authStatus case final auth?)
              if (auth.spf != null || auth.dkim != null || auth.dmarc != null)
                Container(
                  width: double.infinity,
                  color: [auth.spf, auth.dkim, auth.dmarc].contains('fail')
                      ? dangerBg(context)
                      : subtleBg(context),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 4,
                  ),
                  child: Text(
                    '${trLocale('发件认证 · ', 'Authentication · ')}'
                    '${[if (auth.spf != null) 'SPF:${auth.spf}', if (auth.dkim != null) 'DKIM:${auth.dkim}', if (auth.dmarc != null) 'DMARC:${auth.dmarc}'].join(' / ')}',
                    style: TextStyle(
                      fontSize: 11,
                      color: [auth.spf, auth.dkim, auth.dmarc].contains('fail')
                          ? const Color(0xFF8A3A26)
                          : accentColor(context),
                    ),
                  ),
                ),
            Expanded(
              child: SelectionArea(
                child: CustomScrollView(
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.all(24),
                      sliver: SliverMainAxisGroup(
                        slivers: [
                          SliverToBoxAdapter(
                            child: _readingWidth(
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    displayedSubject,
                                    style: const TextStyle(
                                      fontSize: 25,
                                      height: 1.35,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  _MessageLabelsBar(messageId: m.id),
                                  const SizedBox(height: 24),
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      CircleAvatar(
                                        backgroundColor: chipBg(context),
                                        foregroundColor: accentColor(context),
                                        child: Text(
                                          (m.from.name.isNotEmpty
                                                      ? m.from.name
                                                      : m.from.email)
                                                  .characters
                                                  .firstOrNull
                                                  ?.toUpperCase() ??
                                              '?',
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              m.from.name.isEmpty
                                                  ? m.from.email
                                                  : m.from.name,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            Text(
                                              m.from.email,
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: muted,
                                              ),
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              trLocale(
                                                '收件人：${mail.to.map((a) => a.email).join('，')}',
                                                'To: ${mail.to.map((a) => a.email).join(', ')}',
                                              ),
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: muted,
                                              ),
                                            ),
                                            if (mail.cc.isNotEmpty)
                                              Text(
                                                trLocale(
                                                  '抄送：${mail.cc.map((a) => a.email).join('，')}',
                                                  'Cc: ${mail.cc.map((a) => a.email).join(', ')}',
                                                ),
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: muted,
                                                ),
                                              ),
                                            const SizedBox(height: 6),
                                            Wrap(
                                              spacing: 10,
                                              runSpacing: 6,
                                              crossAxisAlignment:
                                                  WrapCrossAlignment.center,
                                              children: [
                                                Text(
                                                  time,
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    color: mutedColor(context),
                                                  ),
                                                ),
                                                if (state != null &&
                                                    state.authenticated)
                                                  SelectionContainer.disabled(
                                                    child: Material(
                                                      color: softAccentBg(
                                                        context,
                                                      ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            999,
                                                          ),
                                                      child: InkWell(
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              999,
                                                            ),
                                                        onTap: () {
                                                          final wideReader =
                                                              MediaQuery.sizeOf(
                                                                context,
                                                              ).width >=
                                                              1080;
                                                          if (wideReader) {
                                                            setState(
                                                              () =>
                                                                  _showHistoryPane =
                                                                      !_showHistoryPane,
                                                            );
                                                          } else {
                                                            unawaited(
                                                              showContactHistorySheet(
                                                                context,
                                                                mail: mail,
                                                                initialEmail:
                                                                    primaryHistoryEmail,
                                                                participants:
                                                                    participants,
                                                                onSelectEntry: (
                                                                  item,
                                                                  cid,
                                                                ) =>
                                                                    _openHistoryEmail(
                                                                      mail,
                                                                      item,
                                                                      cid,
                                                                    ),
                                                              ),
                                                            );
                                                          }
                                                        },
                                                        child: Padding(
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 10,
                                                                vertical: 4,
                                                              ),
                                                          child: Row(
                                                            mainAxisSize:
                                                                MainAxisSize
                                                                    .min,
                                                            children: [
                                                              Icon(
                                                                Icons
                                                                    .history_rounded,
                                                                size: 14,
                                                                color: accentColor(
                                                                  context,
                                                                ),
                                                              ),
                                                              const SizedBox(
                                                                width: 4,
                                                              ),
                                                              Text(
                                                                trLocale('往来历史', 'Contact history'),
                                                                style: TextStyle(
                                                                  fontSize: 11,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w700,
                                                                  color:
                                                                      accentColor(
                                                                        context,
                                                                      ),
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (threadSiblings.isNotEmpty) ...[
                                    const SizedBox(height: 16),
                                    Container(
                                      decoration: BoxDecoration(
                                        color: subtleBg(context),
                                        border: Border.all(
                                          color: borderLine(context),
                                        ),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: Column(
                                        children: [
                                          InkWell(
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            onTap: () => setState(
                                              () => _threadExpanded =
                                                  !_threadExpanded,
                                            ),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 14,
                                                    vertical: 10,
                                                  ),
                                              child: Row(
                                                children: [
                                                  Icon(
                                                    Icons.forum_outlined,
                                                    size: 16,
                                                    color: accentColor(context),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Expanded(
                                                    child: Text(
                                                      trLocale(
                                                        '同主题往来 · 另有 ${threadSiblings.length} 封邮件',
                                                        'Same thread · ${threadSiblings.length} more message(s)',
                                                      ),
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        color: inkColor(context),
                                                      ),
                                                    ),
                                                  ),
                                                  Icon(
                                                    _threadExpanded
                                                        ? Icons
                                                              .keyboard_arrow_up
                                                        : Icons
                                                              .keyboard_arrow_down,
                                                    size: 18,
                                                    color: mutedColor(context),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                          if (_threadExpanded) ...[
                                            const Divider(height: 1),
                                            for (final sibling
                                                in threadSiblings)
                                              ListTile(
                                                dense: true,
                                                title: Text(
                                                  sibling.from.name.isEmpty
                                                      ? sibling.from.email
                                                      : sibling.from.name,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                                subtitle: Text(
                                                  sibling.subject,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    fontSize: 12,
                                                  ),
                                                ),
                                                trailing: Text(
                                                  DateTime.fromMillisecondsSinceEpoch(
                                                    sibling.receivedAt,
                                                  ).toLocal().toString().substring(
                                                    5,
                                                    16,
                                                  ),
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    color: mutedColor(context),
                                                  ),
                                                ),
                                                onTap: () =>
                                                    _openThreadSummary(
                                                      mail,
                                                      sibling,
                                                    ),
                                              ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 22),
                                  const Divider(),
                                  if (_summarizing ||
                                      _aiSummary != null ||
                                      _aiSummaryError != null) ...[
                                    const SizedBox(height: 14),
                                    _buildAiSummaryCard(
                                      context,
                                      mail,
                                      state?.localeCode ?? 'zh',
                                    ),
                                  ],
                                  if (_translating ||
                                      _translation != null ||
                                      _translateError != null) ...[
                                    const SizedBox(height: 14),
                                    _buildTranslationBar(
                                      context,
                                      mail,
                                      state?.localeCode ?? 'zh',
                                    ),
                                  ],
                                  const SizedBox(height: 20),
                                  Builder(
                                    builder: (bodyCtx) {
                                      double fontScale = 1.0;
                                      try {
                                        fontScale = bodyCtx.select<AppState, double>(
                                          (s) => s.readerFontScale,
                                        );
                                      } on ProviderNotFoundException {
                                        fontScale = 1.0;
                                      }
                                      if (plain == null) {
                                        final htmlBody = MailHtmlBody(
                                          key: ValueKey(m.id),
                                          mail: displayMail,
                                        );
                                        final useLightPaper =
                                            Theme.of(bodyCtx).brightness ==
                                                Brightness.dark &&
                                            _forceLightCanvas;
                                        return MediaQuery(
                                          data: MediaQuery.of(bodyCtx).copyWith(
                                            textScaler: TextScaler.linear(fontScale),
                                          ),
                                          child: useLightPaper
                                              ? Theme(
                                                  data: mailTheme(),
                                                  child: Container(
                                                    width: double.infinity,
                                                    padding:
                                                        const EdgeInsets.all(16),
                                                    decoration: BoxDecoration(
                                                      color: Colors.white,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            12,
                                                          ),
                                                      border: Border.all(
                                                        color: const Color(
                                                          0xFFD4DED5,
                                                        ),
                                                      ),
                                                    ),
                                                    child:
                                                        DefaultTextStyle.merge(
                                                          style:
                                                              const TextStyle(
                                                                color: ink,
                                                              ),
                                                          child: htmlBody,
                                                        ),
                                                  ),
                                                )
                                              : htmlBody,
                                        );
                                      }
                                      return Text(
                                        plain.isEmpty
                                            ? trLocale('（此邮件没有可显示的文本正文）', '(This message has no displayable text content)')
                                            : plain,
                                        style: TextStyle(
                                          fontSize: 15 * fontScale,
                                          height: 1.75,
                                        ),
                                      );
                                    },
                                  ),
                                  if (attachments.isNotEmpty) ...[
                                    const SizedBox(height: 32),
                                    const Divider(),
                                    const SizedBox(height: 20),
                                    Row(
                                      children: [
                                        Text(
                                          trLocale('附件 · ${attachments.length}', 'Attachments · ${attachments.length}'),
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        if (attachments.length >= 2) ...[
                                          const Spacer(),
                                          TextButton.icon(
                                            onPressed: _downloadingZip
                                                ? null
                                                : () => _downloadAllZip(mail),
                                            icon: _downloadingZip
                                                ? const SizedBox(
                                                    width: 14,
                                                    height: 14,
                                                    child: CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                    ),
                                                  )
                                                : const Icon(
                                                    Icons.folder_zip_outlined,
                                                    size: 16,
                                                  ),
                                            label: Text(
                                              _downloadingZip
                                                  ? trLocale('打包中…', 'Packaging…')
                                                  : trLocale('全部打包下载 (ZIP)', 'Download all (ZIP)'),
                                              style: const TextStyle(fontSize: 12),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    const SizedBox(height: 12),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          SliverList.builder(
                            itemCount: attachments.length,
                            itemBuilder: (_, index) => _readingWidth(
                              _attachmentRow(mail, attachments[index]),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (state != null && state.accounts.isNotEmpty) ...[
              const Divider(height: 1),
              Container(
                color: subtleBg(context),
                padding: const EdgeInsets.fromLTRB(14, 8, 10, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Focus(
                        onKeyEvent: (_, event) {
                          if (event is! KeyDownEvent) {
                            return KeyEventResult.ignored;
                          }
                          final hw = HardwareKeyboard.instance;
                          if ((hw.isControlPressed || hw.isMetaPressed) &&
                              !hw.isAltPressed &&
                              !hw.isShiftPressed &&
                              (event.logicalKey == LogicalKeyboardKey.enter ||
                                  event.logicalKey ==
                                      LogicalKeyboardKey.numpadEnter)) {
                            if (!_quickSending &&
                                _quickReply.text.trim().isNotEmpty) {
                              unawaited(_sendQuickReply(mail));
                            }
                            return KeyEventResult.handled;
                          }
                          return KeyEventResult.ignored;
                        },
                        child: TextField(
                          controller: _quickReply,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.newline,
                          decoration: InputDecoration(
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            hintText: trLocale(
                              '快速回复给 ${m.from.name.isEmpty ? m.from.email : m.from.name}… (⌘/Ctrl+Enter 发送)',
                              'Quick reply to ${m.from.name.isEmpty ? m.from.email : m.from.name}... (⌘/Ctrl+Enter)',
                            ),
                            hintMaxLines: 1,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    IconButton(
                      tooltip: trCode(
                        state.localeCode,
                        'AI 帮我拟回复',
                        'AI reply draft',
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: _draftingAiReply
                          ? null
                          : () => unawaited(_pickAiReplyTone(mail)),
                      icon: _draftingAiReply
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              Icons.auto_fix_high_outlined,
                              size: 19,
                              color: accentColor(context),
                            ),
                    ),
                    IconButton(
                      tooltip: trLocale('展开完整写信器', 'Expand full composer'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () {
                        final draftText = _quickReply.text;
                        _quickReply.clear();
                        unawaited(
                          showCompose(
                            context,
                            reply: mail,
                            initialBody: draftText.isEmpty ? null : draftText,
                          ),
                        );
                      },
                      icon: const Icon(Icons.open_in_full_rounded, size: 18),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        minimumSize: const Size(0, 38),
                      ),
                      onPressed: _quickSending
                          ? null
                          : () => _sendQuickReply(mail),
                      child: _quickSending
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(trLocale('回复', 'Reply')),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      );
      if (!_showHistoryPane ||
          state == null ||
          MediaQuery.sizeOf(context).width < 1080) {
        return readerBody;
      }
      return Row(
        children: [
          Expanded(child: readerBody),
          const VerticalDivider(width: 1),
          SizedBox(
            width: 320,
            child: ContactHistoryPanel(
              mail: mail,
              initialEmail: primaryHistoryEmail,
              participants: participants,
              onClose: () => setState(() => _showHistoryPane = false),
              onSelectEntry: (item, cid) => _openHistoryEmail(mail, item, cid),
            ),
          ),
        ],
      );
    },
  );
}

class _MessageLabelsBar extends StatelessWidget {
  const _MessageLabelsBar({required this.messageId});
  final String messageId;

  @override
  Widget build(BuildContext context) {
    final List<MailLabelView> assigned;
    try {
      assigned = context.select<AppState, List<MailLabelView>>((s) {
        final ids = s.labelAssignments[messageId] ?? const [];
        if (ids.isEmpty || s.labels.isEmpty) return const [];
        return s.labels
            .where((l) => ids.contains(l.id))
            .toList(growable: false);
      });
    } on ProviderNotFoundException {
      return const SizedBox.shrink();
    }
    if (assigned.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final label in assigned)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: parseHexColor(label.color).withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: parseHexColor(label.color),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    label.name,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: parseHexColor(label.color),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
