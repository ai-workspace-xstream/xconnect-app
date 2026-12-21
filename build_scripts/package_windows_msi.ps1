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

function Get-XConnectVersion {
    $versionInfo = Get-XConnectPubspecVersionInfo
    return $versionInfo.MsiVersion
}

function Ensure-WixCli {
    $dotnetTools = Join-Path $env:USERPROFILE ".dotnet\tools"
    if ($env:PATH -notlike "*$dotnetTools*") {
        $env:PATH = "$dotnetTools;$env:PATH"
    }

    if (Get-Command wix -ErrorAction SilentlyContinue) {
        $wixVersion = (wix --version).Trim()
        if ($wixVersion -ne "5.0.2") {
            dotnet tool update --global wix --version 5.0.2
        }
    } else {
        dotnet tool install --global wix --version 5.0.2
    }

    if (-not (Get-Command wix -ErrorAction SilentlyContinue)) {
        throw "Failed to install WiX CLI."
    }
}

function Escape-Xml {
    param(
        [Parameter(Mandatory = $true)][string]$Value
    )

    return [System.Security.SecurityElement]::Escape($Value)
}

function Get-IdHash {
    param(
        [Parameter(Mandatory = $true)][string]$Value
    )

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
    $hash = [System.Security.Cryptography.SHA1]::HashData($bytes)
    return ([System.BitConverter]::ToString($hash)).Replace("-", "").Substring(0, 8)
}

function Convert-ToDirectoryId {
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    if ([string]::IsNullOrWhiteSpace($RelativePath)) {
        return "INSTALLFOLDER"
    }

    $sanitized = $RelativePath -replace '[^A-Za-z0-9]', '_'
    if ($sanitized.Length -gt 36) {
        $sanitized = $sanitized.Substring($sanitized.Length - 36)
    }
    return "Dir_${sanitized}_$(Get-IdHash -Value $RelativePath)"
}

function Convert-ToComponentId {
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    $sanitized = $RelativePath -replace '[^A-Za-z0-9]', '_'
    if ($sanitized.Length -gt 36) {
        $sanitized = $sanitized.Substring($sanitized.Length - 36)
    }
    return "Cmp_${sanitized}_$(Get-IdHash -Value $RelativePath)"
}

function Convert-ToFileId {
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    $sanitized = $RelativePath -replace '[^A-Za-z0-9]', '_'
    if ($sanitized.Length -gt 36) {
        $sanitized = $sanitized.Substring($sanitized.Length - 36)
    }
    return "Fil_${sanitized}_$(Get-IdHash -Value $RelativePath)"
}

function Emit-DirectoryContents {
    param(
        [AllowEmptyString()]
        [string]$RelativeDirectory,
        [Parameter(Mandatory = $true)][int]$IndentLevel,
        [Parameter(Mandatory = $true)][hashtable]$FilesByDirectory,
        [Parameter(Mandatory = $true)][hashtable]$ChildrenByDirectory
    )

    if ([string]::IsNullOrWhiteSpace($RelativeDirectory)) {
        $RelativeDirectory = ""
    }

    $indent = "  " * $IndentLevel
    $lines = New-Object System.Collections.Generic.List[string]

    $filesInDirectory = if ($FilesByDirectory.ContainsKey($RelativeDirectory)) { $FilesByDirectory[$RelativeDirectory] } else { @() }
    foreach ($entry in $filesInDirectory) {
        $componentId = Convert-ToComponentId -RelativePath $entry.RelativePath
        $fileId = Convert-ToFileId -RelativePath $entry.RelativePath
        $escapedSource = Escape-Xml -Value $entry.FullName
        $escapedName = Escape-Xml -Value $entry.Name

        $lines.Add("${indent}<Component Id=`"$componentId`" Guid=`"*`">") | Out-Null
        $lines.Add("${indent}  <File Id=`"$fileId`" Source=`"$escapedSource`" Name=`"$escapedName`" KeyPath=`"yes`" />") | Out-Null
        $lines.Add("${indent}</Component>") | Out-Null
    }

    $children = if ($ChildrenByDirectory.ContainsKey($RelativeDirectory)) { $ChildrenByDirectory[$RelativeDirectory] | Sort-Object } else { @() }
    foreach ($child in $children) {
        $directoryName = Split-Path -Path $child -Leaf
        $directoryId = Convert-ToDirectoryId -RelativePath $child
        $escapedName = Escape-Xml -Value $directoryName

        $lines.Add("${indent}<Directory Id=`"$directoryId`" Name=`"$escapedName`">") | Out-Null
        foreach ($line in Emit-DirectoryContents -RelativeDirectory $child -IndentLevel ($IndentLevel + 1) -FilesByDirectory $FilesByDirectory -ChildrenByDirectory $ChildrenByDirectory) {
            $lines.Add($line) | Out-Null
        }
        $lines.Add("${indent}</Directory>") | Out-Null
    }

    return $lines
}

$resolved = Resolve-XConnectWindowsRuntimeBundle `
    -RuntimeBundleDir $RuntimeBundleDir `
    -PayloadManifestPath $PayloadManifestPath `
    -Arch $Arch `
    -Variant $Variant

$bundleDir = $resolved.RuntimeBundleDir
$manifestPath = $resolved.PayloadManifestPath

Ensure-WixCli

$version = Get-XConnectVersion
$projectRoot = Get-XConnectProjectRoot
$installerDir = Join-Path $projectRoot "build\windows\$Arch\installer"
$wxsPath = Join-Path $installerDir "xconnect.wxs"
$licenseRtfPath = Join-Path $installerDir "license.rtf"
$msiPath = if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    [System.IO.Path]::GetFullPath((Join-Path $projectRoot "build\windows\$Arch\packages\xconnect-windows.msi"))
} else {
    [System.IO.Path]::GetFullPath($OutputPath)
}

