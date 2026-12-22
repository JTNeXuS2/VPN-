Установка и настройка каскада VPS с маршрутизацией по списку  
Весь трафик клиентов обрабатывается на VPS_0 с заворотом по доменам/ип адресам на зарубежную VPC_N тех адресов которые не смогла открыть первая VPS.
разблокировка строиться из принципа что сервера располагаются в незаблокированных зонах-датацентрах.
по желанию на VPS_0 интегрируется zapret/zator/z4r или прочее.

######################################################
###   VPS-N - выходаная, зарубежная, выступает сервером для VPS_0
######################################################
```
# для упрощения пользуемся простой веб панелью AWG alexishw/amneziawg-web-ui
# в ней создаем конфиг для входных VPS_0
curl -sSL https://raw.githubusercontent.com/JTNeXuS2/VPN-/refs/heads/main/amnezia-web-ui-setup.sh | sh

#Воизбежания блокировок по ип адресам лучше запретить все подключения кроме каскадов к RU адресам (awg-routing-block_ru_zone.sh)
mkdir -p /root/awg && curl -fsSL https://raw.githubusercontent.com/JTNeXuS2/VPN-/refs/heads/main/CASCADE-Live/VPS-N/root/awg/awg-routing-block_ru_zone.sh -o /root/awg/awg-routing-block_ru_zone.sh && chmod +x /root/awg/awg-routing-block_ru_zone.sh && bash /root/awg/awg-routing-block_ru_zone.sh

```

######################################################
###   VPS-0 - Входная точка
######################################################
```
# Для Каскада требуется положить клиентский конфиг от VPS_N в /etc/amnezia/amneziawg/awg1.conf
# установим WG-Easy обязательно в режиме HOST чтобы в дальнейшем можно было маршрутизировать трафик.
curl -sSL https://raw.githubusercontent.com/JTNeXuS2/VPN-/refs/heads/main/wg0-cascade_VPS_0.sh | sh

#  Включить маршрутизацию средствами VPS_0
bash /root/awg/awg-routing-custom.sh
```

######################################################
###   VPS-0 - MTProxy Telegramm Docker
######################################################
```
# 1. Очистка старых контейнеров
docker stop tg-ws-proxy tg-ws-proxy-2 2>/dev/null
docker rm tg-ws-proxy tg-ws-proxy-2 2>/dev/null
docker pull valnesfjord/tg-ws-proxy-rs:latest

# Запуск первого контейнера внешний порт 1443
docker run -d \
  --name tg-ws-proxy \
  -p 1443:1443 \
  -e TG_SECRET="ddHEX" \
  --restart always \
  valnesfjord/tg-ws-proxy-rs
```

################### (Опционально) ###################
```
# Запуск второго контейнера порт 1445
docker run -d \
  --name tg-ws-proxy-2 \
  -p 1445:1443 \
  -e TG_SECRET="ddHEX" \
  --restart always \
  valnesfjord/tg-ws-proxy-rs
```
