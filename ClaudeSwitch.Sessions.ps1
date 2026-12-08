# Partie de Claude Switch : chargee par ClaudeSwitch.ps1 (dot-source, meme portee). Ne se lance pas
# seule : elle utilise les chemins, l'etat et les textes definis dans ClaudeSwitch.ps1.
# Sessions Claude Code, quota des comptes, alertes et notifications Windows.

# ---------------------------------------------------------------------
#  Suivi des sessions Claude Code : en cours / attend ta reponse / termine
# ---------------------------------------------------------------------
# Claude Code ecrit lui-meme l'etat de chacune de ses sessions ouvertes (terminal, VS Code, onglet
# Code de l'app) dans <dossier Claude Code>\sessions\<pid>.json : status = busy (travaille),
# waiting (attend une reponse ou une autorisation, raison dans waitingFor), idle (attend un message).
# Rien a installer : on lit ces fichiers. C'est un format interne de Claude Code, non documente :
# tout est lu avec prudence (champ absent ou inconnu = session simplement ouverte, sans badge).
# Un fichier peut survivre a son processus (arret brutal) : la session ne compte que si le processus
# vit encore avec la meme heure de demarrage (son numero a pu etre repris par un autre programme).
$DoneMinutes = 120        # "termine" reste affiche 2 h (avec "il y a") ; ensuite la session est juste ouverte
$script:SessCache = @{}   # fichier -> derniere lecture reussie (un fichier en cours d'ecriture garde l'ancienne)

function ConvertFrom-UnixMs($v) {
    try { if ($v) { return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$v).LocalDateTime } } catch {}
    return $null
}

# --- Quota de chaque compte (5 h et semaine) ---
# Claude Desktop note lui-meme ses releves dans <dossier de donnees>\plan-usage-history.json :
#   {"version":2,"samples":[{"t":<ms>,"org":"<organisation>","u":{"fh":34,"sd":77}}]}  fh = 5 h, sd = semaine (%)
# C'est le dernier releve de Desktop pour ce compte (parfois fait seulement a son demarrage ; voir aussi
# "Quota demande a Claude Code"), sans heure de remise a zero. Format interne non documente : au moindre
# doute (version inconnue, champ absent), on n'affiche rien.
$script:QuotaFiles = @{}   # fichier -> derniere lecture (date d'ecriture, taille, contenu)
function Read-FileCached([string]$f, [scriptblock]$parse) {
    try { $it = Get-Item -LiteralPath $f -ErrorAction Stop } catch { return $null }
    $c = $script:QuotaFiles[$f]
    if ($c -and $c.T -eq $it.LastWriteTimeUtc -and $c.L -eq $it.Length) { return $c.V }
    try { $v = & $parse ([IO.File]::ReadAllText($f, [Text.Encoding]::UTF8)) } catch { return $(if ($c) { $c.V } else { $null }) }
    $script:QuotaFiles[$f] = @{ T = $it.LastWriteTimeUtc; L = $it.Length; V = $v }
    return $v
}
# Organisation du compte (connexion Claude Code), pour ignorer les releves d'une autre organisation
function Get-AccountOrg($acc) {
    $f = $(if ($acc.codeDir) { Join-Path ([string]$acc.codeDir) '.claude.json' } else { Join-Path $env:USERPROFILE '.claude.json' })
    return Read-FileCached $f { param($txt) if ($txt -match '"oauthAccount"\s*:\s*\{[^{}]*?"organizationUuid"\s*:\s*"([0-9a-fA-F-]{36})"') { $Matches[1] } else { '' } }
}
# Heure de remise a zero donnee par Claude Code : secondes ou millisecondes Unix, ou date ISO
function ConvertFrom-ResetTime($v) {
    if ($null -eq $v -or [string]$v -eq '') { return $null }
    $n = 0.0
    if ([double]::TryParse([string]$v, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
        if ($n -gt 1e11) { return ConvertFrom-UnixMs ([long]$n) } else { return ConvertFrom-UnixMs ([long]($n * 1000)) }
    }
    try { return ([DateTimeOffset]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture)).LocalDateTime } catch { return $null }
}
# Releves du compte : Claude Desktop (plan-usage-history.json) et terminaux ouverts par Claude Switch
# (claudeswitch-usage.json, avec les heures de remise a zero). Le plus recent gagne.
# Debut de la fenetre de 5 h d'apres les releves de Claude Desktop (il ne donne pas l'heure de remise a
# zero) : le premier releve non nul de la serie en cours. La fenetre demarre au premier message, un peu
# avant ce releve : l'heure deduite (+5 h) est donc "vers", jamais en retard.
function Get-FiveHourStart($samples) {
    $start = $null; $prevT = $null; $prevFh = $null; $zeroT = $null
    foreach ($s in @($samples)) {
        $t = ConvertFrom-UnixMs $s.t; $fh = $(if ($null -ne $s.u.fh) { [double]$s.u.fh } else { $null })
        if ($null -eq $t -or $null -eq $fh) { continue }
        $newWindow = $null -eq $start -or ($t - $start).TotalHours -ge 5 -or ($null -ne $prevFh -and $fh -lt $prevFh - 0.5)
        if ($fh -le 0) { $start = $null; $zeroT = $t }
        elseif ($newWindow) {
            # Premier message quelque part entre le dernier releve a 0 (s'il est proche) et celui-ci
            $from = $(if ($zeroT -and ($t - $zeroT).TotalMinutes -le 60) { $zeroT.AddTicks(($t - $zeroT).Ticks / 2) } else { $t })
            $start = $from.Date.AddMinutes([Math]::Floor($from.TimeOfDay.TotalMinutes / 10) * 10)
        }
        $prevT = $t; $prevFh = $fh
    }
    return $start
}
# Heure a laquelle la fenetre de 5 h sera pleine au rythme de la derniere heure (au moins 15 min de
# releves qui montent), $null si on n'y arrive pas avant la remise a zero ou si on ne sait pas
function Get-FiveHourEta($sorted, $reset, [datetime]$now = (Get-Date)) {
    $pts = @(foreach ($s in @($sorted)) {
        $t = ConvertFrom-UnixMs $s.t
        if ($t -and $null -ne $s.u.fh -and ($now - $t).TotalMinutes -le 60 -and ($now - $t).TotalMinutes -ge -1) { [pscustomobject]@{ T = $t; V = [double]$s.u.fh } }
    })
    if ($pts.Count -lt 2) { return $null }
    # Seulement la serie en cours (une baisse = nouvelle fenetre)
    $from = 0; for ($i = 1; $i -lt $pts.Count; $i++) { if ($pts[$i].V -lt $pts[$i - 1].V - 0.5) { $from = $i } }
    $pts = @($pts[$from..($pts.Count - 1)])
    $a = $pts[0]; $b = $pts[-1]
    $min = ($b.T - $a.T).TotalMinutes
    if ($pts.Count -lt 2 -or $min -lt 15 -or $b.V -le $a.V -or $b.V -ge 100 -or ($now - $b.T).TotalMinutes -gt 20) { return $null }
    $eta = $b.T.AddMinutes((100 - $b.V) / (($b.V - $a.V) / $min))
    if ($reset -and $eta -ge $reset) { return $null }
    if (($eta - $now).TotalHours -gt 5) { return $null }
    return $eta
}
function Get-AccountQuota($acc, [datetime]$now = (Get-Date)) {
    $cands = @(); $hist = $null
    $dir = $(if ($acc.id -eq $script:State.desktopActive) { [string]$script:State.dataDir } else { Join-Path $DeskStash $acc.id })
    if ($dir) {
        $h = Read-FileCached (Join-Path $dir 'plan-usage-history.json') { param($txt) $txt | ConvertFrom-Json }
        if ($h -and [string]$h.version -ne '2') { Set-FormatIssue 'quota' "plan-usage-history version $($h.version)" }
        if ($h -and [string]$h.version -eq '2') {
            $samples = @($h.samples | Where-Object { $_ -and $_.t -and $_.u })
            if (@($h.samples).Count -and -not $samples.Count) { Set-FormatIssue 'quota' 'releves sans t/u' }
            elseif ($samples.Count) { Clear-FormatIssue 'quota' }
            $org = $(if ($samples.Count) { Get-AccountOrg $acc } else { '' })
            $mine = @($samples | Where-Object { $_.org -eq $org })
            if ($org -and $mine.Count) { $samples = $mine }
            $sorted = @($samples | Sort-Object { [double]$_.t })
            $last = $sorted | Select-Object -Last 1
            if ($last) {
                $st = Get-FiveHourStart $sorted
                $hist = $sorted
                $cands += [pscustomobject]@{ At = (ConvertFrom-UnixMs $last.t); Fh = $last.u.fh; Sd = $last.u.sd; FhReset = $(if ($st) { $st.AddHours(5) } else { $null }); FhEst = $true; SdReset = $null }
            }
        }
    }
    $tu = Read-FileCached (Get-TermUsageFile $acc) { param($txt) $txt | ConvertFrom-Json }
    if ($tu -and $tu.t) { $cands += [pscustomobject]@{ At = (ConvertFrom-UnixMs $tu.t); Fh = $tu.fh; Sd = $tu.sd; FhReset = (ConvertFrom-ResetTime $tu.fhReset); FhEst = $false; SdReset = (ConvertFrom-ResetTime $tu.sdReset) } }
    $best = @($cands | Where-Object { $_.At } | Sort-Object At) | Select-Object -Last 1
    if (-not $best) { return $null }
    $age = $now - $best.At
    if ($age.TotalDays -gt 7) { return $null }   # la semaine a forcement redemarre : chiffre sans valeur
    # Fenetre deja remise a zero (heure connue ou deduite), ou releve de plus de 5 h sans heure :
    # le chiffre 5 h ne veut plus rien dire. Heure passee depuis moins de 5 h : on annonce le retour.
    $fhOk = $null -ne $best.Fh -and [double]$best.Fh -gt 0 -and $(if ($best.FhReset) { $now -lt $best.FhReset } else { $age.TotalHours -le 5 })
    if ($null -ne $best.Fh -and [double]$best.Fh -le 0 -and $age.TotalHours -le 5) { $fhOk = $true }
    $sdOk = $null -ne $best.Sd -and -not ($best.SdReset -and $now -ge $best.SdReset)
    $fhBack = $(if (-not $fhOk -and $best.FhReset -and [double]$best.Fh -gt 0 -and $now -ge $best.FhReset -and ($now - $best.FhReset).TotalHours -lt 5) { $best.FhReset } else { $null })
    $sdBack = $(if (-not $sdOk -and $best.SdReset -and $now -ge $best.SdReset -and ($now - $best.SdReset).TotalHours -lt 24) { $best.SdReset } else { $null })
    $fh = $(if ($fhOk) { [int][Math]::Round([double]$best.Fh) } else { $null })
    $sd = $(if ($sdOk) { [int][Math]::Round([double]$best.Sd) } else { $null })
    if ($null -eq $fh -and $null -eq $sd -and -not $fhBack -and -not $sdBack) { return $null }
    $eta = $null
    if ($null -ne $fh -and $hist) { try { $eta = Get-FiveHourEta $hist $(if ($fhOk -and $fh -gt 0) { $best.FhReset } else { $null }) $now } catch {} }
    return [pscustomobject]@{
        FiveHour = $fh; Week = $sd; At = $best.At; FiveHourFull = $eta
        FiveHourReset = $(if ($fhOk -and $fh -gt 0) { $best.FhReset } else { $null }); FiveHourEstimated = [bool]($fhOk -and $best.FhEst)
        WeekReset = $(if ($sdOk) { $best.SdReset } else { $null })
        FiveHourBack = $fhBack; WeekBack = $sdBack
    }
}
# "3 min", "2 h", "4 j"
function Format-Ago([datetime]$at, [datetime]$now = (Get-Date)) {
    $m = [Math]::Max(0, [int][Math]::Floor(($now - $at).TotalMinutes))
    if ($m -lt 60) { return T 'unit.min' ([Math]::Max(1, $m)) }
    if ($m -lt 48 * 60) { return T 'unit.h' ([int][Math]::Floor($m / 60)) }
    return T 'unit.d' ([int][Math]::Floor($m / 1440))
}

