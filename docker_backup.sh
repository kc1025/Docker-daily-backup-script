#!/bin/sh
# NAS Docker 動態備份（本地 / 雲端共用同一支腳本）
# 用法：
#   ./docker_backup.sh          # 本地模式（預設，備份到 USB）
#   ./docker_backup.sh cloud    # 雲端模式（先本地打包，再寫入雲端掛載點）
# 環境變數可覆寫：BACKUP_DIR、SOURCE_BASE、MAX_DIR_SIZE_MB、RETENTION_DAYS

MODE="${1:-local}"
DATE=$(date +"%Y-%m-%d")
SOURCE_BASE="${SOURCE_BASE:-/volume1/docker}"
MAX_DIR_SIZE_MB="${MAX_DIR_SIZE_MB:-2048}"
RETENTION_DAYS="${RETENTION_DAYS:-30}"
EXCLUDE_DIRS="@eaDir @tmp backup"

case "$MODE" in
  local)
    BACKUP_DIR="${BACKUP_DIR:-/share/USB2/Backup/AS6702T}"
    SUFFIX="backup"
    ;;
  cloud)
    BACKUP_DIR="${BACKUP_DIR:-/volume1/cloud/service/Backup}"
    LOCAL_TMP="${LOCAL_TMP:-/volume1/docker/backup/.cloud_tmp}"
    SUFFIX="cloud-backup"
    if [ ! -d "/volume1/cloud/service" ]; then
      echo "❌ [錯誤] 找不到 /volume1/cloud/service，請確認 Rclone 容器是否已正常掛載！"
      exit 1
    fi
    mkdir -p "$LOCAL_TMP"
    ;;
  *)
    echo "用法: $0 [local|cloud]" >&2
    exit 2
    ;;
esac

[ -d "$SOURCE_BASE" ] || { echo "❌ 找不到來源目錄 $SOURCE_BASE，未執行任何備份" >&2; exit 1; }
mkdir -p "$BACKUP_DIR" || { echo "❌ 無法建立備份目錄 $BACKUP_DIR" >&2; exit 1; }

# 鎖：避免排程重疊或手動重跑同時打包
LOCK_FILE="/tmp/docker_backup_${MODE}.lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    echo "⚠️ 已有另一支 ${MODE} 備份正在執行，本次略過。"
    exit 0
  fi
fi

LOG_FILE="$BACKUP_DIR/backup-${MODE}-${DATE}.log"
FAIL_COUNT=0
OK_COUNT=0

echo "=================================================="
echo "    開始執行 Docker 資料夾動態備份（模式：${MODE}）"
echo "=================================================="

RUNNING_CONTAINERS=$(docker ps -a --format '{{.Names}}' 2>/dev/null || true)
TARGET_CANDIDATES=""

for c in $RUNNING_CONTAINERS; do
  case "$c" in
    rclone-*) folder="rclone" ;;
    *) folder="$c" ;;
  esac
  [ -d "$SOURCE_BASE/$folder" ] && TARGET_CANDIDATES="$TARGET_CANDIDATES $folder"
done

