# Workflow-obligation check for org-conformance#23. Input object:
#   manifest      trusted public snapshot (checks/public-obligations.json); digest and source already verified
#   repo, branch  base repository and branch of the pull request
#   graph         normalized .github/workflows/ci.yml (checks/workflow-graph.jq), or null when absent
#   graph_error   why the file could not be read or normalized, or null
# Without a `graph` key only the policy stage runs and answers `pending`. Output: TAB-separated rows
# `kind<TAB>obligation<TAB>detail`; kind is mode, off, pending, policy, analysis, met or unmet.
# The whole manifest is validated before a pair is selected. Target commands are compared as tokens, never run.

def roles: ["lint", "typecheck", "tests", "coverage"];
def kinds: ["app", "bundle", "image", "npm", "sdist", "wheel"];
def modes: ["report", "block"];
def member($x; $arr): any($arr[]; . == $x);
def nonempty_str: type == "string" and length > 0;
def sha40: type == "string" and test("^[0-9a-f]{40}$");
def keys_are($want): keys == ($want | sort);
def require($ok; $msg): if $ok then . else error($msg) end;
# The evidence grammar mirrors the producer (github-config scripts/ci-policy.jq), so a edited pin cannot widen it.
def ev_token: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._/+-]*$");
def ev_option: type == "string" and test("^--?[A-Za-z0-9][A-Za-z0-9-]*$");
def ev_name: type == "string" and test("^[a-z][a-z0-9-]*$");
def ident: type == "string" and test("^[a-z0-9]+(-[a-z0-9]+)*$");
def argv_ok: type == "array" and length > 0 and all(.[]; ev_token);
def flags_ok($forms): type == "array" and all(.[]; type == "object" and keys_are(["flag", "form"]) and (.flag | ev_option) and member(.form; $forms));
def bindings: {"routing": ".github/workflows/pr-route.yml", "coverage-gate": ".github/workflows/coverage.yml"};
def input_ok: type == "object" and (keys_are(["name", "require"]) or keys_are(["links", "name", "require"]))
  and (.name | ev_name) and .require == "literal" and ((has("links") | not) or .links == "coverage");
# $c is captured first: bindings is a fixed object, so .purpose must not be evaluated inside it.
def call_ok: . as $c | type == "object" and keys_are(["inputs", "path", "purpose", "refs", "repo"])
  and ($c.purpose | type == "string") and (bindings | has($c.purpose)) and ($c.path == bindings[$c.purpose])
  and ($c.repo | nonempty_str) and ($c.refs | type == "array" and length > 0 and all(.[]; sha40))
  and ($c.inputs | type == "array" and all(.[]; input_ok) and ([.[].name] | length == (unique | length)));

def validate:
  . as $m
  | require(($m | type) == "object"; "manifest must be a JSON object")
  | require(($m | keys_are(["adopted", "evidence", "records", "source_sha", "version"])); "manifest fields are not the v1 set")
  | require(($m.version == 1); "unsupported manifest version")
  | require(($m.source_sha | sha40); "source_sha must be a full commit SHA")
  | require((($m.adopted | type) == "array") and (($m.records | type) == "array"); "adopted and records must be arrays")
  | require(all($m.adopted[]; keys_are(["branch", "mode", "repo"]) and (.repo | nonempty_str) and (.branch | nonempty_str) and member(.mode; modes)); "invalid adoption entry")
  | require(([$m.adopted[] | [.repo, .branch]] | unique | length) == ($m.adopted | length); "duplicate adoption")
  | require(all($m.records[]; keys_are(["approved_reusables", "branch", "builds", "mode", "repo", "roles", "version"])
      and (.version == 2) and (.repo | nonempty_str) and (.branch | nonempty_str) and member(.mode; modes)
      and ((.roles | type) == "array") and all(.roles[]; member(.; roles))
      and ((.builds | type) == "array") and all(.builds[]; type == "string" and (split(":") | length == 2 and member(.[0]; kinds) and (.[1] | test("^[^[:space:]]+$"))))
      and ((.approved_reusables | type) == "array") and all(.approved_reusables[]; keys_are(["path", "refs", "repo"]) and (.repo | nonempty_str) and (.path | nonempty_str) and ((.refs | type) == "array") and all(.refs[]; sha40))); "invalid record")
  | require(all($m.adopted[]; . as $a | ([$m.records[] | select(.repo == $a.repo and .branch == $a.branch)]) as $rs | (($rs | length) == 1) and ($rs[0].mode == $a.mode)); "each adoption needs exactly one record with the same mode")
  | require(all($m.records[]; . as $r | any($m.adopted[]; .repo == $r.repo and .branch == $r.branch)); "record without adoption")
  | require((($m.evidence | keys_are(["builds", "calls", "commands", "profile", "version"])) and ($m.evidence.version == 1) and ($m.evidence.profile == "python")); "unsupported evidence schema")
  | require(all($m.evidence.commands[]; keys_are(["argv_prefix", "required_flags", "role"]) and member(.role; roles) and (.argv_prefix | argv_ok) and (.required_flags | flags_ok(["bare", "valued"]))); "invalid command evidence")
  | require(all($m.evidence.builds[]; keys_are(["argv_prefix", "id", "kind", "required_flags"]) and member(.kind; kinds) and (.id | ident) and (.argv_prefix | argv_ok) and (.required_flags | flags_ok(["id"]) and any(.[]; .form == "id"))); "invalid build evidence")
  | require((($m.evidence.calls | type) == "array") and all($m.evidence.calls[]; call_ok); "invalid call evidence")
  | require(([$m.evidence.calls[].purpose] | length) == ([$m.evidence.calls[].purpose] | unique | length); "duplicate call purpose")
  | require(all($m.evidence.calls[] | select(.purpose == "coverage-gate"); any(.inputs[]; .name == "report-artifacts" and .links == "coverage")); "coverage-gate needs a report-artifacts input linked to coverage")
  | require((any($m.evidence.commands[]; .role == "coverage") | not) or any($m.evidence.calls[]; .purpose == "coverage-gate"); "role coverage requires a coverage-gate call");

