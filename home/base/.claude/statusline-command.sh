#!/usr/bin/env bash
# Claude Code status line script
# Displays: [Account] [Model (Window)] │ [Directory] [Circle Bar] [%] [Tokens] [Rate Limit] [Cost]
#
# VERSION DETECTION:
#   Real-time mode  (Claude Code >= 2.1.72): context_window.used_percentage is present in JSON
#   Fallback mode   (older Claude Code versions, and early in any session before the
#                    first context_window.used_percentage is reported): parses transcript
#                    JSONL for last assistant message

# =========================================================
# ANSI color helpers
# =========================================================

DIM='\033[2m'
RESET='\033[0m'
GREEN='\033[32m'
YELLOW='\033[33m'
ORANGE='\033[38;5;208m'
RED='\033[31m'

# =========================================================
# Read and parse stdin JSON
# =========================================================

input=$(cat)

model_name=$(echo "$input" | jq -r '.model.display_name // "Unknown Model"')
model_id=$(echo "$input" | jq -r '.model.id // ""')
cwd=$(echo "$input" | jq -r '.workspace.current_dir // .cwd // "?"')
project_dir=$(echo "$input" | jq -r '.workspace.project_dir // ""')
transcript_path=$(echo "$input" | jq -r '.transcript_path // ""')
context_window_size=$(echo "$input" | jq -r '.context_window.context_window_size // 200000')
used_pct_raw=$(echo "$input" | jq -r '.context_window.used_percentage // empty')
total_input_tokens=$(echo "$input" | jq -r '.context_window.total_input_tokens // empty')
session_cost=$(echo "$input" | jq -r '.cost.total_cost_usd // 0')
rate_limit_pct=$(echo "$input" | jq -r '.rate_limits.five_hour.used_percentage // empty')
rate_limit_resets_at=$(echo "$input" | jq -r '.rate_limits.five_hour.resets_at // empty')

# =========================================================
# Determine context usage percentage
# =========================================================

mode="UNKNOWN"
raw_used=0

if [ -n "$used_pct_raw" ]; then
    # Real-time mode: Claude Code >= 2.1.72 provides used_percentage directly
    raw_used=$(echo "$used_pct_raw" | awk '{printf "%.2f", $1}')
    mode="REALTIME"
