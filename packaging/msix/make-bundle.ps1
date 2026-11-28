<#
.SYNOPSIS
    把同 identity 的多架构 MSIX 组成 .msixbundle 并签名。

.DESCRIPTION
    makeappx bundle 要求目录里的所有 .msix 满足：
      - Identity/Name、Publisher、Version 完全相同；
      - ProcessorArchitecture 互不相同（arm64 + x64）；
      - 都已经签名（bundle 本身再签一次）。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PackageDir,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][string]$PfxPath,
    [Parameter(Mandatory)][string]$PfxPassword
)

$ErrorActionPreference = 'Stop'

function Find-SdkTool {
    param([string]$Name)

    $roots = @(
        (Join-Path ${env:ProgramFiles} 'Windows Kits\10\bin'),
        (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin')
    ) | Where-Object { $_ -and (Test-Path $_) }

    $candidates = @()
    foreach ($root in $roots) {
        foreach ($archDir in @('arm64', 'x64')) {
            $candidates += Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending |
                ForEach-Object { Join-Path $_.FullName "$archDir\$Name" }
        }
    }
    foreach ($c in $candidates) { if (Test-Path $c) { return (Resolve-Path $c).Path } }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "找不到 $Name。搜索过的位置：`n  " + ($candidates -join "`n  ")
}

$PackageDir = (Resolve-Path $PackageDir).Path
$pkgs = @(Get-ChildItem $PackageDir -Filter *.msix)
if ($pkgs.Count -lt 2) { throw "需要至少两个 .msix 才能组 bundle，当前 $($pkgs.Count) 个：$PackageDir" }
Write-Host "bundle 输入："
$pkgs | ForEach-Object { "  {0}  {1:N1} MB" -f $_.Name, ($_.Length / 1MB) }

if (Test-Path $OutputPath) { Remove-Item $OutputPath -Force }

$makeAppx = Find-SdkTool 'makeappx.exe'
Write-Host '== makeappx bundle'
& $makeAppx bundle /d $PackageDir /p $OutputPath /o
if ($LASTEXITCODE -ne 0) { throw "makeappx bundle 失败（exit $LASTEXITCODE）——通常是两个包的 Name/Publisher/Version 不一致" }

$signTool = Find-SdkTool 'signtool.exe'
Write-Host '== signtool sign'
& $signTool sign /fd SHA256 /f $PfxPath /p $PfxPassword /a $OutputPath
if ($LASTEXITCODE -ne 0) { throw "signtool sign 失败（exit $LASTEXITCODE）" }

Write-Host "== 完成: $OutputPath ($('{0:N1}' -f ((Get-Item $OutputPath).Length / 1MB)) MB)"
