# The gate, in one place.
#
# Invoked by `just check`, and by .github/workflows/ci.yml one phase at a time -- same
# script either way, so a green local run and a green pull request mean the same thing.
# Anything CI enforces that is not reachable from here would make the pull request the
# only place a failure can be found.
#
# Also runnable directly (`pwsh ./ci/check.ps1`), so a host with neither just nor a
# network can still verify the tree.

# Write-Host is correct HERE and nowhere else in this repository. This script is a
# console reporter for a human running a check: its output is the product, it is never
# consumed by another command, and colour is how a failing phase is picked out of a
# wall of passes. The module itself uses the proper streams, which is why that rule is
# not excluded globally -- suppressing it at this one file keeps it live everywhere it
# should be.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[CmdletBinding()]
param(
    [ValidateSet('manifest', 'parse', 'json', 'analyze', 'test')]
    [string]$Phase
)

$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

$failed = @()
function Announce([string]$n) { Write-Host "== $n" -ForegroundColor Cyan }
function Passed([string]$n)   { Write-Host "   $n OK" -ForegroundColor Green }
function Failed([string]$n)   { Write-Host "   $n FAILED" -ForegroundColor Red; $script:failed += $n }

# The manifest is the module's contract: it declares the version, the exported surface
# and the format file. A manifest that does not load takes the whole module with it,
# and Test-ModuleManifest is the only thing that checks the declared exports actually
# resolve.
function Test-Manifest {
    Announce 'manifest'
    try {
        $m = Test-ModuleManifest ./Greenroom/Greenroom.psd1 -ErrorAction Stop
        Passed "manifest (v$($m.Version), $($m.ExportedFunctions.Count) exports)"
    }
    catch { Write-Host "   $($_.Exception.Message)" -ForegroundColor Red; Failed 'manifest' }
}

# Every PowerShell file must parse. The cheapest possible check, and it catches the
# failure that matters most in a repository of scripts: a syntax error commits cleanly
# and only surfaces when the watchdog next tries to launch a session, on a host nobody
# is watching.
#
# The .ps1xml is parsed as XML for the same reason: a malformed format file is a SILENT
# failure surface -- the module imports fine and the view simply does not exist. That
# has already happened here, because an XML comment may not contain two hyphens.
function Test-Parse {
    Announce 'parse'
    $bad = 0
    foreach ($f in Get-ChildItem -Recurse -Include *.ps1, *.psd1 -File) {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errors) | Out-Null
        if ($errors) {
            $bad++
            Write-Host "   $(Resolve-Path -Relative $f.FullName)" -ForegroundColor Red
            $errors | ForEach-Object { Write-Host "     line $($_.Extent.StartLineNumber): $($_.Message)" }
        }
    }
    foreach ($f in Get-ChildItem -Recurse -Include *.ps1xml -File) {
        try { [xml](Get-Content $f.FullName -Raw) | Out-Null }
        catch { $bad++; Write-Host "   $(Resolve-Path -Relative $f.FullName): $($_.Exception.Message)" -ForegroundColor Red }
    }
    if ($bad) { Failed "parse ($bad file(s))" } else { Passed 'parse' }
}

