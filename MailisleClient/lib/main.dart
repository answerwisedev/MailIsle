import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app_state.dart';
import 'storage/client_storage.dart';
import 'ui/auth_screen.dart';
import 'ui/chat_shell.dart';
import 'ui/mail_shell.dart';
import 'ui/theme.dart';

String detectSystemLocaleCode() {
  final lang = WidgetsBinding
      .instance
      .platformDispatcher
      .locale
      .languageCode
      .toLowerCase();
  return lang.startsWith('zh') ? 'zh' : 'en';
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final systemLocale = detectSystemLocaleCode();
  setActiveLocaleCode(systemLocale);
  final startup = PersistentStorage.open().then(
    (storage) => AppState(storage, initialLocaleCode: systemLocale)..start(),
  )..ignore(); // The first frame may run after a storage error.
  runApp(MailIsleStartup(startup: startup));
}

final _appTheme = mailTheme();
final _darkAppTheme = darkMailTheme();
const _startingScreen = Scaffold(
  body: Center(child: CircularProgressIndicator()),
);

class MailIsleStartup extends StatelessWidget {
  const MailIsleStartup({super.key, required this.startup});

  final Future<AppState> startup;

  @override
  Widget build(BuildContext context) => FutureBuilder<AppState>(
    future: startup,
    builder: (context, snapshot) {
      if (snapshot.data case final state?) return MailIsleApp(state: state);
      return MaterialApp(
        title: trLocale('信屿 · MailIsle', 'MailIsle'),
        debugShowCheckedModeBanner: false,
        theme: _appTheme,
        home: snapshot.hasError
            ? Scaffold(
                body: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: SelectableText(
                      trLocale(
                        '无法初始化本地存储。请检查系统权限；Web 开发请先运行 dart run sqflite_common_ffi_web:setup。',
                        'Unable to initialize local storage. Please check system permissions.',
                      ),
                    ),
                  ),
                ),
              )
            : _startingScreen,
      );
    },
  );
}

class MailIsleApp extends StatelessWidget {
  const MailIsleApp({super.key, required this.state, this.autoSync = true});
  final AppState state;
  final bool autoSync;
  @override
  Widget build(BuildContext context) => ChangeNotifierProvider.value(
    value: state,
    child:
        Selector<
          AppState,
          ({
            bool starting,
            bool authenticated,
            ThemeMode themeMode,
            String homeMode,
            String localeCode,
          })
        >(
          selector: (_, state) => (
            starting: state.starting,
            authenticated: state.authenticated,
            themeMode: state.themeMode,
            homeMode: state.homeMode,
            localeCode: state.localeCode,
          ),
          builder: (context, session, _) => MaterialApp(
            key: ValueKey(session.authenticated),
            title: session.localeCode == 'en' ? 'MailIsle' : '信屿 · MailIsle',
            debugShowCheckedModeBanner: false,
            theme: _appTheme,
            darkTheme: _darkAppTheme,
            themeMode: session.themeMode,
            home: session.starting
                ? _startingScreen
                : session.authenticated
                ? (session.homeMode == 'chat'
                      ? ChatShell(autoSync: autoSync)
                      : MailShell(autoSync: autoSync))
                : const AuthScreen(),
          ),
        ),
  );
}
