import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../api_client.dart';
import '../app_state.dart';
import '../draft_attachment.dart';
import '../draft_sync.dart';
import '../mail_history.dart';
import '../models.dart';
import 'chat_bubble.dart';
import 'chat_widgets.dart';
import 'draft_attachments.dart';
import 'message_reader.dart';
import 'theme.dart';

class ChatPane extends StatefulWidget {
  const ChatPane({
    super.key,
    required this.conversation,
    this.onBack,
    this.focused,
    this.draft,
    this.openingTimeline,
  });
  final ChatConversation conversation;
  final VoidCallback? onBack;
  final ChatEntry? focused;
  final DraftSummary? draft;
  final Completer<bool>? openingTimeline;
  @override
  State<ChatPane> createState() => _ChatPaneState();
}

class _ChatPaneState extends State<ChatPane> {
  final _body = TextEditingController(), _subject = TextEditingController();
  final _draftNotice = ValueNotifier<String?>(null);
  final _scroll = ScrollController();
  final _focus = FocusNode();
  final _bodies = <String, ({
    String locator,
    Future<MailDetail> future,
    MailDetail? prefetched,
  })>{};
  final _loadedBodies = Expando<MailDetail>();
  final _groupedSubjects = Expando<String>();
  Future<MailDetail>? _originalBody;
  bool _closing = false;
  late AppState _state;
  late String _scope;
  late DraftSync _draftSync;
  late String _initialSubject;
  List<ChatEntry> _entries = [];
  String? _timelineETag;
  String? _timelineError;
  List<DraftAttachment> _attachments = [];
  bool _pickingAttachments = false;
  late ChatEntry? _focused = widget.focused;
  final _older = <String, ChatEntry>{};
  List<ChatEntry>? _sortedTimeline;
  Map<String, int> _timelineIndices = const {};
  List<MailAccount>? _timelineAccounts;
  MailHistory? _history;
  bool _pagedTimeline = false, _cachedHistoryDone = false;
  ({int at, String id})? _historyCursor;
  Completer<void>? _cachedHistoryRequest;
  String? _historyError;
  bool _loadingHistory = false;
  List<String> _to = [], _cc = [];
  String? _from, _error, _status, _replyTo, _legacyDraftKey;
  String? _draftReplyTo;
  String? _remoteReplyTo;
  late String _accountId;
  String _requestId = const Uuid().v4();
  Json? _submitted;
  Json _lastDraft = {};
  bool _bound = false, _busy = false, _loading = true, _restoring = true;
  Timer? _saveTimer;
  Timer? _retryTimer;
  AppLifecycleListener? _lifecycle;
  bool _mailOptions = false;
  int _mailActionEpoch = 0;
  int _reloadGeneration = 0;
  Completer<void>? _reloadAbort;
  bool _reloadAfterPending = false;
  late (int, int?, int?) _observedTimeline;
  Object? _observedStarRevision;
  (int, int?, int?) get _timelineVersion {
    final conversation = _state.conversation(widget.conversation.id);
    return (_state.syncRevision, conversation?.lastAt, conversation?.messageCount);
  }
  String? get _latestReplyTo =>
      _remoteReplyTo ??
      _entries.reversed
          .where((entry) => entry.summary.accountId == _accountId)
          .firstOrNull
          ?.summary
          .messageId;
  String? get _currentReplyTarget => _focused?.summary.accountId == _accountId
      ? _focused?.summary.messageId
      : _latestReplyTo;
  // Preserve the old per-account single-recipient draft key while contacts merge.
  String get _draftKey =>
      'chat-draft:${sha256.convert(utf8.encode('$_accountId|${widget.conversation.contactEmail}'))}';

