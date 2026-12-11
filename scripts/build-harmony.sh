#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
project="$root/MailisleClient/ohos"
workspace="$project/.dart_tool"
flutter_project="$workspace/flutter-project"
sdk=${HARMONY_FLUTTER_SDK:-"$workspace/flutter-sdk"}
deveco=${DEVECO_HOME:-/Applications/DevEco-Studio.app/Contents}
engine_ref=40c1ec169f6eee3f1181dcf6ae63d7a4a2ad06a2
pdfium_ref=99b3c7e37639a21c61b131950c94472fd4410945
sqlite_archive=sqlite-amalgamation-3540100
downloads="$workspace/downloads"

export DEVECO_SDK_HOME=${DEVECO_SDK_HOME:-"$deveco/sdk"}
export OHOS_SDK_HOME=${OHOS_SDK_HOME:-"$DEVECO_SDK_HOME/default/openharmony"}
export JAVA_HOME=${JAVA_HOME:-"$deveco/jbr/Contents/Home"}
export PATH="$deveco/tools/node/bin:$deveco/tools/ohpm/bin:$deveco/tools/hvigor/bin:$OHOS_SDK_HOME/toolchains:$PATH"

mkdir -p "$flutter_project" "$downloads"
if [[ ! -x "$sdk/bin/flutter" && -z ${HARMONY_FLUTTER_SDK:-} ]]; then
  git init "$sdk"
  git -C "$sdk" fetch --depth 1 https://gitcode.com/CPF-Flutter/flutter_flutter.git "$engine_ref"
  git -C "$sdk" checkout --detach FETCH_HEAD
  git -C "$sdk" tag 3.47.9+ohos-mailisle "$engine_ref"
fi
flutter="$sdk/bin/flutter"
mkdir -p "$project/node_modules"
ln -sfn "$sdk/packages/flutter_tools/hvigor" "$project/node_modules/flutter-hvigor-plugin"

for directory in lib assets; do
  if [[ ! -e "$flutter_project/$directory" ]]; then
    ln -s "$root/MailisleClient/$directory" "$flutter_project/$directory"
  fi
done
cp "$root/MailisleClient/pubspec.lock" "$flutter_project/"
# Flutter expects an `ohos` entry next to pubspec.yaml. It resolves to the
# canonical DevEco project so Hvigor builds and signs that project directly.
if [[ ! -e "$flutter_project/ohos" ]]; then
  ln -s ../.. "$flutter_project/ohos"
fi
if [[ ! -f "$project/build-profile.json5" ]]; then
  cp "$project/build-profile.template.json5" "$project/build-profile.json5"
fi

# This SDK reports the OHOS target as Linux to hosted Dart build hooks.
# Bundle OHOS builds of the two shared libraries in the HAP.
libs="$project/entry/libs/arm64-v8a"
mkdir -p "$libs"
if [[ ! -f "$downloads/$sqlite_archive.zip" ]]; then
  curl -fLSs --retry 2 "https://sqlite.org/2026/$sqlite_archive.zip" -o "$downloads/$sqlite_archive.zip"
fi
python3 - "$downloads" "$sqlite_archive" <<'PY'
import hashlib
from pathlib import Path
import sys
import zipfile

downloads = Path(sys.argv[1])
archive = sys.argv[2]
source = downloads / f'{archive}.zip'
expected = '92281c86e2957f9b9305890f9ac04204caa7b677cc868dc326d942689df28e30'
if hashlib.sha3_256(source.read_bytes()).hexdigest() != expected:
    raise SystemExit('SQLite source checksum mismatch')
with zipfile.ZipFile(source) as bundle:
    (downloads / 'sqlite3.c').write_bytes(bundle.read(f'{archive}/sqlite3.c'))
PY
"$OHOS_SDK_HOME/native/llvm/bin/aarch64-unknown-linux-ohos-clang" \
  -O2 -fPIC -shared -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_OMIT_LOAD_EXTENSION \
  -Wl,-soname,libmailisle_sqlite3.so "$downloads/sqlite3.c" -o "$libs/libmailisle_sqlite3.so"

if [[ ! -f "$downloads/libpdfium.so" ]]; then
  pdfium_repo="$downloads/pdfrx"
  git init "$pdfium_repo"
  git -C "$pdfium_repo" fetch --depth 1 https://gitcode.com/oh-flutter/pdfrx.git "$pdfium_ref"
  git -C "$pdfium_repo" show "$pdfium_ref:packages/pdfium_flutter/ohos/libs/arm64-v8a/libpdfium.so" > "$downloads/libpdfium.so"
fi
printf '%s  %s\n' 2e37967741a1353d19935cbda1b0c6ba802042713b2b422940ff90f725708edd \
  "$downloads/libpdfium.so" | shasum -a 256 -c -
cp "$downloads/libpdfium.so" "$libs/"

pdfium_dart="$downloads/pdfium_dart-0.4.1"
if [[ ! -d "$pdfium_dart" ]]; then
  curl -fLSs --retry 2 https://pub.dev/api/archives/pdfium_dart-0.4.1.tar.gz -o "$downloads/pdfium_dart.tar.gz"
  printf '%s  %s\n' 3e250021b2f462058aae216837902fdc8b2cb7f0657e4ec2bc9ac541f960ff84 \
    "$downloads/pdfium_dart.tar.gz" | shasum -a 256 -c -
  mkdir "$pdfium_dart"
  tar -xzf "$downloads/pdfium_dart.tar.gz" -C "$pdfium_dart"
fi
"$OHOS_SDK_HOME/native/llvm/bin/aarch64-unknown-linux-ohos-clang" \
  -O2 -fPIC -shared -pthread "$pdfium_dart/src/pdfrx_pdfium_gate.c" \
  -o "$pdfium_dart/libpdfrx_pdfium_gate.so"
cat > "$pdfium_dart/hook/build.dart" <<'DART'
import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    output.assets.code.add(CodeAsset(
      package: input.packageName,
      name: 'src/pdfrx_pdfium_gate.dart',
      linkMode: DynamicLoadingBundled(),
      file: input.packageRoot.resolve('libpdfrx_pdfium_gate.so'),
    ));
  });
}
DART

python3 - "$root/MailisleClient/pubspec.yaml" "$flutter_project/pubspec.yaml" <<'PY'
from pathlib import Path
import sys

source, target = map(Path, sys.argv[1:])
plugins = '''dependencies:
  shared_preferences_ohos: 2.2.0
  path_provider_ohos: 2.2.1
  url_launcher_ohos: 6.3.0
  file_selector_ohos: 0.5.0+2
  open_file_ohos: 1.0.0
  share_plus_harmonyos: 13.3.1
'''
hooks = '''
hooks:
  user_defines:
    sqlite3:
      source: system
      name: mailisle_sqlite3

dependency_overrides:
  pdfium_dart:
    path: ../downloads/pdfium_dart-0.4.1
  material_ui:
    git:
      url: https://gitcode.com/CPF-Flutter/flutter_packages.git
      ref: d974d417c718d761ae6b9c341f01bd21350962ac
      path: packages/material_ui
  cupertino_ui:
    git:
      url: https://gitcode.com/CPF-Flutter/flutter_packages.git
      ref: d974d417c718d761ae6b9c341f01bd21350962ac
      path: packages/cupertino_ui
'''
target.write_text(source.read_text().replace('dependencies:\n', plugins, 1) + hooks)
PY

cd "$flutter_project"
"$flutter" pub get
"$flutter" build hap --debug --target-platform ohos-arm64 --no-pub "$@"
