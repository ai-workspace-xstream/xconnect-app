#!/usr/bin/env pwsh
[CmdletBinding()]
param(
    [string]$RuntimeBundleDir = "",
    [string]$PayloadManifestPath = "",
    [string]$OutputPath = "",
    [string]$Arch = "x64",
    [string]$Variant = "windows-x64-standard"
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "windows_bundle_utils.ps1")

$resolved = Resolve-XConnectWindowsRuntimeBundle `
    -RuntimeBundleDir $RuntimeBundleDir `
    -PayloadManifestPath $PayloadManifestPath `
    -Arch $Arch `
    -Variant $Variant

$bundleDir = $resolved.RuntimeBundleDir
$manifestPath = $resolved.PayloadManifestPath

if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = Join-Path $PSScriptRoot "..\build\windows\$Arch\packages\xconnect-windows.zip"
}
$zipPath = [System.IO.Path]::GetFullPath($OutputPath)
$outputDir = Split-Path -Parent $zipPath
if ($outputDir.TrimEnd('\') -ieq $bundleDir.TrimEnd('\')) {
    throw "ZIP output path must be outside the immutable runtime bundle directory: $bundleDir"
}

New-Item -ItemType Directory -Force -Path $outputDir | Out-Null
if (Test-Path -LiteralPath $zipPath) {
    Remove-Item -LiteralPath $zipPath -Force
}

Compress-Archive -Path (Join-Path $bundleDir "*") -DestinationPath $zipPath -Force

if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) {
    throw "Error: Zip package not created: $zipPath"
}

# Post-package verification: ensure every required runtime file is present and
# matches the immutable runtime bundle, with zero foreign installer files.
$archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $entryMap = @{}
    foreach ($entry in $archive.Entries) {
        $norm = $entry.FullName -replace '\\', '/'
        $entryMap[$norm] = $entry
        if ($norm -match '\.(zip|msi|msix|msixbundle|appx|appxbundle)$') {
            throw "Unexpected nested archive or installer inside ZIP: $norm"
        }
    }

    foreach ($relPath in (Get-XConnectRequiredWindowsRuntimeFiles -IncludeVcRuntime:$true)) {
        if (-not $entryMap.ContainsKey($relPath) -or $entryMap[$relPath].Length -le 0) {
            throw "Missing or empty required payload inside Windows ZIP: $relPath"
        }
    }
} finally {
    $archive.Dispose()
}

Assert-XConnectWindowsRuntimeBundleUnchanged -RuntimeBundleDir $bundleDir -PayloadManifestPath $manifestPath

Invoke-XConnectRecordArtifactProvenance `
    -ArtifactPath $zipPath `
    -PayloadManifestPath $manifestPath `
    -Channel "github-direct" `
    -Format "zip" `
    -AllowedDiffs @("outer-wrapper")

Invoke-XConnectVerifyArtifactProvenance `
    -ArtifactPath $zipPath `
    -PayloadManifestPath $manifestPath `
    -Arch $Arch `
    -Variant $Variant `
    -Channel "github-direct" `
    -Format "zip" `
    -AllowedDiffs @("outer-wrapper")

Write-Host "Package created and verified successfully: $zipPath"
