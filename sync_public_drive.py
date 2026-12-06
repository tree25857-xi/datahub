#!/usr/bin/env python3
"""從公開 Google Drive 資料夾同步新圖片到 GitHub repo（免憑證）。

與 migrate_new_drive_to_repo.py 的差別：這支是 **cron 每次都跑**的增量同步，
不是一次性遷移。所以必須：
  - 便宜：只下載「repo 還沒有的」那些檔
  - 冪等：跑第二次不應該產生任何變更
  - 去重：同日期內 md5 去重 + 同 suffix 像素去重（Drive 有同名不同 id 的檔）
  - 保守：拿不準就不動（寧可少同步，不要動到既有圖）

流程：
  1. 用 embeddedfolderview 列出資料夾樹（免憑證）
  2. 對照 repo 現況，算出「該日期哪些 suffix 還缺」
  3. 只下載缺的 → 產生縮圖 → 寫入 images/<date>/
  4. 更新 gallery.json / site-gallery.json
"""
import collections
import hashlib
import io
import json
import os
import re
import sys

from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from drive_public import (FOLDER_ID, list_folder, download_image, parse_date)

REPO = os.path.dirname(os.path.abspath(__file__))
IMAGES = os.path.join(REPO, "images")
GALLERY = os.path.join(REPO, "gallery.json")
SITE_GALLERY = os.path.join(REPO, "site-gallery.json")
IMG_EXT = (".png", ".jpg", ".jpeg", ".gif", ".webp")
THUMB_W = 480


def md5_bytes(b):
    return hashlib.md5(b).hexdigest()


def make_thumb(blob):
    """縮圖 480px JPEG。⚠️ RGBA 必須轉 RGB，否則存 JPG 會直接爆。"""
    try:
        im = Image.open(io.BytesIO(blob))
        if im.mode != "RGB":
            im = im.convert("RGB")
        w, h = im.size
        if w > THUMB_W:
            im = im.resize((THUMB_W, max(1, int(h * THUMB_W / w))), Image.LANCZOS)
        buf = io.BytesIO()
        im.save(buf, "JPEG", quality=82, optimize=True)
        return buf.getvalue()
    except Exception as e:
        print("      ⚠ 縮圖失敗: %s" % e, file=sys.stderr)
        return None


def repo_suffixes(date):
    """repo 該日期已有的 suffix 集合（去掉日期前綴）。"""
    out = set()
    d = os.path.join(IMAGES, date)
    if not os.path.isdir(d):
        return out
    for f in os.listdir(d):
        if not f.lower().endswith(IMG_EXT):
            continue
        m = re.match(r"^\d{4}-\d{2}-\d{2}[_-](.+)$", f)
        if m:
            out.add(m.group(1))
        elif "_" in f:
            out.add(f.split("_", 1)[1])
    return out


def repo_mtime(date):
    d = os.path.join(IMAGES, date)
    if not os.path.isdir(d):
        return 0.0
    return max((os.path.getmtime(os.path.join(d, f)) for f in os.listdir(d)),
               default=0.0)


def pixels_equal(a, b):
    try:
        ia = Image.open(io.BytesIO(a)).convert("RGB").resize((160, 160))
        ib = Image.open(io.BytesIO(b)).convert("RGB").resize((160, 160))
        pa, pb = list(ia.getdata()), list(ib.getdata())
        d = sum(abs(pa[i][j] - pb[i][j])
                for i in range(160) for j in range(3)) / (160 * 160 * 3)
        return d < 1.0
    except Exception:
        return False


def same_md_other_year(date):
    """repo 中與 date 同月日、但年份不同的日期（Drive 年份誤植的候選）。"""
    m = re.match(r"^(\d{4})-(\d{2})-(\d{2})$", date)
    if not m:
        return []
    mm, dd = m.group(2), m.group(3)
    out = []
    for d in os.listdir(IMAGES):
        if d == date or not os.path.isdir(os.path.join(IMAGES, d)):
            continue
        if d.endswith("-%s-%s" % (mm, dd)):
            out.append(d)
    return out


