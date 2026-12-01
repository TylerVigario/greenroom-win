# Packs the module into the one file a release publishes, deterministically.
#
#   pwsh ./ci/pack.ps1 -OutputDirectory <dir>     -> <dir>/Greenroom.<version>.nupkg
#
# Run by the `package` job on every pull request and by release.yml, so a pull request
# builds the package the way a release does. The same commit packed by the same toolchain
# gives the same bytes, so a rebuild from a release's tag can be compared with the file
# the gallery serves.
#
# FROM THE COMMIT, NOT THE WORKING TREE. The module's files are read with `git archive`,
# so what is packed is the committed bytes: a stray edit or an untracked file cannot reach
# the package. `git archive` applies the checkout's line-ending conversion, which on Windows
# turns this repository's LF into CRLF, so it runs with core.autocrlf off and core.eol lf.
#
# THE LICENCE GOES INSIDE. A copy taken from the gallery or a release never sees the tree,
# so LICENSE is packed beside the manifest and installs with the module.
#
# WHAT Compress-PSResource LEAVES NON-DETERMINISTIC, and what this does about it:
#   * every entry's timestamp is the file's mtime, or the moment of packing for the
#     metadata it generates. The package is rewritten with one fixed timestamp.
#   * the core-properties record names the OS that packed it (lastModifiedBy carries the
#     NuGet.Packaging version, then ";<OS version>;<runtime>"), so a runner image update
#     changes the bytes. The OS and runtime are cut; the NuGet.Packaging version stays,
#     and it is fixed by the PSResourceGet version ci/toolchain.psd1 names.
#   * the XML it generates (the nuspec, the content types, the relationships and the core
#     properties) is written with the OS's newline, CRLF on Windows and LF elsewhere, the
#     release notes inside the nuspec included. Those four entries are normalised to LF.
#   * compression depends on the runtime's zlib, and the zip headers name the host OS.
#     The package is rewritten by the small writer below: entries stored, in ordinal
#     order, with an MS-DOS host and no extra fields, so nothing in it depends on the
#     machine that wrote it.
# Write-Host reports to the person or log watching a pack; nothing consumes its output.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutputDirectory,
    # The commit to pack. HEAD by default; the release packs its version commit.
    [string]$Revision = 'HEAD',
    # Also install the package from a temporary local repository, to prove PSResourceGet
    # reads it. Used in CI, where registering a repository touches nothing that lasts.
    [switch]$Validate
)

$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

$toolchain = Import-PowerShellDataFile ./ci/toolchain.psd1
$psrg = $toolchain.Modules['Microsoft.PowerShell.PSResourceGet']
if (-not (Get-Module -ListAvailable Microsoft.PowerShell.PSResourceGet | Where-Object Version -eq ([version]$psrg))) {
    throw "Microsoft.PowerShell.PSResourceGet $psrg is not installed. just setup, or: Install-Module Microsoft.PowerShell.PSResourceGet -RequiredVersion $psrg -Scope CurrentUser"
}
Import-Module Microsoft.PowerShell.PSResourceGet -RequiredVersion $psrg -Force

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

public static class StoredZip {
    static readonly uint[] Table = BuildTable();
    static uint[] BuildTable() {
        var t = new uint[256];
        for (uint n = 0; n < 256; n++) {
            uint c = n;
            for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
            t[n] = c;
        }
        return t;
    }
    static uint Crc(byte[] data) {
        uint c = 0xFFFFFFFFu;
        foreach (byte b in data) c = Table[(c ^ b) & 0xFF] ^ (c >> 8);
        return c ^ 0xFFFFFFFFu;
    }

    // 2000-01-01 00:00:00 in MS-DOS form: one timestamp for every entry.
    const ushort DosTime = 0;
    const ushort DosDate = ((2000 - 1980) << 9) | (1 << 5) | 1;

    public static void Write(string path, IList<string> names, IList<byte[]> contents) {
        using (var fs = new FileStream(path, FileMode.CreateNew))
        using (var w = new BinaryWriter(fs)) {
            var offsets = new List<uint>();
            var crcs = new List<uint>();
            for (int i = 0; i < names.Count; i++) {
                byte[] name = Encoding.UTF8.GetBytes(names[i]);
                byte[] data = contents[i];
                uint crc = Crc(data);
                offsets.Add((uint)fs.Position); crcs.Add(crc);
                w.Write(0x04034b50u); w.Write((ushort)10); w.Write((ushort)0x0800); w.Write((ushort)0);
                w.Write(DosTime); w.Write(DosDate); w.Write(crc);
                w.Write((uint)data.Length); w.Write((uint)data.Length);
                w.Write((ushort)name.Length); w.Write((ushort)0);
                w.Write(name); w.Write(data);
            }
            uint cdStart = (uint)fs.Position;
            for (int i = 0; i < names.Count; i++) {
                byte[] name = Encoding.UTF8.GetBytes(names[i]);
                uint size = (uint)contents[i].Length;
                w.Write(0x02014b50u); w.Write((ushort)20); w.Write((ushort)10); w.Write((ushort)0x0800); w.Write((ushort)0);
                w.Write(DosTime); w.Write(DosDate); w.Write(crcs[i]); w.Write(size); w.Write(size);
                w.Write((ushort)name.Length); w.Write((ushort)0); w.Write((ushort)0);
                w.Write((ushort)0); w.Write((ushort)0); w.Write(0u); w.Write(offsets[i]);
                w.Write(name);
            }
            uint cdSize = (uint)fs.Position - cdStart;
            w.Write(0x06054b50u); w.Write((ushort)0); w.Write((ushort)0);
            w.Write((ushort)names.Count); w.Write((ushort)names.Count);
            w.Write(cdSize); w.Write(cdStart); w.Write((ushort)0);
        }
    }
}
'@