  String _groupedSubject(MailSummary summary) =>
      _groupedSubjects[summary] ??= conversationSubject(summary.subject);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_bound) return;
    _bound = true;
    _state = context.read<AppState>();
    _scope = _state.scope;
    _observedTimeline = _timelineVersion;
    _observedStarRevision = _state.conversationStarRevision(
      widget.conversation.id,
    );
    _state.addListener(_stateChanged);
    _accountId = widget.conversation.accountId;
    _from = widget.conversation.accountEmail;
    _to = [widget.conversation.contactEmail];
    _cc = [];
    _subject.text =
        _focused?.summary.subject ?? widget.conversation.lastSubject;
    _initialSubject = _subject.text;
    _draftSync = DraftSync(
      _state,
      _draftKey,
      selected: widget.draft,
      contactEmail: widget.conversation.contactEmail,
    );
    final preview = _focused == null
        ? _state.conversationPreview(widget.conversation.id)
        : null;
    if (preview != null && !preview.unreadOnly) {
      _entries = preview.entries;
      _timelineETag = preview.etag;
      _replyTo = _latestReplyTo;
    }
    if (_focused != null || (preview != null && !preview.unreadOnly)) {
      _loading = false;
    }
    unawaited(_restore());
    unawaited(_reload());
    _retryTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_draftSync.needsSync) _scheduleSave();
    });
    _lifecycle = AppLifecycleListener(
      onInactive: _flush,
      onResume: () {
        if (_draftSync.needsSync) _flush();
      },
    );
  }

  void _stateChanged() {
    if (!mounted || !_state.authenticated || _state.scope != _scope) return;
    final version = _timelineVersion;
    final id = widget.conversation.id;
    final starRevision = _state.conversationStarRevision(id);
    if (starRevision != null &&
        !identical(starRevision, _observedStarRevision)) {
      _observedStarRevision = starRevision;
      final preview = _focused == null ? _state.conversationPreview(id) : null;
      if (preview != null) {
        setState(() {
          _entries = preview.unreadOnly
              ? _mergeVisible(preview.entries)
              : preview.entries;
          _timelineETag = preview.etag;
          _sortedTimeline = null;
          _loading = false;
          if (_status == null) _replyTo = _draftReplyTo ?? _latestReplyTo;
        });
        if (_reloadAbort != null) {
          // A response requested before confirmation can carry the old flag.
          _observedTimeline = version;
          unawaited(_reload());
          return;
        }
      }
    }
    if (_observedTimeline != version) {
      final latestChanged = _observedTimeline.$2 != version.$2 ||
          _observedTimeline.$3 != version.$3;
      _observedTimeline = version;
      // Replace an initial request only when the visible conversation changed.
      if (_reloadAbort == null || (_loading && latestChanged)) {
        unawaited(_reload());
      }
    }
  }

  Future<void> _restore() async {
    bool active() => mounted && !_closing;
    final initialBody = _body.text, initialSubject = _subject.text;
    var previewing = false, migrateLegacy = false, resumeUpload = false;
    try {
      final snapshot = await _draftSync.restore(
        onPendingUpload: () {
          if (!active()) return;
          if (_restoring) {
            resumeUpload = true;
          } else {
            _scheduleSave();
          }
        },
        onTextPreview: (text) {
          if (!active()) return;
          previewing = true;
          if (text.subject case final subject?) _subject.text = subject;
          if (text.body case final body?) _body.text = body;
        },
        meaningful: (draft) =>
            (draft['bodyText'] as String? ?? '').trim().isNotEmpty ||
            (draft['subject'] as String? ?? _initialSubject) != _initialSubject,
      );
      if (!active()) return;
      Json? saved = snapshot?.data;
      final attachments = snapshot?.files ?? <DraftAttachment>[];
      if (_draftSync.selected == null &&
          (saved == null ||
              (saved['status'] == null &&
                  attachments.isEmpty &&
                  (saved['bodyText'] ?? '').toString().isEmpty &&
                  (saved['subject'] ?? _initialSubject) == _initialSubject))) {
        final keys =
            (widget.conversation.legacyConversationIds[_accountId] ??
                    const <String>[])
                .map((id) => 'chat-draft:$id')
                .where((key) => key != _draftSync.slot)
                .toList();
        final drafts = keys.isEmpty
            ? const <String, dynamic>{}
            : await _state.storage.cachedEntries(_scope, keys);
        if (!active()) return;
        final legacy = <(String, Json)>[];
        for (final key in keys) {
          final draft = drafts[key] as Json?;
          if (draft != null &&
              (draft['status'] != null ||
                  (draft['bodyText'] ?? '').toString().isNotEmpty)) {
            legacy.add((key, draft));
          }
        }
        if (legacy.isNotEmpty) {
          final item =
              legacy.where((d) => d.$2['status'] != null).firstOrNull ??
              legacy.first;
          _legacyDraftKey = item.$1;
          saved = item.$2;
        }
      }
      if (saved == null && previewing) {
        _subject.text = initialSubject;
        _body.text = initialBody;
      }
      previewing = false;
      _attachments = attachments;
      if (saved != null) {
        _body.text = saved['bodyText'] ?? '';
        _subject.text = saved['subject'] ?? initialSubject;
        final a = _state.account(_accountId);
        if (a?.identities.any((i) => i.email == saved!['from']) == true) {
          _from = saved['from'];
        }
        _requestId = saved['requestId'] ?? _requestId;
        _draftReplyTo = saved['inReplyTo'];
        _replyTo = _draftReplyTo ?? _replyTo;
        _status = saved['status'];
        _submitted = saved['submitted'];
        if (_status != null && _submitted != null) {
          _to = (_submitted!['to'] as List).cast<String>();
          _cc = (_submitted!['cc'] as List? ?? []).cast<String>();
        }
        migrateLegacy = _legacyDraftKey != null;
      }
    } catch (e) {
      if (active()) {
        if (previewing) {
          _subject.text = initialSubject;
          _body.text = initialBody;
        }
        setState(() => _error = trLocale('草稿读取失败：$e', 'Failed to load draft: $e'));
      }
    } finally {
      if (active()) {
        _draftNotice.value = _draftSync.notice;
        setState(() => _restoring = false);
        if (migrateLegacy) _flush();
        if (resumeUpload) _scheduleSave();
      }
    }
  }

  void _cancelReload() {
    final abort = _reloadAbort;
    _reloadAbort = null;
    _reloadAfterPending = false;
    abort?.complete();
  }

  List<ChatEntry> _mergeVisible(List<ChatEntry> entries) => {
    for (final entry in _entries) entry.id: entry,
    for (final entry in entries) entry.id: entry,
  }.values.toList();

  void _finishOpening(bool success) {
    final opening = widget.openingTimeline;
    if (opening != null && !opening.isCompleted) opening.complete(success);
  }

  Future<void> _reload({String? sentMessageId}) async {
    if (_closing) return;
    final generation = ++_reloadGeneration;
    _cancelReload();
    final focused = _focused;
    if (focused != null && focused.summary.accountId == _accountId) {
      // The focused message already supplies the reply target for this mailbox.
      if (_status == null) {
        _replyTo = _draftReplyTo ?? focused.summary.messageId;
      }
      return;
    }
    if (!_loading && _timelineError != null && _timeline.isEmpty) {
      setState(() => _loading = true);
    }
    final requestedTimeline = _observedTimeline;
    final replyAccount = _accountId;
    final session = _state.sessionVersion;
    final abort = _reloadAbort = Completer<void>();
    bool current() =>
        mounted &&
        generation == _reloadGeneration &&
        _state.authenticated &&
        _state.sessionVersion == session &&
        _scope == _state.scope;

    try {
      final epoch = _mailActionEpoch;
      final result = await _state.conversationMessages(
        widget.conversation.id,
        abortTrigger: abort.future,
        ifNoneMatch: sentMessageId == null ? _timelineETag : null,
        unreadOnly: true,
        sentAccount: sentMessageId == null ? null : replyAccount,
        sentMessageId: sentMessageId,
        replyAccount: replyAccount,
      );
      if (!current() || epoch != _mailActionEpoch) return;
      final data = result.entries;
      final paged = data == null ? _pagedTimeline : result.paged;
      final visible = data != null && paged ? _mergeVisible(data) : data;
      final changed = visible != null && !listEquals(visible, _entries);
      final nearBottom = !_scroll.hasClients || _scroll.offset < 100;
      _timelineETag = sentMessageId == null ? result.etag : null;
      if (data != null) {
        if (replyAccount == _accountId) _remoteReplyTo = result.replyTo;
        _state.rememberConversation(
          widget.conversation.id,
          data,
          _timelineETag,
          unreadOnly: paged,
        );
      }
      if (changed ||
          _loading ||
          _timelineError != null ||
          paged != _pagedTimeline) {
        setState(() {
          if (changed) {
            _entries = visible;
            _sortedTimeline = null;
          }
          _pagedTimeline = paged;
          _loading = false;
          _timelineError = null;
        });
      }
      _finishOpening(true);
      if (_status == null) {
        _replyTo = _draftReplyTo ?? _currentReplyTarget;
        _to = [widget.conversation.contactEmail];
        _cc = [];
      }
      if (changed && nearBottom && _focused == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (current() &&
              _scroll.hasClients &&
              !_scroll.position.isScrollingNotifier.value &&
              _scroll.offset > 0 &&
              _scroll.offset < 100) {
            _scroll.jumpTo(0);
          }
        });
      }
    } catch (e) {
      if (current()) {
        _finishOpening(false);
        if (e is ApiFailure && e.status == 401) {
          await _state.reportFailure(e);
          return;
        }
        setState(() {
          _timelineError = '$e';
          _loading = false;
        });
      }
    } finally {
      if (identical(_reloadAbort, abort)) {
        final needsReload =
            _reloadAfterPending || _observedTimeline != requestedTimeline;
        _reloadAbort = null;
        _reloadAfterPending = false;
        // Refreshes received during this request share one follow-up.
        if (current() && needsReload) {
          unawaited(_reload());
        }
      }
    }
  }

  List<ChatEntry> get _timeline {
    final accounts = _state.accounts;
    final cached = _sortedTimeline;
    if (cached != null && identical(accounts, _timelineAccounts)) return cached;

    final accountIds = accounts.map((account) => account.id).toSet();
    final focused = _focused;
    final timeline =
        {
              ..._older,
              if (focused != null)
                focused.id: focused
              else
                for (final entry in _entries) entry.id: entry,
            }.values
            .where((entry) => accountIds.contains(entry.summary.accountId))
            .toList()
          ..sort((a, b) {
            final byTime = a.summary.receivedAt.compareTo(b.summary.receivedAt);
            return byTime != 0 ? byTime : b.id.compareTo(a.id);
          });
    _timelineAccounts = accounts;
    _sortedTimeline = timeline;
    _timelineIndices = {
      for (final (index, entry) in timeline.indexed)
        entry.id: timeline.length - 1 - index,
    };
    return timeline;
  }

  Future<void> _loadEarlier() async {
    if (_closing || _loadingHistory || _history?.more == false) return;
    if (_pagedTimeline && !_cachedHistoryDone && await _loadCachedHistory()) {
      return;
    }
    if (!mounted || _closing) return;
    final timeline = _timeline;
    final history = _history ??= MailHistory(_state, _state.accounts, {
      'contact': widget.conversation.contactEmail,
      // Cached pages can contain gaps, including isolated results from prior searches.
      if (!_pagedTimeline && timeline.isNotEmpty)
        'before': timeline.first.summary.receivedAt + 1,
    });
    final epoch = _mailActionEpoch;
    bool current() =>
        mounted &&
        !_closing &&
        identical(_history, history) &&
        _state.authenticated &&
        _state.scope == _scope;
    setState(() => _loadingHistory = true);
    try {
      await history.next(
        onPage: (entries) {
          if (!current() || epoch != _mailActionEpoch) return;
          setState(() {
            for (final entry in entries) {
              if (_sortedTimeline case final sorted?) {
                final reversedIndex = _timelineIndices[entry.id];
                // Current rows take precedence over their history copies.
                if (reversedIndex == null ||
                    identical(
                      sorted[sorted.length - 1 - reversedIndex],
                      _older[entry.id],
                    )) {
                  _sortedTimeline = null;
                }
              }
              _older[entry.id] = _state.withCachedHistoryBody(entry);
            }
          });
        },
      );
      if (current() && epoch != _mailActionEpoch) {
        history.cancel();
        _history = null;
      }
    } finally {
      if (mounted && !_closing) setState(() => _loadingHistory = false);
    }
  }

  Future<bool> _loadCachedHistory() async {
    final request = _cachedHistoryRequest = Completer<void>();
    final epoch = _mailActionEpoch;
    bool current() =>
        mounted &&
        !_closing &&
        epoch == _mailActionEpoch &&
        _state.authenticated &&
        _state.scope == _scope &&
        identical(request, _cachedHistoryRequest);
    setState(() {
      _loadingHistory = true;
      _historyError = null;
    });
    try {
      final known = _timelineIndices.keys.toSet();
      while (!_cachedHistoryDone) {
        final page = await _state.conversationMessages(
          widget.conversation.id,
          earlier: true,
          before: _historyCursor,
          abortTrigger: request.future,
        );
        if (!current()) return true;
        _cachedHistoryDone =
            !page.paged || page.next == null || page.next == _historyCursor;
        _historyCursor = page.next;
        final newEntries = page.paged
            ? (page.entries ?? const <ChatEntry>[])
                  .where((entry) => !known.contains(entry.id))
                  .toList()
            : const <ChatEntry>[];
        if (newEntries.isEmpty) continue;
        setState(() {
          for (final entry in newEntries) {
            _older[entry.id] = _state.withCachedHistoryBody(entry);
          }
          _sortedTimeline = null;
          if (_status == null) _replyTo ??= _currentReplyTarget;
        });
        return true;
      }
      return false;
    } catch (error) {
      if (current()) setState(() => _historyError = '$error');
      return true;
    } finally {
      if (identical(request, _cachedHistoryRequest)) {
        _cachedHistoryRequest = null;
      }
      if (mounted && !_closing) setState(() => _loadingHistory = false);
    }
  }

  void _latest() {
    _history?.cancel();
    final preview = _entries.isEmpty
        ? _state.conversationPreview(widget.conversation.id)
        : null;
    final entries = preview?.unreadOnly == false ? preview!.entries : _entries;
    final latestIds = entries.map((entry) => entry.id).toSet();
    setState(() {
      _focused = null;
      if (preview != null && !preview.unreadOnly) {
        _entries = entries;
        _timelineETag = preview.etag;
        if (_status == null) _replyTo = _draftReplyTo ?? _latestReplyTo;
      }
      _older.clear();
      _bodies.removeWhere((id, _) => !latestIds.contains(id));
      _sortedTimeline = null;
      _history = null;
      _historyCursor = null;
      _cachedHistoryDone = false;
      _historyError = null;
      _loading = _entries.isEmpty;
    });
    _state.cancelAbandonedConversationBodies();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    unawaited(_reload());
  }

  bool _scrollHistory(ScrollNotification notification) {
    final towardEarlier = switch (notification) {
      ScrollUpdateNotification(:final scrollDelta) => (scrollDelta ?? 0) > 0,
      OverscrollNotification(:final overscroll) => overscroll > 0,
      _ => false,
    };
    if (notification.depth == 0 &&
        towardEarlier &&
        notification.metrics.maxScrollExtent > 0 &&
        notification.metrics.extentAfter < 32) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _historyError == null &&
            _history?.errors.isNotEmpty != true) {
          unawaited(_loadEarlier());
        }
      });
    }
    return false;
  }

  Widget _historyControl() {
    final history = _history;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        children: [
          if (_historyError case final error?)
            Text(
              error,
              textAlign: TextAlign.center,
              style: const TextStyle(color: muted, fontSize: 11),
            ),
          if (history != null)
            for (final warning in [
              ...history.errors.values,
              ...history.warnings,
            ])
              Text(
                warning,
                textAlign: TextAlign.center,
                style: const TextStyle(color: muted, fontSize: 11),
              ),
          if (_loadingHistory)
            const LinearProgressIndicator()
          else if (history?.more != false)
            TextButton(
              onPressed: _loadEarlier,
              child: Text(
                _pagedTimeline && _historyCursor == null && !_cachedHistoryDone
                    ? trLocale('加载更多邮件', 'Load more messages')
                    : trLocale('加载更早邮件', 'Load earlier messages'),
              ),
            )
          else
            Text(
              trLocale('已到收件箱和已发送邮件的起点', 'Reached the beginning of inbox and sent messages'),
              style: const TextStyle(color: muted, fontSize: 11),
            ),
        ],
      ),
    );
  }

  Json _draft() => {
    'accountId': _accountId,
    'bodyText': _body.text,
    'subject': _subject.text,
    'from': _from,
    'requestId': _requestId,
    'status': _status,
    'submitted': _submitted,
    'contactEmail': widget.conversation.contactEmail,
    'toText': widget.conversation.contactEmail,
    'inReplyTo': _replyTo,
  };
  Future<void> _persist({bool waitForLookup = true}) async {
    if (_state.account(_accountId) == null) return;
    final legacyKey = _legacyDraftKey;
    if (mounted) _lastDraft = _draft();
    await _draftSync.save(
      {..._lastDraft, 'status': _status},
      _attachments,
      waitForLookup: waitForLookup,
      meaningful:
          _attachments.isNotEmpty ||
          (_lastDraft['bodyText'] as String? ?? '').trim().isNotEmpty ||
          _lastDraft['subject'] != _initialSubject,
    );
    if (legacyKey != null && _legacyDraftKey == legacyKey) {
      await _state.storage.cache(_scope, legacyKey, null);
      if (_legacyDraftKey == legacyKey) _legacyDraftKey = null;
    }
    if (mounted) _draftNotice.value = _draftSync.notice;
  }

  Future<void> _switchSender(String value) async {
    if (_busy || _restoring || _pickingAttachments || _status != null) return;
    final separator = value.indexOf('|');
    final accountId = value.substring(0, separator),
        from = value.substring(separator + 1);
    if (accountId == _accountId) {
      setState(() => _from = from);
      _scheduleSave();
      return;
    }
    setState(() => _restoring = true);
    try {
      await _persist();
      if (!mounted) return;
      _saveTimer?.cancel();
      _saveTimer = null;
      _accountId = accountId;
      _remoteReplyTo = null;
      _draftSync = DraftSync(
        _state,
        _draftKey,
        contactEmail: widget.conversation.contactEmail,
      );
      _draftNotice.value = null;
      _from = from;
      _draftReplyTo = null;
      _replyTo = _currentReplyTarget;
      _body.clear();
      _attachments = [];
      _subject.text = widget.conversation.lastSubject;
      _initialSubject = _subject.text;
      _requestId = const Uuid().v4();
      _submitted = null;
      _legacyDraftKey = null;
      _error = null;
      await _restore();
      if (_pagedTimeline || (_entries.isEmpty && _reloadAbort == null)) {
        await _reload();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = trLocale('发件邮箱切换失败：$e', 'Failed to switch sender mailbox: $e');
          _restoring = false;
        });
      }
    }
  }

  void _scheduleSave() {
    if (_restoring || !_bound || _busy) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 300), _flush);
  }

  void _flush() {
    if (_restoring || _busy || !mounted) return;
    _saveTimer?.cancel();
    unawaited(
      _persist(waitForLookup: false).catchError((Object e) {
        if (mounted) {
          setState(() => _error = trLocale('草稿保存失败：$e', 'Failed to save draft: $e'));
        }
      }),
    );
  }

  void _closeReads() {
    if (_closing) return;
    _closing = true;
    _reloadGeneration++;
    _cancelReload();
    _finishOpening(false);
    _cachedHistoryRequest?.complete();
    _cachedHistoryRequest = null;
    _history?.cancel();
    if (_bound) {
      _draftSync.cancelRestore();
      _state.removeListener(_stateChanged);
      _state.cancelAbandonedConversationBodies();
    }
  }

  @override
  void dispose() {
    _closeReads();
    _saveTimer?.cancel();
    _retryTimer?.cancel();
    _lifecycle?.dispose();
    if (_bound &&
        !_restoring &&
        (_saveTimer != null ||
            _draftSync.needsSync ||
            _legacyDraftKey != null)) {
      unawaited(_persist().catchError((Object _) {}));
    }
    _body.dispose();
    _subject.dispose();
    _draftNotice.dispose();
    _scroll.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _finish(Json result) async {
    _status = result['status'];
    if (_status == 'SENT') await _draftSync.sent();
    if (!mounted) {
      if (_state.account(_accountId) == null) return;
      if (_status != 'SENT') await _persist();
      if (_state.authenticated && _state.scope == _scope) {
        await _state.loadConversations();
      }
      return;
    }
    if (_status == 'SENT') {
      _draftNotice.value = _draftSync.notice;
      _body.clear();
      _attachments = [];
      _submitted = null;
      _status = null;
      _requestId = const Uuid().v4();
      _initialSubject = _subject.text;
      _draftReplyTo = null;
      await _reload(sentMessageId: result['messageId'] as String?);
      await _state.loadConversations();
    } else {
      await _persist();
    }
  }

  Future<void> _send() async {
    if ((_body.text.trim().isEmpty && _attachments.isEmpty) ||
        _status != null ||
        _busy ||
        _restoring ||
        _pickingAttachments ||
        !_body.value.composing.isCollapsed) {
      return;
    }
    if (_body.text.length > 200000 || _subject.text.length > 998) {
      setState(
        () => _error = trLocale(
          '正文或主题过长，请缩短后发送',
          'Body or subject is too long. Please shorten before sending',
        ),
      );
      return;
    }
    if (_state.account(_accountId)?.identities.any((i) => i.email == _from) !=
        true) {
      setState(() {
        _mailOptions = true;
        _error = trLocale(
          '发信身份已变更，请重新选择发件人',
          'Sender identity changed. Please select a sender again',
        );
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    _saveTimer?.cancel();
    final message = <String, dynamic>{
      'requestId': _requestId,
      'accountId': _accountId,
      'from': _from,
      'to': _to,
      'cc': _cc,
      'subject': _subject.text,
      'bodyText': _body.text,
      if (_replyTo != null &&
          RegExp(r'^<[^\s<>]+@[^\s<>]+>$').hasMatch(_replyTo!))
        'inReplyTo': _replyTo,
    };
    final client = _state.api, token = _state.api.token;
    var submitted = false;
    DraftSendReference? reference;
    try {
      reference = await _draftSync.prepare(_draft(), _attachments);
      if (reference != null) _requestId = reference.revision;
      _submitted = {
        ...message,
        'requestId': _requestId,
        if (reference != null) 'draftId': reference.id,
      };
      _status = 'SENDING';
      await _persist(); // Persist the request before any SMTP operation.
      if (!_state.authenticated ||
          _state.scope != _scope ||
          !identical(_state.api, client) ||
          client.token != token ||
          _state.account(_accountId) == null) {
        throw ApiFailure(
          trLocale('登录状态或发件邮箱已改变', 'Sign-in status or sender mailbox changed'),
        );
      }
      submitted = true;
      await _finish(await client.sendMail(_submitted!, _attachments));
    } catch (e) {
      _status = !submitted || isPreSubmissionFailure(e, reference)
          ? 'FAILED'
          : 'UNKNOWN';
      _error = '$e';
      try {
        await _persist();
      } catch (_) {}
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_status == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_busy && _status == null) _focus.requestFocus();
          });
        }
      }
    }
  }

  Future<void> _addAttachments() async {
    setState(() => _pickingAttachments = true);
    try {
      final files = await pickDraftAttachments(_attachments);
      if (!mounted || identical(files, _attachments)) return;
      _attachments = files;
      _scheduleSave();
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      if (mounted) setState(() => _pickingAttachments = false);
    }
  }

  Future<void> _check() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _finish(
        await _state.api.request('GET', '/send/$_requestId') as Json,
      );
    } catch (e) {
      _error = '$e';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_status == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_busy && _status == null) _focus.requestFocus();
          });
        }
      }
    }
  }

  void _invalidateMailPages() {
    _mailActionEpoch++;
    _cachedHistoryRequest?.complete();
    _cachedHistoryRequest = null;
    if (_loadingHistory) _history?.cancel();
  }

  Future<void> _mailAction(ChatEntry entry, ChatMailAction action) async {
    if (_state.conversationMailActionPending(entry.id)) return;
    if (action == ChatMailAction.trash) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(trLocale('移入垃圾箱？', 'Move to Trash?')),
          content: Text(
            trLocale(
              '这封邮件会从 ${entry.summary.accountEmail} 移入垃圾箱，可在原邮箱中恢复。其他邮箱的副本不受影响。',
              'This message will be moved to Trash in ${entry.summary.accountEmail} and can be restored there. Copies in other mailboxes are unaffected.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(trLocale('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(trLocale('移入垃圾箱', 'Move to Trash')),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    if (!mounted || _closing || !_state.authenticated || _scope != _state.scope) {
      return;
    }
    final session = _state.sessionVersion;
    bool sameSession() =>
        _state.authenticated &&
        _state.sessionVersion == session &&
        _scope == _state.scope;
    final finishAction = _state.beginConversationMailAction(entry.id);
    if (finishAction == null) return;
    final movesMessage =
        action == ChatMailAction.trash ||
        action == ChatMailAction.archive ||
        action == ChatMailAction.spam;
    final actionSegment = switch (action) {
      ChatMailAction.trash => 'trash',
      ChatMailAction.archive => 'archive',
      ChatMailAction.spam => 'spam',
      ChatMailAction.star || ChatMailAction.unstar => 'starred',
    };
    MailSummary? updatedSummary;
    String? undoToken;
    try {
      _invalidateMailPages();
      _timelineETag = null;
      if (movesMessage) _state.invalidateConversationPreviews(entry.id);
      final path =
          '/conversations/${Uri.encodeComponent(entry.conversationId)}/messages/${Uri.encodeComponent(entry.id)}';
      final result = await _state.api.request(
        movesMessage ? 'POST' : 'PATCH',
        '$path/$actionSegment',
        query: movesMessage
            ? {'receipt': 'true', if (action == ChatMailAction.archive) 'includeSummary': 'true'}
            : null,
        body: movesMessage
            ? null
            : {'starred': action == ChatMailAction.star},
      );
      if (movesMessage && result is Json) undoToken = result['undoToken'] as String?;
      final summary = result is Json && result['ok'] == true ? result['summary'] : result;
      if (!movesMessage || (action == ChatMailAction.archive && summary is Json)) {
        updatedSummary = MailSummary.fromJson(summary as Json);
      }
    } on ApiFailure catch (error) {
      if (error.status == 401 && sameSession()) {
        await _state.reportFailure(error);
      }
      if (error.status == null) {
        final message = switch (action) {
          ChatMailAction.trash => trLocale(
            '移入垃圾箱的结果待确认，请刷新并检查原邮箱后再操作',
            'Move to Trash result is unconfirmed. Please refresh and check the original mailbox before retrying',
          ),
          ChatMailAction.archive => trLocale(
            '归档结果待确认，请刷新并检查原邮箱后再操作',
            'Archive result is unconfirmed. Please refresh and check the original mailbox before retrying',
          ),
          ChatMailAction.spam => trLocale(
            '标记垃圾邮件的结果待确认，请刷新并检查原邮箱后再操作',
            'Report spam result is unconfirmed. Please refresh and check the original mailbox before retrying',
          ),
          ChatMailAction.star || ChatMailAction.unstar => trLocale(
            '收藏状态暂未确认，请刷新后重试',
            'Star status is unconfirmed. Please refresh and retry',
          ),
        };
        throw ApiFailure(message);
      }
      rethrow;
    } finally {
      try {
        if (sameSession()) {
          if (updatedSummary case final confirmed? when !movesMessage) {
            _state.rememberConversationStar(
              entry,
              confirmed,
              notifyOpenPane: !mounted || _closing,
            );
          } else {
            _state.invalidateConversationPreviews(entry.id);
          }
        }
      } finally {
        finishAction();
      }
    }
    if (!mounted || _closing || !sameSession()) return;
    _invalidateMailPages();
    setState(() {
      if (action == ChatMailAction.archive) _bodies.remove(entry.id);
      if (movesMessage && action != ChatMailAction.archive) {
        _entries = _entries.where((e) => e.id != entry.id).toList();
        _older.remove(entry.id);
        if (_focused?.id == entry.id) _focused = null;
        _bodies.remove(entry.id);
      } else if (updatedSummary != null) {
        final updated = ChatEntry(
          entry.id,
          entry.conversationId,
          updatedSummary,
          entry.outgoing,
          entry.blindCopy,
          movesMessage ? null : entry.detail,
          participants: entry.participants,
        );
        _entries = _entries.map((e) => e.id == entry.id ? updated : e).toList();
        if (_older.containsKey(entry.id)) _older[entry.id] = updated;
        if (_focused?.id == entry.id) _focused = updated;
      }
      _sortedTimeline = null;
    });
    showMailAction(context, switch (action) {
      ChatMailAction.trash => trLocale('已移入垃圾箱', 'Moved to Trash'),
      ChatMailAction.archive => trLocale('已归档', 'Archived'),
      ChatMailAction.spam => trLocale('已标记为垃圾邮件', 'Reported as spam'),
      ChatMailAction.star => trLocale('已收藏', 'Starred'),
      ChatMailAction.unstar => trLocale('已取消收藏', 'Unstarred'),
    }, undoToken);
    if (movesMessage) await _reload();
    await _state.loadConversations();
  }

  Future<MailDetail> _bodyFor(ChatEntry entry) {
    final existing = _bodies[entry.id];
    final locator = entry.summary.id;
    final prefetched = _state.conversationBodyPreview(entry);
    if (existing != null && existing.locator == locator) {
      final previous = existing.prefetched ?? _loadedBodies[existing.future];
      if (prefetched == null ||
          identical(previous, prefetched) ||
          identical(_loadedBodies[existing.future], prefetched)) {
        return existing.future;
      }
      if (previous != null &&
          previous.bodyText == prefetched.bodyText &&
          previous.bodyHtml == prefetched.bodyHtml &&
          _bodyMetadata(previous) == _bodyMetadata(prefetched)) {
        _bodies[entry.id] = (
          locator: locator,
          future: existing.future,
          prefetched: prefetched,
        );
        return existing.future;
      }
    }
    late final Future<MailDetail> future;
    final request = _state.conversationBody(
      entry,
      shouldLoad: () =>
          !_closing &&
          (_bodies[entry.id]?.locator == locator ||
              identical(_originalBody, future)),
    );
    future = prefetched != null
        ? request
        : request.then((detail) {
            _loadedBodies[future] = detail;
            return detail;
          });
    if (prefetched != null) _loadedBodies[future] = prefetched;
    _bodies[entry.id] = (locator: locator, future: future, prefetched: prefetched);
    if (existing != null && existing.locator != locator) {
      _state.cancelAbandonedConversationBodies();
    }
    return future;
  }

  void _releaseBody(String id, Future<MailDetail> future) {
    if (!identical(_bodies[id]?.future, future) ||
        _loadedBodies[future] != null) {
      return;
    }
    // The original reader retains its own request until its route closes.
    _bodies.remove(id);
    _state.cancelAbandonedConversationBodies();
  }

  static String _bodyMetadata(MailDetail mail) => jsonEncode([
    mail.summary.toJson(),
    mail.to.map((address) => address.toJson()).toList(),
    mail.cc.map((address) => address.toJson()).toList(),
    mail.messageId,
    mail.contentVersion,
    mail.attachments
        .map((file) => [
          file.part,
          file.name,
          file.contentType,
          file.size,
          file.contentId,
          file.inline,
          file.downloadMessageId,
        ])
        .toList(),
  ]);

  Future<void> _original(ChatEntry entry) async {
    final future = _bodyFor(entry);
    _originalBody = future;
    var mutated = false;
    try {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (routeContext) => Scaffold(
            appBar: AppBar(title: Text(trLocale('原始邮件', 'Original Message'))),
            body: MessageReader(
              future: future,
              initialDetail: _loadedBodies[future] ?? entry.cachedDetail,
              onDeleted: () {
                mutated = true;
                Navigator.of(routeContext).maybePop();
              },
            ),
          ),
        ),
      );
    } finally {
      if (identical(_originalBody, future)) {
        _originalBody = null;
        _state.cancelAbandonedConversationBodies();
      }
      if (mutated && mounted && !_closing) {
        _state.invalidateConversationPreviews(entry.id);
        _invalidateMailPages();
        unawaited(_reload());
        unawaited(_state.loadConversations());
      }
    }
  }

  Widget _composer(
    MailAccount account,
    bool locked,
    ChatConversation c,
  ) => Container(
    color: subtleBg(context),
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  trLocale(
                    '收件人：${_to.join('，')}${_cc.isEmpty ? '' : ' · 抄送：${_cc.join('，')}'}',
                    'To: ${_to.join(', ')}${_cc.isEmpty ? '' : ' · Cc: ${_cc.join(', ')}'}',
                  ),
                  maxLines: _mailOptions ? null : 1,
                  overflow: _mailOptions ? null : TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: muted),
                ),
              ),
              IconButton(
                onPressed: () => setState(() => _mailOptions = !_mailOptions),
                tooltip: _mailOptions
                    ? trLocale('收起邮件选项', 'Hide mail options')
                    : trLocale('展开邮件选项', 'Show mail options'),
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  _mailOptions ? Icons.keyboard_arrow_down : Icons.tune_rounded,
                  size: 18,
                  color: muted,
                ),
              ),
            ],
          ),
          if (_mailOptions) ...[
            Row(
              children: [
                Text(
                  trLocale('发件人 ', 'From '),
                  style: const TextStyle(fontSize: 11, color: muted),
                ),
                Expanded(
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      isExpanded: true,
                      value: account.identities.any((i) => i.email == _from)
                          ? '$_accountId|$_from'
                          : null,
                      hint: Text(trLocale('选择发件人', 'Select sender')),
                      disabledHint: Text(
                        _from ?? trLocale('选择发件人', 'Select sender'),
                      ),
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(fontSize: 12, color: inkColor(context)),
                      isDense: true,
                      items: _state.accounts
                          .expand(
                            (a) => a.identities.map(
                              (i) => DropdownMenuItem(
                                value: '${a.id}|${i.email}',
                                child: Text(
                                  i.email,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: locked
                          ? null
                          : (v) {
                              if (v != null) unawaited(_switchSender(v));
                            },
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _subject,
              onChanged: (_) => _scheduleSave(),
              enabled: !locked,
              maxLength: 998,
              decoration: InputDecoration(
                prefixText: trLocale('主题  ', 'Subject  '),
                isDense: true,
                counterText: '',
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
              ),
              style: const TextStyle(fontSize: 12),
            ),
          ] else
            Text(
              trLocale(
                '由 $_from · 主题：${_subject.text}',
                'From $_from · Subject: ${_subject.text}',
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10, color: muted),
            ),
          const SizedBox(height: 9),
          if (_attachments.isNotEmpty)
            DraftAttachmentChips(
              files: _attachments,
              onRemove: locked
                  ? null
                  : (file) {
                      setState(() {
                        _attachments = _attachments
                            .where((item) => item.id != file.id)
                            .toList();
                      });
                      _scheduleSave();
                    },
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              IconButton(
                onPressed: locked || _attachments.length >= maxSendAttachments
                    ? null
                    : _addAttachments,
                tooltip: trLocale('添加附件', 'Add attachment'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.attach_file),
              ),
              Expanded(
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.enter, meta: true):
                        _send,
                    const SingleActivator(
                      LogicalKeyboardKey.enter,
                      control: true,
                    ): _send,
                  },
                  child: TextField(
                    controller: _body,
                    onChanged: (_) => _scheduleSave(),
                    focusNode: _focus,
                    enabled: !locked,
                    minLines: 1,
                    maxLines: 4,
                    decoration: InputDecoration(
                      hintText: trLocale('输入消息，将以邮件发送…', 'Type a message to send as email...'),
                      contentPadding: const EdgeInsets.all(12),
                    ),
                    style: const TextStyle(fontSize: 14),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _body,
                builder: (_, value, _) => FilledButton.icon(
                  onPressed:
                      locked ||
                          (value.text.trim().isEmpty && _attachments.isEmpty)
                      ? null
                      : _send,
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 14,
                    ),
                  ),
                  icon: _busy
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send_rounded, size: 16),
                  label: Text(trLocale('发送', 'Send')),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ValueListenableBuilder<String?>(
            valueListenable: _draftNotice,
            builder: (context, notice, _) => Text(
              notice ??
                  (MediaQuery.sizeOf(context).width >= 800
                      ? trLocale(
                          '${defaultTargetPlatform == TargetPlatform.macOS ? '⌘' : 'Ctrl'} + Enter 发送 · Enter 换行',
                          '${defaultTargetPlatform == TargetPlatform.macOS ? '⌘' : 'Ctrl'} + Enter to send · Enter for new line',
                        )
                      : trLocale('草稿自动保存', 'Draft auto-saved')),
              style: const TextStyle(fontSize: 10, color: muted),
            ),
          ),
        ],
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope<void>(
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) _closeReads();
    },
    child: _buildPane(context),
  );

  Widget _buildPane(BuildContext context) {
    final accounts = context.select((AppState state) => state.accounts);
    final c = widget.conversation;
    final account = accounts.where((a) => a.id == _accountId).firstOrNull;
    if (account == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(trLocale('此邮箱连接已移除', 'This mailbox connection has been removed')),
            if (widget.onBack != null)
              TextButton(
                onPressed: widget.onBack,
                child: Text(trLocale('返回对话', 'Back to conversations')),
              ),
          ],
        ),
      );
    }
    final locked =
        _busy || _restoring || _pickingAttachments || _status != null;
    final timeline = _timeline;
    final timelineIndices = _timelineIndices;
    final emptyTimelineError = timeline.isEmpty ? _timelineError : null;
    final retryTimeline = emptyTimelineError != null;
    final bannerError = _error ?? (timeline.isEmpty ? null : _timelineError);
    return ColoredBox(
      color: chatCanvasBg(context),
      child: Column(
        children: [
          Container(
            color: subtleBg(context),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              children: [
                if (widget.onBack != null)
                  IconButton(
                    onPressed: widget.onBack,
                    tooltip: trLocale('返回对话', 'Back to conversations'),
                    icon: const Icon(Icons.arrow_back),
                  ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        c.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        c.contactEmail,
                        style: const TextStyle(fontSize: 11, color: muted),
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: trLocale('对话管理', 'Conversation actions'),
                  icon: Icon(
                    c.muted
                        ? Icons.notifications_off_outlined
                        : c.snoozedUntil != null
                        ? Icons.snooze_outlined
                        : Icons.more_vert,
                    size: 20,
                  ),
                  onSelected: (value) async {
                    final now = DateTime.now();
                    try {
                      if (value == 'snooze_1h') {
                        await _state.snoozeConversation(
                          c.id,
                          now
                              .add(const Duration(hours: 1))
                              .millisecondsSinceEpoch,
                        );
                      } else if (value == 'snooze_tomorrow') {
                        final tomorrow = DateTime(
                          now.year,
                          now.month,
                          now.day + 1,
                          9,
                        );
                        await _state.snoozeConversation(
                          c.id,
                          tomorrow.millisecondsSinceEpoch,
                        );
                      } else if (value == 'snooze_clear') {
                        await _state.snoozeConversation(c.id, null);
                      } else if (value == 'archive_toggle') {
                        await _state.archiveConversation(c.id, !c.archived);
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                c.archived
                                    ? trLocale('已恢复会话', 'Conversation restored')
                                    : trLocale(
                                        '会话已归档，收到新邮件后将自动恢复',
                                        'Conversation archived; will restore automatically on new mail',
                                      ),
                              ),
                            ),
                          );
                        }
                      } else if (value == 'mute_toggle') {
                        await _state.muteConversation(c.id, !c.muted);
                      }
                    } catch (e) {
                      if (context.mounted) showError(context, e);
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'snooze_1h',
                      child: Text(trLocale('稍后处理：1 小时后', 'Snooze: 1 hour')),
                    ),
                    PopupMenuItem(
                      value: 'snooze_tomorrow',
                      child: Text(trLocale('稍后处理：明早 09:00', 'Snooze: Tomorrow 09:00')),
                    ),
                    if (c.snoozedUntil != null)
                      PopupMenuItem(
                        value: 'snooze_clear',
                        child: Text(trLocale('取消稍后处理', 'Unsnooze')),
                      ),
                    PopupMenuItem(
                      value: 'archive_toggle',
                      child: Text(
                        c.archived
                            ? trLocale('恢复会话', 'Restore conversation')
                            : trLocale('归档会话（保留原邮件）', 'Archive conversation (keep emails)'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'mute_toggle',
                      child: Text(
                        c.muted
                            ? trLocale('取消静音此联系人', 'Unmute this contact')
                            : trLocale('静音此联系人', 'Mute this contact'),
                      ),
                    ),
                  ],
                ),
                Selector<AppState, bool>(
                  selector: (_, state) => state.showsSyncProgress,
                  builder: (_, syncing, _) => IconButton(
                    onPressed: _busy || (retryTimeline ? _loading : syncing)
                        ? null
                        : retryTimeline
                        ? _reload
                        : () async {
                            if (_state.syncingChats) {
                              _state.watchRunningSync();
                              return;
                            }
                            final previous = _observedTimeline;
                            await _state.loadConversations(
                              sync: true,
                              watched: true,
                            );
                            if (mounted && previous == _observedTimeline) {
                              if (_reloadAbort == null) {
                                await _reload();
                              } else {
                                _reloadAfterPending = true;
                              }
                            }
                          },
                    tooltip: retryTimeline
                        ? trLocale('重试加载对话', 'Retry loading conversation')
                        : trLocale('刷新对话', 'Refresh conversation'),
                    icon: syncing && !retryTimeline
                        ? SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              semanticsLabel: trLocale('正在同步邮件', 'Syncing mail'),
                            ),
                          )
                        : const Icon(Icons.sync, size: 21),
                  ),
                ),
              ],
            ),
          ),
          const Divider(),
          if (_focused != null)
            TextButton.icon(
              onPressed: _latest,
              icon: const Icon(Icons.history),
              label: Text(trLocale('已定位历史邮件 · 返回最新邮件', 'Viewing earlier message · Back to latest')),
            ),
          if (_pagedTimeline && !_loading) _historyControl(),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : timeline.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Text(
                        emptyTimelineError ??
                            (_pagedTimeline &&
                                    widget.conversation.messageCount > 0
                                ? trLocale('没有未读邮件', 'No unread messages')
                                : trLocale('发一封邮件，开始聊吧', 'Send an email to start chatting')),
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: muted),
                      ),
                    ),
                  )
                : NotificationListener<ScrollNotification>(
                    onNotification: _scrollHistory,
                    child: ListView.builder(
                      reverse: true,
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
                      itemCount: timeline.length + (_pagedTimeline ? 0 : 1),
                      findChildIndexCallback: (key) => key is ValueKey<String>
                          ? timelineIndices[key.value]
                          : null,
                      itemBuilder: (context, reversedIndex) {
                        if (reversedIndex == timeline.length) {
                          return _historyControl();
                        }
                        final index = timeline.length - 1 - reversedIndex;
                        final entry = timeline[index];
                        final summary = entry.summary;
                        final previous = index == 0
                            ? null
                            : timeline[index - 1].summary;
                        final future = _bodyFor(entry);
                        final showTime =
                            previous == null ||
                            summary.receivedAt - previous.receivedAt >
                                5 * 60 * 1000;
                        final showSubject =
                            previous == null ||
                            (summary.subject != previous.subject &&
                                _groupedSubject(summary) !=
                                    _groupedSubject(previous));
                        return Column(
                          key: ValueKey(entry.id),
                          children: [
                            if (showTime)
                              Padding(
                                padding: const EdgeInsets.only(
                                  top: 8,
                                  bottom: 20,
                                ),
                                child: Text(
                                  chatTime(summary.receivedAt, full: true),
                                  style: const TextStyle(
                                    color: muted,
                                    fontSize: 11,
                                  ),
                                ),
                              ),
                            Selector<AppState, bool>(
                              selector: (_, state) =>
                                  state.conversationMailActionPending(entry.id),
                              builder: (_, pending, _) => ChatBubble(
                                entry: entry,
                                initialDetail:
                                    _loadedBodies[future] ?? entry.cachedDetail,
                                showSubject: showSubject,
                                future: future,
                                onOriginal: () => _original(entry),
                                onAction: (action) => _mailAction(entry, action),
                                actionPending: pending,
                                onDispose: () => _releaseBody(entry.id, future),
                                onRetry: () {
                                  setState(() {
                                    _bodies.remove(entry.id);
                                  });
                                },
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
          ),
          if (bannerError case final error?)
            Container(
              width: double.infinity,
              color: warningBg(context),
              padding: const EdgeInsets.all(10),
              child: Text(
                error,
                style: const TextStyle(fontSize: 12, color: Color(0xFF805C25)),
              ),
            ),
          if (_status != null)
            Container(
              width: double.infinity,
              color: _busy && _status == 'SENDING'
                  ? subtleBg(context)
                  : warningBg(context),
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _busy && _status == 'SENDING'
                        ? trLocale('正在发送…', 'Sending...')
                        : _status == 'FAILED'
                        ? trLocale('尚未提交：可以修改后重试。', 'Not submitted yet: you can edit and retry.')
                        : trLocale(
                            '这封邮件的结果待确认。请查询状态并检查原邮箱，勿重复发送。',
                            'Delivery status is unconfirmed. Check status and your original mailbox; do not resend.',
                          ),
                    style: const TextStyle(fontSize: 12),
                  ),
                  if (!_busy)
                    Row(
                      children: [
                        TextButton(
                          onPressed: _check,
                          child: Text(trLocale('查询发送状态', 'Check send status')),
                        ),
                        if (_status == 'FAILED')
                          TextButton(
                            onPressed: () {
                              setState(() {
                                _status = null;
                                _submitted = null;
                                _requestId = const Uuid().v4();
                                _draftSync.retrySend();
                                _to = [widget.conversation.contactEmail];
                                _cc = [];
                              });
                              _scheduleSave();
                            },
                            child: Text(trLocale('返回编辑', 'Back to edit')),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          _composer(account, locked, c),
        ],
      ),
    );
  }
}
