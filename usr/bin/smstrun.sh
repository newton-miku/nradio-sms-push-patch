#!/bin/sh
# 短信读取与解码，输出给 smstrun.py 判定的文本。
#
# 原厂脚本用的是 `AT+CMGL=0`（只列「未读」），但本模组收到短信落进 ME 之后就已经是
# `REC READ`，于是 `AT+CMGL=0` 恒为空，转发链路永远等不到「发件人」。改用 `AT+CMGL=4`
# 列全部，再滤掉 ^ 开头的模组主动上报（URC）。
#
# 去重：一条长短信会被模组拆成多段单独存储，**这几段的 From 和 Date/Time 完全相同**，
# 只有 `Reference number` 和 `SMS segment N of M` 不同。所以 seen 记录的键是
# 「发件人@发件时间」，值是已见过的段号集合，逐段累加。早期版本只用「发件人+发件时间」
# 做指纹，结果第一条段入库后同一条短信的其余段全被当成已推送丢掉，smstrun.py 永远
# 只收到 1 段，判定「长短信分段未齐」而不推送。
#
# 键里不能留空格：发件时间是 `10/02/26 18:04:41` 这种带空格的，下面用 awk 的 `$1`/`$2`
# 拆行取键和值，留空格的话 `$1` 会被截断、段号落到 `$3`，去重永远失配。所以空格换下划线。
#
# 四道垃圾过滤（见下面「过滤一~四」）：本模组 ME 里有一批坏槽位，
# `AT+CMGL=4` 会把它们连同末尾的 OK 一起列出来，这些行喂给 pdu_decoder 会解出乱码
# 发件人（`?7000000100000000`、`6=88<4>4:3757435?>08=?=698:5<<;88<`）和荒谬段数
# （17 段、96 段、188 段），被当成新短信推给用户。四道过滤互相独立，任何一道拦下就跳过。
#
# 不能靠「先见到 +CMGL: 头再处理 PDU」来筛：实测模组返回的**第一条 PDU 出现在第一个
# +CMGL: 头之前**（39 个头配 40 条 PDU），按头做门禁会把第一条直接丢掉，那条短信
# 永远收不到。所以只认同过十六进制校验的行，序号用自增计数器给。
#
# 副作用（预期内）：首次跑会把存储里既有的短信全部推一次。想从零开始，删掉 $SEEN 重启即可。

SEEN=${SMSTRUN_SEEN:-/etc/smstrun-seen.conf}
OUT=${SMSTRUN_OUT:-/tmp/smstrunt.at}
TMP=${SMSTRUN_TMP:-/tmp/smstruns.at}

# sendat 与 pdu_decoder 都可能被模组卡住（AT 通道忙，或 pdu_decoder 收不到换行时
# 一直挂在 read 上）。没有超时，一轮永远跑不完，而 smstrun.py 每 5 秒还会再起一轮，
# 进程越堆越多。这里统一包一层超时（本机 busybox 带 /usr/bin/timeout）。
tmo() {
    if command -v timeout >/dev/null 2>&1; then
        timeout "$@"
    else
        shift
        "$@"
    fi
}

# 测试注入点：设了 SMSTRUN_RAW_FILE 就直接读该文件的原始 AT 输出，便于在没有模组的
# 机器上验证过滤与去重（tests/test_sms_order.sh 用它）。配合上面的 SEEN/OUT/TMP 覆盖，
# 整个脚本可以完全跑在 /tmp 里，不碰真实状态。
# 2026-12-01 端口发现重构(取代 10-07 的符号链接方案):
# 旧方案维护 /dev/ttyUSB1 符号链接指向"活口", 但模组 USB 重枚举时内核会把
# ttyUSB1 这个编号分给真实接口, 悬空符号链接挡住 mdev 创建真节点, AT 通道
# 彻底锁死(实测 11/02 锁死后静默空跑到 12/01, "未检测到新消息"照常打印)。
# 改为不做任何链接: 每轮动态探测活口, 缓存到 $ATPORT_CACHE, 用前校验,
# 失效重探。配套的 /etc/hotplug.d/usb/50-map-at 同步废弃。
ATPORT_CACHE=${SMSTRUN_ATPORT:-/tmp/smstrun-atport}

probe_at() {
    # 先补建缺失的 /dev 节点: 内核侧 ttyUSBn 存在但 /dev 下没有时(典型是旧符号
    # 链接挡住了 mdev 创建, 链接删掉后 mdev 也不会回头补), 按 sysfs 里的主次设备号
    # 自己 mknod。不做这步, 端口探测会永远漏掉那个口。
    for s in /sys/class/tty/ttyUSB*; do
        [ -e "$s" ] || continue
        n="${s##*/}"; n="${n#ttyUSB}"
        [ -c "/dev/ttyUSB$n" ] && continue
        maj=$(cut -d: -f1 "$s/dev" 2>/dev/null)
        min=$(cut -d: -f2 "$s/dev" 2>/dev/null)
        [ -n "$maj" ] && [ -n "$min" ] || continue
        mknod "/dev/ttyUSB$n" c "$maj" "$min" 2>/dev/null && {
            chmod 660 "/dev/ttyUSB$n" 2>/dev/null
            chown root:dialout "/dev/ttyUSB$n" 2>/dev/null
            logger -t smstrun "created missing /dev/ttyUSB$n ($maj:$min)"
        }
    done

    for t in /dev/ttyUSB*; do
        [ -c "$t" ] || continue
        [ -L "$t" ] && continue   # 符号链接不是真口(旧方案残留)
        n="${t##*/}"; n="${n#ttyUSB}"
        out=$(tmo 4 sendat "$n" AT 2>/dev/null | tr -d '\r')
        case "$out" in
            *OK*) echo "$n"; return 0 ;;
        esac
    done
    return 1
}

