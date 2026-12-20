import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import 'api_client.dart';
import 'draft_attachment.dart';
import 'mail_media.dart';
import 'models.dart';
import 'offline_outbox.dart';
import 'storage/client_storage.dart';

typedef _AccountRead = ({Object? result, String? etag});
typedef _StartupRefresh = ({Future<void> cache, Future<_AccountRead> accounts});
typedef _ConversationRow = ({Json data, ChatConversation conversation});
typedef _ConversationSnapshot = ({
  int version,
  Map<String, _ConversationRow> Function() rows,
  String? etag,
});
typedef _ConversationPublication = ({
  Future<void> cache,
  List<ChatConversation> list,
});
typedef _InboxRow = ({Json data, MailSummary summary});
typedef _ConversationBodyReader = ({
  ChatEntry entry,
  bool Function()? shouldLoad,
});

bool _sameJson(Object? previous, Object? current) {
  if (identical(previous, current)) return true;
  if (previous is List && current is List) {
    if (previous.length != current.length) return false;
    for (var i = 0; i < current.length; i++) {
      if (!_sameJson(previous[i], current[i])) return false;
    }
    return true;
  }
  if (previous is Map && current is Map) {
    if (previous.length != current.length) return false;
    for (final entry in current.entries) {
      final value = previous[entry.key];
      if (!_sameJson(value, entry.value) ||
          (value == null && !previous.containsKey(entry.key))) {
        return false;
      }
    }
    return true;
  }
  return previous is String && previous == current;
}

String defaultServerUrl() {
  const configured = String.fromEnvironment('MAILISLE_API_URL');
  if (configured.isNotEmpty) return configured;
  return kIsWeb ? Uri.base.origin : 'https://api.mailisle.com';
}

class AppState extends ChangeNotifier {
  AppState(
    this.storage, {
    ApiClient Function(String)? apiFactory,
    String? initialLocaleCode,
  }) : _apiFactory = apiFactory ?? ((url) => ApiClient(url)),
       localeCode = initialLocaleCode == 'en' ? 'en' : 'zh';
  final ClientStorage storage;
  final ApiClient Function(String) _apiFactory;
  late ApiClient api;
  bool starting = true,
      authenticated = false,
      initialized = true,
      allowRegistration = false,
      refreshing = false,
      offline = false;
  String serverUrl = defaultServerUrl(),
      username = '',
      ownerId = '',
      filter = '',
      folder = 'INBOX',
      localeCode,
      homeMode = 'mail';
  ThemeMode themeMode = ThemeMode.system;
  bool compactList = false;
  double readerFontScale = 1.0;
  String? error, selectedAccountId, selectedMessageId;
  List<MailAccount> accounts = [];
  int _accountMutationRevision = 0;
  final _accountSnapshots =
      Expando<({int version, String? payload, String? etag})>();
  List<MailSummary> messages = [];
  final _inboxSnapshots =
      Expando<
        ({
          int version,
          String key,
          Map<(String, String), _InboxRow>? rows,
          String? etag,
        })
      >();
  final _inboxFilters = Expando<Map<String, List<MailSummary>>>();
  final _inboxSearchText = Expando<String>();
  final _recentInboxes = <String, List<MailSummary>>{};
  List<ProviderPreset> providers = [];
  List<Json> folders = [];
  final _folderSnapshots =
      Expando<({int version, List<Json> folders, Stopwatch age})>();
  List<String> mailboxWarnings = [];
  List<ChatConversation> conversations = [];
  List<MailLabelView> labels = const [];
  Map<String, List<String>> labelAssignments = const {};
  Set<String> pinnedMessageIds = const {};
  Map<String, int> snoozedMessages = const {};
  List<MailRuleView> rules = const [];
  List<MailTemplateView> templates = const [];
  List<OfflineOutboxItem> offlineOutbox = const [];
  bool flushingOutbox = false;
  final _openingConversationReads =
      <String, ({Object operation, ChatConversation snapshot})>{};
  List<ChatConversation>? _visibleConversationSource, _visibleConversations;

  // Only the card is optimistic. Keep persisted unread counts authoritative.
  List<ChatConversation> get visibleConversations {
    if (_openingConversationReads.isEmpty) return conversations;
    if (identical(_visibleConversationSource, conversations) &&
        _visibleConversations != null) {
      return _visibleConversations!;
    }
    _visibleConversationSource = conversations;
    return _visibleConversations = [
      for (final conversation in conversations)
        if (_openingConversationReads[conversation.id] case final opening?
            when opening.snapshot.lastAt == conversation.lastAt &&
                opening.snapshot.messageCount == conversation.messageCount &&
                conversation.unreadCount <= opening.snapshot.unreadCount)
          ChatConversation.fromJson({
            ...conversation.toJson(),
            'unreadCount': 0,
            'unreadByAccount': <String,int>{},
          })
        else
          conversation,
    ];
  }

  final _conversationIndex = Expando<Map<String, ChatConversation>>();
  final _conversationSnapshots = Expando<_ConversationSnapshot>();
  bool syncingChats = false;
  // Only a sync the user asked for, or one filling an empty list, shows
  // progress. Periodic, pushed and resume refreshes stay silent.
  bool _syncWatched = false;
  bool get showsSyncProgress =>
      syncingChats && (_syncWatched || conversations.isEmpty);

  /// Shows progress for the sync already running, as if the user started it.
  void watchRunningSync() {
    if (!syncingChats || _syncWatched) return;
    _syncWatched = true;
    notifyListeners();
  }

  int syncRevision = 0;
  final _bodyQueues = <(int, String), Future<void>>{};
  final _conversationLoads =
      <
        (int, String, String),
        ({
          Future<MailDetail> future,
          Completer<MailDetail> replacement,
          Completer<void> abort,
          List<_ConversationBodyReader> readers,
        })
      >{};
  ({String id, Completer<void> abort, Future<MailDetail> future})? _messageLoad;
  final _messagePreviews =
      <(String, String), ({MailDetail detail, String? etag})>{};
  final _prefetchedPreviews =
      <(String, String), ({MailDetail detail, String? etag})>{};
  Future<void>? _prefetchTask;
  final _conversationPreviews =
      <String, ({List<ChatEntry> entries, String? etag, bool unreadOnly})>{};
  final _timelinePreviewRows = Expando<Map<(String, String), ChatEntry>>();
  final _timelineEntryData = Expando<Json>();
  ({String id, Object revision})? _conversationStarUpdate;
  final _pendingConversationMailActions = <String>{};
  static const _conversationBodyPreviewLimit = 4;
  final _conversationBodyPreviews = Map<ChatEntry, MailDetail>.identity();
  final _detailsWithSummary = Expando<MailDetail>();
  final _seenTasks = <(int, String), Future<void>>{};
  final _queuedConversationReads =
      <(int, String), List<_ConversationBodyReader>>{};
  final _pendingConversationReads = <(int, String)>{};
  final _mediaSessions = Expando<({int version, MailMediaSession session})>();
  final _attachmentRequests =
      <
        ({int version, String accountId, String messageId, String part}),
        MailAttachmentRequest
      >{};
  int _generation = 0;
  int _confirmedInbox = 0, _confirmedConversations = 0;
  ({
    String key,
    bool showCached,
    Completer<void> abort,
    Future<void> future,
    Map<(String, String), bool> readUpdates,
  })?
  _inboxLoad;
  ({Completer<void> abort, Future<List<Json>> future})? _folderLoad;
  int _mailboxSelection = 0;
  int _sessionVersion = 0;
  int? _presetsVersion, _loadingPresetsVersion;
  int? _legacyReadVersion;
  Future<bool>? _legacyReadCheck;
  String? _verifiedLoginServer;
  int _conversationListRequest = 0, _readCountRevision = 0;
  int _conversationRefresh = 0;
  int _conversationCacheRevision = 0;
  Future<void> _conversationCacheWrites = Future.value();
  Completer<void>? _conversationListAbort;
  Future<void>? _refreshTask;
  Future<void>? _readCountTask;
  final _sessionRequestAborts = <Completer<void>, String?>{};
  int get sessionVersion => _sessionVersion;
  String get scope => '$serverUrl|$ownerId';
  String get inboxKey => 'inbox:${selectedAccountId ?? "all"}:$folder';
  bool isTrashMessage(MailSummary summary) =>
      summary.inTrash &&
      selectedAccountId == summary.accountId &&
      inTrashFolder;
  bool get inTrashFolder =>
      selectedAccountId != null &&
      folders.any((item) => item['path'] == folder && item['inTrash'] == true);
  String get title => selectedAccountId == null
      ? (localeCode == 'en' ? 'Unified Inbox' : '统一收件箱')
      : folder == 'INBOX'
      ? (localeCode == 'en' ? 'Inbox' : '收件箱')
      : folder;
  List<MailSummary> get visibleMessages {
    final q = filter.trim().toLowerCase();
    final entries = messages;
    if (q.isEmpty) return entries;
    final filters = _inboxFilters[entries] ??= {};
    final cached = filters.remove(q);
    if (cached != null) {
      filters[q] = cached;
      return cached;
    }
    var candidates = entries;
    for (final previous in filters.entries) {
      if (q.contains(previous.key) &&
          previous.value.length <= candidates.length) {
        candidates = previous.value;
      }
    }
    final matches = List<MailSummary>.unmodifiable(
      candidates.where((message) {
        final text = _inboxSearchText[message] ??= [
          message.subject,
          message.from.name,
          message.from.email,
          message.accountName,
          for (final person in message.to) ...[person.name, person.email],
          for (final person in message.cc) ...[person.name, person.email],
        ].join(' ').toLowerCase();
        return text.contains(q);
      }),
    );
    filters[q] = matches;
    // Keep recent queries for backspacing without retaining every keystroke.
    if (filters.length > 3) filters.remove(filters.keys.first);
    return matches;
  }

  MailAccount? account(String id) =>
      accounts.where((a) => a.id == id).firstOrNull;

  ChatConversation? conversation(String id) {
    final entries = conversations;
    final byId = _conversationIndex[entries] ??= {
      for (final entry in entries.reversed) entry.id: entry,
    };
    return byId[id];
  }

  MailMediaSession mediaSession(MailDetail mail, {MailDetail? previousMail}) {
    final version = _sessionVersion;
    final saved = _mediaSessions[mail];
    if (saved != null && saved.version == version) return saved.session;
    final previous = previousMail == null ? null : _mediaSessions[previousMail];
    final previousSession = previous != null && previous.version == version
        ? previous.session
        : null;
    if (previousSession != null && previousSession.matchesMedia(mail)) {
      _mediaSessions[mail] = previous;
      return previousSession;
    }
    final client = api;
    void checkSession() {
      if (!authenticated || version != _sessionVersion) {
        throw const ApiFailure('登录状态已改变');
      }
    }

    final session = MailMediaSession.withAttachmentRequests(mail, (file) {
      final messageId = file.downloadMessageId ?? mail.summary.id;
      final key = (
        version: version,
        accountId: mail.summary.accountId,
        messageId: messageId,
        part: file.part,
      );
      final existing = _attachmentRequests[key];
      if (existing != null && !existing.cancelled) return existing;
      late final MailAttachmentRequest request;
      request = MailAttachmentRequest(
        (abort) =>
            Future.sync(() {
              checkSession();
              return client.attachment(
                messageId,
                file.part,
                abortTrigger: abort,
                rejectFileSize: (size) => request.rejectPreviewSize(size),
              );
            }).whenComplete(() {
              if (identical(_attachmentRequests[key], request)) {
                _attachmentRequests.remove(key);
              }
              checkSession();
            }),
      );
      _attachmentRequests[key] = request;
      return request;
    }, (uri) async {
      final host = uri.host.toLowerCase();
      final skipProxy =
          !authenticated ||
          client.token == null ||
          host.isEmpty ||
          host.endsWith('.invalid') ||
          host.endsWith('.test') ||
          host == 'localhost';
      if (!skipProxy) {
        try {
          return await client.downloadFile(
            '/media/proxy',
            query: {'url': uri.toString()},
          );
        } catch (_) {
          // Fall back to direct public fetch if server proxy is unavailable.
        }
      }
      return fetchPublicMailImage(uri, Completer<void>().future);
    });
    if (previousSession != null) {
      session.reusePreviewsFrom(previousSession);
    }
    _mediaSessions[mail] = (version: version, session: session);
    return session;
  }

  Future<void> start() async {
    try {
      serverUrl = await storage.preference('serverUrl') ?? defaultServerUrl();
      api = _apiFactory(serverUrl);
      final session = await Future.wait([
        storage.token(serverUrl),
        storage.preference('owner:$serverUrl'),
        storage.preference('ui_theme'),
        storage.preference('ui_locale'),
        storage.preference('ui_home_mode'),
        storage.preference('ui_compact_list'),
        storage.preference('ui_reader_font_scale'),
      ]);
      themeMode = switch (session[2]) {
        'dark' => ThemeMode.dark,
        'light' => ThemeMode.light,
        _ => ThemeMode.system,
      };
      if (session[3] == 'en' || session[3] == 'zh') {
        localeCode = session[3]!;
      }
      if (session[4] == 'mail' || session[4] == 'chat') {
        homeMode = session[4]!;
      }
      compactList = session[5] == '1' || session[5] == 'true';
      final savedFontScale = double.tryParse(session[6] ?? '');
      if (savedFontScale != null) {
        readerFontScale = savedFontScale.clamp(0.85, 1.4);
      }
      api.token = session[0];
      final savedOwner = session[1];
      if (api.token != null && savedOwner != null) {
        final saved = jsonDecode(savedOwner) as Json;
        if ((saved['expiresAt'] as int) >
            DateTime.now().millisecondsSinceEpoch) {
          username = saved['username'];
          ownerId = saved['id'];
          authenticated = true;
        } else {
          await storage.setToken(serverUrl, null);
          api.token = null;
        }
      }
      if (authenticated) {
        final version = _sessionVersion;
        final cache = _readAccountCache();
        final mailFirst = homeMode == 'mail';
        if (mailFirst) {
          // Instant local-first startup in mail mode: show cached inbox immediately
          // while /auth/me and /accounts verify in parallel (401 still logs out).
          unawaited(_publishAccountCache(cache));
        }
        final verification = api.request('GET', '/auth/me');
        final accountAbort = Completer<void>();
        final accountRequest = _requestAccounts(
          api,
          abortTrigger: accountAbort.future,
        )..ignore();
        try {
          final Json owner;
          try {
            owner = await verification as Json;
          } catch (error) {
            // The cached view is still useful when the server is unreachable.
            if (error is! ApiFailure || error.status != 401) await cache;
            rethrow;
          }
          if (!authenticated || version != _sessionVersion) return;
          if (owner['id'] != ownerId) {
            throw const ApiFailure('登录状态已改变', 401);
          }
          if (owner['expiresAt'] is int) {
            unawaited(
              storage
                  .setPreference(
                    'owner:$serverUrl',
                    jsonEncode({
                      'id': owner['id'],
                      'username': owner['username'],
                      'expiresAt': owner['expiresAt'],
                    }),
                  )
                  .catchError((Object _) {}),
            );
          }
          initialized = true;
          await _startRefresh(
            sync: true,
            startup: (
              accounts: accountRequest,
              cache: _publishAccountCache(cache),
            ),
          );
        } finally {
          accountAbort.complete();
        }
      } else {
        final status = await _serverStatus(api);
        initialized = status.initialized;
        allowRegistration = status.allowRegistration;
      }
    } catch (e) {
      error = e.toString();
      offline = true;
      if (e is ApiFailure && e.status == 401) {
        final savedSession = authenticated;
        await logout(remote: false);
        if (savedSession) {
          try {
            final status = await _serverStatus(api);
            initialized = status.initialized;
            allowRegistration = status.allowRegistration;
          } catch (_) {
            // Keep the original session error if the setup status is unavailable.
          }
        }
      }
    } finally {
      starting = false;
      notifyListeners();
    }
  }

  Future<({bool initialized, bool allowRegistration})> _serverStatus(
    ApiClient client,
  ) async {
    if (_verifiedLoginServer == client.baseUrl) _verifiedLoginServer = null;
    final status = await client.request('GET', '/system/status') as Json;
    final ready = status['initialized'] as bool? ?? true;
    final canRegister = status['allowRegistration'] == true;
    if (ready || canRegister) _verifiedLoginServer = client.baseUrl;
    return (initialized: ready, allowRegistration: canRegister);
  }

  bool canReuseLoginServer(String value) {
    final normalized = normalizeServerUrl(value);
    return (initialized || allowRegistration) &&
        !offline &&
        api.baseUrl == normalized &&
        _verifiedLoginServer == normalized;
  }

  Future<void>? _statusCheckTask;

  Future<void> ensureServerStatus() {
    if (authenticated || starting || canReuseLoginServer(serverUrl)) {
      return Future<void>.value();
    }
    return _statusCheckTask ??= () async {
      final client = api;
      final currentServer = serverUrl;
      try {
        final status = await _serverStatus(client);
        if (authenticated || serverUrl != currentServer) return;
        initialized = status.initialized;
        allowRegistration = status.allowRegistration;
        offline = false;
        notifyListeners();
      } catch (_) {
        // Keep current login form state if server status is temporarily unreachable.
      } finally {
        _statusCheckTask = null;
      }
    }();
  }

  Future<void> connect(String value) async {
    final normalized = normalizeServerUrl(value);
    final next = _apiFactory(normalized);
    final ({bool initialized, bool allowRegistration}) statusOnServer;
    try {
      statusOnServer = await _serverStatus(next);
    } catch (_) {
      next.close();
      rethrow;
    }
    _invalidateSessionReads();
    _refreshTask = null;
    _readCountTask = null;
    _generation++;
    syncingChats = false;
    _syncWatched = false;
    api.close();
    api = next;
    serverUrl = normalized;
    initialized = statusOnServer.initialized;
    allowRegistration = statusOnServer.allowRegistration;
    await storage.setPreference('serverUrl', serverUrl);
    error = null;
    offline = false;
    notifyListeners();
  }

