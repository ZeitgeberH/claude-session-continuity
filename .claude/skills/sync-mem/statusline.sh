#!/usr/bin/env bash
# Optional Claude Code status line that shows how long it has been since the last /sync-mem.
# stdin: the status-line JSON Claude Code sends. Example output:
#   Opus 5.5 · effort high · 🟢 ctx 108k/400k(27%) · 5h 3% · cache 55m · sync +4 · ⎇ main*
#
# ctx   = context tokens used / window size (percent used), after a colour: 🟢 below 70 %,
#         🟡 70–84 %, 🔴 85 % and above. The window is inferred from the tokens and used_percentage
#         and snapped to 200k/400k/1M, because context_window_size can report the model's maximum
#         rather than the limit the percentage is computed against.
# 5h    = five-hour rate-limit use (absent when not reported).
# cache = minutes until the prompt cache expires (idle longer and the next reply re-reads the whole
#         context: slower, costlier); "cache cold" once it has expired. The line only redraws on
#         session activity, so the minutes can be stale while idle.
# sync +N = your prompts since this session's last /sync-mem (typed by you or invoked by Claude);
#         "no sync +N" = none yet this session, N counted from the session start.
# ⎇     = branch of the checkout holding the session's current folder: "<branch>" for the project
#         repo, "wt:<name>" for a linked worktree (plus the branch if it differs from <name>),
#         "<repo>:<branch>" for another repo. "*" = uncommitted changes to tracked files.
#
# Needs bash, python3 and git (no jq). Wire it in settings.json:
#   "statusLine": {"type": "command", "command": "/abs/path/to/.claude/skills/sync-mem/statusline.sh"}
input=$(cat)
IFS=$'\x1f' read -r model effort used ctxk rl exp warm dir pdir tpath <<<"$(printf '%s' "$input" | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: d = {}
def g(*path):
    v = d
    for k in path:
        v = v.get(k) if isinstance(v, dict) else None
    if v is None: return ""
    return "true" if v is True else "false" if v is False else str(v)
