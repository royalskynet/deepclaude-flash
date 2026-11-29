#!/usr/bin/env bash
# Self-check for how deep-run composes the Claude Code invocation. No network: a stub
# `deepclaude` earlier on PATH records argv and environment instead of running one.
# Run: bin/test-deep-run.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/deep-run-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
# deep-run prepends $HOME/.local/bin to PATH, so that is where the stub has to live
# for it to win — pointing PATH at a scratch dir is not enough.
mkdir -p "$tmp/home/.local/bin" "$tmp/work" "$tmp/home/.deepclaude/config" "$tmp/home/.creds/kv"
# Pin DC_HOME into the scratch HOME. deep-run defaults it to $HOME/.deepclaude, so a
# stray DC_HOME in the caller's env (e.g. on the m1 dev box) would otherwise redirect
# the snapshot into the real runtime copy and silently break every assertion below.
export DC_HOME="$tmp/home/.deepclaude"
touch "$tmp/home/.deepclaude/config/deep-system.md"
cat > "$tmp/gate" <<'GATESTUB'
#!/bin/bash
printf '%s\n' "$*" >> "$DC_HOME/gate.args"
if [ "$1" = preflight ]; then
  mkdir -p "$4"; touch "$4/pin"
  exit "${PREFLIGHT_RC:-0}"
fi
exit "${JUDGE_RC:-0}"
GATESTUB
chmod +x "$tmp/gate"
export DEEP_GATE="$tmp/gate"
# 超過 DEEP_JOB_MAX 時優先用 pin 跑 wo-verify --pinned；假的 wo-verify 同樣吃 JUDGE_RC。
printf '#!/bin/bash\nexit "${JUDGE_RC:-0}"\n' > "$tmp/wov"
chmod +x "$tmp/wov"
export DEEP_WO_VERIFY="$tmp/wov"
export DEEP_VERIFY_K=2
printf '#!/bin/bash\necho stub-lint-out\nexit "${LINT_RC:-0}"\n' > "$tmp/lint"
chmod +x "$tmp/lint"
export DEEP_LINT="$tmp/lint"
unset PREFLIGHT_RC JUDGE_RC STUB_SLEEP DEEP_PFDIR DEEP_NO_TMUX LINT_RC
export DCQ_HOME="$tmp/billing"
mkdir -p "$DCQ_HOME/logs"

printf -- '---\nid: WO-0\n---\ntask\n' > "$tmp/task.md"

cat > "$tmp/home/.local/bin/deepclaude" <<'STUB'
#!/usr/bin/env bash
sleep "${STUB_SLEEP:-0}"
printf '%s\n' "$@" > "$STUB_ARGV"
env | grep -E '^(OPENCODE_GO_MODEL|DC_MAIN_HARNESS_FILE|DC_LOOP_GUARD|GH_TOKEN|DEEP_TASK_FILE)=' | sort > "$STUB_ENV"
STUB
chmod +x "$tmp/home/.local/bin/deepclaude"
# No kv token in the fake creds dir, so deep-run must take GH_TOKEN from `gh auth token`.
printf '#!/usr/bin/env bash\necho stub-gh-token\n' > "$tmp/home/.local/bin/gh"
chmod +x "$tmp/home/.local/bin/gh"

HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" \
  STUB_ARGV="$tmp/argv" STUB_ENV="$tmp/env" WLOG="$tmp/w.log" HTTPS_PROXY="" GH_TOKEN="" \
  DEEP_NO_TMUX=1 "$HERE/deep-run" "$tmp/task.md" "$tmp/work" >/dev/null 2>&1

argv=$(cat "$tmp/argv" 2>/dev/null) || { echo "FAIL: stub never ran"; exit 1; }
envs=$(cat "$tmp/env" 2>/dev/null)
fail=0
check() { if eval "$2"; then :; else echo "FAIL: $1"; fail=1; fi; }

