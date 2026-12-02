# Genere ClaudeSwitch.ico (16 a 256 px) et ClaudeSwitch.png (256 px).
# Fond terracotta, etincelle claire au centre, deux fleches de bascule autour.
# Chaque taille est dessinee a part (traits plus epais en petit) pour rester nette.
#   powershell -ExecutionPolicy Bypass -File outils\Make-Icon.ps1 [-Preview chemin.png]
param([string]$Preview)
Add-Type -AssemblyName System.Drawing
$ErrorActionPreference = 'Stop'
$AppDir = Split-Path $PSScriptRoot -Parent

$BgTop   = [Drawing.ColorTranslator]::FromHtml('#E08462')
$BgBot   = [Drawing.ColorTranslator]::FromHtml('#C95F3D')
$Ink     = [Drawing.ColorTranslator]::FromHtml('#FFF7EF')

function New-RoundRect([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    $d = 2 * $r
    $p.AddArc($x, $y, $d, $d, 180, 90); $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90); $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $p.CloseFigure(); return $p
}

# Etincelle : rayons effiles de longueurs un peu irregulieres
function Add-Spark($g, [float]$cx, [float]$cy, [float]$r, [int]$rays, [float]$base) {
    $brush = New-Object Drawing.SolidBrush($Ink)
    $lens = @(1.0, 0.78, 0.92, 0.72, 0.98, 0.82, 0.88, 0.75, 1.0, 0.8, 0.9, 0.74)
    for ($i = 0; $i -lt $rays; $i++) {
        $a = (2 * [Math]::PI * $i / $rays) - [Math]::PI / 2 + 0.12
        $len = $r * $lens[$i % $lens.Count]
        $ux = [Math]::Cos($a); $uy = [Math]::Sin($a)
        $pts = @(
            (New-Object Drawing.PointF(($cx - $uy * $base), ($cy + $ux * $base))),
            (New-Object Drawing.PointF(($cx + $ux * $len - $uy * $base * 0.35), ($cy + $uy * $len + $ux * $base * 0.35))),
            (New-Object Drawing.PointF(($cx + $ux * $len * 1.04), ($cy + $uy * $len * 1.04))),
            (New-Object Drawing.PointF(($cx + $ux * $len + $uy * $base * 0.35), ($cy + $uy * $len - $ux * $base * 0.35))),
            (New-Object Drawing.PointF(($cx + $uy * $base), ($cy - $ux * $base)))
        )
        $g.FillPolygon($brush, [Drawing.PointF[]]$pts)
    }
    $g.FillEllipse($brush, $cx - $base * 1.3, $cy - $base * 1.3, $base * 2.6, $base * 2.6)
}

# Arc + pointe de fleche (sens horaire), angles en degres facon GDI
function Add-Arrow($g, [float]$cx, [float]$cy, [float]$R, [float]$from, [float]$to, [float]$pen, [float]$head) {
    $headDeg = ($head * 0.75 / $R) * 180 / [Math]::PI
    $p = New-Object Drawing.Pen($Ink, $pen)
    $p.StartCap = 'Round'; $p.EndCap = 'Flat'
    $g.DrawArc($p, $cx - $R, $cy - $R, 2 * $R, 2 * $R, $from, ($to - $from - $headDeg))
    $t = ($to - $headDeg) * [Math]::PI / 180
    $bx = $cx + $R * [Math]::Cos($t); $by = $cy + $R * [Math]::Sin($t)
    $nx = [Math]::Cos($t); $ny = [Math]::Sin($t)
    $tx = - [Math]::Sin($t); $ty = [Math]::Cos($t)
    $tipA = $to * [Math]::PI / 180
    $tip = New-Object Drawing.PointF(($cx + $R * [Math]::Cos($tipA) + $tx * $head * 0.25), ($cy + $R * [Math]::Sin($tipA) + $ty * $head * 0.25))
    $pts = @(
        (New-Object Drawing.PointF(($bx + $nx * $head * 0.62), ($by + $ny * $head * 0.62))),
        $tip,
        (New-Object Drawing.PointF(($bx - $nx * $head * 0.62), ($by - $ny * $head * 0.62)))
    )
    $g.FillPolygon((New-Object Drawing.SolidBrush($Ink)), [Drawing.PointF[]]$pts)
}

