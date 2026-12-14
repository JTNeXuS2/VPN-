#!/bin/bash

# запустить
: '
chmod +x /root/awg/awg-routing-custom.sh
bash /root/awg/awg-routing-custom.sh
'

set -euo pipefail
###############################################
# запустить тунель между VPSками wg0 -> awg1
systemctl stop awg-quick@awg1
chmod 600 /etc/amnezia/amneziawg/awg1.conf
systemctl start awg-quick@awg1
sudo awg show awg1
if [ ! -L /root/awg/awg1_link.conf ]; then
    ln -s /etc/amnezia/amneziawg/awg1.conf /root/awg/awg1_link.conf
fi

# Проверка туннеля
echo "=== Проверка туннеля ==="
if curl -s --interface awg1 --max-time 5 -o /dev/null -w "%{http_code}" https://google.com 2>/dev/null | grep -q "200\|301\|302"; then
    echo "✓ Туннель работает"
else
    echo "✗ Туннель не работает, пробуем microsoft.com..."
    if curl -s --interface awg1 --max-time 5 -o /dev/null -w "%{http_code}" https://microsoft.com 2>/dev/null | grep -q "200\|301\|302"; then
        echo "✓ Туннель работает"
    else
        echo "✗ Туннель НЕ РАБОТАЕТ!"
        exit 1
    fi
fi
###############################################

# awg-routing-custom.sh - каскадный роутинг с перенаправлением только для заданных доменов/IP
# Трафик к указанным доменам/IP/подсетям идёт через туннель awg1, остальное - напрямую через WAN
# Скрипт идемпотентен: можно запускать повторно для обновления списков

# ===== ПАРАМЕТРЫ (поправь под свою установку) =====
CLIENT_SUBNET="10.8.0.0/24"          # подсеть клиентов wg0
AWG1_IF="awg1"                       # имя интерфейса туннеля к серверу-выходу
AWG1_ENDPOINT=$(grep -i '^Endpoint' /etc/amnezia/amneziawg/awg1.conf | awk '{print $3}' | cut -d':' -f1)
TABLE_ID=120                         # номер таблицы маршрутизации для трафика "на выход"
FWMARK="0x1"                         # метка для трафика, уходящего через awg1
RULE_PRIO=9000                       # приоритет правила ip rule
IPSET_NAME="custom_target"
AWG_DIR="/root/awg"
CUSTOM_LIST="$AWG_DIR/custom.list"   # файл со списком доменов/IP/подсетей
RESOLVED_IPS="$AWG_DIR/custom_ips.list"  # файл с резолвнутыми IP (все IP для ipset)
RESOLVED_MAP="$AWG_DIR/resolved.list"    # файл с маппингом
CHECKSUM_FILE="$AWG_DIR/custom_list.md5" # файл для хранения контрольной суммы
WATCH_PID_FILE="$AWG_DIR/inotify.pid" # файл с PID процесса мониторинга
NO_IP_PREFIX="###NO_IP "             # префикс для закомментированных доменов без IP
# [STATUS] файл статуса (единственный, без служебных файлов)
STATUS_FILE="$AWG_DIR/status.txt"    # журнал изменений состояния
# [/STATUS]

# [STATUS] последнее записанное состояние — в памяти процесса (без чтения из файла)
LAST_STATE=""
# [/STATUS]

echo "AWG1_ENDPOINT = $AWG1_ENDPOINT"
# ==================================================

trap 'rm -f "$RESOLVED_IPS.tmp"' EXIT

[ "$AWG1_ENDPOINT" != "CHANGE_ME" ] || { echo "ERROR: впиши AWG1_ENDPOINT (внешний IP сервера AWG1)" >&2; exit 1; }

