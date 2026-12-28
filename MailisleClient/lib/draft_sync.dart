import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'api_client.dart';
import 'app_state.dart';
import 'draft_attachment.dart';
import 'locale.dart';
import 'models.dart';

class DraftSummary {
  DraftSummary.fromJson(Json json)
    : id = json['id'],
      slot = json['slot'],
      revision = json['revision'],
      accountId = json['accountId'],
      subject = json['subject'],
      recipient = json['recipient'],
      preview = json['preview'] ?? '',
      contactEmail = json['contactEmail'],
      updatedAt = json['updatedAt'],
      status = json['status'];

  final String id, slot, revision, accountId, subject, recipient, preview;
  final String? contactEmail, status;
  final int updatedAt;
}

Future<List<DraftSummary>?> readDraftSummaries(
  ApiClient client, {
  String? slot,
  Future<void>? abortTrigger,
  ({String? etag, List<DraftSummary> drafts})? cached,
  void Function(String?)? onETag,
}) async {
  try {
    final data = await client.request(
      'GET',
      '/drafts',
      query: slot == null ? null : {'slot': slot},
      timeout: const Duration(seconds: 8),
      abortTrigger: abortTrigger,
      ifNoneMatch: cached?.etag,
      onETag: onETag,
    );
    if (identical(data, ApiClient.notModified)) return cached!.drafts;
    if (data is! Json || data['drafts'] is! List) return null;
    return (data['drafts'] as List)
        .map((e) => DraftSummary.fromJson(e))
        .toList();
  } on ApiFailure catch (error) {
    if (error.status == 404 || error.status == 405) return null;
    if (error.status == 500) {
      final capabilities = await client.request(
        'GET',
        '/system/capabilities',
        timeout: const Duration(seconds: 8),
        abortTrigger: abortTrigger,
      );
      if (capabilities is Json && capabilities['draftSync'] != true) {
        return null;
      }
    }
    rethrow;
  }
}

typedef DraftSnapshot = ({Json data, List<DraftAttachment> files});
typedef DraftTextPreview = ({String? subject, String? body});
typedef DraftSendReference = ({String id, String revision});

DraftTextPreview _draftText(Json data) {
  final subject = data['subject'], body = data['bodyText'];
  return (
    subject: subject is String ? subject : null,
    body: body is String ? body : null,
  );
}

typedef _DraftPayload = ({
  Json content,
  List<String> fileIds,
  String signature,
});
typedef _DraftEdit = ({Json data, List<DraftAttachment> files, bool meaningful});
final _draftFileHash = RegExp(r'^[0-9a-f]{64}$');
const _backgroundHashThreshold = 512 * 1024;
ApiFailure get _draftAttachmentSizeMismatch => ApiFailure(
  trLocale('草稿附件大小与清单不一致', 'Draft attachment size does not match the manifest'),
);

Map<String, String> _hashDraftFiles(Map<String, DraftAttachment> files) =>
    files.map((id, file) => MapEntry(id, sha256.convert(file.bytes).toString()));

class _QueuedDraftSave {
  _QueuedDraftSave(this.edit, {required this.waitForLookup});
  _DraftEdit edit;
  bool waitForLookup;
  late final Future<void> future;
}

bool isPreSubmissionFailure(Object error, DraftSendReference? draft) =>
    error is ApiFailure &&
    ([400, 401, 403, 404, 413, 422].contains(error.status) ||
        (draft != null &&
            error.status == 409 &&
            error.message == '这版草稿已变化，请核对最新内容后发送'));

class DraftSync {
  DraftSync(this.state, this.slot, {this.selected, this.contactEmail})
    : scope = state.scope,
      _client = state.api,
      _token = state.api.token;

  final AppState state;
  final String slot, scope;
  final DraftSummary? selected;
  final String? contactEmail;
  final ApiClient _client;
  final String? _token;
  String get localKey => selected == null ? slot : '$slot:${selected!.id}';

