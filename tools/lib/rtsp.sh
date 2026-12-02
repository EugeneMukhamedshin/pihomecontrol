#!/usr/bin/env bash
# RTSP-адрес камеры: пароль отдельно от URL.
#
# Подключается из cam-recorder.sh и cam-status.sh после чтения env-файла камеры:
#   # shellcheck source=tools/lib/rtsp.sh
#   . "$SCRIPT_DIR/lib/rtsp.sh"
#
# Что читает (переменные задаются в env-файле камеры):
#   CAM_RTSP_URL            rtsp://user@host:554/stream1 — без пароля (рекомендуется)
#                           либо полный URL со встроенным паролем (старый формат),
#                           либо «XM-подобный» ...&password=...&... — оба работают
#   CAM_RTSP_PASSWORD_FILE  файл, в первой строке которого лежит пароль
#   CAM_RTSP_PASSWORD       пароль прямо значением (хуже: виден в `systemctl show`,
#                           в /proc/PID/environ и в истории команд)
#
# Что отдаёт:
#   rtsp_url        полный адрес для ffmpeg; пароль подставлен и percent-закодирован
#   rtsp_url_mask   адрес для логов и вывода: пароль заменён на ***
#
# Приоритет: CAM_RTSP_PASSWORD_FILE → CAM_RTSP_PASSWORD → пароль внутри
# CAM_RTSP_URL. Если задан файл (или переменная) и пароль уже есть в URL —
# это ошибка конфигурации: непонятно, какой из двух верный.

# Кодирует всё, что не unreserved по RFC 3986. Пароль с @ : / # % не сломает URL.
_rtsp_encode() {
    local s=$1 out= c i
    for (( i = 0; i < ${#s}; i++ )); do
        c=${s:i:1}
        case $c in
            [A-Za-z0-9._~-]) out+=$c ;;
            *) out+=$(printf '%%%02X' "'$c") ;;
        esac
    done
    printf '%s' "$out"
}

# Печатает пароль или пустую строку, если пароль задан только внутри URL.
_rtsp_password() {
    local pw= line
    if [[ -n ${CAM_RTSP_PASSWORD_FILE:-} ]]; then
        if [[ ! -f ${CAM_RTSP_PASSWORD_FILE} ]]; then
            printf 'Файл пароля не найден: %s\n' "$CAM_RTSP_PASSWORD_FILE" >&2
            return 1
        fi
        if [[ ! -r ${CAM_RTSP_PASSWORD_FILE} ]]; then
            printf 'Файл пароля не читается пользователем «%s»: %s\n' \
                "$(id -un)" "$CAM_RTSP_PASSWORD_FILE" >&2
            printf 'Выставьте права: sudo chown root:camrec %s && sudo chmod 440 %s\n' \
                "$CAM_RTSP_PASSWORD_FILE" "$CAM_RTSP_PASSWORD_FILE" >&2
            return 1
        fi
        IFS= read -r line <"$CAM_RTSP_PASSWORD_FILE" || true
        pw=${line%$'\r'}
        # Пробелы по краям — след копипасты, паролем они почти никогда не являются.
        pw=${pw#"${pw%%[![:space:]]*}"}
        pw=${pw%"${pw##*[![:space:]]}"}
        if [[ -z $pw ]]; then
            printf 'Файл пароля пуст: %s\n' "$CAM_RTSP_PASSWORD_FILE" >&2
            return 1
        fi
    elif [[ -n ${CAM_RTSP_PASSWORD:-} ]]; then
        pw=$CAM_RTSP_PASSWORD
    fi
    printf '%s' "$pw"
}

rtsp_url() {
    local url=${CAM_RTSP_URL:-} pw
    if [[ -z $url ]]; then
        printf 'Не задан CAM_RTSP_URL\n' >&2
        return 1
    fi

    pw=$(_rtsp_password) || return 1
    if [[ -z $pw ]]; then
        printf '%s' "$url"
        return 0
    fi

    if [[ $url =~ ^(rtsp://[^:@/]+):[^@]*@(.+)$ ]]; then
        if [[ -n ${CAM_RTSP_PASSWORD_FILE:-} ]]; then
            printf 'Пароль задан дважды: в CAM_RTSP_URL и в файле %s\n' "$CAM_RTSP_PASSWORD_FILE" >&2
        else
            printf 'Пароль задан дважды: в CAM_RTSP_URL и в CAM_RTSP_PASSWORD\n' >&2
        fi
        printf 'Оставьте что-то одно — проще убрать пароль из URL: rtsp://user@host:554/path\n' >&2
        return 1
    fi

    if [[ $url =~ ^(rtsp://[^:@/]+)@(.+)$ ]]; then
        printf '%s:%s@%s' "${BASH_REMATCH[1]}" "$(_rtsp_encode "$pw")" "${BASH_REMATCH[2]}"
        return 0
    fi

    # URL без пользователя: пароль вставлять некуда (XM-подобный формат со
    # встроенным password= сюда не попадает — там пароля-переменной нет).
    printf 'В CAM_RTSP_URL нет пользователя — ожидается rtsp://user@host:554/path\n' >&2
    printf 'Сейчас: %s\n' "${url%%@*}@..." >&2
    return 1
}

rtsp_url_mask() {
    local url
    if ! url=$(rtsp_url 2>/dev/null); then
        url=${CAM_RTSP_URL:-}
    fi
    printf '%s' "$url" | sed -E 's#(rtsp://[^:/@]+:)[^@]*@#\1***@#; s#([&?]password=)[^&]*#\1***#g'
}
