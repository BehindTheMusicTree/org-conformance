# Org Conformance

Single implementation of the BehindTheMusicTree conformance rules, run in every repository by an organization ruleset. Follow [CONTRIBUTING.md](CONTRIBUTING.md). Every change reaches all repositories once the ruleset pins its release.

Run `actionlint` for workflow changes, `shellcheck ./*.sh checks/*.sh tests/*.sh` and the scripts in `tests/`. This repository is public: exemption reasons must not disclose anything private about a repository. release-please owns `VERSION` and `CHANGELOG.md`; do not edit them by hand.

Validate a change locally with the fixture tests and `--repo`/`--local`; leave org-wide runs (`--org`, a full `apply.sh --check` in github-config) to the `enforce` workflow.

Refresh `checks/public-obligations.json` and `rules.json` `policy` only with `./refresh-public-obligations.sh <clean github-config checkout on origin/main>`, with `GITHUB_API_URL=https://api.github.com` in the environment, then open the PR with create-pr-and-fix-ci (deep review); never edit either by hand. CI's `check-public-obligations.sh` replaces human review.