  Future<void> authenticate(
    String name,
    String password, {
    String? setupToken,
  }) async {
    final data = await api.request(
      'POST',
      initialized ? '/auth/login' : '/auth/setup',
      body: {
        'username': name.trim(),
        'password': password,
        if (!initialized) 'setupToken': setupToken ?? '',
      },
    ) as Json;
    await _applyAuthResult(data);
  }

  Future<void> register(String name, String password) async {
    final data = await api.request(
      'POST',
      '/auth/register',
      body: {'username': name.trim(), 'password': password},
    ) as Json;
    await _applyAuthResult(data);
  }

  Future<void> _applyAuthResult(Json data) async {
    final owner = data['owner'] as Json;
    _invalidateSessionReads();
    _readCountTask = null;
    syncingChats = false;
    _syncWatched = false;
    api.token = data['token'];
    username = owner['username'];
    ownerId = owner['id'];
    await storage.setToken(serverUrl, api.token);
    await storage.setPreference(
      'owner:$serverUrl',
      jsonEncode({...owner, 'expiresAt': data['expiresAt']}),
    );
    authenticated = true;
    initialized = true;
    error = null;
    offline = false;
    final cache = _publishAccountCache(_readAccountCache(), allowEmpty: true);
    await _startRefresh(
      sync: true,
      startup: (accounts: _requestAccounts(api), cache: cache),
    );
  }

  Future<void> _publishAccountCache(
    Future<void> cache, {
    bool allowEmpty = false,
  }) async {
    final version = _sessionVersion;
    await cache;
    if (authenticated &&
        version == _sessionVersion &&
        (allowEmpty || accounts.isNotEmpty)) {
      starting = false;
      notifyListeners();
    }
  }

  Future<void> _readAccountCache() async {
    final version = _sessionVersion;
    final initialAccounts = accounts,
        initialConversations = conversations,
        initialMessages = messages;
    final preloadInbox = homeMode == 'mail';
    final keys = [
      'accounts',
      conversationCacheKey,
      if (preloadInbox) 'inbox:all:INBOX',
    ];
    final entries = await storage
        .cachedEntries(scope, keys)
        .catchError((Object _) => <String, dynamic>{});
    if (version != _sessionVersion) return;
    List<T>? decode<T>(Object? data, T Function(Json) fromJson) {
      if (data is! List) return null;
      try {
        return List<T>.unmodifiable(data.map((item) => fromJson(item as Json)));
      } catch (_) {
        return null;
      }
    }

    // A live response may have arrived while the cache was being read.
    final useCachedAccounts = identical(accounts, initialAccounts);
    if (useCachedAccounts) {
      final saved = decode(entries['accounts'], MailAccount.fromJson);
      accounts = saved ?? [];
      if (saved != null) {
        _accountSnapshots[accounts] = (
          version: version,
          payload: null,
          etag: null,
        );
      }
      if (!preloadInbox) messages = [];
    }
    if (preloadInbox && identical(messages, initialMessages)) {
      final savedInbox = decode(entries['inbox:all:INBOX'], MailSummary.fromJson);
      if (savedInbox != null && savedInbox.isNotEmpty) {
        messages = savedInbox;
        unawaited(_warmDiskBodies(scope, version, savedInbox.take(10).toList()));
      }
    }
    if (!identical(conversations, initialConversations)) return;
    final cached = entries[conversationCacheKey];
    final cachedItems = cached is Map ? cached['items'] : cached;
    final chats = decode(cachedItems, ChatConversation.fromJson);
    if (!useCachedAccounts && chats != null) {
      final ids = accounts.map((account) => account.id).toSet();
      final active = chats
          .where((chat) => chat.accountIds.any(ids.contains))
          .toList();
      if (active.length != chats.length) {
        conversations = List.unmodifiable(active);
        return;
      }
    }
    conversations = chats ?? [];
    if (chats != null) {
      final items = (cachedItems as List).cast<Json>();
      final validator = cached is Map ? cached['etag'] : null;
      // A 304 can keep the cached list without indexing its rows.
      late final rows = {
        for (final (index, chat) in chats.indexed)
          chat.id: (data: items[index], conversation: chat),
      };
      _conversationSnapshots[chats] = (
        version: version,
        rows: () => rows,
        etag: validator is String ? _conversationETag(validator) : null,
      );
    }
  }

  List<MailSummary> _decodeInbox(dynamic value) =>
      (value as List?)?.map((e) => MailSummary.fromJson(e)).toList() ?? [];

  Future<List<MailSummary>?> _cachedInbox(String scope, String key) async {
    try {
      return _decodeInbox(await storage.cached(scope, key));
    } catch (_) {
      return null;
    }
  }

  Future<void> refresh({
    bool sync = true,
    bool force = false,
    bool watched = false,
  }) {
    if (!authenticated) return Future.value();
    if (watched) {
      _syncWatched = true;
      if (syncingChats) notifyListeners();
    }
    if (_refreshTask != null) {
      if (!force) return _refreshTask!;
      final version = _sessionVersion;
      return _refreshTask!.then((_) {
        if (authenticated && version == _sessionVersion) {
          return refresh(sync: sync);
        }
      });
    }
    return _startRefresh(sync: sync);
  }

  Future<void> _startRefresh({required bool sync, _StartupRefresh? startup}) {
    late final Future<void> task;
    task = _refresh(sync: sync, startup: startup).whenComplete(() {
      if (identical(_refreshTask, task)) _refreshTask = null;
      // A requested refresh that never reached a sync must not mark the next one.
      if (!syncingChats) _syncWatched = false;
    });
    _refreshTask = task;
    return task;
  }

  Future<_AccountRead> _requestAccounts(
    ApiClient client, {
    String? ifNoneMatch,
    Future<void>? abortTrigger,
  }) async {
    String? etag;
    final result = await _sessionRequest(
      (abort) => client.request(
        'GET',
        '/accounts',
        ifNoneMatch: ifNoneMatch,
        abortTrigger: abort,
        onETag: (value) {
          if (value?.startsWith('W/"mailisle-accounts-') == true) etag = value;
        },
      ),
      abortTrigger: abortTrigger,
    );
    return (result: result, etag: etag);
  }

  Future<void> _refresh({required bool sync, _StartupRefresh? startup}) async {
    final version = _sessionVersion, currentScope = scope;
    final accountRevision = _accountMutationRevision;
    final client = api;
    bool current() => authenticated && version == _sessionVersion;
    try {
      final known = _accountSnapshots[accounts];
      final request =
          startup?.accounts ??
          _requestAccounts(
            client,
            ifNoneMatch: known?.version == version ? known?.etag : null,
          );
      final (:result, :etag) = await request;
      if (!current() || accountRevision != _accountMutationRevision) return;
      final data = identical(result, ApiClient.notModified)
          ? null
          : result as List;
      final snapshot = data == null
          ? null
          : (version: version, payload: jsonEncode(data), etag: etag);
      final previous = _accountSnapshots[accounts];
      final sameResponse =
          snapshot == null ||
          (previous?.version == version &&
              previous?.payload == snapshot.payload);
      final fetched = sameResponse
          ? accounts
          : List<MailAccount>.unmodifiable(
              data!.map((e) => MailAccount.fromJson(e)),
            );
      final cacheData = sameResponse
          ? null
          : fetched.map((a) => a.toJson()).toList();
      // The disk cache contains client fields only, unlike the full API response.
      final unchanged =
          sameResponse ||
          (previous?.version == version &&
              previous?.payload == null &&
              jsonEncode(cacheData) ==
                  jsonEncode(accounts.map((a) => a.toJson()).toList()));
      final next = unchanged ? accounts : fetched;
      final accountIds = next.map((a) => a.id).toSet();
      final removed = accounts
          .where((a) => !accountIds.contains(a.id))
          .map((a) => a.id)
          .toList();
      final cleanup = removed.isEmpty
          ? null
          : Future.wait([
              for (final id in removed)
                _clearAccountCache(currentScope, id, version),
            ]);
      if (removed.isNotEmpty) _conversationPreviews.clear();
      accounts = next;
      for (final id in removed) {
        _cancelAccountRequests(id);
      }
      if (unchanged && snapshot != null) _accountSnapshots[next] = snapshot;
      _messagePreviews.removeWhere((key, _) => !accountIds.contains(key.$1));
      _prefetchedPreviews.removeWhere((key, _) => !accountIds.contains(key.$1));
      _conversationBodyPreviews.removeWhere(
        (entry, _) => !accountIds.contains(entry.summary.accountId),
      );
      bool activeMessage(MailSummary mail) =>
          accountIds.contains(mail.accountId);
      bool activeConversation(ChatConversation chat) =>
          chat.accountIds.any(accountIds.contains);
      if (!messages.every(activeMessage)) {
        messages = messages.where(activeMessage).toList();
      }
      if (!conversations.every(activeConversation)) {
        conversations = conversations.where(activeConversation).toList();
      }
      final selectedId = selectedAccountId;
      if (selectedId != null && !accountIds.contains(selectedId)) {
        _cancelAccountRequests(selectedId);
      }
      starting = false;
      notifyListeners();
      if (cleanup != null) await cleanup;
      if (!current()) return;
      await Future.wait([
        loadConversations(sync: sync),
        if (!unchanged)
          storage.cache(currentScope, 'accounts', cacheData!).then((_) {
            _accountSnapshots[next] = snapshot;
          }),
      ]);
    } catch (e) {
      if (current() &&
          startup != null &&
          starting &&
          (e is! ApiFailure || e.status != 401)) {
        await startup.cache;
      }
      if (current()) await reportFailure(e);
    }
    if (current()) notifyListeners();
  }

  Future<void> loadProviderPresets() async {
    final version = _sessionVersion;
    if (!authenticated ||
        _loadingPresetsVersion == version ||
        _presetsVersion == version) {
      return;
    }
    _loadingPresetsVersion = version;
    try {
      final data = await api.request('GET', '/providers') as List;
      if (!authenticated || version != _sessionVersion) return;
      providers = data.map((e) => ProviderPreset.fromJson(e)).toList();
      _presetsVersion = version;
      notifyListeners();
    } catch (_) {
      // These presets only assist account setup. Keep the last usable list.
    } finally {
      if (_loadingPresetsVersion == version) _loadingPresetsVersion = null;
    }
  }

  Future<void> selectMailbox(
    String? id, [
    String selectedFolder = 'INBOX',
  ]) async {
    if (!authenticated) return;
    final version = _sessionVersion, selection = ++_mailboxSelection;
    final previousKey = inboxKey;
    final changingAccount = selectedAccountId != id;
    final target = id == null ? null : account(id);
    final knownFolders = target == null ? null : _folderSnapshots[target];
    bool current() =>
        authenticated &&
        version == _sessionVersion &&
        selection == _mailboxSelection &&
        selectedAccountId == id;
    if (changingAccount) {
      _cancelFolderRequest();
      folders = knownFolders?.version == version ? knownFolders!.folders : [];
    }
    selectedAccountId = id;
    folder = selectedFolder;
    filter = '';
    final nextKey = inboxKey;
    if (nextKey != previousKey) {
      cancelMessageLoad();
      selectedMessageId = null;
      final saved = _recentInboxes.remove(nextKey);
      final displayed = _inboxSnapshots[messages];
      if (displayed?.version == version && displayed?.key == previousKey) {
        _recentInboxes.remove(previousKey);
        _recentInboxes[previousKey] = messages;
        if (_recentInboxes.length > 2) {
          _recentInboxes.remove(_recentInboxes.keys.first);
        }
      }
      final snapshot = saved == null ? null : _inboxSnapshots[saved];
      messages =
          saved != null &&
              snapshot?.version == version &&
              snapshot?.key == nextKey &&
              saved.every((mail) => account(mail.accountId) != null)
          ? saved
          : [];
    }
    final inbox = loadInbox(
      showCached: true,
      cached: selectedFolder.toUpperCase() == 'INBOX',
    );
    Object? folderFailure;
    try {
      if (!current() || id == null) return;
      final reselectingInbox =
          selectedFolder == 'INBOX' && nextKey == previousKey;
      if (!reselectingInbox &&
          knownFolders != null &&
          knownFolders.version == version &&
          _folderLoad == null &&
          (!changingAccount ||
              knownFolders.age.elapsed < const Duration(seconds: 30))) {
        return;
      }
      final result = await _loadFolders(id);
      if (!current()) return;
      folders = result;
      if (target != null) {
        _folderSnapshots[target] = (
          version: version,
          folders: result,
          age: Stopwatch()..start(),
        );
      }
      notifyListeners();
    } catch (e) {
      folderFailure = e;
    } finally {
      await inbox;
    }
    if (folderFailure != null && current()) await reportFailure(folderFailure);
  }

  void closeMailView() {
    _generation++;
    _mailboxSelection++;
    _cancelMailboxRequests(clearPreviews: false);
    for (final preview in _messagePreviews.values) {
      _mediaSessions[preview.detail] = null;
    }
    // The closing view can keep its last frame during the exit transition.
    refreshing = false;
  }

  Future<List<Json>> _loadFolders(String id) {
    final pending = _folderLoad;
    if (pending != null) return pending.future;
    final abort = Completer<void>();
    final future = api
        .request('GET', '/accounts/$id/folders', abortTrigger: abort.future)
        .then((data) => (data as List).cast<Json>())
        .whenComplete(() {
          if (identical(_folderLoad?.abort, abort)) _folderLoad = null;
        });
    _folderLoad = (abort: abort, future: future);
    return future;
  }

  void _cancelFolderRequest() {
    final pending = _folderLoad;
    _folderLoad = null;
    pending?.abort.complete();
  }

  void _cancelMailboxRequests({bool clearPreviews = true}) {
    _cancelInboxRequest();
    _cancelFolderRequest();
    cancelMessageLoad();
    if (clearPreviews) {
      _recentInboxes.clear();
      _messagePreviews.clear();
    }
  }

  void _invalidateSessionReads() {
    _sessionVersion++;
    _openingConversationReads.clear();
    _visibleConversations = null;
    _legacyReadCheck = null;
    for (final abort in _sessionRequestAborts.keys) {
      abort.complete();
    }
    _sessionRequestAborts.clear();
    _cancelMailboxRequests();
    _cancelAttachmentRequests();
    _conversationPreviews.clear();
    _conversationStarUpdate = null;
    _pendingConversationMailActions.clear();
    _conversationBodyPreviews.clear();
    for (final request in _conversationLoads.values) {
      if (!request.abort.isCompleted) request.abort.complete();
    }
    _conversationLoads.clear();
    _queuedConversationReads.clear();
    _bodyQueues.clear();
  }

  void _cancelAccountRequests(String id) {
    if (_inboxLoad != null &&
        (selectedAccountId == null || selectedAccountId == id)) {
      // An in-flight unified inbox can still include the removed mailbox.
      _generation++;
      _cancelInboxRequest();
      refreshing = false;
    }
    if (selectedAccountId == id) {
      _cancelFolderRequest();
      cancelMessageLoad();
      selectedMessageId = null;
      selectedAccountId = null;
      folder = 'INBOX';
      folders = [];
    }
    _recentInboxes.removeWhere(
      (key, rows) =>
          key.startsWith('inbox:$id:') ||
          rows.any((mail) => mail.accountId == id),
    );
    _sessionRequestAborts.removeWhere((abort, accountId) {
      if (accountId != id) return false;
      abort.complete();
      return true;
    });
    _cancelAttachmentRequests(accountId: id);
    for (final request in _conversationLoads.values) {
      if (!request.abort.isCompleted &&
          request.readers.first.entry.summary.accountId == id) {
        request.abort.complete();
      }
    }
  }

  Future<T> _sessionRequest<T>(
    Future<T> Function(Future<void>) send, {
    Future<void>? abortTrigger,
    String? accountId,
  }) async {
    final abort = Completer<void>();
    _sessionRequestAborts[abort] = accountId;
    try {
      return await send(
        abortTrigger == null
            ? abort.future
            : Future.any<void>([abort.future, abortTrigger]),
      );
    } finally {
      _sessionRequestAborts.remove(abort);
    }
  }

  /// Long-polls the server's change feed. Returns once mail or accounts
  /// change after [after] (or after the server's wait ends) with the current
  /// revision and whether every mailbox has server-side monitoring.
  /// Returns null when signed out or the server has no change feed.
  Future<({int revision, bool live, bool fastPolling, Json? delta})?> waitForChanges(
    int? after, {
    Future<void>? abortTrigger,
  }) async {
    if (!authenticated) return null;
    final client = api;
    try {
      final data = await _sessionRequest(
        (abort) => client.request(
          'GET',
          '/conversations/changes',
          query: {if (after != null) 'after': '$after', 'delta': 'true'},
          timeout: const Duration(seconds: 40),
          abortTrigger: abort,
        ),
        abortTrigger: abortTrigger,
      ) as Json;
      return (
        revision: (data['revision'] as num).toInt(),
        live: data['live'] == true,
        fastPolling: data['fastPolling'] == true,
        delta: data['updated'] is List && data['removed'] is List && data['reset'] != true
            ? data
            : null,
      );
    } on ApiFailure catch (error) {
      // An older server without the feed keeps periodic sync only.
      if (error.status == 404 || error.status == 501) return null;
      rethrow;
    }
  }

  // Ordinary refreshes keep the last good cache on network failure. A long poll
  // must not acknowledge its revision until the associated reads succeeded.
  Future<void> refreshChangedConversations(Json? delta) async {
    if (applyConversationChanges(delta)) return;
    final previous = _conversationListRequest, version = _sessionVersion;
    await refresh(sync: false, force: true);
    if (authenticated && version == _sessionVersion &&
        _confirmedConversations <= previous) {
      throw const ApiFailure('会话变更尚未同步');
    }
  }

