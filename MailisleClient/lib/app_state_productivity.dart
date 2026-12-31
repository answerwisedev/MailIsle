part of 'app_state.dart';

extension AppStateProductivity on AppState {
  Future<ContactHistoryResponse> loadContactHistory(
    String email, {
    String? subject,
    int limit = 50,
    Future<void>? abortTrigger,
  }) async {
    final normalized = email.trim().toLowerCase();
    final contactId = sha256
        .convert(utf8.encode('contact|$normalized'))
        .toString();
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
          if (subject != null && subject.trim().isNotEmpty)
            'subject': subject.trim(),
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
      final subjectKey = subject == null
          ? ''
          : AppState.normalizeSubjectKey(subject);
      final items = list
          .take(limit)
          .map(
            (e) => ContactHistoryItem(
              id: e.id,
              summary: e.summary,
              outgoing: e.outgoing,
              sameSubject:
                  subjectKey.isNotEmpty &&
                  AppState.normalizeSubjectKey(e.summary.subject) == subjectKey,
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
    if (trimmed.isEmpty) {
      throw ApiFailure(trLocale('请输入回复内容', 'Please enter a reply'));
    }
    final targetAccount =
        account(replyTo.summary.accountId) ?? accounts.firstOrNull;
    if (targetAccount == null) {
      throw ApiFailure(trLocale('请先连接邮箱', 'Please connect a mailbox first'));
    }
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
    final subject =
        RegExp(r'^(re|回复)\s*[:：]', caseSensitive: false).hasMatch(rawSubject)
        ? rawSubject
        : 'Re: ${rawSubject.isEmpty ? trLocale('(无主题)', '(No subject)') : rawSubject}';
    final sig = signatureFor(targetAccount.id, fromEmail);
    final quote =
        '\n\n${trLocale('—— 原始邮件 ——', '—— Original Message ——')}\n> ${replyTo.bodyText.replaceAll('\n', '\n> ')}';
    final fullBody = sig.isEmpty
        ? '$trimmed$quote'
        : '$trimmed\n\n-- \n$sig$quote';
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
    _notify();
  }

  Future<MailLabelView> createLabel(String name, String color) async {
    final data = await api.request(
      'POST',
      '/labels',
      body: {'name': name, 'color': color},
    );
    final created = MailLabelView.fromJson(data as Json);
    labels = [...labels, created];
    _notify();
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
    _notify();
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
    _notify();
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
    _notify();
  }

  Future<MailRuleView> createRule(Json input) async {
    final data = await api.request('POST', '/rules', body: input);
    final created = MailRuleView.fromJson(data as Json);
    rules = [...rules, created];
    _notify();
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
    _notify();
    return updated;
  }

  Future<void> deleteRule(String id) async {
    await api.request('DELETE', '/rules/${Uri.encodeComponent(id)}');
    rules = rules.where((r) => r.id != id).toList();
    _notify();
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
    _notify();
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
    _notify();
    return created;
  }

  Future<void> deleteTemplate(String id) async {
    await api.request('DELETE', '/templates/${Uri.encodeComponent(id)}');
    templates = templates.where((t) => t.id != id).toList();
    _notify();
  }

  Future<void> loadSavedSearches() async {
    if (!authenticated) return;
    final data = await api.request('GET', '/saved-searches');
    if (data is! List) return;
    savedSearches = data
        .map((item) => SavedSearchView.fromJson(item as Json))
        .toList();
    _notify();
  }

  Future<SavedSearchView> createSavedSearch({
    required String name,
    required String query,
    String icon = 'search',
  }) async {
    final data = await api.request(
      'POST',
      '/saved-searches',
      body: {'name': name, 'query': query, 'icon': icon},
    );
    final created = SavedSearchView.fromJson(data as Json);
    savedSearches = [...savedSearches, created];
    _notify();
    return created;
  }

  Future<void> deleteSavedSearch(String id) async {
    await api.request('DELETE', '/saved-searches/${Uri.encodeComponent(id)}');
    savedSearches = savedSearches.where((s) => s.id != id).toList();
    _notify();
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
        query: {'limit': '$limit', if (trimmed.isNotEmpty) 'q': trimmed},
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

  Future<MailTranslation> translateMail({
    required String subject,
    required String text,
    String? html,
    required String targetLang,
    String sourceLang = 'auto',
  }) async {
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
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
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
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
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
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

  bool isMessagePinned(String messageId) =>
      pinnedMessageIds.contains(messageId);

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
      _notify();
    } catch (_) {}
  }

  Future<void> setMessagePinned(MailSummary summary, bool pinned) async {
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
    final prev = pinnedMessageIds;
    final next = Set<String>.from(prev);
    if (pinned) {
      next.add(summary.id);
    } else {
      next.remove(summary.id);
    }
    pinnedMessageIds = Set<String>.unmodifiable(next);
    _notify();
    try {
      await api.request(
        'PATCH',
        '/messages/${Uri.encodeComponent(summary.id)}/pin',
        body: {'pinned': pinned},
      );
    } catch (_) {
      pinnedMessageIds = prev;
      _notify();
      rethrow;
    }
  }

  Future<void> setMessageSnoozed(MailSummary summary, int? until) async {
    if (!authenticated) {
      throw ApiFailure(trLocale('请先登录', 'Please sign in first'));
    }
    final prev = snoozedMessages;
    final next = Map<String, int>.from(prev);
    if (until == null || until <= DateTime.now().millisecondsSinceEpoch) {
      next.remove(summary.id);
    } else {
      next[summary.id] = until;
    }
    snoozedMessages = Map<String, int>.unmodifiable(next);
    _notify();
    try {
      await api.request(
        'PATCH',
        '/messages/${Uri.encodeComponent(summary.id)}/snooze',
        body: {'until': until},
      );
    } catch (_) {
      snoozedMessages = prev;
      _notify();
      rethrow;
    }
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
}
