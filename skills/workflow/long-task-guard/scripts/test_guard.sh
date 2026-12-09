#!/bin/bash
# 用假场景测 guard.py。每个场景打印 PASS/FAIL。
cd "$(dirname "$0")" || exit 1
G="python3 ./guard.py"
W=$(mktemp -d)
pass=0; fail=0
check() { # 名称 期望 实际
  if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1（期望 $2，实际 $3）"; fail=$((fail+1)); fi
}
count() { pgrep -f "$1" | wc -l | tr -d ' '; }

# 1 正常跑完：逐项写进度，总时长超过上限也不被杀（上限是「多久没进展」，不是总时长）
cat > $W/t1.sh <<'EOF'
for i in 1 2 3 4 5; do sleep 1; echo "[$i/5] 完成" >> "$1"; done
EOF
$G --progress $W/p1.log --budget 3s --poll 0.2 -- bash $W/t1.sh $W/p1.log 2>$W/e1.log; check "1 正常跑完（总时长 5s > 上限 3s）" 0 $?

# 2 中途卡住：写两行后睡死，杀整组（含孙进程），重跑一次后仍卡住 → 70
cat > $W/t2.sh <<'EOF'
echo "[1/2] 完成" >> "$1"; echo "[2/2] 完成" >> "$1"
sh -c 'exec sleep 5201' &
sleep 5202
EOF
$G --progress $W/p2.log --budget 2s --poll 0.2 --grace 1 -- bash $W/t2.sh $W/p2.log 2>$W/e2.log; rc=$?
check "2 卡住：退出码 70" 70 $rc
check "2 卡住：重跑过一次（共 2 次尝试）" 2 $(grep -c "尝试开始" $W/p2.log)
check "2 卡住：整组无残留" 0 $(count "sleep 520[12]")
grep -q "未验证" $W/e2.log; check "2 卡住：输出了「未验证」" 0 $?

# 3 进度文件一直不出现：命令不写进度算卡住
$G --progress $W/p3.log --budget 2s --poll 0.2 --grace 1 --retries 0 -- sleep 5203 2>$W/e3.log; check "3 命令不写进度：70" 70 $?
check "3 无残留" 0 $(count "sleep 5203")

# 4 声明会写数据：卡住不杀，退出 71，进程还在
$G --progress $W/p4.log --budget 2s --poll 0.2 --writes-data -- sleep 5204 2>$W/e4.log; check "4 写数据步骤卡住：71" 71 $?
check "4 写数据步骤卡住：进程没被杀" 1 $(count "sleep 5204")
pkill -f "sleep 5204"

# 5 命令自己失败（不是卡住），原样返回它的退出码
$G --progress $W/p5.log --budget 2s --poll 0.2 -- bash -c 'exit 7' 2>$W/e5.log; check "5 命令自己失败：透传 7" 7 $?
grep -q "不是卡住" $W/e5.log; check "5 输出说明不是卡住" 0 $?

# 6 命令不存在
$G --progress $W/p6.log --budget 2s -- /no/such/cmd 2>$W/e6.log; check "6 命令启动失败：127" 127 $?

# 7 进度行里的预算：慢步骤声明 预算 8s，基础上限只有 2s，静默 5s 不该被杀
cat > $W/t7.sh <<'EOF'
echo "[1/2] 开始 下载模型 预算 8s" >> "$1"; sleep 5; echo "[2/2] 完成" >> "$1"
EOF
$G --progress $W/p7.log --budget 2s --poll 0.2 -- bash $W/t7.sh $W/p7.log 2>$W/e7.log; check "7 按进度行的预算放宽" 0 $?

# 8 预算只管最后一行：下一行没写预算，上限回到基础值，约 2s 就该杀，不是 8s
cat > $W/t8.sh <<'EOF'
echo "[1/2] 开始 下载模型 预算 8s" >> "$1"; echo "[2/2] 开始 解压" >> "$1"; sleep 5208
EOF
start=$SECONDS
$G --progress $W/p8.log --budget 2s --poll 0.2 --grace 1 --retries 0 -- bash $W/t8.sh $W/p8.log 2>$W/e8.log; rc=$?
check "8 预算不沿用到后面的行：70" 70 $rc
[ $((SECONDS-start)) -le 5 ]; check "8 在基础上限（约 2s）而不是 8s 处被杀" 0 $?

