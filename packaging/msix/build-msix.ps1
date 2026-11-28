<#
.SYNOPSIS
    把一个 jpackage app image 目录打成已签名的 MSIX。

.DESCRIPTION
    输入是 WF1 产出的 windows-arm64.zip（或上游 windows.zip）解压出来的
    Pixiv-MultiPlatform\ 目录，里面是 Pixiv-MultiPlatform.exe + app\ + runtime\。

    流程：stage 目录 → 拷图标 → 渲染 AppxManifest → makepri 生成 resources.pri
          → makeappx pack → signtool sign。

    makeappx / makepri / signtool 来自 Windows SDK；脚本会在常见路径里找，
    找不到就报出搜索过的路径，方便在 CI 里补安装步骤。

.PARAMETER AppDir
    解压后的 app image 根目录（含 Pixiv-MultiPlatform.exe）。

.PARAMETER Arch
    arm64 或 x64，写进 Identity 的 ProcessorArchitecture，并用来核对 exe 的 PE 架构。

.PARAMETER Version
    四段数字版本，例如 1.8.8.0。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$AppDir,
    [Parameter(Mandatory)][ValidateSet('arm64', 'x64')][string]$Arch,
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$OutputPath,
    [Parameter(Mandatory)][string]$PfxPath,
    [Parameter(Mandatory)][string]$PfxPassword,
    [string]$Identity = 'Waximell.PixivMultiPlatform',
    [string]$Publisher = 'CN=Waximell, C=CN',
    [string]$PublisherDisplay = 'Waximell',
    [string]$DisplayName = 'Pixiv MultiPlatform',
    [string]$Description = 'Pixiv 第三方客户端（Windows 便携移植版）',
    [string]$WorkDir
)

$ErrorActionPreference = 'Stop'

