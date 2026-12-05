#!/usr/bin/env bash
# Refuses a Bash command that waits in a loop on `pgrep -f`: the loop runs as `zsh -c '... pgrep -f X ...'`, so pgrep finds the loop's own shell and the wait never ends.
cmd=$(jq -r '.tool_input.command // empty')
grep -Eq '\b(until|while)\b' <<<"$cmd" || exit 0
stuck=0
while IFS= read -r call; do
  grep -Eq -- '(^|\s)-[a-zA-Z]*f' <<<"$call" || continue
  # `pgrep -f '[t]ests_only'` matches the tests but not its own text.
  grep -Eq -- "\s['\"]?\[" <<<"$call" && continue
  stuck=1
done < <(grep -oE 'pgrep[^;|&)]*' <<<"$cmd")
[ "$stuck" = 0 ] && exit 0
cat >&2 <<'EOF'
Refused: a loop waiting on `pgrep -f` never ends, because pgrep finds the loop's own shell, whose command line holds the same pattern.
Wait another way:
- Run the job with run_in_background and wait for its notification, with no polling.
- For whatever holds the suite lock: flock /home/datasnok/dev/.sloppy-suite.lock true
- Have the job write a done or exit-code file, and wait on that file.
- If pgrep is needed, bracket a letter so it can't match itself: pgrep -f '[t]ests_only'
- Put every wait under timeout, such as: timeout 1800 sh -c 'until ...; do sleep 5; done'
EOF
exit 2
