#!/usr/bin/env bash
# Tests for bin/spend-report.py: dedupe, pricing, rewrites, away spend, ticks, alerts.
set -u
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cch.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
SR="$PWD/bin/spend-report.py"
PASS=0; FAIL=0
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1
fail() { echo "  FAIL: $1"; [[ -n "${2:-}" ]] && printf '    %s\n' "$2"; FAIL=$((FAIL+1)); }
command -v python3 >/dev/null || { echo "  SKIP: no python3"; exit 0; }
has() { [[ "$OUT" == *"$1"* ]] && pass "$2" || fail "$2" "wanted: $1"$'\n'"$OUT"; }

# One project, a main session and a subagent, from tests/lib/transcripts.py's record
# helpers. Times are 2026-10-20 UTC.
python3 - "$TMP/root" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
root = sys.argv[1]
main = os.path.join(root, 'proj', 'sess-main.jsonl')
sub = os.path.join(root, 'proj', 'sess-main', 'subagents', 'agent-sub1.jsonl')
day = lambda t: f'2026-10-20T{t}Z'
user = lambda t, text, kind: T.user(day(t), text, kind)
asst = lambda t, mid, model, **kw: T.asst(day(t), mid, model, **kw)
rows = [
    user('09:00:00', 'fix the build', 'human'),
    # 1M output at $20 = $20.00, streamed as two records.
    asst('09:00:10', 'm1', 'claude-opus-5-5', out=500_000),
    asst('09:00:11', 'm1', 'claude-opus-5-5', out=1_000_000),
    # 150k read at $0.20 = $0.03; 100k 1h write at $8 = $0.80: not a rewrite (write < half).
    asst('09:01:00', 'm2', 'claude-opus-5-5', read=150_000, w1=100_000),
    # Two hours later, no prompt typed since: away. 10k read = $0.002; 200k 5m write at $5 = $1.00, a rewrite.
    # A cron fire, as Claude Code records one: isMeta, with a scheduledFireId and no origin.
    T.scheduled(day('11:00:00'), 'comms-hub tick'),
    asst('11:00:05', 'm3', 'claude-opus-5-5', read=10_000, w5=200_000),
    # Any other isMeta record starts no turn, even one quoting the prompt.
    {**user('11:00:20', 'comms-hub tick, quoted in a caveat', None), 'isMeta': True},
    # Fast mode doubles: 100k output at $40 = $4.00.
    asst('11:00:30', 'm4', 'claude-opus-5-5', out=100_000, speed='fast'),
    # An advisor iteration, priced at its own model: 100k input at $10 = $1.00.
    asst('11:01:00', 'm5', 'claude-opus-5-5', out=0, iterations=[
        {'type': 'message', 'input_tokens': 0, 'output_tokens': 0},
        {'type': 'advisor_message', 'model': 'claude-fable-5-1', 'input_tokens': 100_000, 'output_tokens': 0}]),
    asst('11:02:00', 'm6', 'claude-unknown-9', out=1000),
]
T.write(main, rows)
# Haiku 5.5 over 100k tokens of prompt: 200k input at $0.50 = $0.10 and a 200k write at
# $0.625 = $0.125, which is the agent's first call, so not a rewrite. The second call
# re-writes its whole 30k context at $0.125 = $0.00375: a rewrite.
subrows = [asst('11:05:00', 's1', 'claude-haiku-5-5', inp=200_000, w5=200_000),
           asst('11:30:00', 's2', 'claude-haiku-5-5', w5=30_000)]
T.write(sub, subrows)
json.dump({'agentType': 'reviewer'}, open(sub[:-len('.jsonl')] + '.meta.json', 'w'))
PY
run() { OUT=$(TZ=UTC python3 "$SR" --root "$TMP/root" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 "$@" 2>&1); RC=$?; }

echo "=== advisor calls and the tokens each sent fresh ==="
python3 - "$TMP/adv/proj/s.jsonl" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
adv = lambda inp, w, r: {'type': 'advisor_message', 'model': 'claude-fable-5-1', 'input_tokens': inp,
                         'cache_creation_input_tokens': w, 'cache_read_input_tokens': r, 'output_tokens': 0}
T.write(sys.argv[1], [
    T.user('2026-10-20T09:00:00Z', 'go', 'human'),
    # Fresh: input and cache writes, never cache reads: 10k + 5k, then 30k + 0.
    T.asst('2026-10-20T09:00:05Z', 'v1', out=10, iterations=[{'type': 'message', 'input_tokens': 0, 'output_tokens': 10}, adv(10_000, 5_000, 50_000)]),
    T.asst('2026-10-20T09:01:05Z', 'v2', out=10, iterations=[{'type': 'message', 'input_tokens': 0, 'output_tokens': 10}, adv(30_000, 0, 70_000)])])
# A fork's copy of the first call: counted once, as its cost is.
T.write(sys.argv[1][:-len('.jsonl')] + '/subagents/agent-f.jsonl', [{**T.asst('2026-10-20T09:00:05Z', 'v1', out=10,
        iterations=[{'type': 'message', 'input_tokens': 0, 'output_tokens': 10}, adv(10_000, 5_000, 50_000)]), 'isSidechain': True}])
# A subagent's own call, 20k fresh at $10: $0.20, in a folder below subagents/.
T.write(sys.argv[1][:-len('.jsonl')] + '/subagents/runs/r1/agent-g.jsonl', [{**T.asst('2026-10-20T09:02:05Z', 'v3', out=10,
        iterations=[{'type': 'message', 'input_tokens': 0, 'output_tokens': 10}, adv(20_000, 0, 0)]), 'isSidechain': True}])
PY
A=$(TZ=UTC python3 "$SR" --root "$TMP/adv" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --json | jq -c '[.advisor_calls, .advisor_fresh_tokens,
  (.advisor_by | .main, .subagents | .calls, .fresh_tokens), (.advisor_by.subagents.cost | add * 100 | round),
  (([.advisor_by[].cost | add] | add) - (.advisor | add) | fabs < 1e-9), (.sessions, .subagents | keys | join(","))]')
[ "$A" = '[3,65000,2,45000,1,20000,20,true,"s","s/g"]' ] && pass "advisor calls from the main session (2, 45k fresh: input and cache writes, not cache reads; a fork's copy counted once) and a subagent (1, 20k, \$0.20), which sum to the advisor's cost; the subagent is its own session's" || fail "advisor fresh tokens" "$A"
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/adv" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00)
# Main: 10k and 30k input at $10, a 5k five-minute write at $12.50, 120k read at $0.25 (per million).
has 'advisor called from: main sessions $0.49, 2 calls, 22k fresh tokens each; subagents $0.20, 1 calls, 20k fresh tokens each' "the advisor line by caller, a subagent's transcript in a folder below subagents/ included"
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/adv" --since 2026-10-20T00:00:00+00:00 --until 2026-10-20T09:00:00+00:00)
[[ "$OUT" == *'advisor $0.00'* && "$OUT" != *'advisor called from'* ]] && pass "no advisor call: no line by caller" || fail "no advisor call" "$OUT"

echo "=== totals ==="
run
# 20 + 0.03 + 0.80 + 0.002 + 1.00 + 4.00 + 1.00 (advisor) + 0.10 + 0.125 + 0.00375
has 'total $27.06' "a streamed message counts once, at its final output, and every price applies"
has 'output $24.00' "fast mode doubles the output price"
has 'advisor $1.00 (1 calls, 100k fresh tokens each)' "the advisor iteration is priced at its own model, and its fresh tokens counted"
has 'advisor called from: main sessions $1.00, 1 calls, 100k fresh tokens each; subagents $0.00' "no subagent called it: \$0.00, no tokens a call"
has 'claude-unknown-9 (1 calls)' "an unpriced model is named, not dropped silently"
has '8 calls' "eight distinct calls in the window, the streamed one once, the unpriced one too"
[[ $RC -eq 0 ]] && pass "no limit set, exit 0" || fail "exit $RC with no limit"

echo "=== rewrites, away spend, subagents ==="
has '  1 $   0.23  2026-10-20 11:05  sess-mai/sub1' "the subagent's second call is a rewrite, its first is not, and both ran away"
has '  2 $   6.23  sess-mai' "a session's figures include its subagents'"
has 'reviewer' "the subagent's type comes from its meta file"
OUT_LINE=$(printf '%s\n' "$OUT" | grep '^away')
[[ "$OUT_LINE" == *'$6.23 in 6 calls'* ]] && pass "away: the calls more than 60 min after the last typed prompt" \
  || fail "away spend" "$OUT_LINE"
run --away 180
has 'away (no prompt typed in the 180 min before): $0.00' "--away widens the window"

echo "=== ticks and turns ==="
run --tick-prompt 'comms-hub tick' --turns
has "ticks whose prompt contains 'comms-hub tick': 1, \$6.00" "the tick is the turn its prompt started, subagents aside"
has 'scheduled  comms-hub tick' "a cron fire is a scheduled turn"
[[ "$OUT" != *'fix the build'* ]] && pass "--tick-prompt lists only the ticks" || fail "a non-tick turn was listed" "$OUT"
# A message from a peer session is recorded isMeta with origin kind peer, and starts a turn;
# any other isMeta record (a caveat, a reminder) does not.
python3 - "$TMP/peer/proj/s.jsonl" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
day = lambda t: f'2026-10-20T{t}Z'
T.write(sys.argv[1], [
    T.user(day('09:00:00'), 'fix the build', 'human'),
    T.asst(day('09:00:05'), 'p1', out=100_000),                                   # $2.00
    T.user(day('09:30:00'), 'a caveat', None, isMeta=True),
    T.user(day('10:00:00'), '3 items: review on #12', 'peer', isMeta=True, turnOrigin='peer'),
    T.asst(day('10:00:05'), 'p2', out=50_000)])                                   # $1.00
PY
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/peer" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --turns 2>&1)
[[ "$(grep -c '^  2026-10-20' <<< "$OUT")" == 2 && "$OUT" == *'$   1.00    1   0%    0k  s  peer  3 items'* \
   && "$OUT" == *'$   2.00    1   0%    0k  s  human  fix the build'* ]] \
  && pass "a peer message starts a turn of its own, charged its own calls; a caveat starts none" || fail "peer turn" "$OUT"

