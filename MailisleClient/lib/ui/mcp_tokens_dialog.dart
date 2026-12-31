import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../api_client.dart';
import '../app_state.dart';
import 'theme.dart';

Future<void> showMcpTokensDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const McpTokensDialog(),
);

class McpTokensDialog extends StatefulWidget {
  const McpTokensDialog({super.key});
  @override
  State<McpTokensDialog> createState() => _McpTokensDialogState();
}

class _McpTokensDialogState extends State<McpTokensDialog> {
  final _name = TextEditingController();
  final Set<String> _scopes = {'read', 'draft'};
  final Set<String> _allowedAccountIds = <String>{};
  List<Map<String, dynamic>> _tokens = const [];
  List<Map<String, dynamic>> _oauthGrants = const [];
  List<Map<String, dynamic>> _auditLogs = const [];
  String? _createdPlainToken;
  String? _error;
  String? _notice;
  bool _loading = true;
  bool _busy = false;
  bool _vscodeFormat = false;

  String _t(String zh, String en) =>
      trCode(context.read<AppState>().localeCode, zh, en);

  String get _mcpUrl {
    final base = context.read<AppState>().serverUrl.replaceAll(
      RegExp(r'/+$'),
      '',
    );
    return '$base/api/v1/mcp';
  }

  String get _authHeader =>
      'Bearer ${_createdPlainToken ?? 'YOUR_MAILISLE_API_TOKEN'}';

