import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/draft_attachment.dart';
import 'package:mailisle/storage/client_storage.dart';
import 'package:mailisle/models.dart';

class MemoryStorage implements ClientStorage {
  final preferences = <String, String>{}, tokens = <String, String>{};
  final cacheEntries = <String, dynamic>{};
  final files = <String, List<DraftAttachment>>{};
  @override
  Future<String?> preference(String key) async => preferences[key];
  @override
  Future<void> setPreference(String key, String? value) async {
    if (value == null) {
      preferences.remove(key);
    } else {
      preferences[key] = value;
    }
  }

  @override
  Future<String?> token(String server) async => tokens[server];
  @override
  Future<void> setToken(String server, String? value) async {
    if (value == null) {
      tokens.remove(server);
    } else {
      tokens[server] = value;
    }
  }

  @override
  Future<dynamic> cached(String scope, String key) async =>
      cacheEntries['$scope|$key'];
  @override
  Future<Map<String, dynamic>> cachedEntries(
    String scope,
    List<String> keys,
  ) async => {
    for (final key in keys)
      if (cacheEntries.containsKey('$scope|$key'))
        key: cacheEntries['$scope|$key'],
  };
  @override
  Future<void> cache(String scope, String key, dynamic value) async {
    cacheEntries['$scope|$key'] = value;
  }

  @override
  Future<void> cacheConversations(
    String scope,
    List<ChatConversation> items, {
    String? etag,
  }) {
    final rows = items.map((item) => item.toJson()).toList();
    return cache(
      scope,
      conversationCacheKey,
      etag == null ? rows : {'items': rows, 'etag': etag},
    );
  }

  @override
  Future<List<DraftAttachment>> draftAttachments(
    String scope,
    String key,
  ) async => files['$scope|$key'] ?? [];
  @override
  Future<void> cacheDraft(
    String scope,
    String key,
    Json? value,
    List<DraftAttachment> attachments, {
    Set<String> replaceFiles = const {},
  }) async {
    await cache(scope, key, value);
    files['$scope|$key'] = List.of(attachments);
  }

  @override
  Future<void> clearScope(String scope) async {
    cacheEntries.removeWhere((key, value) => key.startsWith('$scope|'));
    files.removeWhere((key, value) => key.startsWith('$scope|'));
  }

  @override
  Future<void> clearAccount(String scope, String accountId) async {
    for (final key
        in cacheEntries.keys.where((k) => k.startsWith('$scope|')).toList()) {
      final value = cacheEntries[key];
      final items = key == '$scope|$conversationCacheKey' && value is Map
          ? value['items']
          : value;
      if (key.startsWith('$scope|inbox:$accountId:') ||
          (value is Map && value['accountId'] == accountId)) {
        cacheEntries.remove(key);
        files.remove(key);
      } else if (items is List) {
        cacheEntries[key] = items
            .where(
              (v) =>
                  v is! Map ||
                  (v['accountId'] != accountId &&
                      !(key == '$scope|accounts' && v['id'] == accountId)),
            )
            .toList();
      }
    }
  }
}