# Определяем WAN-интерфейс
EP_ROUTE="$(ip -4 route get "$AWG1_ENDPOINT" 2>/dev/null | head -1)"
WAN_IF="$(printf '%s' "$EP_ROUTE" | grep -oP '\bdev \K\S+' || true)"
WAN_GW="$(printf '%s' "$EP_ROUTE" | grep -oP '\bvia \K\S+' || true)"
{ [ -n "$WAN_IF" ] && [ "$WAN_IF" != "$AWG1_IF" ]; } \
    || { echo "ERROR: не удалось определить WAN-интерфейс к AWG1 (или он указывает в туннель)" >&2; exit 1; }

# Предупреждение про IPv6
if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" = "0" ] \
   && ip -6 route show default 2>/dev/null | grep -q .; then
    echo "WARN: на сервере включён IPv6 - IPv6-трафик пойдёт мимо каскада." >&2
fi

mkdir -p "$AWG_DIR"

# ===== ФУНКЦИЯ ДЛЯ РЕЗОЛВА ДОМЕНА =====
resolve_domain() {
    local domain="${1#\*.}"
    domain="${domain%.}"
    [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ ]] || return

    local ips
    ips=$(dig +short "$domain" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)

    local cnames
    cnames=$(dig +short "$domain" CNAME 2>/dev/null | grep -E '^[a-zA-Z0-9.-]+\.$' || true)
    if [ -n "$cnames" ]; then
        local c
        while IFS= read -r c; do
            [ -z "$c" ] && continue
            ips="$ips"$'\n'$(dig +short "${c%.}" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)
        done <<< "$cnames"
    fi

    [ -n "$ips" ] && printf '%s\n' "$ips" | sort -u | paste -sd, -
}

# ===== ФУНКЦИЯ ДЛЯ КОММЕНТИРОВАНИЯ ДОМЕНОВ БЕЗ IP =====
mark_no_ip_domains() {
    local domains_to_mark="$1"
    [ -z "$domains_to_mark" ] && return 0

    local tmp_file
    tmp_file=$(mktemp)
    local marked_count=0

    while IFS= read -r line || [ -n "$line" ]; do
        local trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"

        if [[ "$trimmed" == "$NO_IP_PREFIX"* ]]; then
            printf '%s\n' "$line" >> "$tmp_file"
            continue
        fi

        if grep -Fxq "$trimmed" <<< "$domains_to_mark" 2>/dev/null; then
            printf '%s%s\n' "$NO_IP_PREFIX" "$line" >> "$tmp_file"
            marked_count=$((marked_count + 1))
            echo "  🚫 Закомментирован: $trimmed" >&2
        else
            printf '%s\n' "$line" >> "$tmp_file"
        fi
    done < "$CUSTOM_LIST"

    if [ "$marked_count" -gt 0 ]; then
        mv "$tmp_file" "$CUSTOM_LIST"
        echo "=== Закомментировано доменов без IP: $marked_count ===" >&2
        echo "    (они помечены префиксом ###NO_IP и будут пропускаться при резолвинге)" >&2
    else
        rm -f "$tmp_file"
    fi
}

