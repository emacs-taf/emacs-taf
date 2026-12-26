#!/usr/bin/env python3
"""netease_cli — NetEase Cloud Music CLI orchestration layer.

Invoked via scripts/netease-music.sh (thin wrapper) or directly with python3.
Combines scripts/netease-api.mjs (API), scripts/mpv-ctl.mjs (mpv IPC), and
scripts/lib/*.py helpers in a single Python process without inline python3 -c
spawn storms.
"""

from concurrent.futures import ThreadPoolExecutor
import contextlib
import datetime
import glob
import importlib.util
import io
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

SCRIPT_PATH = os.path.realpath(__file__)
SCRIPT_DIR = os.path.dirname(SCRIPT_PATH)
SKILL_DIR = os.path.dirname(SCRIPT_DIR)
SELF_SH = os.path.join(SCRIPT_DIR, "netease-music.sh")
API_SCRIPT = os.path.join(SCRIPT_DIR, "netease-api.mjs")
MPVCTL_SCRIPT = os.path.join(SCRIPT_DIR, "mpv-ctl.mjs")
CDN_SCRIPT = os.path.join(SCRIPT_DIR, "lib", "cdn-url.mjs")
REFRESH_SCRIPT = os.path.join(SCRIPT_DIR, "refresh-urls.sh")

USAGE_TEXT = """netease-music — 网易云音乐：直接调接口播放与控制（不点界面）

用法：netease-music <命令> [参数] [--json] [--quiet]

播放：
  daily [--limit N] [--shuffle]     每日推荐，整列入队开播
  play <关键词|歌曲id|歌单id|歌单链接> [--shuffle] [--limit N]
                                    关键词取最匹配的一首；给歌单/歌手/专辑链接都能放
  play-ids <id,id,...> [--start N]   按输入顺序替换队列，N 从 1 开始（默认 1；单个逗号分隔参数）
  search <关键词> [--limit N]        只看不播：列出搜索结果
  cover <歌曲关键词|id> [--download PATH] [--force]
                                    封面 JSON；可下载至 PATH（最多 10 MB，覆盖需 --force）
  download <关键词|id> [--level 档] [-o 目录] [--force]
                                    把一首歌下到本地：默认从 hires 往下取最高可用档（best）
  downloads                         只看不播：列出本地已下载、文件还在的歌曲
  liked [--shuffle]                 我喜欢的音乐（整列入队）
  liked-ids [--json]                只读喜欢 ID 全表；JSON 为 {count,total,ids:[数字,...]}
  artist <歌手|id> [--limit N]      歌手热门整列入队（默认 50 首）
  album <专辑|id> [--limit N]       专辑整张按顺序入队（搜不到正版先用 albums 拿 id）
  myplaylists [collected|own] [--limit N] [--offset N]
                                    我的歌单（含「我喜欢的音乐」id；collected 只看收藏的）
  albums <歌手|id> [--limit N]      只看不播：列出歌手的专辑（含搜索里搜不到的老专辑）
歌单与榜单：
  playlist <歌单名|id|链接> [--shuffle]  放一张歌单（别人的也行，名字直接写）
  playlists <关键词> [--limit N]    只看不播：搜歌单（含作者、是否已收藏）
  charts [--limit N]                只看不播：列排行榜（飙升榜/新歌榜/…）
  chart <榜名|id> [--shuffle]       放某个榜单（例：chart 飙升榜）
  myalbums / myartists [--limit N]  只看不播：我收藏的专辑 / 歌手
  fm [--limit N] [--shuffle]        私人 FM（没听过的）
  dislike [歌曲id]                  私人 FM 不喜欢；省略 id 用当前歌曲，只上报，不自动切歌
  recent [--limit N]                只看不播：最近播放
  replay [N]                        再放一次最近第 N 首（默认 1）
  podcasts [--recommend] [--limit N]  只看不播：我的播客订阅（--recommend 看推荐的）
  podcast <播客名|id> [--limit N]   放某播客最新 N 期（默认 3）
  episode <节目id>                  放某一期（id 从 podcast 列表里抄）
队列现场：
  queue [--limit N]                 看队列：每首歌名、时长，标出正在放的那首
  jump <N>                          跳到队列第 N 首（从 1 开始）
  add <歌曲|id>                     把一首加到队尾（不动正在放的那首）
  remove <N>                        删除 queue 显示的第 N 首；当前项选下一首，末尾选上一首，删空停止
  clear                             停止并清空队列及本地队列文件（保留快照）
  queues                            看本地的队列快照（每次换队列会自动留一条「上一条」）
  queue-save [名字]                 把当前队列存成命名快照
  queue-load <名字>                 载入某个快照（当前这条会留成「上一条」）
  back                              切回上一条队列（含当时放到哪儿）
控制：
  pause / resume / toggle           暂停 / 继续 / 切换
  next / prev / stop                下一首 / 上一首 / 停止
  volume [0-130]                    不填=读当前音量，填了=设置
  seek <秒|+n|-n>                   跳进度（相对）
  status                            当前播放状态（mpv 真值 + 曲目信息）
  lyric [--all]                     当前这首歌的歌词（默认只显示当前句与下一句）
  like / unlike [--unlike]          喜欢 / 取消喜欢当前这首歌
  shuffle on|off                    随机开关
  repeat off|list|single            关闭 / 整列循环 / 单曲循环（on = list）；status 带 repeat_mode
配置：
  setup [--cookie 值] [--quality 级别]  写配置（不带参数=告诉你登录的两种办法）
  login [--timeout 300] [--refresh 4]  扫码登录（码 5 分钟过期，自动换新；cookie 只存本机）
  login --sms [手机号] [--sms-code <验证码>]  短信验证码登录（推荐，比扫码稳）：发码后跑 login --sms-code <码>；手机号记在本机
  check                             自检：依赖 / 登录态 / mpv / 音质
  watch [--notify]                  只读巡检登录态：正常安静退 0，掉登录报 error=auth；--notify 额外推手机
  help [命令]

输出：首行是人读结论，随后 key=value；读取类命令都带 source=api 与 as_of=<ISO 时刻>（说清数据来自哪个接口、什么时候取的）。
      cover 始终只输出一个 JSON 对象；liked-ids --json 输出完整数字 ID 数组（均不改变队列或登录态）。
旗标：--json 输出 JSON；--quiet 不打印人读结论行；--notify 只在巡检失败时推手机（watch）
分页：列表用 --limit N --offset N；offset 默认 0，跳过 N 条；后端 JSON 的 count 是本页条数，total 是总数。
      适用 daily / playlist / liked / album / artist / albums / chart / search / playlists / myplaylists / charts / myalbums / myartists / recent / podcasts / podcast。
环境变量（或 $NETEASE_MUSIC_STATE_DIR/config.json）：
  NETEASE_MUSIC_STATE_DIR         状态目录（cookie/队列/缓存，默认 ~/.local/state/netease-music）
  NETEASE_MUSIC_COOKIE            登录 cookie（MUSIC_U=…）
  NETEASE_MUSIC_QUALITY           音质：standard/higher/exhigh/lossless/hires（默认 lossless）
  NETEASE_MUSIC_DOWNLOAD_DIR      download 默认保存目录（默认 ~/Music，会被自动创建）
退出码：0 成功；2 用法错；3 缺依赖或未登录；4 找不到歌曲/歌单；5 执行失败"""

