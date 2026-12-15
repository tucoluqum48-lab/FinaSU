#!/system/bin/sh
# uid 名单自动跟随：重装 app 换 uid 后无需重启
#
# 数据源优先直接读 /data/system/packages.list（root 可读，约 15ms）
# 读不到时退回 pm list packages -U（约 33ms）
#
# 轮询策略（两层幂等）：
#   ① 每 60 秒 stat 一次 packages.list 与 HMA config.json（约 7ms）
#      任一 mtime 变化才继续
#   ② 包名列表的 md5 与 uid_sig 比对，不同才重算 uid 并下发
#   → 跟随延迟 ≤60 秒，常态开销接近 0
#
# 下发内容：v13 优先走 supercall 按包名（susfs_prio）；失败回退节点 puid（v12）
# 单实例保护：/data/adb/kpm-tool/.refresh.lock + cmdline 校验
#             （只判断 PID 会被复用误导：锁文件跨重启保留，PID 会撞上别的进程）

CTL=/proc/oplus_mem_zone
[ -e "$CTL" ] || CTL=/proc/susfs_hide_modules
LOG=/data/adb/kpm-tool/uidhide.log
STATE=/data/adb/kpm-tool/uid_sig
PKGLIST=/data/system/packages.list
KP=/data/adb/kpm-tool/bin/kpatch
SPRIO=/data/adb/kpm-tool/susfs_prio

[ -w "$CTL" ] || exit 0

# $1: 包名列表（空格分隔）→ 输出 uid 列表（空格分隔、升序去重）
resolve_uids() {
    if [ -r "$PKGLIST" ]; then
        awk -v list="$1" '
            BEGIN { n=split(list, a, " "); for (i=1;i<=n;i++) if (a[i]!="") w[a[i]]=1 }
            w[$1] && $2 ~ /^[0-9]+$/ { print $2 }
        ' "$PKGLIST" 2>/dev/null | sort -n -u | tr '\n' ' '
    else
        PMDUMP=$(pm list packages -U 2>/dev/null)
        for p in $1; do
            u=$(echo "$PMDUMP" | sed -n "s/^package:$p uid:\([0-9]*\).*/\1/p" | head -1)
            # UIDNORM：工作资料/分身归一
            [ -n "$u" ] && [ "$u" -ge 100000 ] 2>/dev/null && u=$((u % 100000))
            echo "$u"
        done | sort -n -u | tr '\n' ' '
    fi
}

# 单实例保护：避免被多次拉起（service.d 重复执行、手动启动等）
REFRESH_LOCK=/data/adb/kpm-tool/.refresh.lock
if [ -f "$REFRESH_LOCK" ]; then
    OLD_PID=$(cat "$REFRESH_LOCK" 2>/dev/null)
    # 只判断 PID 会误判：锁文件跨重启保留，且 PID 会被复用
    # 必须校验该进程的命令行确实是本脚本
    if [ -n "$OLD_PID" ] && [ -r "/proc/$OLD_PID/cmdline" ]; then
        OLD_CMD=$(tr '\0' ' ' < "/proc/$OLD_PID/cmdline" 2>/dev/null)
        case "$OLD_CMD" in
            *95-uid-refresh.sh*)
                echo "$(date) refresh: 已有实例 $OLD_PID 在跑，退出" >> "$LOG" 2>/dev/null
                exit 0
                ;;
        esac
    fi
fi
echo $$ > "$REFRESH_LOCK"

# 探测内核支持的过滤命令（同 99-uidhide 的逻辑）
MODE=none
if [ -w "$CTL" ]; then
    OUT=$(cat "$CTL" 2>/dev/null)
    case "$OUT" in
        *"filter:"*) MODE=new ;;
        *"prio:"*)   MODE=old ;;
    esac
fi
[ "$MODE" = none ] && exit 0

LAST_MTIME=""
while true; do
    HMA=$(ls -t /data/misc/hide_my_applist_*/config.json 2>/dev/null | head -1)
    # 两个来源都要看：packages.list（app 装卸）和 HMA 配置（名单增删）
    M="$(stat -c %Y "$PKGLIST" 2>/dev/null)-$(stat -c %Y "$HMA" 2>/dev/null)"
    if [ "$M" != "$LAST_MTIME" ]; then
        LAST_MTIME="$M"
        if [ -r "$HMA" ]; then
            PKGS=$(sed -n 's/.*"appList":\[\([^]]*\)\].*/\1/p' "$HMA" 2>/dev/null \
                | tr ',' ' ' | tr -d '"' | tr -s ' ')
            if [ -z "$PKGS" ]; then
                # HMA 名单为空 → 清掉内核里的旧过滤（v13：supercall 发 "," 清空；失败回退 puid clear）
                CLR=0
                if [ -x "$SPRIO" ]; then
                    OUT=$("$SPRIO" "," 2>&1)
                    case "$OUT" in *"err=0"*) CLR=1; echo "$(date) refresh: supercall 已清空内核过滤 [$OUT]" >> "$LOG" ;; esac
                fi
                if [ "$CLR" != 1 ]; then
                    echo "puid clear" > "$CTL" 2>/dev/null && echo "$(date) refresh: 节点 puid clear 已清空内核过滤" >> "$LOG"
                fi
                rm -f "$STATE"
                if [ -x "$KP" ] && "$KP" kpm list 2>/dev/null | grep -q "^UidHide$"; then
                    "$KP" kpm ctl0 UidHide "clear" >> "$LOG" 2>&1
                    echo "$(date) refresh: UidHide.kpm 名单已清空" >> "$LOG"
                fi
            elif [ -n "$PKGS" ]; then
                SIG=$(echo "$PKGS" | md5sum | cut -d' ' -f1)
                OLD=$(cat "$STATE" 2>/dev/null)

                # 双发：puid 立即生效，papp 供内核周期跟随
                if [ "$SIG" != "$OLD" ] && [ -n "$PKGS" ]; then
                    UIDS=$(resolve_uids "$PKGS")
                    CMD="puid $(echo $UIDS)"
                    CNT="$(echo $UIDS | wc -w) 条"
                    PUSHED=0
                    if [ -x "$SPRIO" ]; then
                        CSV=$(echo $PKGS | tr ' ' ',')
                        OUT=$("$SPRIO" "$CSV" 2>&1)
                        case "$OUT" in
                            *"err=0"*) PUSHED=1; echo "$(date) refresh: supercall 已重推 $(echo $PKGS | wc -w) 包 [$OUT]" >> "$LOG" ;;
                            *) echo "$(date) refresh: supercall 失败 $OUT，回退 puid" >> "$LOG" ;;
                        esac
                    fi
                    if [ "$PUSHED" != 1 ]; then
                        echo "$CMD" > "$CTL" 2>/dev/null && PUSHED=1 && echo "$(date) refresh: 已重推(回退) $CNT" >> "$LOG"
                    fi
                    if [ "$PUSHED" = 1 ]; then
                        echo "$SIG" > "$STATE"
                        # 同步下发到 UidHide.kpm（模块在才做，没有不影响内核层）
                        if [ -x "$KP" ] && "$KP" kpm list 2>/dev/null | grep -q "^UidHide$"; then
                            "$KP" kpm ctl0 UidHide "clear" >> "$LOG" 2>&1
                            for u in $UIDS; do
                                "$KP" kpm ctl0 UidHide "add $u" >> "$LOG" 2>&1
                            done
                            echo "$(date) refresh: UidHide.kpm 已重推 $CNT" >> "$LOG"
                        fi
                    fi
                fi
            fi
        fi
    fi
    sleep 60
done
