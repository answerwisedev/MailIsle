import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/account_dialog.dart';
import 'package:mailisle/ui/chat_widgets.dart';

import 'support/fakes.dart';

void main() {
  Future<void> open(
    WidgetTester tester, {
    void Function(Json)? saved,
    Future<Json> Function(String)? discover,
    Size size = const Size(390, 844),
    AppState? state,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final tracksPresets = state == null;
    var presetRequests = 0;
    state ??= testState(
      onAccountSaved: saved,
      onDiscover: discover,
      onProviderList: () => presetRequests++,
    );
    if (!state.authenticated) {
      await state.start();
      await state.authenticate('tester', 'test-password-long');
    }
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    if (tracksPresets) expect(presetRequests, 0);
    await tester.tap(find.widgetWithText(FilledButton, '连接邮箱'));
    await tester.pumpAndSettle();
    if (tracksPresets) expect(presetRequests, 1);
  }

  final email = find.widgetWithText(TextFormField, '邮箱地址');
  final secret = find.widgetWithText(TextFormField, '密码 / 授权码');
  final connect = find.descendant(
    of: find.byType(AccountDialog),
    matching: find.widgetWithText(FilledButton, '连接邮箱'),
  );
  Future<void> identify(WidgetTester tester, String value) async {
    await tester.enterText(email, value);
    await tester.pump(const Duration(milliseconds: 550));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'unread badges stay circular for single digits at normal and enlarged text sizes',
    (tester) async {
      for (final scale in [1.0, 2.0]) {
        for (final count in [1, 9, 10, 99, 120]) {
          await tester.pumpWidget(
            MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                child: Center(child: UnreadBadge(count: count)),
              ),
            ),
          );
          final size = tester.getSize(find.byType(UnreadBadge));
          if (count < 10) expect(size.width, size.height);
          expect(size.width, greaterThanOrEqualTo(size.height));
          expect(find.text(count > 99 ? '99+' : '$count'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      }
    },
  );

  testWidgets('mobile QQ setup only needs email and authorization code', (
    tester,
  ) async {
    final saved = <Json>[];
    final discoveries = <String>[];
    await open(tester, saved: saved.add, discover: (address) async {
      discoveries.add(address);
      return {'provider': providerFixtures.first, 'source': 'DOMAIN'};
    });
    expect(find.byType(TextFormField), findsNWidgets(2));
    expect(find.text('填写服务商提供的连接信息'), findsNothing);
    expect(find.text('服务器登录名'), findsNothing);
    await identify(tester, 'person@qq.com');
    expect(find.text('已识别 QQ 邮箱'), findsOneWidget);
    await identify(tester, 'corrected@QQ.COM');
    expect(find.text('已识别 QQ 邮箱'), findsOneWidget);
    expect(discoveries, ['person@qq.com']);
    await tester.enterText(secret, 'isolated-test-code');
    await tester.tap(connect);
    await tester.pumpAndSettle();
    expect(saved, hasLength(1));
    expect(saved.single['name'], 'corrected');
    expect(saved.single['username'], 'corrected@QQ.COM');
    expect(discoveries, ['person@qq.com']);
    expect(saved.single['imap']['host'], 'imap.qq.com');
    expect(saved.single['smtp']['port'], 465);
    expect(saved.single['verifyConnection'], isTrue);
    expect(find.byType(AccountDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'returning to a recognized domain reuses its connection settings',
    (tester) async {
      final saved = <Json>[];
      final discoveries = <String>[];
      await open(tester, saved: saved.add, discover: (address) async {
        discoveries.add(address);
        final direct = address.endsWith('@163.com');
        return {
          'provider': providerFixtures[direct ? 1 : 2],
          'source': direct ? 'DOMAIN' : 'MX',
        };
      });
      await identify(tester, 'person@company.test');
      expect(find.text('已识别 腾讯企业邮箱'), findsOneWidget);
      expect(find.byType(TextFormField), findsNWidgets(2));

      await identify(tester, 'person@163.com');
      expect(find.text('已识别 网易 163'), findsOneWidget);
      await tester.enterText(email, 'corrected@COMPANY.TEST');
      await tester.pump();
      expect(find.text('已识别 腾讯企业邮箱'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 550));
      expect(discoveries, ['person@company.test', 'person@163.com']);

      await tester.enterText(secret, 'isolated-test-code');
      await tester.tap(connect);
      await tester.pumpAndSettle();
      expect(saved.single['providerId'], 'tencent_exmail');
      expect(saved.single['imap']['host'], 'imap.exmail.qq.com');
      expect(saved.single['username'], 'corrected@COMPANY.TEST');
      expect(discoveries, hasLength(2));
    },
  );

  testWidgets(
    'outdated discovery results never replace a newly typed address',
    (tester) async {
      final first = Completer<Json>();
      await open(
        tester,
        discover: (email) => email.endsWith('@qq.com')
            ? first.future
            : Future.value({
                'provider': providerFixtures[1],
                'source': 'DOMAIN',
              }),
      );
      await tester.enterText(email, 'person@qq.com');
      await tester.pump(const Duration(milliseconds: 550));
      await identify(tester, 'person@163.com');
      first.complete({'provider': providerFixtures[0], 'source': 'DOMAIN'});
      await tester.pumpAndSettle();
      expect(find.text('已识别 网易 163'), findsOneWidget);
      expect(find.text('已识别 QQ 邮箱'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('changing the address aborts discovery and save joins the new request', (tester) async {
    final discoveries = <String>[];
    final saved = <Json>[];
    final releaseOld = Completer<void>(), releaseNew = Completer<void>();
    var aborted = false;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..starting = false
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final path = request.url.pathSegments.last;
          http.Response response;
          if (path == 'discover') {
            final lookup = request as http.AbortableRequest;
            final address = (jsonDecode(lookup.body) as Json)['email'] as String;
            discoveries.add(address);
            if (address.endsWith('@qq.com')) {
              await Future.any<void>([
                lookup.abortTrigger!.then((_) => aborted = true),
                releaseOld.future,
              ]);
              throw http.RequestAbortedException(request.url);
            }
            await releaseNew.future;
            response = jsonResponse({
              'provider': providerFixtures[1],
              'source': 'DOMAIN',
            });
          } else if (path == 'accounts' && request.method == 'POST') {
            final account = jsonDecode((request as http.Request).body) as Json;
            saved.add(account);
            response = jsonResponse({...accountJson, ...account});
          } else {
            response = jsonResponse(path == 'providers' ? providerFixtures : []);
          }
          return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
        }),
      );
    addTearDown(state.dispose);
    addTearDown(() {
      releaseOld.complete();
      if (!releaseNew.isCompleted) releaseNew.complete();
    });
    await open(tester, state: state);

    await tester.enterText(email, 'person@qq.com');
    await tester.pump(const Duration(milliseconds: 550));
    expect(discoveries, ['person@qq.com']);
    await tester.enterText(email, 'person@163.com');
    await tester.pump(const Duration(milliseconds: 550));
    expect(aborted, isTrue);
    expect(discoveries, ['person@qq.com', 'person@163.com']);

    await tester.enterText(email, 'corrected@163.com');
    await tester.pump(const Duration(milliseconds: 550));
    expect(discoveries, ['person@qq.com', 'person@163.com']);

    await tester.enterText(secret, 'isolated-test-code');
    await tester.tap(connect);
    await tester.pump();
    expect(discoveries, ['person@qq.com', 'person@163.com']);
    expect(saved, isEmpty);

    releaseNew.complete();
    await tester.pumpAndSettle();
    expect(saved.single['email'], 'corrected@163.com');
    expect(saved.single['providerId'], '163');
  });

  testWidgets(
    'unknown domains expose manual configuration and preserve deliberate edits',
    (tester) async {
      final saved = <Json>[];
      await open(tester, saved: saved.add, size: const Size(1000, 900));
      await identify(tester, 'person@unknown.test');
      expect(find.textContaining('暂未识别'), findsOneWidget);
      final hosts = find.widgetWithText(TextFormField, '服务器主机名');
      expect(hosts, findsNWidgets(2));
      await tester.ensureVisible(hosts.first);
      await tester.enterText(hosts.first, 'imap.private.example');
      await tester.ensureVisible(hosts.last);
      await tester.enterText(hosts.last, 'smtp.private.example');
      await tester.ensureVisible(email);
      await tester.enterText(email, 'person@qq.com');
      await tester.pump(const Duration(milliseconds: 550));
      await tester.ensureVisible(secret);
      await tester.enterText(secret, 'isolated-test-code');
      await tester.tap(connect);
      await tester.pumpAndSettle();
      expect(saved.single['imap']['host'], 'imap.private.example');
      expect(saved.single['smtp']['host'], 'smtp.private.example');
      expect(saved.single['username'], 'person@qq.com');
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'saved account keeps its endpoints and can retain its encrypted credential',
    (tester) async {
      final saved = <Json>[];
      await open(tester, saved: saved.add);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(Scaffold).first);
      unawaited(
        showAccountDialog(context, account: MailAccount.fromJson(accountJson)),
      );
      await tester.pumpAndSettle();
      expect(find.text('使用已保存的连接配置'), findsOneWidget);
      expect(find.byType(TextFormField), findsNWidgets(2));
      await tester.tap(find.widgetWithText(FilledButton, '保存邮箱'));
      await tester.pumpAndSettle();
      expect(saved, hasLength(1));
      expect(saved.single['secret'], isNull);
      expect(saved.single['imap']['host'], 'imap.qq.com');
      expect(saved.single['name'], '个人邮箱');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('discovery failure leaves an actionable manual form', (
    tester,
  ) async {
    await open(tester, discover: (_) async => throw StateError('offline'));
    await identify(tester, 'person@unknown.test');
    expect(find.textContaining('暂时无法自动识别'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, '服务器主机名'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'JMAP preset hides IMAP SMTP and sends the session address and token',
    (tester) async {
      final saved = <Json>[];
      await open(tester, saved: saved.add, size: const Size(900, 1000));
      await identify(tester, 'alice@unknown.test');
      final service = find.widgetWithText(
        DropdownButtonFormField<String>,
        '邮箱服务',
      );
      await tester.ensureVisible(service);
      await tester.tap(service);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Fastmail · JMAP').last);
      await tester.pumpAndSettle();
      expect(find.text('JMAP 会话地址'), findsOneWidget);
      expect(find.text('收信 · IMAP'), findsNothing);
      expect(find.text('发信 · SMTP'), findsNothing);
      final token = find.widgetWithText(TextFormField, '访问令牌');
      await tester.ensureVisible(token);
      await tester.enterText(token, 'fixture-api-token');
      await tester.tap(connect);
      await tester.pumpAndSettle();
      expect(saved.single['protocol'], 'JMAP');
      expect(saved.single['authType'], 'OAUTH2');
      expect(saved.single['jmapUrl'], 'https://api.fastmail.com/jmap/session');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('compact phone keyboard leaves the connect action reachable', (
    tester,
  ) async {
    await open(tester, size: const Size(390, 640));
    await identify(tester, 'person@qq.com');
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    await tester.ensureVisible(secret);
    await tester.enterText(secret, 'isolated-test-code');
    await tester.pumpAndSettle();
    expect(connect.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
