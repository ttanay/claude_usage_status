#!/usr/bin/env bash
# Report Claude Code usage limits, projected usage, local token counts, and whether the weekly
# limit can still be exhausted given the 5-hour limit.
set -euo pipefail
export LC_ALL=C

CONFIG_DIR=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
HISTORY=${CLAUDE_USAGE_STATUS_HISTORY:-${XDG_STATE_HOME:-$HOME/.local/state}/claude_usage_status/history.tsv}
WINDOW=$((5 * 3600))
WEEK=$((7 * 86400))
# Session percentage that must be observed before history is trusted.
MIN_OBSERVED=20
# Projected weekly percentage from which --status reports "consume".
CONSUME_MIN=90

# Every output field, in output order. Names follow the status line JSON where
# it has an equivalent. Times are epoch seconds.
FIELDS=(
    generated_at
    five_hour_used_percentage five_hour_resets_at five_hour_minutes_left
    five_hour_elapsed_percentage five_hour_projected_percentage
    five_hour_unused_percentage five_hour_limit_reached_at
    seven_day_used_percentage seven_day_resets_at
    seven_day_elapsed_percentage seven_day_projected_percentage
    seven_day_unused_percentage seven_day_limit_reached_at
    windows_per_week windows_left_after_current windows_available windows_needed
    break_even_window_cost_percentage window_cost_percentage
    window_cost_low_percentage window_cost_high_percentage window_cost_source
    max_reachable_percentage exhaustible
    five_hour_tokens seven_day_tokens raw_usage
)

