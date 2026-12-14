#!/bin/bash

####################################################################################
### отправить определенные адреса клиентов через каскад
# ─── Предварительная очистка
ip rule show | grep 'lookup 100' | awk -F: '{print $1}' | tr -d ' ' | xargs -r -n1 sudo ip rule del priority
ip route flush table 100
# ─── принудительно направлять в awg1
ip route add default dev awg1 table 100
ip rule add from 10.8.0.19 lookup 100 priority 100
ip rule add from 10.8.0.48 lookup 100 priority 100
ip rule add from 10.8.0.50 lookup 100 priority 100
ip rule add from 10.8.0.52 lookup 100 priority 100

#sudo ip rule add from 10.8.0.2 lookup 101 priority 101
#sudo ip rule del from 10.8.0.2 lookup 101 priority 101
