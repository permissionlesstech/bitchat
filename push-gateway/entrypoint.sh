#!/bin/sh
set -eu

DATA_PATH="${PUSH_DATA_PATH:-/data/registrations.json}"
DATA_DIR="$(dirname "$DATA_PATH")"

if [ "$(id -u)" = "0" ]; then
    mkdir -p "$DATA_DIR"
    chown bitchat:bitchat "$DATA_DIR"
    chmod 0700 "$DATA_DIR"
    find "$DATA_DIR" -mindepth 1 -maxdepth 1 ! -name lost+found -exec chown -R bitchat:bitchat {} +
    case "$DATA_PATH" in
        *.sqlite|*.sqlite3|*.db)
            DB_PATH="$DATA_PATH"
            ;;
        *.json)
            DB_PATH="${DATA_PATH%.json}.sqlite"
            ;;
        *)
            DB_PATH="${DATA_PATH}.sqlite"
            ;;
    esac
    for f in "$DATA_PATH" "$DB_PATH" "${DB_PATH}-wal" "${DB_PATH}-shm"; do
        if [ -f "$f" ]; then
            chmod 0600 "$f"
        fi
    done
    exec setpriv --reuid="$(id -u bitchat)" --regid="$(id -g bitchat)" --init-groups -- "$@"
fi

exec "$@"
