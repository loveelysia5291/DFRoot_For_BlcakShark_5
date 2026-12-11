#!/system/bin/sh

export PATH=/debug_ramdisk:/system/xbin:/system/bin:/sbin:/vendor/bin
export SHELL=/system/bin/sh

STAGE=/data/user_de/0/df.root
PREFS=$STAGE/shared_prefs/dfroot.xml
DONE_MARKER=$STAGE/deploy.done
MIRROR_DONE=/data/local/tmp/ksu-deploy.done
ADBDIR=/data/adb/ksu
KSUD_INSTALL=/data/adb/ksud
KSU_SU=$ADBDIR/bin/su
KSUKO=$STAGE/ksu.ko
KSUD=$STAGE/ksud
LOG1=$STAGE/deploy.log

RESULT=failed
DONE_WRITTEN=0

module_live() {
    [ -d /sys/module/kernelsu ] || [ -d /sys/module/ksu ]
}

log() {
    echo "$@" >> "$LOG1" 2>/dev/null
    echo "[ksu] $@" 2>/dev/null
}

adopt_zygote_env() {
    _z=$(pidof zygote64 zygote 2>/dev/null | awk '{print $1; exit}')
    [ -z "$_z" ] && return 1
    _env=/data/local/tmp/dfroot.zygote.env.$$
    tr '\0' '\n' < "/proc/$_z/environ" > "$_env" 2>/dev/null || { rm -f "$_env" 2>/dev/null; return 1; }
    while IFS= read -r kv; do
        case "$kv" in
            BOOTCLASSPATH=*|DEX2OATBOOTCLASSPATH=*|SYSTEMSERVERCLASSPATH=*|STANDALONE_SYSTEMSERVER_JARS=*|ANDROID_ROOT=*|ANDROID_DATA=*|ANDROID_ART_ROOT=*|ANDROID_I18N_ROOT=*|ANDROID_TZDATA_ROOT=*|ANDROID_STORAGE=*|EXTERNAL_STORAGE=*)
                export "$kv" 2>/dev/null
                ;;
        esac
    done < "$_env"
    rm -f "$_env" 2>/dev/null
}

is_late_load_running() {
    for _p in /proc/[0-9]*; do
        [ -r "$_p/cmdline" ] || continue
        case "$(tr '\0' ' ' < "$_p/cmdline" 2>/dev/null)" in
            *ksud*late-load*) return 0 ;;
        esac
    done
    return 1
}

mark_done() {
    [ "$DONE_WRITTEN" = "1" ] && return 0
    DONE_WRITTEN=1
    _line="DEPLOY_DONE $(date) result=$RESULT"
    echo "dfroot-ksu: $_line manager=$MGR_PKG ksud_rc=${KSUD_RC:-?} ctx=$(id -Z 2>/dev/null)" > /dev/kmsg 2>/dev/null || true
    echo "$_line" > "$MIRROR_DONE" 2>/dev/null
    echo "$_line" > "$DONE_MARKER" 2>/dev/null
    echo "$_line" >> "$LOG1" 2>/dev/null
    _owner=$(stat -c '%u:%g' "$STAGE" 2>/dev/null)
    for _f in "$DONE_MARKER" "$LOG1"; do
        [ -e "$_f" ] || continue
        chmod 0644 "$_f" 2>/dev/null
        [ -n "$_owner" ] && chown "$_owner" "$_f" 2>/dev/null
    done
    chmod 0666 "$DONE_MARKER" 2>/dev/null
}

