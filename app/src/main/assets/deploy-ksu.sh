#!/system/bin/sh
# ==============================================================================
# DFRoot -> KernelSU late-load 注入（Black Shark 5/4，4.19 non-GKI，RAM-only）
#
# 分工（ksu.ko auto_late_load 版）：
#   本腳本只做搬運 + 載入：準備 /data/adb/ksud、md5 比對、insmod 帶參數，然後退出。
#   ksud late-load 由內核在 kernelsu_init() 收尾時以 call_usermodehelper 拉起，
#   子進程出生即 ksu_cred + u:r:ksu:s0（不受 toolbox 域與 Enforcing 影響），
#   官方 ksud 自己掛模組、跑腳本、拉起管理器，並由 helper 落盤 deploy.done。
#
# 舊 ko（未含 auto_late_load 參數）自動退回使用者空間路徑：
#   insmod spoof_uname=0 defer_enforcing=1，然後整個腳本本體 exec 進 u:r:ksu:s0
#   （不留外層 toolbox）跑 ksud late-load；late-load 返回後 0.5 秒才 setenforce 1。
#   日誌只走 stdout + /dev/kmsg（dmesg），不落地；$STAGE 只寫 App 預建的
#   deploy.done，su 不在 user_de 內新建任何 inode（卸載即可清乾淨）。
# ==============================================================================

export PATH=/debug_ramdisk:/system/xbin:/system/bin:/sbin:/vendor/bin
export SHELL=/system/bin/sh

STAGE=/data/user_de/0/df.root
DONE_MARKER=$STAGE/deploy.done
KSUD_INSTALL=/data/adb/ksud
KSUKO=$STAGE/ksu.ko
KSUD=$STAGE/ksud
MGR_DEFAULT=me.weishu.kernelsu

# 脫離 App 進程樹再幹活：native worker 一 exit，子殼會陪葬。
if [ "$DFROOT_DETACHED" != "1" ]; then
    export DFROOT_DETACHED=1
    if command -v setsid >/dev/null 2>&1; then
        setsid "$0" "$@" < /dev/null > /dev/null 2>&1 &
    else
        "$0" "$@" < /dev/null > /dev/null 2>&1 &
    fi
    exit 0
fi
trap '' PIPE HUP

# 日誌不落地：只走 stdout 與 kernel log（dmesg），不在 $STAGE 或 /data/local/tmp
# 產生任何檔案。$STAGE 只寫 App 自己預建的 deploy.done，su 不新建 inode，
# 這樣 App 卸載時整個目錄會被清乾淨。
KMSG=/dev/kmsg
log() {
    echo "[ksu] $@" 2>/dev/null
    [ -w "$KMSG" ] && printf '[ksu] %s\n' "$@" > "$KMSG" 2>/dev/null
    return 0
}
progress() { echo "PROGRESS $1"; }

module_live() {
    [ -d /sys/module/kernelsu ] && return 0
    [ -d /sys/module/ksu ] && return 0
    return 1
}

# ko 是否支援注入層參數 auto_late_load（5.4 起的 ko 才有；字串判定，不靠計時）
ko_has_auto_late_load() {
    [ -r "$KSUKO" ] || return 1
    tr -c '[:print:]' '\n' < "$KSUKO" 2>/dev/null | grep -q 'auto_late_load' 2>/dev/null
}

# 只往 App 預建的 inode 寫；不存在就不建（避免 su 在 user_de 留檔案）
done_write() {
    [ -e "$DONE_MARKER" ] || { log "warn: deploy.done missing, skip marker ($1)"; return 0; }
    printf '%s\n' "$1" "$2" > "$DONE_MARKER" 2>/dev/null
    [ -n "$_own" ] && chown "$_own" "$DONE_MARKER" 2>/dev/null
    chmod 0666 "$DONE_MARKER" 2>/dev/null
}

fail_and_done() {
    log "ERROR: $1"
    done_write "DEPLOY_FAILED $(date) reason=$1" "HEALTH state=failed stage=pre-insmod"
    progress 100
    exit 1
}

log "=== deploy-ksu.sh start pid=$$ date=$(date) ==="
log "DEPLOY_BUILD=5.4.16 exec-domain late-load, kmsg-only logs, no user_de writes beyond deploy.done"

# ---- root ----------------------------------------------------------------
[ "$(id -u 2>/dev/null || echo 1)" != "0" ] && echo root > /proc/dfroot_su 2>/dev/null
[ "$(id -u 2>/dev/null || echo 1)" != "0" ] && { log "FATAL: not root"; exit 1; }
log "root: uid=0 confirmed"

# ---- manager package -----------------------------------------------------
MGR_PKG="$MGR_DEFAULT"
if [ -f "$STAGE/manager.package" ]; then
    _m=$(head -n1 "$STAGE/manager.package" 2>/dev/null | tr -d '\r\n ')
    [ -n "$_m" ] && MGR_PKG="$_m"
fi
log "manager package: $MGR_PKG"
progress 55

# ---- payload present? ----------------------------------------------------
[ -s "$KSUKO" ] || fail_and_done "ksu.ko missing in stage"
[ -s "$KSUD" ] || fail_and_done "ksud missing in stage"
log "payloads: ksu.ko=$(wc -c < "$KSUKO") ksud=$(wc -c < "$KSUD")"