$work = Join-Path ([IO.Path]::GetTempPath()) "greenroom-pack-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Force $work | Out-Null
try {
    # The committed module, byte for byte.
    $archive = Join-Path $work 'source.zip'
    git -c core.autocrlf=false -c core.eol=lf archive --format=zip -o $archive $Revision Greenroom LICENSE
    if ($LASTEXITCODE) { throw "git archive $Revision failed" }
    Expand-Archive -Path $archive -DestinationPath (Join-Path $work 'source')
    Move-Item (Join-Path $work 'source/LICENSE') (Join-Path $work 'source/Greenroom/LICENSE')

    $raw = Join-Path $work 'raw'
    New-Item -ItemType Directory -Force $raw | Out-Null
    Compress-PSResource -Path (Join-Path $work 'source/Greenroom') -DestinationPath $raw
    $packed = @(Get-ChildItem $raw -Filter *.nupkg)
    if ($packed.Count -ne 1) { throw "expected one package, found $($packed.Count)" }

    # Read every entry, normalise the one that names the machine, and write it again.
    Add-Type -AssemblyName System.IO.Compression
    $entries = [System.Collections.Generic.SortedDictionary[string, byte[]]]::new([StringComparer]::Ordinal)
    $zip = [IO.Compression.ZipFile]::OpenRead($packed[0].FullName)
    try {
        foreach ($e in $zip.Entries) {
            $ms = [IO.MemoryStream]::new()
            $s = $e.Open(); $s.CopyTo($ms); $s.Dispose()
            $bytes = $ms.ToArray()
            $generated = $e.FullName -in 'Greenroom.nuspec', '[Content_Types].xml', '_rels/.rels' -or
                         $e.FullName -like 'package/services/metadata/core-properties/*.psmdcp'
            if ($generated) {
                $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
                $text = [Text.UTF8Encoding]::new($false).GetString($bytes, ($bom ? 3 : 0), $bytes.Length - ($bom ? 3 : 0))
                $text = $text -replace "`r`n", "`n"
                $text = $text -replace '(<lastModifiedBy>[^;<]*)[^<]*(</lastModifiedBy>)', '$1$2'
                $bytes = [Text.UTF8Encoding]::new($bom).GetPreamble() + [Text.UTF8Encoding]::new($false).GetBytes($text)
            }
            $entries[$e.FullName] = $bytes
        }
    }
    finally { $zip.Dispose() }

    New-Item -ItemType Directory -Force $OutputDirectory | Out-Null
    $out = Join-Path (Resolve-Path $OutputDirectory) $packed[0].Name
    if (Test-Path $out) { Remove-Item $out -Force }
    [StoredZip]::Write($out, [string[]]$entries.Keys, [byte[][]]$entries.Values)

    $sha = (Get-FileHash $out -Algorithm SHA256).Hash.ToLower()
    Write-Host "packed $($packed[0].Name) sha256:$sha from $(git rev-parse --short $Revision)"

    if ($Validate) {
        $repo = "greenroom-pack-check-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        Register-PSResourceRepository -Name $repo -Uri (Split-Path $out -Parent) -Trusted
        try {
            $save = Join-Path $work 'saved'
            New-Item -ItemType Directory -Force $save | Out-Null
            Save-PSResource -Name Greenroom -Repository $repo -Path $save -TrustRepository
            $manifest = Get-ChildItem $save -Recurse -Filter Greenroom.psd1 | Select-Object -First 1
            if (-not $manifest) { throw 'the saved package holds no Greenroom.psd1' }
            $m = Test-ModuleManifest $manifest.FullName
            Write-Host "validated: PSResourceGet saved Greenroom $($m.Version) from the package"
        }
        finally { Unregister-PSResourceRepository -Name $repo }
    }

    if ($env:GITHUB_OUTPUT) {
        "nupkg=$out" | Out-File -FilePath $env:GITHUB_OUTPUT -Append
        "sha256=$sha" | Out-File -FilePath $env:GITHUB_OUTPUT -Append
    }
    if ($env:GITHUB_STEP_SUMMARY) {
        "Packed ``$($packed[0].Name)``, sha256 ``$sha``, from ``$(git rev-parse $Revision)``." |
            Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append
    }
}
finally { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
