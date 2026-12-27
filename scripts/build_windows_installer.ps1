# Compiles a prepared program folder into an installer. -Version is like v3.0.0 or v3.1.0-beta.1, the v is optional.
param(
  [Parameter(Mandatory)][string]$Stage,
  [Parameter(Mandatory)][string]$Version,
  [Parameter(Mandatory)][string]$Out
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# One fixed version of Inno Setup, from NuGet. Change both lines together.
$innoVersion = '6.7.3'
$innoSha256 = 'f780898e402ff80612cc8d9fcb8c6e02932bd1cb4c900ffdaa31f9341cfb49f4'

$number = $Version -replace '^v', ''
$Stage = (Resolve-Path $Stage).Path
$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)

$inno = Join-Path ([IO.Path]::GetTempPath()) "lightkiln-inno-$innoVersion"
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
  "/O$(Split-Path $Out)" "/F$([IO.Path]::GetFileNameWithoutExtension($Out))" "$PSScriptRoot\..\windows\installer\lightkiln.iss"
if ($LASTEXITCODE -ne 0) { throw "ISCC failed ($LASTEXITCODE)" }
Get-Item $Out | Select-Object Name, Length
