"""砺儒云课堂 · 刷课控制台（网页版）

管理本机 HTTP 接口、课程状态、引擎及接管服务。

用法：python webui.py   然后浏览器打开 http://127.0.0.1:8765
      （正常使用请双击根目录的「打开控制台.exe」）
"""
import webui_course
import webui_page
import webui_status
from webui_page import _activity_ref, _moodle_url, clean_page_title
import edge_attach
from webui_assets import UI_FILES
from webui_lifecycle import ConsoleTabs, TabGrace
import webui_process as processes
from webui_process import (CREATE_NEW_PROCESS_GROUP, CREATE_NO_WINDOW, alive, k32,
                           _bind_job, _cmdline_from_handle, _pinned_running, _process_cmdline,
                           _terminate_pinned, retire_record)
import webui_core as core
from webui_log import humanize, short_chapter, to_pct
from webui_core import lecture_no
from webui_log_reader import IncrementalLogReader
import json
import math
from datetime import datetime
from typing import NamedTuple
import os
import re
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
PS1 = os.path.join(HERE, "auto_course.ps1")
CONF = os.path.join(HERE, "配置.json")
PACE_FILE = os.path.join(HERE, "请求节奏.json")
LOGFILE = os.path.join(HERE, "运行日志.txt")
PIDFILE = os.path.join(HERE, "run.pid")
STOPFLAG = os.path.join(HERE, "stop.flag")
PAGE_HTML = os.path.join(HERE, "ui", "index.html")
WEB_PID_FILE = os.path.join(HERE, "webui.pid")
COURSE_FILE = os.path.join(HERE, "课程结构.json")      # 引擎写的整门课章节结构

# 防休眠：引擎运行期间保持"系统 + 屏幕"不休眠（挂机刷课的前提）
ES_CONTINUOUS = 0x80000000
ES_SYSTEM_REQUIRED = 0x00000001
ES_DISPLAY_REQUIRED = 0x00000002

HOST, PORT = "127.0.0.1", 8765
DEFAULT_DEBUG_PORT = 9232  # 本机兼容层；已有 Edge 的实际端口从 DevToolsActivePort 读取
# 代码版本标记（随改动递增）：用于确认 8765 上跑的到底是哪一版代码
BUILD_TAG = "2026-12-30-r116"
# 后端能力清单，随 /api/status 一起下发。前端据此判断"我要用的这个接口在不在"。
# 为什么需要它：**页面是每次 GET / 从磁盘读的，刷新一下就是最新的；后端却是常驻进程**，
# 改了 webui.py 不重启它就一直跑旧代码。于是会出现"页面上有新按钮、后端还不认识这个接口"
# 的错位 —— 用户点了才发现，还只看到一句 "unknown action"。
# 有了 caps，页面能**提前**把按钮禁掉并写明原因（重启控制台即可）。
CAPS = ("scan", "attach_edge")

_stop_lock = threading.Lock()
# start / scan / stop / attach-edge 串行化：两个请求同时通过“没在运行”检查，
# 会各起一个引擎；停止流程也会和启动流程抢 run.pid。RLock 允许内部嵌套调用。
_run_lock = threading.RLock()
_console_closing = False


def _serialized(fn):
    def wrapped(*args, **kwargs):
        with _run_lock:
            if _console_closing and fn.__name__ != 'stop_run':
                return False, '控制台正在关闭，请等待退出后重新打开'
            return fn(*args, **kwargs)
    return wrapped


_awake_refresh = threading.Event()


def keep_awake_loop():
    """引擎在跑就保持系统/屏幕唤醒；停了就恢复（线程退出时标志自动失效）。"""
    while True:
        try:
            if engine_alive():
                k32.SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED)
            else:
                k32.SetThreadExecutionState(ES_CONTINUOUS)
        except Exception:  # noqa: BLE001
            pass
        _awake_refresh.wait(30)
        _awake_refresh.clear()


# ---------------- 基础 ----------------
def sys32(name):
    root = os.environ.get("SystemRoot", r"C:\Windows")
    p = os.path.join(root, "System32", name)
    return p if os.path.exists(p) else name


def ps_exe():
    return sys32(os.path.join("WindowsPowerShell", "v1.0", "powershell.exe"))


def read_text(path, limit=None):
    try:
        with open(path, "rb") as f:
            data = f.read()
    except (FileNotFoundError, OSError):
        return []
    try:
        text = data.decode("utf-8-sig")
    except UnicodeDecodeError:
        # 引擎可能正写到一半（最后半个字符）；先按替换字符读，
        # 只有确实大面积不是 UTF-8 时，才回退 GBK 老日志。
        text = data.decode("utf-8-sig", errors="replace")
        if text.count("\ufffd") > 8:
            try:
                text = data.decode("gbk")
            except UnicodeDecodeError:
                pass
    lines = text.splitlines()
    return lines[-limit:] if limit else lines


# ---------------- 引擎状态 / 控制 ----------------
def run_pid():
    return processes.read_pid(PIDFILE)


def is_engine_cmd(cmd):
    return processes.is_engine_cmd(cmd, PS1)


def _is_attach_process(cmd):
    return processes.is_attach_process(cmd, PS1)


def _pin_engine(pid):
    return processes.pin_engine(pid, PS1)


def engine_alive():
    """run.pid 可能被系统复用；只认「PID 活着且命令行确实是引擎」的那一个。"""
    return _running_pid(run_pid())


def _running_pid(p):
    cmd = _process_cmdline(p) if p and p > 0 and alive(p) else ''
    return bool(cmd and is_engine_cmd(cmd) and not _is_attach_process(cmd))


_engine_index = processes.EngineIndex()


def engine_processes(max_age=5.0, force=False):
    return _engine_index.read(PS1, max_age, force)


_active_scan = {"pid": 0, "proc": None}
_scan_lock = threading.RLock()
_scan_handoff = {}
_owned_engines = {}                 # Popen 句柄保护所有本控制台启动的引擎，不只扫描


def _owned_engine_pids(include_launchers=True):
    with _scan_lock:
        for pid, entry in list(_owned_engines.items()):
            if entry['proc'].poll() is not None:
                del _owned_engines[pid]
        return {pid for pid, e in _owned_engines.items()
                if include_launchers or not e['launcher']}


def scan_alive():
    """本控制台刚起的识别进程。

    引擎要等 PowerShell 启动、写完 run.pid 才会被 engine_alive() 认出来；
    在那几秒里 stray_engines() 会把它当成“残留脚本”，前端于是把所有按钮
    （包括范围）锁死。记住 spawn 出来的 PID，先把它从残留里排除。
    """
    with _scan_lock:
        pid = int(_active_scan.get("pid") or 0)
        if not pid:
            return False
        proc = _active_scan.get("proc")
        if proc is not None and getattr(proc, "pid", None) == pid:
            # Our Popen handle is authoritative, including before PowerShell's
            # command line becomes readable. poll also prevents PID reuse.
            active = proc.poll() is None
        else:
            active = alive(pid) and is_engine_cmd(_process_cmdline(pid))
        if not active:
            _active_scan.update(pid=0, proc=None)
        return bool(active)


