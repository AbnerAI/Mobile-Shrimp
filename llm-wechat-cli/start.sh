#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
AGENT="${1:-codex}"
NO_START="${2:-}"
DEEPSEEK_API_KEY_PLACEHOLDER="<DEEPSEEK_API_KEY>"
OPENAI_API_KEY_PLACEHOLDER="<OPENAI_API_KEY>"
WEIXIN_BOT_TOKEN="${WEIXIN_BOT_TOKEN:-<WEIXIN_BOT_TOKEN>}"
WEIXIN_ACCOUNT_ID="${WEIXIN_ACCOUNT_ID:-<WEIXIN_ACCOUNT_ID>}"
WEIXIN_ALLOW_FROM="${WEIXIN_ALLOW_FROM:-*}"
WEIXIN_BASE_URL="${WEIXIN_BASE_URL:-https://ilinkai.weixin.qq.com}"
USE_DEEPSEEK_SHIM=0
USE_CODEX=0
DEEPSEEK_KEY=""
MODEL=""
BASE_URL=""

write_common_platform() {
  cat <<EOF
[[projects.platforms]]
type = "weixin"

[projects.platforms.options]
token = "$WEIXIN_BOT_TOKEN"
allow_from = "$WEIXIN_ALLOW_FROM"
base_url = "$WEIXIN_BASE_URL"
account_id = "$WEIXIN_ACCOUNT_ID"
EOF
}

is_placeholder_value() {
  local value="${1:-}"

  if [[ -z "$value" ]]; then
    return 0
  fi

  if [[ "$value" == \<*\> || "$value" == *"PLACEHOLDER"* || "$value" == *"your key"* || "$value" == *"你的"* || "$value" == *"xxxx"* || "$value" == *"sk-..."* ]]; then
    return 0
  fi

  return 1
}

validate_key() {
  local var_name="$1"
  local value="${2:-}"

  if is_placeholder_value "$value"; then
    echo "缺少 $var_name。请先执行：export $var_name='sk-...'" >&2
    exit 1
  fi

  if [[ "$value" == *" "* ]]; then
    echo "$var_name 包含空格，请换成真实 API key。" >&2
    exit 1
  fi

  if [[ "$value" != sk-* ]]; then
    echo "$var_name 格式不像 API key，应以 sk- 开头。" >&2
    exit 1
  fi
}

is_usable_api_key() {
  local value="${1:-}"

  if is_placeholder_value "$value"; then
    return 1
  fi

  [[ "$value" == sk-* ]]
}

validate_required_value() {
  local var_name="$1"
  local value="${2:-}"

  if is_placeholder_value "$value"; then
    echo "缺少 $var_name。请先执行：export $var_name='<real value>'" >&2
    exit 1
  fi
}

validate_weixin_config() {
  validate_required_value "WEIXIN_BOT_TOKEN" "$WEIXIN_BOT_TOKEN"
  validate_required_value "WEIXIN_ACCOUNT_ID" "$WEIXIN_ACCOUNT_ID"
  validate_required_value "WEIXIN_BASE_URL" "$WEIXIN_BASE_URL"
}

read_codex_auth_key() {
  local auth_path="${1:-${HOME:-}/.codex/auth.json}"

  if [[ -f "$auth_path" ]]; then
    sed -n 's/.*"OPENAI_API_KEY"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$auth_path" | head -n 1
  fi
}

write_project_codex_home() {
  local key="$1"
  local codex_home="$DIR/data/codex-openai-home"

  mkdir -p "$codex_home"
  chmod 700 "$codex_home"

  cat > "$codex_home/auth.json" <<EOF
{
  "OPENAI_API_KEY": "$key",
  "auth_mode": "apikey"
}
EOF
  chmod 600 "$codex_home/auth.json"

  cat > "$codex_home/config.toml" <<EOF
[projects."$DIR"]
trust_level = "trusted"
EOF

  export CODEX_HOME="$codex_home"
  echo "Codex 模式使用项目隔离配置：$codex_home"
}

remove_path_entry() {
  local remove="$1"
  local new_path=""
  local old_ifs="$IFS"
  local part

  IFS=":"
  for part in $PATH; do
    if [[ "$part" == "$remove" || -z "$part" ]]; then
      continue
    fi

    if [[ -z "$new_path" ]]; then
      new_path="$part"
    else
      new_path="$new_path:$part"
    fi
  done
  IFS="$old_ifs"

  printf '%s' "$new_path"
}

reset_agent_sessions_if_switched() {
  local current_agent="$1"
  local marker="$DIR/data/current-agent"
  local previous_agent=""

  if [[ -f "$marker" ]]; then
    previous_agent="$(cat "$marker")"
  fi

  if [[ "$previous_agent" == "$current_agent" ]]; then
    return
  fi

  if [[ -d "$DIR/data/sessions" ]]; then
    node - "$DIR/data/sessions" <<'NODE'
const fs = require("fs");
const path = require("path");

const dir = process.argv[2];
let changedFiles = 0;

for (const name of fs.readdirSync(dir)) {
  if (!name.endsWith(".json")) {
    continue;
  }

  const file = path.join(dir, name);
  let data;
  try {
    data = JSON.parse(fs.readFileSync(file, "utf8"));
  } catch {
    continue;
  }

  let changed = false;
  for (const session of Object.values(data.sessions || {})) {
    if (session && Object.prototype.hasOwnProperty.call(session, "agent_session_id")) {
      delete session.agent_session_id;
      changed = true;
    }
  }

  if (changed) {
    fs.writeFileSync(file, `${JSON.stringify(data, null, 2)}\n`);
    changedFiles += 1;
  }
}

if (changedFiles > 0) {
  console.error(`已清理 ${changedFiles} 个旧 agent_session_id，切换后会新建底层 agent 会话。`);
}
NODE
  fi

  mkdir -p "$DIR/data"
  printf '%s' "$current_agent" > "$marker"
}