elif [ -n "$transcript_path" ] && [ -f "$transcript_path" ]; then
    # Fallback mode: parse transcript JSONL for last assistant message with usage data.
    last_usage=$(grep -E '"type"\s*:\s*"assistant"' "$transcript_path" 2>/dev/null \
        | jq -s 'map(select(.message.usage.input_tokens != null))
                 | map(select((.message.usage.input_tokens + (.message.usage.cache_creation_input_tokens // 0) + (.message.usage.cache_read_input_tokens // 0)) > 1000))
                 | last
                 | .message.usage' 2>/dev/null)

    if [ -n "$last_usage" ] && [ "$last_usage" != "null" ]; then
        input_toks=$(echo "$last_usage" | jq -r '.input_tokens // 0')
        cache_creation_toks=$(echo "$last_usage" | jq -r '.cache_creation_input_tokens // 0')
        cache_toks=$(echo "$last_usage" | jq -r '.cache_read_input_tokens // 0')
        total_toks=$((input_toks + cache_creation_toks + cache_toks))
        raw_used=$(awk -v t="$total_toks" -v s="$context_window_size" 'BEGIN { printf "%.2f", (t / s) * 100 }')
        mode="FALLBACK"
    else
        raw_used=0
        mode="FALLBACK(no_data)"
    fi
else
    raw_used=0
    mode="UNKNOWN(no_transcript)"
fi

# =========================================================
# Resolve the auto-compact window
#
# Claude Code compacts at a window that can be far smaller than
# the model's context window (400k for a 1M model by default), and
# the statusline JSON does not carry it. The steps below rebuild
# Claude Code's own resolution (traced in the 2.1.334 binary):
#
#   1. CLAUDE_CODE_AUTO_COMPACT_WINDOW
#   2. autoCompactWindow from the settings files, highest
#      precedence first. Within one file the per-model value under
#      modelSettings replaces the top-level one.
#   3. "auto" or nothing set: the model's
#      runtime.default_auto_compact_window from the cached model
#      catalog, else 400000.
#
# The result is capped at the model's context window. Claude Code
# checks server-side client data and experiment flags before all
# of these, and those are never written to disk, so a server-side
# override shows up in /context but not here.
# =========================================================

# Claude Code ignores windows below this, see the autoCompactWindow
# description in its settings schema.
AUTOCOMPACT_WINDOW_MIN=100000
AUTOCOMPACT_WINDOW_DEFAULT=400000

config_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
config_dir="${config_dir%/}"

# Settings key the per-model entries use: the canonical model name.
# Claude Code also matches dated and [1m] spellings to it.
# TODO: Bedrock and Vertex model ids are not mapped to their
# canonical name.
model_key="${model_id%\[1m\]}"
model_key=$(printf '%s' "$model_key" | sed -E 's/-[0-9]{8}$//')

is_valid_window() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge "$AUTOCOMPACT_WINDOW_MIN" ]
}

autocompact_window=""
autocompact_source=""

if is_valid_window "${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}"; then
    autocompact_window="$CLAUDE_CODE_AUTO_COMPACT_WINDOW"
    autocompact_source="env"
fi

if [ -z "$autocompact_window" ]; then
    settings_files=("/Library/Application Support/ClaudeCode/managed-settings.json")
    if [ -n "$project_dir" ]; then
        settings_files+=("$project_dir/.claude/settings.local.json" "$project_dir/.claude/settings.json")
    fi
    settings_files+=("$config_dir/settings.json")

    # The first file that sets a value for this model decides, also
    # when that value is "auto". A number below the minimum counts as
    # unset, as Claude Code rejects it.
    for settings_file in "${settings_files[@]}"; do
        [ -f "$settings_file" ] || continue
        setting=$(jq -r --arg m "$model_key" \
            '(.modelSettings[$m].autoCompactWindow // .autoCompactWindow) // empty' \
            "$settings_file" 2>/dev/null)
        if [ "$setting" = "auto" ]; then
            autocompact_source="auto"
            break
        elif is_valid_window "$setting"; then
            autocompact_window="$setting"
            autocompact_source="settings"
            break
        fi
    done
fi

if [ -z "$autocompact_window" ]; then
    # The catalog file is named after the account, so take the
    # newest one when several accounts used this config directory.
    catalog_file=$(find "$config_dir/cache/model-catalog" -maxdepth 1 -name '*-cc.json' \
        -exec ls -t {} + 2>/dev/null | head -n 1)
    catalog_window=""
    if [ -n "$catalog_file" ]; then
        catalog_window=$(jq -r --arg m "$model_key" \
            '.catalog.config.models[]? | select(.id == $m) | .runtime.default_auto_compact_window // empty' \
            "$catalog_file" 2>/dev/null | head -n 1)
    fi
    if is_valid_window "$catalog_window"; then
        autocompact_window="$catalog_window"
        autocompact_source="${autocompact_source:-auto}(catalog)"
    else
        autocompact_window="$AUTOCOMPACT_WINDOW_DEFAULT"
        autocompact_source="${autocompact_source:-auto}(default)"
    fi
fi

if [ "$autocompact_window" -gt "$context_window_size" ]; then
    autocompact_window="$context_window_size"
fi

# =========================================================
# Compute absolute token counts
#
# Compaction fires below the auto-compact window: Claude Code
# keeps room for output tokens plus a buffer. /context lists the
# sum as "Autocompact buffer", 33k at both 1M and 400k windows.
# =========================================================

AUTOCOMPACT_BUFFER_TOKENS=33000

# total_input_tokens is the exact count and is present whenever
# used_percentage is. used_percentage is rounded to whole percent, and
# Claude Code 2.1.355 measures it against the auto-compact window, so
# it does not go together with context_window_size.
if [ "$mode" = "REALTIME" ] && [[ "$total_input_tokens" =~ ^[0-9]+$ ]]; then
    used_tokens="$total_input_tokens"
else
    used_tokens=$(awk -v pct="$raw_used" -v size="$context_window_size" \
        'BEGIN { printf "%.0f", (pct / 100) * size }')
fi
effective_tokens=$((autocompact_window - AUTOCOMPACT_BUFFER_TOKENS))

# Usage percentage relative to effective (usable) capacity, capped at 100
used=$(awk -v u="$used_tokens" -v e="$effective_tokens" 'BEGIN {
    pct = (u / e) * 100
    if (pct > 100) pct = 100
    printf "%.0f", pct
}')

# =========================================================
# Debug log (written to stderr so it appears separately from status output)
# =========================================================

>&2 printf "[statusline] mode=%s used_tokens=%s autocompact_window=%s source=%s effective_tokens=%s used=%s%%\n" \
    "$mode" "$used_tokens" "$autocompact_window" "$autocompact_source" "$effective_tokens" "$used"

# =========================================================
# Build circle progress bar (10 circles, ● filled / ○ empty)
# =========================================================

filled=$(echo "$used" | awk '{
    n = int($1 / 10)
    if (n > 10) n = 10
    print n
}')
empty=$((10 - filled))

# Choose color based on effective usage percentage
if   [ "$used" -ge 80 ]; then bar_color="$RED"
elif [ "$used" -ge 70 ]; then bar_color="$ORANGE"
elif [ "$used" -ge 60 ]; then bar_color="$YELLOW"
else                          bar_color="$GREEN"
fi

bar=""
for ((i=0; i<filled; i++)); do bar="${bar}●"; done
for ((i=0; i<empty;  i++)); do bar="${bar}○"; done

# =========================================================
# Compute human-readable token counts (used / effective capacity)
# =========================================================

format_tokens() {
    local tokens="$1"
    if [ "$tokens" -ge 1000000 ]; then
        # "1M" rather than "1.0M" for whole millions
        awk -v t="$tokens" 'BEGIN { s = sprintf("%.1f", t / 1000000); sub(/\.0$/, "", s); printf "%sM", s }'
    elif [ "$tokens" -ge 1000 ]; then
        awk -v t="$tokens" 'BEGIN { printf "%.0fk", t / 1000 }'
    else
        printf '%s' "$tokens"
    fi
}

token_display="$(format_tokens "$used_tokens") / $(format_tokens "$effective_tokens")"

# The model label carries the full context window, as the token
# display above measures against the auto-compact window.
model_label="${model_name} ($(format_tokens "$context_window_size"))"

# Yellow warning when token usage exceeds 262k
TOKEN_WARNING=262144
if [ "$used_tokens" -ge "$TOKEN_WARNING" ]; then
    token_color="${YELLOW}"
else
    token_color="${DIM}"
fi

# =========================================================
# Format session cost display
# =========================================================

cost_display=$(awk -v c="$session_cost" 'BEGIN {
    if (c < 0.01) printf "$%.3f", c
    else printf "$%.2f", c
}')

# =========================================================
# Build rate limit display (5-hour and weekly windows)
#
# Each window renders as a vertical block character (▁–█) mapping
# usage to 8 levels, the percentage, and the time remaining until
# the window resets. The two segments are concatenated, 5-hour
# first and weekly second.
#
# A window is omitted entirely when its rate_limits entry is absent
# (API key users, or before the first API response in a session),
# so subscribers see both while everyone else sees neither.
# =========================================================

# Read the weekly (seven-day) window alongside the 5-hour one parsed above.
rate_limit_week_pct=$(echo "$input" | jq -r '.rate_limits.seven_day.used_percentage // empty')
rate_limit_week_resets_at=$(echo "$input" | jq -r '.rate_limits.seven_day.resets_at // empty')

# Format the seconds remaining until a reset epoch as a compact span such
# as "47m", "2h13m", or "3d4h12m". Larger units are dropped while zero, so
# the 5-hour window naturally never shows a day component. A window that
# has already lapsed (or whose epoch is in the past) renders as "0m".
format_remaining() {
    local target="$1"
    local now remaining days hours mins out=""

    now=$(/bin/date +%s)
    remaining=$(( target - now ))
    if [ "$remaining" -lt 0 ]; then remaining=0; fi

    days=$(( remaining / 86400 ))
    hours=$(( (remaining % 86400) / 3600 ))
    mins=$(( (remaining % 3600) / 60 ))

    if [ "$days" -gt 0 ]; then out="${out}${days}d"; fi
    if [ "$days" -gt 0 ] || [ "$hours" -gt 0 ]; then out="${out}${hours}h"; fi
    out="${out}${mins}m"

    printf '%s' "$out"
}

# Render a single window segment: leading separator, colored level bar,
# percentage, and the time remaining. Prints nothing when the window's
# percentage is unavailable.
build_rate_segment() {
    local pct="$1" resets_at="$2"
    [ -z "$pct" ] && return 0

    # Vertical progress bar: map 0–100% to one of 8 block characters
    local bar rounded color remaining
    bar=$(awk -v pct="$pct" 'BEGIN {
        split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", bars, " ")
        idx = int(pct / 100 * 8)
        if (idx < 1) idx = 1
        if (idx > 8) idx = 8
        printf "%s", bars[idx]
    }')

    rounded=$(awk -v pct="$pct" 'BEGIN { printf "%.0f", pct }')

    # Color each segment using the same thresholds as the context bar
    if   [ "$rounded" -ge 80 ]; then color="$RED"
    elif [ "$rounded" -ge 70 ]; then color="$ORANGE"
    elif [ "$rounded" -ge 60 ]; then color="$YELLOW"
    else                            color="$GREEN"
    fi

    remaining=""
    if [ -n "$resets_at" ]; then
        remaining=$(format_remaining "$resets_at")
    fi

    if [ -n "$remaining" ]; then
        printf "  ${color}%s${RESET} ${DIM}%s%%${RESET} ${DIM}(%s)${RESET}" \
            "$bar" "$rounded" "$remaining"
    else
        printf "  ${color}%s${RESET} ${DIM}%s%%${RESET}" \
            "$bar" "$rounded"
    fi
}

rate_limit_display="$(build_rate_segment "$rate_limit_pct" "$rate_limit_resets_at")$(build_rate_segment "$rate_limit_week_pct" "$rate_limit_week_resets_at")"

# =========================================================
# Shorten directory for display:
#   1. Replace $HOME with ~
#   2. Abbreviate intermediate path components to the shortest
#      unique prefix among their siblings, so the result is
#      unambiguously tab-completable back to the full path.
#      e.g. ~/Development/github/jakobwesthoff/portalis
#        → ~/De/g/j/portalis  (if ~/Documents and ~/Downloads exist)
# =========================================================

# shortest_unique_prefix DIR NAME
# Prints the shortest prefix of NAME that is unique among the
# directory entries in DIR (case-sensitive, directories only).
shortest_unique_prefix() {
    local parent="$1" name="$2"
    local len max siblings

    max=${#name}

    # Collect sibling directory names (excluding the target itself)
    mapfile -t siblings < <(
        find "$parent" -maxdepth 1 -mindepth 1 -type d -not -name "$name" \
            -exec basename {} \; 2>/dev/null
    )

    # If no siblings, one character is enough
    if [ ${#siblings[@]} -eq 0 ]; then
        printf '%s' "${name:0:1}"
        return
    fi

    for (( len=1; len<=max; len++ )); do
        local prefix="${name:0:$len}"
        local collision=false
        for sib in "${siblings[@]}"; do
            if [[ "${sib:0:$len}" == "$prefix" ]]; then
                collision=true
                break
            fi
        done
        if ! $collision; then
            printf '%s' "$prefix"
            return
        fi
    done

    # Full name needed (all siblings share every prefix — unlikely)
    printf '%s' "$name"
}

short_dir="${cwd/#$HOME/\~}"

IFS='/' read -ra parts <<< "$short_dir"
display_dir=""
last_idx=$(( ${#parts[@]} - 1 ))

# Rebuild the real path incrementally so we can inspect siblings
real_path=""

for i in "${!parts[@]}"; do
    part="${parts[$i]}"

    if [ "$i" -eq "$last_idx" ] || [ "$part" = "~" ] || [ -z "$part" ]; then
        # Keep the last component and ~ in full
        display_dir="${display_dir}${part}"
    else
        # Find shortest unique prefix among sibling directories
        if [ "$part" = "~" ]; then
            parent="$HOME"
        elif [ -z "$real_path" ]; then
            parent="/"
        else
            parent="$real_path"
        fi
        abbrev=$(shortest_unique_prefix "$parent" "$part")
        display_dir="${display_dir}${abbrev}"
    fi

    # Track the real filesystem path for the next iteration
    if [ "$part" = "~" ]; then
        real_path="$HOME"
    elif [ -z "$real_path" ] && [ -z "$part" ]; then
        real_path=""
    else
        real_path="${real_path}/${part}"
    fi

    if [ "$i" -lt "$last_idx" ]; then
        display_dir="${display_dir}/"
    fi
done

# =========================================================
# Account badge
#
# The private and the work account run Claude Code with separate
# config directories, selected through CLAUDE_CONFIG_DIR, and both
# use this script. The badge in front of the line shows which one is
# active: a rounded pill of Nerd Font glyphs in a colour per account.
# Colours are the numbers 0-7 of the basic ANSI palette, so they
# follow the terminal theme.
# =========================================================

case "$config_dir" in
    "$HOME/.claude-jakob")
        # Private: user icon on yellow
        badge_color=3
        badge_label=$''
        ;;
    "$HOME/.claude")
        # Work: building icon on blue
        badge_color=4
        badge_label=$''
        ;;
    *)
        # Any other config shows its own name on grey, so it never
        # passes for one of the two accounts above.
        badge_color=7
        badge_label="${config_dir##*/}"
        badge_label="${badge_label#.claude-}"
        ;;
esac

# The half-circle glyphs take the badge colour as foreground and form
# the rounded ends around the filled middle.
badge="\033[3${badge_color}m"$''"${RESET}"
badge="${badge}\033[4${badge_color};30m${badge_label}${RESET}"
badge="${badge}\033[3${badge_color}m"$''"${RESET}"

# =========================================================
# Render the status line
# Format: [Account] [Model (Window)] │ [Directory]   [Bar] [%] [Tokens]  [Rate ▄ N% (Xpm)]  [$Cost]
# =========================================================

printf "%b ${DIM}%s${RESET} │ ${DIM}%s${RESET}   ${bar_color}%s${RESET} ${DIM}%s%%${RESET}  ${token_color}%s${RESET}%b  ${DIM}[%s]${RESET}\n" \
    "$badge" \
    "$model_label" \
    "$display_dir" \
    "$bar" \
    "$used" \
    "$token_display" \
    "$rate_limit_display" \
    "$cost_display"