http.Response jsonResponse(dynamic data, [int status = 200]) => http.Response(
  jsonEncode({
    'code': status >= 400 ? status : 0,
    'data': data,
    'msg': status >= 400 ? '测试错误' : '',
  }),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

AppState testState({
  ClientStorage? storage,
  bool initialized = true,
  bool allowRegistration = false,
  bool withAccount = false,
  void Function()? onSystemStatus,
  Json Function()? onCapabilities,
  Future<http.Response> Function()? onAuthMe,
  String sendStatus = 'SENT',
  void Function(Json)? onSend,
  Future<void> Function()? beforeSend,
  List<Json>? conversationFixtures,
  List<Json>? accountFixtures,
  List<Json>? entryFixtures,
  Future<Json> Function(String)? onDiscover,
  void Function(Json)? onAccountSaved,
  void Function()? onAccountList,
  void Function()? onProviderList,
  List<int>? attachmentBytes,
  void Function(http.Request)? onAttachmentRequest,
  Future<http.Response> Function(http.Request)? onMailAction,
  Future<http.Response> Function()? onConversationList,
  Future<http.Response> Function(http.Request)? onConversationMessages,
  Future<http.Response> Function(http.Request)? onConversationBody,
  Future<http.Response> Function()? onConversationSeen,
  Future<http.Response> Function(http.Request)? onConversationRead,
  Future<http.Response> Function(Json)? onMarkAllRead,
  Future<http.Response> Function(http.Request)? onInboxMessage,
  Future<http.Response> Function(http.Request)? onInboxList,
  Future<http.Response> Function(http.Request)? onFolderList,
  Future<Json> Function()? onSyncReport,
  Future<Json> Function()? onSyncStatus,
  FutureOr<Json> Function(Json)? onHistory,
  http.Response Function(http.Request)? onMultipartSend,
  FutureOr<http.Response> Function(http.Request)? onDraftRequest,
  Future<http.Response> Function(http.Request)? onChanges,
}) => AppState(
  storage ?? MemoryStorage(),
  apiFactory: (url) => ApiClient(
    url,
    client: MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/conversations/seen') && request.method == 'POST') {
        return onMarkAllRead == null
            ? jsonResponse({'marked': 0, 'remaining': 0, 'failures': []})
            : onMarkAllRead(jsonDecode(request.body) as Json);
      }
      if (path.contains('/conversations/') &&
          path.endsWith('/seen') &&
          request.method == 'POST') {
        return onConversationRead == null
            ? jsonResponse({'marked': 0, 'remaining': 0, 'failures': []})
            : await onConversationRead(request);
      }
      if (path.contains('/conversations/') && path.endsWith('/seen')) {
        return onConversationSeen == null
            ? jsonResponse(true)
            : await onConversationSeen();
      }
      if (path.contains('/drafts') && onDraftRequest != null) {
        return onDraftRequest(request);
      }
      if (path.endsWith('/starred') ||
          path.endsWith('/pin') ||
          path.endsWith('/messages/triage-state') ||
          path.contains('/storage/cache') ||
          path.endsWith('/trash/preview') ||
          path.endsWith('/trash/empty') ||
          path.endsWith('/trash') ||
          path.endsWith('/archive') ||
          path.contains('/messages/undo/') ||
          path.endsWith('/spam') ||
          path.endsWith('/move') ||
          path.endsWith('/messages/batch') ||
          path.endsWith('/snooze') ||
          path.endsWith('/mute') ||
          path.endsWith('/unsubscribe') ||
          path.endsWith('/messages/search') ||
          path.contains('/saved-searches') ||
          path.contains('/scheduled-sends')) {
        if (onMailAction != null) return onMailAction(request);
        if (path.endsWith('/messages/batch')) {
          final body = jsonDecode(request.body) as Json;
          return jsonResponse({
            'succeeded': (body['ids'] as List? ?? []),
            'failed': [],
          });
        }
        if (path.endsWith('/messages/search')) {
          return jsonResponse([messageJson]);
        }
        if (path.endsWith('/unsubscribe')) {
          return jsonResponse({
            'performed': true,
            'method': 'ONE_CLICK_POST',
            'target': 'https://news.example.test/unsub',
            'message': '已按 RFC 8058 向发件方提交一键退订请求',
          });
        }
        if (path.endsWith('/scheduled-sends') && request.method == 'GET') {
          return jsonResponse([]);
        }
        if (path.endsWith('/saved-searches') && request.method == 'GET') {
          return jsonResponse([]);
        }
        if (path.endsWith('/scheduled-sends') && request.method == 'POST') {
          final body = jsonDecode(request.body) as Json;
          final msg = body['message'] as Json;
          return jsonResponse({
            'id': 'sched-1',
            'accountId': msg['accountId'],
            'from': msg['from'],
            'to': msg['to'],
            'subject': msg['subject'],
            'bodyPreview': msg['bodyText'],
            'sendAt': body['sendAt'],
            'status': 'SCHEDULED',
            'createdAt': 1700000000000,
          }, 201);
        }
        if (path.endsWith('/starred')) {
          return jsonResponse({
            ...messageJson,
            'starred': (jsonDecode(request.body) as Json)['starred'],
          });
        }
        return jsonResponse(true);
      }
      if (path.contains('/attachments/')) {
        onAttachmentRequest?.call(request);
        return http.Response.bytes(
          attachmentBytes ?? [],
          200,
          headers: {'content-type': 'image/png'},
        );
      }
      if (path.startsWith('/api/v1/messages/') && onInboxMessage != null) {
        return onInboxMessage(request);
      }
      if (path.endsWith('/translate')) {
        if (onMailAction != null) return onMailAction(request);
        final body = jsonDecode(request.body) as Json;
        return jsonResponse({
          'translatedSubject': body['subject'] ?? '',
          'translatedText': body['text'] ?? '',
          'detectedSourceLang': 'en',
          'targetLang': body['targetLang'] ?? 'zh-CN',
          'provider': 'google',
          'truncated': false,
        });
      }
      if (path.endsWith('/ai/summarize')) {
        if (onMailAction != null) return onMailAction(request);
        return jsonResponse({
          'summary': '邮件核心摘要',
          'keyPoints': ['要点一', '要点二'],
          'actionItems': ['周五前回复确认'],
          'provider': 'ai-gateway',
          'cached': false,
        });
      }
      if (path.endsWith('/ai/reply-draft')) {
        if (onMailAction != null) return onMailAction(request);
        return jsonResponse({
          'draftText': '您好，已收到并确认，感谢告知。',
          'provider': 'ai-gateway',
        });
      }
      if (path.endsWith('/contacts')) {
        if (onMailAction != null) return onMailAction(request);
        return jsonResponse([
          {
            'email': 'sender@example.test',
            'name': '测试发件人',
            'lastAt': 1700000000000,
            'messageCount': 3,
            'category': 'PEOPLE',
          },
        ]);
      }
      if (path.endsWith('/oauth/providers')) {
        return jsonResponse([
          {'id': 'google', 'name': 'Google / Gmail', 'configured': false},
          {
            'id': 'microsoft',
            'name': 'Microsoft / Outlook',
            'configured': false,
          },
        ]);
      }
      if (path.endsWith('/conversations/changes')) {
        if (onChanges != null) return onChanges(request);
        // Like a server without the change feed: clients keep periodic sync.
        return jsonResponse(null, 404);
      }
      if (path.endsWith('/conversations/sync')) {
        if (request.method == 'GET' && onSyncStatus != null) {
          return jsonResponse(await onSyncStatus());
        }
        if (onSyncReport != null) return jsonResponse(await onSyncReport());
        return jsonResponse({'failures': [], 'warnings': []});
      }
      if (path.endsWith('/conversations/history')) {
        return jsonResponse(
          await onHistory?.call(jsonDecode(request.body) as Json) ??
              {'messages': [], 'cursor': {}, 'more': false},
        );
      }
      if (path.endsWith('/conversations')) {
        if (onConversationList != null) return onConversationList();
        return jsonResponse(
          withAccount ? (conversationFixtures ?? [conversationJson]) : [],
        );
      }
      if (RegExp(r'/conversations/[^/]+$').hasMatch(path)) {
        if (onConversationMessages != null) {
          return onConversationMessages(request);
        }
        return jsonResponse(
          entryFixtures ?? [incomingEntryJson, outgoingEntryJson],
        );
      }
      if (RegExp(r'/conversations/[^/]+/messages/').hasMatch(path)) {
        if (onConversationBody != null) return onConversationBody(request);
        return jsonResponse(incomingDetailJson);
      }
      if (path.endsWith('/send') && request.method == 'POST') {
        if (request.headers['content-type']?.startsWith(
                  'multipart/form-data',
                ) ==
                true &&
            onMultipartSend != null) {
          return onMultipartSend(request);
        }
        final data = jsonDecode(request.body) as Json;
        onSend?.call(data);
        await beforeSend?.call();
        return jsonResponse({
          'requestId': data['requestId'],
          'status': sendStatus,
          'messageId': '<sent@test>',
          'sentCopySaved': false,
        }, sendStatus == 'SENT' ? 200 : 202);
      }
      if (path.contains('/send/')) {
        return jsonResponse({
          'status': sendStatus,
          'messageId': '<sent@test>',
          'sentCopySaved': false,
        });
      }
      if (path.endsWith('/system/status')) {
        onSystemStatus?.call();
        return jsonResponse({
          'initialized': initialized,
          'allowRegistration': allowRegistration,
        });
      }
      if (path.endsWith('/auth/me')) {
        return onAuthMe == null
            ? jsonResponse({'id': 'owner', 'username': 'tester'})
            : onAuthMe();
      }
      if (path.endsWith('/auth/login') || path.endsWith('/auth/setup')) {
        return jsonResponse({
          'token': 'test-session',
          'expiresAt': DateTime.now()
              .add(const Duration(days: 1))
              .millisecondsSinceEpoch,
          'owner': {'id': 'owner', 'username': 'tester'},
        });
      }
      if (path.endsWith('/providers/discover')) {
        final email = (jsonDecode(request.body) as Json)['email'] as String;
        if (onDiscover != null) return jsonResponse(await onDiscover(email));
        final id = email.endsWith('@qq.com')
            ? 'qq'
            : email.endsWith('@163.com')
            ? '163'
            : email.endsWith('@company.test')
            ? 'tencent_exmail'
            : 'custom';
        return jsonResponse({
          'provider': id == 'custom'
              ? null
              : providerFixtures.firstWhere((p) => p['id'] == id),
          'source': id == 'tencent_exmail' ? 'MX' : 'DOMAIN',
        });
      }
      if (path.endsWith('/accounts') && request.method == 'POST' ||
          path.contains('/accounts/account') && request.method == 'PUT') {
        final input = jsonDecode(request.body) as Json;
        onAccountSaved?.call(input);
        return jsonResponse({...accountJson, ...input, 'id': 'account'});
      }
      if (path.endsWith('/accounts')) {
        onAccountList?.call();
        return jsonResponse(
          withAccount ? accountFixtures ?? [accountJson] : [],
        );
      }
      if (path.endsWith('/providers')) {
        onProviderList?.call();
        return jsonResponse(providerFixtures);
      }
      if (path.endsWith('/messages')) {
        if (onInboxList != null) return onInboxList(request);
        return jsonResponse({
          'messages': withAccount ? [messageJson] : [],
          'failures': [],
        });
      }
      if (path.contains('/folders')) {
        if (request.method == 'POST') {
          final name = (jsonDecode(request.body) as Json)['name'] as String;
          return jsonResponse({
            'path': name,
            'name': name,
            'inTrash': false,
          }, 201);
        }
        if (request.method == 'DELETE') {
          return jsonResponse(true);
        }
        if (onFolderList != null) return onFolderList(request);
        return jsonResponse([
          {'path': 'INBOX', 'name': '收件箱'},
        ]);
      }
      if (path.endsWith('/system/capabilities')) {
        return jsonResponse(
          onCapabilities?.call() ?? {'jmap': false, 'interactiveOAuth': false},
        );
      }
      return jsonResponse(true);
    }),
  ),
)..homeMode = 'chat';
const accountJson = {
  'id': 'account',
  'name': '个人邮箱',
  'email': 'alice@example.test',
  'providerId': 'qq',
  'protocol': 'IMAP_SMTP',
  'imap': {'host': 'imap.qq.com', 'port': 993, 'security': 'TLS'},
  'smtp': {'host': 'smtp.qq.com', 'port': 465, 'security': 'TLS'},
  'username': 'alice@example.test',
  'authType': 'PASSWORD',
  'identities': [
    {'email': 'alice@example.test', 'name': 'Alice'},
  ],
  'hasSecret': true,
  'updatedAt': 1,
  'saveSentCopy': false,
};
const messageJson = {
  'id': 'opaque-id',
  'accountId': 'account',
  'accountName': '个人邮箱',
  'accountEmail': 'alice@example.test',
  'folder': 'INBOX',
  'subject': '跨平台邮件测试',
  'from': {'email': 'sender@example.test', 'name': '测试发件人'},
  'receivedAt': 1793745600000,
  'unread': true,
  'to': [
    {'email': 'alice@example.test', 'name': 'Alice'},
  ],
  'cc': [],
  'messageId': '<incoming@example.test>',
};
const conversationJson = {
  'id': 'chat',
  'accountId': 'account',
  'accountName': '个人邮箱',
  'accountEmail': 'alice@example.test',
  'participants': [
    {'email': 'sender@example.test', 'name': '测试发件人'},
  ],
  'title': '测试发件人',
  'lastSubject': '跨平台邮件测试',
  'lastAt': 1793745600000,
  'unreadCount': 1,
  'messageCount': 2,
  'blindCopy': false,
  'lastOutgoing': false,
};
const incomingDetailJson = {
  'contentVersion': mailContentVersion,
  'summary': messageJson,
  'to': [
    {'email': 'alice@example.test', 'name': 'Alice'},
  ],
  'cc': [],
  'bodyText': '收到的聊天消息',
  'bodyHtml': null,
  'attachments': [],
  'messageId': '<incoming@example.test>',
};
const outgoingSummaryJson = {
  'id': 'sent-id',
  'accountId': 'account',
  'accountName': '个人邮箱',
  'accountEmail': 'alice@example.test',
  'folder': 'Sent',
  'subject': 'Re: 跨平台邮件测试',
  'from': {'email': 'alice@example.test', 'name': 'Alice'},
  'receivedAt': 1793745610000,
  'unread': false,
  'to': [
    {'email': 'sender@example.test', 'name': '测试发件人'},
  ],
  'cc': [],
  'messageId': '<outgoing@example.test>',
  'outgoing': true,
};
const incomingEntryJson = {
  'id': 'incoming',
  'conversationId': 'chat',
  'summary': messageJson,
  'outgoing': false,
  'blindCopy': false,
  'detail': incomingDetailJson,
};
const outgoingEntryJson = {
  'id': 'outgoing',
  'conversationId': 'chat',
  'summary': outgoingSummaryJson,
  'outgoing': true,
  'blindCopy': false,
  'detail': {
    'summary': outgoingSummaryJson,
    'to': [
      {'email': 'sender@example.test', 'name': '测试发件人'},
    ],
    'cc': [],
    'contentVersion': mailContentVersion,
    'bodyText': '发出的聊天消息',
    'bodyHtml': null,
    'attachments': [],
    'messageId': '<outgoing@example.test>',
  },
};

