#!/bin/bash
# ============================================================
# DataHub 自動更新（伺服器版）
# 2026-11-26 重寫：原本寫死 /home/tree/...（樹的電腦），改成伺服器路徑
#
# 認證：Google service account（service_account.json，已在 .gitignore）
# 推���：GitHub credential store（repo 外，remote URL 不含 token）
# ============================================================
set -uo pipefail

HUB_DIR="/home/node/.openclaw/workspace/projects/datahub"
LOGFILE="/home/node/.openclaw/workspace/log/datahub.log"
STATUSFILE="/home/node/.openclaw/workspace/log/datahub.status"

mkdir -p "$(dirname "$LOGFILE")"
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOGFILE"; }

cd "$HUB_DIR" || { log "❌ 目錄不存在：$HUB_DIR"; exit 1; }

# ── 憑證前置檢查 ──
# ⚠️ 缺 service_account.json 是「長期待辦」不是「突發故障」→ 記錄狀態後 exit 0，
#    否則每 6 小時失敗一次，累積 10 次 OpenClaw 會自動停用這個 job。
#    告警交給 scripts/news-site-watch.sh 單一路徑處理。
if [ ! -f "service_account.json" ]; then
  log "⏭️ 缺少 service_account.json → 略過（告警由 news-site-watch.sh 處理）"
  echo "skip missing-credentials $(date -u +%FT%TZ)" > "$STATUSFILE"
  exit 0
fi

log "📁 更新 gallery.json（Google Drive）…"
python3 - << 'PYEOF' || { echo "❌ gallery.json 更新失敗" >&2; exit 1; }
import sys, json
sys.path.insert(0, '.')
from gallery import list_date_folders, list_images_in_folder

folders = list_date_folders()
if not folders:
    print("❌ 無法取得資料夾列表（憑證無效或 Drive 無回應）")
    sys.exit(1)

gallery_data = {}
for folder in folders:
    date = folder['date']
    images = list_images_in_folder(folder['id'])
    gallery_data[date] = {
        'count': len(images),
        'images': [{'name': i['name'], 'url': i['url'], 'thumbnail': i['thumbnail']} for i in images]
    }
    print(f"  📁 {date}: {len(images)} 張圖片")

with open('gallery.json', 'w', encoding='utf-8') as f:
    json.dump(gallery_data, f, ensure_ascii=False, indent=2)
print(f"✅ gallery.json 已更新（{len(gallery_data)} 個日期）")
PYEOF

# ⚠️ 2026-12-05 修正：不再嵌入 JSON 到 index.html。
#   原因：嵌入區塊（697–4320 行）與 loadGalleryData 函式（4215 行）在檔案裡交錯，
#   且替換字串 `let galleryData = { dates: [] };` 只在第一次嵌入前匹配得到
#   → 2026-10-24 之後嵌入從未生效（網站停更的真正原因）。
#   現改為：index.html 用 fetch('site-gallery.json') 載入，gallery.json 保持
#   「日期為 key 的 dict」格式（path/thumb 欄位必須保留，否則圖片路徑會消失）。
log "🧩 產生 site-gallery.json…"
python3 - << 'PYEOF2'
import json, time, sys
sys.path.insert(0, '/opt/xi/datahub-admin')
from pathlib import Path
REPO = Path('/opt/xi/datahub-work')
raw = json.loads((REPO / 'gallery.json').read_text(encoding='utf-8'))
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
            u = i.get('url') or ''
            fid = u.split('/file/d/')[1].split('/')[0] if '/file/d/' in u else ''
            path = ('https://drive.google.com/uc?export=view&id=%s' % fid) if fid else u
            thumb = ('https://drive.google.com/thumbnail?id=%s&sz=s400' % fid) if fid else (i.get('thumbnail') or '')
        imgs.append({'name': i.get('name',''),'url':path,'thumbnail':thumb,'direct_url':path})
    dates.append({'date': date, 'count': len(imgs), 'images': imgs})
(REPO / 'site-gallery.json').write_text(json.dumps({'updated': time.strftime('%Y-%m-%d %H:%M:%S'), 'dates': dates}, ensure_ascii=False), encoding='utf-8')
print('  ✅ site-gallery.json: %d 個日期 / %d 張圖片' % (len(dates), sum(d['count'] for d in dates)))
PYEOF2

log "🧩 嵌入 index.html…"
python3 - << 'PYEOF' || { echo "❌ index.html 檢查失敗" >&2; exit 1; }
from pathlib import Path
h = Path('/opt/xi/datahub-work/index.html').read_text(encoding='utf-8')
assert 'site-gallery.json' in h, 'index.html 尚未改為 fetch site-gallery.json'
print('✅ index.html 已是 fetch 模式（不需嵌入）')
PYEOF
PYEOF

git add gallery.json index.html 2>/dev/null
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
