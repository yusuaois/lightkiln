# Packs the Windows build and the VC++ runtime into a portable zip, once every DLL that its files need is there.
#
#   scripts/package_windows_portable.ps1 -Release build\windows\x64\runner\Release -Out lightkiln_Portable.zip
#
# -Stage: where to leave the checked folder, which must be new or empty. The default is a temporary folder that is
# deleted afterwards. Nothing in -Release changes. Runs in Windows PowerShell 5.1 and PowerShell 7.
param(
  [Parameter(Mandatory)] [string] $Release,
  [Parameter(Mandatory)] [string] $Out,
  [string] $Stage
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

# The runtime must not be older than the compiler: msvcp140.dll knows the new std::mutex from 14.40 on.
$minRuntime = [version]'14.40'

# Dependencies that may be missing, as 'file|DLL it needs'. dartjni.dll, from the jni plugin, is only used on Android,
# so the jvm.dll it needs is not required.
$allowedMissing = @('dartjni.dll|jvm.dll')

function Get-FullPath([string] $path) {
  $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
}

function Get-VisualStudio {
  $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
  if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found: $vswhere" }
  $path = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
    -property installationPath | Select-Object -First 1
  if (-not $path) { throw 'No Visual Studio with the C++ tools was found' }
  $path
}

# The newest runtime folder, VC\Redist\MSVC\<version>\x64\Microsoft.VC*.CRT. Names at that level that are not versions
# (v145) are skipped. A recursive search would also find the onecore and x86 folders.
function Get-RuntimeFolder([string] $vs) {
  $found = Get-ChildItem (Join-Path $vs 'VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT') |
    Where-Object { $_.Parent.Parent.Name -match '^\d+(\.\d+)+$' } |
    Sort-Object { [version] $_.Parent.Parent.Name } |
    Select-Object -Last 1
  if (-not $found) { throw "No VC++ runtime under $vs" }
  $version = [version] $found.Parent.Parent.Name
  if ($version -lt $minRuntime) { throw "The VC++ runtime is $version, $minRuntime or newer is needed" }
  $found
}

# The version of the tools can differ from that of the runtime, so look it up on its own.
function Get-Dumpbin([string] $vs) {
  $versionFile = Join-Path $vs 'VC/Auxiliary/Build/Microsoft.VCToolsVersion.default.txt'
  $version = (Get-Content $versionFile -TotalCount 1).Trim()
  $path = Join-Path $vs "VC/Tools/MSVC/$version/bin/Hostx64/x64/dumpbin.exe"
  if (-not (Test-Path $path)) { throw "dumpbin.exe not found: $path" }
  $path
}

# Direct and delay-loaded dependencies. The rest of the output depends on the language of Visual Studio, so only lines
# that look like a DLL name count.
function Get-Dependents([string] $dumpbin, [string] $file) {
  $lines = & $dumpbin /nologo /dependents $file
  if ($LASTEXITCODE -ne 0) { throw "dumpbin failed on ${file}: $($lines -join ' ')" }
  $lines | ForEach-Object { if ($_ -match '^\s+(\S+\.dll)\s*$') { $Matches[1] } } | Sort-Object -Unique
}

function New-NameSet([object[]] $files) {
  $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($f in $files) { [void] $set.Add($f.Name) }
  , $set
}

# Returns the missing DLLs, as 'file|DLL it needs'. A runtime DLL that is only in the System32 of this computer counts
# as missing, because other computers may not have it or have an older one.
function Get-MissingDll([string] $folder, [string] $dumpbin, [string] $runtimeRoot) {
  $binaries = @(Get-ChildItem $folder -Recurse -File | Where-Object { $_.Extension -in '.exe', '.dll' })
  $here = New-NameSet @(Get-ChildItem $folder -File)
  $runtime = New-NameSet @(Get-ChildItem (Join-Path $runtimeRoot '*/*.dll'))
  $system = New-NameSet @(Get-ChildItem (Join-Path $env:SystemRoot 'System32/*.dll'))
  foreach ($binary in $binaries) {
    foreach ($dll in Get-Dependents $dumpbin $binary.FullName) {
      if ($here.Contains($dll) -or $dll -like 'api-ms-win-*' -or $dll -like 'ext-ms-*') { continue }
      if (-not $runtime.Contains($dll) -and $system.Contains($dll)) { continue }
      $entry = "$($binary.Name)|$dll"
      if ($allowedMissing -notcontains $entry) { $entry }
    }
  }
}

# Not Compress-Archive: the version in 5.1 writes paths with backslashes.
function Write-Zip([string] $folder, [string] $zip) {
  Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
  if (Test-Path $zip) { Remove-Item $zip }
  $archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
  try {
    foreach ($file in [IO.Directory]::GetFiles($folder, '*', 'AllDirectories')) {
      $name = $file.Substring($folder.Length).TrimStart('\', '/').Replace('\', '/')
      [void] [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file, $name)
    }
  } finally {
    $archive.Dispose()
  }
}

$releaseDir = Get-FullPath $Release
$zip = Get-FullPath $Out
if (-not (Test-Path (Join-Path $releaseDir 'lightkiln.exe'))) { throw "No lightkiln.exe in $releaseDir" }

$vs = Get-VisualStudio
$runtimeDir = Get-RuntimeFolder $vs
$dumpbin = Get-Dumpbin $vs

$folder = if ($Stage) { Get-FullPath $Stage } else { Join-Path ([IO.Path]::GetTempPath()) "lightkiln-portable-$PID" }
if ((Test-Path $folder) -and (Get-ChildItem $folder -Force | Select-Object -First 1)) { throw "$folder is not empty" }
try {
  New-Item -ItemType Directory -Force $folder | Out-Null
  $folder = (Get-Item $folder).FullName
  Get-ChildItem $releaseDir -Force | Where-Object { $_.Extension -ne '.msix' } | Copy-Item -Destination $folder -Recurse
  $runtimeDlls = @(Get-ChildItem (Join-Path $runtimeDir.FullName '*.dll'))
  $runtimeDlls | Copy-Item -Destination $folder -Force
  Write-Output "VC++ runtime $($runtimeDir.Parent.Parent.Name): $($runtimeDlls.Name -join ', ')"

  $missing = @(Get-MissingDll $folder $dumpbin $runtimeDir.Parent.FullName)
  if ($missing) {
    $list = $missing | ForEach-Object { $who, $what = $_ -split '\|'; "  $what (needed by $who)" }
    throw "DLLs missing from the package:`n$($list -join "`n")"
  }
  Write-Output 'Every DLL the package needs is in it or part of Windows'

  # The package carries lightkiln-files.txt, and an update touches only the files in it.
  & (Join-Path $PSScriptRoot 'write_file_list.ps1') -Dir $folder

  Write-Zip $folder $zip
  Write-Output "$zip ($([math]::Round((Get-Item $zip).Length / 1MB, 1)) MB)"
} finally {
  if (-not $Stage -and (Test-Path $folder)) { Remove-Item $folder -Recurse -Force }
}