at_port() {
    # 缓存口先校验, 存活直接用; 否则重探并更新缓存
    if [ -f "$ATPORT_CACHE" ]; then
        n=$(cat "$ATPORT_CACHE" 2>/dev/null)
        case "$n" in
            ''|*[!0-9]*) ;;
            *)
                if [ -c "/dev/ttyUSB$n" ] && [ ! -L "/dev/ttyUSB$n" ]; then
                    out=$(tmo 4 sendat "$n" AT 2>/dev/null | tr -d '\r')
                    case "$out" in
                        *OK*) echo "$n"; return 0 ;;
                    esac
                fi
                ;;
        esac
        rm -f "$ATPORT_CACHE"
        logger -t smstrun "cached AT port dead, re-probing"
    fi
    n=$(probe_at) || return 1
    echo "$n" > "$ATPORT_CACHE"
    logger -t smstrun "AT port resolved: ttyUSB$n"
    echo "$n"
}

# 测试注入(SMSTRUN_RAW_FILE)时不碰真实模组, ATP 留空
if [ -z "$SMSTRUN_RAW_FILE" ]; then
    ATP=$(at_port)
    [ -n "$ATP" ] || logger -t smstrun "no AT port available this round"
fi

# 2026-10-16 存储管理:
# 短信存 SIM(SM) 只有 50 槽, 满了就收不到新短信。每轮检查用量, 超 80%
# 就按索引从小到大删 REC READ(已读) 短信, 降到 60% 为止。未读不碰,
# 不影响未转发成功的短信。存储介质保持模组默认(SM), 不主动切换。
ensure_storage() {
    # 已指定测试输入或本轮没探到 AT 口时跳过, 不碰真实模组
    [ -n "$SMSTRUN_RAW_FILE" ] && return 0
    [ -n "$ATP" ] || return 0

    st=$(tmo 6 sendat "$ATP" 'AT+CPMS?' 2>/dev/null | tr -d '\r' | grep '^+CPMS:')
    [ -n "$st" ] || return 0

    # +CPMS: "SM",used,total,... 取第一组 used/total
    used=$(printf '%s' "$st" | awk -F',' '{print $2}')
    total=$(printf '%s' "$st" | awk -F',' '{print $3}')
    case "$used" in ''|*[!0-9]*) return 0 ;; esac
    case "$total" in ''|*[!0-9]*) return 0 ;; esac
    [ "$total" -gt 0 ] 2>/dev/null || return 0

    # 用量 >= 80% 时, 逐条删最旧的已读(CMGL=1 列 REC READ), 降到 60%
    if [ $((used * 100 / total)) -ge 80 ]; then
        logger -t smstrun "storage ${used}/${total} >= 80%, purging read SMS"
        i=0
        while [ $i -lt 64 ]; do
            cur=$(tmo 6 sendat "$ATP" 'AT+CPMS?' 2>/dev/null | tr -d '\r' | grep '^+CPMS:' | awk -F',' '{print $2}')
            case "$cur" in ''|*[!0-9]*) break ;; esac
            [ $((cur * 100 / total)) -lt 60 ] && break
            first_read=$(tmo 8 sendat "$ATP" 'AT+CMGL=1' 2>/dev/null | tr -d '\r' | sed -n 's/^+CMGL: \([0-9][0-9]*\),.*/\1/p' | head -n1)
            [ -n "$first_read" ] || break
            tmo 6 sendat "$ATP" "AT+CMGD=$first_read" >/dev/null 2>&1
            i=$((i + 1))
        done
        logger -t smstrun "purge done after $i deletions"
    fi
}

ensure_storage

if [ -n "$SMSTRUN_RAW_FILE" ] && [ -f "$SMSTRUN_RAW_FILE" ]; then
    rec=$(tr -d '\r' < "$SMSTRUN_RAW_FILE" | grep -v '^\^')
