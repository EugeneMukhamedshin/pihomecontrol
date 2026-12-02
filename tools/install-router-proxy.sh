#!/usr/bin/env bash
# Проброс из VPN на роутер: 8080 -> 192.168.1.1:80.
#
#   sudo bash tools/install-router-proxy.sh
#   sudo bash tools/install-router-proxy.sh --listen 8080 --target 192.168.1.1:80
#   sudo bash tools/install-router-proxy.sh --uninstall
#
# Ставит два юнита (router-proxy.socket и router-proxy.service) и запускает
# systemd-socket-proxyd: он слушает порт и проксирует TCP на адрес роутера.
# Ни NAT, ни ip_forward не нужны — это обычный TCP-туннель, HTTP проходит
# как есть (Host и заголовки не переписываются).
#
# Слушаем все интерфейсы: адрес Pi в VPN (tun0) выдаётся динамически и меняется
# при переподключении, а порт 8080 снаружи дома закрыт NAT роутера. Если на Pi
# включён ufw, доступ ограничивается подсетью VPN (--vpn-net, по умолчанию
# 10.14.0.0/24).
#
# Повторный запуск безопасен: юниты перезаписываются, правило ufw не дублируется.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BASE_DIR=$(dirname "$SCRIPT_DIR")
UNIT_DIR=/etc/systemd/system
SOCKET_UNIT=$UNIT_DIR/router-proxy.socket
SERVICE_UNIT=$UNIT_DIR/router-proxy.service

LISTEN=8080
TARGET=192.168.1.1:80
VPN_NET=10.14.0.0/24
ACTION=install

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Использование: sudo bash $0 [параметры]

  --listen ПОРТ       порт на Pi (по умолчанию $LISTEN)
  --target ХОСТ:ПОРТ  куда проксировать (по умолчанию $TARGET)
  --vpn-net ПОДСЕТЬ   откуда разрешать в ufw (по умолчанию $VPN_NET)
  --uninstall         удалить юниты и правило ufw
  -h, --help          эта справка

Примеры:
  sudo bash $0
  sudo bash $0 --listen 8080 --target 192.168.1.1:80
  sudo bash $0 --uninstall
EOF
}