# Fichiers de Claude que l'app lit sans qu'ils soient documentes (sessions, quota, conversations) :
# si leur forme change apres une mise a jour de Claude, on le remarque au lieu d'afficher n'importe quoi.
#   zone ('sessions', 'quota', 'transcripts') -> @{ Since = premiere fois vue ; Detail = pour le journal }
$script:FormatSeen = @{}
function Set-FormatIssue([string]$area, [string]$detail) {
    if (-not $script:FormatSeen.ContainsKey($area)) { $script:FormatSeen[$area] = @{ Since = (Get-Date); Detail = $detail } }
}
function Clear-FormatIssue([string]$area) { [void]$script:FormatSeen.Remove($area) }
# Zones en defaut depuis au moins $minAge secondes (un fichier en cours d'ecriture ne compte pas)
function Get-FormatIssues([int]$minAge = 0) {
    $now = Get-Date
    @($script:FormatSeen.Keys | Where-Object { ($now - $script:FormatSeen[$_].Since).TotalSeconds -ge $minAge } | Sort-Object)
}
# Erreurs du journal ces derniers jours : @{ Count; Last }. Seulement depuis la derniere mise a jour :
# les erreurs d'avant venaient d'une ancienne version, souvent deja corrigee
function Get-LogErrors([int]$days = 7) {
    $r = [pscustomobject]@{ Count = 0; Last = '' }
    if (-not (Test-Path $LogFile)) { return $r }
    $from = (Get-Date).AddDays(-$days).ToString('yyyy-MM-dd HH:mm:ss')
    foreach ($l in (Read-FileSlice $LogFile $true 262144) -split "`r?`n") {
        if ($l.Length -le 21 -or $l.Substring(0, 19) -lt $from) { continue }
        if ($l -match '^\S+ \S+\s+Mise a jour : v\S+ -> v') { $r.Count = 0; $r.Last = ''; continue }
        if ($l -match '^\S+ \S+\s+ERREUR') { $r.Count++; $r.Last = $l.Substring(21).Trim() }
    }
    return $r
}
# Rapport a envoyer quand quelque chose cloche : version, Windows, reglages (oui/non et choix), etat,
# fin du journal. Jamais de connexion ; adresses e-mail et dossiers personnels masques.
function Get-ProblemReport([string[]]$health = @()) {
    $l = @("Claude Switch v$AppVersion  ·  $((Get-Date).ToString('yyyy-MM-dd HH:mm'))", "Windows $([Environment]::OSVersion.Version)  ·  PowerShell $($PSVersionTable.PSVersion)  ·  langue $($script:Lang)")
    $l += "Comptes : $(@($script:State.accounts).Count)"
    $set = @(); foreach ($p in @($script:State.settings.PSObject.Properties)) { if ($p.Value -is [bool] -or ($p.Value -is [string] -and $p.Value -match '^[\w.#-]{0,20}$')) { $set += "$($p.Name)=$($p.Value)" } }
    $l += 'Reglages : ' + ($set -join ', ')
    if ($health.Count) { $l += ''; $l += 'Tout fonctionne ?'; $l += @($health | ForEach-Object { '  ' + $_ }) }
    $f = @(Get-FormatIssues); if ($f.Count) { $l += 'Formats : ' + (($f | ForEach-Object { "$_ ($($script:FormatSeen[$_].Detail))" }) -join ' ; ') }
    $l += ''; $l += 'Journal (fin) :'
    if (Test-Path $LogFile) { $l += @((Read-FileSlice $LogFile $true 65536) -split "`r?`n" | Where-Object { $_ } | Select-Object -Last 50) }
    $txt = $l -join "`r`n"
    $txt = [regex]::Replace($txt, '[\w.+-]+@[\w-]+(\.[\w-]+)+', '<e-mail>')
    $txt = $txt.Replace($env:USERPROFILE, '%USERPROFILE%')
    if ($env:USERNAME) { $txt = [regex]::Replace($txt, '(?i)\b' + [regex]::Escape($env:USERNAME) + '\b', '<utilisateur>') }
    return $txt
}
# Rapport garde aussi en fichier (les 10 derniers), pour le joindre a la main si besoin
function Save-ProblemReport([string]$text) {
    $dir = Join-Path $Root 'rapports'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $f = Join-Path $dir ('rapport-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.txt')
    [IO.File]::WriteAllText($f, $text, (New-Object Text.UTF8Encoding($false)))
    Get-ChildItem $dir -Filter 'rapport-*.txt' | Sort-Object Name -Descending | Select-Object -Skip 10 | Remove-Item -Force -ErrorAction SilentlyContinue
    return $f
}
function Read-SessionFile($f) {
    # Toujours relu (quelques petits fichiers) : la date d'un fichier ne change pas forcement entre
    # deux ecritures rapprochees
    try {
        $j = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $script:SessCache[$f.FullName] = $j
        return $j
    } catch { return $script:SessCache[$f.FullName] }
}

# Sessions vivantes d'un dossier Claude Code. Status : busy, waiting, done (fini il y a moins de
# $DoneMinutes min), open (ouverte, rien de neuf).
$script:SessBusySeen = @{}
$script:SessDoneAt = @{}
# Session sans etat connu : anormal seulement si elle a un etat que l'app ne connait pas, ou si elle a deja
# travaille. Une session juste ouverte (ou reprise) n'a pas d'etat tant qu'on ne lui a rien demande.
function Test-SessionOdd([string]$dir, $j) {
    if ([string]$j.status) { return [string]$j.status -notin 'busy', 'waiting', 'idle' }
    if ([string]$j.sessionId -notmatch '^[\w-]+$' -or -not $j.cwd) { return $false }
    $f = Join-Path $dir ('projects\' + ([string]$j.cwd -replace '[^A-Za-z0-9]', '-') + "\$($j.sessionId).jsonl")
    if (-not [IO.File]::Exists($f)) { return $false }
    # Conversation ecrite bien apres l'ouverture : elle a travaille (une reprise a deja un vieux fichier)
    $started = ConvertFrom-UnixMs $j.startedAt
    return (-not $started -or ([IO.File]::GetLastWriteTime($f) - $started).TotalSeconds -gt 60)
}
function Get-CodeSessions([string]$dir) {
    $files = @(Get-ChildItem (Join-Path $dir 'sessions') -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -match '^\d+$' })
    if (-not $files.Count) { return @() }
    $parsed = @($files | ForEach-Object { Read-SessionFile $_ } | Where-Object { $_ })
    # Un accessoire en cours de dessin (onglet Cosmetique) n'est pas une session a suivre
    $raw = @($parsed | Where-Object { $_.pid -and $_.spare -ne $true -and -not ([string]$_.cwd).StartsWith($CreationDir, [StringComparison]::OrdinalIgnoreCase) })
    # Forme attendue : pid, sessionId et un etat connu. Si aucune session ne la respecte, Claude Code a change.
    if ($parsed.Count -and -not @($parsed | Where-Object { $_.pid }).Count) { Set-FormatIssue 'sessions' 'pas de champ pid' }
    if (-not $raw.Count) { return @() }
    $good = @($raw | Where-Object { [string]$_.status -in 'busy', 'waiting', 'idle' }).Count
    if ($good) { Clear-FormatIssue 'sessions' }
    elseif (@($raw | Where-Object { Test-SessionOdd $dir $_ }).Count) { Set-FormatIssue 'sessions' ('etats vus : ' + ((@($raw | ForEach-Object { [string]$_.status } | Select-Object -Unique)) -join ', ') + ' ; champs : ' + ((@($raw)[0].PSObject.Properties.Name | Select-Object -First 12) -join ',')) }
    $procs = @{}
    foreach ($p in @(Get-Process -Id @($raw | ForEach-Object { [int]$_.pid }) -ErrorAction SilentlyContinue)) { $procs[$p.Id] = $p }
    $now = Get-Date
    $out = @()
    foreach ($j in $raw) {
        $p = $procs[[int]$j.pid]
        if (-not $p) { continue }
        $ft = $(if ($j.procStartFt) { [string]$j.procStartFt } else { [string]$j.procStart })
        if ($ft) {
            $same = $true
            try { $same = [Math]::Abs($p.StartTime.ToFileTimeUtc() - [long]$ft) -lt 20000000 } catch {}   # 2 s
            if (-not $same) { continue }
        }
        $since = ConvertFrom-UnixMs $j.statusUpdatedAt
        $started = ConvertFrom-UnixMs $j.startedAt
        $st = switch ([string]$j.status) { 'busy' { 'busy' } 'waiting' { 'waiting' } default { 'open' } }
        # "Termine" : la session a deja travaille (pas juste ouverte) et vient de finir
        if ($j.status -eq 'idle' -and $since -and $started -and ($since - $started).TotalSeconds -gt 10 -and ($now - $since).TotalMinutes -lt $DoneMinutes) { $st = 'done' }
        # Fin vue par l'app elle-meme : une session vue "en cours" qui ne l'est plus vient de finir, meme si
        # Claude Code n'a pas date ce changement (sinon une longue tache finie ne s'affichait jamais)
        $key = "$($j.pid)-$ft"
        if ($st -eq 'busy') { $script:SessBusySeen[$key] = $true; $script:SessDoneAt.Remove($key) }
        elseif ($st -eq 'open' -and $script:SessBusySeen[$key]) {
            if (-not $script:SessDoneAt.ContainsKey($key)) { $script:SessDoneAt[$key] = $now }
            if (($now - $script:SessDoneAt[$key]).TotalMinutes -lt $DoneMinutes) { $st = 'done'; $since = $script:SessDoneAt[$key] }
        }
        $name = [string]$j.name
        if (-not $name -and $j.cwd) { $name = Split-Path ([string]$j.cwd) -Leaf }
        $out += [pscustomobject]@{
            Pid = [int]$j.pid; Key = "$($j.pid)-$ft"; Status = $st; WaitingFor = [string]$j.waitingFor; SessionId = [string]$j.sessionId
            Name = $name; Cwd = [string]$j.cwd; Since = $since; Desktop = ([string]$j.entrypoint -eq 'claude-desktop')
            Where = $(if ([string]$j.entrypoint -eq 'claude-desktop') { 'app' } elseif ([string]$j.entrypoint -match 'vscode') { 'vscode' } else { 'term' })
        }
    }
    return $out
}

# Sessions de chaque compte : @{ id du compte = @(sessions) }. Un dossier n'est compte qu'une fois.
function Get-AllCodeSessions {
    $res = @{}; $done = @{}
    foreach ($a in @($script:State.accounts)) {
        $dir = (Get-CodeDir $a).TrimEnd('\').ToLower()
        if ($done[$dir]) { $res[$a.id] = @(); continue }
        $done[$dir] = $true
        $res[$a.id] = @(Get-CodeSessions (Get-CodeDir $a))
    }
    return $res
}

# Ordre d'affichage : ce qui demande l'utilisateur d'abord
$SessionStates = @('waiting', 'done', 'busy')

function Get-SessionLabel([string]$status, [int]$n) {
    $t = T "status.$status"
    if ($n -gt 1) { $t += " ×$n" }
    return $t
}

function Get-SessionLine($s) {
    $l = (T "status.$($s.Status)") + " · $($s.Name) (" + (T "status.where.$($s.Where)") + ')'
    if ($s.Since -and $s.Status -ne 'open') { $l += ' · ' + $s.Since.ToString('HH:mm') }
    return $l
}

# Sessions a montrer sur la carte d'un compte : celles qui ont quelque chose a dire, les plus
# urgentes d'abord (attend > termine > en cours), puis les plus recentes
function Get-CardSessions($sess) {
    $rank = @{ waiting = 0; done = 1; busy = 2 }
    return @($sess | Where-Object { $_ -and $rank.ContainsKey($_.Status) } | Sort-Object @{ e = { $rank[$_.Status] } }, @{ e = { $_.Since }; Descending = $true })
}

# Notification a montrer (icone pres de l'horloge) : une session vient de finir ou se met a attendre
# une reponse. $prev = etats du passage precedent (cle de session -> etat), $null au premier passage :
# on note seulement ce qui est deja la. Pas pour l'onglet Code de l'app Claude (elle previent deja).
# S'il y en a plusieurs, la derniere (une notification remplace la precedente).
# $prevBusy (cle -> debut du travail) donne la duree : "a fini apres 12 min".
function Get-SessionAlert($prev, $all, $prevBusy = @{}) {
    $seen = @{}; $busy = @{}; $alert = $null
    if (-not $prevBusy) { $prevBusy = @{} }
    foreach ($a in @($script:State.accounts)) {
        foreach ($s in @($all[$a.id] | Where-Object { $_ })) {
            $seen[$s.Key] = $s.Status
            # Debut du travail : quand la session est passee "en cours" (garde tant qu'elle y reste)
            if ($s.Status -eq 'busy') { $busy[$s.Key] = $(if ($prevBusy[$s.Key]) { $prevBusy[$s.Key] } elseif ($s.Since) { $s.Since } else { Get-Date }) }
            if ($null -eq $prev -or $s.Desktop) { continue }
            $p = $prev[$s.Key]
            $text = $null; $dur = $null
            if ($s.Status -eq 'waiting' -and $p -ne 'waiting') { $text = T 'notif.waiting' $s.Name }
            elseif ($p -eq 'busy' -and $s.Status -in 'done', 'open') {
                $text = T 'notif.done' $s.Name
                if ($prevBusy[$s.Key]) { $end = $(if ($s.Since) { $s.Since } else { Get-Date }); if ($end -gt $prevBusy[$s.Key]) { $dur = $end - $prevBusy[$s.Key] } }
            }
            if ($text) { $alert = [pscustomobject]@{ Account = $a; Session = $s; Text = $text; Duration = $dur; Kind = $(if ($s.Status -eq 'waiting') { 'waiting' } else { 'done' }) } }
        }
    }
    return [pscustomobject]@{ Seen = $seen; Busy = $busy; Alert = $alert }
}

# Ramene devant la fenetre ou tourne une session : on remonte claude -> shell -> terminal jusqu'au
# premier processus qui a une fenetre (Windows Terminal : la fenetre, pas l'onglet precis).
function Initialize-FocusApi {
    if (-not ('CS.Focus' -as [type])) {
        Add-Type -Name Focus -Namespace CS -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h, int c);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
'@
    }
}
function Show-SessionWindow([int]$procId) {
    Initialize-FocusApi
    $h = Find-SessionWindow $procId
    if ($h -eq [IntPtr]::Zero) { return $false }
    if ([CS.Focus]::IsIconic($h)) { [void][CS.Focus]::ShowWindowAsync($h, 9) }
    return [CS.Focus]::SetForegroundWindow($h)
}
# La session est-elle sous les yeux ? (sa fenetre est au premier plan et aucune autre session n'y tourne :
# dans Windows Terminal, plusieurs onglets partagent une fenetre et on ne sait pas lequel est affiche)
function Test-SessionInFront($s, $all) {
    Initialize-FocusApi
    $fg = [CS.Focus]::GetForegroundWindow()
    $h = Find-SessionWindow $s.Pid
    if ($h -eq [IntPtr]::Zero -or $h -ne $fg) { return $false }
    foreach ($list in @($all.Values)) {
        foreach ($o in @($list | Where-Object { $_ -and $_.Pid -ne $s.Pid -and -not $_.Desktop })) { if ((Find-SessionWindow $o.Pid) -eq $h) { return $false } }
    }
    return $true
}
function Find-SessionWindow([int]$procId) {
    $h = [IntPtr]::Zero
    $id = $procId
    for ($i = 0; $i -lt 8 -and $id -gt 4; $i++) {
        $p = Get-Process -Id $id -ErrorAction SilentlyContinue
        if (-not $p -or $p.ProcessName -in 'explorer', 'svchost', 'services') { break }
        if ($id -ne $procId -and $p.MainWindowHandle -ne [IntPtr]::Zero) { $h = $p.MainWindowHandle; break }
        $id = [int](Get-CimInstance Win32_Process -Filter "ProcessId=$id" -ErrorAction SilentlyContinue).ParentProcessId
    }
    # Terminal ouvert par Windows (Executer, explorateur) puis confie a Windows Terminal : le terminal
    # n'est pas un parent. S'il n'y a qu'une fenetre Windows Terminal, c'est forcement elle.
    if ($h -eq [IntPtr]::Zero) {
        $wt = @(Get-Process WindowsTerminal -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero })
        if ($wt.Count -eq 1) { $h = $wt[0].MainWindowHandle }
    }
    return $h
}

