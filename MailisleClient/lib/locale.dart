String _activeLocaleCode = 'zh';

String get activeLocaleCode => _activeLocaleCode;

void setActiveLocaleCode(String code) {
  _activeLocaleCode = code == 'en' ? 'en' : 'zh';
}

String trLocale(String zh, String en) => _activeLocaleCode == 'en' ? en : zh;
