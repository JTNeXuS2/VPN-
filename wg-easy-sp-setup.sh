#!/bin/sh

: '
# установка и сборка контейнера на awg ядре 3.1
curl -sSL https://raw.githubusercontent.com/JTNeXuS2/VPN-/refs/heads/main/wg-easy-sp-setup.sh | sh
'

###############################################
# Установка ядра AWG
###############################################
if lsmod | grep -q "^amneziawg"; then
    echo "== Модуль ядра amneziawg уже загружен, пропускаем установку =="
else
    echo "== Установка ядра AWG =="
: '
    sudo apt update -y && sudo apt install -y software-properties-common && sudo add-apt-repository ppa:amnezia/ppa -y && sudo apt update -y
    sudo apt install -y curl ipset resolvconf dkms linux-headers-$(uname -r) amneziawg-tools amneziawg-dkms
    sudo modprobe amneziawg && ! grep -q "^amneziawg$" /etc/modules && echo "amneziawg" | sudo tee -a /etc/modules
    sudo dkms status && sudo lsmod | grep amneziawg
'
    sudo apt update && sudo apt install -y software-properties-common python3-launchpadlib gnupg2 linux-headers-$(uname -r)
    # Main Rep
    timeout 10 sudo add-apt-repository ppa:amnezia/ppa -y
    # ALT Rep
    sudo mkdir -p /etc/apt/keyrings
    sudo curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x57290828" \
      | gpg --dearmor \
      | sudo tee /etc/apt/keyrings/amnezia-ppa.gpg >/dev/null

    sudo tee /etc/apt/sources.list.d/amnezia-ppa.sources >/dev/null <<'EOF'
Types: deb
URIs: https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu
Suites: noble
Components: main
Signed-By: /etc/apt/keyrings/amnezia-ppa.gpg
EOF

    sudo apt update
    apt-cache policy amneziawg
    sudo apt install -y amneziawg
    modinfo amneziawg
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
if [ -e /etc/amnezia/amneziawg/awg1.conf ]; then
    chmod 600 /etc/amnezia/amneziawg/awg1.conf
    systemctl start awg-quick@awg1
    sudo awg show awg1
fi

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
# Сборка wg-easy-sp с AmneziaWG 3.1
###############################################

WORKDIR="/root/wg-easy-sp-build"
IMAGE_NAME="wg-easy-sp-awg31:latest"

mkdir -p "$WORKDIR"
cd "$WORKDIR"

cat > Dockerfile <<'EOF'
FROM pavelrzn/wg-easy-sp:latest

# Устанавливаем инструменты сборки и Go
RUN apk add --no-cache \
    git \
    make \
    gcc \
    musl-dev \
    linux-headers \
    go \
    bash

# Собираем amneziawg-go v3.1.20260828
RUN cd /tmp && \
    git clone --depth 1 --branch v3.1.20260828 \
        https://github.com/amnezia-vpn/amneziawg-go.git && \
    cd amneziawg-go && \
    make && \
    make install && \
    cd / && \
    rm -rf /tmp/amneziawg-go

# Собираем amneziawg-tools v3.1.20260812
RUN cd /tmp && \
    git clone --depth 1 --branch v3.1.20260812 \
        https://github.com/amnezia-vpn/amneziawg-tools.git && \
    cd amneziawg-tools/src && \
    make && \
    make install PREFIX=/usr WITH_WGQUICK=yes && \
    cd / && \
    rm -rf /tmp/amneziawg-tools

# Проверка версий (сборка упадёт, если что-то не так)
RUN awg --version && which amneziawg-go awg awg-quick
EOF

echo "== Сборка образа $IMAGE_NAME =="
docker build -t "$IMAGE_NAME" .

echo "== Проверка версий внутри образа =="
docker run --rm --entrypoint /bin/sh "$IMAGE_NAME" -c "awg --version; which amneziawg-go awg awg-quick"

###############################################
# Запуск контейнера
###############################################

docker rm -f wg-easy 2>/dev/null || true

wg_host=$(wget -q -O - http://api.ipify.org)
wg_webport=51821
wg_listen=51820

sudo sysctl -w net.ipv4.ip_forward=1
sudo sysctl -w net.ipv4.conf.all.src_valid_mark=1

IMAGE_NAME="wg-easy-sp-awg31:latest"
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
  --volume /lib/modules:/lib/modules:ro \
  --volume ~/.wg-easy:/etc/wireguard \
  --cap-add NET_ADMIN \
  --cap-add SYS_MODULE \
  --health-cmd="/usr/bin/timeout 5s /bin/sh -c '/usr/bin/awg show | /bin/grep -q interface || exit 1'" \
  --health-interval=60s \
  --health-timeout=10s \
  --health-retries=3 \
  --restart unless-stopped \
  "$IMAGE_NAME"

clear
docker ps
echo " ================================ "
echo "== WEB адрес WG == http://$wg_host:$wg_webport"

echo "" # Проверить логи
sleep 3
docker logs wg-easy --tail 50

exit 0