echo "=== turns by origin, and --turns SESSION ==="
python3 - "$TMP/origins/proj" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
d = sys.argv[1]
day = lambda t: f'2026-10-20T{t}Z'
tool = lambda name: [T.tool_use('u-' + name, name, {})]
T.write(os.path.join(d, 'sess-a1.jsonl'), [
    # user: one call, streamed, its Agent call in the first record only; 100k read, 120k context.
    T.user(day('09:00:00'), 'look into it', 'human'),
    T.asst(day('09:00:05'), 'a1', out=10, read=100_000, inp=20_000, content=tool('Agent')),
    T.asst(day('09:00:06'), 'a1', out=500, read=100_000, inp=20_000, content=[{'type': 'text', 'text': 'ok'}]),
    # An isMeta record with origin human starts no turn.
    T.user(day('09:10:00'), 'a reminder', 'human', isMeta=True),
    T.asst(day('09:10:05'), 'a1b', out=10, read=20_000),   # still the user's turn
    # peer: two calls, SendMessage in the second; 30k and 50k read.
    T.user(day('10:00:00'), '2 items', 'peer', isMeta=True, turnOrigin='peer'),
    T.asst(day('10:00:05'), 'a2', out=10, read=30_000),
    T.asst(day('10:00:10'), 'a3', out=10, read=50_000, content=tool('SendMessage')),
    # task notification: no act.
    T.user(day('11:00:00'), 'agent done', 'task-notification'),
    T.asst(day('11:00:05'), 'a4', out=10, read=40_000),
    # tick, a fire that also names an origin: the fire decides. It sends and reacts.
    T.scheduled(day('12:00:00'), 'loop tick', origin={'kind': 'peer'}),
    T.asst(day('12:00:05'), 'a5', out=10, read=60_000,
           content=tool('mcp__slack__slack_send_message') + tool('mcp__slack__add_reaction') + tool('mcp__hub__SendMessage') + tool('Bash')),
    # other: an SDK turn.
    T.user(day('13:00:00'), 'from the sdk', None, turnOrigin='sdk'),
    T.asst(day('13:00:05'), 'a6', out=10, read=10_000)])
# A second session whose id starts the same way. Its user turn makes three Agent/Task calls in one
# message (three spawns), posts once, and only reads reactions; a record whose content is no list
# is read, not a crash.
T.write(os.path.join(d, 'sess-a2.jsonl'), [
    T.user(day('14:00:00'), 'hi', 'human'),
    T.asst(day('14:00:05'), 'b1', out=10, content=[T.tool_use('u-g1', 'Agent', {}), T.tool_use('u-g2', 'Agent', {}),
                                                    T.tool_use('u-g3', 'Task', {}), T.tool_use('u-p', 'mcp__x__post_message', {}),
                                                    T.tool_use('u-r', 'mcp__slack__slack_get_reactions', {})]),
    T.asst(day('14:00:10'), 'b2', out=10, content=5),
    # A peer by turnOrigin alone, quoting the tick text; then a system isMeta record, inside its turn.
    T.user(day('15:00:00'), 'loop tick, quoted by a peer', None, isMeta=True, turnOrigin='peer'),
    T.asst(day('15:00:05'), 'b3', out=10),
    T.user(day('15:30:00'), 'a system note', None, isMeta=True, turnOrigin='system'),
    T.asst(day('15:30:05'), 'b4', out=10),
    # The other spelling of a task notification: it schedules a message and reacts.
    T.user(day('16:00:00'), 'agent done', 'task_notification'),
    T.asst(day('16:00:05'), 'b5', out=10, content=[T.tool_use('u-s', 'mcp__slack__slack_schedule_message', {}),
                                                    T.tool_use('u-k', 'slack_react', {})])])
# A third session: an Agent tool use with no id in both streamed records of one call (once),
# and a Task whose id is no string (read, counted once).
T.write(os.path.join(d, 'sess-b3.jsonl'), [
    T.user(day('17:00:00'), 'spawn', None, turnOrigin='sdk'),   # other: the user median stays over two turns
    T.asst(day('17:00:05'), 'c1', out=10, content=[{'type': 'tool_use', 'name': 'Agent', 'input': {}}]),
    T.asst(day('17:00:06'), 'c1', out=20, content=[{'type': 'tool_use', 'name': 'Agent', 'input': {}},
                                                    {'type': 'tool_use', 'id': {'x': 1}, 'name': 'Task', 'input': {}}])])
# A fork subagent copying the user turn's call: its Agent call counts once.
T.write(os.path.join(d, 'sess-a1', 'subagents', 'agent-f.jsonl'),
        [{**T.asst(day('09:00:05'), 'a1', out=10, read=100_000, inp=20_000, content=tool('Agent')), 'isSidechain': True}])
PY
orun() { OUT=$(TZ=UTC python3 "$SR" --root "$TMP/origins" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 "$@" 2>&1); RC=$?; }
orun --turns sess-a1 --json
O=$(python3 -c 'import json,sys; o=json.loads(sys.argv[1])["origins"]
print(json.dumps({k: [v["turns"], v["calls"], v["read"], v["per_call_read"], v["median_ctx"], [v["acts"][a] for a in ("send","route","spawn","react")], v["no_act"], dict(v["kinds"])]
                  for k, v in o.items() if v["turns"]}, sort_keys=True))' "$OUT" 2>&1)
WANT='{"other": [1, 1, 10000, 10000.0, 10000, [0, 0, 0, 0], 1, {"sdk": 1}], "peer": [1, 2, 80000, 40000.0, 50000, [0, 1, 0, 0], 0, {"peer": 1}], "task notification": [1, 1, 40000, 40000.0, 40000, [0, 0, 0, 0], 1, {"task-notification": 1}], "tick": [1, 1, 60000, 60000.0, 60000, [1, 1, 0, 1], 0, {"scheduled": 1}], "user": [1, 2, 120000, 60000.0, 120000, [0, 0, 1, 0], 0, {"human": 1}]}'
[[ "$O" == "$WANT" ]] && pass "each origin's turns, calls, cache read, median context, acts and turns with no act" \
  || fail "origins" "wanted: $WANT"$'\n'"    got:    $O"
orun --turns sess-a1
has '  user: 1, ' "the text has a line per origin"
has '  other (sdk 1): 1, ' "other names its kinds"
has 'acts from: ' "and the tools its acts were matched from"
[[ "$OUT" == *'Agent 1'* && "$OUT" == *', SendMessage 1'* && "$OUT" == *'mcp__hub__SendMessage 1'* && "$OUT" == *'mcp__slack__slack_send_message 1'* && "$OUT" == *'mcp__slack__add_reaction 1'* && "$OUT" != *'Bash'* ]] \
  && pass "a fork's copy of a call adds no act; Bash is no act" || fail "act tools" "$OUT"
orun --turns sess-a; [[ $RC -eq 2 && "$OUT" == *'--turns sess-a: 2 sessions with a turn in the window start with that'* ]] \
  && pass "--turns with a prefix two sessions share: exit 2, said" || fail "ambiguous session (rc=$RC)" "$OUT"
orun --turns nope; [[ $RC -eq 2 && "$OUT" == *'--turns nope: no session'* ]] && pass "--turns with no such session: exit 2" || fail "no session (rc=$RC)" "$OUT"
orun --turns; [[ "$(grep -c '^  2026-10-20' <<< "$OUT")" == 9 && "$OUT" == *'  user: 2, '* ]] \
  && pass "plain --turns lists every session's turns and their origins" || fail "plain --turns" "$OUT"
orun --turns --json
M=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["origins"]["user"]["median_ctx"])' "$OUT" 2>&1)
[[ "$M" == 0 ]] && pass "the median of two turns' contexts (0 and 120k) is the lower" || fail "median" "$M"
orun --turns sess-a2 --json
O=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); o=d["origins"]
print(json.dumps([{k: [v["turns"], v["calls"], [v["acts"][a] for a in ("send","route","spawn","react")]] for k, v in o.items() if v["turns"]}, d["act_tools"]], sort_keys=True))' "$OUT" 2>&1)
WANT2='[{"peer": [1, 2, [0, 0, 0, 0]], "task notification": [1, 1, [1, 0, 0, 1]], "user": [1, 2, [1, 0, 3, 0]]}, {"Agent": 2, "Task": 1, "mcp__slack__slack_schedule_message": 1, "mcp__x__post_message": 1, "slack_react": 1}]'
[[ "$O" == "$WANT2" ]] && pass "one session: three spawns in one message, a peer by turnOrigin, a system note inside its turn, task_notification; acts from this session only" \
  || fail "second session" "wanted: $WANT2"$'\n'"    got:    $O"
orun --turns sess-a1
[[ "$(grep '^  user: ' <<< "$OUT")" == '  user: 1, $0.11, 2 calls, 120k read, 60k a call, 120k, 0/0/1/0, 0 with no act' ]] \
  && pass "an origin's whole line: turns, cost, calls, read, per call, median context, acts, no act" || fail "user line" "$(grep '^  user: ' <<< "$OUT")"
[[ "$OUT" != *post_message* ]] && pass "the acts line names this session's tools only" || fail "acts narrowed" "$OUT"
orun --turns ''; [[ $RC -eq 2 && "$OUT" == *'--turns: give a session id'* ]] && pass "--turns with an empty id: exit 2" || fail "empty --turns (rc=$RC)" "$OUT"
orun --tick-prompt ''; [[ $RC -eq 2 && "$OUT" == *'--tick-prompt: give words'* ]] && pass "--tick-prompt with no words: exit 2" || fail "empty --tick-prompt (rc=$RC)" "$OUT"
orun --turns sess-b3 --json
B=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["origins"]["other"]["acts"]["spawn"], json.dumps(d["act_tools"], sort_keys=True))' "$OUT" 2>&1)
[[ "$B" == '2 {"Agent": 1, "Task": 1}' ]] && pass "a tool use with no id, in two streamed records, counts once; an id that is no string is read" \
  || fail "no-id tool uses" "$B"
orun --tick-prompt 'loop tick' --turns
[[ "$(grep 'acts from:' <<< "$OUT")" == *'mcp__hub__SendMessage 1'* && "$(grep 'acts from:' <<< "$OUT")" != *Agent* ]] \
  && pass "--tick-prompt narrows the acts line to the ticks' tools" || fail "tick acts" "$(grep 'acts from:' <<< "$OUT")"
orun --tick-prompt 'loop tick'; [[ "$OUT" == *"ticks whose prompt contains 'loop tick': 1,"* ]] \
  && pass "a peer's message quoting the tick text is no tick" || fail "peer tick" "$(grep ticks <<< "$OUT")"

echo "=== alerts ==="
run --max-away 5
[[ $RC -eq 1 && "$OUT" == *'ALERT: away spend $6.23 is over --max-away $5.00'* ]] && pass "away over the limit alerts, exit 1" \
  || fail "max-away" "rc=$RC $OUT"
