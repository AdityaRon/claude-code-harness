# Folds one machine-local fragment (~/.claude/local-settings/*.json) into the
# settings being assembled. Invoked by install.sh as:
#   jq --slurpfile f FRAGMENT -f merge-fragment.jq COMBINED
# Kept standalone so tests/install-merge.test.sh runs the exact filter the
# installer runs. It exits non-zero, adding nothing, when permissions.allow,
# .ask or .deny, or autoMode.environment, .allow, .soft_deny or .hard_deny, is
# not a list of strings; install.sh then skips the fragment with a warning.
#
# Only those seven lists are read. autoMode lists are unioned without
# duplicates, and any that ends up non-empty starts with "$defaults", added
# when the fragment left it out: a list without it REPLACES Claude Code's
# built-in auto-mode rules, which a fragment must never do silently.

def strings: all(type == "string");
def dedupe: reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end);

$f[0] as $f
| ((($f.permissions.allow // []) + ($f.permissions.ask // []) + ($f.permissions.deny // [])) | strings) as $perm_ok
| ((($f.autoMode.environment // []) + ($f.autoMode.allow // [])
    + ($f.autoMode.soft_deny // []) + ($f.autoMode.hard_deny // [])) | strings) as $auto_ok
| if ($perm_ok and $auto_ok) | not then error("fragment lists are not lists of strings") else . end
| .permissions.allow += ($f.permissions.allow // [])
| .permissions.deny  += ($f.permissions.deny  // [])
| (if $f.permissions.ask then .permissions.ask += $f.permissions.ask else . end)
| reduce ("environment", "allow", "soft_deny", "hard_deny") as $k (.;
    if ($f.autoMode[$k] // []) | length > 0
    then .autoMode[$k] = ((["$defaults"] + (.autoMode[$k] // []) + $f.autoMode[$k]) | dedupe)
    else . end)