# ===== [STATUS] ПРОВЕРКА МОСТА + МАРШРУТИЗАЦИИ И ЗАПИСЬ СТАТУСА (только при изменении) =====
# Возвращает 0 если всё включено, 1 если что-то выключено.
# В status.txt пишет ТОЛЬКО при смене состояния (ВКЛЮЧЕН <-> ВЫКЛЮЧЕН).
# Последнее состояние хранится в глобальной переменной LAST_STATE (в памяти процесса).
check_and_write_status() {
    local now
    now=$(date '+%Y-%m-%d %H:%M:%S')

    local bridge_ok=false
    local routing_ok=false
    local reasons=()

    # --- 1. Мост (туннель awg1) ---
    if ip link show "$AWG1_IF" >/dev/null 2>&1 \
       && ip link show "$AWG1_IF" 2>/dev/null | grep -qv 'state DOWN'; then
        if curl -s --interface "$AWG1_IF" --max-time 5 -o /dev/null \
             -w "%{http_code}" https://google.com 2>/dev/null \
             | grep -q "200\|301\|302"; then
            bridge_ok=true
        else
            if ping -I "$AWG1_IF" -c1 -W2 1.1.1.1 >/dev/null 2>&1; then
                bridge_ok=true
            else
                reasons+=("туннель $AWG1_IF не пропускает трафик")
            fi
        fi
    else
        reasons+=("интерфейс $AWG1_IF не поднят")
    fi

    # --- 2. Маршрутизация ---
    local rt_errors=()

    if ! ip rule list 2>/dev/null | grep -q "fwmark $FWMARK lookup $TABLE_ID"; then
        rt_errors+=("нет ip rule fwmark $FWMARK -> table $TABLE_ID")
    fi

    if ! ip route show table "$TABLE_ID" 2>/dev/null | grep -q '^default'; then
        rt_errors+=("нет default-маршрута в table $TABLE_ID")
    fi

    if ! ipset list "$IPSET_NAME" >/dev/null 2>&1; then
        rt_errors+=("ipset $IPSET_NAME отсутствует")
    elif ipset list "$IPSET_NAME" 2>/dev/null | grep -q "Number of entries: 0"; then
        rt_errors+=("ipset $IPSET_NAME пуст")
    fi

    if ! iptables -t mangle -C PREROUTING -i wg0 -m set --match-set "$IPSET_NAME" dst \
            -j MARK --set-mark "$FWMARK" >/dev/null 2>&1; then
        rt_errors+=("нет iptables MARK в mangle PREROUTING")
    fi

    if ! iptables -t nat -C POSTROUTING -s "$CLIENT_SUBNET" -o "$AWG1_IF" \
            -j MASQUERADE >/dev/null 2>&1; then
        rt_errors+=("нет MASQUERADE для $CLIENT_SUBNET -> $AWG1_IF")
    fi

    if [ "${#rt_errors[@]}" -eq 0 ]; then
        routing_ok=true
    else
        reasons+=("${rt_errors[@]}")
    fi

    # --- 3. Формируем текущее состояние ---
    local current_state current_line
    if $bridge_ok && $routing_ok; then
        current_state="ENABLED"
        current_line="$now статус: ВКЛЮЧЕН (мост $AWG1_IF OK, маршрутизация OK)"
    else
        current_state="DISABLED"
        local reason_str
        reason_str=$(IFS='; '; echo "${reasons[*]}")
        current_line="$now статус: ВЫКЛЮЧЕН ($reason_str)"
    fi

    # --- 4. Сравниваем с последним состоянием из памяти процесса ---
    if [ "$current_state" != "$LAST_STATE" ]; then
        printf '%s\n' "$current_line" >> "$STATUS_FILE"
        LAST_STATE="$current_state"
        echo "📝 status.txt: $current_line" >&2
    fi

    if [ "$current_state" = "ENABLED" ]; then
        return 0
    else
        return 1
    fi
}
# [/STATUS]