run --max-rewrites 0
[[ $RC -eq 1 && "$OUT" == *'rewrote its context 1 times'* ]] && pass "rewrites over the limit alert" || fail "max-rewrites" "$OUT"
run --max-rewrites 0 --rewrite-hint 'raise session.compact_window'
[[ "$OUT" == *'over --max-rewrites 0; raise session.compact_window'* ]] && pass "the alert says what to change" \
  || fail "rewrite hint" "$OUT"
run --max-ticks 5 --tick-prompt 'comms-hub tick'
[[ $RC -eq 1 && "$OUT" == *'ticks cost $6.00, over --max-ticks $5.00'* ]] && pass "ticks over the limit alert" || fail "max-ticks" "$OUT"
run --max-away 10 --max-rewrites 5 --max-ticks 10 --tick-prompt tick
[[ $RC -eq 0 && "$OUT" != *ALERT* ]] && pass "under every limit, no alert" || fail "false alert" "$OUT"

echo "=== the window ==="
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/root" --since 2026-10-20T10:00:00+00:00 --until 2026-10-20T11:00:30+00:00 2>&1)
has 'transcripts, 1 calls;' "--since and --until bound the calls"
OUT=$(python3 "$SR" --root "$TMP/root" --since yesterday 2>&1); RC=$?
[[ $RC -eq 2 ]] && pass "a bad --since exits 2" || fail "bad --since exit $RC" "$OUT"
run --json
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["calls"]==8 and d["alerts"]==[] and (d["advisor_calls"], d["advisor_fresh_tokens"])==(1, 100000)' "$OUT" 2>/dev/null \
  && pass "--json is JSON with the same counts" || fail "--json" "$OUT"

echo "=== rewrite causes ==="
# Each case is a root of its own: one main session (1 h writes) or one subagent (5 min
# writes), a first call that writes, then the calls named, minutes after the one before.
python3 - "$TMP/causes" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import os, sys, datetime as dt
sys.path.insert(0, sys.argv[2])
import transcripts as T
base = dt.datetime(2026, 10, 20, 9, 0, tzinfo=dt.timezone.utc)
def at(m): return base + dt.timedelta(seconds=round(m * 60))
def call(m, n, w1=0, w5=0, read=0): return T.asst(at(m), f'm{n}', out=10, read=read, w5=w5, w1=w1)
def boundary(m): return T.boundary(at(m))
def tick(m): return T.scheduled(at(m), 'loop tick', fire='f')
K = 100_000
cases = {
    'gap70': [call(0, 1, w1=K), tick(69.5), call(70, 2, w1=K)],
    'gap30': [call(0, 1, w1=K), call(30, 2, w1=K)],
    'boundary': [call(0, 1, w1=K), boundary(5), call(10, 2, w1=K)],
    # The call before the rewrite only read: the file's writes are still 1 h.
    'noprevwrite': [call(0, 1, w1=3 * K), call(1, 2, read=3 * K), call(31, 3, w1=K)],
    # Exactly the TTL is not past it; a second more is.
    'edge': [call(0, 1, w1=K), call(60, 2, w1=K), call(120 + 1 / 60, 3, w1=K)],
    'sub': [call(0, 1, w5=K), call(6, 2, w5=K), call(10, 3, w5=K)],
}
for name, rows in cases.items():
    d = os.path.join(sys.argv[1], name, 'proj')
    f = os.path.join(d, 'sess', 'subagents', 'agent-a.jsonl') if name == 'sub' else os.path.join(d, 'sess.jsonl')
    T.write(f, rows)
PY
causes() {  # ROOT -> "main ttl-gap/compaction/other, subagents ttl-gap/compaction/other" rewrite calls
  TZ=UTC python3 "$SR" --root "$TMP/causes/$1" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --json \
    | python3 -c 'import json,sys; c=json.load(sys.stdin)["rewrite_causes"]
print(", ".join(g + " " + "/".join(str(c[g][k]["calls"]) for k in ("ttl-gap","compaction","other")) for g in ("main","subagents")))'
}
want_causes() {  # CASE WANT WHY
  local got; got=$(causes "$1" 2>&1)
  [[ "$got" == "$2" ]] && pass "$3" || fail "$3" "wanted: $2"$'\n'"    got:    $got"
}
want_causes gap70 'main 1/0/0, subagents 0/0/0' "a 1 h file, 70 min since the last call: ttl-gap"
want_causes gap30 'main 0/0/1, subagents 0/0/0' "the same file, 30 min since: other"
want_causes boundary 'main 0/1/0, subagents 0/0/0' "a compact_boundary between the calls, 10 min apart: compaction"
want_causes noprevwrite 'main 0/0/1, subagents 0/0/0' "the call before wrote nothing, 30 min since: the file's 1 h TTL still holds, other"
want_causes edge 'main 1/0/1, subagents 0/0/0' "exactly 60 min is not past a 1 h TTL; 60 min and 1 s is"
want_causes sub 'main 0/0/0, subagents 1/0/1' "a 5 min subagent file: 6 min since is ttl-gap, 4 min is other"
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/causes/gap70" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 2>&1)
has 'main sessions: 200k written; ttl-gap 1 calls 100k (50%), compaction 0 calls 0 (0%), other 0 calls 0 (0%)' \
  "the summary gives each cause's calls, tokens and share of the cache-write tokens"
has 'subagents:     0 written;' "subagents get a line of their own"
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/causes/gap70" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --tick-prompt 'loop tick' 2>&1)
has 'first call a ttl-gap rewrite in 1 of 1 ticks' "--tick-prompt counts the ticks whose first call was a ttl-gap rewrite"
has '2026-10-20 10:09  sess  first call: ttl-gap rewrite, 100k written, 70 min since this transcript'"'"'s last call (TTL 60 min)' "and says so on each tick's line"
[[ "$(printf '%s\n' "$OUT" | grep -c 'loop tick')" == 1 ]] \
  && pass "a tick's line carries no prompt text" || fail "prompt text on a tick line" "$OUT"

echo "=== synthetic records and copied calls ==="
# <synthetic>: written when not logged in, the login expired or the API was unreachable.
python3 - "$TMP/syn" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import datetime as dt, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
root = sys.argv[1]
day = lambda t: f'2026-10-20T{t}Z'
asst = lambda t, mid, **kw: T.asst(day(t), mid, **kw)
syn = lambda t, mid: T.asst(day(t), mid, model='<synthetic>', rec={'isApiErrorMessage': True})
def put(case, name, rows):
    T.write(os.path.join(root, case, 'proj', name + '.jsonl'), rows)
tick = lambda t: T.scheduled(day(t), 'loop tick')
# a: the tick got only a synthetic record.
put('a', 's', [tick('09:00:00'), syn('09:00:05', 'x1')])
# b: a real call 215 min before, then a tick: synthetic, then a real call that writes with 0 read.
put('b', 's', [asst('07:00:00', 'r0', w1=100_000), tick('10:30:00'), syn('10:30:05', 'x1'),
               asst('10:35:00', 'r1', w1=100_000)])
# c: two real calls 120 min apart (1 h TTL) with a synthetic one 30 min before the second.
put('c', 's', [asst('07:00:00', 'r0', w1=100_000), syn('08:30:00', 'x1'), asst('09:00:00', 'r1', w1=100_000)])
# d: a's calls c1, c2 are copied into b (a fork: same ids, same times). b sorts after a, so
# the copies used to move out of a, and a's tick read "600 min" since c0 instead of 5.
c1, c2 = asst('09:50:00', 'c1', read=100_000), asst('09:55:00', 'c2', read=100_000)
put('d', 'a', [asst('00:00:00', 'c0', w1=100_000), c1, c2, tick('10:00:00'), asst('10:00:05', 'c3', read=500_000)])
put('d', 'b', [c1, c2, asst('10:30:00', 'd1', read=100_000)])
# e: the tick's first call c1 is copied as line 1 of a fork subagent's transcript, which
# sorts after the main one. The main copy is the counted one: c1 stays the tick's.
e1 = asst('10:30:10', 'c1', w1=150_000)
put('e', 's', [asst('07:00:00', 'c0', w1=100_000), tick('10:30:00'), e1, asst('10:31:00', 'c2', read=150_000)])
T.write(os.path.join(root, 'e', 'proj', 's', 'subagents', 'agent-f1.jsonl'),
        [{**e1, 'isSidechain': True}, asst('10:30:20', 'f1', read=150_000)])
PY
tickrun() {  # CASE [args]
  local c=$1; shift
  OUT=$(TZ=UTC python3 "$SR" --root "$TMP/syn/$c" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --tick-prompt 'loop tick' "$@" 2>&1)
}
tickrun a
has ", \$0.00, 1 failed" "a tick with only synthetic records is counted failed"
has 'failed: no API call' "and says so"
[[ "$OUT" != *'first call:'* && "$OUT" != *'first call a ttl-gap'* ]] && pass "and has no first-call line" || fail "a first-call line for a failed tick" "$OUT"
has '0 calls;' "a synthetic record is no call"
tickrun a --json
python3 -c 'import json,sys; t=json.loads(sys.argv[1])["turns"]; assert [x["failed"] for x in t]==[True]' "$OUT" 2>/dev/null \
  && pass "--json marks the turn failed" || fail "--json failed flag" "$OUT"
tickrun b
[[ "$OUT" == *', 0 failed'* ]] && pass "a tick with a real call after the synthetic one is not failed" || fail "b counted failed" "$OUT"
has "first call: ttl-gap rewrite, 100k written, 215 min since this transcript's last call (TTL 60 min)" \
  "synthetic, then a real 0-read write: the real call is the first call, and its cause is ttl-gap"
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/syn/c" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --json \
  | python3 -c 'import json,sys; c=json.load(sys.stdin)["rewrite_causes"]["main"]; print("/".join(str(c[k]["calls"]) for k in ("ttl-gap","compaction","other")))')
[[ "$OUT" == 1/0/0 ]] && pass "a synthetic record between two real calls more than a TTL apart: the second stays ttl-gap" \
  || fail "ttl-gap across a synthetic record" "$OUT"
tickrun d
has "first call: no rewrite, 5 min since this transcript's last call" "a call copied into a later file stays in its own file's chain: 5 min, not 600"
has '5 calls;' "and its cost is counted once"
tickrun e
has "first call: ttl-gap rewrite, 150k written, 210 min since this transcript's last call (TTL 60 min)" \
  "a parent call copied into a fork subagent stays the parent tick's first call"
has ', 0 failed' "and that tick is not failed"

