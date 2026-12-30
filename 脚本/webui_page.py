"""课堂页面身份及清单归属。只看调用者提供的快照。"""
import re
import urllib.parse


def _moodle_url(url):
    try:
        parts = urllib.parse.urlsplit(url or "")
        return (parts.scheme in ('http', 'https') and not parts.username and
                (parts.hostname or '').lower() == 'moodle.scnu.edu.cn')
    except Exception:  # noqa: BLE001
        return False


def _activity_ref(url):
    """从 Moodle 活动 URL 里取 (插件名, 活动 id)。

    `/mod/<plugin>/view.php?id=123` 是**所有**活动共用的地址形态：
    视频、PDF、讨论区、作业都长这样。只按这个正则判断"已到视频页"
    会把资料页误认成视频页，用户一点开始就报错。
    """
    try:
        parts = urllib.parse.urlsplit(url or "")
        m = re.search(r"/mod/([^/]+)/view\.php$", parts.path or "", re.I)
        if not m:
            return None
        q = urllib.parse.parse_qs(parts.query or "")
        aid = (q.get("id") or [""])[0].strip()
        if not re.fullmatch(r'[0-9]+', aid):
            return None
        return {"mod": m.group(1).lower(), "id": aid}
    except Exception:  # noqa: BLE001
        return None


def clean_page_title(title):
    """去掉标题尾巴的 " | 砺儒云课堂" 之类站点名，只留讲次名。"""
    t = (title or "").strip()
    for sep in ("|", "－", " - "):
        if sep in t:
            t = t.split(sep)[0].strip()
    return t


def start_course_issue(page, course):
    """确认已手动识别，且当前页面属于保存的课程。"""
    if page.get("classroom_tabs", 0) > 1:
        return "检测到多个课堂标签。请只保留要使用的课堂标签。"
    if not course.get("identified"):
        return "还没有课程清单。请先点「重新识别」，等清单更新后再开始。"
    course_id, origin, sections = course["courseid"], course["origin"], course["val"]
    parsed = urllib.parse.urlsplit(page.get("url") or "")
    current_origin = urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, "", "", ""))
    ids = urllib.parse.parse_qs(parsed.query).get("id", [])
    if current_origin == origin and len(ids) == 1 and ids[0].isdigit():
        item_id = ids[0]
        if parsed.path.endswith("/course/view.php") and item_id == course_id:
            return ""
        if parsed.path.endswith("/course/section.php") and any(s.get("id") == item_id for s in sections):
            return ""
        activity = page.get("activity") or _activity_ref(page.get("url") or "")
        if activity and any(it.get("id") == item_id and it.get("type") == activity["mod"] and it.get("video") is True
                            for s in sections for it in s.get("items", [])):
            return ""
    return "当前页面和课程清单不一致。请回到已识别的课程，或点「重新识别」更新清单。"


def different_course(page_info, by_id, course):
    """只在有明确身份不符证据时丢弃旧课程的展示，运行中的日志另保留。"""
    cached_id = course.get('courseid')
    if not cached_id:
        return False
    try:
        u = urllib.parse.urlsplit(page_info.get('url') or '')
        if re.search(r'/course/view\.php$', u.path):
            cid = (urllib.parse.parse_qs(u.query).get('id') or [''])[0]
            return bool(cid and cid != cached_id)
        if re.search(r'/course/section\.php$', u.path):
            sid = (urllib.parse.parse_qs(u.query).get('id') or [''])[0]
            secs = course.get('val') or []
            # 旧快照没有 section ID 时不猜；完整数字 ID 集合才支持此判断。
            ids = {str(s.get('id') or '') for s in secs}
            return bool(sid.isdigit() and ids and all(x.isdigit() for x in ids) and sid not in ids)
        act = page_info.get('activity') or {}
        return bool(act.get('id') and act['id'] not in by_id)
    except (ValueError, TypeError):
        return False
