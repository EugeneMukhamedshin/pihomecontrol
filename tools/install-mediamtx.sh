#!/usr/bin/env bash
# Установка mediamtx на регистратор: ретранслятор RTSP → RTSP/HLS.
#
#   sudo tools/install-mediamtx.sh            # поставить и запустить
#   sudo tools/install-mediamtx.sh --uninstall
#
# Что делает: скачивает последний релиз бинарника в /opt/mediamtx, ставит
# /etc/mediamtx/mediamtx.yml (из deploy/mediamtx/mediamtx.yml.example, если
# файла ещё нет — существующий не перезаписывает), юнит mediamtx.service
# под пользователем camrec и запускает его.
#
# После установки: заполнить в /etc/mediamtx/mediamtx.yml адреса и пароли
# камер, затем `sudo systemctl restart mediamtx`.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BASE_DIR=$(dirname "$SCRIPT_DIR")
TEMPLATE=$BASE_DIR/deploy/mediamtx/mediamtx.yml.example
APP_USER=${APP_USER:-camrec}
BIN=/opt/mediamtx/mediamtx
CONF=/etc/mediamtx/mediamtx.yml
UNIT=/etc/systemd/system/mediamtx.service

die() { printf '%s\n' "$*" >&2; exit 1; }

(( EUID == 0 )) || die "Нужен root: sudo $0"
id "$APP_USER" >/dev/null 2>&1 || die "Нет пользователя «$APP_USER»"

if [[ ${1:-} == --uninstall ]]; then
    systemctl disable --now mediamtx >/dev/null 2>&1 || true
    rm -f "$UNIT"
    systemctl daemon-reload
    printf 'Сервис снят. Бинарник и конфиг оставлены: %s, %s\n' "$BIN" "$CONF"
    exit 0
fi

# --- бинарник -------------------------------------------------------------
if [[ ! -x $BIN ]]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    url=$(curl -fsSL https://api.github.com/repos/bluenviron/mediamtx/releases/latest \
        | grep -o 'https://[^"]*linux_amd64\.tar\.gz' | head -n 1)
    [[ -n $url ]] || die 'Не удалось найти релиз mediamtx для linux_amd64'
    printf 'Скачиваю %s\n' "$url"
    curl -fsSL -o "$tmp/mtx.tgz" "$url"
    tar -xzf "$tmp/mtx.tgz" -C "$tmp"
    install -d -m 755 /opt/mediamtx
    install -m 755 "$tmp/mediamtx" "$BIN"
fi
printf 'Версия: %s\n' "$("$BIN" --version 2>&1 | head -n 1)"

# --- конфиг ---------------------------------------------------------------
install -d -m 750 /etc/mediamtx
if [[ -f $CONF ]]; then
    printf 'Конфиг уже есть, не трогаю: %s\n' "$CONF"
else
    install -m 640 -o root -g "$APP_USER" "$TEMPLATE" "$CONF"
    printf 'Создан %s — заполните адреса и пароли камер.\n' "$CONF"
fi

# --- сегменты HLS в память ------------------------------------------------
install -d -m 750 -o "$APP_USER" -g "$APP_USER" /dev/shm/mediamtx-hls

# --- юнит -----------------------------------------------------------------
cat >"$UNIT" <<EOF
[Unit]
Description=mediamtx: ретранслятор RTSP/HLS для камер
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$APP_USER
Group=$APP_USER
ExecStart=$BIN $CONF
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/dev/shm
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$UNIT"

systemctl daemon-reload
systemctl enable --now mediamtx >/dev/null 2>&1
sleep 2

if systemctl is-active --quiet mediamtx; then
    printf '\nmediamtx запущен.\n'
    printf 'Проверка: curl -s http://127.0.0.1:8888/cam3_main/index.m3u8 | head -3\n'
    printf 'Браузер:  http://<ip>:8888/cam3_main/\n'
    printf 'VLC:      rtsp://<ip>:8554/cam3_main\n'
else
    die "mediamtx не запустился: journalctl -u mediamtx -n 20"
fi