  Future<void> refreshChangedInbox() async {
    final previous = _generation, version = _sessionVersion, key = inboxKey;
    await loadInbox(cached: true, force: true);
    if (authenticated && version == _sessionVersion && key == inboxKey &&
        _confirmedInbox <= previous) {
      throw const ApiFailure('邮件变更尚未同步');
    }
  }

  bool applyConversationChanges(Json? delta) {
    if (delta == null || !authenticated || _conversationListAbort != null ||
        _conversationSnapshots[conversations]?.version != _sessionVersion) {
      return false;
    }
    final rows = {for (final item in conversations) item.id: item};
    for (final id in (delta['removed'] as List).cast<String>()) {
      rows.remove(id);
    }
    for (final data in (delta['updated'] as List).cast<Json>()) {
      final item = ChatConversation.fromJson(data);
      rows[item.id] = item;
    }
    final next = rows.values.toList()..sort((a, b) => b.lastAt.compareTo(a.lastAt));
    conversations = List.unmodifiable(next);
    final version = _sessionVersion, published = conversations, currentScope = scope;
    _conversationSnapshots[published] = (
      version: version,
      rows: () => {
        for (final item in published)
          item.id: (data: item.toJson(), conversation: item),
      },
      etag: null,
    );
    final revision = ++_conversationCacheRevision;
    _enqueueConversationCacheWrite(() async {
      if (version == _sessionVersion && revision == _conversationCacheRevision) {
        await storage.cacheConversations(currentScope, published);
      }
    }).ignore();
    syncRevision++;
    notifyListeners();
    return true;
  }

  void _cancelAttachmentRequests({String? accountId}) {
    final reason = accountId == null
        ? const ApiFailure('登录状态已改变')
        : const ApiFailure('此邮箱连接已移除');
    _attachmentRequests.removeWhere((key, request) {
      if (accountId != null && key.accountId != accountId) return false;
      request.cancel(reason: reason);
      return true;
    });
  }

  void _cancelInboxRequest() {
    final pending = _inboxLoad;
    _inboxLoad = null;
    pending?.abort.complete();
  }

  Future<void> loadInbox({bool showCached = false, bool cached = false, bool force = false}) {
    final key = inboxKey;
    final known = _inboxSnapshots[messages];
    final needsPreview =
        showCached && (known?.version != _sessionVersion || known?.key != key);
    final pending = _inboxLoad;
    if (!force && refreshing &&
        pending != null &&
        pending.key == key &&
        (!needsPreview || pending.showCached)) {
      return pending.future;
    }
    _cancelInboxRequest();
    final abort = Completer<void>(), result = Completer<void>();
    final readUpdates = <(String, String), bool>{};
    _inboxLoad = (
      key: key,
      showCached: needsPreview,
      abort: abort,
      future: result.future,
      readUpdates: readUpdates,
    );
    result.complete(
      _loadInbox(
        showCached: needsPreview,
        cached: cached,
        abort: abort,
        readUpdates: readUpdates,
      ).whenComplete(() {
        if (identical(_inboxLoad?.abort, abort)) _inboxLoad = null;
      }),
    );
    return result.future;
  }

  Future<void> _loadInbox({
    required bool showCached,
    required bool cached,
    required Completer<void> abort,
    required Map<(String, String), bool> readUpdates,
  }) async {
    const limit = 50;
    final generation = ++_generation, version = _sessionVersion;
    final key = inboxKey, currentScope = scope;
    final accountId = selectedAccountId, currentFolder = folder, client = api;
    bool current() =>
        authenticated &&
        generation == _generation &&
        version == _sessionVersion &&
        inboxKey == key;
    List<MailSummary> applyReadUpdates(List<MailSummary> list) {
      if (readUpdates.isEmpty) return list;
      List<MailSummary>? updated;
      for (final (index, mail) in list.indexed) {
        final unread = readUpdates[(mail.accountId, mail.id)];
        if (unread != null && unread != mail.unread) {
          (updated ??= List.of(list))[index] = mail.withUnread(unread);
        }
      }
      return updated ?? list;
    }

    refreshing = true;
    error = null;
    mailboxWarnings = [];
    notifyListeners();
    var publishedFresh = false;
    final known = _inboxSnapshots[messages];
    final hasSavedList = known?.version == version && known?.key == key;
    final preview = showCached && !hasSavedList
        ? _cachedInbox(currentScope, key).then((saved) {
            if (current() &&
                !publishedFresh &&
                saved != null &&
                saved.isNotEmpty) {
              messages = applyReadUpdates(saved);
              notifyListeners();
            }
            return saved;
          })
        : null;
    try {
      String? etag;
      final result = await client.request(
        'GET',
        '/messages',
        query: {
          'accountId': ?accountId,
          'folder': currentFolder,
          'limit': '$limit',
          if (cached && currentFolder.toUpperCase() == 'INBOX')
            'cached': 'true',
        },
        abortTrigger: abort.future,
        ifNoneMatch: hasSavedList ? known?.etag : null,
        onETag: (value) {
          if (value?.startsWith('W/"mailisle-inbox-') == true) etag = value;
        },
      );
      if (!current()) return;
      if (identical(result, ApiClient.notModified)) {
        _confirmedInbox = generation;
        offline = false;
        return;
      }
      final data = result as Json;
      final rawMessages = data['messages'] as List;
      final failures = (data['failures'] as List).cast<Json>();
      publishedFresh = true;
      mailboxWarnings = failures
          .map((e) => '${e["accountName"]}：${e["message"]}')
          .toList();
      offline = false;
      final previous = _inboxSnapshots[messages];
      final previousRows = previous?.version == version && previous?.key == key
          ? previous?.rows
          : null;
      final rows = <(String, String), _InboxRow>{};
      final fresh = <MailSummary>[];
      for (final row in rawMessages.cast<Json>()) {
        final id = (row['accountId'] as String, row['id'] as String);
        final saved = previousRows?[id];
        final entry = saved != null && _sameJson(saved.data, row)
            ? saved
            : (data: row, summary: MailSummary.fromJson(row));
        rows[id] = entry;
        fresh.add(entry.summary);
      }
      var next = fresh.length <= limit ? fresh : fresh.take(limit).toList();
      final snapshot = (
        version: version,
        key: key,
        rows: rows,
        // Always check whether the unavailable mailboxes have recovered.
        etag: failures.isEmpty ? etag : null,
      );
      if (failures.isNotEmpty) {
        final failedIds = failures.map((e) => e['accountId']).toSet();
        final freshIds = fresh.map((m) => (m.accountId, m.id)).toSet();
        List<MailSummary> merge(List<MailSummary> fallback) {
          final combined = [
            ...fresh,
            for (final mail in fallback)
              if (failedIds.contains(mail.accountId) &&
                  account(mail.accountId) != null &&
                  !freshIds.contains((mail.accountId, mail.id)))
                mail,
          ]..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
          return combined.take(limit).toList();
        }

        next = merge(messages);
        // A validated list already has the fallback rows for this inbox.
        if (!hasSavedList) {
          final pendingCache = preview ?? _cachedInbox(currentScope, key);
          messages = applyReadUpdates(next);
          // Keep the usable mail and refresh button available during cache fallback.
          if (messages.isNotEmpty) refreshing = false;
          notifyListeners();
          final cached = await pendingCache;
          if (!current()) return;
          if (cached == null) {
            // Keep the provisional list and avoid overwriting unreadable rows.
            mailboxWarnings = [...mailboxWarnings, '本机缓存暂不可读'];
            refreshing = false;
            notifyListeners();
            return;
          }
          next = merge(cached);
        }
      }
      if (failures.isEmpty) _confirmedInbox = generation;
      final published = applyReadUpdates(next);
      if (hasSavedList &&
          previousRows != null &&
          listEquals(messages, published)) {
        _inboxSnapshots[messages] = snapshot;
        return;
      }
      messages = published;
      refreshing = false;
      _inboxSnapshots[published] = identical(next, published)
          ? snapshot
          : (version: version, key: key, rows: null, etag: null);
      try {
        final saving = storage.cache(
          currentScope,
          key,
          published.map((m) => m.toJson()).toList(),
        );
        notifyListeners();
        await saving;
      } catch (_) {
        _inboxSnapshots[published] = null;
        rethrow;
      }
    } catch (e) {
      if (current()) {
        await reportFailure(e);
        await preview;
      }
    } finally {
      if (generation == _generation &&
          version == _sessionVersion &&
          refreshing) {
        refreshing = false;
        notifyListeners();
      }
    }
  }

  void cancelMessageLoad([Future<MailDetail>? future]) {
    final request = _messageLoad;
    if (request == null ||
        (future != null && !identical(request.future, future))) {
      return;
    }
    _messageLoad = null;
    request.abort.complete();
  }

  Future<MailDetail> openMessage(MailSummary summary) {
    final pending = _messageLoad;
    if (pending != null && pending.id == summary.id) return pending.future;
    cancelMessageLoad();
    final abort = Completer<void>();
    final future = _loadMessage(summary, _sessionVersion, abort).whenComplete(
      () {
        if (identical(_messageLoad?.abort, abort)) _messageLoad = null;
      },
    );
    // Navigation can close before the reader subscribes to this future.
    future.ignore();
    _messageLoad = (id: summary.id, abort: abort, future: future);
    if (selectedMessageId != summary.id) {
      selectedMessageId = summary.id;
      notifyListeners();
    }
    return future;
  }

  MailDetail? messagePreview(MailSummary summary) =>
      authenticated && account(summary.accountId) != null
      ? (_messagePreviews[(summary.accountId, summary.id)] ??
                _prefetchedPreviews[(summary.accountId, summary.id)])
            ?.detail
      : null;

  Future<void> _warmDiskBodies(
    String currentScope,
    int version,
    List<MailSummary> candidates,
  ) async {
    final diskKeys = [
      for (final m in candidates)
        if (!_messagePreviews.containsKey((m.accountId, m.id)) &&
            !_prefetchedPreviews.containsKey((m.accountId, m.id)))
          'body:${m.id}',
    ];
    if (diskKeys.isEmpty) return;
    final stored = await storage
        .cachedEntries(currentScope, diskKeys)
        .catchError((Object _) => <String, dynamic>{});
    if (!authenticated || version != _sessionVersion) return;
    for (final m in candidates) {
      final raw = stored['body:${m.id}'];
      if (raw is Json) {
        try {
          final parsed = MailDetail.fromJson(raw);
          _storePrefetchedPreview((m.accountId, m.id), parsed, null);
        } catch (_) {}
      }
    }
  }

  /// Silently warms local SQLite cached bodies and prefetches top recent emails
  /// via the server's cache-first endpoint without marking them read.
  Future<void> prefetchTopMessages({int count = 6}) {
    if (!authenticated || messages.isEmpty || _prefetchTask != null) {
      return _prefetchTask ?? Future.value();
    }
    final version = _sessionVersion;
    final currentScope = scope;
    final client = api;
    final candidates = messages.take(24).toList(growable: false);
    final task = () async {
      bool current() => authenticated && version == _sessionVersion;
      try {
        await _warmDiskBodies(currentScope, version, candidates);
        var fetched = 0;
        for (final m in candidates.take(count)) {
          if (!current()) return;
          final key = (m.accountId, m.id);
          if (_messagePreviews.containsKey(key) ||
              _prefetchedPreviews.containsKey(key)) {
            continue;
          }
          try {
            String? etag;
            final result = await client.request(
              'GET',
              '/messages/${Uri.encodeComponent(m.id)}',
              query: const {'cached': 'true'},
              timeout: const Duration(seconds: 12),
              onETag: (value) => etag =
                  value?.startsWith('W/"mailisle-message-') == true
                  ? value
                  : null,
            );
            if (!current()) return;
            if (result is Json) {
              final detail = MailDetail.fromJson(result);
              _storePrefetchedPreview(key, detail, etag);
              unawaited(
                storage
                    .cache(currentScope, 'body:${m.id}', result)
                    .catchError((Object _) {}),
              );
              fetched++;
              if (fetched >= count) break;
            }
          } catch (_) {
            // Prefetch is strictly best-effort and must never surface errors.
          }
        }
      } finally {}
    }();
    _prefetchTask = task.whenComplete(() {
      if (identical(_prefetchTask, task)) _prefetchTask = null;
    });
    return _prefetchTask!;
  }

  void _storePrefetchedPreview(
    (String, String) key,
    MailDetail detail,
    String? etag,
  ) {
    _prefetchedPreviews.remove(key);
    _prefetchedPreviews[key] = (detail: detail, etag: etag);
    while (_prefetchedPreviews.length > 16) {
      _prefetchedPreviews.remove(_prefetchedPreviews.keys.first);
    }
  }

  Future<MailDetail> _loadMessage(
    MailSummary summary,
    int version,
    Completer<void> abort,
  ) async {
    final key = (summary.accountId, summary.id);
    final cached = _messagePreviews.remove(key);
    // The reader already uses this preview even if revalidation fails.
    if (cached != null) _messagePreviews[key] = cached;
    final prefetched = cached ?? _prefetchedPreviews[key];
    bool current() =>
        !abort.isCompleted && authenticated && version == _sessionVersion;
    final MailDetail detail;
    var etag = prefetched?.etag;
    try {
      final result = await api.request(
        'GET',
        '/messages/${Uri.encodeComponent(summary.id)}',
        query: const {'cached': 'true'},
        abortTrigger: abort.future,
        ifNoneMatch: etag,
        onETag: (value) => etag =
            value?.startsWith('W/"mailisle-message-') == true ? value : null,
      );
      detail = identical(result, ApiClient.notModified)
          ? prefetched!.detail
          : MailDetail.fromJson(result);
      if (current() && result is Json) {
        unawaited(
          storage
              .cache(scope, 'body:${summary.id}', result)
              .catchError((Object _) {}),
        );
      }
    } on ApiFailure catch (error) {
      if (current() && const [404, 409, 410].contains(error.status)) {
        _messagePreviews.remove(key);
        _prefetchedPreviews.remove(key);
      }
      if (current() && error.connectionUnavailable && prefetched == null) {
        final rawDisk = await storage
            .cached(scope, 'body:${summary.id}')
            .catchError((Object _) => null);
        if (current() && rawDisk is Json) {
          try {
            final offlineDetail = MailDetail.fromJson(rawDisk);
            _storePrefetchedPreview(key, offlineDetail, null);
            offline = true;
            notifyListeners();
            return offlineDetail;
          } catch (_) {}
        }
      }
      rethrow;
    }
    if (!current()) return detail;
    if (account(summary.accountId) != null) {
      final previous = cached?.detail;
      if (previous != null &&
          !identical(previous, detail) &&
          _mediaSessions[previous] != null) {
        mediaSession(detail, previousMail: previous);
      }
      _messagePreviews[key] = (detail: detail, etag: etag);
      if (_messagePreviews.length > 4) {
        _messagePreviews.remove(_messagePreviews.keys.first);
      }
    }
    if (summary.unread) {
      unawaited(
        _setMessageSeen(
          summary,
          true,
          confirmedByDetail: !detail.summary.unread,
        ).catchError((Object e) {
          if (version != _sessionVersion || selectedMessageId != summary.id) {
            return;
          }
          error = '邮件已加载，但已读状态未同步：$e';
          notifyListeners();
        }),
      );
    }
    return detail;
  }

  Future<List<Json>> fetchAccountFolders(String accountId) async {
    if (!authenticated) return const [];
    final target = account(accountId);
    if (target == null) return const [];
    final cached = _folderSnapshots[target];
    if (cached != null &&
        cached.version == _sessionVersion &&
        cached.age.elapsed < const Duration(seconds: 30)) {
      return cached.folders;
    }
    final data = await api.request('GET', '/accounts/$accountId/folders');
    final result = (data as List).cast<Json>();
    _folderSnapshots[target] = (
      version: _sessionVersion,
      folders: result,
      age: Stopwatch()..start(),
    );
    return result;
  }

  List<String> get ownAddresses {
    final seen = <String>{};
    for (final a in accounts) {
      final primary = a.email.trim().toLowerCase();
      if (primary.isNotEmpty) seen.add(primary);
      for (final id in a.identities) {
        final addr = id.email.trim().toLowerCase();
        if (addr.isNotEmpty) seen.add(addr);
      }
    }
    return seen.toList();
  }

  String signatureFor(String accountId, [String? fromEmail]) {
    final target = account(accountId);
    if (target == null) return '';
    final normalizedFrom = fromEmail?.trim().toLowerCase();
    if (normalizedFrom != null && normalizedFrom.isNotEmpty) {
      for (final id in target.identities) {
        if (id.email.trim().toLowerCase() == normalizedFrom &&
            id.signature.trim().isNotEmpty) {
          return id.signature.trim();
        }
      }
    }
    return target.signature.trim();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    notifyListeners();
    final key = switch (mode) {
      ThemeMode.dark => 'dark',
      ThemeMode.light => 'light',
      ThemeMode.system => 'system',
    };
    await storage.setPreference('ui_theme', key);
  }

  Future<void> setLocaleCode(String code) async {
    localeCode = code == 'en' ? 'en' : 'zh';
    notifyListeners();
    await storage.setPreference('ui_locale', localeCode);
  }

  Future<void> setHomeMode(String mode) async {
    homeMode = mode == 'chat' ? 'chat' : 'mail';
    notifyListeners();
    await storage.setPreference('ui_home_mode', homeMode);
  }

  Future<void> setCompactList(bool value) async {
    if (compactList == value) return;
    compactList = value;
    notifyListeners();
    await storage.setPreference('ui_compact_list', value ? '1' : '0');
  }

  Future<void> setReaderFontScale(double value) async {
    final next = value.clamp(0.85, 1.4);
    if ((readerFontScale - next).abs() < 0.001) return;
    readerFontScale = next;
    notifyListeners();
    await storage.setPreference('ui_reader_font_scale', next.toStringAsFixed(2));
  }

