
#!/bin/bash
#check_wifi.sh - проверка подключения wi-fi
# Проверяем, есть ли активное Wi-Fi подключение (любое)
if ! /usr/bin/nmcli -t -f TYPE,STATE device | grep -q "^wifi:connected$"; then
    /usr/sbin/rfkill unblock wifi
    /usr/bin/nmcli radio wifi on
    sleep 3
    # Просто просим NetworkManager подключить любую доступную сохранённую сеть
    /usr/bin/nmcli device connect wlan0
fi