  String? _id, _revision, _signature, _pending, _pendingSignature;
  _DraftPayload? _lastPayload;
  DraftSnapshot? _recordedSnapshot;
  List<String> _remoteFiles = [];
  bool? _available;
  bool _dirty = false;
  bool _showingLocalFallback = false;
  bool get needsSync => _dirty && _available != false;
  bool forked = false;
  String? get notice => _available == false
      ? null
      : needsSync
      ? trLocale('草稿已保存在本机，待同步', 'Draft saved locally, pending sync')
      : forked
      ? trLocale(
          '检测到另一台设备的改动，已保存为另一版草稿',
          'Changes from another device detected; saved as a separate draft',
        )
      : _showingLocalFallback
      ? trLocale(
          '远端草稿读取失败，已显示本机版本',
          'Failed to load remote draft; showing local version',
        )
      : _revision == null
      ? null
      : trLocale('草稿已同步', 'Draft synced');

  Future<void> _queue = Future.value();
  _QueuedDraftSave? _queuedSave;
  final _restoreAbort = Completer<void>();
  Future<List<DraftSummary>?>? _restoreLookup;
  bool _restoreLookupPending = false;

  void cancelRestore() {
    if (!_restoreAbort.isCompleted) _restoreAbort.complete();
  }

  Future<T> _serial<T>(Future<T> Function() work) {
    // Later autosaves must not replace edits queued before this operation.
    _queuedSave = null;
    final next = _queue.then((_) => work());
    _queue = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  bool get _current =>
      state.authenticated &&
      state.scope == scope &&
      identical(state.api, _client) &&
      _client.token == _token;

  _DraftPayload _payload(Json data, List<DraftAttachment> files) {
    final content = {
      'accountId': data['accountId'],
      'from': data['from'],
      'toText': data['toText'] ?? contactEmail ?? '',
      'ccText': data['ccText'] ?? '',
      'subject': data['subject'] ?? '',
      'bodyText': data['bodyText'] ?? '',
      'inReplyTo': data['inReplyTo'],
      'contactEmail': data['contactEmail'] ?? contactEmail,
    };
    final fileIds = files.map((f) => f.id).toList();
    final previous = _lastPayload;
    final cacheable = content.values.every((value) => value is String?);
    if (cacheable &&
        previous != null &&
        mapEquals(previous.content, content) &&
        listEquals(previous.fileIds, fileIds)) {
      return previous;
    }
    final signature = sha256
        .convert(utf8.encode(jsonEncode([content, fileIds])))
        .toString();
    final payload = (content: content, fileIds: fileIds, signature: signature);
    _lastPayload = cacheable ? payload : null;
    return payload;
  }

  bool _hasContent(Json data, List<DraftAttachment> files) =>
      files.isNotEmpty ||
      [
        'bodyText',
        'subject',
        'toText',
        'ccText',
      ].any((key) => (data[key] as String? ?? '').trim().isNotEmpty);

  Future<void> _record(
    Json data,
    List<DraftAttachment> files, {
    Set<String> replaceFiles = const {},
  }) async {
    _recordedSnapshot = null;
    final canReuse =
        _signature != null &&
        _pending == null &&
        data['status'] == null &&
        data.values.every((value) => value is String?);
    final snapshot = canReuse
        ? (data: Map.of(data), files: List.of(files))
        : null;
    await state.storage.cacheDraft(
      scope,
      localKey,
      {
        ...data,
        '_draftSync': {
          'id': _id,
          'revision': _revision,
          'signature': _signature,
          'pending': _pending,
          'pendingSignature': _pendingSignature,
          'files': _remoteFiles,
          'hasLocalFiles': files.isNotEmpty,
        },
      },
      files,
      replaceFiles: replaceFiles,
    );
    _recordedSnapshot = snapshot;
  }

  bool _isRecordedAndSynced(
    Json data,
    List<DraftAttachment> files,
    String signature,
  ) {
    final recorded = _recordedSnapshot;
    return recorded != null &&
        _current &&
        !_dirty &&
        _pending == null &&
        signature == _signature &&
        mapEquals(recorded.data, data) &&
        listEquals(recorded.files, files);
  }

  Future<DraftSnapshot?> restore({
    bool Function(Json)? meaningful,
    void Function(DraftTextPreview)? onTextPreview,
    VoidCallback? onPendingUpload,
  }) => _serial(() async {
    if (_restoreAbort.isCompleted) return null;
    _showingLocalFallback = false;
    _recordedSnapshot = null;
    final local = await state.storage.cached(scope, localKey) as Json?;
    if (_restoreAbort.isCompleted) return null;
    final metadata = local?['_draftSync'] as Json?;
    if (local != null && onTextPreview != null && _current) {
      final text = _draftText(local);
      final body = text.body?.isNotEmpty == true ? text.body : null;
      if (body != null || text.subject?.isNotEmpty == true) {
        onTextPreview((subject: text.subject, body: body));
      }
    }
    final attachments = local == null || metadata?['hasLocalFiles'] == false
        ? Future.value(<DraftAttachment>[])
        : state.storage.draftAttachments(scope, localKey);
    final lookup = local != null && local['status'] == null && _current
        ? (readDraftSummaries(
            _client,
            slot: slot,
            abortTrigger: _restoreAbort.future,
          )..ignore())
        : null;
    final files = await attachments;
    if (_restoreAbort.isCompleted) return null;
    _id = metadata?['id'];
    _revision = metadata?['revision'];
    _signature = metadata?['signature'];
    _pending = metadata?['pending'];
    _pendingSignature = metadata?['pendingSignature'];
    _remoteFiles = (metadata?['files'] as List? ?? []).cast<String>();
    final localCopy = local == null ? null : (data: local, files: files);
    if (local?['status'] != null) return localCopy;
    final hasLocal =
        local != null &&
        (files.isNotEmpty ||
            (meaningful?.call(local) ?? _hasContent(local, files)));
    final payload = local != null && (_revision != null || hasLocal)
        ? _payload(local, files)
        : null;
    _dirty = payload != null && payload.signature != _signature;
    if (!_current) return localCopy;
    if (_dirty &&
        lookup != null &&
        onPendingUpload != null &&
        _available == null) {
      _restoreLookup = lookup;
      _restoreLookupPending = true;
      lookup.whenComplete(() {
        if (!identical(_restoreLookup, lookup)) return;
        _restoreLookupPending = false;
        if (_current && !_restoreAbort.isCompleted && _dirty) onPendingUpload();
      }).ignore();
      return localCopy;
    }
    try {
      if (selected != null && localCopy == null) {
        return await _download(
          selected!.id,
          explicitlySelected: true,
          onTextPreview: onTextPreview,
        );
      }
      final list =
          await (lookup ??
              readDraftSummaries(
                _client,
                slot: slot,
                abortTrigger: _restoreAbort.future,
              ));
      if (_restoreAbort.isCompleted) return null;
      if (!_current) return localCopy;
      _available = list != null;
      if (list == null) return localCopy;
      if (_dirty && local != null) {
        if (onPendingUpload == null) {
          await _upload(local, files, payload: payload, summaries: list);
        } else {
          onPendingUpload();
        }
        return localCopy;
      }
      final draft =
          list.where((d) => d.id == (_id ?? selected?.id)).firstOrNull ??
          (selected == null && _id == null ? list.firstOrNull : null);
      if (draft == null) {
        if (_id != null) {
          await _clearLocal();
          return null;
        }
        return localCopy;
      }
      if (local != null && draft.revision == _revision) {
        if (draft.status == null) {
          if (_pending == null &&
              metadata?['hasLocalFiles'] == files.isNotEmpty) {
            final data = Map.of(local)..remove('_draftSync');
            if (data.values.every((value) => value is String?)) {
              _recordedSnapshot = (data: data, files: List.of(files));
            }
          }
          return localCopy;
        }
        final locked = {
          ...local,
          'requestId': draft.revision,
          'status': draft.status,
        };
        await _record(locked, files);
        return (data: locked, files: files);
      }
      return await _download(
        draft.id,
        localFiles: _id == draft.id ? files : const [],
        onTextPreview: onTextPreview,
      );
    } on ApiFailure {
      if (_restoreAbort.isCompleted) return null;
      if (localCopy == null) rethrow;
      _showingLocalFallback = hasLocal || _revision != null;
      return localCopy;
    }
  });

  Future<DraftSnapshot?> _download(
    String id, {
    bool explicitlySelected = false,
    List<DraftAttachment> localFiles = const [],
    void Function(DraftTextPreview)? onTextPreview,
  }) async {
    final Json view;
    try {
      view = await _client.request(
        'GET',
        '/drafts/$id',
        abortTrigger: _restoreAbort.future,
      ) as Json;
    } on ApiFailure catch (error) {
      if (explicitlySelected && error.status == 404) {
        throw ApiFailure(
          trLocale(
            '这版草稿已发送或删除，请刷新草稿列表',
            'This draft has already been sent or deleted. Please refresh the drafts list',
          ),
          404,
        );
      }
      rethrow;
    }
    if (!_current || _restoreAbort.isCompleted) return null;
    _available = true;
    final summary = DraftSummary.fromJson(view['summary'] as Json);
    final data = {
      ...view['content'] as Json,
      'requestId': summary.revision,
      'status': summary.status,
    };
    final entries = view['files'];
    if (entries is! List) {
      throw ApiFailure(trLocale('草稿附件清单无效', 'Invalid draft attachment manifest'));
    }
    if (entries.length > maxSendAttachments) {
      throw ApiFailure(trLocale('草稿附件数量超过限制', 'Too many draft attachments'));
    }
    final manifest = <({String id, String name, int size, String? hash})>[];
    final ids = <String>{};
    var remaining = maxSendAttachmentBytes;
    for (final entry in entries) {
      if (entry
          case {
            'id': final String id,
            'name': final String name,
            'size': final int size,
          }
          when id.isNotEmpty && name.isNotEmpty && size >= 0 && ids.add(id)) {
        if (size > remaining) {
          throw ApiFailure(
            trLocale('草稿附件合计超过 10 MB', 'Draft attachments exceed 10 MB total'),
          );
        }
        remaining -= size;
        final hash = entry['sha256'];
        manifest.add((
          id: id,
          name: name,
          size: size,
          hash: hash is String && _draftFileHash.hasMatch(hash) ? hash : null,
        ));
      } else {
        throw ApiFailure(trLocale('草稿附件清单无效', 'Invalid draft attachment manifest'));
      }
    }
    onTextPreview?.call(_draftText(data));
    final previous = {for (final file in localFiles) file.id: file};
    final revalidate = view['fileRevalidation'] == true;
    final candidates = <String, DraftAttachment>{};
    var bytesToHash = 0;
    for (final file in manifest) {
      final local = previous[file.id];
      if ((file.hash != null || revalidate) &&
          local != null &&
          local.name == file.name &&
          local.bytes.length == file.size) {
        candidates[file.id] = local;
        bytesToHash += local.bytes.length;
      }
    }
    final hashes = !kIsWeb && bytesToHash >= _backgroundHashThreshold
        ? compute(_hashDraftFiles, candidates)
        : null;
    final downloadAbort = Completer<void>();
    final abortTrigger = Future.any<void>([
      _restoreAbort.future,
      downloadAbort.future,
    ]);
    final replaceFiles = <String>{};
    final files = await Future.wait(
      manifest.map((file) async {
        final fileId = file.id;
        final local = candidates[fileId];
        String? localHash;
        if (local != null) {
          localHash = hashes == null
              ? sha256.convert(local.bytes).toString()
              : (await hashes)[fileId];
        }
        if (local != null && file.hash != null && localHash == file.hash) {
          return local;
        }
        if (!_current || _restoreAbort.isCompleted || downloadAbort.isCompleted) {
          throw ApiFailure(trLocale('请求已取消', 'Request cancelled'));
        }
        final bytes = await _client.downloadFile(
          '/drafts/$id/files/${Uri.encodeComponent(fileId)}',
          query: {'revision': summary.revision},
          abortTrigger: abortTrigger,
          rejectFileSize: (received) =>
              received > file.size ? _draftAttachmentSizeMismatch : null,
          cached: file.hash == null && localHash != null
              ? (etag: 'W/"mailisle-draft-file-$localHash"', bytes: local!.bytes)
              : null,
        );
        if (bytes.length != file.size) throw _draftAttachmentSizeMismatch;
        final old = previous[fileId];
        if (old != null) {
          if (old.name == file.name &&
              (identical(old.bytes, bytes) ||
                  (file.hash == null && listEquals(old.bytes, bytes)))) {
            return old;
          }
          replaceFiles.add(fileId);
        }
        return DraftAttachment(fileId, file.name, bytes);
      }),
      eagerError: true,
    ).whenComplete(downloadAbort.complete);
    if (!_current || _restoreAbort.isCompleted) return null;
    _id = summary.id;
    _revision = summary.revision;
    final payload = _payload(data, files);
    _signature = payload.signature;
    _remoteFiles = payload.fileIds;
    _pending = _pendingSignature = null;
    _dirty = false;
    await _record(data, files, replaceFiles: replaceFiles);
    return (data: data, files: files);
  }

  Future<void> save(
    Json data,
    List<DraftAttachment> files, {
    required bool meaningful,
    bool waitForLookup = true,
  }) {
    final edit = (data: data, files: files, meaningful: meaningful);
    if (data['status'] != null) return _serial(() => _save(edit));
    final queued = _queuedSave;
    if (queued != null) {
      queued.edit = edit;
      queued.waitForLookup = queued.waitForLookup || waitForLookup;
      return queued.future;
    }
    final pending = _QueuedDraftSave(edit, waitForLookup: waitForLookup);
    pending.future = _serial(() {
      if (identical(_queuedSave, pending)) _queuedSave = null;
      return _save(pending.edit, waitForLookup: pending.waitForLookup);
    });
    _queuedSave = pending;
    return pending.future;
  }

  Future<void> _save(_DraftEdit edit, {bool waitForLookup = true}) async {
    final (:data, :files, :meaningful) = edit;
    if (data['status'] != null || (!meaningful && _id == null)) {
      await _record(data, files);
      return;
    }
    final payload = _payload(data, files);
    if (_isRecordedAndSynced(data, files, payload.signature)) return;
    final staged = _stageNewUpload(payload.signature);
    await _record(data, files);
    _dirty = payload.signature != _signature;
    if (!_dirty || !_current || _available == false) return;
    // Keep autosaves durable while the restore's lookup is still running.
    if (!waitForLookup && _restoreLookupPending) return;
    try {
      await _upload(data, files, payload: payload, staged: staged);
      if (!_current) throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
    } on ApiFailure {
      // The local copy is already durable. Retry on later saves or foreground refresh.
    }
  }

  bool _stageNewUpload(String signature) {
    final staged =
        signature != _signature &&
        _current &&
        _available == true &&
        _pending == null;
    // Persist the new content and its retry revision in the same transaction.
    if (staged) _stageUpload(signature);
    return staged;
  }

  void _stageUpload(String signature) {
    _id ??= const Uuid().v4();
    _pending ??= const Uuid().v4();
    _pendingSignature = signature;
  }

  Future<void> _resolvePending() async {
    if (_pending == null || _id == null) return;
    try {
      final view = await _client.request('GET', '/drafts/$_id') as Json;
      final summary = DraftSummary.fromJson(view['summary'] as Json);
      if (summary.revision == _pending) {
        _revision = _pending;
        _signature = _pendingSignature;
        _remoteFiles = (view['files'] as List)
            .map((f) => f['id'] as String)
            .toList();
      }
    } on ApiFailure catch (error) {
      if (error.status != 404) rethrow;
    }
    _pending = _pendingSignature = null;
  }

  Future<void> _upload(
    Json data,
    List<DraftAttachment> files, {
    _DraftPayload? payload,
    List<DraftSummary>? summaries,
    bool staged = false,
  }) async {
    if (_available == null) {
      final lookup = _restoreLookup;
      _restoreLookup = null;
      _restoreLookupPending = false;
      summaries ??= await (lookup != null && !_restoreAbort.isCompleted
          ? lookup
          : readDraftSummaries(_client, slot: slot));
      _available = summaries != null;
    }
    if (!_current || _available != true) return;
    final (:content, :fileIds, :signature) = payload ?? _payload(data, files);
    if (_signature == signature) {
      _dirty = false;
      return;
    }
    if (!staged && _pending != null) {
      if (_pendingSignature != signature) {
        await _resolvePending();
      } else if (files.isNotEmpty &&
          (_revision == null || !listEquals(_remoteFiles, fileIds))) {
        try {
          summaries ??= await readDraftSummaries(_client, slot: slot);
        } on ApiFailure {
          // The same revision can still be retried if the lookup fails.
        }
        if (!_current) throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
        if (summaries?.any(
              (draft) => draft.id == _id && draft.revision == _pending,
            ) ==
            true) {
          // The same payload signature identifies the file IDs sent with this revision.
          _revision = _pending;
          _signature = signature;
          _pending = _pendingSignature = null;
          _remoteFiles = fileIds;
          _dirty = false;
          _showingLocalFallback = false;
          await _record(data, files);
          return;
        }
      }
    }
    Future<void> put() async {
      if (!_current) throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
      // A matching pending revision is already in the local snapshot.
      if (_id == null || _pending == null || _pendingSignature != signature) {
        _stageUpload(signature);
        await _record(data, files);
        if (!_current) throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
      }
      final reuse = _revision != null && listEquals(_remoteFiles, fileIds);
      final result = await _client.uploadDraftFiles('PUT', '/drafts/$_id', {
        'slot': slot,
        'revision': _pending,
        'expectedRevision': _revision,
        'content': content,
        'fileIds': fileIds,
        'reuseFiles': reuse,
      }, reuse ? [] : files);
      _revision = result['revision'];
      _signature = signature;
      _pending = _pendingSignature = null;
      _remoteFiles = fileIds;
      _dirty = false;
      _showingLocalFallback = false;
      await _record(data, files);
    }

    try {
      await put();
    } on ApiFailure catch (error) {
      if (error.status != 409) rethrow;
      // Save stale edits as a separate draft. Never replace another device's version.
      _id = _revision = _signature = _pending = _pendingSignature = null;
      _remoteFiles = [];
      forked = true;
      await put();
    }
  }

  Future<DraftSendReference?> prepare(Json data, List<DraftAttachment> files) =>
      _serial(() async {
        final payload = _payload(data, files);
        final staged = _stageNewUpload(payload.signature);
        if (!_isRecordedAndSynced(data, files, payload.signature)) {
          await _record(data, files);
        }
        if (!_current) throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
        final alreadyForked = forked;
        await _upload(data, files, payload: payload, staged: staged);
        if (!_current) throw ApiFailure(trLocale('登录状态已改变', 'Sign-in status has changed'));
        if (!alreadyForked && forked) {
          throw ApiFailure(
            trLocale(
              '另一台设备已更新，已另存草稿，请核对后再发送',
              'Updated on another device and saved as a separate draft. Please review before sending',
            ),
          );
        }
        if (_available == false) {
          if (_id != null) {
            throw ApiFailure(
              trLocale(
                '当前服务暂不支持发送同步草稿',
                'The current server does not support sending synced drafts',
              ),
            );
          }
          return null;
        }
        if (_id == null || _revision == null || _dirty) {
          throw ApiFailure(
            trLocale(
              '草稿尚未同步，请稍后再发送',
              'Draft is not synced yet. Please try sending again shortly',
            ),
          );
        }
        return (id: _id!, revision: _revision!);
      });

  void retrySend() => _signature = null;

  Future<void> discard() => _serial(() async {
    if (_id != null) {
      if (!_current || _available == false) {
        throw ApiFailure(
          trLocale(
            '请连接支持草稿同步的服务后再删除',
            'Please connect to a server that supports draft sync before deleting',
          ),
        );
      }
      await _resolvePending();
      if (_revision != null) {
        await _client.request(
          'DELETE',
          '/drafts/$_id',
          query: {'revision': _revision!},
        );
      }
    }
    await _clearLocal();
  });

  Future<void> sent() => _serial(_clearLocal);

  Future<void> _clearLocal() async {
    _recordedSnapshot = null;
    await state.storage.cacheDraft(scope, localKey, null, []);
    _id = _revision = _signature = _pending = _pendingSignature = null;
    _lastPayload = null;
    _restoreLookup = null;
    _restoreLookupPending = false;
    _remoteFiles = [];
    _dirty = forked = false;
    _showingLocalFallback = false;
  }
}