# Literal command text: one line, plain tokens, no shell operators, expansions, globs or quoting.
def command_text: sub("\\n$"; "");
def command_ok: test("^[A-Za-z0-9_./=:@+,%-]+( +[A-Za-z0-9_./=:@+,%-]+)*$");
def tokens: [splits(" +")] | map(select(length > 0));
def step_ok:
  ((.run | type) == "string") and (.run | command_text | command_ok) and (.continue_on_error != true)
  and (.if == null) and (.shell == null) and (.working_directory == null) and (.uses == null) and (.with == null);

# Input: a rule. $id is the rule's build id, null for commands (their flags never take an id).
def flag_present($toks; $f; $id):
  if $f.form == "bare" then any($toks[]; . == $f.flag)
  elif $f.form == "valued" then any($toks[]; startswith($f.flag + "=") and length > (($f.flag | length) + 1))
  else any($toks[]; . == $f.flag + "=" + $id) or any(range(0; ($toks | length) - 1); $toks[.] == $f.flag and $toks[. + 1] == $id)
  end;
def rule_matches($toks; $id):
  (.argv_prefix | length) as $n
  | ($toks[0:$n] == .argv_prefix) and all(.required_flags[]; . as $f | flag_present($toks; $f; $id));

# A call proves a job only when its uses names the call's repo and path at a ref that both the call pins and
# the record approves (C2). Input: the job's uses string.
def call_uses($call; $rec):
  [capture("^BehindTheMusicTree/(?<repo>[A-Za-z0-9._-]+)/(?<path>[^@]+)@(?<ref>[0-9a-f]{40})$")?] as $u
  | ($u | length) == 1 and ($u[0] as $c
      | $c.repo == $call.repo and $c.path == $call.path and member($c.ref; $call.refs)
        and any($rec.approved_reusables[]; .repo == $c.repo and .path == $c.path and member($c.ref; .refs)));

def routing_call($m): [$m.evidence.calls[] | select(.purpose == "routing")][0];

# A scope job is an unconditional reusable that the routing call proves (C2). Without a routing call it is false.
def scope_ok($s; $jobs; $m; $rec):
  ($jobs[$s]) as $j
  | (routing_call($m)) as $r
  | $r != null and $j != null and $j.if == null and $j.continue_on_error != true
    and ($j.uses | call_uses($r; $rec));

# Input: job. Only tests may be skipped, and only through a sub-gate: its if must name a scope that the job
# needs and that scope_ok proves. A direct need of CI success has no if.
def routing_ok($role; $jobs; $m; $rec; $scope):
  if .if == null then true
  elif $scope == null or $role != "tests" or ((.if | type) != "string") then false
  else ([.if | capture("^needs[.](?<scope>[A-Za-z0-9_-]+)[.]outputs[.]applicable == 'true'$")?]) as $c
    | ($c | length) == 1 and ($c[0].scope == $scope) and member($scope; .needs) and scope_ok($scope; $jobs; $m; $rec)
  end;

def job_ok($role; $jobs; $m; $rec; $scope):
  (.continue_on_error != true) and .run_defaults_ok and (.dynamic_strategy | not) and (.strategy_matrix | not) and (.uses == null)
  and routing_ok($role; $jobs; $m; $rec; $scope);

# The program of the sub-gate, after `jq -e --arg scope <id>`, copied from github-config check-required-gates.sh.
def scoped_gate_tail: " '.[$scope] as $s | del(.[$scope]) as $rest | $s.result == \"success\" and ($rest | length) > 0 and (if $s.outputs.applicable == \"true\" then all($rest[]; .result == \"success\") elif $s.outputs.applicable == \"false\" then all($rest[]; .result == \"skipped\") else false end)' <<<\"$NEEDS\"";

