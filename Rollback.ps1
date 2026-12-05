# Surveille le premier demarrage d'une nouvelle version de Claude Switch.
# Lance par l'ancienne version juste apres une mise a jour (copie dans le dossier de donnees,
# donc independant des fichiers remplaces). Si la nouvelle fenetre ne s'ouvre pas, on remet
# l'ancienne version, on note la version fautive pour ne plus la proposer, et on relance.
#
# update-pending.json (ecrit par l'ancienne version, efface par la nouvelle une fois sa fenetre affichee) :
#   { pid, appDir, backup, changed: [...], added: [...], from, to }
param([Parameter(Mandatory)][string]$Root, [int]$TimeoutSec = 120, [switch]$NoRelaunch)
$ErrorActionPreference = 'Stop'
$marker = Join-Path $Root 'update-pending.json'
$log    = Join-Path $Root 'switch.log'
function Write-Log([string]$m) { try { Add-Content -Path $log -Value ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $m) -Encoding UTF8 } catch {} }

if (-not (Test-Path $marker)) { exit 0 }
$p = [IO.File]::ReadAllText($marker, [Text.Encoding]::UTF8) | ConvertFrom-Json

$sw = [Diagnostics.Stopwatch]::StartNew()
$failed = $false
while ($true) {
    if (-not (Test-Path $marker)) { exit 0 }                          # la nouvelle version a demarre
    $alive = $false
    try { $alive = -not (Get-Process -Id ([int]$p.pid) -ErrorAction Stop).HasExited } catch {}
    if (-not $alive) {
        # Le processus peut avoir efface le marqueur juste avant de s'arreter
        Start-Sleep -Milliseconds 500
        if (-not (Test-Path $marker)) { exit 0 }
        $failed = $true; break
    }
    if ($sw.Elapsed.TotalSeconds -ge $TimeoutSec) {
        try { Stop-Process -Id ([int]$p.pid) -Force -ErrorAction Stop } catch {}
        $failed = $true; break
    }
    Start-Sleep -Milliseconds 500
}

Write-Log "La version $($p.to) n'a pas demarre : retour a la version $($p.from)"
# L'icone pres de l'horloge a peut-etre ete lancee avec le nouveau code. Seulement pour la vraie app :
# un essai (tests, autre dossier de donnees) ne doit jamais fermer l'icone de l'utilisateur.
$realRoot = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'ClaudeSwitch')).TrimEnd('\')
$isReal = [IO.Path]::GetFullPath($Root).TrimEnd('\') -eq $realRoot
$ev = $null
if ($isReal -and [Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchTrayQuit', [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() }
for ($i = 0; $i -lt 20 -and $isReal; $i++) {
    $m = $null
    if (-not [Threading.Mutex]::TryOpenExisting('Local\ClaudeSwitchTray', [ref]$m)) { break }
    $m.Dispose(); Start-Sleep -Milliseconds 250
}

$ok = $true
foreach ($f in @($p.changed)) {
    $src = Join-Path $p.backup $f
    if (-not (Test-Path $src)) { continue }
    $copied = $false
    for ($i = 0; $i -lt 20 -and -not $copied; $i++) {
        try { Copy-Item $src (Join-Path $p.appDir $f) -Force; $copied = $true } catch { Start-Sleep -Milliseconds 500 }
    }
    if (-not $copied) { $ok = $false; Write-Log "Retour impossible pour $f" }
}
foreach ($f in @($p.added)) { Remove-Item (Join-Path $p.appDir $f) -Force -ErrorAction SilentlyContinue }

# Version a ne plus proposer ; la fenetre relancee previent une fois ("vu" ajoute ensuite)
[IO.File]::WriteAllText((Join-Path $Root 'update-skip.txt'), [string]$p.to)
Remove-Item $marker -Force -ErrorAction SilentlyContinue
Write-Log $(if ($ok) { "Ancienne version $($p.from) remise" } else { "Ancienne version remise en partie seulement (voir $($p.backup))" })

if (-not $NoRelaunch) {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -WindowStyle Hidden -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $p.appDir 'ClaudeSwitch.ps1')`""
}
exit 1
