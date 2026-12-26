#!/usr/bin/env python3
"""Collect live nvauto/headless-Claude status for the HTML dashboard.

Writes auto/status-data.js (window.STATUS_DATA = {...}) atomically.
Run: /usr/bin/python3 auto/bin/status_snapshot.py [--js PATH]
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

BIN = Path(__file__).resolve().parent
AUTO = BIN.parent
ROOT = AUTO.parent
STATE = AUTO / "state"
RESULTS = AUTO / "results"
PENDING = AUTO / "jobs" / "pending"
LOGS = AUTO / "logs"


def read_text(path, default=""):
    try:
        return Path(path).read_text(errors="ignore")
    except OSError:
        return default


def read_state(name, default=""):
    s = read_text(STATE / name).strip()
    return s if s else default


def parse_kv_file(path):
    out = {}
    for line in read_text(path).splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        out[k] = v
    return out


def parse_dt(s):
    s = (s or "").strip()
    for fmt in ("%Y-%m-%d %H:%M:%S %z", "%Y-%m-%d %H:%M:%S"):
        try:
            return datetime.strptime(s, fmt)
        except ValueError:
            pass
    return None


def fmt_duration(sec):
    if sec is None:
        return "-"
    sec = max(0, int(sec))
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    if h:
        return f"{h}h {m:02d}m {s:02d}s"
    if m:
        return f"{m}m {s:02d}s"
    return f"{s}s"


def parse_etime(etime):
    days = 0
    if "-" in etime:
        d, etime = etime.split("-", 1)
        days = int(d)
    parts = etime.split(":")
    try:
        if len(parts) == 3:
            sec = days * 86400 + int(parts[0]) * 3600 + int(parts[1]) * 60 + int(parts[2])
        elif len(parts) == 2:
            sec = days * 86400 + int(parts[0]) * 60 + int(parts[1])
        else:
            sec = days * 86400 + int(parts[0])
        return sec
    except ValueError:
        return None


def find_claude_agent():
    try:
        out = subprocess.run(
            ["ps", "-axo", "pid,ppid,etime,%cpu,stat,command"],
            capture_output=True, text=True, timeout=5,
        ).stdout
    except Exception:
        return None
    for line in out.splitlines():
        if "claude -p --dangerously-skip-permissions" in line and "grep" not in line:
            parts = line.strip().split(None, 5)
            if len(parts) < 6:
                continue
            pid, ppid, etime, cpu, stat, cmd = parts
            return {
                "pid": int(pid) if pid.isdigit() else pid,
                "ppid": int(ppid) if ppid.isdigit() else ppid,
                "etime": etime,
                "elapsed_sec": parse_etime(etime),
                "cpu": cpu,
                "stat": stat,
                "cmd": cmd[:120],
            }
    return None


def find_parent_postboot(ppid):
    if not ppid:
        return None
    try:
        out = subprocess.run(
            ["ps", "-o", "pid,etime,command", "-p", str(ppid)],
            capture_output=True, text=True, timeout=5,
        ).stdout.splitlines()
    except Exception:
        return None
    if len(out) < 2:
        return None
    parts = out[1].strip().split(None, 2)
    return {"pid": parts[0], "etime": parts[1], "command": parts[2][:160] if len(parts) > 2 else ""}


def load_agent_limit():
    limit = 5
    env = os.environ.get("AUTO_MAX_AGENT_ITERATIONS")
    if env and env.isdigit():
        limit = int(env)
    cfg = AUTO / "config.env"
    for line in read_text(cfg).splitlines():
        m = re.match(r"\s*(?:export\s+)?AUTO_MAX_AGENT_ITERATIONS=['\"]?(\d+)", line)
        if m:
            limit = int(m.group(1))
    return limit


def tail_lines(path, n=20):
    lines = read_text(path).splitlines()
    return lines[-n:]


def last_nvk_reasons(res_dir, n=6):
    lines = read_text(res_dir / "nvmtl-probe.log").splitlines()
    hits = []
    for line in lines:
        m = re.search(r"NVMTL: nvk-reason:\s*(.+)$", line)
        if m:
            hits.append(m.group(1).strip())
    return hits[-n:]


def last_kernel_issue(res_dir):
    lines = read_text(res_dir / "kernel.log").splitlines()
    keys = ("withheld", "NOT starting", "did not come up", "headless check: no NVIDIA", "status 0x", "failed")
    hits = []
    for l in lines:
        if ("NVAccel:" in l or "NVRMLegacy:" in l) and any(k in l for k in keys):
            # strip unified-log prefix: "2026-12-22 13:32:29.706 Df kernel[0:15c] (NVAccel) "
            m = re.search(r"\((?:NVAccel|NVRMLegacy)\)\s*(.*)$", l)
            hits.append((m.group(1) if m else l).strip())
    return hits[-1] if hits else ""


def extract_issue(res_dir, summary, latest_summary_path):
    if not res_dir or not res_dir.exists():
        return {
            "state": "none",
            "headline": "还没有测试结果",
            "short": "还没有测试结果",
            "details": [],
            "reasons": [],
        }
    if summary is None:
        summary = {}
    passed = bool(summary.get("pass"))
    exit_code = summary.get("test_exit")
    mtl = read_text(res_dir / "mtlprobe.txt").splitlines()
    reasons = last_nvk_reasons(res_dir)
    alloc_fail = [l.strip() for l in mtl if "status 0x" in l and "ALLOC" in l]
    probe_tail = [l.strip() for l in mtl if l.strip()][-8:]
    details = []
    if exit_code is not None and not passed:
        details.append(f"mtlprobe 退出码 {exit_code}")
    if alloc_fail:
        details.append("最后 RM 分配: " + alloc_fail[-1])
    for line in probe_tail[-4:]:
        if line.startswith(("FAIL", "RESULT", "nvrm: ALLOC", "nvrm: CONTROL")):
            if line not in details:
                details.append(line[:240])
    kernel_issue = last_kernel_issue(res_dir)
    if reasons:
        headline = "；".join(reasons[-2:])[:300]
    elif not passed and kernel_issue:
        headline = kernel_issue[:300]
    elif not passed:
        head = [l for l in mtl if l.startswith("FAIL") or "RESULT FAIL" in l]
        headline = head[-1][:240] if head else "测试失败（见结果目录）"
    else:
        headline = "无未解决问题（本轮测试 PASS）"

    # Short, actionable one-line blocker for the redesigned panel.
    short = ""
    informative = [r for r in reasons if ("NV_STATUS" in r or "nvRmApi" in r)]
    if passed:
        short = "无未解决问题（本轮测试 PASS）"
    elif informative:
        r = re.sub(r"^[WE]\s+\S+:\s*", "", informative[-1]).strip()
        short = r[:200]
    if not passed and not short and alloc_fail:
        m = re.search(r"ALLOC class (0x[0-9a-fA-F]+).*status (0x[0-9a-fA-F]+)", alloc_fail[-1])
        if m:
            short = f"RM ALLOC class {m.group(1)} 返回 {m.group(2)}"
    if not passed and not short and kernel_issue:
        short = kernel_issue[:200]
    if not passed and not short:
        short = headline[:200]
    if kernel_issue:
        details.append("内核: " + kernel_issue[:240])
    return {
        "state": "good" if passed else "critical",
        "headline": headline,
        "short": short,
        "details": details[-6:],
        "reasons": reasons,
    }


def load_agent_progress():
    path = STATE / "agent_progress.json"
    try:
        d = json.loads(read_text(path))
    except Exception:
        return None
    if not isinstance(d, dict):
        return None
    doing = str(d.get("doing") or "").strip()
    nxt = str(d.get("next") or d.get("next_step") or "").strip()
    if not doing and not nxt:
        return None
    details = d.get("details") or []
    if isinstance(details, str):
        details = [details]
    if not isinstance(details, list):
        details = []
    return {
        "updated": str(d.get("updated") or "").strip(),
        "doing": doing,
        "next": nxt,
        "details": [str(x).strip() for x in details if str(x).strip()][:8],
        "source": "agent_progress.json",
    }


def _proc_table():
    try:
        out = subprocess.run(["ps", "-axo", "pid,ppid,command"], capture_output=True, text=True, timeout=5).stdout
    except Exception:
        return []
    rows = []
    for line in out.splitlines()[1:]:
        parts = line.strip().split(None, 2)
        if len(parts) < 3 or not parts[0].isdigit():
            continue
        rows.append({"pid": int(parts[0]), "ppid": int(parts[1]) if parts[1].isdigit() else 0, "cmd": parts[2]})
    return rows


def _descendant_commands(root_pid, rows):
    children = {}
    for r in rows:
        children.setdefault(r["ppid"], []).append(r)
    out, stack, seen = [], [int(root_pid)], set()
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        for r in children.get(pid, []):
            if r["pid"] not in seen:
                out.append(r)
                stack.append(r["pid"])
    return out


def _recent_tmp_files(limit=6, age_sec=1800):
    """Fast recent-file scan: top-level tmp + shallow *_diag dirs + the known Mesa compiler dirs.
    Never recursively walk all of tmp (it holds large LLVM/Mesa build trees)."""
    now = time.time()
    found = {}

    def add(path):
        try:
            if not path.is_file() or path.name.endswith((".log", ".err", ".out")):
                return
            st = path.stat()
            if now - st.st_mtime > age_sec:
                return
            rel = str(path.relative_to(ROOT))
            if rel.startswith("tmp/tc/nvk-legacy-out/mesa/build/"):
                return
            if rel not in found or st.st_mtime > found[rel]:
                found[rel] = st.st_mtime
        except OSError:
            pass

    def scan_dir(d, max_entries, depth, allowed_subdirs=None):
        try:
            entries = list(os.scandir(d))[:max_entries]
        except OSError:
            return
        for e in entries:
            try:
                p = Path(e.path)
                if e.is_file(follow_symlinks=False):
                    add(p)
                elif depth > 0 and e.is_dir(follow_symlinks=False):
                    if allowed_subdirs is None or e.name in allowed_subdirs:
                        scan_dir(p, max_entries, depth - 1, allowed_subdirs)
            except OSError:
                continue

    tmp = ROOT / "tmp"
    if not tmp.exists():
        return []
    try:
        top = list(os.scandir(tmp))
    except OSError:
        return []
    for e in top:
        try:
            p = Path(e.path)
            if e.is_file(follow_symlinks=False):
                add(p)
            elif e.is_dir(follow_symlinks=False):
                if e.name.endswith("_diag"):
                    scan_dir(p, 200, 2, {"vk", "sh", "sh2", "gp_air", "alu_air", "spvcache"})
                elif e.name in ("metal_perf_bench", "face_detection_test", "gb4probe"):
                    scan_dir(p, 100, 1)
        except OSError:
            continue
    for rel in (
        "tmp/tc/nvk-legacy-out/mesa/src/nouveau/compiler/nak",
        "tmp/tc/nvk-legacy-out/mesa/src/nouveau/vulkan",
    ):
        d = ROOT / rel
        if d.is_dir():
            scan_dir(d, 300, 0)
    out = sorted(found.items(), key=lambda kv: -kv[1])[:limit]
    return [rel for rel, _ in out]


def _command_snippet(cmd, keys, maxlen=220):
    low = cmd.lower()
    for k in keys:
        i = low.find(k)
        if i < 0:
            continue
        start = max(0, i - 24)
        ev = cmd.find("eval '", start)
        if 0 <= ev < i:
            start = ev + 6
        snip = cmd[start:start + maxlen].strip()
        return snip
    return ""


def describe_live_activity(agent):
    if not agent or not agent.get("pid"):
        return {"doing": "", "next": "", "updated": "", "details": [], "source": "live", "process": "", "recent_files": []}
    rows = _proc_table()
    desc = _descendant_commands(agent.get("pid"), rows)
    proc_txt = ""
    details = []
    gpu_keys = ("vkbench", "alubench", "gpubench", "membench", "mulbench", "clock_probe", "devbench")
    # Prefer the real binary invocation over shell wrappers whose command line merely contains the name.
    for r in sorted(desc, key=lambda x: (0 if any(x["cmd"].lstrip().startswith(p) or ("/" + p) in x["cmd"].split(" ")[0] for p in gpu_keys) else 1, len(x["cmd"]))):
        cmd = r["cmd"]
        low = cmd.lower()
        if any(x in low for x in gpu_keys):
            proc_txt = "运行 GPU 微基准：" + (_command_snippet(cmd, gpu_keys) or cmd[:220])
            break
        if "geekbench_x86_64" in low or "geekbench 4" in low:
            proc_txt = "运行 Geekbench Metal 基准：" + (_command_snippet(cmd, ("geekbench_x86_64", "geekbench 4")) or cmd[:220])
            break
    if not proc_txt:
        for r in desc:
            low = r["cmd"].lower()
            if any(x in low for x in ("ninja -c", "meson ", "cargo build", "cargo test", "xcrun clang", "build_legacy_nvk", "build_nvmtl_plugin", "build_xlate")):
                proc_txt = "构建/编译：" + (_command_snippet(r["cmd"], ("ninja -c", "meson ", "cargo build", "cargo test", "xcrun clang", "build_legacy_nvk", "build_nvmtl_plugin", "build_xlate")) or r["cmd"][:220])
                break
    if not proc_txt:
        for r in desc:
            low = r["cmd"].lower()
            if any(x in low for x in ("nvauto", "run_preboot", "postboot", "metal_perf_bench", "face_detection_test", "core_regression_test")):
                proc_txt = "运行自动化脚本：" + (_command_snippet(r["cmd"], ("nvauto", "run_preboot", "postboot", "metal_perf_bench", "face_detection_test", "core_regression_test")) or r["cmd"][:220])
                break
    if not proc_txt:
        for r in desc:
            if any(x in r["cmd"] for x in ("bash -c", "zsh -c", "python", "clang", "sh ")):
                proc_txt = "执行命令：" + (_command_snippet(r["cmd"], ("eval '", "python", "clang", "bash -c", "zsh -c")) or r["cmd"][:220])
                break
    recent = _recent_tmp_files()
    if recent:
        details.append("最近改动/生成的 tmp 文件：" + ", ".join(recent[:4]))
    for r in desc:
        if any(x in r["cmd"].lower() for x in ("vkbench", "alubench", "gpubench", "membench", "mulbench", "ninja -c", "build_legacy_nvk")):
            details.append("活动进程：" + (_command_snippet(r["cmd"], gpu_keys + ("ninja -c", "build_legacy_nvk")) or r["cmd"][:220]))
            break
    return {
        "doing": proc_txt,
        "next": "",
        "updated": "",
        "details": details,
        "source": "live process/tmp scan",
        "process": proc_txt,
        "recent_files": recent,
    }


def summarize_next_plan(job_id, job_conf, agent, pending, remaining, max_iter, used_iter, latest_summary, phase="idle", pending_reboot="", agent_activity=None):
    notes_path = STATE / "AGENT_NOTES.md"
    notes = read_text(notes_path).strip()
    plan = ""
    if pending_reboot:
        plan = f"等待自动重启 → 开机后 LaunchAgent 执行 job {pending_reboot}（等待 NVAccel headless 就绪 → Wi-Fi → 测试 → 收集结果）。"
    elif phase in ("post", "inline"):
        plan = f"job {job_id or '当前任务'} 自动测试进行中：等待 NVAccel headless 检查与 Wi-Fi → 运行测试/收集日志 → 完成后启动下一步（{job_conf.get('JOB_ACTION', 'agent')}）。"
    if not plan and pending:
        first = pending[0]
        plan = f"待执行 job {first['id']}（{first.get('action') or 'action?'}，reboot={first.get('reboot') or '?'}）：{first.get('notes') or '(无说明)'}"
    if not plan and agent:
        act = agent_activity or {}
        doing = (act.get("doing") or "").strip()
        nxt = (act.get("next") or "").strip()
        if doing and nxt:
            plan = f"Claude 当前正在做：{doing} 下一步：{nxt}"
        elif doing:
            plan = f"Claude 当前正在做：{doing}"
        elif nxt:
            plan = f"下一步：{nxt}"
        else:
            plan = f"headless Claude 正在处理 {job_id or '当前任务'}（尚未写入具体活动；请更新 auto/state/agent_progress.json）。"
    if not plan and notes:
        # prefer a "Next/下一步" section, else the first non-heading line
        lines = notes.splitlines()
        for idx, line in enumerate(lines):
            if line.lstrip().startswith("#") and any(k in line.lower() for k in ("next", "下一步", "计划", "plan")):
                for nxt in lines[idx + 1:]:
                    if nxt.strip() and not nxt.lstrip().startswith("#"):
                        plan = nxt.strip()
                        break
                if plan:
                    break
        if not plan:
            for line in lines:
                t = line.strip()
                if t and not t.startswith("#"):
                    plan = t
                    break
    if not plan and remaining <= 0:
        plan = f"已达到自动迭代上限（{used_iter}/{max_iter}），循环已停止，等待人工检查或 reset-agent。"
    if not plan and exit_code_failed(latest_summary):
        plan = "等待人工/下一轮启动：可手动运行 nvauto run-next 或让 agent 继续。"
    if not plan:
        plan = "等待下一轮任务。"
    act = agent_activity or {}
    return {
        "summary": plan[:1400],
        "doing": (act.get("doing") or "")[:1000],
        "next": (act.get("next") or "")[:1000],
        "progress_updated": act.get("updated") or "",
        "progress_source": act.get("source") or "",
        "progress_details": act.get("details") or [],
        "notes_full": notes[-4000:] if notes else "",
        "notes_path": str(notes_path) if notes else "",
    }


def exit_code_failed(summary):
    return bool(summary and not summary.get("pass"))


def load_roadmap():
    path = AUTO / "roadmap.json"
    try:
        r = json.loads(read_text(path))
    except Exception:
        return {"goal": "", "updated": "", "stages": [], "counts": {}, "percent": 0, "path": str(path)}
    stages = r.get("stages") or []
    done = sum(1 for s in stages if s.get("status") == "done")
    inprog = sum(1 for s in stages if s.get("status") == "in_progress")
    pending = len(stages) - done - inprog
    total = len(stages)
    percent = round((done + 0.5 * inprog) / total * 100) if total else 0
    r["counts"] = {"done": done, "in_progress": inprog, "pending": pending, "total": total}
    r["percent"] = percent
    r["path"] = str(path)
    return r


def read_boot_epoch():
    try:
        out = subprocess.run(["sysctl", "-n", "kern.boottime"], capture_output=True, text=True, timeout=3).stdout
        m = re.search(r"sec\s*=\s*(\d+)", out)
        return int(m.group(1)) if m else None
    except Exception:
        return None


def read_nvaccel_headless():
    try:
        out = subprocess.run(["sysctl", "-n", "debug.nvaccel_headless"], capture_output=True, text=True, timeout=3)
        v = out.stdout.strip()
        return v if v != "" else None
    except Exception:
        return None


def build_status():
    now = datetime.now()
    phase = read_state("phase", "idle")
    current = read_state("current", "")
    last_result = read_state("last_result", "")
    pending_reboot = read_state("pending_reboot", "")
    paused = (STATE / "PAUSE").exists()
    heartbeat = read_state("heartbeat", "")
    last_wifi = read_state("last_wifi", "")
    helper = os.access("/usr/local/sbin/nvauto-root", os.X_OK)
    nvh = read_nvaccel_headless()
    used_iter_txt = read_state("agent_iterations", "0")
    try:
        used_iter = int(used_iter_txt)
    except ValueError:
        used_iter = 0
    max_iter = load_agent_limit()
    remaining = max(0, max_iter - used_iter)

    # job config (prefer state/current.job, fallback latest result job.job)
    job_conf = parse_kv_file(STATE / "current.job")
    job_id = current or job_conf.get("JOB_ID") or last_result or ""

    # latest result directory (by mtime)
    res_dirs = []
    if RESULTS.exists():
        res_dirs = [p for p in RESULTS.iterdir() if p.is_dir()]
        res_dirs.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    latest_dir = res_dirs[0] if res_dirs else None
    if current and (RESULTS / current).is_dir():
        latest_dir = RESULTS / current
    summary = None
    latest_summary_path = None
    if latest_dir:
        sp = latest_dir / "summary.json"
        if sp.exists():
            latest_summary_path = sp
            try:
                summary = json.loads(read_text(sp))
            except Exception:
                summary = None
    if not job_conf and latest_dir:
        job_conf = parse_kv_file(latest_dir / "job.job")
        job_id = job_id or job_conf.get("JOB_ID", "")

    # timing
    preboot_info = parse_kv_file(latest_dir / "preboot.txt") if latest_dir else {}
    start_dt = parse_dt(preboot_info.get("started"))
    summary_dt = parse_dt(summary.get("timestamp")) if summary else None
    agent = find_claude_agent()
    boot_epoch = read_boot_epoch()
    effective_start = start_dt.replace(tzinfo=None) if start_dt is not None else None
    if effective_start is not None and boot_epoch is not None:
        # If the machine was off/rebooted after preboot recorded its start time, do not count powered-off
        # wall time (e.g. test20 preboot at 13:57, boot at 19:34) as job elapsed time.
        start_epoch = effective_start.timestamp()
        if boot_epoch > start_epoch:
            effective_start = datetime.fromtimestamp(boot_epoch)
    test_elapsed_sec = None
    if summary_dt is not None and effective_start is not None:
        test_elapsed_sec = (summary_dt.replace(tzinfo=None) - effective_start).total_seconds()
    if effective_start is not None:
        end_dt = now if (agent or phase in ("post", "inline")) else (summary_dt.replace(tzinfo=None) if summary_dt else now)
        job_elapsed_sec = (end_dt - effective_start).total_seconds()
    else:
        job_elapsed_sec = None

    # history list
    history = []
    for d in res_dirs[:10]:
        s = None
        sp = d / "summary.json"
        if sp.exists():
            try:
                s = json.loads(read_text(sp))
            except Exception:
                s = None
        pj = parse_kv_file(d / "job.job")
        pre = parse_kv_file(d / "preboot.txt")
        history.append({
            "id": d.name,
            "pass": bool(s.get("pass")) if s else None,
            "in_progress": bool(d.name == job_id and phase in ("post", "inline") and s is None),
            "timestamp": (s or {}).get("timestamp") or pre.get("started") or "",
            "test": (s or {}).get("test") or pj.get("JOB_TEST") or "",
            "action": (s or {}).get("action") or pj.get("JOB_ACTION") or "",
            "notes": (s or {}).get("notes") or pj.get("JOB_NOTES") or "",
        })

    issue = extract_issue(latest_dir, summary, latest_summary_path)
    if nvh is not None and nvh != "1" and issue.get("state") != "none":
        issue["details"] = (issue.get("details") or []) + [f"debug.nvaccel_headless={nvh}（NVAccel headless 检查未通过时 MetalPluginName 会保持 withheld）"]
        issue["details"] = issue["details"][-6:]
    if phase in ("post", "inline") and not latest_summary_path:
        issue = {
            "state": "pending",
            "headline": f"{job_id or '当前任务'} 正在执行自动测试，结果尚未生成…",
            "short": "自动测试进行中，等待结果…",
            "details": [
                f"阶段: {phase}（开机后自动流程进行中）",
                f"结果目录: {latest_dir.name if latest_dir else '-'}",
            ],
            "reasons": [],
        }

    pending = []
    if PENDING.exists():
        for p in sorted(PENDING.glob("*.job")):
            c = parse_kv_file(p)
            pending.append({
                "id": c.get("JOB_ID", p.stem),
                "action": c.get("JOB_ACTION", ""),
                "reboot": c.get("JOB_REBOOT", ""),
                "notes": c.get("JOB_NOTES", ""),
                "file": p.name,
            })

    progress = load_agent_progress()
    live_activity = describe_live_activity(agent) if agent else {"doing": "", "next": "", "updated": "", "details": [], "source": "", "process": "", "recent_files": []}
    if progress:
        agent_activity = {
            "doing": progress.get("doing") or live_activity.get("doing") or "",
            "next": progress.get("next") or live_activity.get("next") or "",
            "updated": progress.get("updated") or "",
            "source": "agent_progress.json",
            "details": (progress.get("details") or []) + (live_activity.get("details") or []),
            "live_process": live_activity.get("process") or "",
            "recent_files": live_activity.get("recent_files") or [],
        }
    else:
        agent_activity = live_activity
    next_plan = summarize_next_plan(job_id, job_conf, agent, pending, remaining, max_iter, used_iter, summary, phase, pending_reboot, agent_activity)

    agent_log_path = (latest_dir / "agent.log") if latest_dir else None
    agent_log_tail = ""
    if agent_log_path and agent_log_path.exists():
        t = read_text(agent_log_path)
        agent_log_tail = t[-1600:]

    parent = find_parent_postboot(agent.get("ppid")) if agent else None

    status = {
        "generated_at": now.strftime("%Y-%m-%d %H:%M:%S"),
        "generated_ts": now.timestamp(),
        "system": {
            "paused": paused,
            "helper": helper,
            "phase": phase,
            "wifi": "online" if last_wifi else "unknown",
            "last_wifi": last_wifi,
            "nvaccel_headless": nvh,
            "heartbeat": heartbeat,
        },
        "job": {
            "id": job_id or "（无）",
            "current": current,
            "phase": phase,
            "mode": job_conf.get("JOB_MODE", ""),
            "action": job_conf.get("JOB_ACTION", ""),
            "notes": job_conf.get("JOB_NOTES", ""),
            "started": preboot_info.get("started", ""),
            "elapsed_sec": job_elapsed_sec,
            "elapsed": fmt_duration(job_elapsed_sec),
            "test_elapsed_sec": test_elapsed_sec,
            "test_elapsed": fmt_duration(test_elapsed_sec),
            "end_timestamp": summary.get("timestamp") if summary else "",
            "summary_pass": (bool(summary.get("pass")) if summary else None),
            "test_exit": summary.get("test_exit") if summary else None,
            "latest_result": latest_dir.name if latest_dir else "",
            "active": bool(phase in ("post", "inline") or agent),
        },
        "automation": {
            "used_iterations": used_iter,
            "max_iterations": max_iter,
            "remaining_iterations": remaining,
            "path": str(STATE / "agent_iterations"),
            "pending_reboot": pending_reboot,
        },
        "issue": issue,
        "next_plan": next_plan,
        "agent_activity": agent_activity,
        "agent": {
            "running": bool(agent),
            "pid": agent["pid"] if agent else None,
            "elapsed": agent["etime"] if agent else "",
            "elapsed_sec": agent["elapsed_sec"] if agent else None,
            "cpu": agent["cpu"] if agent else "",
            "stat": agent["stat"] if agent else "",
            "parent": parent,
            "log_path": str(agent_log_path) if agent_log_path else "",
            "log_tail": agent_log_tail,
            "doing": agent_activity.get("doing") or "",
            "next": agent_activity.get("next") or "",
            "activity_updated": agent_activity.get("updated") or "",
            "activity_source": agent_activity.get("source") or "",
        },
        "pending_jobs": pending,
        "history": history,
        "roadmap": load_roadmap(),
        "log_tail": tail_lines(LOGS / "launchagent.out.log", 24),
    }
    return status


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--js", default=str(AUTO / "status-data.js"))
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()
    status = build_status()
    payload = json.dumps(status, ensure_ascii=False, indent=2)
    if args.json:
        print(payload)
        return
    js = "window.STATUS_DATA = " + json.dumps(status, ensure_ascii=False) + ";\n"
    out = Path(args.js)
    tmp = out.with_name(out.name + f".tmp.{os.getpid()}")
    tmp.write_text(js, encoding="utf-8")
    os.replace(tmp, out)


if __name__ == "__main__":
    main()