def _task_snapshot():
    """先枚举，再在登记锁下读取一次 PID、扫描句柄和自有任务，避免把刚注册的扫描列为残留。"""
    engines = engine_processes()
    with _scan_lock:
        tracked = run_pid()
        scanning = scan_alive()
        scan = int(_active_scan["pid"] or 0) if scanning else 0
        owned = _owned_engine_pids()
        # 授权助手始终排除。扫描和播放持有的 Popen 在 run.pid 写入前、删除后都有效。
        task = next((pid for pid in sorted(owned) if not _owned_engines[pid]['launcher']), None)
    strays = [e for e in engines if e["pid"] not in (tracked, scan)
              and e["pid"] not in owned and not _is_attach_process(e["cmd"])]
    return tracked, scanning, strays, task


def stray_engines():
    return _task_snapshot()[2]


class TaskStatus(NamedTuple):
    pid: int | None
    running: bool
    scanning: bool
    strays: list
    starting: bool = False
    issue: str = ""


def _record_issue(pid):
    # 只在未找到已知任务时检查。已退出的旧 PID 由引擎持锁清理。
    if pid is None:
        if os.path.exists(PIDFILE):
            return '无法读取运行记录，请检查 run.pid 后重试'
    elif pid <= 0 or alive(pid):
        return '运行记录指向的进程身份无法核验，已保留 run.pid，请检查后重试'
    return ''


def process_status():
    pid, scanning, strays, task = _task_snapshot()
    if _running_pid(pid):
        return TaskStatus(pid, True, scanning, strays)
    if task:
        return TaskStatus(task, not scanning, scanning, strays, starting=not scanning)
    return TaskStatus(pid, False, scanning, strays, issue='' if scanning or strays else _record_issue(pid))


STRAY_CONFIRM_SECONDS = 15.0
STRAY_RETRY_SECONDS = 60.0
_stray_cleanup_lock = threading.RLock()
_stray_candidates = {}


def _forget_stray(pid):
    record = _stray_candidates.pop(pid, None)
    if record and record.get('proc'):
        k32.CloseHandle(record['proc']['handle'])


def _auto_cleanup_state(pids):
    with _stray_cleanup_lock:
        return {pid: _stray_candidates[pid]['state'] for pid in pids if pid in _stray_candidates}


def _cleanup_run_pid():
    return processes.cleanup_pid(PIDFILE)


def cleanup_strays_once():
    """后台一步：跨轮次持有原进程句柄，确认 15 秒后仅清理仍未被管理的实例。

    不调用 stop_run、不写 stop.flag、不删除 run.pid，不接触正常运行者与 Edge。
    启动/手动停止使用同一 _run_lock；HTTP 状态读取不会触发清理。
    """
    with _run_lock, _stray_cleanup_lock:
        now = time.monotonic()
        tracked = _cleanup_run_pid()
        if tracked is None:
            for pid in list(_stray_candidates):
                _forget_stray(pid)
            return
        candidates = {e['pid']: e for e in stray_engines() if e['pid'] != tracked}
        for pid, record in list(_stray_candidates.items()):
            ended = record.get('proc') and not _pinned_running(record['proc'])
            if pid not in candidates or ended:
                if ended and record['state'] == 'stopping':
                    print('auto-cleanup: 已结束残留引擎 PID %s' % pid, flush=True)
                _forget_stray(pid)
                _engine_index.invalidate()
                candidates.pop(pid, None)
        for pid in candidates:
            record = _stray_candidates.get(pid)
            if record and now < record['retry_at']:
                continue
            if record is None:
                record = {'proc': None, 'since': now, 'retry_at': 0.0, 'state': 'waiting'}
                _stray_candidates[pid] = record
            if record['proc'] is None:
                proc = _pin_engine(pid)
                if not proc or proc['launcher']:
                    if proc:
                        k32.CloseHandle(proc['handle'])
                    record.update(state='failed', retry_at=now + STRAY_RETRY_SECONDS)
                    continue
                record.update(proc=proc, since=now, state='waiting')
            if now - record['since'] < STRAY_CONFIRM_SECONDS:
                continue
            # 即使候选早已确认，终止前仍重读管理身份；独立 bat 可以刚写完 run.pid。
            with _scan_lock:
                tracked = _cleanup_run_pid()
                protected = _owned_engine_pids() | {tracked}
                if scan_alive():
                    protected.add(_active_scan['pid'])
                if tracked is None or pid in protected:
                    _forget_stray(pid)
                    continue
                proc = record['proc']
                cmd = _cmdline_from_handle(proc['handle'])
                if not is_engine_cmd(cmd) or _is_attach_process(cmd):
                    k32.CloseHandle(proc['handle'])
                    record.update(proc=None, state='failed', retry_at=now + STRAY_RETRY_SECONDS)
                    continue
                if not _pinned_running(proc):
                    _forget_stray(pid)
                    continue
                ok = _terminate_pinned(proc)
                record.update(state='stopping' if ok else 'failed', retry_at=now + STRAY_RETRY_SECONDS)
                _engine_index.invalidate()
                if not ok:
                    print('auto-cleanup: 残留引擎 PID %s 未能结束，稍后重试；也可手动停止' % pid, flush=True)


def auto_cleanup_loop(stop_event):
    try:
        while not stop_event.is_set():
            try:
                cleanup_strays_once()
            except Exception as exc:  # 不让一次访问失败永久停掉后台清理
                print('auto-cleanup: 核验暂未完成: %s' % exc, flush=True)
            if stop_event.wait(3.0):
                break
    finally:
        with _stray_cleanup_lock:
            for pid in list(_stray_candidates):
                _forget_stray(pid)


def cleanup_stale_pid():
    # 身份不可读或 PID 被复用时保留记录。只移除已能确认退出的 PID。
    p = _cleanup_run_pid()
    if not p or p < 0 or alive(p):
        return False
    return retire_record(PIDFILE, p)


def maintenance_loop():
    """后台维护：日志超标就轮转（哪怕一直没人点开始，也不让它无限长）"""
    while True:
        time.sleep(300)
        try:
            if rotate_log():
                print("maintenance: 运行日志已轮转", flush=True)
        except Exception:  # noqa: BLE001
            pass


def config():
    try:
        with open(CONF, encoding="utf-8-sig") as f:
            return json.load(f)
    except Exception:  # noqa: BLE001
        return {}


