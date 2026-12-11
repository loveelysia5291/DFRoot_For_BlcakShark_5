#!/system/bin/sh
# ==============================================================================
# DFRoot -> KernelSU late-load deployment (Black Shark 5, SHARK PAR-H0)
# kernel 4.19.113-perf, non-GKI, RAM-only.
#
# Build: offfix49
#   1. Transitions ksud into u:r:ksu:s0 via /proc/self/attr/exec before exec.
#   2. Redirects ksud/am output to /dev/null (NOT /data/local/tmp) so SELinux
#      Enforcing cannot fail shell redirection and skip executing ksud/am.
#   3. Waits for the daemonized `ksud late-load` process to finish (up to 15s).
#   4. Spawns a u:r:ksu:s0 watchdog BEFORE insmod: it waits for the module to
#      appear in /sys/module, waits for ksud, then `am force-stop` +
#      `am start` the Manager from uid 0 (not subject to Android 12 BAL).
#      The watchdog also writes deploy.done, because after ksu.ko's init flips
#      SELinux back to Enforcing this shell can no longer write to $STAGE.
#   5. Leaves SELinux to ksu: ksu.ko's init flips it, the watchdog keeps
#      running because it entered u:r:ksu:s0 before the flip.
#   6. Restores $DONE_MARKER permissions/owner to match $STAGE in mark_done()
#      to prevent uninstall code 39 / mkdirs failed on reinstall.
# ==============================================================================

export PATH=/debug_ramdisk:/system/xbin:/system/bin:/sbin:/vendor/bin
export SHELL=/system/bin/sh

STAGE=/data/user_de/0/df.root

# ------------------------------------------------------------------------------
# 脫離 App 的進程樹再幹活。
# 這支腳本是被 native worker（init 血脈）fork 出來的，native 一 exit，App 就關掉
# 讀端並讓 worker 收攤；子殼跟著陪葬，日誌永遠停在 native 退出前最後一句。
# 所以先 setsid + 關掉三個標準流重跑自己，之後的日誌只認檔案，不依賴任何父進程。
# ------------------------------------------------------------------------------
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

PREFS=$STAGE/shared_prefs/dfroot.xml
DONE_MARKER=$STAGE/deploy.done
MIRROR_DONE=/data/local/tmp/ksu-deploy.done
ADBDIR=/data/adb/ksu
KSUD_INSTALL=/data/adb/ksud
KSUKO=$STAGE/ksu.ko
KSUD=$STAGE/ksud
LOG1=$STAGE/deploy.log
LOG2=/data/local/tmp/dfroot-deploy.log

RESULT=failed
DONE_WRITTEN=0

# 每輪重寫腳本日誌，App 卡住或完成後會讀這些檔
rm -f "$LOG1" "$LOG2" "$STAGE/ksud.log" 2>/dev/null

# 模組是否已進核：優先用 sysfs（kernfs，不吃 module_mutex）。
# /proc/modules 在部分機型（陸版 A0）會被 module_mutex 卡住，故一律走 sysfs。
module_live() {
    [ -d /sys/module/kernelsu ] && return 0
    [ -d /sys/module/ksu ] && return 0
    if command -v timeout >/dev/null 2>&1; then
        timeout 1 grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null
    else
        grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null
    fi
}

progress() {
    echo "PROGRESS $1"
}

log() {
    echo "$@" >> "$LOG1" 2>/dev/null || echo "$@" >> "$LOG2" 2>/dev/null
    echo "[ksu] $@" 2>/dev/null
}

# Inherit zygote environ (BOOTCLASSPATH, etc.) so ksud and `am` can run;
# the root worker otherwise runs with a minimal environment.
adopt_zygote_env() {
    _z=$(pidof zygote64 zygote 2>/dev/null | awk '{print $1; exit}')
    if [ -z "$_z" ]; then
        return 1
    fi
    _env=/data/local/tmp/dfroot.zygote.env.$$
    if ! tr '\0' '\n' < "/proc/$_z/environ" > "$_env" 2>/dev/null; then
        rm -f "$_env" 2>/dev/null
        return 1
    fi
    while IFS= read -r kv; do
        case "$kv" in
            *=*) export "$kv" 2>/dev/null ;;
        esac
    done < "$_env"
    rm -f "$_env" 2>/dev/null
    return 0
}

