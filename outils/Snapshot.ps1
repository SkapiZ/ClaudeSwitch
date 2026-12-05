# Enregistre chaque ecran de Claude Switch en PNG, dans chaque langue, pour verifier la mise en page.
# Tout se passe dans un dossier jetable : les vraies sessions et reglages ne sont jamais touches.
#   powershell -ExecutionPolicy Bypass -File outils\Snapshot.ps1 [-Out <dossier>] [-Lang fr,en]
param([string]$Out = (Join-Path $env:TEMP 'claudeswitch-snapshots'), [string[]]$Lang)
$ErrorActionPreference = 'Stop'
$app = Join-Path $PSScriptRoot '..\ClaudeSwitch.ps1'
$langs = $(if ($Lang) { @($Lang -join ',' -split ',' | Where-Object { $_ }) } else { @(([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\ClaudeSwitch.lang.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).PSObject.Properties.Name) })
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$utf8 = New-Object Text.UTF8Encoding($false)

function New-FakeRoot([object[]]$accounts) {
    $root = Join-Path $env:TEMP ('cs-snap-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $state = [pscustomobject]@{
        accounts = $accounts; desktopActive = $(if ($accounts) { $accounts[0].id } else { '' }); codeActive = $(if ($accounts) { $accounts[0].id } else { '' }); dataDir = ''
        settings = [pscustomobject]@{ switchCode = $true; closeAfter = $false; tray = $false; updateCheck = $false; lastSeenVersion = '99.0.0' }
    }
    if ($accounts) { $state.dataDir = Join-Path $root 'live'; New-Item -ItemType Directory -Force -Path $state.dataDir | Out-Null }
    [IO.File]::WriteAllText((Join-Path $root 'state.json'), (ConvertTo-Json $state -Depth 6), $utf8)
    foreach ($a in $accounts | Select-Object -Skip 1 -First 1) { New-Item -ItemType Directory -Force -Path (Join-Path $root "desktop\$($a.id)") | Out-Null }
    # Quota : releves de Claude Desktop (Perso il y a 20 min, Travail il y a 3 h et semaine presque pleine)
    if ($accounts) {
        $now = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
        foreach ($q in @(@($state.dataDir, 20, 34, 77), @((Join-Path $root "desktop\$($accounts[1].id)"), 180, 12, 92))) {
            # Une semaine de releves (courbe de la carte), qui monte jusqu'au dernier
            $old = @(for ($h = 160; $h -ge 8; $h -= 8) { '{"t":' + ($now - $h * 3600000 - $q[1] * 60000) + ',"org":"x","u":{"fh":10,"sd":' + [int]($q[3] * (1 - $h / 200.0)) + '}}' })
            $j = '{"version":2,"samples":[' + (($old + @('{"t":' + ($now - $q[1] * 60000) + ',"org":"x","u":{"fh":' + $q[2] + ',"sd":' + $q[3] + '}}')) -join ',') + ']}'
            [IO.File]::WriteAllText((Join-Path $q[0] 'plan-usage-history.json'), $j, $utf8)
        }
    }
    # Temps de travail de Claude aujourd'hui
    if ($accounts) { [IO.File]::WriteAllText((Join-Path $root 'temps.json'), ('{"' + (Get-Date).ToString('yyyy-MM-dd') + '":{"' + $accounts[0].id + '":7800,"' + $accounts[1].id + '":2100}}'), $utf8) }
    return $root
}

$accs = @(
    [pscustomobject]@{ id = 'a1'; name = 'Perso'; email = 'perso@example.com'; color = '#FF8CC8'; uuid = ''; codeDir = '' },
    [pscustomobject]@{ id = 'a2'; name = 'Travail'; email = 'prenom.nom@entreprise.example'; color = '#8CEBD7'; uuid = ''; codeDir = '' },
    [pscustomobject]@{ id = 'a3'; name = 'Test'; email = ''; color = '#B79CFF'; uuid = ''; codeDir = '' }
)
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
# Fausses sessions Claude Code (badges des cartes) : de petits processus qui attendent, avec le
# fichier d'etat que Claude Code ecrit pour chacune. Perso : 2 en cours (terminal, app) ; Travail : attend (terminal) + termine (VS Code).
$codeFake = Join-Path $env:TEMP ('cs-snap-code-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sleepers = @()
$nowMs = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
foreach ($f in @(@('a1', 'busy', 'site-web', 'cli'), @('a1', 'busy', 'Refonte du menu', 'claude-desktop'), @('a2', 'waiting', 'rapport', 'cli'), @('a2', 'idle', 'factures', 'claude-vscode'))) {
    $sp = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile -Command Start-Sleep 900'
    $sleepers += $sp
    $dir = Join-Path $codeFake "$($f[0])\sessions"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $o = @{ pid = $sp.Id; procStart = [string]$sp.StartTime.ToFileTimeUtc(); cwd = "C:\projets\$($f[2])"; sessionId = [guid]::NewGuid().ToString(); status = $f[1]; startedAt = $nowMs - 3600000; statusUpdatedAt = $nowMs - 60000; entrypoint = $f[3] }
    [IO.File]::WriteAllText((Join-Path $dir "$($sp.Id).json"), ($o | ConvertTo-Json -Compress), $utf8)
    # Sa conversation, comme Claude Code l'ecrit (sinon l'app croirait que le format a change)
    $pj = Join-Path $codeFake ("$($f[0])\projects\" + ($o.cwd -replace '[^A-Za-z0-9]', '-')); New-Item -ItemType Directory -Force -Path $pj | Out-Null
    # Ce que Claude a dit : sa question (attend), le debut de sa reponse (termine)
    $said = $(switch ($f[1]) {
        'waiting' { '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"On envoie le rapport au client ou on attend lundi ?"}]}}]}}' }
        'idle' { '{"type":"assistant","message":{"content":[{"type":"text","text":"Les 12 factures de novembre sont prêtes, dans le dossier export."}]}}' }
        default { '{"type":"assistant"}' }
    })
    [IO.File]::WriteAllText((Join-Path $pj "$($o.sessionId).jsonl"), ('{"type":"user","message":{"role":"user","content":"vas-y"}}' + "`n" + $said + "`n"), $utf8)
}
foreach ($a in $accs) { $a.codeDir = Join-Path $codeFake $a.id }
# Conversations Claude Code de Perso (menu du bouton terminal : section Reprendre)
$convDir = Join-Path $codeFake 'a1\projects\x'; New-Item -ItemType Directory -Force -Path $convDir | Out-Null
$convWork = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$i = 0
foreach ($t in @('Bouton Reprendre sur la carte du compte', 'Corriger la notification en double', 'Guide plus court', '')) {
    $i++; $f = Join-Path $convDir ("{0}0000000-0000-0000-0000-000000000000.jsonl" -f $i)
    [IO.File]::WriteAllText($f, ('{"type":"assistant"}' + "`n" + '{"cwd":' + ($convWork | ConvertTo-Json) + '}' + "`n" + $(if ($t) { '{"type":"custom-title","customTitle":' + ($t | ConvertTo-Json) + '}' } else { '{"type":"last-prompt","lastPrompt":"corrige le bug du menu"}' }) + "`n"), $utf8)
    (Get-Item $f).LastWriteTime = (Get-Date).AddMinutes(-25 * $i * $i)
}
$accs[0] | Add-Member termDirs @($convWork) -Force

foreach ($l in $langs) {
    # Fenetres d'installation et de desinstallation (rien n'est installe ni retire en mode capture)
    $env:CLAUDESWITCH_LANG = $l; $env:CLAUDESWITCH_SNAPSHOT = $Out
    try {
        $p = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $PSScriptRoot '..\Install.ps1')`""
        if (-not $p.WaitForExit(30000)) { $p.Kill(); Write-Warning "$l/installeur : pas de reponse" }
    } finally { Remove-Item Env:\CLAUDESWITCH_LANG, Env:\CLAUDESWITCH_SNAPSHOT -ErrorAction SilentlyContinue }
    foreach ($scenario in 'premier', 'comptes') {
        $root = New-FakeRoot $(if ($scenario -eq 'comptes') { $accs } else { @() })
        $env:CLAUDESWITCH_ROOT = $root; $env:CLAUDESWITCH_LANG = $l; $env:CLAUDESWITCH_SNAPSHOT = $Out
        try {
            $p = Start-Process $psExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$app`""
            if (-not $p.WaitForExit(60000)) { $p.Kill(); Write-Warning "$l/$scenario : pas de reponse" }
        } finally {
            Remove-Item Env:\CLAUDESWITCH_ROOT, Env:\CLAUDESWITCH_LANG, Env:\CLAUDESWITCH_SNAPSHOT -ErrorAction SilentlyContinue
        }
        $log = Join-Path $root 'switch.log'
        if (Test-Path $log) { Get-Content $log | Where-Object { $_ -match 'Snapshot|ERREUR' } | ForEach-Object { Write-Warning "$l/$scenario : $_" } }
        Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
$sleepers | Stop-Process -Force -ErrorAction SilentlyContinue
Remove-Item $codeFake -Recurse -Force -ErrorAction SilentlyContinue
Get-ChildItem $Out -Filter '*.png' | Sort-Object Name | ForEach-Object Name
