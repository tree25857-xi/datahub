#!/bin/bash
# ============================================================
# DataHub 自動更新（伺服器版）
# 2026-11-26 重寫：原本寫死 /home/tree/...（樹的電腦），改成伺服器路徑
# 2026-12-05 改版：圖片實體搬到 GitHub repo，index.html 改為 fetch site-gallery.json
#
# 認證：Google service account（service_account.json，已在 .gitignore）
# 推送：GitHub credential store（repo 外，remote URL 不含 token）
# ============================================================
set -uo pipefail

HUB_DIR="${DATAHUB_DIR:-/home/node/.openclaw/workspace/projects/datahub}"
LOGFILE="/home/node/.openclaw/workspace/log/datahub.log"
STATUSFILE="/home/node/.openclaw/workspace/log/datahub.status"

mkdir -p "$(dirname "$LOGFILE")"
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOGFILE"; }

cd "$HUB_DIR" || { log "❌ 目錄不存在：$HUB_DIR"; exit 1; }

# ── 憑證前置檢查 ──
# ⚠️ 缺 service_account.json 不是「突發故障」→ 記錄狀態後 exit 0，
#    否則每 6 小時失敗一次，累積 10 次 OpenClaw 會自動停用這個 job。
#    告警交給 scripts/news-site-watch.sh 單一路徑處理。
if [ ! -f "service_account.json" ]; then
  log "⏭️ 缺少 service_account.json → 略過（圖片已全在 GitHub repo，無需 Drive）"
  echo "skip missing-credentials $(date -u +%FT%TZ)" > "$STATUSFILE"
  exit 0
fi

# ════════════════════════════════════════════════════════════
# 步驟 1：從 Google Drive 抓新增圖片【合併模式】
#
# ⚠️ 2026-12-05 重要修正：舊版會【整份覆寫】gallery.json，
#    把每張圖的 path / thumb 欄位清掉 → 圖片連結退回 Google Drive、
#    縮圖失效，等於把「圖片搬到 GitHub」的成果回退掉。
#    現在改成【合併】：既有的 path/thumb 一律保留，只新增 Drive 上多出來的圖。
# ════════════════════════════════════════════════════════════
log "📁 從 Google Drive 抓新增圖片（合併模式）…"
python3 - << 'PYEOF' || { echo "❌ Drive 抓取失敗" >&2; exit 1; }
import json, os, sys, time
sys.path.insert(0, '.')
from gallery import list_date_folders, list_images_in_folder

if not os.path.exists('gallery.json'):
    json.dump({}, open('gallery.json', 'w', encoding='utf-8'), ensure_ascii=False, indent=2)

raw = json.load(open('gallery.json', encoding='utf-8'))
# 相容兩種格式（dict / dates 陣列）
if isinstance(raw, dict) and 'dates' in raw:
    conv = {}
    for d in raw['dates']:
        conv[d['date']] = {'count': d.get('count', 0), 'images': d.get('images', [])}
    raw = conv
if not isinstance(raw, dict):
    raw = {}

folders = list_date_folders()
if not folders:
    print("❌ 無法取得資料夾列表（憑證無效或 Drive 無回應）")
    sys.exit(1)

added = 0
for folder in folders:
    date = folder['date']
    entry = raw.setdefault(date, {'count': 0, 'images': []})
    have = {i.get('name') for i in entry.get('images', [])}
    for img in list_images_in_folder(folder['id']):
        if img['name'] in have:
            continue   # 已存在 → 保留原有的 path/thumb（不覆寫！）
        entry.setdefault('images', []).append({
            'name': img['name'],
            'id': img.get('id', ''),
            'mimeType': img.get('mimeType', ''),
            'created': img.get('created', ''),
            'url': img.get('url', ''),
            'thumbnail': img.get('thumbnail', ''),
        })
        added += 1
    entry['count'] = len(entry['images'])

json.dump(raw, open('gallery.json', 'w', encoding='utf-8'), ensure_ascii=False, indent=2)
print(f"  Drive 合併完成：新增 {added} 張（既有圖片的 path/thumb 全部保留）")
PYEOF

# ════════════════════════════════════════════════════════════
# 步驟 2：產生 site-gallery.json（網站 fetch 用）
#
# ⚠️ 2026-12-05 修正：不再把 JSON 嵌入 index.html。
#   原因：嵌入區塊（697–4320 行）與 loadGalleryData 函式（4215 行）在檔案裡交錯，
#   且替換字串 `let galleryData = { dates: [] };` 只在第一次嵌入前匹配得到
#   → 2026-10-24 之後嵌入從未生效（網站停更的真正原因）。
#   圖片實體已搬到 GitHub repo（images/<date>/…），網站用相對路徑引用。
# ════════════════════════════════════════════════════════════
log "🧩 產生 site-gallery.json…"
python3 - << 'PYEOF' || { echo "❌ site-gallery.json 產生失敗" >&2; exit 1; }
import json, time
raw = json.load(open('gallery.json', encoding='utf-8'))
if isinstance(raw, dict) and 'dates' in raw:
    conv = {}
    for d in raw['dates']:
        conv[d['date']] = {'count': d.get('count', 0), 'images': d.get('images', [])}
    raw = conv
dates = []
for date in sorted(raw.keys(), reverse=True):
    imgs = []
    for i in (raw[date].get('images') or []):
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
json.dump({'updated': time.strftime('%Y-%m-%d %H:%M:%S'), 'dates': dates},
          open('site-gallery.json', 'w', encoding='utf-8'), ensure_ascii=False)
print(f"  ✅ site-gallery.json：{len(dates)} 個日期 / {sum(d['count'] for d in dates)} 張圖片")
PYEOF

# ════════════════════════════════════════════════════════════
# 步驟 3：確認 index.html 已是 fetch 模式（不要嵌入回去）
# ════════════════════════════════════════════════════════════
log "🔍 檢查 index.html 模式…"
python3 - << 'PYEOF' || { echo "❌ index.html 模式錯誤" >&2; exit 1; }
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
# ════════════════════════════════════════════════════════════
git add gallery.json site-gallery.json 2>/dev/null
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
