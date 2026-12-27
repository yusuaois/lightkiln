# 把整理好的程序文件夹编成安装包。-Version 收 tag 名（v3.0.0、v3.0.0-rc.1），不是版本号的（手动跑流程时的分支名）按 0.0.0
param(
  [Parameter(Mandatory)][string]$Stage,
  [Parameter(Mandatory)][string]$Version,
  [Parameter(Mandatory)][string]$Out
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Inno Setup 固定一个版本，从 NuGet 拿。换版本时两行一起改
$innoVersion = '6.7.3'
$innoSha256 = 'f780898e402ff80612cc8d9fcb8c6e02932bd1cb4c900ffdaa31f9341cfb49f4'

$number = $Version -replace '^v', ''
if ($number -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$') { $number = '0.0.0' }
$Stage = (Resolve-Path $Stage).Path
$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)

$inno = Join-Path ([IO.Path]::GetTempPath()) "e4pix-inno-$innoVersion"
if (-not (Test-Path "$inno\tools\ISCC.exe")) {
  $zip = "$inno.zip"
  Invoke-WebRequest "https://api.nuget.org/v3-flatcontainer/tools.innosetup/$innoVersion/tools.innosetup.$innoVersion.nupkg" -OutFile $zip -UseBasicParsing
  if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $innoSha256) { throw "$zip : wrong SHA-256" }
  Expand-Archive $zip $inno -Force
  Remove-Item $zip
}

& "$PSScriptRoot\write_file_list.ps1" -Dir $Stage
$size = (Get-ChildItem $Stage -Recurse -File -Force | Measure-Object Length -Sum).Sum
& "$inno\tools\ISCC.exe" /Qp "/DVersion=$number" "/DStage=$Stage" "/DStageSize=$size" `
  "/O$(Split-Path $Out)" "/F$([IO.Path]::GetFileNameWithoutExtension($Out))" "$PSScriptRoot\..\windows\installer\e4pix.iss"
if ($LASTEXITCODE -ne 0) { throw "ISCC failed ($LASTEXITCODE)" }
Get-Item $Out | Select-Object Name, Length
