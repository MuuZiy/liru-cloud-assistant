"""Windows 引擎进程、句柄和 PID 文件。导入时不枚举或创建进程。"""
import ctypes
from ctypes import wintypes
import os
from pathlib import Path
import threading
import time

k32 = ctypes.windll.kernel32
# 显式声明 HANDLE，避免 64 位 Python 默认 c_int 截断句柄。
k32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
k32.OpenProcess.restype = wintypes.HANDLE
k32.CloseHandle.argtypes = [wintypes.HANDLE]
k32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
k32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
k32.WaitForSingleObject.restype = wintypes.DWORD
k32.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
k32.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD,
                                         wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD)]
k32.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
k32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
k32.Process32FirstW.argtypes = [wintypes.HANDLE, ctypes.c_void_p]
k32.Process32NextW.argtypes = [wintypes.HANDLE, ctypes.c_void_p]
_shell32 = ctypes.windll.shell32
_shell32.CommandLineToArgvW.argtypes = [wintypes.LPCWSTR, ctypes.POINTER(ctypes.c_int)]
_shell32.CommandLineToArgvW.restype = ctypes.POINTER(wintypes.LPWSTR)
k32.LocalFree.argtypes = [ctypes.c_void_p]
k32.LocalFree.restype = ctypes.c_void_p
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
DETACHED_PROCESS = 0x00000008
CREATE_NEW_PROCESS_GROUP = 0x00000200
CREATE_NO_WINDOW = 0x08000000
STILL_ACTIVE = 259


# ---- Windows 作业对象：控制台进程无论怎么死（X/强杀/崩溃），引擎必被内核终止 ----
# 根治历史问题：强杀控制台后引擎变孤儿继续空转。
class _IO_COUNTERS(ctypes.Structure):
    _fields_ = [(f, ctypes.c_ulonglong) for f in
                ("ReadOperationCount", "WriteOperationCount", "OtherOperationCount",
                 "ReadTransferCount", "WriteTransferCount", "OtherTransferCount")]


class _BASIC_LIMIT_INFO(ctypes.Structure):
    _fields_ = [("PerProcessUserTimeLimit", ctypes.c_longlong),
                ("PerJobUserTimeLimit", ctypes.c_longlong),
                ("LimitFlags", ctypes.c_uint32),
                ("MinimumWorkingSetSize", ctypes.c_size_t),
                ("MaximumWorkingSetSize", ctypes.c_size_t),
                ("ActiveProcessLimit", ctypes.c_uint32),
                ("Affinity", ctypes.c_size_t),
                ("PriorityClass", ctypes.c_uint32),
                ("SchedulingClass", ctypes.c_uint32)]


class _EXT_LIMIT_INFO(ctypes.Structure):
    _fields_ = [("BasicLimitInformation", _BASIC_LIMIT_INFO),
                ("IoInfo", _IO_COUNTERS),
                ("ProcessMemoryLimit", ctypes.c_size_t),
                ("JobMemoryLimit", ctypes.c_size_t),
                ("PeakProcessMemoryUsed", ctypes.c_size_t),
                ("PeakJobMemoryUsed", ctypes.c_size_t)]


_JOB_LIMIT_KILL_ON_CLOSE = 0x00002000
_JOB_LIMIT_SILENT_BREAKAWAY = 0x00000800
_JOB_OBJECT_EXTENDED_LIMIT = 9
_engine_job = None                                  # 模块级持有：句柄活 = 约束活


def _job_for_engine():
    """懒创建引擎作业对象（整个控制台生命周期共用一个，引擎每次启动都挂进来）。

    SILENT_BREAKAWAY_OK 必须开：引擎的子进程要能静默脱离作业 —— 否则走 .bat
    直接刷课时引擎自己拉起的 Edge 也会进作业，控制台一死连用户的已接管 Edge
    都被连坐杀掉。开了它，只有引擎本身受约束。"""
    global _engine_job
    if _engine_job:
        return _engine_job
    job = None
    try:
        k32.CreateJobObjectW.restype = ctypes.c_void_p
        job = k32.CreateJobObjectW(None, None)
        if not job:
            return None
        ext = _EXT_LIMIT_INFO()
        ext.BasicLimitInformation.LimitFlags = (_JOB_LIMIT_KILL_ON_CLOSE |
                                                _JOB_LIMIT_SILENT_BREAKAWAY)
        if not k32.SetInformationJobObject(ctypes.c_void_p(job), _JOB_OBJECT_EXTENDED_LIMIT,
                                           ctypes.byref(ext), ctypes.sizeof(ext)):
            return None
        _engine_job = job
    except Exception:  # noqa: BLE001
        _engine_job = None
    finally:
        if job and not _engine_job:
            k32.CloseHandle(job)
    return _engine_job


