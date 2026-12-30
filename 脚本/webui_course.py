"""课程结构文件缓存。锁内从同一文件句柄取内容和身份，返回隔离的完整快照。"""
import copy
import json
import os

import webui_core as core


def read_snapshot(path, cache, lock):
    with lock:
        # 从同一打开句柄取身份与内容；整段加锁，旧读者不能覆盖新快照。
        if cache.get('path') != path:
            cache.update(key=None, val=[], t='', current='', courseid='', path=path,
                           handoff_token='', handoff_saved_at=0, identified=False, origin='')
        try:
            with open(path, 'rb') as f:
                st = os.fstat(f.fileno())
                key = (path, st.st_dev, st.st_ino, st.st_mtime_ns, st.st_ctime_ns, st.st_size)
                if key == cache['key']:
                    return copy.deepcopy(cache)
                raw = f.read()
                after = os.fstat(f.fileno())
                if (st.st_size, st.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
                    return copy.deepcopy(cache)
            d = json.loads(raw.decode('utf-8-sig'))
            if not isinstance(d, dict):
                raise ValueError("课程结构不是对象")
            secs = core.normalize_course(d)
            stamp, cur_id = str(d.get('updated') or ''), str(d.get('current') or '')
        except FileNotFoundError:
            cache.update(key=None, val=[], t='', current='', courseid='',
                           handoff_token='', handoff_saved_at=0, identified=False, origin='')
            return copy.deepcopy(cache)
        except (OSError, ValueError, TypeError):
            # 分享冲突/半写只保留同一文件的上次有效数据，下次重试。
            return copy.deepcopy(cache)
        cache["key"] = key
        cache["val"] = secs
        cache["t"] = stamp
        cache["current"] = cur_id
        cache['courseid'] = str(d.get('courseid') or '')
        cache['identified'] = d.get('identified') is True
        cache['origin'] = str(d.get('origin') or '')
        cache['handoff_token'] = str(d.get('scan_handoff') or '')
        cache['handoff_saved_at'] = st.st_mtime
        return copy.deepcopy(cache)
