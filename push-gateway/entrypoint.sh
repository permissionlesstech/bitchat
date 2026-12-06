#!/bin/sh
set -eu

DATA_PATH="${PUSH_DATA_PATH:-/data/registrations.json}"
DATA_DIR="$(dirname "$DATA_PATH")"

if [ "$(id -u)" = "0" ]; then
    mkdir -p "$DATA_DIR"
    chown bitchat:bitchat "$DATA_DIR"
    chmod 0700 "$DATA_DIR"
    find "$DATA_DIR" -mindepth 1 -maxdepth 1 ! -name lost+found -exec chown -R bitchat:bitchat {} +
    if [ -f "$DATA_PATH" ]; then
        chmod 0600 "$DATA_PATH"
    fi
    exec setpriv --reuid="$(id -u bitchat)" --regid="$(id -g bitchat)" --init-groups -- "$@"
fi

exec "$@"
