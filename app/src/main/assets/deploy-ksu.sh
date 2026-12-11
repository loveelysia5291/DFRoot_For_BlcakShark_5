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

kmsg_log() {
    echo "dfroot-ksu: $*" > /dev/kmsg 2>/dev/null || true
}

adopt_zygote_env() {
    _z=$(pidof zygote64 zygote 2>/dev/null | awk '{print $1; exit}')
    [ -z "$_z" ] && return 1
    _env=/data/local/tmp/dfroot.zygote.env.$$
    if ! tr '\0' '\n' < "/proc/$_z/environ" > "$_env" 2>/dev/null; then
        rm -f "$_env" 2>/dev/null
        return 1
    fi
    while IFS= read -r kv; do
        case "$kv" in
            BOOTCLASSPATH=*|DEX2OATBOOTCLASSPATH=*|SYSTEMSERVERCLASSPATH=*|STANDALONE_SYSTEMSERVER_JARS=*|ANDROID_ROOT=*|ANDROID_DATA=*|ANDROID_ART_ROOT=*|ANDROID_I18N_ROOT=*|ANDROID_TZDATA_ROOT=*|ANDROID_STORAGE=*|EXTERNAL_STORAGE=*)
                export "$kv" 2>/dev/null
                ;;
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

mark_done() {
    [ "$DONE_WRITTEN" = "1" ] && return 0
    DONE_WRITTEN=1
    _line="DEPLOY_DONE $(date) result=$RESULT"
    kmsg_log "$_line manager=$MGR_PKG ksud_rc=${KSUD_RC:-?}"
    run_in_ksu_ctx /system/bin/sh -c '
        _done="$1"; _mirror="$2"; _log1="$3"; _stage="$4"; _line="$5"
        echo "$_line" > "$_mirror" 2>/dev/null
        echo "$_line" > "$_done" 2>/dev/null
        echo "$_line" >> "$_log1" 2>/dev/null
        _owner=$(stat -c "%u:%g" "$_stage" 2>/dev/null)
        for _f in "$_done" "$_log1"; do
            [ -e "$_f" ] || continue
            chmod 0644 "$_f" 2>/dev/null
            [ -n "$_owner" ] && chown "$_owner" "$_f" 2>/dev/null
        done
        chmod 0666 "$_done" 2>/dev/null
    ' _ "$DONE_MARKER" "$MIRROR_DONE" "$LOG1" "$STAGE" "$_line" >/dev/null 2>&1 || {
        echo "$_line" > "$MIRROR_DONE" 2>/dev/null
        echo "$_line" > "$DONE_MARKER" 2>/dev/null
        chmod 0666 "$DONE_MARKER" 2>/dev/null
    }
}

trap 'mark_done; exit 1' EXIT INT TERM

log "=== deploy-ksu.sh start pid=$$ date=$(date) ==="
log "DEPLOY_BUILD=offfix51 ksu-handover whitelist-zygote-env ksu-ctx-done"

if [ "$(id -u 2>/dev/null || echo 0)" != "0" ]; then
    echo root > /proc/dfroot_su 2>/dev/null
fi
if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
    log "FATAL: not root (uid != 0); aborting"
    exit 1
fi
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

mkdir -p "$ADBDIR/lib" /data/adb/modules 2>/dev/null
cp -f "$KSUD" "$KSUD_INSTALL" 2>/dev/null
chmod 0755 "$KSUD_INSTALL" 2>/dev/null
chown 0:0 "$KSUD_INSTALL" 2>/dev/null
chcon u:object_r:system_file:s0 "$KSUD_INSTALL" 2>/dev/null
[ -x "$KSUD_INSTALL" ] || { log "FATAL: ksud not executable after install"; exit 1; }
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
    KSU_LOADED=1
    RC=0
else
    _wait=60
    [ -f "$STAGE/fast.path" ] && _wait=0
    log "insmod start (handover to ksud)"
    rm -f "$STAGE/insmod.rc" 2>/dev/null
    ( "$INSMOD" "$KSUKO" spoof_uname=0 >/dev/null 2>&1 ; echo "$?" > "$STAGE/insmod.rc" 2>/dev/null ) &
    _ip=$!
    _it=0
    while [ "$_wait" != "0" ] && kill -0 "$_ip" 2>/dev/null && [ "$_it" -lt "$_wait" ]; do
        sleep 0.1
        _it=$((_it + 1))
    done
    if [ "$_wait" != "0" ] && kill -0 "$_ip" 2>/dev/null; then
        kill -9 "$_ip" 2>/dev/null
    fi
    RC=$(tr -dc '0-9' < "$STAGE/insmod.rc" 2>/dev/null)
    rm -f "$STAGE/insmod.rc" 2>/dev/null
    if module_live; then
        KSU_LOADED=1
        RC=0
    fi
fi
progress 75

KSUD_BIN="$KSUD_INSTALL"
[ -x "$KSUD_BIN" ] || KSUD_BIN="$KSUD"

run_in_ksu_ctx "$KSUD_BIN" late-load --allow-shell --package-name "$MGR_PKG" >/dev/null 2>&1
KSUD_RC=$?
if [ "$KSUD_RC" != "0" ]; then
    run_in_ksu_ctx "$KSUD_BIN" late-load --package-name "$MGR_PKG" >/dev/null 2>&1
    KSUD_RC=$?
fi

_waited=0
_max_wait=150
sleep 0.2
while is_late_load_running; do
    _waited=$((_waited + 1))
    [ "$_waited" -ge "$_max_wait" ] && break
    sleep 0.1
done
progress 90

if module_live || [ "$KSU_LOADED" = "1" ]; then
    RESULT=ok
    mark_done
    progress 100
    trap - EXIT INT TERM
    exit 0
else
    RESULT=failed
    mark_done
    trap - EXIT INT TERM
    exit 1
fi
