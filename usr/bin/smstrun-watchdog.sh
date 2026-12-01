#!/bin/sh
# smstrun 守护：cron 每 5 分钟跑一次，发现 smstrun.py 死了就拉起来。
#
# 背景：smstrun.py 只由 /etc/init.d/modeminit 在开机时启动一次，没有
# respawn；它一旦被打死（实测：日志在 tmpfs 上无限增长，glibc write()
# 缓存把 python RSS 顶到 14MB+ 触发 OOM），短信转发就静默中断，直到
# 下次重启才恢复。这个脚本就是兜底。
#
# 安装：crontab -l 里加一行
#   */5 * * * * /usr/bin/smstrun-watchdog.sh

# 活着就直接退出（ ps 用 [s] 技巧排除 grep 自身）
ps w | grep -q '[s]mstrun.py' && exit 0

# 有进程名但全是僵尸体也视为死了
alive=""
for p in $(ps w | grep '[s]mstrun.py' | awk '{print $1}'); do
    state=$(awk '/^State:/{print $2}' /proc/$p/status 2>/dev/null)
    [ "$state" != "Z" ] && alive=1
done
[ -n "$alive" ] && exit 0

logger -t smstrun-watchdog "smstrun.py not running, respawning"
rm -f /tmp/smstrun.lock
nohup python3 /usr/bin/smstrun.py >>/tmp/smstrun.log 2>&1 &
