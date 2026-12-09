#!/usr/bin/env bash
# smart-push.sh — Zero-context-bloat, provider-agnostic Git commit & push engine.
# Standard: https://agentskills.io | License: MIT

set -euo pipefail

VERSION="0.1.1"
SELF_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
TARGET_DIR="."
AUTO_CONFIRM=0
ALL_SUBREPOS=0
DRY_RUN=0
COMMIT_ONLY=0
NO_VERIFY=0
PROVIDER="${SMART_PUSH_PROVIDER:-auto}"
MODEL_OVERRIDE="${SMART_PUSH_MODEL:-}"
SCOPE_HINT=""
METRICS_JSON="${SMART_PUSH_METRICS_JSON:-}"
MAX_DIFF_CHARS="${SMART_PUSH_MAX_DIFF_CHARS:-12000}"
CONFIG_DIR="${SMART_PUSH_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/smart-push}"

load_saved_model() {
  local provider="$1"
  local cfg_file="${CONFIG_DIR}/${provider}.model"
  if [[ -r "$cfg_file" ]]; then
    python3 - "$cfg_file" <<'PY' || true
import sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    for line in f:
        val = line.strip()
        if val:
            print(val)
            break
PY
  fi
}

save_default_model() {
  local provider="$1"
  local model="$2"
  local cfg_file="${CONFIG_DIR}/${provider}.model"
  if mkdir -p "$CONFIG_DIR" 2>/dev/null; then
    printf '%s\n' "$model" > "$cfg_file" 2>/dev/null || true
  fi
}

usage() {
  cat <<'EOF'
Usage: smart-push [options] [dir]

Options:
  -y, --yes                 Non-interactive mode (commit & push without confirmation)
  -d, --dir <path>          Target Git repository path (default: current directory)
      --all-subrepos        Commit & push each dirty immediate child Git repository
  -p, --provider <name>     AI provider: auto (default), gemini-api, openai-api,
                            anthropic-api, openrouter-api, ollama, agy, claude,
                            gemini-cli, codex, copilot
  -m, --model <model>       Override default low-cost model for the chosen provider
  -s, --scope <scope>       Optional Conventional Commit scope hint (e.g. auth, api)
      --commit-only         Create the commit locally without running git push
      --dry-run             Run checks & generate commit message without committing
      --no-verify           Skip optional .smart-push-check.sh quality hook
      --metrics-json <path> Write token & timing metrics as JSON to <path>
  -v, --version             Print version and exit
  -h, --help                Show this help message
EOF
}

ORIG_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) AUTO_CONFIRM=1; ORIG_ARGS+=("$1"); shift ;;
    -d|--dir) TARGET_DIR="${2:?Missing argument for --dir}"; shift 2 ;;
    --all-subrepos) ALL_SUBREPOS=1; shift ;;
    -p|--provider) PROVIDER="${2:?Missing argument for --provider}"; ORIG_ARGS+=("$1" "$2"); shift 2 ;;
    -m|--model) MODEL_OVERRIDE="${2:?Missing argument for --model}"; ORIG_ARGS+=("$1" "$2"); shift 2 ;;
    -s|--scope) SCOPE_HINT="${2:?Missing argument for --scope}"; ORIG_ARGS+=("$1" "$2"); shift 2 ;;
    --commit-only) COMMIT_ONLY=1; ORIG_ARGS+=("$1"); shift ;;
    --dry-run) DRY_RUN=1; ORIG_ARGS+=("$1"); shift ;;
    --no-verify) NO_VERIFY=1; ORIG_ARGS+=("$1"); shift ;;
    --metrics-json) METRICS_JSON="${2:?Missing argument for --metrics-json}"; shift 2 ;;
    -v|--version) echo "smart-push ${VERSION}"; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "[smart-push] Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      # Support positional directory argument: smart-push <path>
      TARGET_DIR="$1"
      shift
      ;;
  esac
done

START_NS="$(python3 -c 'import time; print(time.time_ns())')"

if [[ ! -d "$TARGET_DIR" ]]; then
  echo "[smart-push] Error: directory does not exist: $TARGET_DIR" >&2
  exit 1
fi

cd "$TARGET_DIR"

# Helper: discover dirty immediate child Git repositories (monorepo / multi-repo workspace support)
find_dirty_subrepos() {
  local sub
  for sub in */; do
    [[ -d "${sub}.git" || -f "${sub}.git" ]] || continue
    if [[ -n "$(git -C "$sub" status --porcelain 2>/dev/null)" ]]; then
      echo "${sub%/}"
    fi
  done
}

load_dirty_subrepos() {
  DIRTY_SUBS=()
  local sub=""
  while IFS= read -r sub; do
    [[ -n "$sub" ]] && DIRTY_SUBS+=("$sub")
  done < <(find_dirty_subrepos)
}

run_subrepos() {
  if [[ "$#" -eq 0 ]]; then
    echo "[smart-push] Nothing to commit across child repositories."
    exit 0
  fi
  local sub
  for sub in "$@"; do
    echo "[smart-push] === Sub-repository: ${sub} ==="
    if [[ "${#ORIG_ARGS[@]}" -gt 0 ]]; then
      "$SELF_SCRIPT" "${ORIG_ARGS[@]}" --dir "$sub"
    else
      "$SELF_SCRIPT" --dir "$sub"
    fi
  done
  exit 0
}

if [[ "$ALL_SUBREPOS" -eq 1 ]]; then
  load_dirty_subrepos
  if [[ "${#DIRTY_SUBS[@]}" -gt 0 ]]; then
    run_subrepos "${DIRTY_SUBS[@]}"
  else
    run_subrepos
  fi
fi

