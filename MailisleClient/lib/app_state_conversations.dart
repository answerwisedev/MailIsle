part of 'app_state.dart';

extension AppStateConversations on AppState {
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
    _notify();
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
        _notify();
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
    if (next != null || afterSync) _notify();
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
    _notify();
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
        _notify();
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
      _notify();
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
      _notify();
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
    _notify();
    return () {
      if (version == _sessionVersion &&
          _pendingConversationMailActions.remove(id)) {
        _notify();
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
        AppState._conversationBodyPreviewLimit - _conversationBodyPreviews.length;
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
      _notify();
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
            _notify();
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
          if (_conversationBodyPreviews.length >
              AppState._conversationBodyPreviewLimit) {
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
          _notify();
          return;
        }
        syncRevision++;
        _notify();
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

}
