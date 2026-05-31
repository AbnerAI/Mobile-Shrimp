#!/usr/bin/env python3
"""Blocking Feishu CLI Bot using lark-cli event consume."""
import json
import fcntl
import os
import re
import shlex
import subprocess
import sys
import tempfile
import threading
from datetime import datetime
from pathlib import Path

DEFAULT_WORKDIR = Path(__file__).resolve().parent
CHAT_ID = os.environ.get("FEISHU_CHAT_ID", "<FEISHU_CHAT_ID>").strip()
USER_OPEN_ID = os.environ.get("FEISHU_USER_OPEN_ID", "<FEISHU_USER_OPEN_ID>").strip()
LARK_CLI = os.environ.get("LARK_CLI", "lark-cli").strip()
CODEX_CLI = os.environ.get("CODEX_CLI", "codex").strip()
DEEPSEEK_CLI = os.environ.get("DEEPSEEK_CLI", "deepseek").strip()
WORKDIR = os.environ.get("FEISHU_BOT_WORKDIR", str(DEFAULT_WORKDIR)).strip()
LOCK_FILE = Path(WORKDIR) / ".event-bot.lock"
AGENT_EXECUTOR = os.environ.get("FEISHU_BOT_AGENT", "codex").strip().lower()
if AGENT_EXECUTOR not in {"codex", "deepseek"}:
    AGENT_EXECUTOR = "codex"


def log(msg):
    print(msg, flush=True)


def is_placeholder(value):
    return not value or value.startswith("<") or "PLACEHOLDER" in value


def validate_config():
    missing = []
    if is_placeholder(CHAT_ID):
        missing.append("FEISHU_CHAT_ID")
    if is_placeholder(USER_OPEN_ID):
        missing.append("FEISHU_USER_OPEN_ID")

    if missing:
        log("[CONFIG] Missing required environment variables: " + ", ".join(missing))
        return False

    return True


def acquire_lock():
    lock_file = LOCK_FILE.open("a+")
    try:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock_file.seek(0)
        owner = lock_file.read().strip()
        log(f"[LOCK] event-bot.py is already running{f' (pid={owner})' if owner else ''}")
        lock_file.close()
        return None

    lock_file.seek(0)
    lock_file.truncate()
    lock_file.write(str(os.getpid()))
    lock_file.flush()
    return lock_file


def run_lark(args, timeout=60):
    cmd = [LARK_CLI, *args, "--as", "bot"]
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout)
    if p.returncode != 0:
        err = (p.stderr or p.stdout or "").strip()
        return "", p.returncode, err
    return p.stdout.strip(), 0, ""


def send(text):
    text = text.strip() or "任务没有返回结果"
    if len(text) > 3500:
        text = text[:3500] + "\n\n[回复过长，已截断]"
    out, code, err = run_lark(["im", "+messages-send", "--chat-id", CHAT_ID, "--text", text])
    if code:
        log(f"[SEND-ERR] {err}")
        return False
    log(f"[SENT] {text[:80]}")
    return True


def run_agent_task(content):
    with tempfile.NamedTemporaryFile(prefix=f"feishu-{AGENT_EXECUTOR}-", suffix=".txt", delete=False) as f:
        out_path = f.name

    prompt = f"""你是由飞书消息触发的本机 {AGENT_EXECUTOR} agent。

飞书用户消息：
{content}

要求：
- 不要只回复“收到”。
- 真正理解并执行用户要你做的事；必要时读取/修改本地文件或运行命令。
- 当前工作目录是 {WORKDIR}。
- 如果任务涉及飞书资源，优先使用本机 lark-cli。
- 如果任务需要用户补充信息或高风险确认，直接说明缺少什么或需要确认什么。
- 最终只输出要发回飞书的一段中文结果，尽量简洁。
"""

    if AGENT_EXECUTOR == "deepseek":
        cmd = [DEEPSEEK_CLI, "exec", "--auto", "--output-format", "text", prompt]
    else:
        cmd = [
            CODEX_CLI,
            "exec",
            "-c",
            "model_reasoning_effort='low'",
            "-C",
            WORKDIR,
            "--skip-git-repo-check",
            "--sandbox",
            "danger-full-access",
            "-o",
            out_path,
            prompt,
        ]

    log(f"[AGENT:{AGENT_EXECUTOR}] " + " ".join(shlex.quote(x) for x in cmd[:8]) + " ...")
    try:
        p = subprocess.run(
            cmd,
            cwd=WORKDIR,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=600,
        )
        answer = Path(out_path).read_text().strip() if AGENT_EXECUTOR == "codex" and Path(out_path).exists() else ""
        if answer:
            return answer
        if p.returncode != 0:
            return f"执行失败：{(p.stderr or p.stdout).strip()[:1500]}"
        return (p.stdout or "任务已执行，但没有返回可发送的结果").strip()
    except subprocess.TimeoutExpired:
        return "执行超时：这个任务超过 10 分钟还没完成。"
    finally:
        try:
            Path(out_path).unlink()
        except FileNotFoundError:
            pass