$msiOutputDir = Split-Path -Parent $msiPath
if ($msiOutputDir.TrimEnd('\') -ieq $bundleDir.TrimEnd('\')) {
    throw "MSI output path must be outside the immutable runtime bundle directory: $bundleDir"
}

if (Test-Path -LiteralPath $installerDir) {
    Remove-Item -LiteralPath $installerDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $installerDir | Out-Null
New-Item -ItemType Directory -Force -Path $msiOutputDir | Out-Null

$licenseText = Get-Content -Raw -Path (Join-Path $projectRoot "LICENSE")
$escapedLicenseText = $licenseText.Replace("\", "\\").Replace("{", "\{").Replace("}", "\}")
$escapedLicenseText = $escapedLicenseText -replace "`r?`n", "\par`n"
$licenseRtf = "{\rtf1\ansi\deff0{\fonttbl{\f0 Arial;}}\f0\fs18 $escapedLicenseText}"
[System.IO.File]::WriteAllText($licenseRtfPath, $licenseRtf, [System.Text.Encoding]::ASCII)

$files = Get-ChildItem -LiteralPath $bundleDir -File -Recurse | Sort-Object FullName
if (-not $files) {
    throw "No files found in $bundleDir for MSI packaging."
}

$directorySet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$directorySet.Add("") | Out-Null
$filesByDirectory = @{}
$componentRefs = New-Object System.Collections.Generic.List[string]
$packagedRelativePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

foreach ($file in $files) {
    if ($file.Extension -iin @(".msi", ".zip", ".msix", ".msixbundle", ".appx", ".appxbundle")) {
        throw "Unexpected foreign package found inside immutable runtime bundle: $($file.FullName)"
    }

    $relativePath = [System.IO.Path]::GetRelativePath($bundleDir, $file.FullName)
    $normalizedRelative = $relativePath -replace '\\', '/'
    $packagedRelativePaths.Add($normalizedRelative) | Out-Null

    $relativeDirectory = [System.IO.Path]::GetDirectoryName($relativePath)
    if ($null -eq $relativeDirectory -or $relativeDirectory -eq ".") {
        $relativeDirectory = ""
    } else {
        $relativeDirectory = $relativeDirectory -replace '\\', '/'
    }

    if (-not $filesByDirectory.ContainsKey($relativeDirectory)) {
        $filesByDirectory[$relativeDirectory] = New-Object System.Collections.Generic.List[object]
    }
    $filesByDirectory[$relativeDirectory].Add([PSCustomObject]@{
        RelativePath = $relativePath
        FullName     = $file.FullName
        Name         = $file.Name
    }) | Out-Null

    if (-not [string]::IsNullOrWhiteSpace($relativeDirectory)) {
        $segments = $relativeDirectory -split '/'
        $current = ""
        foreach ($segment in $segments) {
            if ([string]::IsNullOrWhiteSpace($segment)) {
                continue
            }
            $current = if ([string]::IsNullOrEmpty($current)) { $segment } else { "$current/$segment" }
            $directorySet.Add($current) | Out-Null
        }
    }

    $componentId = Convert-ToComponentId -RelativePath $relativePath
    $componentRefs.Add("      <ComponentRef Id=`"$componentId`" />") | Out-Null
}

foreach ($requiredRel in (Get-XConnectRequiredWindowsRuntimeFiles -IncludeVcRuntime:$true)) {
    if (-not $packagedRelativePaths.Contains($requiredRel)) {
        throw "Required runtime payload file missing from MSI harvest: $requiredRel"
    }
}

$directories = @($directorySet) | Sort-Object
$childrenByDirectory = @{}
foreach ($directory in $directories) {
    if ([string]::IsNullOrEmpty($directory)) {
        continue
    }

    $parent = [System.IO.Path]::GetDirectoryName($directory.Replace('/', '\'))
    if ($null -eq $parent -or $parent -eq ".") {
        $parent = ""
    } else {
        $parent = $parent -replace '\\', '/'
    }

    if (-not $childrenByDirectory.ContainsKey($parent)) {
        $childrenByDirectory[$parent] = New-Object System.Collections.Generic.List[string]
    }
    $childrenByDirectory[$parent].Add($directory) | Out-Null
}

$directoryXml = Emit-DirectoryContents -RelativeDirectory "" -IndentLevel 3 -FilesByDirectory $filesByDirectory -ChildrenByDirectory $childrenByDirectory

$wxsContent = @"
<?xml version="1.0" encoding="UTF-8"?>
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs" xmlns:ui="http://wixtoolset.org/schemas/v4/wxs/ui">
  <Package
    Name="XConnect"
    Manufacturer="XConnect Team"
    Version="$version"
    UpgradeCode="D0F4C9A0-ED57-4F14-BB65-30B5CFC8CB0A"
    Scope="perMachine"
    InstallerVersion="500"
    Compressed="yes">
    <SummaryInformation Description="XConnect Windows Installer" Manufacturer="XConnect Team" />
    <MajorUpgrade AllowSameVersionUpgrades="yes" DowngradeErrorMessage="A newer version of XConnect is already installed." />
    <MediaTemplate EmbedCab="yes" />
    <ui:WixUI Id="WixUI_InstallDir" InstallDirectory="INSTALLFOLDER" />
    <WixVariable Id="WixUILicenseRtf" Value="license.rtf" />
    <UIRef Id="WixUI_ErrorProgressText" />

    <StandardDirectory Id="ProgramFiles64Folder">
      <Directory Id="INSTALLFOLDER" Name="XConnect">
$($directoryXml -join [Environment]::NewLine)
      </Directory>
    </StandardDirectory>

    <Feature Id="MainFeature" Title="XConnect" Level="1">
$($componentRefs -join [Environment]::NewLine)
    </Feature>
  </Package>
</Wix>
"@

Set-Content -Path $wxsPath -Value $wxsContent -Encoding UTF8

if (Test-Path -LiteralPath $msiPath) {
    Remove-Item -LiteralPath $msiPath -Force
}

wix extension add -g WixToolset.UI.wixext/5.0.2
wix build $wxsPath -arch $Arch -ext WixToolset.UI.wixext -bindpath $installerDir -out $msiPath

if (-not (Test-Path -LiteralPath $msiPath -PathType Leaf)) {
    throw "Failed to create MSI package at $msiPath"
}

Assert-XConnectWindowsRuntimeBundleUnchanged -RuntimeBundleDir $bundleDir -PayloadManifestPath $manifestPath

Invoke-XConnectRecordArtifactProvenance `
    -ArtifactPath $msiPath `
    -PayloadManifestPath $manifestPath `
    -Channel "github-direct" `
    -Format "msi" `
    -AllowedDiffs @("outer-wrapper") `
    -Metadata @{ msiVersion = $version }

Invoke-XConnectVerifyArtifactProvenance `
    -ArtifactPath $msiPath `
    -PayloadManifestPath $manifestPath `
    -Arch $Arch `
    -Variant $Variant `
    -Channel "github-direct" `
    -Format "msi" `
    -AllowedDiffs @("outer-wrapper")

Write-Host "MSI created and verified successfully: $msiPath"