# --- Notifications Windows (Claude Code a fini / attend ta reponse) ---
# Vraie notification Windows au nom de Claude Switch (son icone, un bouton Ouvrir, regroupees par compte
# dans le centre de notifications). Le clic passe par l'adresse claudeswitch:focus/<pid> : Windows relance
# Claude Switch avec -Focus, qui ramene la fenetre de la session puis s'arrete. Seule la copie installee
# s'enregistre (nom, icone, adresse) ; ailleurs, ou si Windows refuse, ancienne bulle de l'icone.
$ToastAppId = 'ClaudeSwitch.App'
function Register-Notifications {
    $cls = 'HKCU:\Software\Classes'
    $k = "$cls\AppUserModelId\$ToastAppId"
    New-Item -Path $k -Force | Out-Null
    Set-ItemProperty $k -Name DisplayName -Value 'Claude Switch'
    Set-ItemProperty $k -Name IconUri -Value (Join-Path $AppDir 'ClaudeSwitch.png')
    $p = "$cls\claudeswitch"
    New-Item -Path "$p\shell\open\command" -Force | Out-Null
    Set-ItemProperty $p -Name '(default)' -Value 'URL:Claude Switch'
    Set-ItemProperty $p -Name 'URL Protocol' -Value ''
    Set-ItemProperty "$p\shell\open\command" -Name '(default)' -Value "`"$PsExe`" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $AppDir 'ClaudeSwitch.ps1')`" -Focus `"%1`""
    # Windows 11 ignore souvent le nom du registre et affiche "ClaudeSwitch.App" sans icone : il prend
    # le nom et l'icone du raccourci du menu Demarrer qui porte le meme identifiant.
    $lnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Switch.lnk'
    if (Test-Path -LiteralPath $lnk) {
        try { if ((Get-ShortcutAppId $lnk) -ne $ToastAppId) { Set-ShortcutAppId $lnk $ToastAppId } }
        catch { Write-Log "Identifiant du raccourci : $_" }
    }
}
function Initialize-ShortcutApi {
    if ('CsLnk.Tool' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CsLnk {
  [ComImport, Guid("00021401-0000-0000-C000-000000000046")] class ShellLink {}
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("0000010b-0000-0000-C000-000000000046")]
  interface IPersistFile { void GetClassID(out Guid c); [PreserveSig] int IsDirty();
    void Load([MarshalAs(UnmanagedType.LPWStr)] string f, uint m);
    void Save([MarshalAs(UnmanagedType.LPWStr)] string f, bool r);
    void SaveCompleted([MarshalAs(UnmanagedType.LPWStr)] string f); void GetCurFile(out IntPtr f); }
  [StructLayout(LayoutKind.Sequential, Pack = 4)] public struct PropKey { public Guid fmtid; public uint pid; }
  [StructLayout(LayoutKind.Explicit)] public struct PropVariant {
    [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(16)] public IntPtr p2; }
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
  interface IPropertyStore { void GetCount(out uint c); void GetAt(uint i, out PropKey k);
    void GetValue(ref PropKey k, out PropVariant v); void SetValue(ref PropKey k, ref PropVariant v); void Commit(); }
  public static class Tool {
    [DllImport("ole32.dll")] static extern int PropVariantClear(ref PropVariant v);
    static PropKey Key() { var k = new PropKey(); k.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"); k.pid = 5; return k; }
    public static string Get(string lnk) {
      var o = new ShellLink(); ((IPersistFile)o).Load(lnk, 0);
      var k = Key(); PropVariant v; ((IPropertyStore)o).GetValue(ref k, out v);
      string r = v.vt == 31 ? Marshal.PtrToStringUni(v.p) : null; PropVariantClear(ref v); Marshal.ReleaseComObject(o); return r;
    }
    public static void Set(string lnk, string id) {
      var o = new ShellLink(); ((IPersistFile)o).Load(lnk, 2);
      var k = Key(); var v = new PropVariant(); v.vt = 31; v.p = Marshal.StringToCoTaskMemUni(id);
      var s = (IPropertyStore)o; s.SetValue(ref k, ref v); s.Commit();
      ((IPersistFile)o).Save(lnk, true); PropVariantClear(ref v); Marshal.ReleaseComObject(o);
    }
  }
}
'@
}
function Get-ShortcutAppId([string]$lnk) { Initialize-ShortcutApi; return [CsLnk.Tool]::Get($lnk) }
function Set-ShortcutAppId([string]$lnk, [string]$id) { Initialize-ShortcutApi; [CsLnk.Tool]::Set($lnk, $id) }
function Format-Duration([TimeSpan]$d) {
    $m = [int][Math]::Round($d.TotalMinutes)
    if ($m -lt 1) { return T 'notif.lessmin' }
    if ($m -lt 60) { return T 'unit.min' $m }
    return T 'unit.hmin' ([int][Math]::Floor($m / 60)) ('{0:00}' -f ($m % 60))
}
# Notification courte, lisible d'un coup d'oeil : la session en gras, ce qui s'est passe, le compte en petit
function Get-AlertTitle($alert) {
    if ($alert.Session.Name) { return [string]$alert.Session.Name }
    if ($alert.Session.Cwd) { return (Split-Path ([string]$alert.Session.Cwd) -Leaf) }
    return [string]$alert.Text
}
function Get-AlertStatus($alert) {
    if ($alert.Kind -eq 'waiting') { return T 'notif.s.waiting' }
    if ($alert.Duration -and $alert.Duration.TotalSeconds -ge 60) { return T 'notif.s.donein' (Format-Duration $alert.Duration) }
    return T 'notif.s.done'
}
# Detail d'une alerte : sa question (attend) ou le debut de sa derniere reponse (fini)
function Get-AlertDetail($alert) {
    $rp = $alert.Session.Reply
    if (-not $rp) { return '' }
    if ($alert.Kind -eq 'waiting') { if ($rp.Ask) { return $rp.Ask } else { return $rp.Last } }
    return $rp.Last
}
function New-ToastXml($alert) {
    $e = { param($t) [Security.SecurityElement]::Escape([string]$t) }
    $go = "claudeswitch:focus/$([int]$alert.Session.Pid)"
    $x = '<toast launch="' + (& $e $go) + '" activationType="protocol">'
    $x += '<visual><binding template="ToastGeneric"><text hint-maxLines="1">' + (& $e (Get-AlertTitle $alert)) + '</text>'
    $x += '<text>' + (& $e (Get-AlertStatus $alert)) + '</text>'
    $rt = Get-AlertDetail $alert
    if ($rt) { $x += '<text hint-maxLines="2">' + (& $e $rt) + '</text>' }
    $x += '<text placement="attribution">' + (& $e $alert.Account.name) + '</text>'
    $x += '</binding></visual>' + $(if ($script:ToastSilent) { '<audio silent="true"/>' } else { '' }) + '<actions><action content="' + (& $e (T 'notif.open')) + '" activationType="protocol" arguments="' + (& $e $go) + '"/></actions></toast>'
    return $x
}
function Send-ToastXml([string]$xml, [string]$group) {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
    $doc.LoadXml($xml)
    $t = New-Object Windows.UI.Notifications.ToastNotification $doc
    $t.Group = $group
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($ToastAppId).Show($t)
}
function Show-CodeToast($alert) { Send-ToastXml (New-ToastXml $alert) ([string]$alert.Account.id) }

# --- Quota : alertes et compte qui a le plus de marge ---
$QuotaHigh = 90
# Charge d'un compte : la plus haute des deux fenetres connues ($null si rien de connu)
function Get-QuotaLoad($q) {
    if (-not $q) { return $null }
    $v = @($q.FiveHour, $q.Week | Where-Object { $null -ne $_ })
    if (-not $v.Count) { return $null }
    return [int]($v | Measure-Object -Maximum).Maximum
}
# "5 h 72 % · semaine 10 %" (menu de l'icone)
function Format-QuotaShort($q) {
    if (-not $q) { return '' }
    $p = @()
    if ($null -ne $q.FiveHour) { $p += (T 'quota.fh') + ' ' + (T 'quota.pct' $q.FiveHour) }
    if ($null -ne $q.Week) { $p += (T 'quota.week') + ' ' + (T 'quota.pct' $q.Week) }
    return ($p -join ' · ')
}
# Le compte qui a le plus de marge (sauf $exceptId), parmi ceux dont le quota est connu et sous la limite
function Get-BestAccount($quotas, [string]$exceptId = '') {
    $best = $null; $bestLoad = 101
    foreach ($a in @($script:State.accounts)) {
        if ($a.id -eq $exceptId) { continue }
        $l = Get-QuotaLoad $quotas[$a.id]
        if ($null -ne $l -and $l -lt $QuotaHigh -and $l -lt $bestLoad) { $best = $a; $bestLoad = $l }
    }
    return $best
}
# Alertes de quota (icone pres de l'horloge) : un compte passe a 90 % ou plus d'une fenetre (5 h ou
# semaine), puis son quota revient (heure de remise a zero passee). $prev = etat du passage precedent
# (id -> High, Window, Reset), $null au premier passage : on note seulement.
function Get-QuotaAlerts($prev, $quotas, [datetime]$now = (Get-Date)) {
    $state = @{}; $alerts = @()
    foreach ($a in @($script:State.accounts)) {
        $q = $quotas[$a.id]
        $win = $null; $pct = $null; $reset = $null
        if ($q -and $null -ne $q.Week -and $q.Week -ge $QuotaHigh) { $win = 'week'; $pct = $q.Week; $reset = $q.WeekReset }
        elseif ($q -and $null -ne $q.FiveHour -and $q.FiveHour -ge $QuotaHigh) { $win = 'fh'; $pct = $q.FiveHour; $reset = $q.FiveHourReset }
        $p = $(if ($prev) { $prev[$a.id] } else { $null })
        $s = @{ High = [bool]$win; Window = $win; Reset = $reset; At = $(if ($q) { $q.At } else { $null }) }
        if (-not $win -and $p -and $p.High) {
            # Toujours sous la limite tant que l'heure de remise a zero n'est pas passee, sauf si un releve
            # plus recent dit deja le contraire (l'heure deduite peut avoir quelques minutes de retard)
            $fresh = [bool]($q -and $q.At -and $p.At -and $q.At -gt $p.At)
            if ($p.Reset -and $now -lt $p.Reset -and -not $fresh) { $s = $p }
            elseif ($p.Reset -or $fresh) { $alerts += [pscustomobject]@{ Account = $a; Kind = 'back'; Window = $p.Window; Pct = $null; Reset = $null } }
        }
        if ($win -and $prev -and -not ($p -and $p.High -and $p.Window -eq $win)) {
            $alerts += [pscustomobject]@{ Account = $a; Kind = 'high'; Window = $win; Pct = $pct; Reset = $reset }
        }
        $state[$a.id] = $s
    }
    return [pscustomobject]@{ State = $state; Alerts = $alerts }
}
function Get-QuotaAlertText($alert, $quotas) {
    if ($alert.Kind -eq 'back') { return [pscustomobject]@{ Title = (T 'quota.alert.back'); Body = '' } }
    $title = T "quota.alert.$($alert.Window)" $alert.Pct
    $body = @()
    if ($alert.Reset) {
        $ci = [Globalization.CultureInfo]::GetCultureInfo($script:Lang)
        $fmt = $(if ($alert.Reset.Date -eq (Get-Date).Date) { 't' } else { 'ddd HH:mm' })
        $body += T 'quota.alert.reset' $alert.Reset.ToString($fmt, $ci)
    }
    $b = Get-BestAccount $quotas $alert.Account.id
    if ($b) { $body += T 'quota.alert.best' $b.name }
    return [pscustomobject]@{ Title = $title; Body = ($body -join ' · ') }
}
function New-QuotaToastXml($alert, $quotas) {
    $e = { param($t) [Security.SecurityElement]::Escape([string]$t) }
    $tx = Get-QuotaAlertText $alert $quotas
    $x = '<toast launch="claudeswitch:open" activationType="protocol"><visual><binding template="ToastGeneric">'
    $x += '<text hint-maxLines="1">' + (& $e $tx.Title) + '</text>'
    if ($tx.Body) { $x += '<text>' + (& $e $tx.Body) + '</text>' }
    $x += '<text placement="attribution">' + (& $e $alert.Account.name) + '</text>'
    $x += '</binding></visual></toast>'
    return $x
}

# --- Reglages Claude Code partages : ceux d'un compte principal recopies sur les autres ---
# Autorisations, modele, variables (settings.json), consignes personnelles (CLAUDE.md), raccourcis.
# Aucun ne contient la connexion. Sens unique, quand le fichier du principal est plus recent et
# different ($force : au choix du principal, meme si l'autre est plus recent). L'ancien est sauvegarde.
$SharedSettingFiles = $SharedCodeFiles
function Get-SettingsMaster { $id = [string](Get-Setting 'settingsMaster' ''); if ($id) { return (Get-Acc $id) } }
function Sync-SharedSettings([switch]$Force) {
    $m = Get-SettingsMaster
    if (-not $m) { return 0 }
    $from = (Get-CodeDir $m).TrimEnd('\')
    $n = 0
    foreach ($a in @($script:State.accounts)) {
        $to = (Get-CodeDir $a).TrimEnd('\')
        if ($a.id -eq $m.id -or $to -eq $from) { continue }
        $bak = $null
        foreach ($f in $SharedSettingFiles) {
            $src = Join-Path $from $f
            if (-not (Test-Path -LiteralPath $src)) { continue }
            $dst = Join-Path $to $f
            if (Test-Path -LiteralPath $dst) {
                if (-not $Force -and (Get-Item -LiteralPath $dst).LastWriteTimeUtc -ge (Get-Item -LiteralPath $src).LastWriteTimeUtc) { continue }
                if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($src)) -eq [Convert]::ToBase64String([IO.File]::ReadAllBytes($dst))) { continue }
                if (-not $bak) {
                    $bak = Join-Path $BackupRoot ("reglages-$($a.id)-" + (Stamp))
                    for ($i = 2; Test-Path $bak; $i++) { $bak = Join-Path $BackupRoot ("reglages-$($a.id)-$i-" + (Stamp)) }
                    New-Item -ItemType Directory -Force -Path $bak | Out-Null
                }
                Copy-Item -LiteralPath $dst (Join-Path $bak $f) -Force
            }
            New-Item -ItemType Directory -Force -Path $to | Out-Null
            Copy-Item -LiteralPath $src $dst -Force
            Write-Log "Reglages Claude Code : $f de $($m.name) recopie sur $($a.name)"
            $n++
        }
    }
    return $n
}

# --- Terminal Claude Code par compte ---
# Ouvre Claude Code dans un terminal sur le dossier Claude Code d'un compte (CLAUDE_CONFIG_DIR propre a
# ce terminal) : sans basculer Claude Desktop, et a cote d'autres terminaux sur d'autres comptes.
# La connexion est gardee par Claude Code dans ce dossier : une seule fois par compte.
# -Any : aussi celui range avec un compte au repos (usage court seulement : il generait une bascule)
function Find-ClaudeCli([switch]$Any) {
    # Pas l'app Claude elle-meme, qui s'appelle aussi claude.exe
    $c = Get-Command claude -All -CommandType Application -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch '\\(WindowsApps|AnthropicClaude|claude-desktop|Programs\\Claude)\\' } | Select-Object -First 1
    if ($c) { return $c.Source }
    foreach ($f in (Join-Path $env:USERPROFILE '.local\bin\claude.exe'), (Join-Path $env:APPDATA 'npm\claude.cmd')) { if (Test-Path -LiteralPath $f) { return $f } }
    # Celui fourni avec Claude Desktop, selon la facon dont l'app est installee
    $dirs = @([string]$script:State.dataDir, (Join-Path $env:LOCALAPPDATA 'Claude-Data\*'), (Join-Path $env:APPDATA 'Claude'), (Join-Path $env:LOCALAPPDATA 'Packages\*Claude*\LocalCache\Roaming\Claude'))
    $best = Find-BundledCli $dirs
    if (-not $best -and $Any) { $best = Find-BundledCli @(Join-Path $DeskStash '*') }
    return $best
}
# Claude Code le plus recent dans claude-code\<version>\ (ou un dossier plus bas)
function Find-BundledCli([string[]]$dirs) {
    $best = $null; $bestV = $null
    foreach ($d in @($dirs | Where-Object { $_ })) {
        foreach ($f in @(Get-ChildItem (Join-Path $d 'claude-code\*\claude.exe'), (Join-Path $d 'claude-code\*\*\claude.exe') -ErrorAction SilentlyContinue)) {
            if ($f.FullName -notmatch '\\claude-code\\([\d.]+)\\') { continue }
            $v = $null; if (-not [version]::TryParse($Matches[1], [ref]$v)) { continue }
            if (-not $bestV -or $v -gt $bestV) { $best = $f.FullName; $bestV = $v }
        }
    }
    return $best
}
$ClaudeEnvPattern = '^(CLAUDECODE|CLAUDE_CODE_|CLAUDE_AGENT_SDK_|CLAUDE_PID$|CLAUDE_PREVIEW_|ANTHROPIC_|MCP_CONNECTION_|MCP_SERVER_)'
# Claude Code lance sans fenetre pour un compte (dessin d'un accessoire, lecture du quota)
function New-ClaudeStart([string]$cli, [string]$cliArgs, $acc, [string]$work) {
    $si = New-Object Diagnostics.ProcessStartInfo($cli, $cliArgs)
    $si.UseShellExecute = $false; $si.CreateNoWindow = $true; $si.WorkingDirectory = $work
    $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true
    $si.StandardOutputEncoding = [Text.Encoding]::UTF8; $si.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($k in @($si.EnvironmentVariables.Keys | Where-Object { $_ -match $ClaudeEnvPattern })) { if (-not [Environment]::GetEnvironmentVariable($k, 'User')) { $si.EnvironmentVariables.Remove($k) } }
    if ($acc -and $acc.codeDir) { $si.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = [string]$acc.codeDir } else { $si.EnvironmentVariables.Remove('CLAUDE_CONFIG_DIR') }
    return $si
}

# --- Quota demande a Claude Code (reglage "quotaAsk") ---
# Claude Desktop ne note parfois le quota qu'a son demarrage. Quand le dernier releve a vieilli, l'icone lance
# la commande /usage de Claude Code sur le compte : elle repond sans appeler de modele, donc sans quota.
# Garde-fou : une version de Claude Code qui la prendrait pour un message (reponse payante) ou qui ne connait
# pas ces options n'est plus jamais sollicitee. Etat partage avec la fenetre : quota-demande.json
$QuotaAskFile = Join-Path $Root 'quota-demande.json'
$QuotaAskArgs = '-p "/usage" --tools "" --strict-mcp-config --safe-mode --no-session-persistence --output-format json'
$script:QuotaJob = $null; $script:QuotaAsked = @{}
function Get-QuotaAskState {
    $s = Read-FileCached $QuotaAskFile { param($txt) $txt | ConvertFrom-Json }
    $h = @{ badCli = ''; login = @{} }
    if ($s) { $h.badCli = [string]$s.badCli; if ($s.login) { foreach ($p in $s.login.PSObject.Properties) { $h.login[$p.Name] = [string]$p.Value } } }
    return $h
}
function Save-QuotaAskState($h) { try { [IO.File]::WriteAllText($QuotaAskFile, (ConvertTo-Json $h -Compress -Depth 3)) } catch { Write-Log "Quota demande : $_" } }
function Get-FileMark([string]$f) { try { return "$((Get-Item -LiteralPath $f -Force -ErrorAction Stop).LastWriteTimeUtc.Ticks)" } catch { return '' } }
# Compte que Claude Code dit non connecte, tant que sa connexion n'a pas change
function Test-QuotaLogin($acc, $state = (Get-QuotaAskState)) {
    $m = $state.login[[string]$acc.id]
    return (-not $m -or $m -ne (Get-FileMark (Join-Path (Get-CodeDir $acc) '.credentials.json')))
}
# "Dec 7, 8:19pm", "Dec 10, 2pm" ou "8:19pm" (heure de ce PC) -> date, $null si illisible
function ConvertFrom-UsageReset([string]$s, [datetime]$now = (Get-Date)) {
    $s = ($s -replace '\s+at\s+', ', ' -replace '\s+', ' ').Trim(); $us = [Globalization.CultureInfo]::GetCultureInfo('en-US'); $d = [datetime]::MinValue
    foreach ($y in $now.Year, ($now.Year + 1)) {
        if ([datetime]::TryParseExact("$y $s", [string[]]('yyyy MMM d, h:mmtt', 'yyyy MMM d, htt'), $us, 'None', [ref]$d) -and $d -gt $now.AddDays(-1)) { return $d }
    }
    if ([datetime]::TryParseExact($now.ToString('yyyy-MM-dd ', $us) + $s, [string[]]('yyyy-MM-dd h:mmtt', 'yyyy-MM-dd htt'), $us, 'None', [ref]$d)) { if ($d -lt $now) { $d = $d.AddDays(1) }; return $d }
    return $null
}
# Reponse de /usage -> releve, comme celui de la ligne d'etat ($null si rien de reconnu)
function ConvertFrom-UsageText([string]$t, [datetime]$now = (Get-Date)) {
    $o = [ordered]@{ t = ([DateTimeOffset]$now).ToUnixTimeMilliseconds() }
    foreach ($w in @('fh', 'Current session'), @('sd', 'Current week(?: \(all models\))?')) {
        $m = [regex]::Match($t, "(?m)^\s*$($w[1]):\s*(\d{1,3}(?:\.\d+)?)\s?% used(?:[^\r\n]*?\bresets ([^\r\n(]+))?")
        if (-not $m.Success) { continue }
        $o[$w[0]] = [double]::Parse($m.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
        $r = $(if ($m.Groups[2].Success) { ConvertFrom-UsageReset $m.Groups[2].Value $now })
        if ($r) { $o["$($w[0])Reset"] = ([DateTimeOffset]$r).ToUnixTimeSeconds() }
    }
    if ($o.Contains('fh') -or $o.Contains('sd')) { return $o }
    return $null
}
function Start-QuotaAsk($acc, [string]$cli) {
    $work = Join-Path $CreationDir 'atelier'; New-Item -ItemType Directory -Force -Path $work | Out-Null   # dossier ignore par le suivi des sessions
    $p = [Diagnostics.Process]::Start((New-ClaudeStart $cli $QuotaAskArgs $acc $work))
    try { $p.PriorityClass = 'BelowNormal' } catch {}
    $script:QuotaJob = @{ Proc = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync(); Start = (Get-Date); Acc = $acc; Cli = "$cli|$(Get-FileMark $cli)"; Cred = (Get-FileMark (Join-Path (Get-CodeDir $acc) '.credentials.json')) }
    $p.StandardInput.Close()
}
# Fin d'une demande : 'wait', 'ok', 'login', 'bad' (version a ne plus solliciter) ou 'fail'
function Complete-QuotaAsk {
    $j = $script:QuotaJob
    if (-not $j.Proc.HasExited -or -not $j.Out.IsCompleted -or -not $j.Err.IsCompleted) {
        if (((Get-Date) - $j.Start).TotalSeconds -lt 60) { return 'wait' }
        try { $j.Proc.Kill() } catch {}; $script:QuotaJob = $null; return 'fail'
    }
    $script:QuotaJob = $null; $out = [string]$j.Out.Result; $err = [string]$j.Err.Result; $o = $null
    try { $o = @($out | ConvertFrom-Json)[-1] } catch {}
    $st = Get-QuotaAskState
    if ($err -match 'unknown option' -or ($o -and ([double]$o.total_cost_usd -gt 0 -or [double]$o.duration_api_ms -gt 0))) {
        $st.badCli = $j.Cli; Save-QuotaAskState $st; Write-Log 'Quota demande : cette version de Claude Code ne sait pas repondre, plus demandee'; return 'bad'
    }
    $text = $(if ($o) { [string]$o.result } else { '' })
    # Sans abonnement connecte, /usage montre le cout de la session ("Estimated cost") a la place du quota
    if ("$text $err" -match '(?i)not logged in|/login|authenticat|oauth' -or ($text -match '(?m)^\s*Estimated cost:' -and $text -notmatch '% used')) { $st.login[[string]$j.Acc.id] = $j.Cred; Save-QuotaAskState $st; Write-Log "Quota demande : $($j.Acc.name) pas connecte a Claude Code"; return 'login' }
    $u = $(if ($o -and -not $o.is_error) { ConvertFrom-UsageText $text })
    if (-not $u) { return 'fail' }
    if ($st.login.ContainsKey([string]$j.Acc.id)) { $st.login.Remove([string]$j.Acc.id); Save-QuotaAskState $st }
    $f = Get-TermUsageFile $j.Acc; $tmp = "$f.ask.tmp"
    [IO.File]::WriteAllText($tmp, ($u | ConvertTo-Json -Compress)); Move-Item -LiteralPath $tmp $f -Force
    return 'ok'
}
# Une demande a la fois : compte utilise, releve de plus de 10 min ; les autres, de plus d'une heure.
# Echec : pas avant 2 h. Non connecte : des que la connexion change.
function Update-QuotaAsk([datetime]$now = (Get-Date)) {
    if ($script:QuotaJob) {
        $id = [string]$script:QuotaJob.Acc.id; $r = Complete-QuotaAsk
        if ($r -eq 'fail') { $script:QuotaAsked[$id] = $now.AddHours(2); Write-Log 'Quota demande : pas de reponse lisible' }
        return $r
    }
    if (-not (Get-Setting 'quotaAsk' $true) -or ($script:Ctx -and ($script:Ctx.Away -or $script:Ctx.Eco))) { return '' }
    $due = @(foreach ($a in @(Get-CreationAccounts)) {
            if ($script:QuotaAsked[[string]$a.id] -gt $now) { continue }
            $max = $(if ($a.id -in $script:State.desktopActive, $script:State.codeActive) { 10 } else { 60 })
            $q = Get-AccountQuota $a $now
            if (-not $q -or ($now - $q.At).TotalMinutes -ge $max) { [pscustomobject]@{ Acc = $a; Max = $max } }
        })
    if (-not $due.Count) { return '' }
    $st = Get-QuotaAskState
    $d = @($due | Where-Object { Test-QuotaLogin $_.Acc $st } | Sort-Object Max)[0]
    if (-not $d) { return '' }
    $cli = Find-ClaudeCli
    if (-not $cli -or $st.badCli -eq "$cli|$(Get-FileMark $cli)") { return '' }
    $script:QuotaAsked[[string]$d.Acc.id] = $now.AddMinutes($d.Max)
    Start-QuotaAsk $d.Acc $cli
    return 'start'
}
# Options de Claude Code pour les terminaux : modele et effort choisis dans les reglages, et ligne d'etat
# qui note le quota du compte (rate_limits, fourni par Claude Code lui-meme a sa ligne d'etat)
$TermModels = @('', 'opus', 'sonnet', 'haiku')
$TermEfforts = @('', 'low', 'medium', 'high', 'xhigh', 'max')
function Get-TerminalArgs($acc) {
    $a = @()
    $m = [string](Get-Setting 'termModel' ''); if ($TermModels -contains $m -and $m) { $a += '--model', $m }
    $e = [string](Get-Setting 'termEffort' ''); if ($TermEfforts -contains $e -and $e) { $a += '--effort', $e }
    $sl = Get-StatusLineSettings $acc
    if ($sl) { $a += '--settings', $sl }
    return $a
}
# Nom de la session Claude Code ouverte (vu dans la liste /resume et la case du prompt) : dossier +
# date et heure, pour les distinguer au lieu du meme nom herite de la conversation d'origine.
function Get-TerminalName($acc, [string]$dir) {
    $leaf = $(try { Split-Path -Path $dir -Leaf } catch { '' }); if (-not $leaf) { $leaf = [string]$dir }
    $ci = $(try { [Globalization.CultureInfo]::GetCultureInfo([string]$script:Lang) } catch { [Globalization.CultureInfo]::CurrentCulture })
    return (($leaf + ' · ' + (Get-Date).ToString('d MMM HH:mm', $ci)) -replace '\s+', ' ').Trim()
}
# Fichier ou la ligne d'etat d'un terminal note le quota du compte
function Get-TermUsageFile($acc) { Join-Path (Get-CodeDir $acc) 'claudeswitch-usage.json' }
# Ligne d'etat de Claude Switch, sauf si l'utilisateur a deja la sienne (on ne la remplace jamais)
function Get-StatusLineSettings($acc) {
    foreach ($f in (Join-Path (Get-CodeDir $acc) 'settings.json'), (Join-Path $CodeHome 'settings.json')) {
        if ((Test-Path $f) -and ([IO.File]::ReadAllText($f) -match '"statusLine"')) { return '' }
    }
    $tdir = Join-Path $Root 'terminal'; New-Item -ItemType Directory -Force -Path $tdir | Out-Null
    $sl = Join-Path $tdir 'statusline.ps1'
    $code = @'
# Ligne d'etat des terminaux ouverts par Claude Switch (ecrit par l'app) : affiche le compte et son quota,
# et le note pour la carte du compte. Claude Code donne rate_limits a sa ligne d'etat (abonnements Pro/Max).
param([string]$Out, [string]$Name, [string]$L5, [string]$LW, [string]$Color)
[Console]::InputEncoding = [Text.Encoding]::UTF8; [Console]::OutputEncoding = [Text.Encoding]::UTF8
# Pastille de la couleur du compte devant son nom (une image n'est pas possible dans un terminal)
if ($Color -match '^#([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})$') {
    $e = [char]27; $Name = "$e[38;2;$([Convert]::ToInt32($Matches[1], 16));$([Convert]::ToInt32($Matches[2], 16));$([Convert]::ToInt32($Matches[3], 16))m$([char]0x25CF)$e[0m $Name"
}
try { $j = [Console]::In.ReadToEnd() | ConvertFrom-Json } catch { $Name; return }
$parts = @($Name)
if ($j.model.display_name) { $parts += [string]$j.model.display_name }
$rl = $j.rate_limits
function Get-Pct($w) { foreach ($p in 'used_percentage', 'utilization') { if ($null -ne $w.$p) { return [double]$w.$p } }; return $null }
if ($rl) {
    $o = [ordered]@{ t = [DateTimeOffset]::Now.ToUnixTimeMilliseconds() }
    $fh = Get-Pct $rl.five_hour; $sd = Get-Pct $rl.seven_day
    if ($null -ne $fh) { $o.fh = $fh; $o.fhReset = $rl.five_hour.resets_at; $parts += "$L5 $([int][Math]::Round($fh)) %" }
    if ($null -ne $sd) { $o.sd = $sd; $o.sdReset = $rl.seven_day.resets_at; $parts += "$LW $([int][Math]::Round($sd)) %" }
    if ($o.Count -gt 1) {
        try { $tmp = "$Out.tmp"; [IO.File]::WriteAllText($tmp, ($o | ConvertTo-Json -Compress)); Move-Item $tmp $Out -Force } catch {}
    }
}
$parts -join ' · '
'@
    if (-not (Test-Path $sl) -or [IO.File]::ReadAllText($sl) -ne $code) { [IO.File]::WriteAllText($sl, $code, (New-Object Text.UTF8Encoding($true))) }
    $q = { param($t) ([string]$t) -replace '"', "'" }
    $cmd = "`"$PsExe`" -NoProfile -ExecutionPolicy Bypass -File `"$sl`" `"$(Get-TermUsageFile $acc)`" `"$(& $q $acc.name)`" `"$(T 'quota.fh')`" `"$(T 'quota.week')`" `"$($acc.color)`""
    $file = Join-Path $tdir "settings-$($acc.id).json"
    [IO.File]::WriteAllText($file, (@{ statusLine = @{ type = 'command'; command = $cmd } } | ConvertTo-Json -Depth 3), (New-Object Text.UTF8Encoding($false)))
    return $file
}
function New-TerminalScript($acc, [string]$dir, [string]$cli, [string[]]$cliArgs = @(), [switch]$Login) {
    $q = { param($t) "'" + ([string]$t -replace "'", "''") + "'" }
    $l = @("`$Host.UI.RawUI.WindowTitle = $(& $q ('Claude Code · ' + $acc.name))")
    # Variables laissees par une session Claude en cours (Claude Switch lance depuis Claude, ou Windows
    # Terminal demarre par elle) : ce terminal se croirait une sous-session (pas d'historique, mauvais compte).
    # On ne garde que celles que l'utilisateur a lui-meme definies dans Windows.
    $l += "foreach (`$v in @(Get-ChildItem Env: | Where-Object { `$_.Name -match '$ClaudeEnvPattern' })) { if (-not [Environment]::GetEnvironmentVariable(`$v.Name, 'User') -and -not [Environment]::GetEnvironmentVariable(`$v.Name, 'Machine')) { Remove-Item (`"Env:\`" + `$v.Name) } }"
    # Claude Code remplace sinon le titre par "Claude Code" : on garde le nom du compte
    $l += "`$env:CLAUDE_CODE_DISABLE_TERMINAL_TITLE = '1'"
    if ($acc.codeDir) { $l += "`$env:CLAUDE_CONFIG_DIR = $(& $q $acc.codeDir)" } else { $l += "Remove-Item Env:\CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue" }
    $l += "Set-Location -LiteralPath $(& $q $dir)"
    $hint = $(if ($acc.email) { T 'term.hint.email' $acc.name $acc.email } else { T 'term.hint' $acc.name })
    $l += "Write-Host $(& $q $hint) -ForegroundColor DarkGray"
    if (-not $Login) { $l += "Write-Host $(& $q (T 'term.resume')) -ForegroundColor DarkGray" }
    $l += "& $(& $q $cli)" + (@($cliArgs | ForEach-Object { ' ' + (& $q $_) }) -join '')
    if ($Login) { $l += 'if ($LASTEXITCODE) { [void](Read-Host) }' }   # echec : le message reste lisible
    return ($l -join "`r`n") + "`r`n"
}
# --- Connexion d'un compte a Claude Code, sans terminal a ouvrir ni dossier a choisir ---
# L'app Claude garde sa propre connexion : qui n'utilise que l'onglet Code doit se connecter une fois ici.
# C'est Claude Code lui-meme qui ouvre le navigateur et garde la connexion.
function Get-CodeEmail($acc) {
    $f = $(if ($acc -and $acc.codeDir) { Join-Path ([string]$acc.codeDir) '.claude.json' } else { Join-Path $env:USERPROFILE '.claude.json' })
    try { if ([IO.File]::ReadAllText($f) -match '"oauthAccount"\s*:\s*\{[^{}]*?"emailAddress"\s*:\s*"([^"]+)"') { return $Matches[1] } } catch {}
    return ''
}
function Get-CredMark($acc) { Get-FileMark (Join-Path (Get-CodeDir $acc) '.credentials.json') }
# Connecte, d'apres la presence du fichier de connexion et la derniere reponse de Claude Code
function Test-CodeReady($acc) { return ([bool](Get-CredMark $acc) -and (Test-QuotaLogin $acc)) }
function Set-CodeLoggedOut($acc) { if ($acc) { $st = Get-QuotaAskState; $st.login[[string]$acc.id] = Get-CredMark $acc; Save-QuotaAskState $st } }
function Start-CodeLogin($acc, [string]$cli) {
    $tdir = Join-Path $Root 'terminal'; $work = Join-Path $CreationDir 'atelier'
    foreach ($d in $tdir, $work, (Get-CodeDir $acc)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    $a = @('auth', 'login'); if ([string]$acc.email -match '^[\w.+-]+@[\w.-]+$') { $a += '--email', [string]$acc.email }
    $f = Join-Path $tdir "connexion-$($acc.id).ps1"
    [IO.File]::WriteAllText($f, (New-TerminalScript $acc $work $cli $a -Login), (New-Object Text.UTF8Encoding($true)))
    Write-Log "Connexion a Claude Code : $($acc.name)"
    return @{ Acc = $acc; Mark = (Get-CredMark $acc); Proc = (Start-Process $PsExe -ArgumentList "-NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$f`"" -WorkingDirectory $work -PassThru) }
}
# $null tant que c'est en cours ; 'ok', 'other' (connecte avec une autre adresse) ou 'fail' (fenetre fermee)
function Get-CodeLoginResult($job) {
    if (-not $job.Proc.HasExited) { return $null }
    $m = Get-CredMark $job.Acc
    if (-not $m -or $m -eq $job.Mark) { return 'fail' }
    $e = Get-CodeEmail $job.Acc
    if ($e -and $job.Acc.email -and $e -ne [string]$job.Acc.email) { return 'other' }
    return 'ok'
}
# Profils Windows Terminal (un par compte deja ouvert en terminal) : l'onglet prend l'image et la couleur
# du compte, et le menu de Windows Terminal propose d'ouvrir ces terminaux directement.
$WtFragmentDir = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\ClaudeSwitch'
function Get-TerminalProfileName($acc) { return ('Claude Switch - ' + $acc.name) -replace '["]', ' ' }
function Update-TerminalProfiles($acc, [string]$launcher) {
    $tdir = Join-Path $Root 'terminal'
    $list = @()
    foreach ($a in @($script:State.accounts) + @($acc)) {
        if (-not $a -or @($list | Where-Object { $_.id -eq $a.id }).Count) { continue }
        $l = $(if ($a.id -eq $acc.id) { $launcher } else { Join-Path $tdir "$($a.id).ps1" })
        if (-not (Test-Path -LiteralPath $l)) { continue }
        $p = [ordered]@{ name = (Get-TerminalProfileName $a); commandline = "`"$PsExe`" -NoExit -NoLogo -ExecutionPolicy Bypass -File `"$l`""; suppressApplicationTitle = $true }
        $p.icon = $(try { Get-TerminalIcon $a } catch { Join-Path $AppDir 'ClaudeSwitch.png' })
        if ($a.color -match '^#[0-9A-Fa-f]{6}$') { $p.tabColor = [string]$a.color }
        $list += [pscustomobject]@{ id = $a.id; p = $p }
    }
    New-Item -ItemType Directory -Force -Path $WtFragmentDir | Out-Null
    $json = (@{ profiles = @($list | ForEach-Object { $_.p }) } | ConvertTo-Json -Depth 4)
    $f = Join-Path $WtFragmentDir 'comptes.json'
    if (-not (Test-Path $f) -or [IO.File]::ReadAllText($f) -ne $json) { [IO.File]::WriteAllText($f, $json, (New-Object Text.UTF8Encoding($false))) }
    return (Get-TerminalProfileName $acc)
}
# Icone du terminal d'un compte : son image (ou sa couleur et son initiale) avec un petit badge
# terminal ">_" dans un coin. Fichier .ico (plusieurs tailles en PNG), refait si l'image change.
function New-TerminalIconImage($acc, [int]$size) {
    $bmp = New-Object Drawing.Bitmap($size, $size)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.InterpolationMode = 'HighQualityBicubic'; $g.TextRenderingHint = 'AntiAliasGridFit'
    $col = $(try { [Drawing.ColorTranslator]::FromHtml([string]$acc.color) } catch { [Drawing.Color]::FromArgb(183, 156, 255) })
    $r = New-Object Drawing.RectangleF(0, 0, ($size - 1), ($size - 1))
    $path = New-Object Drawing.Drawing2D.GraphicsPath; $path.AddEllipse($r)
    $drawn = $false
    if ($acc.avatar -and (Test-Path -LiteralPath $acc.avatar)) {
        try {
            $ms = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($acc.avatar))
            $img = [Drawing.Image]::FromStream($ms)
            $side = [Math]::Min($img.Width, $img.Height)
            $src = New-Object Drawing.Rectangle([int](($img.Width - $side) / 2), [int](($img.Height - $side) / 2), $side, $side)
            $g.SetClip($path); $g.DrawImage($img, $r, $src, [Drawing.GraphicsUnit]::Pixel); $g.ResetClip()
            $img.Dispose(); $ms.Dispose(); $drawn = $true
        } catch {}
    }
    if (-not $drawn) {
        $g.FillPath((New-Object Drawing.SolidBrush($col)), $path)
        $ini = ([string]$acc.name).Trim(); $ini = $(if ($ini) { $ini.Substring(0, 1).ToUpper() } else { '?' })
        $f = New-Object Drawing.Font('Segoe UI Semibold', [float]($size * 0.42), [Drawing.FontStyle]::Bold, [Drawing.GraphicsUnit]::Pixel)
        $sf = New-Object Drawing.StringFormat; $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
        $g.DrawString($ini, $f, (New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(26, 22, 34))), $r, $sf)
    }
    # Badge terminal en bas a droite : carre sombre arrondi, ">_" de la couleur du compte
    $b = [float]($size * 0.5); $x = $size - $b; $y = $size - $b; $rad = [float]($b * 0.28)
    $bp = New-Object Drawing.Drawing2D.GraphicsPath
    $bp.AddArc($x, $y, $rad * 2, $rad * 2, 180, 90); $bp.AddArc($x + $b - $rad * 2 - 1, $y, $rad * 2, $rad * 2, 270, 90)
    $bp.AddArc($x + $b - $rad * 2 - 1, $y + $b - $rad * 2 - 1, $rad * 2, $rad * 2, 0, 90); $bp.AddArc($x, $y + $b - $rad * 2 - 1, $rad * 2, $rad * 2, 90, 90); $bp.CloseFigure()
    $g.FillPath((New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(26, 22, 34))), $bp)
    $pw = [float][Math]::Max(1.2, $size * 0.055)
    $pen = New-Object Drawing.Pen($col, $pw); $pen.StartCap = 'Round'; $pen.EndCap = 'Round'; $pen.LineJoin = 'Round'
    $g.DrawLines($pen, [Drawing.PointF[]]@((New-Object Drawing.PointF(($x + $b * 0.24), ($y + $b * 0.3))), (New-Object Drawing.PointF(($x + $b * 0.46), ($y + $b * 0.5))), (New-Object Drawing.PointF(($x + $b * 0.24), ($y + $b * 0.7)))))
    $g.DrawLine($pen, ($x + $b * 0.54), ($y + $b * 0.72), ($x + $b * 0.78), ($y + $b * 0.72))
    $g.Dispose()
    return $bmp
}
function Get-TerminalIcon($acc) {
    $tdir = Join-Path $Root 'terminal'; New-Item -ItemType Directory -Force -Path $tdir | Out-Null
    # Le nom change avec l'image et la couleur : Windows garde les icones en cache par nom de fichier
    $sig = '{0}|{1}|{2}|{3}' -f $acc.avatar, $(if ($acc.avatar -and (Test-Path -LiteralPath $acc.avatar)) { (Get-Item -LiteralPath $acc.avatar).LastWriteTimeUtc.Ticks } else { 0 }), $acc.color, $acc.name
    $h = ([BitConverter]::ToString((New-Object Security.Cryptography.SHA1Managed).ComputeHash([Text.Encoding]::UTF8.GetBytes($sig))) -replace '-', '').Substring(0, 8).ToLower()
    $ico = Join-Path $tdir "icone-$($acc.id)-$h.ico"
    if (Test-Path -LiteralPath $ico) { return $ico }
    Get-ChildItem $tdir -Filter "icone-$($acc.id)-*.ico" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    $sizes = 16, 20, 24, 32, 40, 48, 64, 256
    $pngs = foreach ($s in $sizes) { $bm = New-TerminalIconImage $acc $s; $m = New-Object IO.MemoryStream; $bm.Save($m, [Drawing.Imaging.ImageFormat]::Png); $bm.Dispose(); , $m.ToArray() }
    $out = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter($out)
    $w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]$sizes.Count)
    $off = 6 + 16 * $sizes.Count
    for ($i = 0; $i -lt $sizes.Count; $i++) {
        $s = $sizes[$i]; $d = [byte]$(if ($s -ge 256) { 0 } else { $s })
        $w.Write($d); $w.Write($d); $w.Write([byte]0); $w.Write([byte]0); $w.Write([uint16]1); $w.Write([uint16]32)
        $w.Write([uint32]$pngs[$i].Length); $w.Write([uint32]$off); $off += $pngs[$i].Length
    }
    foreach ($p in $pngs) { $w.Write([byte[]]$p) }
    $w.Flush(); [IO.File]::WriteAllBytes($ico, $out.ToArray()); $w.Dispose()
    return $ico
}
# Fenetre du terminal : son propre bouton dans la barre des taches (au lieu d'etre empilee avec les
# autres fenetres Windows Terminal), avec l'icone du compte. Un petit processus cache attend que la
# fenetre apparaisse (son titre), lui donne un identifiant propre au compte et l'icone, puis la garde.
$TerminalLookScript = @'
param([string]$Title, [string]$Title2, [string]$Ico, [string]$AppId, [string]$Name, [string]$Relaunch)
Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
namespace CsWin {
  [StructLayout(LayoutKind.Sequential, Pack = 4)] public struct PropKey { public Guid fmtid; public uint pid; }
  [StructLayout(LayoutKind.Explicit)] public struct PropVariant {
    [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; [FieldOffset(16)] public IntPtr p2; }
  [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
  public interface IPropertyStore { void GetCount(out uint c); void GetAt(uint i, out PropKey k);
    void GetValue(ref PropKey k, out PropVariant v); void SetValue(ref PropKey k, ref PropVariant v); void Commit(); }
  public static class Look {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadImage(IntPtr i, string n, uint t, int cx, int cy, uint f);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    [DllImport("shell32.dll")] static extern int SHGetPropertyStoreForWindow(IntPtr h, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore s);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint ms, out IntPtr r);
    [DllImport("kernel32.dll")] static extern bool SetProcessWorkingSetSize(IntPtr p, IntPtr a, IntPtr b);
    // Rend la memoire du demarrage : ce processus reste tant que le terminal est ouvert
    public static void Trim() { SetProcessWorkingSetSize(System.Diagnostics.Process.GetCurrentProcess().Handle, (IntPtr)(-1), (IntPtr)(-1)); }
    static readonly List<IntPtr> wins = new List<IntPtr>();
    static string loaded = ""; static IntPtr big, small;
    // Un tour : fenetres du compte (gardees une fois trouvees, meme si leur titre change), icone reposee
    // si elle n'est plus la notre. Rend le nombre de fenetres ouvertes.
    public static int Step(string a, string b, string ico, string id, string name, string relaunch) {
      wins.RemoveAll(h => !IsWindow(h));
      var fresh = new List<IntPtr>();
      EnumWindows((h, l) => {
        if (wins.Contains(h) || !IsWindowVisible(h)) return true;
        var s = new StringBuilder(512); GetWindowText(h, s, 512); string t = s.ToString();
        if (t == a || (b.Length > 0 && t == b)) fresh.Add(h);
        return true; }, IntPtr.Zero);
      IntPtr oldBig = IntPtr.Zero, oldSmall = IntPtr.Zero; bool changed = ico != loaded;
      if (changed) {
        IntPtr nb = LoadImage(IntPtr.Zero, ico, 1, GetSystemMetrics(11), GetSystemMetrics(12), 0x10);
        IntPtr ns = LoadImage(IntPtr.Zero, ico, 1, GetSystemMetrics(49), GetSystemMetrics(50), 0x10);
        if (nb != IntPtr.Zero && ns != IntPtr.Zero) { oldBig = big; oldSmall = small; big = nb; small = ns; loaded = ico; } else changed = false;
      }
      wins.AddRange(fresh);
      foreach (IntPtr h in wins) {
        if (changed || fresh.Contains(h)) { try { Props(h, ico, id, name, relaunch); } catch {} }
        Icon(h, 1, big); Icon(h, 0, small);
      }
      if (oldBig != IntPtr.Zero) DestroyIcon(oldBig);
      if (oldSmall != IntPtr.Zero) DestroyIcon(oldSmall);
      return wins.Count;
    }
    static void Icon(IntPtr h, int kind, IntPtr want) {
      IntPtr cur, r;
      if (want == IntPtr.Zero || SendMessageTimeout(h, 0x7F, (IntPtr)kind, IntPtr.Zero, 2, 500, out cur) == IntPtr.Zero) return;
      if (cur != want) SendMessageTimeout(h, 0x80, (IntPtr)kind, want, 2, 500, out r);
    }
    static void Set(IPropertyStore s, uint pid, string v) {
      var k = new PropKey(); k.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"); k.pid = pid;
      var pv = new PropVariant(); pv.vt = 31; pv.p = Marshal.StringToCoTaskMemUni(v);
      s.SetValue(ref k, ref pv); Marshal.FreeCoTaskMem(pv.p);
    }
    static void Props(IntPtr h, string ico, string id, string name, string relaunch) {
      Guid iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"); IPropertyStore s;
      if (SHGetPropertyStoreForWindow(h, ref iid, out s) == 0) {
        // Windows refuse une valeur de plus de 255 caracteres : une commande trop longue est laissee de
        // cote, elle ne doit jamais empecher l'identifiant (c'est lui qui donne son bouton au compte)
        if (relaunch.Length <= 255) { try { Set(s, 2, relaunch); Set(s, 4, name); } catch {} }
        try { Set(s, 3, ico); } catch {}
        Set(s, 5, id);
        s.Commit(); Marshal.ReleaseComObject(s);
      }
    }
  }
}
"@
# Un seul gardien par compte : il s'occupe de toutes ses fenetres, les nouvelles comprises
$mx = New-Object Threading.Mutex($false, ("Local\$AppId." + $Title.GetHashCode()))
try { if (-not $mx.WaitOne(3000)) { return } } catch [Threading.AbandonedMutexException] {}
# Windows Terminal remet sa propre icone quand il veut (parfois bien apres l'ouverture), et une icone
# posee disparait avec le processus qui l'a chargee : on reste la tant qu'une fenetre est ouverte.
$start = Get-Date; $last = $start; $trim = $false
$icoDir = Split-Path -Path $Ico; $icoMask = (Split-Path -Path $Ico -Leaf) -replace '-[0-9a-f]{8}\.ico$', '-*.ico'
while (((Get-Date) - $last).TotalSeconds -lt 20) {
    # Image ou couleur du compte changee : le fichier a un nouveau nom
    if (-not [IO.File]::Exists($Ico)) { $f = @([IO.Directory]::GetFiles($icoDir, $icoMask))[0]; if ($f) { $Ico = $f } }
    try { if ([CsWin.Look]::Step($Title, $Title2, $Ico, $AppId, $Name, $Relaunch)) { $last = Get-Date } } catch {}
    $young = ((Get-Date) - $start).TotalSeconds -lt 20
    if (-not $young -and -not $trim) { $trim = $true; [GC]::Collect(); [CsWin.Look]::Trim() }
    Start-Sleep -Milliseconds $(if ($young) { 300 } else { 1500 })
}
$mx.ReleaseMutex()
'@
function Start-TerminalLook($acc, [string]$title, [string]$title2, [string]$relaunch) {
    $ico = Get-TerminalIcon $acc
    $tdir = Join-Path $Root 'terminal'
    $f = Join-Path $tdir 'fenetre.ps1'
    if (-not (Test-Path $f) -or [IO.File]::ReadAllText($f) -ne $TerminalLookScript) { [IO.File]::WriteAllText($f, $TerminalLookScript, (New-Object Text.UTF8Encoding($true))) }
    $q = { param($t) '"' + (([string]$t) -replace '"', '\"') + '"' }
    $args2 = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $(& $q $f) -Title $(& $q $title) -Title2 $(& $q $title2) -Ico $(& $q $ico) -AppId $(& $q "ClaudeSwitch.Terminal.$($acc.id)") -Name $(& $q $title) -Relaunch $(& $q $relaunch)"
    Start-Process $PsExe -ArgumentList $args2 -WindowStyle Hidden
}
# Conversations Claude Code d'un compte, les plus recentes d'abord : <dossier Claude Code>\projects\
# <dossier>\<id>.jsonl. Titre = nom donne (custom-title), sinon titre automatique (ai-title), sinon dernier
# message. Seuls le debut (dossier de travail) et la fin (titres, souvent repetes) des fichiers sont lus :
# certains font des dizaines de Mo.
# Avancement d'une session : la liste d'etapes que Claude se fait (TodoWrite dans le terminal, update_plan
# dans l'app), lue a la fin du fichier de la conversation. Seulement celle du tour en cours : on remonte
# depuis la fin et on s'arrete au dernier message de l'utilisateur. $null si pas de liste.
#   @{ Done; Total; Current (etape en cours) ; Items = @(@{ Text; Status }) }
function Get-JsonArrayAt([string]$s, [int]$start) {
    # Tableau JSON qui commence a $start ('[') : jusqu'au ']' correspondant, chaines comprises
    $depth = 0; $inStr = $false; $esc = $false
    for ($i = $start; $i -lt $s.Length; $i++) {
        $ch = $s[$i]
        if ($inStr) { if ($esc) { $esc = $false } elseif ($ch -eq [char]92) { $esc = $true } elseif ($ch -eq '"') { $inStr = $false }; continue }
        if ($ch -eq '"') { $inStr = $true }
        elseif ($ch -eq '[' -or $ch -eq '{') { $depth++ }
        elseif ($ch -eq ']' -or $ch -eq '}') { $depth--; if ($depth -eq 0) { return $s.Substring($start, $i - $start + 1) } }
    }
    return $null
}
function ConvertFrom-PlanTail([string]$text) {
    $lines = $text -split "`n"
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $l = $lines[$i]
        if (-not $l) { continue }
        # Message de l'utilisateur (pas un resultat d'outil) : la liste d'avant est celle d'un autre tour
        if ($l.Contains('"type":"user"') -and -not $l.Contains('"tool_result"') -and -not $l.Contains('"isMeta":true') -and
            ($l.Contains('"role":"user","content":"') -or $l.Contains('"role":"user","content":[{"type":"text"'))) { return $null }
        $m = [regex]::Match($l, '"name":"(TodoWrite|[A-Za-z0-9_]*update_plan)","input":\{"(todos|items)":\[')
        if (-not $m.Success) { continue }
        $arr = Get-JsonArrayAt $l ($m.Index + $m.Length - 1)
        if (-not $arr) { continue }
        $items = @(try { @($arr | ConvertFrom-Json) | ForEach-Object { $_ } } catch { })
        $items = @($items | Where-Object { $_ -and $_.content })
        if (-not $items.Count) { return $null }
        $cur = @($items | Where-Object { $_.status -eq 'in_progress' })[0]
        if (-not $cur) { $cur = @($items | Where-Object { $_.status -ne 'completed' })[0] }
        return [pscustomobject]@{
            Done = @($items | Where-Object { $_.status -eq 'completed' }).Count; Total = $items.Count
            Current = $(if ($cur) { if ($cur.status -eq 'in_progress' -and $cur.activeForm) { [string]$cur.activeForm } else { [string]$cur.content } } else { '' })
            Items = @($items | ForEach-Object { [pscustomobject]@{ Text = [string]$_.content; Status = [string]$_.status } })
        }
    }
    return $null
}
# Tests lances par Claude pendant le tour en cours (derniere commande de tests et son resultat) :
#   @{ Id ; Running (pas encore de resultat) ; Failed (-1 = echec sans nombre) ; Passed }
$TestCmdRx = '(^|[\s;&|(])((npm|pnpm|yarn|bun)\s+(run\s+)?test\b|pytest\b|npx\s+(jest|vitest)\b|(cargo|go|dotnet|deno)\s+test\b|mvn\b.*\btest\b|gradlew?\s+test\b|make\s+test\b|Invoke-Pester\b|phpunit\b|rspec\b|python3?\s+-m\s+unittest\b|-File\s+\S*Test[\w-]*\.ps1)'
function ConvertFrom-TestTail([string]$text) {
    $lines = $text -split "`n"; $results = @{}
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $l = $lines[$i]
        if (-not $l) { continue }
        if ($l.Contains('"type":"user"') -and -not $l.Contains('"tool_result"') -and -not $l.Contains('"isMeta":true') -and
            ($l.Contains('"role":"user","content":"') -or $l.Contains('"role":"user","content":[{"type":"text"'))) { return $null }
        foreach ($m in [regex]::Matches($l, '"tool_use_id":"([^"]+)"')) { $results[$m.Groups[1].Value] = $l }
        foreach ($m in [regex]::Matches($l, '"type":"tool_use","id":"([^"]+)","name":"(Bash|PowerShell)","input":\{"command":"((?:[^"\\]|\\.)*)"')) {
            # Les textes passes par <<'FIN' ... FIN ne sont pas des commandes
            $cmd = [regex]::Replace($m.Groups[3].Value, "<<-?'?(\w+)'?\\n.*?\\n\1(?=\\n|$)", '', 'Singleline')
            if ($cmd -notmatch $TestCmdRx) { continue }
            $id = $m.Groups[1].Value; $r = $results[$id]
            $o = [pscustomobject]@{ Id = $id; Running = -not $r; Failed = 0; Passed = 0 }
            if ($r) {
                $seg = $r.Substring($r.IndexOf('"tool_use_id":"' + $id + '"'))
                foreach ($x in [regex]::Matches($seg, '(\d+)\s+(failed|failing|en echec|en échec|échoués?|errors?)\b|(?i:failed):\s*(\d+)')) { $n = [int]$(if ($x.Groups[1].Success) { $x.Groups[1].Value } else { $x.Groups[3].Value }); if ($n -gt $o.Failed) { $o.Failed = $n } }
                foreach ($x in [regex]::Matches($seg, '(\d+)\s+(passed|passing|reussis|réussis)\b|(?i:passed):\s*(\d+)')) { $n = [int]$(if ($x.Groups[1].Success) { $x.Groups[1].Value } else { $x.Groups[3].Value }); if ($n -gt $o.Passed) { $o.Passed = $n } }
                if (-not $o.Failed -and $seg -match '^[^{]{0,4000}?"is_error":true') { $o.Failed = -1 }
            }
            return $o
        }
    }
    return $null
}
# Ce que Claude a dit en dernier pendant le tour en cours, et ce qu'il attend s'il attend :
#   @{ Last = debut de sa derniere reponse ; Ask = sa question (AskUserQuestion) ou l'outil qu'il veut lancer }
function ConvertFrom-JsonText([string]$s) { try { return [string](('"' + $s + '"') | ConvertFrom-Json) } catch { return $s } }
function Get-ShortText([string]$s, [int]$max = 140) {
    $s = ($s -replace '[*_`#>]+', '' -replace '\[([^\]]*)\]\([^)]*\)', '$1' -replace '\s+', ' ').Trim()
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max - 1).TrimEnd() + '…' }
    return $s
}
function ConvertFrom-ReplyTail([string]$text) {
    $lines = $text -split "`n"; $answered = @{}; $last = ''; $ask = ''
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $l = $lines[$i]
        if (-not $l) { continue }
        if ($l.Contains('"type":"user"') -and -not $l.Contains('"tool_result"') -and -not $l.Contains('"isMeta":true') -and
            ($l.Contains('"role":"user","content":"') -or $l.Contains('"role":"user","content":[{"type":"text"'))) { break }
        foreach ($m in [regex]::Matches($l, '"tool_use_id":"([^"]+)"')) { $answered[$m.Groups[1].Value] = $true }
        if (-not $l.Contains('"type":"assistant"')) { continue }
        # Outil lance sans resultat (le plus recent) : c'est ce qu'il attend
        if (-not $ask -and -not $last) {
            foreach ($m in [regex]::Matches($l, '"type":"tool_use","id":"([^"]+)","name":"([^"]+)","input":(\{.*?)(?=,"caller"|\}\],|\}\]\})')) {
                if ($answered[$m.Groups[1].Value]) { continue }
                $name = $m.Groups[2].Value; $in = $m.Groups[3].Value
                $q = [regex]::Match($in, '"question":"((?:[^"\\]|\\.)*)"')
                $cmd = [regex]::Match($in, '"(command|file_path|url|pattern)":"((?:[^"\\]|\\.)*)"')
                if ($name -match 'AskUserQuestion' -and $q.Success) { $ask = Get-ShortText (ConvertFrom-JsonText $q.Groups[1].Value) }
                elseif ($cmd.Success) { $ask = T 'reply.tool' $name (Get-ShortText ((ConvertFrom-JsonText $cmd.Groups[2].Value) -split "`n")[0] 90) }
                else { $ask = T 'reply.tool' $name '' }
            }
        }
        if (-not $last) {
            $tm = @([regex]::Matches($l, '"type":"text","text":"((?:[^"\\]|\\.)*)"'))
            if ($tm.Count) { $last = Get-ShortText (ConvertFrom-JsonText $tm[-1].Groups[1].Value) }
        }
        if ($last -and $ask) { break }
    }
    if (-not $last -and -not $ask) { return $null }
    return [pscustomobject]@{ Last = $last; Ask = $ask }
}
$script:PlanCache = @{}   # session -> @{ Sig = taille|date ; Plan ; Tests ; Reply ; Path }
function Get-SessionPlan([string]$codeDir, $s) {
    if (-not $s.SessionId -or $s.SessionId -notmatch '^[0-9a-fA-F-]{36}$') { return $null }
    $e = $script:PlanCache[$s.SessionId]
    $f = $(if ($e -and $e.Path) { $e.Path } else { Join-Path $codeDir ('projects\' + ([string]$s.Cwd -replace '[^A-Za-z0-9]', '-') + '\' + $s.SessionId + '.jsonl') })
    if (-not (Test-Path -LiteralPath $f)) {
        # Dossier de travail different de celui du nom du dossier : on cherche le fichier (une fois par minute au plus)
        if ($e -and $e.Missing -and ((Get-Date) - $e.Missing).TotalSeconds -lt 60) { return $null }
        $hit = @(Get-ChildItem (Join-Path $codeDir 'projects') -Filter "$($s.SessionId).jsonl" -Recurse -Depth 1 -File -ErrorAction SilentlyContinue)[0]
        if (-not $hit) {
            # Une session qui a deja travaille a forcement son fichier de conversation
            if ($s.Status -in 'busy', 'done' -and -not $s.Desktop -and (Test-Path (Join-Path $codeDir 'projects'))) { Set-FormatIssue 'transcripts' "pas de $($s.SessionId).jsonl" }
            $script:PlanCache[$s.SessionId] = @{ Missing = (Get-Date) }
            return $null
        }
        $f = $hit.FullName
    }
    Clear-FormatIssue 'transcripts'
    $fi = Get-Item -LiteralPath $f
    $sig = "$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)"
    if ($e -and $e.Sig -eq $sig) { return $e.Plan }
    $plan = $null; $tests = $null
    $reply = $null
    try { $tail = Read-FileSlice $f $true 524288; $plan = ConvertFrom-PlanTail $tail; $tests = ConvertFrom-TestTail $tail; $reply = ConvertFrom-ReplyTail $tail } catch {}
    $script:PlanCache[$s.SessionId] = @{ Sig = $sig; Plan = $plan; Tests = $tests; Reply = $reply; Path = $f }
    return $plan
}
# Ajoute .Plan aux sessions (sauf celles de l'app Claude : elle montre deja son avancement)
function Add-SessionPlans($all) {
    foreach ($a in @($script:State.accounts)) {
        $cd = Get-CodeDir $a
        foreach ($s in @($all[$a.id] | Where-Object { $_ -and $_.Status -in 'busy', 'waiting', 'done' })) {
            $p = $null; try { $p = Get-SessionPlan $cd $s } catch {}
            $s | Add-Member Plan $p -Force
            $pc = $script:PlanCache[[string]$s.SessionId]
            $s | Add-Member Tests $(if ($pc) { $pc.Tests }) -Force
            $s | Add-Member Reply $(if ($pc) { $pc.Reply }) -Force
        }
    }
}
function Format-PlanCount($p) { if ($p -and $p.Total -gt 1) { "$($p.Done)/$($p.Total)" } else { '' } }
function Read-FileSlice([string]$f, [bool]$tail, [int]$bytes = 262144) {
    $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        $n = [int][Math]::Min([long]$bytes, $fs.Length)
        if ($tail) { [void]$fs.Seek(-$n, 'End') }
        $buf = New-Object byte[] $n; $got = 0
        while ($got -lt $n) { $r = $fs.Read($buf, $got, $n - $got); if ($r -le 0) { break }; $got += $r }
        return [Text.Encoding]::UTF8.GetString($buf, 0, $got)
    } finally { $fs.Dispose() }
}
function Get-JsonStringField([string]$text, [string]$field, [bool]$last = $true) {
    $ms = [regex]::Matches($text, '"' + $field + '"\s*:\s*"((?:[^"\\]|\\.)*)"')
    if (-not $ms.Count) { return '' }
    $m = $(if ($last) { $ms[$ms.Count - 1] } else { $ms[0] })
    try { return [string]('"' + $m.Groups[1].Value + '"' | ConvertFrom-Json) } catch { return '' }
}
# Classees par dernier message (et pas par date du fichier : Claude Code ajoute parfois des lignes a une
# vieille conversation sans qu'on y touche). Conversations sans reponse de Claude (juste /clear) ignorees.
function Get-AccountConversations($acc, [int]$max = 12) {
    $pd = Join-Path (Get-CodeDir $acc) 'projects'
    if (-not (Test-Path -LiteralPath $pd)) { return @() }
    $files = @(Get-ChildItem -LiteralPath $pd -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Filter '*.jsonl' -File -ErrorAction SilentlyContinue } | Sort-Object LastWriteTime -Descending)
    $out = @(); $seen = 0
    foreach ($f in $files) {
        if ($seen -ge $max * 3) { break }
        if ($f.BaseName -notmatch '^[0-9a-fA-F-]{36}$') { continue }
        $seen++
        try {
            $head = Read-FileSlice $f.FullName $false 65536
            $tail = $(if ($f.Length -gt 65536) { Read-FileSlice $f.FullName $true } else { $head })
            # Dossier de travail : le dernier dossier Windows qui existe encore (une conversation peut changer
            # de dossier ; les "cwd" des commandes lancees, ex. /c/Users/..., sont ecartes)
            # De preference celui qui correspond au dossier ou la conversation est rangee (projects\<dossier
            # code>) : "claude --resume" ne la trouve que depuis ce dossier-la
            $cwd = ''; $first = ''
            foreach ($txt in $tail, $head) {
                $ms = [regex]::Matches($txt, '"cwd"\s*:\s*"((?:[^"\\]|\\.)*)"')
                for ($i = $ms.Count - 1; $i -ge 0 -and -not $cwd; $i--) {
                    $c = ''; try { $c = [string]('"' + $ms[$i].Groups[1].Value + '"' | ConvertFrom-Json) } catch {}
                    if ($c -notmatch '^([A-Za-z]:\\|\\\\)') { continue }
                    if (($c -replace '[^A-Za-z0-9]', '-') -eq $f.Directory.Name) { if (Test-Path -LiteralPath $c) { $cwd = $c } }
                    elseif (-not $first -and (Test-Path -LiteralPath $c)) { $first = $c }
                }
                if ($cwd) { break }
            }
            if (-not $cwd) { $cwd = $first }
            if (-not $cwd) { continue }
            if ($tail -notmatch '"type"\s*:\s*"assistant"' -and $head -notmatch '"type"\s*:\s*"assistant"') { continue }
            $title = ''
            # Sans nom ni titre automatique : "Sans titre" a l'affichage, le dernier message au survol
            $untitled = $false
            foreach ($k in 'customTitle', 'aiTitle', 'lastPrompt') {
                $title = Get-JsonStringField $tail $k
                if (-not $title -and $tail -ne $head) { $title = Get-JsonStringField $head $k }
                if ($title) { $untitled = $k -eq 'lastPrompt'; break }
            }
            if (-not $title) { continue }
            $title = ($title -replace '\s+', ' ').Trim()
            if ($title.Length -gt 70 -and -not $untitled) { $title = $title.Substring(0, 69) + [char]0x2026 }
            if ($untitled -and $title.Length -gt 200) { $title = $title.Substring(0, 199) + [char]0x2026 }
            $at = $f.LastWriteTime
            $ts = Get-JsonStringField $tail 'timestamp'
            if ($ts) { try { $at = ([DateTimeOffset]::Parse($ts, [Globalization.CultureInfo]::InvariantCulture)).LocalDateTime } catch {} }
            $out += [pscustomobject]@{ Id = $f.BaseName; Title = $title; Untitled = $untitled; Cwd = $cwd; At = $at; Path = $f.FullName }
        } catch { Write-Log "Conversation $($f.Name) illisible : $_" }
    }
    # Doublons (suites d'une meme discussion : meme titre, meme dossier) : seule la plus recente reste
    $keep = @(); $seenT = @{}
    foreach ($c in @($out | Sort-Object At -Descending)) {
        $k = "$($c.Title)|$($c.Cwd)".ToLower()
        if (-not $c.Untitled -and $seenT[$k]) { continue }
        $seenT[$k] = $true; $keep += $c
        if ($keep.Count -ge $max) { break }
    }
    return $keep
}
# Renommer une conversation : meme ligne que la commande /rename de Claude Code, ajoutee a la fin
function Rename-Conversation($cv, [string]$name) {
    $name = ($name -replace '\s+', ' ').Trim()
    if (-not $name -or -not $cv.Path -or $cv.Id -notmatch '^[0-9a-fA-F-]{36}$') { return $false }
    $line = ([ordered]@{ type = 'custom-title'; customTitle = $name; sessionId = $cv.Id } | ConvertTo-Json -Compress) + "`n"
    $b = (New-Object Text.UTF8Encoding($false)).GetBytes($line)
    $fs = [IO.File]::Open($cv.Path, 'Append', 'Write', 'ReadWrite')
    try { $fs.Write($b, 0, $b.Length) } finally { $fs.Dispose() }
    Write-Log "Conversation $($cv.Id) renommee"
    return $true
}
# Commande "nouvelle fenetre" du bouton de la barre des taches : courte (255 caracteres au plus). Le profil
# Windows Terminal du compte contient deja le lanceur, l'image et la couleur ; le lanceur va dans le dossier.
function Get-TerminalRelaunch([string]$wt, [string]$prof, [string]$title, [string]$psArgs) {
    # Raccourci stable de Windows plutot que le dossier de la version installee
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\wt.exe'
    if ([IO.File]::Exists($alias)) { $wt = $alias }
    if ($prof) { return "`"$wt`" -w new -p `"$prof`" --title `"$title`"" }
    return "`"$wt`" -w new --title `"$title`" --suppressApplicationTitle powershell.exe $psArgs"
}
function Start-AccountTerminal($acc, [string]$dir, [string]$name = '', [string]$resume = '') {
    if ($resume -and $resume -notmatch '^[0-9a-fA-F-]{36}$') { throw "Conversation inconnue : $resume" }
    $cli = Find-ClaudeCli
    if (-not $cli) { throw (T 'term.nocli') }
    if (-not (Test-Path -LiteralPath $dir)) { throw (T 'term.nodir' $dir) }
    trap { Hide-Loader; break }
    Show-Loader (T 'load.term' $acc.name) 0 12
    $titles = @((('Claude Code - ' + $acc.name) -replace '[;"]', ' '), ('Claude Code · ' + $acc.name)); $known = @(Get-TitledWindows $titles)
    if ($acc.codeDir) { New-Item -ItemType Directory -Force -Path $acc.codeDir | Out-Null }
    $tdir = Join-Path $Root 'terminal'; New-Item -ItemType Directory -Force -Path $tdir | Out-Null
    $launcher = Join-Path $tdir "$($acc.id).ps1"
    # Reprise d'une conversation : elle garde son nom ; sinon nouvelle conversation nommee
    if ($resume) {
        $cliArgs = @(Get-TerminalArgs $acc) + @('--resume', $resume)
    } else {
        if (-not $name) { $name = Get-TerminalName $acc $dir }
        $cliArgs = @(Get-TerminalArgs $acc) + @('--name', $name)
    }
    [IO.File]::WriteAllText($launcher, (New-TerminalScript $acc $dir $cli $cliArgs),(New-Object Text.UTF8Encoding($true)))
    $psArgs = "-NoExit -NoLogo -ExecutionPolicy Bypass -File `"$launcher`""
    $wt = Get-Command wt.exe -ErrorAction SilentlyContinue
    if ($wt) {
        # Windows Terminal : ";" separe ses commandes, on n'en laisse aucun
        $title = ('Claude Code - ' + $acc.name) -replace '[;"]', ' '
        $prof = ''; $p = ''
        try { $p = Update-TerminalProfiles $acc $launcher; if ($p) { $prof = "-p `"$p`" " } } catch { Write-Log "Profils Windows Terminal : $_" }
        $color = $(if ($acc.color -match '^#[0-9A-Fa-f]{6}$') { "--tabColor `"$($acc.color)`" " } else { '' })
        $wtArgs = "-w new $prof--title `"$title`" --suppressApplicationTitle $color-d `"$dir`" `"$PsExe`" $psArgs"
        Start-Process $wt.Source -ArgumentList $wtArgs
        $relaunch = Get-TerminalRelaunch $wt.Source $p $title $psArgs
    } else {
        Start-Process $PsExe -ArgumentList $psArgs -WorkingDirectory $dir
        $title = 'Claude Code · ' + $acc.name
        $relaunch = "`"$PsExe`" $psArgs"
    }
    # La pastille s'en va quand la fenetre du terminal apparait
    if ($script:Loader) { $script:Loader.Known = $known; $script:Loader.Titles = $titles }
    try { Start-TerminalLook $acc $title ('Claude Code · ' + $acc.name) $relaunch } catch { Write-Log "Icone du terminal : $_" }
    Write-Log "Terminal Claude Code : $($acc.name) dans $dir$(if ($resume) { " (reprise $resume)" })"
}
# Derniers dossiers ouverts dans un terminal pour ce compte (le plus recent d'abord, 5 au plus)
function Add-TerminalDir($acc, [string]$dir) {
    $list = @($dir) + @(@($acc.termDirs) | Where-Object { $_ -and $_ -ne $dir }) | Select-Object -First 5
    $acc | Add-Member -NotePropertyName termDirs -NotePropertyValue @($list) -Force
}

# Lecture des sessions et du quota dans un second fil (runspace) : la fenetre ne se fige plus pendant
# la lecture des fichiers toutes les 2 s. Toutes les lectures de la fenetre passent par lui (memes caches,
# memes "termine il y a"). Au moindre souci : retour a la lecture directe.
$script:BgRs = $null; $script:BgPs = $null; $script:BgAr = $null; $script:BgOff = [bool]$env:CLAUDESWITCH_SNAPSHOT
$BgReadScript = @'
param($st)
$global:State = $st
$s = Get-AllCodeSessions
try { Add-SessionPlans $s } catch {}
$q = @{}
foreach ($a in @($st.accounts)) { try { $q[$a.id] = Get-AccountQuota $a } catch {} }
[pscustomobject]@{ Sess = $s; Quota = $q }
'@
function Initialize-BgRead {
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($f in @(Get-ChildItem function: | Where-Object { $_.CommandType -eq 'Function' })) {
        $iss.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry($f.Name, $f.Definition)))
    }
    $skip = 'ui', 'Window', 'Xaml', 'State', 'SessCache', 'QuotaFiles', 'SessBusySeen', 'SessDoneAt', 'BgRs', 'BgPs', 'BgAr', 'args', 'input', 'MyInvocation', 'PSBoundParameters', 'PSScriptRoot', 'PSCommandPath', 'Matches', 'this', 'foreach', 'ErrorActionPreference'
    foreach ($v in @(Get-Variable -Scope Script)) {
        if ($v.Name -in $skip -or $v.Name -match '^(\W|_$)' -or $v.Value -is [Windows.Threading.DispatcherObject]) { continue }
        if ($v.Options -band ([Management.Automation.ScopedItemOptions]::ReadOnly -bor [Management.Automation.ScopedItemOptions]::Constant -bor [Management.Automation.ScopedItemOptions]::AllScope)) { continue }
        $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry($v.Name, $v.Value, '')))
    }
    $rs = [runspacefactory]::CreateRunspace($iss); $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript('$global:SessCache = @{}; $global:QuotaFiles = @{}; $global:SessBusySeen = @{}; $global:SessDoneAt = @{}').Invoke()
    $ps.Dispose()
    $script:BgRs = $rs
}
function Start-BgRead {
    if ($script:BgOff -or $script:BgAr) { return }
    try {
        if (-not $script:BgRs) { Initialize-BgRead }
        $ps = [powershell]::Create(); $ps.Runspace = $script:BgRs
        [void]$ps.AddScript($BgReadScript).AddArgument($script:State)
        $script:BgPs = $ps; $script:BgAr = $ps.BeginInvoke()
    } catch { Write-Log "Lecture en arriere-plan indisponible : $_"; $script:BgOff = $true; $script:BgAr = $null }
}
# Resultat de la lecture en cours : $null si pas encore pret (sauf -Wait)
function Receive-BgRead([switch]$Wait) {
    if (-not $script:BgAr) { return $null }
    if (-not $Wait -and -not $script:BgAr.IsCompleted) { return $null }
    $ps = $script:BgPs; $ar = $script:BgAr; $script:BgAr = $null; $script:BgPs = $null
    try {
        $r = @($ps.EndInvoke($ar))
        if (-not $r.Count -or $null -eq $r[0].Sess) { throw "pas de resultat $(@($ps.Streams.Error)[0])" }
        return $r[0]
    } catch { Write-Log "Lecture en arriere-plan : $_ (retour a la lecture directe)"; $script:BgOff = $true; return $null }
    finally { $ps.Dispose() }
}

