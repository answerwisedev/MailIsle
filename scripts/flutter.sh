#!/usr/bin/env bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
if command -v flutter >/dev/null 2>&1; then
  flutter_command="$(command -v flutter)"
elif [[ -f "$task_root/.local/flutter-sdk-path" ]]; then
  sdk_path="$(cat "$task_root/.local/flutter-sdk-path")"
  flutter_command="$sdk_path/bin/flutter"
else
  echo 'Flutter 未安装。请安装 .fvmrc 指定版本，或将 SDK 根目录写入 .local/flutter-sdk-path。' >&2
  exit 1
fi
cd "$task_root/MailisleClient"
exec "$flutter_command" "$@"