def repo_file_for(date, suffix):
    """repo 中 images/<date>/ 底下對應 suffix 的檔案路徑。"""
    d = os.path.join(IMAGES, date)
    if not os.path.isdir(d):
        return None
    for f in os.listdir(d):
        if not f.lower().endswith(IMG_EXT):
            continue
        m = re.match(r"^\d{4}-\d{2}-\d{2}[_-](.+)$", f)
        got = m.group(1) if m else (f.split("_", 1)[1] if "_" in f else f)
        if got == suffix:
            return os.path.join(d, f)
    return None


def write_json_if_changed(path, data, ignore_keys=()):
    """只在【內容真的變了】時寫入。

    ⚠️ site-gallery.json 有 'updated' 時間戳欄位 → 若無腦寫入，
       每 6 小時 cron 都會產生 diff → 每 6 小時都 commit 一個「只有時間戳不同」的 commit。
       所以比對時要忽略 updated 欄位。
    """
    if os.path.exists(path):
        try:
            old = json.load(open(path, encoding="utf-8"))
        except Exception:
            old = None
        if isinstance(old, dict) and isinstance(data, dict):
            o = {k: v for k, v in old.items() if k not in ignore_keys}
            n = {k: v for k, v in data.items() if k not in ignore_keys}
            if o == n:
                return False
    json.dump(data, open(path, "w", encoding="utf-8"), ensure_ascii=False)
    return True