HELP_TOPICS = {
    "daily": "daily — 拉今日「每日推荐」整列入队播放；--limit N 只取前 N 首，--shuffle 随机。",
    "play": "play <关键词|id|歌单链接> — 关键词→搜最匹配一首；纯数字→歌曲 id；歌单链接或 playlist:<id>→整张列表。会跳过无版权/VIP 不可播的。",
    "play-ids": "play-ids <id,id,...> [--start N] — id 列表是单个无空格逗号分隔参数，顺序与重复项保留；N 为输入列表的 1 基序号，默认 1。不支持 --shuffle；指定歌曲不可播/详情缺失时报错，旧队列不变；其他无地址项跳过。例：play-ids 1000,1001,1002 --start 2。",
    "search": "search <关键词> [--limit N] — 只列出结果（id / 歌名 / 歌手 / 时长 / 是否需 VIP），不播放。",
    "cover": "cover <歌曲关键词|id> [--download PATH] [--force] — 输出 {id,name,artist,cover}；下载输出 {id,cover,file,bytes}，最多 10 MB（10000000 字节），覆盖需 --force；不改变队列或登录态。",
    "download": "download <关键词|id> [--level 档] [-o 目录] [--force] — 把一首歌下到本地：档位 standard/higher/exhigh/lossless/hires，缺省 best（从 hires 往下取第一个有地址的）；目录优先 -o，其次 config download_dir，默认 ~/Music；重名需 --force；--json 字段 id/name/artist/level/br/file/bytes/at。",
    "downloads": "downloads — 只读：列出本地已下载的歌曲（登记表里文件还在的）；--json 为 {count,total,downloads:[…]}。",
    "liked": "liked — 把「我喜欢的音乐」整列入队播放。",
    "liked-ids": "liked-ids [--json] — 只读喜欢 ID 全表；--json 为 {count,total,ids:[数字,...]}，不分页。歌曲 JSON 有明确布尔 liked 才透传，缺字段时用这张全表按 id 判定。",
    "myplaylists": "myplaylists [collected|own] [--limit N] [--offset N] — 分页列出我的歌单；collected/own 在本页内筛选。",
    "artist": "artist <歌手|id> [--limit N] — 歌手热门整列入队（默认 50 首；也可直接给数字 id，如 6452=周杰伦）。",
    "album": "album <专辑|id> [--limit N] — 专辑整张按顺序入队（默认 200 首）。搜不到正版专辑时先跑 albums <歌手> 拿 id。",
    "albums": "albums <歌手|id> [--limit N] — 只列出这位歌手的专辑（id / 专辑名 / 年份 / 曲目数），不播放。",
    "queue": "queue [--limit N] — 打印队列（mpv 真值）：每首序号、歌名、时长，正在放的那首带 ← 正在放。",
    "jump": "jump <N> — 跳到队列第 N 首（从 1 开始），并回读状态确认。",
    "remove": "remove <N> — 按 queue 显示的 1 基序号删除；删除当前项选下一首，末尾选上一首，删空则停止；保留暂停状态，同步本地队列文件。",
    "clear": "clear — 停止并清空 mpv 和本地队列文件，收掉保活；配置和快照保留，可重复调用。",
    "pause": "pause — 控制播放状态（mpv 真值）。",
    "resume": "resume — 控制播放状态（mpv 真值）。",
    "toggle": "toggle — 控制播放状态（mpv 真值）。",
    "next": "next — 队列上下首。",
    "prev": "prev — 队列上下首。",
    "volume": "volume [0-130] — 不带参数读当前音量，带参数设置。",
    "lyric": "lyric [--all] — 打印当前歌曲歌词；默认只显示当前句与下一句（按播放进度对齐）。",
    "like": "like / unlike — 把当前播放的这首加入/移出「我喜欢的音乐」。",
    "dislike": "dislike [歌曲id] — 提交私人 FM 的 fm/trash；省略 id 用当前歌曲，显式 id 必须是正整数。只上报不喜欢，不自动跳歌或改队列；成功以接口 code=200 为准。",
    "repeat": "repeat off|list|single — 关闭 / 整列循环 / 单曲循环；on 和无参数沿用 list。status 的 repeat_mode 报 off/list/single，原 repeat 布尔字段仍表示整列循环。",
    "setup": "setup [--cookie 值] [--quality 级别] [--dir 目录] — 把 cookie/音质/下载目录写进 config.json；不带参数只打印怎么登录。",
    "login": "login [--timeout 300] [--refresh 4] — 扫码登录；login --sms [手机号] 发验证码，再 login --sms-code <验证码> 完成（推荐，比扫码稳）；手机号记在本机，cookie 只存 config.json。",
    "status": "status — 当前在放什么/进度/音量/队列位置，全部来自 mpv；repeat_mode 为 off/list/single。",
    "check": "check — 只读自检：依赖、登录态、mpv 是否可用、默认音质。",
    "watch": "watch [--notify] — 只读巡检登录态（真发一次账号请求）：正常安静退 0；掉登录报 error=auth 并给重新登录命令，--notify 顺手推手机。挂定时任务用。",
    "playlist": "playlist <歌单名|id|链接> — 放一张歌单，别人的也行（名字直接写：playlist 夜跑）。",
    "playlists": "playlists <关键词> [--limit N] — 只列出搜到的歌单（id / 名字 / 曲目数 / 作者 / 是否已收藏）。",
    "charts": "charts [--limit N] — 只列出排行榜（id / 名字 / 曲目数 / 更新频率）。",
    "chart": "chart <榜名|id> [--limit N] — 放某个榜单整列（例：chart 飙升榜）。",
    "myalbums": "myalbums [--limit N] — 只列出我收藏的专辑 / 歌手（id 可直接喂 album/artist）。",
    "myartists": "myartists [--limit N] — 只列出我收藏的专辑 / 歌手（id 可直接喂 album/artist）。",
    "fm": "fm [--limit N] — 私人 FM（没听过的），整列入队开播。",
    "recent": "recent [--limit N] — 只列出最近播放（一周，含播放次数）。",
    "replay": "replay [N] — 再放一次最近第 N 首（默认 1 = 最近那首）。",
    "podcasts": "podcasts [--recommend] [--limit N] — 只列出我的播客订阅（或推荐的播客）。",
    "podcast": "podcast <播客名|id> [--limit N] — 放某播客最新 N 期（默认 3）。",
    "episode": "episode <节目id> — 放某一期节目（id 从 podcast 输出里抄）。",
    "queues": "queues — 看本地的队列快照：文件、首数、存的时间、来源。",
    "queue-save": "queue-save [名字] — 把当前队列存成命名快照（快照只存歌单列表，地址回放时重取）。",
    "queue-load": "queue-load <名字> — 载入某个快照，回到它当时的位置；当前这条会留成「上一条」。",
    "back": "back — 切回上一条队列（含当时的位置与随机状态）；再 back 一次就切回来。",
    "add": "add <歌曲|id> — 把一首加到当前队列尾部，不动正在放的那首。",
}

PAGED_COMMANDS = frozenset({
    "daily", "playlist", "liked", "album", "artist", "albums", "chart",
    "search", "playlists", "myplaylists", "charts", "myalbums", "myartists",
    "recent", "podcasts", "podcast",
})


def _load_lib(name, filename):
    spec = importlib.util.spec_from_file_location(
        name, os.path.join(SCRIPT_DIR, "lib", filename)
    )
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


downloads_lib = _load_lib("netease_downloads", "downloads.py")
mpv_map_lib = _load_lib("netease_mpv_map", "mpv-map.py")
snapshot_lib = _load_lib("netease_snapshot", "snapshot.py")


def sanitize_proxy_env():
    """Bypass proxy variables for domestic NetEase API and media streams."""
    for key in ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy",
                "ALL_PROXY", "all_proxy"):
        os.environ.pop(key, None)
    base = "music.163.com,.163.com,.126.net,.127.net,localhost,127.0.0.1"
    existing = os.environ.get("NO_PROXY", "")
    merged = f"{base},{existing}" if existing else base
    os.environ["NO_PROXY"] = merged
    os.environ["no_proxy"] = merged


def now_iso():
    return datetime.datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")


def mask_phone(phone):
    if len(phone) >= 8:
        return f"{phone[:3]}****{phone[-4:]}"
    return phone


def die(code, hint, rc=1):
    sys.stderr.write(f"error={code}\nhint={hint}\n")
    sys.exit(rc)


def last_json_line(text):
    for line in reversed(str(text or "").splitlines()):
        stripped = line.strip()
        if not stripped.startswith("{"):
            continue
        try:
            return json.loads(stripped)
        except ValueError:
            continue
    return None


