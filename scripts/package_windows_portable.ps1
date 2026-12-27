# 把 Windows 的构建结果打成便携 zip：带上 VC++ 运行库，每个 exe、dll 要的 DLL 都齐了才压
#
#   scripts/package_windows_portable.ps1 -Release build\windows\x64\runner\Release -Out e4pix_Portable.zip
#
# -Stage：整理好、查过依赖的文件夹留在这里（要么还没有，要么是空的）；不给就用临时文件夹，用完删掉。
# -Release 里的东西不动。Windows PowerShell 5.1 和 PowerShell 7 都能跑；这个文件要带 BOM，5.1 才按 UTF-8 读
param(
  [Parameter(Mandatory)] [string] $Release,
  [Parameter(Mandatory)] [string] $Out,
  [string] $Stage
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

# 运行库不能比编译器旧：14.40 起的 msvcp140.dll 才认得新的 std::mutex
$minRuntime = [version]'14.40'

# 包里没有也放行的依赖（谁|要的）。jni 插件的 dartjni.dll 只在安卓上用，它要的 jvm.dll 用不着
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

# 运行库所在的文件夹（…\VC\Redist\MSVC\<版本>\x64\Microsoft.VC*.CRT）里最新的那个。
# 同一层有名字不是版本号的（v145），要滤掉；不递归搜，会搜到 onecore、x86 的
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

# 工具链的版本可以和运行库的不同，要单独找
function Get-Dumpbin([string] $vs) {
  $versionFile = Join-Path $vs 'VC/Auxiliary/Build/Microsoft.VCToolsVersion.default.txt'
  $version = (Get-Content $versionFile -TotalCount 1).Trim()
  $path = Join-Path $vs "VC/Tools/MSVC/$version/bin/Hostx64/x64/dumpbin.exe"
  if (-not (Test-Path $path)) { throw "dumpbin.exe not found: $path" }
  $path
}

# 直接依赖和延迟加载的都算；输出的说明文字随 Visual Studio 的语言变，只认 DLL 名字那样的行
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

# 返回缺的，每条是「谁|要的」。属于 VC++ 运行库的，只在这台电脑的 System32 里有也算缺：别人的电脑上可能没有，或者太旧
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

# 不用 Compress-Archive：5.1 自带的那一版把路径写成反斜杠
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
if (-not (Test-Path (Join-Path $releaseDir 'e4pix.exe'))) { throw "No e4pix.exe in $releaseDir" }

$vs = Get-VisualStudio
$runtimeDir = Get-RuntimeFolder $vs
$dumpbin = Get-Dumpbin $vs

$folder = if ($Stage) { Get-FullPath $Stage } else { Join-Path ([IO.Path]::GetTempPath()) "e4pix-portable-$PID" }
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

  # 清单 e4pix-files.txt 跟着包走：更新时只动清单里的文件
  & (Join-Path $PSScriptRoot 'write_file_list.ps1') -Dir $folder

  Write-Zip $folder $zip
  Write-Output "$zip ($([math]::Round((Get-Item $zip).Length / 1MB, 1)) MB)"
} finally {
  if (-not $Stage -and (Test-Path $folder)) { Remove-Item $folder -Recurse -Force }
}