if [ "$1" = "--post-insmod" ]; then
    MGR_PKG="${2:-me.weishu.kernelsu}"
    trap 'mark_done; exit 1' EXIT INT TERM
    adopt_zygote_env

    KSUD_BIN="$KSUD_INSTALL"
    [ -x "$KSUD_BIN" ] || KSUD_BIN="$KSUD"

    "$KSUD_BIN" late-load --allow-shell --package-name "$MGR_PKG" >/dev/null 2>&1
    KSUD_RC=$?
    if [ "$KSUD_RC" != "0" ]; then
        "$KSUD_BIN" late-load --package-name "$MGR_PKG" >/dev/null 2>&1
        KSUD_RC=$?
    fi

    _w=0
    sleep 0.2
    while is_late_load_running; do
        _w=$((_w + 1))
        [ "$_w" -ge 150 ] && break
        sleep 0.1
    done

    if module_live; then
        RESULT=ok
        mark_done
        echo "PROGRESS 100"
        trap - EXIT INT TERM
        exit 0
    fi
    RESULT=failed
    mark_done
    trap - EXIT INT TERM
    exit 1
fi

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

rm -f "$LOG1" "$STAGE/ksud.log" 2>/dev/null
trap 'mark_done; exit 1' EXIT INT TERM

log "=== deploy-ksu.sh start pid=$$ date=$(date) ==="
log "DEPLOY_BUILD=offfix54 ksu-bin-su-file-ctx"
log "ctx=$(id -Z 2>/dev/null) arg0=$0"

MGR_PKG=""
[ -f "$STAGE/manager.package" ] && MGR_PKG=$(head -n1 "$STAGE/manager.package" 2>/dev/null | tr -d '\r\n ')
if [ -z "$MGR_PKG" ] && [ -f "$PREFS" ]; then
    MGR_PKG=$(sed -n 's/.*name="su_manager"[^>]*value="\([^"]*\)".*/\1/p' "$PREFS" 2>/dev/null | head -n1)
    [ -z "$MGR_PKG" ] && MGR_PKG=$(sed -n 's/.*name="su_manager">\([^<]*\)<\/string>.*/\1/p' "$PREFS" 2>/dev/null | head -n1)
fi
[ -z "$MGR_PKG" ] && MGR_PKG=me.weishu.kernelsu
log "manager package: $MGR_PKG"

for f in "$KSUKO" "$KSUD"; do
    [ -f "$f" ] || { log "FATAL: missing $f"; exit 1; }
done

mkdir -p "$ADBDIR/bin" "$ADBDIR/lib" /data/adb/modules 2>/dev/null
cp -f "$KSUD" "$KSUD_INSTALL" 2>/dev/null
chmod 0755 "$KSUD_INSTALL" 2>/dev/null
chown 0:0 "$KSUD_INSTALL" 2>/dev/null
chcon u:object_r:system_file:s0 "$KSUD_INSTALL" 2>/dev/null

rm -f "$KSU_SU" 2>/dev/null
cp -f "$KSUD_INSTALL" "$KSU_SU" 2>/dev/null
chmod 0755 "$KSU_SU" 2>/dev/null
chown 0:0 "$KSU_SU" 2>/dev/null
chcon u:object_r:system_file:s0 "$KSU_SU" 2>/dev/null
sleep 1

INSMOD=insmod
[ -x /vendor/bin/insmod ] && INSMOD=/vendor/bin/insmod
[ -x /system/bin/insmod ] && [ "$INSMOD" = "insmod" ] && INSMOD=/system/bin/insmod

if ! module_live; then
    _wait=60
    [ -f "$STAGE/fast.path" ] && _wait=0
    log "insmod start"
    ( "$INSMOD" "$KSUKO" spoof_uname=0 >/dev/null 2>&1 ) &
    _ip=$!
    _it=0
    while [ "$_wait" != "0" ] && kill -0 "$_ip" 2>/dev/null && [ "$_it" -lt "$_wait" ]; do
        sleep 0.1
        _it=$((_it + 1))
    done
    [ "$_wait" != "0" ] && kill -0 "$_ip" 2>/dev/null && kill -9 "$_ip" 2>/dev/null
fi

"$KSU_SU" -c "DFROOT_DETACHED=1 /system/bin/sh '$0' --post-insmod '$MGR_PKG'" >/dev/null 2>&1
if [ "$?" = "0" ]; then
    trap - EXIT INT TERM
    exit 0
fi

RESULT=failed
mark_done
trap - EXIT INT TERM
exit 1
