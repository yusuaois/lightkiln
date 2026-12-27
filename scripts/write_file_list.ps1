# Lists the files of a program folder in its lightkiln-files.txt, including that file, one relative path per line.
# Updating and uninstalling touch only the files in it, so both the portable package and the installer carry it.
param([Parameter(Mandatory)][string]$Dir)
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path $Dir).Path.TrimEnd('\', '/')
$list = Join-Path $root 'lightkiln-files.txt'
[IO.File]::WriteAllText($list, '')
$names = Get-ChildItem $root -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($root.Length + 1).Replace('/', '\') }
[IO.File]::WriteAllLines($list, [string[]]($names | Sort-Object), (New-Object Text.UTF8Encoding $true))
