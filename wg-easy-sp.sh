#!/bin/sh

: '
# установка
curl -sSL https://raw.githubusercontent.com/JTNeXuS2/VPN-/refs/heads/main/amnezia-web-ui-setup.sh | sh
'

###############################################
# Установка ядра AWG
###############################################
if lsmod | grep -q "^amneziawg"; then
    echo "== Модуль ядра amneziawg уже загружен, пропускаем установку =="
else
    echo "== Установка ядра AWG =="
    sudo apt update -y && sudo apt install -y software-properties-common && sudo add-apt-repository ppa:amnezia/ppa -y && sudo apt update -y
    sudo apt install -y curl ipset resolvconf dkms linux-headers-$(uname -r) amneziawg-tools amneziawg-dkms
    sudo modprobe amneziawg && ! grep -q "^amneziawg$" /etc/modules && echo "amneziawg" | sudo tee -a /etc/modules
    sudo dkms status && sudo lsmod | grep amneziawg
fi

if command -v htpasswd >/dev/null 2>&1; then
    echo "== apache2-utils уже установлен =="
else
    echo "== Установка apache2-utils =="
    sudo apt install -y apache2-utils
fi

###############################################
# Проверить и запустить awg туннель VPS_0 -> VPS_N
systemctl stop awg-quick@awg1
chmod 600 /etc/amnezia/amneziawg/awg1.conf
systemctl start awg-quick@awg1
sudo awg show awg1

if [ ! -L /root/awg/awg1_link.conf ]; then
    ln -s /etc/amnezia/amneziawg/awg1.conf /root/awg/awg1_link.conf
fi

echo "=== Проверка туннеля ==="
if curl -s --interface awg1 --max-time 5 -o /dev/null -w "%{http_code}" https://google.com 2>/dev/null | grep -q "200\|301\|302"; then
    echo "✓ Туннель работает"
else
    echo "✗ Туннель не работает, пробуем microsoft.com..."
    if curl -s --interface awg1 --max-time 5 -o /dev/null -w "%{http_code}" https://microsoft.com 2>/dev/null | grep -q "200\|301\|302"; then
        echo "✓ Туннель работает"
    else
        echo "✗ Туннель НЕ РАБОТАЕТ! требуется проверить клиентский конфиг или модуль ядра"
    fi
fi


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
# Проверить логи
docker logs wg-easy --tail 50
echo ""
echo "== WEB адрес WG == http://$wg_host:$wg_webport"

exit 0
