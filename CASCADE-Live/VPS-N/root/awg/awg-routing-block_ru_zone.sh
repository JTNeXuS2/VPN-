#!/bin/bash

# скачать запустить
: '
mkdir -p /root/awg && curl -fsSL https://raw.githubusercontent.com/JTNeXuS2/VPN-/refs/heads/main/CASCADE-Live/VPS-N/root/awg/awg-routing-block_ru_zone.sh -o /root/awg/awg-routing-block_ru_zone.sh && chmod +x /root/awg/awg-routing-block_ru_zone.sh && bash /root/awg/awg-routing-block_ru_zone.sh
'

# CRON
# при запуске
( crontab -l 2>/dev/null | grep -Fq '@reboot sleep 60 && /bin/bash /root/awg/awg-routing-block_ru_zone.sh' || ( crontab -l 2>/dev/null; echo '@reboot sleep 60 && /bin/bash /root/awg/awg-routing-block_ru_zone.sh' ) | crontab - )
# раз в сутки
( crontab -l 2>/dev/null | grep -Fq '0 4 * * * /bin/bash /root/awg/awg-routing-block_ru_zone.sh' || ( crontab -l 2>/dev/null; echo '0 4 * * * /bin/bash /root/awg/awg-routing-block_ru_zone.sh' ) | crontab - )
# проверка
# crontab -l

set -euo pipefail

RU_ZONE_URL="https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone"
RU_ZONE_FALLBACK_URL="https://raw.githubusercontent.com/bivlked/amneziawg-installer/v5.24.0/cascade/ru.zone"
AWG_DIR="/root/awg"

RU_ZONE="$AWG_DIR/ru.zone"
MANUAL_ADDON_FILE="$AWG_DIR/manual_addon_block.txt"
EXCLUDE_FILE="$AWG_DIR/exclude.txt"
RU_SET="awg_block_ru"
RU_CHAIN="AWG_BLOCK_RU"

# ============================================================
# СПИСОК ИСКЛЮЧЕНИЙ (разрешённые протоколы/порты)
# ============================================================
ALLOW_LIST=(
  "tcp/22"
  "tcp/555"
  "tcp/5000"
  "51820"
  "icmp"
)

trap 'rm -f "$RU_ZONE.tmp" "${RU_SET}_tmp" "${RU_SET}_restore.tmp" 2>/dev/null || true' EXIT

# ============================================================
# ХЕЛПЕРЫ: exclude.txt и режим stop
# ============================================================

ensure_exclude_file() {
    mkdir -p "$AWG_DIR"
    if [ ! -f "$EXCLUDE_FILE" ]; then
        cat > "$EXCLUDE_FILE" << 'EOF'
# Адреса и подсети, исключённые из блокировки RU-сетей
# Формат: по одной записи на строку. CIDR или одиночный IP (будет /32)
# Примеры:
# 1.2.3.4
# 5.6.7.0/24
# Комментарии (#) и пустые строки игнорируются.
EOF
        echo "INFO: создан файл исключений $EXCLUDE_FILE" >&2
    fi
}

