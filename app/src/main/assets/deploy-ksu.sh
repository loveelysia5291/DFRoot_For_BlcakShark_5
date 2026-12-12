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
# 舊 ko（prs-a0／未含 auto_late_load 參數）自動退回使用者空間路徑：
#   insmod spoof_uname=0 defer_enforcing=1，再由本腳本在 u:r:ksu:s0 執行 late-load。
# ==============================================================================

export PATH=/debug_ramdisk:/system/xbin:/system/bin:/sbin:/vendor/bin
export SHELL=/system/bin/sh

STAGE=/data/user_de/0/df.root
DONE_MARKER=$STAGE/deploy.done
MIRROR_DONE=/data/local/tmp/ksu-deploy.done
KSUD_INSTALL=/data/adb/ksud
KSUKO=$STAGE/ksu.ko
KSUD=$STAGE/ksud
LOG1=$STAGE/deploy.log
LOG2=/data/local/tmp/dfroot-deploy.log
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

rm -f "$LOG1" "$LOG2" 2>/dev/null

log() {
    echo "$@" >> "$LOG1" 2>/dev/null || echo "$@" >> "$LOG2" 2>/dev/null
    echo "[ksu] $@" 2>/dev/null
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

run_in_ksu_ctx() {
    (
        if [ -w /proc/self/attr/exec ]; then
            printf 'u:r:ksu:s0' > /proc/self/attr/exec 2>/dev/null || true
        fi
        exec "$@"
    )
}

fail_and_done() {
    log "ERROR: $1"
    { echo "DEPLOY_FAILED $(date) reason=$1"; } > "$DONE_MARKER" 2>/dev/null
    chown $(stat -c %u:%g "$STAGE" 2>/dev/null) "$DONE_MARKER" 2>/dev/null
    chmod 0666 "$DONE_MARKER" 2>/dev/null
    cp "$DONE_MARKER" "$MIRROR_DONE" 2>/dev/null
    progress 100
    exit 1
}

log "=== deploy-ksu.sh start pid=$$ date=$(date) ==="
log "DEPLOY_BUILD=5.4.0 auto_late_load kernel-umh only-move-and-insmod"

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
cp -f "$KSUD" "$KSUD_INSTALL" 2>>"$LOG1" || fail_and_done "copy ksud failed"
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

RM_FILE=/data/local/tmp/insmod.rc
rm -f "$RM_FILE" 2>/dev/null

if module_live; then
    log "kernelsu already live (RAM-only, reboot to replace ko)"
    progress 100
    exit 0
fi

if ko_has_auto_late_load; then
    log "ko: auto_late_load supported -> kernel spawns ksud"
    ( "$INSMOD" "$KSUKO" spoof_uname=0 auto_late_load=1 mgr_pkg="$MGR_PKG" ; \
      echo "RC=$?" > "$RM_FILE" ) 2>>"$LOG1" &
    _p=$!; _i=0
    while kill -0 "$_p" 2>/dev/null && [ "$_i" -lt 60 ]; do sleep 0.1; _i=$((_i + 1)); done
    if kill -0 "$_p" 2>/dev/null; then
        log "insmod no-return >6s (init still running; kernel side owns the rest)"
    fi
    [ -s "$RM_FILE" ] && log "insmod rc=$(tr -dc '0-9' < "$RM_FILE")"
    rm -f "$RM_FILE" 2>/dev/null
    module_live || fail_and_done "kernelsu not live after insmod"
    log "kernelsu live; deploy.done is written by ksu.ko helper"
    progress 90
    exit 0
fi

# ---- 舊 ko：自己拉 ksud（行為同 5.2.x） -----------------------------------
# 0.5 秒還原：late-load 完成（ksud 返回）之後再等 0.5 秒才 setenforce 1。
# 還原只在這裡做一次；ko 帶 defer_enforcing=1，內核側不翻 Enforcing。
log "ko: no auto_late_load -> userspace late-load path"
_own=$(stat -c %u:%g "$STAGE" 2>/dev/null)
: > "$DONE_MARKER" 2>/dev/null || true
[ -n "$_own" ] && chown "$_own" "$DONE_MARKER" 2>/dev/null
chmod 0666 "$DONE_MARKER" 2>/dev/null

( "$INSMOD" "$KSUKO" spoof_uname=0 defer_enforcing=1 ; echo "RC=$?" > "$RM_FILE" ) 2>>"$LOG1" &
_p=$!; _i=0
while kill -0 "$_p" 2>/dev/null && [ "$_i" -lt 300 ]; do sleep 0.02; _i=$((_i + 1)); done
kill -0 "$_p" 2>/dev/null && log "insmod no-return >6s, continue"
[ -s "$RM_FILE" ] && log "insmod rc=$(tr -dc '0-9' < "$RM_FILE")"
rm -f "$RM_FILE" 2>/dev/null
module_live || fail_and_done "kernelsu not live after insmod"

if ! pidof ksud >/dev/null 2>&1; then
    run_in_ksu_ctx sh -c '
        L="$1"; M="$2"; K="$3"; P="$4"; D="$5"; O="$6"
        say() { echo "$@" >> "$L" 2>/dev/null || echo "$@" >> "$M" 2>/dev/null; }
        say "[ctx] cur=$(cat /proc/self/attr/current 2>/dev/null)"
        "$K" late-load --package-name "$P" </dev/null >> "$M" 2>&1
        RC=$?
        say "[ctx] ksud late-load rc=$RC"
        if [ "$RC" = "0" ]; then
            { echo "DEPLOY_DONE $(date) result=ok (ksu-ctx late-load)"; \
              echo "HEALTH launcher=ksud rc=$RC enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) mgr=$P"; } > "$D" 2>/dev/null
        else
            { echo "DEPLOY_FAILED $(date) reason=ksud late-load rc=$RC"; } > "$D" 2>/dev/null
        fi
        [ -n "$O" ] && chown "$O" "$D" 2>/dev/null
        chmod 0666 "$D" 2>/dev/null
        sleep 0.5
        setenforce 1 2>/dev/null || printf 1 > /sys/fs/selinux/enforce 2>/dev/null
        say "[ctx] enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) (+0.5s after late-load)"
    ' sh "$LOG1" "$LOG2" "$KSUD_INSTALL" "$MGR_PKG" "$DONE_MARKER" "$_own" &
fi
_i=0
while [ "$_i" -lt 150 ]; do
    [ -s "$DONE_MARKER" ] && break
    sleep 0.1; _i=$((_i + 1))
done
log "done marker after ${_i}00ms ($(wc -c < "$DONE_MARKER" 2>/dev/null)b)"

cp "$DONE_MARKER" "$MIRROR_DONE" 2>/dev/null

progress 100
exit 0
