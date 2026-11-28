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

$srcRaw = [System.Drawing.Image]::FromFile($Source)
Write-Host "源图: $Source ($($srcRaw.Width)x$($srcRaw.Height))"

# 源图是圆角形状，四角的 alpha=0。MSIX 的磁贴/开始菜单图标如果带透明边，
# Windows 会把整张图按比例缩小画在中间，看起来四周留了一圈空白。
# 所以先把透明像素按"主体色"填平（等于把图标放到 100%），再缩放。
function Get-FlattenedIcon {
    param([System.Drawing.Image]$Image)

    $bmp = New-Object System.Drawing.Bitmap($Image.Width, $Image.Height, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.DrawImage($Image, 0, 0, $Image.Width, $Image.Height)
    $g.Dispose()

    # 取主体色：统计不透明像素里出现最多的颜色（粗略量化到 8 级，避免渐变把计数摊薄）
    $counts = @{}
    for ($y = 0; $y -lt $bmp.Height; $y += 3) {
        for ($x = 0; $x -lt $bmp.Width; $x += 3) {
            $c = $bmp.GetPixel($x, $y)
            if ($c.A -lt 200) { continue }
            $key = '{0},{1},{2}' -f ($c.R -band 0xF8), ($c.G -band 0xF8), ($c.B -band 0xF8)
            if ($counts.ContainsKey($key)) { $counts[$key]++ } else { $counts[$key] = 1 }
        }
    }
    $top = $counts.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1
    $parts = $top.Key -split ','
    $bg = [System.Drawing.Color]::FromArgb(255, [int]$parts[0], [int]$parts[1], [int]$parts[2])
    Write-Host "主体色: R=$($bg.R) G=$($bg.G) B=$($bg.B)（$($top.Value) 个采样像素）"
    $script:FlattenBgColor = $bg

    for ($y = 0; $y -lt $bmp.Height; $y++) {
        for ($x = 0; $x -lt $bmp.Width; $x++) {
            $c = $bmp.GetPixel($x, $y)
            if ($c.A -eq 255) { continue }
            # 半透明像素与主体色做 alpha 合成，全透明直接填主体色
            $a = $c.A / 255.0
            $r = [int][Math]::Round($c.R * $a + $bg.R * (1 - $a))
            $gg = [int][Math]::Round($c.G * $a + $bg.G * (1 - $a))
            $b = [int][Math]::Round($c.B * $a + $bg.B * (1 - $a))
            $bmp.SetPixel($x, $y, [System.Drawing.Color]::FromArgb(255, $r, $gg, $b))
        }
    }
    return $bmp
}

$src = Get-FlattenedIcon -Image $srcRaw
$script:BgColor = $script:FlattenBgColor
$srcRaw.Dispose()
Write-Host "已填平透明边：$($src.Width)x$($src.Height)，四周不再有透明像素"

function Save-Resized {
    param([System.Drawing.Image]$Image, [int]$Size, [string]$Path)
    $bmp = New-Object System.Drawing.Bitmap $Size, $Size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    # 背景用主体色而不是透明：缩小采样时边缘像素会和背景混合，
    # 用透明背景就会在四周留下一圈半透明的毛边。
    $g.Clear($script:BgColor)
    $g.DrawImage($Image, 0, 0, $Size, $Size)
    $g.Dispose()

    # 兜底：把任何残留的半透明像素压成不透明（Alpha 强制 255），
    # 保证磁贴图标四周一个透明像素都没有。
    for ($y = 0; $y -lt $Size; $y++) {
        for ($x = 0; $x -lt $Size; $x++) {
            $c2 = $bmp.GetPixel($x, $y)
            if ($c2.A -ne 255) { $bmp.SetPixel($x, $y, [System.Drawing.Color]::FromArgb(255, $c2.R, $c2.G, $c2.B)) }
        }
    }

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