class Context:
    """Mutable CLI state for one invocation."""

    def __init__(self):
        state_root = os.environ.get("XDG_STATE_HOME") or os.path.join(
            os.path.expanduser("~"), ".local", "state"
        )
        self.local_dir = os.environ.get("NETEASE_MUSIC_STATE_DIR") or os.path.join(
            state_root, "netease-music"
        )
        self.cfg_path = os.path.join(self.local_dir, "config.json")
        self.queue_path = os.path.join(self.local_dir, "queue.json")
        self.m3u_path = os.path.join(self.local_dir, "queue.m3u8")
        self.urls_path = os.path.join(self.local_dir, "urls.txt")
        self.urls_at_path = os.path.join(self.local_dir, "urls_at")
        self.songs_path = os.path.join(self.local_dir, "songs.json")
        self.keepalive_pid = os.path.join(self.local_dir, "keepalive.pid")
        self.keepalive_log = os.path.join(self.local_dir, "keepalive.log")
        self.queues_dir = os.path.join(self.local_dir, "queues")

        self.json_out = False
        self.quiet = False
        self.limit = None
        self.offset = 0
        self.start = 1
        self.shuffle = False
        self.notify = False
        self.recommend = False
        self.timeout = 300
        self.refresh = 4
        self.sms_phone = ""
        self.sms_code = ""
        self.sms_request = False
        self.args = []
        self.cookie = ""
        self.quality = "lossless"
        self.skip_snapshot = False
        self.kv_items = []

    def kv(self, key, val):
        self.kv_items.append((key, "" if val is None else str(val)))

    def kv_api_total(self, data):
        if self.json_out and isinstance(data, dict) and "total" in data:
            self.kv("total", data["total"])

    def flush_result(self, head):
        if self.json_out:
            payload = {"ok": True, "conclusion": head, **dict(self.kv_items)}
            print(json.dumps(payload, ensure_ascii=False))
            return
        if not self.quiet:
            print(head)
        for key, val in self.kv_items:
            print(f"{key}={val}")

    def conf_load(self):
        if not os.path.isfile(self.cfg_path):
            return {}
        try:
            with open(self.cfg_path, encoding="utf-8") as fh:
                data = json.load(fh)
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    def conf_get(self, key):
        val = self.conf_load().get(key)
        if val is None:
            return ""
        return val if isinstance(val, str) else str(val)

    def conf_set(self, key, val):
        os.makedirs(self.local_dir, exist_ok=True)
        data = self.conf_load()
        data[key] = val
        with open(self.cfg_path, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, ensure_ascii=False)

    def download_dir(self):
        raw = (
            os.environ.get("NETEASE_MUSIC_DOWNLOAD_DIR")
            or self.conf_get("download_dir")
            or os.path.join(os.path.expanduser("~"), "Music")
        )
        return os.path.expanduser(raw)

    def need_deps(self):
        if not shutil.which("node"):
            die("deps", "缺 node", 3)
        if not os.path.isfile(API_SCRIPT):
            die("deps", f"缺脚本 {API_SCRIPT}", 3)

    # ---------- subprocess bridges ----------

    def api_raw(self, args):
        env = dict(os.environ)
        env["NETEASE_COOKIE"] = self.cookie
        return subprocess.run(
            ["node", API_SCRIPT, *[str(a) for a in args], "--offset", str(self.offset)],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )

    def api_json(self, args):
        proc = self.api_raw(args)
        if proc.returncode != 0:
            err = last_json_line(proc.stderr) or {}
            code = err.get("error") or "external"
            hint = err.get("hint") or "接口调用失败"
            die(code, hint, proc.returncode)
        try:
            return json.loads(proc.stdout)
        except ValueError:
            die("internal", f"接口返回非 JSON：{proc.stdout[:200]}", 5)

    def mpvctl_raw(self, args):
        return subprocess.run(
            ["node", MPVCTL_SCRIPT, *[str(a) for a in args]],
            capture_output=True,
            text=True,
            check=False,
        )

    def mpvctl_json(self, args):
        proc = self.mpvctl_raw(args)
        if proc.returncode != 0:
            if proc.stdout:
                sys.stdout.write(proc.stdout)
            if proc.stderr:
                sys.stderr.write(proc.stderr)
            sys.exit(proc.returncode)
        try:
            return json.loads(proc.stdout)
        except ValueError:
            return {}

    def probe_cdn(self, urls_text, *, all_mode=False, concurrency=16, timeout=2000):
        if not urls_text.strip() or not shutil.which("node"):
            return urls_text, ""
        mode = ["--all"] if all_mode else ["--sample", "1"]
        proc = subprocess.run(
            ["node", CDN_SCRIPT, *mode, "--concurrency", str(concurrency),
             "--timeout", str(timeout)],
            input=urls_text,
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout:
            return proc.stdout, proc.stderr.strip()
        return urls_text, ""

    # ---------- queue & mpv mapping ----------

    def read_queue(self):
        try:
            with open(self.queue_path, encoding="utf-8") as fh:
                return json.load(fh)
        except Exception:
            return {}

    def song_by_id(self, song_id):
        songs = self.read_queue().get("songs") or []
        target = str(song_id)
        for song in songs:
            if str(song.get("id")) == target:
                return song
        return None

    def cur_song(self):
        proc = self.mpvctl_raw(["status"])
        if proc.returncode != 0:
            return None
        try:
            st = json.loads(proc.stdout)
        except ValueError:
            return None
        songs = self.read_queue().get("songs") or []
        urls = mpv_map_lib.load_urls(self.urls_path)
        return mpv_map_lib.resolve(songs, urls, st.get("title"), st.get("path"))

    def cur_id(self):
        song = self.cur_song()
        return str(song["id"]) if song and song.get("id") is not None else ""

    def current_id_or_die(self):
        sid = self.cur_id()
        if not sid:
            die("notfound", "取不到当前歌曲（队列信息丢了），先 play/daily 一下", 4)
        return sid

    def jump_index_of_id(self, song_id):
        playlist = self.mpvctl_json(["playlist"])
        songs = self.read_queue().get("songs") or []
        urls = mpv_map_lib.load_urls(self.urls_path)
        entries = playlist.get("entries") or []
        target = str(song_id)
        for entry in entries:
            sid = (
                mpv_map_lib.id_of_title(entry.get("title"))
                or mpv_map_lib.id_of_url(entry.get("filename"), urls)
            )
            if sid and str(sid) == target:
                return entry.get("index")
        for song in songs:
            if str(song.get("id")) != target:
                continue
            want = f"{song.get('artist') or ''} - {song.get('name') or ''}"
            for entry in entries:
                if (entry.get("title") or "").strip() == want:
                    return entry.get("index")
        return None

    def jump_target(self, raw_n):
        if not raw_n or not raw_n.isdigit():
            die("usage", "jump 需要队列序号（例：netease-music jump 3）", 2)
        idx = int(raw_n) - 1
        songs = self.read_queue().get("songs") or []
        if not (0 <= idx < len(songs)):
            die("notfound", f"队列里没有第 {raw_n} 首（先 queue 看队列）", 4)
        sid = songs[idx]["id"]
        found = self.jump_index_of_id(sid)
        if found is not None:
            return str(found)
        st = self.mpvctl_json(["status"])
        if not st.get("shuffle", False):
            return raw_n
        die(
            "notfound",
            "这首歌在当前 mpv 队列里定位不到（标题是旧格式或地址已刷新），随机播放时不能可靠跳转；先 shuffle off 或重放一次队列",
            4,
        )

    def collect_urls_lines(self, ids):
        lines = []
        dl_data = downloads_lib.load(self.local_dir)
        local_ids = set()
        for sid in ids:
            key = str(sid)
            entry = dl_data.get(key)
            if entry and entry.get("file") and os.path.isfile(entry["file"]):
                lines.append(f"{key}\t{entry.get('level') or 'local'}\t{entry['file']}")
                local_ids.add(key)
        remaining = [str(sid) for sid in ids if str(sid) not in local_ids]
        if remaining:
            data = self.api_json(["url", *remaining, "--level", self.quality])
            for item in data.get("items") or []:
                if item.get("url"):
                    lines.append(f"{item['id']}\t{item.get('level') or ''}\t{item['url']}")
        return lines

    def build_queue(self, songs, start_pos=None):
        os.makedirs(self.local_dir, exist_ok=True)
        stage = tempfile.mkdtemp(prefix=".queue-build.", dir=self.local_dir)
        try:
            with open(os.path.join(stage, "songs.json"), "w", encoding="utf-8") as fh:
                json.dump(songs, fh, ensure_ascii=False)

            url_lines = []
            ids = [str(s["id"]) for s in songs]
            for i in range(0, len(ids), 200):
                url_lines.extend(self.collect_urls_lines(ids[i:i + 200]))

            urls_text = ("\n".join(url_lines) + "\n") if url_lines else ""
            if urls_text:
                fixed, summary = self.probe_cdn(urls_text, all_mode=False)
                urls_text = fixed
                if summary and "fixed=0 dropped=0" not in summary:
                    self.kv("cdn", summary)

            with open(os.path.join(stage, "urls.txt"), "w", encoding="utf-8") as fh:
                fh.write(urls_text)

            urls_map = {}
            levels_map = {}
            for line in urls_text.splitlines():
                line = line.strip()
                if not line:
                    continue
                parts = line.split("\t")
                sid, level, url = (
                    (parts[0], parts[1], parts[2])
                    if len(parts) == 3
                    else (parts[0], "", parts[-1])
                )
                if url:
                    urls_map[sid] = url
                    levels_map[sid] = level

            picked = [dict(s) for s in songs if str(s["id"]) in urls_map]
            computed_start = None
            if start_pos is not None:
                requested = int(start_pos) - 1
                if not (0 <= requested < len(songs)):
                    die("notfound", "--start 指定的序号超出这批歌曲，队列未替换", 4)
                if str(songs[requested]["id"]) not in urls_map:
                    die("notfound", "选中的这首不能播（可能要 VIP 或没有版权），队列未替换", 4)
                computed_start = 1 + sum(
                    str(s["id"]) in urls_map for s in songs[:requested]
                )
            for song in picked:
                song["level"] = levels_map.get(str(song["id"]), "")

            q_obj = {
                "songs": picked,
                "skipped": len(songs) - len(picked),
                "as_of": now_iso(),
                **({"start": computed_start} if computed_start is not None else {}),
            }
            with open(os.path.join(stage, "queue.json"), "w", encoding="utf-8") as fh:
                json.dump(q_obj, fh, ensure_ascii=False, indent=1)
            with open(os.path.join(stage, "queue.m3u8"), "w", encoding="utf-8") as fh:
                fh.write("#EXTM3U\n")
                for song in picked:
                    dur = (song.get("ms") or 0) // 1000
                    fh.write(
                        f"#EXTINF:{dur},[#{song['id']}] {song['artist']} - {song['name']}\n"
                        f"{urls_map[str(song['id'])]}\n"
                    )

            if not self.skip_snapshot:
                self.snap_auto()
            self.keepalive_stop()
            for fname in ("songs.json", "urls.txt", "queue.json", "queue.m3u8"):
                shutil.move(os.path.join(stage, fname), os.path.join(self.local_dir, fname))
            with open(self.urls_at_path, "w", encoding="utf-8") as fh:
                fh.write(f"{int(time.time())}\n")
        finally:
            shutil.rmtree(stage, ignore_errors=True)

    def resolve_start_url(self, song_id):
        dl_data = downloads_lib.load(self.local_dir)
        entry = dl_data.get(str(song_id))
        if entry and entry.get("file") and os.path.isfile(entry["file"]):
            return f"{song_id}\t{entry.get('level') or 'local'}\t{entry['file']}"
        proc = self.api_raw(["url", str(song_id), "--level", self.quality])
        if proc.returncode != 0:
            return ""
        try:
            items = json.loads(proc.stdout).get("items") or []
        except ValueError:
            return ""
        lines = [
            f"{it['id']}\t{it.get('level') or ''}\t{it['url']}"
            for it in items if it.get("url")
        ]
        if not lines:
            return ""
        fixed, _ = self.probe_cdn("\n".join(lines) + "\n", all_mode=True, concurrency=8)
        first = fixed.splitlines()[0] if fixed.strip() else ""
        return first

    def apply_shuffle(self):
        if self.shuffle:
            self.mpvctl_raw(["shuffle", "on"])

    def play_queue(self, index=None, silent=False):
        q = self.read_queue()
        songs = q.get("songs") or []
        if not songs:
            die("notfound", "没有一首能播（可能都要 VIP 或没版权）：换一首/换张专辑，或先 search 看看", 4)
        skipped = q.get("skipped", 0)
        n = len(songs)
        if not silent:
            self.kv("queue", n)
            if skipped:
                self.kv("skipped", f"{skipped}（要 VIP 或没版权）")
        args = ["play", self.m3u_path]
        if index is not None:
            args.extend(["--index", str(index)])
        self.mpvctl_json(args)
        self.announce_queue_start(n, silent=silent)

    def announce_queue_start(self, n, silent=False):
        cur = None
        for _ in range(10):
            cur = self.cur_song()
            if cur:
                break
            time.sleep(0.15)
        if not cur:
            songs = self.read_queue().get("songs") or []
            if songs:
                cur = songs[0]
        if not silent and cur:
            name = cur.get("name", "")
            artist = cur.get("artist", "")
            sid = cur.get("id", "")
            level = cur.get("level") or ""
            self.kv("now_playing", f"{name} - {artist}")
            self.kv("song_id", sid)
            self.kv("quality", level or self.quality)
            if level and level != self.quality:
                self.kv("quality_requested", self.quality)
            self.kv("source", "mpv")
            self.kv("as_of", now_iso())
            self.flush_result(f"开始播放：{name} - {artist}（队列 {n} 首）")
        self.keepalive_start()

    # ---------- keepalive ----------

    def keepalive_stop(self):
        if not os.path.isfile(self.keepalive_pid):
            return
        try:
            with open(self.keepalive_pid, encoding="utf-8") as fh:
                pid_str = fh.read().strip()
            if pid_str.isdigit():
                os.kill(int(pid_str), signal.SIGTERM)
        except OSError:
            pass
        try:
            os.remove(self.keepalive_pid)
        except OSError:
            pass

    def keepalive_start(self):
        self.keepalive_stop()
        os.makedirs(self.local_dir, exist_ok=True)
        with open(self.keepalive_log, "wb") as log_fh:
            proc = subprocess.Popen(
                [REFRESH_SCRIPT],
                stdin=subprocess.DEVNULL,
                stdout=log_fh,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        with open(self.keepalive_pid, "w", encoding="utf-8") as fh:
            fh.write(f"{proc.pid}\n")

    # ---------- snapshots ----------

    def mpv_meta(self):
        proc = self.mpvctl_raw(["status"])
        if proc.returncode != 0:
            return -1, False
        try:
            data = json.loads(proc.stdout)
            return int(data.get("pos", -1)), bool(data.get("shuffle", False))
        except Exception:
            return -1, False

    def snap_save(self, out_path, name, queue_path=None):
        pos, shuf = self.mpv_meta()
        sid = self.cur_id()
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = snapshot_lib.cmd_save(
                queue_path or self.queue_path,
                out_path,
                str(pos),
                "true" if shuf else "false",
                name,
                sid,
            )
        if rc != 0:
            return None
        return buf.getvalue().strip()

    def snap_auto(self):
        if os.path.isfile(self.queue_path) and os.path.getsize(self.queue_path) > 0:
            try:
                self.snap_save(os.path.join(self.queues_dir, "prev.json"), "上一条")
            except Exception:
                pass

    def restore_snapshot(self, snap_path):
        try:
            with open(snap_path, encoding="utf-8") as fh:
                snap = json.load(fh)
        except Exception:
            die("external", f"快照读不了：{snap_path}", 5)
        songs = snap.get("songs") or []
        pos = snap.get("pos", -1)
        shuf = bool(snap.get("shuffle", False))
        sid = snap.get("song_id") or ""
        self.skip_snapshot = True
        self.build_queue(songs)
        self.skip_snapshot = False
        self.mpvctl_json(["shuffle", "on" if shuf else "off"])
        if sid:
            self.play_queue(silent=True)
            idx = self.jump_index_of_id(sid)
            if idx is not None:
                self.mpvctl_json(["jump", str(idx)])
        elif isinstance(pos, int) and pos > 0:
            self.play_queue(index=pos, silent=True)
        else:
            self.play_queue(silent=True)

    # ---------- status ----------

    def emit_status(self, head_override=None):
        st = self.mpvctl_json(["status"])
        q = self.read_queue()
        songs = q.get("songs") or []
        cur = self.cur_song()
        if cur is None:
            pos = st.get("pos", -1)
            if isinstance(pos, int) and 0 <= pos < len(songs):
                cur = songs[pos]
        if cur and st.get("playing"):
            default_head = f"正在播放：{cur['name']} - {cur['artist']}"
        elif cur and st.get("paused"):
            default_head = f"已暂停：{cur['name']} - {cur['artist']}"
        elif st.get("idle"):
            default_head = "没有在放"
        else:
            default_head = "播放中"
        if cur:
            self.kv("title", cur["name"])
            self.kv("artist", cur["artist"])
            self.kv("song_id", cur["id"])
        state = (
            "idle" if st.get("idle")
            else "playing" if st.get("playing")
            else "paused" if st.get("paused")
            else "idle"
        )
        self.kv("state", state)
        if st.get("count"):
            self.kv("queue_pos", f"{st['pos'] + 1}/{st['count']}")
        if st.get("elapsed") is not None:
            self.kv("elapsed", st["elapsed"])
        if st.get("duration") is not None:
            self.kv("duration", st["duration"])
        self.kv("volume", st.get("volume"))
        self.kv("repeat", str(bool(st.get("repeat"))).lower())
        self.kv("shuffle", str(bool(st.get("shuffle"))).lower())
        self.kv("repeat_mode", st.get("repeat_mode"))
        self.kv("source", "mpv")
        if st.get("path"):
            self.kv("path", st["path"])
        self.kv("as_of", now_iso())
        self.flush_result(head_override or default_head)


# ---------- command handlers ----------

def cmd_help(topic=""):
    if topic in HELP_TOPICS:
        print(HELP_TOPICS[topic])
    else:
        print(USAGE_TEXT)
    if topic in PAGED_COMMANDS:
        print("分页：--offset N 从 0 起跳过 N 条，--limit N 最多取 N 条；JSON 的 total 优先用接口总数，缺失时用接口返回的条数。")


def cmd_daily(ctx):
    limit = ctx.limit if ctx.limit is not None else 40
    data = ctx.api_json(["daily", "--limit", str(limit)])
    ctx.kv_api_total(data)
    ctx.build_queue(data.get("songs") or [])
    ctx.apply_shuffle()
    ctx.play_queue()


def cmd_liked(ctx):
    limit = ctx.limit if ctx.limit is not None else 1000
    data = ctx.api_json(["liked", "--limit", str(limit)])
    ctx.kv_api_total(data)
    ctx.build_queue(data.get("songs") or [])
    ctx.apply_shuffle()
    ctx.play_queue()


def cmd_playlist(ctx, target):
    if not target:
        die("usage", "playlist 需要歌单名/id/链接（例：netease-music playlist 夜跑）", 2)
    limit = ctx.limit if ctx.limit is not None else 500
    data = ctx.api_json(["playlist", target, "--limit", str(limit)])
    ctx.kv_api_total(data)
    ctx.build_queue(data.get("songs") or [])
    ctx.apply_shuffle()
    ctx.play_queue()


def cmd_artist(ctx, query):
    if not query:
        die("usage", "artist 需要歌手名或 id（例：netease-music artist 陈粒）", 2)
    limit = ctx.limit if ctx.limit is not None else 50
    data = ctx.api_json(["artist", query, "--limit", str(limit)])
    ctx.kv_api_total(data)
    ctx.build_queue(data.get("songs") or [])
    ctx.apply_shuffle()
    ctx.play_queue()


def cmd_album(ctx, query):
    if not query:
        die("usage", "album 需要专辑名或 id（找 id：netease-music albums <歌手>）", 2)
    limit = ctx.limit if ctx.limit is not None else 200
    data = ctx.api_json(["album", query, "--limit", str(limit)])
    ctx.kv_api_total(data)
    ctx.build_queue(data.get("songs") or [])
    ctx.apply_shuffle()
    ctx.play_queue()


def cmd_albums(ctx, query):
    if not query:
        die("usage", "albums 需要歌手名或 id（例：netease-music albums 周杰伦）", 2)
    limit = ctx.limit if ctx.limit is not None else 60
    data = ctx.api_json(["albums", query, "--limit", str(limit)])
    ctx.kv_api_total(data)
    name = data.get("name", "")
    count = data.get("count", 0)
    ctx.kv("artist", name)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"找到 {count} 张专辑：{name}")
    if not ctx.json_out:
        for album in data.get("albums") or []:
            print("  %-10s %s  (%s, %d 首)" % (
                album["id"], album["name"], album.get("year") or "—", album["size"]
            ))


def cmd_queue(ctx):
    st = ctx.mpvctl_json(["playlist"])
    limit = ctx.limit or 0
    count = st.get("count", 0)
    pos = st.get("pos", -1)
    entries = st.get("entries") or []
    q = ctx.read_queue()
    songs = q.get("songs") or []
    by_id = {str(s["id"]): s for s in songs}
    by_url = {}
    for sid, url in mpv_map_lib.load_urls(ctx.urls_path).items():
        by_url[mpv_map_lib.strip_query(url)] = sid
    if limit:
        entries = entries[:limit]

    def entry_song(entry):
        title = entry.get("title") or ""
        sid = mpv_map_lib.id_of_title(title) or by_url.get(
            mpv_map_lib.strip_query(entry.get("filename") or "")
        )
        if sid and sid in by_id:
            return by_id[sid], mpv_map_lib.display_title(title)
        for song in songs:
            if title.strip() == f"{song.get('artist') or ''} - {song.get('name') or ''}":
                return song, title
        return None, title

    head = (
        f"队列 {count} 首（当前第 {pos + 1} 首）"
        if count
        else "队列是空的（先 play / daily / liked / artist / album）"
    )
    lines = []
    for entry in entries:
        idx = entry["index"] - 1
        song, title = entry_song(entry)
        ms = (
            (song.get("ms") or 0)
            if song
            else (int(entry["duration"]) * 1000 if entry.get("duration") else 0)
        )
        dur = f"  {ms // 60000}:{ms // 1000 % 60:02d}" if ms else ""
        mark = "  ← 正在放" if idx == pos else ""
        lines.append("%4d. %s%s%s" % (entry["index"], title or "(未知)", dur, mark))

    ctx.kv("count", count)
    if pos >= 0:
        ctx.kv("pos", pos + 1)
    ctx.kv("source", "mpv")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(head)
    if not ctx.json_out and lines:
        print("\n".join(lines))


def cmd_play(ctx, arg):
    if not arg:
        die("usage", "play 需要关键词、歌曲 id 或歌单链接", 2)
    if ("music.163.com" in arg and "artist" in arg) or arg.startswith("artist:"):
        cmd_artist(ctx, arg[len("artist:"):] if arg.startswith("artist:") else arg)
        return
    if ("music.163.com" in arg and "album" in arg) or arg.startswith("album:"):
        cmd_album(ctx, arg[len("album:"):] if arg.startswith("album:") else arg)
        return
    if (
        ("music.163.com" in arg and ("playlist" in arg or "toplist" in arg))
        or arg.startswith("playlist:")
        or "list=" in arg
    ):
        cmd_playlist(ctx, arg[len("playlist:"):] if arg.startswith("playlist:") else arg)
        return

    proc = ctx.api_raw(["song", arg])
    if proc.returncode != 0:
        if arg.isdigit():
            cmd_playlist(ctx, arg)
            return
        err = last_json_line(proc.stderr) or {}
        die(err.get("error") or "external", err.get("hint") or "接口调用失败", proc.returncode)

    one = json.loads(proc.stdout)
    song = ctx.api_json(["song", str(one["id"])])
    ctx.build_queue([song])
    ctx.play_queue()


def cmd_play_ids(ctx):
    if len(ctx.args) != 1:
        die("usage", "用法：play-ids <id,id,...> [--start N]", 2)
    if ctx.shuffle:
        die("usage", "play-ids 按输入顺序播放，不支持 --shuffle", 2)
    raw_ids = ctx.args[0]
    ids = [i for i in raw_ids.split(",") if i]
    start_id = ids[ctx.start - 1] if 0 < ctx.start <= len(ids) else ""

    start_line = ""
    if start_id:
        with ThreadPoolExecutor(max_workers=1) as pool:
            fut = pool.submit(ctx.resolve_start_url, start_id)
            data = ctx.api_json(["play-ids", raw_ids, "--start", str(ctx.start)])
            start_line = fut.result()
    else:
        data = ctx.api_json(["play-ids", raw_ids, "--start", str(ctx.start)])

    started = False
    skip_snap = False
    if start_line:
        parts = start_line.split("\t")
        if len(parts) >= 3 and parts[2]:
            ctx.snap_auto()
            ctx.keepalive_stop()
            start_url = parts[2]
            songs_list = data.get("songs") or []
            matched = next((x for x in songs_list if str(x.get("id")) == start_id), {})
            start_title = f"[#{start_id}] {matched.get('artist') or ''} - {matched.get('name') or ''}"
            fd, tmp_m3u = tempfile.mkstemp(prefix="nm_start.", suffix=".m3u")
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    fh.write(f"#EXTM3U\n#EXTINF:-1,{start_title}\n{start_url}\n")
                proc = ctx.mpvctl_raw(["play", tmp_m3u, "--index", "0"])
                started = proc.returncode == 0
            finally:
                try:
                    os.remove(tmp_m3u)
                except OSError:
                    pass
            skip_snap = True

    ctx.skip_snapshot = skip_snap
    ctx.build_queue(data.get("songs") or [], start_pos=ctx.start)
    ctx.skip_snapshot = False
    ctx.mpvctl_json(["shuffle", "off"])

    q = ctx.read_queue()
    index = int(q["start"]) - 1
    total = len(q.get("songs") or [])
    ctx.kv("start", ctx.start)

    if started:
        proc = ctx.mpvctl_raw(["attach", ctx.m3u_path, "--at", str(index)])
        attach_count = 0
        if proc.returncode == 0:
            try:
                attach_count = int(json.loads(proc.stdout).get("playlist") or 0)
            except Exception:
                attach_count = 0
        if attach_count != total:
            started = False

    if started:
        skipped = q.get("skipped", 0)
        ctx.kv("queue", total)
        if skipped:
            ctx.kv("skipped", f"{skipped}（要 VIP 或没版权）")
        ctx.announce_queue_start(total)
    else:
        ctx.play_queue(index=index)


def cmd_remove(ctx):
    if len(ctx.args) != 1 or not ctx.args[0].isdigit() or int(ctx.args[0]) < 1:
        die("usage", "remove 需要队列序号（从 1 开始）", 2)
    n = int(ctx.args[0])
    os.makedirs(ctx.local_dir, exist_ok=True)
    stage = tempfile.mkdtemp(prefix=".queue-edit.", dir=ctx.local_dir)
    try:
        playlist = ctx.mpvctl_json(["playlist"])
        entries = playlist.get("entries") or []
        idx = n - 1
        if not (0 <= idx < len(entries)):
            die("notfound", "队列里没有这个序号", 4)
        queue = ctx.read_queue()
        urls = mpv_map_lib.load_urls(ctx.urls_path)
        songs, m3u_lines, url_lines = [], ["#EXTM3U"], []
        for i, entry in enumerate(entries):
            if i == idx:
                continue
            song = mpv_map_lib.resolve(
                queue.get("songs") or [], urls, entry.get("title"), entry.get("filename")
            )
            if not song or not entry.get("filename"):
                die("notfound", "mpv 条目无法映射到本地歌曲，队列未修改", 4)
            songs.append(song)
            dur = (song.get("ms") or 0) // 1000
            m3u_lines.extend([
                f"#EXTINF:{dur},[#{song['id']}] {song['artist']} - {song['name']}",
                entry["filename"],
            ])
            url_lines.append(f"{song['id']}\t{song.get('level', '')}\t{entry['filename']}")

        queue.update(songs=songs, count=len(songs), as_of=now_iso())
        queue.pop("start", None)
        with open(os.path.join(stage, "queue.json"), "w", encoding="utf-8") as fh:
            json.dump(queue, fh, ensure_ascii=False)
        with open(os.path.join(stage, "songs.json"), "w", encoding="utf-8") as fh:
            json.dump(songs, fh, ensure_ascii=False)
        with open(os.path.join(stage, "queue.m3u8"), "w", encoding="utf-8") as fh:
            fh.write("\n".join(m3u_lines) + "\n")
        with open(os.path.join(stage, "urls.txt"), "w", encoding="utf-8") as fh:
            fh.write(("\n".join(url_lines) + "\n") if url_lines else "")

        result = ctx.mpvctl_json(["remove", str(n)])
        ctx.keepalive_stop()
        for fname in ("queue.json", "queue.m3u8", "songs.json", "urls.txt"):
            shutil.move(os.path.join(stage, fname), os.path.join(ctx.local_dir, fname))
        if int(result.get("count") or 0) > 0:
            ctx.keepalive_start()
        ctx.kv("command", "remove")
        ctx.kv("removed", n)
        ctx.emit_status(f"已移除队列第 {n} 首")
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def cmd_clear(ctx):
    if ctx.args:
        die("usage", "用法：clear", 2)
    ctx.mpvctl_json(["clear"])
    ctx.keepalive_stop()
    for path in (ctx.queue_path, ctx.m3u_path, ctx.songs_path, ctx.urls_path, ctx.urls_at_path):
        try:
            os.remove(path)
        except OSError:
            pass
    ctx.kv("command", "clear")
    ctx.emit_status("已清空队列")


def cmd_search(ctx):
    keyword = ctx.args[0] if ctx.args else ""
    limit = ctx.limit if ctx.limit is not None else 20
    data = ctx.api_json(["search", keyword, "--limit", str(limit)])
    ctx.kv_api_total(data)
    count = data.get("count", 0)
    ctx.kv("count", count)
    ctx.kv("kw", keyword)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"搜到 {count} 条：{keyword}")
    if not ctx.json_out:
        for i, song in enumerate(data.get("songs") or [], 1):
            ms = song.get("ms") or 0
            print("%3d. %s — %s  [%s] %d:%02d%s  id=%s" % (
                i, song["name"], song["artist"], song["album"],
                ms // 60000, ms // 1000 % 60,
                "  VIP" if song.get("vip") else "", song["id"],
            ))