def course_read_wait():
    """只读同一个节奏记录；控制台提早提示，引擎仍做最终检查。"""
    try:
        limit = round(float(config().get("scan_min_seconds") or 60))
        if not 0 < limit <= 2_147_483_647:
            limit = 60
    except (TypeError, ValueError, OverflowError, AttributeError):
        limit = 60
    try:
        with open(PACE_FILE, encoding="utf-8-sig") as f:
            stamp = json.load(f).get("lastScanAt")
        last = datetime.fromisoformat(stamp).timestamp()
    except (OSError, TypeError, ValueError, OverflowError, AttributeError):
        return 0
    return max(0, math.ceil(limit - (time.time() - last)))


def read_wait_message(seconds):
    return f"再次识别还需等 {seconds} 秒。"


def scan_page_key(page):
    if page.get("classroom_tabs") == 1 and page.get("target_id") and page.get("url"):
        return page["target_id"], urllib.parse.urldefrag(page["url"]).url
    return None


def start_course_issue(page):
    return webui_page.start_course_issue(page, course_snapshot())


def scan_handoff_for(page):
    """仅本控制台启动并成功保存的识别，可以直接交给下一次开始操作。"""
    key = scan_page_key(page)
    with _scan_lock:
        if key is None or key != _scan_handoff.get("page"):
            return ""
        token = _scan_handoff["token"]
    snapshot = course_snapshot()
    age = time.time() - snapshot.get("handoff_saved_at", 0)
    if snapshot.get("handoff_token") == token and 0 <= age < 120:
        return token
    return ""


def debug_port():
    try:
        return int(config().get("edge_attach_port") or DEFAULT_DEBUG_PORT)
    except Exception:  # noqa: BLE001
        return DEFAULT_DEBUG_PORT


_cdp = {"t": 0.0, "v": None}
_edge_connection = {"state": "disconnected", "connected": False,
                    "message": "先正常打开 Edge，再点「接管 Edge」；不会新建浏览器配置"}
# build_opener 实测约 27ms/次；状态轮询每 3 秒要问 2~3 次 CDP，复用同一个 opener。
_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def cdp_up(max_age=2.0, timeout=0.25):
    """调试 Edge 是否就绪(端口能访问).

    端口没在监听时连接可能被丢弃而不是拒绝，会等满 timeout；用 0.25s，
    失败结果缓存 5 秒，避免 /api/status 每 3 秒都阻塞 0.6 秒。
    """
    ttl = max_age if _cdp["v"] is not False else 5.0
    if _edge_connection.get("state") == "connecting":
        ttl = min(ttl, 0.3)
    force = max_age <= 0
    if not force and time.time() - _cdp["t"] < ttl and _cdp["v"] is not None:
        return _cdp["v"]
    try:
        connection = edge_attach.local_request(debug_port(), timeout=timeout)
        _edge_connection.clear()
        _edge_connection.update(connection)
        _cdp["v"] = bool(connection.get("connected"))
    except Exception:  # noqa: BLE001
        _cdp["v"] = False
        _edge_connection.update(state="disconnected", connected=False,
                                message="先打开日常 Edge 并允许调试连接，再点「接管 Edge」")
    _cdp["t"] = time.time()
    return _cdp["v"]


def drop_stop_flag():
    try:
        os.remove(STOPFLAG)
    except FileNotFoundError:
        pass
    except OSError:
        return False
    return True


_pages = {"t": 0.0, "v": None, "detail": None}

# 与 识别规则.ps1 的 $VideoTypes 保持同一套兜底白名单（图标判据仍然优先）。
VIDEO_PLUGINS = {
    "fsresource", "video", "vod", "videofile", "local_video",
    "hvp", "h5pactivity", "mediasite", "kaltura", "vimeo",
    "youtube", "panopto", "echo360", "mediacore", "ivideo",
}
STRONG_VIDEO_PLUGINS = VIDEO_PLUGINS - {"fsresource"}


def _activity_item(aid):
    """在引擎写下的课程结构里查这个活动，返回带 video 结论的条目。"""
    if not aid:
        return None
    try:
        for sec in course_sections():
            for it in (sec.get("items") or []):
                if str(it.get("id") or "") == str(aid):
                    return it
    except Exception:  # noqa: BLE001
        return None
    return None


def cdp_page_info(max_age=0.5, timeout=0.6, *, sections=None, connected=None):
    """只读枚举已接管 Edge 的课堂标签，返回 {state, title, url, activity, known}。

    state:
      login     还在 Moodle 登录页
      course    已登录，停在课程页（/course/view.php 或 section）
      moodle    已登录，但在首页/个人页等非课程页
      activity  打开了活动页，但**不是视频**（资料/讨论/作业等）
      unverified 活动页可能是视频，但课程结构里没有它的结论（需要重新识别）
      video     已确认打开视频活动（课程结构里的 video=true）
      other     Edge 有页面，但不是砺儒云课堂
      none      没开 Edge 或读不到
    """
    if time.time() - _pages["t"] < max_age and _pages["detail"] is not None:
        return _pages["detail"]
    detail = {"state": "none", "title": "", "url": "", "activity": None, "known": False}
    if connected is None:
        connected = cdp_up(max_age=0 if max_age <= 0 else 2.0, timeout=min(timeout, 0.25))
    if connected:
        try:
            raw = _OPENER.open("http://127.0.0.1:%d/json/list" % debug_port(),
                               timeout=timeout).read()
            pages = [p for p in json.loads(raw.decode("utf-8", "replace"))
                     if p.get("type") == "page"]
            # 只有砺儒云课堂的页面参与判断；用户自己的其它标签页不背锅。
            moodle = [p for p in pages if _moodle_url(p.get("url") or "")]
            if len(moodle) > 1:
                _edge_connection['message'] = '检测到多个课堂标签，请只保留一个课堂标签；引擎连接时才会绑定'
            video_hit = activity_hit = unverified_hit = None
            login_hit = course_hit = moodle_hit = None
            # 一次建索引，避免标签数 × 课程活动数的重复遍历/读取。
            activity_index = {str(it.get('id') or ''): it
                              for sec in (course_sections() if sections is None else sections)
                              for it in sec.get('items', [])}
            for p in moodle:
                url = p.get("url") or ""
                if "/login/" in url:
                    login_hit = login_hit or p
                    continue
                act = _activity_ref(url)
                if act:
                    known = activity_index.get(act["id"])
                    if known and known.get('type') and known['type'] != act['mod']:
                        known = None
                    is_video = None
                    if known is not None:
                        is_video = known.get("video")
                    if known and known.get("kind") == "unknown":
                        unverified_hit = unverified_hit or {"page": p, "act": act, "known": known}
                    elif is_video is True or (is_video is None and act["mod"] in STRONG_VIDEO_PLUGINS):
                        video_hit = video_hit or {"page": p, "act": act, "known": known}
                    elif is_video is None and act["mod"] in VIDEO_PLUGINS:
                        # fsresource 这类容器插件：结构里没结论时不能直接当视频，
                        # 也不当资料；提示用户先「重新识别」生成结构。
                        unverified_hit = unverified_hit or {"page": p, "act": act, "known": known}
                    else:
                        # 结构里明确是资料，或明确不在视频插件白名单：不能当视频页。
                        activity_hit = activity_hit or {"page": p, "act": act, "known": known}
                    continue
                if re.search(r"/course/(view|section)\.php(?:[?#]|$)", url):
                    course_hit = course_hit or p
                else:
                    moodle_hit = moodle_hit or p
            pick = None
            state = "none"
            if video_hit:
                pick, state = video_hit, "video"
            elif course_hit:
                pick, state = course_hit, "course"
            elif login_hit:
                pick, state = login_hit, "login"
            elif unverified_hit:
                pick, state = unverified_hit, "unverified"
            elif activity_hit:
                pick, state = activity_hit, "activity"
            elif moodle_hit:
                pick, state = moodle_hit, "moodle"
            elif pages:
                pick, state = pages[0], "other"
            if pick:
                page = pick.get("page") if isinstance(pick, dict) and "page" in pick else pick
                act = pick.get("act") if isinstance(pick, dict) else None
                known = pick.get("known") if isinstance(pick, dict) else None
                detail = {"state": state,
                          "title": (page.get("title") or "").strip(),
                          "url": page.get("url") or "",
                          "target_id": page.get("id") or "",
                          "activity": act,
                          "known": known if isinstance(known, dict) else None,
                          "classroom_tabs": len(moodle)}
        except Exception:  # noqa: BLE001
            detail = {"state": "none", "title": "", "url": "", "activity": None, "known": False}
    _pages["detail"] = detail
    _pages["v"] = detail["state"]
    _pages["t"] = time.time()
    return detail


