#!/system/bin/sh
# ==============================================================================
# DFRoot -> KernelSU late-load deployment (Black Shark 4/5, SHARK 4.19)
# kernel 4.19.113-perf, non-GKI, RAM-only.
#
# Build: 5.1.9.5-post
#   1. Splits the run in two processes: the main shell only resolves the manager,
#      checks payloads and installs ksud, then spawns `--post` in a NEW session
#      and exits. Everything that touches insmod/ksud/am runs in that worker.
#      (On H0 the main shell is gone the instant the module goes live: empty
#       deploy.done, EXIT trap never ran, no insmod in ps. A process created
#       BEFORE the module loads and setsid'd away is the only thing that
#       survives that moment.)
#   2. Transitions ksud into u:r:ksu:s0 via /proc/self/attr/exec before exec.
#   3. Directs ksud log into pre-created $STAGE/ksud.log (not /data/local/tmp)
#      while keeping stdout/stderr on /dev/null for am commands.
#   4. Waits for the daemonized `ksud late-load` process to finish (up to 3s).
#   5. force-stops the Manager the moment the module goes live (tail of the run) so
#      it re-reads the kernel side instead of showing a stale "not rooted" state;
#      the app then cold-starts it from the foreground.
#   6. Never touches SELinux enforcing: ksu restores it on its own
#      (dmesg: defer_enforcing ... services event primary, 60s safety net).
#   7. Restores $DONE_MARKER permissions/owner to match $STAGE in mark_done()
#      to prevent uninstall code 39 / mkdirs failed on reinstall.
#   8. Every exec-based fallback is wrapped in tmo, so a blocked su/ksud/am
#      can never freeze the worker (that is how 5.1.9.3 died silently).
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
    # $0 有可能是 "sh"（被 sh -c 包起來執行時），所以優先用固定路徑重跑自己。
    _self="$STAGE/deploy-magisk.sh"
    [ -f "$_self" ] || _self="$0"
    if command -v setsid >/dev/null 2>&1; then
        setsid sh "$_self" "$@" < /dev/null > /dev/null 2>&1 &
    else
        sh "$_self" "$@" < /dev/null > /dev/null 2>&1 &
    fi
    exit 0
fi
trap '' PIPE HUP

# ---- 模式：main / post -------------------------------------------------------
# main：解析管理器 → payload 檢查 → 裝 ksud → 開 post worker → 自己退出。
# post：在獨立 session 內做 insmod → ksud late-load → 開管理器 → 落 done marker。
# 為什麼要分：H0 上模組一進核，主殼這條進程樹就會被整條收掉（deploy.done 0 bytes、
# EXIT trap 沒跑、ps 沒有 insmod），只留下「kernelsu is live」一行。所以 insmod 之後
# 的每一步都必須由「模組載入之前就已經存在、且已 setsid 出去」的進程來做。
DFROOT_MODE=main
case "$1" in
    --post) DFROOT_MODE=post ;;
    --tail) DFROOT_MODE=tail ;;
esac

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
# post worker 不能清：它接手時主殼剛寫完前置日誌，清掉就看不到前因。
if [ "$DFROOT_MODE" = "main" ]; then
    : > "$LOG1" 2>/dev/null || rm -f "$LOG1" 2>/dev/null
    : > "$STAGE/ksud.log" 2>/dev/null || rm -f "$STAGE/ksud.log" 2>/dev/null
    : > "$PROGRESS_FILE" 2>/dev/null || rm -f "$PROGRESS_FILE" 2>/dev/null
    rm -f "$LOG2" 2>/dev/null
fi

# 預先快取 timeout 可用性與 $STAGE 的擁有者 / SELinux context，避免每次 progress() 重複查詢
if command -v timeout >/dev/null 2>&1; then
    _HAS_TMO=1
else
    _HAS_TMO=0
fi
_STAGE_OWNER=$(stat -c '%u:%g' "$STAGE" 2>/dev/null)
_STAGE_CTX=$(ls -dZ "$STAGE" 2>/dev/null | awk '{print $1}')

# 讀 /proc/<pid>/cmdline 有機會卡在 D 狀態的進程上，一卡住整支腳本就沒有輸出。
# 所有會碰 /proc 或外部二進位的探測都包一層 timeout，寧可拿空值也不要掛掉。
tmo() {
    _t=$1; shift
    if [ "$_HAS_TMO" = "1" ]; then
        timeout "$_t" "$@"
    else
        "$@"
    fi
}