def cmd_myplaylists(ctx, mode):
    limit = ctx.limit if ctx.limit is not None else 100
    data = ctx.api_json(["myplaylists", "--limit", str(limit)])
    ctx.kv_api_total(data)
    playlists = [
        p for p in (data.get("playlists") or [])
        if (mode != "collected" or p.get("sub")) and (mode != "own" or not p.get("sub"))
    ]
    count = len(playlists)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    suffix = f" · {mode}" if mode else ""
    ctx.flush_result(f"我的歌单（{count} 张{suffix}）")
    if not ctx.json_out:
        for p in playlists:
            tag = "  [收藏的]" if p.get("sub") else ""
            print(f"  {p['id']}  {p['name']}（{p['count']} 首）{tag}")


def cmd_like(ctx, unlike=False):
    cur = ctx.cur_song()
    if not cur or not cur.get("id"):
        die("notfound", "取不到当前歌曲（队列信息丢了），先 play/daily 一下", 4)
    sid = str(cur["id"])
    name = cur.get("name", "")
    ctx.api_json(["like", sid, *(["--unlike"] if unlike else [])])
    state = ctx.api_json(["like-state", sid])
    now_liked = bool(state.get("liked"))
    ctx.kv("song_id", sid)
    ctx.kv("title", name)
    ctx.kv("liked", str(now_liked).lower())
    ctx.kv("as_of", now_iso())
    if now_liked:
        ctx.flush_result(f"已加入「我喜欢的音乐」：{name}")
    else:
        ctx.flush_result(f"已移出「我喜欢的音乐」：{name}")


