#!/usr/bin/env python3
"""启动一个命令并看守它：持续一段时间没有新进度，就当它卡住。

用法：
  guard.py --progress <进度文件> [--budget 15m] [--writes-data] [--retries 1]
           [--cleanup "<清理命令>"] [--cleanup-timeout 300s] [--count-output]
           -- <命令> [参数...]

「新进度」：进度文件新增了一整行（以换行结尾）。--count-output 时，命令自己的
输出也算。--budget 是「最长没进展时间」。进度行里写 `预算 40m`，只管这一行之后，
直到下一行进度出现。

退出码：
  命令自己的退出码  命令自己结束（0 成功；非 0 是它自己失败，不是卡住）；
                    被信号杀死时按 shell 惯例返回 128+信号
  70   卡住，已杀掉整个进程组，重跑用完仍卡住：这一步「未验证」
  71   卡住，但声明了 --writes-data：没杀，进程还在，需要人看
  72   卡住，杀了但进程组里还有残留，需要人看
  64   guard 自己的参数不对，或进度文件写不进去
  127  命令启动失败（找不到可执行文件等）
"""
import os
import re
import signal
import subprocess
import sys
import threading
import time

EXIT_STALL_KILLED = 70
EXIT_STALL_KEPT = 71
EXIT_STALL_LEFTOVER = 72
EXIT_USAGE = 64
EXIT_CANNOT_START = 127

UNIT = {"s": 1, "m": 60, "h": 3600}
_NUM = r"\d+(?:\.\d+)?"
# 单位后面不能紧跟字母，免得把 `3 samples`、`10 ms` 当成时长
_PART = rf"{_NUM}\s*[smh](?![A-Za-z])"
PART_RE = re.compile(rf"({_NUM})\s*([smh])", re.I)
DURATION_RE = re.compile(rf"^\s*(?:{_PART}\s*)+$", re.I)
# 进度行里的预算写法：`预算 40m`、`预算：1h30m`（也认 budget）
BUDGET_RE = re.compile(rf"(?<![A-Za-z])(?:预算|budget)\s*[:：]?\s*((?:{_PART}\s*)+)", re.I)


def log(msg):
    print(f"[guard {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


def to_seconds(text):
    return sum(float(n) * UNIT[u.lower()] for n, u in PART_RE.findall(text))


def parse_duration(text):
    if not DURATION_RE.match(text):
        raise ValueError(f"时长要写成 30s / 15m / 1h30m 这样的形式，收到：{text!r}")
    secs = to_seconds(text)
    if secs <= 0:
        raise ValueError(f"时长要大于 0，收到：{text!r}")
    return secs


def fmt_duration(seconds):
    if seconds >= 3600 and seconds % 3600 == 0:
        return f"{int(seconds // 3600)}h"
    if seconds >= 60 and seconds % 60 == 0:
        return f"{int(seconds // 60)}m"
    return f"{seconds:.0f}s" if seconds >= 10 else f"{seconds:.1f}s"


def line_budget(line):
    m = BUDGET_RE.search(line or "")
    return to_seconds(m.group(1)) if m else None


def last_line(path):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 4096))
            tail = f.read().decode("utf-8", "ignore")
    except OSError:
        return None
    lines = [ln for ln in tail.splitlines() if ln.strip()]
    return lines[-1] if lines else None


def note(path, text):
    """给进度文件追加一行。上一行没有换行结尾时先补上，免得两行粘在一起。"""
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    needs_newline = False
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            if f.tell() > 0:
                f.seek(-1, os.SEEK_END)
                needs_newline = f.read(1) != b"\n"
    except FileNotFoundError:
        pass
    with open(path, "ab") as f:
        f.write((b"\n" if needs_newline else b"") + (text + "\n").encode("utf-8"))


class ProgressWatcher:
    """盯进度文件新增的整行。文件变短或换了文件（被截断、轮转）就从头读。"""

    def __init__(self, path):
        self.path = path
        self.pos = 0
        self.ino = None
        self.buf = b""

    def rebase(self):
        """以文件当前末尾为起点：此前的内容（含 guard 自己写的行）不算进展。"""
        self.buf = b""
        try:
            st = os.stat(self.path)
            self.pos, self.ino = st.st_size, st.st_ino
        except FileNotFoundError:
            self.pos, self.ino = 0, None

    def poll(self):
        try:
            st = os.stat(self.path)
        except FileNotFoundError:
            return []
        if self.ino is None:
            self.ino = st.st_ino
        if st.st_ino != self.ino or st.st_size < self.pos:
            self.ino, self.pos, self.buf = st.st_ino, 0, b""
        if st.st_size == self.pos:
            return []
        with open(self.path, "rb") as f:
            f.seek(self.pos)
            data = f.read(st.st_size - self.pos)
        self.pos += len(data)
        *whole, self.buf = (self.buf + data).split(b"\n")  # 最后一段没有换行，可能还没写完
        return [ln.decode("utf-8", "ignore") for ln in whole if ln.strip()]


