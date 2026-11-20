#!/usr/bin/env bash
# Сводка по всем камерам: по очереди вызывает tools/cam-status.sh.
#
#   tools/cam-status-all.sh
#
# Код возврата: 0 — все камеры в порядке, 1 — есть проблемы (удобно для cron).

set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CAM_DIR=${CAM_DIR:-/etc/pihomecontrol/cameras}
LOG_DIR=${CAM_LOG_DIR:-/var/log/pihomecontrol}

shopt -s nullglob
confs=("$CAM_DIR"/*.env)
shopt -u nullglob

if (( ${#confs[@]} == 0 )); then
    printf 'В %s нет ни одного *.env\n' "$CAM_DIR" >&2
    exit 1
fi

rc=0
for conf in "${confs[@]}"; do
    id=$(basename "$conf" .env)
    printf '\n########## %s ##########\n' "$id"
    CAM_ENV="$conf" CAM_LOG_DIR="$LOG_DIR" bash "$SCRIPT_DIR/cam-status.sh" || rc=1
done

printf '\n'
if (( rc == 0 )); then
    printf 'Итог: все камеры в порядке.\n'
else
    printf 'Итог: есть проблемы — см. блоки выше.\n'
fi
exit "$rc"