function New-IconBitmap([int]$size) {
    $k = 4; $S = $size * $k
    $big = New-Object Drawing.Bitmap($S, $S)
    $g = [Drawing.Graphics]::FromImage($big)
    $g.SmoothingMode = 'AntiAlias'; $g.PixelOffsetMode = 'HighQuality'
    $small = $size -le 24
    $m = $(if ($small) { 0 } else { $S * 0.04 })
    $bg = New-RoundRect $m $m ($S - 2 * $m) ($S - 2 * $m) ($S * $(if ($small) { 0.2 } else { 0.22 }))
    $grad = New-Object Drawing.Drawing2D.LinearGradientBrush((New-Object Drawing.Point(0, 0)), (New-Object Drawing.Point(0, $S)), $BgTop, $BgBot)
    $g.FillPath($grad, $bg)
    $c = $S / 2
    if ($small) {
        Add-Arrow $g $c $c ($S * 0.33) 200 345 ($S * 0.13) ($S * 0.30)
        Add-Arrow $g $c $c ($S * 0.33) 20 165 ($S * 0.13) ($S * 0.30)
        Add-Spark $g $c $c ($S * 0.15) 8 ($S * 0.035)
    } else {
        Add-Arrow $g $c $c ($S * 0.335) 205 340 ($S * 0.085) ($S * 0.2)
        Add-Arrow $g $c $c ($S * 0.335) 25 160 ($S * 0.085) ($S * 0.2)
        Add-Spark $g $c $c ($S * 0.2) 12 ($S * 0.042)
    }
    $g.Dispose()
    $bmp = New-Object Drawing.Bitmap($size, $size)
    $g2 = [Drawing.Graphics]::FromImage($bmp)
    $g2.InterpolationMode = 'HighQualityBicubic'; $g2.PixelOffsetMode = 'HighQuality'
    $g2.DrawImage($big, 0, 0, $size, $size)
    $g2.Dispose(); $big.Dispose()
    return $bmp
}

# Entree ICO au format BMP 32 bits (lisible par tout Windows et System.Drawing)
function Get-DibBytes([Drawing.Bitmap]$bmp) {
    $s = $bmp.Width
    $ms = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter($ms)
    $w.Write([int]40); $w.Write([int]$s); $w.Write([int]($s * 2)); $w.Write([int16]1); $w.Write([int16]32)
    $w.Write([int]0); $w.Write([int]0); $w.Write([int]0); $w.Write([int]0); $w.Write([int]0); $w.Write([int]0)
    for ($y = $s - 1; $y -ge 0; $y--) { for ($x = 0; $x -lt $s; $x++) { $px = $bmp.GetPixel($x, $y); $w.Write([byte]$px.B); $w.Write([byte]$px.G); $w.Write([byte]$px.R); $w.Write([byte]$px.A) } }
    $rowBytes = [int]([Math]::Ceiling($s / 32) * 4)
    $w.Write((New-Object byte[] ($rowBytes * $s)))
    $w.Flush(); return ,$ms.ToArray()
}

$sizes = 16, 20, 24, 32, 40, 48, 64, 128, 256
$entries = foreach ($s in $sizes) {
    $bmp = New-IconBitmap $s
    if ($s -eq 256) {
        $ms = New-Object IO.MemoryStream; $bmp.Save($ms, [Drawing.Imaging.ImageFormat]::Png); $data = [byte[]]$ms.ToArray()
        $bmp.Save((Join-Path $AppDir 'ClaudeSwitch.png'), [Drawing.Imaging.ImageFormat]::Png)
    } else { $data = [byte[]](Get-DibBytes $bmp) }
    [pscustomobject]@{ Size = $s; Data = $data; Bmp = $bmp }
}
$out = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter($out)
$w.Write([int16]0); $w.Write([int16]1); $w.Write([int16]$entries.Count)
$offset = 6 + 16 * $entries.Count
foreach ($e in $entries) {
    $b = $(if ($e.Size -ge 256) { 0 } else { $e.Size })
    $w.Write([byte]$b); $w.Write([byte]$b); $w.Write([byte]0); $w.Write([byte]0)
    $w.Write([int16]1); $w.Write([int16]32); $w.Write([int]$e.Data.Length); $w.Write([int]$offset)
    $offset += $e.Data.Length
}
foreach ($e in $entries) { $w.Write([byte[]]$e.Data) }
$w.Flush()
[IO.File]::WriteAllBytes((Join-Path $AppDir 'ClaudeSwitch.ico'), $out.ToArray())

# Apercu : toutes les tailles sur fond sombre et clair (taille reelle + zoom x4 en petit)
if ($Preview) {
    $W = 900; $H = 520
    $pv = New-Object Drawing.Bitmap($W, $H); $g = [Drawing.Graphics]::FromImage($pv)
    $g.FillRectangle((New-Object Drawing.SolidBrush([Drawing.ColorTranslator]::FromHtml('#202020'))), 0, 0, $W, $H / 2)
    $g.FillRectangle((New-Object Drawing.SolidBrush([Drawing.ColorTranslator]::FromHtml('#F3F3F3'))), 0, $H / 2, $W, $H / 2)
    foreach ($row in 0, 1) {
        $x = 20; $y0 = $row * $H / 2 + 20
        foreach ($e in $entries | Where-Object { $_.Size -le 128 }) { $g.DrawImage($e.Bmp, $x, $y0, $e.Size, $e.Size); $x += $e.Size + 16 }
        $g.InterpolationMode = 'NearestNeighbor'; $x = 20
        foreach ($e in $entries | Where-Object { $_.Size -le 24 }) { $g.DrawImage($e.Bmp, $x, $y0 + 140, $e.Size * 4, $e.Size * 4); $x += $e.Size * 4 + 20 }
        $g.InterpolationMode = 'Default'
    }
    $g.Dispose(); $pv.Save($Preview, [Drawing.Imaging.ImageFormat]::Png)
}
"Icône générée : $($sizes -join ', ') px"