def cmd_liked_ids(ctx):
    if ctx.args:
        die("usage", "用法：liked-ids", 2)
    data = ctx.api_json(["liked-ids"])
    if ctx.json_out:
        print(json.dumps(data, ensure_ascii=False))
        return
    count = data.get("count", 0)
    ids_str = ",".join(str(x) for x in (data.get("ids") or []))
    ctx.kv("count", count)
    ctx.kv("ids", ids_str)
    ctx.kv_api_total(data)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"我喜欢的歌曲 ID（{count} 首）")


def cmd_dislike(ctx):
    if len(ctx.args) > 1:
        die("usage", "用法：dislike [歌曲id]", 2)
    sid = ctx.args[0] if ctx.args else ctx.current_id_or_die()
    ctx.api_json(["dislike", sid])
    ctx.kv("song_id", sid)
    ctx.kv("disliked", "true")
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"已加入私人 FM 不喜欢：{sid}")


def cmd_lyric(ctx, opt=""):
    sid = ctx.current_id_or_die()
    data = ctx.api_json(["lyric", sid, *([opt] if opt else [])])
    lyric = data.get("lyric", "")
    if ctx.json_out:
        ctx.kv("lyric", lyric)
        ctx.kv("song_id", sid)
        ctx.kv("as_of", now_iso())
        ctx.flush_result(f"歌词已取到（id={sid}）")
        return
    if opt == "--all":
        song = ctx.song_by_id(sid) or {}
        name = song.get("name", "")
        ctx.kv("song_id", sid)
        ctx.kv("title", name)
        ctx.kv("source", "api")
        ctx.kv("as_of", now_iso())
        ctx.flush_result(f"歌词：{name}")
        print(lyric)
        return
    st = ctx.mpvctl_json(["status"])
    cur = float(st.get("elapsed") or 0)
    lines = []
    for ln in lyric.splitlines():
        m = re.match(r"\[(\d+):(\d+(?:\.\d+)?)\](.*)", ln)
        if m and m.group(3).strip():
            lines.append((int(m.group(1)) * 60 + float(m.group(2)), m.group(3).strip()))
    lines.sort()
    if not lines:
        print("（纯音乐，没有歌词）")
    else:
        idx = max([k for k, (t, _) in enumerate(lines) if t <= cur] or [0])
        print("当前句：" + lines[idx][1])
        if idx + 1 < len(lines):
            print("下一句：" + lines[idx + 1][1])


def cmd_setup(ctx, extra_args):
    did = ""
    i = 0
    while i < len(extra_args):
        tok = extra_args[i]
        if tok == "--cookie" and i + 1 < len(extra_args):
            ctx.conf_set("cookie", extra_args[i + 1])
            did += " cookie"
            i += 2
        elif tok == "--quality" and i + 1 < len(extra_args):
            ctx.conf_set("quality", extra_args[i + 1])
            did += " quality"
            i += 2
        elif tok == "--dir" and i + 1 < len(extra_args):
            ctx.conf_set("download_dir", extra_args[i + 1])
            did += " download_dir"
            i += 2
        else:
            i += 1
    if not did:
        ctx.kv("config", ctx.cfg_path)
        ctx.kv(
            "how",
            "netease-music login --sms <手机号>（推荐：短信验证码）；或 login 扫码；或 setup --cookie 'MUSIC_U=…' 粘贴浏览器里的登录 cookie",
        )
        ctx.kv("as_of", now_iso())
        ctx.flush_result("netease-music 要登录才能用（每日推荐/我喜欢的/点播 VIP）：跑 netease-music login")
        return
    ctx.kv("saved", did)
    ctx.kv("config", ctx.cfg_path)
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"配置已写入：{did}")


def normalize_phone(raw):
    text = str(raw or "").strip()
    text = re.sub(r"^(?:\+?86|0086)[\s-]*", "", text)
    return re.sub(r"[\s-]+", "", text)


def login_session_path(local_dir):
    return os.path.join(local_dir, "login-session.json")


def login_session_set(local_dir, phone, cookie):
    os.makedirs(local_dir, exist_ok=True)
    path = login_session_path(local_dir)
    payload = json.dumps(
        {"phone": phone, "cookie": cookie or "", "at": int(time.time() * 1000)},
        indent=2,
        ensure_ascii=False,
    )
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(payload)
    os.chmod(path, 0o600)


def login_session_get(local_dir, phone):
    path = login_session_path(local_dir)
    if not os.path.isfile(path):
        return ""
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        return ""
    if (
        isinstance(data, dict)
        and data.get("phone") == phone
        and isinstance(data.get("cookie"), str)
        and (time.time() * 1000 - float(data.get("at") or 0)) <= 15 * 60 * 1000
    ):
        return data["cookie"]
    return ""