  int unreadCountForAccount(String? accountId) {
    final convUnread = visibleConversations
        .where((c) => !c.archived && (accountId == null || c.includesAccount(accountId)))
        .fold<int>(0, (sum, c) => sum + (accountId == null || c.unreadByAccount.isEmpty
            ? c.unreadCount : c.unreadByAccount[accountId] ?? 0));
    final listUnread = messages
        .where(
          (m) =>
              m.unread &&
              m.inInbox &&
              (accountId == null || m.accountId == accountId),
        )
        .length;
    if (visibleConversations.isNotEmpty) return convUnread;
    return listUnread;
  }

  Future<({double? sidebar, double? list})> loadDesktopPaneWidths() async {
    final values = await Future.wait([
      storage.preference('ui_sidebar_width'),
      storage.preference('ui_list_width'),
    ]);
    return (
      sidebar: double.tryParse(values[0] ?? ''),
      list: double.tryParse(values[1] ?? ''),
    );
  }

  Future<void> saveDesktopPaneWidths({double? sidebar, double? list}) async {
    if (sidebar != null) {
      await storage.setPreference('ui_sidebar_width', sidebar.round().toString());
    }
    if (list != null) {
      await storage.setPreference('ui_list_width', list.round().toString());
    }
  }

  static String normalizeSubjectKey(String subject) => subject
      .trim()
      .replaceAll(
        RegExp(r'^((re|fwd?|fw|回复|转发)\s*[:：]\s*)+', caseSensitive: false),
        '',
      )
      .trim()
      .toLowerCase();

  Future<ContactHistoryResponse> loadContactHistory(
    String email, {
    String? subject,
    int limit = 50,
    Future<void>? abortTrigger,
  }) async {
    final normalized = email.trim().toLowerCase();
    final contactId = sha256.convert(utf8.encode('contact|$normalized')).toString();
    if (!authenticated || normalized.isEmpty || !normalized.contains('@')) {
      return ContactHistoryResponse(
        email: normalized,
        conversationId: contactId,
        totalCount: 0,
        entries: const [],
        accountIds: const [],
      );
    }
    try {
      final data = await api.request(
        'GET',
        '/contacts/history',
        query: {
          'email': normalized,
          'limit': '$limit',
          if (subject != null && subject.trim().isNotEmpty) 'subject': subject.trim(),
        },
        abortTrigger: abortTrigger,
      );
      return ContactHistoryResponse.fromJson(data as Json);
    } on ApiFailure catch (err) {
      if (err.status != 404 && err.status != 405 && err.status != 501) rethrow;
      // Graceful fallback for servers prior to /contacts/history.
      final raw = await api.request(
        'GET',
        '/conversations/${Uri.encodeComponent(contactId)}',
        abortTrigger: abortTrigger,
      );
      final list = (raw as List? ?? const [])
          .map((e) => ChatEntry.fromJson(e as Json))
          .toList()
        ..sort((a, b) => b.summary.receivedAt.compareTo(a.summary.receivedAt));
      final subjectKey = subject == null ? '' : normalizeSubjectKey(subject);
      final items = list
          .take(limit)
          .map(
            (e) => ContactHistoryItem(
              id: e.id,
              summary: e.summary,
              outgoing: e.outgoing,
              sameSubject:
                  subjectKey.isNotEmpty &&
                  normalizeSubjectKey(e.summary.subject) == subjectKey,
            ),
          )
          .toList();
      return ContactHistoryResponse(
        email: normalized,
        conversationId: contactId,
        totalCount: items.length,
        entries: items,
        accountIds: items.map((e) => e.summary.accountId).toSet().toList(),
      );
    }
  }

  Future<MailDetail> openHistoryEntry(
    String conversationId,
    ContactHistoryItem item,
  ) async {
    if (!item.summary.id.startsWith('local:')) {
      try {
        final data = await api.request(
          'GET',
          '/messages/${Uri.encodeComponent(item.summary.id)}',
        );
        return MailDetail.fromJson(data as Json);
      } catch (_) {}
    }
    final data = await api.request(
      'GET',
      '/conversations/${Uri.encodeComponent(conversationId)}/messages/${Uri.encodeComponent(item.id)}',
      query: const {'markSeen': 'false'},
    );
    return MailDetail.fromJson(data as Json);
  }

  Future<Json> sendQuickReply({
    required MailDetail replyTo,
    required String bodyText,
    List<DraftAttachment> attachments = const [],
  }) async {
    final trimmed = bodyText.trim();
    if (trimmed.isEmpty) throw const ApiFailure('请输入回复内容');
    final targetAccount =
        account(replyTo.summary.accountId) ?? accounts.firstOrNull;
    if (targetAccount == null) throw const ApiFailure('请先连接邮箱');
    final fromEmail =
        targetAccount.identities
            .where(
              (id) => replyTo.to.any(
                (r) => r.email.toLowerCase() == id.email.toLowerCase(),
              ),
            )
            .firstOrNull
            ?.email ??
        targetAccount.email;
    final ownSet = ownAddresses.toSet();
    final isOutgoing = ownSet.contains(replyTo.summary.from.email.toLowerCase());
    final recipient = isOutgoing
        ? (replyTo.to.firstOrNull?.email ?? replyTo.summary.from.email)
        : (replyTo.summary.replyTo.isNotEmpty
              ? replyTo.summary.replyTo.first.email
              : replyTo.summary.from.email);
    final rawSubject = replyTo.summary.subject.trim();
    final subject = RegExp(r'^(re|回复)\s*[:：]', caseSensitive: false)
            .hasMatch(rawSubject)
        ? rawSubject
        : 'Re: ${rawSubject.isEmpty ? '(无主题)' : rawSubject}';
    final sig = signatureFor(targetAccount.id, fromEmail);
    final quote =
        '\n\n—— 原始邮件 ——\n> ${replyTo.bodyText.replaceAll('\n', '\n> ')}';
    final fullBody = sig.isEmpty ? '$trimmed$quote' : '$trimmed\n\n-- \n$sig$quote';
    final payload = <String, dynamic>{
      'requestId': const Uuid().v4(),
      'accountId': targetAccount.id,
      'from': fromEmail,
      'to': [recipient],
      'cc': const <String>[],
      'bcc': const <String>[],
      'subject': subject,
      'bodyText': fullBody,
      if (replyTo.messageId != null && replyTo.messageId!.isNotEmpty)
        'inReplyTo': replyTo.messageId,
      if (replyTo.messageId != null && replyTo.messageId!.isNotEmpty)
        'references': [replyTo.messageId],
    };
    final result = await api.sendMail(payload, attachments);
    return (result as Json?) ?? const {};
  }

  Future<void> snoozeConversation(String conversationId, int? until) async {
    await api.request(
      'PATCH',
      '/conversations/${Uri.encodeComponent(conversationId)}/snooze',
      body: {'until': until},
    );
    await loadConversations();
  }

  Future<void> archiveConversation(String id, bool archived) async {
    final version = sessionVersion;
    await api.request(
      'PATCH',
      '/conversations/${Uri.encodeComponent(id)}/archive',
      body: {'archived': archived},
    );
    if (version == sessionVersion) await loadConversations();
  }

  Future<void> muteConversation(String conversationId, bool muted) async {
    await api.request(
      'PATCH',
      '/conversations/${Uri.encodeComponent(conversationId)}/mute',
      body: {'muted': muted},
    );
    await loadConversations();
  }

  Future<List<ScheduledSendView>> listScheduledSends() async {
    final data = await api.request('GET', '/scheduled-sends');
    return (data as List)
        .map((item) => ScheduledSendView.fromJson(item as Json))
        .toList();
  }

  Future<ScheduledSendView> scheduleSend(
    Json message,
    int sendAt,
    List<DraftAttachment> attachments,
  ) async {
    final data = await api.uploadDraftFiles(
      'POST',
      '/scheduled-sends',
      {'message': message, 'sendAt': sendAt},
      attachments,
    );
    return ScheduledSendView.fromJson(data);
  }

  Future<void> cancelScheduledSend(String id) async {
    await api.request('DELETE', '/scheduled-sends/${Uri.encodeComponent(id)}');
  }

  Future<Json> createFolder(String accountId, String name) async {
    final data = await api.request(
      'POST',
      '/accounts/${Uri.encodeComponent(accountId)}/folders',
      body: {'name': name},
    );
    final created = data as Json;
    if (selectedAccountId == accountId) {
      folders = [...folders, created];
      notifyListeners();
    }
    final target = account(accountId);
    if (target != null) _folderSnapshots[target] = null;
    return created;
  }

  Future<void> deleteFolder(String accountId, String path) async {
    await api.request(
      'DELETE',
      '/accounts/${Uri.encodeComponent(accountId)}/folders',
      query: {'path': path},
    );
    if (selectedAccountId == accountId) {
      folders = folders.where((f) => f['path'] != path).toList();
      if (folder == path) {
        unawaited(selectMailbox(accountId, 'INBOX'));
      } else {
        notifyListeners();
      }
    }
    final target = account(accountId);
    if (target != null) _folderSnapshots[target] = null;
  }

  Future<List<MailSummary>> searchLocalMessages({
    required String query,
    String? accountId,
    bool hasAttachment = false,
    bool unreadOnly = false,
    int limit = 50,
  }) async {
    try {
      final data = await api.request(
        'GET',
        '/messages/search',
        query: {
          'q': query,
          'limit': '$limit',
          if (accountId != null && accountId.isNotEmpty) 'accountId': accountId,
          if (hasAttachment) 'hasAttachment': 'true',
          if (unreadOnly) 'unreadOnly': 'true',
        },
      );
      return (data as List)
          .map((item) => MailSummary.fromJson(item as Json))
          .toList();
    } on ApiFailure catch (e) {
      if (!e.connectionUnavailable) rethrow;
      return searchOfflineCachedMessages(
        query: query,
        accountId: accountId,
        hasAttachment: hasAttachment,
        unreadOnly: unreadOnly,
        limit: limit,
      );
    }
  }

  Future<List<MailSummary>> searchOfflineCachedMessages({
    required String query,
    String? accountId,
    bool hasAttachment = false,
    bool unreadOnly = false,
    int limit = 50,
  }) async {
    final tokens = query
        .trim()
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList();
    final freeTerms = <String>[];
    String? fromTerm, subjectTerm, toTerm, folderRole;
    var reqUnread = unreadOnly;
    var reqStarred = false;
    var reqAttach = hasAttachment;
    for (final tok in tokens) {
      final lower = tok.toLowerCase();
      if (lower.startsWith('from:')) {
        fromTerm = lower.substring(5);
      } else if (lower.startsWith('to:')) {
        toTerm = lower.substring(3);
      } else if (const {
        'in:archive',
        'in:trash',
        'in:junk',
        'in:inbox',
        'in:sent',
        'in:anywhere',
      }.contains(lower)) {
        folderRole = lower.substring(3);
      } else if (lower.startsWith('subject:')) {
        subjectTerm = lower.substring(8);
      } else if (lower == 'is:unread') {
        reqUnread = true;
      } else if (lower == 'is:starred') {
        reqStarred = true;
      } else if (lower == 'has:attachment') {
        reqAttach = true;
      } else {
        freeTerms.add(lower);
      }
    }
    final candidates = messages.where((m) {
      if (accountId != null &&
          accountId.isNotEmpty &&
          m.accountId != accountId) {
        return false;
      }
      final roles = m.folderRoles.values.toSet();
      if (m.inTrash) roles.add('trash');
      if (roles.isEmpty) {
        final name = m.folder.toLowerCase();
        if (name == 'inbox') roles.add('inbox');
        if (const {'archive', 'archives', '归档', '全部邮件'}.contains(name)) {
          roles.add('archive');
        }
        if (const {'junk', 'spam', '垃圾邮件'}.contains(name)) roles.add('junk');
        if (m.outgoing) roles.add('sent');
      }
      if (folderRole != null &&
          folderRole != 'anywhere' &&
          !roles.contains(folderRole)) {
        return false;
      }
      if (!const {'trash', 'junk', 'anywhere'}.contains(folderRole) &&
          (roles.contains('trash') || roles.contains('junk'))) {
        return false;
      }
      if (toTerm != null &&
          ![
            ...m.to,
            ...m.cc,
          ].any((a) => '${a.name} ${a.email}'.toLowerCase().contains(toTerm!))) {
        return false;
      }
      if (reqUnread && !m.unread) return false;
      if (reqStarred && !m.starred) return false;
      if (reqAttach && m.attachmentNames.isEmpty) return false;
      if (fromTerm != null &&
          !'${m.from.name} ${m.from.email}'.toLowerCase().contains(fromTerm)) {
        return false;
      }
      if (subjectTerm != null &&
          !m.subject.toLowerCase().contains(subjectTerm)) {
        return false;
      }
      return true;
    }).toList();
    if (freeTerms.isEmpty) return candidates.take(limit).toList();

    final diskBodies = await storage
        .cachedEntries(scope, [for (final m in candidates) 'body:${m.id}'])
        .catchError((Object _) => <String, dynamic>{});
    final results = <MailSummary>[];
    for (final m in candidates) {
      final raw = diskBodies['body:${m.id}'];
      final bodyText = raw is Json ? (raw['bodyText'] as String? ?? '') : '';
      final hay = [
        m.subject,
        m.from.name,
        m.from.email,
        for (final address in [...m.to, ...m.cc, ...m.replyTo])
          '${address.name} ${address.email}',
        m.snippet ?? '',
        m.attachmentNames.join(' '),
        bodyText,
      ].join('\n').toLowerCase();
      if (freeTerms.every(hay.contains)) {
        results.add(m);
        if (results.length >= limit) break;
      }
    }
    return results;
  }

  Future<UnsubscribeResult> unsubscribeMessage(String messageId) async {
    final data = await api.request(
      'POST',
      '/messages/${Uri.encodeComponent(messageId)}/unsubscribe',
    );
    return UnsubscribeResult.fromJson(data as Json);
  }

  Future<Json> sendCalendarRsvp(
    String messageId,
    String status, {
    String? comment,
  }) async {
    final data = await api.request(
      'POST',
      '/messages/${Uri.encodeComponent(messageId)}/rsvp',
      body: {
        'status': status,
        'requestId': const Uuid().v4(),
        if (comment != null && comment.trim().isNotEmpty)
          'comment': comment.trim(),
      },
    );
    return (data as Json?) ?? const {};
  }

  Future<Uint8List> downloadRawMessage(
    String messageId, {
    bool inline = false,
  }) => api.downloadFile(
    '/messages/${Uri.encodeComponent(messageId)}/raw',
    query: inline ? const {'inline': 'true'} : null,
  );

  Future<void> loadLabels() async {
    if (!authenticated) return;
    final version = _sessionVersion;
    final results = await Future.wait([
      api.request('GET', '/labels'),
      api.request('GET', '/labels/assignments'),
    ]);
    if (version != _sessionVersion) return;
    labels = (results[0] as List)
        .map((item) => MailLabelView.fromJson(item as Json))
        .toList();
    final rawMap = (results[1] as Map?) ?? const {};
    labelAssignments = {
      for (final entry in rawMap.entries)
        entry.key.toString(): (entry.value as List)
            .map((e) => e.toString())
            .toList(),
    };
    notifyListeners();
  }

  Future<MailLabelView> createLabel(String name, String color) async {
    final data = await api.request(
      'POST',
      '/labels',
      body: {'name': name, 'color': color},
    );
    final created = MailLabelView.fromJson(data as Json);
    labels = [...labels, created];
    notifyListeners();
    return created;
  }

  Future<void> deleteLabel(String id) async {
    await api.request('DELETE', '/labels/${Uri.encodeComponent(id)}');
    labels = labels.where((l) => l.id != id).toList();
    labelAssignments = {
      for (final entry in labelAssignments.entries)
        if (entry.value.any((x) => x != id))
          entry.key: entry.value.where((x) => x != id).toList(),
    };
    notifyListeners();
  }

  Future<void> setMessageLabels(String messageId, List<String> labelIds) async {
    await api.request(
      'PUT',
      '/messages/${Uri.encodeComponent(messageId)}/labels',
      body: {'labelIds': labelIds},
    );
    labelAssignments = {
      ...labelAssignments,
      messageId: List<String>.from(labelIds),
    };
    notifyListeners();
  }

  Future<List<MailSummary>> getMessagesForLabel(String labelId) async {
    final data = await api.request(
      'GET',
      '/labels/${Uri.encodeComponent(labelId)}/messages',
    );
    return (data as List)
        .map((item) => MailSummary.fromJson(item as Json))
        .toList();
  }

  Future<void> loadRules() async {
    if (!authenticated) return;
    final data = await api.request('GET', '/rules');
    rules = (data as List)
        .map((item) => MailRuleView.fromJson(item as Json))
        .toList();
    notifyListeners();
  }

  Future<MailRuleView> createRule(Json input) async {
    final data = await api.request('POST', '/rules', body: input);
    final created = MailRuleView.fromJson(data as Json);
    rules = [...rules, created];
    notifyListeners();
    return created;
  }

  Future<MailRuleView> toggleRule(MailRuleView rule) async {
    final data = await api.request(
      'PUT',
      '/rules/${Uri.encodeComponent(rule.id)}',
      body: rule.toInputJson(enabledOverride: !rule.enabled),
    );
    final updated = MailRuleView.fromJson(data as Json);
    rules = rules.map((r) => r.id == updated.id ? updated : r).toList();
    notifyListeners();
    return updated;
  }

  Future<void> deleteRule(String id) async {
    await api.request('DELETE', '/rules/${Uri.encodeComponent(id)}');
    rules = rules.where((r) => r.id != id).toList();
    notifyListeners();
  }

