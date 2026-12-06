#!/usr/bin/env python3
"""免憑證讀取 Google Drive 公開資料夾（embeddedfolderview）。

為什麼不用 Drive API：
  Drive API 需要 service_account.json + 該 SA 被加為資料夾檢視者，
  而樹的新圖庫只開了「知道連結的人可檢視」→ 走 embeddedfolderview 就好，
  零憑證、零額度、零維護。

⚠️ 這條路的結構陷阱（實測踩過）：
  1. 子資料夾命名是「MM月DD日」，**沒有年份**
     → 日期一律以【檔名前綴】為準，資料夾名只能當交叉檢查
  2. 同一資料夾內有「同名不同 id」的檔
     → 一定要用 (id, name) 配對清單，不能用 name→id 字典
  3. Drive 裡有 2025 前綴的誤植（實為 2026 年 6 月的重複圖）
     → 由 sync_public_drive.py 做像素比對後自動跳過
"""
import re
import urllib.request

FOLDER_ID = "1ZueFVXNSrcn1VIiSb4J6kc3q1XV_r92Q"

UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/120.0 Safari/537.36")

# 檔名前綴：20261204_xxx.png / 2026-06-15_xxx.png
PREFIX = re.compile(r"^(\d{4})(\d{2})(\d{2})[_-](.+)$")
# 資料夾標籤：06月15日
FOLDER_LABEL = re.compile(r"^(\d{1,2})月(\d{1,2})日$")


def http_get(url, timeout=45):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def list_folder(folder_id):
    """回傳 [(entry_id, title)]。

    ⚠️ 不能回傳 name→id 字典：同一資料夾內有同名不同 id 的檔，字典會覆蓋。
    """
    html = http_get(
        "https://drive.google.com/embeddedfolderview?id=%s#list" % folder_id
    ).decode("utf-8", "ignore")
    pos = [(m.start(), m.group(1)) for m in
           re.finditer(r'id="entry-([A-Za-z0-9_-]{20,})"', html)]
    out = []
    for i, (p, eid) in enumerate(pos):
        end = pos[i + 1][0] if i + 1 < len(pos) else len(html)
        seg = html[p:end]
        tm = re.search(r'flip-entry-title">([^<]{0,200})', seg)
        out.append((eid, tm.group(1).strip() if tm else ""))
    return out


def download_image(file_id):
    """圖片本體免憑證可抓：thumbnail?id=…&sz=w1600（回 PNG 原圖）。"""
    for sz in ("w1600", "s1600", "w800"):
        try:
            b = http_get("https://drive.google.com/thumbnail?id=%s&sz=%s"
                         % (file_id, sz))
            if b and len(b) > 1000:
                return b
        except Exception:
            continue
    return None


def parse_date(filename, folder_label, default_year=None):
    """從檔名前綴取日期；沒前綴才退回資料夾標籤 + default_year。"""
    m = PREFIX.match(filename)
    if m:
        return "%s-%s-%s" % m.group(1, 2, 3), m.group(4), "prefix"
    m = FOLDER_LABEL.match(folder_label or "")
    if m and default_year:
        return "%s-%02d-%02d" % (default_year, int(m.group(1)),
                                  int(m.group(2))), None, "label"
    return None, None, "unknown"