def ctx():   # "108k/400k" from current_usage, or "" when not reported
    cw = d.get("context_window") or {}
    u = cw.get("current_usage") or {}
    tok = sum(u.get(k) or 0 for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
    if not tok: return ""
    pct, size = cw.get("used_percentage"), cw.get("context_window_size")
    if pct:
        est = tok * 100 / pct
        size = min((200_000, 400_000, 1_000_000), key=lambda w: abs(w - est))
    k = lambda n: f"{n/1e6:g}M" if n >= 1_000_000 else f"{round(n/1000)}k"
    return f"{k(tok)}/{k(size)}" if size else k(tok)
print("\x1f".join([g("model","display_name") or g("model","id"), g("effort","level"),
    g("context_window","used_percentage"), ctx(), g("rate_limits","five_hour","used_percentage"),
    g("prompt_cache","expires_at"), g("prompt_cache","warm"),
    g("workspace","current_dir") or g("cwd"), g("workspace","project_dir"), g("transcript_path")]))
' 2>/dev/null)"
out="${model:-?}"
[ -n "$effort" ] && out="$out · effort $effort"
# A context-use colour before "ctx" (🟢 <70 %, 🟡 70–84 %, 🔴 ≥85 %).
icon=""
if [ -n "$used" ]; then
  u=$(printf '%.0f' "$used"); icon="🟢 "
  [ "$u" -ge 70 ] && icon="🟡 "; [ "$u" -ge 85 ] && icon="🔴 "
fi
if [ -n "$used" ] && [ -n "$ctxk" ]; then out="$out · ${icon}ctx $ctxk($(printf '%.0f' "$used")%)"
elif [ -n "$used" ]; then out="$out · ${icon}ctx $(printf '%.0f' "$used")%"; else out="$out · ctx --"; fi
[ -n "$rl" ] && out="$out · 5h $(printf '%.0f' "$rl")%"
if [ -n "$exp" ]; then
  left=$(( (${exp%.*} - $(date +%s)) / 60 ))
  if [ "$warm" = "true" ] && [ "$left" -gt 0 ]; then out="$out · cache ${left}m"; else out="$out · cache cold"; fi
fi

# Prompts since the last /sync-mem, from the session transcript (JSONL). A prompt = a user entry that
#   is not meta, a tool result, a task notification, an agent message or a compaction summary. The
#   sync marker = the meta entry Claude Code adds when the sync-mem skill loads. Incremental: a cache
#   keeps the byte offset counted so far, and only bytes added since are parsed (a full parse if the
#   file shrank). Only whole lines are parsed; a trailing partial line waits for the next redraw.
if [ -n "$tpath" ] && [ -f "$tpath" ]; then
  cdir=${XDG_CACHE_HOME:-$HOME/.cache}/claude-statusline; mkdir -p "$cdir" 2>/dev/null
  cfile=$cdir/$(basename "$tpath" .jsonl).sync
  res=$(python3 - "$tpath" "$cfile" <<'PY' 2>/dev/null
import json, os, sys
tpath, cfile = sys.argv[1], sys.argv[2]
size = os.path.getsize(tpath)
try:
    a, b, c = open(cfile).read().split()
    off, synced, n = int(a), b == "true", int(c)
    if off > size: off, synced, n = 0, False, 0
except Exception:
    off, synced, n = 0, False, 0
if off < size:
    with open(tpath, "rb") as f:
        f.seek(off); chunk = f.read(size - off)
    end = chunk.rfind(b"\n") + 1          # whole lines only
    for line in chunk[:end].splitlines():
        try: e = json.loads(line)
        except Exception: continue
        if e.get("type") != "user" or e.get("isCompactSummary"): continue
        c = (e.get("message") or {}).get("content")
        t = (c[0].get("text") or "") if isinstance(c, list) and c and isinstance(c[0], dict) else (c if isinstance(c, str) else "")
        if e.get("isMeta"):
            if t.startswith("Base directory for this skill:") and "/skills/sync-mem" in t.split("\n", 1)[0]:
                synced, n = True, 0
        elif isinstance(c, str):
            if not (t.startswith("<task-notification>") or t.startswith("Another Claude session")): n += 1
        elif isinstance(c, list) and any(isinstance(x, dict) and x.get("type") == "text" for x in c) \
                and not any(isinstance(x, dict) and x.get("type") == "tool_result" for x in c):
            n += 1
    off += end
    try:
        with open(cfile, "w") as f: f.write(f"{off} {'true' if synced else 'false'} {n}\n")
    except Exception: pass
print(f"{'true' if synced else 'false'} {n}")
PY
)
  if [ -n "$res" ]; then
    read -r synced turns <<<"$res"
    if [ "$synced" = "true" ]; then out="$out · sync +$turns"; else out="$out · no sync +$turns"; fi
  fi
fi

# Branch marker for the checkout holding the session's current folder (falls back to the project dir).
top=$(git -C "${dir:-${pdir:-$PWD}}" rev-parse --show-toplevel 2>/dev/null) \
  || top=$(git -C "${pdir:-$PWD}" rev-parse --show-toplevel 2>/dev/null) || top=""
if [ -n "$top" ]; then
  br=$(git -C "$top" symbolic-ref --short -q HEAD 2>/dev/null) || br=$(git -C "$top" rev-parse --short HEAD 2>/dev/null)
fi
if [ -n "$top" ] && [ -n "$br" ]; then
  dirty=""; [ -n "$(git -C "$top" status --porcelain -uno 2>/dev/null | head -1)" ] && dirty="*"
  name=$(basename "$top")
  gdir=$(git -C "$top" rev-parse --absolute-git-dir 2>/dev/null)
  gcommon=$(cd "$top" && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd)
  ptop=$(git -C "${pdir:-$PWD}" rev-parse --show-toplevel 2>/dev/null)
  if [ -n "$gdir" ] && [ -n "$gcommon" ] && [ "$gdir" != "$gcommon" ]; then   # linked worktree
    short=${br##*/}
    if [ "${short//_/-}" = "${name//_/-}" ]; then label="wt:$name"; else label="wt:$name ($br)"; fi
  elif [ "$top" = "$ptop" ]; then label="$br"
  else label="$name:$br"
  fi
  out="$out · ⎇ $label$dirty"
fi
printf '%s' "$out"
