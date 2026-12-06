#!/bin/bash
# ============================================================
# DataHub 自動更新（伺服器版）
# 2026-11-26 重寫：原本寫死 /home/tree/...（樹的電腦），改成伺服器路徑
# 2026-12-05 改版：圖片實體搬到 GitHub repo，index.html 改為 fetch site-gallery.json
# 2026-12-06 改版：改走【免憑證】embeddedfolderview 路徑
#   - 舊版靠 Google service account（service_account.json）→ VPS 上從來沒有
#     → 每 6 小時都跳過，Drive 上的新圖從未同步（這是「網站圖庫一直是舊的」真正原因）
#   - 現在 Drive 資料夾已設為「知道連結的人可檢視」→ embeddedfolderview 免憑證可讀
#   - 改用 sync_public_drive.py（標準庫 + Pillow），零 service account、零額度
#
# 認證：不需要（Google Drive 公開資料夾）
# 推送：GitHub credential store（repo 外，remote URL 不含 token）
# ============================================================
set -uo pipefail

HUB_DIR="${DATAHUB_DIR:-/home/node/.openclaw/workspace/projects/datahub}"
LOGFILE="/home/node/.openclaw/workspace/log/datahub.log"
STATUSFILE="/home/node/.openclaw/workspace/log/datahub.status"

# ⚠️ Pillow 只有 fubon-collector 的 venv 裡有（系統 python3 沒裝）
PYTHON="${DATAHUB_PYTHON:-/home/node/.openclaw/fubon-collector/venv/bin/python3}"
[ -x "$PYTHON" ] || PYTHON=python3

mkdir -p "$(dirname "$LOGFILE")"
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOGFILE"; }

cd "$HUB_DIR" || { log "❌ 目錄不存在：$HUB_DIR"; exit 1; }

# ════════════════════════════════════════════════════════════
# 步驟 1：從 Google Drive 同步新增圖片（免憑證 + 合併模式）
#
# ⚠️ 2026-12-06 改版：
#   - 改用 sync_public_drive.py，走 embeddedfolderview（免 service account）
#   - 腳本本身已是「合併模式」：既有的 path/thumb 一律保留，只新增 Drive 上多出來的圖
#     （舊版在這裡整份覆寫 gallery.json，會把 path/thumb 清掉 → 圖片連結退回 Drive、
#      縮圖失效，等於把「圖片搬到 GitHub」的成果回退掉）
#   - 內建去重：同日期內 md5 去重 + 同 suffix 像素去重 + 年份誤植守門
# ════════════════════════════════════════════════════════════
log "📁 從 Google Drive 同步新增圖片（免憑證）…"
if ! "$PYTHON" sync_public_drive.py; then
  log "❌ Drive 同步失敗"
  echo "error drive-sync-failed $(date -u +%FT%TZ)" > "$STATUSFILE"
  exit 1
fi

# ════════════════════════════════════════════════════════════
# 步驟 2：確認 gallery.json / site-gallery.json 一致
#
# ⚠️ 2026-12-06：原本這裡會「重新產生」site-gallery.json，但：
#    1. sync_public_drive.py 已經產生過了（內容一致）→ 重跑是多餘
#    2. 更關鍵：site-gallery.json 有 'updated' 時間戳 → 無腦重寫會產生 diff
#       → 每 6 小時都 commit 一個「只有時間戳不同」的 commit → 洗版
#   → 改成「只在內容真的不一致時才補寫」，比對時忽略 updated 欄位。
#
# ⚠️ 2026-12-05 的另一項修正（保留）：不再把 JSON 嵌入 index.html。
#   嵌入區塊（697–4320 行）與 loadGalleryData 函式（4215 行）在檔案裡交錯，
#   且替換字串 `let galleryData = { dates: [] };` 只在第一次嵌入前匹配得到
#   → 2026-10-24 之後嵌入從未生效（網站停更的真正原因）。
#   圖片實體已搬到 GitHub repo（images/<date>/…），網站用相對路徑引用。
# ════════════════════════════════════════════════════════════
log "🧩 檢查 gallery.json / site-gallery.json 一致性…"
"$PYTHON" - << 'PYEOF' || { log "❌ gallery JSON 一致性檢查失敗"; exit 1; }
import json, os, sys, time

