Set-Variable -Name XConnectWintunVersion -Option ReadOnly -Value "0.14.1"
Set-Variable -Name XConnectWintunSha256 -Option ReadOnly -Value "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"
Set-Variable -Name XConnectWintunZipUrl -Option ReadOnly -Value "https://www.wintun.net/builds/wintun-0.14.1.zip"

function Get-XConnectProjectRoot {
    return (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
}

function ConvertTo-XConnectMsiVersion {
    param([Parameter(Mandatory = $true)][string]$Version)

    # MSI compares only three fields. BUILD is globally increasing in pubspec;
    # keep it in the third field so build-only releases upgrade correctly.
    if ($Version -notmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\+(0|[1-9][0-9]*)$') {
        throw "Expected pubspec version X.Y.Z+BUILD."
    }
    $major = $Matches[1]
    $minor = $Matches[2]
    $build = $Matches[4]
    foreach ($part in @(@($major, 255), @($minor, 255), @($build, 65535))) {
        $number = 0L
        if (-not [long]::TryParse($part[0], [ref]$number) -or $number -gt $part[1]) {
            throw "MSI version fields must fit major/minor 0..255 and BUILD 0..65535."
        }
    }
    return "$major.$minor.$build"
}

function ConvertTo-XConnectMsixVersion {
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [switch]$Store
    )

    if ($Version -notmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\+(0|[1-9][0-9]*)$') {
        throw "Expected pubspec version X.Y.Z+BUILD."
    }
    $major = $Matches[1]
    $minor = $Matches[2]
    $patch = $Matches[3]
    $build = $Matches[4]

    # Preserve build-only upgrades while reserving the fourth Store field.
    $msixVersion = if ($Store) { "$major.$minor.$build.0" } else { "$major.$minor.$patch.$build" }
    foreach ($part in $msixVersion.Split('.')) {
        $number = 0L
        if (-not [long]::TryParse($part, [ref]$number) -or $number -gt 65535) {
            throw "MSIX version fields must fit 0..65535: $msixVersion"
        }
    }
    if ($major -eq '0') {
        throw "MSIX major version must be nonzero."
    }
    return $msixVersion
}

function Get-XConnectPubspecVersionInfo {
    $projectRoot = Get-XConnectProjectRoot
    $pubspecPath = Join-Path $projectRoot "pubspec.yaml"
    $versionLine = Select-String -Path $pubspecPath -Pattern '^version:\s*(\S+)\s*$' | Select-Object -First 1
    if (-not $versionLine) {
        throw "Unable to find version in $pubspecPath"
    }

    $rawVersion = $versionLine.Matches[0].Groups[1].Value.Trim()
    if ($rawVersion -notmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\+(0|[1-9][0-9]*)$') {
        throw "Expected pubspec version X.Y.Z+BUILD, got: $rawVersion"
    }

    return [PSCustomObject]@{
        Raw              = $rawVersion
        AppVersion       = "$($Matches[1]).$($Matches[2]).$($Matches[3])"
        BuildNumber      = $Matches[4]
        Major            = $Matches[1]
        Minor            = $Matches[2]
        Patch            = $Matches[3]
        MsiVersion       = (ConvertTo-XConnectMsiVersion -Version $rawVersion)
        StoreMsixVersion = (ConvertTo-XConnectMsixVersion -Version $rawVersion -Store)
        LocalMsixVersion = (ConvertTo-XConnectMsixVersion -Version $rawVersion)
    }
}

function Get-XConnectWindowsReleaseDir {
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\build\windows\x64\runner\Release"))
}

function Get-XConnectWindowsRuntimeBundleDir {
    param(
        [string]$Arch = "x64",
        [string]$Variant = "windows-x64-standard"
    )

    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\build\windows\$Arch\runtime-bundle\$Variant"))
}

function Get-XConnectWindowsPayloadManifestPath {
    param(
        [string]$Arch = "x64",
        [string]$Variant = "windows-x64-standard"
    )

    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\build\windows\$Arch\payload-manifest-windows-$Arch-$Variant.json"))
}

function Get-XConnectRequiredWindowsCoreFiles {
    return @(
        "xconnect.exe",
        "flutter_windows.dll",
        "libgo_native_bridge.dll",
        "bin/xconnect-core.exe",
        "wintun.dll",
        "bin/wintun.dll",
        "data/app.so",
        "data/icudtl.dat"
    )
}