def cmd_login(ctx):
    ctx.need_deps()
    if ctx.sms_request:
        phone = normalize_phone(ctx.sms_phone or ctx.conf_get("phone"))
        if not phone:
            die("usage", "短信登录要先给手机号：login --sms <手机号>", 2)
        if ctx.sms_code:
            ctx.cookie = login_session_get(ctx.local_dir, phone)
            res = ctx.api_json(["sms-login", phone, ctx.sms_code])
            cookie = res["cookie"]
            ctx.conf_set("cookie", cookie)
            ctx.cookie = cookie
            ctx.conf_set("phone", phone)
            with contextlib.suppress(OSError):
                os.remove(login_session_path(ctx.local_dir))
            sess = ctx.api_json(["session"])
            ctx.kv("nick", sess.get("nick", ""))
            ctx.kv("uid", sess.get("uid", 0))
            ctx.kv("config", ctx.cfg_path)
            ctx.kv("as_of", now_iso())
            ctx.flush_result(f"登录成功：{sess.get('nick', '')}（cookie 已存 {ctx.cfg_path}）")
        else:
            ctx.cookie = ""
            sent = ctx.api_json(["sms-send", phone])
            login_session_set(ctx.local_dir, phone, sent.get("cookie") or "")
            ctx.conf_set("phone", phone)
            masked = mask_phone(phone)
            ctx.kv("phone", masked)
            ctx.kv("as_of", now_iso())
            ctx.flush_result(
                f"验证码已发到 {masked}：拿到后跑 netease-music login --sms-code <验证码>（手机号已记在本机，换号再 --sms <新号>）"
            )
        return

    for attempt in range(1, ctx.refresh + 1):
        for old in [*glob.glob("/tmp/netease-login-qr-*.png"), "/tmp/netease-login-qr.png"]:
            with contextlib.suppress(OSError):
                os.remove(old)
        if shutil.which("osascript"):
            subprocess.run(
                ["osascript", "-e",
                 'tell application "Preview" to close (every window whose name contains "netease-login-qr")'],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
            )
        ctx.cookie = ""
        qr = ctx.api_json(["qr-start", "/tmp/netease-login-qr.png"])
        key = qr["key"]
        url = qr["url"]
        png = f"/tmp/netease-login-qr-{key[:8]}.png"
        with contextlib.suppress(OSError):
            shutil.copyfile("/tmp/netease-login-qr.png", png)
        opened = False
        if shutil.which("open"):
            proc = subprocess.run(["open", "-a", "Preview", png],
                                  stderr=subprocess.DEVNULL, check=False)
            if proc.returncode != 0:
                proc = subprocess.run(["open", png], stderr=subprocess.DEVNULL, check=False)
            opened = proc.returncode == 0
        if not opened:
            ctx.kv("qr_url", url)
        sys.stderr.write(
            f"第 {attempt}/{ctx.refresh} 张码：{png}（刚弹到最前面）。用网易云 App 右上角「扫一扫」扫它，扫完在手机上点「确认登录」。过期自动换新。\n"
            f'扫了没反应/手机没出确认页？改用短信（更稳）：bash "{SELF_SH}" login --sms <手机号>\n'
        )
        ctx.cookie = qr.get("cookie") or ""
        res = ctx.api_json(["qr-poll", key, "--timeout", str(ctx.timeout)])
        state = res.get("state")
        if state == "ok":
            cookie = res["cookie"]
            ctx.conf_set("cookie", cookie)
            ctx.cookie = cookie
            sess = ctx.api_json(["session"])
            ctx.kv("nick", sess.get("nick", ""))
            ctx.kv("uid", sess.get("uid", 0))
            ctx.kv("config", ctx.cfg_path)
            ctx.kv("as_of", now_iso())
            ctx.flush_result(f"登录成功：{sess.get('nick', '')}（cookie 已存 {ctx.cfg_path}）")
            return
        if state == "expired":
            sys.stderr.write("这张码过期了，自动换一张…（扫了没反应就换短信：login --sms <手机号>）\n")
        elif state in ("risk", "error"):
            die("auth", res.get("message") or f"扫码未通过（state={state}）", 3)
        else:
            die("timeout", "扫码等待超时（未检测到手机确认）；可重跑 login 或改用短信：netease-music login --sms <手机号>", 5)
    die("timeout", f"连着 {ctx.refresh} 张码都没扫成（扫码不稳）：改用短信登录 netease-music login --sms <手机号>", 5)


def detect_audio_ext(path):
    with open(path, "rb") as fh:
        head = fh.read(16)
    if head[:4] == b"fLaC":
        return "flac"
    if head[:3] == b"ID3" or (len(head) > 1 and head[0] == 0xFF and (head[1] & 0xE0) == 0xE0):
        return "mp3"
    if len(head) >= 12 and head[4:8] == b"ftyp":
        return "m4a"
    if head[:4] == b"OggS":
        return "ogg"
    return ""


def cmd_download(ctx, extra_args):
    target = ""
    level = ""
    output = ""
    force = False
    i = 0
    while i < len(extra_args):
        tok = extra_args[i]
        if tok == "--level":
            if i + 1 >= len(extra_args):
                die("usage", "--level 需要档位：standard/higher/exhigh/lossless/hires/best", 2)
            level = extra_args[i + 1]
            i += 2
        elif tok in ("-o", "--output"):
            if i + 1 >= len(extra_args):
                die("usage", "-o 需要目录（例：-o ~/Music/网易云音乐）", 2)
            output = extra_args[i + 1]
            i += 2
        elif tok == "--force":
            force = True
            i += 1
        elif tok.startswith("--level="):
            level = tok[len("--level="):]
            i += 1
        elif tok.startswith("--output="):
            output = tok[len("--output="):]
            i += 1
        elif tok.startswith("-"):
            die("usage", f"download 不认识的参数：{tok}", 2)
        else:
            if target:
                die("usage", "download 只接一首：歌名或歌曲 id", 2)
            target = tok
            i += 1

    if not target:
        die("usage", "download 需要歌名或歌曲 id（例：netease-music download 落叶归根 --level hires）", 2)
    level = level or "best"
    if level not in ("best", "standard", "higher", "exhigh", "lossless", "hires"):
        die("usage", f"未知音质档位：{level}（可用 standard/higher/exhigh/lossless/hires/best）", 2)
    if not shutil.which("curl"):
        die("deps", "缺 curl（下载音频文件要用）", 3)

    one = ctx.api_json(["song", target])
    sid = str(one["id"])
    name = one["name"]
    artist = one["artist"]

    levels = (
        ["hires", "lossless", "exhigh", "higher", "standard"]
        if level == "best"
        else [level]
    )
    url = ""
    got_level = ""
    br = 0
    for lv in levels:
        data = ctx.api_json(["url", sid, "--level", lv])
        item = (data.get("items") or [{}])[0]
        if item.get("url"):
            url = item["url"]
            got_level = item.get("level") or ""
            br = item.get("br") or 0
            break
    if not url:
        die("notfound", f"《{name}》没有可下载地址（没版权或账号权限不够）：先用 search 看看有没有别的版本", 4)

    out_dir = os.path.expanduser(output) if output else ctx.download_dir()
    try:
        os.makedirs(out_dir, exist_ok=True)
    except OSError:
        die("external", f"建不了目录：{out_dir}", 5)

    fname = re.sub(r'[/\\:*?"<>|\n\r\t]+', ",", f"{artist} - {name}").strip() or "song"
    stem = os.path.join(out_dir, fname)
    if not force:
        for ext in ("flac", "mp3", "m4a", "ogg"):
            if os.path.exists(f"{stem}.{ext}"):
                die("conflict", f"已存在：{stem}.{ext}（要覆盖加 --force）", 5)

    tmp = f"{stem}.part.{os.getpid()}"
    proc = subprocess.run(
        ["curl", "-fsSL", "--retry", "2", "--max-time", "900", "-o", tmp, url],
        check=False,
    )
    if proc.returncode != 0:
        try:
            os.remove(tmp)
        except OSError:
            pass
        die("external", "下载失败（直链约 5 分钟过期，重跑一次会重新取地址）", 5)

    ext = detect_audio_ext(tmp)
    if not ext:
        try:
            os.remove(tmp)
        except OSError:
            pass
        die("external", "下载到的不是音频（直链可能已过期）：重跑一次", 5)

    dest = f"{stem}.{ext}"
    try:
        os.replace(tmp, dest)
    except OSError:
        try:
            os.remove(tmp)
        except OSError:
            pass
        die("external", f"写不进 {dest}", 5)

    size = os.path.getsize(dest)
    if size <= 0:
        try:
            os.remove(dest)
        except OSError:
            pass
        die("external", f"下载的文件是空的：{dest}", 5)

    at = now_iso()
    dl_data = downloads_lib.load(ctx.local_dir)
    dl_data[sid] = {
        "id": int(sid),
        "name": name,
        "artist": artist,
        "file": os.path.abspath(dest),
        "level": got_level,
        "br": int(br or 0),
        "bytes": int(size),
        "at": at,
    }
    downloads_lib.save(ctx.local_dir, dl_data)

    mb = f"{size / 1048576:.1f} MB"
    ctx.kv("id", sid)
    ctx.kv("name", name)
    ctx.kv("artist", artist)
    ctx.kv("level", got_level)
    ctx.kv("br", br)
    ctx.kv("file", dest)
    ctx.kv("bytes", size)
    ctx.kv("at", at)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"已下载：{artist} - {name}（{got_level}，{mb}）→ {dest}")


def cmd_downloads(ctx):
    if ctx.args:
        die("usage", "用法：downloads", 2)
    entries = downloads_lib.live_entries(ctx.local_dir)
    payload = {"count": len(entries), "total": len(entries), "downloads": entries}
    if ctx.json_out:
        print(json.dumps(payload, ensure_ascii=False))
        return
    ctx.kv("count", len(entries))
    ctx.kv("source", "local")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"已下载 {len(entries)} 首（本地文件还在的）")
    for entry in entries:
        print("  %-12s %s - %s（%s）" % (
            entry.get("id"), entry.get("artist") or "", entry.get("name") or "",
            entry.get("level") or "",
        ))


def cmd_check(ctx):
    ok = True
    for binary in ("node", "python3", "mpv"):
        if shutil.which(binary):
            ctx.kv(f"bin_{binary}", "ok")
        else:
            ctx.kv(f"bin_{binary}", "missing")
            ok = False
    ctx.kv("quality", ctx.quality)
    ctx.kv("download_dir", ctx.download_dir())
    if ctx.cookie:
        ctx.kv("cookie", f"已配置（{len(ctx.cookie.encode('utf-8'))} 字节）")
    else:
        ctx.kv("cookie", "未配置")
        ok = False
    if shutil.which("node"):
        proc = ctx.api_raw(["session"])
        if proc.returncode == 0 and proc.stdout.strip():
            try:
                sess = json.loads(proc.stdout)
                ctx.kv("logged_in", sess.get("loggedIn", "unknown"))
                ctx.kv("nick", sess.get("nick") or "")
                ctx.kv("uid", sess.get("uid") or 0)
            except ValueError:
                pass
        mpv_ok = ctx.mpvctl_raw(["status"]).returncode == 0
        ctx.kv("mpv", "ok" if mpv_ok else "起不来")
    ctx.kv("as_of", now_iso())
    if not ok:
        ctx.flush_result("自检未全绿（看下面字段）")
        die("deps", "未登录跑 netease-music login；缺依赖用 brew install mpv qrencode", 3)
    ctx.flush_result("netease-music 自检通过：接口与播放器都可用")


