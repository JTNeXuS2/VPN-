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
RU_SET="awg_block_ru"
RU_CHAIN="AWG_BLOCK_RU"

# ============================================================
# СПИСОК ИСКЛЮЧЕНИЙ (разрешённые протоколы/порты)
# Формат:
#   "<протокол>/<порт>[,<порт>...]"  - явный протокол (tcp|udp)
#   "<порт>[,<порт>...]"             - без протокола => и TCP, и UDP
#   "icmp"                           - ICMP (без порта)
#   порт: число, список через запятую, диапазон "N-M"
# Примеры:
#   "22"                  - SSH и на TCP, и на UDP
#   "tcp/22"              - только TCP
#   "udp/51820"           - WireGuard/AmneziaWG
#   "80,443"              - HTTP/HTTPS на обоих протоколах
#   "tcp/80,443"          - HTTP/HTTPS только TCP
#   "8000-8100"           - диапазон на обоих протоколах
#   "icmp"                - ICMP (ping)
# ============================================================
ALLOW_LIST=(
  "tcp/22"        # SSH (только TCP)
  "tcp/555"
  "udp/51820"         # AmneziaWG / WireGuard (UDP, но формат без протокола => TCP+UDP)
  "icmp"          # ICMP (ping)
)

trap 'rm -f "$RU_ZONE.tmp" "${RU_SET}_tmp" "${RU_SET}_restore.tmp" 2>/dev/null || true' EXIT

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
if fetch_ru_zone "$RU_ZONE_URL"; then
    mv -f "$RU_ZONE.tmp" "$RU_ZONE"
elif fetch_ru_zone "$RU_ZONE_FALLBACK_URL"; then
    mv -f "$RU_ZONE.tmp" "$RU_ZONE"
    echo "WARN: ipdeny недоступен - взял снимок RU-сетей из репозитория (может немного отставать от актуального)" >&2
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

    # 3a. ru.zone
    ru_loaded=0
    while IFS= read -r cidr; do
        cidr="${cidr%$'\r'}"
        case "$cidr" in
            ''|'#'*) continue ;;
        esac
        if [[ "$cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            echo "add $TMP_SET $cidr -exist"
            ru_loaded=$((ru_loaded + 1))
        else
            echo "WARN: некорректная запись в ru.zone: '$cidr' — пропуск" >&2
        fi
    done < "$RU_ZONE"

    # 3b. manual_addon_block.txt
    manual_loaded=0
    if [ -f "$MANUAL_ADDON_FILE" ]; then
        if [ ! -s "$MANUAL_ADDON_FILE" ]; then
            echo "INFO: файл $MANUAL_ADDON_FILE пуст — пропуск" >&2
        else
            while IFS= read -r line; do
                line="${line%$'\r'}"
                line="${line%%#*}"
                line="$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
                [ -z "$line" ] && continue

                if [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                    line="${line}/32"
                fi

                if [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
                    echo "add $TMP_SET $line -exist"
                    manual_loaded=$((manual_loaded + 1))
                else
                    echo "WARN: некорректная запись в manual_addon_block.txt: '$line' — пропуск" >&2
                fi
            done < "$MANUAL_ADDON_FILE"
        fi
    else
        echo "INFO: файл $MANUAL_ADDON_FILE не найден — используются только данные из ru.zone" >&2
    fi

    echo "$ru_loaded $manual_loaded" > "${RESTORE_FILE}.counts"
} > "$RESTORE_FILE"

read -r ru_loaded manual_loaded < "${RESTORE_FILE}.counts"
total_loaded=$((ru_loaded + manual_loaded))

if [ "$total_loaded" -eq 0 ]; then
    echo "ERROR: не удалось загрузить ни одной сети из $RU_ZONE и $MANUAL_ADDON_FILE" >&2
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

# --- 4a. RETURN для исключений (до блокировки) ---
# Разбирает запись ALLOW_LIST и для каждого протокола/порта добавляет
# RETURN в цепочку RU_CHAIN (и dport, и sport).
add_allow_rules() {
    local entry="$1"
    local proto ports p

    # ICMP
    if [ "$entry" = "icmp" ]; then
        iptables -A "$RU_CHAIN" -p icmp -j RETURN
        return 0
    fi

    # Есть ли явный протокол?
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
        # Без протокола => применяем и к TCP, и к UDP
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
            iptables -A "$RU_CHAIN" -p "$pr" --dport "$p" -j RETURN
            iptables -A "$RU_CHAIN" -p "$pr" --sport "$p" -j RETURN
        done
    done
}

for entry in "${ALLOW_LIST[@]}"; do
    add_allow_rules "$entry"
done

# Блокировка российских IP (dst — исходящие, src — входящие)
iptables -A "$RU_CHAIN" -m set --match-set "$RU_SET" dst -j REJECT --reject-with icmp-admin-prohibited
iptables -A "$RU_CHAIN" -m set --match-set "$RU_SET" src -j REJECT --reject-with icmp-admin-prohibited

# --- 5. Идемпотентная привязка цепочки к хукам ---
for hook in INPUT OUTPUT FORWARD; do
    while iptables -C "$hook" -j "$RU_CHAIN" 2>/dev/null; do
        iptables -D "$hook" -j "$RU_CHAIN"
    done
    iptables -I "$hook" 1 -j "$RU_CHAIN"
done

# --- 6. Идемпотентные ACCEPT-правила в INPUT/OUTPUT (верхний уровень) ---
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
            for hook in INPUT OUTPUT; do
                while iptables -C "$hook" -p "$pr" --dport "$p" -j ACCEPT 2>/dev/null; do
                    iptables -D "$hook" -p "$pr" --dport "$p" -j ACCEPT
                done
                iptables -I "$hook" 1 -p "$pr" --dport "$p" -j ACCEPT
            done
        done
    done
}

for entry in "${ALLOW_LIST[@]}"; do
    add_top_accept_rules "$entry"
done

echo ""
echo "INFO: применены исключения из ALLOW_LIST:"
for entry in "${ALLOW_LIST[@]}"; do
    echo "      - $entry"
done
echo "INFO: блокировка российских IP активирована (INPUT, OUTPUT, FORWARD)"
echo "INFO: всего сетей в ipset $RU_SET: $total_loaded (ru.zone: $ru_loaded, manual_addon_block.txt: $manual_loaded)"

exit 0
