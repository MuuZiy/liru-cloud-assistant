"""从一次采样计算控制台响应。无 I/O，不回写日志或课程缓存。"""
import copy

import webui_core as core
from webui_core import lecture_no, _is_counted
from webui_log import short_chapter
from webui_page import clean_page_title, different_course as different_course_for_page, start_course_issue


def _current(info, running, cdp, page_info, page_title, by_id, by_name, cur_id):
    """有日志表头时以它为准。缺失时用同一页面和课程快照推断。"""
    page = page_info.get("state", "none")
    cur, p = info["current"] or {}, info["progress"] or {}
    if running and not cur:
        src = ""
        hit, nm = None, ""
        if cdp:
            nm = page_title if page in ("video", "activity") else ""
            # 只有标题确实在本课程结构里，才拿它当“当前讲”。
            # 已接管 Edge 里同时开着别的课/别的视频页时，不能张冠李戴。
            page_id = (page_info.get('activity') or {}).get('id', '')
            if page_id in by_id or (nm and by_name.get(nm)):
                hit, src = by_id.get(page_id) or by_name[nm], "页面标题"
                nm = hit['title']
            else:
                nm = ""
        if not nm and cur_id and cur_id in by_id:
            hit, nm, src = by_id[cur_id], by_id[cur_id]["title"], "课程结构"
        if nm:
            cur = {"index": 0, "total": info["planned"] or 0, "name": nm}
            if hit:
                cur['id'] = hit.get('id', '')
                cur["chapter"] = hit["section"]
                cur["chapter_short"] = short_chapter(hit["section"])
            lno = lecture_no(nm)
            if lno:
                cur["lec_no"] = lno
            cur["_inferred"] = src        # 告诉前端：讲次是推出来的，别硬报 N/M
        if not p and info.get("progress_unattached"):
            p = info["progress_unattached"]     # 挂靠不明的进度，这时候才有意义

    # 未运行但已接管 Edge 停在某个视频页：用页面标题给出“准备从哪一讲开始”，
    # 避免界面一直显示上一轮的旧讲名。
    if not running and page == "video" and cdp:
        nm = page_title if page in ("video", "activity") else ""
        hit = by_id.get((page_info.get('activity') or {}).get('id', '')) or (by_name.get(nm) if nm else None)
        if hit:
            nm = hit['title']
            cur = {"index": 0, "total": info["planned"] or 0, "name": nm,
                   "id": hit.get('id', ''),
                   "chapter": hit["section"], "chapter_short": short_chapter(hit["section"]),
                   "_inferred": "页面标题"}
            lno = lecture_no(nm)
            if lno:
                cur["lec_no"] = lno
            p = {}
        elif nm:
            # 标题不在本课程结构里：不要继续沿用上一门课的 cur，否则界面和引擎会错位。
            cur = {"index": 0, "total": 0, "name": nm,
                   "_inferred": "页面标题", "_unlisted": True}
            p = {}

    return cur, p