function Get-XConnectRequiredWindowsVcRuntimeFiles {
    return @(
        "msvcp140.dll",
        "vcruntime140.dll",
        "vcruntime140_1.dll"
    )
}

function Get-XConnectRequiredWindowsRuntimeFiles {
    param(
        [bool]$IncludeVcRuntime = $true
    )

    $files = @()
    $files += (Get-XConnectRequiredWindowsCoreFiles)
    if ($IncludeVcRuntime) {
        $files += (Get-XConnectRequiredWindowsVcRuntimeFiles)
    }
    return $files
}

function Copy-XConnectBridgeDll {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir
    )

    $source = Join-Path $PSScriptRoot "..\bindings\libgo_native_bridge.dll"
    if (-not (Test-Path $source)) {
        throw "libgo_native_bridge.dll not found at $source"
    }

    Copy-Item $source -Destination (Join-Path $ReleaseDir "libgo_native_bridge.dll") -Force
    Write-Host "Copied bridge DLL: $source"
}

function Copy-XConnectCoreExe {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir
    )

    $binDir = Join-Path $ReleaseDir "bin"
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null

    $dest = Join-Path $binDir "xconnect-core.exe"
    $source = Join-Path $PSScriptRoot "..\bindings\xconnect-core.exe"
    if (Test-Path $source) {
        Copy-Item $source -Destination $dest -Force
        Write-Host "Copied core executable: $source -> $dest"
    } elseif (-not (Test-Path $dest)) {
        throw "xconnect-core.exe not found at $source or $dest"
    }
}

function Get-XConnectVcRedistDir {
    $candidates = @()

    $programFilesX86 = if (${env:ProgramFiles(x86)}) { ${env:ProgramFiles(x86)} } else { "C:\Program Files (x86)" }
    $vsWhere = Join-Path $programFilesX86 "Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vsWhere) {
        try {
            $vsInstall = (& $vsWhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null | Select-Object -First 1)
            if (-not [string]::IsNullOrWhiteSpace($vsInstall)) {
                $msvcRedist = Join-Path $vsInstall "VC\Redist\MSVC"
                if (Test-Path $msvcRedist) {
                    $verDirs = Get-ChildItem -Path $msvcRedist -Directory -ErrorAction SilentlyContinue |
                        Sort-Object Name -Descending
                    foreach ($entry in $verDirs) {
                        $candidates += (Join-Path $entry.FullName "x64\Microsoft.VC145.CRT")
                        $candidates += (Join-Path $entry.FullName "x64\Microsoft.VC143.CRT")
                        $candidates += (Join-Path $entry.FullName "x64\Microsoft.VC142.CRT")
                    }
                }
            }
        } catch {
            # Fall through to standard redist probing.
        }
    }

    if ($env:VCToolsRedistDir) {
        $candidates += (Join-Path $env:VCToolsRedistDir "x64\Microsoft.VC145.CRT")
        $candidates += (Join-Path $env:VCToolsRedistDir "x64\Microsoft.VC143.CRT")
    }

    $vsRoots = @(
        "C:\Program Files\Microsoft Visual Studio",
        "C:\Program Files (x86)\Microsoft Visual Studio"
    )
    foreach ($vsRoot in $vsRoots) {
        if (-not (Test-Path $vsRoot)) {
            continue
        }
        $msvcDirs = Get-ChildItem -Path $vsRoot -Filter "MSVC" -Directory -Recurse -Depth 3 -ErrorAction SilentlyContinue
        foreach ($msvcDir in $msvcDirs) {
            if ($msvcDir.FullName -notmatch '\\VC\\Redist\\MSVC$') {
                continue
            }
            $verDirs = Get-ChildItem -Path $msvcDir.FullName -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending
            foreach ($entry in $verDirs) {
                $candidates += (Join-Path $entry.FullName "x64\Microsoft.VC145.CRT")
                $candidates += (Join-Path $entry.FullName "x64\Microsoft.VC143.CRT")
                $candidates += (Join-Path $entry.FullName "x64\Microsoft.VC142.CRT")
            }
        }
    }

    if ($env:SystemRoot) {
        $candidates += (Join-Path $env:SystemRoot "System32")
    }

    foreach ($dir in $candidates) {
        if ((Test-Path (Join-Path $dir "vcruntime140.dll")) -and
            (Test-Path (Join-Path $dir "vcruntime140_1.dll")) -and
            (Test-Path (Join-Path $dir "msvcp140.dll"))) {
            return $dir
        }
    }

    foreach ($dir in $candidates) {
        if ((Test-Path (Join-Path $dir "vcruntime140.dll")) -and (Test-Path (Join-Path $dir "msvcp140.dll"))) {
            return $dir
        }
    }

    return $null
}