def group_alive(pgid):
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def kill_group(proc, grace):
    """杀掉整个进程组并确认原进程组里没有残留。"""
    pgid = proc.pid  # 子进程是自己进程组的组长，pgid == pid
    for sig, wait in ((signal.SIGTERM, grace), (signal.SIGKILL, 5.0)):
        try:
            os.killpg(pgid, sig)
        except ProcessLookupError:
            proc.poll()
            return True
        deadline = time.monotonic() + wait
        while time.monotonic() < deadline:
            proc.poll()  # 回收组长，否则僵尸进程会让 killpg(0) 一直判断为还活着
            if not group_alive(pgid):
                return True
            time.sleep(0.05)
    proc.poll()
    return not group_alive(pgid)


def usage_error(msg):
    print(f"[guard] 参数错误：{msg}\n{__doc__}", file=sys.stderr)
    return EXIT_USAGE


def parse_args(argv):
    if "--" not in argv:
        raise SystemExit(usage_error("缺少 `--` 和要运行的命令"))
    idx = argv.index("--")
    own, cmd = argv[:idx], argv[idx + 1:]
    if not cmd:
        raise SystemExit(usage_error("`--` 后面没有命令"))
    opts = {
        "progress": None, "budget": "15m", "writes_data": False, "count_output": False,
        "retries": "1", "cleanup": None, "cleanup_timeout": "300s", "poll": "2", "grace": "5",
    }
    flags = {"--writes-data": "writes_data", "--count-output": "count_output"}
    values = {
        "--progress": "progress", "--budget": "budget", "--retries": "retries",
        "--cleanup": "cleanup", "--cleanup-timeout": "cleanup_timeout",
        "--poll": "poll", "--grace": "grace",
    }
    i = 0
    while i < len(own):
        a = own[i]
        if a in flags:
            opts[flags[a]] = True
            i += 1
        elif a in values and i + 1 < len(own):
            opts[values[a]] = own[i + 1]
            i += 2
        else:
            raise SystemExit(usage_error(f"不认识的参数或缺少值：{a}"))
    if not opts["progress"]:
        raise SystemExit(usage_error("必须给 --progress <进度文件>"))
    try:
        opts["budget_s"] = parse_duration(opts["budget"])
        opts["cleanup_timeout_s"] = parse_duration(opts["cleanup_timeout"])
        opts["retries"] = int(opts["retries"])
        opts["poll"] = float(opts["poll"])
        opts["grace"] = float(opts["grace"])
    except ValueError as e:
        raise SystemExit(usage_error(str(e)))
    if opts["retries"] < 0:
        raise SystemExit(usage_error("--retries 不能是负数"))
    if opts["poll"] <= 0:
        raise SystemExit(usage_error("--poll 要大于 0"))
    if opts["grace"] < 0:
        raise SystemExit(usage_error("--grace 不能是负数"))
    return opts, cmd


