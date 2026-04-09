#!/usr/bin/bash
# =============================================================================
# WiFi Rescue Script for ASUS Vivobook K3504VA + MediaTek MT7902
# Fedora 44, SELinux enforcing
#
# Чинит систему после поломки от обновления ядра или depmod.
# Работает ОФЛАЙН — интернет не нужен.
#
# Использование:
#   sudo bash wifi-rescue.sh          — автоматический режим (текущее ядро)
#   sudo bash wifi-rescue.sh 6.19.12  — указать версию ядра вручную
#   sudo bash wifi-rescue.sh --chroot /mnt  — из Live USB (см. ниже)
#
# Из Live USB (если система не загружается):
#   1. Загрузиться с Fedora Live USB
#   2. sudo mount /dev/nvme0n1p3 /mnt        (btrfs root)
#   3. sudo mount /dev/nvme0n1p1 /mnt/boot   (если отдельный /boot)
#   4. sudo bash /mnt/home/arseniy/wifi-rescue.sh --chroot /mnt
# =============================================================================

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[!!]${NC} $*"; }
fail() { echo -e "${RED}[FAIL]${NC} $*"; }
info() { echo -e "     $*"; }

# --- Parse arguments ---
CHROOT=""
KVER=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --chroot)
            CHROOT="$2"
            shift 2
            ;;
        *)
            KVER="$1"
            shift
            ;;
    esac
done

if [[ -z "$KVER" ]]; then
    if [[ -n "$CHROOT" ]]; then
        # In chroot mode, find the latest kernel in /lib/modules
        KVER=$(ls -1 "$CHROOT/lib/modules/" | sort -V | tail -1)
        info "Обнаружено ядро в chroot: $KVER"
    else
        KVER=$(uname -r)
    fi
fi

MODDIR="${CHROOT}/lib/modules/${KVER}"
DKMS_SRC="${CHROOT}/home/arseniy/mt7902-backport"
HOOK_SRC="${CHROOT}/home/arseniy/51-restorecon-modules.install"
HOOK_DST="${CHROOT}/usr/lib/kernel/install.d/51-restorecon-modules.install"

echo "============================================"
echo " WiFi Rescue — MT7902 / Fedora"
echo " Ядро:  $KVER"
echo " Chroot: ${CHROOT:-нет}"
echo "============================================"
echo ""

if [[ $(id -u) -ne 0 ]]; then
    fail "Запусти с sudo: sudo bash $0"
    exit 1
fi

if [[ ! -d "$MODDIR" ]]; then
    fail "Каталог модулей не найден: $MODDIR"
    info "Доступные ядра:"
    ls -1 "${CHROOT}/lib/modules/" 2>/dev/null || true
    exit 1
fi

FIXED=0
ERRORS=0

# =============================================================================
# 1. Fix SELinux contexts on modules.dep
# =============================================================================
echo "--- 1. SELinux-контексты modules.dep ---"

if [[ -n "$CHROOT" ]]; then
    # In chroot mode, we can't run restorecon on mounted fs easily
    # but we can use setfattr or chcon
    DEPFILE="$MODDIR/modules.dep"
    if [[ -f "$DEPFILE" ]]; then
        CURRENT_CTX=$(ls -Z "$DEPFILE" 2>/dev/null | awk '{print $1}' || true)
        if echo "$CURRENT_CTX" | grep -q "modules_dep_t"; then
            ok "modules.dep уже имеет правильный контекст"
        else
            warn "modules.dep имеет неправильный контекст: $CURRENT_CTX"
            info "Исправляю через chcon..."
            chcon -t modules_dep_t "$MODDIR"/modules.* 2>/dev/null && {
                ok "Контексты исправлены через chcon"
                FIXED=$((FIXED + 1))
            } || {
                fail "Не удалось исправить контексты. Попробуй загрузить систему с selinux=0"
                ERRORS=$((ERRORS + 1))
            }
        fi
    else
        warn "modules.dep не найден — нужен depmod"
        if command -v depmod &>/dev/null && [[ -z "$CHROOT" ]]; then
            depmod -a "$KVER"
            restorecon -Rv "$MODDIR"/modules.*
            ok "depmod + restorecon выполнены"
            FIXED=$((FIXED + 1))
        else
            info "Запусти после загрузки: sudo depmod -a $KVER && sudo restorecon -Rv $MODDIR/modules.*"
        fi
    fi