# Выдаёт нормализованные записи (одиночный IP -> /32) по одной в строку
read_exclude_entries() {
    [ -f "$EXCLUDE_FILE" ] || return 0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        line="${line%%#*}"
        line="$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        [ -z "$line" ] && continue
        if [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            line="${line}/32"
        fi
        if [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            echo "$line"
        else
            echo "WARN: некорректная запись в exclude.txt: '$line' — пропуск" >&2
        fi
    done < "$EXCLUDE_FILE"
}

stop_blocking() {
    echo "INFO: остановка блокировки (удаляем правила/цепочки/ipset, созданные скриптом)..."

    # 1. Удалить привязки filter-цепочки
    for hook in INPUT OUTPUT FORWARD; do
        while iptables -C "$hook" -j "$RU_CHAIN" 2>/dev/null; do
            iptables -D "$hook" -j "$RU_CHAIN"
        done
    done

    # 2. Удалить сами цепочки
    iptables -F "$RU_CHAIN" 2>/dev/null || true
    iptables -X "$RU_CHAIN" 2>/dev/null || true

    # 3. Удалить ACCEPT-правила, которые скрипт добавлял в INPUT/OUTPUT/FORWARD
    for entry in "${ALLOW_LIST[@]}"; do
        if [ "$entry" = "icmp" ]; then
            for hook in INPUT OUTPUT; do
                while iptables -C "$hook" -p icmp -j ACCEPT 2>/dev/null; do
                    iptables -D "$hook" -p icmp -j ACCEPT
                done
            done
            continue
        fi
        if [[ "$entry" == */* ]]; then
            proto="${entry%%/*}"
            ports="${entry#*/}"
        else
            proto="both"
            ports="$entry"
        fi
        case "$proto" in tcp|udp) ;; *) continue ;; esac
        [ -z "$ports" ] && continue
        IFS=',' read -ra port_arr <<< "$ports"
        for p in "${port_arr[@]}"; do
            p="${p// /}"
            [ -z "$p" ] && continue
            [[ "$p" =~ ^[0-9]+(-[0-9]+)?$ ]] || continue
            local_protos=()
            if [ "$proto" = "both" ]; then local_protos=(tcp udp); else local_protos=("$proto"); fi
            for pr in "${local_protos[@]}"; do
                for hook in INPUT OUTPUT FORWARD; do
                    while iptables -C "$hook" -p "$pr" --dport "$p" -j ACCEPT 2>/dev/null; do
                        iptables -D "$hook" -p "$pr" --dport "$p" -j ACCEPT
                    done
                    while iptables -C "$hook" -p "$pr" --sport "$p" -j ACCEPT 2>/dev/null; do
                        iptables -D "$hook" -p "$pr" --sport "$p" -j ACCEPT
                    done
                done
            done
        done
    done

    # 4. Удалить ipset
    ipset destroy "$RU_SET" 2>/dev/null || true
    ipset destroy "${RU_SET}_tmp" 2>/dev/null || true

    echo "INFO: блокировка остановлена (правила, цепочки и ipset удалены)."
}

# ============================================================
# РЕЖИМЫ ЗАПУСКА
# ============================================================

case "${1:-}" in
    stop)
        stop_blocking
        exit 0
        ;;
    exclude)
        ADDR="${2:-}"
        if [ -z "$ADDR" ]; then
            echo "ERROR: укажите IP или подсеть. Пример: $0 exclude 1.2.3.4" >&2
            exit 1
        fi
        if [[ "$ADDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ADDR="${ADDR}/32"
        fi
        if ! [[ "$ADDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            echo "ERROR: некорректный адрес/подсеть: $ADDR" >&2
            exit 1
        fi
        ensure_exclude_file
        if grep -Fxq "$ADDR" "$EXCLUDE_FILE" 2>/dev/null; then
            echo "INFO: $ADDR уже есть в $EXCLUDE_FILE"
        else
            printf '%s\n' "$ADDR" >> "$EXCLUDE_FILE"
            echo "INFO: $ADDR добавлен в $EXCLUDE_FILE"
        fi
        # Перезапуск основного режима, чтобы применить исключение
        exec bash "$0"
        ;;
esac

# --- 0. Проверка и доустановка зависимостей ---
need_pkgs=()
command -v curl >/dev/null 2>&1 || need_pkgs+=(curl)
command -v ipset >/dev/null 2>&1 || need_pkgs+=(ipset)
command -v iptables >/dev/null 2>&1 || need_pkgs+=(iptables)

if [ "${#need_pkgs[@]}" -gt 0 ]; then
    echo "INFO: отсутствуют пакеты: ${need_pkgs[*]} — устанавливаю..." >&2
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y
        apt-get install -y "${need_pkgs[@]}"
    elif command -v apt >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt update -y
        apt install -y "${need_pkgs[@]}"
    else
        echo "ERROR: не найден apt/apt-get, установите вручную: ${need_pkgs[*]}" >&2
        exit 1
    fi
fi

command -v curl >/dev/null 2>&1 || { echo "ERROR: curl не установлен" >&2; exit 1; }
command -v ipset >/dev/null 2>&1 || { echo "ERROR: ipset не установлен" >&2; exit 1; }
command -v iptables >/dev/null 2>&1 || { echo "ERROR: iptables не установлен" >&2; exit 1; }

fetch_ru_zone() {
    local url="$1"
    curl -fsS --retry 2 -o "$RU_ZONE.tmp" "$url" && [ -s "$RU_ZONE.tmp" ]
}

# --- 1. Скачивание списка RU-сетей ---
mkdir -p "$AWG_DIR"
ensure_exclude_file
if fetch_ru_zone "$RU_ZONE_URL"; then
    mv -f "$RU_ZONE.tmp" "$RU_ZONE"
elif fetch_ru_zone "$RU_ZONE_FALLBACK_URL"; then
    mv -f "$RU_ZONE.tmp" "$RU_ZONE"
    echo "WARN: ipdeny недоступен - взял снимок RU-сетей из репозитория" >&2
else
    echo "WARN: не удалось скачать список ни с ipdeny, ни из репозитория - использую прежний локальный" >&2
fi

# --- 2. Проверка файла ---
if [ ! -s "$RU_ZONE" ]; then
    echo "ERROR: файл $RU_ZONE отсутствует или пуст" >&2
    exit 1
fi

# --- 3. Пакетная атомарная загрузка ipset через ipset restore ---
TMP_SET="${RU_SET}_tmp"
RESTORE_FILE="${RU_SET}_restore.tmp"

ipset destroy "$TMP_SET" 2>/dev/null || true
ipset create "$TMP_SET" hash:net family inet hashsize 65536 maxelem 200000

{
    echo "flush $TMP_SET"

    ru_loaded=0
    while IFS= read -r cidr; do
        cidr="${cidr%$'\r'}"
        case "$cidr" in ''|'#'*) continue ;; esac
        if [[ "$cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            echo "add $TMP_SET $cidr -exist"
            ru_loaded=$((ru_loaded + 1))
        fi
    done < "$RU_ZONE"

    manual_loaded=0
    if [ -f "$MANUAL_ADDON_FILE" ] && [ -s "$MANUAL_ADDON_FILE" ]; then
        while IFS= read -r line; do
            line="${line%$'\r'}"
            line="${line%%#*}"
            line="$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            [ -z "$line" ] && continue
            [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && line="${line}/32"
            if [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
                echo "add $TMP_SET $line -exist"
                manual_loaded=$((manual_loaded + 1))
            fi
        done < "$MANUAL_ADDON_FILE"
    fi

    # Удаляем точные совпадения из exclude.txt (гарантия на уровне ipset)
    while IFS= read -r ex; do
        [ -z "$ex" ] && continue
        echo "del $TMP_SET $ex -exist"
    done < <(read_exclude_entries)

    echo "$ru_loaded $manual_loaded" > "${RESTORE_FILE}.counts"
} > "$RESTORE_FILE"

read -r ru_loaded manual_loaded < "${RESTORE_FILE}.counts"
total_loaded=$((ru_loaded + manual_loaded))

if [ "$total_loaded" -eq 0 ]; then
    echo "ERROR: не удалось загрузить ни одной сети" >&2
    ipset destroy "$TMP_SET" 2>/dev/null || true
    rm -f "$RESTORE_FILE" "${RESTORE_FILE}.counts"
    exit 1
fi

if ! ipset restore -! < "$RESTORE_FILE"; then
    echo "ERROR: ipset restore завершился с ошибкой" >&2
    ipset destroy "$TMP_SET" 2>/dev/null || true
    rm -f "$RESTORE_FILE" "${RESTORE_FILE}.counts"
    exit 1
fi

rm -f "$RESTORE_FILE" "${RESTORE_FILE}.counts"

ipset create -exist "$RU_SET" hash:net family inet hashsize 65536 maxelem 200000
ipset swap "$RU_SET" "$TMP_SET"
ipset destroy "$TMP_SET"

echo "INFO: ipset $RU_SET загружен: из ru.zone — $ru_loaded, из manual_addon_block.txt — $manual_loaded, всего — $total_loaded"

# --- 4. Идемпотентная сборка цепочки блокировки ---
iptables -N "$RU_CHAIN" 2>/dev/null || true
iptables -F "$RU_CHAIN"

# --- 4a. Исключения из exclude.txt — САМЫЕ ВЫСОКИЕ ПО ПРИОРИТЕТУ (в начало цепочки) ---
# Гарантирует, что даже если адрес входит в крупную RU-сеть в ipset, он не блокируется.
while IFS= read -r ex; do
    [ -z "$ex" ] && continue
    iptables -I "$RU_CHAIN" 1 -s "$ex" -j RETURN
    iptables -I "$RU_CHAIN" 1 -d "$ex" -j RETURN
done < <(read_exclude_entries)

# --- 4b. RETURN для ALLOW_LIST (порты/протоколы) ---
add_allow_rules() {
    local entry="$1"
    local proto ports p

    if [ "$entry" = "icmp" ]; then
        iptables -I "$RU_CHAIN" 1 -p icmp -j RETURN
        return 0
    fi

    if [[ "$entry" == */* ]]; then
        proto="${entry%%/*}"
        ports="${entry#*/}"
        case "$proto" in
            tcp|udp) ;;
            *)
                echo "WARN: неизвестный протокол в ALLOW_LIST: '$entry' — пропуск" >&2
                return 0
                ;;
        esac
    else
        proto="both"
        ports="$entry"
    fi

    if [ -z "$ports" ]; then
        echo "WARN: пустой список портов в ALLOW_LIST: '$entry' — пропуск" >&2
        return 0
    fi

    IFS=',' read -ra port_arr <<< "$ports"
    for p in "${port_arr[@]}"; do
        p="${p// /}"
        [ -z "$p" ] && continue

        if ! [[ "$p" =~ ^[0-9]+(-[0-9]+)?$ ]]; then
            echo "WARN: некорректный порт '$p' в ALLOW_LIST: '$entry' — пропуск" >&2
            continue
        fi

        local protos=()
        if [ "$proto" = "both" ]; then
            protos=(tcp udp)
        else
            protos=("$proto")
        fi

        local pr
        for pr in "${protos[@]}"; do
            iptables -I "$RU_CHAIN" 1 -p "$pr" --dport "$p" -j RETURN
            iptables -I "$RU_CHAIN" 1 -p "$pr" --sport "$p" -j RETURN
            iptables -I "$RU_CHAIN" 1 -p "$pr" -m conntrack --ctorigdstport "$p" -j RETURN 2>/dev/null || true
        done
    done
}

for entry in "${ALLOW_LIST[@]}"; do
    add_allow_rules "$entry"
done

# --- 4c. Блокирующие правила — В КОНЕЦ цепочки (-A) ---
iptables -A "$RU_CHAIN" -m set --match-set "$RU_SET" dst -j REJECT --reject-with icmp-admin-prohibited
iptables -A "$RU_CHAIN" -m set --match-set "$RU_SET" src -j REJECT --reject-with icmp-admin-prohibited

# --- 5. Идемпотентные ACCEPT-правила в INPUT/OUTPUT/FORWARD (верхний уровень) ---
add_top_accept_rules() {
    local entry="$1"
    local proto ports hook p

    if [ "$entry" = "icmp" ]; then
        for hook in INPUT OUTPUT; do
            while iptables -C "$hook" -p icmp -j ACCEPT 2>/dev/null; do
                iptables -D "$hook" -p icmp -j ACCEPT
            done
            iptables -I "$hook" 1 -p icmp -j ACCEPT
        done
        return 0
    fi

    if [[ "$entry" == */* ]]; then
        proto="${entry%%/*}"
        ports="${entry#*/}"
        case "$proto" in
            tcp|udp) ;;
            *) return 0 ;;
        esac
    else
        proto="both"
        ports="$entry"
    fi
    [ -z "$ports" ] && return 0

    IFS=',' read -ra port_arr <<< "$ports"
    for p in "${port_arr[@]}"; do
        p="${p// /}"
        [ -z "$p" ] && continue
        if ! [[ "$p" =~ ^[0-9]+(-[0-9]+)?$ ]]; then
            continue
        fi

        local protos=()
        if [ "$proto" = "both" ]; then
            protos=(tcp udp)
        else
            protos=("$proto")
        fi

        local pr
        for pr in "${protos[@]}"; do
            for hook in INPUT OUTPUT FORWARD; do
                while iptables -C "$hook" -p "$pr" --dport "$p" -j ACCEPT 2>/dev/null; do
                    iptables -D "$hook" -p "$pr" --dport "$p" -j ACCEPT
                done
                iptables -I "$hook" 1 -p "$pr" --dport "$p" -j ACCEPT
                while iptables -C "$hook" -p "$pr" --sport "$p" -j ACCEPT 2>/dev/null; do
                    iptables -D "$hook" -p "$pr" --sport "$p" -j ACCEPT
                done
                iptables -I "$hook" 1 -p "$pr" --sport "$p" -j ACCEPT
            done
        done
    done
}

# Убираем старую привязку цепочки, чтобы ACCEPT оказались выше
for hook in INPUT OUTPUT FORWARD; do
    while iptables -C "$hook" -j "$RU_CHAIN" 2>/dev/null; do
        iptables -D "$hook" -j "$RU_CHAIN"
    done
done

for entry in "${ALLOW_LIST[@]}"; do
    add_top_accept_rules "$entry"
done

# Привязываем AWG_BLOCK_RU после ACCEPT-правил
for hook in INPUT OUTPUT FORWARD; do
    pos=1
    while true; do
        rule=$(iptables -L "$hook" -n --line-numbers 2>/dev/null | awk -v n="$pos" '$1==n {print $0}')
        [[ "$rule" == *"ACCEPT"* ]] || break
        pos=$((pos + 1))
    done
    iptables -I "$hook" "$pos" -j "$RU_CHAIN"
done

echo ""
echo "INFO: применены исключения из ALLOW_LIST:"
for entry in "${ALLOW_LIST[@]}"; do
    echo "      - $entry"
done
echo "INFO: блокировка российских IP активирована (INPUT, OUTPUT, FORWARD)"
echo "INFO: всего сетей в ipset $RU_SET: $total_loaded (ru.zone: $ru_loaded, manual_addon_block.txt: $manual_loaded)"
echo "INFO: файл исключений: $EXCLUDE_FILE"

exit 0
