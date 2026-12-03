# Tests automatiques de Claude Switch.
# Tout se passe dans un dossier temporaire avec une fausse app Claude :
# les vraies sessions, l'etat et les variables d'environnement ne sont jamais touches.
#   powershell -ExecutionPolicy Bypass -File tests\Test-ClaudeSwitch.ps1
$ErrorActionPreference = 'Stop'
$tmp = Join-Path $env:TEMP ('cs-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$env:CLAUDESWITCH_ROOT = Join-Path $tmp 'root'
. (Join-Path $PSScriptRoot '..\ClaudeSwitch.ps1') -LoadOnly

# --- Fausse app Claude : un dossier "live", aucun processus ---
$live = Join-Path $tmp 'live'
function Get-ClaudeInstall { [pscustomobject]@{ Kind = 'fake'; ProcPattern = 'Z:\aucun\*'; Launch = ''; Exe = $null; Candidates = @($live) } }
# Claude "tourne" entre Start-Claude et Stop-Claude, avec le dossier live en ligne de commande
$script:Running = $false
$script:FakeCmd = ''
function Get-ClaudeProcs { if ($script:Running) { [pscustomobject]@{ ProcessId = 999999; CommandLine = $(if ($script:FakeCmd) { $script:FakeCmd } else { "claude.exe --user-data-dir=`"$live`"" }) } } }
$script:Started = 0
function Start-Claude { $script:Started++; $script:Running = $true }
$RealStopClaude = ${function:Stop-Claude}
function Stop-Claude { $script:Running = $false; $true }
function Wait-Pump { }
function New-Session([string]$dir, [string]$uuid) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content (Join-Path $dir 'Local State') '{}'
    [IO.File]::WriteAllText((Join-Path $dir 'config.json'), (@{ lastKnownAccountUuid = $uuid } | ConvertTo-Json))
    Set-Content (Join-Path $dir 'marker.txt') $uuid
}
function Get-Marker([string]$dir) { $m = Join-Path $dir 'marker.txt'; if (Test-Path $m) { (Get-Content $m -Raw).Trim() } else { '' } }

$script:Pass = 0; $script:Fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
    if ($ok) { $script:Pass++; Write-Host "  OK    $name" -ForegroundColor Green }
    else { $script:Fail++; Write-Host "  ECHEC $name $detail" -ForegroundColor Red }
}
function Throws([scriptblock]$sb) { try { & $sb; return '' } catch { return $_.Exception.Message } }

try {
    $script:State.settings.switchCode = $false   # ne jamais toucher a CLAUDE_CONFIG_DIR
    Save-State

    Write-Host 'Comptes et premiere bascule'
    New-Session $live 'uuid-A'
    $A = Add-Account 'Alice' 'a@test' '' $true
    $B = Add-Account 'Bob' 'b@test' '' $false
    Check 'A est le compte actif' ($script:State.desktopActive -eq $A.id)
    Check 'A a recupere son uuid' ($A.uuid -eq 'uuid-A')
    Check 'B : premiere fois' ((Get-SwitchKind $B) -eq 'first')
    Check 'A : deja dessus' ((Get-SwitchKind $A) -eq 'already')

    Invoke-Switch $B { param($m) }
    Check 'actif = B' ($script:State.desktopActive -eq $B.id)
    Check 'session A rangee' ((Get-Marker (Join-Path $DeskStash $A.id)) -eq 'uuid-A')
    Check 'session vierge pour B' ((Test-Path $live) -and -not (Get-Marker $live))
    Check 'Claude relance' ($script:Started -eq 1)

    Write-Host 'Aller-retour entre deux sessions'
    New-Session $live 'uuid-B'   # B se connecte
    Check 'A : bascule normale' ((Get-SwitchKind (Get-Acc $A.id)) -eq 'switch')
    Invoke-Switch (Get-Acc $A.id) { param($m) }
    Check 'session A revenue' ((Get-Marker $live) -eq 'uuid-A')
    Check 'session B rangee' ((Get-Marker (Join-Path $DeskStash $B.id)) -eq 'uuid-B')
    Invoke-Switch (Get-Acc $B.id) { param($m) }
    Check 'session B revenue' ((Get-Marker $live) -eq 'uuid-B')
    Check 'session A rangee de nouveau' ((Get-Marker (Join-Path $DeskStash $A.id)) -eq 'uuid-A')

    Write-Host 'Etat modifie par un autre processus'
    $other = Get-Content $StateFile -Raw | ConvertFrom-Json
    $other.settings.closeAfter = $false
    $other.desktopActive = $A.id
    Start-Sleep -Milliseconds 50
    [IO.File]::WriteAllText($StateFile, ($other | ConvertTo-Json -Depth 6))
    Check 'changement detecte' (Sync-State)
    Check 'reglage relu' ($script:State.settings.closeAfter -eq $false)
    Check 'pas de relecture inutile' (-not (Sync-State))
    $other.desktopActive = $B.id
    Start-Sleep -Milliseconds 50
    [IO.File]::WriteAllText($StateFile, ($other | ConvertTo-Json -Depth 6))
    Invoke-Switch (Get-Acc $A.id) { param($m) }   # doit relire l'etat avant de basculer
    Check 'bascule faite sur l''etat a jour' ((Get-Marker $live) -eq 'uuid-A' -and $script:State.desktopActive -eq $A.id)

    Write-Host 'Une seule bascule a la fois'
    $script:Switching = $true
    Check 'refusee pendant une bascule (meme processus)' ((Throws { Invoke-Switch (Get-Acc $B.id) { param($m) } }) -like '*déjà en cours*')
    $script:Switching = $false
    $holder = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile -Command "$m = New-Object Threading.Mutex($true, ''Local\ClaudeSwitchSwitching''); Start-Sleep 8"'
    for ($i = 0; $i -lt 40; $i++) { $mx = $null; if ([Threading.Mutex]::TryOpenExisting('Local\ClaudeSwitchSwitching', [ref]$mx)) { $mx.Dispose(); break }; Start-Sleep -Milliseconds 100 }
    Check 'refusee pendant une bascule (autre processus)' ((Throws { Invoke-Switch (Get-Acc $B.id) { param($m) } }) -like '*déjà en cours*')
    Check 'rien n''a bouge' ((Get-Marker $live) -eq 'uuid-A')
    Stop-Process -Id $holder.Id -Force
    Start-Sleep -Milliseconds 300
    Invoke-Switch (Get-Acc $B.id) { param($m) }
    Check 'possible une fois le verrou libere' ((Get-Marker $live) -eq 'uuid-B')

    Write-Host 'Fermeture de Claude'
    $script:Calls = 0
    function Get-ClaudeProcs { $script:Calls++; if ($script:Calls -le 2) { [pscustomobject]@{ ProcessId = 999999; CommandLine = '' } } else { @() } }
    Check 'processus deja disparu : pas d''erreur' ((Throws { [void](& $RealStopClaude (Get-ClaudeInstall) $live) }) -eq '')
    function Get-ClaudeProcs { if ($script:Running) { [pscustomobject]@{ ProcessId = 999999; CommandLine = $(if ($script:FakeCmd) { $script:FakeCmd } else { "claude.exe --user-data-dir=`"$live`"" }) } } }

    Write-Host 'Verification apres la bascule'
    $inst = Get-ClaudeInstall
    $B2 = Get-Acc $B.id
    Check 'bascule normale : aucun avertissement' ($null -eq $script:SwitchWarning)
    $script:Running = $false
    Check 'Claude pas rouvert : signale' ((Test-SwitchResult $inst $live $B2 (Get-Date)) -like '*pas rouvert*')
    $script:Running = $true; $script:FakeCmd = 'claude.exe --user-data-dir="C:\ailleurs"'
    Check 'autre dossier de donnees : signale' ((Test-SwitchResult $inst $live $B2 (Get-Date)) -like '*autre dossier*')
    $script:FakeCmd = ''
    $B2.uuid = 'uuid-B'
    Check 'bon compte : rien a signaler' ($null -eq (Test-SwitchResult $inst $live $B2 (Get-Date)))
    $B2.uuid = 'uuid-Z'
    Check 'mauvais compte : signale' ((Test-SwitchResult $inst $live $B2 (Get-Date)) -like '*autre compte*')
    $B2.uuid = 'uuid-B'

    Write-Host 'Copie de secours de state.json'
    Save-State
    Check 'copie de secours creee' (Test-Path $StateBak)
    $accCount = @($script:State.accounts).Count
    [IO.File]::WriteAllText($StateFile, '{ "accounts": [ { "id": ')   # coupure pendant l'ecriture
    $script:State = Read-State
    Check 'etat repris depuis la copie de secours' (@($script:State.accounts).Count -eq $accCount -and $accCount -gt 0)
    Check 'fichier abime garde' (@(Get-ChildItem $BackupRoot -Filter 'state-illisible-*').Count -eq 1)
    Check 'state.json repare' ((Read-StateFile $StateFile).accounts.Count -eq $accCount)
    Remove-Item $StateFile -Force
    $script:State = Read-State
    Check 'state.json supprime : copie de secours reprise' (@($script:State.accounts).Count -eq $accCount)
    $script:StateStamp = $null; [void](Sync-State)

    Write-Host 'Reglages'
    Check 'valeur par defaut' ((Get-Setting 'confirmClose' $true) -eq $true)
    Check 'raccourci absent par defaut' ($null -eq (Get-Setting 'hotkey' $null))
    Check 'message premiere fois' ((Get-SwitchMessage $B 'first') -like '*b@test*')

    Write-Host 'Reglages Claude Code partages'
    $CodeHome = Join-Path $tmp 'home-claude'
    New-Item -ItemType Directory -Force -Path (Join-Path $CodeHome 'skills\commun') | Out-Null
    Set-Content (Join-Path $CodeHome 'settings.json') 'principal'
    $acc2 = Join-Path $tmp 'code-acc2'
    New-Item -ItemType Directory -Force -Path (Join-Path $acc2 'skills\perso') | Out-Null
    Set-Content (Join-Path $acc2 'settings.json') 'ancien'
    (Get-Item (Join-Path $acc2 'settings.json')).LastWriteTime = (Get-Date).AddDays(-1)
    Sync-CodeShared $CodeHome $acc2
    Check 'settings.json recopie (plus recent)' ((Get-Content (Join-Path $acc2 'settings.json') -Raw).Trim() -eq 'principal')
    Check 'skills : jonction vers le dossier commun' (Test-Junction (Join-Path $acc2 'skills'))
    Check 'skill du compte gardee dans le commun' (Test-Path (Join-Path $CodeHome 'skills\perso'))
    Check 'skill commune visible depuis le compte' (Test-Path (Join-Path $acc2 'skills\commun'))
    Check 'ancienne copie rangee' (@(Get-ChildItem $BackupRoot -Directory -Filter 'code-skills-*').Count -eq 1)
    Set-Content (Join-Path $acc2 'settings.json') 'modifie sur le compte 2'
    (Get-Item (Join-Path $CodeHome 'settings.json')).LastWriteTime = (Get-Date).AddMinutes(-5)
    Sync-CodeShared $acc2 $CodeHome
    Check 'modification recopiee vers l''autre compte' ((Get-Content (Join-Path $CodeHome 'settings.json') -Raw).Trim() -eq 'modifie sur le compte 2')
    Sync-CodeShared $CodeHome $acc2
    Check 'deuxieme passage sans effet' ((Test-Junction (Join-Path $acc2 'skills')) -and (Get-Content (Join-Path $acc2 'settings.json') -Raw).Trim() -eq 'modifie sur le compte 2')

    Write-Host 'Menage des sauvegardes'
    $bk = Join-Path $tmp 'menage'
    $old = (Get-Date).AddDays(-40).ToString('yyyyMMdd-HHmmss'); $new = (Get-Date).AddDays(-2).ToString('yyyyMMdd-HHmmss')
    foreach ($n in "session-inconnue-$old", "supprime-x-$new", "app-v1.0.0-$old", "app-v1.1.0-$((Get-Date).AddDays(-39).ToString('yyyyMMdd-HHmmss'))", "app-v1.2.0-$((Get-Date).AddDays(-38).ToString('yyyyMMdd-HHmmss'))", 'sans-date') {
        New-Item -ItemType Directory -Force -Path (Join-Path $bk $n) | Out-Null
        Set-Content (Join-Path $bk "$n\f.txt") 'x'
    }
    $r = & $CleanupScript $bk $tmp 30
    $left = @(Get-ChildItem $bk | ForEach-Object Name)
    Check 'vieille session supprimee' ($left -notcontains "session-inconnue-$old")
    Check 'sauvegarde recente gardee' ($left -contains "supprime-x-$new")
    Check '2 dernieres versions de l''app gardees' (($left -like 'app-v*').Count -eq 2 -and $left -notcontains "app-v1.0.0-$old")
    Check 'dossier sans date jamais supprime' ($left -contains 'sans-date')
    Check 'place occupee calculee' ($r.Size -gt 0)

    Write-Host 'Retour automatique apres une mise a jour cassee'
    $rb = Join-Path $tmp 'rb'; $app = Join-Path $rb 'app'; $bak = Join-Path $rb 'bak'
    New-Item -ItemType Directory -Force -Path $app, $bak | Out-Null
    Set-Content (Join-Path $app 'ClaudeSwitch.ps1') 'v2'; Set-Content (Join-Path $app 'Nouveau.ps1') 'v2'
    Set-Content (Join-Path $bak 'ClaudeSwitch.ps1') 'v1'
    $dead = Start-Process cmd.exe -ArgumentList '/c exit' -PassThru -WindowStyle Hidden; $dead.WaitForExit()
    $pending = @{ pid = $dead.Id; appDir = $app; backup = $bak; changed = @('ClaudeSwitch.ps1'); added = @('Nouveau.ps1'); from = '1.0.0'; to = '2.0.0' }
    [IO.File]::WriteAllText((Join-Path $rb 'update-pending.json'), (ConvertTo-Json $pending))
    $rbScript = Join-Path $PSScriptRoot '..\Rollback.ps1'
    $p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$rbScript`" -Root `"$rb`" -NoRelaunch -TimeoutSec 20"
    $p.WaitForExit()
    Check 'ancienne version remise' ((Get-Content (Join-Path $app 'ClaudeSwitch.ps1') -Raw).Trim() -eq 'v1')
    Check 'fichier ajoute retire' (-not (Test-Path (Join-Path $app 'Nouveau.ps1')))
    Check 'version fautive notee' ((Get-Content (Join-Path $rb 'update-skip.txt') -Raw).Trim() -eq '2.0.0')
    Check 'marqueur retire' (-not (Test-Path (Join-Path $rb 'update-pending.json')))
    # Nouvelle version qui demarre bien : elle efface le marqueur, rien n'est touche
    Set-Content (Join-Path $app 'ClaudeSwitch.ps1') 'v3'
    $alive = Start-Process powershell.exe -ArgumentList '-NoProfile -Command Start-Sleep 30' -PassThru -WindowStyle Hidden
    $pending.pid = $alive.Id
    [IO.File]::WriteAllText((Join-Path $rb 'update-pending.json'), (ConvertTo-Json $pending))
    $p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$rbScript`" -Root `"$rb`" -NoRelaunch -TimeoutSec 20"
    Start-Sleep -Seconds 2
    Remove-Item (Join-Path $rb 'update-pending.json')
    $p.WaitForExit()
    Stop-Process -Id $alive.Id -Force -ErrorAction SilentlyContinue
    Check 'version qui demarre : gardee' ((Get-Content (Join-Path $app 'ClaudeSwitch.ps1') -Raw).Trim() -eq 'v3')

    Write-Host 'Verification d''une mise a jour avant installation'
    $upd = Join-Path $tmp 'upd'
    New-Item -ItemType Directory -Force -Path $upd | Out-Null
    foreach ($f in 'ClaudeSwitch.ps1', 'ClaudeSwitch.xaml') { Copy-Item (Join-Path $PSScriptRoot "..\$f") $upd }
    Check 'version saine acceptee' ((Throws { Test-UpdateFiles $upd }) -eq '')
    $code = Get-Content (Join-Path $upd 'ClaudeSwitch.ps1') -Raw
    [IO.File]::WriteAllText((Join-Path $upd 'ClaudeSwitch.ps1'), ($code -replace '(?m)^\$Palette ', 'throw "panne au demarrage"; $Palette '), (New-Object Text.UTF8Encoding($true)))
    Check 'version qui plante au demarrage refusee' ((Throws { Test-UpdateFiles $upd }) -like '*ne démarre pas*')
    [IO.File]::WriteAllText((Join-Path $upd 'ClaudeSwitch.ps1'), ($code + "`nfunction {"), (New-Object Text.UTF8Encoding($true)))
    Check 'script abime refuse' ((Throws { Test-UpdateFiles $upd }) -like '*abîmé*')

    Write-Host 'Retrait d''un compte'
    Check 'compte actif protege' ((Throws { Remove-Account (Get-Acc $B.id) }) -like '*compte actif*')
    Remove-Account (Get-Acc $A.id)
    Check 'compte retire' (-not (Get-Acc $A.id))
    Check 'session gardee en sauvegarde' (@(Get-ChildItem $BackupRoot -Directory | Where-Object { (Get-Marker $_.FullName) -eq 'uuid-A' }).Count -eq 1)
} catch {
    $script:Fail++
    Write-Host "  ERREUR inattendue : $_" -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\CLAUDESWITCH_ROOT -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "$($script:Pass) reussis, $($script:Fail) en echec" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $script:Fail
