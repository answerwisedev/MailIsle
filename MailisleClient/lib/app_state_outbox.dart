part of 'app_state.dart';

const _mobilePushEnabled = bool.fromEnvironment('MAILISLE_MOBILE_PUSH');
const _pushChannel = MethodChannel('ac.answer.mailisle/mobile_push');
const _outboxCacheKey = 'offline-outbox-v1';

extension AppStateOutboxAndPush on AppState {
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
    if (platform == null) {
      return trLocale(
        '当前平台不支持系统原生推送',
        'Native push notifications are not supported on this platform',
      );
    }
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
          outcome = trLocale(
            '服务端尚未启用 $platform 原生推送通道',
            'Server has not enabled the $platform native push channel yet',
          );
          return;
        }
        final token = await _pushChannel
            .invokeMethod<String>('token')
            .timeout(const Duration(seconds: 35));
        if (!current()) return;
        const key = 'mobilePushInstallation';
        var installation = await storage.preference(key);
        if (token == null && installation == null) {
          outcome = trLocale(
            '未获取到系统推送令牌（请检查通知权限与厂商推送证书配置）',
            'Failed to obtain system push token (please check notification permissions and vendor push certificate configuration)',
          );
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
        outcome = token == null
            ? trLocale('已取消本机推送注册', 'Unregistered push notifications for this device')
            : trLocale(
                '本机推送已成功注册（$platform）',
                'Push notifications registered for this device ($platform)',
              );
      } on ApiFailure catch (e) {
        outcome = e.message;
      } on PlatformException catch (e) {
        outcome =
            e.message ??
            trLocale('系统推送注册暂不可用', 'System push registration is temporarily unavailable');
      } on MissingPluginException {
        outcome = trLocale(
          '当前构建未启用原生推送通道',
          'Native push channel is not enabled in this build',
        );
      } on TimeoutException {
        outcome = trLocale('获取系统推送令牌超时', 'Timed out waiting for system push token');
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
      _notify();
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
    _notify();
    await _saveOfflineOutbox();
  }

  Future<void> removeOutboxItem(String requestId) async {
    offlineOutbox = offlineOutbox
        .where((e) => e.requestId != requestId)
        .toList();
    _notify();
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
        lastError: trLocale('服务器确认上次投递失败', 'Server confirmed the previous delivery failed'),
      );
      offlineOutbox = copy;
      _notify();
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
    _notify();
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
        _notify();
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
                lastError: trLocale(
                  '投递状态待确认（$status），请先核查原邮箱，避免重复发送',
                  'Delivery status unconfirmed ($status). Please check the original mailbox first to avoid resending',
                ),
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
        _notify();
      }
    } finally {
      flushingOutbox = false;
      _notify();
    }
    return sentCount;
  }
}
