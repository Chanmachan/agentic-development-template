#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 0 ]; then
  echo "usage: lanes.sh" >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "lanes.sh: python3 not found" >&2
  exit 1
fi

if ! git rev-parse --git-common-dir >/dev/null 2>&1; then
  echo "lanes.sh: not a git repository" >&2
  exit 1
fi

exec python3 - <<'PY'
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys

SANITIZE_RE = re.compile(
    r"[\x00-\x1f\x7f\u0080-\u009f\u200b-\u200f\u2028\u2029\u202a-\u202e\u2060\u2066-\u2069\ufeff]+"
)
FIELD_UNSAFE_RE = re.compile(r"[\s=\[\],]+")
ASC_ALNUM = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
BEFORE_BAD = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./-")
AFTER_BAD = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_/-")
SYNC_LOCAL = "missing: run bash scripts/sync-local-docs.sh"


def sanitize(val):
    if not isinstance(val, str):
        return "-"
    return SANITIZE_RE.sub(" ", val)


def field_safe(val):
    if not isinstance(val, str):
        return "-"
    s = FIELD_UNSAFE_RE.sub("_", val)
    return s if s else "-"


def fmt_field(val):
    if val is None:
        return "-"
    if isinstance(val, bool):
        return "true" if val else "false"
    if isinstance(val, int):
        return str(val)
    if isinstance(val, float):
        return str(int(val)) if val.is_integer() else str(val)
    if isinstance(val, str):
        s = sanitize(val)
        if not s:
            return "-"
        return field_safe(s)
    return "-"


def git_lines(args):
    try:
        out = subprocess.check_output(
            ["git"] + args, stderr=subprocess.DEVNULL, text=True
        )
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None
    return out


def git_common_src():
    common = git_lines(["rev-parse", "--git-common-dir"])
    if common is None:
        return None
    common = os.path.realpath(common.strip())
    return os.path.dirname(common)


def parse_registry(path):
    if not os.path.exists(path):
        return [], SYNC_LOCAL
    try:
        fp = open(path, "rb")
    except OSError:
        return [], "unreadable"
    rows = []
    bad = 0
    with fp:
        for raw in fp:
            if not raw.strip():
                continue
            try:
                line = raw.decode("utf-8")
            except UnicodeDecodeError:
                bad += 1
                continue
            try:
                obj = json.loads(line)
            except (json.JSONDecodeError, ValueError, RecursionError):
                bad += 1
                continue
            if not isinstance(obj, dict):
                bad += 1
                continue
            tid = obj.get("id")
            if tid is not None and not isinstance(tid, str):
                bad += 1
                continue
            rows.append(obj)
    if bad:
        return rows, "ok (%d unreadable lines)" % bad
    return rows, "ok"


def parse_worktrees(text):
    entries = []
    cur = None
    for line in text.split("\n"):
        if line == "":
            if cur:
                entries.append(cur)
            cur = None
            continue
        if line.startswith("worktree "):
            if cur:
                entries.append(cur)
            cur = {"path": line[9:], "prunable": False}
        elif cur is None:
            continue
        elif line.startswith("branch "):
            cur["detached"] = False
            cur["branch_ref"] = line[7:]
        elif line == "detached":
            cur["detached"] = True
            cur["branch_ref"] = None
        elif line == "prunable":
            cur["prunable"] = True
        elif line.startswith("prunable "):
            cur["prunable"] = True
    if cur:
        entries.append(cur)
    return entries


def branch_label(entry):
    if entry.get("detached"):
        return "(detached)"
    ref = entry.get("branch_ref")
    if not ref:
        return "-"
    if ref.startswith("refs/heads/"):
        return ref[len("refs/heads/") :]
    return ref


def branch_in_text(branch, text):
    if not branch or "/" not in branch:
        return False
    start = 0
    n = len(branch)
    while True:
        idx = text.find(branch, start)
        if idx < 0:
            return False
        ok = True
        if idx > 0 and text[idx - 1] in BEFORE_BAD:
            ok = False
        if ok and idx + n < len(text):
            nxt = text[idx + n]
            if nxt in AFTER_BAD:
                ok = False
            elif nxt == "." and idx + n + 1 < len(text):
                if text[idx + n + 1] in ASC_ALNUM:
                    ok = False
        if ok:
            return True
        start = idx + 1