# Fix ownership, permissions, and SELinux context of files inside $STAGE so the
# app can always read them under SELinux Enforcing and uninstall never fails.
fix_stage_file() {
    _f="$1"
    [ -e "$_f" ] || return 0
    chmod 0644 "$_f" 2>/dev/null || tmo 3 run_in_ksu_ctx chmod 0644 "$_f" 2>/dev/null || true
    [ -n "$_STAGE_OWNER" ] && { chown "$_STAGE_OWNER" "$_f" 2>/dev/null || tmo 3 run_in_ksu_ctx chown "$_STAGE_OWNER" "$_f" 2>/dev/null || true; }
    case "$_STAGE_CTX" in
        u:object_r:*)
            chcon "$_STAGE_CTX" "$_f" 2>/dev/null || tmo 3 run_in_ksu_ctx chcon "$_STAGE_CTX" "$_f" 2>/dev/null || true
            ;;
    esac
}

write_stage_text() {
    _dst="$1"
    _txt="$2"
    if printf '%s\n' "$_txt" > "$_dst" 2>/dev/null; then
        return 0
    fi
    tmo 3 run_in_ksu_ctx sh -c 'printf "%s\n" "$2" > "$1"' _ "$_dst" "$_txt" 2>/dev/null
}

progress() {
    echo "PROGRESS $1"
    write_stage_text "$PROGRESS_FILE" "$1"
    fix_stage_file "$PROGRESS_FILE"
}

log() {
    echo "$@" >> "$LOG1" 2>/dev/null || tmo 3 run_in_ksu_ctx sh -c 'echo "$2" >> "$1"' _ "$LOG1" "$*" 2>/dev/null || echo "$@" >> "$LOG2" 2>/dev/null
    echo "[ksu] $@" 2>/dev/null
}

# Inherit zygote environ (BOOTCLASSPATH, etc.) so ksud and `am` can run;
# the root worker otherwise runs with a minimal environment.
adopt_zygote_env() {
    _z=$(tmo 2 pidof zygote64 zygote 2>/dev/null | awk '{print $1; exit}')
    if [ -z "$_z" ]; then
        return 1
    fi
    _env=/data/local/tmp/dfroot.zygote.env.$$
    if ! tmo 2 sh -c 'tr "\0" "\n" < "$1" > "$2"' _ "/proc/$_z/environ" "$_env" 2>/dev/null; then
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
# 先用 pidof ksud 鎖定目標 PID，再對該進程 cmdline 做 tmo + tr '\0' ' '，
# 避開掃描全部 /proc/[0-9]* 觸發大量 fork/D 狀態，也避免 Bionic regex 在 \0 截斷。
is_late_load_running() {
    for _p in $(tmo 2 pidof ksud 2>/dev/null); do
        _cmd=$(tmo 1 head -c 512 "/proc/$_p/cmdline" 2>/dev/null | tr '\0' ' ')
        case "$_cmd" in
            *late-load*) return 0 ;;
        esac
    done
    return 1
}

# SELinux enforcing 已交還 ksu（defer_enforcing），本腳本不再碰。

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
    tmo 2 grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null && _k=yes
    [ "$_k" = "no" ] && tmo 2 run_in_ksu_ctx grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null && _k=yes
    _ksud=missing
    [ -f /data/adb/ksud ] && _ksud="$(wc -c < /data/adb/ksud)B"
    [ -x /data/adb/ksud ] && _ksud="$_ksud+exec"
    _kd=no
    for _p in $(tmo 3 ps -A -o PID,NAME 2>/dev/null | awk '$2=="ksud"{print $1}'); do
        _kd="yes:$_p"
        break
    done
    _al=none
    [ -f /data/adb/ksu/allowlist ] && _al="$(wc -c < /data/adb/ksu/allowlist)B"
    log "PHASE health/su"
    _su=$(tmo 5 env PATH="$PATH:/data/adb/ksu/bin" sh -c 'su -c id' 2>&1 | head -n1)
    [ -z "$_su" ] && _su="(no output)"
    _en=$(getenforce 2>/dev/null)
    HEALTH="HEALTH kernel=$_k ksud=$_ksud ksud_running=$_kd allowlist=$_al selinux=${_en:-?}
HEALTH su_test: $_su
HEALTH manager=$MGR_PKG"
    log "$HEALTH"
}

