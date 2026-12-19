#!/bin/sh

###############################################
# Установка ядра AWG
###############################################
# Установка ядра AWG (если ещё не установлен)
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
# Проверить и запустить awg тунель VPS_0 -> VPS_N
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
        echo "✗ Туннель НЕ РАБОТАЕТ! требуеться проверить клиентский конфиг или модуль ядра"
        echo "   ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^"
    fi
fi
###############################################

### ########################################
# Установим докер (если ещё не установлен)
### ########################################
if command -v docker >/dev/null 2>&1; then
  echo "== Docker уже установлен, пропускаем установку =="
else
  echo "== Установка Docker =="
  curl -sSL https://get.docker.com | sh
fi
sudo usermod -aG docker $(whoami)


### ########################################
# Установим/обновим Wireguard
### ########################################
docker stop wg-easy | echo == Stop wg-easy ==
docker rm wg-easy | echo == Remove wg-easy ==
docker pull ghcr.io/wg-easy/wg-easy | echo == Update wg-easy ==

### ########################################
# параметры запуска Wireguard
### ########################################
clear
# restore
docker cp ./wg-easy-backup/. wg-easy:/etc/wireguard

echo ""
read -p " [#] Введите пароль WEB панели: " WEB_PASSWORD < /dev/tty

wg_host=$(wget -q -O - http://api.ipify.org)
wg_webport=51821
wg_listen=51820
wg_PASSWORD=$WEB_PASSWORD
wg_pass=$(htpasswd -nbB admin $wg_PASSWORD)
wg_pass=${wg_pass#*:}

### ########################################
# Настройка sysctl на самом хосте (ОБЯЗАТЕЛЬНО для host-режима)
### ########################################
echo "== Настройка параметров ядра хоста =="
sudo sysctl -w net.ipv4.ip_forward=1
sudo sysctl -w net.ipv4.conf.all.src_valid_mark=1

### ########################################
# запуск WG0 в режиме HOST, паблик порты убраны из запуска
### ########################################
docker run --detach \
  --name wg-easy \
  --network host \
  --env WG_HOST=$wg_host \
  --env PASSWORD_HASH=$wg_pass \
  --env PORT=$wg_webport \
  --env WG_CONFIG_PORT=$wg_listen \
  --env WG_PORT=$wg_listen \
  --env WG_ALLOWED_IPS="0.0.0.0/0, ::/0" \
  --env WG_DEFAULT_DNS="9.9.9.9,1.1.1.1,8.8.8.8" \
  --env WG_MTU=1280 \
  --env WG_PERSISTENT_KEEPALIVE=25 \
  --volume ~/.wg-easy:/etc/wireguard \
  --cap-add NET_ADMIN \
  --cap-add SYS_MODULE \
  --restart unless-stopped \
  ghcr.io/wg-easy/wg-easy

clear
docker ps
echo ""
echo ""
echo "== WEB адрес WG == http://$wg_host:$wg_webport"
echo "== Web Password == $WEB_PASSWORD"
echo "== Web PASSWORD_HASH == $wg_pass"

# backup
rm -rf ./wg-easy-backup && docker cp wg-easy:/etc/wireguard ./wg-easy-backup/

### ########################################
# разрешим трафик
# Автоматически находим имя основного интерфейса с доступом в интернет
: '
MAIN_INTF=$(ip route | grep default | awk '{print $5}' | head -n1)

sudo iptables -t nat -A POSTROUTING -o "$MAIN_INTF" -j MASQUERADE
sudo iptables -A FORWARD -i awg1 -j ACCEPT
sudo iptables -A FORWARD -o awg1 -j ACCEPT
'

### ########################################
# сохраним sysctl 
### ########################################
sudo mkdir -p /etc/sysctl.d
cat <<EOF | sudo tee /etc/sysctl.d/99-wireguard-forward.conf
net.ipv4.ip_forward=1
net.ipv4.conf.all.src_valid_mark=1
EOF

exit 0
