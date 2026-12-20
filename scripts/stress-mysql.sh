#!/usr/bin/env bash
# Create a disposable MySQL instance. Never connect to a developer's default server.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/.." && pwd)"
base="${MYSQL_HOME:-$root/.local/mysql-stress-bin}"
if [[ ! -x "$base/bin/mysqld" ]]; then
  echo 'Set MYSQL_HOME to a local MySQL 8.4 distribution.' >&2
  exit 1
fi
mkdir -p "$root/.local"
work="$(mktemp -d "$root/.local/mail-db.XXXXXXXX")"
pid=''
cleanup() {
  if [[ -n "$pid" ]]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" || true
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
export MAILISLE_STRESS_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
export MAILISLE_STRESS_PASSWORD="$(openssl rand -hex 24)"
cat >"$work/bootstrap.sql" <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED BY '$(openssl rand -hex 32)';
CREATE DATABASE mailisle_legacy CHARACTER SET utf8mb4;
CREATE DATABASE mailisle_devices CHARACTER SET utf8mb4;
CREATE USER 'workload'@'127.0.0.1' IDENTIFIED BY '$MAILISLE_STRESS_PASSWORD';
GRANT ALL ON mailisle_legacy.* TO 'workload'@'127.0.0.1';
GRANT ALL ON mailisle_devices.* TO 'workload'@'127.0.0.1';
SQL
server=("$base/bin/mysqld" --no-defaults --basedir="$base" --datadir="$work/data" --log-error="$work/server.log")
"${server[@]}" --initialize-insecure
"${server[@]}" --bind-address=127.0.0.1 --port="$MAILISLE_STRESS_PORT" --socket="$work/db.sock" \
  --mysqlx=OFF --skip-name-resolve --init-file="$work/bootstrap.sql" --pid-file="$work/mysql.pid" \
  --innodb-buffer-pool-size=1G --skip-log-bin &
pid=$!
for i in {1..120}; do
  if MYSQL_PWD="$MAILISLE_STRESS_PASSWORD" "$base/bin/mysql" --no-defaults --protocol=tcp \
     -h 127.0.0.1 -P "$MAILISLE_STRESS_PORT" -u workload -N -e 'SELECT VERSION()' mailisle_legacy 2>/dev/null; then
    rm -f "$work/bootstrap.sql"
    cd "$root/MailisleServer"
    ./gradlew test -PmailStress -PmailRows="${MAIL_ROWS:-100000}" --tests "${MAIL_TESTS:-*StressTest}"
    exit 0
  fi
  kill -0 "$pid" || break
  sleep 0.5
done
echo 'Isolated MySQL failed to start.' >&2
exit 1