if ! GIT_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"; then
  load_dirty_subrepos
  if [[ "${#DIRTY_SUBS[@]}" -gt 0 ]]; then
    if [[ "$AUTO_CONFIRM" -eq 0 && "${#DIRTY_SUBS[@]}" -eq 1 ]]; then
      printf "[smart-push] Current folder is not a Git repo, but '%s' has changes. Run there? [Y/n] " "${DIRTY_SUBS[0]}"
      read -r SUB_REPLY
      if [[ "${SUB_REPLY:-Y}" =~ ^[Yy]$|^$ ]]; then
        if [[ "${#ORIG_ARGS[@]}" -gt 0 ]]; then
          exec "$SELF_SCRIPT" "${ORIG_ARGS[@]}" --dir "${DIRTY_SUBS[0]}"
        else
          exec "$SELF_SCRIPT" --dir "${DIRTY_SUBS[0]}"
        fi
      fi
    fi
    echo "[smart-push] Not a Git repository ($PWD), but dirty sub-repositories were found: ${DIRTY_SUBS[*]}" >&2
    echo "[smart-push] Re-run with '--dir <subrepo>' or '--all-subrepos'." >&2
    exit 1
  fi
  echo "[smart-push] Error: not inside a Git repository ($PWD)" >&2
  exit 1
fi
cd "$GIT_ROOT"

BRANCH="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || git rev-parse --short HEAD)"

# 1. Stage changes if index is currently empty; preserve partial staging if user ran git add -p.
#    Protect nested untracked Git repos from being accidentally staged as broken submodule gitlinks.
STAGED_MODE="preserved-index"
if git diff --cached --quiet; then
  if [[ -n "$(git status --porcelain)" ]]; then
    NESTED_EXCLUDES=()
    for sub in */; do
      [[ -d "${sub}.git" ]] || continue
      if git check-ignore -q "${sub%/}" 2>/dev/null; then
        continue
      fi
      if [[ ! -f .gitmodules ]] || ! grep -q "path = ${sub%/}" .gitmodules 2>/dev/null; then
        NESTED_EXCLUDES+=(":(exclude)${sub%/}")
      fi
    done
    if [[ "${#NESTED_EXCLUDES[@]}" -gt 0 ]]; then
      git add -A -- . "${NESTED_EXCLUDES[@]}"
    else
      git add -A -- .
    fi
    STAGED_MODE="auto-staged-all"
  fi
fi

if git diff --cached --quiet; then
  # Check if there are unpushed local commits on current repo
  if git rev-parse --abbrev-ref --symbolic-full-name "@{u}" >/dev/null 2>&1; then
    AHEAD_COUNT="$(git rev-list --count "@{u}..HEAD")"
    if [[ "$AHEAD_COUNT" -gt 0 && "$DRY_RUN" -eq 0 && "$COMMIT_ONLY" -eq 0 ]]; then
      echo "[smart-push] Working tree clean; pushing ${AHEAD_COUNT} unpushed commit(s) on ${BRANCH}..."
      git push
      exit 0
    fi
  fi
  # If root repo is clean, check whether nested sub-repositories have uncommitted changes
  load_dirty_subrepos
  if [[ "${#DIRTY_SUBS[@]}" -gt 0 ]]; then
    if [[ "$AUTO_CONFIRM" -eq 0 && "${#DIRTY_SUBS[@]}" -eq 1 ]]; then
      printf "[smart-push] Root repo is clean, but sub-repository '%s' has changes. Run there? [Y/n] " "${DIRTY_SUBS[0]}"
      read -r SUB_REPLY
      if [[ "${SUB_REPLY:-Y}" =~ ^[Yy]$|^$ ]]; then
        if [[ "${#ORIG_ARGS[@]}" -gt 0 ]]; then
          exec "$SELF_SCRIPT" "${ORIG_ARGS[@]}" --dir "${DIRTY_SUBS[0]}"
        else
          exec "$SELF_SCRIPT" --dir "${DIRTY_SUBS[0]}"
        fi
      fi
    fi
    echo "[smart-push] Root repository is clean, but dirty sub-repositories were found: ${DIRTY_SUBS[*]}" >&2
    echo "[smart-push] Specify '--dir <subrepo>' (or 'smart-push <subrepo>') or '--all-subrepos'." >&2
    exit 1
  fi
  echo "[smart-push] Nothing to commit (working tree clean on ${BRANCH})."
  exit 0
fi

# 2. Built-in Pre-LLM & Pre-Commit Secret Leak Guard (blocks secrets BEFORE calling any external LLM!)
check_secrets() {
  local staged_files
  staged_files="$(git diff --cached --name-only --diff-filter=ACMR)"

  # Block accidental .env commits (allow .env.example / .env.sample / .env.template)
  while IFS= read -r file; do
    [[ -z "$file" ]] && continue
    local base
    base="$(basename "$file")"
    if [[ "$base" == ".env" || ( "$base" == .env.* && "$base" != *.example && "$base" != *.sample && "$base" != *.template && "$base" != *.test ) ]]; then
      echo "[smart-push] BLOCKED: Staged environment file detected: ${file}" >&2
      echo "[smart-push] Unstage it with 'git reset HEAD -- ${file}' and add it to .gitignore." >&2
      exit 1
    fi
  done <<< "$staged_files"

  # Scan added lines in staged diff for high-confidence secret patterns
  if ! git diff --cached -U0 | python3 -c '
import re, sys

PATTERNS = [
    ("Private Key", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |DSA |PGP )?PRIVATE KEY-----")),
    ("GitHub Token", re.compile(r"\b(?:ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{50,})\b")),
    ("OpenAI Key", re.compile(r"\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{32,}\b")),
    ("Anthropic Key", re.compile(r"\bsk-ant-[A-Za-z0-9_-]{32,}\b")),
    ("AWS Access Key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("Slack Token", re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{24,}\b")),
]