const providerFixtures = [
  {
    'id': 'qq',
    'name': 'QQ 邮箱',
    'imap': {'host': 'imap.qq.com', 'port': 993, 'security': 'TLS'},
    'smtp': {'host': 'smtp.qq.com', 'port': 465, 'security': 'TLS'},
    'hint': '开启 IMAP 并使用授权码',
  },
  {
    'id': '163',
    'name': '网易 163',
    'imap': {'host': 'imap.163.com', 'port': 993, 'security': 'TLS'},
    'smtp': {'host': 'smtp.163.com', 'port': 465, 'security': 'TLS'},
    'hint': '开启 IMAP/SMTP 后使用授权码',
  },
  {
    'id': 'tencent_exmail',
    'name': '腾讯企业邮箱',
    'imap': {'host': 'imap.exmail.qq.com', 'port': 993, 'security': 'TLS'},
    'smtp': {'host': 'smtp.exmail.qq.com', 'port': 465, 'security': 'TLS'},
    'hint': '使用完整的企业邮箱地址和客户端授权码',
  },
  {
    'id': 'custom',
    'name': '其他邮箱',
    'imap': null,
    'smtp': null,
    'hint': '填写服务商提供的连接信息',
  },
  {
    'id': 'fastmail_jmap',
    'name': 'Fastmail · JMAP',
    'imap': null,
    'smtp': null,
    'protocol': 'JMAP',
    'jmapUrl': 'https://api.fastmail.com/jmap/session',
    'hint': '使用具有邮件读取及发送权限的 API 令牌',
  },
];
