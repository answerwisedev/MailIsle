part of 'app_state.dart';

extension AppStateMessages on AppState {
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
      _notify();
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
            _notify();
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
          _notify();
        }),
      );
    }
    return detail;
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
    _notify();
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
      _notify();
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
        _notify();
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
            unawaited(loadLabels().catchError((_) {}));
          }
          unawaited(loadMessageTriageState());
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
      _notify();
    }

    if (optimistic) {
      _pendingRemovalKeys.add(targetKey);
      applyLocalRemoval();
      _notify();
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
      unawaited(loadLabels().catchError((_) {}));
    }
    if (pinnedMessageIds.contains(summary.id) ||
        snoozedMessages.containsKey(summary.id)) {
      unawaited(loadMessageTriageState());
    }
    if (!optimistic) {
      applyLocalRemoval();
      _notify();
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
        _notify();
        unawaited(loadInbox().catchError((_) {}));
        unawaited(loadConversations().catchError((_) {}));
        if (labels.isNotEmpty) unawaited(loadLabels().catchError((_) {}));
        unawaited(loadMessageTriageState());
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
      _notify();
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

}
