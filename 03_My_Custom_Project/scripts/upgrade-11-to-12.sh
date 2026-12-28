#!/usr/bin/env bash
set -Eeuo pipefail

BACKUP_DIR="/root/upgrade-11-to-12-backup-$(date +%Y%m%d-%H%M%S)"
LOG_FILE="/root/upgrade-11-to-12-$(date +%Y%m%d-%H%M%S).log"

# Сохраняем локальные конфиги без зависания на вопросах dpkg и ucf (rsyslog, sshd_config и др.)
export DEBIAN_FRONTEND=noninteractive
export UCF_FORCE_CONFFOLD=1
APT_OPTS=(
  -o Dpkg::Options::="--force-confdef"
  -o Dpkg::Options::="--force-confold"
)

# Пакеты BSP и загрузки ophub, которые нельзя обновлять автоматически
HOLD_LIST=(
  armbian-bsp-cli-odroidn2-current
  initramfs-tools
  initramfs-tools-core
  u-boot-tools
)

touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

trap 'echo "[ERR] Остановка на строке $LINENO (код $?). Лог: $LOG_FILE"' ERR

log() {
  printf '\n=== %s ===\n' "$1"
}

die() {
  printf '[ERR] %s\n' "$1" >&2
  exit 1
}

fix_dns() {
  if getent ahosts deb.debian.org >/dev/null 2>&1; then
    echo "[OK] DNS работает (deb.debian.org разрешается)."
    return 0
  fi

  echo "[!] DNS не отвечает. Проверяю доступность 8.8.8.8..."
  if ! ping -c 2 -W 3 8.8.8.8 >/dev/null 2>&1; then
    echo "[!] Нет ответа от 8.8.8.8. Пробую перезапустить NetworkManager..."
    systemctl restart NetworkManager 2>/dev/null || true
    sleep 3
  fi

  if ! ping -c 2 -W 3 8.8.8.8 >/dev/null 2>&1; then
    die "Нет связи даже по IP (8.8.8.8). Проверьте кабель/Wi-Fi и маршрут (ip route)."
  fi

  if [ -L /etc/resolv.conf ]; then
    echo "[!] /etc/resolv.conf оказался ссылкой: $(ls -l /etc/resolv.conf)"
    rm -f /etc/resolv.conf
  fi

  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
  chmod 644 /etc/resolv.conf

  if ! getent ahosts deb.debian.org >/dev/null 2>&1; then
    die "DNS всё ещё не разрешает deb.debian.org после записи статического /etc/resolv.conf."
  fi

  echo "[OK] DNS восстановлен через статический /etc/resolv.conf."
}

# 0. Проверки перед стартом
log "0/8 Проверки перед запуском"
if [ "$(id -u)" -ne 0 ]; then
  die "Запустите скрипт от имени root."
fi

ROOT_FREE_MB="$(df -Pm / | awk 'NR==2 {print $4}')"
BOOT_FREE_MB="$(df -Pm /boot | awk 'NR==2 {print $4}')"
echo "Свободно на /: ${ROOT_FREE_MB} МБ | на /boot: ${BOOT_FREE_MB} МБ"
echo "Текущее ядро: $(uname -r)"

if [ "$ROOT_FREE_MB" -lt 2048 ]; then
  die "На корневом разделе (/) свободно менее 2048 МБ."
fi

# 1. Резервная копия конфигов и текущего состояния
log "1/8 Резервная копия в ${BACKUP_DIR}"
mkdir -p "$BACKUP_DIR"
cp -a /etc/apt/sources.list "$BACKUP_DIR/" 2>/dev/null || true
cp -a /etc/apt/sources.list.d "$BACKUP_DIR/" 2>/dev/null || true
ls -la /etc/resolv.conf > "$BACKUP_DIR/resolv.conf.meta" 2>/dev/null || true
cp -L /etc/resolv.conf "$BACKUP_DIR/resolv.conf.bak" 2>/dev/null || true
apt-mark showhold > "$BACKUP_DIR/holds.before" 2>/dev/null || true
ls -la /boot > "$BACKUP_DIR/boot.ls.before" 2>/dev/null || true
echo "[OK] Бэкап создан."