# ===== ФУНКЦИЯ ОБНОВЛЕНИЯ МАРШРУТИЗАЦИИ =====
update_routing() {
    echo "=== Обновление маршрутизации ==="

    if [ ! -f "$CUSTOM_LIST" ]; then
        cat > "$CUSTOM_LIST" << 'EOF'
# Список доменов, IP и подсетей для перенаправления через туннель awg1
# Формат: по одному на строку:
# example.com
# sub.domain.org
# 1.2.3.4
# 5.6.7.8/24
# 
# Поддомены включаются автоматически для доменов (через *.domain)
instagram.com
kemono.cr
x.com
facebook.com
twitter.com
whatsapp.com
signal.org
snapchat.com
netflix.com
ficbook.net
tinder.com
badoo.com
linkedin.com
canva.com
medium.com
patreon.com
soundcloud.com
dw.com
svoboda.org
bbc.com
meduza.io
zona.media
EOF
        echo "INFO: создан пример файла $CUSTOM_LIST - заполните его и запустите скрипт снова" >&2
        return 1
    fi

    if ! grep -qvE '^(###NO_IP )?#|^[[:space:]]*$' "$CUSTOM_LIST"; then
        echo "ERROR: файл $CUSTOM_LIST пуст или содержит только комментарии" >&2
        return 1
    fi

    local new_entries=""
    local changed=false

    if [ -f "$RESOLVED_MAP" ]; then
        echo "=== Проверка изменений в $CUSTOM_LIST ==="

        local current_entries
        current_entries=$(mktemp)
        awk '!/^#/ && !/^[[:space:]]*$/ && !/^###NO_IP /' "$CUSTOM_LIST" \
            | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
            | sort > "$current_entries"

        local old_entries
        old_entries=$(mktemp)
        awk -F'=' 'NF && !/^#/ && !/^[[:space:]]*$/ {
            k=$1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
            print k
        }' "$RESOLVED_MAP" 2>/dev/null | sort > "$old_entries" || true

        new_entries=$(comm -23 "$current_entries" "$old_entries" || true)

        local removed_entries
        removed_entries=$(comm -13 "$current_entries" "$old_entries" || true)

        rm -f "$current_entries" "$old_entries"

        if [ -n "$new_entries" ] || [ -n "$removed_entries" ]; then
            changed=true
            echo "=== Найдены изменения ==="
            [ -n "$new_entries" ] && echo "  ➕ Добавлено: $(echo "$new_entries" | wc -l) записей"
            [ -n "$removed_entries" ] && echo "  ➖ Удалено: $(echo "$removed_entries" | wc -l) записей"
        else
            echo "✅ Изменений нет, пропускаем резолвинг"
            return 0
        fi
    else
        changed=true
        new_entries=$(awk '!/^#/ && !/^[[:space:]]*$/ && !/^###NO_IP /' "$CUSTOM_LIST" || true)
        echo "=== Первый запуск - обрабатываем все записи ==="
    fi

    local new_resolved=""
    local static_entries=""
    local no_ip_domains=""

    if [ "$changed" = true ] && [ -n "$new_entries" ]; then
        echo "=== Обработка новых записей ==="
        local total
        total=$(echo "$new_entries" | wc -l)
        local counter=0

        while IFS= read -r line; do
            [ -z "$line" ] && continue
            counter=$((counter + 1))
            echo "[$counter/$total] $line" >&2

            if [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$ ]]; then
                if [[ "$line" =~ / ]]; then
                    static_entries="$static_entries"$'\n'"network = $line"
                else
                    static_entries="$static_entries"$'\n'"IP = $line"
                fi
                echo "  ✅ Статическая запись: $line (пропускаем DNS-резолвинг)" >&2
            else
                local domain="${line#\*.}"
                domain="${domain%.}"

                if [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ ]]; then
                    local resolved_ips
                    resolved_ips=$(resolve_domain "$line")
                    if [ -n "$resolved_ips" ]; then
                        new_resolved="$new_resolved"$'\n'"$line = $resolved_ips"
                    else
                        echo "  ⚠️ Нет IP для $line" >&2
                        no_ip_domains="$no_ip_domains"$'\n'"$line"
                    fi
                else
                    echo "  ⚠️ Невалидный домен: $line" >&2
                    no_ip_domains="$no_ip_domains"$'\n'"$line"
                fi
            fi
        done <<< "$new_entries"
    fi

    if [ -n "$no_ip_domains" ]; then
        no_ip_domains=$(printf '%s\n' "$no_ip_domains" | grep -v '^[[:space:]]*$' || true)
        if [ -n "$no_ip_domains" ]; then
            echo "=== Найдены домены без IP, комментируем ==="
            mark_no_ip_domains "$no_ip_domains"
        fi
    fi

    local temp_map
    temp_map=$(mktemp)
    if [ -f "$RESOLVED_MAP" ]; then
        cat "$RESOLVED_MAP" > "$temp_map"
    fi
    if [ -n "$new_resolved" ]; then
        printf '%s\n' "$new_resolved" >> "$temp_map"
    fi
    if [ -n "$static_entries" ]; then
        printf '%s\n' "$static_entries" >> "$temp_map"
    fi

    local active_entries
    active_entries=$(mktemp)
    awk '!/^#/ && !/^[[:space:]]*$/ && !/^###NO_IP /' "$CUSTOM_LIST" \
        | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
        | sort -u > "$active_entries"

    awk -F'=' '
        NR==FNR {
            active[$0]=1
            next
        }
        /^[[:space:]]*$/ { next }
        {
            key = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            val = substr($0, index($0,"=")+1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)

            if (key == "IP" || key == "network") {
                if (val in active) print $0
            } else {
                if (key in active) print $0
            }
        }
    ' "$active_entries" "$temp_map" | sort -u > "$RESOLVED_MAP"

    rm -f "$temp_map" "$active_entries"

    echo "=== Генерация $RESOLVED_IPS ==="
    awk -F'=' '
        /^[[:space:]]*$/ { next }
        {
            key = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            val = substr($0, index($0,"=")+1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)

            if (key == "IP" || key == "network") {
                print val
            } else if (val != "") {
                n = split(val, arr, ",")
                for (i = 1; i <= n; i++) {
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", arr[i])
                    if (arr[i] != "") print arr[i]
                }
            }
        }
    ' "$RESOLVED_MAP" | sort -u > "$RESOLVED_IPS"

    local IP_COUNT
    IP_COUNT=$(wc -l < "$RESOLVED_IPS" 2>/dev/null || echo 0)
    echo "=== Всего IP в custom_ips.list: $IP_COUNT ==="
    [ "$IP_COUNT" -eq 0 ] && echo "WARN: нет IP-адресов" >&2

    ipset destroy "$IPSET_NAME" 2>/dev/null || true
    ipset create "$IPSET_NAME" hash:net -exist

    {
        printf 'create %s hash:net -exist\n' "$IPSET_NAME"
        awk -v s="$IPSET_NAME" 'NF && $1 !~ /^#/ { print "add " s " " $1 " -exist" }' "$RESOLVED_IPS"
    } | ipset restore -exist

    if ipset list "$IPSET_NAME" | grep -q "Number of entries: 0"; then
        echo "WARN: ipset $IPSET_NAME пуст - трафик не будет перенаправляться" >&2
    fi

    ip rule del fwmark "$FWMARK" table "$TABLE_ID" 2>/dev/null || true
    ip route replace default dev "$AWG1_IF" table "$TABLE_ID" 2>/dev/null || true
    ip rule add fwmark "$FWMARK" table "$TABLE_ID" priority "$RULE_PRIO"

    if [ -n "$WAN_GW" ]; then
        ip route replace "$AWG1_ENDPOINT" via "$WAN_GW" dev "$WAN_IF" 2>/dev/null \
            || ip route replace "$AWG1_ENDPOINT" via "$WAN_GW" dev "$WAN_IF" onlink
    else
        ip route replace "$AWG1_ENDPOINT" dev "$WAN_IF"
    fi

    iptables -t mangle -D PREROUTING -i wg0 -m set --match-set "$IPSET_NAME" dst -j MARK --set-mark "$FWMARK" 2>/dev/null || true
    iptables -t mangle -D PREROUTING -i wg0 -j RETURN 2>/dev/null || true

    iptables -t mangle -A PREROUTING -i wg0 -m set --match-set "$IPSET_NAME" dst -j MARK --set-mark "$FWMARK"
    iptables -t mangle -A PREROUTING -i wg0 -j RETURN

    iptables -t nat -D POSTROUTING -s "$CLIENT_SUBNET" -o "$AWG1_IF" -j MASQUERADE 2>/dev/null || true
    iptables -t nat -A POSTROUTING -s "$CLIENT_SUBNET" -o "$AWG1_IF" -j MASQUERADE

    iptables -D FORWARD -i wg0 -o "$AWG1_IF" -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -i "$AWG1_IF" -o wg0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true

    iptables -I FORWARD 1 -i wg0 -o "$AWG1_IF" -j ACCEPT 2>/dev/null || true
    iptables -I FORWARD 2 -i "$AWG1_IF" -o wg0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true

    iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -o "$AWG1_IF" -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
    iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -o "$AWG1_IF" -j TCPMSS --clamp-mss-to-pmtu

    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf."$AWG1_IF".rp_filter=2 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.all.src_valid_mark=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null 2>&1 || true

    ip route flush cache

    md5sum "$CUSTOM_LIST" | cut -d' ' -f1 > "$CHECKSUM_FILE"

    # [STATUS] запись статуса — сработает только если состояние изменилось
    check_and_write_status || true

    echo "=== Роутинг настроен ==="
    echo "WAN-интерфейс: $WAN_IF (шлюз: ${WAN_GW:-on-link})"
    echo "Туннель: $AWG1_IF"
    echo "Целевых IP в ipset: $(ipset list "$IPSET_NAME" | grep -c '^[0-9]' 2>/dev/null || echo 0)"
    echo "Записей в resolved.list: $(wc -l < "$RESOLVED_MAP" 2>/dev/null || echo 0)"
    echo "Трафик к указанным доменам/IP идёт через туннель $AWG1_IF"
    echo "Остальной трафик - напрямую через $WAN_IF"

    echo ""
    echo "=== Проверка правил маршрутизации ==="
    echo "Правила ip rule:"
    ip rule list | grep -E "($TABLE_ID|fwmark)"
    echo ""
    echo "Маршрут по умолчанию в таблице $TABLE_ID:"
    ip route show table "$TABLE_ID" | grep default || echo "  (нет маршрута default)"
    echo ""
    echo "Маршрут к AWG1_ENDPOINT ($AWG1_ENDPOINT):"
    ip route get "$AWG1_ENDPOINT" 2>/dev/null || echo "  (не удалось определить)"

    return 0
}

