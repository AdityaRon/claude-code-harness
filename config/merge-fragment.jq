# Folds one machine-local fragment (~/.claude/local-settings/*.json) into the
# settings being assembled. Invoked by install.sh as:
#   jq --slurpfile f FRAGMENT -f merge-fragment.jq COMBINED
# Kept standalone so tests/install-merge.test.sh runs the exact filter the
# installer runs. It exits non-zero, adding nothing, when permissions.allow,
# .ask or .deny, or autoMode.environment, .allow, .soft_deny or .hard_deny, is
# not a list of strings; the error text names the lists, and install.sh skips
# the fragment with a warning that quotes it. A fragment whose permissions or
# autoMode is not an object fails the same way.
#
# Only those seven lists are read. autoMode lists are unioned without
# duplicates. Any that ends up non-empty holds "$defaults": left where it
# already is (the CLI inherits the built-in rules at that position), or added at
# the front when the list lacks it, so a fragment never replaces Claude Code's
# built-in rules silently.

def dedupe: reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end);
def with_defaults: dedupe | if index(["$defaults"]) then . else ["$defaults"] + . end;
# The names of the lists in a fragment that are not lists of strings.
def bad_lists:
  . as $f
  | [("permissions", "autoMode") as $top | select(($f[$top] // {}) | type != "object") | $top]
  + [("permissions.allow", "permissions.ask", "permissions.deny",
      "autoMode.environment", "autoMode.allow", "autoMode.soft_deny", "autoMode.hard_deny") as $p
     | ($p | split(".")) as $path
     | select(try ((($f | getpath($path)) // []) | (type == "array" and all(type == "string")) | not)
              catch false)
     | $p];

$f[0] as $f
| ($f | bad_lists) as $bad
| if ($bad | length) > 0 then error("not a list of strings: " + ($bad | join(", "))) else . end
| .permissions.allow += ($f.permissions.allow // [])
| .permissions.deny  += ($f.permissions.deny  // [])
| (if $f.permissions.ask then .permissions.ask += $f.permissions.ask else . end)
| reduce ("environment", "allow", "soft_deny", "hard_deny") as $k (.;
    if ($f.autoMode[$k] // []) | length > 0
    then .autoMode[$k] = ((.autoMode[$k] // []) + $f.autoMode[$k] | with_defaults)
    else . end)
