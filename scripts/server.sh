#!/usr/bin/env bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -z "${JAVA_HOME:-}" && -x /usr/libexec/java_home ]]; then
  JAVA_HOME="$(/usr/libexec/java_home -v 17)"
  export JAVA_HOME
fi
cd "$task_root/MailisleServer"
if [[ $# -eq 0 ]]; then
  exec ./gradlew bootRun
fi
exec ./gradlew bootRun --args="$*"