function Copy-XConnectVcRuntime {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir,
        [switch]$Required
    )

    $redistDir = Get-XConnectVcRedistDir
    if (-not $redistDir) {
        if ($Required) {
            throw "Visual C++ redistributable directory not found (required for msvcp140.dll, vcruntime140.dll, vcruntime140_1.dll)."
        }
        Write-Warning "Visual C++ redistributable directory not found. Portable package may require the VC runtime to be installed on the target machine."
        return $null
    }

    foreach ($name in (Get-XConnectRequiredWindowsVcRuntimeFiles)) {
        $source = Join-Path $redistDir $name
        if (Test-Path $source) {
            Copy-Item $source -Destination (Join-Path $ReleaseDir $name) -Force
            Write-Host "Copied VC runtime: $source"
        } elseif ($Required) {
            throw "Required VC runtime DLL missing from ${redistDir}: $name"
        }
    }

    return $redistDir
}

function Get-XConnectWintunCacheDir {
    return Join-Path $env:LOCALAPPDATA "XConnect\cache\wintun\$XConnectWintunVersion"
}

function Resolve-XConnectWintunDll {
    $cacheDir = Get-XConnectWintunCacheDir
    $dllPath = Join-Path $cacheDir "wintun\bin\amd64\wintun.dll"
    if (Test-Path $dllPath) {
        return $dllPath
    }

    New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null

    $zipPath = Join-Path $cacheDir "wintun-$XConnectWintunVersion.zip"
    Invoke-WebRequest -Uri $XConnectWintunZipUrl -OutFile $zipPath

    $actualHash = (Get-FileHash $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $XConnectWintunSha256) {
        throw "Downloaded wintun.zip hash mismatch. Expected $XConnectWintunSha256, got $actualHash"
    }

    Expand-Archive -Path $zipPath -DestinationPath $cacheDir -Force

    if (-not (Test-Path $dllPath)) {
        throw "wintun.dll not found in downloaded archive: $dllPath"
    }

    return $dllPath
}

function Copy-XConnectWintunDll {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir
    )

    $source = Resolve-XConnectWintunDll
    # The Flutter executable is installed at the release root, while the
    # libXray helper is installed below bin/.  Windows resolves implicit DLL
    # loads from the loading executable's directory, not its parent, so the
    # helper must have wintun.dll beside xconnect-core.exe as well.
    $binDir = Join-Path $ReleaseDir "bin"
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null

    $destinations = @(
        (Join-Path $ReleaseDir "wintun.dll"),
        (Join-Path $binDir "wintun.dll")
    )

    foreach ($destination in $destinations) {
        Copy-Item $source -Destination $destination -Force
        Write-Host "Copied Wintun DLL: $source -> $destination"
    }
}