# Every JSON file must parse. The branch-protection payload lives in .github/rulesets
# and is applied FROM THE TREE, so a malformed one is a protection change that fails at
# apply time instead of at review time -- and protection that silently failed to apply
# is the worst kind, because nothing in a clone reveals it is gone.
#
# System.Text.Json rather than ConvertFrom-Json, which ACCEPTS A TRAILING COMMA. Nothing
# that consumes these files does: GitHub rejects the ruleset payload, and Node rejects
# ~/.claude.json, which is why Set-ProjectTrust already validates with this parser after
# writing. A gate whose parser is more permissive than every consumer can only certify
# files that then fail somewhere it cannot see.
#
# It also happens to be the right tool for the reason -AsHashtable was originally used:
# a settings-shaped file can carry keys differing only in case, which the object parser
# rejects outright. JsonDocument is a reader over the text rather than a map, so it takes
# them without complaint while staying strict about the syntax that actually matters.
function Test-JsonFile {
    Announce 'json'
    $bad = 0
    $files = Get-ChildItem -Recurse -Include *.json -File
    foreach ($f in $files) {
        try { [System.Text.Json.JsonDocument]::Parse((Get-Content $f.FullName -Raw)).Dispose() }
        catch {
            $bad++
            Write-Host "   $(Resolve-Path -Relative $f.FullName): $($_.Exception.Message)" -ForegroundColor Red
        }
    }
    if ($bad) { Failed "json ($bad file(s))"; return }

    # Every required context must name a job that exists. This is what makes one context
    # per check safe: renaming a job is a protection change, and forgetting to make it one
    # leaves the ruleset waiting on a context nothing will ever report -- indistinguishable
    # from one merely pending, so the branch wedges with no visible cause. Here it is a red
    # check instead, on the pull request that introduced it.
    #
    # EVERY workflow is scanned, not just ci.yml. A required context is a job name and jobs
    # live wherever their trigger puts them -- `pr-title` is in commit-convention.yml
    # because it runs on an event the gate does not. Reading one file made the guard report
    # a missing job for a context that exists, which is the correct direction to fail in but
    # the wrong answer.
    #
    # Workflows are read with a regex rather than a YAML parser, because the gate must run
    # with nothing but pwsh and PowerShell ships no YAML reader. That is a real limit: it
    # understands two-space top-level job keys and would not survive a rewrite into flow
    # style. Nothing else here reads .yml, so if it ever stops matching it finds no jobs and
    # every context fails -- the safe direction to be wrong in.
    #
    # Absence is a failure rather than a skip. Returning "passed" when the payload or the
    # workflows are missing would be a fail-OPEN path in a guard whose whole justification
    # is failing closed: delete either and the check goes green while validating nothing,
    # which is the silent under-coverage that one context per job exists to avoid.
    $payload = '.github/rulesets/main-protection.json'
    $wfDir = '.github/workflows'
    $wfFiles = @()
    if (Test-Path $wfDir) { $wfFiles = @(Get-ChildItem $wfDir -File -Include *.yml, *.yaml -Recurse) }
    if (-not (Test-Path $payload) -or $wfFiles.Count -eq 0) {
        if (-not (Test-Path $payload)) { Write-Host "   missing: $payload" -ForegroundColor Red }
        if ($wfFiles.Count -eq 0) { Write-Host "   no workflows found under $wfDir" -ForegroundColor Red }
        Failed 'json (cannot verify required contexts)'
        return
    }

    # A job's `if:` is collected alongside its name, because existing is not enough: a job
    # that never runs on a pull request can never report on one, and requiring it wedges the
    # branch permanently. `history` in commit-convention.yml is exactly that job, so the
    # hazard is present in this repository rather than hypothetical.
    $jobs = @()
    $ifOf = @{}
    foreach ($f in $wfFiles) {
        $inJobs = $false
        $current = $null
        foreach ($line in Get-Content $f.FullName) {
            if ($line -match '^jobs:\s*$') { $inJobs = $true; continue }
            if ($inJobs -and $line -match '^\S') { break }
            if ($inJobs -and $line -match '^  ([A-Za-z0-9_-]+):\s*$') { $current = $Matches[1]; $jobs += $current; continue }
            if ($inJobs -and $current -and $line -match '^    if:\s*(.+?)\s*$') { $ifOf[$current] = $Matches[1] }
        }
    }

    # Conservative on purpose. A job is treated as unable to report on a pull request when
    # its condition names the event and either excludes pull_request outright or never
    # mentions it. Anything else -- always(), a condition on a label, no condition at all --
    # is left alone. Being wrong here fails a required context loudly, which is the safe
    # direction: a false positive is a red check on the pull request that added it, while a
    # false negative is a branch that can never merge again.
    function Test-CanReportOnPullRequest([string]$expr) {
        if (-not $expr) { return $true }
        if ($expr -match "event_name\s*!=\s*'?pull_request") { return $false }
        if ($expr -match 'event_name' -and $expr -notmatch 'pull_request') { return $false }
        return $true
    }

    $required = @()
    $doc = [System.Text.Json.JsonDocument]::Parse((Get-Content $payload -Raw))
    try {
        foreach ($rule in $doc.RootElement.GetProperty('rules').EnumerateArray()) {
            if ($rule.GetProperty('type').GetString() -ne 'required_status_checks') { continue }
            foreach ($c in $rule.GetProperty('parameters').GetProperty('required_status_checks').EnumerateArray()) {
                $required += $c.GetProperty('context').GetString()
            }
        }
    }
    finally { $doc.Dispose() }

    $missing = @($required | Where-Object { $_ -notin $jobs })
    if ($missing.Count) {
        Write-Host "   $payload requires context(s) with no matching job in any workflow:" -ForegroundColor Red
        $missing | ForEach-Object { Write-Host "     $_" }
        Write-Host "   jobs found: $($jobs -join ', ')"
        Failed 'json (required context has no job)'
        return
    }

    $unreportable = @($required | Where-Object { -not (Test-CanReportOnPullRequest $ifOf[$_]) })
    if ($unreportable.Count) {
        Write-Host "   $payload requires context(s) whose job cannot run on a pull request," -ForegroundColor Red
        Write-Host "   so they would never report and the branch would wedge:" -ForegroundColor Red
        $unreportable | ForEach-Object { Write-Host "     $_   (if: $($ifOf[$_]))" }
        Failed 'json (required context can never report)'
        return
    }

    Passed "json ($($files.Count) file(s), $($required.Count) required context(s) resolve)"
}