function Find-SdkTool {
    param([string]$Name)

    $roots = @(
        (Join-Path ${env:ProgramFiles} 'Windows Kits\10\bin'),
        (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin')
    ) | Where-Object { $_ -and (Test-Path $_) }

    # 工具目录按架构分：x64 宿主只能用 x64 的 exe，ARM64 宿主两种都能跑（x64 走模拟层）。
    # 以前固定先找 arm64，在 x64 runner 上就会拿到 arm64 版 makeappx，
    # 报 "The specified executable is not a valid application for this OS platform"。
    $hostArch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $archOrder = if ($hostArch -eq 'arm64') { @('arm64', 'x64') } else { @('x64') }

    $candidates = @()
    foreach ($root in $roots) {
        foreach ($archDir in $archOrder) {
            $candidates += Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending |
                ForEach-Object { Join-Path $_.FullName "$archDir\$Name" }
        }
    }

    foreach ($c in $candidates) {
        if (Test-Path $c) { return (Resolve-Path $c).Path }
    }

    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    throw "找不到 $Name。搜索过的位置：`n  " + ($candidates -join "`n  ")
}

function Get-PeMachine {
    param([string]$Path)
    $fs = [IO.File]::OpenRead($Path)
    try {
        $br = New-Object IO.BinaryReader($fs)
        $fs.Position = 0x3C
        $peOffset = $br.ReadInt32()
        $fs.Position = $peOffset
        if ($br.ReadUInt32() -ne 0x00004550) { throw "不是 PE 文件: $Path" }
        return $br.ReadUInt16()
    } finally { $fs.Dispose() }
}

$expectedMachine = switch ($Arch) { 'arm64' { 0xAA64 } 'x64' { 0x8664 } }

$AppDir = (Resolve-Path $AppDir).Path
$exe = Join-Path $AppDir 'Pixiv-MultiPlatform.exe'
if (-not (Test-Path $exe)) {
    throw "app image 里没有 Pixiv-MultiPlatform.exe：$AppDir`n实际内容：`n" +
    ((Get-ChildItem $AppDir | Select-Object -ExpandProperty Name) -join ', ')
}

$machine = Get-PeMachine $exe
if ($machine -ne $expectedMachine) {
    throw ("exe 架构不符：期望 0x{0:X4}（{1}），实际 0x{2:X4} —— 拿错 zip 了？" -f $expectedMachine, $Arch, $machine)
}

if (-not (Test-Path $PfxPath)) { throw "找不到签名证书: $PfxPath" }
if ([string]::IsNullOrEmpty($PfxPassword)) { throw 'PfxPassword 为空：检查 GitHub Secret MSIX_PFX_PASSWORD 是否已设置' }

if (-not $WorkDir) { $WorkDir = Join-Path ([IO.Path]::GetTempPath()) "msix-$Arch-$(Get-Random)" }
$stage = Join-Path $WorkDir 'stage'
if (Test-Path $WorkDir) { Remove-Item $WorkDir -Recurse -Force -EA 0 }
New-Item -ItemType Directory -Force -Path $stage | Out-Null

Write-Host "== [$Arch] stage: $stage"
Copy-Item -Path (Join-Path $AppDir '*') -Destination $stage -Recurse -Force

# 图标
$assetsSrc = Join-Path $PSScriptRoot 'assets'
if (-not (Test-Path $assetsSrc)) { throw "找不到图标目录: $assetsSrc（先跑 make-assets.ps1）" }
$assetsDst = Join-Path $stage 'Assets'
New-Item -ItemType Directory -Force -Path $assetsDst | Out-Null
Copy-Item -Path (Join-Path $assetsSrc '*.png') -Destination $assetsDst -Force
Write-Host "   图标: $((Get-ChildItem $assetsDst -Filter *.png).Count) 个"

# Manifest
$template = Get-Content (Join-Path $PSScriptRoot 'AppxManifest.template.xml') -Raw -Encoding utf8
$manifest = $template
$manifest = $manifest.Replace('{{IDENTITY}}', $Identity)
$manifest = $manifest.Replace('{{PUBLISHER}}', $Publisher)
$manifest = $manifest.Replace('{{PUBLISHER_DISPLAY}}', $PublisherDisplay)
$manifest = $manifest.Replace('{{DISPLAYNAME}}', $DisplayName)
$manifest = $manifest.Replace('{{DESCRIPTION}}', $Description)
$manifest = $manifest.Replace('{{VERSION}}', $Version)
$manifest = $manifest.Replace('{{ARCH}}', $Arch)
Set-Content -Path (Join-Path $stage 'AppxManifest.xml') -Value $manifest -Encoding utf8 -NoNewline
Write-Host "   Identity: $Identity / $Version / $Arch / $Publisher"

# resources.pri（任务栏与开始菜单的图标查找依赖它；缺了通常能装但图标会掉回默认）
try {
    $makePri = Find-SdkTool 'makepri.exe'
    # 用 Start-Process 重定向到文件，而不是 "& exe ... 2>&1"：
    # PowerShell 7 在未重定向 stdout 的 native 调用上会抛
    # "StandardOutputEncoding is only supported when standard output is redirected"。
    $priOut = Join-Path $env:TEMP 'makepri.out.txt'
    $priErr = Join-Path $env:TEMP 'makepri.err.txt'
    $priArgs = @('new', '/pr', $stage, '/cf', (Join-Path $PSScriptRoot 'priconfig.xml'), '/of', (Join-Path $stage 'resources.pri'), '/in', $Identity, '/o')
    $priProc = Start-Process -FilePath $makePri -ArgumentList $priArgs -NoNewWindow -Wait -PassThru -RedirectStandardOutput $priOut -RedirectStandardError $priErr
    if ($priProc.ExitCode -ne 0) {
        Write-Warning "makepri 退出码 $($priProc.ExitCode)，resources.pri 可能没生成"
        Get-Content $priOut, $priErr -ErrorAction SilentlyContinue | Select-Object -Last 20 | ForEach-Object { Write-Host "     makepri> $_" }
    }
    elseif (-not (Test-Path (Join-Path $stage 'resources.pri'))) { Write-Warning 'resources.pri 没生成（makepri 没报错？）' }
    else { Write-Host "   resources.pri: $('{0:N0}' -f ((Get-Item (Join-Path $stage 'resources.pri')).Length)) B" }
} catch {
    Write-Warning "跳过 resources.pri：$_"
}

# 打包
$makeAppx = Find-SdkTool 'makeappx.exe'
if (-not $OutputPath.EndsWith('.msix')) { throw "OutputPath 必须以 .msix 结尾: $OutputPath" }
if (Test-Path $OutputPath) { Remove-Item $OutputPath -Force }
Write-Host "== [$Arch] makeappx pack"
& $makeAppx pack /d $stage /p $OutputPath /o
if ($LASTEXITCODE -ne 0) { throw "makeappx pack 失败（exit $LASTEXITCODE）" }
Write-Host "   未签名包: $('{0:N1}' -f ((Get-Item $OutputPath).Length / 1MB)) MB"

# 签名
$signTool = Find-SdkTool 'signtool.exe'
Write-Host "== [$Arch] signtool sign"
& $signTool sign /fd SHA256 /f $PfxPath /p $PfxPassword /a $OutputPath
if ($LASTEXITCODE -ne 0) { throw "signtool sign 失败（exit $LASTEXITCODE）——密码不对或证书已过期？" }

Write-Host "== [$Arch] 完成: $OutputPath ($('{0:N1}' -f ((Get-Item $OutputPath).Length / 1MB)) MB)"