# Execute a command in u:r:ksu:s0 SELinux domain when permitted.
run_in_ksu_ctx() {
    (
        if [ -w /proc/self/attr/exec ]; then
            printf 'u:r:ksu:s0' > /proc/self/attr/exec 2>/dev/null || true
        fi
        exec "$@"
    )
}

# Check whether any daemonized `ksud late-load` process is still running.
is_late_load_running() {
    for _p in /proc/[0-9]*; do
        [ -r "$_p/cmdline" ] || continue
        _cmd=$(tr '\0' ' ' < "$_p/cmdline" 2>/dev/null)
        case "$_cmd" in
            *ksud*late-load*)
                return 0
                ;;
        esac
    done
    return 1
}

# Read current SELinux enforcing state (returns 1 for Enforcing, 0 for Permissive).
get_selinux_enforce() {
    if [ -r /sys/fs/selinux/enforce ]; then
        cat /sys/fs/selinux/enforce 2>/dev/null
    elif command -v getenforce >/dev/null 2>&1; then
        case "$(getenforce 2>/dev/null)" in
            Enforcing|1) echo 1 ;;
            *) echo 0 ;;
        esac
    else
        echo unknown
    fi
}

# Restore SELinux to Enforcing mode if currently Permissive.
restore_selinux_enforcing() {
    _cur=$(get_selinux_enforce)
    log "selinux before restore: $_cur"
    if [ "$_cur" = "1" ]; then
        log "selinux already Enforcing"
        return 0
    fi

    if command -v setenforce >/dev/null 2>&1; then
        setenforce 1 2>/dev/null || true
    fi
    if [ "$(get_selinux_enforce)" != "1" ] && [ -w /sys/fs/selinux/enforce ]; then
        printf '1' > /sys/fs/selinux/enforce 2>/dev/null || true
    fi

    _after=$(get_selinux_enforce)
    log "selinux after restore: $_after"
    [ "$_after" = "1" ]
}

# Fix ownership/permissions of files created by root inside $STAGE so the app
# can read logs and uninstall never hits error code 39.
fix_stage_file() {
    _f="$1"
    [ -e "$_f" ] || return 0
    chmod 0644 "$_f" 2>/dev/null
    _owner=$(stat -c '%u:%g' "$STAGE" 2>/dev/null)
    [ -n "$_owner" ] && chown "$_owner" "$_f" 2>/dev/null
}

# Completion signal only (not a log). The Runner polls this marker to finish.
mark_done() {
    [ "$DONE_WRITTEN" = "1" ] && return 0
    DONE_WRITTEN=1
    _line="DEPLOY_DONE $(date) result=$RESULT"
    echo "$_line" > "$MIRROR_DONE" 2>/dev/null
    {
        echo "$_line"
        [ -n "$HEALTH" ] && echo "$HEALTH"
    } > "$DONE_MARKER" 2>/dev/null
    fix_stage_file "$DONE_MARKER"
    chmod 0666 "$DONE_MARKER" 2>/dev/null
    fix_stage_file "$LOG1"
    fix_stage_file "$STAGE/ksud.log"
}


# ---- 部署後自檢：su/授權失敗時一眼看到是哪一環 -------------------------------
HEALTH=""
health_report() {
    _k=no
    module_live && _k=yes
    _ksud=missing
    [ -f /data/adb/ksud ] && _ksud="$(wc -c < /data/adb/ksud)B"
    [ -x /data/adb/ksud ] && _ksud="$_ksud+exec"
    _kd=no
    for _p in $(ps -A -o PID,NAME 2>/dev/null | awk '$2=="ksud"{print $1}'); do
        _kd="yes($(cat /proc/$_p/comm 2>/dev/null))"
        break
    done
    _al=none
    [ -f /data/adb/ksu/allowlist ] && _al="$(wc -c < /data/adb/ksu/allowlist)B"
    _su=$(PATH="$PATH:/data/adb/ksu/bin" sh -c 'su -c id' 2>&1 | head -n1)
    [ -z "$_su" ] && _su="(no output)"
    _en=$(getenforce 2>/dev/null)
    HEALTH="HEALTH kernel=$_k ksud=$_ksud ksud_running=$_kd allowlist=$_al selinux=${_en:-?}
HEALTH su_test: $_su
HEALTH manager=$MGR_PKG"
}

