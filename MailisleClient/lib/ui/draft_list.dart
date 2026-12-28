import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../api_client.dart';
import '../app_state.dart';
import '../draft_sync.dart';
import 'chat_widgets.dart';
import 'theme.dart';

final _draftListSnapshots = Expando<
  ({String scope, String? token, String? etag, List<DraftSummary> drafts})
>();

Future<DraftSummary?> showDraftList(BuildContext context) async {
  final loader = _DraftListLoader(context.read<AppState>());
  try {
    return await showDialog<DraftSummary>(
      context: context,
      builder: (_) => _DraftList(loader),
    );
  } finally {
    loader.close();
  }
}

class _DraftListLoader {
  _DraftListLoader(this._state)
    : client = _state.api,
      _scope = _state.scope,
      _token = _state.api.token {
    initial = read();
  }

  final AppState _state;
  final ApiClient client;
  final String _scope;
  final String? _token;
  final _abortReads = Completer<void>();
  late final Future<List<DraftSummary>?> initial;
  bool get closed => _abortReads.isCompleted;

  bool get current =>
      _state.authenticated &&
      identical(_state.api, client) &&
      _state.scope == _scope &&
      client.token == _token;

  ({String? etag, List<DraftSummary> drafts})? get cachedDrafts {
    final saved = _draftListSnapshots[client];
    return current &&
            saved != null &&
            saved.scope == _scope &&
            saved.token == _token
        ? (etag: saved.etag, drafts: saved.drafts)
        : null;
  }

  Future<List<DraftSummary>?> read() {
    final cached = cachedDrafts;
    var etag = cached?.etag;
    final request = readDraftSummaries(
      client,
      abortTrigger: _abortReads.future,
      cached: cached,
      onETag: (value) =>
          etag = value?.startsWith('W/"mailisle-drafts-') == true ? value : null,
    ).then(
      (drafts) {
        if (closed || !current) return null;
        _draftListSnapshots[client] = drafts == null
            ? null
            : (scope: _scope, token: _token, etag: etag, drafts: drafts);
        return drafts;
      },
      onError: (Object error, StackTrace stack) {
        if (!closed &&
            current &&
            error is ApiFailure &&
            (error.status == 401 || error.status == 403)) {
          _draftListSnapshots[client] = null;
        }
        Error.throwWithStackTrace(error, stack);
      },
    );
    // The dialog can close before FutureBuilder observes a new refresh.
    request.ignore();
    return request;
  }

  void removeCached(String id) {
    final remaining = cachedDrafts?.drafts
        .where((draft) => draft.id != id)
        .toList();
    _draftListSnapshots[client] = remaining == null
        ? null
        : (scope: _scope, token: _token, etag: null, drafts: remaining);
  }

  void close() {
    if (!closed) _abortReads.complete();
  }
}

class _DraftList extends StatefulWidget {
  const _DraftList(this.loader);
  final _DraftListLoader loader;

  @override
  State<_DraftList> createState() => _DraftListState();
}

class _DraftListState extends State<_DraftList> {
  _DraftListLoader get _loader => widget.loader;
  late Future<List<DraftSummary>?> _drafts = _loader.initial;
  bool _deleting = false;

  void _refresh() {
    final request = _loader.read();
    setState(() {
      _drafts = request;
    });
  }

  @override
  void dispose() {
    _loader.close();
    super.dispose();
  }

  Future<void> _delete(DraftSummary draft) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(trLocale('放弃这版草稿？', 'Discard this draft?')),
        content: Text(
          trLocale(
            '这版草稿会从所有设备移除。',
            'This draft will be removed from all devices.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(trLocale('保留', 'Keep')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(trLocale('放弃草稿', 'Discard')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_loader.current || _loader.closed) {
      return;
    }
    setState(() => _deleting = true);
    try {
      await _loader.client.request(
        'DELETE',
        '/drafts/${draft.id}',
        query: {'revision': draft.revision},
      );
      if (_loader.current) {
        _loader.removeCached(draft.id);
        if (mounted && !_loader.closed) _refresh();
      }
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<DraftSummary>?>(
    future: _drafts,
    initialData: _loader.cachedDrafts?.drafts,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      return AlertDialog(
        title: Text(trLocale('同步草稿', 'Synced Drafts')),
        content: SizedBox(
          width: 460,
          height: 340,
          child: _content(snapshot, loading: loading),
        ),
        actions: [
          TextButton(
            onPressed: _deleting || loading ? null : _refresh,
            child: Text(trLocale('刷新', 'Refresh')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(trLocale('关闭', 'Close')),
          ),
        ],
      );
    },
  );

  Widget _content(
    AsyncSnapshot<List<DraftSummary>?> snapshot, {
    required bool loading,
  }) {
    final failure = loading ? null : snapshot.error;
    final cached = _loader.cachedDrafts?.drafts;
    if (failure != null &&
        !(failure is ApiFailure &&
            failure.temporarilyUnavailable &&
            cached?.isNotEmpty == true)) {
      return Center(child: Text('$failure'));
    }
    final drafts = loading || failure != null
        ? cached ?? snapshot.data
        : snapshot.data;
    if (loading && (drafts == null || drafts.isEmpty)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (drafts == null) {
      return Center(
        child: Text(
          trLocale(
            '当前服务仅支持本机草稿',
            'This server only supports local drafts',
          ),
        ),
      );
    }
    if (drafts.isEmpty) {
      return Center(child: Text(trLocale('暂无同步草稿', 'No synced drafts')));
    }
    final counts = <String, int>{};
    for (final draft in drafts) {
      counts.update(draft.slot, (n) => n + 1, ifAbsent: () => 1);
    }
    // During a refresh, only the current cached rows may be opened.
    final canOpen =
        _loader.current &&
        !_deleting &&
        (!loading || identical(drafts, cached));
    final list = Stack(
      children: [
        ListView.builder(
          itemCount: drafts.length,
          itemBuilder: (context, index) {
            final draft = drafts[index];
            final recipient = draft.contactEmail ?? draft.recipient;
            final details = [
              if (recipient.isNotEmpty) recipient,
              if (draft.preview.isNotEmpty) draft.preview,
              if (counts[draft.slot]! > 1)
                trLocale('此草稿有多个版本', 'Multiple versions of this draft'),
              if (draft.status == 'SENDING' || draft.status == 'UNKNOWN')
                trLocale('发送结果待确认', 'Delivery status pending'),
            ];
            return ListTile(
              title: Text(
                draft.subject.isEmpty
                    ? trLocale('无主题', 'No subject')
                    : draft.subject,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                [...details, conversationTime(draft.updatedAt)].join('\n'),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: canOpen
                  ? () {
                      if (_loader.current && !_loader.closed) {
                        Navigator.pop(context, draft);
                      }
                    }
                  : null,
              trailing: IconButton(
                tooltip: trLocale('放弃这版草稿', 'Discard this draft'),
                icon: const Icon(Icons.delete_outline),
                onPressed:
                    _deleting ||
                        loading ||
                        failure != null ||
                        (draft.status != null && draft.status != 'FAILED')
                    ? null
                    : () => _delete(draft),
              ),
            );
          },
        ),
        if (loading)
          const Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: LinearProgressIndicator(minHeight: 2),
          ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (failure != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              trLocale(
                '正在显示上次的草稿列表。$failure',
                'Showing previous draft list. $failure',
              ),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        Expanded(child: list),
      ],
    );
  }
}
