#!/usr/bin/env pwsh
[CmdletBinding()]
param(
    [switch]$Store,
    [string]$IdentityName,
    [string]$Publisher,
    [string]$PublisherDisplayName,
    [string]$RuntimeBundleDir = "",
    [string]$PayloadManifestPath = "",
    [string]$OutputDir = "",
    [string]$Arch = "x64",
    [string]$Variant = "windows-x64-standard"
)

$ErrorActionPreference = "Stop"

$identityArgs = @()
if ($Store) {
    if ($IdentityName -notmatch '^[A-Za-z0-9.-]{3,50}$' -or
        $IdentityName -eq 'XConnectTeam.XConnect' -or
        $Publisher -notmatch '^CN=\S' -or
        [string]::IsNullOrWhiteSpace($PublisherDisplayName)) {
        throw 'Supply IdentityName, Publisher and PublisherDisplayName exactly as shown in Partner Center Product identity.'
    }
    $identityArgs = @('--store', '--sign-msix=false', "--identity-name=$IdentityName",
        "--publisher=$Publisher", "--publisher-display-name=$PublisherDisplayName")
} elseif ($IdentityName -or $Publisher -or $PublisherDisplayName) {
    throw 'Partner Center identity parameters require -Store.'
}

if (-not $IsWindows) {
    throw 'MSIX packaging requires PowerShell 7 on Windows.'
}

. (Join-Path $PSScriptRoot 'windows_bundle_utils.ps1')