# ---- 開管理器（沒開才開）---------------------------------------------------
# force-stop 由 post_phase 開頭那支 8 秒小工在模組進核後執行，位置在整個部署的尾端，
# 管理器會被關掉重讀核心狀態，不會停在「未獲取 root」。
launch_manager() {
    _pkg="$1"
    _mgr_pid() {
        tmo 3 pidof "$_pkg" 2>/dev/null && return 0
        tmo 3 ps -A -o PID,NAME 2>/dev/null | awk -v p="$_pkg" '$2==p{print $1; exit}'
    }
    # force-stop 已由 post_phase 開頭那支 8 秒小工負責（模組進核後才關），
    # 這裡只負責「沒開就開」，避免把使用者正在看的畫面關掉。
    if [ -n "$(_mgr_pid)" ]; then
        log "manager already running: $_pkg"
        return 0
    fi
    tmo 12 run_in_ksu_ctx am start -a android.intent.action.MAIN \
        -c android.intent.category.LAUNCHER -p "$_pkg" \
        -e section modules --activity-clear-task >/dev/null 2>&1
    sleep 0.3
    [ -n "$(_mgr_pid)" ] || tmo 12 run_in_ksu_ctx am start -n "$_pkg/.ui.MainActivity" -e section modules >/dev/null 2>&1
    if [ -n "$(_mgr_pid)" ]; then
        log "manager opened: $_pkg"
    else
        log "WARN: manager not opened ($_pkg)"
    fi
}

# ---- manager package --------------------------------------------------------
resolve_mgr_pkg() {
    MGR_PKG=""
    if [ -f "$STAGE/manager.package" ]; then
        MGR_PKG=$(head -n1 "$STAGE/manager.package" 2>/dev/null | tr -d '\r\n ')
    fi
    if [ -z "$MGR_PKG" ] && [ -f "$PREFS" ]; then
        MGR_PKG=$(sed -n 's/.*name="su_manager"[^>]*value="\([^"]*\)".*/\1/p' "$PREFS" 2>/dev/null | head -n1)
        [ -z "$MGR_PKG" ] && MGR_PKG=$(sed -n 's/.*name="su_manager">\([^<]*\)<\/string>.*/\1/p' "$PREFS" 2>/dev/null | head -n1)
    fi
    [ -z "$MGR_PKG" ] && MGR_PKG=me.weishu.kernelsu
}
# ---- 尾段 worker：等模組 → 等 ksud 做完 → force-stop → 開管理器 ---------------
tail_phase() {
    resolve_mgr_pkg
    _n=0
    while [ "$_n" -lt 200 ]; do
        tmo 1 grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null && break
        _n=$((_n + 1)); sleep 0.05
    done
    if [ "$_n" -ge 200 ]; then
        log "tail: module 未進核，放棄"
        return 1
    fi
    # ksud late-load 由 KSU 自己的 init 拉起：先看到進程、再等它消失，就是做完的信號。
    _saw=0; _t=0
    while [ "$_t" -lt 200 ]; do
        if [ -n "$(tmo 1 pidof ksud 2>/dev/null)" ]; then
            _saw=1
        elif [ "$_saw" = "1" ]; then
            break
        elif [ "$_t" -ge 30 ]; then
            break    # 1.5s 內沒看到 ksud：模組 init 沒拉，直接往下
        fi
        _t=$((_t + 1)); sleep 0.05
    done
    adopt_zygote_env
    log "tail: module live, ksud saw=$_saw ticks=$_t -> reset manager"
    tmo 12 run_in_ksu_ctx am force-stop "$MGR_PKG" >/dev/null 2>&1 || true
    sleep 0.3
    launch_manager "$MGR_PKG"
    return 0
}

if [ "$DFROOT_MODE" = "tail" ]; then
    tail_phase
    exit $?
fi

trap 'mark_done; exit 1' EXIT INT TERM

log "=== deploy-ksu.sh start pid=$$ date=$(date) mode=$DFROOT_MODE ==="
log "DEPLOY_BUILD=5.1.9.5-post ksu-ctx-exec wait-late-load no-selinux-touch insmod-dump post-worker"

# ---- sanity: worker must already be root ------------------------------------
if [ "$(id -u 2>/dev/null || echo 0)" != "0" ]; then
    echo root > /proc/dfroot_su 2>/dev/null
fi
if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
    log "FATAL: not root (uid != 0); aborting"
    exit 1
fi
log "root: uid=0 confirmed"
log "PHASE manager"
[ "$DFROOT_MODE" = "main" ] && progress 60

resolve_mgr_pkg
log "manager package: $MGR_PKG"

# ---- payload presence -------------------------------------------------------
for f in "$KSUKO" "$KSUD"; do
    if [ ! -f "$f" ]; then
        log "FATAL: staged payload missing: $f"
        exit 1
    fi
