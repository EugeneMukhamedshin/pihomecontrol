#!/usr/bin/env bash
# Установка записи для N камер (сервер-регистратор).
#
#   sudo tools/cam-install-multi.sh
#
# Один файл настроек на камеру: /etc/pihomecontrol/cameras/<id>.env
# (шаблон: config/cameras/cam1.env.example). Скрипт проверяет настройки,
# создаёт каталоги, ставит шаблонные юниты cam-recorder@<id> и cam-upload@<id>
# и включает их.
#
# Повторный запуск безопасен: юниты перезаписываются, сервисы перезапускаются.
# Одиночный режим (config/camera.env) не затрагивается — это отдельный сценарий
# для Raspberry Pi, см. tools/cam-install.sh.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BASE_DIR=$(dirname "$SCRIPT_DIR")
UNIT_DIR=$BASE_DIR/deploy/systemd
CAM_DIR=${CAM_DIR:-/etc/pihomecontrol/cameras}
APP_USER=${CAM_APP_USER:-camrec}
LOG_DIR=${CAM_LOG_DIR:-/var/log/pihomecontrol}

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

(( EUID == 0 )) || die "Нужен root: sudo $0"
command -v ffmpeg >/dev/null 2>&1 || die 'Нет ffmpeg: sudo apt install ffmpeg'
command -v rclone >/dev/null 2>&1 || die 'Нет rclone: sudo apt install rclone'
id "$APP_USER" >/dev/null 2>&1 || die "Нет пользователя «$APP_USER»: sudo adduser --system --group --home /srv/cameras --shell /usr/sbin/nologin $APP_USER"

shopt -s nullglob
confs=("$CAM_DIR"/*.env)
shopt -u nullglob
(( ${#confs[@]} > 0 )) || die "В $CAM_DIR нет ни одного *.env.
Скопируйте шаблон и заполните адрес камеры:
  sudo cp $BASE_DIR/config/cameras/cam1.env.example $CAM_DIR/cam1.env
  sudo chmod 600 $CAM_DIR/cam1.env
  sudoedit $CAM_DIR/cam1.env"

mkdir -p "$LOG_DIR"
chown "$APP_USER:$APP_USER" "$LOG_DIR"
chmod 750 "$LOG_DIR"

ids=()
printf 'Проверка камер:\n'
for conf in "${confs[@]}"; do
    id=$(basename "$conf" .env)
    [[ $id =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "Плохое имя камеры «$id»: допустимы a-z, 0-9, - и _"

    if grep -q $'\r' "$conf" 2>/dev/null; then
        die "$conf сохранён с CRLF. Исправьте: sudo sed -i 's/\r\$//' $conf"
    fi

    chmod 640 "$conf" 2>/dev/null || true
    chown "root:$APP_USER" "$conf" 2>/dev/null || chown "root:$(id -gn "$APP_USER")" "$conf"

    (
        set -a
        # shellcheck source=/dev/null
        . "$conf"
        set +a

        [[ -n ${CAM_RTSP_URL:-} ]] || die "$conf: не задан CAM_RTSP_URL"
        [[ -n ${CAM_OUT_DIR:-} ]] || die "$conf: не задан CAM_OUT_DIR"
        [[ -n ${CAM_REMOTE:-} ]] || die "$conf: не задан CAM_REMOTE"

        # Пароль отдельным файлом: юнит работает под $APP_USER, значит читать
        # файл должен он, а не root. 440 root:$APP_USER — читают только они двое.
        if [[ -n ${CAM_RTSP_PASSWORD_FILE:-} ]]; then
            [[ -f $CAM_RTSP_PASSWORD_FILE ]] \
                || die "$conf: нет файла пароля $CAM_RTSP_PASSWORD_FILE"
            chown "root:$APP_USER" "$CAM_RTSP_PASSWORD_FILE" 2>/dev/null \
                || chown "root:$(id -gn "$APP_USER")" "$CAM_RTSP_PASSWORD_FILE"
            chmod 440 "$CAM_RTSP_PASSWORD_FILE"
            sudo -u "$APP_USER" test -r "$CAM_RTSP_PASSWORD_FILE" \
                || die "$conf: файл пароля не читается пользователем $APP_USER"
            [[ -s $CAM_RTSP_PASSWORD_FILE ]] \
                || die "$conf: файл пароля пуст: $CAM_RTSP_PASSWORD_FILE"
        fi

        remote=${CAM_REMOTE%%:*}
        if ! sudo -u "$APP_USER" -H rclone listremotes 2>/dev/null | grep -qxF "${remote}:"; then
            printf 'У пользователя %s нет remote «%s:».\n' "$APP_USER" "$remote" >&2
            printf 'Настройте его под этим пользователем: sudo -u %s -H rclone config\n' "$APP_USER" >&2
            printf 'Сейчас настроены: %s\n' "$(sudo -u "$APP_USER" -H rclone listremotes 2>/dev/null | tr '\n' ' ')" >&2
            exit 1
        fi

        mkdir -p "$CAM_OUT_DIR"
        chown "$APP_USER:$APP_USER" "$CAM_OUT_DIR"
        chmod 750 "$CAM_OUT_DIR"

        printf '  %-10s %-16s %s -> %s\n' "$id" "${CAM_NAME:-без имени}" "$CAM_OUT_DIR" "$CAM_REMOTE"
    ) || exit 1

    ids+=("$id")
done

for unit in cam-recorder cam-upload; do
    src=$UNIT_DIR/$unit@.service
    [[ -f $src ]] || die "Нет шаблона юнита: $src"
    sed -e "s|__APP_DIR__|$BASE_DIR|g" \
        -e "s|__APP_USER__|$APP_USER|g" \
        -e "s|__CAM_DIR__|$CAM_DIR|g" "$src" \
        >"/etc/systemd/system/$unit@.service"
    chmod 644 "/etc/systemd/system/$unit@.service"
    if grep -q '__[A-Z_]*__' "/etc/systemd/system/$unit@.service"; then
        die "В $unit@.service остались неподставленные плейсхолдеры: проверьте шаблон"
    fi
done

units=()
for id in "${ids[@]}"; do
    units+=("cam-recorder@$id.service" "cam-upload@$id.service")
done

systemctl daemon-reload
systemctl enable "${units[@]}" >/dev/null 2>&1 || true
systemctl restart "${units[@]}"

printf '\nГотово: камер %s, юнитов %s.\n' "${#ids[@]}" "${#units[@]}"
printf 'Логи: %s, журнал: journalctl -u "cam-recorder@*" -f\n' "$LOG_DIR"
printf '\nСостояние:\n'
for unit in "${units[@]}"; do
    printf '  %-30s %s\n' "$unit" "$(systemctl is-active "$unit" 2>/dev/null || true)"
done
printf '\nСводка: sudo %s/cam-status-all.sh\n' "$SCRIPT_DIR"