function Assert-XConnectWindowsRuntimeBundle {
    param(
        [Parameter(Mandatory = $true)][string]$BundleDir,
        [bool]$RequireVcRuntime = $true
    )

    if (-not (Test-Path -LiteralPath $BundleDir -PathType Container)) {
        throw "Windows runtime bundle directory not found: $BundleDir"
    }

    foreach ($relPath in (Get-XConnectRequiredWindowsRuntimeFiles -IncludeVcRuntime:$RequireVcRuntime)) {
        $fullPath = Join-Path $BundleDir ($relPath -replace '/', '\')
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
            throw "Missing required Windows runtime payload file: $relPath (in $BundleDir)"
        }
        $item = Get-Item -LiteralPath $fullPath
        if ($item.Length -le 0) {
            throw "Empty Windows runtime payload file: $relPath (in $BundleDir)"
        }
    }

    $assetsDir = Join-Path $BundleDir "data\flutter_assets"
    if (-not (Test-Path -LiteralPath $assetsDir -PathType Container)) {
        throw "Missing required Flutter assets directory: data/flutter_assets (in $BundleDir)"
    }
    $assetFiles = Get-ChildItem -LiteralPath $assetsDir -File -Recurse
    if (-not $assetFiles -or $assetFiles.Count -eq 0) {
        throw "Flutter assets directory is empty: data/flutter_assets (in $BundleDir)"
    }

    # Fail closed if packaging outputs or MSIX scratch files polluted the runtime bundle.
    $forbiddenExtensions = @(".zip", ".msi", ".msix", ".msixbundle", ".appx", ".appxbundle")
    $forbiddenRootNames = @("AppxManifest.xml", "AppxBlockMap.xml", "[Content_Types].xml", "AppxSignature.p7x", "Images")
    foreach ($rootName in $forbiddenRootNames) {
        $forbiddenPath = Join-Path $BundleDir $rootName
        if (Test-Path -LiteralPath $forbiddenPath) {
            throw "Runtime bundle is polluted with packaging artifact/metadata: $rootName (in $BundleDir)"
        }
    }
    $pollutedFiles = Get-ChildItem -LiteralPath $BundleDir -File -Recurse | Where-Object {
        ($forbiddenExtensions -contains $_.Extension.ToLowerInvariant()) -or
        ($_.Name -like "resources*.pri")
    } | Select-Object -First 1
    if ($pollutedFiles) {
        throw "Runtime bundle is polluted with foreign packaging artifact: $($pollutedFiles.FullName)"
    }
}

function Get-XConnectDirectoryPayloadEntries {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir
    )

    $resolvedRoot = [System.IO.Path]::GetFullPath($RootDir)
    $allFiles = Get-ChildItem -LiteralPath $resolvedRoot -File -Recurse
    $map = @{}
    $relPaths = New-Object 'System.Collections.Generic.List[string]'

    foreach ($file in $allFiles) {
        $rel = [System.IO.Path]::GetRelativePath($resolvedRoot, $file.FullName) -replace '\\', '/'
        $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $relPaths.Add($rel) | Out-Null
        $map[$rel] = [ordered]@{
            path   = $rel
            size   = [int64]$file.Length
            sha256 = $hash
        }
    }

    $relPaths.Sort([System.StringComparer]::Ordinal)
    $entries = New-Object 'System.Collections.Generic.List[object]'
    foreach ($rel in $relPaths) {
        $entries.Add($map[$rel]) | Out-Null
    }
    return $entries
}

function Get-XConnectBundleSha256 {
    param(
        [Parameter(Mandatory = $true)]$Entries
    )

    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in $Entries) {
        $lines.Add("$($entry.path):$($entry.size):$($entry.sha256)") | Out-Null
    }
    $canonical = if ($lines.Count -gt 0) { ($lines -join "`n") + "`n" } else { "" }
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $bytes = $utf8NoBom.GetBytes($canonical)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($digest)).Replace("-", "").ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-XConnectPythonCommand {
    foreach ($candidate in @("python3", "python")) {
        $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($cmd) {
            return $cmd.Source
        }
    }
    return $null
}

