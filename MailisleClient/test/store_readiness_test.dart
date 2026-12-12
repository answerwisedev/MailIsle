import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/ui/auth_screen.dart';
import 'package:mailisle/ui/settings_dialog.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  test('defaultServerUrl points to official cloud gateway on native', () {
    expect(defaultServerUrl(), 'https://api.mailisle.com');
  });

  testWidgets(
    'English AuthScreen supports public registration and Settings supports permanent account deletion',
    (tester) async {
      var registeredUsername = '';
      var deletedPassword = '';
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/system/status')) {
          return jsonResponse({'initialized': true, 'allowRegistration': true});
        }
        if (path.endsWith('/auth/register')) {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          registeredUsername = body['username'] as String;
          return jsonResponse({
            'token': 'reg-token',
            'expiresAt': 4102444800000,
            'owner': {'id': 'owner-new', 'username': registeredUsername},
          });
        }
        if (path.endsWith('/auth/account/delete')) {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          deletedPassword = body['password'] as String;
          return jsonResponse(true);
        }
        if (path.endsWith('/system/capabilities')) {
          return jsonResponse({
            'jmap': true,
            'interactiveOAuth': false,
          });
        }
        if (path.endsWith('/accounts') ||
            path.endsWith('/conversations') ||
            path.endsWith('/messages')) {
          return jsonResponse([]);
        }
        if (path.endsWith('/labels')) {
          return jsonResponse([]);
        }
        if (path.endsWith('/labels/assignments')) {
          return jsonResponse({});
        }
        if (path.endsWith('/rules') || path.endsWith('/templates')) {
          return jsonResponse([]);
        }
        return jsonResponse(null, 404);
      });

      final storage = MemoryStorage();
      final state = AppState(
        storage,
        apiFactory: (url) => ApiClient(url, client: client),
        initialLocaleCode: 'en',
      );
      await state.start();
      expect(state.allowRegistration, isTrue);
      expect(state.localeCode, 'en');

      // Verify English AuthScreen with Create Account & legal links
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: AuthScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Welcome to MailIsle'), findsOneWidget);
      expect(find.text('Create Account'), findsOneWidget);
      expect(find.text('Privacy'), findsOneWidget);
      expect(find.text('Terms'), findsOneWidget);
      expect(find.text('Support'), findsOneWidget);

      // Register via AppState and verify session + scope
      await state.register('global_reviewer', 'OverseasPass123!');
      expect(registeredUsername, 'global_reviewer');
      expect(state.authenticated, isTrue);
      expect(state.username, 'global_reviewer');
      expect(state.title, 'Unified Inbox');

      // Verify English SettingsDialog shows Delete Account and executes deletion
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: Scaffold(body: SettingsDialog())),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Connected Mailboxes'), findsOneWidget);
      expect(find.text('Delete Account'), findsOneWidget);
      expect(find.text('Sign Out'), findsOneWidget);

      await state.deleteAccount('OverseasPass123!');
      expect(deletedPassword, 'OverseasPass123!');
      expect(state.authenticated, isFalse);
      expect(await storage.token(defaultServerUrl()), isNull);
    },
  );
}
