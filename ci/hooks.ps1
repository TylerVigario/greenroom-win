# What the git hooks in .githooks run. `just setup` points git at that folder.
#
#   pre-push     every required check that needs no server, by the scripts its CI job
#                runs: manifest, parse, json, analyze and test under pwsh (test-core), the
#                test phase again under Windows PowerShell 5.1 (test-desktop), and the
#                package (package). The package is packed without -Validate, which
#                registers a temporary PSResourceGet repository and so stays on the CI
#                runner. Not actions-lock, which asks GitHub about every pin, and not
#                pr-title, which the commit-msg hook covers.
#   commit-msg   the message held to the convention the pull request title is, by
#                `cog verify`, the command the pr-title job runs. A fixup! or squash!
#                commit passes: a rebase folds it into the commit it names.
#
# A hook and the job it mirrors change in the same commit. `git push --no-verify` skips
# the hook, and CI still runs every check.

# Write-Host is how a hook talks to the person whose push or commit it is stopping.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('pre-push', 'commit-msg')][string]$Hook,
    [string]$MessageFile
)

$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

switch ($Hook) {
    'pre-push' {
        & pwsh -NoProfile -File ./ci/check.ps1
        if ($LASTEXITCODE) { Write-Host 'pre-push: the gate failed; nothing was pushed' -ForegroundColor Red; exit 1 }

        if (Get-Command powershell.exe -ErrorAction SilentlyContinue) {
            & powershell.exe -NoProfile -File ./ci/check.ps1 -Phase test
            if ($LASTEXITCODE) { Write-Host 'pre-push: the test phase failed under Windows PowerShell 5.1; nothing was pushed' -ForegroundColor Red; exit 1 }
        }

        $out = Join-Path ([IO.Path]::GetTempPath()) "greenroom-prepush-$([guid]::NewGuid().ToString('N'))"
        try {
            & pwsh -NoProfile -File ./ci/pack.ps1 -OutputDirectory $out
            if ($LASTEXITCODE) { Write-Host 'pre-push: the module did not pack; nothing was pushed' -ForegroundColor Red; exit 1 }
        }
        finally { Remove-Item $out -Recurse -Force -ErrorAction SilentlyContinue }
    }
    'commit-msg' {
        $cog = Join-Path $PWD ".tools/cog$(if ($IsWindows) { '.exe' })"
        if (-not (Test-Path $cog)) { Write-Host 'commit-msg: cocogitto is not installed here; run `just setup`' -ForegroundColor Red; exit 1 }
        # cog reads git's message file itself and leaves out its comment lines.
        & $cog verify --ignore-fixup-commits --file $MessageFile
        if ($LASTEXITCODE) { Write-Host 'commit-msg: not a conventional commit; see CONTRIBUTING.md' -ForegroundColor Red; exit 1 }
    }
}
