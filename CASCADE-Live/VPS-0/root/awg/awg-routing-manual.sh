#############################################
#### РУЧНОЙ ЗАВОРОТ ТРАФИКА (ТОЛЬКО ДЛЯ СПИСКА IP - НАИВЫСШИЙ ПРИОРИТЕТ)
# 1. Проверяем наличие файла со списком IP
if [ ! -f /root/awg/custom_ips.list ]; then
    echo "Ошибка: Файл /root/awg/custom_ips.list не найден!"
    exit 1
fi

# 2. Удаляем старые правила и таблицу
ip rule del table 200 2>/dev/null
ip route flush table 200 2>/dev/null
ip route del default table 200 2>/dev/null

: '
# 3. Создаем таблицу маршрутизации для клиентов и добавляем маршруты для каждого IP из списка
while IFS= read -r ip || [ -n "$ip" ]; do
    # Пропускаем пустые строки и комментарии
    [[ -z "$ip" || "$ip" =~ ^[[:space:]]*# ]] && continue
    # Очищаем пробелы
    ip=$(echo "$ip" | xargs)
    # Добавляем маршрут для конкретного IP
    ip route add "$ip" dev awg1 table 200 2>/dev/null
    echo "Добавлен маршрут для $ip"
done < /root/awg/custom_ips.list
'
# 3. Создаем таблицу маршрутизации для клиентов и добавляем маршруты для каждого IP из списка (с предварительной сортировкой)
while IFS= read -r ip; do
    # Добавляем маршрут для конкретного IP/подсети
    if ip route add "$ip" dev awg1 table 200 2>/dev/null; then
        echo "Добавлен маршрут для $ip"
    else
        echo "Маршрут для $ip уже существует или неверный формат" >&2
    fi
done < <(grep -E -v '^[[:space:]]*#|^[[:space:]]*$' /root/awg/custom_ips.list | xargs -n 1 | sort -V)

# 4. Добавляем правило с НАИВЫСШИМ ПРИОРИТЕТОМ (prio 1) для подсети клиентов
# Приоритет 1 выше, чем у стандартных правил (main=32766, default=32767)
ip rule add from 10.8.0.0/24 table 200 prio 1 2>/dev/null

# 5. Дополнительно добавляем правило для маркировки трафика по назначению (если нужно)
# Это гарантирует, что трафик к указанным IP будет обрабатываться первым
for ip in $(grep -v '^#' /root/awg/custom_ips.list | grep -v '^[[:space:]]*$' | xargs); do
    # Создаем правило для трафика, идущего к этим IP (для исходящих соединений)
    ip rule add to "$ip" table 200 prio 2 2>/dev/null
done

# 6. Включаем маскарадинг для трафика, уходящего в туннель awg1
iptables -t nat -A POSTROUTING -o awg1 -j MASQUERADE
iptables -A FORWARD -i wg0 -o awg1 -j ACCEPT
iptables -A FORWARD -i awg1 -o wg0 -m state --state RELATED,ESTABLISHED -j ACCEPT

# 7. Для Docker - вставляем правила в начало цепочки FORWARD (наивысший приоритет)
iptables -I FORWARD 1 -i wg0 -o awg1 -j ACCEPT
iptables -I FORWARD 1 -i awg1 -o wg0 -m state --state RELATED,ESTABLISHED -j ACCEPT

# 8. FIX MTU
iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -o awg1 -j TCPMSS --clamp-mss-to-pmtu

# 9. Ограничиваем размер TCP-пакетов для трафика, идущего от клиентов wg-easy в туннель AmneziaWG
iptables -t mangle -A FORWARD -i wg0 -o awg1 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
# Ограничиваем размер TCP-пакетов для обратного трафика из AmneziaWG к клиентам
iptables -t mangle -A FORWARD -i awg1 -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240

# 10. Включаем IP-форвардинг
sysctl -w net.ipv4.ip_forward=1
sysctl -w net.ipv4.conf.awg1.rp_filter=2
sysctl -w net.ipv4.conf.wg0.rp_filter=2
ip route flush cache

: '
# 11. Показываем текущие правила маршрутизации для проверки
echo "=== Текущие правила маршрутизации (приоритеты): ==="
ip rule show | grep -E "(200|from 10.8.0.0/24)"
'

echo ""
echo "=== Настройка awg-routing-manual.sh завершена. Трафик завернут ТОЛЬКО для IP из списка с НАИВЫСШИМ ПРИОРИТЕТОМ! ==="