# Ma configuration : un .zip avec les reglages, et pour chaque compte son nom, sa couleur et son image
# (+ l'image de fond). Jamais les connexions. Restauration : comptes retrouves par leur e-mail.
$ConfigSkip = 'lastSeenVersion', 'updateAnnounced', 'dndUntil', 'bubblePos', 'settingsMaster', 'styleTabSeen', 'compHello', 'formatWarned', 'compLate', 'duoKey', 'duoReports', 'duoChat', 'duoLast', 'duoId', 'duoPartner'
# Un fichier de configuration peut venir d'ailleurs : seuls ces reglages sont repris, et seulement
# avec le bon type de valeur (oui/non, petit mot, nombre, raccourci clavier)
$CompOptionKeys = 'compMouthKind', 'compEyeKind', 'compBlob', 'compDogEars', 'compDogSpot', 'compCatWhisk', 'compCatFur', 'compRobotTop', 'compRobotFace', 'compGhostBase', 'compGhostBody', 'compPixelShape', 'compAcc', 'compGlass', 'compNeck'   # voir $CompOptions
$ConfigAllowed = @{
    bool   = 'autoUpdate', 'bubble', 'compInsteadOfNotif', 'companionHalo', 'confirmClose', 'notifyCode', 'notifyQuota', 'quotaAsk', 'prewarm', 'shareCode', 'shareHistory', 'tray', 'updateCheck', 'switchCode', 'closeAfter', 'compFullscreen', 'compSounds'
    word   = 'background', 'companionGlow', 'companionSize', 'companionStyle', 'gradA', 'gradB', 'language', 'termEffort', 'termModel', 'theme'
    number = 'compCheeks', 'compEyes', 'compMouth', 'imgVeil', 'imgX', 'imgY', 'imgZoom'
}
$ConfigAllowed.word += @($CompOptionKeys)
$ConfigImageExt = '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.webp'
# Valeur d'un reglage restaure, ou $null si elle n'a pas la forme attendue
function Get-ConfigValue([string]$name, $v) {
    if ($ConfigAllowed.bool -contains $name) { if ($v -is [bool]) { return $v } else { return $null } }
    if ($ConfigAllowed.word -contains $name) { if ($v -is [string] -and $v -match '^[\w.#-]{0,40}$') { return $v } else { return $null } }
    if ($ConfigAllowed.number -contains $name) { if (($v -is [int] -or $v -is [long] -or $v -is [double]) -and [double]$v -ge -1000 -and [double]$v -le 1000) { return $v } else { return $null } }
    # Nom du compagnon : un petit texte, sans saut de ligne
    if ($name -eq 'companionName') { if ($v -is [string] -and $v.Length -le 20 -and $v -notmatch '[\x00-\x1F]') { return $v } else { return $null } }
    if ($name -eq 'hotkey' -and $v -and ($v.mods -is [int] -or $v.mods -is [long]) -and ($v.vk -is [int] -or $v.vk -is [long]) -and [string]$v.label -match '^[\w +-]{1,30}$') {
        return [pscustomobject]@{ mods = [int]$v.mods; vk = [int]$v.vk; label = [string]$v.label }
    }
    return $null
}
function Export-Config([string]$zip) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    [void](Sync-State)
    $set = [ordered]@{}
    foreach ($p in $script:State.settings.PSObject.Properties) { if ($p.Name -notin $ConfigSkip) { $set[$p.Name] = $p.Value } }
    $files = @{}
    $accs = @(foreach ($a in @($script:State.accounts)) {
        $o = [ordered]@{ email = [string]$a.email; name = [string]$a.name; color = [string]$a.color; avatar = '' }
        if ($a.avatar -and (Test-Path -LiteralPath $a.avatar)) { $n = 'avatars/' + $a.id + [IO.Path]::GetExtension($a.avatar).ToLower(); $o.avatar = $n; $files[$n] = $a.avatar }
        $o
    })
    $bg = @(Get-ChildItem $Root -Filter 'fond.*' -File -ErrorAction SilentlyContinue)[0]
    if ($bg) { $files['fond' + $bg.Extension.ToLower()] = $bg.FullName }
    foreach ($c in Get-Creations) { $files["creations/$($c.id).json"] = Join-Path $CreationDir "$($c.id).json" }
    $cfg = [ordered]@{ app = 'ClaudeSwitch'; format = 1; version = $AppVersion; settings = $set; accounts = @($accs) }
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    $z = [IO.Compression.ZipFile]::Open($zip, 'Create')
    try {
        $e = $z.CreateEntry('configuration.json'); $sw = New-Object IO.StreamWriter($e.Open(), (New-Object Text.UTF8Encoding($false)))
        try { $sw.Write((ConvertTo-Json -InputObject $cfg -Depth 6)) } finally { $sw.Dispose() }
        foreach ($k in $files.Keys) { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $files[$k], $k) }
    } finally { $z.Dispose() }
    Write-Log "Configuration sauvegardee : $zip"
}
# Retour : @{ Updated = n; Missing = n } ; exception si ce n'est pas une sauvegarde de Claude Switch
function Import-Config([string]$zip) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $je = $z.GetEntry('configuration.json')
        if (-not $je) { throw (T 'config.bad') }
        $sr = New-Object IO.StreamReader($je.Open(), [Text.Encoding]::UTF8); try { $cfg = $sr.ReadToEnd() | ConvertFrom-Json } finally { $sr.Dispose() }
        if ($cfg.app -ne 'ClaudeSwitch') { throw (T 'config.bad') }
        [void](Sync-State)
        Copy-Item (Join-Path $Root 'state.json') (Join-Path $Root 'state.avant-restauration.json') -Force -ErrorAction SilentlyContinue
        foreach ($p in @($cfg.settings.PSObject.Properties)) {
            $v = Get-ConfigValue $p.Name $p.Value
            if ($null -eq $v) { continue }
            if ($p.Name -in 'switchCode', 'closeAfter') { $script:State.settings | Add-Member $p.Name $v -Force; continue }
            [void](Get-Setting $p.Name $null); $script:State.settings.($p.Name) = $v
        }
        $upd = 0; $miss = 0
        New-Item -ItemType Directory -Force -Path $AvatarRoot | Out-Null
        foreach ($ca in @($cfg.accounts)) {
            $a = @($script:State.accounts | Where-Object { $_.email -and $ca.email -and $_.email -eq $ca.email })[0]
            if (-not $a) { $miss++; continue }
            if ($ca.name -is [string] -and $ca.name.Trim() -and $ca.name.Length -le 40 -and $ca.name -notmatch '\p{Cc}') { $a.name = $ca.name.Trim() }
            if ($ca.color -is [string] -and $ca.color -match '^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$') { $a.color = $ca.color }
            if ($ca.avatar -is [string] -and $ConfigImageExt -contains [IO.Path]::GetExtension($ca.avatar).ToLowerInvariant()) {
                $ae = $z.GetEntry([string]$ca.avatar)
                if ($ae -and $ae.Length -le 20MB) {
                    $dst = Join-Path $AvatarRoot ($a.id + '-restaure' + [IO.Path]::GetExtension([string]$ca.avatar))
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($ae, $dst, $true)
                    $a | Add-Member avatar $dst -Force; $a | Add-Member avatarSrc $dst -Force; $a | Add-Member avatarCrop $null -Force
                }
            }
            $upd++
        }
        # Fond : nom refait ici (jamais celui du fichier, qui pourrait viser un autre dossier : ../..)
        $be = @($z.Entries | Where-Object { $_.FullName -match '^fond\.[A-Za-z]{3,4}$' -and $ConfigImageExt -contains [IO.Path]::GetExtension($_.FullName).ToLowerInvariant() -and $_.Length -le 30MB })[0]
        if ($be) {
            Get-ChildItem $Root -Filter 'fond.*' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            [IO.Compression.ZipFileExtensions]::ExtractToFile($be, (Join-Path $Root ('fond' + [IO.Path]::GetExtension($be.FullName).ToLowerInvariant())), $true)
        }
        # Creations : relues et verifiees comme un dessin recu, jamais extraites telles quelles
        foreach ($ce in @($z.Entries | Where-Object { $_.FullName -match '^creations/[0-9a-f]{10}\.json$' -and $_.Length -le 100KB } | Select-Object -First $CreationMax)) {
            $sr = New-Object IO.StreamReader($ce.Open(), [Text.Encoding]::UTF8)
            try { $c = ConvertTo-Creation ($sr.ReadToEnd() | ConvertFrom-Json); if ($c) { [void](Save-Creation $c) } } catch {} finally { $sr.Dispose() }
        }
        Save-State
    } finally { $z.Dispose() }
    Write-Log "Configuration restauree : $upd compte(s), $miss absent(s)"
    return @{ Updated = $upd; Missing = $miss }
}


# Filtre de la recherche : chaque mot tape doit apparaitre dans le titre, le dossier ou le dernier message
function Test-ConversationMatch($cv, [string]$query) {
    $hay = "$($cv.Title) $($cv.Cwd)".ToLowerInvariant()
    foreach ($w in @($query.ToLowerInvariant() -split '\s+' | Where-Object { $_ })) { if (-not $hay.Contains($w)) { return $false } }
    return $true
}