# Static analysis with DEFAULT rules and no settings file. Where a rule genuinely does
# not apply it is suppressed at the function with the reason, so a real finding
# elsewhere still fails. A settings file that silences whatever happens to be red
# teaches nothing and cannot distinguish a deliberate exemption from an unexamined one.
# Refuses rather than installing. A check that reaches for the network to fix its own
# prerequisites is doing two jobs, and it does the second one invisibly: it mutates the
# machine of whoever ran it, and it silently upgrades the rule set the gate enforces, so
# a green tree can turn red with no commit in between. Provisioning belongs to whoever
# owns the machine -- CI does it in a named step, a person does it once.
#
# The version is exact, from ci/toolchain.psd1, the file CI and `just setup` install from:
# a newer analyzer or test runner on one machine is a different gate from the one CI runs.
$toolchain = Import-PowerShellDataFile ./ci/toolchain.psd1
function Assert-CheckModule {
    param([string]$Name)
    $version = [version]$toolchain.Modules[$Name]
    if (Get-Module -ListAvailable $Name | Where-Object Version -eq $version) { return }
    Write-Host "   $Name $version is not installed" -ForegroundColor Red
    Write-Host "     just setup    # or: Install-Module $Name -RequiredVersion $version -Scope CurrentUser -SkipPublisherCheck"
    Failed $Name
}

function Test-Analyze {
    Announce 'analyze'
    Assert-CheckModule PSScriptAnalyzer
    if ($script:failed -contains 'PSScriptAnalyzer') { return }
    Import-Module PSScriptAnalyzer -RequiredVersion $toolchain.Modules['PSScriptAnalyzer']
    $r = @(Invoke-ScriptAnalyzer -Path . -Recurse -Severity Error, Warning)
    if ($r.Count) {
        $r | Sort-Object ScriptName, Line | ForEach-Object {
            Write-Host "   $($_.Severity)  $($_.RuleName)" -ForegroundColor Red
            Write-Host "     $(Resolve-Path -Relative $_.ScriptPath):$($_.Line)  $($_.Message)"
        }
        Failed "analyze ($($r.Count) finding(s))"
    }
    else { Passed 'analyze' }
}

function Test-Pester {
    Announce 'test'
    Assert-CheckModule Pester
    if ($script:failed -contains 'Pester') { return }
    Import-Module Pester -RequiredVersion $toolchain.Modules['Pester']
    $cfg = New-PesterConfiguration
    $cfg.Run.Path = './tests'
    $cfg.Run.PassThru = $true
    $cfg.Output.Verbosity = 'None'
    $res = Invoke-Pester -Configuration $cfg
    if ($res.FailedCount) {
        $res.Failed | ForEach-Object {
            Write-Host "   $($_.ExpandedPath)" -ForegroundColor Red
            Write-Host "     $($_.ErrorRecord.Exception.Message)"
        }
        Failed "test ($($res.FailedCount) of $($res.TotalCount) failed)"
    }
    else { Passed "test ($($res.PassedCount)/$($res.TotalCount))" }
}

switch ($Phase) {
    'manifest' { Test-Manifest }
    'parse'    { Test-Parse }
    'json'     { Test-JsonFile }
    'analyze'  { Test-Analyze }
    'test'     { Test-Pester }
    # EACH PHASE IN ITS OWN PROCESS, as CI runs them, one job apiece. In one process the
    # analyzer resolves the test files' commands and auto-loads the newest Pester on the
    # machine, and the test phase then cannot load the version ci/toolchain.psd1 names.
    # Ordered so the cheapest failure surfaces first.
    default {
        foreach ($p in 'manifest', 'parse', 'json', 'analyze', 'test') {
            & pwsh -NoProfile -File $PSCommandPath -Phase $p
            if ($LASTEXITCODE) { $script:failed += $p }
        }
    }
}

if ($failed.Count) {
    Write-Host ''
    Write-Host "check FAILED: $($failed -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host ''
Write-Host 'check OK' -ForegroundColor Green
