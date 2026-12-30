# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Drogen one-line installer for Windows x64 (PowerShell 5.1 and newer).
#
# Environment overrides:
#   DROGEN_VERSION       Release tag to install (default: latest)
#   DROGEN_INSTALL_DIR   Install prefix (default: %LOCALAPPDATA%\drogen)
#
# Usage: irm https://raw.githubusercontent.com/xydrogen-z/drogen/main/scripts/install.ps1 | iex
#        .\scripts\install.ps1 -Version v0.2.0 -InstallDir C:\drogen

param(
  [string]$Version = $(if ($env:DROGEN_VERSION) { $env:DROGEN_VERSION } else { 'latest' }),
  [string]$InstallDir = $(if ($env:DROGEN_INSTALL_DIR) { $env:DROGEN_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA 'drogen' }),
  [switch]$NoPath
)

$ErrorActionPreference = 'Stop'

function Get-CheckedSum {
  param(
    [string]$SumsPath,
    [string]$FileName
  )
  $expected = $null
  foreach ($line in (Get-Content -Path $SumsPath)) {
    $parts = ($line.Trim()) -split '\s+'
    if ($parts.Count -ge 2) {
      $entryName = $parts[1].TrimStart('*')
      if ($entryName -eq $FileName) {
        $expected = $parts[0].ToLowerInvariant()
        break
      }
    }
  }
  if (-not $expected) {
    throw "error: $FileName is missing from SHA256SUMS.txt"
  }
  return $expected
}

function Assert-Checksum {
  param(
    [string]$SumsPath,
    [string]$FilePath,
    [string]$FileName
  )
  $expected = Get-CheckedSum -SumsPath $SumsPath -FileName $FileName
  $actual = (Get-FileHash -Algorithm SHA256 -Path $FilePath).Hash.ToLowerInvariant()
  if ($actual -ne $expected) {
    throw "error: checksum mismatch for $FileName`n  expected: $expected`n  actual:   $actual"
  }
  Write-Host "Verified SHA-256 of $FileName"
}

function Add-UserPathEntry {
  param([string]$Dir)
  $target = $Dir.Trim().TrimEnd('\').TrimEnd('/')
  $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
  if ($null -eq $userPath) {
    $userPath = ''
  }
  $found = $false
  foreach ($entry in ($userPath -split ';')) {
    if ($entry.Trim().TrimEnd('\').TrimEnd('/') -ieq $target) {
      $found = $true
      break
    }
  }
  if (-not $found) {
    $trimmed = $userPath.TrimEnd(';')
    $newPath = if ($trimmed -eq '') { $Dir } else { $trimmed + ';' + $Dir }
    [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
    return $true
  }
  return $false
}

function Add-SessionPathEntry {
  param([string]$Dir)
  $target = $Dir.Trim().TrimEnd('\').TrimEnd('/')
  $current = $env:Path
  if ($null -eq $current) {
    $current = ''
  }
  foreach ($entry in ($current -split ';')) {
    if ($entry.Trim().TrimEnd('\').TrimEnd('/') -ieq $target) {
      return
    }
  }
  $trimmed = $current.TrimEnd(';')
  $env:Path = if ($trimmed -eq '') { $Dir } else { $trimmed + ';' + $Dir }
}

try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
  # Older hosts may not expose Tls12; Invoke-WebRequest then uses the default.
}

if ($PSVersionTable.PSVersion.Major -ge 7) {
  $ProgressPreference = 'SilentlyContinue'
}

$arch = $env:PROCESSOR_ARCHITECTURE
if ($arch -ne 'AMD64' -and $arch -ne 'X64') {
  Write-Host "error: unsupported Windows architecture: $arch"
  Write-Host "Drogen prebuilt binaries are published for Windows x64 only."
  Write-Host "Build from source with SBCL instead:"
  Write-Host "  git clone https://github.com/xydrogen-z/drogen.git"
  Write-Host "  cd drogen; choco install sbcl -y"
  Write-Host "  `$env:DROGEN_OUT = 'build\drogen.exe'; sbcl --non-interactive --load scripts/build-cli.lisp"
  throw "unsupported architecture: $arch"
}

$asset = 'drogen-windows-x64.exe'

if ($Version -eq 'latest') {
  $baseUrl = 'https://github.com/xydrogen-z/drogen/releases/latest/download'
} else {
  $baseUrl = "https://github.com/xydrogen-z/drogen/releases/download/$Version"
}

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("drogen-install-" + [System.Guid]::NewGuid().ToString('N'))

try {
  New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

  Write-Host "Downloading Drogen $Version ($asset)"
  $assetPath = Join-Path $tempDir $asset
  $headerPath = Join-Path $tempDir 'drogen_rt.h'
  $sumsPath = Join-Path $tempDir 'SHA256SUMS.txt'

  Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/$asset" -OutFile $assetPath
  Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/drogen_rt.h" -OutFile $headerPath
  Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/SHA256SUMS.txt" -OutFile $sumsPath

  Assert-Checksum -SumsPath $sumsPath -FilePath $assetPath -FileName $asset
  Assert-Checksum -SumsPath $sumsPath -FilePath $headerPath -FileName 'drogen_rt.h'

  $binDir = Join-Path $InstallDir 'bin'
  $includeDir = Join-Path $InstallDir 'include'
  New-Item -ItemType Directory -Path $binDir -Force | Out-Null
  New-Item -ItemType Directory -Path $includeDir -Force | Out-Null

  $exePath = Join-Path $binDir 'drogen.exe'
  $installedHeader = Join-Path $includeDir 'drogen_rt.h'
  Copy-Item -Path $assetPath -Destination $exePath -Force
  Copy-Item -Path $headerPath -Destination $installedHeader -Force

  Write-Host "Installed $exePath"
  Write-Host "Installed $installedHeader"

  $pathChanged = $false
  if (-not $NoPath) {
    $pathChanged = Add-UserPathEntry -Dir $binDir
    Add-SessionPathEntry -Dir $binDir
  }

  Write-Host ("Version: " + (& $exePath version))

  if ($pathChanged) {
    Write-Host ""
    Write-Host "Added $binDir to your User PATH. Restart your terminal for it to take effect."
  }

  Write-Host ""
  Write-Host "Optional runtime dependencies:"
  Write-Host "  node        needed by 'drogen run --target wasm' and wasm execution"
  Write-Host "  gcc/clang   needed by 'drogen run --target c' and C99 compilation"
  Write-Host "              compile with: -I$includeDir"
} finally {
  if (Test-Path -Path $tempDir) {
    Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}