trap 'mark_done; exit 1' EXIT INT TERM

log "=== deploy-ksu.sh start pid=$$ date=$(date) ==="
log "DEPLOY_BUILD=offfix49 ksu-usb-umh-late-load defer-enforcing ksu-watchdog-am-start"

# ---- sanity: worker must already be root ------------------------------------
if [ "$(id -u 2>/dev/null || echo 0)" != "0" ]; then
    echo root > /proc/dfroot_su 2>/dev/null
fi
if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
    log "FATAL: not root (uid != 0); aborting"
    exit 1
fi
log "root: uid=0 confirmed"
progress 40

# ---- manager package --------------------------------------------------------
MGR_PKG=""
if [ -f "$STAGE/manager.package" ]; then
    MGR_PKG=$(head -n1 "$STAGE/manager.package" 2>/dev/null | tr -d '\r\n ')
fi
if [ -z "$MGR_PKG" ] && [ -f "$PREFS" ]; then
    MGR_PKG=$(sed -n 's/.*name="su_manager"[^>]*value="\([^"]*\)".*/\1/p' "$PREFS" 2>/dev/null | head -n1)
    [ -z "$MGR_PKG" ] && MGR_PKG=$(sed -n 's/.*name="su_manager">\([^<]*\)<\/string>.*/\1/p' "$PREFS" 2>/dev/null | head -n1)
fi
[ -z "$MGR_PKG" ] && MGR_PKG=me.weishu.kernelsu
log "manager package: $MGR_PKG"
progress 50

# ---- payload presence -------------------------------------------------------
for f in "$KSUKO" "$KSUD"; do
    if [ ! -f "$f" ]; then
        log "FATAL: staged payload missing: $f"
        exit 1
    fi
done
log "payloads present: ksu.ko=$(wc -c < "$KSUKO") ksud=$(wc -c < "$KSUD")"

# ---- install ksud under /data/adb -------------------------------------------
mkdir -p "$ADBDIR/lib" /data/adb/modules 2>/dev/null
cp -f "$KSUD" "$KSUD_INSTALL" 2>/dev/null
chmod 0755 "$KSUD_INSTALL" 2>/dev/null
chown 0:0 "$KSUD_INSTALL" 2>/dev/null
chcon u:object_r:system_file:s0 "$KSUD_INSTALL" 2>/dev/null
[ -x "$KSUD_INSTALL" ] || { log "FATAL: ksud not executable after install"; exit 1; }
log "ksud installed -> $KSUD_INSTALL"
progress 60

# ---- 管理器看門狗（必須在 insmod 之前派出） ---------------------------------
# insmod 之後 ksu.ko 的 init 會把 SELinux 翻回 enforcing，這支腳本對 $STAGE 的寫入
# 會被 DENY（log 就此斷掉）。所以在翻之前先把一支 helper 丟進 u:r:ksu:s0：
# 它只等「模組進核」→「ksud 常駐」，然後 am force-stop + am start 把管理器拉前台。
# am 以 uid 0 執行，不受 Android 12 背景啟動限制（BAL）影響。
spawn_manager_watchdog() {
    _wd=/data/local/tmp/dfroot-mgr.sh
    cat > "$_wd" <<'WATCHDOG'
#!/system/bin/sh
PKG="$1"; DONE="$2"; MIR="$3"
_i=0
while [ "$_i" -lt 200 ]; do
    if [ -d /sys/module/kernelsu ] || [ -d /sys/module/ksu ]; then break; fi
    sleep 0.1
    _i=$((_i + 1))
done
_i=0
while [ "$_i" -lt 100 ]; do
    if pidof ksud >/dev/null 2>&1; then break; fi
    sleep 0.1
    _i=$((_i + 1))
done
sleep 0.3
am force-stop "$PKG" >/dev/null 2>&1
am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER     -p "$PKG" --activity-clear-task --activity-reset-task-if-needed     -e section modules >/dev/null 2>&1
sleep 1
am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER     -p "$PKG" >/dev/null 2>&1 || monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
if [ -d /sys/module/kernelsu ] || [ -d /sys/module/ksu ]; then _r=ok; else _r=failed; fi
LINE="DEPLOY_DONE $(date) result=$_r (ksud-triggered launch)"
echo "$LINE" > "$MIR" 2>/dev/null
{ echo "$LINE"; echo "HEALTH launcher=ksu-watchdog"; } > "$DONE" 2>/dev/null
chmod 0666 "$DONE" 2>/dev/null
WATCHDOG
    chmod 0755 "$_wd" 2>/dev/null
    run_in_ksu_ctx sh "$_wd" "$MGR_PKG" "$DONE_MARKER" "$MIRROR_DONE" >/dev/null 2>&1 &
    log "manager watchdog spawned (waits module+ksud, then am start)"
}