for d in "$SOURCE_BASE"/*; do
  [ -d "$d" ] && TARGET_CANDIDATES="$TARGET_CANDIDATES $(basename "$d")"
done

FINAL_FOLDERS=""
for folder in $TARGET_CANDIDATES; do
  case " $EXCLUDE_DIRS " in *" $folder "*) continue ;; esac
  case " $FINAL_FOLDERS " in *" $folder "*) ;; *) FINAL_FOLDERS="$FINAL_FOLDERS $folder" ;; esac
done

if [ -z "$FINAL_FOLDERS" ]; then
  echo "❌ 來源目錄 $SOURCE_BASE 內沒有可備份的資料夾，未執行任何備份" >&2
  exit 1
fi

echo ">>> 偵測到需備份的實體資料夾清單:"
for f in $FINAL_FOLDERS; do echo "    - $f"; done
echo "--------------------------------------------------"

for folder in $FINAL_FOLDERS; do
  SRC_PATH="$SOURCE_BASE/$folder"
  [ -d "$SRC_PATH" ] || continue

  DIR_SIZE_MB=$(du -sm "$SRC_PATH" 2>/dev/null | awk '{print $1}')
  DIR_SIZE_MB=${DIR_SIZE_MB:-0}

  if [ "$DIR_SIZE_MB" -gt "$MAX_DIR_SIZE_MB" ]; then
    echo "⚠️  [${folder}] 容量過大 (${DIR_SIZE_MB}MB > ${MAX_DIR_SIZE_MB}MB)，自動跳過！"
    echo "Skipped: $SRC_PATH (${DIR_SIZE_MB}MB) exceeds ${MAX_DIR_SIZE_MB}MB on ${DATE}" \
      > "$BACKUP_DIR/${folder}-${SUFFIX}-SKIPPED.txt"
    continue
  fi

  # 同日重跑不覆寫既有備份，改加時間戳
  BACKUP_NAME="${folder}-${SUFFIX}-${DATE}.tar"
  if [ -e "$BACKUP_DIR/$BACKUP_NAME" ]; then
    BACKUP_NAME="${folder}-${SUFFIX}-${DATE}-$(date +"%H%M%S").tar"
  fi

  if [ "$MODE" = "cloud" ]; then
    PACK_FILE="$LOCAL_TMP/$BACKUP_NAME"
  else
    PACK_FILE="$BACKUP_DIR/$BACKUP_NAME"
  fi

  echo ">>> [${folder}] 正在打包備份中 (${DIR_SIZE_MB}MB)..."
  STATUS=0
  nice -n19 tar -cf "$PACK_FILE" -C "$SOURCE_BASE" "$folder" 2>>"$LOG_FILE" || STATUS=$?

  # tar 狀態 1 = 檔案在打包中被變更（多為日誌），視為可用
  if [ "$STATUS" -ne 0 ] && [ "$STATUS" -ne 1 ]; then
    echo "❌ [${folder}] 打包失敗，狀態碼: $STATUS（詳見 $LOG_FILE）"
    rm -f "$PACK_FILE"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    continue
  fi

  if [ "$MODE" = "cloud" ]; then
    SRC_SIZE=$(wc -c < "$PACK_FILE" | tr -d ' ')
    if ! cp "$PACK_FILE" "$BACKUP_DIR/$BACKUP_NAME"; then
      echo "❌ [${folder}] 雲端寫入失敗，暫存檔保留於 $PACK_FILE"
      FAIL_COUNT=$((FAIL_COUNT + 1))
      continue
    fi
    DST_SIZE=$(wc -c < "$BACKUP_DIR/$BACKUP_NAME" | tr -d ' ')
    if [ "$SRC_SIZE" != "$DST_SIZE" ]; then
      echo "❌ [${folder}] 雲端檔案大小不一致（$SRC_SIZE != $DST_SIZE），暫存檔保留"
      FAIL_COUNT=$((FAIL_COUNT + 1))
      continue
    fi
    rm -f "$PACK_FILE"
  fi

  # 校驗碼，方便日後驗證備份完整性
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$BACKUP_DIR" && sha256sum "$BACKUP_NAME" > "${BACKUP_NAME}.sha256") 2>>"$LOG_FILE" || true
  fi

  OK_COUNT=$((OK_COUNT + 1))
  echo "✓  [${folder}] 備份完成：$BACKUP_NAME"
done

# 清理舊備份：僅在近期（7 天內）有成功備份時才清理，避免連續失敗時刪掉最後一份好備份
RECENT_OK=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name "*-${SUFFIX}-*.tar" -mtime -7 2>/dev/null | head -n 1)
if [ -n "$RECENT_OK" ]; then
  echo "清理 ${RETENTION_DAYS} 天前的舊備份..."
  find "$BACKUP_DIR" -maxdepth 1 -type f -name "*-${SUFFIX}-*.tar" -mtime +"$RETENTION_DAYS" -exec rm -f {} \;
  find "$BACKUP_DIR" -maxdepth 1 -type f -name "*-${SUFFIX}-*.tar.sha256" -mtime +"$RETENTION_DAYS" -exec rm -f {} \;
  find "$BACKUP_DIR" -maxdepth 1 -type f -name "*-SKIPPED.txt" -mtime +"$RETENTION_DAYS" -exec rm -f {} \;
else
  echo "⚠️ 近 7 天無成功備份，略過舊備份清理以保留最後一份可用備份。"
fi

echo "=================================================="
echo "    備份結束：成功 ${OK_COUNT} 項，失敗 ${FAIL_COUNT} 項（模式：${MODE}）"
echo "=================================================="

# 全部跳過（例如都超過容量上限）等於沒有備份，必須讓排程器告警
if [ "$OK_COUNT" -eq 0 ]; then
  echo "❌ 本次沒有任何備份成功（成功 0 項），請檢查來源與容量上限設定" >&2
  exit 1
fi
[ "$FAIL_COUNT" -eq 0 ] || exit 1
exit 0
