#!/usr/bin/env bash
set -Eeuo pipefail

trap 'printf "[ERR] Ошибка на строке %s (код %s)\n" "$LINENO" "$?" >&2' ERR

if [ "$(id -u)" -ne 0 ]; then
  echo "[ERR] Запустите скрипт от имени root." >&2
  exit 1
fi

echo "=== 1/6 Проверка и установка утилит ФС ==="
NEED_PKGS=()
command -v fsck.exfat    >/dev/null 2>&1 || NEED_PKGS+=(exfatprogs)
command -v fsck.vfat     >/dev/null 2>&1 || NEED_PKGS+=(dosfstools)
command -v mount.ntfs-3g >/dev/null 2>&1 || NEED_PKGS+=(ntfs-3g)
command -v e2fsck        >/dev/null 2>&1 || NEED_PKGS+=(e2fsprogs)

if [ "${#NEED_PKGS[@]}" -gt 0 ]; then
  echo "Устанавливаю: ${NEED_PKGS[*]}"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${NEED_PKGS[@]}"
else
  echo "[OK] Все нужные утилиты уже установлены."
fi

echo "=== 2/6 Создание /usr/local/bin/usb-mount.sh ==="
cat <<'USB_MOUNT_EOF' > /usr/local/bin/usb-mount.sh
#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

ACTION="${1:-}"
DEV="${2:-}"
DEV_PATH="/dev/${DEV}"
BASE_DIR="/mnt/usb"
STATE_DIR="/run/usb-mount"

# 0 — быстрое монтирование (оптимально для фильмов и HDD)
# 1 — добавить опцию sync (запись сразу на диск, но сильно медленнее)
FORCE_SYNC=0

log() {
  logger -t usb-mount "$1"
}

sanitize_name() {
  local raw="$1"
  raw="${raw//\//_}"
  raw="$(printf '%s' "$raw" | tr -d '\000-\037')"
  raw="$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  if [ -z "$raw" ] || [ "$raw" = "." ] || [ "$raw" = ".." ]; then
    raw=""
  fi
  printf '%s' "$raw"
}

mount_with_ro_fallback() {
  local fstype="$1" opts="$2" dev_path="$3" mnt="$4" ro_opts
  local -a mount_cmd

  if [ "$fstype" = "ntfs" ] && command -v mount.ntfs-3g >/dev/null 2>&1; then
    mount_cmd=(mount -t ntfs-3g)
  else
    mount_cmd=(mount)
  fi

  if "${mount_cmd[@]}" -o "$opts" "$dev_path" "$mnt"; then
    return 0
  fi

  ro_opts="ro,$(printf '%s' "$opts" | sed -E 's/(^|,)errors=remount-ro(,|$)/,/g; s/,,+/,/g; s/^,//; s/,$//')"
  log "RW mount failed for ${dev_path} (${fstype}), retrying read-only (${ro_opts})"
  "${mount_cmd[@]}" -o "$ro_opts" "$dev_path" "$mnt"
}

unmount_target() {
  local mnt="$1"
  if findmnt -rn -M "$mnt" >/dev/null 2>&1; then
    if [ -b "$DEV_PATH" ]; then
      timeout 5 umount "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null || true
    else
      umount -l "$mnt" 2>/dev/null || true
    fi
  fi
  case "$mnt" in
    "${BASE_DIR}/"*) rmdir "$mnt" 2>/dev/null || true ;;
  esac
  log "Unmounted ${DEV_PATH} from ${mnt}"
}

do_add() {
  [ -b "$DEV_PATH" ] || exit 0

  if findmnt -rn --source "$DEV_PATH" >/dev/null 2>&1; then
    exit 0
  fi

  local fstype label uuid name mnt opts
  fstype="$(blkid -s TYPE -o value "$DEV_PATH" 2>/dev/null || true)"
  [ -n "$fstype" ] || exit 0

  label="$(blkid -s LABEL -o value "$DEV_PATH" 2>/dev/null || true)"
  uuid="$(blkid -s UUID -o value "$DEV_PATH" 2>/dev/null || true)"

  name="$(sanitize_name "$label")"
  if [ -z "$name" ]; then
    if [ -n "$uuid" ]; then
      name="usb-${uuid}"
    else
      name="$DEV"
    fi
  fi

  mnt="${BASE_DIR}/${name}"
  if findmnt -rn -M "$mnt" >/dev/null 2>&1; then
    if [ -n "$uuid" ]; then
      mnt="${BASE_DIR}/${name}-${uuid}"
    else
      mnt="${BASE_DIR}/${name}-${DEV}"
    fi
  fi

  mkdir -p "$mnt" "$STATE_DIR"

  case "$fstype" in
    exfat)
      command -v fsck.exfat >/dev/null 2>&1 && fsck.exfat -p "$DEV_PATH" >/dev/null 2>&1 || true
      opts="noatime,errors=remount-ro,iocharset=utf8,umask=000"
      ;;
    vfat)
      command -v fsck.vfat >/dev/null 2>&1 && fsck.vfat -a "$DEV_PATH" >/dev/null 2>&1 || true
      opts="noatime,errors=remount-ro,utf8,flush,umask=000"
      ;;
    ntfs)
      opts="noatime,umask=000"
      ;;
    ext4|ext3|ext2)
      command -v e2fsck >/dev/null 2>&1 && e2fsck -p "$DEV_PATH" >/dev/null 2>&1 || true
      opts="noatime,errors=remount-ro"
      ;;
    *)
      opts="noatime"
      ;;
  esac

  if [ "$FORCE_SYNC" -eq 1 ]; then
    opts="${opts},sync"
  fi

  if ! mount_with_ro_fallback "$fstype" "$opts" "$DEV_PATH" "$mnt"; then
    rmdir "$mnt" 2>/dev/null || true
    log "Failed to mount ${DEV_PATH} (${fstype})"
    exit 1
  fi

  printf '%s\n' "$mnt" > "${STATE_DIR}/${DEV}.mnt"
  log "Mounted ${DEV_PATH} (${fstype}) -> ${mnt}"
}