  Future<RuleRunResult> runRulesNow() async {
    final data = await api.request('POST', '/rules/run');
    final result = RuleRunResult.fromJson(data as Json);
    if (result.applied > 0 || result.errors.isNotEmpty) {
      unawaited(loadInbox().catchError((_) {}));
      unawaited(loadConversations().catchError((_) {}));
    }
    unawaited(loadLabels().catchError((_) {}));
    return result;
  }

  Future<void> loadTemplates() async {
    if (!authenticated) return;
    final data = await api.request('GET', '/templates');
    templates = (data as List)
        .map((item) => MailTemplateView.fromJson(item as Json))
        .toList();
    notifyListeners();
  }

  Future<MailTemplateView> createTemplate({
    required String name,
    String subject = '',
    required String bodyText,
  }) async {
    final data = await api.request(
      'POST',
      '/templates',
      body: {'name': name, 'subject': subject, 'bodyText': bodyText},
    );
    final created = MailTemplateView.fromJson(data as Json);
    templates = [...templates, created];
    notifyListeners();
    return created;
  }

  Future<void> deleteTemplate(String id) async {
    await api.request('DELETE', '/templates/${Uri.encodeComponent(id)}');
    templates = templates.where((t) => t.id != id).toList();
    notifyListeners();
  }

  Future<List<ContactSuggestion>> searchContacts({
    String query = '',
    int limit = 12,
  }) async {
    if (!authenticated) return const [];
    final trimmed = query.trim();
    try {
      final data = await api.request(
        'GET',
        '/contacts',
        query: {
          'limit': '$limit',
          if (trimmed.isNotEmpty) 'q': trimmed,
        },
      );
      return (data as List)
          .map((item) => ContactSuggestion.fromJson(item as Json))
          .toList();
    } catch (_) {
      final lower = trimmed.toLowerCase();
      return conversations
          .map(
            (c) => ContactSuggestion(
              email: c.contactEmail,
              name: c.participants.firstOrNull?.name ?? c.title,
              lastAt: c.lastAt,
              messageCount: c.messageCount,
              category: c.category,
            ),
          )
          .where(
            (item) =>
                item.email.isNotEmpty &&
                (lower.isEmpty ||
                    item.email.toLowerCase().contains(lower) ||
                    item.name.toLowerCase().contains(lower)),
          )
          .take(limit)
          .toList();
    }
  }

  Future<BatchMailResult> batchMailAction(
    List<MailSummary> targets,
    String action, {
    String? folder,
  }) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    if (action == 'PERMANENT_DELETE' && !targets.every(isTrashMessage)) {
      throw const ApiFailure('只能永久删除当前垃圾箱的邮件');
    }
    final ids = targets.map((m) => m.id).toSet().toList();
    if (ids.isEmpty) return const BatchMailResult([], []);
    final key = inboxKey, version = _sessionVersion, currentScope = scope;
    final data = await api.request(
      'POST',
      '/messages/batch',
      body: {
        'ids': ids,
        'action': action,
        if (folder != null && folder.isNotEmpty) 'folder': folder,
      },
    );
    final result = BatchMailResult.fromJson(data as Json);
    if (version != _sessionVersion) return result;

    final ok = result.succeeded.toSet();
    if (ok.isEmpty) return result;

    final isReadToggle = action == 'MARK_READ' || action == 'MARK_UNREAD';
    final nextUnread = action == 'MARK_UNREAD';
    List<MailSummary> transform(List<MailSummary> items) {
      if (isReadToggle) {
        return items
            .map(
              (item) =>
                  ok.contains(item.id) ? item.withUnread(nextUnread) : item,
            )
            .toList();
      }
      return items.where((item) => !ok.contains(item.id)).toList();
    }

    if (!isReadToggle) {
      for (final m in targets) {
        if (ok.contains(m.id)) {
          _messagePreviews.remove((m.accountId, m.id));
          _prefetchedPreviews.remove((m.accountId, m.id));
        }
      }
      if (selectedMessageId != null && ok.contains(selectedMessageId)) {
        cancelMessageLoad();
        selectedMessageId = null;
      }
    }

    final cached = <String, List<MailSummary>>{};
    void discardValidator(String cacheKey, List<MailSummary> items) {
      _inboxSnapshots[items] = (
        version: version,
        key: cacheKey,
        rows: null,
        etag: null,
      );
    }

