"""Tab grace period. No browser access."""
import threading
import time

from webui_process import retire_record  # 兼容旧调用者
from webui_assets import UI_FILES  # 兼容旧调用者


class ConsoleTabs:
    """仅在内存登记页面。后台标签的定时器可能被浏览器降到每分钟一次。"""
    TTL = 75.0

    def __init__(self):
        self.lock = threading.RLock()
        self.active = {}
        self.departed = {}

    def _prune(self):
        cutoff = time.monotonic() - self.TTL
        for entries in (self.active, self.departed):
            for key in [k for k, stamp in entries.items() if stamp < cutoff]:
                del entries[key]

    def count(self):
        with self.lock:
            self._prune()
            return len(self.active)

    def action_issue(self, tab, single=False):
        """有一页在线不代表它是发命令的页面。睡眠过久的页面须先重新采样。"""
        with self.lock:
            self._prune()
            if tab not in self.active:
                return '当前页面已离开或长时间未更新，请核对新状态后重试'
            if single and len(self.active) > 1:
                return '还开着其他控制台页面，请重新选择关闭范围'
            return ''

    def touch(self, tab):
        with self.lock:
            self._prune()
            if tab in self.departed:
                return False  # 关页前发出、迟到的 GET 不得撤销最后一页的宽限。
            if tab:
                self.active[tab] = time.monotonic()
            return True

    def leave(self, tab):
        with self.lock:
            self._prune()
            if tab:
                if tab in self.departed:
                    return False
                self.departed[tab] = time.monotonic()
                self.active.pop(tab, None)
            return not self.active


class TabGrace:
    """A late timer must never stop a newer task, even while waiting for the run lock."""
    def __init__(self, run_lock, stop):
        self.run_lock, self.stop = run_lock, stop
        self.lock = threading.Lock()
        self.timer = None

    def arm(self, seconds):
        with self.lock:
            if self.timer:
                self.timer.cancel()
            timer = threading.Timer(seconds, lambda: self._expire(timer))
            timer.daemon = True
            self.timer = timer
            timer.start()

    def cancel(self):
        with self.lock:
            if self.timer:
                self.timer.cancel()
                self.timer = None

    def _expire(self, timer):
        with self.run_lock:
            with self.lock:
                if timer is not self.timer:
                    return
                self.timer = None
            try:
                ok, msg = self.stop()
                print('bye:', msg, flush=True)
            except Exception as exc:
                print('bye: 停止失败', exc, flush=True)