else
    # Normal mode — restorecon directly
    CURRENT_CTX=$(ls -Z "$MODDIR/modules.dep" 2>/dev/null | awk '{print $1}' || true)
    if echo "$CURRENT_CTX" | grep -q "modules_dep_t"; then
        ok "modules.dep уже имеет правильный контекст ($CURRENT_CTX)"
    else
        warn "modules.dep имеет неправильный контекст: $CURRENT_CTX"
        restorecon -Rv "$MODDIR"/modules.* && {
            ok "restorecon выполнен — контексты исправлены"
            FIXED=$((FIXED + 1))
        } || {
            fail "restorecon не удался"
            ERRORS=$((ERRORS + 1))
        }
    fi
fi

# =============================================================================
# 2. Check/rebuild WiFi driver (mt7902e)
# =============================================================================
echo ""
echo "--- 2. WiFi-драйвер mt7902e ---"

MT7902_KO="$MODDIR/extra/mt7902e.ko.xz"

if [[ -f "$MT7902_KO" ]]; then
    ok "mt7902e.ko.xz найден в $MODDIR/extra/"
    # Check vermagic
    if command -v modinfo &>/dev/null; then
        VERMAGIC=$(modinfo -F vermagic "$MT7902_KO" 2>/dev/null | awk '{print $1}' || true)
        if [[ "$VERMAGIC" == "$KVER" ]]; then
            ok "vermagic совпадает: $VERMAGIC"
        else
            warn "vermagic НЕ совпадает: модуль=$VERMAGIC, ядро=$KVER"
            info "Нужна пересборка через DKMS (см. ниже)"
            ERRORS=$((ERRORS + 1))
        fi
    fi
else
    warn "mt7902e.ko.xz НЕ найден для ядра $KVER"

    if [[ -z "$CHROOT" ]] && command -v dkms &>/dev/null && [[ -d "$DKMS_SRC" ]]; then
        info "Пересобираю через DKMS..."

        # Check if kernel-devel is available
        KDEV="/usr/src/kernels/$KVER"
        if [[ ! -d "$KDEV" ]]; then
            warn "kernel-devel для $KVER не найден в $KDEV"
            # Try to find closest available
            CLOSEST=$(ls -1d /usr/src/kernels/6.* 2>/dev/null | sort -V | tail -1 || true)
            if [[ -n "$CLOSEST" ]]; then
                CLOSEST_VER=$(basename "$CLOSEST")
                warn "Ближайший доступный: $CLOSEST_VER"
                info "Создаю симлинк $KDEV -> $CLOSEST"
                ln -sf "$CLOSEST" "$KDEV"

                # Patch UTS_RELEASE
                UTS_FILE="$CLOSEST/include/generated/utsrelease.h"
                if [[ -f "$UTS_FILE" ]]; then
                    UTS_BACKUP="$UTS_FILE.rescue-backup"
                    cp "$UTS_FILE" "$UTS_BACKUP"
                    sed -i "s/\"$CLOSEST_VER\"/\"$KVER\"/" "$UTS_FILE"
                    info "UTS_RELEASE запатчен: $CLOSEST_VER -> $KVER"
                fi
            else
                fail "Нет ни одного kernel-devel — не могу собрать драйвер"
                ERRORS=$((ERRORS + 1))
            fi
        fi

        if [[ -d "/usr/src/kernels/$KVER" ]] || [[ -L "/usr/src/kernels/$KVER" ]]; then
            dkms build mt7902e/git -k "$KVER" 2>&1 && \
            dkms install mt7902e/git -k "$KVER" 2>&1 && {
                ok "DKMS пересборка успешна"
                FIXED=$((FIXED + 1))

                # restorecon after dkms (which runs depmod)
                restorecon -Rv "$MODDIR"/modules.* 2>/dev/null || true
            } || {
                fail "DKMS пересборка не удалась"
                ERRORS=$((ERRORS + 1))
            }
        fi

        # Restore UTS_RELEASE if we patched it
        if [[ -n "${UTS_BACKUP:-}" ]] && [[ -f "$UTS_BACKUP" ]]; then
            mv "$UTS_BACKUP" "$UTS_FILE"
            info "UTS_RELEASE восстановлен"
        fi
        # Remove symlink if we created it
        if [[ -L "/usr/src/kernels/$KVER" ]]; then
            rm -f "/usr/src/kernels/$KVER"
            info "Временный симлинк kernel-devel удалён"
        fi
    else
        info "Чтобы пересобрать драйвер, загрузись в систему и выполни:"
        info "  sudo dkms build mt7902e/git -k $KVER"
        info "  sudo dkms install mt7902e/git -k $KVER"
        info "  sudo restorecon -Rv /lib/modules/$KVER/modules.*"
        ERRORS=$((ERRORS + 1))
    fi
fi

# =============================================================================
# 3. Run depmod if needed
# =============================================================================
echo ""
echo "--- 3. depmod ---"

