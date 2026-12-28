part of 'app_state.dart';

/// How the signed-in account proves its identity before a sensitive change.
typedef AccountSecurity = ({
  bool supported,
  bool hasPassword,
  bool hasRecoveryCode,
  List<String> identityProviders,
});

extension AppStateSecurity on AppState {
  Future<AccountSecurity> accountSecurity() async {
    final data = await api.request('GET', '/auth/me') as Json;
    return (
      // Servers released before this feature only confirm with a password.
      supported: data.containsKey('hasPassword'),
      hasPassword: data['hasPassword'] as bool? ?? true,
      hasRecoveryCode: data['hasRecoveryCode'] == true,
      identityProviders: ((data['identityProviders'] as List?) ?? const [])
          .cast<String>(),
    );
  }

  /// Asks the linked provider to confirm this session's owner. Poll the
  /// returned flow with [AppState.pollSocialAuth]; no new session is issued.
  Future<({String flowId, String authorizeUrl})> startReauthentication(
    String provider,
  ) async {
    final data =
        await api.request(
              'POST',
              '/auth/reauth/social',
              body: {'provider': provider},
            )
            as Json;
    return (
      flowId: data['flowId'] as String,
      authorizeUrl: data['authorizeUrl'] as String,
    );
  }

  Future<void> changePassword(String currentPassword, String newPassword) =>
      api.request(
        'POST',
        '/auth/password',
        body: {'currentPassword': currentPassword, 'newPassword': newPassword},
      );

  Future<String> createRecoveryCode(String password) async {
    final data =
        await api.request(
              'POST',
              '/auth/recovery-code',
              body: {'password': password},
            )
            as Json;
    return data['recoveryCode'] as String;
  }

  Future<void> recoverAccount(
    String name,
    String recoveryCode,
    String newPassword,
  ) async {
    final data =
        await api.request(
              'POST',
              '/auth/recover',
              body: {
                'username': name.trim(),
                'recoveryCode': recoveryCode.trim(),
                'newPassword': newPassword,
              },
            )
            as Json;
    await _applyAuthResult(data);
  }
}