usage() {
    cat <<EOF
Usage: ${0##*/} [options]
  -s, --status          print a one-line summary, e.g. for a status bar
  -j, --json            output a JSON object
  -f, --fields LIST     output only these fields (comma-separated)
  -e, --exclude LIST    output all fields except these (comma-separated)
  -l, --list-fields     list the field names and exit
  -o, --output FILE     also write the output to FILE (overwritten)
  -h, --help            show this help

With no -s, -j, -f or -e, a human-readable report is printed. With -f or -e and
no -j, fields are printed as name=value lines.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
bad_usage() { echo "error: $*" >&2; usage >&2; exit 2; }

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

# JSON array with one object per API request since $1.
collect_tokens() {
    local dir=$CONFIG_DIR/projects
    [[ -d $dir ]] || { echo '[]'; return; }
    find "$dir" -name '*.jsonl' -newermt "@$1" -print0 |
        xargs -0 -r cat |
        jq -cR --argjson since "$1" '
            fromjson?
            | select(.type == "assistant" and .message.usage != null and .message.model != "<synthetic>")
            | (.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) as $t
            | select($t >= $since)
            | .message.usage as $u
            | ($u.cache_creation.ephemeral_1h_input_tokens // 0) as $h
            | { key: "\(.message.id):\(.requestId)", t: $t, model: .message.model,
                input: ($u.input_tokens // 0),
                write5m: (($u.cache_creation_input_tokens // 0) - $h), write1h: $h,
                read: ($u.cache_read_input_tokens // 0),
                output: ($u.output_tokens // 0) }' |
        # A request is logged once per content block; keep its last entry.
        jq -cs '[INDEX(.[]; .key)[]]'
}

# Builds the JSON object holding every field.
build_json() {
    collect_tokens $((WEEK_RESET - WEEK)) |
        jq --rawfile history "$HISTORY" --arg raw "$RAW" \
            --argjson now "$NOW" --argjson active "$ACTIVE" \
            --argjson s "$SESSION_PCT" --argjson sr "$SESSION_RESET" \
            --argjson w "$WEEK_PCT" --argjson wr "$WEEK_RESET" \
            --argjson window "$WINDOW" --argjson week "$WEEK" \
            --argjson min "$MIN_OBSERVED" '
    def round2: if . == null then null else . * 100 | round / 100 end;

    . as $requests
    | def since($t): [$requests[] | select(.t >= $t)];

    def summary: {
        requests: length,
        input_tokens: (map(.input) | add // 0),
        cache_write_tokens: (map(.write5m + .write1h) | add // 0),
        cache_read_tokens: (map(.read) | add // 0),
        output_tokens: (map(.output) | add // 0) };
    def by_model:
        (group_by(.model) | map({key: .[0].model, value: summary}) | from_entries)
        + {total: summary};

    # Weighted roughly by API price. The weights are assumptions: Anthropic does
    # not publish how tokens count against subscription limits.
    def weighted:
        map((if .model | test("haiku") then 1
             elif .model | test("opus") then 5
             elif .model | test("fable") then 10
             else 3 end)
            * (.input + 1.25 * .write5m + 2 * .write1h + 0.1 * .read + 5 * .output))
        | add // 0;

    # Straight-line projection at the average pace of the period.
    def project($used; $reset; $len):
        ([$now - ($reset - $len), 1] | max) as $e
        | ($used * $len / $e) as $end
        | (if $used > 0 and $used < 100 then $now + (100 - $used) * $e / $used else null end) as $hit
        | { elapsed: (100 * $e / $len | round2),
            projected: ($end | round2),
            unused: ([100 - $end, 0] | max | round2),
            reached: (if $hit != null and $hit < $reset then ($hit | round) else null end) };

    # Weekly percent per full window, measured from saved samples. Only
    # differences within one (session, week) pair are comparable.
    def from_history:
        [ $history | split("\n")[] | select(length > 0) | split("\t") | map(tonumber) ]
        | group_by([.[1], .[2]])
        | map({ds: (map(.[3]) | max - min), dw: (map(.[4]) | max - min)})
        | {ds: (map(.ds) | add // 0), dw: (map(.dw) | add // 0)}
        | if .ds >= $min and .dw > 0
          then (100 * .dw / .ds) as $r
               | {rate: $r, low: $r, high: $r, source: "history"}
          else null end;

    # Percentages are rounded, so carry +/-0.5 through as a range.
    def from_tokens:
        (since($sr - $window) | weighted) as $ts
        | (since($wr - $week) | weighted) as $tw
        | if $s < 1 or $w < 1 or $ts <= 0 or $tw <= 0 then null
          else (100 * $ts / $tw) as $q
               | { rate: ($w * $q / $s),
                   low: (($w - 0.5) * $q / ($s + 0.5)),
                   high: (($w + 0.5) * $q / ($s - 0.5)),
                   source: "token_estimate" }
          end;

    (from_history // from_tokens) as $c
    | (if $active == 1 then project($s; $sr; $window) else {} end) as $p5
    | project($w; $wr; $week) as $p7
    | ([(($wr - $sr) / $window | ceil), 0] | max) as $future
    | ($active * (100 - $s) / 100 + $future) as $avail
    | (100 - $w) as $remaining
    | (($week / $window) | ceil) as $per_week
    | {
        generated_at: $now,
        five_hour_used_percentage: $s,
        five_hour_resets_at: (if $active == 1 then $sr else null end),
        five_hour_minutes_left: (if $active == 1 then (($sr - $now) / 60 | floor) else null end),
        five_hour_elapsed_percentage: $p5.elapsed,
        five_hour_projected_percentage: $p5.projected,
        five_hour_unused_percentage: $p5.unused,
        five_hour_limit_reached_at: $p5.reached,
        seven_day_used_percentage: $w,
        seven_day_resets_at: $wr,
        seven_day_elapsed_percentage: $p7.elapsed,
        seven_day_projected_percentage: $p7.projected,
        seven_day_unused_percentage: $p7.unused,
        seven_day_limit_reached_at: $p7.reached,
        windows_per_week: $per_week,
        windows_left_after_current: $future,
        windows_available: ($avail | round2),
        windows_needed: (if $c then ($remaining / $c.rate | round2) else null end),
        break_even_window_cost_percentage: (100 / $per_week | round2),
        window_cost_percentage: ($c.rate | round2),
        window_cost_low_percentage: ($c.low | round2),
        window_cost_high_percentage: ($c.high | round2),
        window_cost_source: $c.source,
        max_reachable_percentage:
            (if $c then ([$w + $avail * $c.rate, 100] | min | round2) else null end),
        exhaustible:
            (if $remaining <= 0 then "already_exhausted"
             elif $c == null then "unknown"
             elif $avail * $c.low >= $remaining then "yes"
             elif $avail * $c.high < $remaining then "no"
             else "uncertain" end),
        five_hour_tokens: (if $active == 1 then since($sr - $window) else [] end | by_model),
        seven_day_tokens: (since($wr - $week) | by_model),
        raw_usage: $raw
    }'
}

# Keeps the requested fields, in the order of FIELDS or of -f.
select_fields() { # $1 = fields, $2 = excluded, both comma-separated
    jq --arg f "${1:-$(IFS=,; echo "${FIELDS[*]}")}" --arg e "$2" '
        . as $all
        | ($f | split(",")) - ($e | split(","))
        | map({key: ., value: $all[.]}) | from_entries'
}

key_value() {
    jq -r 'to_entries[]
        | "\(.key)=\(.value | if . == null then ""
                              elif type == "string" and (contains("\n") | not) then .
                              else tojson end)"'
}

text_report() {
    jq -r '
    def when: strflocaltime("%a %b %-d, %H:%M");
    def pad($n): tostring | . + (" " * ([$n - length, 0] | max));
    def lpad($n): tostring | (" " * ([$n - length, 0] | max)) + .;
    def row($name; $a; $b; $c; $d; $e):
        "  \($name | pad(28)) \($a | lpad(8)) \($b | lpad(12)) \($c | lpad(13)) \($d | lpad(13)) \($e | lpad(11))";
    def table:
        row("model"; "requests"; "input"; "cache write"; "cache read"; "output"),
        (to_entries[] | .key as $k | .value
         | row($k; .requests; .input_tokens; .cache_write_tokens; .cache_read_tokens; .output_tokens));
    def projection($label; $used; $elapsed; $projected; $unused; $reached):
        "  \($label | pad(16)) \($used)% used, \($elapsed | round)% of the time gone -> "
        + (if $used >= 100 then "already at the limit"
           elif $projected > 100 then "on course to hit the limit early"
           else "about \($projected | round)% by reset, \($unused | round)% left unused" end),
        (if $elapsed < 10 then "                   (early in the period, so this can swing a lot)" else empty end),
        (if $reached then "                   limit reached around \($reached | when)" else empty end);

    "claude_usage_status report, \(.generated_at | strflocaltime("%F %H:%M %Z"))",
    "", "== /usage ==", .raw_usage,
    "", "== Likely usage at the current pace ==",
    (if .five_hour_resets_at then
        projection("5-hour window:"; .five_hour_used_percentage; .five_hour_elapsed_percentage;
            .five_hour_projected_percentage; .five_hour_unused_percentage; .five_hour_limit_reached_at)
     else "  5-hour window:   none running" end),
    projection("Week:"; .seven_day_used_percentage; .seven_day_elapsed_percentage;
        .seven_day_projected_percentage; .seven_day_unused_percentage; .seven_day_limit_reached_at),
    "", "== Tokens, current 5-hour window (this machine) ==", (.five_hour_tokens | table),
    "", "== Tokens, current week (this machine) ==", (.seven_day_tokens | table),
    "", "== Can the weekly limit be exhausted? ==",
    "  5-hour windows in a week:        \(.windows_per_week) at most",
    "  Windows left before reset:       current (\(if .five_hour_resets_at then 100 - .five_hour_used_percentage else 0 end)% unused, \(.five_hour_minutes_left // 0) min left) + \(.windows_left_after_current) more",
    "  Break-even from a fresh week:    one full window must cost >= \(.break_even_window_cost_percentage)% of the weekly limit",
    (if .window_cost_percentage then
        "  Weekly cost of one full window:  \(.window_cost_percentage)% (range \(.window_cost_low_percentage)-\(.window_cost_high_percentage)%)",
        "  Source:                          \(if .window_cost_source == "history" then "measured from saved samples" else "rough estimate from this machine'\''s token logs" end)",
        "  Full windows needed:             \(.windows_needed) of \(.windows_available) available",
        "  Most weekly usage reachable:     \(.max_reachable_percentage)%"
     else empty end),
    "  Verdict: " + ({
        yes: "YES, the weekly limit can still be exhausted",
        no: "NO, the 5-hour limit prevents it",
        uncertain: "UNCERTAIN, the estimate range spans both outcomes",
        unknown: "UNKNOWN. Not enough data yet; run this again after using Claude.",
        already_exhausted: "ALREADY EXHAUSTED"
     }[.exhaustible]),
    "", "  Assumes nonstop use: every remaining window is started and filled."
    '
}

# One line for status bars. use_projection is where the week ends at the current pace:
# exhaust (limit hit before the reset), consume (at least CONSUME_MIN% used) or waste.
status_line() {
    jq -r --argjson min "$CONSUME_MIN" '
    "5h \(.five_hour_used_percentage)% · wk \(.seven_day_used_percentage)% · use_projection:" +
        (if .seven_day_used_percentage >= 100 or .seven_day_projected_percentage > 100 then "exhaust"
         elif .seven_day_projected_percentage >= $min then "consume"
         else "waste" end)'
}

main() {
    local outfile="" status=0 json=0 fields="" exclude="" selecting=0 cmd text data name
    while (($#)); do
        # Accept --name=value as well as --name value.
        if [[ $1 == --*=* ]]; then
            set -- "${1%%=*}" "${1#*=}" "${@:2}"
        fi
        case $1 in
            -s | --status) status=1; shift ;;
            -j | --json) json=1; shift ;;
            -f | --fields | -e | --exclude | -o | --output)
                (($# >= 2)) && [[ -n $2 ]] || bad_usage "$1 needs an argument"
                case $1 in
                    -f | --fields) fields+=${fields:+,}$2; selecting=1 ;;
                    -e | --exclude) exclude+=${exclude:+,}$2; selecting=1 ;;
                    *) outfile=$2 ;;
                esac
                shift 2 ;;
            -l | --list-fields) printf '%s\n' "${FIELDS[@]}"; exit 0 ;;
            -h | --help) usage; exit 0 ;;
            *) bad_usage "unknown argument: $1" ;;
        esac
    done

    ((status && (json || selecting))) && bad_usage "--status cannot be combined with -j, -f or -e"

    # Reject typos before spending time on /usage.
    local -a names
    IFS=, read -ra names <<<"$fields${fields:+,}$exclude"
    for name in "${names[@]}"; do
        [[ " ${FIELDS[*]} " == *" $name "* && $name != *" "* ]] ||
            bad_usage "unknown field: '$name' (see --list-fields)"
    done

    for cmd in claude jq; do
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

    data=$(build_json)
    if ((selecting)); then
        data=$(select_fields "$fields" "$exclude" <<<"$data")
    fi

    render() {
        if ((status)); then
            status_line <<<"$data"
        elif ((json)); then
            printf '%s\n' "$data"
        elif ((selecting)); then
            key_value <<<"$data"
        else
            text_report <<<"$data"
        fi
    }
    if [[ -n $outfile ]]; then
        render | tee -- "$outfile"
    else
        render
    fi
}

main "$@"
