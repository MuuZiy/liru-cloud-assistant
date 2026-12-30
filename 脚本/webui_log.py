"""引擎日志契约：正则、翻译与字段捕获集中在这里；无 IO。

修改引擎 Write-Log 后必须同步本表与 ENGINE_TEMPLATES；源码契约测试禁止漏登。
"""
import re
from dataclasses import dataclass

LINE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\s*\[(.+?)\]\s*(.*)$")
PLAN_RE = re.compile(r"本次将处理\s*(\d+)\s*个视频")
PLAN_ITEM_RE = re.compile(r"计划\s*(\d+)\.\s*(.+?)\s*（活动\s*\d+）\s*$")
LEC_RE = re.compile(r"---\s*第\s*(\d+)/(\d+)\s*讲[:：]\s*(.+?)\s*---")
PROG_RE = re.compile(r"进度\s*([\d.]+)%\s*[（(]\s*([\d,]+)\s*/\s*([\d,]+)\s*秒")
SUM_RE = re.compile(r"汇总[:：]\s*(\d+)\.\s*(.+?)\s*——\s*(.+?)\s*[（(]进度\s*([\d.]+)%")
CHAP_RE = re.compile(r"本讲章节[:：]\s*(.+?)\s*$")


def short_chapter(name):
    """「第一周-教学视频」-> 「第一周」"""
    if not name:
        return ""
    return name.split("-")[0].strip() or name


def to_pct(s):
    try:
        return int(round(float(s)))
    except (TypeError, ValueError):
        return 0


TIME_RE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}):\d{2}")
URL_RE = re.compile(r"https?://\S+")
ACT_RE = re.compile(r"（活动\s*\d+）")
HM_RE = re.compile(r"(\d+)")


def hhmm(ts):
    m = TIME_RE.match(ts)
    return m.group(1)[11:] if m else ts


