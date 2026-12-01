# Rulesets

Four payloads, one per ruleset applied to this repository:

| File | Ruleset | Target |
|---|---|---|
| `main-protection.json` | **`main-protection`** | branch — the default branch |
| `main-history-protection.json` | **`main-history-protection`** | branch — the default branch |
| `tag-protection.json` | **`tag-protection`** | tag — `~ALL` |
| `version-tag-protection.json` | **`version-tag-protection`** | tag — `v*` |

They are committed because a ruleset is applied state that lives only on GitHub:
it vanishes silently on repository recreate, rename or fork, and nothing in a
clone reveals it is gone. `tag-protection` spent time enforced with no committed
payload — active on the server, invisible here, and impossible to verify from a
checkout, which is the same hole in the other direction.

**The file is the source of truth. Apply it; do not hand-configure.** A payload
describing protection that was set by hand and never matched it is the failure these
exist to prevent. For the same reason a payload records what is *applied*, not what
would be better: change the file and apply it, in that order, or the two disagree.
`main-protection.json` writes out every parameter of its `pull_request` rule, those at
their defaults included, so a read-back can be compared with it whole.

```bash
# create
gh api repos/<org>/<repo>/rulesets --method POST --input .github/rulesets/main-protection.json

# update an existing one
gh api repos/<org>/<repo>/rulesets/<id> --method PUT --input .github/rulesets/main-protection.json

# list what is applied, to check either file against reality
gh api repos/<org>/<repo>/rulesets --jq '.[] | .id, .name, .target'
```

Read back what is enforced from the **rules** endpoint. The legacy
branch-protection API reports `enforcement_level: off` even where a ruleset is
demonstrably active, which is a good way to conclude protection is missing when it
is not:

```bash
gh api repos/<org>/<repo>/rules/branches/main
```

## Things that will catch you

**A required context is a job name, and renaming a job is a protection change.**
Rename one without updating this file and the ruleset waits forever on a context
nothing will ever report — indistinguishable from one merely pending, so the
branch wedges with no visible cause. The `json` check asserts every context here
resolves to a job in a workflow, so a typo fails the pull request that introduced
it rather than the branch afterwards.

**Each context is pinned to GitHub Actions** (`integration_id` 15368, the Actions app).
A required context is satisfied by any check or commit status with that name, so without
the pin anything that can post a status to a commit could post `test-core: success` and
satisfy it. Pinned, only a check run that GitHub Actions created counts.

**A job that cannot report on a pull request must never be required.** `history`
in `commit-convention.yml` runs only on pushes, which is why it is deliberately
absent from the payload.

**Apply only after every context has reported at least once.** A context that has
never run cannot be distinguished from one that is pending.

**`strict_required_status_checks_policy` is on.** A pull request must be up to date
with `main` before it merges, so the combination of two changes is tested before it lands
rather than after. With one pull request open at a time this costs nothing; with several,
each merge sends the others back to update and re-run.

**`code_scanning` gates on CodeQL, and CodeQL has to keep answering.** A pull
request cannot merge while CodeQL reports an alert at `error`, or a security alert
at `medium` or above — an alert anybody may leave open becomes one nothing merges
past. Medium is where CodeQL rates a script injection in a workflow, so a gate at `high`
would merge one; CodeQL runs its extended query suite, which is the one that finds them. It also cannot merge while CodeQL's analysis is still running, or if CodeQL
is not configured on the repository at all: switching off code scanning's default
setup wedges every pull request, loudly, until this rule is relaxed. The tool name
must match what CodeQL reports as, which is `CodeQL`.

**`pull_request` requires zero approving reviews, deliberately.** GitHub does not
allow approving your own pull request, so any non-zero count deadlocks a
single-owner repository outright. Do not "fix" this.

**`bypass_actors` holds one entry: the release App, by its APP ID** — the number,
not the `Iv23li...` Client ID that goes in the workflow's secret. **Install the App
on the repository before applying**, or the whole `PUT` fails with a 422:
*"Invalid bypass actor"*. GitHub will not accept an actor it cannot resolve, so a
placeholder `actor_id` — `0`, say — makes the whole payload un-appliable rather than
merely inert.

**`bypass_mode: always` bypasses every rule in the ruleset, not just the
pull-request one**, which is why the default branch has two. `main-protection` carries
the pull-request, status-check and code-scanning rules, with the App's bypass.
`main-history-protection` carries the rules no write may break, `deletion`,
`non_fast_forward` and `required_linear_history`, and lists no bypass actor, so the App
can skip review but cannot force-push or delete `main`. Rulesets compose: every write
answers to both, the release's included, and a release moves `main` by a fast-forward
to a commit GitHub constructed, which the history rules admit.

The exemption belongs to the **actor**, not to `release.yml`: anything that can
mint the App's token can push to `main` unreviewed. That is why
`RELEASE_APP_CLIENT_ID` and `RELEASE_APP_PRIVATE_KEY` live on the `release`
environment — limited to `main` — rather than repository-wide. The environment has no
required reviewer while one person maintains the repository; add one when a contributor
holds write access.

To push by hand instead, set `enforcement` to `disabled` first — a deliberate,
visible act rather than a standing exemption.

## `tag-protection.json`

`deletion` + `non_fast_forward` + `update` on every tag, with **no bypass actors** —
the release App is exempt from `main-protection` only. It does not need an
exemption here, because none of the three blocks *creating* a tag, which is all a
release does.

**`update` is the rule that makes tags immutable.** `deletion` and
`non_fast_forward` read as complete tag protection and are not: advancing a tag to
a descendant commit is a fast-forward, so neither objects. `update` refuses any
move of a ref that already exists while still admitting one that does not, so a
tag is create-once — the first push of a name is accepted and every later push of
that name is refused, whether the tag is annotated or lightweight.

**No bypass actor, and that is the guarantee rather than a detail.** A bypass
reaches every rule in a ruleset, so an actor listed here would be past `update`
and `deletion` as readily as anything else.

One version number naming two different sets of bits is the failure this prevents,
and it matters most where something downstream builds from a tag — here, the
PowerShell Gallery publish, which is one-way: a published version can be unlisted
but never deleted.

## `version-tag-protection.json`

`creation` on `v*` tags, with **the release App as its one bypass actor**. `update`
admits the first push of a name, so without this anyone with write access could create
`v1.0.0` on any commit, and it would read as a release. With it, a `v` tag exists only
where the App created one, which is to say only where `release.yml` published and recorded
a version. The App needs the bypass here for the same reason it is listed in
`main-protection`: creating the tag is part of recording a release.
