#!/system/bin/sh

export PATH=/debug_ramdisk:/system/xbin:/system/bin:/sbin:/vendor/bin
export SHELL=/system/bin/sh

STAGE=/data/user_de/0/df.root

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

rm -f "$LOG1" "$LOG2" "$STAGE/ksud.log" 2>/dev/null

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

run_in_ksu_ctx() {
    (
        if [ -w /proc/self/attr/exec ]; then
            printf 'u:r:ksu:s0' > /proc/self/attr/exec 2>/dev/null || true
        fi
        exec "$@"
    )
}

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

fix_stage_file() {
    _f="$1"
    [ -e "$_f" ] || return 0
    chmod 0644 "$_f" 2>/dev/null
    _owner=$(stat -c '%u:%g' "$STAGE" 2>/dev/null)
    [ -n "$_owner" ] && chown "$_owner" "$_f" 2>/dev/null
}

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
log "DEPLOY_BUILD=offfix50 ksu-auto-launch zygote-pre-insmod safe-redir wait-15s fix-done-owner"

if [ "$(id -u 2>/dev/null || echo 0)" != "0" ]; then
    echo root > /proc/dfroot_su 2>/dev/null
fi
if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
    log "FATAL: not root (uid != 0); aborting"
    exit 1
fi
log "root: uid=0 confirmed"
progress 40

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

for f in "$KSUKO" "$KSUD"; do
    if [ ! -f "$f" ]; then
        log "FATAL: staged payload missing: $f"
        exit 1
    fi
done
log "payloads present: ksu.ko=$(wc -c < "$KSUKO") ksud=$(wc -c < "$KSUD")"

mkdir -p "$ADBDIR/lib" /data/adb/modules 2>/dev/null
cp -f "$KSUD" "$KSUD_INSTALL" 2>/dev/null
chmod 0755 "$KSUD_INSTALL" 2>/dev/null
chown 0:0 "$KSUD_INSTALL" 2>/dev/null
chcon u:object_r:system_file:s0 "$KSUD_INSTALL" 2>/dev/null
[ -x "$KSUD_INSTALL" ] || { log "FATAL: ksud not executable after install"; exit 1; }
log "ksud installed -> $KSUD_INSTALL"
progress 60

adopt_zygote_env
log "zygote env: BOOTCLASSPATH=${BOOTCLASSPATH:+ok}"

if [ -x /vendor/bin/insmod ]; then
    INSMOD=/vendor/bin/insmod
elif [ -x /system/bin/insmod ]; then
    INSMOD=/system/bin/insmod
else
    INSMOD=insmod
fi

KSU_LOADED=0
RC=1
if module_live; then
    log "kernelsu 模組已在核內（RAM-only，無法熱替換；要換 ko 請先重啟）"
    KSU_LOADED=1
    RC=0
else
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
    if module_live; then
        log "kernelsu is live"
        KSU_LOADED=1
        RC=0
    fi
fi
progress 75

KSUD_BIN="$KSUD_INSTALL"
[ -x "$KSUD_BIN" ] || KSUD_BIN="$KSUD"

log "ksu ctx check: $(run_in_ksu_ctx id -Z 2>/dev/null)"

run_in_ksu_ctx "$KSUD_BIN" late-load --allow-shell --package-name "$MGR_PKG" >/dev/null 2>&1
KSUD_RC=$?
if [ "$KSUD_RC" != "0" ]; then
    run_in_ksu_ctx "$KSUD_BIN" late-load --package-name "$MGR_PKG" >/dev/null 2>&1
    KSUD_RC=$?
fi
log "ksud late-load spawn rc=$KSUD_RC"

_waited=0
_max_wait=150
sleep 0.2
while is_late_load_running; do
    _waited=$((_waited + 1))
    if [ "$_waited" -ge "$_max_wait" ]; then
        log "WARN: ksud late-load still running after 15s, continuing"
        break
    fi
    sleep 0.1
done
log "ksud late-load wait finished (ticks=$_waited)"
progress 90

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
