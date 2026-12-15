#!/bin/bash
# =============================================================================
# SamFWDumper - Automated Samsung Firmware Extraction
# Copyright (C) 2026 Xiatsuma
# Licensed under PolyForm Noncommercial License 1.0.0
# https://polyformproject.org/licenses/noncommercial/1.0.0
#
# You may NOT use this file except in compliance with the License.
# Commercial use, removal of this header, or distribution without attribution
# is strictly prohibited. For permissions: https://github.com/Xiatsuma
# =============================================================================
set -e

echo "═══════════════════════════════════════"
echo "   Universal Samsung Firmware Extractor"
echo "═══════════════════════════════════════"

URL="$1"
COMPRESSION_LEVEL="${2:-6}"
SELECTED_PARTITIONS="$3"

# Set by the workflow
UNPACK_SUPER="${UNPACK_SUPER:-false}"
FW_SOURCE="${FW_SOURCE:-samfw link}"     # 'samfw link' or 'samloader'
FW_MODEL="${FW_MODEL:-}"
FW_CSC="${FW_CSC:-}"
FW_IMEI="${FW_IMEI:-}"

case "$FW_SOURCE" in
  samloader)
    [ -z "$FW_MODEL" ] && { echo "❌ No model"; exit 1; }
    [ -z "$FW_CSC" ]   && { echo "❌ No CSC"; exit 1; }
    [ -z "$FW_IMEI" ]  && { echo "❌ No IMEI/serial"; exit 1; }
    echo "::add-mask::$FW_IMEI"
    ;;
  samfirm*|samloader-bin*)
    [ -z "$FW_MODEL" ] && { echo "❌ No model"; exit 1; }
    [ -z "$FW_CSC" ]   && { echo "❌ No CSC"; exit 1; }
    ;;
  *)
    [ -z "$URL" ] && { echo "❌ No URL"; exit 1; }
    ;;
esac

if [ -z "$SELECTED_PARTITIONS" ] && [ "$UNPACK_SUPER" != "true" ]; then
  echo "❌ No partitions selected"; exit 1
fi

case "$COMPRESSION_LEVEL" in
  0) XZ_FLAGS="-0" ;;
  3) XZ_FLAGS="-3" ;;
  6) XZ_FLAGS="-6" ;;
  9) XZ_FLAGS="-9" ;;
  *) XZ_FLAGS="-6" ;;
esac

echo "Source: $FW_SOURCE"
[ -n "$FW_MODEL" ] && echo "Device: $FW_MODEL / $FW_CSC"
echo "Compression level: $COMPRESSION_LEVEL"
echo "Partitions to extract: ${SELECTED_PARTITIONS:-<none>}"
echo "Unpack super: $UNPACK_SUPER"