prepare_codex_auth() {
  local env_key="${OPENAI_API_KEY:-}"
  local deepseek_env_key="${DEEPSEEK_API_KEY:-}"
  local global_key=""
  local project_auth="$DIR/data/codex-openai-home/auth.json"
  local project_key=""

  export PATH="$(remove_path_entry "$DIR/bin")"

  if [[ -n "$env_key" ]]; then
    validate_key "OPENAI_API_KEY" "$env_key"

    if [[ -n "$deepseek_env_key" && "$env_key" == "$deepseek_env_key" ]]; then
      echo "OPENAI_API_KEY 当前是 DeepSeek key，不能用于 Codex。请换成真实 OpenAI key。" >&2
      exit 1
    fi

    write_project_codex_home "$env_key"
    unset DEEPSEEK_API_KEY DEEPSEEK_BASE_URL DEEPSEEK_MODEL
    return
  fi

  project_key="$(read_codex_auth_key "$project_auth")"
  if is_usable_api_key "$project_key"; then
    export CODEX_HOME="$DIR/data/codex-openai-home"
    unset DEEPSEEK_API_KEY DEEPSEEK_BASE_URL DEEPSEEK_MODEL
    echo "Codex 模式使用已保存的项目隔离配置：$CODEX_HOME"
    return
  fi

  global_key="$(read_codex_auth_key)"
  if [[ -n "$deepseek_env_key" && "$global_key" == "$deepseek_env_key" ]]; then
    echo "当前 ~/.codex/auth.json 把 DeepSeek key 写成了 OPENAI_API_KEY，Codex 会 401。" >&2
    echo "请先执行：export OPENAI_API_KEY='$OPENAI_API_KEY_PLACEHOLDER'" >&2
    echo "然后重新运行：./start.sh codex" >&2
    exit 1
  fi

  unset DEEPSEEK_API_KEY DEEPSEEK_BASE_URL DEEPSEEK_MODEL
}

case "$AGENT" in
  codex)
    USE_CODEX=1
    cat > "$DIR/config.toml" <<EOF
data_dir = "$DIR/data"

language = "zh"

[log]
level = "info"

[[projects]]
name = "wechat-bot"

[projects.agent]
type = "codex"

[projects.agent.options]
work_dir = "$DIR"
mode = "auto"
backend = "exec"

EOF
    write_common_platform >> "$DIR/config.toml"
    echo "已切换到 Codex。"
    ;;

  deepseek)
    DEEPSEEK_KEY="${DEEPSEEK_API_KEY:-$DEEPSEEK_API_KEY_PLACEHOLDER}"
    MODEL="${DEEPSEEK_MODEL:-deepseek-v4-pro}"
    BASE_URL="${DEEPSEEK_BASE_URL:-https://api.deepseek.com/v1}"
    USE_DEEPSEEK_SHIM=1

    if [[ "$NO_START" != "--no-start" ]]; then
      validate_key "DEEPSEEK_API_KEY" "$DEEPSEEK_KEY"

      if ! command -v deepseek >/dev/null 2>&1; then
        echo "找不到 deepseek CLI。请先安装或确认 deepseek 在 PATH 中。" >&2
        exit 1
      fi

      if [[ ! -x "$DIR/bin/codex" ]]; then
        echo "找不到 DeepSeek shim：$DIR/bin/codex" >&2
        exit 1
      fi
    fi

    cat > "$DIR/config.toml" <<EOF
data_dir = "$DIR/data"

language = "zh"

[log]
level = "info"

[[projects]]
name = "wechat-bot"

[projects.agent]
type = "codex"

[projects.agent.options]
work_dir = "$DIR"
mode = "auto"
backend = "exec"

EOF
    write_common_platform >> "$DIR/config.toml"
    echo "已切换到 DeepSeek shim：${MODEL}。"
    ;;

  *)
    echo "用法：$0 [codex|deepseek] [--no-start]" >&2
    echo "示例：$0 codex" >&2
    echo "示例：$0 deepseek" >&2
    exit 2
    ;;
esac

echo "配置文件：$DIR/config.toml"
if [[ "$NO_START" == "--no-start" ]]; then
  if [[ "$USE_DEEPSEEK_SHIM" == "1" ]]; then
    echo "注意：DeepSeek 模式需要通过 ./start.sh deepseek 启动，或手动设置 PATH=\"$DIR/bin:\$PATH\" 以及 DEEPSEEK_* 环境变量。"
  elif [[ "$USE_CODEX" == "1" ]]; then
    echo "注意：Codex 模式启动时会检查 OPENAI_API_KEY / ~/.codex/auth.json，避免误用 DeepSeek key。"
  fi
  exit 0
fi

validate_weixin_config

if [[ "$USE_CODEX" == "1" ]]; then
  prepare_codex_auth
  reset_agent_sessions_if_switched "codex"
fi

if [[ "$USE_DEEPSEEK_SHIM" == "1" ]]; then
  export DEEPSEEK_API_KEY="$DEEPSEEK_KEY"
  export DEEPSEEK_BASE_URL="$BASE_URL"
  export DEEPSEEK_MODEL="$MODEL"
  export PATH="$DIR/bin:$PATH"
  reset_agent_sessions_if_switched "deepseek"
  echo "DeepSeek 模式使用本地 codex shim，不再调用 OpenAI /responses。"
fi

exec cc-connect --config "$DIR/config.toml" --force
