# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Tyler Vigario

<#
  Install is the most dangerous command here, and almost all of that danger lives in
  Resolve-InstallParameter: installing is documented as idempotent, so a bare re-run
  that quietly changes something the operator never mentioned is a betrayal of that
  promise. Every rule below is a bug that actually happened on the reference host.

  These are pinned against a real config.json in a temp state root, because "does a
  bare re-run inherit what the last one wrote" is a question about a file.
#>

BeforeAll {
    Remove-Module Greenroom -Force -ErrorAction SilentlyContinue
    Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'Greenroom\Greenroom.psd1') -Force

    $script:StateRoot = Join-Path ([IO.Path]::GetTempPath()) "greenroom-install-$([guid]::NewGuid())"
    $script:WorkDir   = Join-Path $script:StateRoot 'work'
    New-Item -ItemType Directory -Path (Join-Path $script:StateRoot 'probe') -Force | Out-Null
    New-Item -ItemType Directory -Path $script:WorkDir -Force | Out-Null

    function WritePrevConfig {
        param([hashtable]$Config)
        $Config | ConvertTo-Json | Set-Content (Join-Path $script:StateRoot 'probe\config.json')
    }

    # EVERYTHING INSTALL ACTS WITH, as a tripwire. These tests call the real
    # Install-GreenroomInstance and expect it to stop early -- at parameter validation, at
    # a refusal. If it ever does not, it must fail here, not go on to act on the machine
    # running the tests. MEASURED: with the name validation weakened, one of these tests
    # once ran a real install -- a scheduled task, a crash-looping watchdog and trust
    # entries in the real ~/.claude.json -- because nothing in it was mocked. A test that
    # needs a step to succeed mocks that step itself, which overrides the tripwire.
    function InstallTripwires {
        Mock -ModuleName Greenroom Get-GreenroomStateRoot { $script:StateRoot }
        Mock -ModuleName Greenroom Get-ScheduledTask { $null }
        foreach ($c in 'Resolve-GreenroomPrerequisite', 'Assert-ClaudeModel', 'Set-ProjectTrust', 'Set-ProjectGrant',
                       'Test-TrustSurvived', 'Register-GreenroomTask', 'Start-ScheduledTask', 'Stop-ScheduledTask',
                       'Restart-GreenroomSession', 'Wait-GreenroomSession') {
            Mock -ModuleName Greenroom $c ([scriptblock]::Create("throw 'tripwire: $c must not be reached'"))
        }
    }

    # Resolve-InstallParameter is private; -Bound is what a caller's $PSBoundParameters
    # would hold, which is how "was it passed or omitted" is decided.
    function Resolve {
        param([hashtable]$Bound = @{}, [hashtable]$Extra = @{})
        InModuleScope Greenroom -Parameters @{ b = $Bound; a = $Extra } {
            param($b, $a)
            Resolve-InstallParameter -Name 'probe' -Bound $b @a
        }
    }
}