def _fill_plan(info, running, cur, secs, by_id, by_name, cur_id):
    """只在本轮计划到达前补齐待播放项。返回是否仍处于引擎启动阶段。"""
    # 引擎刚起来、还没写「接管模式」/附着浏览器的那几秒：
    # 这时 items 恒为空，但**不能**据此补清单、更不能当成“正在刷课”。
    # 旧逻辑先补清单再判状态，补完之后 `not info["items"]` 永远为假，
    # 于是旧连接入口启动时被显示成「正在刷课」。
    boot_wait = bool(running and not info["items"] and not cur
                     and not info.get("edge_only") and not info.get("scan_only")
                     and not info.get("saw_attach"))

    # 清单为空时，用课程结构补出"本轮要刷哪几讲"——
    # 引擎没写「本次将处理/计划 N.」时清单是空的，但结构文件里每个活动都带 done，
    # 而且 current 所在章节的未完成项就是本轮范围（默认 Scope=forward 从当前讲往后）。
    # 只有“正在开刷但计划行还没到”时才补本轮清单；重新识别完成后不补逐讲行，
    # 前端显示核对回执/“请选择讲次”，等按下开始后由引擎计划行生成清单。
    if running and not info["items"] and not boot_wait and not info.get("edge_only") and not info.get("scan_only"):
        target = None
        if cur.get('id'):
            target = next((sec for sec in secs if any(i['id'] == cur['id'] for i in sec['items'])), None)
        if not target and cur.get("name") and cur['name'] in by_name:
            for sec in secs:
                if any(i["title"] == cur["name"] for i in sec["items"]):
                    target = sec
                    break
        if not target and cur.get("chapter"):
            target = next((sec for sec in secs if sec["name"] == cur["chapter"]), None)
        if not target and cur_id and cur_id in by_id:
            sec_name = by_id[cur_id].get("section")
            target = next((sec for sec in secs if sec["name"] == sec_name), None)
        if target:
            pending = [i for i in target["items"]
                       if i.get("done") is not True and _is_counted(i)]
            built = []
            for k, i in enumerate(pending):
                row = {"index": k + 1, "id": i.get('id', ''), "name": i["title"], "status": "等待中", "pct": 0,
                       "chapter": target["name"],
                       "chapter_short": short_chapter(target["name"])}
                lno = lecture_no(i["title"])
                if lno:
                    row["lec_no"] = lno
                built.append(row)
            info["items"] = built
            if built and not info["planned"]:
                info["planned"] = len(built)
    return boot_wait


def _enrich_items(info, running, cur, p, by_id, by_name):
    # 日志里的计划行没有章节；用课程结构按标题反查补齐，圆盘/清单才能按真实章节分组。
    for it in info["items"]:
        if not it.get("chapter"):
            hit = by_id.get(it.get('id')) or by_name.get(it.get("name") or "")
            if hit:
                it["chapter"] = hit["section"]
                it["chapter_short"] = short_chapter(hit["section"])

    # 没读到讲次表头时，进度挂到清单里"进行中"的那条上（让清单行也会动）
    if running and p and cur.get("name"):
        for it in info["items"]:
            same = (it.get('id') == cur['id'] if cur.get('id') else
                    it.get('index') == cur.get('index') and it['name'] == cur['name'])
            if same and it["status"] == "等待中":
                it.update(pct=p.get("pct", 0), status="播放中")
                if p.get("dur"):
                    it["dur"] = p["dur"]

    nums = sorted(it["lec_no"] for it in info["items"] if it.get("lec_no"))
    if cur.get("lec_no") and cur["lec_no"] in nums and len(nums) > 1:
        return dict(cur, week={"k": nums.index(cur["lec_no"]) + 1,
                               "n": info["planned"] or len(nums)})
    return cur


