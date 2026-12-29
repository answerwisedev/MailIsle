import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import 'api_client.dart';
import 'draft_attachment.dart';
import 'locale.dart';
import 'mail_media.dart';
import 'models.dart';
import 'offline_outbox.dart';
import 'storage/client_storage.dart';

part 'app_state_outbox.dart';
part 'app_state_prefs.dart';
part 'app_state_productivity.dart';
part 'app_state_security.dart';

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
       localeCode = initialLocaleCode == 'en' ? 'en' : 'zh' {
    setActiveLocaleCode(localeCode);
  }
  final ClientStorage storage;
  final ApiClient Function(String) _apiFactory;
  late ApiClient api;
  void _notify() => notifyListeners();
  bool starting = true,
      authenticated = false,
      initialized = true,
      allowRegistration = false,
      passwordRecovery = false,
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
  List<String> socialProviders = const [];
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
  final _pendingRemovalKeys = <(String, String)>{};
  final _prefetchingKeys = <(String, String)>{};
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
        throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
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
        setActiveLocaleCode(localeCode);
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
            throw ApiFailure(
              trLocale('登录状态已改变', 'Sign-in status has changed'),
              401,
            );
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
        passwordRecovery = status.passwordRecovery;
        socialProviders = status.socialProviders;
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
            passwordRecovery = status.passwordRecovery;
            socialProviders = status.socialProviders;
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

  Future<
    ({
      bool initialized,
      bool allowRegistration,
      bool passwordRecovery,
      List<String> socialProviders,
    })
  >
  _serverStatus(ApiClient client) async {
    if (_verifiedLoginServer == client.baseUrl) _verifiedLoginServer = null;
    final status = await client.request('GET', '/system/status') as Json;
    final ready = status['initialized'] as bool? ?? true;
    final canRegister = status['allowRegistration'] == true;
    final social = ((status['socialProviders'] as List?) ?? const [])
        .map((e) => e.toString().toLowerCase())
        .where((e) => e == 'google' || e == 'apple')
        .toList(growable: false);
    if (ready || canRegister) _verifiedLoginServer = client.baseUrl;
    return (
      initialized: ready,
      allowRegistration: canRegister,
      passwordRecovery: status['passwordRecovery'] == true,
      socialProviders: List<String>.unmodifiable(social),
    );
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
        passwordRecovery = status.passwordRecovery;
        socialProviders = status.socialProviders;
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
    final ({
      bool initialized,
      bool allowRegistration,
      bool passwordRecovery,
      List<String> socialProviders,
    })
    statusOnServer;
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
    passwordRecovery = statusOnServer.passwordRecovery;
    socialProviders = statusOnServer.socialProviders;
    await storage.setPreference('serverUrl', serverUrl);
    error = null;
    offline = false;
    notifyListeners();
  }

  Future<({String flowId, String authorizeUrl})> startSocialAuth(
    String provider,
  ) async {
    final data =
        await api.request(
              'POST',
              '/auth/social/start',
              body: {'provider': provider},
            )
            as Json;
    return (
      flowId: data['flowId'] as String,
      authorizeUrl: data['authorizeUrl'] as String,
    );
  }

  Future<Json> pollSocialAuth(String flowId) async =>
      await api.request(
            'GET',
            '/auth/social/flows/${Uri.encodeComponent(flowId)}',
          )
          as Json;

  Future<void> completeSocialAuth(Json authData) => _applyAuthResult(authData);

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
    _pendingRemovalKeys.clear();
    _prefetchingKeys.clear();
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
      throw ApiFailure(
        trLocale('会话变更尚未同步', 'Conversation changes have not synced yet'),
      );
    }
  }

  Future<void> refreshChangedInbox() async {
    final previous = _generation, version = _sessionVersion, key = inboxKey;
    await loadInbox(cached: true, force: true);
    if (authenticated && version == _sessionVersion && key == inboxKey &&
        _confirmedInbox <= previous) {
      throw ApiFailure(
        trLocale('邮件变更尚未同步', 'Mail changes have not synced yet'),
      );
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
        ? ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'))
        : ApiFailure(
            trLocale('此邮箱连接已移除', 'This mailbox connection has been removed'),
          );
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
      final base = _pendingRemovalKeys.isEmpty
          ? list
          : list
              .where(
                (mail) =>
                    !_pendingRemovalKeys.contains((mail.accountId, mail.id)),
              )
              .toList();
      if (readUpdates.isEmpty) return base;
      List<MailSummary>? updated;
      for (final (index, mail) in base.indexed) {
        final unread = readUpdates[(mail.accountId, mail.id)];
        if (unread != null && unread != mail.unread) {
          (updated ??= List.of(base))[index] = mail.withUnread(unread);
        }
      }
      return updated ?? base;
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
            mailboxWarnings = [
              ...mailboxWarnings,
              trLocale('本机缓存暂不可读', 'Local cache is temporarily unreadable'),
            ];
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
  Future<void> prefetchTopMessages({int count = 16}) {
    if (!authenticated || messages.isEmpty || _prefetchTask != null) {
      return _prefetchTask ?? Future.value();
    }
    final version = _sessionVersion;
    final currentScope = scope;
    final client = api;
    final candidates = messages.take(30).toList(growable: false);
    final task = () async {
      bool current() => authenticated && version == _sessionVersion;
      await _warmDiskBodies(currentScope, version, candidates);
      final queue = [
        for (final m in candidates)
          if (!_messagePreviews.containsKey((m.accountId, m.id)) &&
              !_prefetchedPreviews.containsKey((m.accountId, m.id)) &&
              !_prefetchingKeys.contains((m.accountId, m.id)))
            m,
      ].take(count).toList(growable: false);
      if (queue.isEmpty) return;
      var cursor = 0;
      const concurrency = 3;
      Future<void> worker() async {
        while (current()) {
          if (cursor >= queue.length) return;
          final m = queue[cursor++];
          final key = (m.accountId, m.id);
          if (_messagePreviews.containsKey(key) ||
              _prefetchedPreviews.containsKey(key) ||
              !_prefetchingKeys.add(key)) {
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
            }
          } catch (_) {
            // Prefetch is strictly best-effort and must never surface errors.
          } finally {
            _prefetchingKeys.remove(key);
          }
        }
      }

      await Future.wait([
        for (var i = 0; i < concurrency && i < queue.length; i++) worker(),
      ]);
    }();
    _prefetchTask = task.whenComplete(() {
      if (identical(_prefetchTask, task)) _prefetchTask = null;
    });
    return _prefetchTask!;
  }

  /// Prefetches immediate neighbor messages around [messageId] so J/K stepping
  /// and delete-then-next feel instantaneous.
  Future<void> prefetchAdjacentMessages(String messageId) async {
    if (!authenticated || messages.isEmpty) return;
    final idx = messages.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    final version = _sessionVersion;
    final currentScope = scope;
    final client = api;
    final neighbors = <MailSummary>[
      if (idx + 1 < messages.length) messages[idx + 1],
      if (idx - 1 >= 0) messages[idx - 1],
      if (idx + 2 < messages.length) messages[idx + 2],
    ];
    await _warmDiskBodies(currentScope, version, neighbors);
    await Future.wait([
      for (final m in neighbors)
        () async {
          if (!authenticated || version != _sessionVersion) return;
          final key = (m.accountId, m.id);
          if (_messagePreviews.containsKey(key) ||
              _prefetchedPreviews.containsKey(key) ||
              !_prefetchingKeys.add(key)) {
            return;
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
            if (!authenticated || version != _sessionVersion) return;
            if (result is Json) {
              _storePrefetchedPreview(key, MailDetail.fromJson(result), etag);
              unawaited(
                storage
                    .cache(currentScope, 'body:${m.id}', result)
                    .catchError((Object _) {}),
              );
            }
          } catch (_) {
          } finally {
            _prefetchingKeys.remove(key);
          }
        }(),
    ]);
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
          error = trLocale(
            '邮件已加载，但已读状态未同步：$e',
            'Message loaded, but read status failed to sync: $e',
          );
          notifyListeners();
        }),
      );
    }
    return detail;
  }

  static String normalizeSubjectKey(String subject) => subject
      .trim()
      .replaceAll(
        RegExp(r'^((re|fwd?|fw|回复|转发)\s*[:：]\s*)+', caseSensitive: false),
        '',
      )
      .trim()
      .toLowerCase();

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

  Future<BatchMailResult> batchMailAction(
    List<MailSummary> targets,
    String action, {
    String? folder,
  }) async {
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
    if (action == 'PERMANENT_DELETE' && !targets.every(isTrashMessage)) {
      throw ApiFailure(
        trLocale(
          '只能永久删除当前垃圾箱的邮件',
          'You can only permanently delete messages in the current Trash folder',
        ),
      );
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
      if (labels.isNotEmpty) unawaited(this.loadLabels().catchError((_) {}));
      unawaited(this.loadMessageTriageState());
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
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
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
    optimistic: true,
    unconfirmedMessage: trLocale(
      '移入垃圾箱的结果待确认，请刷新并检查原邮箱',
      'Move to Trash result unconfirmed. Please refresh and check the original mailbox',
    ),
  );

  Future<String?> archiveMessage(MailSummary summary) => _mutateMessageRemoval(
    summary,
    method: 'POST',
    path: '/messages/${Uri.encodeComponent(summary.id)}/archive',
    optimistic: true,
    unconfirmedMessage: trLocale(
      '归档结果待确认，请刷新并检查原邮箱',
      'Archive result unconfirmed. Please refresh and check the original mailbox',
    ),
  );

  Future<String?> spamMessage(MailSummary summary) => _mutateMessageRemoval(
    summary,
    method: 'POST',
    path: '/messages/${Uri.encodeComponent(summary.id)}/spam',
    optimistic: true,
    unconfirmedMessage: trLocale(
      '标记垃圾邮件的结果待确认，请刷新并检查原邮箱',
      'Mark as spam result unconfirmed. Please refresh and check the original mailbox',
    ),
  );

  Future<String?> moveMessage(MailSummary summary, String targetFolder) =>
      _mutateMessageRemoval(
        summary,
        method: 'POST',
        path: '/messages/${Uri.encodeComponent(summary.id)}/move',
        body: {'folder': targetFolder},
        optimistic: true,
        unconfirmedMessage: trLocale(
          '移动邮件的结果待确认，请刷新并检查原邮箱',
          'Move message result unconfirmed. Please refresh and check the original mailbox',
        ),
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
      throw ApiFailure(
        trLocale('请打开原邮箱垃圾箱', 'Please open the original mailbox Trash folder'),
      );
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
      throw ApiFailure(
        trLocale('请重新确认垃圾箱', 'Please confirm the Trash folder again'),
      );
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
          if (labels.isNotEmpty) {
            unawaited(this.loadLabels().catchError((_) {}));
          }
          unawaited(this.loadMessageTriageState());
        }
      }
    }
  }

  Future<void> permanentlyDelete(MailSummary summary) async {
    if (!authenticated || !isTrashMessage(summary)) {
      throw ApiFailure(
        trLocale(
          '请从原邮箱的垃圾箱打开这封邮件',
          'Please open this message from the original mailbox Trash folder',
        ),
      );
    }
    await _mutateMessageRemoval(
      summary,
      method: 'DELETE',
      path: '/messages/${Uri.encodeComponent(summary.id)}',
      unconfirmedMessage: trLocale(
        '永久删除结果待确认，请刷新并检查原邮箱',
        'Permanent deletion result unconfirmed. Please refresh and check the original mailbox',
      ),
    );
  }

  Future<String?> _mutateMessageRemoval(
    MailSummary summary, {
    required String method,
    required String path,
    Json? body,
    bool optimistic = false,
    required String unconfirmedMessage,
  }) async {
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
    final key = inboxKey, version = _sessionVersion, currentScope = scope;
    final targetKey = (summary.accountId, summary.id);

    List<MailSummary> withoutMessage(List<MailSummary> items) => items
        .where(
          (item) =>
              item.accountId != summary.accountId || item.id != summary.id,
        )
        .toList();

    void discardValidator(String k, List<MailSummary> items) {
      _inboxSnapshots[items] = (
        version: version,
        key: k,
        rows: null,
        etag: null,
      );
    }

    int? removedIndex;
    final prevRecentIndices = <String, int>{};
    String? prevSelectedId;
    final cached = <String, List<MailSummary>>{};

    void applyLocalRemoval() {
      _messagePreviews.remove(targetKey);
      _prefetchedPreviews.remove(targetKey);
      if (selectedMessageId == summary.id) {
        prevSelectedId = selectedMessageId;
        cancelMessageLoad();
        selectedMessageId = null;
      }
      _recentInboxes.updateAll((k, items) {
        final idx = items.indexWhere(
          (item) =>
              item.accountId == summary.accountId && item.id == summary.id,
        );
        if (idx < 0) return items;
        prevRecentIndices.putIfAbsent(k, () => idx);
        final next = withoutMessage(items);
        discardValidator(k, next);
        return cached[k] = next;
      });
      final displayedKey = inboxKey;
      final idx = messages.indexWhere(
        (item) => item.accountId == summary.accountId && item.id == summary.id,
      );
      if (idx >= 0) {
        removedIndex ??= idx;
      }
      final next = withoutMessage(messages);
      if (displayedKey == key || next.length != messages.length) {
        _generation++;
        _cancelInboxRequest();
        refreshing = false;
        messages = cached[displayedKey] = next;
        discardValidator(displayedKey, next);
      }
    }

    void rollbackLocalRemoval() {
      if (version != _sessionVersion || account(summary.accountId) == null) {
        return;
      }
      for (final entry in prevRecentIndices.entries) {
        final items = _recentInboxes[entry.key];
        if (items == null) continue;
        final exists = items.any(
          (item) =>
              item.accountId == summary.accountId && item.id == summary.id,
        );
        if (!exists) {
          final restored = List.of(items);
          restored.insert(entry.value.clamp(0, restored.length), summary);
          _recentInboxes[entry.key] = restored;
          discardValidator(entry.key, restored);
        }
      }
      if (removedIndex != null && inboxKey == key) {
        final exists = messages.any(
          (item) =>
              item.accountId == summary.accountId && item.id == summary.id,
        );
        if (!exists) {
          final restored = List.of(messages);
          restored.insert(removedIndex!.clamp(0, restored.length), summary);
          messages = restored;
          discardValidator(inboxKey, restored);
        }
      }
      if (prevSelectedId == summary.id && selectedMessageId == null) {
        selectedMessageId = prevSelectedId;
      }
      notifyListeners();
    }

    if (optimistic) {
      _pendingRemovalKeys.add(targetKey);
      applyLocalRemoval();
      notifyListeners();
    }

    final dynamic result;
    try {
      result = await api.request(
        method,
        path,
        body: body,
        query: method == 'POST' ? const {'receipt': 'true'} : null,
      );
      if (result != true && !(result is Json && result['ok'] == true)) {
        throw ApiFailure(unconfirmedMessage);
      }
    } catch (_) {
      if (optimistic) {
        _pendingRemovalKeys.remove(targetKey);
        rollbackLocalRemoval();
      }
      rethrow;
    }

    if (optimistic) {
      _pendingRemovalKeys.remove(targetKey);
    }
    if (version != _sessionVersion || account(summary.accountId) == null) {
      return null;
    }

    if (labelAssignments.containsKey(summary.id)) {
      unawaited(this.loadLabels().catchError((_) {}));
    }
    if (pinnedMessageIds.contains(summary.id) ||
        snoozedMessages.containsKey(summary.id)) {
      unawaited(this.loadMessageTriageState());
    }
    if (!optimistic) {
      applyLocalRemoval();
      notifyListeners();
    }
    final reload = inboxKey == key && (!optimistic || messages.isEmpty);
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
    _pendingRemovalKeys.clear();
    _prefetchingKeys.clear();
        syncRevision++;
        notifyListeners();
        unawaited(loadInbox().catchError((_) {}));
        unawaited(loadConversations().catchError((_) {}));
        if (labels.isNotEmpty) unawaited(this.loadLabels().catchError((_) {}));
        unawaited(this.loadMessageTriageState());
      }
    }
    if (version != _sessionVersion) return;
    if (result.failed.isNotEmpty) {
      throw ApiFailure(
        trLocale(
          '已撤销 ${result.succeeded.length} 封，${result.failed.length} 封未恢复，请刷新核对',
          'Undone ${result.succeeded.length}, ${result.failed.length} not restored. Please refresh to verify',
        ),
      );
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
        throw ApiFailure(
          trLocale(
            '邮箱仍在后台同步，已收到的邮件可以继续查看，请稍后刷新',
            'Mailbox is still syncing in the background. You can view received messages and refresh later',
          ),
        );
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
    if (error ==
        trLocale(
          '部分邮件的已读状态未同步，请稍后重试',
          'Read status for some messages failed to sync. Please try again later',
        )) {
      error = null;
    }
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
        error = trLocale(
          '部分邮件的已读状态未同步，请稍后重试',
          'Read status for some messages failed to sync. Please try again later',
        );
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
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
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
      throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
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
        throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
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
        throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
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
        throw ApiFailure(trLocale('已离开该对话', 'Left this conversation'));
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
        throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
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
              throw ApiFailure(trLocale('请求已取消', 'Request cancelled'));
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
          error = trLocale(
            '邮件已显示，但已读状态未同步：$e',
            'Message displayed, but read status failed to sync: $e',
          );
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

  Future<void>? _pushRegistration;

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

  @override
  void dispose() {
    _invalidateSessionReads();
    api.close();
    super.dispose();
  }
}