current_file = "<unknown>"
line_no = 0
hunk_re = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)")
findings = []
for raw in sys.stdin:
    if raw.startswith("+++ b/"):
        current_file = raw[6:].strip()
        line_no = 0
        continue
    m = hunk_re.match(raw)
    if m:
        line_no = int(m.group(1))
        continue
    if not raw.startswith("+") or raw.startswith("+++"):
        continue
    line = raw[1:]
    for label, pat in PATTERNS:
        if pat.search(line):
            findings.append((current_file, line_no, label))
    line_no += 1

if findings:
    for fname, lno, label in findings[:5]:
        print(f"[smart-push] BLOCKED: Potential {label} detected in staged changes ({fname}:{lno}).", file=sys.stderr)
    sys.exit(1)
'; then
    exit 1
  fi
}

check_secrets

# 3. Optional Project Pre-Push Quality Hook
if [[ "$NO_VERIFY" -eq 0 ]]; then
  if [[ -n "${SMART_PUSH_CHECK_CMD:-}" ]]; then
    echo "[smart-push] Running SMART_PUSH_CHECK_CMD..."
    bash -c "$SMART_PUSH_CHECK_CMD"
  elif [[ -x ".smart-push-check.sh" ]]; then
    echo "[smart-push] Running .smart-push-check.sh..."
    ./.smart-push-check.sh
  fi
fi

# 4. Build Compact, Token-Efficient Diff Payload (excludes noisy lockfile bodies)
STAT_SUMMARY="$(git diff --cached --stat)"
LOCKFILE_EXCLUDES=(
  ":(exclude)package-lock.json"
  ":(exclude)pnpm-lock.yaml"
  ":(exclude)yarn.lock"
  ":(exclude)Cargo.lock"
  ":(exclude)go.sum"
  ":(exclude)pubspec.lock"
  ":(exclude)poetry.lock"
  ":(exclude)composer.lock"
)
RAW_DIFF="$(git diff --cached --no-color --unified=2 -- . "${LOCKFILE_EXCLUDES[@]}")"
DIFF_CHARS="${#RAW_DIFF}"
if [[ "$DIFF_CHARS" -gt "$MAX_DIFF_CHARS" ]]; then
  RAW_DIFF="${RAW_DIFF:0:$MAX_DIFF_CHARS}
... [diff truncated at ${MAX_DIFF_CHARS} chars; see --stat summary above for full file list]"
fi

SCOPE_INSTRUCTION=""
if [[ -n "$SCOPE_HINT" ]]; then
  SCOPE_INSTRUCTION="Use scope '(${SCOPE_HINT})'."
fi

SYSTEM_PROMPT="You are a Git commit message generator. Output ONLY a single-line Conventional Commit message: <type>(<optional-scope>): <imperative summary>. Allowed types: feat, fix, docs, style, refactor, perf, test, build, ci, chore, revert. Max 72 characters, lowercase summary, no trailing period, no markdown, no backticks, no explanation. ${SCOPE_INSTRUCTION}"

USER_PAYLOAD="Branch: ${BRANCH}
Staged summary:
${STAT_SUMMARY}

Diff:
${RAW_DIFF}"

# Metrics variables populated by provider call
USED_PROVIDER=""
USED_MODEL=""
INPUT_TOKENS=0
CACHE_READ_TOKENS=0
OUTPUT_TOKENS=0
RAW_MSG=""

# 5. Provider Execution Implementations
call_gemini_api() {
  local model="${MODEL_OVERRIDE:-gemini-2.5-flash-lite}"
  local resp
  resp="$(python3 - "$SYSTEM_PROMPT" "$USER_PAYLOAD" "$model" <<'PY'
import json, os, sys, urllib.request

sys_prompt, payload, model = sys.argv[1], sys.argv[2], sys.argv[3]
api_key = os.environ["GEMINI_API_KEY"]
url = f"https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent?key={api_key}"
body = json.dumps({
    "system_instruction": {"parts": [{"text": sys_prompt}]},
    "contents": [{"parts": [{"text": payload}]}],
    "generationConfig": {"temperature": 0.1, "maxOutputTokens": 80},
}).encode("utf-8")
req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
with urllib.request.urlopen(req, timeout=20) as r:
    data = json.loads(r.read().decode("utf-8"))
text = data["candidates"][0]["content"]["parts"][0]["text"].strip()
usage = data.get("usageMetadata", {})
print(json.dumps({
    "msg": text,
    "model": model,
    "input_tokens": usage.get("promptTokenCount", 0),
    "cache_read_tokens": usage.get("cachedContentTokenCount", 0),
    "output_tokens": usage.get("candidatesTokenCount", 0),
}))
PY
)"
  USED_PROVIDER="gemini-api"
  parse_provider_json "$resp"
}

