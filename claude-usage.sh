#!/usr/bin/env bash
# Report Claude Code usage limits, projected usage, local token counts, and whether the weekly
# limit can still be exhausted given the 5-hour limit.
set -euo pipefail
export LC_ALL=C

CONFIG_DIR=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
HISTORY=${CLAUDE_USAGE_HISTORY:-${XDG_STATE_HOME:-$HOME/.local/state}/claude-usage/history.tsv}
WINDOW=$((5 * 3600))
WEEK=$((7 * 86400))
# Session percentage that must be observed before history is trusted.
MIN_OBSERVED=20

usage() {
    cat <<EOF
Usage: ${0##*/} [-o FILE] [-h]
  -o FILE   also write the report to FILE (overwritten)
  -h        show this help
EOF
}

die() { echo "error: $*" >&2; exit 1; }

# "Dec 29, 1:30am (Asia/Kolkata)" -> epoch seconds
reset_epoch() {
    local text=$1 tz when epoch
    tz=$(sed -n 's/.*(\(.*\)).*/\1/p' <<<"$text")
    when=${text%% (*}
    when=${when/,/}
    when=${when/ at / }
    epoch=$(TZ=${tz:-${TZ:-}} date -d "$when" +%s) || die "cannot parse reset time: $text"
    # The year is not printed, so a January reset seen in December looks past.
    if ((epoch < NOW - 86400)); then
        epoch=$(TZ=${tz:-${TZ:-}} date -d "$when next year" +%s)
    fi
    echo "$epoch"
}

# Prints "<percent> <reset epoch>" for the /usage line starting with $1.
# The epoch is 0 when the line has no reset time (no window is running).
limit_line() {
    local line pct reset=0
    line=$(grep -m1 -F "$1" <<<"$RAW") || die "no '$1' line in /usage output"
    pct=$(sed -n 's/.*: *\([0-9.]*\)% used.*/\1/p' <<<"$line")
    [[ -n $pct ]] || die "unexpected format: $line"
    if [[ $line == *"resets "* ]]; then
        reset=$(reset_epoch "${line##*resets }")
    fi
    echo "$pct $reset"
}

# One TSV row per API request since $1: epoch, model, in, write5m, write1h, read, out
collect_tokens() {
    [[ -d $CONFIG_DIR/projects ]] || return 0
    find "$CONFIG_DIR/projects" -name '*.jsonl' -newermt "@$1" -print0 |
        xargs -0 -r cat |
        jq -rR --argjson since "$1" '
            fromjson?
            | select(.type == "assistant" and .message.usage != null and .message.model != "<synthetic>")
            | (.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) as $t
            | select($t >= $since)
            | .message.usage as $u
            | ($u.cache_creation.ephemeral_1h_input_tokens // 0) as $h
            | [ "\(.message.id):\(.requestId)", $t, .message.model,
                ($u.input_tokens // 0),
                (($u.cache_creation_input_tokens // 0) - $h), $h,
                ($u.cache_read_input_tokens // 0),
                ($u.output_tokens // 0) ]
            | @tsv' |
        # A request is logged once per content block; keep its last entry.
        awk -F'\t' -v OFS='\t' '{ row[$1] = $2 OFS $3 OFS $4 OFS $5 OFS $6 OFS $7 OFS $8 }
                                END { for (k in row) print row[k] }'
}

token_table() { # $1 = start epoch
    awk -F'\t' -v since="$1" '
        $1 >= since {
            m = $2; seen[m] = 1
            n[m]++; i[m] += $3; w[m] += $4 + $5; r[m] += $6; o[m] += $7
            N++; I += $3; W += $4 + $5; R += $6; O += $7
        }
        END {
            f = "  %-28s %8d %12d %13d %13d %11d\n"
            printf "  %-28s %8s %12s %13s %13s %11s\n", "model", "requests", "input", "cache write", "cache read", "output"
            for (m in seen) printf f, m, n[m], i[m], w[m], r[m], o[m]
            printf f, "total", N, I, W, R, O
        }' <<<"$TOKENS"
}

# Tokens since $1, weighted roughly by API price. The weights are assumptions:
# Anthropic does not publish how tokens count against subscription limits.
weighted_tokens() {
    awk -F'\t' -v since="$1" '
        $1 >= since {
            k = 3
            if ($2 ~ /haiku/) k = 1
            if ($2 ~ /opus/)  k = 5
            if ($2 ~ /fable/) k = 10
            total += k * ($3 + 1.25 * $4 + 2 * $5 + 0.1 * $6 + 5 * $7)
        }
        END { printf "%.0f\n", total }' <<<"$TOKENS"
}

# Weekly percent consumed per full 5-hour window, measured from saved samples.
# Only differences within one (session, week) pair are comparable.
history_rate() {
    awk -F'\t' -v min="$MIN_OBSERVED" '
        {
            k = $2 FS $3
            if (!(k in s0)) { s0[k] = s1[k] = $4; w0[k] = w1[k] = $5 }
            if ($4 < s0[k]) s0[k] = $4
            if ($4 > s1[k]) s1[k] = $4
            if ($5 < w0[k]) w0[k] = $5
            if ($5 > w1[k]) w1[k] = $5
        }
        END {
            for (k in s0) { ds += s1[k] - s0[k]; dw += w1[k] - w0[k] }
            if (ds >= min && dw > 0) printf "%.4f %d\n", 100 * dw / ds, ds
        }' "$HISTORY"
}

feasibility() {
    local rate="" low="" high="" source="" observed
    local future max_windows session_left

    # Windows that can still be opened after the current one, before the weekly reset.
    future=$(((WEEK_RESET - SESSION_RESET + WINDOW - 1) / WINDOW))
    ((future < 0)) && future=0
    max_windows=$(((WEEK + WINDOW - 1) / WINDOW))
    session_left=$(awk -v s="$SESSION_PCT" -v a="$ACTIVE" 'BEGIN { print a * (100 - s) / 100 }')

    echo "  5-hour windows in a week:        $max_windows at most"
    echo "  Windows left before reset:       current ($(awk -v x="$session_left" 'BEGIN { printf "%.0f", 100 * x }')% unused, $((ACTIVE * (SESSION_RESET - NOW) / 60)) min left) + $future more"
    awk -v n="$max_windows" 'BEGIN {
        printf "  Break-even from a fresh week:    one full window must cost >= %.2f%% of the weekly limit\n", 100 / n }'

    read -r rate observed < <(history_rate) || true
    if [[ -n ${rate:-} ]]; then
        low=$rate high=$rate
        source="measured from saved samples (${observed}% of session usage observed)"
    else
        local ts tw
        ts=$(weighted_tokens $((SESSION_RESET - WINDOW)))
        tw=$(weighted_tokens $((WEEK_RESET - WEEK)))
        # Percentages are rounded, so carry +/-0.5 through as a range.
        read -r rate low high < <(awk -v s="$SESSION_PCT" -v w="$WEEK_PCT" -v ts="$ts" -v tw="$tw" 'BEGIN {
            if (s < 1 || w < 1 || ts <= 0 || tw <= 0) exit
            q = ts / tw
            q *= 100
            printf "%.4f %.4f %.4f\n", w * q / s, (w - 0.5) * q / (s + 0.5), (w + 0.5) * q / (s - 0.5)
        }') || true
        source="rough estimate from this machine's token logs"
    fi

    if [[ -z ${rate:-} ]]; then
        echo "  Verdict: UNKNOWN. Not enough data yet; run this again after using Claude."
        return
    fi

    awk -v rate="$rate" -v low="$low" -v high="$high" -v src="$source" \
        -v week="$WEEK_PCT" -v left="$session_left" -v future="$future" '
    BEGIN {
        remaining = 100 - week
        avail = left + future
        printf "  Weekly cost of one full window:  %.2f%% (range %.2f-%.2f%%)\n", rate, low, high
        printf "  Source:                          %s\n", src
        printf "  Full windows needed:             %.1f of %.1f available\n", remaining / rate, avail
        printf "  Most weekly usage reachable:     %.0f%%\n", (week + avail * rate > 100 ? 100 : week + avail * rate)
        if (remaining <= 0)           v = "ALREADY EXHAUSTED"
        else if (avail * low >= remaining)  v = "YES, the weekly limit can still be exhausted"
        else if (avail * high < remaining)  v = "NO, the 5-hour limit prevents it"
        else                                v = "UNCERTAIN, the estimate range spans both outcomes"
        print "  Verdict: " v
        if (remaining > 0 && avail * rate >= remaining)
            printf "  Pace needed:                     %.1f full windows (%.0f%% of those left)\n", remaining / rate, 100 * remaining / rate / avail
    }'
}

# Straight-line projection to the reset, at the average pace of this period.
# $1 = label, $2 = percent used, $3 = reset epoch, $4 = period length in seconds
project() {
    local elapsed=$((NOW - ($3 - $4))) hit
    ((elapsed > 0)) || elapsed=1
    awk -v label="$1" -v used="$2" -v e="$elapsed" -v len="$4" 'BEGIN {
        end = used * len / e
        printf "  %-16s %s%% used, %.0f%% of the time gone -> ", label, used, 100 * e / len
        if (used >= 100)    printf "already at the limit\n"
        else if (end > 100) printf "on course to hit the limit early\n"
        else                printf "about %.0f%% by reset, %.0f%% left unused\n", end, 100 - end
        if (e < len / 10)   printf "  %-16s (early in the period, so this can swing a lot)\n", ""
    }'
    # When the limit will be reached, if that is before the reset.
    hit=$(awk -v used="$2" -v e="$elapsed" -v now="$NOW" -v reset="$3" 'BEGIN {
        if (used <= 0 || used >= 100) exit
        t = now + (100 - used) * e / used
        if (t < reset) printf "%.0f", t
    }')
    if [[ -n $hit ]]; then
        printf '  %-16s limit reached around %s\n' "" "$(date -d "@$hit" '+%a %b %-d, %H:%M')"
    fi
}

projection() {
    if ((ACTIVE)); then
        project "5-hour window:" "$SESSION_PCT" "$SESSION_RESET" "$WINDOW"
    else
        echo "  5-hour window:   none running"
    fi
    project "Week:" "$WEEK_PCT" "$WEEK_RESET" "$WEEK"
}

report() {
    printf 'Claude usage report, %s\n' "$(date '+%F %H:%M %Z')"
    printf '\n== /usage ==\n%s\n' "$RAW"
    printf '\n== Likely usage at the current pace ==\n'
    projection
    printf '\n== Tokens, current 5-hour window (this machine) ==\n'
    token_table $((SESSION_RESET - ACTIVE * WINDOW))
    printf '\n== Tokens, current week (this machine) ==\n'
    token_table $((WEEK_RESET - WEEK))
    printf '\n== Can the weekly limit be exhausted? ==\n'
    feasibility
    printf '\n  Assumes nonstop use: every remaining window is started and filled.\n'
}

main() {
    local outfile="" opt cmd text
    while getopts ':o:h' opt; do
        case $opt in
            o) outfile=$OPTARG ;;
            h) usage; exit 0 ;;
            :) die "-$OPTARG needs an argument" ;;
            *) usage >&2; exit 2 ;;
        esac
    done
    shift $((OPTIND - 1))
    (($# == 0)) || { usage >&2; exit 2; }

    for cmd in claude jq awk; do
        command -v "$cmd" >/dev/null || die "$cmd is not installed"
    done

    RAW=$(timeout 90 claude -p "/usage" </dev/null) || die "claude -p /usage failed"
    NOW=$(date +%s)

    text=$(limit_line "Current session")
    read -r SESSION_PCT SESSION_RESET <<<"$text"
    text=$(limit_line "Current week (all models)")
    read -r WEEK_PCT WEEK_RESET <<<"$text"
    ((WEEK_RESET > 0)) || die "no weekly reset time in /usage output"
    ACTIVE=1
    if ((SESSION_RESET == 0)); then
        # No window is running: nothing is left over, and the next can start now.
        ACTIVE=0 SESSION_RESET=$NOW
    fi

    mkdir -p "$(dirname "$HISTORY")"
    printf '%s\t%s\t%s\t%s\t%s\n' "$NOW" "$SESSION_RESET" "$WEEK_RESET" "$SESSION_PCT" "$WEEK_PCT" >>"$HISTORY"

    TOKENS=$(collect_tokens $((WEEK_RESET - WEEK)))

    if [[ -n $outfile ]]; then
        report | tee -- "$outfile"
    else
        report
    fi
}

main "$@"