# ---- ksud -> /data/adb/ksud (0755, 0:0, system_file) + md5 比對 ----------
mkdir -p /data/adb 2>/dev/null
cp -f "$KSUD" "$KSUD_INSTALL" 2>/dev/null || fail_and_done "copy ksud failed"
chmod 0755 "$KSUD_INSTALL" 2>/dev/null
chown 0:0 "$KSUD_INSTALL" 2>/dev/null
chcon u:object_r:system_file:s0 "$KSUD_INSTALL" 2>/dev/null || true
_src=$(md5sum "$KSUD" 2>/dev/null | awk '{print $1}')
_dst=$(md5sum "$KSUD_INSTALL" 2>/dev/null | awk '{print $1}')
if [ -z "$_src" ] || [ "$_src" != "$_dst" ]; then
    fail_and_done "ksud md5 mismatch ($_src != $_dst)"
fi
log "ksud installed -> $KSUD_INSTALL md5=$_dst"
progress 65

# ---- insmod --------------------------------------------------------------
if [ -x /vendor/bin/insmod ]; then INSMOD=/vendor/bin/insmod
elif [ -x /system/bin/insmod ]; then INSMOD=/system/bin/insmod
else INSMOD=insmod; fi

# insmod 的 rc 不用暫存檔：背景執行 + poll 存活，結束後 wait 取 rc。
# 輸出直接進 /dev/kmsg（dmesg 看得到，不落地）。
if module_live; then
    log "kernelsu already live (RAM-only, reboot to replace ko)"
    progress 100
    exit 0
fi

if ko_has_auto_late_load; then
    log "ko: auto_late_load supported -> kernel spawns ksud"
    "$INSMOD" "$KSUKO" spoof_uname=0 auto_late_load=1 mgr_pkg="$MGR_PKG" >/dev/kmsg 2>&1 &
    _p=$!; _i=0
    while kill -0 "$_p" 2>/dev/null && [ "$_i" -lt 60 ]; do sleep 0.1; _i=$((_i + 1)); done
    if kill -0 "$_p" 2>/dev/null; then
        log "insmod no-return >6s (init still running; kernel side owns the rest)"
    else
        wait "$_p"; log "insmod rc=$?"
    fi
    module_live || fail_and_done "kernelsu not live after insmod"
    log "kernelsu live; deploy.done is written by ksu.ko helper"
    progress 90
    exit 0
fi

# ---- 舊 ko：自己拉 ksud（行為同 5.2.x） -----------------------------------
# insmod 帶 defer_enforcing=1，內核側不翻 Enforcing；還原由本腳本在
# late-load 完成後 0.5 秒做（只做一次）。
log "ko: no auto_late_load -> userspace late-load path"

"$INSMOD" "$KSUKO" spoof_uname=0 defer_enforcing=1 >/dev/kmsg 2>&1 &
_p=$!; _i=0
while kill -0 "$_p" 2>/dev/null && [ "$_i" -lt 300 ]; do sleep 0.02; _i=$((_i + 1)); done
if kill -0 "$_p" 2>/dev/null; then
    log "insmod no-return >6s, continue"
else
    wait "$_p"; log "insmod rc=$?"
fi
module_live || fail_and_done "kernelsu not live after insmod"

# ---- 切域：整支腳本 exec 進 u:r:ksu:s0，不留外層 toolbox --------------------
# 不再用 & 丟背景、也不再留外層在 u:r:toolbox:s0 輪詢：一旦轉 Enforcing，
# toolbox 域就失去 $STAGE 的讀寫。exec 後沒有「外層」，所有輸出都在同一支
# u:r:ksu:s0 殼裡完成，日誌只往 stdout 與 /dev/kmsg。
log "ko: userspace late-load path -> exec into u:r:ksu:s0 (no outer shell)"
_own=$(stat -c %u:%g "$STAGE" 2>/dev/null)

printf 'u:r:ksu:s0' > /proc/self/attr/exec 2>/dev/null || log "warn: attr/exec not writable, staying in current domain"

exec /system/bin/sh -c '
    K="$1"; P="$2"; D="$3"; O="$4"
    say() {
        echo "[ctx] $*" 2>/dev/null
        [ -w /dev/kmsg ] && printf "[ksu] %s\n" "$*" > /dev/kmsg 2>/dev/null
        return 0
    }
    say "cur=$(cat /proc/self/attr/current 2>/dev/null) insmod done, late-load start"
    exec 3>/dev/kmsg 2>/dev/null || exec 3>/dev/null
    if pidof ksud >/dev/null 2>&1; then
        RC=0
        say "ksud already running, skip late-load"
    else
        "$K" late-load --package-name "$P" </dev/null >&3 2>&3
        RC=$?
        say "ksud late-load rc=$RC"
    fi
    # 結果只寫進 App 預建的 deploy.done（不新建 inode，卸載可清乾淨）
    if [ -e "$D" ]; then
        if [ "$RC" = "0" ]; then
            { echo "DEPLOY_DONE $(date) result=ok (ksu-ctx exec late-load)"; \
              echo "HEALTH launcher=ksud rc=$RC enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) mgr=$P"; } > "$D" 2>/dev/null
        else
            { echo "DEPLOY_FAILED $(date) reason=ksud late-load rc=$RC"; } > "$D" 2>/dev/null
        fi
        [ -n "$O" ] && chown "$O" "$D" 2>/dev/null
        chmod 0666 "$D" 2>/dev/null
        say "marker written ($(wc -c < "$D" 2>/dev/null)b)"
    else
        say "warn: deploy.done missing, marker skipped"
    fi
    say "enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) before flip"
    # late-load 完成後 0.5 秒才回 Enforcing：太早翻會讓 ksud 掛模組半途被擋。
    sleep 0.5
    setenforce 1 2>/dev/null || printf 1 > /sys/fs/selinux/enforce 2>/dev/null
    say "enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) cur=$(cat /proc/self/attr/current 2>/dev/null) (+0.5s after late-load)"
    exit 0
' sh "$KSUD_INSTALL" "$MGR_PKG" "$DONE_MARKER" "$_own"
