# 把一个程序文件夹里的文件列进它自己的 e4pix-files.txt（连清单自己），一行一个相对路径。
# 更新和卸载只动清单里的文件，所以便携包、安装包都要带着它
param([Parameter(Mandatory)][string]$Dir)
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path $Dir).Path.TrimEnd('\', '/')
$list = Join-Path $root 'e4pix-files.txt'
[IO.File]::WriteAllText($list, '')
$names = Get-ChildItem $root -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($root.Length + 1).Replace('/', '\') }
[IO.File]::WriteAllLines($list, [string[]]($names | Sort-Object), (New-Object Text.UTF8Encoding $true))