# Input: step. A literal gate step as github-config gate_run accepts it: unconditional or always(), not
# continue-on-error, bash or the default shell, NEEDS set to the tojson of the job's needs, and run exactly $program.
def gate_step($program):
  (.if == null or .if == "always()") and (.continue_on_error != true) and (.shell == null or .shell == "bash")
  and ((.env.NEEDS | type) == "string") and ((.env.NEEDS | gsub("\\s"; "") | ascii_downcase) == "${{tojson(needs)}}")
  and ((.run | type) == "string") and ((.run | gsub("^\\s+|\\s+$"; "")) == $program);

# Input: a direct need of CI success. A sub-gate is always(), named Tests success, with one scope need that
# scope_ok proves, and a literal run that checks that scope (C5). Returns {scope, members} or null.
def subgate($jobs; $m; $rec):
  . as $id
  | ($jobs[$id]) as $j
  | if $j == null or $j.name != "Tests success" or $j.if != "always()" or $j.continue_on_error == true then null
    else ([$j.needs[] | select(scope_ok(.; $jobs; $m; $rec))]) as $scopes
      | if ($scopes | length) != 1 then null
        else $scopes[0] as $s
          | if $j.run_defaults_ok and any($j.steps[]; gate_step("jq -e --arg scope \($s)" + scoped_gate_tail))
            then {scope: $s, members: ($j.needs - [$s])}
            else null end
        end
    end;

# Input: gate. Direct needs of CI success first, then the members of each sub-gate they reach.
def candidates($jobs; $m; $rec):
  [.needs[] | {id: ., scope: null}]
  + [.needs[] as $n | ($n | subgate($jobs; $m; $rec)) as $g | select($g != null) | $g.members[] | {id: ., scope: $g.scope}];

# The single job named CI success must be always(), must not be continue-on-error and must check that every need succeeded.
def gate($jobs):
  [$jobs | to_entries[] | select(.value.name == "CI success") | .key] as $ids
  | if ($ids | length) > 1 then error("more than one job is named CI success")
    elif ($ids | length) == 0 then {missing: "no job named CI success in .github/workflows/ci.yml"}
    else ($ids[0]) as $id
      | $jobs[$id] as $j
      | if $j.if != "always()" then {missing: "CI success must be if: always()"}
        elif $j.continue_on_error == true then {missing: "CI success is continue-on-error"}
        elif ($j.run_defaults_ok | not) then {missing: "CI success runs with defaults.run that change the shell or working directory"}
        elif ([$j.steps[] | select(gate_step("jq -e 'all(.[]; .result == \"success\")' <<<\"$NEEDS\""))] | length) == 0
          then {missing: "CI success does not check that every need succeeded"}
        else {id: $id, needs: $j.needs} end
    end;

# Input: step. A literal step that runs one of $rules.
def collect_step($rules):
  step_ok and ((.run | command_text | tokens) as $t | any($rules[]; rule_matches($t; .id)));

# The first candidate with an unconditional, literal step that runs one of $rules.
def proof($cands; $jobs; $role; $rules; $m; $rec):
  [$cands[] as $c
   | $jobs[$c.id] as $j
   | select($j != null and ($j | job_ok($role; $jobs; $m; $rec; $c.scope)) and any($j.steps[]; collect_step($rules)))
   | $c.id] | .[0];

# Input: an artifact name. A pattern is either exact, or a non-empty prefix followed by one trailing *.
def artifact_matches($p):
  if ($p | endswith("*")) then startswith($p | sub("[*]$"; "")) else . == $p end;

