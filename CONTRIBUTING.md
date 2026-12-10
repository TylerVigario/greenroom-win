# Contributing

## The rules that are enforced

**`main` rejects direct pushes for everyone, including admins.** Branch, commit, push,
open a pull request.

The **pull request title becomes the commit message on `main`**, because merges are
squashes — so write the title as a conventional commit. The body is a free-form record
and is never linted.

Both are checked by CI rather than trusted: `pr-title` lints the title exactly as
`cog verify` would, and the branch cannot merge until every required check reports.

**Set up once with `just setup`.** It installs the modules the checks run, at the exact
versions in `ci/toolchain.psd1`, and cocogitto into `.tools/`, and points git at
`.githooks`. From then on a `pre-push` hook runs every required check that needs no
server (the gate, the 5.1 test phase and the package) before anything leaves the
machine, and a `commit-msg` hook holds each commit message to the same convention as the
title. A `fixup!` or `squash!` commit passes, since a rebase folds it into the commit it
names.

**A change to a workflow carries its lockfile.** `.github/workflows/actions.lock` records
the commit every action reference resolves to. After adding a workflow or changing any
`uses:`, run `gh actions-lock` (the `github/gh-actions-lock` extension) and commit the
result with the change; the `actions-lock` check fails a pull request whose lockfile is out
of step.

## Working from source

For working *on* greenroom rather than using it — a local folder as a repository, no
gallery and no network. These are PSResourceGet cmdlets, so run them **under pwsh 7**;
stock Windows PowerShell 5.1 has PowerShellGet only and does not have them.

```powershell
git clone https://github.com/TylerVigario/greenroom-win
cd greenroom-win
Get-ChildItem -Recurse | Unblock-File   # if it arrived as an archive
Register-PSResourceRepository -Name greenroom-local -Uri (Resolve-Path .) -Trusted
Publish-PSResource -Path .\Greenroom -Repository greenroom-local
Install-PSResource -Name Greenroom -Repository greenroom-local -Scope CurrentUser
```

Or copy it onto the module path, which is all the above amounts to and works on either
edition — drop the line you do not need:

```powershell
$v = (Import-PowerShellDataFile .\Greenroom\Greenroom.psd1).ModuleVersion
Copy-Item .\Greenroom "$HOME\Documents\PowerShell\Modules\Greenroom\$v" -Recurse          # pwsh 7
Copy-Item .\Greenroom "$HOME\Documents\WindowsPowerShell\Modules\Greenroom\$v" -Recurse   # 5.1
```

