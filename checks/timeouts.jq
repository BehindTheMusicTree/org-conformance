def over_default: .kind == "!!int" and .limit > 120;
. as $jobs | ($config[0].timeouts.exemptions[$repo] // []) as $entries |
(INDEX($entries[]; [.workflow,.job] | tojson)) as $ex |
($jobs[] | (.file + "/" + .job) as $id |
  if .runner then
    ($ex[[.file,.job] | tojson].max // 120) as $max |
    if .kind != "!!int" or .limit < 1 or .limit > $max
    then "\($id): expected literal timeout-minutes in 1..\($max), found \(.limit | tojson)" else empty end
  elif .uses | type == "string" then
    if (.uses | startswith("./.github/workflows/") or (ascii_downcase | startswith(($org | ascii_downcase) + "/")))
    then empty else "\($id): external reusable workflow \(.uses)" end
  else empty end),
($entries[] | . as $e |
  select(any($jobs[]; .file == $e.workflow and .job == $e.job and .runner and over_default) | not) |
  "\(.workflow)/\(.job): stale timeout exemption")
