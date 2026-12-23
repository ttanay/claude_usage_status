# claude_usage_status

Shows your Claude Code subscription usage: how much of the 5-hour and weekly
limits you have used, how much you are likely to use by each reset, and whether
the weekly limit can still be exhausted given the 5-hour limit.

## Requirements

- Claude Code (`claude`) on your `PATH`, logged in with a subscription
- `bash`, `jq`, and GNU `date` (standard on Linux)

## Usage

```bash
./claude_usage_status.sh                  # readable report
./claude_usage_status.sh --status         # one-line summary for a status bar
./claude_usage_status.sh --json           # all fields as JSON
./claude_usage_status.sh -o report.txt    # print and also write to a file
./claude_usage_status.sh --help
```

| Option | Short | Description |
|---|---|---|
| `--status` | `-s` | One-line summary; not combinable with `-j`, `-f` or `-e` |
| `--json` | `-j` | Output a JSON object |
| `--fields LIST` | `-f` | Output only these fields (comma-separated) |
| `--exclude LIST` | `-e` | Output all fields except these (comma-separated) |
| `--list-fields` | `-l` | List the field names and exit |
| `--output FILE` | `-o` | Also write the output to FILE (overwritten) |
| `--help` | `-h` | Show help |

With `-f` or `-e` and no `--json`, fields are printed as `name=value` lines.

```bash
./claude_usage_status.sh -f seven_day_used_percentage,exhaustible
./claude_usage_status.sh --json -e raw_usage,five_hour_tokens,seven_day_tokens
```

## Status line

`--status` prints a line such as `5h 3% · wk 8% · use_projection:waste`: the
5-hour usage, the weekly usage, and where the week will end at the current pace.

| `use_projection` | Meaning |
|---|---|
| `exhaust` | The weekly limit is hit before the reset, or already is |
| `consume` | 90-100% of the limit is used by the reset |
| `waste` | Less than 90% is used by the reset |

This is the straight-line projection described below, so it is unreliable early
in the week.

## Fields

Times are epoch seconds. A value that is not available is `null` in JSON and
empty in `name=value` output.

| Field | Meaning |
|---|---|
| `generated_at` | When the report was made |
| `five_hour_used_percentage`, `seven_day_used_percentage` | Limit used, from `/usage` |
| `five_hour_resets_at`, `seven_day_resets_at` | When the window resets |
| `five_hour_minutes_left` | Minutes until the 5-hour window resets |
| `five_hour_elapsed_percentage`, `seven_day_elapsed_percentage` | Share of the window that has passed |
| `five_hour_projected_percentage`, `seven_day_projected_percentage` | Likely usage at reset; over 100 means you hit the limit first |
| `five_hour_unused_percentage`, `seven_day_unused_percentage` | Likely amount left unused at reset |
| `five_hour_limit_reached_at`, `seven_day_limit_reached_at` | When the limit will be hit, if before reset |
| `windows_per_week` | Most 5-hour windows that fit in a week |
| `windows_left_after_current` | Windows that can still be started before the weekly reset |
| `windows_available` | The above plus the unused part of the current window |
| `windows_needed` | Full windows needed to exhaust the weekly limit |
| `break_even_window_cost_percentage` | Weekly cost a full window needs for a fresh week to be exhaustible |
| `window_cost_percentage` | Estimated share of the weekly limit one full window uses |
| `window_cost_low_percentage`, `window_cost_high_percentage` | Range of that estimate |
| `window_cost_source` | `history` or `token_estimate` |
| `max_reachable_percentage` | Highest weekly usage still reachable |
| `exhaustible` | `yes`, `no`, `uncertain`, `unknown` or `already_exhausted` |
| `five_hour_tokens`, `seven_day_tokens` | Requests and tokens per model, plus `total` |
| `raw_usage` | Unmodified `/usage` output |

## How the estimates work

**Projection.** A straight line from the average usage rate since the window
began. It is unreliable early in a window.

**Cost of a 5-hour window.** The script measures this in one of two ways:

- `history`: each run saves a sample. Changes in the two percentages between
  runs in the same 5-hour window give the ratio. This is used once those
  changes add up to at least 20% of session usage.
- `token_estimate`: until then, local token counts are compared with the
  percentages. Token types and models are weighted by an assumed relative cost.

## Limitations

- The token counts and estimate cover only this machine. Usage from claude.ai
  or other computers raises the percentages but does not appear in local logs.
- The token estimate can change a lot between runs, sometimes beyond its stated
  range, which only accounts for rounding of the percentages.
- The verdict assumes every remaining window is started and filled, including
  overnight.
- The script parses the text of `/usage`, so a Claude Code update that changes
  its wording can break it.

## Files

| Path | Purpose | Override |
|---|---|---|
| `~/.local/state/claude_usage_status/history.tsv` | Saved samples | `CLAUDE_USAGE_STATUS_HISTORY`, `XDG_STATE_HOME` |
| `~/.claude/projects/` | Session logs, read only | `CLAUDE_CONFIG_DIR` |
