# Tests automatiques de la fenetre, en vrai : une copie d'essai (dossier a part, signaux a part) est lancee,
# pilotee et verifiee. L'app installee, ses reglages et ses raccourcis ne sont jamais touches.
#   powershell -ExecutionPolicy Bypass -File outils\Test-Fenetre.ps1 [-Out <dossier des captures>]
# 1. Ecrans : captures + verifications faites dans la fenetre (clavier, recherche, alertes, reglages)
# 2. Fenetre preparee en avance : prete, cachee (ni barre des taches ni Alt+Tab), montree en un instant,
#    fermee par Quitter, partie seule quand l'icone s'arrete
param([string]$Out = (Join-Path $env:TEMP 'claudeswitch-test-fenetre'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$app = (Resolve-Path (Join-Path $PSScriptRoot '..\ClaudeSwitch.ps1')).Path
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:Pass = 0; $script:Fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
    if ($ok) { $script:Pass++; Write-Host "  OK    $name" -ForegroundColor Green }
    else { $script:Fail++; Write-Host "  ECHEC $name $detail" -ForegroundColor Red }
}

Write-Host 'Ecrans et verifications dans la fenetre' -ForegroundColor Cyan
Remove-Item $Out -Recurse -Force -ErrorAction SilentlyContinue
& (Join-Path $PSScriptRoot 'Snapshot.ps1') -Out $Out -Lang fr | Out-Null
$vf = Join-Path $Out 'verifs-fr.txt'
if (-not (Test-Path $vf)) { Check 'verifications de la fenetre lancees' $false '(pas de verifs-fr.txt : voir les avertissements ci-dessus)' }
else {
    foreach ($l in Get-Content $vf -Encoding UTF8 | Where-Object { $_ }) { Check ($l.Substring(6)) ($l -like 'OK*') }
}
foreach ($png in 'comptes', 'reglages2', 'menu-terminal', 'clavier', 'recherche', 'panneau-icone') {
    Check "capture $png" (Test-Path (Join-Path $Out "fr-$png.png"))
}

Write-Host 'Fenetre preparee en avance' -ForegroundColor Cyan
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices; using System.Text;
namespace CsTest { public static class W {
  public struct RECT { public int L, T, R, B; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int i);
  delegate bool EP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EP f, IntPtr l);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  public static IntPtr Find(int pid) {
    IntPtr f = IntPtr.Zero;
    EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p); var sb = new StringBuilder(200); GetWindowText(h, sb, 200);
      if (p == pid && sb.ToString() == "Claude Switch") { f = h; return false; } return true; }, IntPtr.Zero);
    return f;
  }
}}
"@
$root = Join-Path $env:TEMP ('cs-test-fenetre-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $root | Out-Null
$utf8 = New-Object Text.UTF8Encoding($false)
$state = [pscustomobject]@{
    accounts = @([pscustomobject]@{ id = 't1'; name = 'Perso'; email = 'perso@example.com'; color = '#FF8CC8'; uuid = ''; codeDir = (Join-Path $root 'code') })
    desktopActive = 't1'; codeActive = 't1'; dataDir = ''
    settings = [pscustomobject]@{ switchCode = $false; tray = $false; updateCheck = $false; lastSeenVersion = '99.0.0' }
}
[IO.File]::WriteAllText((Join-Path $root 'state.json'), (ConvertTo-Json $state -Depth 6), $utf8)
$env:CLAUDESWITCH_ROOT = $root; $env:CLAUDESWITCH_WINTEST = '1'
$created = $false
$tray = New-Object Threading.Mutex($true, 'Local\ClaudeSwitchTray-essai', [ref]$created)   # fausse icone pres de l'horloge
$procs = @()
try {
    $p = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$app`" -Standby"
    $procs += $p
    $ev = $null; $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not [Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchWindowShow-essai', [ref]$ev) -and $sw.ElapsedMilliseconds -lt 30000) { Start-Sleep -Milliseconds 100 }
    Check "prete en arriere-plan ($([int]($sw.ElapsedMilliseconds / 100) / 10) s)" ([bool]$ev)
    $vis = $null; $visNo = -not [Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchWindowVisible-essai', [ref]$vis); if ($vis) { $vis.Dispose() }
    Check 'cachee : pas marquee "a l''ecran"' $visNo
    $h = [IntPtr]::Zero; $sw.Restart()
    while ($h -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 15000) { Start-Sleep -Milliseconds 200; $h = [CsTest.W]::Find($p.Id) }
    Start-Sleep 3   # fin du chargement (cartes, verifications d'apres affichage)
    # Demande de mise a jour silencieuse de l'icone : prise en compte par la fenetre preparee
    [IO.File]::WriteAllText((Join-Path $root 'fenetre-maj.txt'), '99.0.0')
    # (Windows ralentit les minuteries d'une fenetre cachee : jusqu'a 6 ou 7 s, processeur au repos)
    $sw.Restart(); while ((Test-Path (Join-Path $root 'fenetre-maj.txt')) -and $sw.ElapsedMilliseconds -lt 15000) { Start-Sleep -Milliseconds 100 }
    Start-Sleep -Milliseconds 300
    Check 'mise a jour silencieuse : demande prise par la fenetre preparee' (-not (Test-Path (Join-Path $root 'fenetre-maj.txt')) -and (Select-String -Path (Join-Path $root 'switch.log') -Pattern 'Mise a jour silencieuse demandee' -Quiet))
    # Memoire rendue a Windows apres 20 s ; la fenetre doit quand meme apparaitre en un instant ensuite
    while (((Get-Date) - $p.StartTime).TotalSeconds -lt 27) { Start-Sleep -Milliseconds 500 }
    $p.Refresh(); $wsMb = [int]($p.WorkingSet64 / 1MB)
    Check "cachee, peu de memoire vive ($wsMb Mo)" ($wsMb -lt 130)
    $rc = New-Object CsTest.W+RECT; [void][CsTest.W]::GetWindowRect($h, [ref]$rc)
    Check 'cachee hors de l''ecran' ($h -ne [IntPtr]::Zero -and $rc.L -lt -10000)
    Check 'ni dans la barre des taches ni dans Alt+Tab' ((([CsTest.W]::GetWindowLong($h, -20)) -band 0x80) -ne 0)
    if ($ev) {
        $sw.Restart(); [void]$ev.Set()
        do { Start-Sleep -Milliseconds 10; [void][CsTest.W]::GetWindowRect($h, [ref]$rc) } while ($rc.L -lt -10000 -and $sw.ElapsedMilliseconds -lt 5000)
        $ms = $sw.ElapsedMilliseconds
        Start-Sleep -Milliseconds 300; [void][CsTest.W]::GetWindowRect($h, [ref]$rc)   # gauche puis haut : deux deplacements
        $wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        Check "montree en un instant ($ms ms)" ($ms -lt 1000)
        Check 'a l''ecran, en entier' ($rc.L -ge $wa.Left - 8 -and $rc.T -ge $wa.Top - 8 -and $rc.R -le $wa.Right + 8 -and ($rc.R - $rc.L) -gt 200) ("fenetre $($rc.L),$($rc.T)-$($rc.R),$($rc.B) ecran $($wa.Left),$($wa.Top)-$($wa.Right),$($wa.Bottom)")
        Start-Sleep -Milliseconds 400
        $vis = $null; $visOk = [Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchWindowVisible-essai', [ref]$vis); if ($vis) { $vis.Dispose() }
        Check 'marquee "a l''ecran" une fois montree (pas de mise a jour silencieuse)' $visOk
        Check 'visible dans la barre des taches une fois montree' ((([CsTest.W]::GetWindowLong($h, -20)) -band 0x80) -eq 0)
        # Son propre bouton (icone de Claude Switch), pas celui de PowerShell. Windows 11 seulement.
        try {
            Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
            $ae = [Windows.Automation.AutomationElement]
            $bar = $ae::RootElement.FindFirst('Children', (New-Object Windows.Automation.PropertyCondition($ae::ClassNameProperty, 'Shell_TrayWnd')))
            $ids = @($bar.FindAll('Descendants', (New-Object Windows.Automation.PropertyCondition($ae::ControlTypeProperty, [Windows.Automation.ControlType]::Button))) | ForEach-Object { $_.Current.AutomationId } | Where-Object { $_ -like 'Appid:*' })
        } catch { $ids = @() }
        if ($ids.Count) { Check 'barre des taches : bouton au nom de Claude Switch' ($ids -contains 'Appid: ClaudeSwitch.App') }
        [void]$ev.Set(); Start-Sleep -Milliseconds 600
        Check 'deuxieme demande : reste ouverte' (-not $p.HasExited)
        $q = $null; [void][Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchWindowQuit-essai', [ref]$q)
        if ($q) { [void]$q.Set() }
        Check 'fermee par Quitter' ($p.WaitForExit(10000))
        # Le test lache le signal "montrer" de cette fenetre : sinon il lui survit et la suivante en herite
        $ev.Dispose(); $ev = $null
        if ($q) { $q.Dispose(); $q = $null }
    }
    $p2 = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$app`" -Standby"
    $procs += $p2
    $sw.Restart()
    while (-not [Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchWindowShow-essai', [ref]$ev) -and $sw.ElapsedMilliseconds -lt 30000) { Start-Sleep -Milliseconds 100 }
    Start-Sleep 2
    $p3 = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$app`" -Standby"
    $procs += $p3
    Check 'une seule fenetre preparee a la fois' ($p3.WaitForExit(20000))
    $tray.ReleaseMutex(); $tray.Dispose(); $tray = $null
    $sw.Restart(); $p2gone = $p2.WaitForExit(30000)
    $mm = $null; $still = [Threading.Mutex]::TryOpenExisting('LocalClaudeSwitchTray-essai', [ref]$mm); if ($mm) { $mm.Dispose() }
    Check "partie seule quand l'icone s'arrete ($([int]($sw.ElapsedMilliseconds / 100) / 10) s)" ($p2gone -and $sw.ElapsedMilliseconds -lt 10000) ("icone encore vue : $still ; p3 fini : $($p3.HasExited) ; journal : " + ((Get-Content (Join-Path $root 'switch.log') -ErrorAction SilentlyContinue | Select-Object -Last 4) -join ' / '))
    $err = @(Get-Content (Join-Path $root 'switch.log') -ErrorAction SilentlyContinue | Where-Object { $_ -match 'ERREUR|erreur|impossible|indisponible' })
    Check 'journal sans erreur' (-not $err.Count) ($err -join ' / ')
} finally {
    if ($tray) { try { $tray.ReleaseMutex() } catch {}; $tray.Dispose() }
    $procs | Where-Object { -not $_.HasExited } | ForEach-Object { $_.Kill() }
    Remove-Item Env:\CLAUDESWITCH_ROOT, Env:\CLAUDESWITCH_WINTEST -ErrorAction SilentlyContinue
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Icone pres de l''horloge (et compagnon)' -ForegroundColor Cyan
$root = Join-Path $env:TEMP ('cs-test-icone-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path (Join-Path $root 'code\sessions') | Out-Null
$state = [pscustomobject]@{
    accounts = @([pscustomobject]@{ id = 't1'; name = 'Perso'; email = 'perso@example.com'; color = '#FF8CC8'; uuid = ''; codeDir = (Join-Path $root 'code') })
    desktopActive = 't1'; codeActive = 't1'; dataDir = ''
    settings = [pscustomobject]@{ switchCode = $false; tray = $true; bubble = $true; updateCheck = $false; prewarm = $false; lastSeenVersion = '99.0.0' }
}
[IO.File]::WriteAllText((Join-Path $root 'state.json'), (ConvertTo-Json $state -Depth 6), $utf8)
$env:CLAUDESWITCH_ROOT = $root; $env:CLAUDESWITCH_WINTEST = '1'
$tp = $null
try {
    $tp = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$app`" -Tray"
    $log = Join-Path $root 'switch.log'; $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not ((Test-Path $log) -and (Select-String -Path $log -Pattern 'Icone pres de l.horloge lancee' -Quiet)) -and $sw.ElapsedMilliseconds -lt 30000 -and -not $tp.HasExited) { Start-Sleep -Milliseconds 200 }
    Check "icone lancee ($([int]($sw.ElapsedMilliseconds / 100) / 10) s)" ((Test-Path $log) -and (Select-String -Path $log -Pattern 'Icone pres de l.horloge lancee' -Quiet))
    Start-Sleep 8   # compagnon affiche, quelques tours de surveillance
    Check 'icone toujours la apres quelques secondes' (-not $tp.HasExited)
    # Deuxieme icone lancee par erreur : s'arrete aussitot, sans ouvrir de fenetre
    $tp2 = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$app`" -Tray"
    $gone = $tp2.WaitForExit(15000)
    Check 'deuxieme icone : s''arrete seule, sans fenetre' ($gone -and [CsTest.W]::Find($tp2.Id) -eq [IntPtr]::Zero)
    if (-not $gone) { $tp2.Kill() }
    $q = $null; if ([Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchTrayQuit-essai', [ref]$q)) { [void]$q.Set() }
    Check 'icone fermee par Quitter' ($tp.WaitForExit(10000))
    $err = @(Get-Content $log -ErrorAction SilentlyContinue | Where-Object { $_ -match 'ERREUR|erreur|impossible|indisponible' })
    Check 'journal de l''icone sans erreur' (-not $err.Count) ($err -join ' / ')
} finally {
    if ($tp -and -not $tp.HasExited) { $tp.Kill() }
    Remove-Item Env:\CLAUDESWITCH_ROOT, Env:\CLAUDESWITCH_WINTEST -ErrorAction SilentlyContinue
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "$($script:Pass) reussis, $($script:Fail) en echec  (captures : $Out)" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $script:Fail