# ---- load the KernelSU module -----------------------------------------------
if [ -x /vendor/bin/insmod ]; then
    INSMOD=/vendor/bin/insmod
elif [ -x /system/bin/insmod ]; then
    INSMOD=/system/bin/insmod
else
    INSMOD=insmod
fi

# 模組在 modinfo 裡註冊的名字是 kernelsu（不是 ksu），兩個都認。
KSU_LOADED=0
RC=1

if module_live; then
    log "kernelsu 模組已在核內（RAM-only，無法熱替換；要換 ko 請先重啟）"
    KSU_LOADED=1
    RC=0
else
    spawn_manager_watchdog
    # 模組 init 在部分機型不返回；最多等 6 秒，fast.path 存在時 0 秒直接跳過。
    _wait=60
    [ -f "$STAGE/fast.path" ] && _wait=0
    log "insmod start"
    rm -f "$STAGE/insmod.rc"
    ( "$INSMOD" "$KSUKO" spoof_uname=0 defer_enforcing=1 ; echo "RC=$?" > "$STAGE/insmod.rc" ) 2>>"$LOG1" &
    _ip=$!
    _it=0
    while [ "$_wait" != "0" ] && kill -0 "$_ip" 2>/dev/null && [ "$_it" -lt "$_wait" ]; do
        sleep 0.1
        _it=$((_it + 1))
    done
    if [ "$_wait" = "0" ]; then
        log "insmod fired (fast, no wait)"
    elif kill -0 "$_ip" 2>/dev/null; then
        kill -9 "$_ip" 2>/dev/null
        log "insmod no-return >6s, continue"
    else
        RC=$(tr -dc '0-9' < "$STAGE/insmod.rc" 2>/dev/null)
        [ -z "$RC" ] && RC=1
        log "insmod rc=$RC"
    fi
    rm -f "$STAGE/insmod.rc" 2>/dev/null
    if module_live; then
        log "kernelsu is live"
        KSU_LOADED=1
        RC=0
    fi
fi
progress 75

# ---- ksud late-load (in u:r:ksu:s0 context, safe /dev/null redir & waited) --
# ko 在 init 之後用 call_usermodehelper 自己拉起 `/data/adb/ksud late-load`
# （子進程 cred 換成 ksu_cred + u:r:ksu:s0，UMH_NO_WAIT），SELinux 規則、白名單與
# enforcing 還原都由 ksud 收尾；這裡只確認常駐，不能再跑一次 late-load。
_i=0
while [ "$_i" -lt 100 ]; do
    pidof ksud >/dev/null 2>&1 && break
    sleep 0.1
    _i=$((_i + 1))
done
log "ksud resident (waited ${_i}00ms), late-load owned by kernel UMH"
progress 90

# ---- 管理器由 watchdog 在 ksu 域負責開；父殼不碰，避免把它關掉 -------------


# ---- self check + completion ------------------------------------------------
health_report
if [ "$_k" = "yes" ] || [ "$KSU_LOADED" = "1" ]; then
    RESULT=ok
    mark_done
    progress 100
    trap - EXIT INT TERM
    exit 0
else
    log "ERROR: kernelsu not live (sysfs=/proc, insmod rc=${RC:-?})"
    RESULT=failed
    mark_done
    trap - EXIT INT TERM
    exit 1
fi
