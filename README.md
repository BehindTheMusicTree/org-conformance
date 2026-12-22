# org-conformance

Organization-wide conformance checks of [BehindTheMusicTree](https://github.com/BehindTheMusicTree), run by an organization ruleset (`workflows` rule). Repositories add no caller workflow.

## Checks

[`.github/workflows/org-conformance.yml`](.github/workflows/org-conformance.yml) runs on pull requests and merge groups. Its single job, `org-conformance`, reports four findings (all run even when one fails). Scripts, rules and exemptions are read at the workflow's own commit (`job.workflow_sha`), so the release pinned by the ruleset selects them.

### Agent instructions

[`check-agent-files.sh`](check-agent-files.sh). The root `AGENTS.md` is the only instruction source. Only the files tracked by git are read, so ignored worktrees under `.claude/worktrees` are not reported. The check fails when:

- the root `AGENTS.md` is not a tracked regular file (a link is rejected);
- a tracked file, at any depth, is named `CLAUDE.md` or `GEMINI.md`, or is under `.claude/`;
- a tracked file, at any depth, is a Copilot, Cursor, Windsurf or Cline instruction file: `.github/copilot-instructions.md`, `.github/instructions/`, `.cursorrules`, `.cursor/rules/`, `.windsurfrules`, `.windsurf/rules/`, `.clinerules` (file or directory).

The content of `AGENTS.md`, `.agents/rules/` and `.agents/skills/` is not validated. To check a checkout: `./check-agent-files.sh --local <dir> --repo <name>`.

### Workflow concurrency

[`check-concurrency.sh`](check-concurrency.sh). Every workflow triggered by `push` or `pull_request` declares workflow-level `concurrency` in one of three forms, where `<stem>` is the workflow file name without `.yml`/`.yaml`:

| Form | `group` | `cancel-in-progress` | Applies to |
| --- | --- | --- | --- |
| CI | `<stem>-${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) \|\| github.ref }}` | `${{ github.event_name == 'pull_request' }}` | default |
| Event | `<stem>-${{ github.sha }}` | `false` | workflows in which any job calls a `release_workflows` entry of `rules.json` (the other jobs share its per-commit group); `event` exemptions |
| Queue | `<stem>-${{ github.ref }}` | `false` | `queue` exemptions |

A workflow of the Event form that declares a `release-commit` input under `workflow_dispatch` (recovery of a release push that produced no run) uses `<stem>-${{ inputs.release-commit || github.sha }}` instead; the plain `<stem>-${{ github.sha }}` stays accepted. The group is keyed on the replayed commit, so a dispatch cannot replace the pending push run of the head of `main`.

The Event form requires a `push` trigger that names exactly one branch or tag pattern (no `branches-ignore`/`tags-ignore`, no unfiltered push). Two refs would let the same commit land in one group from two pushes, and a pending run on one ref would be replaced by the other.

The CI group uses the PR number for every pull request event, including `closed`, and the full ref for pushes.

Deploy and publication workflows without a `pull_request` trigger use the CI form: for push runs it resolves to `<stem>-${{ github.ref }}` without cancellation, so runs of a ref are serialized and never cancelled.

A workflow triggered only by `workflow_call` must not declare workflow-level concurrency: its callers do.

### Shared issue forms

[`check-issue-forms.sh`](check-issue-forms.sh). GitHub replaces the whole organization default folder when a repository has a valid local template or `config.yml` in `.github/ISSUE_TEMPLATE`, so any repository other than `.github` fails on a file there, in `ISSUE_TEMPLATE/` or `docs/ISSUE_TEMPLATE/`, or on `ISSUE_TEMPLATE.md` (root, `docs/` or `.github/`). The `.github` repository must instead keep `bug-report.yml` (type `Bug`, label `needs-triage`), `feature-request.yml` (`Feature`, `needs-triage`), `tracking-issue.yml` (`Task`, `tracking`), `follow-up-action.yml` (`Task`, `follow-up`) as valid single-document YAML forms, and a `config.yml` with `blank_issues_enabled: true`.

## Exemptions

Exemptions from the CI concurrency form are central, in [`exemptions.json`](exemptions.json), keyed by repository name. A repository cannot exempt itself: add or remove an entry with a pull request here.

```json
{
  "concurrency": {
    "exemptions": {
      "some-repository": [
        { "workflow": "ruleset-check.yml", "form": "queue", "reason": "Pull request runs must not be cancelled." }
      ]
    }
  }
}
```

Unknown keys, a missing `reason` or `form`, duplicates and stale entries (missing workflow, no `push`/`pull_request` trigger, already a release caller) are violations. A stale entry is reported on the repository's own check; `--org` also reports entries of unknown or archived repositories.

## Command line

```bash
./check-concurrency.sh --local <checkout> --repo <name>   # one checkout
./check-concurrency.sh --snapshot <dir>                   # default branch of every repository of a snapshot
./check-concurrency.sh --org                              # fetch a snapshot of the organization, then --snapshot
./check-concurrency.sh --config-only                      # validate rules.json and exemptions.json
./check-issue-forms.sh --local <checkout> --repo <name>
```

`RULES_FILE` and `EXEMPTIONS_FILE` default to the files next to the script.

### Workflow snapshot

`./fetch-workflows.sh --out <dir> [--branch <name>]...` reads the workflows of every non-archived
repository of `ORG` through GraphQL (one point for the whole organization, no REST call) and writes:

- `meta.json`: the organization and the requested `--branch` values;
- `repos.tsv`: `<repo>\t<default branch>`, sorted (the branch is empty for an empty repository);
- `<repo>@<branch>/.github/workflows/<file>`: the default branch and each `--branch` the repository has;
- `callees/<owner>/<repo>/<ref @uri>/<path>`: the external reusable workflows they call.

`<dir>` must be absent or empty. A truncated or binary workflow, a GraphQL error or an unreadable
reusable workflow exits 2. `--org` of `check-concurrency.sh` and `check-timeouts.sh` is
`fetch-workflows.sh` followed by `--snapshot`; fetch once and pass `--snapshot` to run several audits on
the same data.

### Workflow timeout report

Run `./check-timeouts.sh --local <checkout> --repo <name>` to check every job with
`runs-on` for a literal integer `timeout-minutes` from 1 through 120. Calls to
local or organization-owned reusable workflows are checked in the repository
that owns the called workflow. Calls outside the organization are reported.

A longer runner job needs a central entry in `timeouts.exemptions` in
`exemptions.json`, keyed by repository name. Each array entry has the form
`{"workflow":"ci.yml","job":"build","max":180,"reason":"Full rebuild"}`.
The check reports duplicate entries, entries with a blank reason, missing
jobs and exemptions for jobs that no longer need a higher limit.

Use `--config-only` to validate the timeout configuration. Use `--org` with a
GitHub CLI token that can read every repository to scan the default branches
of visible, non-archived repositories, or `--snapshot <dir>` to scan a snapshot
written by `fetch-workflows.sh`. A completed organization report exits
zero even with findings. Local findings or invalid exemption entries exit 1.
Usage and operational errors exit 2. The ruleset workflow runs
`check-timeouts.sh --local` on each repository's checkout.
