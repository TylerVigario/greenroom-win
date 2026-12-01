# Sets up a working tree so it can run every check CI runs, and runs them before a push.
#
#   just setup
#
# Installs, at the exact versions ci/toolchain.psd1 names:
#   * the PowerShell modules the checks and the package need, for pwsh 7 and, where it
#     exists, for Windows PowerShell 5.1, whose module path pwsh cannot install into;
#   * cocogitto, into .tools/ (gitignored), checked against its digest.
# Then points git at .githooks, so the pre-push and commit-msg hooks run.
#
# Everything here is per user and can be run again; it installs a version side by side
# with any other already present and removes nothing.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)
$toolchain = Import-PowerShellDataFile ./ci/toolchain.psd1

foreach ($name in $toolchain.Modules.Keys) {
    $version = $toolchain.Modules[$name]
    if (Get-Module -ListAvailable $name | Where-Object Version -eq ([version]$version)) {
        Write-Host "$name $version`: present"
    }
    else {
        Write-Host "$name $version`: installing"
        Install-Module $name -RequiredVersion $version -Scope CurrentUser -Force -SkipPublisherCheck -AllowClobber
    }
}

# Windows PowerShell 5.1 runs the test phase too (test-desktop), and keeps its own modules.
if (Get-Command powershell.exe -ErrorAction SilentlyContinue) {
    $pester = $toolchain.Modules['Pester']
    & powershell.exe -NoProfile -Command @"
        if (Get-Module -ListAvailable Pester | Where-Object { `$_.Version -eq [version]'$pester' }) { 'Pester $pester (Windows PowerShell 5.1): present' }
        else { 'Pester $pester (Windows PowerShell 5.1): installing'; Install-Module Pester -RequiredVersion $pester -Scope CurrentUser -Force -SkipPublisherCheck }
"@
    if ($LASTEXITCODE) { throw 'installing Pester for Windows PowerShell 5.1 failed' }
}

# cocogitto, for the commit-msg hook.
$cog = $toolchain.Tools.cocogitto
$exe = Join-Path $PWD ".tools/cog$(if ($IsWindows) { '.exe' })"
$have = if (Test-Path $exe) { (& $exe --version) -replace '^cog\s+', '' } else { '' }
if ($have -eq $cog.Version) { Write-Host "cocogitto $($cog.Version): present" }
else {
    if ($IsWindows) { $asset = "cocogitto-$($cog.Version)-x86_64-pc-windows-msvc.tar.gz"; $digest = $cog.Windows }
    elseif ($IsLinux) { $asset = "cocogitto-$($cog.Version)-x86_64-unknown-linux-musl.tar.gz"; $digest = $cog.Linux }
    else { throw 'no cocogitto build is recorded in ci/toolchain.psd1 for this platform' }
    Write-Host "cocogitto $($cog.Version): installing"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "cog-$([guid]::NewGuid().ToString('N'))"
    $archive = Join-Path $tmp $asset
    New-Item -ItemType Directory -Force (Join-Path $tmp 'unpacked') | Out-Null
    try {
        Invoke-WebRequest "https://github.com/cocogitto/cocogitto/releases/download/$($cog.Version)/$asset" -OutFile $archive
        $got = (Get-FileHash $archive -Algorithm SHA256).Hash.ToLower()
        if ($got -ne $digest) { throw "cocogitto archive digest is $got, not $digest" }
        # Windows' own tar, by path: from Git Bash, GNU tar comes first on PATH, and it reads
        # the C: of a Windows path as the name of a remote host.
        $tar = if ($IsWindows) { Join-Path $env:SystemRoot 'System32\tar.exe' } else { 'tar' }
        & $tar -xzf $archive -C (Join-Path $tmp 'unpacked')
        if ($LASTEXITCODE) { throw 'could not unpack the cocogitto archive' }
        New-Item -ItemType Directory -Force (Split-Path $exe -Parent) | Out-Null
        $unpacked = Get-ChildItem (Join-Path $tmp 'unpacked') -Recurse -File -Filter (Split-Path $exe -Leaf) | Select-Object -First 1
        Copy-Item $unpacked.FullName $exe -Force
    }
    finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host "cocogitto $((& $exe --version) -replace '^cog\s+', ''): installed"
}

git config core.hooksPath .githooks
Write-Host 'hooks: git now runs .githooks/pre-push and .githooks/commit-msg'