def _bind_job(proc):
    """把已启动的引擎进程挂进作业。失败不致命（老系统可能禁嵌套），只放弃这层保险。"""
    job = _job_for_engine()
    if not job:
        return False
    try:
        return bool(k32.AssignProcessToJobObject(ctypes.c_void_p(job),
                                                 ctypes.c_void_p(int(proc._handle))))
    except Exception:  # noqa: BLE001
        return False


def alive(pid):
    if not pid:
        return False
    h = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, int(pid))
    if not h:
        # ERROR_INVALID_PARAMETER indicates that the PID no longer exists.
        # Access denied or an unknown result cannot certify process exit.
        return ctypes.GetLastError() != 87
    code = ctypes.c_ulong()
    ok = k32.GetExitCodeProcess(h, ctypes.byref(code))
    k32.CloseHandle(h)
    return not ok or code.value == STILL_ACTIVE


def read_pid(path):
    try:
        with open(path, encoding="ascii") as f:
            return int(f.read().strip())
    except Exception:  # noqa: BLE001
        return None


def engine_args(cmd, script):
    """只接受实际 -File 参数和本目录绝对路径；命令正文/同名副本均不算。"""
    if not isinstance(cmd, str) or not cmd.strip():
        return None
    argc = ctypes.c_int()
    ptr = _shell32.CommandLineToArgvW(cmd.strip(), ctypes.byref(argc))
    if not ptr:
        return None
    try:
        args = [ptr[i] for i in range(argc.value)]
    finally:
        k32.LocalFree(ptr)
    if not args or os.path.basename(args[0]).lower() not in ('powershell.exe', 'pwsh.exe', 'powershell', 'pwsh'):
        return None
    i = 1
    while i < len(args):
        flag = args[i].lower()
        if flag == '-file':
            if i + 1 >= len(args):
                return None
            path = args[i + 1]
            if os.path.isabs(path) and os.path.normcase(os.path.normpath(path)) == os.path.normcase(script):
                return args[i + 2:]
            return None
        if flag in ('-noprofile', '-nologo', '-noninteractive', '-noexit', '-sta', '-mta'):
            i += 1
        elif flag in ('-executionpolicy', '-windowstyle', '-inputformat', '-outputformat') and i + 1 < len(args):
            i += 2
        else:
            return None
    return None


def is_engine_cmd(cmd, script):
    return engine_args(cmd, script) is not None


def is_attach_process(cmd, script):
    args = engine_args(cmd, script) or []
    i = 0
    while i < len(args):
        flag = args[i].lower()
        if flag in ('-attachedge', '-attachedge:$true'):
            return True
        i += 2 if flag in ('-configpath', '-limit', '-scope', '-chapter', '-scanhandoff') else 1
    return False


# ---------------- 进程扫描：找出所有在跑的刷课脚本 ----------------
# run.pid 只能代表"控制台自己启动的那一个"。如果控制台被强制关闭过、或有人直接
# 双击了 2-开始刷课.bat，就会有一个"不受控"的脚本在跑：控制台既看不见也停不掉。
# 长期残留的旧进程可能持续写入日志。
# 所以这里直接扫进程——纯 ctypes，不依赖 wmic / PowerShell。
_ntdll = ctypes.windll.ntdll
_ntdll.NtQueryInformationProcess.argtypes = [wintypes.HANDLE, ctypes.c_int,
    ctypes.c_void_p, wintypes.ULONG, ctypes.POINTER(wintypes.ULONG)]
TH32CS_SNAPPROCESS = 0x00000002
PROCESS_CMD_LINE_INFORMATION = 60


class _UNICODE_STRING(ctypes.Structure):
    _fields_ = [("Length", ctypes.c_ushort),
                ("MaximumLength", ctypes.c_ushort),
                ("Buffer", ctypes.c_void_p)]


class _PROCESSENTRY32W(ctypes.Structure):
    _fields_ = [("dwSize", ctypes.c_ulong), ("cntUsage", ctypes.c_ulong),
                ("th32ProcessID", ctypes.c_ulong), ("th32DefaultHeapID", ctypes.c_void_p),
                ("th32ModuleID", ctypes.c_ulong), ("cntThreads", ctypes.c_ulong),
                ("th32ParentProcessID", ctypes.c_ulong), ("pcPriClassBase", ctypes.c_long),
                ("dwFlags", ctypes.c_ulong), ("szExeFile", ctypes.c_wchar * 260)]