$projectRoot = Get-XConnectProjectRoot
Push-Location $projectRoot
try {
    $versionInfo = Get-XConnectPubspecVersionInfo
    $msixVersion = if ($Store) { $versionInfo.StoreMsixVersion } else { $versionInfo.LocalMsixVersion }

    # Single-compile contract:
    # - When -RuntimeBundleDir is provided, NEVER recompile Flutter or Go; package
    #   directly from that immutable runtime bundle.
    # - When omitted (standalone local usage), delegate to the single canonical
    #   prepare_windows_runtime.ps1 stage.
    if ([string]::IsNullOrWhiteSpace($RuntimeBundleDir)) {
        $prepareScript = Join-Path $PSScriptRoot 'prepare_windows_runtime.ps1'
        $defaultBundle = Get-XConnectWindowsRuntimeBundleDir -Arch $Arch -Variant $Variant
        $defaultManifest = if ([string]::IsNullOrWhiteSpace($PayloadManifestPath)) {
            Get-XConnectWindowsPayloadManifestPath -Arch $Arch -Variant $Variant
        } else {
            $PayloadManifestPath
        }
        & $prepareScript `
            -RuntimeBundleDir $defaultBundle `
            -PayloadManifestPath $defaultManifest `
            -Arch $Arch `
            -Variant $Variant
        $bundleDir = $defaultBundle
        $manifestPath = $defaultManifest
    } else {
        $resolved = Resolve-XConnectWindowsRuntimeBundle `
            -RuntimeBundleDir $RuntimeBundleDir `
            -PayloadManifestPath $PayloadManifestPath `
            -Arch $Arch `
            -Variant $Variant
        $bundleDir = $resolved.RuntimeBundleDir
        $manifestPath = $resolved.PayloadManifestPath
    }

    Assert-XConnectWindowsRuntimeBundle -BundleDir $bundleDir

    # `dart run msix:create --build-windows=false` always packs from
    # `build/windows/x64/runner/Release` and mutates that directory in place
    # (AppxManifest.xml, Images/, resources*.pri, VCLibs). Keep $bundleDir
    # strictly immutable by copying it into a clean staging runner/Release dir.
    $msixStagingDir = Get-XConnectWindowsReleaseDir
    if ($msixStagingDir.TrimEnd('\') -ieq $bundleDir.TrimEnd('\')) {
        throw "RuntimeBundleDir must be separate from $msixStagingDir so msix:create cannot mutate the immutable runtime bundle."
    }

    if (Test-Path -LiteralPath $msixStagingDir) {
        Remove-Item -LiteralPath $msixStagingDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $msixStagingDir | Out-Null
    Get-ChildItem -LiteralPath $bundleDir -Force | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $msixStagingDir $_.Name) -Recurse -Force
    }

    Assert-XConnectWindowsRuntimeBundle -BundleDir $msixStagingDir

    # Ensure Dart package resolution exists for `dart run msix:create` without
    # triggering any Flutter/Go compilation.
    if (-not (Test-Path -LiteralPath (Join-Path $projectRoot '.dart_tool\package_config.json') -PathType Leaf)) {
        flutter pub get
        if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency resolution failed for msix tool.' }
    }

    $resolvedOutputDir = if ([string]::IsNullOrWhiteSpace($OutputDir)) {
        Join-Path $projectRoot "build\windows\$Arch\msix"
    } else {
        [System.IO.Path]::GetFullPath($OutputDir)
    }
    $outputDirInfo = New-Item -ItemType Directory -Force -Path $resolvedOutputDir
    $candidateDir = New-Item -ItemType Directory -Path (Join-Path $outputDirInfo.FullName ([guid]::NewGuid().ToString()))
    $outputName = if ($Store) { "xconnect-store-$Arch-$msixVersion" } else { "xconnect-local-$Arch-$msixVersion" }

    # msix:build only prepares files. create also packs them.
    dart run msix:create "--architecture=$Arch" --build-windows=false --install-certificate=false `
        "--version=$msixVersion" "--output-path=$($candidateDir.FullName)" "--output-name=$outputName" @identityArgs
    if ($LASTEXITCODE -ne 0) { throw 'MSIX creation failed.' }

    $packagePath = Join-Path $candidateDir.FullName "$outputName.msix"
    $coreFiles = Get-XConnectRequiredWindowsCoreFiles
    $vcFiles = Get-XConnectRequiredWindowsVcRuntimeFiles
    $expectedEntries = Get-XConnectDirectoryPayloadEntries -RootDir $bundleDir
    $expectedHashByPath = @{}
    foreach ($e in $expectedEntries) {
        $expectedHashByPath[$e.path] = $e.sha256
    }

    $archive = [IO.Compression.ZipFile]::OpenRead($packagePath)
    try {
        foreach ($file in ($coreFiles + $vcFiles)) {
            $entry = $archive.GetEntry($file)
            if (-not $entry -or $entry.Length -eq 0) { throw "Missing MSIX payload: $file" }
        }

        # Verify byte-for-byte SHA-256 identity against the immutable runtime bundle
        # for every application/core/Flutter asset file (excluding VC CRT DLLs which
        # msix:create may refresh from the same VS redist).
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            foreach ($entryInfo in $expectedEntries) {
                $relPath = $entryInfo.path
                if ($vcFiles -contains $relPath) {
                    continue
                }
                $zipEntry = $archive.GetEntry($relPath)
                if (-not $zipEntry -or $zipEntry.Length -eq 0) {
                    throw "Immutable runtime bundle file missing from MSIX: $relPath"
                }
                $stream = $zipEntry.Open()
                try {
                    $digest = $sha256.ComputeHash($stream)
                    $actualHash = ([System.BitConverter]::ToString($digest)).Replace('-', '').ToLowerInvariant()
                } finally {
                    $stream.Dispose()
                }
                if ($actualHash -cne $expectedHashByPath[$relPath]) {
                    throw "MSIX payload hash mismatch vs immutable runtime bundle for ${relPath}: expected $($expectedHashByPath[$relPath]), got $actualHash"
                }
            }
        } finally {
            $sha256.Dispose()
        }

        $manifestEntry = $archive.GetEntry('AppxManifest.xml')
        if (-not $manifestEntry) { throw 'Missing MSIX manifest.' }
        $reader = [IO.StreamReader]::new($manifestEntry.Open())
        try { [xml]$manifest = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $identity = $manifest.Package.Identity
        if (-not $identity -or $identity.GetAttribute('Version') -cne $msixVersion -or
            $identity.GetAttribute('ProcessorArchitecture') -cne $Arch) {
            throw 'MSIX manifest version or architecture does not match the requested package.'
        }
        if ($Store -and ($identity.GetAttribute('Name') -cne $IdentityName -or
            $identity.GetAttribute('Publisher') -cne $Publisher -or
            $manifest.Package.Properties.PublisherDisplayName -cne $PublisherDisplayName)) {
            throw 'MSIX manifest identity does not match the supplied Partner Center identity.'
        }
        $capabilities = $manifest.SelectNodes("//*[local-name()='Capabilities']/*")
        foreach ($name in @('internetClient', 'runFullTrust')) {
            if ($name -cnotin ($capabilities | ForEach-Object { $_.GetAttribute('Name') })) {
                throw "Missing MSIX capability: $name"
            }
        }
        if ($Store -and $archive.GetEntry('AppxSignature.p7x')) {
            throw 'The Store package must be unsigned.'
        }
    } finally {
        $archive.Dispose()
    }

    $validatedPath = Join-Path $outputDirInfo.FullName "$outputName.msix"
    Move-Item -LiteralPath $packagePath -Destination $validatedPath -Force
    Remove-Item -LiteralPath $candidateDir.FullName -Recurse -Force

    Assert-XConnectWindowsRuntimeBundleUnchanged -RuntimeBundleDir $bundleDir -PayloadManifestPath $manifestPath

    $channel = if ($Store) { 'microsoft-store' } else { 'local-msix' }
    $allowedDiffs = if ($Store) {
        @('outer-wrapper', 'store-metadata')
    } else {
        @('outer-wrapper', 'store-metadata', 'signature')
    }
    $extraMeta = @{ msixVersion = $msixVersion }
    if ($Store) {
        $extraMeta['identityName'] = $IdentityName
        $extraMeta['publisher'] = $Publisher
        $extraMeta['publisherDisplayName'] = $PublisherDisplayName
    }

    Invoke-XConnectRecordArtifactProvenance `
        -ArtifactPath $validatedPath `
        -PayloadManifestPath $manifestPath `
        -Channel $channel `
        -Format 'msix' `
        -AllowedDiffs $allowedDiffs `
        -Metadata $extraMeta

    Invoke-XConnectVerifyArtifactProvenance `
        -ArtifactPath $validatedPath `
        -PayloadManifestPath $manifestPath `
        -Arch $Arch `
        -Variant $Variant `
        -Channel $channel `
        -Format 'msix' `
        -AllowedDiffs $allowedDiffs

    Write-Host "Validated MSIX: $validatedPath"
} finally {
    Pop-Location
}