# 9 第一次卡住、重跑后成功；清理命令在重跑前、杀掉之后执行
cat > $W/t9.sh <<'EOF'
if [ ! -f "$2" ]; then touch "$2"; echo run1 >> "$3"; echo "[1/1] 开始" >> "$1"; sleep 5209; fi
echo run2 >> "$3"; echo "[1/1] 完成" >> "$1"
EOF
$G --progress $W/p9.log --budget 2s --poll 0.2 --grace 1 --cleanup "echo cleanup >> $W/order9" -- bash $W/t9.sh $W/p9.log $W/marker9 $W/order9 2>$W/e9.log; rc=$?
cat $W/order9 | tr '\n' ' ' > $W/order9.txt
check "9 重跑后成功：0" 0 $rc
check "9 顺序：第一次 → 清理 → 重跑" "run1 cleanup run2 " "$(cat $W/order9.txt)"
check "9 第一次尝试的进程已清掉" 0 $(count "sleep 5209")

# 10 guard 被 SIGTERM / SIGHUP 终止时杀掉整个进程组
for SIG in TERM HUP; do
  N=$([ $SIG = TERM ] && echo 5210 || echo 5211)
  $G --progress $W/p10$SIG.log --budget 60s --poll 0.2 --grace 1 -- bash -c "sleep $N & sleep $((N+10))" 2>$W/e10$SIG.log &
  GP=$!; sleep 1.5
  check "10 ${SIG}：终止前命令确实在跑" 2 $(ps -axo command= | grep -cE "^sleep ($N|$((N+10)))\$")
  kill -$SIG $GP; wait $GP 2>/dev/null; rc=$?; sleep 1
  check "10 ${SIG}：guard 退出码 128+信号" $([ $SIG = TERM ] && echo 143 || echo 129) $rc
  check "10 ${SIG}：无残留" 0 $(ps -axo command= | grep -cE "^sleep ($N|$((N+10)))\$")
done

# 11 stdin 接空：用一个永不关闭的管道喂 guard，命令读键盘输入不该被卡住
$G --progress $W/p11.log --budget 3s --poll 0.2 --retries 0 -- bash -c 'read x; echo "got:[$x]" > '$W/out11 < <(sleep 5212) 2>$W/e11.log; rc=$?
check "11 命令读键盘输入立刻拿到空：0" 0 $rc
check "11 读到的是空" "got:[]" "$(cat $W/out11 2>/dev/null)"
pkill -f "sleep 5212"

# 12 参数错误一律 64，不能是 Traceback
$G --budget 2s -- true 2>/dev/null; check "12 缺 --progress：64" 64 $?
$G --progress $W/p12.log --retries -1 -- true 2>$W/e12.log; check "12 --retries -1：64" 64 $?
$G --progress $W/p12.log --poll 0 -- true 2>/dev/null; check "12 --poll 0：64" 64 $?
$G --progress $W/p12.log --budget 15 -- true 2>/dev/null; check "12 时长没写单位：64" 64 $?
touch $W/afile; $G --progress $W/afile/x.log -- true 2>/dev/null; check "12 进度文件路径写不进去：64" 64 $?
grep -q Traceback $W/e12.log; check "12 参数错误不出现 Traceback" 1 $?

# 13 预算正则：普通英文/数字里的 budget 3 samples 不能被当成 3 秒；带冒号的写法要认
cat > $W/t13.sh <<'EOF'
echo "token budget 3 samples" >> "$1"; echo "预算 100 steps" >> "$1"; sleep 5; echo "[done]" >> "$1"
EOF
$G --progress $W/p13.log --budget 8s --poll 0.2 -- bash $W/t13.sh $W/p13.log 2>$W/e13.log; check "13 英文里的 budget 3 samples 不误匹配" 0 $?
cat > $W/t13b.sh <<'EOF'
echo "[1/2] 开始 下载 预算：8s" >> "$1"; sleep 5; echo "[2/2] 完成" >> "$1"
EOF
$G --progress $W/p13b.log --budget 2s --poll 0.2 -- bash $W/t13b.sh $W/p13b.log 2>$W/e13b.log; check "13 带冒号的预算要认" 0 $?
check "13 复合时长 1h30m = 5400s" 5400.0 "$(python3 -c "
import importlib.util
s=importlib.util.spec_from_file_location('g','./guard.py'); g=importlib.util.module_from_spec(s); s.loader.exec_module(g)
print(g.line_budget('预算 1h30m'))")"

# 14 进度文件被截断：预先有 5 行，命令清空后写一行 预算 8s，不该被基础上限 2s 误杀
printf 'a\nb\nc\nd\ne\n' > $W/p14.log
cat > $W/t14.sh <<'EOF'
: > "$1"; echo "[1/2] 开始 下载 预算 8s" >> "$1"; sleep 5; echo "[2/2] 完成" >> "$1"
EOF
$G --progress $W/p14.log --budget 2s --poll 0.2 -- bash $W/t14.sh $W/p14.log 2>$W/e14.log; check "14 截断后行内预算仍生效" 0 $?

