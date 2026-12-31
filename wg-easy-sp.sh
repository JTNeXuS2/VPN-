#!/bin/sh

: '
# установка
curl -sSL https://raw.githubusercontent.com/JTNeXuS2/VPN-/refs/heads/main/wg-easy-sp.sh | sh
'

###############################################
# Установка Docker
###############################################
if command -v docker >/dev/null 2>&1; then
    echo "== Docker уже установлен, пропускаем установку =="
else
    echo "== Установка Docker =="
    curl -sSL https://get.docker.com | sh
fi
sudo usermod -aG docker $(whoami)

###############################################
# Остановка и удаление старого wg-easy
###############################################
docker rm -f wg-easy wg-easy-sp 2>/dev/null || true

###############################################
# Загрузка образа wg-easy-sp
###############################################
docker pull pavelrzn/wg-easy-sp:latest

echo ""

wg_host=$(wget -q -O - http://api.ipify.org)
wg_webport=51821
wg_listen=51820

###############################################
# Настройка параметров ядра хоста
###############################################
echo "== Настройка параметров ядра хоста =="
sudo sysctl -w net.ipv4.ip_forward=1
sudo sysctl -w net.ipv4.conf.all.src_valid_mark=1

###############################################
# Запуск wg-easy-sp с пользовательским healthcheck
# Ключевой момент: healthcheck использует awg show вместо wg show
###############################################
docker run --detach \
  --name wg-easy \
  --network host \
  --env WG_HOST=$wg_host \
  --env PORT=$wg_webport \
  --env WG_PORT=$wg_listen \
  --env INSECURE=true \
  --env WG_ALLOWED_IPS="0.0.0.0/0, ::/0" \
  --env WG_DEFAULT_DNS="9.9.9.9,1.1.1.1,8.8.8.8" \
  --env WG_MTU=1280 \
  --env WG_PERSISTENT_KEEPALIVE=25 \
  --env EXPERIMENTAL_AWG=true \
  --env OVERRIDE_AUTO_AWG=awg \
  --volume ~/.wg-easy:/etc/wireguard \
  --cap-add NET_ADMIN \
  --cap-add SYS_MODULE \
  --health-cmd="/usr/bin/timeout 5s /bin/sh -c '/usr/bin/awg show | /bin/grep -q interface || exit 1'" \
  --health-interval=60s \
  --health-timeout=10s \
  --health-retries=3 \
  --restart unless-stopped \
  pavelrzn/wg-easy-sp:latest

clear
docker ps
echo " ================================ "
echo "== WEB адрес WG == http://$wg_host:$wg_webport"
# Проверить логи
sleep 3
echo ""
docker logs wg-easy --tail 50

exit 0