echo "=== prices ==="
# One call per model: 1M output, 1M cache read and 1M 1 h cache write.
python3 - "$TMP/prices" "$(dirname "${BASH_SOURCE[0]}")/lib" claude-fable-5-2 claude-sonnet-5-5 claude-opus-5-6 claude-sonnet-5-6 <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
for m in sys.argv[3:]:
    T.write(os.path.join(sys.argv[1], m, 'proj', 's.jsonl'),
            [T.asst('2026-10-20T09:00:00Z', 'm', model=m, out=1_000_000, read=1_000_000, w1=1_000_000)])
PY
price_of() {  # MODEL -> the cost of its call, or what went unpriced
  TZ=UTC python3 "$SR" --root "$TMP/prices/$1" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --json \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["unpriced"] or "%.2f" % sum(d["total"].values()))'
}
# $40 output, $0.20 cache read, $16 write (2x the $8 input).
[[ "$(price_of claude-fable-5-2)" == 56.20 ]] && pass "claude-fable-5-2 is priced: \$8 in, \$40 out, \$0.20 cache read" \
  || fail "claude-fable-5-2 price" "$(price_of claude-fable-5-2)"
# $10 output, $0.10 cache read (0.05x, not Claude Sonnet 5's 0.1x), $4 write.
[[ "$(price_of claude-sonnet-5-5)" == 14.10 ]] && pass "claude-sonnet-5-5 reads the cache at \$0.10" \
  || fail "claude-sonnet-5-5 price" "$(price_of claude-sonnet-5-5)"
# $20 output, $0.20 cache read, $8 write (2x the $4 input).
[[ "$(price_of claude-opus-5-6)" == 28.20 ]] && pass "claude-opus-5-6 is priced: \$4 in, \$20 out, \$0.20 cache read" \
  || fail "claude-opus-5-6 price" "$(price_of claude-opus-5-6)"
[[ "$(price_of claude-sonnet-5-6)" == 14.10 ]] && pass "claude-sonnet-5-6 is priced: \$2 in, \$10 out, \$0.10 cache read" \
  || fail "claude-sonnet-5-6 price" "$(price_of claude-sonnet-5-6)"

echo "=== --max-rewrites counts a cold or broken cache, not compactions ==="
python3 - "$TMP/causes/mixed/proj" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import os, sys, datetime as dt
sys.path.insert(0, sys.argv[2])
import transcripts as T
base = dt.datetime(2026, 10, 20, 9, 0, tzinfo=dt.timezone.utc)
at = lambda m: base + dt.timedelta(minutes=m)
call = lambda m, n: T.asst(at(m), f'm{n}', out=10, w1=100_000)
# Two compactions, then a 70 minute gap (past the 1 h TTL): 3 rewrites, 2 of them compactions.
T.write(os.path.join(sys.argv[1], 'sess.jsonl'), [
    call(0, 1), T.boundary(at(5)), call(10, 2), T.boundary(at(15)), call(20, 3), call(90, 4)])
# One compaction, then the same gap: 2 rewrites, 1 of them a compaction.
T.write(os.path.join(os.path.dirname(os.path.dirname(sys.argv[1])), 'single', 'proj', 'sess.jsonl'), [
    call(0, 1), T.boundary(at(5)), call(10, 2), call(80, 3)])
PY
sr_root() { TZ=UTC python3 "$SR" --root "$TMP/causes/$1" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 "${@:2}" 2>&1; }
OUT=$(sr_root boundary --max-rewrites 0); RC=$?
[[ $RC -eq 0 && "$OUT" != *ALERT* ]] && pass "rewrites that are all compactions do not alert at --max-rewrites 0" || fail "compaction-only alert (rc=$RC)" "$OUT"
has 'rewrites 1 (ttl-gap 0, compaction 1, other 0)' "the compaction still shows in the session row, split by cause"
OUT=$(sr_root gap70 --max-rewrites 0); RC=$?
[[ $RC -eq 1 && "$OUT" == *'ALERT: '*'rewrote its context 1 times after a cold or broken cache (ttl-gap 1, other 0; 0 compactions not counted), over --max-rewrites 0'* ]] \
  && pass "a ttl-gap rewrite alerts, and the alert says what it counted" || fail "ttl-gap alert (rc=$RC)" "$OUT"
OUT=$(sr_root mixed --max-rewrites 1); RC=$?
[[ $RC -eq 0 && "$OUT" != *ALERT* ]] && pass "3 rewrites, 2 compactions and 1 ttl-gap, are under --max-rewrites 1" || fail "mixed under limit (rc=$RC)" "$OUT"
OUT=$(sr_root mixed --max-rewrites 0); RC=$?
[[ $RC -eq 1 && "$OUT" == *'rewrote its context 1 times after a cold or broken cache (ttl-gap 1, other 0; 2 compactions not counted)'* ]] \
  && pass "the mixed session alerts at 0 with 1 counted and 2 compactions left out" || fail "mixed alert (rc=$RC)" "$OUT"
has 'rewrites 3 (ttl-gap 1, compaction 2, other 0)' "the row shows all three rewrites, split by cause"
OUT=$(sr_root mixed --json)
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); s=list(d["sessions"].values())[0]; assert s["rewrites"]==3 and s["rewrite_causes"]=={"ttl-gap":1,"compaction":2,"other":0}, s' "$OUT" 2>&1 \
  && pass "--json keeps rewrites as the total and adds rewrite_causes, every cause named" || fail "--json rewrite_causes" "$OUT"
OUT=$(sr_root single --max-rewrites 0); RC=$?
[[ $RC -eq 1 && "$OUT" == *'(ttl-gap 1, other 0; 1 compaction not counted)'* ]] \
  && pass "one compaction is named in the singular" || fail "singular compaction (rc=$RC)" "$OUT"
OUT=$(sr_root edge --max-rewrites 0); RC=$?
[[ $RC -eq 1 && "$OUT" == *'rewrote its context 2 times after a cold or broken cache (ttl-gap 1, other 1; 0 compactions not counted)'* ]] \
  && pass "an other rewrite is counted and named on the alert line" || fail "other on the alert (rc=$RC)" "$OUT"
OUT=$(python3 "$SR" --help 2>&1)
has 'or other), not compactions' "--help says --max-rewrites leaves compactions out"

echo "=== --snapshot: the last two closed weeks, totals only, written once ==="
# Calls around this week's Monday 00:00 UTC (TZ=UTC below): the bounds hold [Monday, next Monday).
EXP=$(python3 - "$TMP/weeks/root" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import datetime as dt, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
utc = dt.timezone.utc
today = dt.datetime.now(utc).date()
mon = dt.datetime.combine(today - dt.timedelta(days=today.weekday()), dt.time(), utc)
s = dt.timedelta(seconds=1)
d = os.path.join(sys.argv[1], 'proj-secret')
T.write(os.path.join(d, 'sess-secret.jsonl'), [
    T.user(mon - dt.timedelta(days=10), 'CANARY-7f3a91c2 fix the build', 'human'),
    T.asst(mon - dt.timedelta(days=10) + s, 'a', out=1_000_000),            # the week before: $20
    T.asst(mon - dt.timedelta(days=7), 'b', out=500_000),                   # last week's first second: $10
    T.asst(mon - s, 'c', out=250_000, iterations=[                         # its last second: $5, and
        {'type': 'message', 'input_tokens': 0, 'output_tokens': 250_000},    # an advisor call, 10k at $10: $0.10
        {'type': 'advisor_message', 'model': 'claude-fable-5-1', 'input_tokens': 10_000, 'output_tokens': 0}]),
    T.asst(mon, 'd', out=100_000)])                                         # this week: in neither
name = lambda m: '%d-W%02d' % m.isocalendar()[:2]
print(name(mon - dt.timedelta(days=14)), name(mon - dt.timedelta(days=7)))
PY
)
read -r OLDW NEWW <<< "$EXP"
D="$TMP/weeks/out"
snap() { OUT=$(TZ=UTC python3 "$SR" --root "$TMP/weeks/root" --snapshot "$D" "$@" 2>&1); RC=$?; }
snap --max-away 0
[[ $RC -eq 0 && "$OUT" == "spend-weeks: wrote $OLDW ("*"1 calls) in $D"$'\n'"spend-weeks: wrote $NEWW ("*"2 calls) in $D" ]] \
  && pass "both closed weeks written, older first, exit 0 whatever --max-away says" || fail "first snapshot (rc=$RC)" "$OUT"
wk() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["week"], d["calls"], "%.2f" % sum(d["total"].values()), d["sessions"], d["turns"], d["version"], "%.2f" % sum(d["subagent_total"].values()), d["advisor_calls"], d["advisor_fresh_tokens"])' "$D/$1.json" 2>&1; }
[[ "$(wk "$OLDW")" == "$OLDW 1 20.00 1 1 2 0.00 0 0" && "$(wk "$NEWW")" == "$NEWW 2 15.10 1 0 2 0.00 1 10000" ]] \
  && pass "a week holds Monday 00:00 and not the next Monday 00:00, its snapshot version and advisor calls" || fail "week bounds" "$(wk "$OLDW") / $(wk "$NEWW")"
