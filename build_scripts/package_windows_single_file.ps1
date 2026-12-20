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

$portableDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\build\windows\$Arch\portable"))
$runtimeDir = Join-Path $portableDir "runtime"
$launcherSrcDir = Join-Path $portableDir "launcher-src"
$payloadZip = Join-Path $portableDir "payload.zip"
$portableExe = if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    Join-Path $portableDir "xconnect-windows-portable.exe"
} else {
    [System.IO.Path]::GetFullPath($OutputPath)
}
$innerExeName = "xconnect_runtime.exe"

$outputDir = Split-Path -Parent $portableExe
if ($outputDir.TrimEnd('\') -ieq $bundleDir.TrimEnd('\')) {
    throw "Portable EXE output path must be outside the immutable runtime bundle directory: $bundleDir"
}

New-Item -ItemType Directory -Force -Path $portableDir | Out-Null
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null

if (Test-Path -LiteralPath $runtimeDir) {
    Remove-Item -LiteralPath $runtimeDir -Recurse -Force
}
if (Test-Path -LiteralPath $launcherSrcDir) {
    Remove-Item -LiteralPath $launcherSrcDir -Recurse -Force
}
if (Test-Path -LiteralPath $payloadZip) {
    Remove-Item -LiteralPath $payloadZip -Force
}

New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null
New-Item -ItemType Directory -Force -Path $launcherSrcDir | Out-Null

Get-ChildItem -LiteralPath $bundleDir -Force | ForEach-Object {
    if ($_.PSIsContainer) {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $runtimeDir $_.Name) -Recurse -Force
    } elseif ($_.Name -eq "xconnect.exe") {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $runtimeDir $innerExeName) -Force
    } else {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $runtimeDir $_.Name) -Force
    }
}

Compress-Archive -Path (Join-Path $runtimeDir "*") -DestinationPath $payloadZip -Force

# Verify embedded payload.zip contains every required runtime file before building launcher.
$archive = [System.IO.Compression.ZipFile]::OpenRead($payloadZip)
try {
    $entryMap = @{}
    foreach ($entry in $archive.Entries) {
        $entryMap[($entry.FullName -replace '\\', '/')] = $entry
    }
    foreach ($relPath in (Get-XConnectRequiredWindowsRuntimeFiles -IncludeVcRuntime:$true)) {
        $expectedRel = if ($relPath -eq "xconnect.exe") { $innerExeName } else { $relPath }
        if (-not $entryMap.ContainsKey($expectedRel) -or $entryMap[$expectedRel].Length -le 0) {
            throw "Missing or empty required payload inside portable payload.zip: $expectedRel"
        }
    }
} finally {
    $archive.Dispose()
}

Copy-Item (Join-Path $PSScriptRoot "..\tools\windows-portable-launcher\*") `
    -Destination $launcherSrcDir -Recurse -Force
Copy-Item -LiteralPath $payloadZip -Destination (Join-Path $launcherSrcDir "payload.zip") -Force

$goCommand = Get-Command go -ErrorAction SilentlyContinue
if (-not $goCommand) {
    throw "go not found in PATH. Install Go or add it to PATH before building the single-file Windows launcher."
}

Push-Location $launcherSrcDir
try {
    & $goCommand.Source build -mod=readonly -buildvcs=false -trimpath -ldflags "-s -w -H=windowsgui" -o $portableExe .
    if ($LASTEXITCODE -ne 0) {
        throw "go build failed with exit code $LASTEXITCODE"
    }
}
finally {
    Pop-Location
}

if (-not (Test-Path -LiteralPath $portableExe -PathType Leaf)) {
    throw "Single-file launcher was not created: $portableExe"
}

Assert-XConnectWindowsRuntimeBundleUnchanged -RuntimeBundleDir $bundleDir -PayloadManifestPath $manifestPath

Invoke-XConnectRecordArtifactProvenance `
    -ArtifactPath $portableExe `
    -PayloadManifestPath $manifestPath `
    -Channel "github-direct" `
    -Format "exe" `
    -AllowedDiffs @("outer-wrapper", "portable-launcher") `
    -Metadata @{ innerExeName = $innerExeName }

Invoke-XConnectVerifyArtifactProvenance `
    -ArtifactPath $portableExe `
    -PayloadManifestPath $manifestPath `
    -Arch $Arch `
    -Variant $Variant `
    -Channel "github-direct" `
    -Format "exe" `
    -AllowedDiffs @("outer-wrapper", "portable-launcher")

Write-Host "Single-file launcher created and verified successfully: $portableExe"