call_openai_compatible_api() {
  local provider_label="$1"
  local base_url="$2"
  local api_key_env="$3"
  local default_model="$4"
  local model="${MODEL_OVERRIDE:-$default_model}"
  local resp
  resp="$(python3 - "$SYSTEM_PROMPT" "$USER_PAYLOAD" "$base_url" "$api_key_env" "$model" <<'PY'
import json, os, sys, urllib.request

sys_prompt, payload, base_url, key_env, model = sys.argv[1:6]
api_key = os.environ[key_env]
url = base_url.rstrip("/") + "/chat/completions"
body = json.dumps({
    "model": model,
    "temperature": 0.1,
    "max_tokens": 80,
    "messages": [
        {"role": "system", "content": sys_prompt},
        {"role": "user", "content": payload},
    ],
}).encode("utf-8")
req = urllib.request.Request(
    url,
    data=body,
    headers={
        "Content-Type": "application/json",
        "Authorization": f"Bearer {api_key}",
    },
)
with urllib.request.urlopen(req, timeout=20) as r:
    data = json.loads(r.read().decode("utf-8"))
text = data["choices"][0]["message"]["content"].strip()
usage = data.get("usage", {})
print(json.dumps({
    "msg": text,
    "model": model,
    "input_tokens": usage.get("prompt_tokens", 0),
    "cache_read_tokens": 0,
    "output_tokens": usage.get("completion_tokens", 0),
}))
PY
)"
  USED_PROVIDER="$provider_label"
  parse_provider_json "$resp"
}

call_anthropic_api() {
  local model="${MODEL_OVERRIDE:-claude-3-5-haiku-latest}"
  local resp
  resp="$(python3 - "$SYSTEM_PROMPT" "$USER_PAYLOAD" "$model" <<'PY'
import json, os, sys, urllib.request

sys_prompt, payload, model = sys.argv[1], sys.argv[2], sys.argv[3]
api_key = os.environ["ANTHROPIC_API_KEY"]
body = json.dumps({
    "model": model,
    "max_tokens": 80,
    "temperature": 0.1,
    "system": sys_prompt,
    "messages": [{"role": "user", "content": payload}],
}).encode("utf-8")
req = urllib.request.Request(
    "https://api.anthropic.com/v1/messages",
    data=body,
    headers={
        "Content-Type": "application/json",
        "x-api-key": api_key,
        "anthropic-version": "2023-06-01",
    },
)
with urllib.request.urlopen(req, timeout=20) as r:
    data = json.loads(r.read().decode("utf-8"))
text = data["content"][0]["text"].strip()
usage = data.get("usage", {})
print(json.dumps({
    "msg": text,
    "model": model,
    "input_tokens": usage.get("input_tokens", 0),
    "cache_read_tokens": usage.get("cache_read_input_tokens", 0),
    "output_tokens": usage.get("output_tokens", 0),
}))
PY
)"
  USED_PROVIDER="anthropic-api"
  parse_provider_json "$resp"
}

call_ollama() {
  local host="${OLLAMA_HOST:-http://127.0.0.1:11434}"
  local model="${MODEL_OVERRIDE:-qwen2.5-coder:3b}"
  local resp
  resp="$(python3 - "$SYSTEM_PROMPT" "$USER_PAYLOAD" "$host" "$model" <<'PY'
import json, sys, urllib.request

sys_prompt, payload, host, model = sys.argv[1:5]
url = host.rstrip("/") + "/api/generate"
body = json.dumps({
    "model": model,
    "system": sys_prompt,
    "prompt": payload,
    "stream": False,
    "options": {"temperature": 0.1, "num_predict": 80},
}).encode("utf-8")
req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
with urllib.request.urlopen(req, timeout=30) as r:
    data = json.loads(r.read().decode("utf-8"))
print(json.dumps({
    "msg": data.get("response", "").strip(),
    "model": model,
    "input_tokens": data.get("prompt_eval_count", 0),
    "cache_read_tokens": 0,
    "output_tokens": data.get("eval_count", 0),
}))
PY
)"
  USED_PROVIDER="ollama"
  parse_provider_json "$resp"
}

agy_model_has_effort_suffix() {
  [[ "$1" =~ -(low|medium|high|xhigh|max)$ ]]
}

is_agy_model_error() {
  (
    shopt -s nocasematch
    [[ "$1" == *"invalid model selection"* \
      || "$1" == *"not recognized as a known model"* \
      || "$1" == *"unknown model"* \
      || "$1" == *"unsupported model"* \
      || "$1" == *"--effort is not supported"* \
      || "$1" =~ model[[:space:]]+.*[[:space:]]+(not[[:space:]]+found|unavailable) ]]
  )
}

is_agy_effort_error() {
  (
    shopt -s nocasematch
    [[ "$1" == *"--effort is not supported"* \
      || "$1" == *"invalid effort"* \
      || "$1" == *"unsupported effort"* ]]
  )
}

fetch_agy_models() {
  local raw
  raw="$(agy models 2>/dev/null || true)"
  python3 - "$raw" <<'PY'
import re, sys

raw = sys.argv[1]
ansi_re = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
id_re = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/-]*$")
skip_prefixes = ("available", "fetching", "usage:", "error:", "---")

seen = set()
for line in raw.splitlines():
    line = ansi_re.sub("", line)
    if "\r" in line:
        line = line.split("\r")[-1]
    line = line.strip()
    if not line or line.lower().startswith(skip_prefixes):
        continue
    parts = line.split(None, 1)
    model_id = parts[0]
    if not id_re.match(model_id):
        continue
    display = parts[1].strip() if len(parts) > 1 else model_id
    if model_id not in seen:
        seen.add(model_id)
        print(f"{model_id}\t{display}")
PY
}

recommend_agy_model_index() {
  local failed_model="$1"
  python3 -c '
import sys

failed = sys.argv[1].strip()
models = [ln.strip() for ln in sys.stdin if ln.strip()]
if not models:
    print(1)
    sys.exit(0)

def score(m: str) -> int:
    ml = m.lower()
    is_low = ml.endswith("-low")
    if "flash-lite" in ml and is_low:
        return 0
    if "flash-lite" in ml:
        return 1
    if "flash" in ml and is_low:
        return 2
    if "flash" in ml:
        return 3
    if ("haiku" in ml or "mini" in ml) and is_low:
        return 4
    if "haiku" in ml or "mini" in ml:
        return 5
    if "gemini" in ml and is_low:
        return 6
    if is_low:
        return 7
    return 8

candidates = [(score(m), i + 1, m) for i, m in enumerate(models) if m != failed]
if not candidates:
    candidates = [(score(m), i + 1, m) for i, m in enumerate(models)]
candidates.sort(key=lambda item: (item[0], item[1]))
print(candidates[0][1])
' "$failed_model"
}

