import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/models.dart';

import 'support/fakes.dart';

class TrackingAccountStorage extends MemoryStorage {
  int accountWrites = 0;
  bool failNextAccountWrite = false;

  @override
  Future<void> cache(String scope, String key, dynamic value) async {
    if (key == 'accounts') {
      accountWrites++;
      if (failNextAccountWrite) {
        failNextAccountWrite = false;
        throw StateError('fixture account cache write failed');
      }
    }
    await super.cache(scope, key, value);
  }
}

class SharedService {
  List<Json> accounts = [], conversations = [];
  var sessions = 0, presetRequests = 0, syncRequests = 0;
  Completer<http.Response>? delayedAccounts, delayedPresets, delayedSync;

  AppState device([MemoryStorage? storage]) => AppState(
    storage ?? MemoryStorage(),
    apiFactory: (url) => ApiClient(
      url,
      client: MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/system/status')) {
          return jsonResponse({'initialized': true});
        }
        if (path.endsWith('/auth/login')) {
          return jsonResponse({
            'token': 'device-${++sessions}',
            'expiresAt': DateTime.now()
                .add(const Duration(days: 7))
                .millisecondsSinceEpoch,
            'owner': {'id': 'same-owner', 'username': 'tester'},
          });
        }
        if (path.endsWith('/auth/me')) {
          return jsonResponse({'id': 'same-owner', 'username': 'tester'});
        }
        if (path.endsWith('/accounts')) {
          if (request.method == 'POST') {
            final input = jsonDecode(request.body) as Json;
            accounts.add(
              {...accountJson, ...input, 'id': 'remote-${accounts.length + 1}'}
                ..remove('secret'),
            );
            return jsonResponse(accounts.last, 201);
          }
          if (delayedAccounts != null) {
            final pending = delayedAccounts!;
            delayedAccounts = null;
            return pending.future;
          }
          return jsonResponse(accounts);
        }
        if (path.contains('/accounts/')) {
          final id = path.split('/').last;
          if (request.method == 'DELETE') {
            accounts.removeWhere((a) => a['id'] == id);
          }
          if (request.method == 'PUT') {
            final input = jsonDecode(request.body) as Json;
            accounts = accounts
                .map(
                  (a) => a['id'] == id
                      ? ({...a, ...input, 'id': id}..remove('secret'))
                      : a,
                )
                .toList();
            return jsonResponse(accounts.singleWhere((a) => a['id'] == id));
          }
          return jsonResponse(true);
        }
        if (path.endsWith('/providers')) {
          presetRequests++;
          final pending = delayedPresets;
          if (pending != null) {
            delayedPresets = null;
            return pending.future;
          }
          return jsonResponse(providerFixtures);
        }
        if (path.endsWith('/conversations/sync')) {
          syncRequests++;
          if (delayedSync != null) {
            final pending = delayedSync!;
            delayedSync = null;
            return pending.future;
          }
          return jsonResponse({'failures': [], 'warnings': []});
        }
        if (path.endsWith('/conversations')) return jsonResponse(conversations);
        return jsonResponse(true);
      }),
    ),
  );
  Future<AppState> login() async {
    final state = device();
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    return state;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'mail refresh reuses cached account settings and retries failed writes',
    () async {
      final server = SharedService()..accounts = [accountJson];
      final storage = TrackingAccountStorage();
      final device = server.device(storage);
      addTearDown(device.dispose);
      await device.start();
      await device.authenticate('tester', 'fixture-password');
      final accounts = device.accounts;
      final writes = storage.accountWrites;
      final syncs = server.syncRequests;

      await device.refresh();
      expect(device.accounts, same(accounts));
      expect(storage.accountWrites, writes);
      expect(server.syncRequests, syncs + 1);

      server.accounts = [
        {...accountJson, 'name': 'Renamed'},
      ];
      storage.failNextAccountWrite = true;
      await device.refresh();
      expect(device.accounts.single.name, 'Renamed');
      expect(storage.accountWrites, writes + 1);
      expect(device.error, contains('fixture account cache write failed'));

      await device.refresh();
      expect(storage.accountWrites, writes + 2);
      final cached = await storage.cached(device.scope, 'accounts') as List;
      expect(cached.single['name'], 'Renamed');
      expect(device.error, isNull);
    },
  );

  testWidgets('slow or failed provider presets do not delay mail refresh', (
    tester,
  ) async {
    final server = SharedService()..accounts = [accountJson];
    final device = await server.login();
    addTearDown(device.dispose);
    expect(device.providers, isEmpty);
    expect(server.presetRequests, 0);
    final delayed = Completer<http.Response>();
    addTearDown(() {
      if (!delayed.isCompleted) delayed.complete(jsonResponse(null, 503));
    });
    server.delayedPresets = delayed;
    final pendingPresets = device.loadProviderPresets();
    await tester.pump();
    expect(server.presetRequests, 1);
    server.conversations = [conversationJson];
    final syncRequests = server.syncRequests,
        presetRequests = server.presetRequests;

    var refreshed = false;
    final refresh = device.refresh().then((_) => refreshed = true);
    await tester.pump();

    expect(refreshed, isTrue);
    expect(device.conversations.single.id, conversationJson['id']);
    expect(server.syncRequests, syncRequests + 1);
    await device.refresh(sync: false);
    expect(server.presetRequests, presetRequests);

    delayed.complete(jsonResponse(null, 503));
    await tester.pump();
    await refresh;
    await pendingPresets;
    expect(device.providers, isEmpty);
    expect(device.offline, isFalse);
    expect(device.error, isNull);
    await device.loadProviderPresets();
    expect(device.providers, isNotEmpty);
    await device.loadProviderPresets();
    expect(server.presetRequests, presetRequests + 1);
  });

  test('a fresh device reads shared mailbox settings without knowing mailbox secrets', () async {
    final server = SharedService();
    final a = await server.login();
    expect(server.syncRequests, 0);
    await a.saveAccount({...accountJson, 'secret': 'fixture-app-code'});
    expect(a.accounts.single.email, 'alice@example.test');
    await a.refresh();
    expect(server.syncRequests, 1);
    final b = await server.login();
    expect(a.api.token, isNot(b.api.token));
    expect(b.accounts.single.email, 'alice@example.test');
    expect(b.accounts.single.toJson().containsKey('secret'), isFalse);
    expect(await b.storage.cached(b.scope, 'accounts'), isNotEmpty);
    final id = a.accounts.single.id;
    await a.saveAccount({
      ...accountJson,
      'name': 'Renamed',
      'secret': null,
    }, id: id);
    final afterRename = server.presetRequests;
    await b.refresh(sync: false);
    expect(server.presetRequests, afterRename);
    expect(b.accounts.single.name, 'Renamed');
    await b.storage.cache(b.scope, 'chat-draft:removed', {
      'accountId': id,
      'bodyText': 'old draft',
    });
    await b.storage.cache(b.scope, 'chat-draft:other', {
      'accountId': 'other',
      'bodyText': 'keep',
    });
    b.selectedAccountId = id;
    final beforeRemoval = server.syncRequests;
    a.mailboxWarnings = ['上次邮箱同步失败'];
    await a.removeAccount(id);
    expect(server.syncRequests, beforeRemoval);
    expect(a.mailboxWarnings, isEmpty);
    final afterRemoval = server.presetRequests;
    await b.refresh(sync: false);
    expect(server.presetRequests, afterRemoval);
    expect(b.accounts, isEmpty);
    expect(b.selectedAccountId, isNull);
    expect(await b.storage.cached(b.scope, 'chat-draft:removed'), isNull);
    expect(
      (await b.storage.cached(b.scope, 'chat-draft:other'))['bodyText'],
      'keep',
    );
    await b.refresh(sync: false);
    expect(server.presetRequests, afterRemoval);
    a.dispose();
    b.dispose();
  });

  test(
    'old mailbox and preset responses cannot repopulate a new session',
    () async {
      final server = SharedService();
      final device = await server.login();
      final delayed = Completer<http.Response>();
      final delayedPresets = Completer<http.Response>();
      server.delayedAccounts = delayed;
      server.delayedPresets = delayedPresets;
      final old = device.refresh(sync: false);
      final oldPresets = device.loadProviderPresets();
      await Future<void>.delayed(Duration.zero);
      await device.logout(remote: false);
      server.accounts = [
        {...accountJson, 'id': 'new-account', 'name': 'Current'},
      ];
      await device.authenticate('tester', 'fixture-password');
      await device.loadProviderPresets();
      delayed.complete(
        jsonResponse([
          {...accountJson, 'id': 'old-account', 'name': 'Stale'},
        ]),
      );
      delayedPresets.complete(jsonResponse([]));
      await old;
      await oldPresets;
      await Future<void>.delayed(Duration.zero);
      expect(device.authenticated, isTrue);
      expect(device.accounts.single.id, 'new-account');
      expect(device.providers, isNotEmpty);
      final saved =
          await device.storage.cached(device.scope, 'accounts') as List;
      expect(saved.single['id'], 'new-account');
      device.dispose();
    },
  );

  test(
    'a saved mailbox is visible before an older refresh finishes',
    () async {
      final server = SharedService();
      final device = await server.login();
      addTearDown(device.dispose);
      final delayed = Completer<http.Response>();
      server.delayedAccounts = delayed;
      final old = device.refresh(sync: false);
      await Future<void>.delayed(Duration.zero);
      var returned = false;
      final save = device
          .saveAccount({...accountJson, 'secret': 'fixture-code'})
          .then((_) => returned = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(returned, isTrue);
        expect(device.accounts.single.email, 'alice@example.test');
      } finally {
        delayed.complete(jsonResponse([]));
        await old;
        await save;
      }
      expect(device.accounts.single.email, 'alice@example.test');
      await device.refresh();
      expect(device.accounts.single.email, 'alice@example.test');
    },
  );

  test('a delayed expired sync cannot log out a newly authenticated device session', () async {
    final server = SharedService()..accounts = [accountJson];
    final device = await server.login();
    final delayed = Completer<http.Response>();
    server.delayedSync = delayed;
    final old = device.refresh();
    await Future<void>.delayed(Duration.zero);
    await device.logout(remote: false);
    await device.authenticate('tester', 'fixture-password');
    final token = device.api.token;
    delayed.complete(jsonResponse(null, 401));
    await old;
    expect(device.authenticated, isTrue);
    expect(device.api.token, token);
    expect(device.syncingChats, isFalse);
    expect(device.error, isNull);
    device.dispose();
  });
}