def match_done_files(done_dir, branch):
    if not branch or "/" not in branch:
        return []
    if not os.path.isdir(done_dir):
        return []
    hits = []
    try:
        names = os.listdir(done_dir)
    except OSError:
        return []
    for name in names:
        if not name.endswith(".md"):
            continue
        path = os.path.join(done_dir, name)
        try:
            body = open(path, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        if branch_in_text(branch, body):
            hits.append(name[: -len(".md")])
    return hits


def bind_task(entry, rows, done_dir, is_main):
    path = entry["path"]
    branch = branch_label(entry)
    detached = entry.get("detached", False)
    folder = os.path.basename(os.path.normpath(path))

    def stage_branch():
        matched = [r for r in rows if r.get("branch") == branch]
        return matched, "branch"

    def stage_folder():
        matched = [r for r in rows if r.get("id") == folder]
        return matched, "folder"

    def stage_done():
        ids = match_done_files(done_dir, branch)
        if not ids:
            return None, "done-file"
        if len(ids) > 1:
            return [None, None], "done-file"
        tid = ids[0]
        pr = pr_for(rows, tid)
        return [{"id": tid, "status": "done", "pr": pr}], "done-file"

    if is_main:
        stages = [stage_branch]
    elif detached:
        stages = [stage_folder]
    else:
        stages = [stage_branch, stage_folder, stage_done]

    for step in stages:
        matched, by_name = step()
        if matched is None:
            continue
        if by_name == "done-file" and matched == [None, None]:
            return "?", "?", "-", field_safe(by_name)
        if not matched:
            continue
        if len(matched) > 1:
            ids = {r.get("id") for r in matched}
            if len(ids) > 1:
                return "?", "?", "-", field_safe(by_name)
        r = matched[0]
        if by_name == "done-file":
            return (
                fmt_field(r.get("id")),
                "done",
                fmt_field(r.get("pr")),
                field_safe(by_name),
            )
        return (
            fmt_field(r.get("id")),
            fmt_field(r.get("status")),
            fmt_field(r.get("pr")),
            field_safe(by_name),
        )
    return "-", "-", "-", "-"


def pr_for(rows, tid):
    for r in rows:
        if r.get("id") == tid:
            return r.get("pr")
    return None


def orca_timeout():
    raw = os.environ.get("LANES_ORCA_TIMEOUT", "")
    try:
        v = float(raw)
    except (TypeError, ValueError):
        return 5.0
    if not math.isfinite(v) or v <= 0:
        return 5.0
    return v


def orca_run(argv, timeout_sec):
    try:
        proc = subprocess.Popen(
            ["orca"] + argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError:
        return None, "missing"
    try:
        out, _ = proc.communicate(timeout=timeout_sec)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            proc.kill()
        proc.wait()
        return None, "timed out"
    if proc.returncode != 0:
        return None, "fail"
    return out, None


def load_orca():
    if not shutil.which("orca"):
        return {}, "not installed"
    timeout = orca_timeout()
    out, err = orca_run(["status", "--json"], timeout)
    if err == "timed out":
        return {}, "timed out"
    if err or out is None:
        return {}, "not running"
    try:
        status = json.loads(out.decode("utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError, ValueError, RecursionError):
        return {}, "not running"
    if not isinstance(status, dict):
        return {}, "not running"
    rt = status.get("result")
    if not isinstance(rt, dict):
        return {}, "not running"
    runtime = rt.get("runtime")
    if not isinstance(runtime, dict) or runtime.get("reachable") is not True:
        return {}, "not running"
    out2, err2 = orca_run(["worktree", "ps", "--json"], timeout)
    if err2 == "timed out":
        return {}, "timed out"
    if err2 or out2 is None:
        return {}, "unreadable"
    try:
        ps = json.loads(out2.decode("utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError, ValueError, RecursionError):
        return {}, "unreadable"
    if not isinstance(ps, dict):
        return {}, "unreadable"
    res = ps.get("result")
    if not isinstance(res, dict):
        return {}, "unreadable"
    wts = res.get("worktrees")
    if not isinstance(wts, list):
        return {}, "unreadable"
    partial = res.get("truncated") is True
    by_path = {}
    for item in wts:
        if not isinstance(item, dict):
            continue
        p = item.get("path")
        if not isinstance(p, str):
            continue
        rp = os.path.realpath(p)
        agents = item.get("agents")
        agent_s = format_agents(agents)
        prev = by_path.get(rp)
        if prev is None:
            by_path[rp] = agent_s
        elif agent_s == "-":
            continue
        elif prev == "-":
            by_path[rp] = agent_s
        else:
            by_path[rp] = prev + "," + agent_s
    label = "ok"
    if partial:
        label = "partial (the list was truncated)"
    return by_path, label


def format_agents(agents):
    if not isinstance(agents, list) or not agents:
        return "-"
    parts = []
    for a in agents:
        if not isinstance(a, dict):
            continue
        at = a.get("agentType")
        st = a.get("state")
        if not isinstance(at, str):
            at = "-"
        if not isinstance(st, str):
            st = "-"
        parts.append(
            "%s:%s" % (field_safe(sanitize(at)), field_safe(sanitize(st)))
        )
    if not parts:
        return "-"
    return ",".join(parts)


def tags_for(entry, is_main, status):
    tags = []
    if is_main:
        tags.append("[main]")
    if not is_main and status == "done":
        tags.append("[done: worktree remains]")
    if entry.get("prunable"):
        tags.append("[missing]")
    return " ".join(tags)


def main():
    src = git_common_src()
    if src is None:
        print("lanes.sh: not a git repository", file=sys.stderr)
        sys.exit(1)
    registry_path = os.path.join(src, "tasks", "tasks.jsonl")
    done_dir = os.path.join(src, "tasks", "done")
    wt_text = git_lines(["worktree", "list", "--porcelain"])
    if wt_text is None:
        print("lanes.sh: not a git repository", file=sys.stderr)
        sys.exit(1)
    entries = parse_worktrees(wt_text)
    rows, reg_status = parse_registry(registry_path)
    orca_map, orca_status = load_orca()

    print("lanes: %d worktrees" % len(entries))
    print("registry: %s" % reg_status)
    print("orca: %s" % orca_status)

    for i, entry in enumerate(entries):
        is_main = i == 0
        path = sanitize(entry["path"])
        branch = branch_label(entry)
        branch_out = field_safe(sanitize(branch)) if branch else "-"
        task, status, pr, by = bind_task(entry, rows, done_dir, is_main)
        rp = os.path.realpath(entry["path"])
        agent = orca_map.get(rp, "-")
        tag_s = tags_for(entry, is_main, status)
        line = "- %s task=%s status=%s branch=%s pr=%s agent=%s by=%s" % (
            path,
            task,
            status,
            branch_out,
            pr,
            agent,
            by,
        )
        if tag_s:
            line = line + " " + tag_s
        print(line)


main()
PY