run_agy_once() {
  local model="$1"
  local full_prompt="$2"
  local use_effort="$3"

  local tmp_dir="${TMPDIR:-/tmp}"
  tmp_dir="${tmp_dir%/}"
  local err_file
  err_file="$(mktemp "${tmp_dir}/smart-push.XXXXXX")"
  local args=(-p "$full_prompt" --model "$model")
  if [[ "$use_effort" -eq 1 ]]; then
    args+=(--effort low)
  fi
  args+=(--disable-slash-commands --output-format json)

  local rc=0
  local stdout_out=""
  if stdout_out="$(agy "${args[@]}" 2>"$err_file")"; then
    rc=0
  else
    rc=$?
  fi
  local stderr_out=""
  stderr_out="$(cat "$err_file")"
  rm -f "$err_file"

  AGY_LAST_RC="$rc"
  AGY_LAST_JSON_OUT="$stdout_out"
  AGY_LAST_ERR=""
  AGY_LAST_PARSED=""

  local parsed_out=""
  if ! parsed_out="$(python3 - "$stdout_out" "$stderr_out" "$model" "$rc" <<'PY'
import json, sys

stdout_out, stderr_out, model, rc_str = sys.argv[1:5]
rc = int(rc_str)

lines = [ln.strip() for ln in stdout_out.splitlines() if ln.strip().startswith("{")]
data = None
if lines:
    try:
        data = json.loads(lines[-1])
    except json.JSONDecodeError:
        data = None

json_err = ""
status = ""
resp = ""
usage = {}
if isinstance(data, dict):
    status = str(data.get("status", ""))
    json_err = str(data.get("error", "") or "").strip()
    resp = str(data.get("response", "") or "").strip()
    if isinstance(data.get("usage"), dict):
        usage = data["usage"]

err_parts = []
if stderr_out.strip():
    err_parts.append(stderr_out.strip())
if json_err and json_err not in stderr_out:
    err_parts.append(json_err)
combined_err = "\n".join(err_parts).strip()

ok = (rc == 0 and isinstance(data, dict) and status != "ERROR" and not json_err and bool(resp))
parsed = ""
if ok:
    parsed = json.dumps({
        "msg": resp,
        "model": model,
        "input_tokens": usage.get("input_tokens", 0),
        "cache_read_tokens": usage.get("cache_read_tokens", 0),
        "output_tokens": usage.get("output_tokens", 0),
    })

def escape_field(value):
    return (
        value.replace("\x00", "")
        .replace("\\", "\\\\")
        .replace("\r", "\\r")
        .replace("\n", "\\n")
    )

print(1 if ok else 0)
print(escape_field(combined_err))
print(escape_field(parsed))
print("END")
PY
)"; then
    AGY_LAST_ERR="failed to parse agy CLI output"
    return 1
  fi

  local ok=0 esc_err="" esc_parsed="" sentinel=""
  if ! {
    IFS= read -r ok &&
    IFS= read -r esc_err &&
    IFS= read -r esc_parsed &&
    IFS= read -r sentinel
  } <<< "$parsed_out" || [[ "$sentinel" != "END" ]]; then
    AGY_LAST_ERR="malformed parsed agy CLI output"
    return 1
  fi

  printf -v AGY_LAST_ERR '%b' "$esc_err"
  printf -v AGY_LAST_PARSED '%b' "$esc_parsed"
  [[ "$ok" -eq 1 ]]
}