def _cmdline_from_handle(h):
    try:
        need = ctypes.c_ulong(0)
        _ntdll.NtQueryInformationProcess(h, PROCESS_CMD_LINE_INFORMATION, None, 0,
                                         ctypes.byref(need))
        size = need.value or 8192
        buf = ctypes.create_string_buffer(size)
        if _ntdll.NtQueryInformationProcess(h, PROCESS_CMD_LINE_INFORMATION, buf, size,
                                            ctypes.byref(need)) != 0:
            return ""
        us = ctypes.cast(buf, ctypes.POINTER(_UNICODE_STRING)).contents
        if not us.Buffer or us.Length == 0:
            return ""
        return ctypes.wstring_at(us.Buffer, us.Length // 2)
    except Exception:  # noqa: BLE001
        return ""


def _process_cmdline(pid):
    h = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, int(pid))
    if not h:
        return ""
    try:
        return _cmdline_from_handle(h)
    finally:
        k32.CloseHandle(h)


def pin_engine(pid, script):
    """身份核验与后续停止共用一个句柄，PID 被复用也不会转向新进程。"""
    h = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | 0x100000 | 0x0001, False, int(pid))
    if not h:
        return None
    keep = False
    try:
        buf, size = ctypes.create_unicode_buffer(32768), wintypes.DWORD(32768)
        cmd = _cmdline_from_handle(h)
        if (k32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size))
                and os.path.basename(buf.value).lower() in ('powershell.exe', 'pwsh.exe')
                and is_engine_cmd(cmd, script) and k32.WaitForSingleObject(h, 0) == 258):
            keep = True
            return {'pid': pid, 'handle': h, 'launcher': is_attach_process(cmd, script)}
        return None
    finally:
        if not keep:
            k32.CloseHandle(h)


def _pinned_running(proc):
    # WAIT_FAILED 也不能宣称已结束；保留现场并向使用者报错。
    return k32.WaitForSingleObject(proc['handle'], 0) != 0


def _terminate_pinned(proc):
    # 只终止核验过的引擎本体；不递归结束它可能启动的已接管 Edge。
    return bool(k32.TerminateProcess(proc['handle'], 1))


def cleanup_pid(path):
    """0=确实没有 PID 文件；None=读取失败/半写，自动清理必须暂停。"""
    try:
        with open(path, encoding='ascii') as f:
            pid = int(f.read().strip())
        return pid if pid > 0 else None
    except FileNotFoundError:
        return 0
    except (OSError, ValueError, UnicodeError):
        return None


def retire_record(path, expected):
    """Retire only a matching record. Missing is expected on a graceful exit."""
    file = Path(path)
    try:
        current = file.read_text(encoding='ascii').strip()
        if expected is None or current != str(expected):
            return False
        file.unlink()
        return True
    except FileNotFoundError:
        return True
    except (OSError, UnicodeError):
        return False


def _enumerate(script):
    snap = k32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if not snap or snap == ctypes.c_void_p(-1).value:
        raise OSError("无法获取进程快照")
    try:
        pe = _PROCESSENTRY32W()
        pe.dwSize = ctypes.sizeof(pe)
        found = []
        if not k32.Process32FirstW(snap, ctypes.byref(pe)):
            raise OSError("无法读取进程快照")
        while True:
            if pe.szExeFile.lower() in ("powershell.exe", "pwsh.exe"):
                cmd = _process_cmdline(pe.th32ProcessID)
                if is_engine_cmd(cmd, script):
                    found.append({"pid": int(pe.th32ProcessID), "cmd": cmd})
            if not k32.Process32NextW(snap, ctypes.byref(pe)):
                if ctypes.GetLastError() != 18:  # ERROR_NO_MORE_FILES
                    raise OSError("进程枚举中断")
                return found
    finally:
        k32.CloseHandle(snap)


class EngineIndex:
    """缓存只负责枚举，失效和填充互斥。持锁时不调用任务协调代码。"""
    def __init__(self):
        self.lock = threading.Lock()
        self.script = None
        self.rows = ()
        self.stamp = None

    def invalidate(self):
        with self.lock:
            self.stamp = None

    def read(self, script, max_age=5.0, force=False):
        with self.lock:
            valid = (not force and script == self.script and self.stamp is not None
                     and time.monotonic() - self.stamp < max_age)
            if not valid or not all(alive(row["pid"]) and is_engine_cmd(
                    _process_cmdline(row["pid"]), script) for row in self.rows):
                self.stamp = None
                self.rows = _enumerate(script)
                self.script = script
                self.stamp = time.monotonic()
            return [dict(row) for row in self.rows]