! grep -rqE 'secret|CANARY|fix the build' "$D" && pass "a snapshot names no session, project or prompt" || fail "names in a snapshot" "$(cat "$D"/*)"
K=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))
need = ["total", "advisor", "away", "subagent_total", "rewrite_causes", "restarts", "turns_ttl_gap_first", "priced", "unpriced", "version"]
print([k for k in need if k not in d] or sorted(d["total"]), d["restarts"]["bursts"]["count"], sorted(d["rewrite_causes"]))' "$D/$NEWW.json" 2>&1)
[[ "$K" == "['input', 'output', 'read', 'write'] 0 ['main', 'subagents']" ]] && pass "a snapshot holds every field the checkup reads" || fail "snapshot fields" "$K"
SUM=$(cat "$D"/* | cksum)
snap
[[ $RC -eq 0 && -z "$OUT" && "$(cat "$D"/* | cksum)" == "$SUM" ]] && pass "both there: nothing printed, nothing rewritten" || fail "second run (rc=$RC)" "$OUT"
snap --prices "$TMP/weeks/no-such-prices.json"
[[ $RC -eq 0 && -z "$OUT" ]] && pass "both there: no report runs (a --prices file that is not there goes unread)" || fail "no read (rc=$RC)" "$OUT"
# A second writer that got there between the check and the write: its week is kept.
OUT=$(TZ=UTC python3 - "$SR" "$TMP/weeks/root" "$D" <<'PY' 2>&1
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('sr', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
real = os.path.exists
os.path.exists = lambda p: False if str(p).endswith('.json') else real(p)   # each week looks missing
before = {n: open(os.path.join(sys.argv[3], n)).read() for n in os.listdir(sys.argv[3])}
rc = m.main(['--root', sys.argv[2], '--snapshot', sys.argv[3]])
after = {n: open(os.path.join(sys.argv[3], n)).read() for n in os.listdir(sys.argv[3])}
print(rc, before == after, sorted(after) == sorted(before))
PY
)
[[ "$OUT" == "0 True True" ]] && pass "a week another run wrote first is never replaced" || fail "link race" "$OUT"
rm "$D/$OLDW.json"; echo '{"week": "kept"}' > "$D/$NEWW.json"; snap
[[ "$OUT" == "spend-weeks: wrote $OLDW "* && "$OUT" != *"$NEWW"* && "$(cat "$D/$NEWW.json")" == '{"week": "kept"}' ]] \
  && pass "only the missing week is written; a written one is never replaced" || fail "backfill one" "$OUT"
OUT2=$(TZ=UTC python3 "$SR" --root "$TMP/weeks/root" --snapshot "$TMP/weeks/out3" --turns nope 2>&1); RC2=$?
[[ $RC2 -eq 0 && "$OUT2" == "spend-weeks: wrote $OLDW "*"spend-weeks: wrote $NEWW "* ]] && pass "--turns SESSION does not narrow a snapshot" \
  || fail "snapshot with --turns (rc=$RC2)" "$OUT2"
# A folder it cannot write: exit 2, and load() is never called (it raises here if it is).
RO="$TMP/weeks/readonly"; mkdir -p "$RO"; chmod 555 "$RO"
OUT2=$(TZ=UTC python3 - "$SR" "$TMP/weeks/root" "$RO" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location('sr', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def no_read(*a):
    raise RuntimeError('load was called')
m.load = no_read
sys.exit(m.main(['--root', sys.argv[2], '--snapshot', sys.argv[3]]))
PY
); RC2=$?
chmod 755 "$RO"
[[ $RC2 -eq 2 && "$OUT2" == *"$RO is not writable, so no week was read"* && "$OUT2" != *'load was called'* ]] \
  && pass "a folder it cannot write: exit 2 before any transcript is read" || fail "read-only folder (rc=$RC2)" "$OUT2"
# The same folder holding both weeks: nothing to write, so nothing said, exit 0.
cp "$D/$OLDW.json" "$D/$NEWW.json" "$RO/"; chmod 555 "$RO"
OUT2=$(TZ=UTC python3 "$SR" --root "$TMP/weeks/root" --snapshot "$RO" 2>&1); RC2=$?
chmod 755 "$RO"
[[ $RC2 -eq 0 && -z "$OUT2" ]] && pass "a read-only folder that holds both weeks: exit 0, nothing said" || fail "read-only, both there (rc=$RC2)" "$OUT2"
OUT2=$(TZ=UTC python3 "$SR" --root "$TMP/weeks/root" --snapshot /dev/null/x 2>&1); RC2=$?
[[ $RC2 -eq 2 && "$OUT2" == 'spend-report: '* && "$OUT2" != *Traceback* ]] && pass "a folder it cannot make: exit 2, named, no traceback" \
  || fail "unwritable (rc=$RC2)" "$OUT2"
echo "=== --snapshot redoes a saved week whose unpriced models have a price now ==="
# A week five weeks back, long out of the last two: Opus 5.5 $20, model-x 2 calls. The last two are empty.
R="$TMP/redo"
RW=$(python3 - "$R/root" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import datetime as dt, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
utc = dt.timezone.utc
today = dt.datetime.now(utc).date()
mon = dt.datetime.combine(today - dt.timedelta(days=today.weekday() + 35), dt.time(), utc)
h = dt.timedelta(hours=1)
T.write(os.path.join(sys.argv[1], 'proj', 's1.jsonl'), [
    T.user(mon + h, 'go', 'human'), T.asst(mon + h, 'a', out=1_000_000),
    T.asst(mon + 2 * h, 'b', model='model-x-20261201', out=1_000_000)])
T.write(os.path.join(sys.argv[1], 'proj', 's2.jsonl'), [T.asst(mon + 3 * h, 'c', model='model-x-20261201', out=1_000_000)])
print('%d-W%02d' % mon.isocalendar()[:2], mon.isoformat())
PY
)
read -r RW RMON <<< "$RW"
echo '{"model-x": [1, 5, 0.1]}' > "$R/x.json"; echo '{"model-y": [1, 5, 0.1]}' > "$R/y.json"
rsnap() { OUT=$(TZ=UTC python3 "$SR" --root "$R/root" --snapshot "$R/out" "$@" 2>&1); RC=$?; }
rsnap   # the last two
save_old() {   # the old week, saved by the script's own code as if it had just closed
  TZ=UTC python3 - "$SR" "$R/root" "$R/out" "$RMON" "$RW" "$@" <<'PY'
import datetime as dt, importlib.util, os, sys
spec = importlib.util.spec_from_file_location('sr', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
start = dt.datetime.fromisoformat(sys.argv[4])
m.closed_weeks = lambda now: [(sys.argv[5], start, start + dt.timedelta(days=7))]
p = os.path.join(sys.argv[3], sys.argv[5] + '.json')
if os.path.exists(p):
    os.unlink(p)
m.main(['--root', sys.argv[2], '--snapshot', sys.argv[3], *sys.argv[6:]])
PY
}
rw() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["calls"], "%.2f" % sum(d["total"].values()), d["unpriced"], d.get("not_redone"), d["sessions"], d["turns"])' "$R/out/$RW.json" 2>&1; }
save_old >/dev/null
[[ "$(rw)" == "3 20.00 {'model-x-20261201': 2} None 2 1" ]] && pass "a week is saved with its unpriced calls counted" || fail "saved unpriced" "$(rw)"
SUM=$(cat "$R/out"/* | cksum)
OUT=$(TZ=UTC python3 - "$SR" "$R/root" "$R/out" "$R/y.json" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location('sr', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def no_read(*a):
    raise RuntimeError('load was called')
m.load = no_read
print(m.main(['--root', sys.argv[2], '--snapshot', sys.argv[3], '--prices', sys.argv[4]]))
PY
)
[[ "$OUT" == 0 && "$(cat "$R/out"/* | cksum)" == "$SUM" ]] && pass "a model still without a price: nothing rewritten, no transcript read" \
  || fail "still unpriced" "$OUT"
rsnap --prices "$R/x.json"
[[ $RC -eq 0 && "$OUT" == "spend-weeks: redid $RW (3 calls), model-x-20261201 now priced, in $R/out" && "$(rw)" == "3 30.00 {} None 2 1" ]] \
  && pass "once it has a price the week is redone, however old, a dated model name included" || fail "redo (rc=$RC)" "$OUT / $(rw)"
SUM=$(cat "$R/out"/* | cksum); rsnap --prices "$R/x.json"
[[ $RC -eq 0 && -z "$OUT" && "$(cat "$R/out"/* | cksum)" == "$SUM" ]] && pass "a redone week is not redone again" || fail "redo twice (rc=$RC)" "$OUT"
# A transcript gone since: the saved totals stay, and only the first run says so.
save_old >/dev/null; mv "$R/root/proj/s2.jsonl" "$R/"
rsnap --prices "$R/x.json"
[[ $RC -eq 0 && "$OUT" == "spend-weeks: kept $RW as saved, model-x-20261201 unpriced: with its unpriced models left out, at today's prices, a redo finds 2 calls (1 unpriced), \$20.00, against 3 (2), \$20.00 saved; to retry once lost transcripts or its --prices file are back, delete not_redone in $R/out/$RW.json" \
   && "$(rw)" == "3 20.00 {'model-x-20261201': 2} ['model-x-20261201'] 2 1" ]] \
  && pass "a week whose transcripts are partly gone keeps its saved totals" || fail "partly gone (rc=$RC)" "$OUT / $(rw)"
SUM=$(cat "$R/out"/* | cksum); rsnap --prices "$R/x.json"
[[ $RC -eq 0 && -z "$OUT" && "$(cat "$R/out"/* | cksum)" == "$SUM" ]] && pass "and is not tried again on the next run" || fail "kept twice (rc=$RC)" "$OUT"
# The transcript back and the field deleted, as that line says: redone. A recent week missing in the
# same run is written too, and the read still starts at the older one.
mv "$R/s2.jsonl" "$R/root/proj/"
edit() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); exec(sys.argv[2]); json.dump(d, open(sys.argv[1], "w"))' "$R/out/$RW.json" "$1"; }
sed -i.bak '2,4d' "$R/out/$RW.json"; rm "$R/out/$RW.json.bak" "$R/out/$NEWW.json"; rsnap --prices "$R/x.json"
[[ $RC -eq 0 && "$OUT" == "spend-weeks: redid $RW (3 calls)"*$'\n'"spend-weeks: wrote $NEWW ("*", 0 calls)"* && "$(rw)" == "3 30.00 {} None 2 1" ]] \
  && pass "with not_redone's lines deleted by hand the week is redone, in one run with a missing recent week" || fail "retry (rc=$RC)" "$OUT / $(rw)"
# As many calls, a session lost and another copied in, and new spend that outweighs the loss.
add() { python3 - "$R/root" "$(dirname "${BASH_SOURCE[0]}")/lib" "$RMON" "$@" <<'PY'
import datetime as dt, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
t = dt.datetime.fromisoformat(sys.argv[3]) + dt.timedelta(hours=5)
T.write(os.path.join(sys.argv[1], 'proj', sys.argv[4] + '.jsonl'), [T.asst(t, sys.argv[4], model=sys.argv[5], out=int(sys.argv[6]))])
PY
}
echo '{"model-x": [100, 500, 10]}' > "$R/dear.json"
add s3 claude-opus-5-5 500000; save_old >/dev/null; rm "$R/root/proj/s3.jsonl"; add s4 claude-opus-5-5 1000; rsnap --prices "$R/dear.json"
[[ $RC -eq 0 && "$OUT" == *"finds 4 calls (2 unpriced), \$20.02, against 4 (2), \$30.00 saved"* && "$(rw)" == "4 30.00 {'model-x-20261201': 2} ['model-x-20261201'] 3 1" ]] \
  && pass "priced spend lost under as many calls and dearer new ones: kept" || fail "hidden loss (rc=$RC)" "$OUT / $(rw)"
rm "$R/root/proj/s4.jsonl"
# The same for a lost call of the model itself, which no saved dollar shows.
save_old >/dev/null; mv "$R/root/proj/s2.jsonl" "$R/"; add s4 claude-opus-5-5 1000; rsnap --prices "$R/x.json"
[[ $RC -eq 0 && "$OUT" == *"finds 3 calls (1 unpriced), \$20.02, against 3 (2), \$20.00 saved"* && "$(rw)" == "3 20.00 "* ]] \
  && pass "an unpriced call lost and another gained: kept" || fail "lost unpriced (rc=$RC)" "$OUT / $(rw)"
rm "$R/root/proj/s4.jsonl"; mv "$R/s2.jsonl" "$R/root/proj/"
# Calls gone that were worth under a cent, no unpriced one among them: only the count shows it.
add s3 claude-opus-5-5 1; save_old >/dev/null; rm "$R/root/proj/s3.jsonl"; rsnap --prices "$R/x.json"
[[ $RC -eq 0 && "$OUT" == *"finds 3 calls (2 unpriced), \$20.00, against 4 (2), \$20.00 saved"* && "$(rw)" == "4 20.00 "* ]] \
  && pass "a call lost that was worth under a cent: kept" || fail "lost cheap call (rc=$RC)" "$OUT / $(rw)"
# A week saved with a --prices file that a later run is not given.
add s3 model-z 1000000; echo '{"model-z": [1, 5, 0.1]}' > "$R/z.json"; save_old --prices "$R/z.json" >/dev/null
[[ "$(rw)" == "4 25.00 {'model-x-20261201': 2} None 3 1" ]] || fail "saved with --prices" "$(rw)"
rsnap --prices "$R/dear.json"
[[ $RC -eq 0 && "$OUT" == "spend-weeks: kept $RW "*"\$20.00, against 4 (2), \$25.00 saved"* && "$(rw)" == "4 25.00 "* ]] \
  && pass "a week saved with a --prices file, redone without it: kept" || fail "--prices left out (rc=$RC)" "$OUT / $(rw)"
rm "$R/root/proj/s3.jsonl"; save_old >/dev/null; mv "$R/root/proj/s2.jsonl" "$R/"; rsnap --prices "$R/x.json"; mv "$R/s2.jsonl" "$R/root/proj/"
# Two models priced one after the other in a kept week: both stay named, so neither is tried again.
edit 'd["unpriced"]["model-y"] = 1'; echo '{"model-x": [1, 5, 0.1], "model-y": [1, 5, 0.1]}' > "$R/xy.json"
rsnap --prices "$R/xy.json"; SUM=$(cat "$R/out"/* | cksum); FIRST=$OUT; rsnap --prices "$R/xy.json"
[[ "$FIRST" == *"model-y unpriced"* && "$(rw)" == *"['model-x-20261201', 'model-y']"* && $RC -eq 0 && -z "$OUT" && "$(cat "$R/out"/* | cksum)" == "$SUM" ]] \
  && pass "a second model priced later is added to not_redone" || fail "two models (rc=$RC)" "$FIRST / $OUT / $(rw)"
# Files that are no snapshot it can redo, each a whole one but for one field: left as they are.
python3 - "$R/out" <<'PY'
import json, os, sys
good = {'since': '2020-01-06T00:00:00+00:00', 'until': '2020-01-13T00:00:00+00:00', 'calls': 3,
        'total': {'output': 1.0}, 'unpriced': {'model-x': 1}}
bad = [{'calls': '3'}, {'calls': None}, {'calls': float('inf')}, {'unpriced': [5]}, {'unpriced': 'model-x'}, {'total': None},
       {'total': {'output': '1'}}, {'since': '0001-01-01T00:00:00+14:00'}, {'since': '0001-01-01T00:00:00+00:00'}, {'since': 5},
       {'until': '9999-12-31T00:00:00+00:00'}, {'total': {'output': 10**400}}, {'total': {'output': float('nan')}},
       {'not_redone': 5}, {'not_redone': [5]}, {'not_redone': 'model-z'}, {'unpriced': {'model-x': '1'}}]
for i, b in enumerate(bad, 1):
    json.dump({**good, **b}, open(os.path.join(sys.argv[1], f'2020-W{i:02d}.json'), 'w'))
PY
echo '{"unpriced": {"model-x": 1}}' > "$R/out/2020-W31.json"; echo '[1]' > "$R/out/2020-W32.json"; echo 'no' > "$R/out/2020-W33.json"
python3 -c 'print("[" * 200000)' > "$R/out/2020-W34.json"; rm "$R/out/$NEWW.json"
rsnap --prices "$R/x.json"
[[ $RC -eq 0 && "$OUT" == "spend-weeks: wrote $NEWW ("* && "$OUT" != *$'\n'* ]] && pass "beside unreadable files a missing recent week is still written" \
  || fail "odd files and a missing week (rc=$RC)" "${OUT:0:600}"
SUM=$(cat "$R/out"/* | cksum); rsnap --prices "$R/x.json"
[[ $RC -eq 0 && -z "$OUT" && "$(cat "$R/out"/* | cksum)" == "$SUM" ]] && pass "a file it cannot read as a snapshot is left alone" || fail "odd files (rc=$RC)" "$OUT"

# Turns around the Monday bounds, and which cause a turn's first call had (TZ=UTC).
EXP=$(python3 - "$TMP/weeks/root2" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import datetime as dt, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
utc = dt.timezone.utc
today = dt.datetime.now(utc).date()
mon = dt.datetime.combine(today - dt.timedelta(days=today.weekday()), dt.time(), utc)
d, s, day = dt.timedelta(days=1), dt.timedelta(seconds=1), dt.timedelta(days=1)
T.write(os.path.join(sys.argv[1], 'proj', 'sess-b.jsonl'), [
    T.asst(mon - 13 * day, 'p0', w1=100_000),
    T.user(mon - 12 * day, 'one', 'human'), T.asst(mon - 12 * day + s, 'p1', w1=100_000),          # 2 weeks back: ttl-gap first
    T.user(mon - 7 * day - 10 * s, 'two', 'human'), T.asst(mon - 7 * day + 5 * s, 'p2', out=1000),  # typed in it, answered in the next
    T.user(mon - 5 * day, 'three', 'human'), T.asst(mon - 5 * day + s, 'p3', w1=100_000),           # last week: ttl-gap first
    T.asst(mon - 4 * day, 'p4', w1=100_000),
    T.boundary(mon - 4 * day + 60 * s, preTokens=100_000),
    T.user(mon - 4 * day + 120 * s, 'four', 'human'), T.asst(mon - 4 * day + 121 * s, 'p5', w1=100_000),  # compaction first
    T.user(mon - 3 * day, 'five', 'human'), T.asst(mon - 3 * day + s, 'p6', w1=100_000),            # ttl-gap first
    T.user(mon - 2 * day, 'failed', 'human'), T.asst(mon - 2 * day + s, 'p8', model='<synthetic>'),  # an API error: no turn
    T.user(mon - 10 * s, 'six', 'human'), T.asst(mon + 5 * s, 'p7', out=1000)])                      # typed Sunday, answered Monday
name = lambda m: '%d-W%02d' % m.isocalendar()[:2]
print(name(mon - 14 * day), name(mon - 7 * day))
PY
)
read -r OLDW NEWW <<< "$EXP"
D2="$TMP/weeks/out2"
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/weeks/root2" --snapshot "$D2" 2>&1)
tw() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["turns"], d["turns_ttl_gap_first"])' "$D2/$1.json" 2>&1; }
[[ "$(tw "$OLDW")" == "2 1" && "$(tw "$NEWW")" == "4 2" ]] \
  && pass "a turn typed before Monday 00:00 and answered after counts in the week it was typed; ttl-gap first, not compaction" \
  || fail "turn bounds" "$(tw "$OLDW") / $(tw "$NEWW") $OUT"

# The week bounds themselves: a DST change inside a week, and an ISO year with 53 weeks.
OUT=$(TZ=America/Los_Angeles python3 - "$SR" <<'PY' 2>&1
import datetime as dt, importlib.util, sys
spec = importlib.util.spec_from_file_location('sr', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
for now in (dt.datetime(2026, 11, 9, 12).astimezone(), dt.datetime(2027, 1, 6, 12).astimezone()):
    print('; '.join(f'{n} {a.isoformat()} {b.isoformat()}' for n, a, b in m.closed_weeks(now)))
PY
)
[[ "$OUT" == *'2026-W44 2026-10-26T00:00:00-07:00 2026-11-02T00:00:00-08:00; 2026-W45 2026-11-02T00:00:00-08:00 2026-11-09T00:00:00-08:00'* ]] \
  && pass "a week across the DST change runs local Monday 00:00 to Monday 00:00" || fail "DST week" "$OUT"
[[ "$OUT" == *'2026-W52 2026-12-21T00:00:00-08:00 2026-12-28T00:00:00-08:00; 2026-W53 2026-12-28T00:00:00-08:00 2027-01-04T00:00:00-08:00'* ]] \
  && pass "the week of 2026-12-28 is 2026-W53" || fail "ISO week 53" "$OUT"

echo "=== restarts: idle gaps, bursts, compactions after the TTL ==="
# Main sessions write 1 h (100k each, Opus 5.5: a rewrite's write $0.80, warm read $0.02,
# so $0.78 over warm), except E, which writes 5 min ($0.50 - $0.02 = $0.48).
python3 - "$TMP/restarts/proj" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import os, sys, datetime as dt
sys.path.insert(0, sys.argv[2])
import transcripts as T
d = sys.argv[1]
base = dt.datetime(2026, 10, 20, 0, 0, tzinfo=dt.timezone.utc)
at = lambda h, m=0, s=0: base + dt.timedelta(hours=h, minutes=m, seconds=s)
n = iter(range(1000))
call = lambda t, **kw: T.asst(t, f'm{next(n)}', **({'w1': 100_000} if not kw else kw))
put = lambda name, rows: T.write(os.path.join(d, name + '.jsonl'), rows)
put('A', [call(at(0)), call(at(10))])                  # exactly 10 h: 3-10 h
put('B', [call(at(0, 30)), call(at(10, 15))])          # 9 h 45: 3-10 h, 15 min after A
put('C', [call(at(7, 35)), call(at(10, 35))])          # exactly 3 h: 1-3 h, exactly 20 min after B, 35 after A
put('D', [call(at(8)), call(at(11, 0, 1))])            # 3 h and 1 s: 3-10 h, 25 min after C: alone
put('E2', [call(at(9, 58), w5=100_000), call(at(10, 5), w5=100_000), call(at(10, 12), w5=100_000)])  # twice in the burst
put('E', [call(at(12), w5=100_000), call(at(12, 10), w5=100_000), call(at(12, 20), w5=100_000)])  # one session twice
put('F', [call(at(1)), call(at(14))])                  # 13 h: 10 h+
# A subagent (5 min writes) of session G: 6 min idle, then 64 min; then a compaction after its TTL.
T.write(os.path.join(d, 'G', 'subagents', 'agent-x.jsonl'), [
    call(at(9, 55), w5=100_000), call(at(10, 1), w5=100_000), call(at(11, 5), w5=100_000),
    T.boundary(at(11, 20), preTokens=900_000)])
# H: compactions. 2 h idle (counted; the call before is Opus 5.5, the one after Sonnet 5.5),
# 29 min (inside the TTL), 3 h precomputed, exactly 60 min (not past the TTL).
h2 = T.boundary(at(2), 'manual', preTokens=400_000)
put('H', [T.asst(at(0), 'm-h0', w1=100_000), h2, call(at(2, 1), model='claude-sonnet-5-5', w1=30_000),
          T.boundary(at(2, 30), preTokens=500_000), call(at(2, 31), w1=30_000),
          T.boundary(at(5, 31), 'manual', preTokens=300_000, precomputed=True), call(at(5, 32), w1=30_000),
          T.boundary(at(6, 32), preTokens=200_000), call(at(6, 33), w1=30_000)])
# H's first call and its 2 h compaction copied into a fork: each file counts its own copy.
put('Hfork', [T.asst(at(0), 'm-h0', w1=100_000), h2])
# After the TTL, but no preTokens (I), or the call before on a model with no price (J): counted apart.
put('I', [call(at(15)), T.boundary(at(17))])
put('J', [call(at(15), model='claude-newmodel-9', w1=100_000), T.boundary(at(17), preTokens=100_000)])
# K: 30 min after a 1 h-write call: inside its TTL. Its fork copy, whose later writes are 5 min,
# is judged on the fork's own TTL and counts there (100k at $4).
kb = T.boundary(at(16, 30), preTokens=100_000)
put('K', [T.asst(at(16), 'm-k0', w1=100_000), kb])
put('Kfork', [T.asst(at(16), 'm-k0', w1=100_000), kb, call(at(16, 40), w5=150_000), call(at(16, 44), w5=150_000)])
# M: 90 min after its call, 150k at $4.
put('M', [call(at(21)), T.boundary(at(22, 30), preTokens=150_000)])
# The call before in fast mode: 100k at $8 (2 x $4).
put('L', [call(at(18), speed='fast', w1=100_000), T.boundary(at(20), preTokens=100_000)])
PY
restarts() {  # [since] -> the restarts JSON, money rounded to cents
  TZ=UTC python3 "$SR" --root "$TMP/restarts" --since "${1:-2026-10-20T00:00:00+00:00}" --until 2026-10-21T00:00:00+00:00 --json \
    | python3 -c 'import json,sys; r=json.load(sys.stdin)["restarts"]
g=lambda x: {b: [v["calls"], v["tokens"], round(v["excess"], 2)] for b, v in x.items() if v["calls"]}
print(json.dumps({"main": g(r["gaps"]["main"]), "sub": g(r["gaps"]["subagents"]),
  "bursts": [r["bursts"]["count"], r["bursts"]["sessions"], round(r["bursts"]["excess"], 2)],
  "compactions": [r["idle_compactions"][k] if k != "estimate" else round(r["idle_compactions"][k], 2)
                  for k in ("count", "tokens", "estimate", "precomputed", "unsized")]}, sort_keys=True))'
}
want_restarts() {  # KEY WANT WHY [since]
  local got; got=$(restarts "${4:-}" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)[sys.argv[1]]))' "$1" 2>&1)
  [[ "$got" == "$2" ]] && pass "$3" || fail "$3" "wanted: $2"$'\n'"    got:    $got"
}
want_restarts main '{"1-3 h": [1, 100000, 0.78], "10 h+": [1, 100000, 0.78], "3-10 h": [3, 300000, 2.34], "to 1 h": [4, 400000, 1.92]}' \
  "main ttl-gap rewrites by idle gap, each top inclusive (3 h is 1-3 h, 10 h is 3-10 h), priced over a warm read"
want_restarts sub '{"1-3 h": [1, 100000, 0.48], "to 1 h": [1, 100000, 0.48]}' "a subagent's rewrites get buckets of their own"
want_restarts bursts '[1, [4], 3.3]' \
  "one burst of 4 sessions (5 rewrites): A, E2 twice, B, C each within 20 min of the one before; D alone; E is one session; the subagent's are not main"
want_restarts compactions '[5, 1150000, 5.0, 1, 2]' \
  "after the TTL, in each file on its own TTL (a fork's copy too), at the call before's price and speed; inside or at the TTL not; precomputed and unsized apart; a subagent's not"
want_restarts compactions '[3, 350000, 1.8, 1, 2]' "a compaction before --since is not counted" 2026-10-20T03:00:00+00:00
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/restarts" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 2>&1)
has '  main sessions: to 1 h 4 calls 400k $1.92, 1-3 h 1 calls 100k $0.78, 3-10 h 3 calls 300k $2.34, 10 h+ 1 calls 100k $0.78' \
  "the text gives each bucket's calls, tokens and cost over warm"
has '  subagents:     to 1 h 1 calls 100k $0.48, 1-3 h 1 calls 100k $0.48, 3-10 h 0 calls 0 $0.00, 10 h+ 0 calls 0 $0.00' "for subagents too"
has 'from 2 sessions or more): 1, up to 4 sessions, $3.30 over warm' "and the bursts"
has 'compactions in main sessions after the TTL lapsed: 5, 1.1M tokens of history read uncached, est. $5.00 at input prices, in no transcript call; 1 more precomputed, 2 more with no preTokens or an unpriced model' \
  "and the compactions, as an estimate"
# Claude Haiku 5.5 past 100k tokens of context: the warm read is priced at the call's own tier.
python3 - "$TMP/tier/proj/s/subagents/agent-h.jsonl" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
m = 'claude-haiku-5-5'
T.write(sys.argv[1], [T.asst('2026-10-20T09:00:00Z', 'h1', model=m, w5=60_000),
                      T.asst('2026-10-20T11:00:00Z', 'h2', model=m, read=50_000, w5=60_000)])
PY
# 60k written at $0.625 = $0.0375, less 60k read at the 110k tier's $0.05 = $0.003.
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/tier" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --json \
  | python3 -c 'import json,sys; print("%.4f" % json.load(sys.stdin)["restarts"]["gaps"]["subagents"]["1-3 h"]["excess"])')
[[ "$OUT" == 0.0345 ]] && pass "a rewrite's warm read is priced at its whole context's tier" || fail "tier" "$OUT"

echo ""
echo "=== subagents by type, model and named model; redo by type ==="
# One main transcript spawning subagents through Agent calls u1..u7; each subagent's meta
# file carries what Claude Code writes. Times 2026-10-20 UTC; the window ends at midnight.
python3 - "$TMP/types" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
root = sys.argv[1]
main = os.path.join(root, 'proj', 'sess.jsonl')
day = lambda t: f'2026-10-20T{t}Z'
calls = [T.asst(day(f'0{h}:00:00'), f'p{n}', content=[T.tool_use(f'u{n}', 'Agent', {})], out=10)
         for n, h in ((1, 8), (2, 8), (3, 8), (4, 8), (5, 8), (6, 8), (7, 8))]
T.write(main, [T.user(day('07:59:00'), 'go', 'human')] + calls)
# Each spawn: two calls of 100k output tokens; on Sonnet ($10/M) that is $2.00 a spawn.
def sub(name, atype, label, use, model, start, end, named=None, finished=True):
    path = os.path.join(root, 'proj', 'sess', 'subagents', f'agent-{name}.jsonl')
    T.write(path, [T.asst(day(start), name + '1', model, out=100_000), T.asst(day(end), name + '2', model, out=100_000)])
    meta = {'agentType': atype, 'description': label, 'toolUseId': use, 'finished': finished}
    meta.update({'launchedOnNamedModel': True} if named else {'modelNotNamed': True} if named is False else {})
    json.dump(meta, open(path[:-len('.jsonl')] + '.meta.json', 'w'))
# A, then B on a higher model with a like label 5 min after A ended: A is redone.
sub('a', 'search', 'Find config loader', 'u1', 'claude-sonnet-5-5', '09:00:00', '09:05:00', named=False)
sub('b', 'general-purpose', 'find the config loader', 'u2', 'claude-opus-5-5', '09:10:00', '09:15:00', named=True)
# C and D in parallel, same label: D starts before C ends, so neither is redone.
sub('c', 'measure', 'count guard denies', 'u3', 'claude-sonnet-5-5', '10:00:00', '10:10:00', named=False)
sub('d', 'measure', 'count guard denies', 'u4', 'claude-sonnet-5-5', '10:05:00', '10:15:00', named=False)
# E did not finish and nothing redid it; F's Agent call is in no transcript; G ends too late to judge.
sub('e', 'measure', 'time the hook', 'u5', 'claude-sonnet-5-5', '11:00:00', '11:01:00', named=False, finished=False)
sub('f', 'search', 'find the loader', 'u-gone', 'claude-sonnet-5-5', '12:00:00', '12:01:00', named=False)
sub('g', 'search', 'read the docs', 'u6', 'claude-sonnet-5-5', '23:40:00', '23:45:00')
# H: a later spawn with a like label on a LOWER model, 5 min after B: not a redo of B.
sub('h', 'search', 'find config loader again', 'u7', 'claude-haiku-5-5', '09:20:00', '09:21:00', named=False)
PY
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/types" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --json 2>&1 |
  jq -c '[.redo.search, .redo.measure, .redo["general-purpose"], .general_purpose_not_named,
          .subagent_types.search["claude-sonnet-5-5"], (.subagent_types["general-purpose"]["claude-opus-5-5"] | .named > 0, .["not named"])]')
WANT='[{"judged":2,"redone":1,"unfinished":0,"no_parent":1,"armed":false},{"judged":3,"redone":0,"unfinished":1,"no_parent":0,"armed":false},{"judged":1,"redone":0,"unfinished":0,"no_parent":0,"armed":false},0.0,{"named":0.0,"not named":4.0,"unknown":2.0},true,0.0]'
[[ "$OUT" == "$WANT" ]] && pass "redo: A redone by B; F no parent; G not judged; C, D parallel; E unfinished; H a lower model; cost by named" \
  || fail "redo counts and the type table" "want $WANT"$'\n'"    got  $OUT"
run_types() { OUT=$(TZ=UTC python3 "$SR" --root "$TMP/types" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 "$@" 2>&1); RC=$?; }
run_types
has 'general-purpose with no model named: $0.00' "the general-purpose total counts only spawns that named no model"
has '  search: 2 judged, 1 redone (50%), 0 unfinished, 1 no parent; too few to read (needs 50 judged and 6 redone)' "a type under the minimum sample is not read"
run_types --max-redo 1
[[ "$OUT" != *"ALERT"* && "$RC" == 0 ]] && pass "--max-redo does not fire under the minimum sample" || fail "redo under the sample" "$RC $OUT"

# 50 search spawns, a day apart in time order, 6 of them redone by a general-purpose spawn on
# Opus 10 min after they ended: 12%. With 5 redone, too few to read at any threshold.
mk_armed() {  # DIR REDONE [TYPE]: 50 spawns of TYPE (search), REDONE of them redone
python3 - "$1" "$2" "$(dirname "${BASH_SOURCE[0]}")/lib" "${3:-search}" <<'PY'
import datetime as dt, json, os, sys
sys.path.insert(0, sys.argv[3])
import transcripts as T
root, redone, atype0 = sys.argv[1], int(sys.argv[2]), sys.argv[4]
t0 = dt.datetime(2026, 10, 1, tzinfo=dt.timezone.utc)
iso = lambda t: t.strftime('%Y-%m-%dT%H:%M:%SZ')
spawns, calls = [], []
for i in range(50):
    s = t0 + dt.timedelta(hours=10 * i)
    spawns.append((f's{i}', atype0, f'task {i} alpha', s, s + dt.timedelta(minutes=5), 'claude-sonnet-5-5'))
    if i < redone:
        r = s + dt.timedelta(minutes=15)
        spawns.append((f'r{i}', 'redoer', f'task {i} alpha', r, r + dt.timedelta(minutes=5), 'claude-opus-5-5'))
for n, (name, atype, label, s, e, model) in enumerate(spawns):
    calls.append(T.asst(iso(s - dt.timedelta(seconds=30)), f'p{n}', content=[T.tool_use(f'u{n}', 'Agent', {})], out=10))
    path = os.path.join(root, 'proj', 'sess', 'subagents', f'agent-{name}.jsonl')
    T.write(path, [T.asst(iso(s), name + '1', model, out=1000), T.asst(iso(e), name + '2', model, out=1000)])
    json.dump({'agentType': atype, 'description': label, 'toolUseId': f'u{n}', 'finished': True, 'modelNotNamed': True},
              open(path[:-len('.jsonl')] + '.meta.json', 'w'))
T.write(os.path.join(root, 'proj', 'sess.jsonl'), calls)
PY
}
mk_armed "$TMP/armed" 6
run_armed() { OUT=$(TZ=UTC python3 "$SR" --root "$1" --since 2026-10-01T00:00:00+00:00 --until 2026-10-30T00:00:00+00:00 "${@:2}" 2>&1); RC=$?; }
run_armed "$TMP/armed" --max-redo 10
has 'ALERT: subagent type search redone in 6 of 50 spawns (12%), over --max-redo 10%' "50 judged, 6 redone, 12%: over --max-redo 10"
[[ "$RC" == 1 ]] && pass "and the alert exits 1" || fail "redo alert exit" "$RC"
run_armed "$TMP/armed" --max-redo 12
[[ "$OUT" != *"ALERT"* ]] && pass "12% is not over --max-redo 12" || fail "redo at the threshold" "$OUT"
run_armed "$TMP/armed"
[[ "$OUT" != *"ALERT"* && "$OUT" == *"  search: 50 judged, 6 redone (12%), 0 unfinished, 0 no parent; read"* ]] \
  && pass "no --max-redo: read, no alert" || fail "redo without the flag" "$OUT"
mk_armed "$TMP/thin" 5
run_armed "$TMP/thin" --max-redo 1
[[ "$OUT" != *"ALERT"* && "$OUT" == *"search: 50 judged, 5 redone (10%)"*"too few to read"* ]] \
  && pass "5 redone of 50: too few to read, no alert even at --max-redo 1" || fail "redo minimum" "$OUT"

echo ""
echo "=== each redo rule on its own pair; the minimum sample; the three named-model flags ==="
OUT=$(python3 - "$SR" "$TMP/flags" <<'PY'
import datetime as dt, importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location('sr', sys.argv[1]); sr = importlib.util.module_from_spec(spec); spec.loader.exec_module(sr)
T0 = dt.datetime(2026, 10, 20, 9, tzinfo=dt.timezone.utc); UNTIL = T0 + dt.timedelta(days=1)
m = lambda n: dt.timedelta(minutes=n)
def sp(label, model, start, parent='p', atype='search', finished=True):
    return {'type': atype, 'label': label, 'model': model, 'parent': parent, 'start': start, 'end': start + m(5),
            'finished': finished, 'named': False, 'use': 'u'}
S, O, H, F = 'claude-sonnet-5-5', 'claude-opus-5-5', 'claude-haiku-5-5', 'claude-fable-5-2'
end = T0 + m(5)
cases = [  # name, A (type search), B (type other), redone
    ('the same label on the same model', sp('alpha beta', S, T0), sp('alpha beta', S, end + m(5), atype='other'), 1),
    ('the same label on a lower model', sp('alpha beta', O, T0), sp('alpha beta', H, end + m(5), atype='other'), 1),
    ('a like label on the same model', sp('red green blue', S, T0), sp('red green blue black', S, end + m(5), atype='other'), 0),
    ('a like label one rank up, exactly half the words', sp('x1 x2 x3', S, T0), sp('x1 x2 y1', O, end + m(5), atype='other'), 1),
    ('a label under half the words, on a higher model', sp('a1 a2 a3 a4', S, T0), sp('a1 a2 b1 b2', F, end + m(5), atype='other'), 0),
    ('30 min after it ended', sp('p q', S, T0), sp('p q', S, end + m(30), atype='other'), 1),
    ('31 min after it ended', sp('p q', S, T0), sp('p q', S, end + m(31), atype='other'), 0),
    ('starting before it ended (parallel)', sp('p q', S, T0), sp('p q', S, end - m(1), atype='other'), 0),
    ('starting as it ended', sp('p q', S, T0), sp('p q', S, end, atype='other'), 0),
    ('from another transcript', sp('p q', S, T0), sp('p q', O, end + m(5), parent='q', atype='other'), 0),
    ('no label on either', sp('', S, T0), sp('', O, end + m(5), atype='other'), 0),
]
bad = [n for n, a, b, want in cases if sr.redo_counts([a, b], UNTIL)['search']['redone'] != want]
print('pairs', 'all' if not bad else 'wrong: ' + '; '.join(bad))
def sample(judged, redone):
    xs = []
    for i in range(judged):
        a = sp(f'task {i}', S, T0 + m(10 * i), parent=f'p{i}')
        xs.append(a)
        if i < redone:
            xs.append(sp(f'task {i}', O, a['end'] + m(1), parent=f'p{i}', atype='other'))
    return sr.redo_counts(xs, UNTIL + dt.timedelta(days=30))['search']['armed']
print('armed', [sample(49, 6), sample(50, 5), sample(50, 6)])
os.makedirs(sys.argv[2], exist_ok=True)
got = []
for meta in ({'launchedOnNamedModel': True}, {'modelNotNamed': True}, {'launchedWithDefaults': True}, {},
             {'launchedOnNamedModel': 'yes'}, [1]):
    f = os.path.join(sys.argv[2], 'm.json'); json.dump(meta, open(f, 'w')); got.append(sr.agent_meta(f)['named'])
print('named', got, sr.agent_meta(os.path.join(sys.argv[2], 'missing.json'))['named'])
PY
)
[[ "$OUT" == *"pairs all"* ]] && pass "redo pairs: same label (any model), a like label (at least half the words) on a higher model, within 30 min after it ended, same transcript" \
  || fail "redo pairs" "$OUT"
[[ "$OUT" == *"armed [False, False, True]"* ]] && pass "a type is read at 50 judged and 6 redone, not at 49 and 6 or 50 and 5" || fail "redo minimum" "$OUT"
[[ "$OUT" == *"named [True, False, False, None, None, None] None"* ]] \
  && pass "named: launchedOnNamedModel true; modelNotNamed or launchedWithDefaults true is none; anything else unknown" || fail "named flags" "$OUT"

# general-purpose is the baseline: read, never alerted on, however high its rate.
mk_armed "$TMP/gp" 6 general-purpose
run_armed "$TMP/gp" --max-redo 1
[[ "$OUT" != *"ALERT"* && "$OUT" == *"general-purpose: 50 judged, 6 redone (12%)"*"the baseline"* ]] \
  && pass "general-purpose over --max-redo: the baseline, no alert" || fail "general-purpose exempt" "$OUT"

# No subagent carries a flag: said, so a rename upstream is not read as $0.00 spent.
python3 - "$TMP/noflags" "$(dirname "${BASH_SOURCE[0]}")/lib" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[2])
import transcripts as T
root = sys.argv[1]
T.write(os.path.join(root, 'proj', 'sess.jsonl'), [T.asst('2026-10-20T09:00:00Z', 'p1', content=[T.tool_use('u1', 'Agent', {})], out=10)])
sub = os.path.join(root, 'proj', 'sess', 'subagents', 'agent-x.jsonl')
T.write(sub, [T.asst('2026-10-20T09:01:00Z', 'x1', 'claude-opus-5-5', out=1000)])
json.dump({'agentType': 'general-purpose', 'description': 'x', 'toolUseId': 'u1'}, open(sub[:-len('.jsonl')] + '.meta.json', 'w'))
PY
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/noflags" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 2>&1)
has 'no subagent in the window carries the named-model flags' "no flag on any subagent: the report says so"
[[ "$(TZ=UTC python3 "$SR" --root "$TMP/noflags" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 --json | jq .named_flags_seen)" == false ]] \
  && pass "and --json says named_flags_seen false" || fail "named_flags_seen" "not false"
[[ "$(TZ=UTC python3 "$SR" --root "$TMP/noflags" --since 2026-10-22T00:00:00+00:00 --until 2026-10-23T00:00:00+00:00 --json | jq -c .named_flags_seen)" == null ]] \
  && pass "a window with no subagent: named_flags_seen null, not the rename signal" || fail "named_flags_seen, no subagent" "not null"
OUT=$(TZ=UTC python3 "$SR" --root "$TMP/types" --since 2026-10-20T00:00:00+00:00 --until 2026-10-21T00:00:00+00:00 2>&1)
[[ "$OUT" != *"carries the named-model flags"* ]] && pass "one flagged subagent is enough: no such line" || fail "flags line" "$OUT"

echo ""
echo "--- Results: $PASS passed, $FAIL failed ---"
exit "$FAIL"
