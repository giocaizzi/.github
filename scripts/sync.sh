#!/usr/bin/env bash
# Audit or apply ../standard. Usage: sync.sh audit [--json] [--visibility public|private|all] [repo ...] | sync.sh apply <settings|labels|workflows|gitignore|claude-md|todos|ruleset> [repo ...] | sync.sh onboard <repo> <type> [flag,...]
# `audit` is read-only; exit 0 ok, 1 drift, 2 empty scope or a broken run (any failed API call or command, but a 404 tag lookup; a truncated tree; a checker crash). `--json` prints a JSON array on stdout and the text report on stderr.
# Default scope: every non-fork, non-archived repo of the owner, filtered by --visibility (default all).
# Repo type and flags come from the repo's GitHub topics (std-<type>, std-<flag>; parser: scripts/meta.jq).
# `ruleset` requires a green `check` job first (see docs/runbook-rollout.md): it blocks merges otherwise.
set -euo pipefail
OWNER=${OWNER:-giocaizzi}
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Workflow hygiene (scripts/workflow.py checks, scripts/workflow.awk text modes; rules in docs/standard.md, CI hygiene).
WF=$DIR/scripts/workflow.awk
pin_cache=$(mktemp) broken=$(mktemp) # `<owner/repo> <tag> <commit>` per tag looked up this run; what broke the run
# Exit 1 means drift only when the audit says so (`finish`): any other exit 1 (a failed command under `set -e`, e.g.
# a GitHub API call) is a broken run and becomes exit 2, which audit.yml never reads as drift.
on_exit() {
  local rc=$?
  rm -f "$pin_cache" "$broken" "$broken.last"; rm -rf "${tooldir:-}"
  if [ "$rc" = 1 ] && [ -z "${finished:-}" ]; then echo "run broken (not drift): a command failed (see above)" >&2; exit 2; fi
}
tooldir=
finished= # never read from the environment: an inherited value must not turn a broken run into drift
trap on_exit EXIT
finish() { finished=1; exit "$1"; }
# a repo path or ref as a URL path: each segment percent-encoded, so `?`, `#`, `%` or `&` in a file name cannot
# make the API return another file
uri() { jq -rn --arg p "$1" '$p | split("/") | map(@uri) | join("/")'; }
# lines `<id>\t<detail>` on stdin as `<id>\t<label>: <detail>`; the label goes through ENVIRON, never into a sed or
# awk program, so `&`, `\` or `|` in a file name are just characters
label_lines() { L=$1 awk 'BEGIN {FS = OFS = "\t"; l = ENVIRON["L"]} NF {d = $2; for (i = 3; i <= NF; i++) d = d " " $i; print $1, l ": " d}'; }
# A failure that is not drift (a GitHub API error other than 404, a failed fetch, a crash of the checker) is recorded in $broken;
# broken_exit stops the run with exit 2 (the audit itself broke), so it never reaches the drift issue.
broken_exit() {
  [ -s "$broken" ] || return 0
  { echo "audit broken (not drift):"; sed 's/^/  /' "$broken"; } >&2
  exit 2
}
# `<type> <sha>` of the git object at API path $1; `- -` on HTTP 404; `! !` on any other failure (recorded)
git_obj() {
  local out
  if out=$(gh api "$1" -q '"\(.object.type) \(.object.sha)"' </dev/null 2>"$broken.last"); then echo "$out"
  elif grep -q 'HTTP 404' "$broken.last"; then echo "- -"
  else echo "gh api $1: $(head -1 "$broken.last")" >> "$broken"; echo "! !"; fi
}
# the commit tag $2 of $1 points to (annotated tags dereferenced): `-` when the tag does not exist, `!` when the
# lookup failed (recorded in $broken)
tag_commit() {
  local hit type sha
  hit=$(awk -v r="$1" -v t="$2" '$1 == r && $2 == t {print $3; exit}' "$pin_cache")
  [ -n "$hit" ] && { echo "$hit"; return; }
  read -r type sha < <(git_obj "repos/$1/git/ref/tags/$2")
  for _ in 1 2 3; do # tag objects can point to tags
    [ "$type" = tag ] || break
    read -r type sha < <(git_obj "repos/$1/git/tags/$sha")
  done
  [ "$type" = ! ] && { echo !; return; }
  [ "$type" = commit ] || sha=-
  echo "$1 $2 $sha" >> "$pin_cache"; echo "$sha"
}
# The checker: scripts/workflow.py on the pinned YAML parser (its lock file pins the hashes). A non-zero exit is a
# crash, recorded in $broken; it never passes a file. Text modes (norm, subst) are scripts/workflow.awk.
# `--locked` does not fail when the lock file is missing (it runs unhashed), so its absence is a crash here.
wf_check() {
  [ -f "$DIR/scripts/workflow.py.lock" ] || { echo "scripts/workflow.py.lock missing" >&2; return 3; }
  uv run --quiet --script --locked "$DIR/scripts/workflow.py" "$@"
}
# the checker's output for the workflow (or, with --action, the action.yml) on stdin; after a crash, a wf_parsed
# finding (so nothing passes) and a record in $broken (so the run exits 2)
wf_out() {
  local out
  out=$(wf_check "$@") || { echo "scripts/workflow.py failed (exit $?)" >> "$broken"; printf 'wf_parsed\tscripts/workflow.py failed\n'; return 0; }
  [ -z "$out" ] || printf '%s\n' "$out"
}
# the workflow files the audit scans: every direct child of .github/workflows/ named *.yml or *.yaml in any case,
# an empty stem included (fail closed: checking an extra file is harmless)
WF_RE='^\.github/workflows/[^/]*\.([yY][mM][lL]|[yY][aA][mM][lL])$'
# whether `./` ref $2 points at a regular file in the repo tree $1 (`<mode> <sha> <path>` lines): an action.yml or
# action.yaml in that directory (the repo root for `./`), or a local reusable workflow, which must be a file the
# audit scans (WF_RE). A symlink never counts: its target is not what the audit scanned. The path goes through
# ENVIRON, which awk does not unescape.
local_ok() {
  local p=${2#./}
  p=${p%/}
  P=$p awk 'BEGIN {p = ENVIRON["P"]; d = (p == "" ? "" : p "/")}
    {m = $1; path = $0; sub(/^[^ ]+ [^ ]+ /, "", path)
     if ((m == "100644" || m == "100755") && ((p != "" && path == p && tolower(path) ~ /^\.github\/workflows\/[^\/]*\.ya?ml$/) || path == d "action.yml" || path == d "action.yaml")) f = 1}
    END {exit !f}' <<<"$1"
}
# hygiene findings of the workflow on stdin (with $2 = --action: an action.yml), `<id>\t<detail>`: the checker's,
# each pin checked upstream, and each `./` ref found in the repo tree $1 (`<mode> <sha> <path>` lines)
wf_findings() {
  local out kind a b c got
  out=$(wf_out ${2:+"$2"})
  grep -E '^wf_' <<<"$out" || true
  while IFS=$'\t' read -r kind a b c; do
    case $kind in
      pin)
        got=$(tag_commit "$a" "$c")
        case $got in
          "$b"|!) ;; # verified, or recorded in $broken (the run exits 2)
          -) printf 'wf_pinned\t%s@%s: tag %s not found upstream\n' "$a" "$b" "$c" ;;
          *) printf 'wf_pinned\t%s@%s is not %s upstream (tag is %s)\n' "$a" "$b" "$c" "$got" ;;
        esac ;;
      local)
        local_ok "${1:-}" "$a" || printf 'wf_pinned\tlocal ref %s: no action.yml or scanned workflow file at that path in the repo\n' "$a" ;;
    esac
  done <<<"$out"
}
# true when the workflow on stdin has no finding that touches its refs: every pin verified, nothing unparsed
pins_ok() { local f; f=$(wf_findings ""); ! grep -qE '^(wf_parsed|wf_pinned)' <<<"$f"; } # no pipe: grep -q + pipefail would fail open
# the pins of the workflow on stdin that match their version tag upstream, `<owner/repo>\t<sha>\t<version>`
verified_pins() {
  local out kind repo sha tag
  out=$(wf_out)
  while IFS=$'\t' read -r kind repo sha tag; do
    [ "$kind" = pin ] && [ "$(tag_commit "$repo" "$tag")" = "$sha" ] && printf '%s\t%s\t%s\n' "$repo" "$sha" "$tag"
  done <<<"$out" || true # a loop ending on a false test is not a failure; no pipe, so nothing else is hidden
}
# `owner/repo=<sha> # <version>;...` for the verified pins in workflow $1 (content) newer than those in file $2
newer_pins() {
  local v std_pins repo sha tag std
  v=$(verified_pins <<<"$1"); std_pins=$(wf_out < "$2")
  while IFS=$'\t' read -r repo sha tag; do
    [ -n "$repo" ] || continue
    std=$(awk -F'\t' -v r="$repo" '$1 == "pin" && $2 == r && !n++ {print $4}' <<<"$std_pins")
    [ -n "$std" ] && [ "${tag#v}" != "${std#v}" ] && [ "$(printf '%s\n' "${tag#v}" "${std#v}" | sort -V | tail -1)" = "${tag#v}" ] \
      && printf '%s=%s # %s;' "$repo" "$sha" "$tag"
  done <<<"$v" || true # a loop ending on a false test is not a failure
}
# Dependabot config on stdin; each prints "<updates entries> <failing entries>".
# A failing entry for dependabot_ungrouped has no version-update group: no `groups:` block, an empty one, or only
# groups with `applies-to: security-updates` (security updates are not held to groups; they are neither required nor counted).
dependabot_ungrouped() {
  awk '
    function end_group() { if (gn != "" && !sec) g[n] = 1; gn = "" }
    /^[[:space:]]*- package-ecosystem:/ {end_group(); n++; g[n] = 0; gi = -1; next}
    !n || !NF || $1 ~ /^#/ {next}
    {match($0, /^ */); ind = RLENGTH}
    gi >= 0 && ind <= gi {end_group(); gi = -1}
    gi >= 0 {
      if (ci < 0) ci = ind
      l = $0; sub(/[[:space:]]+#.*$/, "", l) # a trailing comment never counts
      if (ind == ci) {end_group(); gn = $1; sec = (l ~ /["\047]?applies-to["\047]?:[[:space:]]*["\047]?security-updates/)}
      else if (l ~ /^[[:space:]]*["\047]?applies-to["\047]?:[[:space:]]*["\047]?security-updates/) sec = 1
      next}
    /^[[:space:]]*groups:[[:space:]]*(#.*)?$/ {gi = ind; ci = -1}
    END {end_group(); for (i = 1; i <= n; i++) if (!g[i]) b++; print n+0, b+0}'
}
# A failing entry for dependabot_unprefixed has no commit-message.prefix that is a Conventional Commit type(scope).
dependabot_unprefixed() {
  awk '
    /^[[:space:]]*- package-ecosystem:/ {n++; p[n]=0; ci=-1; next}
    n && /^[[:space:]]*commit-message:[[:space:]]*(#.*)?$/ {match($0, /^ */); ci=RLENGTH; next}
    ci >= 0 && NF && $1 !~ /^#/ {match($0, /^ */); if (RLENGTH <= ci) ci=-1
      else if ($1 == "prefix:") {v=$2; gsub(/["\047]/, "", v)
        if (v ~ /^(feat|fix|perf|refactor|revert|docs|style|test|build|ci|chore)(\([a-z0-9._\/-]+\))?$/) p[n]=1}}
    END {for (i = 1; i <= n; i++) if (!p[i]) b++; print n+0, b+0}'
}
# the blob sha of file $2 (a repo path) on ref $3 in repo $1, or nothing when it does not exist or cannot be read:
# `gh api` prints the error body (e.g. the 404 JSON) on stdout, so only a 40-hex sha counts
file_sha() {
  local out
  out=$(gh api "repos/$OWNER/$1/contents/$(uri "$2")?ref=$(uri "$3")" -q .sha </dev/null 2>/dev/null) || return 0
  if [[ $out =~ ^[0-9a-f]{40}$ ]]; then echo "$out"; fi
}
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0 # sourced by scripts/test-sync.sh for the helpers above


mode=${1:-}
if [ "$mode" = onboard ]; then
  r=${2:?usage: sync.sh onboard <repo> <type> [flag,...]} t=${3:?usage: sync.sh onboard <repo> <type> [flag,...]}
  # add std-<type> and std-<flag> topics, keeping existing ones
  gh api "repos/$OWNER/$r/topics" -q .names | jq --arg t "$t" --arg f "${4:-}" \
    '{names: (. + ([$t] + ($f | split(",")) | map(select(length > 0) | "std-" + .)) | unique)}' \
    | gh api -X PUT "repos/$OWNER/$r/topics" --input - >/dev/null
  for w in settings labels workflows gitignore claude-md; do "$0" apply "$w" "$r"; done
  base=$(gh api "repos/$OWNER/$r" -q .default_branch)
  sha=$(gh api "repos/$OWNER/$r/commits/$base" -q .sha)
  ok=$(gh api "repos/$OWNER/$r/commits/$sha/check-runs?check_name=check" -q '[.check_runs[]|select(.conclusion=="success")]|length')
  if [ "${ok:-0}" -gt 0 ]; then "$0" apply ruleset "$r"
  else echo "ruleset not applied: no green \`check\` on $base yet; merge the CI + workflows PRs, then run: sync.sh apply ruleset $r"; fi
  rm -f "$pin_cache" "$broken" # exec skips the EXIT trap
  exec "$0" audit "$r"
fi
case $mode in audit) ;; apply) what=${2:?settings|labels|workflows|gitignore|claude-md|todos|ruleset}; shift ;; *) echo "usage: $0 audit|apply|onboard ..." >&2; exit 2 ;; esac
shift
json=0 vis=all
while [ "$mode" = audit ] && [ $# -gt 0 ]; do
  case $1 in --json) json=1; shift ;; --visibility) vis=${2:-}; shift 2 ;; *) break ;; esac
done
case $vis in public|private|all) ;; *) echo "--visibility: public|private|all" >&2; exit 2 ;; esac
repos=("$@")
if [ ${#repos[@]} -eq 0 ]; then
  limit=1000
  listing=$(gh repo list "$OWNER" --no-archived --source --limit "$limit" --json name,visibility)
  # a result as long as the limit may have been cut: the scope would silently drop repos
  [ "$(jq length <<<"$listing")" -lt "$limit" ] || { echo "repo list reached its limit ($limit): the scope may be cut, raise --limit" >&2; exit 2; }
  while IFS= read -r r; do repos+=("$r"); done < <(
    jq -r --arg v "$vis" '.[] | select($v == "all" or (.visibility | ascii_downcase) == $v) | .name' <<<"$listing" | grep -vx '.github' || true)
fi
# Fail loudly instead of passing on an empty scope (e.g. a missing or under-scoped token).
[ ${#repos[@]} -gt 0 ] || { echo "no repos to check: is GH_TOKEN set and allowed to list repos?" >&2; exit 2; }


label_names() { { grep -oE 'name: ("[^"]+"|[^,}]+)' || true; } | sed -E 's/name: //; s/"//g'; }
want_labels=$(label_names < "$DIR/standard/labels.yaml")
# create or update the labels.yaml lines on stdin in repo $r; `extra` skips a name the standard defines
create_labels() {
  while IFS= read -r l; do
    n=$(sed -E 's/^- \{name: "?([^",]+)"?,.*/\1/' <<<"$l"); c=$(sed -E 's/.*color: "?([0-9a-fA-F]+)"?,.*/\1/' <<<"$l"); d=$(sed -E 's/.*description: "([^"]*)"\}.*/\1/' <<<"$l")
    if [ "$1" = extra ] && grep -qxF "$n" <<<"$want_labels"; then echo "skip label $n in $r: redefines a standard label"; continue; fi
    gh label create "$n" --color "$c" --description "$d" --force -R "$OWNER/$r" >/dev/null
  done
}

if [ "$mode" = apply ]; then
  for r in "${repos[@]}"; do
    case $what in
      settings)
        jq --argjson priv "$(gh api "repos/$OWNER/$r" -q .private)" 'del(.security_and_analysis, .private_vulnerability_reporting) | if $priv then del(.allow_auto_merge) else . end' "$DIR/standard/repo-settings.json" | gh api -X PATCH "repos/$OWNER/$r" --input - >/dev/null
        # Dependabot alerts, then security updates (needs alerts): free on every repo
        gh api -X PUT "repos/$OWNER/$r/vulnerability-alerts" >/dev/null
        gh api -X PUT "repos/$OWNER/$r/automated-security-fixes" >/dev/null
        # free plan: private repos get no secret scanning, auto-merge or rulesets; CI runs gitleaks instead
        if [ "$(gh api "repos/$OWNER/$r" -q .private)" = false ]; then
          jq '{security_and_analysis}' "$DIR/standard/repo-settings.json" | gh api -X PATCH "repos/$OWNER/$r" --input - >/dev/null
          gh api -X PUT "repos/$OWNER/$r/private-vulnerability-reporting" >/dev/null
        fi ;;
      labels)
        # the standard, then the repo's own extras (.github/labels.yaml, same format); an extra never redefines a standard label
        extra=$(gh api "repos/$OWNER/$r/contents/.github/labels.yaml" -H 'Accept: application/vnd.github.raw' 2>/dev/null || true)
        allowed=$(printf '%s\n%s\n' "$want_labels" "$(label_names <<<"$extra")")
        grep -E '^- \{' "$DIR/standard/labels.yaml" | create_labels standard
        { grep -E '^- \{' <<<"$extra" || true; } | create_labels extra
        # prune: delete every label not in the standard or the repo's extras (removes it from issues/PRs too)
        gh label list -R "$OWNER/$r" --limit 500 --json name -q '.[].name' | while IFS= read -r l; do
          grep -qxF "$l" <<<"$allowed" || gh label delete "$l" --yes -R "$OWNER/$r" >/dev/null
        done ;;
      workflows)
        # Opens a PR adding/updating standard/workflows/* on a `chore/standard-workflows` branch. Merge it, then apply the ruleset.
        base=$(gh api "repos/$OWNER/$r" -q .default_branch)
        sha=$(gh api "repos/$OWNER/$r/git/ref/heads/$base" -q .object.sha)
        branch=chore/standard-workflows
        gh api "repos/$OWNER/$r/git/refs" -f ref="refs/heads/$branch" -f sha="$sha" >/dev/null 2>&1 || true
        changed=0
        for f in "$DIR"/standard/workflows/*.yml; do
          path=.github/workflows/$(basename "$f")
          cur=$(file_sha "$r" "$path" "$branch")
          [ "$cur" = "$(git hash-object "$f")" ] && continue
          new=$(cat "$f")
          if [ -n "$cur" ]; then
            have=$(gh api "repos/$OWNER/$r/contents/$path?ref=$branch" -H 'Accept: application/vnd.github.raw')
            # differs only in its refs, each a SHA verified against its version tag: keep the repo's copy
            if pins_ok <<<"$have"; then ok_pins=true; else ok_pins=false; fi; broken_exit
            [ "$ok_pins" = true ] && [ "$(awk -v mode=norm -f "$WF" <<<"$have")" = "$(awk -v mode=norm -f "$WF" "$f")" ] && continue
            # never downgrade: carry over the repo's verified pins newer than the standard's
            reps=$(newer_pins "$have" "$f"); broken_exit
            new=$(awk -v mode=subst -v reps="$reps" -f "$WF" "$f")
          fi
          gh api -X PUT "repos/$OWNER/$r/contents/$path" -f branch="$branch" -f message="ci: add standard $(basename "$f")" \
            -f content="$(printf '%s\n' "$new" | base64 | tr -d '\n')" ${cur:+-f sha="$cur"} >/dev/null
          changed=1
        done
        if [ $changed = 1 ]; then
          gh pr create -R "$OWNER/$r" -B "$base" -H "$branch" --title "ci: add standard workflows" \
          --body "Adds the standard workflows from giocaizzi/.github (\`standard/workflows/\`), e.g. the required \`Validate PR title\` check." >/dev/null 2>&1 || true
        fi ;;
      gitignore)
        # Opens a PR appending the missing standard/gitignore-agents lines to .gitignore on `chore/standard-gitignore`.
        base=$(gh api "repos/$OWNER/$r" -q .default_branch)
        body=$(gh api "repos/$OWNER/$r/contents/.gitignore?ref=$base" -H 'Accept: application/vnd.github.raw' 2>/dev/null || true)
        missing=$(grep -vxF -f <(printf '%s\n' "$body") <(grep -v '^#' "$DIR/standard/gitignore-agents") || true)
        [ -z "$missing" ] && { echo "gitignore $r: up to date"; continue; }
        sha=$(gh api "repos/$OWNER/$r/git/ref/heads/$base" -q .object.sha)
        branch=chore/standard-gitignore
        gh api "repos/$OWNER/$r/git/refs" -f ref="refs/heads/$branch" -f sha="$sha" >/dev/null 2>&1 || true
        new=$(printf '%s\n\n%s\n%s\n' "${body%$'\n'}" "$(head -1 "$DIR/standard/gitignore-agents")" "$missing" | sed '/./,$!d')
        fsha=$(file_sha "$r" .gitignore "$branch")
        gh api -X PUT "repos/$OWNER/$r/contents/.gitignore" -f branch="$branch" -f message="chore: ignore local agent state" \
          -f content="$(printf '%s\n' "$new" | base64 | tr -d '\n')" ${fsha:+-f sha="$fsha"} >/dev/null
        gh pr create -R "$OWNER/$r" -B "$base" -H "$branch" --title "chore: ignore local agent state" \
          --body "Adds the agent-config ignore lines from giocaizzi/.github (\`standard/gitignore-agents\`, docs/standard.md Agent config): personal overrides, Claude worktrees and agent install dirs stay out of git; shared agent config stays tracked." >/dev/null 2>&1 || true ;;
      claude-md)
        # Opens a PR on `chore/standard-agents-md` deleting every tracked CLAUDE.md that is a symlink to AGENTS.md; reports the others.
        base=$(gh api "repos/$OWNER/$r" -q .default_branch)
        link=$(printf AGENTS.md | git hash-object --stdin) # blob of a symlink pointing to AGENTS.md
        files=$(gh api "repos/$OWNER/$r/git/trees/$base?recursive=1" -q '.tree[] | select(.path | test("(^|/)CLAUDE\\.md$")) | "\(.mode) \(.sha) \(.path)"')
        [ -z "$files" ] && { echo "claude-md $r: none"; continue; }
        awk -v s="$link" -v r="$r" '!($1 == "120000" && $2 == s) {print "claude-md " r ": not a symlink to AGENTS.md, merge it by hand: " $3}' <<<"$files"
        links=$(awk -v s="$link" '$1 == "120000" && $2 == s {print $3}' <<<"$files")
        [ -z "$links" ] && continue
        sha=$(gh api "repos/$OWNER/$r/git/ref/heads/$base" -q .object.sha)
        branch=chore/standard-agents-md
        gh api "repos/$OWNER/$r/git/refs" -f ref="refs/heads/$branch" -f sha="$sha" >/dev/null 2>&1 || true
        while IFS= read -r f; do
          fsha=$(file_sha "$r" "$f" "$branch"); [ -n "$fsha" ] || continue
          gh api -X DELETE "repos/$OWNER/$r/contents/$(uri "$f")" -f branch="$branch" -f message="chore: drop the $f symlink" -f sha="$fsha" >/dev/null
        done <<<"$links"
        gh pr create -R "$OWNER/$r" -B "$base" -H "$branch" --title "chore: drop the CLAUDE.md symlinks" \
          --body "Claude Code reads AGENTS.md when no CLAUDE.md exists (giocaizzi/.github docs/standard.md, Per-repo docs), so the symlinks go." >/dev/null 2>&1 || true ;;
      todos)
        # Bootstrap: a manual todo-issues run imports the to-do comments since the first commit (needs the workflow on the default branch).
        gh workflow run todo-issues.yml -R "$OWNER/$r" 2>/dev/null || { echo "skip todos $r: no todo-issues workflow on the default branch yet"; continue; } ;;
      ruleset)
        [ "$(gh api "repos/$OWNER/$r" -q .private)" = true ] && { echo "skip ruleset $r (private, free plan)"; continue; }
        grep -qx "$r" "$DIR/standard/ruleset-exceptions.txt" && { echo "skip ruleset $r (exception)"; continue; }
        id=$(gh api "repos/$OWNER/$r/rulesets" -q '.[]|select(.name=="main")|.id')
        # keep the repo's extra required checks: the standard's are a minimum
        if [ -n "$id" ]; then
          jq --argjson cur "$(gh api "repos/$OWNER/$r/rulesets/$id" -q '[.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[]]')" \
            '(.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks) |= (. + $cur | unique_by(.context))' \
            "$DIR/standard/ruleset-main.json" | gh api -X PUT "repos/$OWNER/$r/rulesets/$id" --input - >/dev/null
        else gh api "repos/$OWNER/$r/rulesets" --method POST --input "$DIR/standard/ruleset-main.json" >/dev/null; fi ;;
      *) echo "unknown: $what" >&2; exit 2 ;;
    esac
    echo "applied $what $r"
  done
  exit 0
fi

# --- audit (read-only) ---
# Checks: standard (always, drift), typed (by topic type/flags and repo contents, drift), extra (presence only, never drift).
[ $json = 1 ] && exec 3>&1 1>&2 # JSON on fd 3 (stdout), text report on stderr
std=$(cat "$DIR/standard/repo-settings.json")
gh_paths=$(gh api "repos/$OWNER/.github/git/trees/main?recursive=1" -q '.tree[].path') # inherited community health files

# Helpers read the current repo's globals ($r, $paths, $entries, $m, ...).
# shellcheck disable=SC2317,SC2329 # job_ok etc. are invoked through ok()
{
  # id kind pass|fail|unknown detail (one line); `true` and `false` from `ok` mean pass and fail; unknown is "cannot read",
  # never drift
  chk() {
    local d=${4:-} st=$3; d=${d//[$'\t\n\r']/ }
    case $st in true) st=pass ;; false) st=fail ;; esac
    rec+="$1	$2	$st	$d"$'\n'
  }
  ok() { if "$@"; then echo true; else echo false; fi; }
  has() { grep -qE "^($1)$" <<<"$paths"; }
  raw() { if grep -qxF -- "$1" <<<"$paths"; then fetch "$1"; fi; } # a file the tree lists (exact path); a failed fetch is a broken run
  # the blob sha the tree listing ($entries) gives path $1; nothing when the tree has no such path. Files are fetched by
  # this sha, so a push after the listing cannot mix two commits.
  blob_sha() { P=$1 awk '{p = $0; sub(/^[^ ]+ [^ ]+ /, "", p)} p == ENVIRON["P"] {print $2; exit}' <<<"$entries"; }
  # a file the hygiene checks read: a failed fetch is a broken run (recorded), never empty input read as drift
  fetch() {
    local sha; sha=$(blob_sha "$1"); [ -n "$sha" ] || return 0
    gh api "repos/$OWNER/$r/git/blobs/$sha" -H 'Accept: application/vnd.github.raw' </dev/null 2>"$broken.last" \
      || echo "gh api git/blobs/$sha ($1, $r): $(head -1 "$broken.last")" >> "$broken"
  }
  # fetch path $1 of the tree into file $2 for the tooling inventory: HTTP 403 lists the path in $tooldir/.audit/unreadable
  # (not broken), any other failure is a broken run
  fetch_file() {
    local sha; sha=$(blob_sha "$1")
    [ -n "$sha" ] || { echo "tooling: $1 is not in the git tree of $r" >> "$broken"; return 0; }
    mkdir -p "$(dirname "$2")"
    if gh api "repos/$OWNER/$r/git/blobs/$sha" -H 'Accept: application/vnd.github.raw' </dev/null >"$2" 2>"$broken.last"; then :
    elif grep -q 'HTTP 403' "$broken.last"; then rm -f "$2"; echo "$1" >> "$tooldir/.audit/unreadable"
    else echo "gh api git/blobs/$sha ($1, $r): $(head -1 "$broken.last")" >> "$broken"; fi
  }
  excepted() { jq -e --arg c "$1" '.exceptions | index($c)' <<<"$m" >/dev/null; }
  job_ok() { grep -qE '^    needs:' <<<"$job" && grep -qE '^    if: (\$\{\{ *)?always\(\)' <<<"$job"; }
  agent_ignore_missing() { grep -vxF -f <(raw .gitignore) <(grep -v '^#' "$DIR/standard/gitignore-agents") || true; }
  no_claude_md() { ! has '(.*/)?CLAUDE\.md'; }
  no_poetry() { ! has '(.*/)?poetry\.lock' && ! grep -q '^\[tool\.poetry' <<<"$py"; }
  own_or_inherited() { has "$1" || grep -qE "^($1)$" <<<"$gh_paths"; }
  # workflow jobs with a publish/deploy step but no `environment:`; heuristic documented in docs/standard.md
  unenv_jobs() { awk '
    /^jobs:/ {j=1; next}
    j && /^[^ #]/ {j=0}
    j && /^  [A-Za-z0-9_-]+:/ {n=$1; sub(/:$/, "", n); next}
    j && n {b[n]=b[n] "\n" $0}
    END {for (n in b) if ((b[n] ~ /gh-action-pypi-publish|uv publish|docker push|deploy-pages|cosign sign|wrangler deploy|\/webhooks\/|(scp|rsync|ssh) / ||
      (b[n] ~ /build-push-action/ && b[n] ~ /push: *(true|\$\{\{)/)) && b[n] !~ /\n    environment:/) print n}'; }
  # a workflow that publishes to PyPI by trusted publishing in environment `pypi`, triggered by a release
  pypi_wf_ok() {
    grep -qE 'gh-action-pypi-publish|uv publish' <<<"$1" && grep -qE 'id-token: *write' <<<"$1" \
      && { grep -qE 'environment: *pypi' <<<"$1" || grep -A2 'environment:' <<<"$1" | grep -qE 'name: *pypi'; } \
      && grep -qE '^  release:|releases?_created' <<<"$1" && ! grep -qE 'PYPI_API_TOKEN|UV_PUBLISH_TOKEN|password:|--token' <<<"$1"
  }
  # a key the token cannot read is null: unknown, unless another key really differs (drift wins)
  setting() { # id key...
    local id=$1 d="" u="" k want got; shift
    for k; do
      want=$(jq -r --arg k "$k" '.[$k]' <<<"$std")
      if jq -e --arg k "$k" '.[$k] == null' <<<"$s" >/dev/null; then u+="$k: cannot read; "; continue; fi
      got=$(jq -r --arg k "$k" '.[$k]' <<<"$s")
      [ "$want" = "$got" ] || d+="$k: $got (want $want); "
    done
    if [ -n "$d" ]; then chk "$id" standard fail "${d%; }"
    elif [ -n "$u" ]; then chk "$id" standard unknown "${u%; }"
    else chk "$id" standard pass; fi
  }
  # a feature behind its own endpoint: 404 is disabled (drift), any other failure (a 403: the token cannot read it) is
  # unknown. $3 is a jq filter for the enabled flag, empty when HTTP 204 means enabled.
  probe() { # id endpoint jq-filter disabled-detail
    local out
    if out=$(gh api "repos/$OWNER/$r/$2" ${3:+-q "$3"} </dev/null 2>"$broken.last"); then
      if [ -z "$3" ] || [ "$out" = true ]; then chk "$1" standard pass
      elif [ "$out" = false ]; then chk "$1" standard fail "$4"
      else chk "$1" standard unknown "cannot read: unexpected response"; fi
    elif grep -q 'HTTP 404' "$broken.last"; then chk "$1" standard fail "$4"
    else chk "$1" standard unknown "cannot read: $(head -1 "$broken.last")"; fi
  }
}

TOOLING=${TOOLING:-$DIR/scripts/tooling.py} # tests point it at a stub
drift=0
results=""
for r in "${repos[@]}"; do
  rec="" ex=""
  s=$(gh api "repos/$OWNER/$r")
  # REST returns the merge settings as null to a read-only fine-grained token; GraphQL returns them
  # shellcheck disable=SC2016 # $o, $n and $g are GraphQL and jq variables
  s=$(jq -c --argjson g "$(gh api graphql -f o="$OWNER" -f n="$r" -q .data.repository -f query='
    query($o: String!, $n: String!) { repository(owner: $o, name: $n) { squashMergeAllowed mergeCommitAllowed
      rebaseMergeAllowed deleteBranchOnMerge autoMergeAllowed squashMergeCommitTitle squashMergeCommitMessage } }')" '
    . + {allow_squash_merge: $g.squashMergeAllowed, allow_merge_commit: $g.mergeCommitAllowed,
      allow_rebase_merge: $g.rebaseMergeAllowed, delete_branch_on_merge: $g.deleteBranchOnMerge,
      allow_auto_merge: $g.autoMergeAllowed, squash_merge_commit_title: $g.squashMergeCommitTitle,
      squash_merge_commit_message: $g.squashMergeCommitMessage}' <<<"$s")
  priv=$(jq -r .private <<<"$s")
  base=$(jq -r .default_branch <<<"$s")
  tree=$(gh api "repos/$OWNER/$r/git/trees/$(uri "$base")?recursive=1")
  # a truncated tree would drop files from the checks: a broken run, not a pass
  [ "$(jq -r .truncated <<<"$tree")" = false ] || { echo "git tree of $r truncated by the API" >> "$broken"; broken_exit; }
  # the tree is read as lines: a path with a control character (a newline splits it) cannot be checked, so the run breaks
  [ "$(jq '[.tree[].path | select(explode | any(. < 32 or . == 127))] | length' <<<"$tree")" = 0 ] \
    || { echo "a path in the git tree of $r has a control character" >> "$broken"; broken_exit; }
  entries=$(jq -r '.tree[]|select(.type=="blob")|"\(.mode) \(.sha) \(.path)"' <<<"$tree")
  paths=$(cut -d' ' -f3- <<<"$entries")
  m=$(jq -c -f "$DIR/scripts/meta.jq" <<<"$s")
  type=$(jq -r .type <<<"$m")
  released=$(jq -r .released <<<"$m")
  ci=$(raw .github/workflows/ci.yml); mk=$(raw Makefile); py=$(raw pyproject.toml)

  # standard
  chk repo_type standard "$(ok test "$type" != unknown)" "want exactly one std-<type> topic, got: $(jq -r '.types | join(",")' <<<"$m")"
  job=$(awk '/^  check:/{f=1;next} f&&/^  [^ #]/{f=0} f' <<<"$ci")
  if [ -z "$ci" ]; then chk ci_check_job standard false "no .github/workflows/ci.yml"
  elif [ -z "$job" ]; then chk ci_check_job standard false "ci.yml has no job check"
  else chk ci_check_job standard "$(ok job_ok)" "check job lacks needs + if: always()"; fi
  chk make_check standard "$(ok grep -qE '^check:' <<<"$mk")" "Makefile has no check target"
  chk gitleaks standard "$(ok grep -q gitleaks <<<"$ci")" "ci.yml does not run gitleaks"
  # CI hygiene of every workflow and every action.yml (local actions): one check per rule, details prefixed by file
  hyg="" tab=$'\t'
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    kind=""; [[ $f =~ (^|/)action\.ya?ml$ ]] && kind=--action # the file kind comes from its path, never its content
    hyg+=$(fetch "$f" | wf_findings "$entries" "$kind" | label_lines "${f#.github/workflows/}")$'\n'
  done < <(grep -E "$WF_RE|^(.*/)?action\.ya?ml\$" <<<"$paths")
  broken_exit
  for w in pr-title label-guard todo-issues stale; do
    got=$(awk -v p=".github/workflows/$w.yml" '$3==p{print $2}' <<<"$entries")
    # byte-equal, or equal but for refs that are each a SHA verified against its version tag (a Dependabot bump)
    same=$(ok test "$got" = "$(git hash-object "$DIR/standard/workflows/$w.yml")")
    [ "$same" = false ] && [ -n "$got" ] && ! grep -qE "^(wf_parsed|wf_pinned)$tab$w\.yml: " <<<"$hyg" &&
      same=$(ok test "$(fetch ".github/workflows/$w.yml" | awk -v mode=norm -f "$WF")" = "$(awk -v mode=norm -f "$WF" "$DIR/standard/workflows/$w.yml")")
    chk "${w/-/_}" standard "$same" "workflow drift: $w.yml"
  done
  broken_exit
  # todo-issues pushes run on main or master only (its `branches:`)
  chk todo_issues_branch standard "$(ok grep -qxE 'main|master' <<<"$base")" "default branch $base: todo-issues triggers on main or master only"
  for c in wf_parsed wf_permissions wf_timeout wf_concurrency wf_pinned; do
    d=$(awk -F'\t' -v c="$c" '$1==c{print $2}' <<<"$hyg" | paste -sd';' - | sed 's/; */; /g')
    chk "$c" standard "$(ok test -z "$d")" "$d"
  done
  chk dependabot standard "$(ok has '\.github/dependabot\.ya?ml')" "no .github/dependabot.yml"
  # every updates entry needs a version-update group (not only applies-to: security-updates); prints "<entries> <ungrouped>"
  read -r n bad < <( { raw .github/dependabot.yml; raw .github/dependabot.yaml; } | dependabot_ungrouped)
  chk dependabot_grouped standard "$(ok test "$n" -gt 0 -a "$bad" = 0)" "$bad of $n dependabot updates entries without a version-update group"
  # every updates entry needs commit-message.prefix = Conventional Commit type(scope), so PR titles pass pr-title.yml
  read -r n bad < <( { raw .github/dependabot.yml; raw .github/dependabot.yaml; } | dependabot_unprefixed)
  chk dependabot_prefix standard "$(ok test "$n" -gt 0 -a "$bad" = 0)" "$bad of $n dependabot updates entries without a Conventional Commit commit-message.prefix"
  chk agents_md standard "$(ok has AGENTS\\.md)" "no AGENTS.md"
  d=$(agent_ignore_missing | paste -sd, -)
  chk agent_ignore standard "$(ok test -z "$d")" "missing in .gitignore: $d (sync.sh apply gitignore)"
  chk no_claude_md standard "$(ok no_claude_md)" "tracked CLAUDE.md: Claude Code then skips AGENTS.md (sync.sh apply claude-md)"
  setting squash_only allow_squash_merge allow_merge_commit allow_rebase_merge squash_merge_commit_title squash_merge_commit_message
  setting delete_branch delete_branch_on_merge
  probe dependabot_alerts vulnerability-alerts "" "Dependabot alerts disabled"
  probe dependabot_security_updates automated-security-fixes .enabled "Dependabot security updates disabled"
  if [ "$priv" = true ]; then ex+="auto_merge ruleset_main secret_scanning vuln_reporting " # free plan: unavailable
  else
    setting auto_merge allow_auto_merge
    if grep -qx "$r" "$DIR/standard/ruleset-exceptions.txt"; then ex+="ruleset_main "
    else
      id=$(gh api "repos/$OWNER/$r/rulesets" -q '.[]|select(.name=="main")|.id')
      if [ -z "$id" ]; then chk ruleset_main standard false "ruleset main: missing"
      else
        want=$(jq -r '.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[].context' "$DIR/standard/ruleset-main.json" | sort)
        got=$(gh api "repos/$OWNER/$r/rulesets/$id" -q '.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[].context' | sort)
        miss=$(comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$got") | paste -sd, -) # extra repo checks are allowed
        chk ruleset_main standard "$(ok test -z "$miss")" "ruleset main: missing required checks $miss"
      fi
    fi
    if [ "$(jq '.security_and_analysis == null' <<<"$s")" = true ]; then
      chk secret_scanning standard unknown "security_and_analysis: cannot read" # needs admin read
    else
    d=$(jq -r '.security_and_analysis // {} | [("secret_scanning","secret_scanning_push_protection") as $k | select(.[$k].status != "enabled") | "\($k): \(.[$k].status // "n/a") (want enabled)"] | join("; ")' <<<"$s")
    chk secret_scanning standard "$(ok test -z "$d")" "$d"
    fi
    probe vuln_reporting private-vulnerability-reporting .enabled "private vulnerability reporting disabled"
  fi
  have=$(gh label list -R "$OWNER/$r" --limit 200 --json name -q '.[].name')
  extra=$(raw .github/labels.yaml | label_names) # the repo's own extras; one the standard defines is a conflict
  allowed=$(printf '%s\n%s\n' "$want_labels" "$extra" | sed '/^$/d')
  d=$( { grep -vxF -f <(printf '%s\n' "$have") <<<"$allowed" | sed 's/^/label missing: /' || true
         grep -vxF -f <(printf '%s\n' "$allowed") <<<"$have" | sed 's/^/label extra: /' || true
         grep -xF -f <(printf '%s\n' "$want_labels") <<<"$extra" | sed 's|^|label redefines standard in .github/labels.yaml: |' || true
       } | paste -sd';' - | sed 's/;/; /g')
  chk labels standard "$(ok test -z "$d")" "$d"
  chk no_poetry standard "$(ok no_poetry)" "poetry in use (poetry.lock or [tool.poetry])"
  chk security_md standard "$(ok own_or_inherited '(\.github/|docs/)?SECURITY\.md')" "no SECURITY.md (own or inherited)"
  chk issue_templates standard "$(ok own_or_inherited '\.github/ISSUE_TEMPLATE/.+')" "no issue templates (own or inherited)"
  lic=$(ok has 'LICEN[CS]E(\.md|\.txt)?')
  if [ "$priv" = false ]; then chk license standard "$lic" "no LICENSE"; else chk license extra "$lic"; fi

  # typed
  tests=$(ok has '(.*/)?(tests?|__tests__)/.*|(.*/)?test_[^/]*\.py|.*_test\.(py|go)|.*\.(test|spec)\.[cm]?[jt]sx?')
  case $type in python|typescript|go) chk tests typed "$tests" "no tests found" ;; *) chk tests extra "$tests" ;; esac
  if [ "$type" = python ]; then
    d=""
    has uv\\.lock || d+="uv.lock "
    for t in ruff mypy pytest; do grep -q "$t" <<<"$py" || has "\.?$t\.(toml|ini)" || d+="$t "; done
    chk python_toolchain typed "$(ok test -z "$d")" "missing: ${d% }"
  fi
  if [ "$type" = go ]; then
    d=""
    has go\\.mod || d+="go.mod "
    # name=ERE; -race in any flag position or via GOFLAGS; `golangci-lint run`, not the action that installs it
    for t in 'go_vet=go vet' 'golangci_lint=golangci-lint run' 'go_test_race=test [^|;&]*-race|GOFLAGS=[^ ]*-race' 'govulncheck=govulncheck'; do
      grep -qE -- "${t#*=}" <<<"$ci$mk" || d+="${t%%=*} "
    done
    chk go_toolchain typed "$(ok test -z "$d")" "missing in ci.yml or Makefile: ${d% }"
  fi
  if has '(.*/)?Dockerfile[^/]*'; then
    chk hadolint typed "$(ok grep -q hadolint <<<"$ci$mk")" "Dockerfile without hadolint in ci.yml or Makefile"
    chk docker extra true
  else chk docker extra false; fi
  iac=$(ok has '.*\.tf')
  if [ "$type" = infra ]; then chk iac_validate typed "$(ok grep -q validate <<<"$ci$mk")" "no validate step in ci.yml or Makefile"
  else chk iac extra "$iac"; fi
  [ "$released" = true ] && chk release_please typed "$(ok has release-please-config\\.json)" "released but no release-please-config.json"
  [ "$released" = true ] && chk immutable_releases typed "$(gh api "repos/$OWNER/$r/immutable-releases" -q .enabled 2>/dev/null || echo false)" "released but immutable releases disabled (enable by hand, see Repo settings)"
  [ "$released" = true ] && has uv\\.lock && has release-please-config\\.json &&
    chk uv_lock_release typed "$(ok grep -q 'uv\.lock' <<<"$(raw release-please-config.json)")" "uv.lock not in release-please extra-files (its recorded version goes stale after each release)"
  for f in codecov.yml .codecov.yml; do
    has "${f//./\\.}" && chk codecov_informational typed "$(ok grep -q 'informational: true' <<<"$(raw "$f")")" "$f lacks informational: true"
  done

  # environments / PyPI: environments exist on public repos (private ones need a paid plan)
  pypi=$(jq -r .pypi <<<"$m"); deploys=$(jq -r .deploys <<<"$m")
  if [ "$pypi" = true ] || [ "$deploys" = true ]; then
    if [ "$priv" = true ]; then ex+="environments pypi_publish "
    else
      d="" pypi_ok=false
      while IFS= read -r f; do
        c=$(raw "$f")
        while IFS= read -r j; do [ -n "$j" ] && d+="$f job $j has no environment; "; done < <(unenv_jobs <<<"$c")
        pypi_wf_ok "$c" && pypi_ok=true
      done < <(grep -E "$WF_RE" <<<"$paths")
      # a failed call is a broken run, not an empty secret list that passes `environments`
      secs=$(gh api --paginate "repos/$OWNER/$r/actions/secrets" -q '.secrets[].name' </dev/null 2>"$broken.last") \
        || { echo "gh api actions/secrets ($r): $(head -1 "$broken.last")" >> "$broken"; broken_exit; }
      while IFS= read -r sec; do d+="repository secret $sec (use an environment secret); "; done \
        < <(grep -E 'PYPI|DEPLOY|PORTAINER|WEBHOOK|SSH|REGISTRY|DOCKER' <<<"$secs" || true)
      chk environments typed "$(ok test -z "$d")" "${d%; }"
      if [ "$pypi" = true ]; then
        has release-please-config\\.json || pypi_ok=false
        chk pypi_publish typed "$pypi_ok" "needs release-please and a release-triggered workflow publishing by trusted publishing (id-token: write, no token) in environment pypi"
      fi
    fi
  fi

  # extra
  chk pre_commit extra "$(ok has '\.pre-commit-config\.ya?ml')"
  chk codeowners extra "$(ok has '(\.github/|docs/)?CODEOWNERS')"
  chk changelog extra "$(ok has '(.*/)?CHANGELOG\.md')"
  chk docs_site extra "$(jq -r '.has_pages or ((.homepage // "") != "")' <<<"$s")"

  # tooling inventory (scripts/tooling.py): fetch the files it wants by blob sha, then collect the cells
  tooldir=$(mktemp -d); mkdir "$tooldir/.audit"
  printf '%s\n' "$paths" > "$tooldir/.audit/paths"
  tooling_run() {
    [ -f "$TOOLING.lock" ] || { echo "$TOOLING.lock missing" >&2; return 3; }
    uv run --quiet --script --locked "$TOOLING" "$@"
  }
  if wanted=$(tooling_run wanted < "$tooldir/.audit/paths"); then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      case "/$f/" in
        */../*|//*|/.audit/*) echo "tooling: refusing path $f in $r" >> "$broken"; continue ;;
      esac
      fetch_file "$f" "$tooldir/$f"
    done <<<"$wanted"
  else echo "scripts/tooling.py wanted failed (exit $?) for $r" >> "$broken"; fi
  broken_exit
  tooling=$(tooling_run collect --repo "$r" --type "$type" --released "$released" --config "$DIR/standard/tooling.json" "$tooldir") || tooling=
  jq -e 'type == "object"' <<<"$tooling" >/dev/null 2>&1 || { echo "scripts/tooling.py collect failed for $r" >> "$broken"; broken_exit; }
  rm -rf "$tooldir"; tooldir=
  tfails=$(jq -r 'to_entries[] | select(.value.severity == "fail" and (.value.status == "differs" or .value.status == "absent"))
    | "tooling \(.key): \(.value.value)" + (if .value.expected == null then "" else " (want \(.value.expected))" end)' <<<"$tooling")
  twarns=$(jq -r 'to_entries[] | select(.value.severity == "warn" and (.value.status == "differs" or .value.status == "absent"))
    | "warn tooling \(.key): \(.value.value)" + (if .value.expected == null then "" else " (want \(.value.expected))" end)' <<<"$tooling")

  broken_exit # a failed fetch above is a broken run, never drift
  fails=$(awk -F'\t' '$2!="extra" && $3=="fail" {print $1": "$4}' <<<"$rec")
  unknowns=$(awk -F'\t' '$2!="extra" && $3=="unknown" {print "unknown "$1": "$4}' <<<"$rec")
  [ -z "$tfails" ] || fails+=${fails:+$'\n'}$tfails
  if [ -n "$fails" ]; then drift=1; echo "DRIFT $r"
  elif [ -n "$unknowns" ]; then echo "UNKNOWN $r"
  else echo "ok    $r"; fi
  while IFS= read -r l; do [ -z "$l" ] || printf '        %s\n' "$l"; done <<<"$fails"$'\n'"$unknowns"$'\n'"$twarns"
  results+=$(jq -n --arg repo "$r" --arg type "$type" --argjson released "$released" --argjson private "$priv" --arg ex "$ex" --arg rec "$rec" --argjson tooling "$tooling" '
    [$rec | split("\n")[] | select(length > 0) | split("\t") | {id: .[0], kind: .[1], status: .[2], pass: (.[2] == "pass"), detail: .[3]}] as $all
    | ($all | map(select(.kind != "extra"))) as $c | ($all | map(select(.kind == "extra"))) as $e
    | def score(k): ($c | map(select(.kind == k and .status != "unknown"))) | "\(map(select(.pass)) | length)/\(length)";
    {repo: $repo, type: $type, released: $released, private: $private, exempt: ($ex | split(" ") | map(select(length > 0))),
     unknown: ($c | map(select(.status == "unknown")) | length),
     checks: ($c | map({(.id): ({kind, pass, status} + if .pass or .detail == "" then {} else {detail} end)}) | add // {}),
     tooling: $tooling,
     extras: ($e | map({(.id): {kind, present: .pass}}) | add // {}),
     score: {standard: score("standard"), typed: score("typed"), extras: "\($e | map(select(.pass)) | length)/\($e | length)"}}')$'\n'
done
[ $json = 1 ] && jq -s . <<<"$results" >&3
finish $drift