# ===== ФУНКЦИЯ МОНИТОРИНГА ИЗМЕНЕНИЙ (inotify) =====
start_monitoring() {
    if ! command -v inotifywait >/dev/null 2>&1; then
        echo "WARN: inotifywait не найден, устанавливаем..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update && apt-get install -y inotify-tools
        elif command -v yum >/dev/null 2>&1; then
            yum install -y inotify-tools
        else
            echo "ERROR: не удалось установить inotify-tools. Установите вручную."
            return 1
        fi
    fi

    if [ -f "$WATCH_PID_FILE" ]; then
        local old_pid
        old_pid=$(cat "$WATCH_PID_FILE")
        if kill -0 "$old_pid" 2>/dev/null; then
            echo "Останавливаем старый процесс мониторинга (PID: $old_pid)"
            kill "$old_pid" 2>/dev/null || true
            sleep 1
        fi
        rm -f "$WATCH_PID_FILE"
    fi

    (
        while inotifywait -e modify,create,delete,move -q "$CUSTOM_LIST" 2>/dev/null; do
            echo "=== Обнаружено изменение в $CUSTOM_LIST ==="
            if update_routing; then
                echo "✅ Маршрутизация обновлена успешно"
                # check_and_write_status уже вызван внутри update_routing()
            else
                echo "❌ Ошибка при обновлении маршрутизации"
                # при ошибке тоже фиксируем состояние (только при изменении)
                check_and_write_status || true
            fi
        done
    ) &

    local new_pid=$!
    echo "$new_pid" > "$WATCH_PID_FILE"
    echo "✅ Запущен мониторинг изменений (PID: $new_pid)"
    echo "   Файл: $CUSTOM_LIST"
    echo "   Обновление происходит мгновенно при изменении файла"
}

