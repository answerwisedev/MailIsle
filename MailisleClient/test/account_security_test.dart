import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/ui/account_security_dialog.dart';
import 'package:mailisle/ui/auth_screen.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

class _Server {
  bool hasPassword = true, recovery = true, legacy = false;
  List<String> providers = const [];
  String pollStatus = 'COMPLETED';
  final calls = <(String, Map<String, dynamic>)>[];

  Iterable<Map<String, dynamic>> bodies(String path) =>
      calls.where((call) => call.$1 == path).map((call) => call.$2);

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path.replaceFirst('/api/v1', '');
    if (request.method == 'POST' && request.body.isNotEmpty) {
      calls.add((path, jsonDecode(request.body) as Map<String, dynamic>));
    }
    final owner = {'id': 'owner', 'username': 'alice'};
    final session = {'token': 't', 'expiresAt': 4102444800000, 'owner': owner};
    return switch (path) {
      '/system/status' => jsonResponse({
        'initialized': true,
        'passwordRecovery': recovery,
      }),
      '/auth/login' || '/auth/recover' => jsonResponse(session),
      '/auth/me' => jsonResponse({
        ...owner,
        if (!legacy) 'hasPassword': hasPassword,
        if (!legacy) 'hasRecoveryCode': false,
        if (!legacy) 'identityProviders': providers,
      }),
      '/auth/password' => _passwordChanged(),
      '/auth/recovery-code' => jsonResponse({'recoveryCode': 'ABCD-EFGH'}),
      '/auth/reauth/social' => jsonResponse({
        'flowId': 'flow',
        'authorizeUrl': 'https://accounts.example.test/authorize',
      }),
      '/auth/social/flows/flow' => jsonResponse({
        'status': pollStatus,
        'error': 'mismatch',
      }),
      '/auth/account/delete' => jsonResponse(true),
      '/labels/assignments' => jsonResponse({}),
      '/accounts' ||
      '/conversations' ||
      '/messages' ||
      '/labels' ||
      '/rules' ||
      '/templates' => jsonResponse([]),
      _ => jsonResponse(null, 404),
    };
  }

  http.Response _passwordChanged() {
    hasPassword = true;
    return jsonResponse(true);
  }
}

Future<AppState> _start(_Server server, {bool signIn = true}) async {
  final state = AppState(
    MemoryStorage(),
    apiFactory: (url) => ApiClient(url, client: MockClient(server.handle)),
    initialLocaleCode: 'en',
  );
  await state.start();
  if (signIn) await state.authenticate('alice', 'password');
  return state;
}

Future<void> _pump(WidgetTester tester, AppState state, Widget child) async {
  await tester.pumpWidget(
    ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(home: Scaffold(body: child)),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _field(String label) => find.widgetWithText(TextField, label);

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.ensureVisible(find.text(text));
  await tester.tap(find.text(text));
  await tester.pump();
}

bool _enabled(WidgetTester tester, String text) =>
    tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, text))
        .onPressed !=
    null;

void _allowBrowser(WidgetTester tester) {
  // Plugins without a registered platform use this channel in widget tests.
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    channel,
    (_) async => true,
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    ),
  );
}

void main() {
  testWidgets('password account changes its password and gets a recovery code', (
    tester,
  ) async {
    final server = _Server();
    final state = await _start(server);
    await _pump(tester, state, const AccountSecurityDialog());

    expect(_enabled(tester, 'Save password'), isFalse);
    await tester.enterText(_field('Current MailIsle password'), 'old-password');
    await tester.enterText(_field('New password (8+ characters)'), 'new-pass-1');
    await tester.enterText(_field('Confirm new password'), 'different');
    await tester.pump();
    await _tap(tester, 'Save password');
    expect(find.text('Passwords do not match'), findsOneWidget);
    expect(server.bodies('/auth/password'), isEmpty);

    await tester.enterText(_field('Confirm new password'), 'new-pass-1');
    await _tap(tester, 'Save password');
    await tester.pumpAndSettle();
    expect(server.bodies('/auth/password').single, {
      'currentPassword': 'old-password',
      'newPassword': 'new-pass-1',
    });
    expect(find.textContaining('Password updated'), findsOneWidget);

    await tester.enterText(_field('Current MailIsle password'), 'new-pass-1');
    await tester.pump();
    await _tap(tester, 'Create recovery code');
    await tester.pumpAndSettle();
    expect(find.text('ABCD-EFGH'), findsOneWidget);
  });

  testWidgets('social account verifies in the browser before deletion', (
    tester,
  ) async {
    _allowBrowser(tester);
    final server = _Server()
      ..hasPassword = false
      ..providers = ['google'];
    final state = await _start(server);
    await _pump(tester, state, const AccountSecurityDialog(deleting: true));

    expect(_field('Current MailIsle password'), findsNothing);
    expect(_enabled(tester, 'Delete Permanently'), isFalse);

    server.pollStatus = 'FAILED';
    await _tap(tester, 'Verify with Google');
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('mismatch'), findsOneWidget);
    expect(_enabled(tester, 'Delete Permanently'), isFalse);

    server.pollStatus = 'COMPLETED';
    await _tap(tester, 'Verify with Google');
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(server.bodies('/auth/reauth/social').last, {'provider': 'google'});
    await _tap(tester, 'Delete Permanently');
    await tester.pumpAndSettle();
    expect(server.bodies('/auth/account/delete').single, {'password': ''});
    expect(state.authenticated, isFalse);
  });

  testWidgets('older servers still allow deletion with a password', (
    tester,
  ) async {
    final state = await _start(_Server()..legacy = true);
    await _pump(tester, state, const AccountSecurityDialog());
    expect(find.textContaining('Update this server'), findsOneWidget);
    await _pump(
      tester,
      state,
      const AccountSecurityDialog(key: ValueKey('delete'), deleting: true),
    );
    await tester.enterText(_field('Current MailIsle password'), 'password');
    await tester.pump();
    expect(_enabled(tester, 'Delete Permanently'), isTrue);
  });

  testWidgets('sign-in screen resets a forgotten password', (tester) async {
    final server = _Server();
    final state = await _start(server, signIn: false);
    await _pump(tester, state, const AuthScreen());
    await _tap(tester, 'Forgot password?');
    await tester.pumpAndSettle();
    final dialog = find.byType(RecoverAccountDialog);
    Finder field(String label) =>
        find.descendant(of: dialog, matching: _field(label));
    await tester.enterText(field('Username'), 'alice');
    await tester.enterText(field('Recovery code'), 'ABCD-EFGH');
    await tester.enterText(field('New password (8+ characters)'), 'recovered1');
    await tester.tap(find.text('Reset & Sign In'));
    await tester.pumpAndSettle();
    expect(server.bodies('/auth/recover').single, {
      'username': 'alice',
      'recoveryCode': 'ABCD-EFGH',
      'newPassword': 'recovered1',
    });
    expect(state.authenticated, isTrue);
    expect(dialog, findsNothing);
  });

  testWidgets('recovery is hidden when the server does not offer it', (
    tester,
  ) async {
    final state = await _start(_Server()..recovery = false, signIn: false);
    await _pump(tester, state, const AuthScreen());
    expect(find.text('Forgot password?'), findsNothing);
  });
}