# 15 命令退出 0 但留下孙进程：返回 0，并明确告警
$G --progress $W/p15.log --budget 5s --poll 0.2 -- bash -c 'sleep 5215 >/dev/null 2>&1 & echo done' >/dev/null 2>$W/e15.log; rc=$?
check "15 退出码保持命令自己的 0" 0 $rc
grep -q "残留" $W/e15.log; check "15 输出里告警有子进程残留" 0 $?
pkill -f "sleep 5215"

# 16 被信号杀死的命令，退出码按 shell 惯例 137
$G --progress $W/p16.log --budget 5s --poll 0.2 -- bash -c 'kill -9 $$' >/dev/null 2>&1; check "16 被 SIGKILL 的命令：137" 137 $?

# 17 --count-output：现成命令自己的输出算进展，不写进度行也不会被误杀；输出原样转发
cat > $W/t17.sh <<'EOF'
for i in 1 2 3 4 5 6; do sleep 1; echo "line $i"; done
echo "to-stderr" >&2
EOF
$G --progress $W/p17.log --budget 2s --poll 0.2 --count-output -- bash $W/t17.sh >$W/out17 2>$W/e17.log; check "17 有输出就不算卡住（总时长 6s > 上限 2s）" 0 $?
check "17 命令的 stdout 原样转发" 6 $(grep -c '^line' $W/out17)
grep -q "to-stderr" $W/e17.log; check "17 命令的 stderr 原样转发" 0 $?
$G --progress $W/p17b.log --budget 2s --poll 0.2 --grace 1 --retries 0 --count-output -- sleep 5217 >/dev/null 2>&1; check "17 开了 --count-output 但命令静默：仍判卡住 70" 70 $?
$G --progress $W/p17c.log --budget 2s --poll 0.2 --grace 1 --retries 0 -- bash $W/t17.sh >/dev/null 2>&1; check "17 不开 --count-output：输出不算进展，70" 70 $?

# 18 进度文件末行没有换行：guard 补换行，不粘成一行
printf 'abc' > $W/p18.log
$G --progress $W/p18.log --budget 2s -- true 2>/dev/null
check "18 原有无换行的末行保持独立一行" abc "$(head -1 $W/p18.log)"

# 19 --cleanup 卡住：超时后连同子进程一起杀
$G --progress $W/p19.log --budget 2s --poll 0.2 --grace 1 --retries 0 --cleanup "sleep 5219 & sleep 5229" --cleanup-timeout 1s -- sleep 5239 >/dev/null 2>$W/e19.log; rc=$?
check "19 清理超时后仍按卡住返回 70" 70 $rc
check "19 清理命令的子进程无残留" 0 $(count "sleep (5219|5229|5239)\$")

# 20 命令自己 setsid 逃出进程组：日志不能再声称「确认没有残留」
cat > $W/t20.py <<'EOF'
import os, sys, time
if os.fork() == 0:
    os.setsid()
    os.execvp("sleep", ["sleep", "5220"])
time.sleep(5221)
EOF
$G --progress $W/p20.log --budget 2s --poll 0.2 --grace 1 --retries 0 -- python3 $W/t20.py 2>$W/e20.log; check "20 逃出进程组的命令：70" 70 $?
grep -q "确认没有残留" $W/e20.log; check "20 日志不声称「确认没有残留」" 1 $?
grep -q "脱离进程组" $W/e20.log; check "20 日志提示脱离进程组的进程管不到" 0 $?
pkill -f "sleep 5220"

# 21 --poll 很大时，命令结束就立刻返回，不等满一个周期
start=$SECONDS; $G --progress $W/p21.log --poll 8 -- true 2>/dev/null; rc=$?
check "21 命令秒结束：0" 0 $rc
[ $((SECONDS-start)) -le 3 ]; check "21 --poll 8 也不拖延返回" 0 $?

# 22 没进展到一半预算就提前警告；命令输出被重定向走时，卡住信息里点明
$G --progress $W/p22.log --budget 4s --poll 0.2 --grace 1 --retries 0 --count-output -- bash -c 'sleep 5222 >/dev/null 2>&1' 2>$W/e22.log; rc=$?
check "22 输出被吞掉：70" 70 $rc
grep -q "没有新进度，超过" $W/e22.log; check "22 过一半预算先警告" 0 $?
grep -q "从没有输出过" $W/e22.log; check "22 卡住信息点明输出可能被重定向" 0 $?
pkill -f "sleep 5222"

# 23 没加 --count-output 时，提示守卫只认进度文件
$G --progress $W/p23.log --budget 2s --poll 0.2 --grace 1 --retries 0 -- sleep 5223 2>$W/e23.log
grep -q "只认进度文件" $W/e23.log; check "23 提示守卫只认进度文件" 0 $?

echo "合计：PASS ${pass}，FAIL ${fail}"
rm -rf "$W"
[ $fail -eq 0 ]
