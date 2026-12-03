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
function Get-ClaudeProcs { @() }
$script:Started = 0
function Start-Claude { $script:Started++ }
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
    Check 'processus deja disparu : pas d''erreur' ((Throws { [void](Stop-Claude (Get-ClaudeInstall) $live) }) -eq '')
    function Get-ClaudeProcs { @() }

    Write-Host 'Reglages'
    Check 'valeur par defaut' ((Get-Setting 'confirmClose' $true) -eq $true)
    Check 'raccourci absent par defaut' ($null -eq (Get-Setting 'hotkey' $null))
    Check 'message premiere fois' ((Get-SwitchMessage $B 'first') -like '*b@test*')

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