do_remove() {
  local state_file="${STATE_DIR}/${DEV}.mnt"
  local src target mnt

  if [ -f "$state_file" ]; then
    IFS= read -r mnt < "$state_file" || mnt=""
    rm -f "$state_file"
    [ -n "$mnt" ] && unmount_target "$mnt"
  fi

  while IFS=' ' read -r src target; do
    if [ "$src" = "$DEV_PATH" ]; then
      mnt="$(printf '%b' "$target")"
      unmount_target "$mnt"
    fi
  done < <(findmnt -rn -o SOURCE,TARGET 2>/dev/null || true)
}

[ -n "$DEV" ] || exit 1

case "$ACTION" in
  add) do_add ;;
  remove) do_remove ;;
  *) exit 1 ;;
esac
USB_MOUNT_EOF

chmod 755 /usr/local/bin/usb-mount.sh
bash -n /usr/local/bin/usb-mount.sh
echo "[OK] usb-mount.sh создан и проверен."

echo "=== 3/6 Создание /etc/systemd/system/usb-mount@.service ==="
cat <<'SERVICE_EOF' > /etc/systemd/system/usb-mount@.service
[Unit]
Description=Automount USB partition %I
BindsTo=dev-%i.device
After=dev-%i.device

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=60
TimeoutStopSec=15
ExecStart=/usr/local/bin/usb-mount.sh add %i
ExecStop=/usr/local/bin/usb-mount.sh remove %i
SERVICE_EOF
echo "[OK] usb-mount@.service создан."

echo "=== 4/6 Создание /etc/udev/rules.d/99-usb-automount.rules ==="
cat <<'UDEV_EOF' > /etc/udev/rules.d/99-usb-automount.rules
ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd[a-z]*", ENV{ID_FS_USAGE}=="filesystem", ENV{ID_FS_TYPE}=="?*", SUBSYSTEMS=="usb", TAG+="systemd", ENV{SYSTEMD_WANTS}+="usb-mount@%k.service"
UDEV_EOF
echo "[OK] udev-правило создано."

echo "=== 5/6 Отключение автомонтирования в Thunar ==="
xfconf_ok=0
if command -v xfconf-query >/dev/null 2>&1; then
  sess_pid="$(pgrep -xo xfce4-session || pgrep -xo xfconfd || true)"
  if [ -n "$sess_pid" ] && [ -r "/proc/${sess_pid}/environ" ]; then
    bus_addr="$(tr '\0' '\n' < "/proc/${sess_pid}/environ" | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -n1 || true)"
    sess_user="$(stat -c '%U' "/proc/${sess_pid}" 2>/dev/null || echo root)"
    if [ -n "${bus_addr:-}" ]; then
      if [ "$sess_user" = "root" ]; then
        DBUS_SESSION_BUS_ADDRESS="$bus_addr" xfconf-query -c thunar-volman -p /automount-drives/enabled -n -t bool -s false 2>/dev/null \
          && DBUS_SESSION_BUS_ADDRESS="$bus_addr" xfconf-query -c thunar-volman -p /automount-media/enabled -n -t bool -s false 2>/dev/null \
          && xfconf_ok=1 || true
      elif command -v runuser >/dev/null 2>&1; then
        runuser -u "$sess_user" -- env DBUS_SESSION_BUS_ADDRESS="$bus_addr" xfconf-query -c thunar-volman -p /automount-drives/enabled -n -t bool -s false 2>/dev/null \
          && runuser -u "$sess_user" -- env DBUS_SESSION_BUS_ADDRESS="$bus_addr" xfconf-query -c thunar-volman -p /automount-media/enabled -n -t bool -s false 2>/dev/null \
          && xfconf_ok=1 || true
      fi
    fi
  fi
fi

if [ "$xfconf_ok" -eq 1 ]; then
  echo "[OK] Автомонтирование Thunar отключено."
else
  echo "[!] Автоматически отключить Thunar не удалось (не найдена активная D-Bus сессия XFCE)."
  echo "    Если диски начнут дублироваться в /media, снимите галочки вручную:"
  echo "    Thunar -> Edit -> Preferences -> Advanced -> Volume Management -> Configure."
fi

echo "=== 6/6 Применение правил и проверка подключённых дисков ==="
mkdir -p /mnt/usb
if findmnt -rn -M /mnt/films >/dev/null 2>&1; then
  echo "Снимаю старое ручное монтирование /mnt/films..."
  timeout 5 umount /mnt/films 2>/dev/null || umount -l /mnt/films 2>/dev/null || true
  rmdir /mnt/films 2>/dev/null || true
fi

systemctl daemon-reload
udevadm control --reload-rules
udevadm trigger --action=add --subsystem-match=block --sysname-match='sd[a-z]*'
sleep 3

echo "--- Содержимое /mnt/usb ---"
ls -la /mnt/usb
echo "--- Смонтированные разделы в /mnt/usb ---"
findmnt -R /mnt/usb || echo "(сейчас USB-накопители не смонтированы)"
echo "--- Последние записи usb-mount ---"
journalctl -t usb-mount -n 15 --no-pager || true
echo ""
echo "[OK] Готово. Любой USB-диск теперь будет монтироваться в /mnt/usb/<МЕТКА> (или usb-<UUID>)."