# Input: step. An upload the coverage gate can rely on: unconditional, not continue-on-error, literal name.
def upload_step($p):
  ((.uses // "") | startswith("actions/upload-artifact@")) and (.if == null or .if == "always()")
  and (.continue_on_error != true) and ((.with.name | type) == "string")
  and (.with.name | contains("${{") | not) and (.with.name | artifact_matches($p));

# Input: id of a need of the coverage gate. A collection job is a direct need of CI success, unconditional,
# with a literal coverage step and an upload matching the pattern after that step.
def collected($jobs; $direct; $rules; $m; $rec; $p):
  . as $id
  | ($jobs[$id]) as $j
  | if $j == null or (member($id; $direct) | not) or ($j | job_ok("coverage"; $jobs; $m; $rec; null) | not) then false
    else ([$j.steps | to_entries[] | select(.value | collect_step($rules)) | .key][0]) as $c
      | $c != null and any($j.steps | to_entries[]; .key > $c and (.value | upload_step($p)))
    end;

# Input: gate. Coverage needs an unconditional approved coverage-gate that CI success needs directly, a
# collection job that this gate needs, and a report-artifacts pattern that the collection job uploads (C2 to C4).
def coverage_gate_row($gate; $jobs; $m; $rec; $rules; $call):
  ($gate.needs | map({id: ., scope: null})) as $direct
  | if proof($direct; $jobs; "coverage"; $rules; $m; $rec) == null
    then ["unmet", "coverage", "no literal coverage command in a job that CI success needs"]
    else ([$gate.needs[] | select($jobs[.] | . != null and .if == null and .continue_on_error != true and (.uses | call_uses($call; $rec)))][0]) as $g
      | if $g == null then ["unmet", "coverage", "no approved coverage-gate call in a job that CI success needs"]
        else ($jobs[$g].with // {}) as $with
          | ([$call.inputs[] | .name as $n | select(($with[$n] | type) != "string" or ($with[$n] | contains("${{"))) | $n][0]) as $bad
          | if $bad != null then ["unmet", "coverage", "coverage-gate input \($bad) is not a literal"]
            elif ($with["report-artifacts"] | test("^[A-Za-z0-9._-]+[*]?$") | not) then ["analysis", "coverage", "unsupported report-artifacts pattern"]
            else ([$jobs[$g].needs[] | select(collected($jobs; $gate.needs; $rules; $m; $rec; $with["report-artifacts"]))][0]) as $j
              | if $j == null then ["unmet", "coverage", "coverage-gate report-artifacts does not match an artifact uploaded by a coverage job it needs"]
                else ["met", "coverage", "jobs \($j), \($g) in .github/workflows/ci.yml"] end
            end
        end
    end;

def coverage_row($gate; $jobs; $m; $rec):
  ($m.evidence.commands | map(select(.role == "coverage"))) as $rules
  | ([$m.evidence.calls[] | select(.purpose == "coverage-gate")][0]) as $call
  | if ($rules | length) == 0 then ["analysis", "coverage", "no evidence rule for role coverage"]
    elif ($gate | has("missing")) then ["unmet", "coverage", $gate.missing]
    else coverage_gate_row($gate; $jobs; $m; $rec; $rules; $call)
    end;

def evaluate($in; $m; $rec):
  ((($in.graph // {}).jobs) // {}) as $jobs
  | [$jobs | to_entries[] | select((.value.uses | type) == "string" and (.value.uses | contains("${{"))) | .key] as $dyn
  | if ($dyn | length) > 0 then error("job \($dyn[0]) calls a dynamic reusable workflow")
    else gate($jobs) as $gate
    | [ ($rec.roles | unique | .[]) as $role
        | ($m.evidence.commands | map(select(.role == $role))) as $rules
        | if $role == "coverage" then coverage_row($gate; $jobs; $m; $rec)
          elif ($rules | length) == 0 then ["analysis", $role, "no evidence rule for role \($role)"]
          elif ($gate | has("missing")) then ["unmet", $role, $gate.missing]
          else ($gate | proof(candidates($jobs; $m; $rec); $jobs; $role; $rules; $m; $rec)) as $id
            | if $id == null then ["unmet", $role, "no literal \($role) command in a job that CI success needs"]
              else ["met", $role, "job \($id) in .github/workflows/ci.yml"] end
          end ]
      + [ ($rec.builds | unique | .[]) as $b
        | ($b | split(":")) as $kv
        | ($m.evidence.builds | map(select(.kind == $kv[0] and .id == $kv[1]))) as $rules
        | if ($rules | length) == 0 then ["analysis", $b, "no evidence rule for build \($b)"]
          elif ($gate | has("missing")) then ["unmet", $b, $gate.missing]
          else ($gate | proof(candidates($jobs; $m; $rec); $jobs; "build"; $rules; $m; $rec)) as $id
            | if $id == null then ["unmet", $b, "no literal packaging command in a job that CI success needs"]
              else ["met", $b, "job \($id) in .github/workflows/ci.yml"] end
          end ]
    end;

. as $in
| (try ($in.manifest | validate | true) catch .) as $valid
| if $valid != true then [["policy", "-", $valid]]
  else $in.manifest as $m
    | [$m.adopted[] | select(.repo == $in.repo and .branch == $in.branch)] as $a
    | if ($a | length) == 0 then [["off", "-", "\($in.repo)@\($in.branch) is not adopted"]]
      else $a[0] as $ad
        | ($m.records[] | select(.repo == $ad.repo and .branch == $ad.branch)) as $rec
        | [["mode", $ad.mode, "-"]] + (
            if ($in | has("graph") | not) then [["pending", "-", "-"]]
            elif $in.graph_error != null then [["analysis", "-", $in.graph_error]]
            else (try evaluate($in; $m; $rec) catch [["analysis", "-", .]]) end)
      end
  end
| .[] | join("\t")
