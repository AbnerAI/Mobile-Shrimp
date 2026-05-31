#!/usr/bin/env bash
set -u

WORKDIR="$(cd "$(dirname "$0")" && pwd)"
AGENT="${FEISHU_BOT_AGENT:-${1:-codex}}"

case "$AGENT" in
  codex|deepseek)
    ;;
  *)
    echo "Unsupported FEISHU_BOT_AGENT: $AGENT" >&2
    echo "Usage: $0 [codex|deepseek]" >&2
    exit 2
    ;;
esac

cd "$WORKDIR" || exit 1

if [ "$AGENT" = "deepseek" ]; then
  echo "I am DeepSeek. Unknown tasks will be executed with deepseek exec."
else
  echo "I am Codex. Unknown tasks will be executed with codex exec."
fi

export FEISHU_BOT_AGENT="$AGENT"
exec python3 event-bot.py