done
_KMD5=$(md5sum "$KSUKO" 2>/dev/null | cut -d' ' -f1)
log "payloads present: ksu.ko=$(wc -c < "$KSUKO") ksud=$(wc -c < "$KSUD") md5=${_KMD5:-?}"
# 使用者常常只傳 dmesg：把 ksu.ko 的 md5 也寫進內核日誌，一眼看出符號表有沒有改到。
echo "dfroot: ksu.ko md5=${_KMD5:-?} release=$(uname -r)" > /dev/kmsg 2>/dev/null

# ---- install ksud under /data/adb -------------------------------------------
mkdir -p "$ADBDIR/lib" /data/adb/modules 2>/dev/null
cp -f "$KSUD" "$KSUD_INSTALL" 2>/dev/null
chmod 0755 "$KSUD_INSTALL" 2>/dev/null
chown 0:0 "$KSUD_INSTALL" 2>/dev/null
chcon u:object_r:system_file:s0 "$KSUD_INSTALL" 2>/dev/null
[ -x "$KSUD_INSTALL" ] || { log "FATAL: ksud not executable after install"; exit 1; }
log "ksud installed -> $KSUD_INSTALL"
progress 70

# ---- 後段 worker：insmod → ksud late-load → 開管理器 ------------------------
# 這裡整段都在 --post 模式的獨立 session 內跑。任何一步被卡住都不會拖住主殼，
# 而且每一步都有 log，下次看 deploy.log / dfroot-deploy.log 就知道停在哪。
post_phase() {
    echo "post:$$" > /data/local/tmp/dfroot-post.pid 2>/dev/null

    # 尾段 worker（--tail）：在模組載入前就 setsid 出去，本 worker 被帶走也照跑。
    # 它盯 /proc/modules 等模組進核，再等 ksud 進程退場（＝late-load 真的做完），
    # 那一刻才 force-stop 管理器並開起來 —— 全程事件驅動，沒有倒數。
    _tself="$STAGE/deploy-magisk.sh"
    [ -f "$_tself" ] || _tself="$0"
    if command -v setsid >/dev/null 2>&1; then
        setsid sh "$_tself" --tail < /dev/null >>"$STAGE/tail.out" 2>&1 &
    else
        sh "$_tself" --tail < /dev/null >>"$STAGE/tail.out" 2>&1 &
    fi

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
    if tmo 2 grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null; then
        log "kernelsu 模組已在核內（RAM-only，無法熱替換；要換 ko 請先重啟）"
        KSU_LOADED=1
        RC=0
    else
        log "PHASE insmod"
        rm -f "$STAGE/insmod.rc" "$STAGE/insmod.out"
        # 模組 init 會把載入它的進程一起拖住、甚至連帶收掉，所以 insmod 一律丟到自己
        # 的 session 裡：本腳本就算被殺，模組還是會載完（H0/uapi6 就是這樣活下來的）。
        _ins="\"$INSMOD\" \"$KSUKO\" spoof_uname=0 >\"$STAGE/insmod.out\" 2>&1; echo RC=\$? >\"$STAGE/insmod.rc\""
        if command -v setsid >/dev/null 2>&1; then
            setsid sh -c "$_ins" < /dev/null > /dev/null 2>&1 &
        else
            sh -c "$_ins" < /dev/null > /dev/null 2>&1 &
        fi
        # 完全不看子進程死活，只輪詢 /proc/modules；每秒一行心跳，腳本若被殺，
        # 日誌會停在最後一次心跳，下次一眼看出它活到第幾秒。
        _it=0
        while [ "$_it" -lt 75 ]; do
            if tmo 1 grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null; then
                KSU_LOADED=1
                RC=0
                log "kernelsu is live after ${_it}00ms"
                break
            fi
            _it=$((_it + 1))
            [ $((_it % 10)) -eq 0 ] && log "insmod wait ${_it}00ms modules=no"
            sleep 0.1
        done
        if [ "$KSU_LOADED" != "1" ]; then
            RC=$(tr -dc '0-9' < "$STAGE/insmod.rc" 2>/dev/null)
            [ -z "$RC" ] && RC=1
            log "insmod not live after 7.5s rc=$RC"
            log "insmod.out: $(tmo 2 sh -c 'tr "\n" "|" < "$1" | head -c 600' _ "$STAGE/insmod.out" 2>/dev/null)"
            log "dmesg(insmod): $(tmo 5 sh -c "dmesg | grep -iE 'kernelsu|ksu|insmod|module' | tail -n 15" | tr '\n' '|')"
        fi
        [ -s "$STAGE/insmod.out" ] && log "insmod.out: $(tmo 2 sh -c 'tr "\n" "|" < "$1" | head -c 400' _ "$STAGE/insmod.out" 2>/dev/null)"
        rm -f "$STAGE/insmod.rc" 2>/dev/null
        if tmo 3 grep -qE '^(kernelsu|ksu) ' /proc/modules 2>/dev/null; then
            log "kernelsu is live"
            KSU_LOADED=1
            RC=0
        fi
    fi
    progress 80

    # 模組一進核就先落一版 marker：後面 ksud late-load 若把腳本帶走，App 也不會
    # 誤判成失敗（模組在核，KSU 自己就會把 /data/adb/ksud 拉起來）。
    if [ "$KSU_LOADED" = "1" ]; then
        _early="DEPLOY_DONE $(date) result=pending module=live"
        write_stage_text "$MIRROR_DONE" "$_early"
        write_stage_text "$DONE_MARKER" "$_early"
        fix_stage_file "$DONE_MARKER"
        chmod 0666 "$DONE_MARKER" 2>/dev/null || true
    fi

    # 模組沒進核就別往下跑：ksud late-load 拿不到模組會再卡一輪，還多花 45 秒。
    if [ "$KSU_LOADED" != "1" ]; then
        log "ERROR: kernelsu module 未載入（ko=$(basename "$KSUKO")），跳過 ksud late-load"
        log "dmesg(mod): $(tmo 5 sh -c "dmesg | grep -iE 'kernelsu|ksu|disagrees|module_layout|invalid|Unknown symbol' | tail -n 12" | tr '\n' '|')"
        RESULT=failed
        mark_done
        return 1
    fi

    # ---- ksud late-load (in u:r:ksu:s0 context, pre-created stage logs & waited)
    log "PHASE zygote-env"
    adopt_zygote_env

    KSUD_BIN="$KSUD_INSTALL"
    [ -x "$KSUD_BIN" ] || KSUD_BIN="$KSUD"

    log "PHASE ksud-spawn"
    tmo 40 run_in_ksu_ctx "$KSUD_BIN" late-load --allow-shell --package-name "$MGR_PKG" >>"$STAGE/ksud.log" 2>&1
    KSUD_RC=$?
    if [ "$KSUD_RC" != "0" ] && grep -qiE 'unexpected argument|unrecognized|unknown.*allow-shell' "$STAGE/ksud.log" 2>/dev/null; then
        # 僅在舊版 ksud 明確拒認 --allow-shell CLI 參數時退回無該旗標重試，避免其他失敗重複執行 late-load。
        tmo 40 run_in_ksu_ctx "$KSUD_BIN" late-load --package-name "$MGR_PKG" >>"$STAGE/ksud.log" 2>&1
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

    log "PHASE health"
    health_report

    # ---- bring the manager up against the freshly loaded module -----------------
    if [ "$_k" = "yes" ] || [ "$KSU_LOADED" = "1" ]; then
        RESULT=ok
        mark_done
        progress 100
        # 最後一步才冷啟管理器，避免它停在「未獲取 root」
        log "PHASE manager-launch"
        launch_manager "$MGR_PKG"
        return 0
    else
        log "ERROR: kernelsu module not loaded in /proc/modules (insmod rc=${RC:-?})"
        RESULT=failed
        mark_done
        return 1
    fi
}

# ---- 分流 -------------------------------------------------------------------
if [ "$DFROOT_MODE" = "post" ]; then
    post_phase
    exit $?
fi

# ---- 主模式：把後段丟進獨立 session，然後自己退出 ---------------------------
# 主殼只活到這裡。insmod 之後的工作全部歸 worker：模組進核那一刻主殼被收掉也不影響。
log "PHASE post-spawn"
rm -f "$STAGE/post.out" 2>/dev/null
_self="$STAGE/deploy-magisk.sh"
[ -f "$_self" ] || _self="$0"
if command -v setsid >/dev/null 2>&1; then
    setsid sh "$_self" --post < /dev/null >>"$STAGE/post.out" 2>&1 &
else
    sh "$_self" --post < /dev/null >>"$STAGE/post.out" 2>&1 &
fi
POST_PID=$!
echo "$POST_PID" > "$STAGE/deploy.post.pid" 2>/dev/null
log "post worker spawned pid=$POST_PID（insmod/ksud/管理器都歸它）"
sleep 0.3
log "PHASE main-exit（後段由 worker 接手，done marker 也由它寫）"
trap - EXIT INT TERM
exit 0
