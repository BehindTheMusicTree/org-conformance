def nonblank: type == "string" and test("\\S");
def entry:
  type == "object" and keys == ["job","max","reason","workflow"]
  and (.workflow | nonblank and test("^[^/]+\\.ya?ml$"))
  and (.job | nonblank) and (.reason | nonblank)
  and (.max | type == "number" and floor == . and . > 120);

if length != 1 or (.[0] | type) != "object" then "expected one configuration object"
else .[0] |
  ((keys - ["concurrency","timeouts"])[] | "unknown section: \(.)"),
  (if (.timeouts | type != "object" or keys != ["exemptions"]) or
      (.timeouts.exemptions | type != "object") then "expected timeouts.exemptions keyed by repository"
   else .timeouts.exemptions | to_entries[] | .key as $repo | .value |
     if type != "array" then "\($repo): expected an exemption array"
     else (.[] | select(entry | not) | "\($repo): invalid timeout exemption: \(tojson)"),
          (map(select(type == "object")) | group_by([.workflow,.job])[] | select(length > 1)
           | "\($repo): duplicate exemption for \(.[0].workflow)/\(.[0].job)")
     end
   end)
end