def cdp_page_state(max_age=2.0, timeout=0.6):
    """兼容旧调用：只返回页面状态字符串。"""
    return cdp_page_info(max_age, timeout)["state"]


_pagetitle = {"t": 0.0, "v": ""}


def cdp_page_title(max_age=2.0, timeout=0.6):
    """已接管 Edge 当前视频页的标题，如 "第11讲-表单元素 | 砺儒云课堂"。

    用途：引擎有一类路径不写 `--- 第 N/M 讲 ---` 表头，此时"正在刷哪一讲"只能
    从页面标题反推。取不到就返回空串，调用方自行兜底。
    """
    if time.time() - _pagetitle["t"] < max_age:
        return _pagetitle["v"]
    title = ""
    try:
        d = cdp_page_info(max_age, timeout)
        if d.get("state") in ("video", "activity"):
            title = (d.get("title") or "").strip()
    except Exception:  # noqa: BLE001
        title = ""
    _pagetitle["v"], _pagetitle["t"] = title, time.time()
    return title


def course_lookup():
    snapshot = course_snapshot()
    return core.map_course(snapshot["val"], snapshot.get("current") or "")


def spawn_ps(switches=(), limit=0, scope='current', chapter=''):
    """后台起 PowerShell 跑引擎。

    注意: **不能用 DETACHED_PROCESS** —— PowerShell 5.1 没有控制台时不会执行
    （实测: DETACHED 组合都失败, 只用 CREATE_NO_WINDOW 才正常）。这里用
    CREATE_NO_WINDOW + CREATE_NEW_PROCESS_GROUP: 不弹黑框, 且能脱离父进程存活。
    """
    args = [ps_exe(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", PS1]
    args.extend(switches)
    if limit and int(limit) > 0:
        args.extend(["-Limit", str(int(limit))])
    # engine 的 param 默认是 forward；current/chapter/all 都必须显式传，
    # 否则前端选“只刷当前章”会被静默当成 forward。
    if scope in ("current", "chapter", "all"):
        args.extend(["-Scope", scope])
        if chapter:
            args.extend(["-Chapter", chapter])
    with _scan_lock:
        proc = subprocess.Popen(args, cwd=HERE, close_fds=True,
                                creationflags=CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        _owned_engines[int(proc.pid)] = {'proc': proc, 'launcher': '-AttachEdge' in switches}
    _engine_index.invalidate()
    _awake_refresh.set()
    # 只约束本项目引擎；接管服务和用户 Edge 独立于引擎生命周期。
    if "-AttachEdge" not in [str(x) for x in switches]:
        _bind_job(proc)
    return proc


def start_run(limit=0, mode='forward', chapter=''):
    if engine_alive():
        return False, "已经在运行中"
    if scan_alive():
        return False, "正在重新识别，等它结束再开始"
    if _owned_engine_pids(include_launchers=False):
        return False, "脚本正在启动，请稍等"
    strays = stray_engines()
    if strays:
        return False, "正在确认并自动清理残留脚本，请稍等；也可手动点「停止」"
    issue = _record_issue(run_pid())
    if issue:
        return False, issue
    if not os.path.exists(PS1):
        return False, "找不到 auto_course.ps1"
    if not cdp_up():
        return False, "尚未接管 Edge，请先点「接管 Edge」并在浏览器中确认授权"
    if mode == 'chapter' and not chapter:
        return False, "请先在「刷课范围」里选一个章节"
    # 页面在两次轮询之间可能被切走：开刷前强制重读一次，别让引擎附着到登录页/资料页。
    pinfo = cdp_page_info(max_age=0)
    pstate = pinfo.get("state")
    if mode in ("forward", "current") and pstate != "video":
        return False, "当前浏览器标签页不是视频页，请先在课堂标签中点开一讲视频，再开始"
    if mode in ("all", "chapter") and pstate not in ("video", "course"):
        return False, "先打开课程页或一讲视频，再开始"
    issue = start_course_issue(pinfo)
    if issue:
        return False, issue
    handoff = scan_handoff_for(pinfo)
    if not drop_stop_flag():
        return False, "无法清除上次的停止标记，请检查 stop.flag 后重试"
    housekeeping_async()          # 后台做日志轮转
    cancel_bye()
    if handoff:
        proc = spawn_ps(["-ScanHandoff", handoff], limit=limit, scope=mode, chapter=chapter)
        with _scan_lock:
            _scan_handoff.clear()
    else:
        proc = spawn_ps(limit=limit, scope=mode, chapter=chapter)
    # 与识别一样，返回已受理。句柄已在锁内登记，状态轮询确认是否真正开始。
    # 不再占住动作锁等待 run.pid，否则这段时间停止和关闭请求都无法进入。
    if proc is None or proc.poll() is not None:
        return False, "引擎启动后已退出，请查看最近动态"
    return True, "已提交启动，正在核对任务"


# ---------------- 关标签页 = 停脚本（信标 + 宽限取消） ----------------
# 最后一个页面离开才开始计时，刷新或重开会取消，配置可关闭。
BYE_GRACE = 10.0                     # 默认宽限秒数（可被 配置.json 的 close_tab_grace_seconds 覆盖）
_bye = TabGrace(_run_lock, lambda: stop_run(source="tab"))


def start_scan():
    """起一次"只识别不播放"的引擎：重读课程结构 + 实时核对每一讲的完成情况。"""
    if engine_alive():
        return False, "已经有一个脚本在跑，等它结束再点「重新识别」"
    if scan_alive():
        return False, "正在重新识别，等它结束再点"
    if _owned_engine_pids(include_launchers=False):
        return False, "脚本正在启动，请稍等"
    if stray_engines():
        return False, "正在确认并自动清理残留脚本，请稍等；也可手动点「停止」"
    issue = _record_issue(run_pid())
    if issue:
        return False, issue
    if not os.path.exists(PS1):
        return False, "找不到 auto_course.ps1"
    wait = course_read_wait()
    if wait:
        return False, read_wait_message(wait)
    if not cdp_up():
        return False, "尚未接管 Edge，请先点「接管 Edge」并在浏览器标签页中打开课程"
    pinfo = cdp_page_info(max_age=0)
    if pinfo.get("classroom_tabs", 0) > 1:
        return False, "检测到多个课堂标签，请只保留要识别的课堂标签。"
    if pinfo.get("state") not in ("video", "course", "activity", "unverified"):
        return False, "请先在课堂标签中打开课程页或一讲视频，再点「重新识别」"
    if not drop_stop_flag():
        return False, "无法清除上次的停止标记，请检查 stop.flag 后重试"
    cancel_bye()
    # 识别必须覆盖整门课：-ScanOnly 默认 scope=current，会把“待刷”限制在当前章，
    # 课程页甚至没有当前讲可用。这里显式 all，课程页/其它章也能正确核对。
    with _scan_lock:
        page_key = scan_page_key(pinfo)
        token = uuid.uuid4().hex if page_key else ""
        switches = ["-ScanOnly"]
        if token:
            switches.extend(["-ScanHandoff", token])
        proc = spawn_ps(switches, scope="all")
        _scan_handoff.update(token=token, page=page_key)
        _active_scan.update(pid=int(proc.pid), proc=proc)
    # 不在 HTTP 请求里等引擎写完 run.pid：那会把前端 busy 锁住 8 秒，
    # 用户刚点完识别就改不了范围。启动确认交给 /api/status 的 scan_proc。
    return True, "正在重新核对每一讲的完成情况…"


def bye_grace():
    try:
        v = float(config().get("close_tab_grace_seconds") or BYE_GRACE)
        return max(3.0, v)           # 下限 3 秒：刷新后的首轮轮询要来得及取消
    except Exception:  # noqa: BLE001
        return BYE_GRACE


def arm_bye():
    if not config().get("close_tab_stops_script", True):
        return
    _bye.arm(bye_grace())


def cancel_bye():
    _bye.cancel()


_adapter_port = None


def attach_edge():
    global _adapter_port
    with _run_lock:
        if engine_alive() or scan_alive() or _owned_engine_pids(include_launchers=False) or stray_engines():
            return False, "请先停止任务，再接管或切换课堂标签"
        issue = _record_issue(run_pid())
        if issue:
            return False, issue
        try:
            data_dir = None
            if '--edge-data-dir' in sys.argv:
                pos = sys.argv.index('--edge-data-dir')
                if pos + 1 >= len(sys.argv) or sys.argv[pos + 1].startswith('--'):
                    raise edge_attach.AttachError('--edge-data-dir 缺少已有 Edge 资料目录，请补全参数后重启控制台')
                data_dir = sys.argv[pos + 1]
            port = debug_port()
            edge_attach.ensure_service(port, data_dir, parent_pid=os.getpid())
            _adapter_port = port
            state = edge_attach.local_request(port, 'connect', timeout=2)
            _edge_connection.clear()
            _edge_connection.update(state)
            _cdp.update(t=0.0, v=None)
            _pages.update(t=0.0, v=None, detail=None)
            return state['state'] != 'error', state['message']
        except Exception as exc:
            message = str(exc) if isinstance(exc, edge_attach.AttachError) else '接管未完成，请检查 Edge 的调试授权后重试'
            _edge_connection.update(state='error', connected=False, message=message)
            return False, message


def stop_run(source='stop', expected=None):
    """先发停止信号，15 秒后仅通过已核验并持有的进程句柄强制结束。"""
    with _stop_lock:
        pid = run_pid()
        try:
            procs = engine_processes(max_age=0, force=True)
        except OSError:
            return False, '无法枚举引擎进程，已保留运行记录，请稍后重试'
        owned = _owned_engine_pids(include_launchers=False)
        candidates = {e['pid'] for e in procs} | owned
        if pid and engine_alive():
            candidates.add(pid)
        pinned, unresolved = [], []
        try:
            for target in sorted(candidates):
                proc = _pin_engine(target)
                if proc:
                    pinned.append(proc)
                elif target in owned or (alive(target) and is_engine_cmd(_process_cmdline(target))):
                    unresolved.append(target)
            launchers = [p for p in pinned if p['launcher']]
            targets = [p for p in pinned if not p['launcher']]
            # 确认后到请求到达前，其他控制台可能已换了一轮。核对目标后仍须逐个持有句柄。
            if expected is not None:
                current = {p['pid'] for p in targets} | set(unresolved)
                if (not isinstance(expected, list) or (not expected and source != "close") or
                        any(type(p) is not int or p <= 0 for p in expected) or set(expected) != current):
                    return False, '任务已变化，请核对当前状态后再停止'
            # -AttachEdge is an authorization helper, not a playback task.
            # A stop request must not kill it while Edge is asking for consent.
            _engine_index.invalidate()
            if targets or unresolved:
                try:
                    with open(STOPFLAG, 'w', encoding='ascii') as f:
                        f.write(source if source in ('tab', 'close', 'button') else 'stop')
                except OSError as e:
                    return False, '无法写入停止标记: %s' % e
                for _ in range(30):
                    if not any(_pinned_running(p) for p in targets) and not unresolved:
                        break
                    time.sleep(0.5)
                    if unresolved:
                        pending = _owned_engine_pids(include_launchers=False)
                        unresolved = [p for p in unresolved if p in pending or (alive(p) and is_engine_cmd(_process_cmdline(p)))]
            forced = []
            for proc in targets:
                if _pinned_running(proc) and _terminate_pinned(proc):
                    forced.append(proc['pid'])
            if forced:
                time.sleep(0.5)
            survivors = [p['pid'] for p in targets if _pinned_running(p)] + unresolved
            if survivors:
                return False, ('还有 %d 个进程未结束或身份无法核验（PID %s），已保留运行记录，请用 停止刷课.bat 再试'
                               % (len(survivors), ', '.join(map(str, survivors))))
            # 独立 bat 可能在等待期间启动新实例；不要删除它刚写的 PID/停止信号。
            current_pid = run_pid()
            if os.path.exists(PIDFILE) and (not current_pid or current_pid < 0):
                return False, '身份无法核验，已保留运行记录，请检查 run.pid'
            if current_pid is not None and current_pid != pid:
                return False, '原进程已结束，但运行记录已变化；请重新检查当前状态'
            if launchers and pid in {p['pid'] for p in launchers}:
                return False, '接管进程仍在等待授权，请在 Edge 中确认；已保留接管记录'
            if current_pid and alive(current_pid):
                return False, '无法确认 PID 已退出，已保留运行记录，请检查 run.pid'
            if not retire_record(PIDFILE, pid):
                return False, '运行记录已变化或无法清理，请检查 run.pid'
            drop_stop_flag()
            if os.path.exists(STOPFLAG):
                return False, '停止标记未清理，请检查 stop.flag'
            _awake_refresh.set()
            if forced:
                return True, '已强制结束任务，请检查 Edge 视频是否暂停及课堂进度'
            if targets or candidates - {p['pid'] for p in launchers}:
                return True, '已停止'
            return False, '当前没有在运行'
        finally:
            for proc in pinned:
                k32.CloseHandle(proc['handle'])
            _engine_index.invalidate()


# 对外动作统一串行化。放在函数定义之后绑定，do_POST / 看门狗拿到的都是包装版。
start_run = _serialized(start_run)
start_scan = _serialized(start_scan)
attach_edge = _serialized(attach_edge)
stop_run = _serialized(stop_run)


# ---------------- 日志解析 ----------------
# ---------------- 存储控制：日志轮转 / 缓存清理 ----------------
LOG_MAX_BYTES = 1024 * 1024          # 运行日志超过 1MB 就轮转, 只保留一份归档
LOG_ARCHIVE = os.path.join(HERE, "运行日志_归档.txt")
_trim_lock = threading.RLock()      # rotate_log 可能从已持锁的 housekeeping 里再进来


def rotate_log():
    """日志只保留最近一段, 避免无限膨胀。

    引擎正在写日志时绝不轮转：否则这一轮的清单/进度会被清空，历史也被挪进归档。
    """
    if engine_alive() or scan_alive() or _owned_engine_pids(include_launchers=False):
        return False
    with _trim_lock:
        try:
            if os.path.getsize(LOGFILE) <= LOG_MAX_BYTES:
                return False
            backup = LOG_ARCHIVE + ".old"
            if os.path.exists(LOG_ARCHIVE):
                os.replace(LOG_ARCHIVE, backup)
            try:
                os.replace(LOGFILE, LOG_ARCHIVE)
            except OSError:
                if os.path.exists(backup):
                    os.replace(backup, LOG_ARCHIVE)
                return False
            try:
                if os.path.exists(backup):
                    os.remove(backup)
            except OSError:
                pass
            return True
        except OSError:
            return False


def housekeeping_async():
    """只轮转本工具日志，不碰任何浏览器资料。"""
    def job():
        if rotate_log():
            print('运行日志已轮转（旧的存为运行日志_归档.txt）', flush=True)
    threading.Thread(target=job, daemon=True).start()


# ---------------- 日志 -> 人话 ----------------
_parse_lock = threading.Lock()
_log_reader = IncrementalLogReader()


def parse_log():
    # Read and reduce under one lock: concurrent HTTP polls cannot commit an old
    # file revision after a new one. Returned objects never alias the cache.
    with _parse_lock:
        return _log_reader.read(LOGFILE)


def _parse_log_impl():
    """Compatibility/reference path for offline tests; production is incremental."""
    return core.parse_lines(read_text(LOGFILE, limit=5000))


# ---------------- 课程结构（引擎实时识别结果的读取缓存） ----------------
_course = {"key": None, "val": [], "t": "", "current": ""}
_course_lock = threading.Lock()


def course_snapshot():
    return webui_course.read_snapshot(COURSE_FILE, _course, _course_lock)


def course_sections():
    return course_snapshot()["val"]


# 分类只在引擎里做（识别规则.ps1 的图标→文件→插件三级判据），控制台**不再自己判**。
# 旧版这里有一份 VIDEO_TYPES / NON_VIDEO_TYPES，和引擎那份各判一次、还互相不一致：
# 引擎把 tracked 的 resource 判成视频，控制台把 resource 判成非视频 —— 用户看到的
# "课件与参考资料 还剩 1 讲"就是两套表打架的结果。现在只有一个来源：引擎写进
# 课程结构.json 的 video 字段。
#
# 兼容老快照（没有 video 字段）：按"未知"处理 —— 保留、按可能是视频统计，绝不再猜类型。
_looks_video = core._looks_video
_video_sections = core._video_sections
_is_counted = core._is_counted


def build_chapters(cur_name="", cur_id=""):
    return core.map_chapters(course_sections(), cur_name, cur_id)


def _different_course(page_info, by_id):
    return webui_page.different_course(page_info, by_id, _course)


def collect_status():
    """一次请求只加载一份清单，页面归属、章节、待确认与启动条件都使用该快照。"""
    task = process_status()
    pid, running, scanning, strays = task[:4]
    # 登记前没有本轮日志，不能沿用上一轮的播放、识别或报错。
    log = core.parse_lines([]) if task.starting else parse_log()
    course = course_snapshot()
    cdp = cdp_up()
    page = cdp_page_info(sections=course["val"], connected=True) if cdp else {"state": "none"}
    edge = dict(_edge_connection)
    cleanup = _auto_cleanup_state([e['pid'] for e in strays]) if strays and not running and not scanning else {}
    now = time.time()
    return dict(log=log, course=course, running=running, scanning=scanning, pid=pid,
                strays=strays, cleanup_states=cleanup, cdp=cdp, page_info=page, edge=edge,
                read_wait=course_read_wait(), now=now, clock=time.strftime("%H:%M:%S", time.localtime(now)),
                version=BUILD_TAG, caps=CAPS, starting=task.starting, task_issue=task.issue)


def build_status():
    return webui_status.compute_status(**collect_status())


def detach_edge():
    # 退出时只收回本进程认领的适配器。明确点断开时保留适配器。
    try:
        if _console_closing:
            if _adapter_port is None:
                return True
            state = edge_attach.local_request(_adapter_port, 'shutdown-owned', timeout=3,
                                              payload={'parent_pid': os.getpid()})
        else:
            state = edge_attach.local_request(debug_port(), 'disconnect', timeout=2)
        if state.get('connected') or state.get('state') != 'disconnected':
            return False
    except Exception:
        return False
    _cdp.update(t=0.0, v=False)
    _edge_connection.update(state='disconnected', connected=False, message='已断开接管，Edge 保持打开')
    return True


@_serialized
def disconnect_idle():
    if engine_alive() or scan_alive() or _owned_engine_pids(include_launchers=False):
        return False, "请先停止任务，再断开 Edge"
    ok = detach_edge()
    return ok, '已断开接管，Edge 保持打开' if ok else '断开未确认，请检查 Edge 连接'


def prepare_console_close(expected=None):
    global _console_closing
    with _run_lock:
        if _console_closing:
            return True, '控制台正在关闭'
        try:
            ok, msg = stop_run(source="close", expected=expected)
        except Exception as exc:
            return False, '停止未完成，已保留控制台和运行记录：%s' % exc
        if not ok and msg != '当前没有在运行':
            return False, msg
        cancel_bye()
        _console_closing = True
        return True, msg if '强制' in msg else '引擎已停止，正在关闭控制台'


def confirm_console_close(prepared=False, expected=None):
    """停止与归属断开串行完成。断开失败时不退出本机服务，允许重试。"""
    global _console_closing
    with _run_lock:
        if not prepared:
            if _console_closing:
                return True, '控制台正在关闭'
            ok, msg = prepare_console_close(expected)
            if not ok:
                return False, msg
        else:
            msg = '正在关闭控制台'
        if not detach_edge():
            _console_closing = False
            return False, '断开未确认，已保留控制台，请检查 Edge 连接后重试'
        return True, msg


def shutdown_console(server, prepared=False, detached=False):
    if not detached:
        ok, msg = confirm_console_close(prepared)
        if not ok:
            print('close: ' + msg, flush=True)
            return False
    try:
        server.shutdown()
        server.server_close()
        return True
    except OSError:
        return False


class Server(ThreadingHTTPServer):
    """Windows 下必须关掉 SO_REUSEADDR, 否则第二个实例能"抢"同一个端口,
    会出现两个进程都在 LISTENING、请求被旧代码那份接走的灵异现象。"""
    allow_reuse_address = False
    request_queue_size = 64  # 多页一起打开时，每页会并发请求脚本与样式。

    def __init__(self, *args, **kwargs):
        self.console_id = uuid.uuid4().hex
        self.tabs = ConsoleTabs()
        self.open_after = 0
        self.shutdown_started = False
        super().__init__(*args, **kwargs)

    def status(self, data):
        return dict(data, console_id=self.console_id, console_tabs=self.tabs.count())


class Handler(BaseHTTPRequestHandler):
    server_version = "LiruCourseConsole"
    timeout = 15                         # 慢连接不许无限占线程

    def log_message(self, *a):
        pass

    # ---- 本机接口的最小防线 ----
    # 只监听 127.0.0.1 并不能挡住恶意网页用简单请求打过来，也挡不住 DNS rebinding。
    # Host 只认本机；Origin 只认同源；POST body 另外限长。curl / bat 没有 Origin，放行。
    def _port(self):
        # 用实际监听端口（测试可能起在 8766），不要写死全局 PORT。
        try:
            return int(self.server.server_address[1])
        except Exception:  # noqa: BLE001
            return PORT

    def _host_ok(self):
        host = (self.headers.get("Host") or "").strip().lower()
        port = self._port()
        allowed = {"127.0.0.1:%d" % port, "localhost:%d" % port,
                   "127.0.0.1", "localhost"}
        return host in allowed

    def _origin_ok(self):
        origin = (self.headers.get("Origin") or "").strip().lower().rstrip("/")
        if not origin:
            return True
        port = self._port()
        return origin in ("http://127.0.0.1:%d" % port, "http://localhost:%d" % port)

    def _deny(self):
        return self._send(403, json.dumps({"ok": False, "msg": "forbidden"}, ensure_ascii=False))

    def _page(self, query):
        """页面绑定到发出 HTML 的服务。旧页不能停止刚在相同端口启动的新任务。"""
        if ("console" not in query and "tab" not in query and not self.headers.get("Origin")
                and self.headers.get("Sec-Fetch-Mode") != "cors"):
            return ""  # 保留本机无 Origin 的管理和诊断接口
        tabs = query.get("tab", [])
        if (query.get("console") == [self.server.console_id] and len(tabs) == 1
                and re.fullmatch(r"[0-9a-f]{32}", tabs[0])):
            return tabs[0]
        self._send(409, json.dumps({"ok": False, "changed": True,
                                    "msg": "控制台已重新启动，请关闭旧页面"}, ensure_ascii=False))
        return None

    def _send(self, code, body, ctype="application/json; charset=utf-8", cache="no-store"):
        if getattr(self, "_responded", False):
            return
        self._responded = True
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

    def do_GET(self):
        try:
            split = urllib.parse.urlsplit(self.path)
            path = split.path
            if not self._host_ok():
                return self._deny()
            if path == "/api/console":
                # 重复启动只核对服务身份，不枚举进程、不读课堂、不取消关页计时。
                with self.server.tabs.lock:
                    recent = time.monotonic() < self.server.open_after
                    if self.headers.get("X-Console-Launcher") == str(os.getpid()) and not recent:
                        self.server.open_after = time.monotonic() + 1.5
                return self._send(200, json.dumps(dict(service=self.server_version, ver=BUILD_TAG,
                    console_id=self.server.console_id, pid=os.getpid(), closing=_console_closing, recent=recent)))
            if path in ("/", "/index.html"):
                if not os.path.exists(PAGE_HTML):
                    return self._send(500, "缺少 ui/index.html", "text/plain; charset=utf-8")
                with open(PAGE_HTML, encoding="utf-8") as f:
                    html = f.read().replace('data-console=""', 'data-console="' + self.server.console_id + '"', 1)
                    return self._send(200, html, "text/html; charset=utf-8")
            if path.startswith("/") and path[1:] in UI_FILES:
                fp = os.path.join(HERE, "ui", *path[1:].split("/"))
                if not os.path.exists(fp):
                    return self._send(404, "缺少控制台资源", "text/plain; charset=utf-8")
                with open(fp, "rb") as f:
                    return self._send(200, f.read(), "text/css; charset=utf-8" if path.endswith('.css') else "application/javascript; charset=utf-8")
            if path == "/api/status":
                query = urllib.parse.parse_qs(split.query, keep_blank_values=True)
                tab = self._page(query)
                if tab is None:
                    return
                if query.get("no_cancel") != ["1"]:
                    with self.server.tabs.lock:
                        active = self.server.tabs.touch(tab)
                        if active:
                            cancel_bye()
                    if not active:
                        return self._send(409, json.dumps({"ok": False, "changed": True, "msg": "页面已关闭"}))
                return self._send(200, json.dumps(self.server.status(build_status()), ensure_ascii=False))
            return self._send(404, json.dumps({"ok": False, "msg": "not found"}))
        except Exception as e:  # noqa: BLE001
            return self._send(500, json.dumps({"ok": False, "msg": repr(e)}))

    @staticmethod
    def _action(path, body):
        if path == "/api/start":
            mode = str(body.get("mode") or "")
            if mode not in ("forward", "current", "chapter", "all"):
                return 400, False, "刷课范围无效"
            try:
                limit = int(body.get("limit") or 0)
            except (TypeError, ValueError):
                limit = 0
            ok, msg = start_run(limit=limit, mode=mode, chapter=str(body.get("chapter") or ""))
        elif path == "/api/stop":
            ok, msg = stop_run(source="button", expected=body.get("targets"))
        elif path == "/api/scan":
            ok, msg = start_scan()
        elif path == "/api/attach-edge":
            ok, msg = attach_edge()
        elif path == "/api/detach-edge":
            ok, msg = disconnect_idle()
        elif path == "/api/close-console":
            ok, msg = confirm_console_close(expected=body.get("targets"))
            return (200 if ok else 409), ok, msg
        else:
            return 200, False, "当前控制台版本 %s 不支持该操作，请核对版本并重新打开控制台。" % BUILD_TAG
        return 200, ok, msg

    def do_POST(self):
        try:
            split = urllib.parse.urlsplit(self.path)
            path = split.path
            if not self._host_ok() or not self._origin_ok():
                return self._deny()
            tab = self._page(urllib.parse.parse_qs(split.query, keep_blank_values=True))
            if tab is None:
                return
            try:
                n = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                n = -1
            if n < 0 or n > 65536:
                return self._send(400, json.dumps({"ok": False, "msg": "请求体过大或长度无效"},
                                                  ensure_ascii=False))
            raw = self.rfile.read(n) if n else b""
            body = {}
            if raw:
                try:
                    body = json.loads(raw.decode("utf-8"))
                except (UnicodeDecodeError, ValueError):
                    return self._send(400, json.dumps({"ok": False, "msg": "请求体不是合法 JSON"},
                                                      ensure_ascii=False))
            if not isinstance(body, dict):
                return self._send(400, json.dumps({"ok": False, "msg": "请求体必须是对象"},
                                                  ensure_ascii=False))
            if path == "/api/bye":
                with self.server.tabs.lock:
                    if self.server.tabs.leave(tab) and not _console_closing:
                        arm_bye()
                return self._send(200, json.dumps({"ok": True, "msg": "已收到关页通知"}, ensure_ascii=False))

            # 排队期间可能已关页、刷新或多开。等到能执行时再核对，不持锁等待网络写入。
            with _run_lock:
                single = path == "/api/close-console" and body.get("all") is not True
                issue = self.server.tabs.action_issue(tab, single) if tab else ""
                if issue:
                    code, ok, msg = 409, False, issue
                elif tab and path in ("/api/stop", "/api/close-console") and not isinstance(body.get("targets"), list):
                    code, ok, msg = 409, False, "未读到待停止的任务，请核对状态后重试"
                else:
                    code, ok, msg = self._action(path, body)
            if ok and path == "/api/close-console":
                try:
                    warning = msg if '强制' in msg else ''
                    self._send(200, json.dumps({"ok": True, "msg": msg, "warning": warning}, ensure_ascii=False))
                finally:
                    with self.server.tabs.lock:
                        if not self.server.shutdown_started:
                            self.server.shutdown_started = True
                            threading.Thread(target=shutdown_console, args=(self.server, True, True),
                                             daemon=True).start()
                return
            return self._send(code, json.dumps({"ok": ok, "msg": msg}, ensure_ascii=False))
        except Exception as e:  # noqa: BLE001
            return self._send(500, json.dumps({"ok": False, "msg": repr(e)}))


def startup_notice(message):
    if sys.stderr is not None or "--no-open" in sys.argv:
        print(message, flush=True)
    else:
        import ctypes
        ctypes.windll.user32.MessageBoxW(None, message, "砺儒云课堂助手", 0x30)


def open_browser():
    if "--no-open" in sys.argv:
        return
    try:
        os.startfile("http://%s:%d/" % (HOST, PORT))
    except OSError:
        startup_notice("未能打开默认浏览器。请在浏览器访问 http://%s:%d/" % (HOST, PORT))


def reopen_console():
    """另一次双击可能紧跟首次绑定，短暂等候 PID 登记和 HTTP 服务就绪。"""
    for attempt in range(3):
        try:
            with open(WEB_PID_FILE, encoding="ascii") as f:
                pid = int(f.read(20))
            req = urllib.request.Request("http://%s:%d/api/console" % (HOST, PORT))
            if "--no-open" not in sys.argv:
                req.add_header("X-Console-Launcher", str(pid))
            with _OPENER.open(req, timeout=.8) as r:
                data = json.loads(r.read(2048))
            if (data.get("service") != Handler.server_version or data.get("pid") != pid
                    or data.get("ver") != BUILD_TAG or data.get("closing")):
                break
            if not data.get("recent"):
                open_browser()
            return
        except (OSError, ValueError, AttributeError):
            if attempt < 2:
                time.sleep(.2)
    startup_notice("无法复用本目录的控制台。请检查旧版或其他目录的控制台是否仍在运行，"
                   "或本机端口 %d 是否被占用。" % PORT)


def main():
    # 先取得端口，再写本目录的 PID，重复启动不得覆盖在用的记录。
    try:
        srv = Server((HOST, PORT), Handler)
    except OSError:
        reopen_console()
        return
    try:
        with open(WEB_PID_FILE, "w", encoding="ascii") as f:
            f.write(str(os.getpid()))
    except OSError:
        srv.server_close()
        startup_notice("无法登记控制台进程，请将程序解压到有写入权限的新目录。")
        return
    _log_reader.begin_session(LOGFILE)
    print("刷课控制台已启动: http://%s:%d" % (HOST, PORT), flush=True)
    cleanup_stale_pid()                 # 清掉指向"已经死掉的脚本"的旧 run.pid
    try:
        strays = stray_engines()
    except OSError:
        strays = []
        print("暂时无法枚举进程，状态请求将重试核验", flush=True)
    if strays:
        print("注意：发现 %d 个不受本控制台管理的刷课脚本（进程 %s），"
              "后台将持续核验，确认后自动清理"
              % (len(strays), ",".join(str(e["pid"]) for e in strays)), flush=True)
    if "--no-open" not in sys.argv:
        srv.open_after = time.monotonic() + 1.5
        threading.Thread(target=open_browser, daemon=True).start()
    threading.Thread(target=keep_awake_loop, daemon=True).start()
    threading.Thread(target=maintenance_loop, daemon=True).start()
    cleanup_stop = threading.Event()
    cleanup_thread = threading.Thread(target=auto_cleanup_loop, args=(cleanup_stop,), daemon=True)
    cleanup_thread.start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        cleanup_stop.set()
        cleanup_thread.join(timeout=2.0)
        if not _console_closing and (_adapter_port is not None or _owned_engine_pids(False)):
            prepare_console_close()
            if _console_closing:
                detach_edge()
        retire_record(WEB_PID_FILE, os.getpid())


if __name__ == "__main__":
    main()
