# Merges the harness settings.json into an existing ~/.claude/settings.json.
#
# Invoked by install.sh as:
#   jq -s --arg home "$HOME" --argjson owned '["audit.sh",…]' -f merge-settings.jq OLD NEW
# Kept as a standalone program so tests/install-merge.test.sh exercises the
# exact filter the installer runs (no second copy to drift out of sync).
#
# Ownership rules:
#   - user wins for overlapping top-level keys they set themselves (env, tui, …)
#   - autoMode.classifyAllShell: a user's explicit value wins; its lists take fragment entries
#   - allow / ask / deny lists are unioned so users and projects can extend them
#   - statusLine and permissions.defaultMode are harness-owned
#   - the harness owns the hook entries it installed; yours are preserved
#
# Note on the union: it only ever ADDS rules, except those listed in
# config/retired-rules.json (--argjson retired), which are taken out of the
# installed lists. A fragment that lists a retired rule keeps it, because
# fragments arrive in NEW, which is never subtracted from.

# Bash rules are matched against the literal command text, and whether `~` is
# expanded on either side is undocumented upstream. A rule written with `~/`
# therefore ships alongside a $HOME-expanded twin, so both spellings match no
# matter which way the CLI compares them. Applied to deny as well as allow: a
# deny rule that silently failed to match would be a hole that reads as cover.
def expand_home($h):
  . as $rules
  | $rules + ($rules | map(select(contains("~/")) | gsub("~/"; $h + "/")))
  | unique;

# A hook entry this harness installed: its command runs a file in ~/.claude/hooks
# whose name the harness ships (--argjson owned, from hooks/*.sh). A user's own
# script in that directory is theirs. Both spellings, because settings.json
# carries the tilde form and an expanded one is equally valid on disk. Without
# owned, every file there counts, as before. A hook dropped from hooks/ is no
# longer owned, so its entry would survive; the hooks list in
# config/retired-rules.json names those, and their entries go too.
def is_harness_hook($h):
  (.command // "") as $c
  | [("~/.claude/hooks/", $h + "/.claude/hooks/") as $p
     | select($c | startswith($p)) | $c | ltrimstr($p) | split(" ")[0]] as $names
  | ($names | length) > 0
    and (($ARGS.named.owned // null) as $o | $o == null or any($o[]; . == $names[0])
         or any(($ARGS.named.retired.hooks // [])[]; . == $names[0]));

# Strip the harness's own entries from a matcher list, and drop matchers left
# empty, so only hooks the harness did not install survive.
def keep_foreign($h):
  (. // [])
  | map(.hooks = ((.hooks // []) | map(select(is_harness_hook($h) | not))))
  | map(select((.hooks | length) > 0));

.[0] as $old | .[1] as $new
| ($ARGS.named.retired // {}) as $retired
| (($old.hooks // {}) | with_entries(.value |= keep_foreign($home))
                      | with_entries(select(.value | length > 0))) as $foreign
| $new
  * $old                                                     # user wins for overlapping top-level keys
# effortLevel shipped as xhigh until 2026-10-17. install.sh passes that value as
# effort_was until the move has run once on this machine, so an installed xhigh
# takes the shipped value once and an xhigh chosen later is kept.
| (($ARGS.named.effort_was // "") as $was
   | if $was != "" and $old.effortLevel == $was and $new.effortLevel
     then .effortLevel = $new.effortLevel else . end)
| .permissions.allow = ((($old.permissions.allow // []) - ($retired.permissions.allow // [] | expand_home($home)))
                         + ($new.permissions.allow // []) | expand_home($home))
| .permissions.deny  = ((($old.permissions.deny  // []) - ($retired.permissions.deny  // [] | expand_home($home)))
                         + ($new.permissions.deny  // []) | expand_home($home))
| (if $old.permissions.ask != null or $new.permissions.ask != null
   then .permissions.ask = ((($old.permissions.ask // []) - ($retired.permissions.ask // [] | expand_home($home)))
                            + ($new.permissions.ask // []) | expand_home($home))
   else . end)
# autoMode: `$new * $old` already keeps a user's explicit classifyAllShell (a
# false stays false, as with syncClaudeAiSkills), but it replaces a whole list
# with the old one, so a fragment's entries would never land on a machine that
# has any. Where NEW carries a non-empty autoMode list (only local-settings
# fragments put one there; the public config ships none) the two are unioned
# without duplicates. "$defaults" stays where the user's list already has it
# (the CLI inherits the built-ins at that position) and is added at the front
# when the list lacks it, so Claude Code's built-in rules are never replaced by
# accident. A list NEW does not carry is the user's alone.
| reduce ("environment", "allow", "soft_deny", "hard_deny") as $k (.;
    if ($new.autoMode[$k] // []) | length > 0
    then ($old.autoMode[$k] // []) as $o
         | def dedupe: reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end);
           ($o + $new.autoMode[$k] | dedupe) as $u
         # Keep an existing position: the user's own, or the fragment's when the
         # user's list is empty. Otherwise "$defaults" goes in front of theirs.
         | .autoMode[$k] = (if ($o | index(["$defaults"])) or ($o == [] and ($u | index(["$defaults"])))
                            then $u else (["$defaults"] + $o + $new.autoMode[$k] | dedupe) end)
    else . end)
# Harness owns the permission mode, so a stale value can't shadow it — but
# never write a null key if a customized source has dropped it.
| (if $new.permissions.defaultMode
   then .permissions.defaultMode = $new.permissions.defaultMode
   else . end)
# The harness owns ITS hooks, not yours. Replacing the whole block cost a real
# machine its 10 iTerm2 status-line entries on every install: they live under
# ~/.config, nothing here ships them, and re-running the installer silently took
# them to zero. Anything whose command is not a harness hook is preserved, per
# event, after the harness entries.
| .hooks      = (($new.hooks // {}) | with_entries(.value = (.value + ($foreign[.key] // []))))
                + ($foreign | with_entries(. as $e | select((($new.hooks // {}) | has($e.key)) | not)))
| .statusLine = $new.statusLine                              # harness owns statusline
