# Tests automatiques de Claude Switch.
# Tout se passe dans un dossier temporaire avec une fausse app Claude :
# les vraies sessions, l'etat et les variables d'environnement ne sont jamais touches.
#   powershell -ExecutionPolicy Bypass -File tests\Test-ClaudeSwitch.ps1
$ErrorActionPreference = 'Stop'
$tmp = Join-Path $env:TEMP ('cs-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$env:CLAUDESWITCH_ROOT = Join-Path $tmp 'root'
$env:CLAUDESWITCH_LANG = 'fr'   # messages verifies en francais, quelle que soit la langue de Windows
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
    # Par securite : meme si un test active Claude Code, la vraie variable n'est jamais modifiee
    $script:FakeEnv = 'jamais defini'
    function Set-CodeEnv([string]$dir) { $script:FakeEnv = $dir }
    $CodeHome = Join-Path $tmp 'home-claude'

    Write-Host 'Langues'
    $all = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\ClaudeSwitch.lang.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
    $frKeys = @($all.fr.PSObject.Properties.Name)
    foreach ($l in $all.PSObject.Properties.Name) {
        $keys = @($all.$l.PSObject.Properties.Name)
        $missing = @($frKeys | Where-Object { $keys -notcontains $_ }) + @($keys | Where-Object { $frKeys -notcontains $_ })
        Check "langue $l : memes cles que le francais" ($missing.Count -eq 0) ($missing -join ', ')
        $bad = @($frKeys | Where-Object { (([regex]::Matches($all.fr.$_, '\{\d\}') | ForEach-Object Value | Sort-Object -Unique) -join '') -ne (([regex]::Matches([string]$all.$l.$_, '\{\d\}') | ForEach-Object Value | Sort-Object -Unique) -join '') })
        Check "langue $l : memes {0} {1} que le francais" ($bad.Count -eq 0) ($bad -join ', ')
        Check "langue $l : drapeau valide" ([string]$all.$l.'lang.flag' -match '^(uk|br|[vh]:#[0-9A-Fa-f]{6}(\*\d+)?(,#[0-9A-Fa-f]{6}(\*\d+)?)+)$')
    }
    $xamlKeys = @([regex]::Matches((Get-Content (Join-Path $PSScriptRoot '..\ClaudeSwitch.xaml') -Raw -Encoding UTF8), '@@([\w.]+)@@') | ForEach-Object { $_.Groups[1].Value })
    $unknown = @($xamlKeys | Where-Object { $frKeys -notcontains $_ })
    Check 'textes de la fenetre tous traduits' ($xamlKeys.Count -gt 20 -and $unknown.Count -eq 0) ($unknown -join ', ')
    $codeKeys = @(Get-ChildItem (Join-Path $PSScriptRoot '..') -Filter 'ClaudeSwitch*.ps1' | ForEach-Object { [regex]::Matches((Get-Content $_.FullName -Raw -Encoding UTF8), "\bT '([\w.]+)'") } | ForEach-Object { $_.Groups[1].Value })
    $codeKeys += @([regex]::Matches((Get-Content (Join-Path $PSScriptRoot '..\Install.ps1') -Raw -Encoding UTF8), "'(inst\.[\w.]+)'") | ForEach-Object { $_.Groups[1].Value })
    $unknown = @($codeKeys | Where-Object { $frKeys -notcontains $_ })
    Check 'messages du code tous traduits' ($codeKeys.Count -gt 50 -and $unknown.Count -eq 0) ($unknown -join ', ')
    Check 'texte avec argument' ((T 'sw.done' 'Bob') -eq "C'est bon, tu es sur Bob")
    Check 'cle inconnue : la cle s''affiche' ((T 'pas.une.cle') -eq 'pas.une.cle')
    $env:CLAUDESWITCH_LANG = 'xx'; Set-Lang
    $cul = [Globalization.CultureInfo]::CurrentUICulture
    $expected = @($cul.Name, $cul.TwoLetterISOLanguageName, 'en' | Where-Object { $script:Langs.Contains($_) })[0]
    Check 'langue inconnue : langue de Windows, sinon anglais' ($script:Lang -eq $expected)
    $env:CLAUDESWITCH_LANG = 'pt-BR'; Set-Lang
    Check 'portugais du Bresil distinct du Portugal' ($script:Lang -eq 'pt-BR' -and (T 'sw.done' 'Bob') -ne ($script:Langs['pt']['sw.done'] -f 'Bob'))
    New-Item -ItemType Directory -Force -Path $LangPacks | Out-Null
    [IO.File]::WriteAllText((Join-Path $LangPacks 'eo.json'), '{ "eo": { "lang.name": "Esperanto", "sw.done": "Farite, vi estas ĉe {0}" }, "fr": { "card.active": "EN COURS" } }', (New-Object Text.UTF8Encoding($false)))
    Import-Langs
    $env:CLAUDESWITCH_LANG = 'eo'; Set-Lang
    Check 'pack de langue : nouvelle langue' ($script:Lang -eq 'eo' -and (T 'sw.done' 'Bob') -eq 'Farite, vi estas ĉe Bob')
    Check 'pack de langue : texte manquant en anglais' ((T 'sw.busy') -eq $script:Langs['en']['sw.busy'])
    $env:CLAUDESWITCH_LANG = 'fr'; Set-Lang
    Check 'pack de langue : corrige un texte existant' ((T 'card.active') -eq 'EN COURS' -and (T 'card.edit') -like 'Modifier*')
    Remove-Item (Join-Path $LangPacks 'eo.json'); Import-Langs; Set-Lang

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

    Write-Host 'Claude Code bascule avant la relance de Claude'
    # L'onglet Code de Claude Desktop herite de CLAUDE_CONFIG_DIR au lancement : la variable doit
    # deja designer le nouveau compte quand Claude est relance
    $script:EnvAtStart = 'pas lance'
    function Start-Claude { $script:Started++; $script:Running = $true; $script:EnvAtStart = $script:FakeEnv }
    $script:State.settings.switchCode = $true; $script:State.codeActive = $B.id; Save-State
    Invoke-Switch (Get-Acc $A.id) { param($m) }
    Check 'relance avec le dossier Claude Code de A' ($script:EnvAtStart -eq '' -and $script:State.codeActive -eq $A.id)
    Invoke-Switch (Get-Acc $B.id) { param($m) }
    Check 'relance avec le dossier Claude Code de B' ($script:EnvAtStart -eq (Get-Acc $B.id).codeDir -and $script:State.codeActive -eq $B.id)
    $script:State.codeActive = $A.id; $script:Running = $false; Save-State; $script:EnvAtStart = 'pas lance'
    Invoke-Switch (Get-Acc $B.id) { param($m) }
    Check 'Claude ferme, deja sur B : Claude Code bascule avant l''ouverture' ($script:EnvAtStart -eq (Get-Acc $B.id).codeDir)
    $script:State.codeActive = $A.id; Save-State; $n = $script:Started
    Invoke-Switch (Get-Acc $B.id) { param($m) }
    Check 'Claude ouvert, deja sur B : Claude Code bascule sans relance' ($script:Started -eq $n -and $script:State.codeActive -eq $B.id -and $script:FakeEnv -eq (Get-Acc $B.id).codeDir)
    $script:State.settings.switchCode = $false; Save-State

    Write-Host 'Sessions de l''onglet Code retrouvees apres une bascule'
    # Cas reel : fiche de A restee dans le dossier de donnees de B (anciennes versions), et
    # conversation ecrite dans le dossier Claude Code de B (bug <= 1.5) : "session introuvable"
    (Get-Acc $A.id).uuid = 'uuid-A'; (Get-Acc $B.id).uuid = 'uuid-B'; Save-State
    $bCode = (Get-Acc $B.id).codeDir
    $rec = Join-Path $live 'claude-code-sessions\uuid-A\org1\local_1.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $rec) | Out-Null
    [IO.File]::WriteAllText($rec, '{ "sessionId": "local_1", "cliSessionId": "cli-a1" }')
    New-Item -ItemType File -Force -Path (Join-Path $bCode 'projects\H--proj\cli-a1.jsonl') -Value 'conversation' | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $bCode 'projects\H--proj\cli-a1\subagents\x.jsonl') -Value 'sous-agent' | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $bCode 'file-history\cli-a1\f@v1') -Value 'v1' | Out-Null
    New-Item -ItemType File -Force -Path (Join-Path $bCode 'projects\H--proj\autre.jsonl') -Value 'session de B' | Out-Null
    Invoke-Switch (Get-Acc $A.id) { param($m) }
    Check 'fiche de A ramenee dans ses donnees' (Test-Path (Join-Path $live 'claude-code-sessions\uuid-A\org1\local_1.json'))
    Check 'fiche retiree des donnees de B' (-not (Test-Path (Join-Path $DeskStash "$($B.id)\claude-code-sessions\uuid-A")))
    Check 'conversation ramenee dans le dossier utilise' ((Test-Path (Join-Path $CodeHome 'projects\H--proj\cli-a1.jsonl')) -and -not (Test-Path (Join-Path $bCode 'projects\H--proj\cli-a1.jsonl')))
    Check 'sous-agents et historique des fichiers suivent' ((Test-Path (Join-Path $CodeHome 'projects\H--proj\cli-a1\subagents\x.jsonl')) -and (Test-Path (Join-Path $CodeHome 'file-history\cli-a1\f@v1')))
    Check 'les autres conversations ne bougent pas' (Test-Path (Join-Path $bCode 'projects\H--proj\autre.jsonl'))
    # Claude Code bascule active : la conversation de B, plus recente dans ~\.claude, va chez B
    $rec = Join-Path $DeskStash "$($B.id)\claude-code-sessions\uuid-B\org1\local_2.json"
    New-Item -ItemType Directory -Force -Path (Split-Path $rec) | Out-Null
    [IO.File]::WriteAllText($rec, '{ "cliSessionId": "cli-b1" }')
    New-Item -ItemType File -Force -Path (Join-Path $bCode 'projects\H--proj\cli-b1.jsonl') -Value 'ancienne' | Out-Null
    (Get-Item (Join-Path $bCode 'projects\H--proj\cli-b1.jsonl')).LastWriteTime = (Get-Date).AddHours(-1)
    New-Item -ItemType File -Force -Path (Join-Path $CodeHome 'projects\H--proj\cli-b1.jsonl') -Value 'recente' | Out-Null
    $script:State.settings.switchCode = $true; $script:State.codeActive = $A.id; Save-State
    Invoke-Switch (Get-Acc $B.id) { param($m) }
    Check 'copie la plus recente ramenee chez B' ((Get-Content (Join-Path $bCode 'projects\H--proj\cli-b1.jsonl') -Raw).Trim() -eq 'recente' -and -not (Test-Path (Join-Path $CodeHome 'projects\H--proj\cli-b1.jsonl')))
    Check 'conversation de A laissee dans ~\.claude' (Test-Path (Join-Path $CodeHome 'projects\H--proj\cli-a1.jsonl'))
    $script:State.settings.switchCode = $false; Save-State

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

    Write-Host 'Historique Claude Code partage entre comptes choisis'
    $acc3 = Join-Path $tmp 'code-acc3'; $acc4 = Join-Path $tmp 'code-acc4'
    foreach ($f in 'projects\p1\s1.jsonl', 'projects\p1\memory\MEMORY.md', 'todos\t1.json') { New-Item -ItemType File -Force -Path (Join-Path $acc3 $f) -Value 'compte3' | Out-Null }
    foreach ($f in 'projects\p1\s0.jsonl', 'projects\p1\memory\MEMORY.md') { New-Item -ItemType File -Force -Path (Join-Path $CodeHome $f) -Value 'principal' | Out-Null }
    New-Item -ItemType File -Force -Path (Join-Path $acc4 'projects\p2\s4.jsonl') -Value 'compte4' | Out-Null
    $C = Add-Account 'Carol' '' '' $false; $C.codeDir = $acc3
    $D = Add-Account 'Dan' '' '' $false; $D.codeDir = $acc4; Save-State
    $A1 = Get-Acc $A.id
    Sync-HistoryLinks (Get-Acc $C.id)
    Check 'historique separe par defaut' (-not (Test-Junction (Join-Path $acc3 'projects')))
    Set-HistoryPeers $A1 @($C.id)
    Check 'A + Carol : jonction vers ~\.claude' ((Test-Junction (Join-Path $acc3 'projects')) -and (Test-Junction (Join-Path $acc3 'todos')) -and (Get-RealPath (Join-Path $acc3 'projects')) -eq (Get-RealPath (Join-Path $CodeHome 'projects')))
    Check 'conversations des deux comptes reunies' ((Test-Path (Join-Path $acc3 'projects\p1\s0.jsonl')) -and (Test-Path (Join-Path $CodeHome 'projects\p1\s1.jsonl')) -and (Test-Path (Join-Path $CodeHome 'todos\t1.json')))
    Check 'fichier deja present jamais ecrase' ((Get-Content (Join-Path $CodeHome 'projects\p1\memory\MEMORY.md') -Raw).Trim() -eq 'principal')
    Check 'ancien historique du compte garde' (@(Get-ChildItem $BackupRoot -Directory -Filter 'code-projects-code-acc3-*').Count -eq 1)
    Check 'Dan n''est pas dans le groupe' (-not (Test-Junction (Join-Path $acc4 'projects')) -and (Get-HistoryPeers (Get-Acc $D.id)).Count -eq 0)
    Check 'interrupteur "tous" eteint (groupe partiel)' (-not (Test-HistoryAllShared))
    Set-HistoryPeers (Get-Acc $C.id) @($D.id)
    $gDir = Get-HistoryMaster (Get-Acc $C.id)
    Check 'Carol + Dan : dossier commun a part' ($gDir -and $gDir.StartsWith($HistoryRoot) -and (Get-RealPath (Join-Path $acc4 'projects')) -eq (Get-RealPath (Join-Path $gDir 'projects')))
    Check 'A sorti du groupe' (-not (Get-Acc $A.id).historyGroup)
    Check 'Carol garde ses conversations, Dan les voit' ((Test-Path (Join-Path $acc4 'projects\p1\s1.jsonl')) -and (Test-Path (Join-Path $acc3 'projects\p2\s4.jsonl')))
    Set-HistoryPeers (Get-Acc $C.id) @()
    Check 'groupe dissous : historiques propres' (-not (Test-Junction (Join-Path $acc3 'projects')) -and -not (Test-Junction (Join-Path $acc4 'projects')) -and -not (Get-Acc $D.id).historyGroup)
    Check 'dossier commun inutile range' (-not (Test-Path $gDir) -and @(Get-ChildItem $BackupRoot -Directory -Filter 'historique-*').Count -eq 1)
    Check 'historique de ~\.claude intact' (Test-Path (Join-Path $CodeHome 'projects\p1\s1.jsonl'))
    Set-ShareHistory $true
    Check 'tous les comptes partagent' ((Test-HistoryAllShared) -and (Test-Junction (Join-Path $acc3 'projects')) -and (Test-Junction (Join-Path $acc4 'projects')))
    $E = Add-Account 'Eve' '' '' $false
    Check 'compte ajoute : rejoint l''historique commun' ((Get-Acc $E.id).historyGroup -and (Test-HistoryAllShared))
    Remove-Account (Get-Acc $E.id)
    Set-ShareHistory $false
    Check 'plus aucun partage' (-not (Test-HistoryAllShared) -and -not (Test-Junction (Join-Path $acc3 'projects')) -and -not @($script:State.accounts | Where-Object { $_.historyGroup }).Count)
    foreach ($x in $script:State.accounts) { $x.PSObject.Properties.Remove('historyGroup') }
    $script:State.settings.shareHistory = $true
    Convert-HistorySetting
    Check 'ancien reglage "historique commun" converti' (Test-HistoryAllShared)
    Set-ShareHistory $true
    Remove-Account (Get-Acc $D.id)
    Remove-Account (Get-Acc $C.id)
    Check 'connexion Claude Code du compte retire rangee' (-not (Test-Path $acc3) -and @(Get-ChildItem $BackupRoot -Directory -Filter 'code-supprime-Carol-*').Count -eq 1)
    Check 'dossiers communs intacts apres le retrait' ((Test-Path (Join-Path $CodeHome 'projects\p1\s0.jsonl')) -and (Test-Path (Join-Path $CodeHome 'skills\commun')))
    Check 'aucune jonction dans la sauvegarde' (@(Get-ChildItem (Get-ChildItem $BackupRoot -Directory -Filter 'code-supprime-Carol-*')[0].FullName -Force | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count -eq 0)
    Set-ShareHistory $false

    Write-Host 'Dossiers Claude Code hors d''AppData'
    $keepOld = $OldCodeRoot; $keepNew = $CodeRoot; $keepActive = $script:State.codeActive; $keepSw = $script:State.settings.switchCode
    $OldCodeRoot = Join-Path $tmp 'ancien-code'; $CodeRoot = Join-Path $tmp 'profil\.claudeswitch\code'
    $M = Add-Account 'Mia' '' '' $false; $N = Add-Account 'Noa' '' '' $false
    Check 'nouveau compte : dossier hors d''AppData' ($M.codeDir -eq (Join-Path $CodeRoot $M.id))
    $mOld = Join-Path $OldCodeRoot $M.id; $mNew = Join-Path $CodeRoot $M.id
    $M.codeDir = $mOld; $N.codeDir = Join-Path $OldCodeRoot $N.id
    New-Item -ItemType Directory -Force -Path $mOld, $N.codeDir, (Join-Path $tmp 'commun-m\p1') | Out-Null
    Set-Content (Join-Path $mOld 'reglage.txt') 'mia'; Set-Content (Join-Path $N.codeDir 'ouvert.txt') 'noa'
    New-Item -ItemType Junction -Path (Join-Path $mOld 'projects') -Target (Join-Path $tmp 'commun-m') | Out-Null
    $script:State.codeActive = $M.id; $script:State.settings.switchCode = $true; $script:FakeEnv = ''; Save-State
    $busy = [IO.File]::Open((Join-Path $N.codeDir 'ouvert.txt'), 'Open', 'Read', 'None')
    try { Move-CodeDirs } finally { $busy.Dispose() }
    Check 'dossier du compte deplace' ((Get-Acc $M.id).codeDir -eq $mNew -and (Test-Path (Join-Path $mNew 'reglage.txt')) -and -not (Test-Junction $mNew))
    Check 'lien vers l''historique commun garde' ((Test-Junction (Join-Path $mNew 'projects')) -and (Test-Path (Join-Path $mNew 'projects\p1')))
    Check 'ancien chemin encore valable' ((Test-Junction $mOld) -and (Test-Path (Join-Path $mOld 'reglage.txt')))
    Check 'compte actif : variable mise a jour' ($script:FakeEnv -eq $mNew)
    Check 'fichier ouvert : compte laisse en place' ((Get-Acc $N.id).codeDir -eq (Join-Path $OldCodeRoot $N.id) -and (Test-Path (Join-Path $OldCodeRoot "$($N.id)\ouvert.txt")))
    Move-CodeDirs
    Check 'fichier libere : deplace au passage suivant' ((Get-Acc $N.id).codeDir -eq (Join-Path $CodeRoot $N.id) -and (Test-Path (Join-Path $CodeRoot "$($N.id)\ouvert.txt")))
    $script:State.codeActive = $keepActive; $script:State.settings.switchCode = $keepSw; Save-State
    Remove-Account (Get-Acc $M.id); Remove-Account (Get-Acc $N.id)
    Check 'compte retire : ancien lien retire, historique commun intact' (-not (Test-Path $mNew) -and -not (Get-Item $mOld -Force -ErrorAction SilentlyContinue) -and (Test-Path (Join-Path $tmp 'commun-m\p1')))
    $OldCodeRoot = $keepOld; $CodeRoot = $keepNew

    Write-Host 'Signature des mises a jour'
    $kTest = New-Object Security.Cryptography.RSACryptoServiceProvider(2048); $kOther = New-Object Security.Cryptography.RSACryptoServiceProvider(2048)
    $pubTest = @($kTest.ToXmlString($false))
    $json = [Text.Encoding]::UTF8.GetBytes('{ "version": "9.9.9", "files": [] }')
    $sigOk = [Convert]::ToBase64String($kTest.SignData($json, 'SHA256'))
    Check 'signature valide acceptee' (Test-UpdateSignature $json $sigOk $pubTest)
    $evil = [byte[]]$json.Clone(); $evil[5] = $evil[5] -bxor 1
    Check 'update.json modifie : refuse' (-not (Test-UpdateSignature $evil $sigOk $pubTest))
    Check 'signee avec une autre cle : refuse' (-not (Test-UpdateSignature $json ([Convert]::ToBase64String($kOther.SignData($json, 'SHA256'))) $pubTest))
    Check 'pas de signature : refuse' (-not (Test-UpdateSignature $json '' $pubTest) -and -not (Test-UpdateSignature $json 'pas du base64 !' $pubTest))
    Check 'cle de secours acceptee aussi' (Test-UpdateSignature $json $sigOk @($kOther.ToXmlString($false), $pubTest[0]))
    $kTest.Dispose(); $kOther.Dispose()
    $repoDir = Join-Path $PSScriptRoot '..'
    $realJson = [IO.File]::ReadAllBytes((Join-Path $repoDir 'update.json'))
    $realSig = $(if (Test-Path (Join-Path $repoDir 'update.sig')) { [IO.File]::ReadAllText((Join-Path $repoDir 'update.sig')) } else { '' })
    Check 'cette version est signee (outils\Sign-Release.ps1)' (Test-UpdateSignature $realJson $realSig)
    $realManifest = ConvertFrom-ManifestBytes $realJson
    Check 'fichiers identiques a la version signee' ((Throws { Test-UpdateHashes $repoDir $realManifest }) -eq '')
    Check 'update.sig n''est pas installe avec l''app' (@($realManifest.files) -notcontains 'update.sig')
    $pkg = Join-Path $tmp 'paquet'; New-Item -ItemType Directory -Force -Path $pkg | Out-Null
    foreach ($f in @($realManifest.files)) { Copy-Item (Join-Path $repoDir $f) $pkg }
    Add-Content (Join-Path $pkg 'ClaudeSwitch.ps1') '# ajout pirate'
    Check 'fichier modifie : refuse' ((Throws { Test-UpdateHashes $pkg $realManifest }) -like '*ClaudeSwitch.ps1*signée*')
    Copy-Item (Join-Path $repoDir 'ClaudeSwitch.ps1') $pkg -Force
    $noHash = ConvertFrom-ManifestBytes $realJson; $noHash.files = @($noHash.files) + 'Nouveau.ps1'
    Set-Content (Join-Path $pkg 'Nouveau.ps1') 'x'
    Check 'fichier sans empreinte : refuse' ((Throws { Test-UpdateHashes $pkg $noHash }) -like '*Nouveau.ps1*pas signé*')
    $src = Get-Content (Join-Path $repoDir 'ClaudeSwitch.ps1') -Raw
    $inst = $src.Substring($src.IndexOf('function Install-Update'))
    Check 'empreintes verifiees avant d''executer la nouvelle version' ($inst.IndexOf('Test-UpdateHashes $tmp') -gt 0 -and $inst.IndexOf('Test-UpdateHashes $tmp') -lt $inst.IndexOf('Test-UpdateFiles $tmp'))
    # Telechargement : un echec passager (connexion coupee pendant la veille) est rattrape par un nouvel essai
    $script:FakeFails = 0
    $newFakeHttp = { param([int]$failFirst)
        $o = [pscustomobject]@{ Fail = $failFirst }
        $o | Add-Member ScriptMethod GetByteArrayAsync { param($u)
            $tcs = New-Object 'Threading.Tasks.TaskCompletionSource[byte[]]'
            if ($script:FakeFails -lt $this.Fail) { $script:FakeFails++; [void]$tcs.TrySetException((New-Object Net.Http.HttpRequestException('connexion fermee'))) } else { [void]$tcs.TrySetResult([byte[]](1, 2, 3)) }
            $tcs.Task }
        $o | Add-Member ScriptMethod Dispose { }
        $o }
    $keepHttp = $script:Http; $realNewHttp = ${function:New-UpdateHttp}
    if (-not (Get-Command Get-UpdateUrl -ErrorAction SilentlyContinue)) { function Get-UpdateUrl([string]$n) { "https://exemple.invalid/$n" } }
    $script:FailFirst = 2
    function New-UpdateHttp([int]$sec) { & $newFakeHttp $script:FailFirst }
    $script:Http = & $newFakeHttp 2
    $dlOk = $null; $dlErr = Throws { $script:dlOk = Get-UpdateBytes 'ClaudeSwitch.ps1' }
    $script:FakeFails = 0; $script:FailFirst = 99; $script:Http = & $newFakeHttp 99
    $dlFail = Throws { [void](Get-UpdateBytes 'ClaudeSwitch.ps1') }
    $script:Http = $keepHttp; ${function:New-UpdateHttp} = $realNewHttp
    Check 'mise a jour : telechargement reessaye apres un echec passager, abandon apres 4 essais' ($dlErr -eq '' -and (@($script:dlOk) -join ',') -eq '1,2,3' -and $dlFail -like '*ClaudeSwitch.ps1*') "$dlErr / $dlFail"

    Write-Host 'Notes de patch'
    $localManifest = [pscustomobject]@{ history = @(
        [pscustomobject]@{ version = '1.10.0'; date = '2026-12-05'; notes = [pscustomobject]@{ fr = 'dix'; en = 'ten' } },
        [pscustomobject]@{ version = '1.9.0'; date = '2026-12-04'; notes = [pscustomobject]@{ en = 'nine' } },
        [pscustomobject]@{ version = '1.8.0'; date = '2026-12-03'; notes = [pscustomobject]@{ fr = 'huit' } }) }
    $h = @(Get-VersionNotes '1.8.0')
    Check 'versions manquees seulement (ordre numerique)' ($h.Count -eq 2 -and $h[0].Version -eq '1.10.0')
    Check 'texte dans la langue, sinon anglais' ($h[0].Text -eq 'dix' -and $h[1].Text -eq 'nine')
    Check 'tout l''historique' (@(Get-VersionNotes '').Count -eq 3)
    $imp = [pscustomobject]@{ importance = 'normal'; history = @(
        [pscustomobject]@{ version = '2.2.0'; importance = 'normal' }, [pscustomobject]@{ version = '2.1.0'; importance = 'critical' },
        [pscustomobject]@{ version = '2.0.0'; importance = 'important' }, [pscustomobject]@{ version = '1.9.0'; importance = 'critical' }) }
    Check 'importance : version urgente sautee -> reste urgente' ((Get-UpdateImportance $imp '2.0.0') -eq 2)
    Check 'importance : seulement les versions apportees' ((Get-UpdateImportance $imp '2.1.0') -eq 0 -and (Get-UpdateImportance ([pscustomobject]@{ importance = 'important'; history = @() }) '2.1.0') -eq 1)
    $sumM = [pscustomobject]@{ history = @(
        [pscustomobject]@{ version = '99.1.0'; notes = [pscustomobject]@{ fr = "[new] a`n[new] b`n[fix] c" } },
        [pscustomobject]@{ version = '99.0.0'; notes = [pscustomobject]@{ fr = "[better] d" } },
        [pscustomobject]@{ version = '0.0.1'; notes = [pscustomobject]@{ fr = "[fix] deja installee" } }) }
    $keepVer = $AppVersion; $AppVersion = '1.0.0'
    $sum = Get-UpdateSummary $sumM 1
    $AppVersion = $keepVer
    Check 'bandeau de mise a jour : importance + nombre de changements, pas les notes' ($sum -eq ((T 'update.imp.1') + "`n" + (T 'update.sum.new' 2) + '  ·  ' + (T 'update.sum.better' 1) + '  ·  ' + (T 'update.sum.fix' 1))) $sum
    Check 'importance inconnue : normale' ((Get-ImportanceLevel 'n''importe quoi') -eq 0 -and (Get-ImportanceLevel $null) -eq 0)
    $real = Get-Content (Join-Path $PSScriptRoot '..\update.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Check 'update.json : la version courante a ses notes' (@($real.history)[0].version -eq $real.version)
    $langsAll = @($all.PSObject.Properties.Name)
    $bad = @($real.history | Where-Object { $n = $_.notes; @($langsAll | Where-Object { -not $n.$_ }).Count })
    Check 'update.json : notes dans toutes les langues' ($bad.Count -eq 0) (@($bad | ForEach-Object version) -join ', ')
    $untagged = @(foreach ($hv in $real.history) { foreach ($lg in $langsAll) { foreach ($ln in @(ConvertFrom-NoteText ([string]$hv.notes.$lg))) { if (-not $ln.Kind) { "$($hv.version)/$lg" } } } })
    Check 'update.json : chaque ligne a son etiquette (Nouveau, Ameliore, Corrige)' ($untagged.Count -eq 0) (($untagged | Select-Object -First 5) -join ', ')
    $plainBad = @($langsAll | Where-Object { -not $real.notesI18n.$_ -or $real.notesI18n.$_ -match '\[(new|better|fix)\]' })
    Check 'update.json : resume lisible par les anciennes versions (sans etiquettes)' ($plainBad.Count -eq 0) ($plainBad -join ', ')

    Write-Host 'Notes en liste et retour a une ancienne version'
    $ln = @(ConvertFrom-NoteText "[new] Un`r`n[fix]  Deux`n`n• Trois")
    Check 'une ligne par changement, etiquette lue' ($ln.Count -eq 3 -and $ln[0].Kind -eq 'new' -and $ln[1].Kind -eq 'fix' -and $ln[1].Text -eq 'Deux')
    Check 'ancien format (sans etiquette) garde tel quel' ($ln[2].Kind -eq '' -and $ln[2].Text -eq 'Trois' -and @(ConvertFrom-NoteText 'Un seul paragraphe').Count -eq 1)
    $sha = '0123456789abcdef0123456789abcdef01234567'
    $localManifest = [pscustomobject]@{ history = @(
        [pscustomobject]@{ version = '1.10.0'; ref = $sha; notes = [pscustomobject]@{ fr = 'x' } },
        [pscustomobject]@{ version = '1.9.0'; ref = $sha; notes = [pscustomobject]@{ fr = 'x' } },
        [pscustomobject]@{ version = '1.8.0'; ref = 'main'; notes = [pscustomobject]@{ fr = 'x' } },
        [pscustomobject]@{ version = '1.7.0'; notes = [pscustomobject]@{ fr = 'x' } }) }
    $keepVer = $AppVersion; $AppVersion = '1.10.0'
    $vn = @(Get-VersionNotes '')
    Check 'retour possible : version plus ancienne avec son commit' (Test-CanGoBack $vn[1])
    Check 'pas de retour vers la version installee' (-not (Test-CanGoBack $vn[0]))
    Check 'nouveautes : pas de bandeau pour de simples corrections' (-not (Test-NotesWorthShowing @([pscustomobject]@{ Version = '1.15.2'; Importance = 0 }, [pscustomobject]@{ Version = '1.15.1'; Importance = 0 })))
    Check 'nouveautes : bandeau pour une version x.y.0 ou importante' ((Test-NotesWorthShowing @([pscustomobject]@{ Version = '1.15.1'; Importance = 0 }, [pscustomobject]@{ Version = '1.15.0'; Importance = 0 })) -and (Test-NotesWorthShowing @([pscustomobject]@{ Version = '1.15.3'; Importance = 1 })))
    Check 'pas de retour sans commit exact (branche ou rien)' (-not (Test-CanGoBack $vn[2]) -and -not (Test-CanGoBack $vn[3]) -and $vn[2].Ref -eq '')
    $AppVersion = $keepVer
    $gb = $src.Substring($src.IndexOf('function Install-OldVersion')); $gb = $gb.Substring(0, $gb.IndexOf("`n}") + 2)
    Check 'retour : signature et numero verifies avant l''installation' ($gb.IndexOf('Test-UpdateSignature $json') -gt 0 -and $gb.IndexOf('-ne $h.Version') -gt 0 -and $gb.IndexOf('Test-UpdateSignature $json') -lt $gb.IndexOf('Install-Update'))
    Check 'retour : mises a jour automatiques en pause' ($inst.IndexOf('Set-UpdateCheck $false') -gt 0 -and $inst.IndexOf('Set-UpdateCheck $false') -lt $inst.IndexOf('$Window.Close()'))
    # Chaque version ou l'on peut revenir : son update.json signe existe a ce commit, avec ce numero
    $refs = @($real.history | Where-Object { $_.ref })
    Check 'update.json : commits des anciennes versions bien formes' (@($refs | Where-Object { $_.ref -notmatch '^[0-9a-f]{40}$' }).Count -eq 0 -and $refs.Count -ge 1)
    $git = Get-Command git -ErrorAction SilentlyContinue
    $badRef = @()
    foreach ($hv in $refs) {
        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        if (-not $git) { break }
        # cmd : l'erreur de git (clone sans historique, comme sur GitHub) ne doit pas arreter les tests
        cmd /c "git -C `"$repoRoot`" cat-file -e $($hv.ref):update.json 2>nul"
        if ($LASTEXITCODE -ne 0) { Write-Host "    (commit $($hv.ref.Substring(0,7)) absent de ce clone : non verifie)"; continue }
        $psi = New-Object Diagnostics.ProcessStartInfo('git', "-C `"$repoRoot`" cat-file blob $($hv.ref):update.json"); $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false
        $pr = [Diagnostics.Process]::Start($psi); $ms = New-Object IO.MemoryStream; $pr.StandardOutput.BaseStream.CopyTo($ms); $pr.WaitForExit()
        $bytesJ = $ms.ToArray()
        $sigJ = (cmd /c "git -C `"$repoRoot`" show $($hv.ref):update.sig 2>nul") -join ''
        if (-not (Test-UpdateSignature $bytesJ $sigJ) -or [string](ConvertFrom-ManifestBytes $bytesJ).version -ne $hv.version) { $badRef += $hv.version }
    }
    Check 'update.json : chaque ancienne version est signee a son commit' ($badRef.Count -eq 0) ($badRef -join ', ')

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
    # Signal "icone, ferme-toi" de la vraie app : un essai ne doit jamais l'envoyer (il fermait l'icone et le
    # compagnon de l'utilisateur a chaque serie de tests)
    $realQuit = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, 'Local\ClaudeSwitchTrayQuit')
    $p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$rbScript`" -Root `"$rb`" -NoRelaunch -TimeoutSec 20"
    $p.WaitForExit()
    Check 'retour (essai) : ne ferme jamais l''icone de la vraie app' (-not $realQuit.WaitOne(0)); $realQuit.Dispose()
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
    foreach ($f in @('ClaudeSwitch.ps1', 'ClaudeSwitch.xaml') + $AppParts) { Copy-Item (Join-Path $PSScriptRoot "..\$f") $upd }
    Check 'version saine acceptee' ((Throws { Test-UpdateFiles $upd }) -eq '')
    $code = Get-Content (Join-Path $upd 'ClaudeSwitch.ps1') -Raw
    [IO.File]::WriteAllText((Join-Path $upd 'ClaudeSwitch.ps1'), ($code -replace '(?m)^\$Palette ', 'throw "panne au demarrage"; $Palette '), (New-Object Text.UTF8Encoding($true)))
    Check 'version qui plante au demarrage refusee' ((Throws { Test-UpdateFiles $upd }) -like '*ne démarre pas*')
    [IO.File]::WriteAllText((Join-Path $upd 'ClaudeSwitch.ps1'), ($code + "`nfunction {"), (New-Object Text.UTF8Encoding($true)))
    Check 'script abime refuse' ((Throws { Test-UpdateFiles $upd }) -like '*abîmé*')
    [IO.File]::WriteAllText((Join-Path $upd 'ClaudeSwitch.ps1'), $code, (New-Object Text.UTF8Encoding($true)))
    $part = Join-Path $upd $AppParts[0]; $partCode = Get-Content $part -Raw
    [IO.File]::WriteAllText($part, ($partCode + "`nfunction {"), (New-Object Text.UTF8Encoding($true)))
    Check 'morceau de l''app abime refuse' ((Throws { Test-UpdateFiles $upd }) -like '*abîmé*')
    Remove-Item $part
    Check 'morceau de l''app manquant refuse' ((Throws { Test-UpdateFiles $upd }) -like '*ne démarre pas*')
    Check 'morceaux de l''app livres avec les mises a jour' (@($AppParts | Where-Object { @($realManifest.files) -notcontains $_ }).Count -eq 0)

    Write-Host 'Compagnon flottant'
    $script:CompNoAnim = $true
    $keepAccs = $script:State.accounts; $keepAct = $script:State.desktopActive
    $script:State.accounts = @(
        [pscustomobject]@{ id = 'c1'; name = 'Perso'; email = 'a@b.c'; color = '#FF8CC8'; avatar = '' },
        [pscustomobject]@{ id = 'c2'; name = 'Travail'; email = 'd@e.f'; color = '#8CEBD7'; avatar = '' })
    $script:State.desktopActive = 'c1'
    $script:CompSess = @{ c2 = @([pscustomobject]@{ Status = 'busy'; Name = 'site'; Desktop = $true; Since = (Get-Date); Key = 'k' }) }   # onglet Code de l'app : compte aussi
    $cmp = $null
    Check 'compagnon : la fenetre se construit' ((Throws { $script:cmp0 = New-Companion }) -eq '') (Throws { [void](New-Companion) })
    $cmp = $script:Comp
    Update-Companion
    Check 'compagnon : couleur du compte actif, pastille et humeur "reflechit" quand une session travaille' ($cmp.BaseColor -eq '#FF8CC8' -and $cmp.Shell.Stroke.Color -eq (Get-MixColor '#FF8CC8' '#1A1622' 0.5) -and $cmp.Dot.Visibility -eq 'Visible' -and $cmp.Mood -eq 'busy' -and $cmp.Spinner.Visibility -eq 'Visible')
    # Glisser-deposer : aimant, bord vise, lacher (plantait l'icone de la 1.34 a la 1.40)
    $keepPos = @($cmp.Window.Left, $cmp.Window.Top, $cmp.Dock, $cmp.DX, $cmp.DY)
    $script:CompNoAnim = $false
    $dragErr = Throws {
        $wa = Get-CompScreen
        Show-CompMagnet
        $cmp.Window.Left = $wa.R - $cmp.BX - 20; $cmp.Window.Top = ($wa.T + $wa.B) / 2 - $cmp.BY
        Update-CompMagnet
        $cmp.Window.Left = $wa.L + 30 - $cmp.BX; $cmp.Window.Top = $wa.T + 30 - $cmp.BY
        Update-CompMagnet
        $script:dragPos = Set-CompSnap
        Hide-CompMagnet -Snapped
    }
    # Suivi de la souris : une fois par image, depuis la position du curseur
    $cur = [Windows.Forms.Cursor]::Position; $l0 = $cmp.Window.Left; $t0 = $cmp.Window.Top
    $cmp.Drag = @{ X = $cur.X - 40; Y = $cur.Y - 30; L = $l0; T = $t0; Moved = $true; PX = $cur.X; PY = $cur.Y; DirX = 0; DirY = 0; Flips = @(); Dizzy = $false }
    $stepErr = Throws { Step-CompDrag }
    $followOk = $null -ne $cmp.Drag.LX -and [Math]::Abs($cmp.Window.Left - ($l0 + ($cmp.Drag.LX - $cmp.Drag.X) / $cmp.Scale)) -lt 1.5 -and [Math]::Abs($cmp.Window.Top - ($t0 + ($cmp.Drag.LY - $cmp.Drag.Y) / $cmp.Scale)) -lt 1.5
    $cmp.Drag = $null
    Check 'compagnon : glisser, il suit le curseur (gauche et haut ensemble)' ($stepErr -eq '' -and $followOk) "$stepErr / $($cmp.Window.Left),$($cmp.Window.Top) depuis $l0,$t0"
    $script:CompNoAnim = $true
    if ($cmp.Mag) { $cmp.Mag.HideTimer.Stop(); $cmp.Mag.Window.Hide() }
    $dragDock = $cmp.Dock
    Set-CompDock $keepPos[2] $keepPos[3] $keepPos[4]; Set-CompSide 'right'; $cmp.Window.Left = $keepPos[0]; $cmp.Window.Top = $keepPos[1]
    Check 'compagnon : glisser-deposer (aimant, coin, lacher) sans erreur' ($dragErr -eq '' -and $script:dragPos -match '^\d+,\d+$' -and $dragDock -eq 'top-left') "$dragErr / $dragDock"
    $lay = Get-CompFanLayout 6 -1e9 1e9
    $ys = @($lay.Points | ForEach-Object { [int]$_.Y }); $xs = @($lay.Points | ForEach-Object { $_.X })
    # Halo (tete 32 + halo 7 + flou 14) entierement dans la fenetre, quel que soit le bord et la taille
    $haloOk = $true
    foreach ($k in 1.0, 1.25, 1.5) { $in = Get-CompInset $k; if ($in -lt 53 * $k) { $haloOk = $false } }
    $cmp.SizeK = 1.5; Set-CompSide 'top'; $topBY = $cmp.BY; Set-CompSide 'left'; $leftBX = $cmp.BX; Set-CompSide 'right'
    Check 'compagnon : halo jamais coupe par le bord de sa fenetre (grande taille)' ($haloOk -and $topBY -ge 53 * 1.5 -and $leftBX -ge 53 * 1.5 -and ($CompW - $cmp.BX) -ge 53 * 1.5)
    $cmp.SizeK = Get-CompSizeK; Set-CompSide 'right'
    # Nuage de reflexion : trois points, jamais le compte des etapes
    $script:CompSess = @{ (@($script:State.accounts)[0].id) = @([pscustomobject]@{ Key = 'k'; Status = 'busy'; Name = 'site'; Since = (Get-Date); Desktop = $false; Pid = 1; Plan = [pscustomobject]@{ Done = 0; Total = 3; Current = 'x'; Items = @() } }) }
    Update-Companion
    Check 'compagnon : trois points dans le nuage, sans compte d''etapes' ($cmp.T1.Visibility -eq 'Visible' -and -not $cmp.ThinkText -and -not @($cmp.Think.Children | Where-Object { $_ -is [Windows.Controls.TextBlock] }).Count)
    $script:CompSess = @{ (@($script:State.accounts)[0].id) = @([pscustomobject]@{ Key = 'k'; Status = 'busy'; Name = 'site'; Since = (Get-Date); Desktop = $false; Pid = 1; Plan = $null }) }
    Update-Companion
    Check 'compagnon : eventail en arc, bulles distinctes, tournees vers l''interieur (range a droite)' ((@($ys | Sort-Object -Unique).Count -eq 6) -and -not @($xs | Where-Object { $_ -ge $cmp.BX }).Count -and (($ys -join ',') -eq ((@($ys | Sort-Object)) -join ',')))
    $lay = Get-CompFanLayout 6 ($cmp.Window.Top + $cmp.BY - 60) 1e9
    Check 'compagnon : pres du haut de l''ecran, l''arc descend pour rester visible' (-not @($lay.Points | Where-Object { $cmp.Window.Top + $_.Y -lt $cmp.Window.Top + $cmp.BY - 60 + 28 }).Count)
    Set-CompSide 'left'
    Check 'compagnon : range a gauche, l''eventail part vers la droite' (-not @((Get-CompFanLayout 3 -1e9 1e9).Points | Where-Object { $_.X -le $cmp.BX }).Count)
    Set-CompSide 'bottom'
    Check 'compagnon : range en bas, l''eventail part vers le haut' (-not @((Get-CompFanLayout 4 -1e9 1e9).Points | Where-Object { $_.Y -ge $cmp.BY }).Count)
    $wl = $cmp.Window.Left + $cmp.BX + 40
    Check 'compagnon : en bas pres du coin, l''eventail reste dans l''ecran' (-not @((Get-CompFanLayout 4 -1e9 1e9 -1e9 $wl).Points | Where-Object { $cmp.Window.Left + $_.X -gt $wl - 30 }).Count)
    Set-CompSide 'top'
    Check 'compagnon : range en haut, l''eventail part vers le bas' (-not @((Get-CompFanLayout 4 -1e9 1e9).Points | Where-Object { $_.Y -le $cmp.BY }).Count)
    Set-CompSide 'left'
    $script:State.settings | Add-Member -Force companionHalo $false; Set-CompColor $cmp '#8CEBD7'
    Check 'compagnon : halo eteint' ($cmp.Glow.Visibility -eq 'Collapsed')
    $script:State.settings.PSObject.Properties.Remove('companionHalo')
    Check 'compagnon : corps de la couleur du compte' ($cmp.Shell.Fill -is [Windows.Media.RadialGradientBrush] -and $cmp.Shell.Fill.GradientStops[1].Color -eq (Get-MixColor '#8CEBD7' '#FFFFFF' 0.12))
    $wa0 = @{ L = 0.0; T = 0.0; R = 1920.0; B = 1040.0 }
    Check 'compagnon : pose au milieu de l''ecran = reste libre' ((Get-CompSnapTarget 900 500 $wa0).Dock -eq 'free')
    $tg = Get-CompSnapTarget 1860 500 $wa0
    Check 'compagnon : pres du bord droit = aimante a droite, avec une marge' ($tg.Dock -eq 'right' -and $tg.TX -eq 1860 -and $tg.TY -eq 500)
    Check 'compagnon : pres du bas = aimante en bas' ((Get-CompSnapTarget 700 990 $wa0).Dock -eq 'bottom')
    $tg = Get-CompSnapTarget 1870 1000 $wa0
    Check 'compagnon : pres du coin = aimante dans le coin, pas colle' ($tg.Dock -eq 'bottom-right' -and $tg.TX -eq 1860 -and $tg.TY -eq 980 -and $tg.DX -lt 0 -and $tg.DY -lt 0)
    Set-CompDock $tg.Dock $tg.DX $tg.DY
    Check 'compagnon : dans un coin, l''eventail part en diagonale vers l''interieur' ((@((Get-CompFanLayout 4 -1e9 1e9).Points | ForEach-Object { $_.X - $cmp.BX + $_.Y - $cmp.BY }) | Measure-Object -Sum).Sum -lt -300)
    Set-CompSide 'left'
    Check 'compagnon : regard qui lit quand ca travaille, qui guette quand ca attend' ((Get-CompGaze 'busy' 0).Y -gt 0 -and [Math]::Abs((Get-CompGaze 'busy' 1000).X - (Get-CompGaze 'busy' 0).X) -gt 0.5 -and (Get-CompGaze 'idle' 5).X -eq 0)
    $script:CompSess = @{ c2 = @([pscustomobject]@{ Status = 'waiting'; Name = 'site'; Desktop = $false; Since = (Get-Date); Key = 'k' }) }
    $cmp.MoodUntil = [datetime]::MinValue; Update-CompMood
    Check 'compagnon : une session attend ta reponse = il guette (yeux grands ouverts)' ($cmp.Mood -eq 'waiting' -and $cmp.EyeLevel -gt 1)
    Check 'compagnon : il attend ta reponse = un ? au-dessus' ($cmp.PropAsk.Visibility -eq 'Visible' -and $cmp.PropLaptop.Visibility -ne 'Visible')
    Set-CompMood 'busy'
    Check 'compagnon : il travaille = ordinateur + contour lumineux qui suit sa forme' ($cmp.PropLaptop.Visibility -eq 'Visible' -and $cmp.Spinner.Visibility -eq 'Visible' -and $cmp.Spinner.Data.ToString() -eq $cmp.Shell.Data.ToString())
    Set-CompMood 'worried'
    Check 'compagnon : inquiet = goutte de sueur' ($cmp.PropSweat.Visibility -eq 'Visible' -and $cmp.PropLaptop.Visibility -ne 'Visible' -and $cmp.PropAsk.Visibility -ne 'Visible')
    $script:State.settings | Add-Member -Force dndUntil ((Get-Date).AddMinutes(30).ToString('o'))
    Check 'ne pas deranger : actif, le compagnon ne remplace plus les notifications' ((Test-CompDnd) -and -not (Test-CompCovers))
    $script:State.settings | Add-Member -Force dndUntil ((Get-Date).AddMinutes(-1).ToString('o'))
    Check 'ne pas deranger : termine tout seul' (-not (Test-CompDnd) -and (Test-CompCovers))
    $script:State.settings.PSObject.Properties.Remove('dndUntil')
    Set-CompMood 'dizzy'
    Check 'compagnon : tete qui tourne (yeux en spirale)' ($cmp.DizzyEyes.Visibility -eq 'Visible' -and $cmp.EyeL.Visibility -ne 'Visible')
    Set-CompMood 'idle'
    Show-CompMenu
    Check 'compagnon : clic droit = petit menu a 5 choix (dont ne pas deranger et quitter)' ($cmp.Menu.Visibility -eq 'Visible' -and $cmp.MenuBody.Children.Count -eq 5 -and [string]$cmp.MenuBody.Children[4].Tag -eq 'quit')
    Hide-CompMenu
    Show-CompSay 'x' '#FFB38A' 6 'alert'; $big = $cmp.SpeechText.FontSize; $bord = $cmp.Speech.BorderThickness.Left
    Show-CompSay 'x' '#8CEBD7' 6 'low'
    Check 'compagnon : une alerte parle plus gros, avec un bord de couleur' ($big -gt $cmp.SpeechText.FontSize -and $bord -gt 0 -and $cmp.Speech.BorderThickness.Left -eq 0)
    $pw = New-TrayPanel
    $pf = @($pw.FindName('P').Children | Where-Object { $_ -is [Windows.Controls.DockPanel] })
    Check 'panneau de l''icone : une ligne par compte, puis ouvrir, compagnon, ne pas deranger, quitter' (@($pw.FindName('P').Children | Where-Object { $_.Tag.Kind -eq 'acc' }).Count -eq @($script:State.accounts).Count -and $pf.Count -eq 1 -and ((@($pf[0].Children | ForEach-Object { $_.Tag.Kind }) | Sort-Object) -join ',') -eq 'bubble,dnd,open,quit')
    # Pastille de chargement : elle tourne dans son fil meme si celui-ci est bloque, puis s'en va
    Show-Loader 'Essai' 0; $ld = $script:Loader; $end = (Get-Date).AddSeconds(15); while (-not $ld.ShownAt -and -not $ld.Ended -and (Get-Date) -lt $end) { Start-Sleep -Milliseconds 50 }
    $tk = $ld.Ticks; Start-Sleep -Milliseconds 700; $tk2 = $ld.Ticks
    Hide-Loader; while (-not $ld.Ended -and (Get-Date) -lt $end) { Start-Sleep -Milliseconds 50 }
    Check 'chargement : pastille animee pendant que l''app est occupee, puis fermee' ($ld.ShownAt -and $tk2 -gt $tk + 4 -and $ld.Ended -and -not $ld.Error) "$($ld.Error) $tk $tk2"
    Show-Loader 'Essai' 5000; $ld = $script:Loader; Hide-Loader; $end = (Get-Date).AddSeconds(15); while (-not $ld.Ended -and (Get-Date) -lt $end) { Start-Sleep -Milliseconds 50 }
    Check 'chargement : rien ne clignote si c''est fini tout de suite' ($ld.Ended -and -not $ld.ShownAt -and -not $ld.Error) $ld.Error
    $accRows = @($pw.FindName('P').Children | Where-Object { $_ -is [Windows.Controls.Border] -and $_.Tag.Kind -eq 'acc' })
    Check 'panneau de l''icone : bouton terminal sur chaque compte' ($accRows.Count -gt 0 -and @($accRows | Where-Object { $r = $_; @($r.Child.Children | Where-Object { $_.Tag.Kind -eq 'term' -and $_.Tag.Id -eq $r.Tag.Id }).Count -eq 1 }).Count -eq $accRows.Count)
    $pw.Close()
    $script:State.settings | Add-Member -Force companionGlow 'rainbow'; Set-CompColor $cmp '#8CEBD7'
    Check 'compagnon : halo arc-en-ciel' ($cmp.Glow.Visibility -eq 'Visible' -and $cmp.Glow.Fill -is [Windows.Media.SolidColorBrush])
    $script:State.settings.PSObject.Properties.Remove('companionGlow'); Set-CompColor $cmp '#8CEBD7'
    Open-CompFan
    Check 'compagnon : eventail = les comptes + l''app' ($cmp.Fan.Children.Count -eq 3 -and $cmp.FanOpen)
    $tbs = @(foreach ($f0 in @($cmp.Fan.Children)) { , @($f0.Children | Where-Object { $_ -is [Windows.Controls.Border] -and $_.Tag.Kind -eq 'term' }) })
    $oldPick = $script:CompOnPick; $script:picked = $null; $script:CompOnPick = { param($entry) $script:picked = $entry }
    $up = New-Object Windows.Input.MouseButtonEventArgs([Windows.Input.Mouse]::PrimaryDevice, 0, 'Left'); $up.RoutedEvent = [Windows.UIElement]::MouseLeftButtonUpEvent
    $tbs[0][0].RaiseEvent($up); $script:CompOnPick = $oldPick
    Check 'compagnon : petit bouton terminal sur la bulle de chaque compte, clic = terminal et pas de bascule' ($tbs[0].Count -eq 1 -and $tbs[1].Count -eq 1 -and $tbs[2].Count -eq 0 -and $script:picked.Kind -eq 'term' -and $script:picked.Acc.id -eq @($script:State.accounts)[0].id)
    Open-CompFan
    $it = $cmp.Fan.Children[1]; Show-CompCard $it.Tag.Entry $it.Tag.X $it.Tag.Y
    $allText = { param($el) @(if ($el -is [Windows.Controls.TextBlock]) { if ($el.Inlines.Count) { (@($el.Inlines | ForEach-Object { $_.Text }) -join '') } else { $el.Text } } elseif ($el -is [Windows.Controls.Panel]) { foreach ($ch in $el.Children) { & $allText $ch } } elseif ($el -is [Windows.Controls.Border] -and $el.Child) { & $allText $el.Child }) }
    $cardText = (@(foreach ($ch in $cmp.CardBody.Children) { & $allText $ch }) -join '|')
    Check 'compagnon : fiche du compte survole (jauge, nom, e-mail, sa session), sans "clic : basculer"' ($cmp.Card.Visibility -eq 'Visible' -and $cardText -like '*d@e.f*' -and $cardText -like '*site*' -and $cardText -notlike ('*' + (T 'tray.best') + '*')) $cardText
    Check 'compagnon : bulle du compte avec anneau de quota et pastille d''etat' (@($it.Children | Where-Object { $_ -is [Windows.Controls.Canvas] }).Count -eq 1 -and @($it.Children | Where-Object { $_ -is [Windows.Controls.Grid] }).Count -eq 1)
    foreach ($st in $CompStyles) { Set-CompStyle $cmp $st }
    Set-CompStyle $cmp 'robot'
    Check 'compagnon : allure robot = tete carree + antenne' ($cmp.Shell.Data.ToString() -ne [Windows.Media.Geometry]::Parse($CompShapes.blob).ToString() -and $cmp.Antenna.Visibility -eq 'Visible' -and $cmp.EarL.Visibility -ne 'Visible')
    Set-CompStyle $cmp 'pixel'
    Check 'compagnon : allure pixel = yeux carres' ($cmp.EyeLS.Visibility -eq 'Visible' -and $cmp.EyeLO.Visibility -ne 'Visible')
    Set-CompStyle $cmp 'chien'
    Check 'compagnon : allure chien = oreilles tombantes + truffe' ($cmp.DogEarL.Visibility -eq 'Visible' -and $cmp.DogNose.Visibility -eq 'Visible' -and $cmp.EarL.Visibility -ne 'Visible' -and $cmp.DogEarL.Fill -is [Windows.Media.SolidColorBrush] -and $cmp.DogTongue.Visibility -eq 'Visible')
    # Visage au choix : tailles, forme de la bouche, accessoire ; valeurs folles ramenees aux limites
    $optOn = { (@($cmp.Opts | Where-Object { $_.El.Visibility -eq 'Visible' } | ForEach-Object { "$($_.Key)_$($_.Value)" }) | Sort-Object) -join ',' }
    foreach ($kv in @(@('compMouth', 200), @('compEyes', 130), @('compCheeks', 0), @('compMouthKind', 'open'), @('compAcc', 'bow'))) { $script:State.settings | Add-Member -Force $kv[0] $kv[1] }
    Set-CompFace $cmp
    Check 'compagnon : visage au choix (bouche, yeux, joues, forme, accessoire)' ($cmp.Mouth.RenderTransform.ScaleX -eq 2 -and $cmp.EyeL.LayoutTransform.ScaleX -eq 1.3 -and $cmp.BlushL.Visibility -eq 'Collapsed' -and $cmp.Mouth.Fill -and $cmp.DogTongue.Visibility -eq 'Collapsed' -and (& $optOn) -eq 'compAcc_bow')
    $script:State.settings.compMouth = 9999; $script:State.settings.compMouthKind = 'zzz'; $script:State.settings.compAcc = 'zzz'
    Check 'compagnon : visage, valeurs inconnues sans danger' ((Throws { Set-CompFace $cmp }) -eq '' -and $cmp.Mouth.RenderTransform.ScaleX -eq 2.2 -and $cmp.DogTongue.Visibility -eq 'Visible' -and (& $optOn) -eq '')
    foreach ($k in 'compMouth', 'compEyes', 'compCheeks', 'compMouthKind', 'compAcc') { $script:State.settings.PSObject.Properties.Remove($k) }
    Set-CompFace $cmp
    # Chaque option : ses valeurs ont un nom, un effet visible, et une image ; celles d'une allure ne touchent qu'elle
    $badOpt = @(foreach ($k in $CompOptions.Keys) {
            $o = $CompOptions[$k]; $st = $(if ($o.Style) { $o.Style } else { 'blob' }); $seen = @{}
            foreach ($v in $o.Values) {
                if ((T "opt.$k.$v") -eq "opt.$k.$v") { "$k.$v sans nom" }
                $im = Get-CompTile $st '#FF8CC8' @{ $k = $v } $o.Crop
                $px = New-Object byte[] ($im.PixelWidth * $im.PixelHeight * 4); $im.CopyPixels($px, $im.PixelWidth * 4, 0)
                $hx = [BitConverter]::ToString([Security.Cryptography.MD5]::Create().ComputeHash($px)); if ($seen[$hx]) { "$k.$v identique a $($seen[$hx])" }; $seen[$hx] = $v
            }
        })
    Check 'compagnon : chaque option a un nom et une image differente' ($badOpt.Count -eq 0) ($badOpt -join ', ')
    Check 'compagnon : options reprises dans la configuration sauvegardee' ((@($CompOptions.Keys) -join ',') -eq ($CompOptionKeys -join ',') -and $null -eq $script:CompTry)
    $script:State.settings | Add-Member -Force compDogSpot 'eye'; Set-CompStyle $cmp 'chat'; $o1 = & $optOn; Set-CompStyle $cmp 'chien'; $o2 = & $optOn
    $script:State.settings.PSObject.Properties.Remove('compDogSpot')
    Check 'compagnon : option propre a une allure' ($o1 -eq '' -and $o2 -eq 'compDogSpot_eye')
    # Jamais touche aux curseurs : taille d'origine, meme apres la surveillance des reglages ou avec un reglage vide
    foreach ($k in 'compMouth', 'compEyes', 'compCheeks') { $script:State.settings.PSObject.Properties.Remove($k) }
    [void](Get-CompFaceSig); $k1 = @('compMouth', 'compEyes', 'compCheeks' | ForEach-Object { Get-CompFaceK $_ }) -join ','
    foreach ($k in 'compMouth', 'compEyes', 'compCheeks') { $script:State.settings | Add-Member -Force $k '' }
    $k2 = @('compMouth', 'compEyes', 'compCheeks' | ForEach-Object { Get-CompFaceK $_ }) -join ','
    $script:State.settings.compCheeks = 0; $k3 = Get-CompFaceK 'compCheeks'
    foreach ($k in 'compMouth', 'compEyes', 'compCheeks') { $script:State.settings.PSObject.Properties.Remove($k) }
    Check 'compagnon : visage d''origine tant qu''on n''a rien regle' ($k1 -eq '1,1,1' -and $k2 -eq '1,1,1' -and $k3 -eq 0) "$k1 / $k2 / $k3"
    # Les etats (travail, attente, sommeil...) ne defont pas le style choisi, et il revient ensuite
    $mood0 = $cmp.Mood
    $pick = [ordered]@{ compMouthKind = 'open'; compEyeKind = 'star'; compAcc = 'cap'; compGlass = 'sun'; compNeck = 'scarf'; compDogEars = 'up'; compEyes = 140; compMouth = 180 }
    foreach ($k in $pick.Keys) { $script:State.settings | Add-Member -Force $k $pick[$k] }
    Set-CompStyle $cmp 'chien'; Set-CompMood 'worried'; Set-CompMood 'idle'
    $look = { "$(& $optOn)|$($cmp.Mouth.Data)|$($cmp.Mouth.Fill)|$($cmp.EyeLP.Visibility)|$($cmp.EyeL.Visibility)|$($cmp.Mouth.RenderTransform.ScaleX)|$($cmp.EyeL.LayoutTransform.ScaleX)" }
    $l0 = & $look; $o0 = & $optOn
    $badMood = @(foreach ($m in 'busy', 'waiting', 'worried', 'sleep', 'happy', 'dizzy', 'poke') {
            Set-CompMood $m
            if ((& $optOn) -ne $o0) { "$m : accessoires $(& $optOn)" }
            if ($m -eq 'busy' -and ((& $look) -ne $l0 -or $cmp.Glasses.Visibility -eq 'Visible')) { 'busy : style change' }
            if ($m -eq 'sleep' -and $cmp.EyeLP.Visibility -eq 'Visible') { 'sleep : etoile ecrasee' }
            if ($m -eq 'waiting' -and 28 + 7 * 1.4 * $cmp.EyeLevel -gt 39) { 'waiting : yeux sur la bouche' }
            # Reglage change pendant l'etat : l'expression en cours reste
            $v0 = "$($cmp.EyeL.Visibility)|$($cmp.HappyEyes.Visibility)|$($cmp.Mouth.Data)|$($cmp.Glasses.Visibility)"; Set-CompStyle $cmp 'chien'
            if ("$($cmp.EyeL.Visibility)|$($cmp.HappyEyes.Visibility)|$($cmp.Mouth.Data)|$($cmp.Glasses.Visibility)" -ne $v0) { "$m : expression perdue" }
            Set-CompMood 'idle'; if ((& $look) -ne $l0) { "$m : style pas revenu" }
        })
    $cmp.MouthBefore = $cmp.Mouth.Data; $cmp.Mouth.Data = Get-CompYawn $cmp; $cmp.Mouth.Fill = $cmp.Mouth.Stroke
    $yb = $cmp.Mouth.RenderTransform.TransformBounds($cmp.Mouth.Data.Bounds); if ($yb.Top -lt 35 -or $yb.Bottom -gt 56) { $badMood += "baillement $yb" }
    Stop-CompYawn; if ((& $look) -ne $l0) { $badMood += 'baillement : style pas revenu' }
    foreach ($k in $pick.Keys) { $script:State.settings.PSObject.Properties.Remove($k) }
    Set-CompFace $cmp; Set-CompMood 'busy'; if ($cmp.Glasses.Visibility -ne 'Visible') { $badMood += 'lunettes de travail absentes' }
    Set-CompMood 'idle'; if ($mood0) { Set-CompMood $mood0 }
    Check 'compagnon : les etats gardent le style choisi' ($badMood.Count -eq 0) ($badMood -join ', ')
    Set-CompStyle $cmp 'lapin'; Check 'compagnon : allure retiree -> bulle' ($cmp.Style -eq 'blob'); Set-CompStyle $cmp 'chien'
    # Nom : dans le salut et en tete du menu ; vide = rien de change
    $script:State.settings | Add-Member -Force companionName '  Médor   le  chien '
    $nameHello = Add-CompName 'Coucou !'
    Show-CompMenu; $menuHead = $cmp.MenuBody.Children[0]; Hide-CompMenu
    $script:State.settings.companionName = ''
    Check 'compagnon : son nom dans le salut et en tete du menu' ($nameHello -eq ('Coucou ! ' + (T 'comp.me' 'Médor le chien')) -and $menuHead -is [Windows.Controls.TextBlock] -and $menuHead.Text -eq 'Médor le chien' -and (Add-CompName 'Coucou !') -eq 'Coucou !') "$nameHello / $($menuHead.Text)"
    Check 'compagnon : nom repris d''une configuration seulement s''il est court et sur une ligne' ((Get-ConfigValue 'companionName' 'Rex') -eq 'Rex' -and $null -eq (Get-ConfigValue 'companionName' ('x' * 21)) -and $null -eq (Get-ConfigValue 'companionName' "a`nb") -and (Get-ConfigValue 'compFullscreen' $true) -eq $true)
    $script:State.settings.PSObject.Properties.Remove('companionName')
    # Plein ecran : cache par defaut, reste la avec le reglage
    $realFs = ${function:Test-CompFullscreen}; function Test-CompFullscreen { $true }
    $script:CompNoAnim = $false; $cmp.Hidden = $false
    Update-CompVisibility; $hidDefault = [bool]$cmp.Hidden
    $cmp.Hidden = $false; $script:State.settings | Add-Member -Force compFullscreen $true
    Update-CompVisibility; $hidKept = [bool]$cmp.Hidden
    $script:State.settings.PSObject.Properties.Remove('compFullscreen'); $script:CompNoAnim = $true; $cmp.Hidden = $false
    ${function:Test-CompFullscreen} = $realFs
    Check 'compagnon : cache en plein ecran, sauf avec "visible en plein ecran"' ($hidDefault -and -not $hidKept)
    Set-CompStyle $cmp 'inconnue'
    Check 'compagnon : allure inconnue -> bulle' ($cmp.Style -eq 'blob' -and $cmp.EarL.Visibility -ne 'Visible' -and $cmp.EyeLO.Visibility -eq 'Visible')
    $cutBy = @(foreach ($st in $CompStyles) {
            $pb = New-CompPreview $st '#8CEBD7' $false; $pb.Measure((New-Object Windows.Size(200, 200))); $pb.Arrange((New-Object Windows.Rect(0, 0, 200, 200)))
            foreach ($pe in $pb.Children) { if ($pe.Visibility -eq 'Visible' -and [Windows.Controls.Primitives.LayoutInformation]::GetLayoutClip($pe)) { "${st}:$($pe.Name)" } }
        })
    Check 'compagnon : aucune allure n''est coupee sur les bords' ($cutBy.Count -eq 0) ($cutBy -join ', ')
    Check 'compagnon : apercu de chaque allure (onglet Cosmetique)' (@($CompStyles | Where-Object { (Throws { [void](New-CompPreview $_ '#8CEBD7') }) -eq '' }).Count -eq $CompStyles.Count)
    Close-CompFan
    Set-CompMood 'busy'; $th0 = $cmp.Think.Visibility
    # Son nom au survol : visible, sans toucher une bulle de compte ; cache quand il parle ou sans nom
    Close-CompFan; $script:State.settings | Add-Member -Force companionName 'Mochi'
    $nb = @(foreach ($long in 'Mochi', 'Un nom vraiment long') { $script:State.settings.companionName = $long; foreach ($dir in @(1, 0), @(-1, 0), @(0, 1), @(0, -1), @(1, 1), @(-1, -1)) {
            $o = $cmp.DX, $cmp.DY; $cmp.DX = $dir[0]; $cmp.DY = $dir[1]
            try {
                $lp = (Get-CompFanLayout 4 -1e9 1e9).Points; Show-CompNameTag $lp
                $nx = [Windows.Controls.Canvas]::GetLeft($cmp.NameTag); $ny = [Windows.Controls.Canvas]::GetTop($cmp.NameTag); $nw = $cmp.NameTag.DesiredSize.Width; $nh = $cmp.NameTag.DesiredSize.Height
                foreach ($p in $lp) { $ex = [Math]::Max(0.0, [Math]::Max($nx - $p.X, $p.X - $nx - $nw)); $ey = [Math]::Max(0.0, [Math]::Max($ny - $p.Y, $p.Y - $ny - $nh)); if ([Math]::Sqrt($ex * $ex + $ey * $ey) -lt 24) { "$long $dir" } }
            } finally { $cmp.DX, $cmp.DY = $o }
        } })
    $script:State.settings.companionName = 'Mochi'; Hide-CompNameTag; Open-CompFan; $n1 = $cmp.NameTag.Opacity; $n1t = $cmp.NameText.Text; Show-CompSay 'coucou'; $n2 = $cmp.NameTag.Opacity; Hide-CompSay; Close-CompFan
    $script:State.settings.companionName = ''; Open-CompFan; $n3 = $cmp.NameTag.Opacity; Close-CompFan
    Check 'compagnon : son nom au survol, sans gener les bulles' ($n1 -eq 1 -and $n1t -eq 'Mochi' -and $n2 -eq 0 -and $n3 -eq 0 -and -not $nb.Count) "$n1/$n2/$n3 $nb"
    Open-CompFan; $th1 = $cmp.Think.Visibility; Set-CompMood 'idle'; Set-CompMood 'busy'; $th2 = $cmp.Think.Visibility
    Close-CompFan; $th3 = $cmp.Think.Visibility; Set-CompMood 'idle'
    Check 'compagnon : nuage cache tant que les bulles des comptes sont ouvertes' ("$th0 $th1 $th2 $th3" -eq 'Visible Collapsed Collapsed Visible' -and $cmp.Think.Visibility -eq 'Collapsed') "$th0 $th1 $th2 $th3"
    Check 'compagnon : eventail referme' ($cmp.Fan.Children.Count -eq 0 -and $cmp.Card.Visibility -ne 'Visible')
    Invoke-CompReact 'happy' 'bravo'
    Check 'compagnon : reaction contente (yeux plisses) et bulle de texte' ($cmp.Mood -eq 'happy' -and $cmp.HappyEyes.Visibility -eq 'Visible' -and $cmp.SpeechText.Text -eq 'bravo' -and $cmp.Speech.Opacity -eq 1)
    $script:State.accounts = $keepAccs; $script:State.desktopActive = $keepAct; $script:CompSess = @{}; $script:Comp = $null

    Write-Host 'Themes'
    Check 'theme prune : couleurs inchangees' ((Convert-ThemeHex '#211C2B' 'prune') -eq '#211C2B')
    Check 'theme : accent remplace, couleurs d''etat et de drapeaux gardees' ((Convert-ThemeHex '#FF8CC8' 'nuit') -eq '#7FB2FF' -and (Convert-ThemeHex '#8CEBD7' 'nuit') -eq '#8CEBD7' -and (Convert-ThemeHex '#C8102E' 'braise') -eq '#C8102E')
    $nt = Convert-ThemeHex '#211C2B' 'nuit'
    $lum = { param($h) $r = [Convert]::ToInt32($h.Substring(1, 2), 16); $g = [Convert]::ToInt32($h.Substring(3, 2), 16); $b = [Convert]::ToInt32($h.Substring(5, 2), 16); ([Math]::Max($r, [Math]::Max($g, $b)) + [Math]::Min($r, [Math]::Min($g, $b))) / 2 }
    Check 'theme : fond teinte, meme luminosite' ($nt -ne '#211C2B' -and [Math]::Abs((& $lum $nt) - (& $lum '#211C2B')) -le 2) $nt
    Check 'theme : transparence gardee (#AARRGGBB)' ((Convert-ThemeHex '#F5211C2B' 'foret').StartsWith('#F5') -and (Convert-ThemeHex '#F5211C2B' 'foret').Length -eq 9)
    $script:ThemeName = 'graphite'
    $tx = Convert-ThemeXaml '<A Fill="#211C2B" Tag="&#xE716;" Color="#8CEBD7"/>'
    $script:ThemeName = 'prune'
    Check 'theme : XAML recolore, icones (&#xE716;) intactes' ($tx -like '*&#xE716;*' -and $tx -like '*#8CEBD7*' -and $tx -notlike '*#211C2B*') $tx
    Set-Theme 'nimporte'
    Check 'theme inconnu : prune' ($script:ThemeName -eq 'prune')

    Write-Host 'Suivi des sessions Claude Code'
    $sd = Join-Path $tmp 'code-suivi'
    $sdir = Join-Path $sd 'sessions'
    New-Item -ItemType Directory -Force -Path $sdir | Out-Null
    $me = Get-Process -Id $PID
    $myFt = [string]$me.StartTime.ToFileTimeUtc()
    $nowMs = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $deadPid = 4000000; while (Get-Process -Id $deadPid -ErrorAction SilentlyContinue) { $deadPid += 4 }
    function Write-Sess([string]$file, $o) { [IO.File]::WriteAllText((Join-Path $sdir $file), ($o | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false))) }
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; cwd = 'C:\projets\site'; status = 'busy'; startedAt = $nowMs - 600000; statusUpdatedAt = $nowMs - 5000; entrypoint = 'cli' }
    Write-Sess "$deadPid.json" @{ pid = $deadPid; procStart = $myFt; status = 'busy' }
    Check 'session vivante lue, processus disparu ignore' ((@(Get-CodeSessions $sd)).Count -eq 1)
    $s1 = @(Get-CodeSessions $sd)[0]
    Check 'session : etat, nom du dossier, pid' ($s1.Status -eq 'busy' -and $s1.Name -eq 'site' -and $s1.Pid -eq $PID -and -not $s1.Desktop)
    Write-Sess "$PID.json" @{ pid = $PID; procStart = '116444736000000000'; status = 'busy' }
    Check 'numero repris par un autre programme : ignore' ((@(Get-CodeSessions $sd)).Count -eq 0)
    Write-Sess "$PID.json" @{ pid = $PID; procStartFt = $myFt; name = 'Ma tache'; status = 'idle'; startedAt = $nowMs - 3600000; statusUpdatedAt = $nowMs - 120000; entrypoint = 'claude-desktop' }
    $s1 = @(Get-CodeSessions $sd)[0]
    Check 'fini il y a 2 min : termine (nom donne, onglet Code de l''app)' ($s1.Status -eq 'done' -and $s1.Name -eq 'Ma tache' -and $s1.Desktop)
    $script:SessBusySeen = @{}; $script:SessDoneAt = @{}
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'idle'; startedAt = $nowMs - 3600000; statusUpdatedAt = $nowMs - 10800000 }
    Check 'fini il y a 3 h : simplement ouverte' (@(Get-CodeSessions $sd)[0].Status -eq 'open')
    # Filet de securite : une session vue "en cours" puis plus est terminee, meme si sa fin est mal datee
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'busy'; startedAt = $nowMs - 3600000; statusUpdatedAt = $nowMs - 10800000 }
    [void](Get-CodeSessions $sd)
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'idle'; startedAt = $nowMs - 3600000; statusUpdatedAt = $nowMs - 10800000 }
    Check 'vue en cours puis plus (fin datee de 3 h) : terminee quand meme' (@(Get-CodeSessions $sd)[0].Status -eq 'done')
    $script:SessDoneAt["$PID-$myFt"] = (Get-Date).AddHours(-3)
    Check 'terminee il y a 3 h (vu par l''app) : simplement ouverte' (@(Get-CodeSessions $sd)[0].Status -eq 'open')
    $script:SessBusySeen = @{}; $script:SessDoneAt = @{}
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'idle'; startedAt = $nowMs - 3000; statusUpdatedAt = $nowMs - 2000 }
    Check 'juste ouverte, rien fait : pas termine' (@(Get-CodeSessions $sd)[0].Status -eq 'open')
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'waiting'; waitingFor = 'dialog open'; statusUpdatedAt = $nowMs }
    Check 'attend une reponse' (@(Get-CodeSessions $sd)[0].Status -eq 'waiting')
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'truc-inconnu' }
    Check 'etat inconnu : ouverte, sans erreur' (@(Get-CodeSessions $sd)[0].Status -eq 'open')
    Write-Sess "$PID.json" @{ pid = $PID; spare = $true; status = 'busy' }
    Check 'processus de reserve ignore' ((@(Get-CodeSessions $sd)).Count -eq 0)
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'busy' }
    [void](Get-CodeSessions $sd)
    $f = Join-Path $sdir "$PID.json"
    [IO.File]::WriteAllText($f, '{"pid": ', (New-Object Text.UTF8Encoding($false)))
    Check 'fichier en cours d''ecriture : derniere lecture gardee' (@(Get-CodeSessions $sd)[0].Status -eq 'busy')
    Set-Content (Join-Path $sdir "$PID.abc.key") 'x'; Set-Content (Join-Path $sdir 'autre.json') '{}'
    Check 'autres fichiers ignores' ((@(Get-CodeSessions $sd)).Count -eq 1)
    Check 'dossier sans sessions' ((@(Get-CodeSessions (Join-Path $tmp 'nulle-part'))).Count -eq 0)
    Check 'libelle avec nombre' ((Get-SessionLabel 'busy' 2) -eq 'En cours ×2' -and (Get-SessionLabel 'done' 1) -eq 'Terminé')
    function New-FakeSess([string]$key, [string]$st, [bool]$desk = $false) { [pscustomobject]@{ Pid = 1; Key = $key; Status = $st; Name = "tache-$key"; Desktop = $desk } }
    $r0 = Get-SessionAlert $null @{ $A.id = @(New-FakeSess 'k1' 'busy'); $B.id = @(New-FakeSess 'k2' 'waiting') }
    Check 'notification : rien au premier passage' (-not $r0.Alert -and $r0.Seen['k1'] -eq 'busy')
    $r1 = Get-SessionAlert $r0.Seen @{ $A.id = @(New-FakeSess 'k1' 'busy'); $B.id = @(New-FakeSess 'k2' 'waiting') }
    Check 'notification : rien si rien ne change' (-not $r1.Alert)
    $r2 = Get-SessionAlert $r1.Seen @{ $A.id = @(New-FakeSess 'k1' 'done'); $B.id = @(New-FakeSess 'k2' 'waiting') }
    Check 'notification : tache finie, avec le compte' ($r2.Alert -and $r2.Alert.Account.id -eq $A.id -and $r2.Alert.Text -eq 'Claude a fini : tache-k1')
    $r3 = Get-SessionAlert $r2.Seen @{ $A.id = @(New-FakeSess 'k1' 'waiting'); $B.id = @() }
    Check 'notification : attend une reponse' ($r3.Alert.Text -like 'Claude attend ta réponse*' -and -not $r3.Seen.ContainsKey('k2'))
    $r4 = Get-SessionAlert @{ k1 = 'busy' } @{ $A.id = @(New-FakeSess 'k1' 'done' $true) }
    Check 'notification : pas pour l''onglet Code de l''app' (-not $r4.Alert)
    $r5 = Get-SessionAlert @{ k1 = 'busy' } @{ $A.id = @(New-FakeSess 'k1' 'open') }
    Check 'notification : tache courte finie (ouverte) aussi' ([bool]$r5.Alert)
    # Duree du travail : du passage "en cours" a la fin
    $t0 = (Get-Date).AddMinutes(-30)
    $sb = [pscustomobject]@{ Pid = 7; Key = 'kd'; Status = 'busy'; Name = 'long'; Desktop = $false; Since = $t0 }
    $d1 = Get-SessionAlert @{} @{ $A.id = @($sb) } @{}
    $d1b = Get-SessionAlert $d1.Seen @{ $A.id = @([pscustomobject]@{ Pid = 7; Key = 'kd'; Status = 'busy'; Name = 'long'; Desktop = $false; Since = $t0.AddMinutes(5) }) } $d1.Busy
    Check 'duree : debut du travail garde tant que la session travaille' ($d1b.Busy['kd'] -eq $t0)
    $d2 = Get-SessionAlert $d1b.Seen @{ $A.id = @([pscustomobject]@{ Pid = 7; Key = 'kd'; Status = 'done'; Name = 'long'; Desktop = $false; Since = $t0.AddMinutes(12) }) } $d1b.Busy
    Check 'duree : "Termine en 12 min"' ($d2.Alert.Duration.TotalMinutes -eq 12 -and $d2.Alert.Kind -eq 'done' -and (Get-AlertStatus $d2.Alert) -eq 'Terminé en 12 min' -and -not $d2.Busy.ContainsKey('kd'))
    Check 'duree : format' ((Format-Duration ([TimeSpan]::FromSeconds(20))) -eq (T 'notif.lessmin') -and (Format-Duration ([TimeSpan]::FromMinutes(65))) -eq '1 h 05')
    Check 'duree : inconnue sans passage en cours' (-not $r5.Alert.Duration)
    $tx = New-ToastXml ([pscustomobject]@{ Account = [pscustomobject]@{ id = 'a<1>'; name = 'Moi & "toi"' }; Session = [pscustomobject]@{ Pid = 42; Cwd = 'C:\x\<projet>'; Name = '' }; Text = 'fini'; Kind = 'done'; Duration = [TimeSpan]::FromMinutes(3) })
    $txOk = $true; try { $tdoc = [xml]$tx } catch { $txOk = $false }
    Check 'notification Windows : XML valide meme avec < & "' ($txOk -and $tdoc.toast.visual.binding.text[2].'#text' -eq 'Moi & "toi"' -and $tdoc.toast.visual.binding.text[2].placement -eq 'attribution')
    Check 'notification Windows : courte (session, etat, compte) et bouton Ouvrir' ($tdoc.toast.launch -eq 'claudeswitch:focus/42' -and $tdoc.toast.actions.action.arguments -eq 'claudeswitch:focus/42' -and $tdoc.toast.visual.binding.text[0].'#text' -eq '<projet>' -and $tdoc.toast.visual.binding.text[1] -eq 'Terminé en 3 min' -and -not $tdoc.toast.header)
    Check 'notification : attente et tache tres courte' ((Get-AlertStatus ([pscustomobject]@{ Kind = 'waiting' })) -eq 'Attend ta réponse' -and (Get-AlertStatus ([pscustomobject]@{ Kind = 'done'; Duration = [TimeSpan]::FromSeconds(20) })) -eq 'Terminé')
    # Nom et icone de la notification : pris du raccourci qui porte l'identifiant (le reste du raccourci intact)
    $lnkT = Join-Path $tmp 'Claude Switch.lnk'
    $wsh = New-Object -ComObject WScript.Shell; $sc = $wsh.CreateShortcut($lnkT); $sc.TargetPath = $PsExe; $sc.Arguments = '-File "x y.ps1"'; $sc.Save()
    $idOk = $true; try { Set-ShortcutAppId $lnkT $ToastAppId } catch { $idOk = $false }
    Check 'notification Windows : identifiant pose sur le raccourci' ($idOk -and (Get-ShortcutAppId $lnkT) -eq $ToastAppId -and $wsh.CreateShortcut($lnkT).Arguments -eq '-File "x y.ps1"')

    Write-Host 'Terminal Claude Code par compte'
    $ts = New-TerminalScript ([pscustomobject]@{ id = 'x'; name = "L'atelier"; email = 'a@b.c'; codeDir = "C:\dos'sier" }) "C:\pro'jet" 'C:\cli\claude.exe'
    $tsErr = $null; [void][Management.Automation.Language.Parser]::ParseInput($ts, [ref]$null, [ref]$tsErr)
    Check 'terminal : script valide meme avec des apostrophes' (@($tsErr).Count -eq 0 -and $ts -match [regex]::Escape("CLAUDE_CONFIG_DIR = 'C:\dos''sier'") -and $ts -match [regex]::Escape("Set-Location -LiteralPath 'C:\pro''jet'"))
    $ts2 = New-TerminalScript ([pscustomobject]@{ id = 'y'; name = 'Perso'; email = ''; codeDir = '' }) 'C:\p' 'C:\cli\claude.exe'
    Check 'terminal : compte du dossier par defaut -> variable retiree' ($ts2 -match 'Remove-Item Env:\\CLAUDE_CONFIG_DIR' -and $ts2 -notmatch 'CLAUDE_CONFIG_DIR =')
    Check 'terminal : Claude Code ne remplace pas le titre (nom du compte)' ($ts2 -match [regex]::Escape("CLAUDE_CODE_DISABLE_TERMINAL_TITLE = '1'"))
    # Lance depuis une session Claude : ses variables ne doivent pas suivre (sinon "sous-session" sans historique)
    $tdirE = Join-Path $tmp 'term-env'; New-Item -ItemType Directory -Force -Path $tdirE | Out-Null
    $fakeCli = Join-Path $tdirE 'faux-claude.cmd'; Set-Content $fakeCli "@set > `"$tdirE\env.txt`"" -Encoding ASCII
    $tsE = Join-Path $tdirE 'lanceur.ps1'
    [IO.File]::WriteAllText($tsE, (New-TerminalScript ([pscustomobject]@{ id = 'e'; name = 'E'; email = ''; codeDir = $tdirE }) $tdirE $fakeCli), (New-Object Text.UTF8Encoding($true)))
    $env:CLAUDE_CODE_CHILD_SESSION = '1'; $env:CLAUDECODE = '1'; $env:ANTHROPIC_BASE_URL = 'http://x'
    try { & $PsExe -NoProfile -ExecutionPolicy Bypass -File $tsE | Out-Null } finally { Remove-Item Env:\CLAUDE_CODE_CHILD_SESSION, Env:\CLAUDECODE, Env:\ANTHROPIC_BASE_URL -ErrorAction SilentlyContinue }
    $envTxt = $(if (Test-Path "$tdirE\env.txt") { Get-Content "$tdirE\env.txt" -Raw } else { '' })
    Check 'terminal : variables d''une session Claude retirees, dossier du compte pose' ($envTxt -and $envTxt -notmatch '(?m)^CLAUDE_CODE_CHILD_SESSION=' -and $envTxt -notmatch '(?m)^CLAUDECODE=' -and $envTxt -notmatch '(?m)^ANTHROPIC_BASE_URL=' -and $envTxt -match ('(?m)^CLAUDE_CONFIG_DIR=' + [regex]::Escape($tdirE)))
    # Modele, effort et ligne d'etat qui note le quota
    $tsAcc = [pscustomobject]@{ id = 'tq'; name = 'Quota "test"'; email = ''; codeDir = (Join-Path $tmp 'term-quota') }
    New-Item -ItemType Directory -Force -Path $tsAcc.codeDir | Out-Null
    [void](Get-Setting 'termModel' ''); [void](Get-Setting 'termEffort' '')
    $script:State.settings.termModel = 'opus'; $script:State.settings.termEffort = 'medium'
    $targs = @(Get-TerminalArgs $tsAcc)
    Check 'terminal : modele et effort choisis passes a Claude Code' (($targs -join ' ') -like '--model opus --effort medium --settings *')
    $tnm = Get-TerminalName $tsAcc 'C:\dev\MonProjet'
    Check 'terminal : nom de session distinct (dossier + date) pour /resume' ($tnm -like 'MonProjet · *' -and (Get-TerminalName $tsAcc 'C:\dev\Autre') -like 'Autre · *')
    $script:State.settings.termModel = 'n''importe'; $script:State.settings.termEffort = ''
    Check 'terminal : valeur inconnue ignoree, rien par defaut' (-not (@(Get-TerminalArgs $tsAcc) -contains '--model') -and -not (@(Get-TerminalArgs $tsAcc) -contains '--effort'))
    $script:State.settings.termModel = ''
    $slFile = @(Get-TerminalArgs $tsAcc)[-1]
    $slCmd = (Get-Content $slFile -Raw | ConvertFrom-Json).statusLine.command
    $reset5 = [DateTimeOffset]::Now.AddHours(2).ToUnixTimeSeconds(); $resetW = [DateTimeOffset]::Now.AddDays(3).ToUnixTimeSeconds()
    $slIn = '{"model":{"display_name":"Opus"},"rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":' + $reset5 + '},"seven_day":{"used_percentage":41.2,"resets_at":' + $resetW + '}}}'
    function Invoke-StatusLine([string]$cmd, [string]$json) {
        $psi = New-Object Diagnostics.ProcessStartInfo('cmd.exe', ('/s /c "' + $cmd + '"'))
        $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $pr = [Diagnostics.Process]::Start($psi)
        $bytes = [Text.Encoding]::UTF8.GetBytes($json); $pr.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $pr.StandardInput.Close()
        $o = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit(); return $o.Trim()
    }
    $slOut = Invoke-StatusLine $slCmd $slIn
    Check 'ligne d''etat : compte, modele et quota affiches' (($slOut -join '') -eq "Quota 'test' · Opus · 5 h 24 % · semaine 41 %") ($slOut -join '')
    $qTerm = Get-AccountQuota $tsAcc
    Check 'quota : releve du terminal, avec les heures de remise a zero' ($qTerm -and $qTerm.FiveHour -eq 24 -and $qTerm.Week -eq 41 -and $qTerm.FiveHourReset -and [Math]::Abs(($qTerm.FiveHourReset - (Get-Date).AddHours(2)).TotalMinutes) -lt 2)
    Check 'quota : fenetre 5 h deja remise a zero -> plus de chiffre 5 h' ($null -eq (Get-AccountQuota $tsAcc (Get-Date).AddHours(3)).FiveHour)
    $slOut2 = Invoke-StatusLine $slCmd '{"model":{"display_name":"Opus"}}'
    Check 'ligne d''etat : sans rate_limits (avant la 1re reponse), pas d''erreur' (($slOut2 -join '') -eq "Quota 'test' · Opus" -and (Get-AccountQuota $tsAcc).Week -eq 41)
    $tsAcc | Add-Member -NotePropertyName color -NotePropertyValue '#8CEBD7' -Force
    $slCmdC = (Get-Content (@(Get-TerminalArgs $tsAcc)[-1]) -Raw | ConvertFrom-Json).statusLine.command
    $slOut3 = (Invoke-StatusLine $slCmdC '{"model":{"display_name":"Opus"}}') -join ''
    Check 'ligne d''etat : pastille de la couleur du compte devant le nom' ($slOut3 -eq ([char]27 + '[38;2;140;235;215m' + [char]0x25CF + [char]27 + "[0m Quota 'test' · Opus")) $slOut3
    # Onglet Windows Terminal : image et couleur du compte (profils dans un fragment, comptes deja ouverts)
    $WtFragmentDir = Join-Path $tmp 'wt-fragments'
    $tlA = Join-Path $tmp 'launch-a.ps1'; Set-Content $tlA '#'
    $avT = Join-Path $tmp 'av.png'; Set-Content $avT 'x'
    $tsAcc | Add-Member -NotePropertyName avatar -NotePropertyValue $avT -Force
    $pn = Update-TerminalProfiles $tsAcc $tlA
    $frag = Get-Content (Join-Path $WtFragmentDir 'comptes.json') -Raw | ConvertFrom-Json
    $fp = @($frag.profiles | Where-Object { $_.name -eq $pn })
    Check 'terminal : profil Windows Terminal avec image et couleur du compte' ($fp.Count -eq 1 -and $fp[0].icon -like '*.ico' -and (Test-Path $fp[0].icon) -and $fp[0].tabColor -eq '#8CEBD7' -and $fp[0].commandline -like "*-File `"$tlA`"")
    $icoT = Get-TerminalIcon ([pscustomobject]@{ id = 'ic'; name = 'Icone'; color = '#FF8CC8'; avatar = '' })
    $icoB = [IO.File]::ReadAllBytes($icoT)
    Check 'terminal : icone du compte (.ico, plusieurs tailles)' ($icoB[2] -eq 1 -and [BitConverter]::ToUInt16($icoB, 4) -ge 6 -and $icoB.Length -gt 1000)
    # Le gardien de la fenetre : pose l'icone, et la repose si le terminal remet la sienne
    $lkF = Join-Path $tmp 'fenetre.ps1'; [IO.File]::WriteAllText($lkF, $TerminalLookScript, (New-Object Text.UTF8Encoding($true)))
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $lkT = 'Gardien ' + [guid]::NewGuid().ToString('N')
    $lkW = New-Object Windows.Forms.Form; $lkW.Text = $lkT; $lkW.ShowInTaskbar = $false; $lkW.StartPosition = 'Manual'; $lkW.Location = New-Object Drawing.Point(-3000, -3000); $lkW.Show()
    Add-Type -Namespace CsTest -Name Ico -MemberDefinition '[DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, IntPtr l);'
    $lkP = Start-Process $PsExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$lkF`" -Title `"$lkT`" -Title2 x -Ico `"$icoT`" -AppId ClaudeSwitch.Test -Name x -Relaunch $('x' * 400)"
    $lkOwn = [Drawing.SystemIcons]::Application.Handle
    $lkWait = { param($not) $end = (Get-Date).AddSeconds(25); do { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 30; $v = [CsTest.Ico]::SendMessage($lkW.Handle, 0x7F, [IntPtr]1, [IntPtr]::Zero) } while ($v -eq $not -and (Get-Date) -lt $end); $v }
    [void][CsTest.Ico]::SendMessage($lkW.Handle, 0x80, [IntPtr]1, $lkOwn)
    $lk1 = & $lkWait $lkOwn
    [void][CsTest.Ico]::SendMessage($lkW.Handle, 0x80, [IntPtr]1, $lkOwn)
    $lk2 = & $lkWait $lkOwn
    Check 'terminal : icone du compte posee, et reposee si elle est remplacee' ($lk1 -ne $lkOwn -and $lk2 -eq $lk1) "$lkOwn $lk1 $lk2"
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class CsTestId {
  [StructLayout(LayoutKind.Sequential, Pack = 4)] public struct K { public Guid f; public uint p; }
  [StructLayout(LayoutKind.Explicit)] public struct V { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(16)] public IntPtr q; }
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
  public interface S { void GetCount(out uint c); void GetAt(uint i, out K k); void GetValue(ref K k, out V v); }
  [DllImport("shell32.dll")] static extern int SHGetPropertyStoreForWindow(IntPtr h, ref Guid i, [MarshalAs(UnmanagedType.Interface)] out S s);
  public static string Get(IntPtr h) { Guid i = typeof(S).GUID; S s; if (SHGetPropertyStoreForWindow(h, ref i, out s) != 0) return "";
    K k = new K(); k.f = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"); k.p = 5; V v; s.GetValue(ref k, out v); return v.vt == 31 ? Marshal.PtrToStringUni(v.p) : ""; }
}
"@
    Check 'terminal : son propre bouton dans la barre des taches, meme si la commande de relance est trop longue' ([CsTestId]::Get($lkW.Handle) -eq 'ClaudeSwitch.Test') ([CsTestId]::Get($lkW.Handle))
    $rlT = Get-TerminalRelaunch 'C:\Program Files\WindowsApps\Microsoft.WindowsTerminal_1.24.11911.0_x64__8wekyb3d8bbwe\wt.exe' 'Claude Switch - Un nom de compte' 'Claude Code - Un nom de compte' '-File x'
    Check 'terminal : commande de relance assez courte pour Windows' ($rlT.Length -le 255 -and $rlT -like '*-p "Claude Switch - Un nom de compte"*') "$($rlT.Length) $rlT"
    $lkW.Close(); if (-not $lkP.HasExited) { $lkP.Kill() }
    Check 'terminal : icone gardee tant que rien ne change' ((Get-TerminalIcon ([pscustomobject]@{ id = 'ic'; name = 'Icone'; color = '#FF8CC8'; avatar = '' })) -eq $icoT)
    Check 'terminal : nouvelle icone si la couleur change' ((Get-TerminalIcon ([pscustomobject]@{ id = 'ic'; name = 'Icone'; color = '#8CEBD7'; avatar = '' })) -ne $icoT -and -not (Test-Path $icoT))
    Check 'remise a zero : secondes, millisecondes ou date ISO' ((ConvertFrom-ResetTime 1738425600).Year -eq 2025 -and (ConvertFrom-ResetTime 1738425600000).Year -eq 2025 -and (ConvertFrom-ResetTime '2025-02-01T16:00:00Z').Year -eq 2025 -and $null -eq (ConvertFrom-ResetTime ''))
    Set-Content (Join-Path $tsAcc.codeDir 'settings.json') '{ "statusLine": { "type": "command", "command": "moi" } }'
    Check 'ligne d''etat de l''utilisateur jamais remplacee' (-not (@(Get-TerminalArgs $tsAcc) -contains '--settings'))
    # Bouton Reprendre : conversations du compte avec leur titre (nom donne > titre auto > dernier message)
    $cvP = Join-Path $tsAcc.codeDir 'projects\C--proj'; New-Item -ItemType Directory -Force -Path $cvP | Out-Null
    $cvW = Join-Path $tmp 'proj'; New-Item -ItemType Directory -Force -Path $cvW | Out-Null
    $cwJ = ($cvW | ConvertTo-Json)
    $u1 = '11111111-1111-1111-1111-111111111111'; $u2 = '22222222-2222-2222-2222-222222222222'; $u3 = '33333333-3333-3333-3333-333333333333'; $u4 = '44444444-4444-4444-4444-444444444444'
    $wl = { param($id, [string[]]$lines) [IO.File]::WriteAllText((Join-Path $cvP "$id.jsonl"), ($lines -join "`n") + "`n", (New-Object Text.UTF8Encoding($false))) }
    $u5 = '55555555-5555-5555-5555-555555555555'
    $tsJ = { param([double]$h) '"timestamp":"' + (Get-Date).ToUniversalTime().AddHours(-$h).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') + '"' }
    $asst = { param([double]$h) '{"type":"assistant",' + (& $tsJ $h) + ',"cwd":' + $cwJ + '}' }
    # u1 : renomme apres coup par une ligne au format espace (json.dumps) ; u2 : "cwd" d'une commande (/c/...) avant le vrai
    & $wl $u1 @("{`"type`":`"user`",`"cwd`":$cwJ}", '{"type":"ai-title","aiTitle":"Titre auto"}', '{"type":"custom-title","customTitle":"Ancien nom"}', (& $asst 2), '{"type": "custom-title", "customTitle": "Mon \"projet\" é"}', '{"type":"ai-title","aiTitle":"Plus recent mais auto"}')
    & $wl $u2 @('{"type":"user","cwd":"C:\\nexiste\\pas"}', (& $asst 1), '{"type":"user","message":{"input":{"cwd":"/c/Users/x"}}}', '{"type":"last-prompt","lastPrompt":"corrige   le\nbug"}')
    & $wl $u3 @('{"type":"user","cwd":"C:\\nexiste\\pas"}', '{"type":"assistant"}', '{"type":"ai-title","aiTitle":"Dossier disparu"}')
    & $wl $u4 @("{`"type`":`"user`",`"cwd`":$cwJ}", '{"type":"ai-title","aiTitle":"Juste /clear"}')
    # u5 : fichier touche a l'instant, mais dernier message il y a 3 jours -> en dernier
    & $wl $u5 @((& $asst 72), '{"type":"ai-title","aiTitle":"Vieille"}')
    & $wl 'pas-une-conversation' @("{`"cwd`":$cwJ,`"aiTitle`":`"x`"}")
    (Get-Item (Join-Path $cvP "$u1.jsonl")).LastWriteTime = (Get-Date).AddHours(-2)
    $cvs = @(Get-AccountConversations $tsAcc)
    Check 'reprendre : titre donne prioritaire (meme ecrit avec espaces), guillemets et accents lus' ($cvs.Count -eq 3 -and $cvs[1].Id -eq $u1 -and $cvs[1].Title -eq 'Mon "projet" é' -and $cvs[1].Cwd -eq $cvW)
    Check 'reprendre : sinon dernier message ; vrai dossier malgre le "cwd" d''une commande' ($cvs[0].Id -eq $u2 -and $cvs[0].Title -eq 'corrige le bug' -and $cvs[0].Cwd -eq $cvW)
    Check 'reprendre : classees par dernier message, pas par date du fichier' ($cvs[2].Id -eq $u5 -and $cvs[2].At -lt (Get-Date).AddDays(-2))
    # Conversation qui a change de dossier : on garde celui ou elle est rangee (sinon --resume ne la trouve pas)
    $cvP2 = Join-Path $tsAcc.codeDir ('projects\' + ($cvW -replace '[^A-Za-z0-9]', '-')); New-Item -ItemType Directory -Force -Path $cvP2 | Out-Null
    $u6 = '66666666-6666-6666-6666-666666666666'
    [IO.File]::WriteAllText((Join-Path $cvP2 "$u6.jsonl"), ((& $asst 0.5) + "`n" + '{"type":"user","cwd":' + ($tmp | ConvertTo-Json) + '}' + "`n" + '{"type":"ai-title","aiTitle":"Deplacee"}' + "`n"), (New-Object Text.UTF8Encoding($false)))
    $cv6 = @(Get-AccountConversations $tsAcc) | Where-Object { $_.Id -eq $u6 }
    Check 'reprendre : conversation deplacee -> dossier ou elle est rangee' ($cv6 -and $cv6.Cwd -eq $cvW)
    Check 'reprendre : dossier disparu, sans reponse de Claude ou fichier etranger ignores' (-not ($cvs.Id -contains $u3) -and -not ($cvs.Id -contains $u4))
    # Sans titre (seulement un message) ; doublons (meme titre, meme dossier) ; renommer
    $u7 = '77777777-7777-7777-7777-777777777777'; $u8 = '88888888-8888-8888-8888-888888888888'; $u9 = '99999999-9999-9999-9999-999999999999'
    & $wl $u7 @((& $asst 0.2), '{"type":"last-prompt","lastPrompt":"cd ici ; claude --resume"}')
    & $wl $u8 @((& $asst 0.3), '{"type":"ai-title","aiTitle":"Meme sujet"}')
    & $wl $u9 @((& $asst 0.4), '{"type":"ai-title","aiTitle":"Meme sujet"}')
    $cvs2 = @(Get-AccountConversations $tsAcc)
    $c7 = $cvs2 | Where-Object { $_.Id -eq $u7 }
    Check 'reprendre : sans titre -> marquee, le message garde pour le survol' ($c7 -and $c7.Untitled -and $c7.Title -eq 'cd ici ; claude --resume' -and -not ($cvs2 | Where-Object { $_.Id -eq $u1 }).Untitled)
    Check 'reprendre : doublons (meme titre, meme dossier) -> seule la plus recente' (($cvs2 | Where-Object { $_.Id -eq $u8 }) -and -not ($cvs2 | Where-Object { $_.Id -eq $u9 }))
    $c8 = $cvs2 | Where-Object { $_.Id -eq $u8 }
    Check 'reprendre : renommer ajoute le nom, relu ensuite' ((Rename-Conversation $c8 '  Nouveau   nom "é" ') -and ((@(Get-AccountConversations $tsAcc) | Where-Object { $_.Id -eq $u8 }).Title -eq 'Nouveau nom "é"'))
    Check 'reprendre : renommer refuse un nom vide' (-not (Rename-Conversation $c8 '   '))
    Check 'reprendre : identifiant de conversation verifie' ((Throws { Start-AccountTerminal $tsAcc $cvW '' 'x; calc' }) -like '*inconnue*')
    # Avancement : liste d'etapes de Claude (TodoWrite / update_plan) du tour en cours
    $todo = '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"Lire [le] code \"vite\"","status":"completed","activeForm":"Lit le code"},{"content":"Corriger","status":"in_progress","activeForm":"Corrige le bug"},{"content":"Tester","status":"pending","activeForm":"Teste"}]}}]}}'
    $prompt = '{"type":"user","message":{"role":"user","content":"autre chose"}}'
    $toolRes = '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":"ok"}]}}'
    $pl = ConvertFrom-PlanTail ($prompt + "`n" + $todo + "`n" + $toolRes)
    Check 'avancement : 1/3, etape en cours, crochets et guillemets dans le texte' ($pl.Done -eq 1 -and $pl.Total -eq 3 -and $pl.Current -eq 'Corrige le bug' -and $pl.Items[0].Text -eq 'Lire [le] code "vite"' -and (Format-PlanCount $pl) -eq '1/3')
    Check 'avancement : liste d''un tour precedent ignoree' ($null -eq (ConvertFrom-PlanTail ($todo + "`n" + $prompt + "`n" + $toolRes)))
    $up = '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"mcp__ccd_turn__update_plan","input":{"items":[{"content":"A","status":"completed"},{"content":"B","status":"completed"},{"content":"C","status":"pending"}]}}]}}'
    $pu = ConvertFrom-PlanTail $up
    Check 'avancement : liste de l''app (update_plan), prochaine etape' ($pu.Done -eq 2 -and $pu.Total -eq 3 -and $pu.Current -eq 'C')
    Check 'avancement : pas de liste, ou une seule etape -> rien' ($null -eq (ConvertFrom-PlanTail $toolRes) -and (Format-PlanCount ([pscustomobject]@{ Done = 0; Total = 1 })) -eq '')
    $pcd = Join-Path $tmp 'plan-code'; $pid8 = [guid]::NewGuid().ToString()
    $pdir = Join-Path $pcd 'projects\C--x-y'; New-Item -ItemType Directory -Force -Path $pdir | Out-Null
    [IO.File]::WriteAllText((Join-Path $pdir "$pid8.jsonl"), ($prompt + "`n" + $todo + "`n"))
    $ps8 = [pscustomobject]@{ SessionId = $pid8; Cwd = 'C:\x\y'; Status = 'busy' }
    Check 'avancement : retrouve le fichier de la session' ((Format-PlanCount (Get-SessionPlan $pcd $ps8)) -eq '1/3')
    [IO.File]::AppendAllText((Join-Path $pdir "$pid8.jsonl"), ($up + "`n"))
    Check 'avancement : relu quand le fichier change' ((Format-PlanCount (Get-SessionPlan $pcd $ps8)) -eq '2/3')
    $ps9 = [pscustomobject]@{ SessionId = $pid8; Cwd = 'C:\ailleurs'; Status = 'busy' }; $script:PlanCache.Remove($pid8)
    Check 'avancement : dossier de travail deplace -> fichier retrouve quand meme' ((Format-PlanCount (Get-SessionPlan $pcd $ps9)) -eq '2/3')
    # Tests lances par Claude : commande reconnue, resultat lu, textes de fichiers ignores
    $tu = { param($id, $cmd) '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"' + $id + '","name":"Bash","input":{"command":"' + $cmd + '"}}]}}' }
    $tr = { param($id, $txt, $err) '{"type":"user","message":{"role":"user","content":[{"tool_use_id":"' + $id + '","type":"tool_result","content":"' + $txt + '","is_error":' + $err + '}]}}' }
    $t1 = ConvertFrom-TestTail ($prompt + "`n" + (& $tu 'a1' 'cd app && npm test'))
    Check 'tests de Claude : lances, pas encore de resultat' ($t1.Running -and $t1.Id -eq 'a1')
    $t2 = ConvertFrom-TestTail ($prompt + "`n" + (& $tu 'a1' 'pytest -q') + "`n" + (& $tr 'a1' '3 failed, 41 passed in 2.1s' 'true'))
    Check 'tests de Claude : 3 en echec, 41 reussis' (-not $t2.Running -and $t2.Failed -eq 3 -and $t2.Passed -eq 41)
    $t3 = ConvertFrom-TestTail ($prompt + "`n" + (& $tu 'a1' 'powershell -File tests/Test-App.ps1') + "`n" + (& $tr 'a1' '310 reussis, 0 en echec' 'false'))
    Check 'tests de Claude : tout passe (texte francais)' ($t3.Failed -eq 0 -and $t3.Passed -eq 310)
    $t4 = ConvertFrom-TestTail ($prompt + "`n" + (& $tu 'a1' 'go test ./...') + "`n" + (& $tr 'a1' 'FAIL example.com/x' 'true'))
    Check 'tests de Claude : echec sans nombre' ($t4.Failed -eq -1)
    $t5 = ConvertFrom-TestTail ($prompt + "`n" + (& $tu 'a1' "python - <<'EOF'\nrun pytest here\nEOF") + "`n" + (& $tu 'a2' 'git status'))
    Check 'tests de Claude : un texte qui parle de tests n''est pas un lancement' ($null -eq $t5)
    Check 'tests de Claude : ceux d''un tour precedent ignores' ($null -eq (ConvertFrom-TestTail ((& $tu 'a1' 'npm test') + "`n" + $prompt)))
    # Ce que Claude a repondu, ce qu'il demande
    $say = { param($txt) '{"type":"assistant","message":{"content":[{"type":"text","text":"' + $txt + '"}]}}' }
    $askq = '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"On garde **le bleu** ?","header":"Couleur"}]}}]}}'
    $r1 = ConvertFrom-ReplyTail ($prompt + "`n" + (& $say 'Je regarde.') + "`n" + (& $tu 'a1' 'ls') + "`n" + (& $tr 'a1' 'x' 'false') + "`n" + (& $say 'C''est **fini** :\nles 3 fichiers sont à jour.'))
    Check 'reponse de Claude : la derniere, sans mise en forme' ($r1.Last -eq ("C'est fini : les 3 fichiers sont " + [char]0xE0 + ' jour.') -and -not $r1.Ask)
    $r2 = ConvertFrom-ReplyTail ($prompt + "`n" + (& $say 'Une question :') + "`n" + $askq)
    Check 'reponse de Claude : sa question quand il attend' ($r2.Ask -eq 'On garde le bleu ?' -and $r2.Last -eq 'Une question :')
    $r3 = ConvertFrom-ReplyTail ($prompt + "`n" + (& $tu 'b1' 'rm -rf build'))
    Check 'reponse de Claude : outil qu''il veut lancer' ($r3.Ask -like '*Bash*rm -rf build*')
    Check 'reponse de Claude : rien d''un tour precedent' ($null -eq (ConvertFrom-ReplyTail ((& $say 'vieux') + "`n" + $prompt)))
    Check 'reponse de Claude : texte long coupe' ((Get-ShortText ('a' * 300)).Length -eq 140)
    # Rapport
    Write-Log "Essai avec moi@exemple.fr dans $env:USERPROFILE\Documents"
    $rep = Get-ProblemReport @('[ok] tout va bien')
    Check 'rapport : version, etat et journal' ($rep -match [regex]::Escape("v$AppVersion") -and $rep -match 'tout va bien' -and $rep -match 'Essai avec')
    Check 'rapport : sans e-mail ni dossier personnel' ($rep -notmatch 'moi@exemple' -and -not $rep.Contains($env:USERPROFILE) -and $rep -notmatch '@example\.com')
    $rf = Save-ProblemReport 'essai'
    Check 'rapport : garde en fichier' ((Test-Path $rf) -and (Get-Content $rf -Raw) -eq 'essai')
    # A deux (Discord) : code d'invitation, jeton chiffre, messages, envoi et lecture (faux Discord local)
    $tok = 'MTIzNDU2Nzg5MDEyMzQ1Njc4.GAbCdE.' + ('x' * 38)
    $inv = ConvertTo-DuoInvite $tok '111111111111111111' '222222222222222222'
    $back = ConvertFrom-DuoInvite ("  $inv`n")
    Check 'a deux : code d''invitation aller-retour' ($inv.StartsWith('csduo1-') -and $back.Token -eq $tok -and $back.Chat -eq '222222222222222222' -and $back.Reports -eq '111111111111111111')
    Check 'a deux : codes faux refuses' ($null -eq (ConvertFrom-DuoInvite 'csduo1-abc') -and $null -eq (ConvertFrom-DuoInvite (ConvertTo-DuoInvite 'pas un jeton' '1' '2')) -and $null -eq (ConvertFrom-DuoInvite 'bonjour'))
    Set-DuoConfig $back
    $raw = [string]$script:State.settings.duoKey
    Check 'a deux : jeton chiffre pour l''utilisateur Windows' ($raw -and -not $raw.Contains('MTIzNDU2') -and (Get-DuoConfig).Token -eq $tok -and (Get-DuoConfig).Id -match '^[0-9a-f]{12}$')
    $myId = (Get-DuoConfig).Id
    $out = Format-DuoOut 'heart' 'Sam' $myId
    Check 'a deux : message lisible avec sa ligne cs:' ($out -match '\*\*Sam\*\*' -and $out -match "-# cs:heart:$myId$")
    $msgs = ConvertTo-Json -Depth 4 @(
        @{ id = '305'; content = 'Coucou depuis le tel <:chat:123> @everyone'; author = @{ bot = $false; username = 'lea'; global_name = 'Léa' } },
        @{ id = '301'; content = (Format-DuoOut 'hug' 'Léa' 'abcdef123456'); author = @{ bot = $true; username = 'robot' } },
        @{ id = '302'; content = $out; author = @{ bot = $true; username = 'robot' } },
        @{ id = '303'; content = "x`n-# cs:pirate:abcdef123456"; author = @{ bot = $true; username = 'robot' } },
        @{ id = '304'; content = 'message du robot sans ligne'; author = @{ bot = $true; username = 'robot' } })
    $pm = ConvertFrom-DuoMessages $msgs $myId
    Check 'a deux : messages recus (les miens et les inconnus ignores, dans l''ordre)' ($pm.Last -eq '305' -and $pm.Events.Count -eq 2 -and $pm.Events[0].Kind -eq 'hug' -and $pm.Events[0].From -eq 'Léa' -and $pm.Events[1].Kind -eq 'text' -and $pm.Events[1].From -eq 'Léa' -and $pm.Events[1].Text -eq 'Coucou depuis le tel :chat: @everyone')
    Check 'a deux : prenoms et textes nettoyes' ((Get-DuoClean ("a" + [char]7 + "*b*_c_`n<x>") 40) -eq 'a bc x' -and (Get-DuoClean ('z' * 50) 10).Length -eq 10)
    # Creations : seuls des dessins propres passent ; code a partager aller-retour ; cadeau Discord
    $good = '{"name":"Chapeau *x*","slot":"head","shapes":[{"d":"M 12,8 L 32,-18 L 52,8 Z","fill":"#7A4FC0","stroke":"#2A1650","width":1.8},{"d":"M 4,8 A 28,5 0 1 0 60,8 A 28,5 0 1 0 4,8 Z","fill":"#5B3796","stroke":"none","width":9}]}'
    $cr = ConvertFrom-CreationText ("Voici :`n" + $good + "`nfin")
    Check 'creations : dessin de Claude lu et nettoye' ($cr -and $cr.name -eq 'Chapeau x' -and $cr.shapes.Count -eq 2 -and $cr.shapes[1].width -eq 4 -and $cr.id -match '^[0-9a-f]{10}$')
    $badCr = @(foreach ($x in @(
                ($good -replace '"head"', '"../x"'), ($good -replace '#7A4FC0', '{Binding X}'), ($good -replace 'M 12,8 L', 'F1 M 12,8 L'), ($good -replace 'M 12,8', 'M 1e9,8'),
                ($good -replace 'L 52,8 Z', 'L 99999,8 Z'), '{"name":"v","slot":"head","shapes":[]}', '{"name":"v","slot":"head","shapes":[{"d":"M 12,200 L 20,220 Z","fill":"#FFFFFF","stroke":"none","width":1}]}', 'rien', '{"a":', ('{"name":"v","slot":"head","shapes":[' + ((1..31 | ForEach-Object { '{"d":"M 1,1 L 9,9","fill":"none","stroke":"#FFFFFF","width":1}' }) -join ',') + ']}'))) { if ($null -ne (ConvertFrom-CreationText $x)) { $x.Substring(0, [Math]::Min(70, $x.Length)) } })
    Check 'creations : tout le reste est refuse' ($badCr.Count -eq 0) ($badCr -join ' // ')
    $code = ConvertTo-CreationCode $cr; $cr2 = ConvertFrom-CreationCode ("Tiens !`n" + $code.Insert(60, "`r`n") + ' bisous')
    Check 'creations : code a partager aller-retour' ($code -match '^cscos1-[A-Za-z0-9_-]+\.$' -and $cr2.id -eq $cr.id -and $cr2.name -eq $cr.name -and $cr2.by -eq (Get-DuoName) -and $null -eq (ConvertFrom-CreationCode $code.Substring(0, 90)) -and $null -eq (ConvertFrom-CreationCode 'bonjour'))
    $zb = New-Object IO.MemoryStream; $zd = New-Object IO.Compression.DeflateStream($zb, [IO.Compression.CompressionMode]::Compress, $true); $zz = New-Object byte[] 3000000; $zd.Write($zz, 0, $zz.Length); $zd.Dispose()
    Check 'creations : code gonfle refuse' ($null -eq (ConvertFrom-CreationCode ('cscos1-' + [Convert]::ToBase64String($zb.ToArray()).TrimEnd('=').Replace('+', '-').Replace('/', '_') + '.')))
    $okSave = Save-Creation $cr; $script:CreationCache.Clear(); $lst = @(Get-Creations)
    $script:State.settings | Add-Member -Force compAcc "c-$($cr.id)"; $script:State.settings | Add-Member -Force compNeck "c-$($cr.id)"
    [void](New-CompPreview 'chien' '#FF8CC8' $false); $pv = $script:LastPreview
    Check 'creations : gardee, portee au bon endroit seulement' ($okSave -and $lst.Count -eq 1 -and $pv.C_compAcc.Children.Count -eq 2 -and $pv.C_compNeck.Children.Count -eq 0 -and $pv.C_compAcc.Clip -and (Get-CompOpt 'compNeck' 'chien') -eq 'none')
    $tall = ConvertFrom-CreationText ($good -replace '32,-18', '32,-40'); $script:CompDraft = $tall; $script:State.settings.compAcc = "c-$($tall.id)"; Set-CompFace $pv
    $tp = $pv.C_compAcc.Children[0]; $tt = $tp.RenderTransform.TransformBounds($tp.Data.Bounds).Top
    Check 'creations : trop haute = reduite, pas coupee' ($tt -ge -24.5 -and $tt -lt -15) "$tt"
    $script:CompDraft = $null; $script:State.settings.compAcc = "c-$($cr.id)"; Set-CompFace $pv
    $ph = ConvertFrom-CreationText '{"name":"Casque","slot":"head","shapes":[{"d":"M 2,28 C 1,-12 63,-12 62,28","fill":"none","stroke":"#111111","width":4},{"d":"M 2,28 C 1,-12 63,-12 62,28","fill":"none","stroke":"#00E5FF","width":2},{"d":"M 12,-10 Q 32,-20 52,-10","fill":"none","stroke":"#FFFFFF","width":1.2}]}'
    $au = ConvertFrom-CreationText '{"name":"Aureole","slot":"head","shapes":[{"d":"M 20,-14 A 12,3 0 1 0 44,-14 A 12,3 0 1 0 20,-14 Z","fill":"none","stroke":"#FFD700","width":2},{"d":"M 12,8 L 52,8 L 32,2 Z","fill":"#FFFFFF","stroke":"none","width":1}]}'
    Check 'creations : trait flottant retire, aureole gardee' ($ph.shapes.Count -eq 2 -and -not @($ph.shapes | Where-Object { $_.stroke -eq '#FFFFFF' }).Count -and $au.shapes.Count -eq 2) "$(@($ph.shapes).Count)"
    $hc = $pv.C_compAcc.Clip; $pt = { param($x, $y) $hc.FillContains((New-Object Windows.Point($x, $y))) }
    Check 'creations : ecouteurs entiers sur les cotes, visage libre' ((& $pt 1 23) -and (& $pt 1 42) -and (& $pt 63 42) -and (& $pt 32 -10) -and -not (& $pt 24 30) -and -not (& $pt 40 30) -and -not (& $pt 32 41))
    $zipC = Join-Path $tmp 'creations.zip'; Export-Config $zipC; Remove-Creation $cr.id; Set-CompFace $pv
    $gone = $pv.C_compAcc.Children.Count -eq 0 -and (Get-CompOpt 'compAcc' 'chien') -eq 'none'
    [void](Import-Config $zipC); Set-CompFace $pv
    Check 'creations : supprimee = plus portee ; revient avec Ma configuration' ($gone -and $pv.C_compAcc.Children.Count -eq 2)
    foreach ($k in 'compAcc', 'compNeck') { $script:State.settings.PSObject.Properties.Remove($k) }
    $gm = ConvertFrom-DuoMessages (ConvertTo-Json -Depth 4 @(@{ id = '401'; content = "x **Léa** y`n``$code```n-# cs:gift:abcdef123456"; author = @{ bot = $true } }, @{ id = '402'; content = "x **Léa** y`n``cscos1-faux```n-# cs:gift:abcdef123456"; author = @{ bot = $true } })) $myId
    Check 'creations : cadeau recu par Discord, faux cadeau ignore' ($gm.Events.Count -eq 1 -and $gm.Events[0].Kind -eq 'gift' -and $gm.Events[0].From -eq 'Léa' -and $gm.Events[0].Creation.id -eq $cr.id)
    Remove-Creation $cr.id
    # Claude lance sans outil, idee par l'entree et pas sur la ligne de commande (faux Claude)
    $fc = Join-Path $tmp 'faux-claude.cmd'
    [IO.File]::WriteAllText($fc, "@echo off`r`necho %* > `"$tmp\faux-args.txt`"`r`nfindstr `"^`" > `"$tmp\faux-in.txt`"`r`ntype `"$tmp\faux-out.json`"`r`n")
    [IO.File]::WriteAllText((Join-Path $tmp 'faux-out.json'), (ConvertTo-Json @{ type = 'result'; is_error = $false; result = $good } -Compress))
    $fcOld = ${function:Find-ClaudeCli}; function Find-ClaudeCli { $fc }
    try {
        $run = { param($idea) $j = Start-CreationDraw $idea; $sw = [Diagnostics.Stopwatch]::StartNew(); while (-not ($r = Get-CreationResult $j) -and $sw.ElapsedMilliseconds -lt 15000) { Start-Sleep -Milliseconds 50 }; $r }
        $r1 = & $run 'un chapeau & calc.exe "hop"'
        $fa = [IO.File]::ReadAllText((Join-Path $tmp 'faux-args.txt')); $fi = [IO.File]::ReadAllText((Join-Path $tmp 'faux-in.txt'))
        Check 'creations : Claude lance sans aucun outil' ($r1.Creation.id -eq $cr.id -and $fa -match '--tools ""' -and $fa -match '--strict-mcp-config' -and $fa -notmatch 'chapeau' -and $fi -match 'un chapeau & calc') "$fa / $fi"
        [IO.File]::WriteAllText((Join-Path $tmp 'faux-out.json'), '{"type":"result","is_error":true,"result":"Not logged in - Please run /login"}')
        Check 'creations : pas connecte = explique' ((& $run 'x').Error -eq 'create.err.login')
        # Nouveau compte : jamais la couleur d'un autre (2 comptes, le premier retire)
        $ka = $script:State.accounts; $script:State.accounts = @([pscustomobject]@{ id = 'x'; color = $Palette[1] }); $nc = Get-NextColor
        $script:State.accounts = @($Palette | ForEach-Object { [pscustomobject]@{ id = 'x'; color = $_ } }); $nf = Get-NextColor; $script:State.accounts = $ka
        Check 'nouveau compte : couleur pas deja prise' ($nc -eq $Palette[0] -and $nf -in $Palette) "$nc/$nf"
        # Claude Code fourni avec l'app Claude : trouve quelle que soit l'installation, le plus recent
        $bd = Join-Path $tmp 'app-claude'; foreach ($p in '2.1.9', '2.1.20\abc', '2.1.3\def', 'autre') { New-Item -ItemType Directory -Force (Join-Path $bd "claude-code\$p") | Out-Null; [IO.File]::WriteAllText((Join-Path $bd "claude-code\$p\claude.exe"), '') }
        Check 'Claude Code de l''app Claude : trouve, version la plus recente' ((Find-BundledCli @('', $bd)) -like '*\2.1.20\abc\claude.exe' -and $null -eq (Find-BundledCli @((Join-Path $tmp 'absent'))))
        # Connexion sans terminal : faux Claude Code qui "connecte" le compte
        $ld = Join-Path $tmp 'login-code'; $la = [pscustomobject]@{ id = 'alllllll1'; name = "L'amie"; email = 'lea@ex.fr'; color = '#FF8CC8'; codeDir = $ld }
        $lc = Join-Path $tmp 'faux-login.cmd'
        $login = { param($body) [IO.File]::WriteAllText($lc, "@echo off`r`necho %* > `"$tmp\login-args.txt`"`r`n$body"); $j = Start-CodeLogin $la $lc; $sw = [Diagnostics.Stopwatch]::StartNew(); while (-not ($r = Get-CodeLoginResult $j) -and $sw.ElapsedMilliseconds -lt 20000) { Start-Sleep -Milliseconds 100 }; $r }
        $r0 = Test-CodeReady $la; $r1 = & $login ''
        $mail = { param($m) "echo {} > `"%CLAUDE_CONFIG_DIR%\.credentials.json`"`r`necho {`"oauthAccount`":{`"emailAddress`":`"$m`"}} > `"%CLAUDE_CONFIG_DIR%\.claude.json`"`r`n" }
        $r2 = & $login (& $mail 'lea@ex.fr'); $r3 = Test-CodeReady $la; Start-Sleep -Milliseconds 50; $r4 = & $login (& $mail 'autre@ex.fr')
        Set-CodeLoggedOut $la; $r5 = Test-CodeReady $la
        Check 'connexion a Claude Code : sans dossier a choisir, bon compte verifie' (-not $r0 -and $r1 -eq 'fail' -and $r2 -eq 'ok' -and $r3 -and $r4 -eq 'other' -and -not $r5 -and [IO.File]::ReadAllText((Join-Path $tmp 'login-args.txt')) -match '^auth login --email lea@ex\.fr') "$r0/$r1/$r2/$r3/$r4/$r5"
        Remove-Item $QuotaAskFile -Force -ErrorAction SilentlyContinue
        # Quota demande a Claude Code (/usage)
        $un = [datetime]'2026-12-07 18:05'
        $ut = "You are currently using your subscription`n`nCurrent session: 35% used $([char]0xB7) resets Dec 7, 8:19pm (Europe/Paris)`nCurrent week (all models): 68% used $([char]0xB7) resets Dec 10, 2pm (Europe/Paris)`nCurrent week (Opus): 99% used"
        $uo = ConvertFrom-UsageText $ut $un
        Check 'quota demande : reponse lue' ($uo.fh -eq 35 -and $uo.sd -eq 68 -and (ConvertFrom-ResetTime $uo.fhReset) -eq [datetime]'2026-12-07 20:19' -and (ConvertFrom-ResetTime $uo.sdReset) -eq [datetime]'2026-12-10 14:00')
        Check 'quota demande : changement d''annee, heure seule, texte inconnu' ((ConvertFrom-UsageReset 'Jan 2, 1:59pm' ([datetime]'2026-12-30')) -eq [datetime]'2027-01-02 13:59' -and (ConvertFrom-UsageReset '1am' $un) -eq [datetime]'2026-12-08 01:00' -and $null -eq (ConvertFrom-UsageReset 'bientot' $un) -and $null -eq (ConvertFrom-UsageText 'rien du tout' $un) -and (ConvertFrom-UsageText 'Current session: 0% used' $un).fh -eq 0)
        $qd = Join-Path $tmp 'quota-code'; New-Item -ItemType Directory -Force $qd | Out-Null; [IO.File]::WriteAllText((Join-Path $qd '.credentials.json'), '{}')
        $keep = $script:State.accounts, $script:State.desktopActive, $script:State.codeActive
        $script:State.accounts = @([pscustomobject]@{ id = 'aqqqqqqq1'; name = 'Q'; email = ''; color = '#FF8CC8'; codeDir = $qd }); $script:State.codeActive = 'aqqqqqqq1'; $script:State.desktopActive = 'aqqqqqqq1'
        $ask = { param($reply) [IO.File]::WriteAllText((Join-Path $tmp 'faux-out.json'), (ConvertTo-Json $reply -Compress)); $script:QuotaAsked.Clear(); $r = Update-QuotaAsk; if ($r -ne 'start') { return $r }; $sw = [Diagnostics.Stopwatch]::StartNew(); do { Start-Sleep -Milliseconds 50; $r = Update-QuotaAsk } while ($r -eq 'wait' -and $sw.ElapsedMilliseconds -lt 15000); $r }
        try {
            $txt = "Current session: 41% used`nCurrent week (all models): 12% used"
            $script:State.settings | Add-Member -Force quotaAsk $false
            $q0 = & $ask @{ result = $txt; is_error = $false; total_cost_usd = 0; duration_api_ms = 0 }
            $script:State.settings.quotaAsk = $true
            $q1 = & $ask @{ result = "Estimated cost:        `$0.0000`nTotal duration (API):  0s"; is_error = $false; total_cost_usd = 0; duration_api_ms = 0 }
            $q2 = & $ask @{ result = $txt; is_error = $false; total_cost_usd = 0; duration_api_ms = 0 }
            Check 'quota demande : coupe = rien ; pas connecte = plus demande' ($q0 -eq '' -and $q1 -eq 'login' -and $q2 -eq '') "$q0/$q1/$q2"
            (Get-Item (Join-Path $qd '.credentials.json')).LastWriteTimeUtc = [datetime]::UtcNow.AddMinutes(1)
            $q3 = & $ask @{ result = $txt; is_error = $false; total_cost_usd = 0; duration_api_ms = 0 }; $aq = Get-AccountQuota $script:State.accounts[0]
            $q4 = & $ask @{ result = $txt }
            Check 'quota demande : reconnecte = actualise, puis au repos' ($q3 -eq 'ok' -and $aq.FiveHour -eq 41 -and $aq.Week -eq 12 -and $q4 -eq '' -and (Test-QuotaLogin $script:State.accounts[0])) "$q3/$q4/$($aq.FiveHour)"
            Remove-Item (Get-TermUsageFile $script:State.accounts[0])
            $q5 = & $ask @{ result = $txt; is_error = $false; total_cost_usd = 0.03; duration_api_ms = 900 }; $q6 = & $ask @{ result = $txt }
            Check 'quota demande : reponse payante = version plus jamais sollicitee' ($q5 -eq 'bad' -and $q6 -eq '') "$q5/$q6"
        } finally { $script:State.accounts, $script:State.desktopActive, $script:State.codeActive = $keep; $script:State.settings.PSObject.Properties.Remove('quotaAsk'); Remove-Item $QuotaAskFile -Force -ErrorAction SilentlyContinue }
    } finally { ${function:Find-ClaudeCli} = $fcOld }
    # Faux Discord : repond aux lectures, garde les envois
    $fake = [hashtable]::Synchronized(@{ Posts = (New-Object Collections.ArrayList); Auth = '' })
    # Port au hasard, un autre s'il est deja pris (arrive sur la CI)
    for ($try = 0; $try -lt 10; $try++) {
        $port = Get-Random -Minimum 40000 -Maximum 50000
        $hl = New-Object Net.HttpListener; $hl.Prefixes.Add("http://localhost:$port/")
        try { $hl.Start(); break } catch { $hl.Close(); if ($try -eq 9) { throw } }
    }
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open(); $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript({ param($hl, $fake)
        while ($hl.IsListening) {
            try { $cx = $hl.GetContext() } catch { break }
            $rq = $cx.Request; $path = $rq.Url.PathAndQuery; $fake.Auth = $rq.Headers['Authorization']; $code = 200
            if ($rq.HttpMethod -eq 'POST') { $sr = New-Object IO.StreamReader($rq.InputStream); [void]$fake.Posts.Add(@{ Path = $path; Type = $rq.ContentType; Body = $sr.ReadToEnd() }); $body = '{"id":"900"}' }
            elseif ($path -match 'limit=1$') { $body = '[{"id":"100","content":"ancien","author":{"bot":false,"username":"x"}}]' }
            elseif ($path -match 'after=100') { $body = '[{"id":"101","content":"❤️ **Léa** t''envoie un cœur\n-# cs:heart:abcdef123456","author":{"bot":true,"username":"r"}}]' }
            elseif ($path -match 'messages') { $body = '[]' }
            elseif ($path -match '/channels/222222222222222222$') { $body = '{"id":"222222222222222222","name":"a-deux"}' }
            else { $code = 404; $body = '{"message":"Unknown Channel"}' }
            $b = [Text.Encoding]::UTF8.GetBytes($body); $cx.Response.StatusCode = $code; $cx.Response.ContentType = 'application/json'
            $cx.Response.OutputStream.Write($b, 0, $b.Length); $cx.Response.Close()
        }
    }).AddArgument($hl).AddArgument($fake)
    $hlAr = $ps.BeginInvoke()
    try {
        $script:DuoApi = "http://localhost:$port"
        $tl = Test-DuoLink
        Check 'a deux : test du salon' ($tl.Ok -and $tl.Text -match 'a-deux' -and $fake.Auth -eq "Bot $tok")
        $script:DuoSeen = @(); function Invoke-DuoEvent($e) { $script:DuoSeen += $e }
        $script:Duo.NextPoll = [datetime]::MinValue; Update-Duo; $sw = [Diagnostics.Stopwatch]::StartNew(); while ($script:Duo.Task -and $sw.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 40; Update-Duo }
        Check 'a deux : premiere lecture sans rejouer l''historique' ([string](Get-Setting 'duoLast' '') -ne '' -and -not @($script:DuoSeen).Count)
        [void](Sync-State); $script:State.settings.duoLast = '100'; Save-State
        $script:Duo.NextPoll = [datetime]::MinValue; Update-Duo; $sw = [Diagnostics.Stopwatch]::StartNew(); while ($script:Duo.Task -and $sw.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 40; Update-Duo }
        Check 'a deux : coucou de l''autre recu' (@($script:DuoSeen).Count -eq 1 -and $script:DuoSeen[0].Kind -eq 'heart' -and $script:DuoSeen[0].From -eq 'Léa' -and (Get-Setting 'duoLast' '') -eq '101')
        Send-DuoKind 'coffee'; $sw = [Diagnostics.Stopwatch]::StartNew(); while ($script:Duo.Sends.Count -and $sw.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 40; Update-Duo }
        $p1 = @($fake.Posts)[-1]
        Check 'a deux : coucou envoye, sans mention possible' ($p1.Path -eq '/channels/222222222222222222/messages' -and $p1.Body -match 'cs:coffee:' -and $p1.Body -match '"allowed_mentions":\{"parse":\[\]\}')
        $rr = Send-DuoReport 'Ca plante' "rapport complet`r`nligne 2"
        $p2 = @($fake.Posts)[-1]
        Check 'a deux : rapport envoye avec fichier joint' ($rr.Ok -and $p2.Path -eq '/channels/111111111111111111/messages' -and $p2.Type -match 'multipart/form-data' -and $p2.Body -match 'filename=rapport-\d{8}-\d{6}\.txt' -and $p2.Body -match 'ligne 2' -and $p2.Body -match 'Ca plante')
        [void](Sync-State); $script:State.settings.duoChat = '333333333333333333'; Save-State
        Check 'a deux : salon introuvable explique' ((Test-DuoLink).Text -eq (T 'duo.test.404'))
    } finally { $hl.Stop(); $hl.Close(); $ps.Dispose(); $rs.Dispose(); $script:DuoApi = 'https://discord.com/api/v10' }
    Set-DuoConfig $null
    Check 'a deux : deconnecte' ($null -eq (Get-DuoConfig) -and -not [string]$script:State.settings.duoKey)
    # Sons : petits fichiers WAV fabriques
    $wav = New-ToneWav $CompSoundNotes.duo
    $wb = $wav.ToArray()
    Check 'sons : WAV valable' ([Text.Encoding]::ASCII.GetString($wb, 0, 4) -eq 'RIFF' -and [BitConverter]::ToInt32($wb, 4) -eq $wb.Length - 8 -and $wb.Length -gt 10000 -and $wb.Length -lt 40000)
    Check 'contexte : inactivite et micro lisibles' ((Get-IdleSeconds) -ge 0 -and ((Test-MicInUse) -is [bool]))
    # Forme des fichiers de Claude : un changement est remarque, puis oublie quand tout redevient normal
    $fcd = Join-Path $tmp 'format-code'; New-Item -ItemType Directory -Force -Path (Join-Path $fcd 'sessions') | Out-Null
    $script:FormatSeen = @{}
    # Session juste ouverte, ou reprise (vieille conversation) : pas encore d'etat, rien d'anormal
    $fid = [string][guid]::NewGuid(); $fms = [DateTimeOffset]::UtcNow.AddMinutes(-10).ToUnixTimeMilliseconds()
    [IO.File]::WriteAllText((Join-Path $fcd "sessions\$PID.json"), ('{"pid":' + $PID + ',"sessionId":"' + $fid + '","cwd":"C:/mon proj","startedAt":' + $fms + '}'))
    [void](Get-CodeSessions $fcd); $fmtNew = @(Get-FormatIssues).Count
    $fpd = Join-Path $fcd 'projects\C--mon-proj'; New-Item -ItemType Directory -Force -Path $fpd | Out-Null
    $fcv = Join-Path $fpd "$fid.jsonl"; [IO.File]::WriteAllText($fcv, '{}'); [IO.File]::SetLastWriteTime($fcv, (Get-Date).AddDays(-1))
    [void](Get-CodeSessions $fcd)
    Check 'format : session ouverte ou reprise sans etat, pas d''alerte' ($fmtNew -eq 0 -and @(Get-FormatIssues).Count -eq 0)
    # La meme a travaille et n'a toujours pas d'etat : la, Claude Code a change
    [IO.File]::SetLastWriteTime($fcv, (Get-Date))
    [void](Get-CodeSessions $fcd)
    Check 'format : session qui a travaille sans etat remarquee' ((Get-FormatIssues) -contains 'sessions')
    $script:FormatSeen = @{}
    [IO.File]::WriteAllText((Join-Path $fcd "sessions\$PID.json"), ('{"pid":' + $PID + ',"sessionId":"' + [guid]::NewGuid() + '","status":"thinking"}'))
    [void](Get-CodeSessions $fcd)
    $fmtBad = (Get-FormatIssues) -contains 'sessions' -and -not ((Get-FormatIssues 60) -contains 'sessions')
    [IO.File]::WriteAllText((Join-Path $fcd "sessions\$PID.json"), ('{"pid":' + $PID + ',"sessionId":"' + [guid]::NewGuid() + '","status":"busy"}'))
    [void](Get-CodeSessions $fcd)
    Check 'format : etat de session inconnu remarque (apres un delai), puis oublie' ($fmtBad -and -not ((Get-FormatIssues) -contains 'sessions'))
    $script:FormatSeen = @{}
    # Erreurs du journal comptees sur 7 jours
    $oldLog = $LogFile; $LogFile = Join-Path $tmp 'journal-essai.log'
    [IO.File]::WriteAllLines($LogFile, @(((Get-Date).AddDays(-9).ToString('yyyy-MM-dd HH:mm:ss') + '  ERREUR vieille'), ((Get-Date).AddHours(-2).ToString('yyyy-MM-dd HH:mm:ss') + '  Bascule ok'), ((Get-Date).AddHours(-1).ToString('yyyy-MM-dd HH:mm:ss') + '  ERREUR bascule : acces refuse')))
    $le = Get-LogErrors 7
    Check 'journal : erreurs des 7 derniers jours seulement, la derniere citee' ($le.Count -eq 1 -and $le.Last -eq 'ERREUR bascule : acces refuse')
    [IO.File]::AppendAllText($LogFile, ((Get-Date).AddMinutes(-30).ToString('yyyy-MM-dd HH:mm:ss') + "  Mise a jour : v1.0.0 -> v1.1.0 (ancienne version : x)`r`n"))
    $le2 = Get-LogErrors 7
    [IO.File]::AppendAllText($LogFile, ((Get-Date).AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss') + "  ERREUR rattrapee (icone) : x`r`n"))
    $le3 = Get-LogErrors 7
    Check 'journal : erreurs d''avant la derniere mise a jour oubliees' ($le2.Count -eq 0 -and $le3.Count -eq 1 -and $le3.Last -like '*rattrapee*')
    $LogFile = $oldLog
    # Recherche dans Reprendre
    $cvq = [pscustomobject]@{ Title = 'Refonte du Menu'; Cwd = 'C:\proj\site-web' }
    Check 'recherche : chaque mot, titre ou dossier, sans casse' ((Test-ConversationMatch $cvq 'menu SITE') -and -not (Test-ConversationMatch $cvq 'menu zz') -and (Test-ConversationMatch $cvq '  '))
    # Lecture en arriere-plan : memes comptes que la lecture directe
    $script:BgOff = $false
    Start-BgRead; $bgd = Receive-BgRead -Wait
    Check 'lecture en fond : sessions et quota de chaque compte' ($bgd -and -not $script:BgOff -and @($bgd.Quota.Keys).Count -ge 0 -and ((@($bgd.Sess.Keys | Sort-Object) -join ',') -eq (@((Get-AllCodeSessions).Keys | Sort-Object) -join ',')))
    # Ma configuration : sauvegarde puis restauration (par e-mail), fichier etranger refuse
    $cfgAcc = @($script:State.accounts)[0]
    if ($cfgAcc) {
        $cfgZip = Join-Path $tmp 'conf.zip'
        $cfgAcc | Add-Member email 'conf@test.example' -Force; $cfgAcc.color = '#AA1122'; Save-State
        Export-Config $cfgZip
        $cfgAcc = @($script:State.accounts)[0]; $cfgAcc.color = '#000000'; Save-State
        $cfgR = Import-Config $cfgZip; [void](Sync-State)
        Check 'configuration : couleur du compte restauree' ($cfgR.Updated -ge 1 -and @($script:State.accounts)[0].color -eq '#AA1122')
    }
    # Configuration piegee : rien ne sort de son dossier, rien d'autre que des reglages connus et bien formes
    if ($cfgAcc) {
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        $evil = Join-Path $tmp 'piege.zip'; Remove-Item $evil -ErrorAction SilentlyContinue
        $zw = [IO.Compression.ZipFile]::Open($evil, 'Create')
        $put = { param($n, $txt) $e = $zw.CreateEntry($n); $sw = New-Object IO.StreamWriter($e.Open()); $sw.Write($txt); $sw.Dispose() }
        & $put 'configuration.json' (@{ app = 'ClaudeSwitch'; settings = @{ updateBranch = 'piege'; theme = 'x"; calc'; bubble = 'oui'; imgZoom = 99999; notifyQuota = $false; hotkey = @{ mods = 'a'; vk = 1; label = 'x' } }; accounts = @(@{ email = 'conf@test.example'; name = "Nom`r`nfaux"; color = 'red; x'; avatar = 'avatars/a.ps1' }) } | ConvertTo-Json -Depth 5)
        & $put 'fond./../../evade.png' 'x'
        & $put 'avatars/a.ps1' 'Write-Host pirate'
        $zw.Dispose()
        [void](Sync-State); $before = @($script:State.accounts)[0]
        $bName = $before.name; $bColor = $before.color; $bAvatar = [string]$before.avatar
        [void](Import-Config $evil); [void](Sync-State)
        $after = @($script:State.accounts)[0]
        Check 'configuration piegee : aucun fichier ecrit hors du dossier' (-not (Test-Path (Join-Path $tmp 'evade.png')) -and -not (Test-Path (Join-Path (Split-Path $Root) 'evade.png')) -and -not @(Get-ChildItem $Root -Filter 'fond.*' -File -ErrorAction SilentlyContinue).Count)
        Check 'configuration piegee : reglages inconnus ou mal formes ignores' ([string](Get-Setting 'updateBranch' 'main') -ne 'piege' -and [string](Get-Setting 'theme' 'prune') -ne 'x"; calc' -and (Get-Setting 'bubble' $false) -isnot [string] -and [double](Get-Setting 'imgZoom' 100) -ne 99999 -and (Get-Setting 'notifyQuota' $true) -eq $false -and -not (Get-Setting 'hotkey' $null))
        Check 'configuration piegee : nom, couleur et image refuses' ($after.name -eq $bName -and $after.color -eq $bColor -and [string]$after.avatar -eq $bAvatar -and -not @(Get-ChildItem $AvatarRoot -Filter '*.ps1' -ErrorAction SilentlyContinue).Count)
    }
    Set-Content (Join-Path $tmp 'faux.zip') 'x'
    Check 'configuration : fichier etranger refuse' ([bool](Throws { Import-Config (Join-Path $tmp 'faux.zip') }))
    Check 'reprendre : compte sans conversation -> liste vide' (@(Get-AccountConversations ([pscustomobject]@{ id = 'nv'; codeDir = (Join-Path $tmp 'nulle-part') })).Count -eq 0)
    $ta = [pscustomobject]@{ id = 'z' }
    foreach ($dd in 'C:\1', 'C:\2', 'C:\3', 'C:\4', 'C:\5', 'C:\6', 'C:\3') { Add-TerminalDir $ta $dd }
    Check 'terminal : 5 derniers dossiers, le plus recent d''abord, sans doublon' ((@($ta.termDirs) -join ',') -eq 'C:\3,C:\6,C:\5,C:\4,C:\2')
    Check 'textes des etats traduits' (-not @($SessionStates + 'open' | Where-Object { (T "status.$_") -eq "status.$_" }).Count)
    Check 'textes des lieux traduits' (-not @('app', 'term', 'vscode' | Where-Object { (T "status.where.$_") -eq "status.where.$_" }).Count)
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'busy'; cwd = 'C:\x\y'; entrypoint = 'claude-vscode' }
    Check 'lieu : VS Code' (@(Get-CodeSessions $sd)[0].Where -eq 'vscode')
    Write-Sess "$PID.json" @{ pid = $PID; procStart = $myFt; status = 'busy'; cwd = 'C:\x\y'; entrypoint = 'cli' }
    Check 'lieu : terminal' (@(Get-CodeSessions $sd)[0].Where -eq 'term')
    $t0 = Get-Date
    $cs = @(Get-CardSessions @(
        [pscustomobject]@{ Name = 'b1'; Status = 'busy'; Since = $t0 }, [pscustomobject]@{ Name = 'o1'; Status = 'open'; Since = $t0 },
        [pscustomobject]@{ Name = 'd1'; Status = 'done'; Since = $t0.AddMinutes(-5) }, [pscustomobject]@{ Name = 'd2'; Status = 'done'; Since = $t0 },
        [pscustomobject]@{ Name = 'w1'; Status = 'waiting'; Since = $t0.AddHours(-1) }, $null))
    Check 'carte : attend, puis termine (recent d''abord), puis en cours ; ouvertes cachees' ((($cs | ForEach-Object Name) -join ',') -eq 'w1,d2,d1,b1')

    Write-Host 'Quota de chaque compte'
    $qRoot = Join-Path $tmp 'quota'; $qLive = Join-Path $qRoot 'live'; $qCode = Join-Path $qRoot 'code'
    New-Item -ItemType Directory -Force -Path $qLive, $qCode, (Join-Path $DeskStash 'qb2') | Out-Null
    $qa = [pscustomobject]@{ id = 'qa1'; codeDir = $qCode }
    $qb = [pscustomobject]@{ id = 'qb2'; codeDir = (Join-Path $qRoot 'vide') }
    $keepAct = $script:State.desktopActive; $keepDir = $script:State.dataDir
    $script:State.desktopActive = 'qa1'; $script:State.dataDir = $qLive
    $nowQ = Get-Date; $msQ = { param($min) [DateTimeOffset]::new($nowQ.AddMinutes(-$min)).ToUnixTimeMilliseconds() }
    $hist = { param($dir, $samples, $ver = 2) [IO.File]::WriteAllText((Join-Path $dir 'plan-usage-history.json'), (@{ version = $ver; samples = $samples } | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false))) }
    & $hist $qLive @(@{ t = (& $msQ 30); org = 'aaaaaaaa-0000-0000-0000-000000000001'; u = @{ fh = 10; sd = 20 } }, @{ t = (& $msQ 10); org = 'bbbbbbbb-0000-0000-0000-000000000002'; u = @{ fh = 50; sd = 60 } })
    Set-Content (Join-Path $qCode '.claude.json') '{ "numStartups": 3, "oauthAccount": { "emailAddress": "x@example.com", "organizationUuid": "aaaaaaaa-0000-0000-0000-000000000001" } }'
    $qr = Get-AccountQuota $qa $nowQ
    Check 'quota : releves de l''organisation du compte seulement' ($qr -and $qr.FiveHour -eq 10 -and $qr.Week -eq 20)
    Remove-Item (Join-Path $qCode '.claude.json')
    $qr = Get-AccountQuota $qa $nowQ
    Check 'quota : organisation inconnue -> dernier releve' ($qr.FiveHour -eq 50 -and $qr.Week -eq 60)
    & $hist (Join-Path $DeskStash 'qb2') @(@{ t = (& $msQ 360); org = 'o'; u = @{ fh = 80; sd = 91.6 } })
    $qr = Get-AccountQuota $qb $nowQ
    Check 'quota : compte range (inactif) lu dans son dossier' ($qr -and $qr.Week -eq 92)
    Check 'quota : releve de plus de 5 h -> plus de chiffre 5 h' ($null -eq $qr.FiveHour)
    & $hist (Join-Path $DeskStash 'qb2') @(@{ t = (& $msQ (8 * 1440)); org = 'o'; u = @{ fh = 80; sd = 90 } })
    Check 'quota : releve de plus de 7 jours -> rien' ($null -eq (Get-AccountQuota $qb $nowQ))
    & $hist $qLive @(@{ t = (& $msQ 5); org = 'o'; u = @{ fh = 1; sd = 2 } }) 3
    Check 'quota : format inconnu -> rien' ($null -eq (Get-AccountQuota $qa $nowQ))
    & $hist $qLive @(@{ t = (& $msQ 5); org = 'o'; u = @{ fh = 1; sd = 2 } })
    [void](Get-AccountQuota $qa $nowQ)
    Set-Content (Join-Path $qLive 'plan-usage-history.json') '{ "version": 2, "samples": [ { "t": 1'
    $qr = Get-AccountQuota $qa $nowQ
    Check 'quota : fichier en cours d''ecriture -> derniere lecture gardee' ($qr.FiveHour -eq 1 -and $qr.Week -eq 2)
    Remove-Item (Join-Path $qLive 'plan-usage-history.json')
    Check 'quota : pas de fichier -> rien' ($null -eq (Get-AccountQuota $qa $nowQ))
    # Heure de remise a zero deduite des releves de Desktop : debut de la serie en cours + 5 h
    & $hist $qLive @(@{ t = (& $msQ 400); org = 'o'; u = @{ fh = 60; sd = 10 } }, @{ t = (& $msQ 120); org = 'o'; u = @{ fh = 5; sd = 12 } }, @{ t = (& $msQ 30); org = 'o'; u = @{ fh = 40; sd = 15 } })
    $qr = Get-AccountQuota $qa $nowQ
    Check 'quota : remise a zero deduite (premier releve de la fenetre + 5 h, arrondi aux 10 min), notee estimee' ($qr.FiveHour -eq 40 -and $qr.FiveHourEstimated -and ($nowQ.AddMinutes(-120).AddHours(5) - $qr.FiveHourReset).TotalMinutes -ge 0 -and ($nowQ.AddMinutes(-120).AddHours(5) - $qr.FiveHourReset).TotalMinutes -lt 10 -and $qr.FiveHourReset.Minute % 10 -eq 0)
    Check 'quota : remise a zero, aucune heure passee -> chiffre encore valable' ($null -eq $qr.FiveHourBack)
    $qr = Get-AccountQuota $qa $nowQ.AddHours(3.5)
    Check 'quota : heure passee -> "revenu", plus de chiffre 5 h' ($null -eq $qr.FiveHour -and $qr.FiveHourBack -and [Math]::Abs(($qr.FiveHourBack - $nowQ.AddMinutes(-120).AddHours(5)).TotalMinutes) -lt 10 -and $qr.Week -eq 15)
    Check 'quota : "revenu" oublie 5 h apres' ($null -eq (Get-AccountQuota $qa $nowQ.AddHours(9)).FiveHourBack)
    Check 'quota : "il y a"' ((Format-Ago $nowQ.AddMinutes(-5) $nowQ) -eq (T 'unit.min' 5) -and (Format-Ago $nowQ.AddMinutes(-190) $nowQ) -eq (T 'unit.h' 3) -and (Format-Ago $nowQ.AddDays(-3) $nowQ) -eq (T 'unit.d' 3) -and (Format-Ago $nowQ $nowQ) -eq (T 'unit.min' 1))
    $script:State.desktopActive = $keepAct; $script:State.dataDir = $keepDir
    Remove-Item (Join-Path $DeskStash 'qb2'), $qRoot -Recurse -Force -ErrorAction SilentlyContinue

    Write-Host 'Alertes de quota et compte qui a le plus de marge'
    $n0 = Get-Date
    $qs = @{ $A.id = [pscustomobject]@{ FiveHour = 50; Week = 20; FiveHourReset = $n0.AddHours(1); WeekReset = $null }; $B.id = [pscustomobject]@{ FiveHour = 10; Week = 30; FiveHourReset = $null; WeekReset = $null } }
    $g0 = Get-QuotaAlerts $null $qs $n0
    Check 'quota : premier passage, on note seulement' (@($g0.Alerts).Count -eq 0)
    $qs[$A.id] = [pscustomobject]@{ FiveHour = 93; Week = 20; FiveHourReset = $n0.AddHours(1); WeekReset = $null }
    $g1 = Get-QuotaAlerts $g0.State $qs $n0
    Check 'quota : alerte a 90 % de la fenetre 5 h' (@($g1.Alerts).Count -eq 1 -and $g1.Alerts[0].Kind -eq 'high' -and $g1.Alerts[0].Window -eq 'fh' -and $g1.Alerts[0].Pct -eq 93 -and $g1.Alerts[0].Account.id -eq $A.id)
    $qtx = Get-QuotaAlertText $g1.Alerts[0] $qs
    Check 'quota : texte court, heure de retour et compte qui a de la marge' ($qtx.Title -eq '93 % du quota 5 h utilisé' -and $qtx.Body -like 'Revient à *· Plus de marge : Bob') ("$($qtx.Title) / $($qtx.Body)")
    $qxOk = $true; try { $qdoc = [xml](New-QuotaToastXml $g1.Alerts[0] $qs) } catch { $qxOk = $false }
    Check 'quota : notification valide, compte en petit' ($qxOk -and $qdoc.toast.visual.binding.text[-1].'#text' -eq 'Alice' -and $qdoc.toast.launch -eq 'claudeswitch:open')
    $g2 = Get-QuotaAlerts $g1.State $qs $n0.AddMinutes(1)
    Check 'quota : une seule alerte tant que ca dure' (@($g2.Alerts).Count -eq 0)
    $qs.Remove($A.id)
    $g3 = Get-QuotaAlerts $g2.State $qs $n0.AddMinutes(30)
    Check 'quota : pas de retour annonce avant l''heure' (@($g3.Alerts).Count -eq 0 -and $g3.State[$A.id].High)
    $g4 = Get-QuotaAlerts $g3.State $qs $n0.AddHours(2)
    Check 'quota : retour annonce apres la remise a zero' (@($g4.Alerts).Count -eq 1 -and $g4.Alerts[0].Kind -eq 'back' -and -not $g4.State[$A.id].High)
    $qs[$A.id] = [pscustomobject]@{ FiveHour = 5; Week = 95; FiveHourReset = $null; WeekReset = $null }
    Check 'quota : semaine a 90 % -> alerte semaine' (@((Get-QuotaAlerts $g4.State $qs $n0).Alerts | Where-Object { $_.Window -eq 'week' }).Count -eq 1)
    # Cas vecu : 100 % a 22:14, reset deduit 23:38 alors que Desktop dit 0 % a 23:30 -> revenu tout de suite
    $nq = Get-Date '2026-12-04T23:00:00'
    $qs2 = @{ $A.id = [pscustomobject]@{ FiveHour = 100; Week = 17; FiveHourReset = $nq.AddMinutes(38); WeekReset = $null; At = $nq.AddMinutes(-46) } }
    $h0 = Get-QuotaAlerts $null $qs2 $nq
    $qs2[$A.id] = [pscustomobject]@{ FiveHour = 0; Week = 17; FiveHourReset = $null; WeekReset = $null; At = $nq.AddMinutes(30) }
    $h1 = Get-QuotaAlerts $h0.State $qs2 $nq.AddMinutes(31)
    Check 'quota : nouveau releve sous la limite = "revenu" sans attendre l''heure deduite' (@($h1.Alerts).Count -eq 1 -and $h1.Alerts[0].Kind -eq 'back')
    $ms = { param($d) [double]([DateTimeOffset]$d).ToUnixTimeMilliseconds() }
    $smp = @([pscustomobject]@{ t = (& $ms (Get-Date '2026-12-04T18:23:42')); u = [pscustomobject]@{ fh = 0 } }, [pscustomobject]@{ t = (& $ms (Get-Date '2026-12-04T18:38:38')); u = [pscustomobject]@{ fh = 2 } })
    Check 'quota : debut de fenetre entre le dernier 0 % et le premier releve, arrondi aux 10 min' ((Get-FiveHourStart $smp) -eq (Get-Date '2026-12-04T18:30:00'))
    $now5 = Get-Date '2026-12-04T15:00:00'
    $smp = @(@(-50, 40), @(-30, 50), @(-5, 62) | ForEach-Object { [pscustomobject]@{ t = (& $ms $now5.AddMinutes($_[0])); u = [pscustomobject]@{ fh = $_[1] } } })
    $eta = Get-FiveHourEta $smp $now5.AddHours(3) $now5
    Check 'quota : prevision "plein vers" au rythme de la derniere heure' ($eta -and [Math]::Abs(($eta - $now5.AddMinutes(-5).AddMinutes(38 / (22 / 45.0))).TotalMinutes) -lt 1) ("$eta")
    Check 'quota : pas de prevision si la remise a zero arrive avant' ($null -eq (Get-FiveHourEta $smp $now5.AddMinutes(30) $now5))
    Check 'theme clair : fond clair, texte fonce, couleur fixe gardee' ((Convert-ThemeHex '#1A1622' 'clair') -match '^#[C-F]' -and (Convert-ThemeHex '#F2EEF8' 'clair') -match '^#[0-3]' -and (Convert-ThemeHex '#FFFFFF' 'clair') -eq '#FFFFFF')
    $uxOk = $true; try { $udoc = [xml](New-UpdateToastXml '9.9.9' 'Mise à jour conseillée · 2 nouveautés') } catch { $uxOk = $false }
    Check 'mise a jour : notification valide, bouton qui ouvre et installe' ($uxOk -and $udoc.toast.actions.action.arguments -eq 'claudeswitch:update')
    Check 'plus de marge : le compte le moins charge, sous la limite' ((Get-BestAccount $qs).id -eq $B.id -and $null -eq (Get-BestAccount $qs $B.id))
    Check 'menu : quota court' ((Format-QuotaShort ([pscustomobject]@{ FiveHour = 72; Week = 10 })) -eq '5 h 72 % · semaine 10 %' -and (Format-QuotaShort $null) -eq '')

    Write-Host 'Reglages Claude Code recopies depuis un compte principal'
    $mDir = Join-Path $tmp 'maitre'; $sDir = Join-Path $tmp 'second'
    New-Item -ItemType Directory -Force -Path $mDir, $sDir | Out-Null
    $keepA = $A.codeDir; $keepB = $B.codeDir
    (Get-Acc $A.id).codeDir = $mDir; (Get-Acc $B.id).codeDir = $sDir
    Set-Content (Join-Path $mDir 'CLAUDE.md') 'consignes principales'
    Set-Content (Join-Path $sDir 'CLAUDE.md') 'anciennes'
    (Get-Item (Join-Path $sDir 'CLAUDE.md')).LastWriteTime = (Get-Date).AddHours(-1)
    $script:State.settings | Add-Member -NotePropertyName settingsMaster -NotePropertyValue '' -Force
    Check 'partage : aucun compte principal -> rien' ((Sync-SharedSettings) -eq 0)
    $script:State.settings.settingsMaster = $A.id
    $nCopied = Sync-SharedSettings
    Check 'partage : fichier du principal recopie' ($nCopied -ge 1 -and (Get-Content (Join-Path $sDir 'CLAUDE.md') -Raw).Trim() -eq 'consignes principales')
    $bakS = @(Get-ChildItem $BackupRoot -Directory -Filter "reglages-$($B.id)-*")
    Check 'partage : ancien fichier gardé dans les sauvegardes' ($bakS.Count -eq 1 -and (Get-Content (Join-Path $bakS[0].FullName 'CLAUDE.md') -Raw).Trim() -eq 'anciennes')
    Check 'partage : deuxieme passage sans effet' ((Sync-SharedSettings) -eq 0)
    Set-Content (Join-Path $sDir 'CLAUDE.md') 'change sur le second'
    Check 'partage : modification plus recente du second gardee' ((Sync-SharedSettings) -eq 0 -and (Get-Content (Join-Path $sDir 'CLAUDE.md') -Raw).Trim() -eq 'change sur le second')
    Sync-CodeShared $sDir $mDir
    Check 'partage : la bascule ne fait pas remonter le second vers le principal' ((Get-Content (Join-Path $mDir 'CLAUDE.md') -Raw).Trim() -eq 'consignes principales')
    [void](Sync-SharedSettings -Force)
    Check 'partage : au choix du principal, ses reglages remplacent' ((Get-Content (Join-Path $sDir 'CLAUDE.md') -Raw).Trim() -eq 'consignes principales')
    $script:State.settings.settingsMaster = ''
    (Get-Acc $A.id).codeDir = $keepA; (Get-Acc $B.id).codeDir = $keepB

    Write-Host 'Detection de Claude Desktop'
    $m = ConvertFrom-ClaudeExe 'C:\Program Files\WindowsApps\Claude_1.7196.3.0_x64__pzs8sxrjxfjjc\app\Claude.exe'
    Check 'paquet Windows reconnu depuis le chemin de Claude ouvert' ($m.Kind -eq 'msix' -and $m.Launch -eq 'shell:AppsFolder\Claude_pzs8sxrjxfjjc!Claude' -and $m.ProcPattern -eq '*\WindowsApps\Claude_*_pzs8sxrjxfjjc\*' -and $m.Candidates[1] -like '*\Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude')
    $ms = ConvertFrom-ClaudeExe 'C:\Program Files\WindowsApps\AnthropicPBC.Claude_18.35363.2.0_x64__fnn82j28hfe8t\app\Claude.exe'
    Check 'version Microsoft Store (AnthropicPBC.Claude) reconnue, avec son dossier de donnees' ($ms.Kind -eq 'msix' -and $ms.Launch -eq 'shell:AppsFolder\AnthropicPBC.Claude_fnn82j28hfe8t!Claude' -and $ms.ProcPattern -eq '*\WindowsApps\AnthropicPBC.Claude_*_fnn82j28hfe8t\*' -and $ms.Candidates[0] -like '*\Claude-Data\anthropicpbc.claude_fnn82j28hfe8t' -and $ms.Candidates[1] -like '*\Packages\AnthropicPBC.Claude_fnn82j28hfe8t\LocalCache\Roaming\Claude') ($ms.Candidates -join ' | ')
    Check 'version du site : dossier de donnees inchange' ($m.Candidates[0] -like '*\Claude-Data\claude_pzs8sxrjxfjjc')
    Check 'paquets cherches : site et Microsoft Store' ($ClaudePackageNames -contains 'Claude' -and $ClaudePackageNames -contains 'AnthropicPBC.Claude')
    $sq = Join-Path $tmp 'AnthropicClaude'; $sqApp = Join-Path $sq 'app-1.2.3'
    New-Item -ItemType Directory -Force -Path (Join-Path $sqApp 'resources') | Out-Null
    foreach ($f in (Join-Path $sq 'claude.exe'), (Join-Path $sqApp 'claude.exe'), (Join-Path $sqApp 'resources\app.asar')) { [IO.File]::WriteAllText($f, 'x') }
    $c = ConvertFrom-ClaudeExe (Join-Path $sqApp 'claude.exe')
    Check 'installation classique (Squirrel) : lancee par le claude.exe du haut' ($c.Kind -eq 'classic' -and $c.Launch -eq (Join-Path $sq 'claude.exe') -and $c.ProcPattern -eq "$sq\*")
    $cli = Join-Path $tmp 'local-bin'; New-Item -ItemType Directory -Force -Path $cli | Out-Null; [IO.File]::WriteAllText((Join-Path $cli 'claude.exe'), 'x')
    Check 'Claude Code (claude.exe seul) : pas pris pour Claude Desktop' ($null -eq (ConvertFrom-ClaudeExe (Join-Path $cli 'claude.exe')))

    Write-Host 'Installation : dossier choisi, menage, desinstallation'
    & {
        . (Join-Path $PSScriptRoot '..\Install.ps1') -LoadOnly
        Check 'dossier choisi : un sous-dossier ClaudeSwitch y est cree' ((Get-InstallTarget 'D:\Apps') -eq 'D:\Apps\ClaudeSwitch' -and (Get-InstallTarget 'D:\Apps\ClaudeSwitch\') -eq 'D:\Apps\ClaudeSwitch' -and (Get-InstallTarget '"D:\Apps\claudeswitch"') -eq 'D:\Apps\claudeswitch')
        $dl = Join-Path $tmp 'Telechargements'
        $outer = Join-Path $dl 'ClaudeSwitch-main'; $inner = Join-Path $outer 'ClaudeSwitch-main'
        New-Item -ItemType Directory -Force -Path $inner | Out-Null
        [IO.File]::WriteAllText((Join-Path $dl 'ClaudeSwitch-main.zip'), 'zip')
        [IO.File]::WriteAllText((Join-Path $dl 'vacances.jpg'), 'photo')
        $src = $inner
        $dest = Join-Path $tmp 'Apps\ClaudeSwitch'
        Check 'dossier d''installation accessible' ((Test-InstallTarget $dest) -eq '' -and (Test-Path $dest))
        Check 'dossier refuse : donnees de l''app, relatif, dans le telechargement' ((Test-InstallTarget (Join-Path $dataDir 'x')) -eq 'inst.err.data' -and (Test-InstallTarget 'Apps\x') -eq 'inst.err.write' -and (Test-InstallTarget (Join-Path $inner 'ClaudeSwitch')) -eq 'inst.err.src')
        $left = @(Get-DownloadLeftovers $inner $dest)
        Check 'menage : dossier dezippe (et son double) + zip, rien d''autre' ($left.Count -eq 2 -and $left[0] -eq (Get-FullPath $outer) -and $left[1] -eq (Get-FullPath (Join-Path $dl 'ClaudeSwitch-main.zip'))) ($left -join ' | ')
        Check 'menage : jamais Telechargements lui-meme' (@(Get-DownloadLeftovers $dl $dest).Count -eq 0)
        Check 'menage : rien si on installe dans le dossier telecharge' (@(Get-DownloadLeftovers $inner $inner).Count -eq 0)
        New-Item -ItemType Directory -Force -Path (Join-Path $inner '.git') | Out-Null
        Check 'menage : jamais un dossier de developpement' (@(Get-DownloadLeftovers $inner $dest).Count -eq 0)
        foreach ($f in 'ClaudeSwitch.ps1', 'Install.ps1', 'update.sig', 'mes-notes.txt') { [IO.File]::WriteAllText((Join-Path $dest $f), 'x') }
        $files = @(Get-AppFiles $dest | ForEach-Object { Split-Path $_ -Leaf })
        Check 'desinstallation : seulement les fichiers de l''app' ($files.Count -eq 3 -and $files -notcontains 'mes-notes.txt') ($files -join ', ')
        Remove-Item (Join-Path $inner '.git') -Force
        $vide = Join-Path $tmp 'Apps2\ClaudeSwitch'; New-Item -ItemType Directory -Force -Path $vide | Out-Null
        [IO.File]::WriteAllText((Join-Path $vide 'ClaudeSwitch.ps1'), 'x')
        Start-LaterCleanup (@(Get-AppFiles $dest) + @(Get-AppFiles $vide) + @(Join-Path $dl 'ClaudeSwitch-main.zip')) @($outer) @($dest, $vide)
        for ($i = 0; $i -lt 40 -and ((Test-Path $outer) -or (Test-Path $vide)); $i++) { Start-Sleep -Milliseconds 250 }
        Check 'menage fait apres la fin : dossier telecharge et zip retires, Telechargements garde' (-not (Test-Path $outer) -and -not (Test-Path (Join-Path $dl 'ClaudeSwitch-main.zip')) -and (Test-Path (Join-Path $dl 'vacances.jpg')))
        Check 'desinstallation : fichiers a soi gardes, dossier vide retire' ((Test-Path (Join-Path $dest 'mes-notes.txt')) -and -not (Test-Path (Join-Path $dest 'Install.ps1')) -and -not (Test-Path $vide))
    }
    $instSrc = Get-Content (Join-Path $PSScriptRoot '..\Install.ps1') -Raw -Encoding UTF8
    # De bout en bout, dans un bac a sable (raccourcis, registre et donnees a part ; l'app n'est pas lancee)
    $sb = Join-Path $tmp 'bac-a-sable'
    foreach ($d in 'Bureau', 'Menu', 'Demarrage', '.claude', 'data', 'Programs\ClaudeSwitch') { New-Item -ItemType Directory -Force -Path (Join-Path $sb $d) | Out-Null }
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $dlApp = Join-Path $sb 'Telechargements\ClaudeSwitch-main'; New-Item -ItemType Directory -Force -Path $dlApp | Out-Null
    foreach ($f in @((Get-Content (Join-Path $repo 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).files)) { Copy-Item (Join-Path $repo $f) (Join-Path $dlApp $f) }
    $oldApp = Join-Path $sb 'Programs\ClaudeSwitch'
    [IO.File]::WriteAllText((Join-Path $oldApp 'ClaudeSwitch.ps1'), '# ancienne')
    [IO.File]::WriteAllText((Join-Path $oldApp 'update.json'), '{"version":"1.34.0","files":["ClaudeSwitch.ps1","Rollback.ps1"]}')
    [IO.File]::WriteAllText((Join-Path $oldApp 'Rollback.ps1'), '# ancienne')
    $wsh = New-Object -ComObject WScript.Shell
    $ol = $wsh.CreateShortcut((Join-Path $sb 'Bureau\Mon Claude Switch.lnk')); $ol.TargetPath = 'powershell.exe'; $ol.Arguments = "-File `"$oldApp\ClaudeSwitch.ps1`""; $ol.Save()
    [IO.File]::WriteAllText((Join-Path $sb 'data\state.json'), '{"accounts":[]}')
    [IO.File]::WriteAllText((Join-Path $sb '.claude\claudeswitch-usage.json'), '{}')
    New-Item -ItemType File -Force -Path (Join-Path $sb '.claudeswitch\code\a1\.claude.json') -Value '{}' | Out-Null
    $newApp = Join-Path $sb 'Apps\ClaudeSwitch'
    $env:CLAUDESWITCH_INSTALL_TEST = $sb
    try {
        $psx = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        & $psx -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dlApp 'Install.ps1') -Quiet -Dir (Join-Path $sb 'Apps')
        $reg = [string](Get-ItemProperty 'HKCU:\Software\ClaudeSwitchTest\Uninstall' -ErrorAction SilentlyContinue).InstallLocation
        $lnks = @(Get-ChildItem (Join-Path $sb 'Bureau'), (Join-Path $sb 'Menu') -Filter '*.lnk' | ForEach-Object Name)
        Check 'reinstallation ailleurs : nouvelle copie, retenue dans les applis' ((Test-Path (Join-Path $newApp 'ClaudeSwitch.Duo.ps1')) -and $reg -eq [IO.Path]::GetFullPath($newApp)) $reg
        Check 'reinstallation : ancienne copie retiree, dossier compris' (-not (Test-Path $oldApp))
        Check 'reinstallation : ancien raccourci (meme renomme) remplace par les nouveaux' ($lnks -notcontains 'Mon Claude Switch.lnk' -and $lnks.Count -eq 3 -and ($wsh.CreateShortcut((Join-Path $sb 'Bureau\Claude Switch.lnk')).Arguments -like "*$([IO.Path]::GetFullPath($newApp))\ClaudeSwitch.ps1*")) ($lnks -join ', ')
        Check 'reinstallation : comptes et reglages gardes' ((Test-Path (Join-Path $sb 'data\state.json')) -and (Test-Path (Join-Path $sb '.claudeswitch\code\a1\.claude.json')))
        for ($i = 0; $i -lt 40 -and (Test-Path $dlApp); $i++) { Start-Sleep -Milliseconds 250 }
        Check 'reinstallation : dossier telecharge retire' (-not (Test-Path $dlApp))
        & $psx -NoProfile -ExecutionPolicy Bypass -File (Join-Path $newApp 'Install.ps1') -Uninstall -Quiet -Purge
        for ($i = 0; $i -lt 40 -and (Test-Path $newApp); $i++) { Start-Sleep -Milliseconds 250 }
        $rest = @(Get-ChildItem $sb -Recurse -Force | Where-Object { -not $_.PSIsContainer } | ForEach-Object { $_.FullName.Substring($sb.Length) })
        Check 'desinstallation complete : plus aucun fichier de l''app, ni donnees, ni raccourci' ($rest.Count -eq 0 -and -not (Test-Path $newApp) -and -not (Test-Path (Join-Path $sb 'data')) -and -not (Test-Path (Join-Path $sb '.claudeswitch'))) ($rest -join ', ')
        Check 'desinstallation complete : retiree des applis de Windows' (-not (Test-Path 'HKCU:\Software\ClaudeSwitchTest\Uninstall'))
    } finally {
        Remove-Item Env:\CLAUDESWITCH_INSTALL_TEST -ErrorAction SilentlyContinue
        Remove-Item 'HKCU:\Software\ClaudeSwitchTest' -Recurse -Force -ErrorAction SilentlyContinue
    }
    $appSrc = Get-Content (Join-Path $PSScriptRoot '..\ClaudeSwitch.ps1') -Raw -Encoding UTF8
    $hb = $appSrc.Substring($appSrc.IndexOf('$ui.BtnUninstall.Add_Click')); $hb = $hb.Substring(0, $hb.IndexOf("`n})"))
    Check 'desinstaller depuis l''app : fenetre de l''installeur (confirmation), jamais en essai' ($hb -match 'Install\.ps1' -and $hb -match '-Uninstall' -and $hb -notmatch '-Quiet' -and $hb -match 'CLAUDESWITCH_ROOT')
    Check 'tout supprimer : rmdir, qui ne suit pas les jonctions vers ~\.claude'($instSrc -match 'foreach \(\$d in \$dataDir, \$codeData\)' -and $instSrc -match 'rmdir /s /q `"\$d`"' -and $instSrc -notmatch 'Remove-Item[^\r\n]*\$(dataDir|codeData)')

    Write-Host 'Panne d''affichage'
    $dead = New-Object Runtime.InteropServices.COMException('UCEERR_RENDERTHREADFAILURE', [BitConverter]::ToInt32([byte[]](0x06, 0x04, 0x98, 0x88), 0))
    Check 'panne reconnue, meme enveloppee dans une autre erreur' ((Test-RenderDeath $dead) -and (Test-RenderDeath (New-Object Exception('x', $dead))))
    Check 'panne reconnue aussi en "memoire insuffisante"' ((Test-RenderDeath (New-Object OutOfMemoryException)) -and (Test-RenderDeath (New-Object Exception('x', (New-Object OutOfMemoryException)))))
    Check 'etat de la memoire lisible pour le journal' ((Get-MemoryInfo) -match '^app \d+ Mo, \d+ handles ; PC : \d+ Mo')
    Check 'autre erreur : pas une panne d''affichage' (-not (Test-RenderDeath (New-Object Exception('x'))))
    Check 'aucune panne au depart' (@(Get-RenderDeaths 1440).Count -eq 0)
    $r1 = Add-RenderDeath; $r2 = Add-RenderDeath; $r3 = Add-RenderDeath
    Check 'redemarre deux fois, s''arrete a la troisieme panne en 10 minutes' ($r1 -and $r2 -and -not $r3)
    [IO.File]::WriteAllText($RenderFile, [string][DateTime]::UtcNow.AddDays(-2).Ticks)
    Check 'panne ancienne oubliee' (@(Get-RenderDeaths 1440).Count -eq 0 -and (Add-RenderDeath))

    Write-Host 'Retrait d''un compte'
    Check 'compte actif protege' ((Throws { Remove-Account (Get-Acc $B.id) }) -like '*compte actif*')
    Check 'compte vide : rien n''est touche' ((Throws { Remove-Account $null }) -eq '' -and (Test-Path $DeskStash))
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
    Remove-Item Env:\CLAUDESWITCH_LANG -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "$($script:Pass) reussis, $($script:Fail) en echec" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $script:Fail