    _recentInboxes.updateAll((cacheKey, items) {
      final next = transform(items);
      discardValidator(cacheKey, next);
      return cached[cacheKey] = next;
    });
    final displayedKey = inboxKey;
    messages = cached[displayedKey] = transform(messages);
    discardValidator(displayedKey, messages);
    if (!isReadToggle) {
      _generation++;
      _cancelInboxRequest();
      refreshing = false;
    }
    notifyListeners();
    if (action == 'PERMANENT_DELETE') {
      if (labels.isNotEmpty) unawaited(loadLabels().catchError((_) {}));
      unawaited(loadMessageTriageState());
      unawaited(loadConversations().catchError((_) {}));
    }
    if (!isReadToggle && displayedKey == key) {
      unawaited(loadInbox());
    }
    try {
      await Future.wait([
        if (action == 'PERMANENT_DELETE')
          for (final id in ok) storage.cache(currentScope, 'body:$id', null),
        for (final entry in cached.entries)
          storage.cache(
            currentScope,
            entry.key,
            entry.value.map((item) => item.toJson()).toList(),
          ),
      ]);
    } catch (_) {}
    return result;
  }

  Future<void> markSeen(MailSummary summary, bool seen) =>
      _setMessageSeen(summary, seen);

  Future<void> setStarred(MailSummary summary, bool starred) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    final version = _sessionVersion;
    final currentScope = scope;
    final previous = summary.starred;
    void applyFlag(bool flag) {
      List<MailSummary> transform(List<MailSummary> list) =>
          List<MailSummary>.unmodifiable(
            list.map(
              (item) => item.id == summary.id
                  ? item.withFlags(starred: flag)
                  : item,
            ),
          );
      messages = transform(messages);
      _recentInboxes.updateAll((_, list) => transform(list));
      notifyListeners();
    }

    applyFlag(starred);
    try {
      await api.request(
        'PATCH',
        '/messages/${Uri.encodeComponent(summary.id)}/starred',
        body: {'starred': starred},
      );
      if (version != _sessionVersion) return;
      try {
        await storage.cache(
          currentScope,
          inboxKey,
          messages.map((item) => item.toJson()).toList(),
        );
      } catch (_) {}
    } catch (_) {
      if (version == _sessionVersion) applyFlag(previous);
      rethrow;
    }
  }

  Future<String?> trashMessage(MailSummary summary) => _mutateMessageRemoval(
    summary,
    method: 'POST',
    path: '/messages/${Uri.encodeComponent(summary.id)}/trash',
    unconfirmedMessage: '移入垃圾箱的结果待确认，请刷新并检查原邮箱',
  );

  Future<String?> archiveMessage(MailSummary summary) => _mutateMessageRemoval(
    summary,
    method: 'POST',
    path: '/messages/${Uri.encodeComponent(summary.id)}/archive',
    unconfirmedMessage: '归档结果待确认，请刷新并检查原邮箱',
  );

  Future<String?> spamMessage(MailSummary summary) => _mutateMessageRemoval(
    summary,
    method: 'POST',
    path: '/messages/${Uri.encodeComponent(summary.id)}/spam',
    unconfirmedMessage: '标记垃圾邮件的结果待确认，请刷新并检查原邮箱',
  );

  Future<String?> moveMessage(MailSummary summary, String targetFolder) =>
      _mutateMessageRemoval(
        summary,
        method: 'POST',
        path: '/messages/${Uri.encodeComponent(summary.id)}/move',
        body: {'folder': targetFolder},
        unconfirmedMessage: '移动邮件的结果待确认，请刷新并检查原邮箱',
      );

  Future<Json> cacheUsage() async =>
      await api.request('GET', '/storage/cache') as Json;
  Future<Json> saveCachePolicy(int days, int mib) async => await api.request(
    'PUT',
    '/storage/cache',
    body: {'retentionDays': days, 'maxMiB': mib},
  ) as Json;
  Future<Json> clearServerBodies() async => await api.request(
    'POST',
    '/storage/cache/clear',
    body: {'confirm': true},
    timeout: const Duration(minutes: 2),
  ) as Json;

  Future<Json> trashPreview(String id) async {
    if (!authenticated || !inTrashFolder || id != selectedAccountId) {
      throw const ApiFailure('请打开原邮箱垃圾箱');
    }
    return await api.request(
      'GET',
      '/accounts/${Uri.encodeComponent(id)}/trash/preview',
      timeout: const Duration(minutes: 2),
    ) as Json;
  }

  Future<Json> emptyTrash(String id, String confirmation) async {
    if (!authenticated ||
        !inTrashFolder ||
        id != selectedAccountId ||
        confirmation.isEmpty) {
      throw const ApiFailure('请重新确认垃圾箱');
    }
    final version = sessionVersion, key = inboxKey, currentScope = scope;
    final trashIds = messages.where(isTrashMessage).map((m) => m.id).toSet();
    try {
      return await api.request(
        'POST',
        '/accounts/${Uri.encodeComponent(id)}/trash/empty',
        body: {'confirmation': confirmation},
        timeout: const Duration(minutes: 3),
      ) as Json;
    } finally {
      if (version == sessionVersion && authenticated) {
        _recentInboxes.remove(key);
        _messagePreviews.clear();
        _prefetchedPreviews.clear();
        if (key == inboxKey) {
          cancelMessageLoad();
          selectedMessageId = null;
          messages = const [];
        }
        syncRevision++;
        notifyListeners();
        try {
          await Future.wait([
            storage.cache(currentScope, key, null),
            for (final messageId in trashIds)
              storage.cache(currentScope, 'body:$messageId', null),
          ]);
        } catch (_) {}
        if (version == sessionVersion) {
          unawaited(loadInbox().catchError((_) {}));
          unawaited(loadConversations().catchError((_) {}));
          if (labels.isNotEmpty) unawaited(loadLabels().catchError((_) {}));
          unawaited(loadMessageTriageState());
        }
      }
    }
  }

  Future<void> permanentlyDelete(MailSummary summary) async {
    if (!authenticated || !isTrashMessage(summary)) {
      throw const ApiFailure('请从原邮箱的垃圾箱打开这封邮件');
    }
    await _mutateMessageRemoval(
      summary,
      method: 'DELETE',
      path: '/messages/${Uri.encodeComponent(summary.id)}',
      unconfirmedMessage: '永久删除结果待确认，请刷新并检查原邮箱',
    );
  }

  Future<String?> _mutateMessageRemoval(
    MailSummary summary, {
    required String method,
    required String path,
    Json? body,
    required String unconfirmedMessage,
  }) async {
    if (!authenticated) {
      throw const ApiFailure('请先登录');
    }
    final key = inboxKey, version = _sessionVersion, currentScope = scope;
    final result = await api.request(
      method,
      path,
      body: body,
      query: method == 'POST' ? const {'receipt': 'true'} : null,
    );
    if (result != true && !(result is Json && result['ok'] == true)) {
      throw ApiFailure(unconfirmedMessage);
    }
    if (version != _sessionVersion || account(summary.accountId) == null) {
      return null;
    }

    List<MailSummary> withoutMessage(List<MailSummary> items) => items
        .where(
          (item) =>
              item.accountId != summary.accountId || item.id != summary.id,
        )
        .toList();

    _messagePreviews.remove((summary.accountId, summary.id));
    _prefetchedPreviews.remove((summary.accountId, summary.id));
    if (labelAssignments.containsKey(summary.id)) {
      unawaited(loadLabels().catchError((_) {}));
    }
    if (pinnedMessageIds.contains(summary.id) || snoozedMessages.containsKey(summary.id)) {
      unawaited(loadMessageTriageState());
    }
    if (selectedMessageId == summary.id) {
      cancelMessageLoad();
      selectedMessageId = null;
    }
    final cached = <String, List<MailSummary>>{};
    void discardValidator(String key, List<MailSummary> items) {
      _inboxSnapshots[items] = (
        version: version,
        key: key,
        rows: null,
        etag: null,
      );
    }

    _recentInboxes.updateAll((key, items) {
      final next = withoutMessage(items);
      if (next.length == items.length) return items;
      discardValidator(key, next);
      return cached[key] = next;
    });
    final displayedKey = inboxKey;
    final next = withoutMessage(messages);
    final reload = displayedKey == key || next.length != messages.length;
    if (reload) {
      // A refresh started before mutation can still contain the old row.
      _generation++;
      _cancelInboxRequest();
      refreshing = false;
      messages = cached[displayedKey] = next;
      discardValidator(displayedKey, next);
    }
    final writes = [
      storage.cache(currentScope, 'body:${summary.id}', null),
      for (final entry in cached.entries)
        storage.cache(
          currentScope,
          entry.key,
          entry.value.map((item) => item.toJson()).toList(),
        ),
      if (!cached.containsKey(key) && !_recentInboxes.containsKey(key))
        storage.cache(currentScope, key, null),
    ];
    notifyListeners();
    if (reload) unawaited(loadInbox());
    try {
      await Future.wait(writes);
    } catch (_) {
      // The provider confirmed the action even if writing the local preview fails.
    }
    return result is Json ? result['undoToken'] as String? : null;
  }

  Future<void> undoMove(String token) async {
    final version = _sessionVersion;
    final BatchMailResult result;
    try {
      final data = await api.request(
        'POST',
        '/messages/undo/${Uri.encodeComponent(token)}',
        timeout: const Duration(seconds: 60),
      );
      result = BatchMailResult.fromJson(data as Json);
    } finally {
      // A timeout can happen after the server accepted the one-use token.
      if (version == _sessionVersion && authenticated) {
        _messagePreviews.clear();
        _prefetchedPreviews.clear();
        _recentInboxes.clear();
        syncRevision++;
        notifyListeners();
        unawaited(loadInbox().catchError((_) {}));
        unawaited(loadConversations().catchError((_) {}));
        if (labels.isNotEmpty) unawaited(loadLabels().catchError((_) {}));
        unawaited(loadMessageTriageState());
      }
    }
    if (version != _sessionVersion) return;
    if (result.failed.isNotEmpty) {
      throw ApiFailure('已撤销 ${result.succeeded.length} 封，${result.failed.length} 封未恢复，请刷新核对');
    }
  }

  Future<void> _setMessageSeen(
    MailSummary summary,
    bool seen, {
    bool confirmedByDetail = false,
  }) async {
    final client = api, version = _sessionVersion;
    final taskKey = (version, summary.id);
    final currentScope = scope;
    final previous = _seenTasks[taskKey];
    // A pending mutation may be newer than the status returned with the body.
    if (confirmedByDetail && previous != null) return;
    final task = () async {
      // An explicit "mark unread" must follow an in-flight automatic read.
      try {
        await previous;
      } catch (_) {}
      if (!authenticated || version != _sessionVersion) return;
      if (!confirmedByDetail) {
        await client.request(
          'PATCH',
          '/messages/${Uri.encodeComponent(summary.id)}/seen',
          body: {'seen': seen},
        );
      }
      if (!authenticated || version != _sessionVersion) return;
      List<MailSummary> update(String key, List<MailSummary> list) {
        final index = list.indexWhere(
          (mail) =>
              mail.accountId == summary.accountId &&
              mail.id == summary.id &&
              mail.unread == seen,
        );
        if (index < 0) return list;
        final next = List.of(list);
        next[index] = next[index].withUnread(!seen);
        final snapshot = _inboxSnapshots[list];
        if (snapshot?.version == version && snapshot?.key == key) {
          // Keep the preview, but discard the validator for its old flags.
          _inboxSnapshots[next] = (
            version: version,
            key: key,
            rows: null,
            etag: null,
          );
        }
        return next;
      }

      _recentInboxes.updateAll(update);
      final key = inboxKey;
      final loading = _inboxLoad;
      if (loading != null && loading.key == key) {
        // This refresh may still have the flags from before the confirmation.
        loading.readUpdates[(summary.accountId, summary.id)] = !seen;
      }
      final displayed = messages;
      final next = update(key, displayed);
      if (identical(next, displayed)) return;
      final pending = _inboxSnapshots[next];
      messages = next;
      final saving = storage.cache(
        currentScope,
        key,
        messages.map((m) => m.toJson()).toList(),
      );
      notifyListeners();
      await saving;
      final rows = _inboxSnapshots[displayed]?.rows;
      if (rows == null ||
          pending == null ||
          !identical(_inboxSnapshots[next], pending)) {
        return;
      }
      final id = (summary.accountId, summary.id);
      final saved = rows[id];
      // Reuse the persisted rows without sending the pre-mutation validator.
      _inboxSnapshots[next] = (
        version: version,
        key: key,
        rows: saved == null
            ? rows
            : {
                ...rows,
                id: (
                  data: {...saved.data, 'unread': !seen},
                  summary: next.firstWhere(
                    (mail) => (mail.accountId, mail.id) == id,
                  ),
                ),
              },
        etag: null,
      );
    }();
    _seenTasks[taskKey] = task;
    try {
      await task;
    } finally {
      if (identical(_seenTasks[taskKey], task)) _seenTasks.remove(taskKey);
    }
  }

  Future<void> saveAccount(Json input, {String? id}) async {
    final client = api, version = _sessionVersion;
    final result = await client.request(
      id == null ? 'POST' : 'PUT',
      id == null ? '/accounts' : '/accounts/$id',
      body: input,
    );
    if (!authenticated || version != _sessionVersion) return;
    final saved = MailAccount.fromJson(result as Json);
    final existing = account(saved.id);
    _accountMutationRevision++;
    accounts = List.unmodifiable([
      for (final item in accounts)
        if (item.id == saved.id) saved else item,
      if (existing == null) saved,
    ]);
    notifyListeners();
    // The API has checked and stored the mailbox. Reconcile the list and sync
    // mail without holding the dialog open for unrelated mailboxes.
    unawaited(refresh(force: true));
  }

  Future<void> loadConversations({
    bool sync = false,
    bool watched = false,
  }) async {
    if (!authenticated) return;
    if (syncingChats) {
      if (watched) watchRunningSync();
      return;
    }
    if (watched) _syncWatched = true;
    final currentScope = scope;
    final version = _sessionVersion, client = api;
    final refresh = ++_conversationRefresh;
    final syncMailboxes = sync && accounts.isNotEmpty;
    bool current() =>
        authenticated &&
        version == _sessionVersion &&
        refresh == _conversationRefresh;
    syncingChats = true;
    var syncCompleted = !syncMailboxes;
    Future<void>? cacheWrite;
    notifyListeners();
    try {
      if (!current()) return;
      if (syncMailboxes) {
        final hasVisibleList = conversations.isNotEmpty;
        final mailboxCount = accounts.length;
        final multipleMailboxes = mailboxCount > 1;
        Completer<void>? previewAbort;
        Future<void>? latestPreview;
        void cancelPreview() {
          final abort = previewAbort;
          previewAbort = null;
          abort?.complete();
        }

        void readPreview() {
          if (!current() || previewAbort != null) return;
          final abort = previewAbort = Completer<void>();
          final future = () async {
            try {
              final published = await _readConversationList(
                client,
                version,
                currentScope,
                abortTrigger: abort.future,
              );
              // A joined refresh can finish once the preview is visible.
              published?.cache.ignore();
            } finally {
              if (identical(previewAbort, abort)) previewAbort = null;
            }
          }();
          latestPreview = future;
          future.ignore();
        }

        if (!hasVisibleList) readPreview();
        // An existing list can stay visible while a quick sync completes.
        Timer? followUpPreview;
        final preview = hasVisibleList || multipleMailboxes
            ? Timer(const Duration(seconds: 3), () {
                final visible = conversations;
                if (_readCountTask == null) readPreview();
                if (multipleMailboxes && current()) {
                  // More mailboxes can finish after a preview already showed new mail.
                  followUpPreview = Timer(const Duration(seconds: 6), () {
                    if ((mailboxCount > 2 ||
                            identical(conversations, visible)) &&
                        _readCountTask == null) {
                      readPreview();
                    }
                  });
                }
              })
            : null;
        var report =
            await _sessionRequest(
                      (abort) => client.request(
                        'POST',
                        '/conversations/sync',
                        query: {'background': 'true'},
                        timeout: const Duration(seconds: 180),
                        abortTrigger: abort,
                      ),
                    )
                    .onError<Object>((error, stack) {
                      if (!current() ||
                          (error is ApiFailure && error.status == 401)) {
                        cancelPreview();
                      } else if (hasVisibleList && preview?.isActive == true) {
                        readPreview();
                      }
                      Error.throwWithStackTrace(error, stack);
                    })
                    .whenComplete(() {
                      preview?.cancel();
                      followUpPreview?.cancel();
                    })
                as Json;
        if (report['revision'] is int && report['syncing'] == true) {
          cancelPreview();
          report = await _followSync(
            client,
            version,
            currentScope,
            report,
            current,
          );
        }
        if (!current()) {
          cancelPreview();
          return;
        }
        syncCompleted = report['syncing'] != true;
        if (syncCompleted) {
          final warnings = [
            ...(report['failures'] as List),
            ...(report['warnings'] as List),
          ].map((e) => '${e['accountName']}：${e['message']}').toList();
          if (!listEquals(warnings, mailboxWarnings)) {
            mailboxWarnings = warnings;
          }
        } else if (latestPreview case final pending?) {
          // No sync completed, so the latest preview can serve this refresh.
          try {
            await pending;
            return;
          } catch (_) {
            if (!current()) return;
          }
        }
        cancelPreview();
        final published = await _readConversationList(
          client,
          version,
          currentScope,
          afterSync: syncCompleted,
        );
        cacheWrite = published?.cache;
      } else {
        final published = await _readConversationList(
          client,
          version,
          currentScope,
        );
        cacheWrite = published?.cache;
      }
      if (current() && syncCompleted) {
        if (sync && !syncMailboxes) mailboxWarnings = [];
        offline = false;
        error = null;
      }
    } catch (e) {
      if (current()) await reportFailure(e);
    } finally {
      if (version == _sessionVersion && refresh == _conversationRefresh) {
        syncingChats = false;
        _syncWatched = false;
        notifyListeners();
      }
    }
    try {
      await cacheWrite;
    } catch (e) {
      if (current()) await reportFailure(e);
    }
  }

  Future<Json> _followSync(
    ApiClient client,
    int version,
    String currentScope,
    Json report,
    bool Function() current,
  ) async {
    final elapsed = Stopwatch()..start();
    Object? displayedRevision;
    while (current() && report['syncing'] == true) {
      if (report['revision'] != displayedRevision) {
        final published = await _readConversationList(
          client,
          version,
          currentScope,
          afterSync: true,
        );
        published?.cache.ignore();
        displayedRevision = report['revision'];
      }
      if (!current()) return report;
      if (elapsed.elapsed > const Duration(minutes: 3)) {
        throw const ApiFailure('邮箱仍在后台同步，已收到的邮件可以继续查看，请稍后刷新');
      }
      await _sessionRequest(
        (abort) => Future.any<void>([
          Future<void>.delayed(const Duration(seconds: 2)),
          abort,
        ]),
      );
      if (!current()) return report;
      report = await _sessionRequest(
        (abort) =>
            client.request('GET', '/conversations/sync', abortTrigger: abort),
      ) as Json;
    }
    return report;
  }

  Future<_ConversationPublication?> _readConversationList(
    ApiClient client,
    int version,
    String currentScope, {
    bool afterSync = false,
    Future<void>? abortTrigger,
  }) async {
    final request = ++_conversationListRequest;
    final pending = _conversationListAbort;
    final obsolete = _conversationListAbort = Completer<void>();
    pending?.complete();
    final known = _conversationSnapshots[conversations];
    String? etag;
    Object? result;
    try {
      result = await _sessionRequest(
        (abort) => client.request(
          'GET',
          '/conversations',
          abortTrigger: abort,
          ifNoneMatch: known?.version == version ? known?.etag : null,
          onETag: (value) => etag = _conversationETag(value),
        ),
        abortTrigger: abortTrigger == null
            ? obsolete.future
            : Future.any<void>([obsolete.future, abortTrigger]),
      );
    } on ApiFailure {
      if (!obsolete.isCompleted) rethrow;
    } finally {
      if (identical(_conversationListAbort, obsolete)) {
        _conversationListAbort = null;
      }
    }
    if (!authenticated || version != _sessionVersion) return null;
    // A read confirmation may have requested a newer list while this was in flight.
    final data =
        obsolete.isCompleted || identical(result, ApiClient.notModified)
        ? null
        : result as List;
    List<ChatConversation>? next;
    var validatorChanged = false;
    if (request == _conversationListRequest && data != null) {
      final previous = _conversationSnapshots[conversations];
      final previousRows = previous?.version == version
          ? previous?.rows()
          : null;
      final rows = <String, _ConversationRow>{};
      final items = <ChatConversation>[];
      for (final row in data.cast<Json>()) {
        final id = row['id'] as String;
        final saved = previousRows?[id];
        final entry = saved != null && _sameJson(saved.data, row)
            ? saved
            : (data: row, conversation: ChatConversation.fromJson(row));
        rows[id] = entry;
        items.add(entry.conversation);
      }
      if (previousRows == null || !listEquals(conversations, items)) {
        next = List.unmodifiable(items);
        conversations = next;
      }
      validatorChanged = etag != null && etag != previous?.etag;
      // A refresh can revalidate the visible list while its cache write runs.
      _conversationSnapshots[conversations] = (
        version: version,
        rows: () => rows,
        etag: etag,
      );
    }
    if (request == _conversationListRequest && !obsolete.isCompleted) {
      _confirmedConversations = request;
    }
    if (afterSync) syncRevision++;
    final published = next ?? (validatorChanged ? conversations : null);
    if (next != null || afterSync) notifyListeners();
    if (published == null) return null;
    final cacheRevision = ++_conversationCacheRevision;
    // A queued snapshot can be replaced before it starts writing.
    final cache = _enqueueConversationCacheWrite(() async {
      if (version != _sessionVersion ||
          cacheRevision != _conversationCacheRevision) {
        return;
      }
      try {
        await storage.cacheConversations(currentScope, published, etag: etag);
      } catch (_) {
        // Leave a later refresh free to retry a failed cache write.
        _conversationSnapshots[published] = null;
        rethrow;
      }
    });
    return (cache: cache, list: published);
  }

  Future<void> _enqueueConversationCacheWrite(Future<void> Function() write) {
    final pending = _conversationCacheWrites.then((_) => write());
    _conversationCacheWrites = pending.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return pending;
  }

  Future<void> _clearAccountCache(String currentScope, String id, int version) {
    if (version == _sessionVersion) {
      _conversationListRequest++;
      final abort = _conversationListAbort;
      _conversationListAbort = null;
      abort?.complete();
    }
    // A write that already started must finish before the account is purged.
    return _enqueueConversationCacheWrite(
      () => storage.clearAccount(currentScope, id),
    );
  }

  Future<void> markConversationRead(
    ChatConversation conversation, {
    Future<bool>? afterTimeline,
  }) async {
    if (!authenticated ||
        conversation.unreadCount <= 0 ||
        _openingConversationReads.containsKey(conversation.id)) {
      return;
    }
    final client = api, version = _sessionVersion, currentScope = scope;
    final operation = Object();
    final key = conversation.id;
    if (error == '部分邮件的已读状态未同步，请稍后重试') error = null;
    _openingConversationReads[key] = (
      operation: operation,
      snapshot: conversation,
    );
    _visibleConversations = null;
    notifyListeners();
    bool current() => authenticated && version == _sessionVersion;
    try {
      if (afterTimeline != null && (!await afterTimeline || !current())) return;
      final result = await _sessionRequest(
        (abort) => client.request(
          'POST',
          '/conversations/${Uri.encodeComponent(key)}/seen',
          abortTrigger: abort,
          timeout: const Duration(seconds: 180),
        ),
      ) as Json;
      if (!current()) return;
      await _refreshReadCounts(client, version, currentScope);
      if (current() &&
          ((result['remaining'] as int) > 0 ||
              (result['failures'] as List).isNotEmpty)) {
        error = '部分邮件的已读状态未同步，请稍后重试';
      }
    } catch (e) {
      if (current()) await reportFailure(e);
    } finally {
      if (current() &&
          identical(_openingConversationReads[key]?.operation, operation)) {
        _openingConversationReads.remove(key);
        _visibleConversations = null;
        notifyListeners();
      }
    }
  }

  Future<({int marked, int remaining, bool hasFailures})> markAllRead(
    String? accountId,
  ) async {
    final client = api, version = _sessionVersion, currentScope = scope;
    final result = await _sessionRequest(
      (abort) => client.request(
        'POST',
        '/conversations/seen',
        body: {'accountId': ?accountId},
        abortTrigger: abort,
        timeout: const Duration(seconds: 180),
      ),
    ) as Json;
    if (authenticated && version == _sessionVersion) {
      syncRevision++;
      notifyListeners();
      await _refreshReadCounts(client, version, currentScope);
    }
    return (
      marked: result['marked'] as int,
      remaining: result['remaining'] as int,
      hasFailures: (result['failures'] as List).isNotEmpty,
    );
  }

  Future<({int marked, bool hasFailures})> markInboxAllRead(
    List<MailSummary> unreadTargets,
  ) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    var marked = 0;
    var hasFailures = false;
    if (unreadTargets.isNotEmpty) {
      // Optimistically clear unread flags on the visible inbox right away.
      final targetIds = unreadTargets.map((m) => m.id).toSet();
      messages = List<MailSummary>.unmodifiable(
        messages.map(
          (item) => targetIds.contains(item.id) ? item.withUnread(false) : item,
        ),
      );
      notifyListeners();
      // Batch in chunks of 80 so large inboxes stay well within server limits.
      for (var i = 0; i < unreadTargets.length; i += 80) {
        final end = (i + 80).clamp(0, unreadTargets.length);
        final chunk = unreadTargets.sublist(i, end);
        final batch = await batchMailAction(chunk, 'MARK_READ');
        marked += batch.succeeded.length;
        if (batch.failed.isNotEmpty) hasFailures = true;
      }
    }
    if (folder == 'INBOX') {
      try {
        final convRes = await markAllRead(selectedAccountId);
        if (convRes.marked > marked) marked = convRes.marked;
        if (convRes.hasFailures) hasFailures = true;
      } catch (_) {
        // Ignore if conversation cache is empty or unsupported on older server.
      }
    }
    return (marked: marked, hasFailures: hasFailures);
  }

  Future<MailTranslation> translateMail({
    required String subject,
    required String text,
    String? html,
    required String targetLang,
    String sourceLang = 'auto',
  }) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    final data = await api.request(
      'POST',
      '/translate',
      body: {
        'subject': subject,
        'text': text,
        if (html != null && html.trim().isNotEmpty) 'html': html,
        'targetLang': targetLang,
        'sourceLang': sourceLang,
      },
      timeout: const Duration(seconds: 30),
    );
    return MailTranslation.fromJson(data as Json);
  }

  Future<MailAiSummary> summarizeMail({
    required String subject,
    required String from,
    required String text,
    String? language,
  }) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    final data = await api.request(
      'POST',
      '/ai/summarize',
      body: {
        'subject': subject,
        'from': from,
        'text': text,
        'language': language ?? (localeCode == 'en' ? 'en' : 'zh-CN'),
      },
      timeout: const Duration(seconds: 40),
    );
    return MailAiSummary.fromJson(data as Json);
  }

  Future<String> draftAiReply({
    required String subject,
    required String from,
    required String text,
    required String tone,
    String instruction = '',
    String? language,
  }) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    final data = await api.request(
      'POST',
      '/ai/reply-draft',
      body: {
        'subject': subject,
        'from': from,
        'text': text,
        'tone': tone,
        'instruction': instruction,
        'language': language ?? (localeCode == 'en' ? 'en' : 'zh-CN'),
      },
      timeout: const Duration(seconds: 40),
    );
    return ((data as Json)['draftText'] as String? ?? '').trim();
  }

  bool isMessagePinned(String messageId) => pinnedMessageIds.contains(messageId);

  int? messageSnoozedUntil(String messageId) {
    final until = snoozedMessages[messageId];
    if (until == null) return null;
    if (until <= DateTime.now().millisecondsSinceEpoch) return null;
    return until;
  }

  int get activeSnoozedCount {
    final now = DateTime.now().millisecondsSinceEpoch;
    return snoozedMessages.values.where((v) => v > now).length;
  }

  Future<void> loadMessageTriageState() async {
    if (!authenticated) return;
    final version = _sessionVersion;
    try {
      final data = await api.request('GET', '/messages/triage-state') as Json;
      if (version != _sessionVersion) return;
      final pins = ((data['pinnedIds'] as List?) ?? const [])
          .map((e) => e.toString())
          .toSet();
      final rawSnoozed = (data['snoozed'] as Map?) ?? const {};
      final snoozes = <String, int>{};
      for (final entry in rawSnoozed.entries) {
        final v = (entry.value as num?)?.toInt();
        if (v != null) snoozes[entry.key.toString()] = v;
      }
      pinnedMessageIds = Set<String>.unmodifiable(pins);
      snoozedMessages = Map<String, int>.unmodifiable(snoozes);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setMessagePinned(MailSummary summary, bool pinned) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    final prev = pinnedMessageIds;
    final next = Set<String>.from(prev);
    if (pinned) {
      next.add(summary.id);
    } else {
      next.remove(summary.id);
    }
    pinnedMessageIds = Set<String>.unmodifiable(next);
    notifyListeners();
    try {
      await api.request(
        'PATCH',
        '/messages/${Uri.encodeComponent(summary.id)}/pin',
        body: {'pinned': pinned},
      );
    } catch (_) {
      pinnedMessageIds = prev;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> setMessageSnoozed(MailSummary summary, int? until) async {
    if (!authenticated) throw const ApiFailure('请先登录');
    final prev = snoozedMessages;
    final next = Map<String, int>.from(prev);
    if (until == null || until <= DateTime.now().millisecondsSinceEpoch) {
      next.remove(summary.id);
    } else {
      next[summary.id] = until;
    }
    snoozedMessages = Map<String, int>.unmodifiable(next);
    notifyListeners();
    try {
      await api.request(
        'PATCH',
        '/messages/${Uri.encodeComponent(summary.id)}/snooze',
        body: {'until': until},
      );
    } catch (_) {
      snoozedMessages = prev;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> _refreshReadCounts(
    ApiClient client,
    int version,
    String currentScope,
  ) async {
    bool current() => authenticated && version == _sessionVersion;
    _readCountRevision++;
    // Invalidate older list responses immediately, even when a read refresh is busy.
    _conversationListRequest++;
    final pending = _readCountTask;
    if (pending != null) {
      // Let the existing task fetch the new counts without waiting for a stale reply.
      final obsolete = _conversationListAbort;
      if (obsolete != null && !obsolete.isCompleted) obsolete.complete();
      return pending;
    }
    late final Future<void> task;
    task =
        () async {
          int observed;
          try {
            // Let confirmations already ready to resume share one list read.
            await Future<void>.value();
            if (!current()) return;
            do {
              observed = _readCountRevision;
              final published = await _readConversationList(
                client,
                version,
                currentScope,
              );
              if (published != null) {
                unawaited(
                  published.cache.catchError((Object error) async {
                    if (current() && identical(conversations, published.list)) {
                      await reportFailure(error);
                    }
                  }),
                );
              }
            } while (current() && observed != _readCountRevision);
          } catch (e) {
            if (current()) await reportFailure(e);
          }
        }().whenComplete(() {
          if (identical(_readCountTask, task)) _readCountTask = null;
        });
    _readCountTask = task;
    await task;
  }

  String? _conversationETag(String? value) =>
      value?.startsWith('W/"mailisle-conversations-') == true ? value : null;

  bool conversationMailActionPending(String id) =>
      _pendingConversationMailActions.contains(id);

  VoidCallback? beginConversationMailAction(String id) {
    if (!authenticated || !_pendingConversationMailActions.add(id)) return null;
    final version = _sessionVersion;
    notifyListeners();
    return () {
      if (version == _sessionVersion &&
          _pendingConversationMailActions.remove(id)) {
        notifyListeners();
      }
    };
  }

  ({List<ChatEntry> entries, String? etag, bool unreadOnly})?
  conversationPreview(String id) {
    if (!authenticated) return null;
    final preview = _conversationPreviews.remove(id);
    // A cached timeline is already visible while its request revalidates.
    if (preview != null) _conversationPreviews[id] = preview;
    return preview;
  }

  void rememberConversation(
    String id,
    List<ChatEntry> entries,
    String? etag, {
    bool? unreadOnly,
  }) {
    final previous = _conversationPreviews.remove(id);
    if ((entries.isEmpty && unreadOnly != true) ||
        entries.any((e) => account(e.summary.accountId) == null)) {
      return;
    }
    if (!identical(previous?.entries, entries)) {
      // Rekey retained bodies in their existing order when rows are replaced.
      final cachedBodies = _conversationBodyPreviews.entries.toList();
      _conversationBodyPreviews.clear();
      for (final cached in cachedBodies) {
        final old = cached.key;
        final current = old.conversationId == id
            ? _matchingCachedBody(
                old,
                _indexedTimeline(entries)[(old.id, old.summary.id)],
                cached.value,
              )
            : null;
        if (current?.entry.cachedDetail != null) continue;
        final key = current?.entry ?? old;
        _conversationBodyPreviews.remove(key);
        _conversationBodyPreviews[key] = current?.detail ?? cached.value;
      }
      if (previous != null) _retainOmittedBodies(previous.entries, entries);
    }
    _conversationPreviews[id] = (
      entries: entries,
      etag: etag,
      unreadOnly: unreadOnly ?? previous?.unreadOnly ?? false,
    );
    if (_conversationPreviews.length > 2) {
      _conversationPreviews.remove(_conversationPreviews.keys.first);
    }
    if (_conversationLoads.isEmpty) return;
    for (final entry in entries) {
      if (entry.cachedDetail == null) continue;
      final key = (
        _sessionVersion,
        _conversationBodyPath(entry),
        entry.summary.id,
      );
      if (_conversationLoads[key]?.abort.isCompleted == false) {
        // The snapshot itself is not a reader. Preserve the pending readers.
        unawaited(conversationBody(entry, shouldLoad: () => false));
      }
    }
  }

  void _retainOmittedBodies(List<ChatEntry> previous, List<ChatEntry> entries) {
    final available =
        _conversationBodyPreviewLimit - _conversationBodyPreviews.length;
    if (available <= 0) return;
    final oldRows = _indexedTimeline(previous);
    final retained = <MapEntry<ChatEntry, MailDetail>>[];
    for (final entry in entries.reversed) {
      if (retained.length == available) break;
      if (entry.cachedDetail != null ||
          _conversationBodyPreviews.containsKey(entry)) {
        continue;
      }
      final old = oldRows[(entry.id, entry.summary.id)];
      final body = old?.cachedDetail;
      if (old == null ||
          body == null ||
          body.summary.id != entry.summary.id ||
          body.summary.accountId != entry.summary.accountId) {
        continue;
      }
      final matching = _matchingCachedBody(old, entry, body);
      if (matching != null) retained.add(MapEntry(entry, matching.detail));
    }
    if (retained.isEmpty) return;
    // An omitted body can fill spare space without outranking a reader's cache.
    final recent = _conversationBodyPreviews.entries.toList();
    _conversationBodyPreviews
      ..clear()
      ..addEntries(retained.reversed)
      ..addEntries(recent);
  }

  ({ChatEntry entry, MailDetail detail})? _matchingCachedBody(
    ChatEntry previous,
    ChatEntry? entry,
    MailDetail detail,
  ) {
    if (identical(entry, previous)) return (entry: previous, detail: detail);
    if (entry == null ||
        entry.conversationId != previous.conversationId ||
        entry.outgoing != previous.outgoing ||
        !_sameJson(
          entry.summary.toJson()
            ..remove('unread')
            ..remove('starred'),
          previous.summary.toJson()
            ..remove('unread')
            ..remove('starred'),
        )) {
      return null;
    }
    final prefetched = entry.cachedDetail;
    if (prefetched != null) {
      if (_mediaSessions[detail] != null) {
        mediaSession(prefetched, previousMail: detail);
      }
      return (entry: entry, detail: prefetched);
    }
    final unread = previous.summary.unread != entry.summary.unread
        ? entry.summary.unread
        : detail.summary.unread;
    final starred = previous.summary.starred != entry.summary.starred
        ? entry.summary.starred
        : detail.summary.starred;
    final flagsChanged =
        detail.summary.unread != unread || detail.summary.starred != starred;
    return (
      entry: entry,
      detail: flagsChanged
          ? _detailWithSummary(
              detail,
              detail.summary.withFlags(unread: unread, starred: starred),
            )
          : detail,
    );
  }

  Object? conversationStarRevision(String id) =>
      _conversationStarUpdate?.id == id
      ? _conversationStarUpdate?.revision
      : null;

  void rememberConversationStar(
    ChatEntry entry,
    MailSummary confirmed, {
    required bool notifyOpenPane,
  }) {
    bool matches(MailSummary summary) =>
        summary.id == confirmed.id &&
        summary.accountId == confirmed.accountId &&
        summary.messageId == confirmed.messageId &&
        summary.inTrash == confirmed.inTrash;
    if (!matches(entry.summary)) {
      invalidateConversationPreviews(entry.id);
      return;
    }
    final preview = _conversationPreviews[entry.conversationId];
    if (preview == null) return;
    final index = preview.entries.indexWhere((row) => row.id == entry.id);
    if (index == -1) return;
    final saved = preview.entries[index];
    if (!matches(saved.summary)) {
      invalidateConversationPreviews(entry.id);
      return;
    }

    var entries = preview.entries;
    if (saved.summary.starred != confirmed.starred) {
      final detail = saved.detail;
      final updated = ChatEntry(
        saved.id,
        saved.conversationId,
        saved.summary.withFlags(starred: confirmed.starred),
        saved.outgoing,
        saved.blindCopy,
        detail == null
            ? null
            : _detailWithSummary(
                detail,
                detail.summary.withFlags(starred: confirmed.starred),
              ),
        participants: saved.participants,
      );
      entries = List.unmodifiable(List.of(entries)..[index] = updated);
    }
    // The local preview can render immediately, but needs a new server validator.
    rememberConversation(entry.conversationId, entries, null);
    if (notifyOpenPane) {
      _conversationStarUpdate = (id: entry.conversationId, revision: Object());
      notifyListeners();
    }
  }

  void invalidateConversationPreviews(String messageId) {
    _conversationPreviews.removeWhere(
      (_, snapshot) => snapshot.entries.any((entry) => entry.id == messageId),
    );
    _conversationBodyPreviews.removeWhere((entry, _) => entry.id == messageId);
  }

  MailDetail? conversationBodyPreview(ChatEntry entry) =>
      entry.cachedDetail ?? _conversationBodyPreviews[entry];

  Map<(String, String), ChatEntry> _indexedTimeline(List<ChatEntry> entries) =>
      _timelinePreviewRows[entries] ??= {
        for (final row in entries.reversed) (row.id, row.summary.id): row,
      };

  ChatEntry withCachedHistoryBody(ChatEntry entry) {
    if (!authenticated || entry.cachedDetail != null) return entry;
    final summary = entry.summary;
    bool sameMessage(ChatEntry candidate) =>
        candidate.id == entry.id &&
        candidate.conversationId == entry.conversationId &&
        candidate.outgoing == entry.outgoing &&
        candidate.summary.accountId == summary.accountId &&
        candidate.summary.id == summary.id &&
        candidate.summary.messageId == summary.messageId;

    final entries = _conversationPreviews[entry.conversationId]?.entries;
    ChatEntry? previous;
    if (entries != null) {
      final rows = _indexedTimeline(entries);
      final candidate = rows[(entry.id, summary.id)];
      if (candidate != null) {
        previous = sameMessage(candidate)
            ? candidate
            : entries.where(sameMessage).firstOrNull;
      }
    }
    final detail =
        (previous == null ? null : conversationBodyPreview(previous)) ??
        _conversationBodyPreviews.entries
            .where((cached) => sameMessage(cached.key))
            .lastOrNull
            ?.value;
    if (detail == null ||
        detail.summary.accountId != summary.accountId ||
        detail.summary.id != summary.id ||
        detail.messageId != summary.messageId) {
      return entry;
    }
    return ChatEntry(
      entry.id,
      entry.conversationId,
      summary,
      entry.outgoing,
      entry.blindCopy,
      _detailWithSummary(detail, summary),
      participants: entry.participants,
    );
  }

  MailDetail _detailWithSummary(MailDetail detail, MailSummary summary) {
    if (identical(detail.summary, summary)) return detail;
    final metadata = summary.toJson();
    final previous = _detailsWithSummary[detail];
    if (previous != null && _sameJson(previous.summary.toJson(), metadata)) {
      return previous;
    }
    if (_sameJson(detail.summary.toJson(), metadata)) return detail;

    final updated = MailDetail(
      summary,
      detail.to,
      detail.cc,
      detail.bodyText,
      detail.bodyHtml,
      detail.attachments,
      detail.messageId,
      contentVersion: detail.contentVersion,
    );
    if (detail.attachments.isNotEmpty || detail.bodyHtml?.isNotEmpty == true) {
      _mediaSessions[updated] = (
        version: _sessionVersion,
        session: mediaSession(detail),
      );
    }
    // Repeated opens can reuse the parsed body and media catalog on this detail.
    return _detailsWithSummary[detail] = updated;
  }

  Future<
    ({
      List<ChatEntry>? entries,
      String? etag,
      bool paged,
      String? replyTo,
      ({int at, String id})? next,
    })
  >
  conversationMessages(
    String id, {
    Future<void>? abortTrigger,
    String? ifNoneMatch,
    bool unreadOnly = false,
    bool earlier = false,
    ({int at, String id})? before,
    String? sentAccount,
    String? sentMessageId,
    String? replyAccount,
  }) async {
    final version = _sessionVersion;
    String? etag;
    final result = await _sessionRequest(
      (abort) => api.request(
        'GET',
        '/conversations/${Uri.encodeComponent(id)}',
        query: {
          if (unreadOnly) 'view': 'unread',
          if (earlier) 'view': 'earlier',
          if (before != null) 'beforeAt': '${before.at}',
          if (before != null) 'beforeId': before.id,
          'sentAccount': ?sentAccount,
          'sentMessageId': ?sentMessageId,
          'replyAccount': ?replyAccount,
        },
        abortTrigger: abort,
        ifNoneMatch: ifNoneMatch,
        onETag: (value) => etag =
            value?.startsWith('W/"mailisle-conversation-timeline-') == true
            ? value
            : _conversationETag(value),
      ),
      abortTrigger: abortTrigger,
    );
    if (!authenticated || version != _sessionVersion) {
      throw const ApiFailure('登录状态已改变');
    }
    if (identical(result, ApiClient.notModified)) {
      return (
        entries: null,
        etag: ifNoneMatch,
        paged: unreadOnly,
        next: null,
        replyTo: null,
      );
    }
    final page = result is Map<String, dynamic> ? result : null;
    final next = page?['next'] as Json?;
    final previous = _conversationPreviews[id]?.entries;
    final rows = previous == null ? null : _indexedTimeline(previous);
    final entries = List<ChatEntry>.unmodifiable(
      ((page?['entries'] ?? result) as List).cast<Json>().map((row) {
        final key = (
          row['id'] as String,
          (row['summary'] as Json)['id'] as String,
        );
        final cached = rows?[key];
        if (cached != null && _sameJson(_timelineEntryData[cached], row)) {
          return cached;
        }
        final entry = ChatEntry.fromJson(row);
        _timelineEntryData[entry] = row;
        return entry;
      }),
    );
    return (
      entries: listEquals(previous, entries) ? previous : entries,
      etag: etag,
      paged: page != null,
      replyTo: page?['replyTo'] as String?,
      next: next == null
          ? null
          : (at: next['at'] as int, id: next['id'] as String),
    );
  }

  Future<Json> historyPage(Json query, {Future<void>? abortTrigger}) async {
    final version = _sessionVersion;
    final accountId = query['accountId'];
    try {
      final result = await _sessionRequest(
        (abort) => api.request(
          'POST',
          '/conversations/history',
          body: query,
          timeout: const Duration(seconds: 90),
          abortTrigger: abort,
        ),
        abortTrigger: abortTrigger,
        accountId: accountId is String ? accountId : null,
      ) as Json;
      if (!authenticated || version != _sessionVersion) {
        throw const ApiFailure('登录状态已改变');
      }
      return result;
    } on ApiFailure catch (e) {
      if (e.status == 401 && authenticated && version == _sessionVersion) {
        await reportFailure(e);
      }
      rethrow;
    }
  }

  void cancelAbandonedConversationBodies() {
    for (final request in _conversationLoads.values) {
      if (!request.abort.isCompleted &&
          request.readers.every(
            (reader) => reader.shouldLoad?.call() == false,
          )) {
        request.abort.complete();
      }
    }
  }

  String _conversationBodyPath(ChatEntry entry) =>
      '/conversations/${entry.conversationId}/messages/${entry.id}';

  Future<MailDetail> conversationBody(
    ChatEntry entry, {
    bool Function()? shouldLoad,
  }) {
    final prefetched = entry.cachedDetail;
    final cached = prefetched ?? _conversationBodyPreviews.remove(entry);
    if (prefetched == null && cached != null) {
      _conversationBodyPreviews[entry] = cached;
    }
    final version = _sessionVersion;
    final path = _conversationBodyPath(entry);
    final requestKey = (version, path, entry.summary.id);
    final readKey = (version, path);
    final reader = (entry: entry, shouldLoad: shouldLoad);
    final readers = [reader];
    final pending = _conversationLoads[requestKey];
    if (pending != null && !pending.abort.isCompleted) {
      if (cached == null) {
        pending.readers.add(reader);
        return pending.future;
      }
      // The timeline already supplied this body, including for open readers.
      readers.addAll(pending.readers);
      pending.replacement.complete(cached);
      pending.abort.complete();
    }
    if (cached != null) {
      if (entry.outgoing ||
          !entry.summary.unread ||
          _pendingConversationReads.contains(readKey)) {
        return Future.value(cached);
      }
      final queued = _queuedConversationReads[readKey];
      if (queued != null) {
        // Keep the first queue position and consider readers still open then.
        queued.addAll(readers);
        return Future.value(cached);
      }
      _queuedConversationReads[readKey] = readers;
    }
    final currentScope = scope, client = api;
    late final abort = Completer<void>();
    final queueKey = (version, entry.summary.accountId);
    final previous = _bodyQueues[queueKey];
    final load = () async {
      await previous;
      if (cached != null) _queuedConversationReads.remove(readKey);
      if (!authenticated || version != _sessionVersion) {
        throw const ApiFailure('登录状态已改变');
      }
      if (cached != null) {
        if (account(entry.summary.accountId) != null &&
            readers.any((r) => r.shouldLoad?.call() != false)) {
          unawaited(
            _confirmConversationRead(
              client,
              version,
              currentScope,
              path,
              accountId: entry.summary.accountId,
              allowLegacyRead: true,
            ),
          );
        }
        return cached;
      }
      if (abort.isCompleted ||
          !readers.any((r) => r.shouldLoad?.call() != false)) {
        throw const ApiFailure('已离开该对话');
      }
      final MailDetail detail;
      try {
        detail = MailDetail.fromJson(
          await client.request(
            'GET',
            path,
            query: {'markSeen': 'false'},
            abortTrigger: abort.future,
          ),
        );
      } catch (e) {
        if (!abort.isCompleted && authenticated && version == _sessionVersion) {
          if (e is ApiFailure && e.status == 410) {
            // Only this status confirms that the server removed an obsolete cache entry.
            unawaited(_refreshReadCounts(client, version, currentScope));
            syncRevision++;
            notifyListeners();
          }
        }
        rethrow;
      }
      if (!authenticated || version != _sessionVersion) {
        throw const ApiFailure('登录状态已改变');
      }
      if (!abort.isCompleted &&
          detail.summary.id == entry.summary.id &&
          detail.summary.accountId == entry.summary.accountId &&
          account(entry.summary.accountId) != null &&
          (entry.outgoing || detail.contentVersion >= mailContentVersion)) {
        // A history result may share its body with a different timeline row.
        final timeline = _conversationPreviews[entry.conversationId]?.entries;
        final matched = timeline == null
            ? null
            : _matchingCachedBody(
                entry,
                _indexedTimeline(timeline)[(entry.id, entry.summary.id)],
                detail,
              );
        if (matched?.entry.cachedDetail == null) {
          _conversationBodyPreviews[matched?.entry ?? entry] =
              matched?.detail ?? detail;
          if (_conversationBodyPreviews.length > _conversationBodyPreviewLimit) {
            _conversationBodyPreviews.remove(
              _conversationBodyPreviews.keys.first,
            );
          }
        }
      }
      if (!abort.isCompleted &&
          readers.any(
            (r) =>
                r.shouldLoad?.call() != false &&
                !r.entry.outgoing &&
                (r.entry.summary.unread || detail.summary.unread),
          )) {
        if (detail.summary.unread) {
          unawaited(
            _confirmConversationRead(
              client,
              version,
              currentScope,
              path,
              accountId: entry.summary.accountId,
            ),
          );
        } else {
          // Older servers confirm Seen as part of the body request.
          unawaited(_refreshReadCounts(client, version, currentScope));
        }
      }
      return detail;
    }();
    final replacement = cached == null ? Completer<MailDetail>() : null;
    final result = replacement != null
        ? Future.any([
            load,
            replacement.future,
            // A reader can leave while its request is still queued.
            abort.future.then<Never>((_) {
              readers.clear();
              throw const ApiFailure('请求已取消');
            }),
          ]).whenComplete(() {
            if (identical(_conversationLoads[requestKey]?.abort, abort)) {
              _conversationLoads.remove(requestKey);
            }
          })
        : load;
    if (replacement != null) {
      _conversationLoads[requestKey] = (
        future: result,
        replacement: replacement,
        abort: abort,
        readers: readers,
      );
    }
    late final Future<void> tail;
    // Replacing a queued body must not let later requests pass the active one.
    tail = load
        .then<void>((_) {}, onError: (Object e, StackTrace stack) {})
        .whenComplete(() {
          if (identical(_bodyQueues[queueKey], tail)) {
            _bodyQueues.remove(queueKey);
          }
        });
    _bodyQueues[queueKey] = tail;
    return cached == null ? result : Future.value(cached);
  }

  Future<void> _confirmConversationRead(
    ApiClient client,
    int version,
    String currentScope,
    String path, {
    required String accountId,
    bool allowLegacyRead = false,
  }) async {
    bool current() =>
        authenticated &&
        version == _sessionVersion &&
        account(accountId) != null;
    final key = (version, path);
    if (!current() || !_pendingConversationReads.add(key)) return;
    try {
      try {
        await _sessionRequest(
          (abort) => allowLegacyRead
              ? _markCachedConversationRead(
                  client,
                  version,
                  path,
                  abortTrigger: abort,
                  current: current,
                )
              : client.request('PATCH', '$path/seen', abortTrigger: abort),
          accountId: accountId,
        );
      } on ApiFailure catch (e) {
        if (!current()) return;
        if (e.status != 410) {
          error = '邮件已显示，但已读状态未同步：$e';
          notifyListeners();
          return;
        }
        syncRevision++;
        notifyListeners();
      }
      // Reopening a cached row can still see its old unread flag during refresh.
      if (current()) await _refreshReadCounts(client, version, currentScope);
    } finally {
      _pendingConversationReads.remove(key);
    }
  }

  Future<void> _markCachedConversationRead(
    ApiClient client,
    int version,
    String path, {
    required Future<void> abortTrigger,
    required bool Function() current,
  }) async {
    if (_legacyReadVersion != version) {
      try {
        await client.request('PATCH', '$path/seen', abortTrigger: abortTrigger);
        return;
      } on ApiFailure catch (e) {
        if (!current()) return;
        final legacy =
            e.status == 405 ||
            (e.status == 500 &&
                (_legacyReadVersion == version ||
                    await _usesLegacyRead(client)));
        if (!legacy && e.status != 404) rethrow;
        if (!current()) return;
        if (legacy) _legacyReadVersion = version;
      }
    }
    // Older servers mark the message read when serving the full body.
    await client.request('GET', path, abortTrigger: abortTrigger);
  }

  Future<bool> _usesLegacyRead(ApiClient client) {
    final pending = _legacyReadCheck;
    if (pending != null) return pending;

    late final Future<bool> check;
    check = () async {
      try {
        final capabilities = await _sessionRequest(
          (abort) => client.request(
            'GET',
            '/system/capabilities',
            timeout: const Duration(seconds: 8),
            abortTrigger: abort,
          ),
        );
        return capabilities is Json &&
            capabilities['conversationView'] == true &&
            capabilities['conversationReadConfirmation'] != true;
      } on ApiFailure {
        return false;
      }
    }().whenComplete(() {
      if (identical(_legacyReadCheck, check)) _legacyReadCheck = null;
    });
    _legacyReadCheck = check;
    return check;
  }

  Future<void> removeAccount(String id) async {
    final client = api, version = _sessionVersion, currentScope = scope;
    await client.request('DELETE', '/accounts/$id');
    if (version == _sessionVersion) {
      _accountMutationRevision++;
      accounts = accounts.where((a) => a.id != id).toList();
      messages = messages.where((mail) => mail.accountId != id).toList();
      conversations = conversations
          .where((chat) => chat.accountIds.any((accountId) => accountId != id))
          .toList();
      _cancelAccountRequests(id);
      _messagePreviews.removeWhere((key, _) => key.$1 == id);
      _conversationPreviews.clear();
      _conversationBodyPreviews.removeWhere(
        (entry, _) => entry.summary.accountId == id,
      );
      notifyListeners();
    }
    await _clearAccountCache(currentScope, id, version);
    if (version != _sessionVersion) return;
    cancelMessageLoad();
    selectedMessageId = null;
    await refresh(force: true);
  }

  static const _mobilePushEnabled = bool.fromEnvironment(
    'MAILISLE_MOBILE_PUSH',
  );
  static const _pushChannel = MethodChannel('ac.answer.mailisle/mobile_push');
  Future<void>? _pushRegistration;

  String? get _mobilePushPlatform {
    if (kIsWeb) return null;
    if (defaultTargetPlatform.name == 'ohos') return 'ohos';
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'android',
      TargetPlatform.iOS => 'ios',
      _ => null,
    };
  }

  Future<String?> registerMobilePush({bool force = false}) async {
    if ((!_mobilePushEnabled && !force) || kIsWeb || !authenticated) {
      return null;
    }
    final platform = _mobilePushPlatform;
    if (platform == null) return '当前平台不支持系统原生推送';
    if (_pushRegistration != null) {
      await _pushRegistration;
      return null;
    }
    final client = api;
    final version = _sessionVersion;
    bool current() => authenticated && version == _sessionVersion;
    String? outcome;
    final registration = () async {
      try {
        final supported = await client.request(
          'GET',
          '/mobile-push',
          timeout: const Duration(seconds: 5),
        );
        if (!current() || supported is! List || !supported.contains(platform)) {
          outcome = '服务端尚未启用 $platform 原生推送通道';
          return;
        }
        final token = await _pushChannel
            .invokeMethod<String>('token')
            .timeout(const Duration(seconds: 35));
        if (!current()) return;
        const key = 'mobilePushInstallation';
        var installation = await storage.preference(key);
        if (token == null && installation == null) {
          outcome = '未获取到系统推送令牌（请检查通知权限与厂商推送证书配置）';
          return;
        }
        if (installation == null) {
          installation = const Uuid().v4();
          await storage.setPreference(key, installation);
        }
        if (!current()) return;
        await client.request(
          token == null ? 'DELETE' : 'PUT',
          '/mobile-push/$installation',
          body: token == null ? null : {'platform': platform, 'token': token},
        );
        outcome = token == null ? '已取消本机推送注册' : '本机推送已成功注册（$platform）';
      } on ApiFailure catch (e) {
        outcome = e.message;
      } on PlatformException catch (e) {
        outcome = e.message ?? '系统推送注册暂不可用';
      } on MissingPluginException {
        outcome = '当前构建未启用原生推送通道';
      } on TimeoutException {
        outcome = '获取系统推送令牌超时';
      }
    }();
    _pushRegistration = registration;
    try {
      await registration;
    } finally {
      if (identical(_pushRegistration, registration)) _pushRegistration = null;
    }
    return outcome;
  }

  Future<Json> loadPushSettings() async {
    final data = await api.request('GET', '/push/settings');
    return (data as Json);
  }

  Future<Json> updatePushShowPreview(bool showPreview) async {
    final data = await api.request(
      'PUT',
      '/push/settings',
      body: {'showPreview': showPreview},
    );
    return (data as Json);
  }

  Future<Json> createPushWebhook({
    required String name,
    required String kind,
    required String url,
    String? token,
  }) async {
    final data = await api.request(
      'POST',
      '/push/webhooks',
      body: {
        'name': name.trim(),
        'kind': kind,
        'url': url.trim(),
        if (token != null && token.trim().isNotEmpty) 'token': token.trim(),
        'enabled': true,
      },
    );
    return (data as Json);
  }

  Future<Json> togglePushWebhook(String id, bool enabled) async {
    final data = await api.request(
      'PUT',
      '/push/webhooks/${Uri.encodeComponent(id)}',
      body: {'enabled': enabled},
    );
    return (data as Json);
  }

  Future<void> deletePushWebhook(String id) async {
    await api.request('DELETE', '/push/webhooks/${Uri.encodeComponent(id)}');
  }

  Future<({bool ok, String message})> testPushWebhook(String id) async {
    final data =
        await api.request(
              'POST',
              '/push/webhooks/${Uri.encodeComponent(id)}/test',
            )
            as Json;
    return (
      ok: data['ok'] == true,
      message: (data['message'] as String?) ?? '',
    );
  }

  Future<void> reportFailure(Object e) async {
    error = e.toString();
    offline = e is ApiFailure && e.connectionUnavailable;
    if (e is ApiFailure && e.status == 401) await logout(remote: false);
    notifyListeners();
  }

  Future<void> logout({bool remote = true}) async {
    final client = api, previousServer = serverUrl;
    _pushRegistration = null;
    _prefetchTask = null;
    _prefetchedPreviews.clear();
    _invalidateSessionReads();
    _refreshTask = null;
    _readCountTask = null;
    if (remote) {
      try {
        await client.request('POST', '/auth/logout');
      } catch (_) {}
    }
    await storage.setToken(previousServer, null);
    await storage.setPreference('owner:$previousServer', null);
    // Drafts are owner-scoped and survive an expired session or routine logout.
    _generation++;
    api.token = null;
    authenticated = false;
    _cancelAttachmentRequests();
    accounts = [];
    messages = [];
    conversations = [];
    providers = [];
    folders = [];
    labels = const [];
    labelAssignments = const {};
    rules = const [];
    templates = const [];
    offlineOutbox = const [];
    flushingOutbox = false;
    selectedAccountId = null;
    selectedMessageId = null;
    folder = 'INBOX';
    refreshing = false;
    syncingChats = false;
    _syncWatched = false;
    offline = false;
    notifyListeners();
  }

  Future<void> deleteAccount(String password) async {
    final currentScope = scope;
    await api.request(
      'POST',
      '/auth/account/delete',
      body: {'password': password},
    );
    await logout(remote: false);
    await storage.clearScope(currentScope).catchError((Object _) {});
  }

  void setFilter(String value) {
    filter = value;
    notifyListeners();
  }

  void clearError() {
    error = null;
    notifyListeners();
  }

  Future<AttachmentHubPage> loadAttachmentsHub({
    String? accountId,
    String type = 'all',
    String? query,
    int limit = 80,
    int offset = 0,
  }) async {
    final data = await api.request(
      'GET',
      '/attachments',
      query: {
        if (accountId != null && accountId.isNotEmpty) 'accountId': accountId,
        'type': type,
        if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
        'limit': '$limit',
        'offset': '$offset',
      },
    );
    return AttachmentHubPage.fromJson((data as Json?) ?? const {});
  }

  Future<SubscriptionHubPage> loadSubscriptionsHub({
    String? accountId,
    String? query,
    int limit = 60,
  }) async {
    final data = await api.request(
      'GET',
      '/subscriptions',
      query: {
        if (accountId != null && accountId.isNotEmpty) 'accountId': accountId,
        if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
        'limit': '$limit',
      },
    );
    return SubscriptionHubPage.fromJson((data as Json?) ?? const {});
  }

  Future<UnsubscribeResult> unsubscribeSubscription({
    String? messageId,
    String? senderEmail,
  }) async {
    final data = await api.request(
      'POST',
      '/subscriptions/unsubscribe',
      body: {
        if (messageId != null && messageId.isNotEmpty) 'messageId': messageId,
        if (senderEmail != null && senderEmail.isNotEmpty)
          'senderEmail': senderEmail,
      },
    );
    return UnsubscribeResult.fromJson((data as Json?) ?? const {});
  }

  Future<BatchMailResult> cleanupSubscription(
    String senderEmail, {
    String action = 'ARCHIVE',
    String? accountId,
  }) async {
    final data = await api.request(
      'POST',
      '/subscriptions/cleanup',
      body: {
        'senderEmail': senderEmail,
        'action': action,
        if (accountId != null && accountId.isNotEmpty) 'accountId': accountId,
      },
    );
    final res = BatchMailResult.fromJson((data as Json?) ?? const {});
    if (res.succeeded.isNotEmpty) {
      await refresh(force: true);
    }
    return res;
  }

  static const _outboxCacheKey = 'offline-outbox-v1';

  Future<void> loadOfflineOutbox() async {
    if (!authenticated) return;
    final raw = await storage
        .cached(scope, _outboxCacheKey)
        .catchError((Object _) => null);
    if (raw is List) {
      offlineOutbox = raw
          .whereType<Json>()
          .map(OfflineOutboxItem.fromJson)
          .where((i) => i.requestId.isNotEmpty)
          .toList();
      notifyListeners();
    }
  }

  Future<void> _saveOfflineOutbox() async {
    if (!authenticated) return;
    await storage
        .cache(
          scope,
          _outboxCacheKey,
          offlineOutbox.map((e) => e.toJson()).toList(),
        )
        .catchError((Object _) {});
  }

  Future<void> enqueueOfflineMail(OfflineOutboxItem item) async {
    final next = [
      ...offlineOutbox.where((e) => e.requestId != item.requestId),
      item.copyWith(status: OfflineOutboxStatus.queued, clearError: true),
    ];
    offlineOutbox = next;
    notifyListeners();
    await _saveOfflineOutbox();
  }

  Future<void> removeOutboxItem(String requestId) async {
    offlineOutbox = offlineOutbox
        .where((e) => e.requestId != requestId)
        .toList();
    notifyListeners();
    await _saveOfflineOutbox();
  }

  /// Safely resolves an ambiguous outbox item via GET /send/{requestId}
  /// without ever automatically resending SMTP mail.
  Future<String?> verifyOutboxItemStatus(String requestId) async {
    final idx = offlineOutbox.indexWhere((e) => e.requestId == requestId);
    if (idx < 0) return null;
    final res = await api.request(
      'GET',
      '/send/${Uri.encodeComponent(requestId)}',
    );
    final status = (res is Json ? res['status'] as String? : null) ?? '';
    if (status == 'SENT') {
      await removeOutboxItem(requestId);
    } else if (status == 'FAILED') {
      final copy = [...offlineOutbox];
      copy[idx] = copy[idx].copyWith(
        status: OfflineOutboxStatus.failed,
        lastError: '服务器确认上次投递失败',
      );
      offlineOutbox = copy;
      notifyListeners();
      await _saveOfflineOutbox();
    }
    return status;
  }

  /// Flushes ONLY pre-connection `queued` items using their original immutable
  /// requestId. Ambiguous transport results move to `needsConfirmation` and are
  /// NEVER automatically retried (SMTP is non-idempotent).
  Future<int> flushOfflineOutbox() async {
    if (!authenticated || flushingOutbox) return 0;
    final queuedIds = offlineOutbox
        .where((e) => e.status == OfflineOutboxStatus.queued)
        .map((e) => e.requestId)
        .toList();
    if (queuedIds.isEmpty) return 0;
    flushingOutbox = true;
    notifyListeners();
    var sentCount = 0;
    try {
      for (final reqId in queuedIds) {
        if (!authenticated) break;
        final idx = offlineOutbox.indexWhere((e) => e.requestId == reqId);
        if (idx < 0 ||
            offlineOutbox[idx].status != OfflineOutboxStatus.queued) {
          continue;
        }
        final item = offlineOutbox[idx];
        final list = [...offlineOutbox];
        list[idx] = item.copyWith(
          status: OfflineOutboxStatus.sending,
          clearError: true,
        );
        offlineOutbox = list;
        notifyListeners();
        try {
          final result = await api.sendMail(item.toSendPayload(), const []);
          final status = result['status'] as String? ?? '';
          if (status == 'SENT') {
            sentCount++;
            offlineOutbox = offlineOutbox
                .where((e) => e.requestId != reqId)
                .toList();
          } else {
            final updated = [...offlineOutbox];
            final pos = updated.indexWhere((e) => e.requestId == reqId);
            if (pos >= 0) {
              updated[pos] = updated[pos].copyWith(
                status: OfflineOutboxStatus.needsConfirmation,
                lastError: '投递状态待确认（$status），请先核查原邮箱，避免重复发送',
              );
              offlineOutbox = updated;
            }
          }
        } on ApiFailure catch (e) {
          final updated = [...offlineOutbox];
          final pos = updated.indexWhere((e) => e.requestId == reqId);
          if (pos >= 0) {
            if (e.connectionUnavailable) {
              updated[pos] = updated[pos].copyWith(
                status: OfflineOutboxStatus.queued,
                lastError: '$e',
              );
              offlineOutbox = updated;
              break;
            } else if (e.status != null &&
                e.status! >= 400 &&
                e.status! < 500) {
              updated[pos] = updated[pos].copyWith(
                status: OfflineOutboxStatus.failed,
                lastError: '$e',
              );
              offlineOutbox = updated;
            } else {
              updated[pos] = updated[pos].copyWith(
                status: OfflineOutboxStatus.needsConfirmation,
                lastError: '$e',
              );
              offlineOutbox = updated;
            }
          }
        } catch (e) {
          final updated = [...offlineOutbox];
          final pos = updated.indexWhere((e) => e.requestId == reqId);
          if (pos >= 0) {
            updated[pos] = updated[pos].copyWith(
              status: OfflineOutboxStatus.needsConfirmation,
              lastError: '$e',
            );
            offlineOutbox = updated;
          }
        }
        await _saveOfflineOutbox();
        notifyListeners();
      }
    } finally {
      flushingOutbox = false;
      notifyListeners();
    }
    return sentCount;
  }

  @override
  void dispose() {
    _invalidateSessionReads();
    api.close();
    super.dispose();
  }
}