function Write-XConnectWindowsPayloadManifest {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeBundleDir,
        [Parameter(Mandatory = $true)][string]$ManifestPath,
        [string]$Arch = "x64",
        [string]$Variant = "windows-x64-standard",
        [string]$BuildRunId = "",
        [string]$GitCommitSha = "",
        [string]$GitRef = "",
        [string]$VcRedistSource = ""
    )

    $projectRoot = Get-XConnectProjectRoot
    $resolvedBundle = [System.IO.Path]::GetFullPath($RuntimeBundleDir)
    $resolvedManifest = [System.IO.Path]::GetFullPath($ManifestPath)
    $manifestDir = Split-Path -Parent $resolvedManifest
    if ($manifestDir) {
        New-Item -ItemType Directory -Force -Path $manifestDir | Out-Null
    }

    if ([string]::IsNullOrWhiteSpace($BuildRunId)) {
        $BuildRunId = if ($env:GITHUB_RUN_ID) { $env:GITHUB_RUN_ID } else { "local" }
    }
    if ([string]::IsNullOrWhiteSpace($GitCommitSha)) {
        $GitCommitSha = if ($env:GITHUB_SHA) { $env:GITHUB_SHA } else { (git -C $projectRoot rev-parse HEAD 2>$null) }
    }
    if ([string]::IsNullOrWhiteSpace($GitCommitSha)) {
        $GitCommitSha = "0000000000000000000000000000000000000000"
    }
    if ([string]::IsNullOrWhiteSpace($GitRef)) {
        $GitRef = if ($env:GITHUB_REF) { $env:GITHUB_REF } else { (git -C $projectRoot rev-parse --abbrev-ref HEAD 2>$null) }
    }
    if ([string]::IsNullOrWhiteSpace($GitRef)) {
        $GitRef = "unknown"
    }

    $osBaseline = if ($env:ImageOS) {
        "$($env:ImageOS)/$([System.Environment]::OSVersion.Version.ToString())"
    } else {
        "windows/$([System.Environment]::OSVersion.Version.ToString())"
    }

    $pythonBin = Get-XConnectPythonCommand
    $manifestCli = Join-Path $projectRoot "scripts\ci\release_manifest.py"
    if ($pythonBin -and (Test-Path -LiteralPath $manifestCli -PathType Leaf)) {
        $cliArgs = @(
            $manifestCli, "emit-bundle",
            "--root", $resolvedBundle,
            "--output", $resolvedManifest,
            "--platform", "windows",
            "--arch", $Arch,
            "--variant", $Variant,
            "--build-run-id", $BuildRunId,
            "--git-commit-sha", $GitCommitSha,
            "--git-ref", $GitRef,
            "--meta", "osBaseline=$osBaseline",
            "--meta", "wintunVersion=$XConnectWintunVersion"
        )
        if (-not [string]::IsNullOrWhiteSpace($VcRedistSource)) {
            $cliArgs += @("--meta", "vcRedistSource=$VcRedistSource")
        }
        & $pythonBin @cliArgs
        if ($LASTEXITCODE -ne 0) {
            throw "release_manifest.py emit-bundle failed with exit code $LASTEXITCODE"
        }
        Write-Host "Emitted Windows payload manifest via release_manifest.py: $resolvedManifest"
        return $resolvedManifest
    }

    $versionInfo = Get-XConnectPubspecVersionInfo
    $entries = Get-XConnectDirectoryPayloadEntries -RootDir $resolvedBundle
    $bundleSha = Get-XConnectBundleSha256 -Entries $entries
    $totalBytes = 0L
    foreach ($e in $entries) {
        $totalBytes += [int64]$e.size
    }
    $bundleId = "windows-$Arch-$Variant-$($GitCommitSha.Substring(0, [Math]::Min(12, $GitCommitSha.Length)))-$BuildRunId"
    $metadata = [ordered]@{
        osBaseline    = $osBaseline
        wintunVersion = $XConnectWintunVersion
    }
    if (-not [string]::IsNullOrWhiteSpace($VcRedistSource)) {
        $metadata["vcRedistSource"] = $VcRedistSource
    }

    $payload = [ordered]@{
        schemaVersion = 1
        kind          = "upstream_bundle"
        bundleId      = $bundleId
        buildRunId    = $BuildRunId
        gitCommitSha  = $GitCommitSha
        gitRef        = $GitRef
        appVersion    = $versionInfo.AppVersion
        buildNumber   = $versionInfo.BuildNumber
        platform      = "windows"
        arch          = $Arch
        variant       = $Variant
        rootPath      = $resolvedBundle
        generatedAt   = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        osBaseline    = $osBaseline
        bundleSha256  = $bundleSha
        fileCount     = $entries.Count
        totalBytes    = $totalBytes
        metadata      = $metadata
        files         = $entries
    }

    $json = $payload | ConvertTo-Json -Depth 6
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($resolvedManifest, "$json`n", $utf8NoBom)
    Write-Host "Emitted Windows payload manifest (native PowerShell): $resolvedManifest"
    return $resolvedManifest
}

function Assert-XConnectWindowsRuntimeBundleUnchanged {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeBundleDir,
        [Parameter(Mandatory = $true)][string]$PayloadManifestPath
    )

    if (-not (Test-Path -LiteralPath $PayloadManifestPath -PathType Leaf)) {
        throw "Payload manifest not found: $PayloadManifestPath"
    }
    $manifest = Get-Content -Raw -LiteralPath $PayloadManifestPath | ConvertFrom-Json
    $entries = Get-XConnectDirectoryPayloadEntries -RootDir $RuntimeBundleDir
    $actualSha = Get-XConnectBundleSha256 -Entries $entries
    if ($actualSha -cne $manifest.bundleSha256) {
        throw "Immutable Windows runtime bundle was mutated during packaging! Expected bundleSha256=$($manifest.bundleSha256), actual=$actualSha ($RuntimeBundleDir)"
    }
}