def compute_status(*, log, course, running, scanning, pid, strays, cleanup_states,
                   cdp, page_info, edge, read_wait, now, clock, version, caps,
                   starting=False, task_issue=""):
    info = copy.deepcopy(log)
    secs = course["val"]
    page = page_info.get("state", "none")
    page_title = clean_page_title(page_info.get("title", "")) if page in ("video", "activity", "unverified") else ""
    if not running:
        # 引擎被强杀/控制台退出时，日志可能没有收尾汇总；不能让清单永久停在“播放中”。
        for it in info["items"]:
            if it.get("status") in ("播放中", "进行中"):
                it["status"] = "中断"
    # 节奏提示由实时记录产生；历史拒绝日志仍留在动态列表。
    local_guard = ("发生错误：课程读取间隔不足 ", "课程读取间隔检查失败，本次不请求网站")
    warn = next((row for row in reversed(info["warns"])
                 if not row["text"].startswith(local_guard)), None)
    by_id, by_name, cur_id = core.map_course(secs, course.get("current") or "")

    cur, p = ({}, {}) if starting else _current(
        info, running, cdp, page_info, page_title, by_id, by_name, cur_id)
    boot_wait = _fill_plan(info, running, cur, secs, by_id, by_name, cur_id)
    cur = _enrich_items(info, running, cur, p, by_id, by_name)
    done = sum(it["status"] == "已完成" for it in info["items"])

    # 每章完成度（引擎跑过识别后才有）
    chapters = core.map_chapters(secs, cur.get("name") or "", cur.get("id") or "")
    different_course = not running and not scanning and different_course_for_page(page_info, by_id, course)
    if different_course:
        # 上门课的扫描回执与章节不能挂到新课上；下一次识别后自然恢复。
        info.update(items=[], planned=0, scan_done=False, scan_only=False, scan_at='',
                    scan_for='', scan_scope='', run_started=None, run_ended=None)
        cur, p, chapters, done, warn = {}, {}, [], 0, None

    state, state_text, note, hint, warn = core.select_state(
        info, running, scanning, cdp, page, cur, p, warn, boot_wait, strays,
        clock[:5])
    if not running and not scanning and not strays:
        if edge.get("state") == "connecting":
            state, state_text = "edge", "等待接管授权"
            note = "请在 Edge 中确认调试连接"
            hint = edge.get("message", "")
        elif not cdp or page == "none":
            hint = edge.get("message", "")
        elif page_info.get('classroom_tabs', 0) > 1:
            note = hint = edge.get('message', '')
    if not running and not scanning and strays:
        if 'failed' in cleanup_states.values():
            note = '残留脚本暂未清理成功，稍后会重试'
            hint = '可点「停止」手动处理；身份无法核验时不会自动结束进程'
            warn = {'time': clock[:5], 'level': '警告', 'text': note}
    start_issue = ''
    can_start_from_scan = False
    if task_issue:
        state, state_text, note, hint = "attention", "需检查运行记录", task_issue, task_issue
        warn = {"time": clock[:5], "level": "警告", "text": task_issue}
    elif not running and not scanning and not strays and cdp and page in ("video", "course"):
        start_issue = start_course_issue(page_info, course)
        can_start_from_scan = not start_issue
        if start_issue and state in ("ready", "setup"):
            state, state_text = "setup", "等待识别"
            note = hint = start_issue
    # 本轮用时 / 预计剩余：都是清单里没有的聚合信息，避免和「讲次」列表重复。
    # 时长来自引擎本遍播放时记录的 duration；没播过的讲按已知均值估。
    elapsed, eta = core.estimate_times(info, running, done, now)

    review = [] if different_course else [
        {"id": it["id"], "name": it["title"], "chapter": sec["name"], "type": it.get("type", "")}
        for sec in secs for it in sec["items"] if it.get("kind") == "unknown"]

    return {
        "state": state, "state_text": state_text, "note": note, "hint": hint,
        "alive": running, "pid": pid, "scan_proc": scanning,
        "classroom_tabs": page_info.get("classroom_tabs", 0), "task_issue": task_issue,
        "warn": warn, "cdp_up": cdp, "edge_connection": dict(edge),
        "scanned": bool(info.get("scan_done")),
        "scan_only": bool(info.get("scan_only")),
        "scan_at": info.get("scan_at", ""),
        "scan_for": (info.get("scan_for") if info.get("scan_for") in by_name else ""),
        "scan_scope": info.get("scan_scope", ""),
        "page": page, "page_title": page_title, "ver": version, "caps": list(caps),
        "course_time": '' if different_course else course.get("t", ""),
        "read_wait_seconds": read_wait,
        "can_start_from_scan": can_start_from_scan, "start_course_issue": start_issue,
        "elapsed_seconds": elapsed, "eta_seconds": eta, "run_ended": info.get("run_ended"),
        "planned": info["planned"], "current": cur, "progress": p,
        "items": info["items"], "done_count": done, "feed": info["feed"],
        "chapters": chapters, "strays": strays,
        "unverified_count": len(review), "review_items": review,
        "time": clock,
    }