call_agy_cli() {
  local model=""
  if [[ -n "$MODEL_OVERRIDE" ]]; then
    model="$MODEL_OVERRIDE"
  else
    local saved_model=""
    saved_model="$(load_saved_model agy)"
    model="${saved_model:-gemini-3.8-flash-low}"
  fi

  local full_prompt="${SYSTEM_PROMPT}
CRITICAL: Do NOT call any tools or shell commands. Everything you need is below. Reply immediately in 1 turn with ONLY the commit message line.

${USER_PAYLOAD}"

  local -a model_ids=()
  local -a model_labels=()
  local models_loaded=0
  local chosen_via_recovery=0
  local auto_fallback_tried=0
  local attempt=0
  local max_attempts=5

  while [[ "$attempt" -lt "$max_attempts" ]]; do
    attempt=$((attempt + 1))
    local use_effort=1
    if agy_model_has_effort_suffix "$model"; then
      use_effort=0
    fi

    local succeeded=0
    if run_agy_once "$model" "$full_prompt" "$use_effort"; then
      succeeded=1
    elif [[ "$use_effort" -eq 1 ]] && is_agy_effort_error "$AGY_LAST_ERR"; then
      if run_agy_once "$model" "$full_prompt" 0; then
        succeeded=1
      fi
    fi

    if [[ "$succeeded" -eq 1 ]]; then
      if [[ "$chosen_via_recovery" -eq 1 && -z "$MODEL_OVERRIDE" ]]; then
        save_default_model agy "$model"
        echo "[smart-push] Saved '${model}' as default agy model (${CONFIG_DIR}/agy.model)." >&2
      fi
      USED_PROVIDER="agy"
      parse_provider_json "$AGY_LAST_PARSED" || return 1
      return 0
    fi

    if ! is_agy_model_error "$AGY_LAST_ERR"; then
      echo "[smart-push] Error calling agy CLI: ${AGY_LAST_ERR}" >&2
      exit 1
    fi

    if [[ "$models_loaded" -eq 0 ]]; then
      local models_tsv=""
      models_tsv="$(fetch_agy_models)"
      local mid mlabel
      while IFS=$'\t' read -r mid mlabel; do
        [[ -z "$mid" ]] && continue
        model_ids+=("$mid")
        model_labels+=("${mlabel:-$mid}")
      done <<< "$models_tsv"
      models_loaded=1
    fi

    local count="${#model_ids[@]}"
    if [[ "$count" -eq 0 ]]; then
      echo "[smart-push] Error calling agy CLI: ${AGY_LAST_ERR}" >&2
      echo "[smart-push] Could not retrieve available models from 'agy models'." >&2
      exit 1
    fi

    local rec_idx
    rec_idx="$(printf '%s\n' "${model_ids[@]}" | recommend_agy_model_index "$model")"

    if [[ "$AUTO_CONFIRM" -eq 1 ]]; then
      if [[ -n "$MODEL_OVERRIDE" ]]; then
        echo "[smart-push] Error: agy model '${model}' is invalid: ${AGY_LAST_ERR%%$'\n'*}" >&2
        echo "[smart-push] Available agy models:" >&2
        local i
        for ((i = 0; i < count; i++)); do
          printf "  %-32s %s\n" "${model_ids[$i]}" "${model_labels[$i]}" >&2
        done
        exit 1
      fi
      if [[ "$auto_fallback_tried" -eq 1 ]]; then
        echo "[smart-push] Error calling agy CLI: ${AGY_LAST_ERR}" >&2
        exit 1
      fi
      local fallback_model="${model_ids[$((rec_idx - 1))]}"
      echo "[smart-push] Model '${model}' unavailable for 'agy'; auto-selecting '${fallback_model}'." >&2
      model="$fallback_model"
      chosen_via_recovery=1
      auto_fallback_tried=1
      continue
    fi

    local first_err_line="${AGY_LAST_ERR%%$'\n'*}"
    echo "[smart-push] ${first_err_line}" >&2
    echo "[smart-push] Available agy models:" >&2
    local i marker
    for ((i = 0; i < count; i++)); do
      marker=""
      if [[ $((i + 1)) -eq "$rec_idx" ]]; then
        marker=" [recommended]"
      fi
      printf "  %2d) %-32s %s%s\n" "$((i + 1))" "${model_ids[$i]}" "${model_labels[$i]}" "$marker" >&2
    done

    local selected_model=""
    while [[ -z "$selected_model" ]]; do
      printf "Select model [1-%d, Enter=%d, q=cancel]: " "$count" "$rec_idx" >&2
      local choice=""
      if ! read -r choice; then
        echo "" >&2
        echo "[smart-push] Aborted (no input)." >&2
        exit 1
      fi
      choice="${choice#"${choice%%[![:space:]]*}"}"
      choice="${choice%"${choice##*[![:space:]]}"}"
      if [[ -z "$choice" ]]; then
        selected_model="${model_ids[$((rec_idx - 1))]}"
      elif [[ "$choice" =~ ^(q|Q|quit|cancel)$ ]]; then
        echo "[smart-push] Aborted." >&2
        exit 1
      elif [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" -ge 1 && "$choice" -le "$count" ]]; then
        selected_model="${model_ids[$((choice - 1))]}"
      else
        local j
        for ((j = 0; j < count; j++)); do
          if [[ "${model_ids[$j]}" == "$choice" ]]; then
            selected_model="$choice"
            break
          fi
        done
      fi
      if [[ -z "$selected_model" ]]; then
        echo "[smart-push] Invalid selection '${choice}'. Enter 1-${count}, a model ID, or 'q'." >&2
      fi
    done

    model="$selected_model"
    chosen_via_recovery=1
  done

  echo "[smart-push] Error: exceeded maximum agy model selection attempts." >&2
  exit 1
}

call_claude_cli() {
  local model="${MODEL_OVERRIDE:-haiku}"
  local full_prompt="${SYSTEM_PROMPT}
CRITICAL: Do NOT use any tools. Reply immediately with ONLY the single-line commit message.

${USER_PAYLOAD}"
  local out
  out="$(claude -p "$full_prompt" --model "$model" --tools "")"
  USED_PROVIDER="claude"
  USED_MODEL="$model"
  RAW_MSG="$out"
}

call_gemini_cli() {
  local model="${MODEL_OVERRIDE:-gemini-2.5-flash}"
  local full_prompt="${SYSTEM_PROMPT}

${USER_PAYLOAD}"
  local out
  out="$(gemini -p "$full_prompt" -m "$model")"
  USED_PROVIDER="gemini-cli"
  USED_MODEL="$model"
  RAW_MSG="$out"
}

call_codex_cli() {
  local full_prompt="${SYSTEM_PROMPT}

${USER_PAYLOAD}"
  local out
  out="$(codex exec "$full_prompt")"
  USED_PROVIDER="codex"
  USED_MODEL="${MODEL_OVERRIDE:-codex-mini}"
  RAW_MSG="$out"
}

call_copilot_cli() {
  local model="${MODEL_OVERRIDE:-gpt-4.1}"
  local full_prompt="${SYSTEM_PROMPT}
CRITICAL: Do NOT call any tools or shell commands. Everything you need is below. Reply immediately in 1 turn with ONLY the single-line commit message.

${USER_PAYLOAD}"
  local out
  if [[ -n "$MODEL_OVERRIDE" ]]; then
    out="$(copilot -p "$full_prompt" --model "$model" --silent)"
  elif ! out="$(copilot -p "$full_prompt" --model "$model" --silent 2>/dev/null)" || [[ -z "${out//[$' \t\r\n']/}" ]]; then
    out="$(copilot -p "$full_prompt" --silent)"
    model="default"
  fi
  USED_PROVIDER="copilot"
  USED_MODEL="$model"
  RAW_MSG="$out"
}

call_mock_provider() {
  USED_PROVIDER="mock"
  USED_MODEL="mock-deterministic"
  INPUT_TOKENS=120
  CACHE_READ_TOKENS=0
  OUTPUT_TOKENS=8
  RAW_MSG="${SMART_PUSH_MOCK_MSG:-chore: update repository files}"
}

parse_provider_json() {
  local json_payload="${1-}"
  local encoded=""
  if ! encoded="$(python3 - "$json_payload" <<'PY'
import json, sys

try:
    d = json.loads(sys.argv[1])
except json.JSONDecodeError as exc:
    print(f"[smart-push] Error: invalid provider JSON: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(d, dict):
    print("[smart-push] Error: provider JSON must be a JSON object.", file=sys.stderr)
    sys.exit(1)

def parse_str(key, allow_scalar=False):
    val = d.get(key, "")
    if val is None:
        return ""
    if isinstance(val, str):
        return val
    if allow_scalar and not isinstance(val, bool) and isinstance(val, (int, float)):
        return str(val)
    raise ValueError(f"field '{key}' must be a string, got {type(val).__name__}")

def parse_int(key):
    val = d.get(key, 0)
    if val is None or val == "":
        return 0
    if isinstance(val, bool):
        raise ValueError(f"field '{key}' must be an integer, got bool")
    try:
        return int(val)
    except (TypeError, ValueError):
        raise ValueError(f"field '{key}' must be an integer, got {val!r}")

def escape_field(value):
    return (
        value.replace("\x00", "")
        .replace("\\", "\\\\")
        .replace("\r", "\\r")
        .replace("\n", "\\n")
    )

try:
    msg = parse_str("msg")
    model = parse_str("model", allow_scalar=True)
    input_tokens = parse_int("input_tokens")
    cache_read_tokens = parse_int("cache_read_tokens")
    output_tokens = parse_int("output_tokens")
except ValueError as exc:
    print(f"[smart-push] Error: invalid provider JSON: {exc}", file=sys.stderr)
    sys.exit(1)

print(input_tokens)
print(cache_read_tokens)
print(output_tokens)
print(escape_field(model))
print(escape_field(msg))
print("END")
PY
)"; then
    return 1
  fi

  local parsed_in="" parsed_cache="" parsed_out="" esc_model="" esc_msg="" sentinel=""
  if ! {
    IFS= read -r parsed_in &&
    IFS= read -r parsed_cache &&
    IFS= read -r parsed_out &&
    IFS= read -r esc_model &&
    IFS= read -r esc_msg &&
    IFS= read -r sentinel
  } <<< "$encoded" || [[ "$sentinel" != "END" ]]; then
    echo "[smart-push] Error: malformed parsed provider response." >&2
    return 1
  fi

  local parsed_model="" parsed_msg=""
  printf -v parsed_model '%b' "$esc_model"
  printf -v parsed_msg '%b' "$esc_msg"

  RAW_MSG="$parsed_msg"
  USED_MODEL="$parsed_model"
  INPUT_TOKENS="$parsed_in"
  CACHE_READ_TOKENS="$parsed_cache"
  OUTPUT_TOKENS="$parsed_out"
}

select_and_generate() {
  case "$PROVIDER" in
    mock) call_mock_provider ;;
    gemini-api) call_gemini_api ;;
    openai-api) call_openai_compatible_api "openai-api" "${OPENAI_BASE_URL:-https://api.openai.com/v1}" "OPENAI_API_KEY" "gpt-4o-mini" ;;
    openrouter-api) call_openai_compatible_api "openrouter-api" "https://openrouter.ai/api/v1" "OPENROUTER_API_KEY" "google/gemini-2.5-flash-lite" ;;
    anthropic-api) call_anthropic_api ;;
    ollama) call_ollama ;;
    agy) call_agy_cli ;;
    claude) call_claude_cli ;;
    gemini-cli) call_gemini_cli ;;
    codex) call_codex_cli ;;
    copilot) call_copilot_cli ;;
    auto)
      if [[ -n "${GEMINI_API_KEY:-}" ]]; then
        call_gemini_api
      elif [[ -n "${OPENAI_API_KEY:-}" ]]; then
        call_openai_compatible_api "openai-api" "${OPENAI_BASE_URL:-https://api.openai.com/v1}" "OPENAI_API_KEY" "gpt-4o-mini"
      elif [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
        call_anthropic_api
      elif [[ -n "${OPENROUTER_API_KEY:-}" ]]; then
        call_openai_compatible_api "openrouter-api" "https://openrouter.ai/api/v1" "OPENROUTER_API_KEY" "google/gemini-2.5-flash-lite"
      elif command -v agy >/dev/null 2>&1; then
        call_agy_cli
      elif command -v claude >/dev/null 2>&1; then
        call_claude_cli
      elif command -v gemini >/dev/null 2>&1; then
        call_gemini_cli
      elif command -v codex >/dev/null 2>&1; then
        call_codex_cli
      elif command -v copilot >/dev/null 2>&1; then
        call_copilot_cli
      elif command -v ollama >/dev/null 2>&1; then
        call_ollama
      else
        echo "[smart-push] Error: No AI CLI (agy, claude, gemini, codex, copilot, ollama) or API key (GEMINI_API_KEY, OPENAI_API_KEY, ANTHROPIC_API_KEY, OPENROUTER_API_KEY) found." >&2
        exit 1
      fi
      ;;
    *)
      echo "[smart-push] Error: Unsupported provider '${PROVIDER}'." >&2
      exit 2
      ;;
  esac
}