# The working directory has to be stated: --system-prompt-file replaces Claude Code's
# default prompt, taking the environment block that names the cwd with it. Without
# this, deep searches the filesystem for its own task files.
check "--append-system-prompt names the cwd"      'grep -qF -- "$tmp/work" <<< "$argv" && grep -qx -- "--append-system-prompt" <<< "$argv"'
check "--system-prompt-file still passed"          'grep -qx -- "--system-prompt-file" <<< "$argv"'
# --bare skips hooks, which disarms the credential-egress guard. Measured, not assumed.
check "no --bare"                                  '! grep -qx -- "--bare" <<< "$argv"'
# deep has no Agent tool, which is why it needs the MAIN harness rather than the
# subagent one; if Agent ever appears here, that reasoning no longer holds.
check "no Agent tool"                              '! grep -q "Agent" <<< "$argv"'
check "--permission-mode bypassPermissions"        'grep -qx -- "bypassPermissions" <<< "$argv"'
check "--max-turns set"                            'grep -qx -- "--max-turns" <<< "$argv"'
check "pins the cheap model"                       'grep -q "^OPENCODE_GO_MODEL=deepseek-v4.1-flash" <<< "$envs"'
check "points the proxy at the main harness"       'grep -q "^DC_MAIN_HARNESS_FILE=.*deep-harness.md$" <<< "$envs"'
check "loop guard on by default"                   'grep -qx "DC_LOOP_GUARD=on" <<< "$envs"'
# Without a token deep cannot `gh search` for an existing wheel, so a machine with no
# kv mirror must still get one from the gh login.
check "GH_TOKEN falls back to gh auth token"      'grep -qx "GH_TOKEN=stub-gh-token" <<< "$envs"'

# (a) The -p arg deepclaude receives is the read-only snapshot deep-run copied into
# $DC_HOME/work/.deep/{epoch}-task.md (chmod 444), never the caller's live file. Each
# run mints a fresh epoch, so the copy must be globbed.
p_body="$(awk '$0=="-p"{on=1;next} on&&$0=="--output-format"{on=0} on{print}' "$tmp/argv")"
snapshot="$(cat "$tmp/home/.deepclaude/work/.deep/"*-task.md)"
# 工單以 `---` frontmatter 開頭：-p 的值若以 `-` 起頭，真 CLI 會報 unknown option（WO-12 10-19）。
check "(-p) value never starts with -"             '[ -n "$p_body" ] && [ "${p_body:0:1}" != "-" ]'
check "(-p) body is the read-only work/.deep snapshot" \
  '[ "$p_body" = "Task file:"$'"'"'\n'"'"'"$snapshot" ] && ls -l "$tmp/home/.deepclaude/work/.deep/"*-task.md | grep -qF -- "-r--r--r--"'
# (b) The snapshot path also goes to deep via DEEP_TASK_FILE, so deep knows the file
# the caller-and-judge keep consistent.
dtf_env="$(grep '^DEEP_TASK_FILE=' "$tmp/env" | cut -d= -f2-)"
check "DEEP_TASK_FILE set and points at the snapshot" \
  '[ -n "$dtf_env" ] && [ -f "$dtf_env" ] && [ "$dtf_env" = "$(ls "$tmp/home/.deepclaude/work/.deep/"*-task.md)" ]'
# (c) The main loop carries the ponytail ruleset via deep-harness.md, not the
# subagent one (deep has no Agent tool, so the subagent harness never fires).
check "harness name ends with deep-harness.md"     'grep -q "^DC_MAIN_HARNESS_FILE=.*deep-harness.md$" <<< "$envs"'