else
    rec=''
    if [ -n "$ATP" ]; then
        rec=$(tmo 12 sendat "$ATP" AT+CMGL=4 2>/dev/null | tr -d '\r' | grep -v '^\^')
        case "$rec" in
            # 有 +CMGL: 说明有短信; 只有 OK 说明存储是空的但口活着 —— 两种都算正常。
            # 早期只认 +CMGL:, 空存储会被当成端口失效, 每轮白重探一次(还刷 syslog)。
            *+CMGL:*|*OK*) : ;;
            *)
                # 缓存口本轮失效(模组重枚举): 强制重探一次再试
                rm -f "$ATPORT_CACHE"
                ATP=$(probe_at)
                if [ -n "$ATP" ]; then
                    echo "$ATP" > "$ATPORT_CACHE"
                    logger -t smstrun "AT port re-probed: ttyUSB$ATP"
                    rec=$(tmo 12 sendat "$ATP" AT+CMGL=4 2>/dev/null | tr -d '\r' | grep -v '^\^')
                else
                    logger -t smstrun "AT port lost mid-round, skipping"
                fi
                ;;
        esac
    else
        logger -t smstrun "no AT port, skipping collection this round"
    fi
fi

: > "$TMP"
: > "$OUT"
touch "$SEEN" 2>/dev/null

idx=''
n=0
echo "$rec" | while IFS= read -r line; do
    case "$line" in
        +CMGL:*)
            idx=$(printf '%s' "$line" | awk -F '[ ,]' '{print $2}')
            continue
            ;;
    esac

    # 模组输出偶尔带尾随空格/制表，不先去掉会被下面的十六进制校验误杀
    line=$(printf '%s' "$line" | tr -d ' \t')
    [ -n "$line" ] || continue

    # 过滤一：PDU 必须是纯十六进制。只有 +CMGL: 头没有 PDU 的空槽位、末尾的 OK、
    # AT 回显都会落到这里，这一条全挡掉（这是本次乱码轰炸的主因）。
    case "$line" in
        *[!0-9A-Fa-f]*) continue ;;
    esac
    [ ${#line} -ge 20 ] || continue

    # pdu_decoder 读到换行才返回，这里必须给一个换行，否则会一直卡在 read 上。
    pdurb=$(echo "$line" | tmo 5 pdu_decoder)
    [ -n "$pdurb" ] || continue
    idx=''
    n=$((n + 1))
    cur=$n

    frm=$(printf '%s\n' "$pdurb" | sed -n 's/^From:\(.*\)/\1/p' | tr -d '\r')
    [ -n "$frm" ] || continue

    # 过滤二：发件人只能是数字（可带前导 +）。坏槽位解出来的发件人含
    # ? = < > ; : 等字符；真号码最短是 10086 这种 5 位短号，长度下限 5。
    case "$frm" in
        *[!0-9+]*) continue ;;
    esac
    [ ${#frm} -ge 5 ] || continue

    # 过滤三：发件时间的年份必须落在 2018~2035。坏槽位的时间戳在 1990~2099
    # 之间乱跳（实测 05/31/92、12/06/99、12/29/97、08/03/64、07/31/04）。
    yy=$(printf '%s\n' "$pdurb" | sed -n 's|^Date/Time:[0-9][0-9]/[0-9][0-9]/\([0-9][0-9]\) .*|\1|p')
    yy=${yy#0}
    [ -n "$yy" ] || continue
    { [ "$yy" -ge 18 ] && [ "$yy" -le 35 ]; } || continue

    # 过滤四：段数上限 20。坏槽位解出过 `SMS segment 1 of 188`、`of 96`、`of 25`，
    # 真长短信最多十几段。
    segs=$(printf '%s\n' "$pdurb" | sed -n 's/^SMS segment [0-9][0-9]* of \([0-9][0-9]*\).*/\1/p' | head -n1)
    if [ -n "$segs" ] && [ "$segs" -gt 20 ]; then
        continue
    fi

    dtime=$(printf '%s\n' "$pdurb" | sed -n 's|^Date/Time:\(.*\)|\1|p' | tr -d '\r' | tr ' ' '_')
    key="$frm@$dtime"
    seg=$(printf '%s\n' "$pdurb" | sed -n 's/^SMS segment \([0-9][0-9]*\) of.*/\1/p' | head -n1)
    [ -n "$seg" ] || seg=0

    prev=$(awk -v k="$key" '$1 == k {print $2; exit}' "$SEEN" 2>/dev/null)
    if [ -n "$prev" ]; then
        case ",$prev," in
            *",$seg,"*) continue ;;    # 这段已经推过了
        esac
        new_segs="$prev,$seg"
        tmp2="$SEEN.tmp.$$"
        awk -v k="$key" '$1 != k' "$SEEN" > "$tmp2" 2>/dev/null || : > "$tmp2"
        printf '%s %s\n' "$key" "$new_segs" >> "$tmp2"
        mv "$tmp2" "$SEEN"
    else
        printf '%s %s\n' "$key" "$seg" >> "$SEEN"
    fi

    {
        printf '第%s条短信\n' "$cur"
        printf '%s\n' "$pdurb"
        printf -- '------------------------------------------------------\n'
    } >> "$TMP"
done

sed -e '/^Textlen=/d' \
    -e 's/^From:/发件人:/' \
    -e 's/^Date\/Time:/发件时间:/' \
    "$TMP" > "$OUT" 2>/dev/null

cat "$OUT"