select_and_generate

# 6. Sanitize & Enforce Conventional Commit Format
COMMIT_MSG="$(python3 - "$RAW_MSG" "$SCOPE_HINT" <<'PY'
import re, sys

raw = sys.argv[1].strip()
scope_hint = sys.argv[2].strip()

# Strip markdown fences and surrounding quotes/backticks
lines = [ln.strip().strip("`\"'") for ln in raw.splitlines() if ln.strip() and not ln.strip().startswith("```")]
candidate = lines[0] if lines else ""

cc_re = re.compile(r"^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([a-zA-Z0-9_./-]+\))?!?:\s+.+")
if not cc_re.match(candidate):
    # Extract if embedded later in lines
    for ln in lines:
        if cc_re.match(ln):
            candidate = ln
            break
    else:
        prefix = f"chore({scope_hint})" if scope_hint else "chore"
        cleaned = re.sub(r"\s+", " ", candidate).strip(" .") or "update project files"
        candidate = f"{prefix}: {cleaned[:60]}"

# Enforce max 72 chars cleanly without trailing period
candidate = candidate.rstrip(".")
if len(candidate) > 72:
    candidate = candidate[:69].rstrip() + "..."

print(candidate)
PY
)"

if [[ "$DRY_RUN" -eq 1 ]]; then
  END_NS="$(python3 -c 'import time; print(time.time_ns())')"
  DURATION_MS=$(( (END_NS - START_NS) / 1000000 ))
  echo "[smart-push] Dry-run (${USED_PROVIDER}/${USED_MODEL}, ${DURATION_MS}ms, in=${INPUT_TOKENS} cache=${CACHE_READ_TOKENS} out=${OUTPUT_TOKENS}):"
  echo "  ${COMMIT_MSG}"
  if [[ -n "$METRICS_JSON" ]]; then
    python3 - "$METRICS_JSON" "$USED_PROVIDER" "$USED_MODEL" "$DURATION_MS" "$DIFF_CHARS" "$INPUT_TOKENS" "$CACHE_READ_TOKENS" "$OUTPUT_TOKENS" "" "$COMMIT_MSG" <<'PY'
