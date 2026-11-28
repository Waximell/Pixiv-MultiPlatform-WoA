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

. (Join-Path $PSScriptRoot 'sdk-tools.ps1')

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

# resources.pri（任务栏 / 开始菜单找 targetsize 与 altform 图标全靠它）
#
# 这里不再用仓库里手写的 priconfig.xml：手写版在 CI 上被 makepri 判为无效
#   PRI175: 0xdef00501 - Initializing Indexer
#   PRI223: 0xdef00501 - Schema Validation Failed. Required attribute 'name' is missing.
# makepri 自带的 createconfig 生成的配置一定是它自己认可的，所以现场生成一份。
# 生成失败才退回仓库里那份，并明确告警（缺 resources.pri 时图标会掉回基名图）。
function Invoke-PriTool {
    param([string]$Exe, [string[]]$Arguments, [string]$LogTag)
    $outFile = Join-Path $env:TEMP "$LogTag.out.txt"
    $errFile = Join-Path $env:TEMP "$LogTag.err.txt"
    # 用 Start-Process 重定向：pwsh 7 对未重定向的 native 调用抛
    # "StandardOutputEncoding is only supported when standard output is redirected"。
    $proc = Start-Process -FilePath $Exe -ArgumentList $Arguments -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        Output   = @(Get-Content $outFile, $errFile -ErrorAction SilentlyContinue | Select-Object -Last 20)
    }
}

$priCreated = $false
try {
    $makePri = Find-SdkTool 'makepri.exe'
    Write-Host "   makepri: $makePri"

    $genCfg = Join-Path $env:TEMP 'priconfig.generated.xml'
    if (Test-Path $genCfg) { Remove-Item $genCfg -Force }
    $gen = Invoke-PriTool -Exe $makePri -Arguments @('createconfig', '/cf', $genCfg, '/dq', 'en-US', '/o') -LogTag 'makepri-createconfig'
    if ($gen.ExitCode -ne 0 -or -not (Test-Path $genCfg)) {
        Write-Warning "makepri createconfig 失败（exit $($gen.ExitCode)），退回仓库里的 priconfig.xml"
        $gen.Output | ForEach-Object { Write-Host "     createconfig> $_" }
        $cfg = Join-Path $PSScriptRoot 'priconfig.xml'
    } else {
        $cfg = $genCfg
    }

    $priFile = Join-Path $stage 'resources.pri'
    $res = Invoke-PriTool -Exe $makePri -Arguments @('new', '/pr', $stage, '/cf', $cfg, '/of', $priFile, '/in', $Identity, '/o') -LogTag 'makepri-new'
    if ($res.ExitCode -ne 0) {
        Write-Warning "makepri new 退出码 $($res.ExitCode)，resources.pri 没生成"
        $res.Output | ForEach-Object { Write-Host "     makepri> $_" }
    } elseif (-not (Test-Path $priFile)) {
        Write-Warning 'resources.pri 没生成（makepri 没报错？）'
    } else {
        $priCreated = $true
        Write-Host "   resources.pri: $('{0:N0}' -f ((Get-Item $priFile).Length)) B"
    }
} catch {
    Write-Warning "跳过 resources.pri：$_"
}

if (-not $priCreated) {
    Write-Warning 'resources.pri 缺失：任务栏/开始菜单图标可能退回基名图（44/150），其余功能不受影响'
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