def main():
    dry = "--dry-run" in sys.argv

    print("📁 讀取 Drive 公開資料夾（免憑證）…")
    try:
        folders = list_folder(FOLDER_ID)
    except Exception as e:
        print("❌ Drive 讀取失敗: %s" % e)
        return 2
    if not folders:
        print("❌ 取不到資料夾清單（共用權限是否已開？）")
        return 2
    print("   資料夾 %d 個" % len(folders))

    # ── 列出樹 + 以檔名前綴定日期 ──────────────────────────────
    # ⚠️ 用 (id, name) 配對，不能用 name→id 字典（同名不同 id 會被覆蓋）
    tree = []
    for fid, label in folders:
        try:
            subs = list_folder(fid)
        except Exception as e:
            print("   ⚠ %s 讀取失敗: %s" % (label, e))
            continue
        tree.append((label, [(eid, nm) for eid, nm in subs]))

    by_date = collections.defaultdict(list)
    for label, files in tree:
        for eid, fname in files:
            date, suffix, how = parse_date(fname, label)
            if not date:
                continue
            by_date[date].append({"name": fname, "id": eid,
                                  "suffix": suffix, "date": date})

    print("   前綴分組: %d 個日期 / %d 張" % (
        len(by_date), sum(len(v) for v in by_date.values())))

    # ── 算出要補什麼 ──────────────────────────────────────────
    todo = collections.defaultdict(list)
    for date, items in sorted(by_date.items()):
        have = repo_suffixes(date)
        if not have:
            todo[date] = list(items)
            continue
        # 已有部分：只補缺的 suffix
        missing = [it for it in items if it["suffix"] not in have]
        if missing:
            todo[date] = missing

    n_need = sum(len(v) for v in todo.values())
    print()
    print("🆕 需新增: %d 個日期 / %d 張" % (len(todo), n_need))
    for d in sorted(todo):
        print("   %s: %s" % (d, [i["suffix"] for i in todo[d]]))

    if dry:
        print("\n(dry-run，未寫入)")
        return 0
    if not n_need:
        print("\n✅ 無新增，repo 已是最新")
        return 0

    # ── 年份誤植守門 ────────────────────────────────────────────
    # Drive 裡有 2025 前綴但實為 2026 年 6 月的重複圖（實測 2025-06-12 /
    # 2025-06-15 與 repo 的 2026 同月日像素完全相同）。
    # 若不擋 → 網站會多出兩個假的 2025 年日期。
    for date in sorted(list(todo.keys())):
        cands = same_md_other_year(date)
        if not cands:
            continue
        probe = todo[date][0]
        blob = download_image(probe["id"])
        if not blob:
            continue
        for cand in cands:
            rp = repo_file_for(cand, probe["suffix"])
            if not rp:
                continue
            try:
                same = pixels_equal(blob, open(rp, "rb").read())
            except Exception:
                same = False
            if same:
                print("   ⚠ %s 為年份誤植（與 %s 像素相同）→ 跳過" % (
                    date, cand))
                todo.pop(date, None)
                break

    # ── 下載 + 去重 + 寫入 ─────────────────────────────────────
    written = 0
    thumbs = 0
    skipped_dup = 0
    for date in sorted(todo):
        items = todo[date]
        dd = os.path.join(IMAGES, date)
        td = os.path.join(dd, "thumb")
        os.makedirs(td, exist_ok=True)
        seen_md5 = {}
        seen_suffix = {}
        for it in items:
            blob = download_image(it["id"])
            if not blob:
                print("   ⚠ %s/%s 下載失敗" % (date, it["name"]))
                continue
            m = md5_bytes(blob)
            # 同日期內 md5 去重
            if m in seen_md5:
                skipped_dup += 1
                continue
            seen_md5[m] = it
            # 同日期內同 suffix 像素去重（Drive 有同名不同 id 的檔）
            prev = seen_suffix.get(it["suffix"])
            if prev is not None:
                if pixels_equal(blob, prev):
                    skipped_dup += 1
                    continue
                # 真的不同圖 → 加 id 短碼消歧
                stem, _, ext = it["suffix"].rpartition(".")
                it = dict(it)
                it["suffix"] = "%s_%s.%s" % (stem, it["id"][:6], ext)
            seen_suffix[it["suffix"]] = blob

            fname = "%s_%s" % (date, it["suffix"])
            with open(os.path.join(dd, fname), "wb") as fh:
                fh.write(blob)
            written += 1
            tb = make_thumb(blob)
            if tb:
                with open(os.path.join(td, fname.rsplit(".", 1)[0] + ".jpg"),
                          "wb") as fh:
                    fh.write(tb)
                thumbs += 1
        print("   ✅ %s: 寫入完成" % date)

    print()
    print("實體寫入 %d 張 / 縮圖 %d 張 / 去重跳過 %d 張" % (
        written, thumbs, skipped_dup))

    # ── 更新 gallery.json ──────────────────────────────────────
    gal = json.load(open(GALLERY, encoding="utf-8"))
    if isinstance(gal, dict) and "dates" in gal:
        gal = {x["date"]: {"count": x.get("count", 0),
                           "images": x.get("images", [])}
               for x in gal["dates"]}

    for date in sorted(todo):
        d = os.path.join(IMAGES, date)
        if not os.path.isdir(d):
            continue
        entry = gal.setdefault(date, {"count": 0, "images": []})
        have = {i.get("name") for i in entry.get("images", [])}
        for f in sorted(os.listdir(d)):
            if not f.lower().endswith(IMG_EXT):
                continue
            if f in have:
                continue
            stem = f.rsplit(".", 1)[0]
            entry.setdefault("images", []).append({
                "name": f,
                "id": "",
                "mimeType": "image/png",
                "created": "",
                "url": "",
                "thumbnail": "",
                "path": "images/%s/%s" % (date, f),
                "thumb": "images/%s/thumb/%s.jpg" % (date, stem),
            })
        entry["count"] = len(entry["images"])

    ch1 = write_json_if_changed(GALLERY, gal)
    print("✅ gallery.json：%d 個日期%s" % (
        len(gal), "" if ch1 else "（無變更，未寫入）"))

    # ── 更新 site-gallery.json ──────────────────────────────────
    dates = []
    for date in sorted(gal.keys(), reverse=True):
        imgs = []
        for i in gal[date].get("images", []):
            path = i.get("path") or ""
            thumb = i.get("thumb") or path
            if not path:
                u = i.get("url") or ""
                fid = u.split("/file/d/")[1].split("/")[0] if "/file/d/" in u else ""
                path = ("https://drive.google.com/uc?export=view&id=%s" % fid) if fid else u
                thumb = ("https://drive.google.com/thumbnail?id=%s&sz=s400" % fid) if fid else (i.get("thumbnail") or "")
            imgs.append({"name": i.get("name", ""), "url": path,
                         "thumbnail": thumb, "direct_url": path})
        dates.append({"date": date, "count": len(imgs), "images": imgs})

    import time
    payload = {"updated": time.strftime("%Y-%m-%d %H:%M:%S"), "dates": dates}
    ch2 = write_json_if_changed(SITE_GALLERY, payload, ignore_keys=("updated",))
    print("✅ site-gallery.json：%d 個日期 / %d 張%s" % (
        len(dates), sum(x["count"] for x in dates),
        "" if ch2 else "（無變更，未寫入）"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
