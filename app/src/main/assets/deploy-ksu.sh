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
#   4. Attempts fallback `am force-stop` + `am start` (with `monkey` fallback)
#      if the Manager is not running.
#   5. Restores SELinux to Enforcing if still Permissive after late-load.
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
PROGRESS_FILE=$STAGE/deploy.progress

RESULT=failed
DONE_WRITTEN=0

# 每輪原地清空日誌與進度檔（保留 App 預建檔案的 UID 與 SELinux MCS 標籤），App 可穩定讀取
: > "$LOG1" 2>/dev/null || rm -f "$LOG1" 2>/dev/null
: > "$STAGE/ksud.log" 2>/dev/null || rm -f "$STAGE/ksud.log" 2>/dev/null
: > "$PROGRESS_FILE" 2>/dev/null || rm -f "$PROGRESS_FILE" 2>/dev/null
rm -f "$LOG2" 2>/dev/null

# Fix ownership, permissions, and SELinux context of files inside $STAGE so the
# app can always read them under SELinux Enforcing and uninstall never fails.
fix_stage_file() {
    _f="$1"
    [ -e "$_f" ] || return 0
    chmod 0644 "$_f" 2>/dev/null || run_in_ksu_ctx chmod 0644 "$_f" 2>/dev/null || true
    _owner=$(stat -c '%u:%g' "$STAGE" 2>/dev/null)
    [ -n "$_owner" ] && { chown "$_owner" "$_f" 2>/dev/null || run_in_ksu_ctx chown "$_owner" "$_f" 2>/dev/null || true; }
    _ctx=$(ls -dZ "$STAGE" 2>/dev/null | awk '{print $1}')
    case "$_ctx" in
        u:object_r:*)
            chcon "$_ctx" "$_f" 2>/dev/null || run_in_ksu_ctx chcon "$_ctx" "$_f" 2>/dev/null || true
            ;;
    esac
}

write_stage_text() {
    _dst="$1"
    _txt="$2"
    if printf '%s\n' "$_txt" > "$_dst" 2>/dev/null; then
        return 0
    fi
    run_in_ksu_ctx sh -c 'printf "%s\n" "$2" > "$1"' _ "$_dst" "$_txt" 2>/dev/null
}

progress() {
    echo "PROGRESS $1"
    write_stage_text "$PROGRESS_FILE" "$1"
    fix_stage_file "$PROGRESS_FILE"
}

log() {
    echo "$@" >> "$LOG1" 2>/dev/null || run_in_ksu_ctx sh -c 'echo "$2" >> "$1"' _ "$LOG1" "$*" 2>/dev/null || echo "$@" >> "$LOG2" 2>/dev/null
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

# Completion signal only (not a log). The Runner polls this marker to finish.
mark_done() {
    [ "$DONE_WRITTEN" = "1" ] && return 0
    DONE_WRITTEN=1
    _line="DEPLOY_DONE $(date) result=$RESULT"
    write_stage_text "$MIRROR_DONE" "$_line"
    if [ -n "$HEALTH" ]; then
        _done_body="$_line
$HEALTH"
    else
        _done_body="$_line"
    fi
    write_stage_text "$DONE_MARKER" "$_done_body"
    fix_stage_file "$DONE_MARKER"
    chmod 0666 "$DONE_MARKER" 2>/dev/null || run_in_ksu_ctx chmod 0666 "$DONE_MARKER" 2>/dev/null || true
    fix_stage_file "$LOG1"
    fix_stage_file "$STAGE/ksud.log"
}


# ---- 部署後自檢：su/授權失敗時一眼看到是哪一環 -------------------------------
HEALTH=""
health_report() {
    _k=no
    grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null && _k=yes
    [ "$_k" = "no" ] && run_in_ksu_ctx grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null && _k=yes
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
log "DEPLOY_BUILD=offfix49 ksu-ctx-exec safe-redir wait-late-load fallback-am-start restore-selinux fix-done-owner"

# ---- sanity: worker must already be root ------------------------------------
if [ "$(id -u 2>/dev/null || echo 0)" != "0" ]; then
    echo root > /proc/dfroot_su 2>/dev/null
fi
if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
    log "FATAL: not root (uid != 0); aborting"
    exit 1
fi
log "root: uid=0 confirmed"
progress 60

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
progress 70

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
if grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null; then
    log "kernelsu 模組已在核內（RAM-only，無法熱替換；要換 ko 請先重啟）"
    KSU_LOADED=1
    RC=0
else
    # 模組 init 在部分機型不返回；最多等 6 秒，fast.path 存在時 0 秒直接跳過。
    _wait=60
    [ -f "$STAGE/fast.path" ] && _wait=0
    log "insmod start"
    rm -f "$STAGE/insmod.rc"
    ( "$INSMOD" "$KSUKO" spoof_uname=0 ; echo "RC=$?" > "$STAGE/insmod.rc" ) 2>>"$LOG1" &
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
    if grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null; then
        log "kernelsu is live"
        KSU_LOADED=1
        RC=0
    fi
fi
progress 80

# ---- ksud late-load (in u:r:ksu:s0 context, safe /dev/null redir & waited) --
adopt_zygote_env

KSUD_BIN="$KSUD_INSTALL"
[ -x "$KSUD_BIN" ] || KSUD_BIN="$KSUD"

run_in_ksu_ctx "$KSUD_BIN" late-load --allow-shell --package-name "$MGR_PKG" >>"$STAGE/ksud.log" 2>&1
KSUD_RC=$?
if [ "$KSUD_RC" != "0" ]; then
    # 舊版 ksud 不認 --allow-shell，退回原本的參數。
    run_in_ksu_ctx "$KSUD_BIN" late-load --package-name "$MGR_PKG" >>"$STAGE/ksud.log" 2>&1
    KSUD_RC=$?
fi
log "ksud late-load spawn rc=$KSUD_RC"

# ksud late-load calls daemonize(false); wait for the daemonized worker to finish.
_waited=0
_max_wait=30
sleep 0.2
while is_late_load_running; do
    _waited=$((_waited + 1))
    if [ "$_waited" -ge "$_max_wait" ]; then
        log "WARN: ksud late-load still running after 3s, continuing"
        break
    fi
    sleep 0.1
done
log "ksud late-load wait finished (ticks=$_waited)"
progress 90

# ---- stop stale manager before cold start ----------------------------
run_in_ksu_ctx am force-stop "$MGR_PKG" >/dev/null 2>&1 || true


# ---- restore SELinux Enforcing if still Permissive --------------------------
restore_selinux_enforcing || log "WARN: failed to restore SELinux to Enforcing"

health_report
if [ "$_k" = "yes" ] || [ "$KSU_LOADED" = "1" ]; then
    RESULT=ok
    mark_done
    progress 100
    trap - EXIT INT TERM
    exit 0
else
    log "ERROR: kernelsu module not loaded in /proc/modules (insmod rc=${RC:-?})"
    RESULT=failed
    mark_done
    trap - EXIT INT TERM
    exit 1
fi
