#!/usr/bin/env pwsh
[CmdletBinding()]
param(
    [switch]$SkipCompile,
    [string]$SourceReleaseDir = "",
    [string]$RuntimeBundleDir = "",
    [string]$PayloadManifestPath = "",
    [string]$Arch = "x64",
    [string]$Variant = "windows-x64-standard",
    [string]$BuildRunId = "",
    [string]$GitCommitSha = "",
    [string]$GitRef = "",
    [switch]$AllowMissingVcRuntime
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "windows_bundle_utils.ps1")

$projectRoot = Get-XConnectProjectRoot
Push-Location $projectRoot
try {
    if (-not $SkipCompile) {
        $branchName = if ($env:BRANCH) { $env:BRANCH } elseif ($env:BRANCH_NAME) { $env:BRANCH_NAME } else { (git rev-parse --abbrev-ref HEAD 2>$null) }
        if ([string]::IsNullOrWhiteSpace($branchName)) { $branchName = "unknown" }
        $buildId = if ($env:BUILD_ID) { $env:BUILD_ID } else { (git rev-parse --short=7 HEAD 2>$null) }
        if ([string]::IsNullOrWhiteSpace($buildId)) { $buildId = "0000000" }
        $buildDate = if ($env:BUILD_DATE) { $env:BUILD_DATE } else { (Get-Date -Format "yyyy-MM-dd") }
        $accountDeletionEnabled = if ($env:XCONNECT_ACCOUNT_DELETION_ENABLED) { $env:XCONNECT_ACCOUNT_DELETION_ENABLED } else { "true" }

        Write-Host ">>> Compiling Windows Go bridge/core + Flutter release once for variant $Variant ..."
        flutter pub get
        if ($LASTEXITCODE -ne 0) { throw "Flutter dependency resolution failed." }

        bash ./build_scripts/build_windows.sh
        if ($LASTEXITCODE -ne 0) { throw "Windows Go bridge/core build failed." }

        flutter build windows --release `
            "--dart-define=BRANCH_NAME=$branchName" `
            "--dart-define=BUILD_ID=$buildId" `
            "--dart-define=BUILD_DATE=$buildDate" `
            "--dart-define=XCONNECT_ACCOUNT_DELETION_ENABLED=$accountDeletionEnabled"
        if ($LASTEXITCODE -ne 0) { throw "Flutter Windows release build failed." }
    }

    $result = New-XConnectWindowsRuntimeBundle `
        -SourceReleaseDir $SourceReleaseDir `
        -RuntimeBundleDir $RuntimeBundleDir `
        -PayloadManifestPath $PayloadManifestPath `
        -Arch $Arch `
        -Variant $Variant `
        -BuildRunId $BuildRunId `
        -GitCommitSha $GitCommitSha `
        -GitRef $GitRef `
        -AllowMissingVcRuntime:$AllowMissingVcRuntime

    Write-Host "Windows immutable runtime bundle ready: $($result.RuntimeBundleDir)"
    Write-Host "Windows pre-package payload manifest:   $($result.PayloadManifestPath)"
} finally {
    Pop-Location
}
