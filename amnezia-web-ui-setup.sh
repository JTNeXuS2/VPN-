#!/bin/bash

### ########################################
# предварительно копируем ранее сохраненные настройки в root\amnezia-backup дописав правильные public_ip и endpoint в web_config.json

### ########################################
# Установим докер (если ещё не установлен)
### ########################################
if command -v docker >/dev/null 2>&1; then
  echo "== Docker уже установлен, пропускаем установку =="
else
  echo "== Установка Docker =="
  curl -sSL https://get.docker.com | sh
fi

### ########################################
# 2. Очистка старых контейнеров и обновление
### ########################################
echo "== Очистка старых контейнеров =="

docker stop amnezia-web-ui 2>/dev/null || true
docker rm amnezia-web-ui 2>/dev/null || true
docker pull alexishw/amneziawg-web-ui:master

### ########################################
# 3. Параметры запуска
### ########################################
clear
echo ""
read -p " [#] Введите имя пользователя WEB панели (по умолчанию admin): " WEB_USER < /dev/tty
WEB_USER=${WEB_USER:-admin}
echo ""
read -p " [#] Введите пароль WEB панели: " WEB_PASSWORD < /dev/tty

# Получение внешнего IP сервера
wg_host=$(wget -4 -q -O - http://icanhazip.com)

# Порты
WEB_PORT=5000
WG_PORT=51820

### ########################################
# 4. Запуск контейнера с AmneziaWG Web UI
### ########################################
echo "== Запуск контейнера alexishw/amneziawg-web-ui:master =="

docker run -d \
  --name=amnezia-web-ui \
  --cap-add=NET_ADMIN \
  --cap-add=SYS_MODULE \
  --sysctl net.ipv4.ip_forward=1 \
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \
  --device /dev/net/tun \
  --restart unless-stopped \
  -p $WG_PORT:51820/udp \
  -p $WEB_PORT:8080/tcp \
  -e NGINX_PORT=8080 \
  -e NGINX_USER="$WEB_USER" \
  -e NGINX_PASSWORD="$WEB_PASSWORD" \
  -e AUTO_START_SERVERS=true \
  -e DEFAULT_MTU=1420 \
  -e DEFAULT_SUBNET="10.0.0.0/24" \
  -e DEFAULT_DNS="9.9.9.9,1.1.1.1" \
  -e DEFAULT_ALLOWED_IPS="0.0.0.0/1,128.0.0.0/1,::/1,8000::/1" \
  -v amnezia-data:/etc/amnezia \
  alexishw/amneziawg-web-ui:master

# сохранить настройки контейнера
#docker cp amnezia-web-ui:/etc/amnezia ./amnezia-backup/
# Восстановить из резервной копии обратно в контейнер
docker cp ./amnezia-backup/. amnezia-web-ui:/etc/amnezia/
# Перезапустить контейнер, чтобы применить конфигурацию
docker restart amnezia-web-ui


echo ""
echo "== Проверка запущенных контейнеров =="
docker ps

echo ""
echo "=========================================="
echo " Веб-панель AmneziaWG"
echo "=========================================="
echo " Адрес:  http://$wg_host:$WEB_PORT"
echo " Логин:  $WEB_USER"
echo " Пароль: $WEB_PASSWORD"
echo "=========================================="