Installing a new version does not move a running instance onto it — see
[Upgrading the module](docs/provisioning.md#upgrading-the-module), which applies to a
source install exactly as it does to a gallery one.

## The gate

```powershell
just check          # everything CI enforces: manifest, parse, json, analyze, test
just test           # one phase
just package        # the package a release would publish, packed the same way
pwsh ./ci/check.ps1 # the same thing without just
```

CI runs the same phases out of the same file, one job each, and `just check` runs each
phase in its own process the same way, so a green local run and a green pull request mean
the same thing. **The gate needs nothing but pwsh and the modules `ci/toolchain.psd1`
names, at exactly those versions** — a newer analyzer or test runner would be a different
gate from the one CI runs. A phase whose module is missing says which version to install.
It needs no network once they are installed, which matters precisely when something is
already broken.

Tests run on **both editions** in CI: `test-core` under pwsh 7 and `test-desktop` under
Windows PowerShell 5.1. A local run only proves the edition you ran it on.

Two things a local green does not prove, and both have bitten this repository:

- **Host dependencies.** A test that reaches a real `claude.exe`, a registered scheduled
  task, or an installed module path passes on a development machine and fails on a bare
  runner. Mock at the boundary the code actually calls.
- **The other edition.** `System.Text.Json` and `-AsHashtable` do not exist on 5.1;
  `JavaScriptSerializer` does not exist on 7.

```powershell
Invoke-Pester ./tests
Invoke-ScriptAnalyzer -Path ./Greenroom -Recurse -Severity Error,Warning
```

The analyzer runs with **no settings file and no exclusions**. Where a rule genuinely does
not apply — the `lParam` that Win32's `EnumWindowsProc` delegate requires and the callback
ignores — it is suppressed at that function with the reason, so a real finding elsewhere
still fails.

## Repository layout

```
Greenroom/
  Greenroom.psd1                manifest — ModuleVersion is the only version slot
  Greenroom.psm1                loads Private then Public, exports only Public
  Greenroom.format.ps1xml       the table view for Greenroom.Instance
  Public/                       one file per exported command
  Private/                      helpers, unreachable from outside the module
  Assets/                       watchdog, launcher, vbs entry point, settings template
assets/                         package icon (repository only, not shipped in the module)
ci/check.ps1                    the gate
ci/toolchain.psd1               the exact version of each module the checks and release run, and of cog
ci/pack.ps1                     the package, packed deterministically; run by CI and the release
ci/setup.ps1, ci/hooks.ps1      `just setup`, and what the git hooks in .githooks run
ci/set-manifest-version.ps1     release hook: version + that version's release notes
tests/                          Pester
docs/                           provisioning, gotchas, troubleshooting
.github/rulesets/               the ruleset payloads, applied from the tree
CHANGELOG.md
```

`Public/` versus `Private/` is the API boundary: `Get-Command -Module Greenroom` shows
exactly the supported surface and nothing else.

## Reporting an error from a command

**The module runs under `$ErrorActionPreference = 'Stop'`**, set in `Greenroom.psm1` and
inherited by every function in it. That is deliberate: a cmdlet that fails inside the
module throws rather than being stepped over. It also means **a bare `Write-Error` is
terminating** — so in a command that loops over instances, or takes them from the
pipeline, the `continue` after it never runs and the first instance it cannot act on
ends the whole command.

So an error that ends one item of a command's work goes through **`Write-CommandError`**:

```powershell
Write-CommandError -Cmdlet $PSCmdlet -ErrorId 'SessionDidNotStart' -Category OperationTimeout `
    -TargetObject $n -Message "'$n' did not come up within $TimeoutSeconds s."
continue
```

It behaves as a cmdlet's error does: the command carries on by default, and it stops if
the caller passed `-ErrorAction Stop` or has a preference of `Stop`. It names the command
the operator typed, and the id becomes `SessionDidNotStart,<command>`. A private helper
that reports for a command takes that command's `$PSCmdlet` as `-Cmdlet` and passes it on.

Neither shortcut works. `Write-Error -ErrorAction Continue` carries on even when the
caller asked to stop, and `$PSCmdlet.WriteError()` alone throws, because the runtime
reads the preference from the scope that calls it. `tests/CommandErrors.Tests.ps1` pins
all of this — and calls each command **without** `-ErrorAction`, because passing
`-ErrorAction SilentlyContinue` in a test is, on its own, enough to make the bug pass.

**A test of the default sets `$ErrorActionPreference = 'Continue'` itself.** The command
honours its caller's preference, and `ci/check.ps1` runs Pester under `Stop`, so a test
that leaves the preference alone tests a different default under the gate than under a
bare `Invoke-Pester`.

A `throw` is still right for a refusal that should end the command outright — a bad
parameter, or an install that would write a half-built instance.

The changelog records what a release contains. Iterations live in `git log` and the pull
request record — the repository is the diff.

## Releases

Releases are automated and run from `main` only, publication first and the record after.
`cog bump` writes the version and that version's release notes into the manifest,
updates the changelog, and commits and tags on the runner. GitHub then constructs and
signs that same commit through its API, proven identical to the runner's before anything
ships. The module is published to the PowerShell Gallery; only then is that commit tagged,
the GitHub Release created, and `main` moved to it. A publish that fails leaves nothing
recorded. A run that fails after publishing is finished by the next run, once it has
checked that the tag names the release's own commit and that `main` is still that commit's
parent; if `main` has moved on, the bump is landed by hand.

A release is dispatched with `bump` (`auto` lets the commits decide; `patch`, `minor` or
`major` names the step) and `dry-run`. Before 1.0 a breaking change moves the minor, so
leaving 0.x is `bump: major`.

Do not tag or release by hand. See the header of
[`.github/workflows/release.yml`](.github/workflows/release.yml) for the setup it depends
on and why each piece is there.
