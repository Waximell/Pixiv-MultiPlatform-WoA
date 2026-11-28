<#
.SYNOPSIS
    从一张 256x256 的源图生成 MSIX 需要的全部图标（含 taskbar / 开始菜单用的 targetsize 组）。

.DESCRIPTION
    MSIX 的图标不是"一张图走天下"：除了 Square44x44Logo / Square150x150Logo / StoreLogo，
    任务栏和开始菜单还会按 targetsize 和 altform 去找专门尺寸的图。缺了它们，
    系统会退回一个模糊的缩放图，或者干脆显示默认图标。

    生成规则（qualifier 用点号与下划线分隔，与 MSIX 约定一致）：
      Square44x44Logo.scale-{100,125,150,200,400}.png
      Square150x150Logo.scale-{100,125,150,200,400}.png
      Square44x44Logo.targetsize-{16,24,32,48,256}.png
      Square44x44Logo.targetsize-{16,24,32,48}_altform-unplated.png   ← 任务栏
      Square44x44Logo.targetsize-{16,24,32,48}_altform-lightunplated.png
      StoreLogo.png (50x50)

    只在需要重新生成图标时手工跑一次；产物要提交进仓库，CI 不再做缩放。
#>
[CmdletBinding()]
param(
    [string]$Source = (Join-Path $PSScriptRoot '..\..\composeApp\icons\pixiv.png'),
    [string]$OutDir = (Join-Path $PSScriptRoot 'assets')
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$Source = (Resolve-Path $Source).Path
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

$src = [System.Drawing.Image]::FromFile($Source)
Write-Host "源图: $Source ($($src.Width)x$($src.Height))"
function Save-Resized {
    param([System.Drawing.Image]$Image, [int]$Size, [string]$Path)
    $bmp = New-Object System.Drawing.Bitmap $Size, $Size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    # 保留原图的透明角（圆角形状），只保证画面撑满四边：
    # 源图本身四周没有空白，缩放后图像边缘直接贴到画布边界。
    # 只做高质量缩放，不改动图形本身：原图的透明角、边缘的抗锯齿一律照原样保留，
    # 尽可能少改动上游素材。
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.DrawImage($Image, 0, 0, $Size, $Size)
    $g.Dispose()
    $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
}

# scale 组：44 与 150 的 100/125/150/200/400
foreach ($base in @(@{Name = 'Square44x44Logo'; Size = 44 }, @{Name = 'Square150x150Logo'; Size = 150 })) {
    foreach ($scale in @(100, 125, 150, 200, 400)) {
        $px = [int][Math]::Round($base.Size * $scale / 100.0)
        Save-Resized -Image $src -Size $px -Path (Join-Path $OutDir "$($base.Name).scale-$scale.png")
    }
}

# 无 qualifier 的基名文件：manifest 里直接引用的就是这两个名字，
# makeappx 打包时会按字面检查文件是否存在，缺了直接报
#   "The file name "Assets\Square150x150Logo.png" ... doesn't exist in the package"
# 系统在运行时才会按 scale/targetsize 挑更合适的变体，基名这份是保底。
foreach ($base in @(@{Name = 'Square44x44Logo'; Size = 44 }, @{Name = 'Square150x150Logo'; Size = 150 }, @{Name = 'Square71x71Logo'; Size = 71 })) {
    Save-Resized -Image $src -Size $base.Size -Path (Join-Path $OutDir "$($base.Name).png")
}

# targetsize 组：任务栏 / 开始菜单
foreach ($ts in @(16, 24, 32, 48, 256)) {
    Save-Resized -Image $src -Size $ts -Path (Join-Path $OutDir "Square44x44Logo.targetsize-$ts.png")
    if ($ts -ne 256) {
        Save-Resized -Image $src -Size $ts -Path (Join-Path $OutDir "Square44x44Logo.targetsize-${ts}_altform-unplated.png")
        Save-Resized -Image $src -Size $ts -Path (Join-Path $OutDir "Square44x44Logo.targetsize-${ts}_altform-lightunplated.png")
    }
}

Save-Resized -Image $src -Size 50 -Path (Join-Path $OutDir 'StoreLogo.png')
$src.Dispose()

$files = Get-ChildItem $OutDir -Filter *.png | Sort-Object Name
Write-Host "生成 $($files.Count) 个文件 -> $OutDir"
$files | ForEach-Object { "  {0}  {1}B" -f $_.Name, $_.Length }