# ===== ФУНКЦИЯ ПОКАЗА СТАТУСА =====
show_status() {
    echo "=== Статус ==="
    echo "📁 custom.list: $(grep -vE '^(###NO_IP )?#|^[[:space:]]*$' "$CUSTOM_LIST" 2>/dev/null | wc -l) записей"
    echo "🚫 ###NO_IP: $(grep -cE '^###NO_IP ' "$CUSTOM_LIST" 2>/dev/null || echo 0) доменов без IP (закомментированы)"
    echo "📄 resolved.list: $(wc -l < "$RESOLVED_MAP" 2>/dev/null || echo 0) записей"
    echo "📄 custom_ips.list: $(wc -l < "$RESOLVED_IPS" 2>/dev/null || echo 0) IP"
    echo "🔢 ipset $IPSET_NAME: $(ipset list "$IPSET_NAME" 2>/dev/null | grep -c '^[0-9]' 2>/dev/null || echo 0) записей"

    # [STATUS] текущий статус (запись в файл — только если изменился в памяти)
    echo ""
    echo "=== Текущий статус (мост + маршрутизация) ==="
    if check_and_write_status; then
        echo "✅ ВКЛЮЧЕН"
    else
        echo "⚠️ ВЫКЛЮЧЕН"
    fi
    echo "📄 Последние записи $STATUS_FILE:"
    tail -n 5 "$STATUS_FILE" 2>/dev/null || echo "  (файл пуст/отсутствует)"
    # [/STATUS]

    if [ -f "$RESOLVED_MAP" ] && [ -s "$RESOLVED_MAP" ]; then
        echo ""
        echo "=== Примеры записей в resolved.list ==="
        head -3 "$RESOLVED_MAP"
        echo ""
        echo "=== Всего записей: $(wc -l < "$RESOLVED_MAP") ==="
    fi
}