def reply_for(content):
    c = content.strip()

    if re.match(r"^(帮助|help|\?)$", c, re.I):
        return "飞书 CLI Bot 可用：查日程 | 我的任务 | 创建表格 <标题> | 查联系 <姓名> | 现在几点"

    if re.match(r"^(现在几点|几点|几点了|time)$", c, re.I):
        return "现在是 " + datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    if re.match(r"^(查日程|日程|agenda)$", c, re.I):
        out, code, err = run_lark(["calendar", "+agenda", "--format", "text"])
        if code:
            return f"查询日程失败：{err}"
        return out or "今日暂无日程"

    if re.match(r"^(我的任务|任务|tasks)$", c, re.I):
        out, code, err = run_lark(["task", "+get-my-tasks", "--format", "text"])
        if code:
            return f"查询任务失败：{err}"
        return out or "暂无未完成任务"

    m = re.match(r"^(创建表格|建表)\s+(.+)$", c)
    if m:
        title = m.group(2).strip()
        out, code, err = run_lark(["sheets", "+create", "--title", title])
        if code:
            return f"创建失败：{err}"
        try:
            data = json.loads(out)
            return f"表格已创建：{data.get('data', {}).get('url', '')}" if data.get("ok") else "创建失败"
        except json.JSONDecodeError:
            return out or "创建失败"

    m = re.match(r"^(查联系|找人)\s+(.+)$", c)
    if m:
        query = m.group(2).strip()
        out, code, err = run_lark(["contact", "+search-user", "--query", query, "--format", "text"])
        if code:
            return f"查询失败：{err}"
        return out or "未找到"

    return run_agent_task(c)


def stderr_logger(pipe):
    for line in pipe:
        line = line.rstrip()
        if line:
            log(f"[EVENT] {line}")


def main():
    if not validate_config():
        return 2

    lock_file = acquire_lock()
    if lock_file is None:
        return 0

    jq = (
        f'select(.chat_id == "{CHAT_ID}" '
        f'and .sender_id == "{USER_OPEN_ID}" '
        f'and .message_type == "text") | {{content, message_id}}'
    )

    cmd = [
        LARK_CLI,
        "event",
        "consume",
        "im.message.receive_v1",
        "--as",
        "bot",
        "--jq",
        jq,
    ]

    log("========================================")
    log("Feishu CLI Bot (blocking event listener)")
    log("========================================")
    log(f"[AGENT] executor={AGENT_EXECUTOR}")
    log("[START] " + " ".join(shlex.quote(x) for x in cmd))

    p = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )

    threading.Thread(target=stderr_logger, args=(p.stderr,), daemon=True).start()

    seen = set()
    try:
        for line in p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                log(f"[BAD-EVENT] {line}")
                continue

            message_id = msg.get("message_id", "")
            content = msg.get("content", "").strip()
            if not content or message_id in seen:
                continue
            seen.add(message_id)

            log(f"[CMD] {message_id} {content}")
            send(reply_for(content))
    finally:
        if p.poll() is None:
            p.terminate()
        return p.wait()


if __name__ == "__main__":
    sys.exit(main())