class Runner:
    def __init__(self, opts, cmd):
        self.o = opts
        self.cmd = cmd
        self.proc = None
        self.cleanup_proc = None
        self.watch = ProgressWatcher(opts["progress"])
        self.last_output = 0.0  # --count-output 时，命令最近一次有输出的时刻
        self.ever_output = False  # --count-output 时，这次尝试里命令有没有输出过
        self.pumps = []

    # ---- 收尾：guard 被终止或自己出错时，不留孤儿进程 ----
    def abort_children(self):
        o = self.o
        if self.cleanup_proc and self.cleanup_proc.poll() is None:
            kill_group(self.cleanup_proc, o["grace"])
        if self.proc is not None and group_alive(self.proc.pid):
            if o["writes_data"]:
                log(f"命令声明了会写数据，没有杀（pid={self.proc.pid}）")
            else:
                kill_group(self.proc, o["grace"])

    def on_signal(self, signum, _frame):
        log(f"收到信号 {signum}，收尾后退出")
        self.abort_children()
        raise SystemExit(128 + signum)

    # ---- 输出计数（--count-output） ----
    def _pump(self, fd, dst):
        while True:
            try:
                data = os.read(fd, 65536)
            except OSError:
                return
            if not data:
                return
            try:
                dst.write(data)
                dst.flush()
            except Exception:
                pass
            if data.strip():
                self.last_output = time.monotonic()
                self.ever_output = True

    def _start_pumps(self):
        self.pumps = []
        for stream, dst in ((self.proc.stdout, sys.stdout.buffer), (self.proc.stderr, sys.stderr.buffer)):
            t = threading.Thread(target=self._pump, args=(stream.fileno(), dst), daemon=True)
            t.start()
            self.pumps.append(t)

    def _drain_pumps(self):
        for t in self.pumps:
            t.join(timeout=2)

    # ---- 一次尝试 ----
    def attempt(self, n):
        o = self.o
        base = o["budget_s"]
        try:
            note(o["progress"], f"[guard] 第 {n} 次尝试开始 预算 {fmt_duration(base)}")
        except OSError as e:
            log(f"进度文件写不进去：{e}")
            raise SystemExit(EXIT_USAGE)
        self.watch.rebase()
        self.last_output = 0.0
        self.ever_output = False
        pipe = subprocess.PIPE if o["count_output"] else None
        try:
            self.proc = subprocess.Popen(
                self.cmd,
                stdin=subprocess.DEVNULL,  # 命令想读键盘输入时立刻拿到「没有输入」，不会停在提问上
                stdout=pipe,
                stderr=pipe,
                start_new_session=True,  # 自成进程组，卡住时能整组杀掉
            )
        except OSError as e:
            log(f"命令启动失败：{e}")
            raise SystemExit(EXIT_CANNOT_START)
        if o["count_output"]:
            self._start_pumps()
        log(f"第 {n} 次尝试，pid={self.proc.pid}，进度文件={o['progress']}，最长没进展时间={fmt_duration(base)}")
        last_change = time.monotonic()
        limit = base
        warned = False
        while True:
            rc = self.proc.poll()
            if rc is not None:
                self._drain_pumps()
                return "exit", rc
            now = time.monotonic()
            for line in self.watch.poll():
                last_change, limit = now, (line_budget(line) or base)
                warned = False
            if self.last_output > last_change:
                last_change, limit = self.last_output, base
                warned = False
            idle = time.monotonic() - last_change
            if not warned and idle > limit / 2:
                warned = True
                log(f"已 {fmt_duration(idle)} 没有新进度，超过 {fmt_duration(limit)} 会被当成卡住杀掉。{self.hint()}")
            if idle > limit:
                return "stall", (idle, limit)
            try:
                self.proc.wait(timeout=o["poll"])  # 命令一结束就返回，不用等满一个周期
            except subprocess.TimeoutExpired:
                pass

    def hint(self):
        """没进展时给一句提示：守卫只看进度文件，加了 --count-output 才看命令的输出。"""
        if not self.o["count_output"]:
            return "守卫只认进度文件新增的行；命令若在正常跑但不写进度文件，请加 --count-output 或让它往进度文件追加。"
        if not self.ever_output:
            return "命令这次从没有输出过：它的输出可能被重定向进了文件，守卫看不到；改成 tee，或让它往进度文件追加。"
        return "命令有过输出但停了。"

    def run_cleanup(self):
        o = self.o
        log(f"执行清理命令：{o['cleanup']}")
        p = subprocess.Popen(o["cleanup"], shell=True, stdin=subprocess.DEVNULL, start_new_session=True)
        self.cleanup_proc = p
        try:
            rc = p.wait(timeout=o["cleanup_timeout_s"])
            if rc != 0:
                log(f"清理命令返回 {rc}，继续")
        except subprocess.TimeoutExpired:
            log(f"清理命令超过 {fmt_duration(o['cleanup_timeout_s'])}，杀掉它和它的子进程，继续")
            kill_group(p, o["grace"])
        finally:
            self.cleanup_proc = None

    def _run(self):
        o = self.o
        total = o["retries"] + 1
        tail = None
        for n in range(1, total + 1):
            kind, info = self.attempt(n)
            if kind == "exit":
                rc = info
                if group_alive(self.proc.pid):
                    log("命令已结束，但它启动的子进程还有残留。guard 不会再看守它们")
                if rc < 0:
                    rc = 128 - rc  # 被信号杀死，按 shell 惯例返回 128+信号
                if rc == 0:
                    log("命令正常结束（exit 0）")
                else:
                    log(f"命令自己失败（exit {rc}），不是卡住；原因看它的输出")
                return rc
            idle, limit = info
            tail = last_line(o["progress"]) or "（进度文件里还没有内容）"
            log(f"卡住：{fmt_duration(idle)} 没有新进度（上限 {fmt_duration(limit)}）。最后一行进度：{tail}")
            log(self.hint())
            if o["writes_data"]:
                log(f"命令声明了会写数据，没有杀。卡住，需要人看。pid={self.proc.pid}，进程组={self.proc.pid}")
                return EXIT_STALL_KEPT
            clean = kill_group(self.proc, o["grace"])
            log(
                "已杀掉整个进程组（自己另开会话脱离进程组的后台进程管不到）"
                if clean
                else "杀过了，但进程组里还有残留，需要人看"
            )
            if o["cleanup"]:
                self.run_cleanup()
            if not clean:
                return EXIT_STALL_LEFTOVER
            if n < total:
                log("重跑一次")
        log(f"未验证：{total} 次尝试都在最长没进展时间内没有进度。最后一行进度：{tail}")
        return EXIT_STALL_KILLED

    def run(self):
        for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT):
            signal.signal(s, self.on_signal)
        try:
            return self._run()
        except BaseException:
            self.abort_children()
            raise


def main():
    opts, cmd = parse_args(sys.argv[1:])
    sys.exit(Runner(opts, cmd).run())


if __name__ == "__main__":
    main()