# ===== ОСНОВНАЯ ЛОГИКА =====

if [ "${1:-}" = "update_only" ]; then
    update_routing
    exit $?
fi

if [ "${1:-}" = "status" ]; then
    show_status
    exit 0
fi

if [ "${1:-}" = "reset" ]; then
    echo "=== Полный сброс и пересоздание ==="
    rm -f "$RESOLVED_MAP" "$RESOLVED_IPS"
    LAST_STATE=""   # [STATUS] сброс состояния в памяти
    update_routing
    exit $?
fi

if [ "${1:-}" = "stop_monitor" ]; then
    if [ -f "$WATCH_PID_FILE" ]; then
        pid=$(cat "$WATCH_PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid"
            echo "✅ Процесс мониторинга (PID: $pid) остановлен"
        else
            echo "⚠️ Процесс мониторинга не активен"
        fi
        rm -f "$WATCH_PID_FILE"
    else
        echo "⚠️ Файл PID не найден, процесс мониторинга не запущен"
    fi
    exit 0
fi

# Основной запуск
echo "=== Первоначальная настройка маршрутизации ==="
update_routing
# [STATUS] check_and_write_status уже вызван внутри update_routing() — дублировать не нужно

echo ""
echo "=== Запуск мониторинга изменений ==="
start_monitoring

echo ""
echo "=== Готово! ==="
echo "✅ Маршрутизация будет обновляться МГНОВЕННО при изменении $CUSTOM_LIST"
echo "   (используется inotify для отслеживания изменений)"
echo ""
echo "Команды для управления:"
echo "  - Ручное обновление: bash $0 update_only"
echo "  - Показать статус: bash $0 status"
echo "  - Полный сброс: bash $0 reset"
echo "  - Остановить мониторинг: bash $0 stop_monitor"
echo "  - Запустить мониторинг: bash $0 (повторный запуск)"

####################################################################################
# Ручной
: '
chmod +x /root/awg/awg-routing-manual.sh
bash /root/awg/awg-routing-manual.sh
'

sudo sysctl -w net.ipv4.ip_forward=1
sudo sysctl -w net.ipv4.conf.awg1.rp_filter=0
sudo sysctl -w net.ipv4.conf.all.src_valid_mark=1
sudo sysctl -w net.ipv4.conf.all.rp_filter=0
sudo sysctl -w net.ipv4.conf.default.rp_filter=0

### отправить определенные адреса клиентов через каскад
chmod +x /root/awg/awg-routing-cascade-ip.sh
bash /root/awg/awg-routing-cascade-ip.sh

exit 0