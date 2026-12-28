import 'dart:async';
import 'dart:collection';

import 'api_client.dart';
import 'app_state.dart';
import 'locale.dart';
import 'models.dart';

class MailHistory {
  MailHistory(this.state, List<MailAccount> accounts, this.criteria)
    : _pending = {for (final account in accounts) account.id: {}};

  final AppState state;
  final Json criteria;
  final Map<String, Json> _pending;
  final warnings = <String>{};
  final errors = <String, String>{};
  final _activeRequests = <Completer<void>>{};
  bool _cancelled = false;
  bool get more => _pending.isNotEmpty;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final request in _activeRequests) {
      request.complete();
    }
  }

  Future<List<ChatEntry>> next({
    bool failedOnly = false,
    void Function(List<ChatEntry>)? onPage,
  }) async {
    if (_cancelled || !state.authenticated) return [];
    final version = state.sessionVersion;
    final scope = state.scope;
    final client = state.api;
    final token = client.token;
    bool current() =>
        !_cancelled &&
        state.authenticated &&
        state.sessionVersion == version &&
        state.scope == scope &&
        identical(state.api, client) &&
        client.token == token;
    final entries = <ChatEntry>[];
    final byHost = <String, Queue<String>>{};
    // Let mailboxes without errors start before retries occupy the slots.
    final pendingIds = [
      if (!failedOnly) ..._pending.keys.where((id) => !errors.containsKey(id)),
      ..._pending.keys.where(errors.containsKey),
    ];
    for (final id in pendingIds) {
      final account = state.account(id);
      if (account == null) {
        _pending.remove(id);
        errors.remove(id);
        continue;
      }
      final host = account.protocol == 'JMAP'
          ? Uri.tryParse(account.jmapUrl ?? '')?.host
          : null;
      final route = (host == null || host.isEmpty ? account.imap.host : host)
          .trim()
          .toLowerCase();
      byHost.putIfAbsent(route, Queue<String>.new).add(id);
    }

    Future<void> load(String id) async {
      final account = state.account(id);
      if (account == null) {
        _pending.remove(id);
        errors.remove(id);
        return;
      }
      bool active() {
        if (!current()) return false;
        if (state.account(id) != null) return true;
        _pending.remove(id);
        errors.remove(id);
        return false;
      }

      List<ChatEntry> pageEntries = const [];
      final abort = Completer<void>();
      _activeRequests.add(abort);
      try {
        final page = await state.historyPage({
          ...criteria,
          'accountId': id,
          'cursor': _pending[id],
        }, abortTrigger: abort.future);
        if (!active()) return;
        final cursor = page['more'] == true ? page['cursor'] as Json : null;
        final pageWarnings = page['warnings'] as List? ?? const [];
        pageEntries = (page['messages'] as List)
            .map((e) => ChatEntry.fromJson(e))
            .toList();
        entries.addAll(pageEntries);
        warnings.addAll(pageWarnings.map((w) => '${account.email}：$w'));
        errors.remove(id);
        if (cursor != null) {
          _pending[id] = cursor;
        } else {
          _pending.remove(id);
        }
      } on TypeError {
        if (!active()) return;
        errors[id] = trLocale(
          '${account.email}：历史搜索返回的数据无效，请重试',
          '${account.email}: History search returned invalid data. Please try again',
        );
      } on ApiFailure catch (e) {
        if (!active()) return;
        if (e.status == 409) _pending[id] = {};
        errors[id] = '${account.email}：$e';
      } finally {
        _activeRequests.remove(abort);
      }
      onPage?.call(pageEntries);
    }

    final ready = Queue<Queue<String>>();
    final retries = Queue<Queue<String>>();
    void enqueue(Queue<String> group) {
      final queue = errors.containsKey(group.first) ? retries : ready;
      queue.addLast(group);
    }

    byHost.values.forEach(enqueue);
    Future<void> loadQueuedHosts() async {
      while (current()) {
        final queue = ready.isNotEmpty ? ready : retries;
        if (queue.isEmpty) return;
        final group = queue.removeFirst();
        await load(group.removeFirst());
        if (group.isNotEmpty) enqueue(group);
      }
    }

    await Future.wait([loadQueuedHosts(), loadQueuedHosts()]);
    return entries;
  }
}
