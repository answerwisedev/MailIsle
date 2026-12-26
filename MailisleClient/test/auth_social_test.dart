import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/ui/auth_screen.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  testWidgets('AuthScreen shows Google and Apple buttons when configured', (
    tester,
  ) async {
    final mockHttp = MockClient((request) async {
      if (request.url.path == '/api/v1/system/status') {
        return http.Response(
          jsonEncode({
            'code': 0,
            'msg': 'ok',
            'data': {
              'initialized': true,
              'allowRegistration': true,
              'socialProviders': ['apple', 'google'],
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('not found', 404);
    });

    final state = AppState(
      MemoryStorage(),
      apiFactory: (url) => ApiClient(url, client: mockHttp),
    );
    await state.start();

    expect(state.socialProviders, equals(['apple', 'google']));

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: AuthScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Apple'), findsOneWidget);
    expect(find.textContaining('Google'), findsOneWidget);
  });

  testWidgets('AuthScreen hides social buttons when none configured', (
    tester,
  ) async {
    final mockHttp = MockClient((request) async {
      if (request.url.path == '/api/v1/system/status') {
        return http.Response(
          jsonEncode({
            'code': 0,
            'msg': 'ok',
            'data': {
              'initialized': true,
              'allowRegistration': false,
              'socialProviders': [],
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('not found', 404);
    });

    final state = AppState(
      MemoryStorage(),
      apiFactory: (url) => ApiClient(url, client: mockHttp),
    );
    await state.start();

    expect(state.socialProviders, isEmpty);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: AuthScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Apple'), findsNothing);
    expect(find.textContaining('Google'), findsNothing);
  });
}