def mmss(sec):
    sec = int(sec)
    return "%d分%02d秒" % (sec // 60, sec % 60) if sec >= 60 else "%d秒" % sec


@dataclass(frozen=True)
class LogRule:
    key: str
    pattern: object
    render: object = None


def rule(key, pattern, render=None):
    return LogRule(key, re.compile(pattern) if isinstance(pattern, str) else pattern, render)


def _render_progress(m, t):
    pct = to_pct(m.group(1))
    return ('info', '正在播放：已看 %s / 共 %s（%d%%）' % (mmss(m.group(2).replace(',', '')), mmss(m.group(3).replace(',', '')), pct))


def _render_summary(m, t):
    name, detail, pct = (m.group(2).strip(), m.group(3).strip(), to_pct(m.group(4)))
    if '已完成' in detail:
        return ('ok', '「%s」已完成（进度 100%%）' % name)
    if detail == '非视频跳过':
        return ('info', '「%s」没有可播放的视频，已跳过' % name)
    if detail == '异常跳过':
        return ('warn', '「%s」未能继续播放，已跳过本讲（进度 %d%%）' % (name, pct))
    if detail.startswith('已播完'):
        return ('warn', '「%s」已播完，平台尚未确认完成（进度 %d%%）' % (name, pct))
    return ('warn', '「%s」中断了：%s（进度 %d%%）' % (name, detail, pct))


def _render_lecture(m, t):
    name = re.sub('（活动\\s*\\d+）\\s*$', '', m.group(3).strip())
    return ('info', '开始第 %s/%s 讲：%s' % (m.group(1), m.group(2), name))


def _render_completion_probe(m, t):
    return ('info', '正在逐个核对这 %s 讲的观看进度…' % m.group(1))


def _render_completion_result(m, t):
    return ('info', '%s 讲的观看进度核对完了（用时 %s 秒）' % (m.group(1), m.group(3)))


def _render_identified(m, t):
    return ('ok', '核对完了：还有 %s 讲没看完' % m.group(1))


def _render_excluded(m, t):
    return ('info', '跳过 %s 个不是视频的条目（大纲、课件这些），只看有视频的讲' % m.group(1))


def _render_structure(m, t):
    return ('info', '读到整门课 %s 个章节、%s 个活动' % (m.group(1), m.group(2)))


def _render_need_evidence_legacy(m, t):
    return ('info', '有 %s 个活动要看页面内容才能确定是不是视频…' % m.group(1))


def _render_probe_result_legacy(m, t):
    return ('info', '页面核对完成，%s 个活动已确定' % m.group(1))


def _render_scope_forward_render(m, t):
    return ('info', '从你正在看的这一讲往后排，一共 %s 讲' % m.group(1))


def _render_completion_counts_legacy(m, t):
    return ('info', '核对结果：%s 讲已完成，%s 讲要处理' % (m.group(1), m.group(2)))


RULES = [
    rule('progress', PROG_RE, _render_progress),
    rule('start_timing', r'^开播核对：页面打开 ', lambda m, t: (None, None)),
    rule('zero_refresh', r'^网站进度持续为 0%', lambda m, t: ('warn', t)),
    rule('zero_recovered', r'^刷新后网站进度已开始增加', lambda m, t: ('ok', t)),
    rule('zero_failed', r'^(刷新后网站进度仍为 0%|无法核实零进度讲次)', lambda m, t: ('err', t)),
    rule('summary', SUM_RE, _render_summary),
    rule('lecture', LEC_RE, _render_lecture),
    rule('completion_probe', '有\\s*(\\d+)\\s*讲读不到平台完成状态，正在实时核对', _render_completion_probe),
    rule('completion_result', '并发核对完成：(\\d+)/(\\d+) 讲已判定（耗时 ([\\d.]+) 秒）', _render_completion_result),
    rule('identified', '识别完成：本轮需要播放\\s*(\\d+)\\s*讲', _render_identified),
    rule('excluded', '已排除\\s*(\\d+)\\s*个非视频活动', _render_excluded),
    rule('structure', '已读取课程结构：(\\d+)\\s*个章节，共\\s*(\\d+)\\s*个活动', _render_structure),
    rule('need_evidence_legacy', '有\\s*(\\d+)\\s*个活动无法从图标/类型判定', _render_need_evidence_legacy),
    rule('probe_result_legacy', '页面核对完成：(\\d+)\\s*个活动已判定', _render_probe_result_legacy),
    rule('scope_forward_render', '已从当前这一讲开始.*?共\\s*(\\d+)\\s*讲', _render_scope_forward_render),
    rule("detail_26", '《(.+?)》还没完成，加入本轮', lambda m, t: (None, None)),
    rule("detail_27", '《(.+?)》已完成，本轮跳过', lambda m, t: (None, None)),
    rule('completion_counts_legacy', '完成情况：(\\d+)\\s*讲已完成、(\\d+)\\s*讲待处理', _render_completion_counts_legacy),
    rule("message_0", re.escape('脚本启动'), lambda m, t: ('info', '开始运行')),
    rule("message_1", re.escape('重新识别模式'), lambda m, t: ('info', '正在重新核对每一讲的完成情况（只识别，不播放）')),
    rule("message_2", re.escape('重新识别完成'), lambda m, t: ('ok', '重新识别完成，还剩几讲已经更新')),
    rule("message_3", re.escape('已附着到浏览器窗口'), lambda m, t: ('ok', '已连接到浏览器，当前页面：%s' % t.split('：', 1)[-1])),
    rule("message_4", re.escape('已识别到视频页面'), lambda m, t: ('info', '已识别到视频页面')),
    rule("message_5", re.escape('本次将处理'), lambda m, t: ('info', t.replace('本次将处理', '本次准备播放').replace('个视频：', '讲'))),
    rule("message_6", re.escape('将按「'), lambda m, t: ('info', '播放顺序：' + t.split('」', 1)[0].split('「', 1)[-1])),
    rule("message_7", re.escape('页面显示已完成，本讲结束'), lambda m, t: ('ok', '这一讲已完成，准备下一讲')),
    rule("message_8", re.escape('该讲此前已完成，跳过播放'), lambda m, t: ('ok', '这一讲之前就完成了，跳过')),
    rule("stop_source", r"^(停止来源为控制台的停止按钮|控制台关页后宽限期内未恢复连接，已请求停止|关闭控制台时请求停止任务|检测到停止标记，来源未确认)$",
         lambda m, t: ('warn', t)),
    rule("message_9", re.escape('收到停止指令'), lambda m, t: ('warn', '收到停止指令，正在收尾')),
    rule("message_10", re.escape('登录已完成'), lambda m, t: ('ok', '登录完成，继续刷课')),
    rule("confirm_closed", re.escape("考勤弹窗已关闭"), lambda m, t: ("ok", "考勤弹窗已关闭，继续监控本讲")),
    rule("message_11", re.escape('确认已完成，恢复播放监控'), lambda m, t: ('ok', '平台的考勤校验已通过，继续播放')),
    rule("message_12", re.escape('长按校验通过'), lambda m, t: ('ok', '考勤校验已通过，弹窗已关闭')),
    rule("message_13", re.escape('自动长按未通过'), lambda m, t: ('warn', '考勤弹窗仍在，请查看课堂页面')),
    rule("message_14", re.escape('自动长按未能通过'), lambda m, t: ('warn', '考勤弹窗仍在，请查看课堂页面')),
    rule("message_15", re.escape('无法开始播放，稍后重试'), lambda m, t: ('warn', '视频还没播起来，稍后自动重试')),
    rule("message_16", re.escape('尚未开始播放'), lambda m, t: ('warn', '这一讲还没播起来，正在自动重试')),
    rule("message_17", re.escape('等待超时'), lambda m, t: ('warn', '等太久了，平台一直没标记这讲完成，建议稍后自己核对')),
    rule("message_18", re.escape('弹出【考勤确认】'), lambda m, t: ('warn', '平台弹出考勤校验，正在自动按住确认')),
    rule("message_19", re.escape('调试 Edge 已在运行'), lambda m, t: ('info', '登录 Edge 已在运行')),
    rule("message_20", re.escape('已打开调试 Edge 窗口'), lambda m, t: ('ok', '已打开登录 Edge 窗口')),
    rule("message_21", re.escape('启动 Edge'), lambda m, t: ('info', '正在打开登录 Edge')),
    rule("message_22", re.escape('请在这个 Edge 窗口里打开你要看的那一讲视频页面'), lambda m, t: ('info', '正在等你打开视频页')),
    rule("message_23", re.escape('当前标签页不是视频页面'), lambda m, t: ('info', '正在等你打开视频页')),
    rule("hidden_0", re.escape('已在运行'), lambda m, t: (None, None)),
    rule("hidden_1", re.escape('打开页面'), lambda m, t: (None, None)),
    # r100 及更早版本的历史播放日志。
    rule('play_click_timeout', r'^播放时鼠标(移动|按下)超时，正在核对本讲播放状态$', lambda m, t: ('info', t)),
    rule("hidden_2", re.escape('点击播放按钮'), lambda m, t: (None, None)),
    rule("hidden_3", re.escape('点击视频画面'), lambda m, t: (None, None)),
    rule("hidden_4", re.escape('脚本结束'), lambda m, t: (None, None)),
    rule("hidden_5", re.escape('PowerShell 版本'), lambda m, t: (None, None)),
    rule("hidden_6", re.escape('读取页面状态失败'), lambda m, t: (None, None)),
    rule("hidden_7", re.escape('偶尔读不到播放状态'), lambda m, t: (None, None)),
    rule("hidden_8", re.escape('临时浏览器配置目录'), lambda m, t: (None, None)),
    rule('plan', PLAN_RE),
    rule('plan_item', PLAN_ITEM_RE),
    rule('chapter', CHAP_RE),
    rule('scan_item', r"^《(.+?)》(还没完成，加入本轮|已完成，本轮跳过)"),
    rule('start', r"脚本启动"),
    rule('scan_mode', r"重新识别模式"),
    rule('end', r"脚本结束"),
    rule('edge_mode', r"打开登录窗口模式|接管 Edge 模式"),
    rule('attach', r"已附着到浏览器窗口：(.+)"),
    rule('edge_start', r"启动 Edge"),
    rule('scope_all', r"已按全课程章节读取到"),
    rule('scope_current', r"当前章共"),
    rule('scope_forward', r"已从当前这一讲开始"),
    rule('scope_chapter', r"章节「.*」共"),
    rule('scan_done', r"重新识别完成"),
    rule('lecture_done', r"该讲此前已完成|页面显示已完成，本讲结束|平台已记账完成，本讲结束"),
]

# 当前文案优先；保留历史文案的读取兼容。
RULES[:0] = [
    rule('completion_result_current', r"逐项核对完成：(\d+)/(\d+) 讲已判定（耗时 ([\d.]+) 秒）",
         lambda m, t: ('info', '%s/%s 讲已核对（用时 %s 秒）' % m.groups())),
    rule('need_evidence', r"有\s*(\d+)\s*个活动需要页面证据",
         lambda m, t: ('info', '有 %s 个活动要看页面内容才能确定是不是视频…' % m[1])),
    rule('unverified', r"还有\s*(\d+)\s*个活动证据不足",
         lambda m, t: ('info', '另有 %s 项内容需手动查看，不参与自动播放；已确认的视频可正常开始' % m[1])),
    rule('completion_counts', r"完成情况：(\d+)\s*讲已完成、(\d+)\s*讲待处理",
         lambda m, t: ('info', '核对结果：%s 讲已完成，%s 讲要处理' % m.groups())),
    rule('structure_retry', r"读取课程结构失败|改用课程索引方式", lambda m, t: (None, None)),
    rule('structure_save_failed', r"保存课程结构失败，已保留原文件：(.+)",
         lambda m, t: ('warn', '课程记录保存失败，旧记录仍保留：%s' % m[1])),
    rule('platform_done', r"平台已记账完成，本讲结束", lambda m, t: ('ok', '这一讲平台已确认完成，准备下一讲')),
    rule('skipped_resume', r'^连续 \d+ 次无法恢复播放，跳过本讲'),
    rule('skipped_stalled', r'^本讲已经 \d+ 分钟没有任何播放进展'),
    rule('skipped_resource', r'^《.+》这个页面里没有视频'),
    rule('skipped_incomplete', r'^(?:已播完、平台仍未标记完成|重播了 1 分钟、平台进度仍停在)'),
    rule('tab_restored', r'^已切回弹窗前正在看的标签页$'),
    rule('tab_unconfirmed', r'^(?:未切回原标签：|调起前未能唯一识别原标签页|标签页身份、顺序或选中状态无法核实|未能确认切回原标签页的结果|恢复窗口时发生异常)'),
    rule('window_unchanged', r'^未能核实课堂窗口或前台已变化'),
    rule('operation_detail', r'^(?:已识别到课程页面：|复用 \d+ 个仍有效的页面分类证据|已暂停页面中的视频$|'
         r'已点击当前标签页的课程目录链接|未收到目录点击结果|课堂正在切换讲次|已核实当前讲播放进度在增加|'
         r'已把窗口焦点还给弹窗前的窗口|已请求恢复课堂窗口原来的前后顺序|课堂窗口已恢复最小化|'
         r'仍在等待你处理平台提示：|识别过程被停止$)'),
    rule('confirm_occluded', r'课堂窗口仍不可见', lambda m, t: ('warn', '弹窗已出现，但窗口被遮挡或屏幕关闭：打开屏幕让弹窗露出后会自动补按')),
    rule('confirm_occluded_progress', r'正在把窗口抬到前台', lambda m, t: ('info', '弹窗已出现，正在把课堂窗口抬到前台')),
    rule('confirm_no_button', r'未找到唯一可安全点击的确认按钮', lambda m, t: ('warn', '弹窗仍在，但没找到能安全点击的确认按钮，需要你本人确认')),
    rule('confirm_hold_failed', r'自动长按多次未关闭弹窗', lambda m, t: ('warn', '自动长按没能关闭弹窗，需要你在 Edge 里按住「按住确认」直到进度条满')),
]
BY_KEY = {r.key: r for r in RULES}


def matches(text):
    # Once the first translation matches, only field/event rules still matter.
    # Progress polling must not walk every unrelated display-only translation.
    found = {}
    rendered = False
    for r in RULES:
        if rendered and r.key not in PARSE_KEYS:
            continue
        m = r.pattern.search(text)
        if m is not None:
            found[r.key] = m
            if r.render is not None:
                rendered = True
    return found


PARSE_KEYS = frozenset((
    'progress', 'summary', 'lecture', 'plan', 'plan_item', 'chapter', 'scan_item',
    'start', 'scan_mode', 'end', 'edge_mode', 'attach', 'edge_start',
    'scope_all', 'scope_current', 'scope_forward', 'scope_chapter', 'scan_done', 'lecture_done',
))


def humanize(ts, level, text, found=None):
    t = text.strip()
    found = matches(t) if found is None else found
    for r in RULES:
        if r.render is not None and r.key in found:
            tone, sentence = r.render(found[r.key], t)
            break
    else:
        tone, sentence = ('warn' if level in ('警告', '错误') else 'info'), t
    if sentence is not None:
        sentence = ACT_RE.sub('', URL_RE.sub('视频页面', sentence))
    return tone, sentence


# 「最近动态」单独选取结果。进度、清单、告警仍使用所有原始记录，不能因隐藏一行跳过状态更新。
FEED_DETAILS = frozenset((
    'start', 'scan_mode', 'attach', 'message_4', 'message_6', 'lecture', 'progress',
    'need_evidence', 'need_evidence_legacy', 'excluded', 'structure', 'probe_result_legacy',
    'scope_all', 'scope_current', 'scope_forward', 'scope_chapter', 'unverified',
    'completion_counts', 'completion_counts_legacy', 'completion_probe', 'completion_result',
    'completion_result_current', 'confirm_occluded_progress', 'message_18', 'message_9', 'operation_detail',
))
STOP_RESULTS = {
    '停止来源为控制台的停止按钮': ('info', '已停止'),
    '控制台关页后宽限期内未恢复连接，已请求停止': ('info', '控制台已断开，任务已停止'),
    '关闭控制台时请求停止任务': ('info', '关闭控制台时已停止任务'),
    '检测到停止标记，来源未确认': ('warn', '任务已停止，来源不明'),
}
SKIP_RESULTS = {
    'skipped_resume': '无法恢复播放，已跳过',
    'skipped_stalled': '进度停滞，已跳过',
    'skipped_resource': '没有视频，已跳过',
    'skipped_incomplete': '已播完，请核对课堂进度',
}
WINDOW_RESULTS = {
    'tab_restored': '已切回原标签',
    'tab_unconfirmed': '请检查当前标签',
    'window_unchanged': '已保留当前窗口',
}


class ActivityFeed:
    def __init__(self):
        self.rows = []
        self.window = ''
        self.skipped = set()

    def add(self, ts, level, text, found, tone, sentence, *, scanning, current):
        if level not in ('错误', '警告'):
            if 'lecture' in found or 'message_18' in found:
                self.window = ''
            if not FEED_DETAILS.isdisjoint(found):
                return
            for key in WINDOW_RESULTS:
                if key in found:
                    self.window = key
                    return
            skip = next((msg for key, msg in SKIP_RESULTS.items() if key in found), None)
            if 'confirm_closed' in found:
                sentence = '弹窗已关闭'
                if self.window:
                    sentence += '，' + WINDOW_RESULTS[self.window]
                    tone = 'ok' if self.window == 'tab_restored' else 'info'
                self.window = ''
            elif 'scan_done' in found:
                n = re.search(r'核对到\s*(\d+)\s*讲', text)
                sentence = '清单已更新' + ('，%s 讲待播' % n[1] if n else '')
            elif 'stop_source' in found:
                tone, sentence = STOP_RESULTS[text]
                if scanning and sentence == '已停止':
                    sentence = '识别已停止'
            elif 'plan' in found:
                tone, sentence = 'info', '本轮共 %s 讲' % found['plan'][1]
            elif 'lecture_done' in found or skip:
                name = '「%s」' % URL_RE.sub('视频页面', current['name']) if current else '本讲'
                if 'lecture_done' in found:
                    sentence = name + ('此前已完成，已跳过' if 'message_8' in found else '已完成')
                else:
                    tone = 'warn'
                    sentence = name + skip
                    if current:
                        self.skipped.add(current['index'])
            elif text.startswith('汇总：'):
                # 正常完成已在对应讲次显示，停止来源在收尾后写入。保留跳过和未完成的结果。
                summary = found.get('summary')
                if not summary or int(summary[1]) in self.skipped or summary[3].strip().startswith(('已完成', '已停止')):
                    return
        elif level == '警告' and any(k in found for k in ('confirm_hold_failed', 'confirm_no_button')):
            sentence = '请查看课堂中的考勤弹窗'
        row = {'time': hhmm(ts), 'tone': tone, 'text': sentence}
        if self.rows and (sentence, tone) == (self.rows[-1]['text'], self.rows[-1]['tone']):
            self.rows[-1] = row
        else:
            self.rows.append(row)
            del self.rows[:-10]


RESOLVED_BY = (
    ('网站进度持续为 0%', ('刷新后网站进度已开始增加', '刷新后网站进度仍为', '无法核实零进度讲次',
                        '页面显示已完成', '平台已记账完成', '--- 第 ')),
    ('检测到课堂提示', ('平台提示已消失', '已核实当前讲播放进度在增加')),
    ('网页提示网络异常', ('平台提示已消失', '已核实当前讲播放进度在增加', '检测到课堂提示')),
    ('切讲后暂未确认新讲播放', ('平台提示已消失', '已核实当前讲播放进度在增加', '检测到课堂提示', '网页提示网络异常')),
    ('检测到平台风控提示', ('平台提示已消失',)),
    ('考勤', ('确认已完成，恢复播放监控', '长按校验通过', '考勤弹窗已关闭', '确认中断，已停止本轮')),
    ('长按', ('确认已完成，恢复播放监控', '长按校验通过', '考勤弹窗已关闭', '确认中断，已停止本轮')),
    ('弹窗', ('确认已完成，恢复播放监控', '长按校验通过', '考勤弹窗已关闭', '确认中断，已停止本轮')),
    ('播起来', ('点击播放按钮', '进度 ', '跳过本讲', '跳过它', '--- 第 ')),
    ('播放', ('进度 ', '页面显示已完成', '平台已记账完成')),
    ('后台运行', ('已结束', '没有在运行', '已停止')),
)


# AST 源码契约登记。每条指向语法规则及可执行样例，或明确说明无需翻译。
ENGINE_TEMPLATES = {
    '开播核对：页面打开 {0:N0} 毫秒，{1}，{2}': ('start_timing', '开播核对：页面打开 3,900 毫秒，后台，脚本已调用播放'),
    '网站进度持续为 0%，已请求刷新当前讲一次，等待进度更新': ('zero_refresh', '网站进度持续为 0%，已请求刷新当前讲一次，等待进度更新'),
    '刷新后网站进度已开始增加，继续监控本讲': ('zero_recovered', '刷新后网站进度已开始增加，继续监控本讲'),
    '刷新后网站进度仍为 0%，已暂停当前视频并停止本轮，请检查课堂页面': ('zero_failed', '刷新后网站进度仍为 0%，已暂停当前视频并停止本轮，请检查课堂页面'),
    '无法核实零进度讲次的页面状态，已停止本轮，请检查课堂页面': ('zero_failed', '无法核实零进度讲次的页面状态，已停止本轮，请检查课堂页面'),
    '页面输入响应超时，正在重新核对课堂状态': (None, '保留具体原因和操作提示'),
    '考勤弹窗已关闭，恢复播放监控': ('confirm_closed', '考勤弹窗已关闭，恢复播放监控'),
    '课堂窗口已恢复最小化': (None, '还原窗口状态说明'),
    '已把窗口焦点还给弹窗前的窗口': (None, '还原窗口状态说明'),
    '已请求恢复课堂窗口原来的前后顺序': (None, '只表示系统收到请求，不推断窗口已恢复'),
    '未能核实课堂窗口或前台已变化，保留当前窗口状态': (None, '说明保留当前窗口状态的原因'),
    '已切回弹窗前正在看的标签页': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '调起前未能唯一识别原标签页，未自动切回': (None, '调起前缺少原页身份'),
    '未切回原标签：{0}': ('tab_unconfirmed', '未切回原标签：选中的标签已变化'),
    '未能确认切回原标签页的结果，请检查 Edge 当前标签': (None, '选中请求未获确认，不重复操作'),
    '恢复窗口时发生异常，已停止后续窗口操作': (None, '窗口恢复异常不影响播放监控'),
    '考勤弹窗已出现，但课堂窗口仍不可见（可能被其他窗口遮挡或屏幕已关闭）；窗口露出后脚本会立即自动补按，也可在 Edge 按页面提示确认，最多等待 {0} 分钟': ('confirm_occluded', '考勤弹窗已出现，但课堂窗口仍不可见（可能被其他窗口遮挡或屏幕已关闭）；窗口露出后脚本会立即自动补按，也可在 Edge 按页面提示确认，最多等待 15 分钟'),
    '考勤弹窗已出现，但课堂窗口当前不可见（可能被其他窗口遮挡或屏幕已关闭），正在把窗口抬到前台…': ('confirm_occluded_progress', '考勤弹窗已出现，但课堂窗口当前不可见（可能被其他窗口遮挡或屏幕已关闭），正在把窗口抬到前台…'),
    '考勤弹窗仍在，但未找到唯一可安全点击的确认按钮，请在 Edge 按页面提示确认，最多等待 {0} 分钟': ('confirm_no_button', '考勤弹窗仍在，但未找到唯一可安全点击的确认按钮，请在 Edge 按页面提示确认，最多等待 15 分钟'),
    '自动长按多次未关闭弹窗，请在 Edge 按页面提示确认，最多等待 {0} 分钟': ('confirm_hold_failed', '自动长按多次未关闭弹窗，请在 Edge 按页面提示确认，最多等待 15 分钟'),
    '已点击当前标签页的课程目录链接，等待活动 {0} 加载': (None, '切讲方式说明，原文已清楚'),
    '未找到可用的目标讲次链接，已停止本轮，请在 Edge 检查课程目录': (None, '目录链接不可用，提示检查'),
    '未收到目录点击结果，只核对目标讲次，不重复点击': (None, '点击回执不确定时只读核对'),
    '确认中断，已停止本轮：{0}。请查看 Edge 中的课堂页面，处理后再开始': (None, '保留具体原因和操作提示'),
    '无法核实当前视频页面，已停止本轮，请检查 Edge 的课堂标签': (None, '保留具体原因和操作提示'),
    '保存课程结构失败，已保留原文件：{0}': ('structure_save_failed', '保存课程结构失败，已保留原文件：文件正在使用'),
    '接管 Edge 模式：只连接本人授权的现有浏览器': ('edge_mode', '接管 Edge 模式：只连接本人授权的现有浏览器'),
    '--- 第 {0}/{1} 讲：{2}（活动 {3}）---': ('lecture', '--- 第 3/3 讲：3（活动 3）---'),
    'PowerShell 版本：{0}': ('hidden_5', 'PowerShell 版本：3'),
    '《{0}》已完成，本轮跳过': ('detail_27', '《3》已完成，本轮跳过'),
    '《{0}》还没完成，加入本轮': ('detail_26', '《3》还没完成，加入本轮'),
    '《{0}》这个页面里没有视频（可能是论坛/实验/资源类活动），本轮跳过': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '偶尔读不到播放状态，脚本会自动重试（不影响播放）': ('hidden_7', '偶尔读不到播放状态，脚本会自动重试（不影响播放）'),
    '发生错误：{0}': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '复用 {0} 个仍有效的页面分类证据（完成状态仍实时核对）': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '多次重连都没成功，本讲中止，避免无限重连': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '完成情况：{0} 讲已完成、{1} 讲待处理': ('completion_counts', '完成情况：3 讲已完成、3 讲待处理'),
    '尚未开始播放，第 {0} 次尝试开始': ('message_16', '尚未开始播放，第 3 次尝试开始'),
    '已从当前这一讲开始、按课程顺序排到课程末尾，共 {0} 讲': ('scope_forward_render', '已从当前这一讲开始、按课程顺序排到课程末尾，共 3 讲'),
    '已按全课程章节读取到 {0} 个视频，将按课程顺序播放': ('scope_all', '已按全课程章节读取到 3 个视频，将按课程顺序播放'),
    '已排除 {0} 个非视频活动（文档/课件/压缩包/讨论等），{1} 个按视频处理': ('excluded', '已排除 3 个非视频活动（文档/课件/压缩包/讨论等），3 个按视频处理'),
    '已播完、平台仍未标记完成，先跳过这一讲（建议稍后人工核对）': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '已暂停页面中的视频': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '已识别到课程页面：{0}': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '已读取课程结构：{0} 个章节，共 {1} 个活动': ('structure', '已读取课程结构：3 个章节，共 3 个活动'),
    '已重新连接浏览器': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '已重新连接浏览器，继续监控本讲': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '已附着到浏览器窗口：{0}': ('message_3', '已附着到浏览器窗口：3'),
    '干跑模式：仅完成环境检查、附着与列表读取，不进行实际播放': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '平台已记账完成，本讲结束{0}': ('platform_done', '平台已记账完成，本讲结束3'),
    '当前处于未登录状态，请在 Edge 窗口中完成登录（脚本会自动等待，最长 10 分钟）': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '当前章共 {0} 讲': ('scope_current', '当前章共 3 讲'),
    '打开页面：$Url': ('hidden_1', '打开页面：3'),
    '停止来源为控制台的停止按钮': ('stop_source', '停止来源为控制台的停止按钮'),
    '控制台关页后宽限期内未恢复连接，已请求停止': ('stop_source', '控制台关页后宽限期内未恢复连接，已请求停止'),
    '关闭控制台时请求停止任务': ('stop_source', '关闭控制台时请求停止任务'),
    '检测到停止标记，来源未确认': ('stop_source', '检测到停止标记，来源未确认'),
    '收到停止指令，保存当前进度并退出': ('message_9', '收到停止指令，保存当前进度并退出'),
    '无法开始播放，稍后重试': ('message_15', '无法开始播放，稍后重试'),
    '无法重新连接浏览器，本讲中止。可重新点「开始刷课」继续': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '无法重新连接浏览器，脚本停止。可稍后重新点「开始刷课」继续': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '有 {0} 个活动需要页面证据，正在逐个只读核对…': ('need_evidence', '有 3 个活动需要页面证据，正在逐个只读核对…'),
    '有 {0} 讲读不到平台完成状态，正在实时核对…': ('completion_probe', '有 3 讲读不到平台完成状态，正在实时核对…'),
    '本次将处理 {0} 个视频：': ('message_5', '本次将处理 3 个视频：'),
    '本讲已经 {0} 分钟没有任何播放进展，跳过它（后面可在汇总里看到）': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '本讲章节：{0}': ('chapter', '本讲章节：3'),
    '检测到其他媒体正在播放，已停止本轮，请在 Edge 核对播放器': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '课堂正在切换讲次，等待新讲播放或提示消失': (None, '只读观察，不暂停播放器'),
    '切讲后暂未确认新讲播放，请检查课堂页面': (None, '新讲暂未开始，等待核对'),
    '已核实当前讲播放进度在增加，继续运行': (None, '同一页面已确认播放推进'),
    '{0}，正在复查课堂页面': (None, '只读复查，不打断播放'),
    '网页提示网络异常，等待页面恢复，暂不执行其他操作': (None, '网络提示单独显示'),
    '无法读取课堂提示，已停止本轮，请检查 Edge 连接和课堂页面': (None, '保留具体原因和操作提示'),
    '仍在等待你处理平台提示：{0}': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '平台提示已消失，继续当前任务': (None, '识别和播放任务都可使用这条日志'),
    '平台提示持续存在超过 {0} 分钟，本轮停止，避免继续请求；处理后可重新开始': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '课堂提示未解除，本轮停止；处理后可重新开始': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '未能确认上一讲媒体已完全停止，等待后重试一次': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '检测到课堂提示：{0}。已暂停播放，等待你处理（不会自动重试、不会提交完成）': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '检测到课堂提示：{0}。已暂停识别，等待你处理': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '还有 {0} 讲读不到平台完成状态；为避免逐页打开产生额外请求，本轮按未完成处理': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '汇总：{0}': ('summary', '汇总：1. 第1讲-示例 —— 已完成（进度 100%）'),
    '没能确认已切到目标讲（页面地址不含活动 id？），按页面就绪继续': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '注意：当前播放速率为 {0}x，请保持 1 倍速播放': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '浏览器连接似乎断开了，正在尝试重新附着（第 {0}/3 次）…': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '浏览器连接已断开，正在重新附着…': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '登录已完成，继续执行': ('message_10', '登录已完成，继续执行'),
    '章节「{1}」共 {0} 讲': ('scope_chapter', '章节「3」共 3 讲'),
    '第 {0} 讲《{1}》弹出【考勤确认】，自动长按「按住确认」进行校验（第 {2}/{3} 次，每次最多按住 {4} 秒）': ('message_18', '第 3 讲《3》弹出【考勤确认】，自动长按「按住确认」进行校验（第 3/3 次，每次最多按住 3 秒）'),
    '第 {0} 讲《{1}》执行出错：{2}': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '脚本启动': ('message_0', '脚本启动'),
    '脚本结束': ('hidden_4', '脚本结束'),
    '脚本编码自检未通过，已中止': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '视频已播放到结尾，等待平台记账（最长 90 秒）': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '视频播完了但平台进度还没满（它可能要求 100%、而记的时长比视频长）—— 重播一遍补时长（第 {0}/{1} 次）': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '视频暂停已超过 {0:N0} 秒，第 {1} 次尝试恢复播放': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '计划 {0}. {1}（活动 {2}）': ('plan_item', '计划 3. 3（活动 3）'),
    '识别结果：这门课的讲都已经完成了，本轮没有需要播放的内容': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '识别过程被停止': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '该讲此前已完成，跳过播放（平台记录进度 {0}）': ('message_8', '该讲此前已完成，跳过播放（平台记录进度 3）'),
    '读取课程结构失败（{0}）：请确认已登录，并停在课程页或任意一讲页面': ('structure_retry', '读取课程结构失败（3）：请确认已登录，并停在课程页或任意一讲页面'),
    '读取课程结构失败：{0}': ('structure_retry', '读取课程结构失败：3'),
    '还有 {0} 个活动证据不足，保留为待确认，暂不加入播放清单': ('unverified', '还有 3 个活动证据不足，保留为待确认，暂不加入播放清单'),
    '进度 {0}%（{1:N0}/{2:N0} 秒）': ('progress', '进度 3%（3/3 秒）'),
    '连续 $maxRetry 次无法恢复播放，跳过本讲': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '逐项核对完成：{0}/{1} 讲已判定（耗时 {2} 秒）': ('completion_result_current', '逐项核对完成：3/3 讲已判定（耗时 3 秒）'),
    '重播了 1 分钟、平台进度仍停在 {0}%（没涨）—— 说明这门课重播补时长没用，先跳过这一讲': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '重播没能开始（播放器状态异常），按"已播完"处理': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '重新识别完成：核对到 {0} 讲还没完成（只识别，不播放）': ('message_2', '重新识别完成：核对到 3 讲还没完成（只识别，不播放）'),
    '重新识别模式：只核对每一讲的完成情况，不播放视频': ('message_1', '重新识别模式：只核对每一讲的完成情况，不播放视频'),
    '课堂标签已离开目标讲次，已停止本轮，请在 Edge 核对页面': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '页面在 $TimeoutSec 秒内未就绪：$Url': (None, '原文已说明操作结果或故障原因，无需翻译'),
    '页面显示已完成，本讲结束{0}': ('message_7', '页面显示已完成，本讲结束3'),
    '课堂页面已跳转，正在核对并尝试恢复当前讲次': (None, '原文已说明操作结果或故障原因，无需翻译'),
}

DYNAMIC_EXPRESSIONS = {
    "$r.error": "范围选择器返回的用户可读错误",
    "$msg": "单实例互斥失败提示，包含占用进程信息",
}
