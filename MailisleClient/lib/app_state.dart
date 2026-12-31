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
part 'app_state_conversations.dart';
part 'app_state_messages.dart';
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

  static String normalizeSubjectKey(String subject) => subject
      .trim()
      .replaceAll(
        RegExp(r'^((re|fwd?|fw|回复|转发)\s*[:：]\s*)+', caseSensitive: false),
        '',
      )
      .trim()
      .toLowerCase();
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
  bool singleKeyShortcuts = false;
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
  List<SavedSearchView> savedSearches = const [];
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
        storage.preference('ui_single_key_shortcuts'),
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
      singleKeyShortcuts = session[7] == '1' || session[7] == 'true';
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
    savedSearches = const [];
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