if [[ -z "$CHROOT" ]]; then
    depmod -a "$KVER" && ok "depmod -a $KVER выполнен" || {
        fail "depmod не удался"
        ERRORS=$((ERRORS + 1))
    }
    # Always restorecon after depmod
    restorecon -Rv "$MODDIR"/modules.* 2>/dev/null && \
        ok "restorecon после depmod" || true
else
    info "Пропускаю depmod в режиме chroot (выполнится при загрузке)"
fi

# =============================================================================
# 4. Install kernel hook (prevents future breakage)
# =============================================================================
echo ""
echo "--- 4. Kernel install hook (51-restorecon-modules) ---"

if [[ -f "$HOOK_DST" ]]; then
    ok "Hook уже установлен: $HOOK_DST"
else
    if [[ -f "$HOOK_SRC" ]]; then
        cp "$HOOK_SRC" "$HOOK_DST"
        chmod 755 "$HOOK_DST"
        ok "Hook установлен: $HOOK_DST"
        FIXED=$((FIXED + 1))
    else
        # Create inline if source not found
        cat > "$HOOK_DST" << 'HOOKEOF'
#!/usr/bin/sh
COMMAND="${1:?}"
KERNEL_VERSION="${2:?}"
case "$COMMAND" in
    add)
        [ -d "/lib/modules/$KERNEL_VERSION" ] || exit 0
        command -v restorecon >/dev/null || exit 0
        restorecon -Rv /lib/modules/"$KERNEL_VERSION"/modules.*
        ;;
esac
HOOKEOF
        chmod 755 "$HOOK_DST"
        ok "Hook создан и установлен: $HOOK_DST"
        FIXED=$((FIXED + 1))
    fi
fi

# =============================================================================
# 5. Quick sanity check (only in normal mode)
# =============================================================================
echo ""
echo "--- 5. Проверка ---"

if [[ -z "$CHROOT" ]]; then
    # Check SELinux context
    CTX=$(ls -Z "$MODDIR/modules.dep" 2>/dev/null | awk '{print $1}')
    if echo "$CTX" | grep -q "modules_dep_t"; then
        ok "SELinux: modules.dep = modules_dep_t"
    else
        fail "SELinux: modules.dep = $CTX (должен быть modules_dep_t!)"
        ERRORS=$((ERRORS + 1))
    fi

    # Check mt7902e loadable
    if modinfo mt7902e &>/dev/null; then
        ok "modinfo mt7902e — модуль найден"
    else
        fail "modinfo mt7902e — модуль НЕ найден"
        ERRORS=$((ERRORS + 1))
    fi

    # Check if loaded
    if lsmod | grep -q mt7902e; then
        ok "mt7902e загружен в ядро"
    else
        warn "mt7902e НЕ загружен — пробую modprobe..."
        modprobe mt7902e 2>&1 && ok "modprobe mt7902e — успех" || {
            fail "modprobe mt7902e — ошибка"
            ERRORS=$((ERRORS + 1))
        }
    fi

    # Check wlo1
    if ip link show wlo1 &>/dev/null; then
        ok "Интерфейс wlo1 существует"
    else
        warn "wlo1 не найден — может появиться после перезагрузки"
    fi
else
    info "Проверки пропущены в режиме chroot"
    info "После загрузки выполни: sudo bash /home/arseniy/wifi-rescue.sh"
fi

# =============================================================================
# Summary
# =============================================================================
echo ""
echo "============================================"
if [[ $ERRORS -eq 0 ]]; then
    echo -e "${GREEN} Всё в порядке!${NC} Исправлено: $FIXED"
    if [[ -z "$CHROOT" ]]; then
        echo " WiFi должен работать. Если нет — перезагрузись."
    else
        echo " Перезагрузи компьютер."
    fi
else
    echo -e "${YELLOW} Исправлено: $FIXED, проблем осталось: $ERRORS${NC}"
    echo ""
    echo " Если система не загружается:"
    echo "   1. В GRUB выбери ядро 6.19.2 (старое рабочее)"
    echo "   2. Или загрузись с Fedora Live USB:"
    echo "      sudo mount /dev/nvme0n1p3 /mnt"
    echo "      sudo bash /mnt/home/arseniy/wifi-rescue.sh --chroot /mnt"
    echo ""
    echo " Крайний вариант — откат Btrfs-снапшота:"
    echo "      sudo mount /dev/nvme0n1p3 /mnt"
    echo "      sudo btrfs subvolume delete /mnt/root"
    echo "      sudo btrfs subvolume snapshot /mnt/root-snapshot-before-wifi /mnt/root"
    echo "      sudo reboot"
fi
echo "============================================"