chmod +x tools/android-tools/* tools/erofs-utils/* 2>/dev/null || true

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
SUPER_PARTS="system system_ext product vendor vendor_dlkm system_dlkm odm odm_dlkm"

is_super_part() {
  local P="$1" SP
  for SP in $SUPER_PARTS; do [ "$P" = "$SP" ] && return 0; done
  return 1
}

is_processed() {
  local P="$1"
  [ -f "processed/${P}.img.xz" ] || [ -f "processed/${P}_a.img.xz" ] || \
  [ -f "processed/${P}_b.img.xz" ] || [ -f "processed/${P}.img" ] || \
  [ -f "processed/${P}_a.img" ] || [ -f "processed/${P}_b.img" ]
}

# compress_to_processed <src file> <name inside processed/ without .xz>
compress_to_processed() {
  local SRC="$1" NAME="$2"
  if xz $XZ_FLAGS -T0 "$SRC"; then
    mv "${SRC}.xz" "processed/${NAME}.xz"
  else
    echo "    ⚠️ xz failed, storing uncompressed"
    mv "$SRC" "processed/${NAME}"
  fi
}

# Sparse magic is 0xED26FF3A (bytes 3a ff 26 ed on disk)
is_sparse() {
  [ "$(od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n')" = "3aff26ed" ]
}

# ---------------------------------------------------------------------------
# Sort the selection
# ---------------------------------------------------------------------------
WANT_SUPER_RAW=false
LOGICAL_SELECTED=""
for PART in $SELECTED_PARTITIONS; do
  if [ "$PART" = "super" ]; then
    WANT_SUPER_RAW=true
  elif is_super_part "$PART"; then
    LOGICAL_SELECTED="$LOGICAL_SELECTED $PART"
  fi
done
LOGICAL_SELECTED="${LOGICAL_SELECTED# }"

# "Unpack super" with no logical partition ticked = unpack all of them
if [ "$UNPACK_SUPER" = "true" ] && [ -z "$LOGICAL_SELECTED" ]; then
  LOGICAL_SELECTED="$SUPER_PARTS"
fi

# Do we need super.img out of the AP tar at all?
NEED_SUPER_TAR=false
if $WANT_SUPER_RAW || [ -n "$LOGICAL_SELECTED" ]; then
  NEED_SUPER_TAR=true
fi

# ---------------------------------------------------------------------------
# [1/5] Download
# ---------------------------------------------------------------------------
echo ""; echo "[1/5] Downloading..."

SKIP_ZIP=false
FW_VERSION="${FW_VERSION:-}"
if [[ "$FW_SOURCE" == samloader-bin* ]]; then
  # ----- bundled samloader binary: needs only model + CSC (no IMEI) -----
  # Same calls the working porting repo uses:
  #   samloader check-update --model M --region R           -> prints AP/CSC/CP/BUILD
  #   samloader download --model M --region R --version V --out-file F.zip
  SLBIN="tools/samloader/samloader"
  [ -x "$SLBIN" ] || chmod +x "$SLBIN" 2>/dev/null || true
  [ -x "$SLBIN" ] || { echo "❌ $SLBIN missing or not executable"; exit 1; }

  VERSION="$FW_VERSION"
  if [ -z "$VERSION" ]; then
    echo "  Checking latest firmware for $FW_MODEL / $FW_CSC..."
    for ATTEMPT in 1 2 3; do
      RAW=$("$SLBIN" check-update --model "$FW_MODEL" --region "$FW_CSC" 2>checkupdate.err) || RAW=""
      # accept either a bare AP/CSC/CP/BUILD line or labeled/multi-line output
      VERSION=$(printf '%s\n' "$RAW" | grep -oE '[A-Z0-9]+/[A-Z0-9]+/[A-Z0-9]*(/[A-Z0-9]*)?' | head -1)
      [ -n "$VERSION" ] && break
      echo "  ⚠️ check-update failed (attempt $ATTEMPT/3)"; tail -3 checkupdate.err 2>/dev/null
      sleep $((ATTEMPT * 20))
    done
    rm -f checkupdate.err
  fi
  VERSION=$(printf '%s' "$VERSION" | tail -n1 | tr -d '[:space:]')
  [ -z "$VERSION" ] && { echo "❌ MODEL/CSC not valid or no update found"; exit 1; }
  echo "  Version: $VERSION"

  VERSION_FILE="${VERSION//\//_}"

  # Flag names differ between samloader-rs versions - pick what this build supports
  DL_HELP=$("$SLBIN" download --help 2>&1 || true)
  OUT_FLAG="--out-file"
  if ! printf '%s' "$DL_HELP" | grep -q -- '--out-file'; then
    printf '%s' "$DL_HELP" | grep -q -- '--output' && OUT_FLAG="--output"
  fi
  VER_FLAG="--version"
  printf '%s' "$DL_HELP" | grep -q -- '--fw-version' && VER_FLAG="--fw-version"
  echo "  Using flags: $VER_FLAG / $OUT_FLAG"
  DL_OK=false
  for ATTEMPT in 1 2 3; do
    echo "  Download attempt $ATTEMPT/3..."
    if "$SLBIN" download --model "$FW_MODEL" --region "$FW_CSC" "$VER_FLAG" "$VERSION" "$OUT_FLAG" "${VERSION_FILE}.zip"; then
      DL_OK=true; break
    fi
    rm -f "${VERSION_FILE}.zip"
    sleep $((ATTEMPT * 30))
  done
  $DL_OK || { echo "❌ samloader download failed. Check MODEL/CSC/version."; echo "$DL_HELP" | head -30; exit 1; }

  find . -maxdepth 1 -type f -name "*.zip.enc*" -delete
  ZIP_FILE="${VERSION_FILE}.zip"
  AP_CODE="${VERSION%%/*}"
  CSC_CODE="$FW_CSC"
elif [[ "$FW_SOURCE" == samfirm* ]]; then
  # ----- samfirm.js: needs only model + CSC; downloads, decrypts and extracts -----
  SKIP_ZIP=true
  mkdir -p samfirm_dl
  DL_OK=false
  for ATTEMPT in 1 2 3; do
    echo "  Attempt $ATTEMPT/3..."
    if (cd samfirm_dl && samfirm -m "$FW_MODEL" -r "$FW_CSC"); then
      DL_OK=true; break
    fi
    sleep $((ATTEMPT * 30))
  done
  $DL_OK || { echo "❌ samfirm failed (Samsung may now require an IMEI for downloads - try the samloader source)"; exit 1; }

  # samfirm extracts into samfirm_dl/<MODEL>_<CSC>/ - keep only what we need
  FW_DIR=$(find samfirm_dl -mindepth 1 -maxdepth 1 -type d | head -1)
  [ -z "$FW_DIR" ] && { echo "❌ samfirm output folder not found"; exit 1; }
  rm -f "$FW_DIR"/BL_* "$FW_DIR"/CP_* "$FW_DIR"/CSC_* "$FW_DIR"/HOME_CSC_*
  mv "$FW_DIR"/* .
  rm -rf samfirm_dl
  AP_NAME=$(ls AP_* 2>/dev/null | head -1)
  [ -z "$AP_NAME" ] && { echo "❌ AP file missing after samfirm download"; exit 1; }
  AP_CODE=$(echo "$AP_NAME" | cut -d_ -f2)
  CSC_CODE="$FW_CSC"
elif [ "$FW_SOURCE" = "samloader" ]; then
  # ----- samloader: official Samsung servers -----
  SL=(samloader -m "$FW_MODEL" -r "$FW_CSC" -i "$FW_IMEI")

  echo "  Checking latest firmware for $FW_MODEL / $FW_CSC..."
  VERSION=""
  for ATTEMPT in 1 2 3; do
    VERSION=$("${SL[@]}" checkupdate 2>checkupdate.err | grep -E '^[A-Z0-9]+/[A-Z0-9]+/' | tail -1 | tr -d '[:space:]') || true
    [ -n "$VERSION" ] && break
    echo "  ⚠️ checkupdate failed (attempt $ATTEMPT/3)"; tail -3 checkupdate.err 2>/dev/null
    sleep $((ATTEMPT * 20))
  done
  rm -f checkupdate.err
  [ -z "$VERSION" ] && { echo "❌ Could not get firmware version (check model / CSC / IMEI)"; exit 1; }
  echo "  Latest version: $VERSION"

  DL_OK=false
  for ATTEMPT in 1 2 3; do
    echo "  Download attempt $ATTEMPT/3..."
    if "${SL[@]}" download -v "$VERSION" -O . ; then
      DL_OK=true; break
    fi
    sleep $((ATTEMPT * 30))
  done
  $DL_OK || { echo "❌ samloader download failed"; exit 1; }

  ENC_FILE=$(ls -t ./*.enc4 ./*.enc2 2>/dev/null | head -1)
  [ -z "$ENC_FILE" ] && { echo "❌ Encrypted firmware file not found"; exit 1; }
  ENC_VER="${ENC_FILE##*.enc}"
  echo "  Decrypting $(basename "$ENC_FILE") (enc$ENC_VER)..."
  "${SL[@]}" decrypt -v "$VERSION" -V "$ENC_VER" -i "$ENC_FILE" -o "${ENC_FILE%.enc*}" \
    || { echo "❌ Decrypt failed"; exit 1; }
  rm -f "$ENC_FILE"

  ZIP_FILE=$(ls -t ./*.zip 2>/dev/null | head -1)
  ZIP_FILE="${ZIP_FILE#./}"
  # Firmware codes come straight from the version string / user input
  AP_CODE="${VERSION%%/*}"
  CSC_CODE="$FW_CSC"
else
  # ----- SamFW direct link (with retries; SamFW can answer 429) -----
  MAX_ATTEMPTS=6
  UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
  DL_OK=false
  for ATTEMPT in $(seq 1 $MAX_ATTEMPTS); do
    echo "  Attempt $ATTEMPT/$MAX_ATTEMPTS..."
    rm -f ./*.zip
    if wget --no-check-certificate --content-disposition \
            --user-agent="$UA" \
            --tries=3 --waitretry=20 --retry-on-http-error=429,503 \
            -nv "$URL" 2>&1 | tail -3 && ls ./*.zip >/dev/null 2>&1; then
      DL_OK=true
      break
    fi
    if [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; then
      WAIT=$((ATTEMPT * 45))
      echo "  ⚠️ Download failed, retrying in ${WAIT}s..."
      sleep "$WAIT"
    fi
  done
  $DL_OK || { echo "❌ Download failed after $MAX_ATTEMPTS attempts"; exit 1; }

  ZIP_FILE=$(ls -t *.zip 2>/dev/null | head -1)
  CSC_CODE=$(echo "$ZIP_FILE" | sed 's/\.zip$//' | tr '_' '\n' | grep -E '^[A-Z]{3}$' | grep -v -E '^(COM|SAM|FAC)$' | head -1)
  AP_CODE=$(echo "$ZIP_FILE" | sed 's/\.zip$//' | tr '_' '\n' | grep -E '^[A-Z][A-Z0-9]{11,}$' | head -1)
fi

if ! $SKIP_ZIP; then
  [ ! -f "$ZIP_FILE" ] && { echo "❌ Download failed"; exit 1; }
  FILESIZE=$(stat -c%s "$ZIP_FILE")
  [ "$FILESIZE" -eq 0 ] && { echo "❌ Empty file"; exit 1; }
  echo "✅ Downloaded: $(numfmt --to=iec $FILESIZE)"
else
  echo "✅ Downloaded and extracted by samfirm"
fi

echo "$CSC_CODE" > csc_code.txt
echo "$AP_CODE" > ap_code.txt
echo "Firmware: $AP_CODE | CSC: $CSC_CODE"

$SKIP_ZIP || mv "$ZIP_FILE" firmware.zip

# ---------------------------------------------------------------------------
# [2/5] ZIP
# ---------------------------------------------------------------------------
echo ""; echo "[2/5] Extracting ZIP..."
if $SKIP_ZIP; then
  echo "  (skipped, samfirm already extracted it)"
else
  unzip -o "firmware.zip" >/dev/null 2>&1
  rm -f "firmware.zip"
fi
echo "✅ Done"

# ---------------------------------------------------------------------------
# [3/5] AP tar
# ---------------------------------------------------------------------------
echo ""; echo "[3/5] Extracting AP..."
AP_FILE=$(find . -name "AP_*.tar.md5" -o -name "AP_*.tar" | head -n 1)
[ -z "$AP_FILE" ] && { echo "❌ AP file not found"; exit 1; }
echo "  Extracting: $(basename "$AP_FILE")"

EXTRACT_ARGS=()
for PART in $SELECTED_PARTITIONS $LOGICAL_SELECTED; do
  [ "$PART" = "super" ] && continue
  EXTRACT_ARGS+=("*${PART}.img*" "*${PART}_a.img*" "*${PART}_b.img*")
done
$NEED_SUPER_TAR && EXTRACT_ARGS+=("*super.img*")

# tar exits non-zero if any pattern (e.g. *_b.img*) has no match, even though the
# matching files are extracted. Don't fall back to extracting the whole archive:
# with super.img inside that would fill the runner's disk.
tar --no-anchored --wildcards -xf "$AP_FILE" "${EXTRACT_ARGS[@]}" 2>/dev/null || \
  echo "  (some patterns had no match, that is normal)"
rm -f "$AP_FILE"
echo "✅ Done"

# ---------------------------------------------------------------------------
# [4/5] Partitions
# ---------------------------------------------------------------------------
echo ""; echo "[4/5] Extracting partitions..."
mkdir -p processed

echo "  Processing individual partitions..."
for PART in $SELECTED_PARTITIONS; do
  [ "$PART" = "super" ] && continue
  is_processed "$PART" && continue

  FILE=$(find . -maxdepth 1 \( -name "${PART}.img.lz4" -o -name "${PART}.img" -o -name "${PART}_a.img.lz4" -o -name "${PART}_a.img" -o -name "${PART}_b.img.lz4" -o -name "${PART}_b.img" \) | head -n 1)
  if [ -n "$FILE" ] && [ -f "$FILE" ]; then
    echo "    ✓ Found: $(basename "$FILE")"

    if [[ "$FILE" == *.lz4 ]]; then
      lz4 -d -f --rm "$FILE" "${FILE%.lz4}" 2>/dev/null || true
      FILE="${FILE%.lz4}"
    fi

    # Some standalone images are sparse as well
    if is_sparse "$FILE" && command -v simg2img &>/dev/null; then
      simg2img "$FILE" "${FILE}.raw" && mv "${FILE}.raw" "$FILE"
    fi

    compress_to_processed "$FILE" "$(basename "$FILE")"
  fi
done

# Logical partitions that were not found as standalone files must come from super
PENDING=""
for PART in $LOGICAL_SELECTED; do
  is_processed "$PART" || PENDING="$PENDING $PART"
done
PENDING="${PENDING# }"

SUPER_FILE=$(find . -maxdepth 1 -name "super.img*" | head -n 1)

if { $WANT_SUPER_RAW || [ -n "$PENDING" ]; } && [ -n "$SUPER_FILE" ] && [ -f "$SUPER_FILE" ]; then
  echo ""; echo "  Processing super.img..."

  if [[ "$SUPER_FILE" == *.lz4 ]]; then
    echo "    Decompressing LZ4..."
    lz4 -d -f --rm "$SUPER_FILE" "super.img" || { echo "    ❌ LZ4 failed"; exit 1; }
    SUPER_FILE="super.img"
  fi

  if is_sparse "$SUPER_FILE"; then
    echo "    Converting sparse image to raw..."
    if command -v simg2img &>/dev/null; then
      SIMG2IMG="simg2img"
    elif [ -x "tools/android-tools/simg2img" ]; then
      SIMG2IMG="tools/android-tools/simg2img"
    else
      echo "    ❌ simg2img not found"; exit 1
    fi
    $SIMG2IMG "$SUPER_FILE" "super.raw.img" || { echo "    ❌ simg2img failed"; exit 1; }
    rm -f "$SUPER_FILE"          # free disk space right away
    mv "super.raw.img" "super.img"
    SUPER_FILE="super.img"
  fi
  df -h . | tail -1

  # --- unpack logical partitions ---
  if [ -n "$PENDING" ]; then
    echo "    Unpacking dynamic partitions with lpunpack..."
    mkdir -p super_dump
    if [ -x "tools/android-tools/lpunpack" ]; then
      tools/android-tools/lpunpack "$SUPER_FILE" super_dump || { echo "      ❌ lpunpack failed"; exit 1; }
    else
      echo "      ❌ tools/android-tools/lpunpack not found"
      exit 1
    fi

    echo "    Compressing ONLY selected partitions..."
    for PART in $PENDING; do
      FOUND=false
      for SUFFIX in "_a" "" "_b"; do
        IMG_FILE="super_dump/${PART}${SUFFIX}.img"
        if [ -f "$IMG_FILE" ]; then
          echo "      ✓ ${PART}${SUFFIX}.img"
          compress_to_processed "$IMG_FILE" "${PART}${SUFFIX}.img"
          FOUND=true
          break
        fi
      done
      $FOUND || echo "      - $PART not present in this super.img"
    done
    rm -rf super_dump
  fi

  # --- raw super.img itself ---
  if $WANT_SUPER_RAW; then
    echo "    Compressing raw super.img (this can take a long time at high levels)..."
    compress_to_processed "$SUPER_FILE" "super.img"
  else
    rm -f "$SUPER_FILE"
  fi
elif $WANT_SUPER_RAW || [ -n "$PENDING" ]; then
  echo "  ⚠️ super.img not found in AP"
fi

# ---------------------------------------------------------------------------
# [5/5] Results
# ---------------------------------------------------------------------------
echo ""; echo "[5/5] Results:"; cd processed
FILE_COUNT=$(ls -1 | wc -l)
[ "$FILE_COUNT" -eq 0 ] && { echo "❌ Nothing extracted!"; exit 1; }

TOTAL_SIZE=$(du -sh . | cut -f1)
echo "═══════════════════════════════════════"
echo "✅ Extracted $FILE_COUNT partitions"
echo "Total size: $TOTAL_SIZE"
echo "Compression: Level $COMPRESSION_LEVEL"
echo ""; echo "Files:"
ls -lh
echo "═══════════════════════════════════════"
echo "✅ Done!"