def push_login_notice(hint):
    lib = os.environ.get("NETEASE_MUSIC_NOTIFY_LIB", "").strip()
    if not lib or not shutil.which("node") or not os.path.isfile(lib):
        sys.stderr.write("通知：推送入口不可用，跳过手机提醒\n")
        return False
    js = (
        'import { pathToFileURL } from "node:url";\n'
        'const [lib, title, body] = process.argv.slice(1);\n'
        'const { notify } = await import(pathToFileURL(lib).href);\n'
        'const result = notify({ title, body, group: "netease-music" });\n'
        'console.log(JSON.stringify(result));\n'
        'process.exit(result.sent ? 0 : 1);\n'
    )
    proc = subprocess.run(
        [
            "node", "--input-type=module", "-e", js, lib,
            "网易云音乐：需要重新登录",
            f"网易云音乐登录态巡检未通过：{hint}（巡检只读，不动队列与配置。）",
        ],
        capture_output=True, text=True, check=False,
    )
    if proc.returncode == 0:
        sys.stderr.write("notified=yes（已推手机）\n")
        return True
    detail = (proc.stdout + proc.stderr).strip()[:200]
    sys.stderr.write(f"notified=no（{detail}）\n")
    return False


def cmd_watch(ctx):
    ctx.need_deps()
    proc = ctx.api_raw(["session"])
    if proc.returncode != 0 or not proc.stdout.strip():
        err = last_json_line(proc.stderr) or {}
        code = err.get("error") or "external"
        hint = err.get("hint") or f"巡检取不到登录态（退出码 {proc.returncode}）：{proc.stderr[:200]}"
        if ctx.notify:
            push_login_notice(hint)
        rc = 3 if code == "auth" else 2 if code == "usage" else 5
        die(code, hint, rc)
    try:
        sess = json.loads(proc.stdout)
    except ValueError:
        sess = {}
    if not sess.get("loggedIn"):
        hint = f'登录已过期或未登录：跑 bash "{SELF_SH}" login（手机扫码，或 login --sms <手机号>）重新登录'
        if ctx.notify:
            push_login_notice(hint)
        die("auth", hint, 3)
    if ctx.json_out or not ctx.quiet:
        nick = sess.get("nick") or ""
        ctx.kv("logged_in", "true")
        if nick:
            ctx.kv("nick", nick)
        ctx.kv("source", "api")
        ctx.kv("as_of", now_iso())
        ctx.flush_result(f"登录态正常{('：' + nick) if nick else ''}（接口可用）")


def cmd_queues(ctx):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        snapshot_lib.cmd_list(ctx.queues_dir)
    rows = json.loads(buf.getvalue() or "[]")
    count = len(rows)
    ctx.kv("count", count)
    ctx.kv("source", "local")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"本地队列快照（{count} 条）")
    if not ctx.json_out:
        if count == 0:
            print("  （还没有快照；每次放新的音乐会自己留一条「上一条」）")
        else:
            for row in rows:
                tag = "上一条（back 切回）" if row["file"] == "prev.json" else row["name"]
                ts = (row.get("saved_at") or "")[:16].replace("T", " ")
                print(f"  {row['file']}  {row['count']} 首  {ts}  {tag}")


def cmd_queue_save(ctx, name):
    if not (os.path.isfile(ctx.queue_path) and os.path.getsize(ctx.queue_path) > 0):
        die("notfound", "现在没有队列可存", 4)
    fname = re.sub(r"[^\w.\-]+", "_", (name or "").strip(), flags=re.UNICODE)[:40]
    if not fname:
        fname = time.strftime("save-%Y%m%d-%H%M%S")
    out = ctx.snap_save(os.path.join(ctx.queues_dir, f"{fname}.json"), name or fname)
    if not out:
        die("external", "存快照失败", 5)
    cnt = out.split("\t")[1] if "\t" in out else "0"
    ctx.kv("saved", fname)
    ctx.kv("count", cnt)
    ctx.kv("source", "local")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"已存队列快照：{fname}（{cnt} 首）")


def cmd_back(ctx):
    prev_path = os.path.join(ctx.queues_dir, "prev.json")
    if not (os.path.isfile(prev_path) and os.path.getsize(prev_path) > 0):
        die("notfound", "没有上一条可切回（用 queues 看有哪些快照）", 4)
    swap_path = os.path.join(ctx.queues_dir, ".swap.json")
    if os.path.isfile(ctx.queue_path) and os.path.getsize(ctx.queue_path) > 0:
        ctx.snap_save(swap_path, "下一条")
    with open(prev_path, encoding="utf-8") as fh:
        meta = json.load(fh)
    name = meta.get("name") or ""
    count = meta.get("count") or 0
    ctx.kv("back_to", name)
    ctx.kv("count", count)
    ctx.restore_snapshot(prev_path)
    if os.path.isfile(swap_path) and os.path.getsize(swap_path) > 0:
        os.replace(swap_path, prev_path)
    ctx.emit_status(f"已切回上一条：{name}（{count} 首）")


def cmd_queue_load(ctx, name):
    if not name:
        die("usage", "queue-load 需要快照名（用 queues 看有哪些）", 2)
    base = os.path.basename(name)
    cand = os.path.join(ctx.queues_dir, base)
    if not (os.path.isfile(cand) and os.path.getsize(cand) > 0):
        cand = os.path.join(ctx.queues_dir, f"{base}.json")
    if not (os.path.isfile(cand) and os.path.getsize(cand) > 0):
        die("notfound", f"没有这个快照：{name}（queues 看有哪些）", 4)
    try:
        with open(cand, encoding="utf-8") as fh:
            meta = json.load(fh)
    except Exception:
        die("external", f"快照读不了：{cand}", 5)
    count = meta.get("count") or 0
    if os.path.isfile(ctx.queue_path) and os.path.getsize(ctx.queue_path) > 0:
        ctx.snap_save(os.path.join(ctx.queues_dir, "prev.json"), "上一条")
    stem = os.path.splitext(os.path.basename(cand))[0]
    ctx.kv("loaded", stem)
    ctx.kv("count", count)
    ctx.restore_snapshot(cand)
    ctx.emit_status(f"已载入快照：{stem}（{count} 首）")


def cmd_add(ctx, query):
    if not query:
        die("usage", "add 需要歌曲关键词或 id（例：netease-music add 幻听）", 2)
    song = ctx.api_json(["song", query])
    sid = int(song["id"])
    name = song["name"]
    artist = song["artist"]
    ms = int(song.get("ms") or 0)
    if not (
        os.path.isfile(ctx.queue_path) and os.path.getsize(ctx.queue_path) > 0
        and os.path.isfile(ctx.m3u_path) and os.path.getsize(ctx.m3u_path) > 0
    ):
        ctx.build_queue([song])
        ctx.play_queue()
        return
    raw = ctx.api_json(["url", str(sid), "--level", ctx.quality])
    url = ((raw.get("items") or [{}])[0]).get("url") or ""
    if not url:
        die("notfound", f"这首拿不到播放地址（可能要 VIP 或已下架）：{name}", 4)
    q = ctx.read_queue()
    songs = q.get("songs") or []
    if any(s.get("id") == sid for s in songs):
        ctx.kv("added", "no")
        ctx.kv("count", len(songs))
        ctx.kv("source", "local")
        ctx.kv("as_of", now_iso())
        ctx.flush_result(f"没加：{name} - {artist} 已经在队列里（队列 {len(songs)} 首）")
        return
    songs.append({"id": sid, "name": name, "artist": artist, "ms": ms})
    q["songs"] = songs
    q["count"] = len(songs)
    with open(ctx.queue_path, "w", encoding="utf-8") as fh:
        json.dump(q, fh, ensure_ascii=False)
    entry = f"#EXTINF:{ms // 1000},[#{sid}] {artist} - {name}\n{url}\n"
    with open(ctx.m3u_path, "a", encoding="utf-8") as fh:
        fh.write(entry)
    fd, tmp_m3u = tempfile.mkstemp(prefix="nm_add.", suffix=".m3u")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("#EXTM3U\n" + entry)
        ctx.mpvctl_json(["append", tmp_m3u])
    finally:
        try:
            os.remove(tmp_m3u)
        except OSError:
            pass
    ctx.kv("added", f"{name} - {artist}")
    ctx.kv("count", len(songs))
    ctx.emit_status(f"已加到队尾：{name} - {artist}（队列 {len(songs)} 首）")


def cmd_playlists(ctx):
    kw = ctx.args[0] if ctx.args else ""
    if not kw:
        die("usage", "playlists 需要关键词（例：netease-music playlists 夜跑）", 2)
    limit = ctx.limit if ctx.limit is not None else 20
    data = ctx.api_json(["playlists", kw, "--limit", str(limit)])
    ctx.kv_api_total(data)
    count = data.get("count", 0)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"歌单搜索「{kw}」（{count} 张）")
    if not ctx.json_out:
        for p in data.get("playlists") or []:
            tag = "  [已收藏]" if p.get("sub") else ""
            print(f"  {p['id']}  {p['name']}（{p['count']} 首 · {p['creator']}）{tag}")


def cmd_charts(ctx):
    limit = ctx.limit if ctx.limit is not None else 100
    data = ctx.api_json(["charts", "--limit", str(limit)])
    ctx.kv_api_total(data)
    count = data.get("count", 0)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"排行榜（{count} 个）")
    if not ctx.json_out:
        for c in data.get("charts") or []:
            print(f"  {c['id']}  {c['name']}（{c['count']} 首 · {c['freq']}）")


def cmd_chart(ctx, query):
    if not query:
        die("usage", "chart 需要榜单名（例：netease-music chart 飙升榜；全部榜单用 charts）", 2)
    limit = ctx.limit if ctx.limit is not None else 500
    data = ctx.api_json(["chart", query, "--limit", str(limit)])
    ctx.kv_api_total(data)
    ctx.kv("chart", data.get("chart") or "")
    ctx.build_queue(data.get("songs") or [])
    ctx.apply_shuffle()
    ctx.play_queue()