AfterAll {
    if (Test-Path $script:StateRoot) { Remove-Item $script:StateRoot -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Module Greenroom -Force -ErrorAction SilentlyContinue
}

Describe 'Resolve-InstallParameter' {

    BeforeEach {
        Mock -ModuleName Greenroom Get-GreenroomStateRoot { $script:StateRoot }
        Mock -ModuleName Greenroom Get-ScheduledTask { $null }
        $cfg = Join-Path $script:StateRoot 'probe\config.json'
        if (Test-Path $cfg) { Remove-Item $cfg -Force }
    }

    Context 'a bare re-run inherits rather than resetting' {

        It 'keeps the working directory' {
            # THE WORST ONE. Falling back to ~/<instance> relocated the instance:
            # new directory, trust seeded for it, session restarted there, abandoning
            # the project store, memory and transcripts. Hit two instances at once.
            WritePrevConfig @{ workingDirectory = 'D:\real-work'; triggerDelay = 'PT3M' }
            (Resolve).WorkingDirectory | Should -Be 'D:\real-work'
        }

        It 'keeps the trigger delay' {
            # Resetting a deliberate PT3M to PT1M un-staggers a multi-instance host.
            WritePrevConfig @{ workingDirectory = 'D:\real-work'; triggerDelay = 'PT3M' }
            (Resolve).TriggerDelay | Should -Be 'PT3M'
        }

        It 'keeps directory grants' {
            # A bare re-run rebuilt the list empty and wrote that through to config, the
            # project settings AND the launch line, silently revoking access.
            WritePrevConfig @{ workingDirectory = $script:WorkDir; additionalDirectories = @($script:WorkDir) }
            (Resolve).AdditionalDirectories | Should -Be @($script:WorkDir)
        }

        It 'keeps elevation, and says it was kept -- leaving the warning to Install' {
            WritePrevConfig @{ workingDirectory = 'D:\real-work'; elevated = $true }
            $r = Resolve -Bound @{} -WarningVariable w -WarningAction SilentlyContinue
            $r.Elevated | Should -BeTrue
            $r.ElevatedKept | Should -BeTrue
            $w | Should -BeNullOrEmpty
        }

        It 'does not call elevation kept when it was asked for' {
            WritePrevConfig @{ workingDirectory = 'D:\real-work'; elevated = $true }
            (Resolve -Bound @{ Elevated = $true } -Extra @{ Elevated = $true }).ElevatedKept | Should -BeFalse
        }

        It 'keeps an explicitly chosen claude.exe, and the fact that it was chosen' {
            # The flag has to carry forward too. Deriving it from bound parameters at
            # write time recorded false on the very run that inherited, so the choice
            # survived exactly one bare re-run.
            $exe = Join-Path $script:StateRoot 'fake-claude.exe'
            Set-Content $exe 'x'
            WritePrevConfig @{ workingDirectory = 'D:\w'; claudeExe = $exe; claudeExeExplicit = $true }
            $r = Resolve
            $r.ClaudeExe         | Should -Be $exe
            $r.ClaudeExeExplicit | Should -BeTrue
        }

        It 'does NOT pin an auto-detected claude.exe' {
            # config.json records the RESOLVED path. Inheriting it unconditionally would
            # freeze whatever auto-detection picked, so a re-run could never follow a
            # change in PATH -- which is what resolution is meant to track.
            WritePrevConfig @{ workingDirectory = 'D:\w'; claudeExe = 'C:\auto\claude.exe'; claudeExeExplicit = $false }
            $r = Resolve
            $r.ClaudeExe         | Should -BeNullOrEmpty
            $r.ClaudeExeExplicit | Should -BeFalse
        }
    }

    Context 'passing a parameter stays authoritative' {

        It 'a passed working directory overrides the remembered one' {
            WritePrevConfig @{ workingDirectory = 'D:\old' }
            (Resolve -Bound @{ WorkingDirectory = $true } -Extra @{ WorkingDirectory = 'D:\new' }).WorkingDirectory |
                Should -Be 'D:\new'
        }

        It 'an explicitly empty grant list clears grants' {
            # -AdditionalDirectories @() is how you actually revoke, as opposed to
            # omitting it, which inherits.
            WritePrevConfig @{ workingDirectory = 'D:\w'; additionalDirectories = @('C:\Windows') }
            $r = Resolve -Bound @{ AdditionalDirectories = $true } -Extra @{ AdditionalDirectories = @() }
            $r.AdditionalDirectories.Count | Should -Be 0
        }

        It 'defaults the working directory only on a first install' {
            (Resolve).WorkingDirectory | Should -Be (Join-Path $env:USERPROFILE 'probe')
        }
    }

    Context 'the working directory is stored as the launcher will land' {
        <#
          The launcher compares where it landed with the stored string and exits on any
          difference, and it always lands on a full Windows path. So anything else stored
          here crash-loops the hidden session on every start.
        #>

        It 'stores <Typed> as a full Windows path' -ForEach @(
            @{ Typed = 'C:/work/foo';  Want = 'C:\work\foo' }
            @{ Typed = 'C:/work/foo/'; Want = 'C:\work\foo' }
            @{ Typed = 'C:\work\foo\'; Want = 'C:\work\foo' }
            @{ Typed = 'D:/not-mounted/x'; Want = 'D:\not-mounted\x' }
        ) {
            (Resolve -Bound @{ WorkingDirectory = $true } -Extra @{ WorkingDirectory = $Typed }).WorkingDirectory |
                Should -Be $Want
        }

        It 'resolves ~ against the home directory' {
            (Resolve -Bound @{ WorkingDirectory = $true } -Extra @{ WorkingDirectory = '~/gr-probe' }).WorkingDirectory |
                Should -Be (Join-Path $env:USERPROFILE 'gr-probe')
        }

        It 'resolves a relative path against this shell, not the task folder' {
            Push-Location $script:WorkDir
            try {
                (Resolve -Bound @{ WorkingDirectory = $true } -Extra @{ WorkingDirectory = '.\sub' }).WorkingDirectory |
                    Should -Be (Join-Path $script:WorkDir 'sub')
            }
            finally { Pop-Location }
        }

        It 'leaves a working path exactly as it was, case and all' {
            # Claude Code files memory under the literal string; changing it orphans it.
            WritePrevConfig @{ workingDirectory = 'C:\Users\X\Desktop-Admin' }
            (Resolve).WorkingDirectory | Should -BeExactly 'C:\Users\X\Desktop-Admin'
        }

        It 'refuses the home directory, <Typed>' -ForEach @(
            @{ Typed = '~' }, @{ Typed = '~/' }, @{ Typed = 'HOME' }
        ) {
            $wd = if ($Typed -eq 'HOME') { $env:USERPROFILE } else { $Typed }
            { Resolve -Bound @{ WorkingDirectory = $true } -Extra @{ WorkingDirectory = $wd } } |
                Should -Throw '*is the home directory*'
        }
    }

    Context 'refusals' {

        It 'refuses when the previous config exists but will not parse and anything was omitted' {
            # Swallowing the difference between "no config" and "unreadable config"
            # reopens the relocation bug through another door.
            Set-Content (Join-Path $script:StateRoot 'probe\config.json') '{ not json'
            { Resolve } | Should -Throw '*cannot be parsed*'
        }

        It 'allows an unreadable config when every value is passed explicitly' {
            Set-Content (Join-Path $script:StateRoot 'probe\config.json') '{ not json'
            { Resolve -Bound @{ WorkingDirectory = $true; TriggerDelay = $true; AdditionalDirectories = $true; Elevated = $true } `
                      -Extra @{ WorkingDirectory = 'D:\w'; TriggerDelay = 'PT1M'; AdditionalDirectories = @(); Elevated = $true } } |
                Should -Not -Throw
        }

        It 'refuses an unreadable config when only -Elevated was omitted' {
            # The others fall back to a default that relocates the instance. This one
            # falls back to NOT ELEVATED, silently demoting a session that was
            # deliberately given a full admin token -- and elevation announces itself on
            # every ordinary re-run precisely because it is security-relevant.
            Set-Content (Join-Path $script:StateRoot 'probe\config.json') '{ not json'
            { Resolve -Bound @{ WorkingDirectory = $true; TriggerDelay = $true; AdditionalDirectories = $true } `
                      -Extra @{ WorkingDirectory = 'D:\w'; TriggerDelay = 'PT1M'; AdditionalDirectories = @() } } |
                Should -Throw '*-Elevated*'
        }

        It 'refuses a chosen claude.exe that does not exist' {
            # It used to drop out of the candidate list silently, and then the
            # AUTO-DETECTED path got recorded as though it were the deliberate choice.
            { Resolve -Bound @{ ClaudeExe = $true } -Extra @{ ClaudeExe = 'C:\nope\claude.exe' } } |
                Should -Throw '*does not exist*'
        }

        It 'refuses a grant on a path that is not there' {
            { Resolve -Bound @{ AdditionalDirectories = $true } -Extra @{ AdditionalDirectories = @('C:\nope-not-here') } } |
                Should -Throw '*does not exist*'
        }
    }
}

Describe 'Install-GreenroomInstance' {

    BeforeEach { InstallTripwires }

    It 'rejects an invalid instance name before doing anything: <Name>' -ForEach @(
        # The name goes on a command line, is matched back out of one, and becomes part
        # of a task name, so spaces and oddities are refused at the parameter. Windows
        # drops a trailing dot from a path, so 'probe.' would read and write probe's state.
        @{ Name = 'has space' }, @{ Name = '-startsdash' }, @{ Name = 'probe.' }
    ) {
        # The parameter's own error, specifically: a tripwire's throw would satisfy a bare
        # Should -Throw, and hide exactly the regression this is for.
        { Install-GreenroomInstance -Name $Name -ErrorAction Stop } | Should -Throw -ErrorId 'ParameterArgumentValidationError*'
        Should -Invoke -ModuleName Greenroom Resolve-GreenroomPrerequisite -Times 0
        Should -Invoke -ModuleName Greenroom Register-GreenroomTask -Times 0
    }

    It 'names instances by the same rule Uninstall- enforces' {
        # The name becomes a directory Uninstall- deletes recursively; a name one command
        # accepts and the other refuses is an instance that cannot be removed, or worse.
        $pattern = { param($cmd) ((Get-Command $cmd).Parameters['Name'].Attributes |
            Where-Object { $_ -is [ValidatePattern] }).RegexPattern }
        & $pattern Install-GreenroomInstance | Should -Be (& $pattern Uninstall-GreenroomInstance)
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'a' }, @{ Name = 'a.b' }, @{ Name = 'a-' }, @{ Name = 'a_' }, @{ Name = 'v1.2' },
        @{ Name = 'x' * 32 }
    ) {
        $rx = ((Get-Command Install-GreenroomInstance).Parameters['Name'].Attributes |
            Where-Object { $_ -is [ValidatePattern] }).RegexPattern
        $Name | Should -Match $rx
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'probe.' }, @{ Name = 'a..' }, @{ Name = '.a' }, @{ Name = '-a' }, @{ Name = 'x' * 33 },
        @{ Name = 'has space' }, @{ Name = '..' }, @{ Name = '*' }
    ) {
        $rx = ((Get-Command Install-GreenroomInstance).Parameters['Name'].Attributes |
            Where-Object { $_ -is [ValidatePattern] }).RegexPattern
        $Name | Should -Not -Match $rx
    }

    It 'supports ShouldProcess' {
        (Get-Command Install-GreenroomInstance).Parameters.Keys | Should -Contain 'WhatIf'
    }

    It 'has no InstallDir parameter' {
        # It provisions an INSTANCE. Installing the software is Install-PSResource.
        (Get-Command Install-GreenroomInstance).Parameters.Keys | Should -Not -Contain 'InstallDir'
    }

    It 'refuses -Elevated from a non-elevated caller, before writing anything' {
        Mock -ModuleName Greenroom Test-SelfElevated { $false }
        Mock -ModuleName Greenroom Resolve-GreenroomPrerequisite { throw 'must not get this far' }
        Mock -ModuleName Greenroom Register-GreenroomTask { throw 'must not get this far' }
        { Install-GreenroomInstance -Name probe -Elevated -ErrorAction Stop } | Should -Throw '*elevated caller*'
        Should -Invoke -ModuleName Greenroom Register-GreenroomTask -Times 0
    }

    It 'refuses a task owned by Administrators from an unelevated shell, before writing anything' {
        # Registration is the last step. Refused there, config.json had already been
        # rewritten with the new settings while the task kept the old ones.
        WritePrevConfig @{ workingDirectory = $script:WorkDir; triggerDelay = 'PT2M' }
        $before = Get-Content -Raw (Join-Path $script:StateRoot 'probe\config.json')
        Mock -ModuleName Greenroom Test-SelfElevated { $false }
        Mock -ModuleName Greenroom Get-Acl {
            [PSCustomObject]@{ Owner = 'BUILTIN\Administrators' } |
                Add-Member -MemberType ScriptMethod -Name GetOwner -Value {
                    [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
                } -PassThru
        }
        { Install-GreenroomInstance -Name probe -TriggerDelay PT3M -ErrorAction Stop } |
            Should -Throw '*owned by BUILTIN\Administrators*Nothing has been changed*'
        Get-Content -Raw (Join-Path $script:StateRoot 'probe\config.json') | Should -Be $before
        Should -Invoke -ModuleName Greenroom Register-GreenroomTask -Times 0
        Should -Invoke -ModuleName Greenroom Set-ProjectGrant -Times 0
        Should -Invoke -ModuleName Greenroom Set-ProjectTrust -Times 0
    }
}

Describe 'Install-GreenroomInstance, elevated' {

    # One warning about elevation, not two: a re-run that kept it once warned "keeping
    # ELEVATED" and then "runs ELEVATED", each naming the same revoke flag, on every update.
    BeforeEach {
        InstallTripwires
        Mock -ModuleName Greenroom Test-SelfElevated { $true }
        Mock -ModuleName Greenroom Resolve-GreenroomPrerequisite {
            [PSCustomObject]@{ WindowsTerminal = 'C:\wt.exe'; Shell = 'C:\pwsh.exe'; WScript = 'C:\wscript.exe'
                               ClaudeExe = 'C:\claude.exe'; ClaudeVersion = '2.1.300 (Claude Code)' }
        }
        foreach ($c in 'Set-ProjectTrust', 'Set-ProjectGrant', 'Register-GreenroomTask', 'Test-TrustSurvived') {
            Mock -ModuleName Greenroom $c { }
        }
        WritePrevConfig @{ workingDirectory = $script:WorkDir; elevated = $true }
    }

    It 'warns once, saying it was kept, when a re-run keeps elevation' {
        $null = Install-GreenroomInstance -Name probe -NoStart -Confirm:$false -WarningVariable w -WarningAction SilentlyContinue
        $elevation = @($w | Where-Object { "$_" -match 'ELEVATED' })
        $elevation.Count | Should -Be 1
        "$($elevation[0])" | Should -Match ([regex]::Escape("'probe' runs ELEVATED (kept from its previous install)."))
        "$($elevation[0])" | Should -Match ([regex]::Escape('-Elevated:$false'))
    }

    It 'warns once, without "kept", when elevation is asked for' {
        $null = Install-GreenroomInstance -Name probe -Elevated -NoStart -Confirm:$false -WarningVariable w -WarningAction SilentlyContinue
        $elevation = @($w | Where-Object { "$_" -match 'ELEVATED' })
        $elevation.Count | Should -Be 1
        "$($elevation[0])" | Should -Not -Match 'kept'
    }

    # Update-GreenroomInstance sets the module's QuietKeptElevation around each re-register.
    # An update changes no setting, so it is not told elevation on every upgrade -- but only
    # an elevation KEPT goes unsaid, and every other warning still reaches the operator.
    Context 'while Update-GreenroomInstance is re-registering' {

        BeforeEach { InModuleScope Greenroom { $script:QuietKeptElevation = $true } }
        AfterEach  { InModuleScope Greenroom { $script:QuietKeptElevation = $false } }

        It 'says nothing about an elevation it only keeps' {
            $null = Install-GreenroomInstance -Name probe -NoStart -Confirm:$false -WarningVariable w -WarningAction SilentlyContinue
            @($w | Where-Object { "$_" -match 'ELEVATED' }).Count | Should -Be 0
        }

        It 'still announces an elevation asked for' {
            $null = Install-GreenroomInstance -Name probe -Elevated -NoStart -Confirm:$false -WarningVariable w -WarningAction SilentlyContinue
            @($w | Where-Object { "$_" -match 'ELEVATED' }).Count | Should -Be 1
        }

        It 'still passes on the warnings that are news' {
            $null = Install-GreenroomInstance -Name probe -NoTrustSeed -NoStart -Confirm:$false -WarningVariable w -WarningAction SilentlyContinue
            "$w" | Should -Match 'trust seed skipped'
        }
    }

    # The two halves together: Update-GreenroomInstance driving the REAL Install, which is
    # what an upgrade runs. Mocked Installs cannot show that Update hides only the one
    # announcement -- a warning written by a mock body does not obey the -WarningAction the
    # mock was called with -- so this is where silencing the call outright would fail.
    Context 'run by Update-GreenroomInstance' {

        BeforeEach {
            Mock -ModuleName Greenroom Get-RegisteredInstanceName { 'probe' }
            Mock -ModuleName Greenroom Get-InstanceAssetVersion { [version]'0.0.1' }
            Mock -ModuleName Greenroom Get-MissingClaudeExe { $null }
            Mock -ModuleName Greenroom Get-TaskRewriteBlocker { $null }
            Mock -ModuleName Greenroom Invoke-ElevatedSelf { throw 'tripwire: Invoke-ElevatedSelf must not be reached' }
            # A running session still on a limited token, so the real Install has something
            # true to warn about under -NoStart: the task is Highest, the session is not.
            Mock -ModuleName Greenroom Get-SessionProcess { [PSCustomObject]@{ Instance = 'probe'; Opaque = $false; Pid = 4242 } }
            Mock -ModuleName Greenroom Test-SessionElevated { $false }
        }

        It 'prints no elevation announcement, and still the warning that is news' {
            $warned = @(Update-GreenroomInstance -Name probe -NoRestart 3>&1 |
                Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
            @($warned | Where-Object Message -Match 'runs ELEVATED').Count | Should -Be 0
            @($warned | Where-Object Message -Match 'RUNNING session still has a limited token').Count | Should -Be 1
            Should -Invoke -ModuleName Greenroom Register-GreenroomTask -Times 1 -Exactly
        }
    }
}

<#
  THE RUNNING SESSION IS NOT THE TASK. Re-registering changes what the NEXT start gets;
  the process already running keeps the token it has. Revoking used to print nothing at
  all, so a revoke and an ordinary re-run looked identical while a full admin token
  carried on -- the wrong direction for a security setting to fail in.
#>
Describe 'Install-GreenroomInstance, elevation that has not been restarted into' {

    BeforeEach {
        InstallTripwires
        Mock -ModuleName Greenroom Test-SelfElevated { $true }
        Mock -ModuleName Greenroom Resolve-GreenroomPrerequisite {
            [PSCustomObject]@{ WindowsTerminal = 'C:\wt.exe'; Shell = 'C:\pwsh.exe'; WScript = 'C:\wscript.exe'
                               ClaudeExe = 'C:\claude.exe'; ClaudeVersion = '2.1.300 (Claude Code)' }
        }
        foreach ($c in 'Set-ProjectTrust', 'Set-ProjectGrant', 'Register-GreenroomTask', 'Test-TrustSurvived') {
            Mock -ModuleName Greenroom $c { }
        }
        Mock -ModuleName Greenroom Get-SessionProcess { @([PSCustomObject]@{ Instance = 'probe'; Pid = 4242; Opaque = $false }) }
    }

    # In BeforeAll, not the Describe body: a function defined in the body is created
    # during DISCOVERY and is gone by the time a test runs.
    BeforeAll {
        # $Token is what the RUNNING session's token measures as: $true admin,
        # $false limited, $null this shell cannot see.
        function Warnings([hashtable]$Params, $Token, [bool]$PrevElevated) {
            Mock -ModuleName Greenroom Test-SessionElevated ([scriptblock]::Create("`$$(if ($null -eq $Token) { 'null' } else { $Token })"))
            WritePrevConfig @{ workingDirectory = $script:WorkDir; elevated = $PrevElevated }
            $w = @()
            $null = Install-GreenroomInstance -Name probe -NoStart -Confirm:$false @Params -WarningVariable w -WarningAction SilentlyContinue
            , @($w | ForEach-Object { "$_" })
        }
    }

    It 'warns that a revoked session keeps its admin token until it restarts' {
        $w = Warnings @{ Elevated = $false } -Token $true -PrevElevated $true
        $stale = @($w | Where-Object { $_ -match 'RUNNING session' })
        $stale.Count | Should -Be 1
        $stale[0] | Should -Match 'RunLevel Limited'
        $stale[0] | Should -Match 'FULL ADMIN token'
        $stale[0] | Should -Match ([regex]::Escape('Restart-GreenroomSession probe'))
    }

    It 'confirms the revoke itself, rather than saying nothing' {
        $w = Warnings @{ Elevated = $false } -Token $true -PrevElevated $true
        @($w | Where-Object { $_ -match 'elevation REVOKED' }).Count | Should -Be 1
    }

    It 'warns the other way: granted, but the running session is still limited' {
        $w = Warnings @{ Elevated = $true } -Token $false -PrevElevated $false
        $stale = @($w | Where-Object { $_ -match 'RUNNING session' })
        $stale.Count | Should -Be 1
        $stale[0] | Should -Match 'RunLevel Highest'
        $stale[0] | Should -Match 'limited token'
    }

    It 'says nothing about a mismatch when <Why>' -ForEach @(
        @{ Why = 'the running session already agrees'; Elevated = $true;  Token = $true;  Prev = $true }
        @{ Why = 'this shell cannot read the token';   Elevated = $false; Token = $null;  Prev = $true }
    ) {
        $w = Warnings @{ Elevated = $Elevated } -Token $Token -PrevElevated $Prev
        @($w | Where-Object { $_ -match 'RUNNING session' }).Count | Should -Be 0
    }

    It 'says nothing about a mismatch when no session is running' {
        Mock -ModuleName Greenroom Get-SessionProcess { @() }
        Mock -ModuleName Greenroom Test-SessionElevated { throw 'must not be asked about a session that is not running' }
        WritePrevConfig @{ workingDirectory = $script:WorkDir; elevated = $true }
        $w = @()
        $null = Install-GreenroomInstance -Name probe -Elevated:$false -NoStart -Confirm:$false -WarningVariable w -WarningAction SilentlyContinue
        @($w | Where-Object { "$_" -match 'RUNNING session' }).Count | Should -Be 0
        @($w | Where-Object { "$_" -match 'elevation REVOKED' }).Count | Should -Be 1
    }
}

Describe 'Resolve-InstanceElevated' {

    # Get-GreenroomInstance's Elevated column, and the installer's own advice about it.
    # The configured value describes the NEXT start; the token describes the session the
    # operator is looking at.
    It 'prefers the measured token over the configured value' {
        WritePrevConfig @{ workingDirectory = $script:WorkDir; elevated = $false }
        Mock -ModuleName Greenroom Get-GreenroomStateRoot { $script:StateRoot }
        Mock -ModuleName Greenroom Test-SessionElevated { $true }
        InModuleScope Greenroom { Resolve-InstanceElevated -Name 'probe' -ClaudePid 4242 } | Should -BeTrue
    }

    It 'falls back to the configured value when <Why>' -ForEach @(
        @{ Why = 'the token cannot be read'; ClaudePid = 4242; Measured = $null }
        @{ Why = 'nothing is running';       ClaudePid = 0;    Measured = $false }
    ) {
        WritePrevConfig @{ workingDirectory = $script:WorkDir; elevated = $true }
        Mock -ModuleName Greenroom Get-GreenroomStateRoot { $script:StateRoot }
        Mock -ModuleName Greenroom Test-SessionElevated ([scriptblock]::Create("`$$(if ($null -eq $Measured) { 'null' } else { $Measured })"))
        InModuleScope Greenroom -Parameters @{ p = $ClaudePid } {
            param($p) Resolve-InstanceElevated -Name 'probe' -ClaudePid $p
        } | Should -BeTrue
    }
}

Describe 'Model' {

    BeforeEach {
        InstallTripwires
        Mock -ModuleName Greenroom Get-GreenroomStateRoot { $script:StateRoot }
        # Get-ScheduledTask too: a previous config without triggerDelay makes
        # Resolve-InstallParameter fall back to reading the registered task, so without
        # this the result depends on whether the host happens to have a greenroom-probe
        # task -- and it pays a real scheduled-task query per test.
        Mock -ModuleName Greenroom Get-ScheduledTask { $null }
        Remove-Item (Join-Path $script:StateRoot 'probe\config.json') -ErrorAction SilentlyContinue
    }

    It 'inherits the model a previous install recorded' {
        WritePrevConfig @{ workingDirectory = $script:WorkDir; model = 'opus' }
        (Resolve).Model | Should -Be 'opus'
    }

    It 'takes an explicitly passed model over the recorded one' {
        WritePrevConfig @{ workingDirectory = $script:WorkDir; model = 'opus' }
        (Resolve -Bound @{ Model = 'sonnet' } -Extra @{ Model = 'sonnet' }).Model | Should -Be 'sonnet'
    }

    It "clears with -Model '', rather than treating empty as omitted" {
        # The -ClaudeExe '' precedent: clearing has to be sayable, or a deliberate choice
        # can be set but never unset.
        WritePrevConfig @{ workingDirectory = $script:WorkDir; model = 'opus' }
        (Resolve -Bound @{ Model = '' } -Extra @{ Model = '' }).Model | Should -BeNullOrEmpty
    }

    It 'is empty when no install ever set one' {
        WritePrevConfig @{ workingDirectory = $script:WorkDir }
        (Resolve).Model | Should -BeNullOrEmpty
    }

    Context 'validation' {

        It 'refuses a model the CLI rejects, before writing anything' {
            # A bad model exits 1 inside a hidden window and crash-loops the instance, so
            # it is caught the same way a CLI without --remote-control is: by running it.
            #
            # Resolve-GreenroomPrerequisite is mocked because it runs FIRST and throws
            # "claude.exe not found" on any host without the CLI -- which is every CI
            # runner. Without this the test passes only on a developer machine and fails
            # in CI for a reason that has nothing to do with what it is testing.
            Mock -ModuleName Greenroom Resolve-GreenroomPrerequisite {
                [PSCustomObject]@{
                    WindowsTerminal = 'C:\fake\wt.exe'
                    Shell           = 'C:\fake\pwsh.exe'
                    WScript         = 'C:\fake\wscript.exe'
                    ClaudeExe       = 'C:\fake\claude.exe'
                    ClaudeVersion   = '0.0.0 (Claude Code)'
                }
            }
            Mock -ModuleName Greenroom Assert-ClaudeModel { throw "-Model 'bogus' was rejected by the CLI" }
            Mock -ModuleName Greenroom Register-GreenroomTask { throw 'must not get this far' }
            { Install-GreenroomInstance -Name probe -Model bogus -ErrorAction Stop } | Should -Throw '*rejected by the CLI*'
            Should -Invoke -ModuleName Greenroom Register-GreenroomTask -Times 0
        }

        It 'does not re-probe a model that was merely inherited' {
            # The probe costs an API call. Paying it on every bare re-run would tax the
            # idempotence the rest of Install- depends on.
            WritePrevConfig @{ workingDirectory = $script:WorkDir; model = 'opus' }
            Mock -ModuleName Greenroom Assert-ClaudeModel { }
            Mock -ModuleName Greenroom Resolve-GreenroomPrerequisite { throw 'stop here' }
            { Install-GreenroomInstance -Name probe -ErrorAction Stop } | Should -Throw
            Should -Invoke -ModuleName Greenroom Assert-ClaudeModel -Times 0
        }
    }
}

Describe 'Resolve-GreenroomShell' {
    # The shell greenroom starts things in -- the watchdog, the session, the elevated
    # relaunch. pwsh 7 where there is one; Windows PowerShell 5.1, which every Windows host
    # has, where there is not.

    It 'prefers pwsh 7 when it is installed' {
        Mock -ModuleName Greenroom Test-Path { $true }
        InModuleScope Greenroom { Resolve-GreenroomShell } | Should -BeLike '*\pwsh.exe'
    }

    It 'falls back to Windows PowerShell 5.1 when there is no pwsh 7' {
        Mock -ModuleName Greenroom Test-Path { $Path -like '*\WindowsPowerShell\v1.0\powershell.exe' }
        Mock -ModuleName Greenroom Get-Command { $null } -ParameterFilter { $Name -eq 'pwsh.exe' }
        InModuleScope Greenroom { Resolve-GreenroomShell } | Should -Be (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    }
}

Describe 'Resolve-GreenroomPrerequisite with an explicit -ClaudeExe' {
    <#
      An explicit -ClaudeExe is that path or nothing. As one candidate among the others, a
      path the filters reject -- Claude Desktop's bundled claude.exe -- dropped out, the CLI
      on PATH was used instead, and install recorded THAT as the explicit choice.

      Hermetic: Test-Path and Get-Command are mocked, and every case must stop before any
      claude.exe is run.
    #>
    BeforeEach {
        Mock -ModuleName Greenroom Test-Path { $true }
        Mock -ModuleName Greenroom Get-Command { [PSCustomObject]@{ Source = "C:\Users\x\.local\bin\$Name" } }
    }

    It 'refuses Claude Desktop''s claude.exe rather than quietly using another: <Exe>' -ForEach @(
        @{ Exe = 'C:\Program Files\WindowsApps\Claude_1.0.0.0_x64__abc\app\claude.exe' }
        @{ Exe = 'C:\Users\x\AppData\Local\AnthropicClaude\app-1.0.0\claude.exe' }
        @{ Exe = 'C:\Users\x\AppData\Roaming\Claude\claude-code\2.1.0\claude.exe' }
    ) {
        { InModuleScope Greenroom -Parameters @{ e = $Exe } { param($e) Resolve-GreenroomPrerequisite -ClaudeExe $e } } |
            Should -Throw "*is Claude Desktop's bundled claude.exe*"
    }

    It 'refuses a missing explicit path rather than falling back' {
        Mock -ModuleName Greenroom Test-Path { $false } -ParameterFilter { $LiteralPath -eq 'C:\nope\claude.exe' }
        { InModuleScope Greenroom { Resolve-GreenroomPrerequisite -ClaudeExe 'C:\nope\claude.exe' } } |
            Should -Throw "*-ClaudeExe 'C:\nope\claude.exe' does not exist*"
    }
}