while (($# > 0)); do
    case $1 in
        --listen)
            [[ $# -ge 2 ]] || die '--listen требует значение'
            LISTEN=$2
            shift 2
            ;;
        --target)
            [[ $# -ge 2 ]] || die '--target требует значение'
            TARGET=$2
            shift 2
            ;;
        --vpn-net)
            [[ $# -ge 2 ]] || die '--vpn-net требует значение'
            VPN_NET=$2
            shift 2
            ;;
        --uninstall)
            ACTION=uninstall
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "неизвестный аргумент: $1 (см. --help)"
            ;;
    esac
done

[[ $LISTEN =~ ^[0-9]+$ ]] || die "порт должен быть числом: $LISTEN"
LISTEN=$((10#$LISTEN))
((LISTEN >= 1 && LISTEN <= 65535)) || die "порт вне диапазона: $LISTEN"
[[ $TARGET =~ ^[^:]+:[0-9]+$ ]] || die "ожидается ХОСТ:ПОРТ, получено: $TARGET"

TARGET_HOST=${TARGET%:*}
TARGET_PORT=$((10#${TARGET##*:}))
((TARGET_PORT >= 1 && TARGET_PORT <= 65535)) || die "порт цели вне диапазона: $TARGET_PORT"

if ((EUID != 0)); then
    die "нужен root: sudo bash $0 $*"
fi

find_proxyd() {
    local candidate
    candidate=$(command -v systemd-socket-proxyd 2>/dev/null || true)
    if [[ -n $candidate && -x $candidate ]]; then
        printf '%s\n' "$candidate"
        return 0
    fi
    for candidate in /usr/lib/systemd/systemd-socket-proxyd \
                     /lib/systemd/systemd-socket-proxyd; do
        if [[ -x $candidate ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

port_busy() {
    ss -ltnH "sport = :$1" 2>/dev/null | grep -q .
}

stop_units() {
    systemctl stop router-proxy.service 2>/dev/null || true
    systemctl stop router-proxy.socket 2>/dev/null || true
}

uninstall_proxy() {
    stop_units
    rm -f "$SOCKET_UNIT" "$SERVICE_UNIT"
    systemctl daemon-reload
    if command -v ufw >/dev/null 2>&1; then
        ufw --force delete allow from "$VPN_NET" to any port "$LISTEN" proto tcp >/dev/null 2>&1 || true
    fi
    printf 'Удалено: юниты router-proxy.socket/.service и правило ufw.\n'
    printf 'Порт %s на Pi больше не слушается.\n' "$LISTEN"
}

install_proxy() {
    local proxyd vpn_ip code

    proxyd=$(find_proxyd) || die 'не найден systemd-socket-proxyd (он входит в пакет systemd)'

    # Старую версию останавливаем, иначе порт останется занятым.
    stop_units

    if port_busy "$LISTEN"; then
        printf 'Порт %s уже занят:\n' "$LISTEN" >&2
        ss -ltnp "sport = :$LISTEN" >&2 || true
        die "выберите другой порт: --listen <порт>"
    fi

    cat >"$SOCKET_UNIT" <<EOF
[Unit]
Description=Прокси порта $LISTEN на $TARGET (админка роутера)
Documentation=file://$BASE_DIR/docs/ROUTER-PROXY.md

[Socket]
ListenStream=$LISTEN
Accept=no
NoDelay=yes

[Install]
WantedBy=sockets.target
EOF

    cat >"$SERVICE_UNIT" <<EOF
[Unit]
Description=TCP-прокси :$LISTEN -> $TARGET (админка роутера)
Documentation=file://$BASE_DIR/docs/ROUTER-PROXY.md
Requires=router-proxy.socket
After=router-proxy.socket network-online.target
Wants=network-online.target

[Service]
ExecStart=$proxyd $TARGET
Restart=always
RestartSec=2
DynamicUser=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$SOCKET_UNIT" "$SERVICE_UNIT"
    systemctl daemon-reload
    systemctl enable --now router-proxy.socket >/dev/null

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        if ufw status 2>/dev/null | grep -q "$LISTEN/tcp.*$VPN_NET"; then
            printf 'ufw: доступ из %s уже разрешён.\n' "$VPN_NET"
        else
            ufw allow from "$VPN_NET" to any port "$LISTEN" proto tcp \
                comment 'router admin from VPN' >/dev/null
            printf 'ufw: разрешён %s/tcp из %s.\n' "$LISTEN" "$VPN_NET"
        fi
    fi

    # Проверяем цель с самой Pi: роутер должен отвечать по HTTP.
    if ! timeout 3 bash -c "exec 3<>/dev/tcp/$TARGET_HOST/$TARGET_PORT" 2>/dev/null; then
        printf 'Внимание: %s с Pi не отвечает. Прокси настроен, но админка не откроется,\n' "$TARGET" >&2
        printf 'пока роутер недоступен по этому адресу.\n' >&2
    fi

    # Первое подключение запускает сервис по сокету; если роутер ответил,
    # значит цепочка «слушаем -> проксируем -> роутер» рабочая.
    code=skip
    if command -v curl >/dev/null 2>&1; then
        code=$(curl --noproxy '*' -s -o /dev/null -m 6 -w '%{http_code}' \
            "http://127.0.0.1:$LISTEN/" 2>/dev/null || true)
    fi

    vpn_ip=$(ip -4 -o addr show tun0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1 || true)

    printf '\nГотово.\n'
    printf 'Слушаем:          %s/tcp на всех интерфейсах\n' "$LISTEN"
    printf 'Проксируем:       %s\n' "$TARGET"
    printf 'Проверка на Pi:   curl -I http://127.0.0.1:%s/\n' "$LISTEN"
    if [[ -n $vpn_ip ]]; then
        printf 'Из VPN:           http://%s:%s/\n' "$vpn_ip" "$LISTEN"
    else
        printf 'Из VPN:           http://<адрес-Pi-в-VPN>:%s/\n' "$LISTEN"
    fi
    printf 'Статус:           systemctl status router-proxy.socket router-proxy.service\n'
    printf 'Логи:             journalctl -u router-proxy.service -f\n'
    printf 'Откат:            sudo bash %s --uninstall\n' "$0"

    case $code in
        000)
            printf '\nСамопроверка не прошла: через 127.0.0.1:%s ответа нет.\n' "$LISTEN" >&2
            printf 'Посмотрите журнал: journalctl -u router-proxy.service -n 30 --no-pager\n' >&2
            ;;
        skip)
            printf '\ncurl не найден — проверьте вручную: curl -I http://127.0.0.1:%s/\n' "$LISTEN"
            ;;
        *)
            printf 'Самопроверка:     HTTP %s от роутера через 127.0.0.1:%s\n' "$code" "$LISTEN"
            ;;
    esac
}

case $ACTION in
    uninstall) uninstall_proxy ;;
    *) install_proxy ;;
esac
