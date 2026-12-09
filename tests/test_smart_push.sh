#!/usr/bin/env bash
# Automated test suite for smart-push.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SMART_PUSH="${REPO_ROOT}/skills/smart-push/scripts/smart-push.sh"
TMP_BASE="$(mktemp -d)"
trap 'rm -rf "$TMP_BASE"' EXIT

pass() { echo "[PASS] $1"; }
fail() { echo "[FAIL] $1" >&2; exit 1; }

setup_fixture_repo() {
  local dir="$1"
  local remote="${dir}-remote.git"
  git init --bare -b main "$remote" >/dev/null
  git init -b main "$dir" >/dev/null
  git -C "$dir" config user.name "Test Bot"
  git -C "$dir" config user.email "bot@example.com"
  git -C "$dir" remote add origin "$remote"
}

# Test 1: Commit + Push with mock provider & metrics JSON
T1="${TMP_BASE}/t1"
setup_fixture_repo "$T1"
echo "export const add = (a, b) => a + b;" > "${T1}/math.js"
SMART_PUSH_MOCK_MSG='```
feat(math): add addition helper.
```' "$SMART_PUSH" --yes --dir "$T1" --provider mock --metrics-json "${T1}/metrics.json" >/dev/null

LAST_MSG="$(git -C "$T1" log -1 --pretty=%s)"
[[ "$LAST_MSG" == "feat(math): add addition helper" ]] || fail "Expected sanitized message, got: $LAST_MSG"
REMOTE_HEAD="$(git --git-dir="${T1}-remote.git" log -1 --pretty=%s)"
[[ "$REMOTE_HEAD" == "feat(math): add addition helper" ]] || fail "Expected remote push, got: $REMOTE_HEAD"
[[ -f "${T1}/metrics.json" ]] || fail "Expected metrics.json to be written"
pass "Sanitizes markdown/period, commits, pushes to origin, and writes metrics JSON"

# Test 2: Secret Leak Guard blocks staged GitHub token BEFORE calling provider
T2="${TMP_BASE}/t2"
setup_fixture_repo "$T2"
# Construct synthetic token at runtime so static secret scanners do not flag this test file
FAKE_PAT="ghp_$(printf '1%.0s' {1..36})"
echo "TOKEN=${FAKE_PAT}" > "${T2}/config.txt"
if "$SMART_PUSH" --yes --dir "$T2" --provider mock >/dev/null 2>&1; then
  fail "Expected secret leak guard to block fake GitHub PAT"
fi
pass "Secret Leak Guard blocks staged tokens before LLM call or commit"

# Test 3: Secret Leak Guard blocks .env files while allowing .env.example
T3="${TMP_BASE}/t3"
setup_fixture_repo "$T3"
echo "API_URL=https://api.example.com" > "${T3}/.env.example"
"$SMART_PUSH" --yes --dir "$T3" --provider mock >/dev/null
echo "SECRET=topsecret" > "${T3}/.env"
if "$SMART_PUSH" --yes --dir "$T3" --provider mock >/dev/null 2>&1; then
  fail "Expected .env file to be blocked"
fi
pass "Secret Leak Guard allows .env.example and blocks .env"

# Test 4: Preserves partial staging when user already ran git add
T4="${TMP_BASE}/t4"
setup_fixture_repo "$T4"
echo "staged" > "${T4}/a.txt"
echo "unstaged" > "${T4}/b.txt"
git -C "$T4" add a.txt
SMART_PUSH_MOCK_MSG="feat: add file a" "$SMART_PUSH" --yes --dir "$T4" --provider mock >/dev/null
[[ -z "$(git -C "$T4" ls-files b.txt)" ]] || fail "Expected unstaged b.txt not to be committed when index was non-empty"
pass "Preserves partial git index when files are already staged"

# Test 5: Multi-repo / Monorepo safety & --all-subrepos support
T5="${TMP_BASE}/t5-meta"
setup_fixture_repo "$T5"
echo "/*
!/.gitignore" > "${T5}/.gitignore"
SMART_PUSH_MOCK_MSG="chore: init meta repo" "$SMART_PUSH" --yes --dir "$T5" --provider mock >/dev/null

setup_fixture_repo "${T5}/service-a"
setup_fixture_repo "${T5}/service-b"
echo "package a" > "${T5}/service-a/main.go"
echo "package b" > "${T5}/service-b/main.go"

# Running in --yes mode on clean parent must NOT silently guess; it must report dirty sub-repos
if "$SMART_PUSH" --yes --dir "$T5" --provider mock >/dev/null 2>&1; then
  fail "Expected clean meta-repo root with dirty subrepos to prompt/exit in non-interactive mode without --dir"
fi

# Positional subrepo path works: smart-push <path>
SMART_PUSH_MOCK_MSG="feat(a): init service a" "$SMART_PUSH" --yes --provider mock "${T5}/service-a" >/dev/null
[[ "$(git --git-dir="${T5}/service-a-remote.git" log -1 --pretty=%s)" == "feat(a): init service a" ]] || fail "Positional path push failed"

# --all-subrepos commits & pushes remaining dirty child repos independently
SMART_PUSH_MOCK_MSG="feat(b): init service b" "$SMART_PUSH" --yes --dir "$T5" --all-subrepos --provider mock >/dev/null
[[ "$(git --git-dir="${T5}/service-b-remote.git" log -1 --pretty=%s)" == "feat(b): init service b" ]] || fail "--all-subrepos push failed"
pass "Handles multi-repo / monorepo boundaries, positional paths, and --all-subrepos safely"

# Test 6: SKILL.md frontmatter is strict, flat, and Copilot-compatible
SKILL_MD="${REPO_ROOT}/skills/smart-push/SKILL.md"
python3 - "$SKILL_MD" <<'PY' || fail "SKILL.md frontmatter validation failed"
import pathlib
import re
import sys

skill_path = pathlib.Path(sys.argv[1])
raw = skill_path.read_bytes()

assert raw.startswith(b"---\n"), "SKILL.md must start at byte 0 with '---\\n' (no BOM, whitespace, or CRLF)"
assert b"\r\n" not in raw, "SKILL.md must use LF line endings, not CRLF"

text = raw.decode("utf-8")
lines = text.splitlines()
end_idx = None
for i in range(1, len(lines)):
    if lines[i] == "---":
        end_idx = i
        break
assert end_idx is not None, "Missing closing '---' frontmatter delimiter"

fm_lines = lines[1:end_idx]
assert fm_lines, "Frontmatter must not be empty"

fields = {}
for line in fm_lines:
    assert not line.startswith((" ", "\t")), f"Indented/nested YAML line not allowed for Copilot compatibility: {line!r}"
    assert ":" in line, f"Malformed frontmatter line (missing ':'): {line!r}"
    key, val = line.split(":", 1)
    key = key.strip()
    val = val.strip()
    assert val != "", f"Empty-value block header not allowed in frontmatter: {key!r}"
    fields[key] = val

parent_dir = skill_path.parent.name
name = fields.get("name", "").strip("\"'")
assert name == parent_dir, f"name {name!r} must match parent directory {parent_dir!r}"
assert len(name) <= 64, "name must be <= 64 chars"
assert re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", name), f"Invalid kebab-case name: {name!r}"

desc = fields.get("description", "")
assert desc, "description is required"
unquoted_desc = desc.strip("\"'")
assert 0 < len(unquoted_desc) <= 1024, "description must be 1..1024 chars"
if not ((desc.startswith('"') and desc.endswith('"')) or (desc.startswith("'") and desc.endswith("'"))):
    assert ": " not in desc, "Unquoted description must not contain ': '"

if "compatibility" in fields:
    compat = fields["compatibility"]
    assert len(compat.strip("\"'")) <= 500, "compatibility must be <= 500 chars"
    if not ((compat.startswith('"') and compat.endswith('"')) or (compat.startswith("'") and compat.endswith("'"))):
        assert ": " not in compat, "Unquoted compatibility must not contain ': '"

try:
    import yaml  # type: ignore
except ImportError:
    yaml = None

if yaml is not None:
    parsed = yaml.safe_load("\n".join(fm_lines))
    assert isinstance(parsed, dict), "PyYAML must parse frontmatter as a mapping"
    assert parsed.get("name") == name, "PyYAML parsed name mismatch"
    assert parsed.get("description") == unquoted_desc, "PyYAML parsed description mismatch"
PY
pass "SKILL.md frontmatter is flat, UTF-8 without BOM, and Copilot-compatible"

# Test 7: GitHub Copilot CLI provider support (explicit, --model override, fallback, and auto)
COPILOT_BIN="${TMP_BASE}/copilot-only-bin"
mkdir -p "$COPILOT_BIN"
for cmd in env bash dirname basename python3 git grep; do
  resolved="$(command -v "$cmd")"
  ln -s "$resolved" "${COPILOT_BIN}/${cmd}"
done

cat > "${COPILOT_BIN}/copilot" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

has_prompt=0
has_silent=0
model=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--prompt)
      has_prompt=1
      shift 2
      ;;
    --model)
      model="${2:-}"
      shift 2
      ;;
    --silent|-s)
      has_silent=1
      shift
      ;;
    *)
      shift
      ;;
  esac
done

if [[ "$has_prompt" -ne 1 || "$has_silent" -ne 1 ]]; then
  echo "copilot stub: missing -p or --silent" >&2
  exit 2
fi

if [[ -n "${COPILOT_LOG:-}" ]]; then
  echo "model=${model:-<none>} silent=${has_silent}" >> "$COPILOT_LOG"
fi

if [[ -n "${COPILOT_FAIL_MODEL:-}" && "$model" == "${COPILOT_FAIL_MODEL}" ]]; then
  echo "copilot stub: model ${model} unavailable" >&2
  exit 1
fi

echo "${COPILOT_MOCK_MSG:-feat(copilot): generate commit via copilot cli}"
EOF
chmod +x "${COPILOT_BIN}/copilot"

T7="${TMP_BASE}/t7"
setup_fixture_repo "$T7"

# 7a: Explicit --provider copilot uses default gpt-4.1
echo "console.log('a');" > "${T7}/a.js"
COPILOT_LOG="${T7}/copilot.log" PATH="$COPILOT_BIN" \
  "$SMART_PUSH" --yes --dir "$T7" --provider copilot --metrics-json "${T7}/metrics-7a.json" >/dev/null
[[ "$(git -C "$T7" log -1 --pretty=%s)" == "feat(copilot): generate commit via copilot cli" ]] || fail "7a: local commit mismatch"
[[ "$(git --git-dir="${T7}-remote.git" log -1 --pretty=%s)" == "feat(copilot): generate commit via copilot cli" ]] || fail "7a: remote commit mismatch"
grep -q "model=gpt-4.1 silent=1" "${T7}/copilot.log" || fail "7a: expected --model gpt-4.1 and --silent in copilot call"
python3 - "${T7}/metrics-7a.json" <<'PY' || fail "7a: metrics.json mismatch"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["provider"] == "copilot", d
assert d["model"] == "gpt-4.1", d
PY

# 7b: Explicit --model override
echo "console.log('b');" > "${T7}/b.js"
COPILOT_LOG="${T7}/copilot-7b.log" COPILOT_MOCK_MSG="feat(copilot): use custom model" PATH="$COPILOT_BIN" \
  "$SMART_PUSH" --yes --dir "$T7" --provider copilot --model gpt-5-mini --metrics-json "${T7}/metrics-7b.json" >/dev/null
grep -q "model=gpt-5-mini silent=1" "${T7}/copilot-7b.log" || fail "7b: expected --model gpt-5-mini"
python3 - "${T7}/metrics-7b.json" <<'PY' || fail "7b: metrics.json mismatch"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["provider"] == "copilot", d
assert d["model"] == "gpt-5-mini", d
PY

# 7c: Default model fallback when gpt-4.1 fails and no --model override was passed
echo "console.log('c');" > "${T7}/c.js"
COPILOT_LOG="${T7}/copilot-7c.log" COPILOT_FAIL_MODEL="gpt-4.1" COPILOT_MOCK_MSG="feat(copilot): fallback to default model" PATH="$COPILOT_BIN" \
  "$SMART_PUSH" --yes --dir "$T7" --provider copilot --metrics-json "${T7}/metrics-7c.json" >/dev/null
grep -q "model=<none> silent=1" "${T7}/copilot-7c.log" || fail "7c: expected fallback call without --model"
python3 - "${T7}/metrics-7c.json" <<'PY' || fail "7c: metrics.json mismatch"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["provider"] == "copilot", d
assert d["model"] == "default", d
PY

# 7d: --provider auto auto-detects copilot when only copilot is available and API keys are unset
echo "console.log('d');" > "${T7}/d.js"
(
  unset GEMINI_API_KEY OPENAI_API_KEY ANTHROPIC_API_KEY OPENROUTER_API_KEY
  COPILOT_LOG="${T7}/copilot-7d.log" PATH="$COPILOT_BIN" \
    "$SMART_PUSH" --yes --dir "$T7" --dry-run --metrics-json "${T7}/metrics-7d.json" >/dev/null
)
python3 - "${T7}/metrics-7d.json" <<'PY' || fail "7d: metrics.json mismatch"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["provider"] == "copilot", d
assert d["model"] == "gpt-4.1", d
PY
pass "Supports copilot CLI provider (default model, --model override, fallback, and auto-detection)"

# Test 8: Skips gitignored nested repos in exclude pathspecs during auto-staging
T8="${TMP_BASE}/t8-ignored-nested"
setup_fixture_repo "$T8"
printf "/*\n!/.gitignore\n!/root-file.txt\n" > "${T8}/.gitignore"
SMART_PUSH_MOCK_MSG="chore: init root" "$SMART_PUSH" --yes --dir "$T8" --provider mock >/dev/null

setup_fixture_repo "${T8}/ignored-sub"
echo "hello" > "${T8}/ignored-sub/file.txt"
echo "updated" > "${T8}/root-file.txt"
SMART_PUSH_MOCK_MSG="chore: update root file" "$SMART_PUSH" --yes --dir "$T8" --provider mock >/dev/null
[[ "$(git -C "$T8" log -1 --pretty=%s)" == "chore: update root file" ]] || fail "T8: local commit mismatch"
[[ "$(git --git-dir="${T8}-remote.git" log -1 --pretty=%s)" == "chore: update root file" ]] || fail "T8: remote commit mismatch"
[[ -z "$(git -C "$T8" ls-files ignored-sub)" ]] || fail "T8: ignored-sub should not be tracked"
pass "Skips gitignored nested repos in exclude pathspecs during auto-staging"

# Test 9: agy CLI model & --effort error recovery, interactive picker, persistence, and --yes fallback
AGY_BIN="${TMP_BASE}/agy-only-bin"
mkdir -p "$AGY_BIN"
for cmd in env bash dirname basename python3 git grep mktemp rm cat mkdir; do
  resolved="$(command -v "$cmd")"
  ln -s "$resolved" "${AGY_BIN}/${cmd}"
done

cat > "${AGY_BIN}/agy" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "models" ]]; then
  if [[ -n "${AGY_MODELS_LOG:-}" ]]; then
    echo "models" >> "$AGY_MODELS_LOG"
  fi
  printf '\r⠋ Fetching available models...\n' >&2
  printf 'gemini-4-neon-high\tGemini 4 Neon (High)\n'
  printf 'gemini-4-carbon-low\tGemini 4 Carbon (Low)\n'
  printf 'claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)\n'
  exit 0
fi

model=""
effort=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--prompt|--model|--effort|--output-format)
      case "$1" in
        --model) model="${2:-}" ;;
        --effort) effort="${2:-}" ;;
      esac
      shift 2
      ;;
    --disable-slash-commands)
      shift
      ;;
    *)
      shift
      ;;
  esac
done

if [[ -n "${AGY_LOG:-}" ]]; then
  echo "model=${model:-<none>} effort=${effort:-<none>}" >> "$AGY_LOG"
fi

if [[ -n "${AGY_HARD_ERROR:-}" ]]; then
  echo "${AGY_HARD_ERROR}" >&2
  exit 1
fi

if [[ -n "${AGY_REJECT_EFFORT_MODEL:-}" && "$model" == "${AGY_REJECT_EFFORT_MODEL}" && -n "$effort" ]]; then
  err="invalid model selection (--model \"${model}\" --effort \"${effort}\"): --effort is not supported for model \"${model}\""
  echo "error: ${err}" >&2
  python3 - "$err" <<'PY'
import json, sys
print(json.dumps({"conversation_id": "", "status": "ERROR", "response": "", "error": sys.argv[1], "finished_reason": "error"}))
PY
  exit 1
fi

if [[ "$model" == "gemini-3.8-flash-low" || "$model" == "totally-wrong" ]]; then
  err="invalid model selection (--model \"${model}\" --effort \"${effort}\"): model ${model} is not recognized as a known model or custom model in settings"
  echo "error: ${err}" >&2
  python3 - "$err" <<'PY'
import json, sys
print(json.dumps({"conversation_id": "", "status": "ERROR", "response": "", "error": sys.argv[1], "finished_reason": "error"}))
PY
  exit 1
fi

python3 - "${AGY_MOCK_MSG:-feat(agy): generate commit via agy cli}" <<'PY'
import json, sys
print(json.dumps({
    "conversation_id": "test",
    "status": "SUCCESS",
    "response": sys.argv[1],
    "usage": {"input_tokens": 100, "cache_read_tokens": 0, "output_tokens": 10},
}))
PY
EOF
chmod +x "${AGY_BIN}/agy"

T9="${TMP_BASE}/t9"
setup_fixture_repo "$T9"

# 9a: Model without effort suffix fails with --effort is not supported -> retries without --effort and succeeds
echo "a" > "${T9}/a.txt"
AGY_LOG="${T9}/agy-9a.log" AGY_REJECT_EFFORT_MODEL="my-custom-model" SMART_PUSH_CONFIG_DIR="${T9}/cfg-9a" PATH="$AGY_BIN" \
  "$SMART_PUSH" --yes --dir "$T9" --provider agy --model my-custom-model --metrics-json "${T9}/metrics-9a.json" >/dev/null 2>&1
[[ "$(git -C "$T9" log -1 --pretty=%s)" == "feat(agy): generate commit via agy cli" ]] || fail "9a: commit mismatch"
[[ "$(sed -n '1p' "${T9}/agy-9a.log")" == "model=my-custom-model effort=low" ]] || fail "9a: expected 1st call with effort=low"
[[ "$(sed -n '2p' "${T9}/agy-9a.log")" == "model=my-custom-model effort=<none>" ]] || fail "9a: expected 2nd call without --effort"

# 9b: Model with effort suffix (-low) skips --effort on first call
echo "b" > "${T9}/b.txt"
AGY_LOG="${T9}/agy-9b.log" SMART_PUSH_CONFIG_DIR="${T9}/cfg-9b" PATH="$AGY_BIN" \
  "$SMART_PUSH" --yes --dir "$T9" --provider agy --model gemini-4-carbon-low --dry-run >/dev/null 2>&1
[[ "$(wc -l < "${T9}/agy-9b.log")" -eq 1 ]] || fail "9b: expected exactly 1 agy call"
[[ "$(cat "${T9}/agy-9b.log")" == "model=gemini-4-carbon-low effort=<none>" ]] || fail "9b: expected effort=<none>"

# 9c: Interactive mode (no --yes, --dry-run): pipes '2\n' -> selects gemini-4-carbon-low, persists it, and reuses on 2nd run
echo "c" > "${T9}/c.txt"
printf '2\n' | env -u GEMINI_API_KEY -u OPENAI_API_KEY -u ANTHROPIC_API_KEY -u OPENROUTER_API_KEY \
  AGY_LOG="${T9}/agy-9c-1.log" SMART_PUSH_CONFIG_DIR="${T9}/cfg-9c" PATH="$AGY_BIN" \
  "$SMART_PUSH" --dir "$T9" --provider agy --dry-run --metrics-json "${T9}/metrics-9c.json" >/dev/null 2>"${T9}/stderr-9c.log"
python3 - "${T9}/metrics-9c.json" <<'PY' || fail "9c: metrics mismatch"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["provider"] == "agy", d
assert d["model"] == "gemini-4-carbon-low", d
PY
[[ -f "${T9}/cfg-9c/agy.model" && "$(cat "${T9}/cfg-9c/agy.model")" == "gemini-4-carbon-low" ]] || fail "9c: expected saved agy.model"

AGY_LOG="${T9}/agy-9c-2.log" AGY_MODELS_LOG="${T9}/models-9c-2.log" SMART_PUSH_CONFIG_DIR="${T9}/cfg-9c" PATH="$AGY_BIN" \
  "$SMART_PUSH" --dir "$T9" --provider agy --dry-run </dev/null >/dev/null 2>&1
[[ ! -f "${T9}/models-9c-2.log" ]] || fail "9c: expected saved model to be used without calling agy models"
[[ "$(cat "${T9}/agy-9c-2.log")" == "model=gemini-4-carbon-low effort=<none>" ]] || fail "9c: expected 2nd run to use saved model"

# 9d: Interactive mode with Enter selects recommended model (gemini-4-carbon-low), and 'q' aborts cleanly
printf '\n' | AGY_LOG="${T9}/agy-9d-enter.log" SMART_PUSH_CONFIG_DIR="${T9}/cfg-9d-enter" PATH="$AGY_BIN" \
  "$SMART_PUSH" --dir "$T9" --provider agy --dry-run --metrics-json "${T9}/metrics-9d.json" >/dev/null 2>&1
python3 - "${T9}/metrics-9d.json" <<'PY' || fail "9d: expected Enter to select recommended gemini-4-carbon-low"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["model"] == "gemini-4-carbon-low", d
PY
if printf 'q\n' | SMART_PUSH_CONFIG_DIR="${T9}/cfg-9d-quit" PATH="$AGY_BIN" \
  "$SMART_PUSH" --dir "$T9" --provider agy --dry-run >/dev/null 2>&1; then
  fail "9d: expected 'q' to abort with non-zero exit"
fi

# 9e: Non-interactive (--yes) when default fails (no --model override): auto-selects recommended model & saves it
AGY_LOG="${T9}/agy-9e.log" SMART_PUSH_CONFIG_DIR="${T9}/cfg-9e" PATH="$AGY_BIN" \
  "$SMART_PUSH" --yes --dir "$T9" --provider agy --dry-run --metrics-json "${T9}/metrics-9e.json" >/dev/null 2>&1
python3 - "${T9}/metrics-9e.json" <<'PY' || fail "9e: expected auto-selected gemini-4-carbon-low"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["model"] == "gemini-4-carbon-low", d
PY
[[ -f "${T9}/cfg-9e/agy.model" && "$(cat "${T9}/cfg-9e/agy.model")" == "gemini-4-carbon-low" ]] || fail "9e: expected saved agy.model"

# 9f: Non-interactive (--yes) with explicit invalid --model totally-wrong: exits non-zero & lists available models
if SMART_PUSH_CONFIG_DIR="${T9}/cfg-9f" PATH="$AGY_BIN" \
  "$SMART_PUSH" --yes --dir "$T9" --provider agy --model totally-wrong --dry-run >/dev/null 2>"${T9}/stderr-9f.log"; then
  fail "9f: expected explicit invalid --model in --yes mode to fail"
fi
grep -q "gemini-4-carbon-low" "${T9}/stderr-9f.log" || fail "9f: expected available models listed on stderr"

# 9g: Non-model hard error exits non-zero immediately without calling agy models
if AGY_HARD_ERROR="error: connection refused" AGY_MODELS_LOG="${T9}/models-9g.log" SMART_PUSH_CONFIG_DIR="${T9}/cfg-9g" PATH="$AGY_BIN" \
  "$SMART_PUSH" --yes --dir "$T9" --provider agy --model gemini-4-carbon-low --dry-run >/dev/null 2>&1; then
  fail "9g: expected hard error to fail"
fi
[[ ! -f "${T9}/models-9g.log" ]] || fail "9g: expected agy models NOT to be called on hard error"
pass "Handles agy model/effort errors, interactive selection, persistence, and --yes fallback"

# Test 10: Hardened parse_provider_json() without eval (synthetic payloads only)
! grep -Eq '(^|[^[:alnum:]_])eval([^[:alnum:]_]|$)' "$SMART_PUSH" || fail "10: smart-push.sh must not contain eval"

PARSE_FN_FILE="${TMP_BASE}/parse_provider_json.sh"
python3 - "$SMART_PUSH" "$PARSE_FN_FILE" <<'PY'
import pathlib, re, sys

src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"(?ms)^parse_provider_json\(\)\s*\{\n.*?\n\}", src)
assert m, "Could not locate parse_provider_json() in smart-push.sh"
pathlib.Path(sys.argv[2]).write_text(m.group(0) + "\n", encoding="utf-8")
PY

bash - "$PARSE_FN_FILE" "${TMP_BASE}/inject_marker" <<'EOF' || fail "10: synthetic parse_provider_json() tests failed"
set -euo pipefail
source "$1"
INJECT_MARKER="$2"

assert_parsed() {
  local label="$1"
  local json_input="$2"
  local exp_msg="$3"
  local exp_model="$4"
  local exp_in="$5"
  local exp_cache="$6"
  local exp_out="$7"

  RAW_MSG=""
  USED_MODEL=""
  INPUT_TOKENS=-1
  CACHE_READ_TOKENS=-1
  OUTPUT_TOKENS=-1

  parse_provider_json "$json_input"

  [[ "$RAW_MSG" == "$exp_msg" ]] || { printf "10 (%s): RAW_MSG mismatch\n  exp: [%q]\n  got: [%q]\n" "$label" "$exp_msg" "$RAW_MSG" >&2; exit 1; }
  [[ "$USED_MODEL" == "$exp_model" ]] || { printf "10 (%s): USED_MODEL mismatch\n  exp: [%q]\n  got: [%q]\n" "$label" "$exp_model" "$USED_MODEL" >&2; exit 1; }
  [[ "$INPUT_TOKENS" == "$exp_in" ]] || { echo "10 ($label): INPUT_TOKENS mismatch ($INPUT_TOKENS != $exp_in)" >&2; exit 1; }
  [[ "$CACHE_READ_TOKENS" == "$exp_cache" ]] || { echo "10 ($label): CACHE_READ_TOKENS mismatch ($CACHE_READ_TOKENS != $exp_cache)" >&2; exit 1; }
  [[ "$OUTPUT_TOKENS" == "$exp_out" ]] || { echo "10 ($label): OUTPUT_TOKENS mismatch ($OUTPUT_TOKENS != $exp_out)" >&2; exit 1; }
}

# 10a: Normal single-line message
assert_parsed "normal" \
  '{"msg":"feat(auth): add token refresh","model":"gemini-2.5-flash-lite","input_tokens":123,"cache_read_tokens":45,"output_tokens":9}' \
  "feat(auth): add token refresh" "gemini-2.5-flash-lite" 123 45 9

# 10b: Multiline commit message (including blank line, trailing newline, CRLF, leading/trailing spaces, UTF-8)
multiline_msg=$'feat(core): support multiline\n\n  indented body line\r\nsecond line with äöüß 🚀\n'
multiline_json="$(python3 -c 'import json, sys; print(json.dumps({"msg": sys.argv[1], "model": "m-1", "input_tokens": 10, "cache_read_tokens": 0, "output_tokens": 20}))' "$multiline_msg")"
assert_parsed "multiline" "$multiline_json" "$multiline_msg" "m-1" 10 0 20

# 10c: Empty / omitted / null fields preserve defaults
assert_parsed "empty-object" '{}' "" "" 0 0 0
assert_parsed "empty-strings" '{"msg":"","model":"","input_tokens":"","cache_read_tokens":"","output_tokens":""}' "" "" 0 0 0
assert_parsed "null-fields" '{"msg":null,"model":null,"input_tokens":null,"cache_read_tokens":null,"output_tokens":null}' "" "" 0 0 0

# 10d: Quotes (single, double, mixed, backticks)
quotes_msg=$'fix(ui): handle '\''single'\'', "double", and `backtick` quotes'
quotes_json="$(python3 -c 'import json, sys; print(json.dumps({"msg": sys.argv[1], "model": "gpt-\"4o\"", "input_tokens": 1, "cache_read_tokens": 2, "output_tokens": 3}))' "$quotes_msg")"
assert_parsed "quotes" "$quotes_json" "$quotes_msg" 'gpt-"4o"' 1 2 3

# 10e: Literal shell metacharacters & injection attempts must never execute or expand
shell_msg="\$(touch \"${INJECT_MARKER}\") \`touch \"${INJECT_MARKER}\"\` \$HOME \${PATH} \$((1+1)) ; | & > < * ? [a-z] -n %s \\n \\r \\t \\\\ \\c \\012 \\x41"
shell_model="\$(touch \"${INJECT_MARKER}\"); echo \$PATH"
shell_json="$(python3 -c 'import json, sys; print(json.dumps({"msg": sys.argv[1], "model": sys.argv[2], "input_tokens": 7, "cache_read_tokens": 0, "output_tokens": 4}))' "$shell_msg" "$shell_model")"
assert_parsed "shell-chars" "$shell_json" "$shell_msg" "$shell_model" 7 0 4
[[ ! -e "$INJECT_MARKER" ]] || { echo "10e: shell injection occurred!" >&2; exit 1; }

# 10f: Invalid JSON and invalid field types fail clearly & abort before any commit
for bad_json in '' '{broken' '[]' '"scalar"' '{"msg":["list"]}' '{"input_tokens":"abc"}' '{"input_tokens":true}'; do
  RAW_MSG="keep-msg"
  USED_MODEL="keep-model"
  err_out=""
  if err_out="$(parse_provider_json "$bad_json" 2>&1)"; then
    echo "10f: expected failure for invalid JSON: $bad_json" >&2
    exit 1
  fi
  [[ "$err_out" == *"[smart-push] Error:"* ]] || { echo "10f: expected clear error message, got: $err_out" >&2; exit 1; }
  [[ "$RAW_MSG" == "keep-msg" && "$USED_MODEL" == "keep-model" ]] || { echo "10f: globals mutated on error" >&2; exit 1; }
done

# Verify set -e aborts immediately before reaching a subsequent commit step
if (
  set -euo pipefail
  parse_provider_json '{invalid' 2>/dev/null
  echo "SHOULD_NOT_REACH_COMMIT"
) | grep -q "SHOULD_NOT_REACH_COMMIT"; then
  echo "10f: set -e did not abort on invalid JSON!" >&2
  exit 1
fi
EOF
pass "Hardened parse_provider_json() handles multiline/quotes/shell-chars safely and rejects invalid JSON"

# Test 11: macOS Bash 3.2 compatibility guards & regression checks
python3 - "$SMART_PUSH" <<'PY' || fail "11: Bash 4+ construct detected in smart-push.sh"
import pathlib, re, sys

lines = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
in_py = False
patterns = [
    ("mapfile/readarray", re.compile(r"\b(mapfile|readarray)\b")),
    ("case-mod expansion", re.compile(r"\$\{[^}]*(,,|\^\^)[^}]*\}")),
    ("assoc/nameref", re.compile(r"\b(declare|local|typeset)\s+-[a-zA-Z]*[An]")),
    ("bash4 redirects", re.compile(r"\|&|&>>")),
]
for idx, line in enumerate(lines, 1):
    if "<<'PY'" in line:
        in_py = True
        continue
    if in_py:
        if line == "PY":
            in_py = False
        continue
    for label, pat in patterns:
        assert not pat.search(line), f"Line {idx} uses Bash 4+ {label}: {line}"
PY

AGY_ERR_FNS="${TMP_BASE}/agy_err_fns.sh"
python3 - "$SMART_PUSH" "$AGY_ERR_FNS" <<'PY'
import pathlib, re, sys

src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m1 = re.search(r"(?ms)^is_agy_model_error\(\)\s*\{\n.*?\n\}", src)
m2 = re.search(r"(?ms)^is_agy_effort_error\(\)\s*\{\n.*?\n\}", src)
assert m1 and m2, "Could not locate agy error helper functions"
pathlib.Path(sys.argv[2]).write_text(m1.group(0) + "\n\n" + m2.group(0) + "\n", encoding="utf-8")
PY

bash - "$AGY_ERR_FNS" <<'EOF' || fail "11: case-insensitive agy error matching failed"
set -euo pipefail
source "$1"

is_agy_model_error "INVALID MODEL SELECTION"
is_agy_model_error "Model Foo is NOT FOUND"
! is_agy_model_error "connection refused"

is_agy_effort_error "--EFFORT IS NOT SUPPORTED"
is_agy_effort_error "Invalid Effort value"
! is_agy_effort_error "connection refused"

! shopt -q nocasematch
EOF

CLEAN_SUB_OUT="$("$SMART_PUSH" --all-subrepos --dir "$T5")"
[[ "$CLEAN_SUB_OUT" == *"Nothing to commit across child repositories."* ]] || fail "11: expected clean --all-subrepos message, got: $CLEAN_SUB_OUT"
pass "Ensures macOS Bash 3.2 compatibility (no mapfile/case-mod, safe empty arrays, nocasematch)"

echo "All tests passed."