def cmd_myalbums(ctx):
    limit = ctx.limit if ctx.limit is not None else 60
    data = ctx.api_json(["myalbums", "--limit", str(limit)])
    ctx.kv_api_total(data)
    count = data.get("count", 0)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"我收藏的专辑（{count} 张）")
    if not ctx.json_out:
        for a in data.get("albums") or []:
            print(f"  {a['id']}  {a['name']}（{a['size']} 首 · {a['artist']}）")


def cmd_myartists(ctx):
    limit = ctx.limit if ctx.limit is not None else 60
    data = ctx.api_json(["myartists", "--limit", str(limit)])
    ctx.kv_api_total(data)
    count = data.get("count", 0)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"我收藏的歌手（{count} 位）")
    if not ctx.json_out:
        for a in data.get("artists") or []:
            print(f"  {a['id']}  {a['name']}（专辑 {a['albums']} 张）")


def cmd_fm(ctx):
    limit = ctx.limit if ctx.limit is not None else 12
    data = ctx.api_json(["fm", "--limit", str(limit)])
    ctx.build_queue(data.get("songs") or [])
    ctx.apply_shuffle()
    ctx.play_queue()


def cmd_recent(ctx):
    limit = ctx.limit if ctx.limit is not None else 30
    data = ctx.api_json(["recent", "--limit", str(limit)])
    ctx.kv_api_total(data)
    count = data.get("count", 0)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"最近播放（{count} 首）")
    if not ctx.json_out:
        for i, song in enumerate(data.get("songs") or [], 1):
            print("  %2d  %s - %s（播放 %s 次）" % (
                i, song["name"], song["artist"], song.get("plays", "?")
            ))


def cmd_replay(ctx, raw_n):
    n = int(raw_n) if str(raw_n).isdigit() else 1
    data = ctx.api_json(["recent", "--limit", "30"])
    songs = data.get("songs") or []
    idx = n - 1
    if not (0 <= idx < len(songs)):
        die("notfound", f"最近播放里没有第 {raw_n} 首", 4)
    cmd_play(ctx, str(songs[idx]["id"]))


def cmd_podcasts(ctx):
    limit = ctx.limit if ctx.limit is not None else 50
    args = ["podcasts", "--limit", str(limit)]
    if ctx.recommend:
        args.append("--recommend")
    data = ctx.api_json(args)
    ctx.kv_api_total(data)
    count = data.get("count", 0)
    ctx.kv("count", count)
    ctx.kv("source", "api")
    ctx.kv("as_of", now_iso())
    ctx.flush_result(f"我的播客（{count} 个）")
    if not ctx.json_out:
        for p in data.get("podcasts") or []:
            print(f"  {p['id']}  {p['name']}（{p['episodes']} 期 · {p['dj']}）")


def cmd_podcast(ctx, query):
    if not query:
        die("usage", "podcast 需要播客名或 id（例：netease-music podcast 黑水公园 --limit 3）", 2)
    limit = ctx.limit if ctx.limit is not None else 3
    data = ctx.api_json(["podcast", query, "--limit", str(limit)])
    ctx.kv_api_total(data)
    ctx.kv("podcast", data.get("name") or "")
    ctx.build_queue(data.get("songs") or [])
    ctx.play_queue()


def cmd_episode(ctx, query):
    if not query:
        die("usage", "episode 需要节目 id（从 netease-music podcast <播客> 的输出里抄）", 2)
    data = ctx.api_json(["episode", query])
    ctx.kv("episode", data.get("name") or "")
    ctx.build_queue(data.get("songs") or [])
    ctx.play_queue()


def parse_cli(argv):
    ctx = Context()
    cmd = argv[0] if argv else "status"
    if cmd in ("-h", "--help"):
        cmd = "help"
    elif cmd in ("-V", "--version"):
        cmd = "version"
    rest = argv[1:] if argv else []
    i = 0
    while i < len(rest):
        tok = rest[i]
        if tok == "--json":
            ctx.json_out = True
            i += 1
        elif tok in ("--quiet", "-q"):
            ctx.quiet = True
            i += 1
        elif tok == "--limit":
            if i + 1 >= len(rest):
                die("usage", "--limit 需要整数", 2)
            ctx.limit = int(rest[i + 1]) if rest[i + 1].isdigit() else die("usage", "--limit 需要非负整数", 2)
            i += 2
        elif tok == "--offset":
            if i + 1 >= len(rest) or not rest[i + 1].isdigit():
                die("usage", "--offset 需要非负整数", 2)
            ctx.offset = int(rest[i + 1])
            i += 2
        elif tok == "--start":
            if cmd != "play-ids" or i + 1 >= len(rest) or not rest[i + 1].isdigit():
                die("usage", "play-ids --start 需要从 1 开始的序号", 2)
            ctx.start = int(rest[i + 1])
            i += 2
        elif tok == "--shuffle":
            ctx.shuffle = True
            i += 1
        elif tok == "--notify":
            ctx.notify = True
            i += 1
        elif tok == "--recommend":
            ctx.recommend = True
            i += 1
        elif tok == "--timeout":
            if i + 1 >= len(rest) or not rest[i + 1].isdigit():
                die("usage", "--timeout 需要整数", 2)
            ctx.timeout = int(rest[i + 1])
            i += 2
        elif tok == "--refresh":
            if i + 1 >= len(rest) or not rest[i + 1].isdigit():
                die("usage", "--refresh 需要整数", 2)
            ctx.refresh = int(rest[i + 1])
            i += 2
        elif tok == "--sms":
            ctx.sms_request = True
            if i + 1 < len(rest) and not rest[i + 1].startswith("--"):
                ctx.sms_phone = rest[i + 1]
                i += 2
            else:
                i += 1
        elif tok == "--sms-code":
            if i + 1 >= len(rest):
                die("usage", "--sms-code 需要验证码", 2)
            ctx.sms_request = True
            ctx.sms_code = rest[i + 1]
            i += 2
        else:
            ctx.args.append(tok)
            i += 1

    ctx.cookie = (
        os.environ.get("NETEASE_MUSIC_COOKIE")
        or os.environ.get("NETEASE_COOKIE")
        or ctx.conf_get("cookie")
    )
    ctx.quality = (
        os.environ.get("NETEASE_MUSIC_QUALITY")
        or ctx.conf_get("quality")
        or "lossless"
    )
    return cmd, ctx


def dispatch(cmd, ctx):
    first = ctx.args[0] if ctx.args else ""
    if cmd == "version":
        ver = "unknown"
        ver_path = os.path.join(SKILL_DIR, "VERSION")
        if os.path.isfile(ver_path):
            with open(ver_path, encoding="utf-8") as fh:
                ver = fh.read().strip() or "unknown"
        print(f"netease-music {ver}")
        return
    if cmd == "help":
        cmd_help(first)
        return
    if cmd == "setup":
        cmd_setup(ctx, ctx.args)
        return
    if cmd == "login":
        cmd_login(ctx)
        return
    if cmd == "check":
        cmd_check(ctx)
        return
    if cmd == "watch":
        cmd_watch(ctx)
        return
    if cmd == "queues":
        cmd_queues(ctx)
        return
    if cmd == "queue-save":
        cmd_queue_save(ctx, first)
        return

    ctx.need_deps()
    if cmd == "cover":
        proc = ctx.api_raw(["cover", *ctx.args])
        if proc.stdout:
            sys.stdout.write(proc.stdout)
        if proc.stderr:
            sys.stderr.write(proc.stderr)
        sys.exit(proc.returncode)
    if cmd == "daily":
        cmd_daily(ctx)
    elif cmd == "play":
        cmd_play(ctx, first)
    elif cmd == "play-ids":
        cmd_play_ids(ctx)
    elif cmd == "search":
        cmd_search(ctx)
    elif cmd == "download":
        cmd_download(ctx, ctx.args)
    elif cmd == "downloads":
        cmd_downloads(ctx)
    elif cmd == "liked":
        cmd_liked(ctx)
    elif cmd == "liked-ids":
        cmd_liked_ids(ctx)
    elif cmd == "artist":
        cmd_artist(ctx, first)
    elif cmd == "album":
        cmd_album(ctx, first)
    elif cmd == "albums":
        cmd_albums(ctx, first)
    elif cmd == "queue":
        cmd_queue(ctx)
    elif cmd == "remove":
        cmd_remove(ctx)
    elif cmd == "clear":
        cmd_clear(ctx)
    elif cmd == "jump":
        jn = ctx.jump_target(first)
        ctx.mpvctl_json(["jump", jn])
        ctx.kv("command", "jump")
        ctx.kv("jumped", first)
        ctx.emit_status()
    elif cmd == "myplaylists":
        cmd_myplaylists(ctx, first)
    elif cmd == "playlist":
        cmd_playlist(ctx, first)
    elif cmd == "playlists":
        cmd_playlists(ctx)
    elif cmd == "charts":
        cmd_charts(ctx)
    elif cmd == "chart":
        cmd_chart(ctx, first)
    elif cmd == "myalbums":
        cmd_myalbums(ctx)
    elif cmd == "myartists":
        cmd_myartists(ctx)
    elif cmd == "fm":
        cmd_fm(ctx)
    elif cmd == "recent":
        cmd_recent(ctx)
    elif cmd == "replay":
        cmd_replay(ctx, first or "1")
    elif cmd == "podcasts":
        cmd_podcasts(ctx)
    elif cmd == "podcast":
        cmd_podcast(ctx, first)
    elif cmd == "episode":
        cmd_episode(ctx, first)
    elif cmd == "queue-load":
        cmd_queue_load(ctx, first)
    elif cmd == "back":
        cmd_back(ctx)
    elif cmd == "add":
        cmd_add(ctx, first)
    elif cmd in ("pause", "resume", "toggle", "next", "prev", "stop",
                 "seek", "volume", "shuffle", "repeat"):
        if cmd == "repeat" and len(ctx.args) > 1:
            die("usage", "用法：repeat off|list|single（on = list）", 2)
        if cmd in ("seek", "volume", "shuffle", "repeat"):
            ctx.mpvctl_json([cmd, first])
        else:
            ctx.mpvctl_json([cmd])
        if cmd == "stop":
            ctx.keepalive_stop()
        ctx.kv("command", cmd)
        if first:
            ctx.kv("requested_arg", first)
        ctx.emit_status()
    elif cmd == "status":
        ctx.emit_status()
    elif cmd in ("like", "unlike"):
        cmd_like(ctx, unlike=(cmd == "unlike"))
    elif cmd == "dislike":
        cmd_dislike(ctx)
    elif cmd == "lyric":
        cmd_lyric(ctx, first)
    else:
        die("usage", f"未知命令：{cmd}（跑 netease-music help）", 2)


def main(argv=None):
    sanitize_proxy_env()
    cmd, ctx = parse_cli(sys.argv[1:] if argv is None else argv)
    dispatch(cmd, ctx)


if __name__ == "__main__":
    main()