import json, sys
path, prov, mod, dur, dchars, inp, cache, out, sha, msg = sys.argv[1:11]
with open(path, "w", encoding="utf-8") as f:
    json.dump({
        "dry_run": True,
        "provider": prov,
        "model": mod,
        "duration_ms": int(dur),
        "diff_chars": int(dchars),
        "input_tokens": int(inp),
        "cache_read_tokens": int(cache),
        "output_tokens": int(out),
        "commit_sha": sha,
        "commit_message": msg,
    }, f, indent=2)
PY
  fi
  exit 0
fi

# 7. Interactive Confirmation (unless --yes)
if [[ "$AUTO_CONFIRM" -eq 0 ]]; then
  echo "[smart-push] Proposed commit (${USED_PROVIDER}/${USED_MODEL}):"
  echo "  ${COMMIT_MSG}"
  printf "Proceed with commit%s? [Y/n/e(dit)] " "$( [[ "$COMMIT_ONLY" -eq 1 ]] && echo "" || echo " & push" )"
  read -r REPLY
  case "${REPLY:-Y}" in
    [Yy]*|"") ;;
    [Ee]*)
      printf "Enter commit message: "
      read -r EDITED_MSG
      [[ -n "$EDITED_MSG" ]] && COMMIT_MSG="$EDITED_MSG"
      ;;
    *)
      echo "[smart-push] Aborted."
      exit 1
      ;;
  esac
fi

git commit -m "$COMMIT_MSG" >/dev/null
COMMIT_SHA="$(git rev-parse --short HEAD)"

PUSH_STATE="local-only"
if [[ "$COMMIT_ONLY" -eq 0 ]]; then
  if git rev-parse --abbrev-ref --symbolic-full-name "@{u}" >/dev/null 2>&1; then
    git push >/dev/null 2>&1
  else
    git push -u origin "$BRANCH" >/dev/null 2>&1
  fi
  PUSH_STATE="pushed -> origin/${BRANCH}"
fi

END_NS="$(python3 -c 'import time; print(time.time_ns())')"
DURATION_MS=$(( (END_NS - START_NS) / 1000000 ))

if [[ -n "$METRICS_JSON" ]]; then
  python3 - "$METRICS_JSON" "$USED_PROVIDER" "$USED_MODEL" "$DURATION_MS" "$DIFF_CHARS" "$INPUT_TOKENS" "$CACHE_READ_TOKENS" "$OUTPUT_TOKENS" "$COMMIT_SHA" "$COMMIT_MSG" <<'PY'
import json, sys
path, prov, mod, dur, dchars, inp, cache, out, sha, msg = sys.argv[1:11]
with open(path, "w", encoding="utf-8") as f:
    json.dump({
        "dry_run": False,
        "provider": prov,
        "model": mod,
        "duration_ms": int(dur),
        "diff_chars": int(dchars),
        "input_tokens": int(inp),
        "cache_read_tokens": int(cache),
        "output_tokens": int(out),
        "commit_sha": sha,
        "commit_message": msg,
    }, f, indent=2)
PY
fi

echo "[smart-push] ${COMMIT_SHA} (${PUSH_STATE}, ${USED_PROVIDER}/${USED_MODEL}, ${DURATION_MS}ms): ${COMMIT_MSG}"