# 2. Защита загрузочных и BSP-пакетов через hold
log "2/8 Удержание пакетов загрузки и BSP (hold)"
for pkg in "${HOLD_LIST[@]}"; do
  if dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -qE '^install '; then
    apt-mark hold "$pkg" >/dev/null
  fi
done
echo "Активный hold:"
apt-mark showhold || true

# 3. Проверка и восстановление DNS
log "3/8 Проверка сети и DNS"
fix_dns

# 4. Переключение APT на bookworm и non-free-firmware
log "4/8 Настройка репозиториев APT (bookworm + non-free-firmware)"
SOURCE_FILES=()
[ -f /etc/apt/sources.list ] && SOURCE_FILES+=("/etc/apt/sources.list")
for f in /etc/apt/sources.list.d/*.list; do
  [ -f "$f" ] && SOURCE_FILES+=("$f")
done

if [ "${#SOURCE_FILES[@]}" -eq 0 ]; then
  die "Не найдены файлы источников APT (/etc/apt/sources.list или *.list)."
fi

if compgen -G "/etc/apt/sources.list.d/*.sources" >/dev/null; then
  echo "[!] Найдены файлы *.sources (формат deb822) — проверьте их вручную."
fi

for f in "${SOURCE_FILES[@]}"; do
  sed -i -E '/^[[:space:]]*deb(-src)?[[:space:]]/ s/\bbullseye\b/bookworm/g' "$f"
  sed -i -E '/^[[:space:]]*deb(-src)?[[:space:]]/{/non-free-firmware/! s/([[:space:]])non-free([[:space:]]|$)/\1non-free non-free-firmware\2/}' "$f"
done

echo "Активные строки APT:"
grep -rnE '^[[:space:]]*deb(-src)?[[:space:]]' "${SOURCE_FILES[@]}" || true

if grep -rnE '^[[:space:]]*deb(-src)?[[:space:]].*\bbullseye\b' "${SOURCE_FILES[@]}" >/dev/null 2>&1; then
  die "В источниках всё ещё остался bullseye. Проверьте файлы вручную."
fi

if ! apt-get update; then
  die "apt-get update завершился с ошибкой (проверьте сторонние репо на 404/GPG)."
fi

# 5. Донастройка застрявших пакетов и merged-/usr
log "5/8 Восстановление dpkg и проверка объединённого /usr"
dpkg "${APT_OPTS[@]}" --configure -a
apt-get "${APT_OPTS[@]}" -f install -y

if [ ! -L /bin ] || [ ! -L /lib ] || [ ! -L /sbin ]; then
  echo "[!] /usr не объединён — устанавливаю usrmerge (требование Debian 12)..."
  apt-get "${APT_OPTS[@]}" install -y usrmerge
fi

# 6. Двухэтапное обновление с проверкой опасных удалений
log "6/8 Этап 1: apt-get upgrade --without-new-pkgs"
apt-get "${APT_OPTS[@]}" upgrade --without-new-pkgs -y

log "6/8 Этап 2: Симуляция apt-get full-upgrade"
SIM_OUT="$(apt-get -s full-upgrade)"
printf '%s\n' "$SIM_OUT" | grep -E '^(Remv |The following|[0-9]+ upgraded)' || true

BAD_REMOVALS="$(printf '%s\n' "$SIM_OUT" | awk '/^Remv /{print $2}' | grep -E '^(armbian-bsp-|linux-image-|u-boot-|network-manager|openssh-server|systemd(:|$)|libc6(:|$))' || true)"
if [ -n "$BAD_REMOVALS" ]; then
  echo "[STOP] full-upgrade собирается удалить критичные пакеты:"
  printf '  - %s\n' $BAD_REMOVALS
  die "Операция отменена. Проверьте вручную: apt-get -s full-upgrade"
fi

printf '\nВыполнить apt-get full-upgrade? (autoremove НЕ запускается) [y/N]: '
read -r ANSWER
if [[ ! "$ANSWER" =~ ^[Yy]$ ]]; then
  echo "Остановлено пользователем до full-upgrade. Лог: $LOG_FILE"
  exit 0
fi

apt-get "${APT_OPTS[@]}" full-upgrade -y

# 7. Повторная проверка DNS (systemd мог снова положить битую ссылку)
log "7/8 Повторная проверка DNS после обновления"
fix_dns

# 8. Итоговая проверка без перезагрузки
log "8/8 Итоговая диагностика (до перезагрузки)"
echo "--- dpkg --audit (в норме пусто) ---"
AUDIT="$(dpkg --audit)"
if [ -n "$AUDIT" ]; then
  printf '%s\n' "$AUDIT"
  echo "[!] Есть незавершённые пакеты — НЕ перезагружайте до устранения!"
else
  echo "[OK] dpkg --audit пуст."
fi

echo "--- Версии компонентов (признаки Debian 12) ---"
printf 'python3: %s (ожидается 3.11.x)\n' "$(python3 -V 2>&1 || echo 'не найден')"
printf 'apt:     %s (ожидается 2.6.x)\n' "$(apt --version 2>&1 | head -n1)"
printf 'openssl: %s (ожидается 3.0.x)\n' "$(openssl version 2>&1)"
printf 'bash:    %s (ожидается 5.2.x)\n' "$(bash --version | head -n1)"
dpkg-query -W -f='${Package}: ${Version}\n' libc6 systemd base-files 2>/dev/null || true

DEB11_COUNT="$(dpkg -l | awk '$1 == "ii" && $3 ~ /deb11/' | wc -l)"
DEB12_COUNT="$(dpkg -l | awk '$1 == "ii" && $3 ~ /deb12/' | wc -l)"
echo "--- Пакеты: deb11=${DEB11_COUNT} | deb12=${DEB12_COUNT} ---"
if [ "$DEB11_COUNT" -gt 0 ]; then
  echo "Оставшиеся deb11 (base-files и u-boot-tools ожидаемы):"
  dpkg -l | awk '$1 == "ii" && $3 ~ /deb11/ {printf "  %s (%s)\n", $2, $3}'
fi

echo "--- Удержанные / необновлённые пакеты ---"
apt list --upgradable 2>/dev/null || true

echo "--- Проверка /boot (схема ophub) ---"
for item in uEnv.txt armbianEnv.txt zImage Image uInitrd dtb; do
  [ -e "/boot/$item" ] && echo "  [OK] /boot/$item"
done
if compgen -G "/boot/vmlinuz-*" >/dev/null; then
  echo "  [OK] ядро: $(printf '%s ' /boot/vmlinuz-*)"
fi

if [ ! -e /boot/uInitrd ] || { [ ! -e /boot/zImage ] && ! compgen -G "/boot/vmlinuz-*" >/dev/null && [ ! -e /boot/Image ]; }; then
  echo "[!] ВНИМАНИЕ: в /boot не найден uInitrd или образ ядра — НЕ перезагружайте!"
fi

echo ""
echo "Готово. Лог: $LOG_FILE | Бэкап: $BACKUP_DIR"
echo "Дальше вручную:"
echo "  1. Если ошибок нет — выполните: reboot"
echo "  2. После старта проверьте: uname -r && ping -c 2 deb.debian.org && dpkg -l libc6 systemd"
echo "  3. 'apt autoremove' запускайте ТОЛЬКО после удачной перезагрузки (следите за xfce4-datetime-plugin)."
echo "  4. Если /etc/os-release остался 'bullseye' из-за base-files Armbian — для сторонних репо (Docker) указывайте 'bookworm' явно."
