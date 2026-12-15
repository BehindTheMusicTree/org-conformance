# Normalizes one workflow file for the structural checks (#22) and the obligation checks (#23).
# Input: `yq -o=json 'explode(.)'` of the file; $file names it. Only structure is kept and expressions
# stay raw strings: nothing here evaluates or runs them. Absent keys are null and `false` is kept, so
# an `if: false` never reads as unconditional. Malformed structure is an error, never silently dropped.
def field($k): if type == "object" and has($k) then .[$k] else null end;
def sequence($what): if . == null then [] elif type == "array" then . else error("\($what) must be a sequence") end;
def mapping($what): if . == null then {} elif type == "object" then . else error("\($what) must be a mapping") end;

def norm_step($job; $i):
  if type != "object" then error("step \($i) of job \($job) must be a mapping") else
  {name: field("name"), run: field("run"), uses: field("uses"), with: field("with"),
   if: field("if"), continue_on_error: field("continue-on-error"), shell: field("shell"),
   env: (field("env") | if . == null or type == "object" then . else error("env of step \($i) of job \($job) must be a mapping") end)}
  end;

def norm_job($id):
  if type != "object" then error("job \($id) must be a mapping") else
  (field("steps") | sequence("steps of job \($id)")) as $steps
  | {name: field("name"),
     needs: (field("needs") | if type == "string" then [.] else sequence("needs of job \($id)") end
             | if all(type == "string") then . else error("needs of job \($id) must be job names") end),
     if: field("if"), continue_on_error: field("continue-on-error"), uses: field("uses"), with: field("with"),
     dynamic_strategy: ((field("strategy") | tojson) | contains("${{")),
     strategy_matrix: ((field("strategy") | mapping("strategy")) | has("matrix")),
     steps: [range(0; $steps | length) as $i | $steps[$i] | norm_step($id; $i)]}
  end;

(if . == null or type == "object" then . else error("workflow must be a mapping") end)
| {file: $file,
   jobs: (field("jobs") | mapping("jobs") | to_entries
          | map(.key as $k | {key: $k, value: (.value | norm_job($k))}) | from_entries)}
