#!/bin/zsh
# アプリに同梱する Whisper のモデルとトークナイザを Models/WhisperKit/ に用意する (git には入れない)。
# モデルはアプリの更新でだけ入れ替える。版を変えるときは下の REV と MODEL を書き換えて、このスクリプトを実行し直す。
# Mac の ~/Documents/huggingface に同じ版があればそこから写し、無ければ Hugging Face から取得する。
set -euo pipefail

MODEL=openai_whisper-large-v3-v20240930_626MB
MODEL_REPO=argmaxinc/whisperkit-coreml
MODEL_REV=0f63a7800b00dd0226abd051b906c246e1907482
TOKENIZER_REPO=openai/whisper-large-v3
TOKENIZER_REV=06f233fe06e710322aca913c1bc4249a0d71fce1

ROOT=${0:A:h:h}
OUT=$ROOT/Models/WhisperKit
MODEL_DIR=$OUT/$MODEL
TOK_DIR=$OUT/huggingface/models/$TOKENIZER_REPO
CACHE=$HOME/Documents/huggingface/models

MODEL_FILES=(config.json generation_config.json)
for m in AudioEncoder MelSpectrogram TextDecoder; do
  MODEL_FILES+=($m.mlmodelc/metadata.json $m.mlmodelc/model.mil $m.mlmodelc/coremldata.bin
                $m.mlmodelc/analytics/coremldata.bin $m.mlmodelc/weights/weight.bin)
done
TOK_FILES=(tokenizer.json tokenizer_config.json config.json)
EXPECTED="$MODEL_REPO@$MODEL_REV/$MODEL
$TOKENIZER_REPO@$TOKENIZER_REV"

# 版の記録は全ファイルの照合を終えたときだけ書く。一致すれば用意済み。違う・無い (版の変更・途中の中断) なら作り直す
if [[ -f $OUT/REVISION && "$(<$OUT/REVISION)" == "$EXPECTED" ]]; then
  echo "用意済み: $OUT"; exit 0
fi
rm -rf "$OUT"

# 取得済みのファイルが、ピン留めした版のものかを確かめる (キャッシュの記録の 1 行目が版)
cached_rev_ok() {  # $1=cache repo dir  $2=relative path  $3=rev
  local meta="$1/.cache/huggingface/download/$2.metadata"
  [[ -f "$1/$2" && -f "$meta" && "$(head -1 "$meta")" == "$3" ]]
}

fetch() {  # $1=repo $2=rev $3=remote path $4=dest
  mkdir -p "${4:h}"
  curl -fsSL --retry 3 -o "$4.part" "https://huggingface.co/$1/resolve/$2/$3"
  mv "$4.part" "$4"
}

copy() {  # $1=src $2=dest (途中で止まっても壊れたファイルを残さない)
  mkdir -p "${2:h}"; cp "$1" "$2.part"; mv "$2.part" "$2"
}

for f in $MODEL_FILES; do
  dest=$MODEL_DIR/$f
  if cached_rev_ok "$CACHE/$MODEL_REPO" "$MODEL/$f" "$MODEL_REV"; then
    copy "$CACHE/$MODEL_REPO/$MODEL/$f" "$dest"
  else
    echo "取得: $f"; fetch $MODEL_REPO $MODEL_REV "$MODEL/$f" "$dest"
  fi
done
for f in $TOK_FILES; do
  dest=$TOK_DIR/$f
  if cached_rev_ok "$CACHE/$TOKENIZER_REPO" "$f" "$TOKENIZER_REV"; then
    copy "$CACHE/$TOKENIZER_REPO/$f" "$dest"
  else
    echo "取得: $f"; fetch $TOKENIZER_REPO $TOKENIZER_REV "$f" "$dest"
  fi
done

# 重みが固定した版のものか、Hugging Face の LFS の SHA-256 と照合する (版を変えたらここも書き換える)
typeset -A SHA=(
  AudioEncoder e4740fa28ed65907af754af893dfce98473fafb84dd8d718ad346985fe7678c1
  TextDecoder d69700903d518ada33170ab77faaaf464496fb9ff65752c6d5a6109aa2fb02db
  MelSpectrogram 009d9fb8f6b589accfa08cebf1c712ef07c3405229ce3cfb3a57ee033c9d8a49
)
for m in ${(k)SHA}; do
  got=$(shasum -a 256 "$MODEL_DIR/$m.mlmodelc/weights/weight.bin" | cut -d' ' -f1)
  if [[ $got != ${SHA[$m]} ]]; then
    echo "error: $m の重みが固定した版と一致しません。Models/WhisperKit を消して取り直してください" >&2
    exit 1
  fi
done

# 版の記録 (アプリの書き出しと確認用)
print -r -- "$EXPECTED" > "$OUT/REVISION"
du -sh "$OUT"