  String get _configJson {
    final obj = _vscodeFormat
        ? {
            'servers': {
              'mailisle': {
                'type': 'http',
                'url': _mcpUrl,
                'headers': {'Authorization': _authHeader},
              },
            },
          }
        : {
            'mcpServers': {
              'mailisle': {
                'url': _mcpUrl,
                'headers': {'Authorization': _authHeader},
              },
            },
          };
    return const JsonEncoder.withIndent('  ').convert(obj);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final api = context.read<AppState>().api;
      final raw = await api.request('GET', '/api-tokens');
      final rawGrants = await api.request('GET', '/oauth/mcp/grants').catchError((_) => const []);
      final rawAudit = await api.request('GET', '/api-tokens/audit?limit=25').catchError((_) => const []);
      if (!mounted) return;
      final list = (raw as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      final grants = (rawGrants as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      final logs = (rawAudit as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      setState(() {
        _tokens = list;
        _oauthGrants = grants;
        _auditLogs = logs;
      });
    } on ApiFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = _t('加载令牌失败', 'Failed to load tokens'));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _create() async {
    if (_busy || _scopes.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final name = _name.text.trim().isEmpty ? 'AI Assistant' : _name.text.trim();
      final res = await context.read<AppState>().api.request(
        'POST',
        '/api-tokens',
        body: {
          'name': name,
          'scopes': _scopes.toList(),
          if (_allowedAccountIds.isNotEmpty)
            'allowedAccountIds': _allowedAccountIds.toList(),
        },
      );
      if (!mounted) return;
      if (res is Map) {
        _createdPlainToken = res['plainToken'] as String?;
        _name.clear();
        _allowedAccountIds.clear();
        _notice = _t(
          'API 令牌已生成，请立即复制保存，关闭后不再显示。',
          'API token created. Copy it now — it will not be shown again.',
        );
      }
      await _load();
    } on ApiFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = _t('创建令牌失败', 'Failed to create token'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _revoke(String id) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await context.read<AppState>().api.request(
        'DELETE',
        '/api-tokens/${Uri.encodeComponent(id)}',
      );
      if (!mounted) return;
      _notice = _t('API 令牌已吊销。', 'API token revoked.');
      await _load();
    } on ApiFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = _t('吊销失败', 'Failed to revoke token'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _revokeOAuthGrant(String id) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await context.read<AppState>().api.request(
        'DELETE',
        '/oauth/mcp/grants/${Uri.encodeComponent(id)}',
      );
      if (!mounted) return;
      _notice = _t('已撤销该 OAuth 应用授权。', 'OAuth client access revoked.');
      await _load();
    } on ApiFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = _t('撤销失败', 'Failed to revoke OAuth grant'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _notice = _t('已复制$label', 'Copied $label'));
  }

  String _formatTime(dynamic raw) {
    if (raw is! num || raw <= 0) return _t('从未使用', 'Never');
    final dt = DateTime.fromMillisecondsSinceEpoch(raw.toInt()).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  String _formatAccountsScope(dynamic raw) {
    final ids = (raw as List? ?? const []).map((e) => e.toString()).where((e) => e.isNotEmpty).toList();
    if (ids.isEmpty) return _t('全部邮箱', 'All mailboxes');
    final accounts = context.read<AppState>().accounts;
    final names = ids.map((id) {
      for (final a in accounts) {
        if (a.id == id) return a.name;
      }
      return id.length > 8 ? id.substring(0, 8) : id;
    }).join('、');
    return _t('仅限：$names', 'Only: $names');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final connectedAccounts = context.watch<AppState>().accounts;
    final scopeMeta = [
      ('read', _t('只读', 'Read'), _t('查看收件箱、搜索、读正文', 'List, search, read bodies'), false),
      ('triage', _t('整理', 'Triage'), _t('已读、星标、归档、移废纸篓、标签', 'Read, star, archive, trash, labels'), false),
      ('draft', _t('起草草稿', 'Draft'), _t('写好草稿由你确认发送（推荐）', 'Save drafts for manual review'), false),
      ('send', _t('直接发信', 'Send'), _t('允许直接发信（默认关闭，谨慎）', 'Send directly without review'), true),
    ];

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 720),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _t('AI / MCP 接入', 'AI / MCP Access'),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _t(
                          '兼容 ChatGPT、Claude、Gemini / Antigravity、Cursor、VS Code、Codex、n8n、Dify 等任意标准 Remote MCP Agent。绝不暴露底层邮箱密码，永久禁止彻底删除。',
                          'Works with ChatGPT, Claude, Gemini / Antigravity, Cursor, VS Code, Codex, n8n, Dify, and any standard Remote MCP Agent. Never exposes mailbox passwords and always blocks permanent deletion.',
                        ),
                        style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 12),
                      if (_error != null)
                        Container(
                          width: double.infinity,
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: scheme.errorContainer.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _error!,
                            style: TextStyle(fontSize: 12, color: scheme.error),
                          ),
                        ),
                      if (_notice != null)
                        Container(
                          width: double.infinity,
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: scheme.primaryContainer.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _notice!,
                            style: TextStyle(fontSize: 12, color: scheme.primary),
                          ),
                        ),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLowest,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _t('MCP 服务地址（通用）', 'MCP Server URL (Universal)'),
                                        style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                                      ),
                                      SelectableText(
                                        _mcpUrl,
                                        style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                                      ),
                                    ],
                                  ),
                                ),
                                TextButton(
                                  onPressed: () => _copy(_mcpUrl, _t('地址', 'URL')),
                                  child: Text(_t('复制地址', 'Copy URL')),
                                ),
                              ],
                            ),
                            const Divider(height: 16),
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _t('认证头（ChatGPT / 表单接入）', 'Authorization Header (ChatGPT / Forms)'),
                                        style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                                      ),
                                      SelectableText(
                                        _authHeader,
                                        style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                                      ),
                                    ],
                                  ),
                                ),
                                TextButton(
                                  onPressed: () => _copy(_authHeader, _t('认证头', 'Header')),
                                  child: Text(_t('复制认证头', 'Copy Header')),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _t('创建分级权限令牌', 'Create Scoped API Token'),
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _name,
                        enabled: !_busy,
                        decoration: InputDecoration(
                          labelText: _t('令牌名称', 'Token Name'),
                          hintText: _t('例如 ChatGPT、Claude、Cursor', 'e.g. ChatGPT, Claude, Cursor'),
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final item in scopeMeta)
                            FilterChip(
                              selected: _scopes.contains(item.$1),
                              label: Text('${item.$2} · ${item.$3}'),
                              selectedColor: item.$4
                                  ? scheme.errorContainer
                                  : scheme.primaryContainer,
                              onSelected: _busy
                                  ? null
                                  : (sel) => setState(() {
                                        if (sel) {
                                          _scopes.add(item.$1);
                                        } else {
                                          _scopes.remove(item.$1);
                                        }
                                      }),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (connectedAccounts.length > 1) ...[
                        Text(
                          _t(
                            '邮箱范围隔离（可选，不选则允许全部邮箱）',
                            'Mailbox isolation (optional — leave empty for all mailboxes)',
                          ),
                          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final acc in connectedAccounts)
                              FilterChip(
                                selected: _allowedAccountIds.contains(acc.id),
                                label: Text('${acc.name} (${acc.email})'),
                                onSelected: _busy
                                    ? null
                                    : (sel) => setState(() {
                                          if (sel) {
                                            _allowedAccountIds.add(acc.id);
                                          } else {
                                            _allowedAccountIds.remove(acc.id);
                                          }
                                        }),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                      ],
                      FilledButton(
                        onPressed: _busy || _scopes.isEmpty ? null : _create,
                        child: Text(_t('生成 API 令牌', 'Generate API Token')),
                      ),
                      if (_createdPlainToken != null) ...[
                        const SizedBox(height: 12),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: scheme.primaryContainer.withValues(alpha: 0.35),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: scheme.primary.withValues(alpha: 0.4)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _t('新令牌（仅显示这一次）', 'New Token (shown once)'),
                                      style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        fontSize: 12,
                                        color: scheme.primary,
                                      ),
                                    ),
                                  ),
                                  TextButton(
                                    onPressed: () => _copy(
                                      _createdPlainToken!,
                                      _t('令牌', 'Token'),
                                    ),
                                    child: Text(_t('复制令牌', 'Copy Token')),
                                  ),
                                ],
                              ),
                              SelectableText(
                                _createdPlainToken!,
                                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _t('JSON 配置（IDE / 桌面 Agent）', 'JSON Config (IDE & Desktop Agents)'),
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          SegmentedButton<bool>(
                            segments: [
                              ButtonSegment(value: false, label: Text(_t('通用', 'Standard'))),
                              const ButtonSegment(value: true, label: Text('VS Code')),
                            ],
                            selected: {_vscodeFormat},
                            onSelectionChanged: (v) => setState(() => _vscodeFormat = v.first),
                            style: const ButtonStyle(visualDensity: VisualDensity.compact),
                          ),
                          const SizedBox(width: 6),
                          TextButton(
                            onPressed: () => _copy(_configJson, 'JSON'),
                            child: Text(_t('复制', 'Copy')),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLowest,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: SelectableText(
                          _configJson,
                          style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        '${_t('已创建的令牌', 'Active Tokens')} (${_tokens.length})',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      if (_loading)
                        const Padding(
                          padding: EdgeInsets.all(12),
                          child: Center(child: CircularProgressIndicator()),
                        )
                      else if (_tokens.isEmpty)
                        Text(
                          _t('暂未创建 API 令牌。', 'No API tokens yet.'),
                          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                        )
                      else
                        for (final tok in _tokens)
                          Card(
                            margin: const EdgeInsets.only(bottom: 8),
                            child: ListTile(
                              dense: true,
                              title: Text(
                                '${tok['name'] ?? ''}  (${tok['tokenPrefix'] ?? ''}…)',
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                '${(tok['scopes'] as List? ?? const []).join(', ')}  ·  ${_formatAccountsScope(tok['allowedAccountIds'])}\n${_t('最近使用：', 'Last used: ')}${_formatTime(tok['lastUsedAt'])}',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                              trailing: TextButton(
                                style: TextButton.styleFrom(foregroundColor: scheme.error),
                                onPressed: _busy ? null : () => _revoke(tok['id'] as String),
                                child: Text(_t('吊销', 'Revoke')),
                              ),
                            ),
                          ),
                      const SizedBox(height: 16),
                      Text(
                        '${_t('已授权的 OAuth AI 应用', 'Connected OAuth AI Apps')} (${_oauthGrants.length})',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 6),
                      if (_oauthGrants.isEmpty)
                        Text(
                          _t('暂未通过 OAuth 2.1 授权外部 AI 应用。', 'No OAuth 2.1 AI clients connected yet.'),
                          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                        )
                      else
                        for (final grant in _oauthGrants)
                          Card(
                            margin: const EdgeInsets.only(bottom: 8),
                            child: ListTile(
                              dense: true,
                              title: Text(
                                '${grant['clientName'] ?? ''}  (${grant['tokenPrefix'] ?? ''}…)',
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                '${(grant['scopes'] as List? ?? const []).join(', ')}  ·  ${_formatAccountsScope(grant['allowedAccountIds'])}\n${_t('最近使用：', 'Last used: ')}${_formatTime(grant['lastUsedAt'])}',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                              trailing: TextButton(
                                style: TextButton.styleFrom(foregroundColor: scheme.error),
                                onPressed: _busy ? null : () => _revokeOAuthGrant(grant['id'] as String),
                                child: Text(_t('撤销', 'Revoke')),
                              ),
                            ),
                          ),
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${_t('最近 AI 调用审计记录', 'Recent AI Activity')} (${_auditLogs.length})',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          TextButton(
                            onPressed: _loading ? null : _load,
                            child: Text(_t('刷新', 'Refresh')),
                          ),
                        ],
                      ),
                      if (_auditLogs.isEmpty)
                        Text(
                          _t('暂无 AI 工具调用记录。', 'No AI tool calls recorded yet.'),
                          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                        )
                      else
                        for (final entry in _auditLogs.take(15))
                          Card(
                            margin: const EdgeInsets.only(bottom: 6),
                            child: ListTile(
                              dense: true,
                              title: Text(
                                '${entry['toolName'] ?? ''} · ${entry['outcome'] ?? ''} (${entry['durationMs'] ?? 0}ms)',
                                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                '${entry['tokenName'] ?? ''}  ·  ${entry['summary'] ?? ''}\n${_formatTime(entry['createdAt'])}',
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