# An absolute path bypasses the sandbox allowlist entry ("deep-run *"), so deep-run
# must refuse rather than silently run inside the sandbox with DNS dead.
out=$(HOME="$tmp/home" WLOG="$tmp/w.log" HTTPS_PROXY="http://localhost:8080" \
      "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); rc=$?
check "refuses to run inside the sandbox"          '[ "$rc" = 3 ] && grep -q "INSIDE sandbox" <<< "$out"'

# 准入閘：deep-lint 非零就 exit 2、轉印 lint 輸出、不叫 deepclaude、不記帳。
rm -f "$tmp/argv.lint"
out=$(HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" STUB_ARGV="$tmp/argv.lint" STUB_ENV="$tmp/env.lint" \
      WLOG="$tmp/w.log" HTTPS_PROXY="" LINT_RC=1 DEEP_NO_TMUX=1 \
      "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); rc=$?
check "lint FAIL ⇒ exit 2 and refuse"               '[ "$rc" = 2 ] && grep -q "stub-lint-out" <<< "$out" && grep -q "deep-lint 未過" <<< "$out"'
check "lint FAIL ⇒ deepclaude never runs"           '[ ! -e "$tmp/argv.lint" ]'
check "lint FAIL ⇒ logged as lint-refused"          'grep -q "deep-run lint-refused $tmp/task.md" "$tmp/w.log"'

# (d) 假 gate 回報驗收失敗：工單
# whose 驗收 block fails must make deep-run exit nonzero and print VERIFY_FAIL.
cat > "$tmp/fail.md" <<'BAD'
# 任務
fail this on purpose

## 驗收
```sh
false
```

預期： 會失敗，rc≠0
BAD
fout=$(JUDGE_RC=1 HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/w2.log" HTTPS_PROXY="" \
       STUB_ARGV="$tmp/argv2" STUB_ENV="$tmp/env2" DEEP_NO_TMUX=1 \
       "$HERE/deep-run" "$tmp/fail.md" "$tmp/work" 2>&1); frc=$?
check "failing 驗收 block ⇒ VERIFY_FAIL, rc≠0" \
  '[ "$frc" != 0 ] && grep -q "VERIFY_FAIL" <<< "$fout"'

gout=$(DEEP_GATE="$tmp/missing-gate" HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wg.log" HTTPS_PROXY="" \
  STUB_ARGV="$tmp/argvg" STUB_ENV="$tmp/envg" DEEP_NO_TMUX=1 \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); grc=$?
check "gate absent warns and degrades" '[ "$grc" = 0 ] && grep -q "WARN.*acceptance block not machine-checked" <<< "$gout"'
pout=$(PREFLIGHT_RC=2 HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wp.log" HTTPS_PROXY="" \
  STUB_ARGV="$tmp/argvp" STUB_ENV="$tmp/envp" DEEP_NO_TMUX=1 \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); prc=$?
check "preflight rc=2 prevents model" '[ "$prc" = 2 ] && [ ! -e "$tmp/argvp" ]'
jout=$(JUDGE_RC=4 HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wj.log" HTTPS_PROXY="" \
  STUB_ARGV="$tmp/argvj" STUB_ENV="$tmp/envj" DEEP_NO_TMUX=1 \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); jrc=$?
check "judge preserves rc=4" '[ "$jrc" = 4 ] && grep -q "VERIFY_FAIL rc=4" <<< "$jout"'
check "end log uses final rc" 'grep -q "end rc=4 model_rc=0 verify=fail" "$tmp/wj.log"'
check "judge gets K and pfdir" 'grep -q "judge .*\.pf --k 2" "$DC_HOME/gate.args"'
timeout_started=$SECONDS
tout=$(JUDGE_RC=1 STUB_SLEEP=10 DEEP_JOB_MAX=2 HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wtime.log" HTTPS_PROXY="" \
  STUB_ARGV="$tmp/argvtime" STUB_ENV="$tmp/envtime" DEEP_NO_TMUX=1 \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); trc=$?
check "job deadline + verify fails ⇒ rc=124" '[ "$((SECONDS - timeout_started))" -lt 8 ] && [ "$trc" = 124 ] && grep -q "超過 DEEP_JOB_MAX" <<< "$tout" && grep -q "end rc=124 model_rc=unknown verify=fail" "$tmp/wtime.log"'
# 逾時但驗收過（pin 驗過）⇒ rc=0，不是 124。
pout=$(JUDGE_RC=0 STUB_SLEEP=10 DEEP_JOB_MAX=2 HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wpass.log" HTTPS_PROXY="" \
  STUB_ARGV="$tmp/argvpass" STUB_ENV="$tmp/envpass" DEEP_NO_TMUX=1 \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); prc=$?
check "job deadline + verify passes ⇒ rc=0 with 驗收已過" '[ "$prc" = 0 ] && grep -q "驗收已過" <<< "$pout" && grep -q "end rc=0 model_rc=124 verify=pass" "$tmp/wpass.log"'
check "billing recorded" 'test -s "$DCQ_HOME/logs/billing.tsv" && grep -q "opencode-go/deepseek-v4.1-flash" "$DCQ_HOME/logs/billing.tsv"'

# 其它 preflight rc 一律轉 2；10 直接 SKIPPED，均不得啟動模型。
for pre in 1 10; do
  pout=$(PREFLIGHT_RC="$pre" HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wp$pre.log" HTTPS_PROXY="" \
    STUB_ARGV="$tmp/argvp$pre" STUB_ENV="$tmp/envp$pre" DEEP_NO_TMUX=1 \
    "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); prc=$?
  if [ "$pre" = 10 ]; then
    check "preflight 10 skips" '[ "$prc" = 0 ] && grep -q SKIPPED <<< "$pout" && [ ! -e "$tmp/argvp10" ]'
  else
    check "preflight other failure maps to 2" '[ "$prc" = 2 ] && [ ! -e "$tmp/argvp1" ]'
  fi
done
jout=$(JUDGE_RC=2 HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wnone.log" HTTPS_PROXY="" \
  STUB_ARGV="$tmp/argvnone" STUB_ENV="$tmp/envnone" DEEP_NO_TMUX=1 \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); jrc=$?
check "judge rc=2 cannot silently pass" '[ "$jrc" = 2 ] && grep -q "VERIFY_FAIL rc=2" <<< "$jout"'

# rc 檔缺失不能落成 bash 的空 exit（rc=255）。用 production deep-run 的測試副本
# 搭配一支不寫 rc 的假 inner；副本是必要的，因為 deep-run 固定找同目錄的 inner。
mkdir -p "$tmp/norc"
cp "$HERE/deep-run" "$tmp/norc/deep-run"
cat > "$tmp/norc/deep-run-inner" <<'NORCSTUB'
#!/usr/bin/env bash
DC_HOME="${DC_HOME:-$HOME/.deepclaude}"
printf 'norc-tail-marker\n' > "$DC_HOME/work/.deep/$4.out"
exit 0
NORCSTUB
chmod +x "$tmp/norc/deep-run-inner"
nout=$(HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wnorc.log" HTTPS_PROXY="" \
  STUB_ARGV="$tmp/argvnorc" STUB_ENV="$tmp/envnorc" DEEP_NO_TMUX=1 \
  "$tmp/norc/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); nrc=$?
check "missing inner rc ⇒ explicit rc=70 and .out tail" \
  '[ "$nrc" = 70 ] && grep -q "missing or invalid rc" <<< "$nout" && grep -q "norc-tail-marker" <<< "$nout"'

# R6 (a): default mode must detach the model run into a private tmux session. A fake
# `tmux` (earlier on PATH than the real one, since deep-run prepends ~/.local/bin)
# records argv instead of actually creating a session. DEEP_NO_TMUX is unset.
cat > "$tmp/home/.local/bin/tmux" <<'TMSTUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$TMUX_ARGV"
case "$3" in
  new-session)
    if [ "${TMUX_TIMEOUT:-0}" = 1 ]; then exit 0; fi
    bash -c "${!#}" ;;
  kill-session) touch "$TMUX_ARGV.killed" ;;
  has-session) [ "${TMUX_TIMEOUT:-0}" = 1 ] ;;
esac
TMSTUB
chmod +x "$tmp/home/.local/bin/tmux"
TMUX_ARGV="$tmp/tmux.argv" GTMP="$(mktemp -d "${TMPDIR:-/tmp}/deep-tmux.XXXXXX")" \
  HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wt.log" HTTPS_PROXY="" GH_TOKEN="" \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" >/dev/null 2>&1
tmux_args="$(cat "$tmp/tmux.argv" 2>/dev/null)"
check "tmux detach uses private -L deep socket + new-session" \
  'grep -q -- "-L" <<< "$tmux_args" && grep -q -- "deep" <<< "$tmux_args" && grep -q "new-session" <<< "$tmux_args"'

tout=$(JUDGE_RC=1 TMUX_TIMEOUT=1 TMUX_ARGV="$tmp/tmux-time.argv" DEEP_JOB_MAX=2 \
  HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wtmux-time.log" HTTPS_PROXY="" \
  "$HERE/deep-run" "$tmp/task.md" "$tmp/work" 2>&1); trc=$?
check "tmux deadline kills only dispatched session" \
  '[ "$trc" = 124 ] && [ -f "$tmp/tmux-time.argv.killed" ] && grep -q "kill-session" "$tmp/tmux-time.argv" && grep -q "超過 DEEP_JOB_MAX" <<< "$tout"'

# R3 (b): the Stop gate blocks a live deep-run session whose 驗收 still fails up to
# DEEP_GATE_MAX_BLOCKS times per session, then is silent.
GATE="$HERE/../hooks/deep-stop-gate.sh"
printf '#!/bin/bash\nexit 1\n' > "$tmp/home/.local/bin/wo-verify"
chmod +x "$tmp/home/.local/bin/wo-verify"
export PATH="$tmp/home/.local/bin:$PATH"
g1=$(echo '{"session_id":"t1","stop_hook_active":false}' | DEEP_GATE_MAX_BLOCKS=2 DEEP_TASK_FILE="$tmp/fail.md" DC_HOME="$tmp/home/.deepclaude" \
      "$GATE" 2>&1)
g2=$(echo '{"session_id":"t1","stop_hook_active":true}' | DEEP_GATE_MAX_BLOCKS=2 DEEP_TASK_FILE="$tmp/fail.md" DC_HOME="$tmp/home/.deepclaude" \
      "$GATE" 2>&1)
g3=$(echo '{"session_id":"t1","stop_hook_active":true}' | DEEP_GATE_MAX_BLOCKS=2 DEEP_TASK_FILE="$tmp/fail.md" DC_HOME="$tmp/home/.deepclaude" \
      "$GATE" 2>&1)
check "Stop gate blocks failing 驗收 up to cap, then silent" \
  '[ -n "$(grep -E "\"decision\": *\"block\"" <<< "$g1")" ] && [ -n "$(grep -E "\"decision\": *\"block\"" <<< "$g2")" ] && [ -z "$g3" ]'

# R9: cwd 帶 .git/deep-live 標記（現役服務 working tree）→ exit 4、不跑模型、提示 worktree；
# 同 repo 的 worktree（.git 是檔案）照常放行。
live="$tmp/live"; git init -q "$live" && git -C "$live" commit -q --allow-empty -m init && touch "$live/.git/deep-live"
rm -f "$tmp/argvl"
lout=$(HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wl.log" HTTPS_PROXY="" STUB_ARGV="$tmp/argvl" STUB_ENV="$tmp/envl" \
  DEEP_NO_TMUX=1 "$HERE/deep-run" "$tmp/task.md" "$live" 2>&1); lrc=$?
check "live working tree ⇒ exit 4, model not run, worktree hint" \
  '[ "$lrc" = 4 ] && [ ! -e "$tmp/argvl" ] && grep -q "worktree add" <<< "$lout"'
git -C "$live" worktree add -q "$tmp/livewt" -b wt 2>/dev/null
HOME="$tmp/home" CREDS_DIR="$tmp/home/.creds" WLOG="$tmp/wl2.log" HTTPS_PROXY="" STUB_ARGV="$tmp/argvw" STUB_ENV="$tmp/envw" \
  DEEP_NO_TMUX=1 "$HERE/deep-run" "$tmp/task.md" "$tmp/livewt" >/dev/null 2>&1
check "worktree of a live repo is allowed" '[ -s "$tmp/argvw" ]'

[ "$fail" = 0 ] && echo "OK: deep-run invocation checks passed"
exit "$fail"
