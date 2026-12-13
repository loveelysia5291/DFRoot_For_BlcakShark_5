#!/system/bin/sh
# ==============================================================================
# DFRoot -> KernelSU late-load 注入（Black Shark 5/4，4.19 non-GKI，RAM-only）
#
# 流程（單一路徑，不再有 auto_late_load 分支）：
#   搬運 ksud 到 /data/adb/ksud 並比對 md5 -> insmod spoof_uname=0 defer_enforcing=1
#   -> 整支腳本 exec 進 u:r:ksu:s0 -> setenforce 1 -> ksud late-load
#   -> 寫 deploy.done（含 HEALTH）-> 失敗則退回 Permissive 方便重試。
#   exec 後沒有外層 toolbox 殘留，轉強制後不會再有「寫不了日誌、輪詢空轉」。
#
# 日誌只走 stdout + /dev/kmsg（dmesg | grep -E '\[ksu\]|\[ctx\]'），不落地；
# $STAGE 只寫 App 預建的 deploy.done，su 不在 user_de 內新建任何 inode
# （卸載即可清乾淨）。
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
_own=$(stat -c %u:%g "$STAGE" 2>/dev/null)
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
log "DEPLOY_BUILD=6.0.2 exec-domain, enforce only after cur check, kmsg-only logs"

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
    done_write "DEPLOY_DONE $(date) result=ok (already live, no insmod)" \
              "HEALTH launcher=none stage=reentry"
    progress 100
    exit 0
fi

# ---- userspace late-load ------------------------------------------------
# insmod 帶 defer_enforcing=1，內核側不翻 Enforcing；本腳本在切進 u:r:ksu:s0
# 後、跑 ksud late-load 之前就把 SELinux 轉回 Enforcing（整個 late-load 都在
# 強制模式下完成，與原生 GKI KernelSU 一致）。
log "ko: userspace late-load path"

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

echo -n 'u:r:ksu:s0' > /proc/self/attr/exec 2>/dev/null || log "warn: attr/exec not writable, staying in current domain"

exec /system/bin/sh -c '
    K="$1"; P="$2"; D="$3"; O="$4"
    say() {
        echo "[ctx] $*" 2>/dev/null
        [ -w /dev/kmsg ] && printf "[ksu] %s\n" "$*" > /dev/kmsg 2>/dev/null
        return 0
    }
    cur_ctx() { cat /proc/self/attr/current 2>/dev/null; }
    # setenforce 統一入口：失敗訊息進 dmesg，並回報實際 enforce 值
    enf() {
        setenforce "$1" >/dev/null 2>/dev/null
        _e=$(cat /sys/fs/selinux/enforce 2>/dev/null)
        if [ "$_e" != "$1" ]; then
            say "setenforce $1 rejected (enforce=$_e), writing sysfs directly"
            printf "$1" > /sys/fs/selinux/enforce 2>/dev/null
            _e=$(cat /sys/fs/selinux/enforce 2>/dev/null)
        fi
        say "enforce=$_e (want $1) cur=$(cur_ctx)"
        return 0
    }
    say "start cur=$(cur_ctx) insmod done"

    # ksud 內部會用 am 拉起管理器；脫離 App 進程後補回 zygote 的執行環境。
    _zp=$(pidof zygote64 2>/dev/null || pidof zygote 2>/dev/null)
    _zp=$(echo $_zp | cut -d" " -f1)   # pidof 可能回多個 pid，只取第一個
    if [ -n "$_zp" ] && [ -r "/proc/$_zp/environ" ]; then
        _env=$(tr "\000" "\n" < "/proc/$_zp/environ" 2>/dev/null)
        _ifs=$IFS; IFS="
"
        for _kv in $_env; do
            case "${_kv%%=*}" in
                BOOTCLASSPATH|DEX2OATBOOTCLASSPATH|ANDROID_ROOT|ANDROID_DATA|ANDROID_RUNTIME_ROOT|ANDROID_TZDATA_ROOT|ANDROID_ART_ROOT|ANDROID_I18N_ROOT|ANDROID_ASSETS|ANDROID_STORAGE|EXTERNAL_STORAGE|ASEC_MOUNTPOINT)
                    export "$_kv" ;;
            esac
        done
        IFS=$_ifs
        say "env: zygote=$_zp bootclasspath=$(echo "$BOOTCLASSPATH" | cut -c1-40)..."
    else
        say "env: zygote pid=[$_zp] environ unavailable, keep inherited env"
    fi

    # 只有確認已在 u:r:ksu:s0 才敢先翻 Enforcing；否則先完成 late-load 與
    # 落盤，最後才翻（不然一翻強制，ksud 與寫檔全被擋）。
    _in_ksu=0
    case "$(cur_ctx)" in
        u:r:ksu:s0*) _in_ksu=1 ;;
    esac
    if [ "$_in_ksu" = "1" ]; then
        enf 1
    else
        say "cur is not u:r:ksu:s0, enforcing will be restored AFTER late-load"
    fi

    exec 3>/dev/kmsg 2>/dev/null || exec 3>/dev/null
    # 不因 pidof ksud 命中就跳過：late-load 本身負責 Step 14 拉管理器，
    # 只在真的失敗時才記錯誤。
    "$K" late-load --package-name "$P" </dev/null >&3 2>&3
    RC=$?
    say "ksud late-load rc=$RC"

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

    if [ "$RC" != "0" ]; then
        # 失敗退回 Permissive，讓使用者能直接再試一次注入。
        enf 0
        say "late-load failed, permissive restored"
    elif [ "$_in_ksu" != "1" ]; then
        # 沒切進 ksu 域：現在才翻強制（deploy.done 已落盤）
        enf 1
    fi
    say "done enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) cur=$(cur_ctx)"
    exit 0
' sh "$KSUD_INSTALL" "$MGR_PKG" "$DONE_MARKER" "$_own"