function New-XConnectWindowsRuntimeBundle {
    param(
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

    if ([string]::IsNullOrWhiteSpace($SourceReleaseDir)) {
        $SourceReleaseDir = Get-XConnectWindowsReleaseDir
    }
    if ([string]::IsNullOrWhiteSpace($RuntimeBundleDir)) {
        $RuntimeBundleDir = Get-XConnectWindowsRuntimeBundleDir -Arch $Arch -Variant $Variant
    }
    if ([string]::IsNullOrWhiteSpace($PayloadManifestPath)) {
        $PayloadManifestPath = Get-XConnectWindowsPayloadManifestPath -Arch $Arch -Variant $Variant
    }

    $resolvedSource = [System.IO.Path]::GetFullPath($SourceReleaseDir)
    $resolvedBundle = [System.IO.Path]::GetFullPath($RuntimeBundleDir)

    if (-not (Test-Path -LiteralPath $resolvedSource -PathType Container)) {
        throw "Windows release source directory not found: $resolvedSource. Compile Windows build first."
    }
    if ($resolvedSource -ieq $resolvedBundle) {
        throw "RuntimeBundleDir must be separate from SourceReleaseDir ($resolvedSource) to stay immutable."
    }

    if (Test-Path -LiteralPath $resolvedBundle) {
        Remove-Item -LiteralPath $resolvedBundle -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $resolvedBundle | Out-Null

    $excludeNames = @(
        "xconnect-windows.zip",
        "AppxManifest.xml",
        "AppxBlockMap.xml",
        "[Content_Types].xml",
        "AppxSignature.p7x",
        "Images",
        "resources.pri",
        "resources.scale-125.pri",
        "resources.scale-150.pri",
        "resources.scale-200.pri",
        "resources.scale-400.pri"
    )
    $excludeExtensions = @(".zip", ".msi", ".msix", ".msixbundle", ".appx", ".appxbundle")

    Get-ChildItem -LiteralPath $resolvedSource -Force | ForEach-Object {
        if ($excludeNames -contains $_.Name) {
            return
        }
        if (-not $_.PSIsContainer -and ($excludeExtensions -contains $_.Extension.ToLowerInvariant())) {
            return
        }
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $resolvedBundle $_.Name) -Recurse -Force
    }

    Copy-XConnectBridgeDll -ReleaseDir $resolvedBundle
    Copy-XConnectCoreExe -ReleaseDir $resolvedBundle
    $vcRedistSource = Copy-XConnectVcRuntime -ReleaseDir $resolvedBundle -Required:(-not $AllowMissingVcRuntime)
    Copy-XConnectWintunDll -ReleaseDir $resolvedBundle

    Assert-XConnectWindowsRuntimeBundle -BundleDir $resolvedBundle -RequireVcRuntime:(-not $AllowMissingVcRuntime)
    $vcRedistLabel = if ($vcRedistSource) { $vcRedistSource } else { "" }
    $manifestPath = Write-XConnectWindowsPayloadManifest `
        -RuntimeBundleDir $resolvedBundle `
        -ManifestPath $PayloadManifestPath `
        -Arch $Arch `
        -Variant $Variant `
        -BuildRunId $BuildRunId `
        -GitCommitSha $GitCommitSha `
        -GitRef $GitRef `
        -VcRedistSource $vcRedistLabel

    Write-Host "Frozen immutable Windows runtime bundle: $resolvedBundle"
    return [PSCustomObject]@{
        RuntimeBundleDir    = $resolvedBundle
        PayloadManifestPath = $manifestPath
    }
}

function Resolve-XConnectWindowsRuntimeBundle {
    param(
        [string]$RuntimeBundleDir = "",
        [string]$PayloadManifestPath = "",
        [string]$Arch = "x64",
        [string]$Variant = "windows-x64-standard"
    )

    if (-not [string]::IsNullOrWhiteSpace($RuntimeBundleDir)) {
        $resolvedBundle = [System.IO.Path]::GetFullPath($RuntimeBundleDir)
        Assert-XConnectWindowsRuntimeBundle -BundleDir $resolvedBundle
        $resolvedManifest = if (-not [string]::IsNullOrWhiteSpace($PayloadManifestPath)) {
            [System.IO.Path]::GetFullPath($PayloadManifestPath)
        } else {
            Get-XConnectWindowsPayloadManifestPath -Arch $Arch -Variant $Variant
        }
        if (-not (Test-Path -LiteralPath $resolvedManifest -PathType Leaf)) {
            $resolvedManifest = Write-XConnectWindowsPayloadManifest `
                -RuntimeBundleDir $resolvedBundle `
                -ManifestPath $resolvedManifest `
                -Arch $Arch `
                -Variant $Variant
        } else {
            Assert-XConnectWindowsRuntimeBundleUnchanged -RuntimeBundleDir $resolvedBundle -PayloadManifestPath $resolvedManifest
        }
        return [PSCustomObject]@{
            RuntimeBundleDir    = $resolvedBundle
            PayloadManifestPath = $resolvedManifest
        }
    }

    return (New-XConnectWindowsRuntimeBundle -Arch $Arch -Variant $Variant -PayloadManifestPath $PayloadManifestPath)
}

function Invoke-XConnectRecordArtifactProvenance {
    param(
        [Parameter(Mandatory = $true)][string]$ArtifactPath,
        [Parameter(Mandatory = $true)][string]$PayloadManifestPath,
        [Parameter(Mandatory = $true)][string]$Channel,
        [Parameter(Mandatory = $true)][string]$Format,
        [string[]]$AllowedDiffs = @(),
        [hashtable]$Metadata = @{}
    )

    $projectRoot = Get-XConnectProjectRoot
    $pythonBin = Get-XConnectPythonCommand
    $manifestCli = Join-Path $projectRoot "scripts\ci\release_manifest.py"
    if (-not $pythonBin -or -not (Test-Path -LiteralPath $manifestCli -PathType Leaf)) {
        return
    }

    $outputPath = "$ArtifactPath.provenance.json"
    $cliArgs = @(
        $manifestCli, "record-artifact",
        "--artifact", $ArtifactPath,
        "--bundle-manifest", $PayloadManifestPath,
        "--channel", $Channel,
        "--format", $Format,
        "--output", $outputPath
    )
    foreach ($diff in $AllowedDiffs) {
        $cliArgs += @("--allowed-diff", $diff)
    }
    foreach ($key in $Metadata.Keys) {
        $cliArgs += @("--meta", "$key=$($Metadata[$key])")
    }

    & $pythonBin @cliArgs
    if ($LASTEXITCODE -ne 0) {
        throw "release_manifest.py record-artifact failed for $ArtifactPath (exit code $LASTEXITCODE)"
    }
}

function Invoke-XConnectVerifyArtifactProvenance {
    param(
        [Parameter(Mandatory = $true)][string]$ArtifactPath,
        [Parameter(Mandatory = $true)][string]$PayloadManifestPath,
        [Parameter(Mandatory = $true)][string]$Arch,
        [Parameter(Mandatory = $true)][string]$Variant,
        [Parameter(Mandatory = $true)][string]$Channel,
        [Parameter(Mandatory = $true)][string]$Format,
        [string[]]$AllowedDiffs = @()
    )

    $projectRoot = Get-XConnectProjectRoot
    $pythonBin = Get-XConnectPythonCommand
    $verifyCli = Join-Path $projectRoot "scripts\ci\verify_release_provenance.py"
    if (-not $pythonBin -or -not (Test-Path -LiteralPath $verifyCli -PathType Leaf)) {
        return
    }

    $versionInfo = Get-XConnectPubspecVersionInfo
    $cliArgs = @(
        $verifyCli, "verify-artifact",
        "--artifact", $ArtifactPath,
        "--bundle-manifest", $PayloadManifestPath,
        "--platform", "windows",
        "--arch", $Arch,
        "--variant", $Variant,
        "--channel", $Channel,
        "--format", $Format,
        "--app-version", $versionInfo.AppVersion,
        "--build-number", $versionInfo.BuildNumber
    )
    foreach ($diff in $AllowedDiffs) {
        $cliArgs += @("--allowed-diff", $diff)
    }

    & $pythonBin @cliArgs
    if ($LASTEXITCODE -ne 0) {
        throw "verify_release_provenance.py verify-artifact failed for $ArtifactPath (exit code $LASTEXITCODE)"
    }
}