def load(p):
    if not os.path.exists(p):
        return None
    with open(p, encoding='utf-8') as fh:
        return json.load(fh)

raw = load('gallery.json')
if raw is None:
    print("❌ gallery.json 不存在")
    raise SystemExit(1)
if isinstance(raw, dict) and 'dates' in raw:
    raw = {d['date']: {'count': d.get('count', 0), 'images': d.get('images', [])}
           for d in raw['dates']}

dates = []
for date in sorted(raw.keys(), reverse=True):
    imgs = []
    for i in raw[date].get('images', []):
        path = i.get('path') or ''
        thumb = i.get('thumb') or path
        if not path:
            # 尚未搬到 GitHub 的圖（Drive 才有）→ 暫用 Drive 連結
            u = i.get('url') or ''
            fid = u.split('/file/d/')[1].split('/')[0] if '/file/d/' in u else ''
            path = ('https://drive.google.com/uc?export=view&id=%s' % fid) if fid else u
            thumb = ('https://drive.google.com/thumbnail?id=%s&sz=s400' % fid) if fid else (i.get('thumbnail') or '')
        imgs.append({'name': i.get('name', ''), 'url': path,
                     'thumbnail': thumb, 'direct_url': path})
    dates.append({'date': date, 'count': len(imgs), 'images': imgs})

new = {'updated': time.strftime('%Y-%m-%d %H:%M:%S'), 'dates': dates}
old = load('site-gallery.json')
if isinstance(old, dict) and isinstance(new, dict):
    o = {k: v for k, v in old.items() if k != 'updated'}
    n = {k: v for k, v in new.items() if k != 'updated'}
    if o == n:
        print("  ✅ 兩份 JSON 一致（%d 個日期 / %d 張）" % (
            len(dates), sum(x['count'] for x in dates)))
        raise SystemExit(0)
json.dump(new, open('site-gallery.json', 'w', encoding='utf-8'), ensure_ascii=False)
print("  ⚠ site-gallery.json 已補寫（%d 個日期 / %d 張）" % (
    len(dates), sum(x['count'] for x in dates)))
PYEOF

# ════════════════════════════════════════════════════════════
# 步驟 3：確認 index.html 已是 fetch 模式（不要嵌入回去）
# ════════════════════════════════════════════════════════════
log "🔍 檢查 index.html 模式…"
"$PYTHON" - << 'PYEOF' || { log "❌ index.html 模式錯誤"; exit 1; }
h = open('index.html', encoding='utf-8').read()
if 'site-gallery.json' not in h:
    print("❌ index.html 未改為 fetch 模式（缺少 site-gallery.json 引用）")
    raise SystemExit(1)
if 'let galleryData = { dates: [] };' in h:
    print("❌ index.html 仍是舊的嵌入模式 → 會覆蓋新版網站")
    raise SystemExit(1)
print("  ✅ index.html 為 fetch 模式，不需嵌入")
PYEOF

# ════════════════════════════════════════════════════════════
# 步驟 4：提交與推送
#
# ⚠️ 2026-12-06 修正：原本只 `git add gallery.json site-gallery.json`
#    → 【新增的圖片實體永遠不會被 commit】→ 圖片下載了但網站看不到。
#    改成 git add -A（images/ 也要進版控；.gitignore 已排除憑證、log、venv）。
# ════════════════════════════════════════════════════════════
git add -A 2>/dev/null
if git diff --cached --quiet; then
  log "ℹ️ 內容無變更，不產生 commit"
  echo "ok nochange $(date -u +%FT%TZ)" > "$STATUSFILE"
  exit 0
fi

git commit -q -m "Auto update: $(date '+%Y-%m-%d %H:%M')" || { log "❌ commit 失敗"; exit 1; }

if git push origin main 2>&1 | tee -a "$LOGFILE"; then
  SHA=$(git rev-parse --short HEAD)
  log "✅ 已推送：$SHA"
  echo "ok $SHA $(date -u +%FT%TZ)" > "$STATUSFILE"
else
  log "❌ push 失敗"
  echo "error push-failed $(date -u +%FT%TZ)" > "$STATUSFILE"
  exit 1
fi
