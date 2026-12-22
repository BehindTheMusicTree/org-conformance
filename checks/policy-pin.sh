# shellcheck shell=bash
# Sourced by the policy checks. A manifest is trusted only when its digest and source SHA match the policy pin in
# rules.json, so a snapshot changes only together with its pin. Nothing here reads the target repository.

# verify_policy_pin <rules.json> <manifest>: returns 0, or prints the reason on stdout and returns 1.
verify_policy_pin() {
  local rules=$1 manifest=$2 pin_sha pin_digest digest source
  pin_sha=$(jq -er '.policy.source_sha' "$rules" 2>/dev/null) || { echo "rules.json has no policy.source_sha pin"; return 1; }
  pin_digest=$(jq -er '.policy.sha256' "$rules" 2>/dev/null) || { echo "rules.json has no policy.sha256 pin"; return 1; }
  [[ $pin_sha =~ ^[0-9a-f]{40}$ && $pin_digest =~ ^[0-9a-f]{64}$ ]] || { echo "rules.json policy pin is malformed"; return 1; }
  digest=$(shasum -a 256 "$manifest") || { echo "cannot hash $manifest"; return 1; }
  [[ ${digest%% *} == "$pin_digest" ]] || { echo "manifest digest does not match rules.json policy.sha256"; return 1; }
  source=$(jq -r 'if type == "object" then .source_sha // "" else "" end' "$manifest" 2>/dev/null) || { echo "manifest is not JSON"; return 1; }
  [[ $source == "$pin_sha" ]] || { echo "manifest source_sha does not match rules.json policy.source_sha"; return 1; }
}
