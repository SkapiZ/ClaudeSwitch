# Claude Switch : mises a jour (signature, empreintes, verification en arriere-plan) et notes de patch.
# Charge par ClaudeSwitch.ps1 (. Get-AppPart), dans sa portee : memes variables, memes fonctions.

# Avant d'installer : le script doit etre du PowerShell valide, la fenetre (XAML) doit se charger,
# et le nouveau code doit se charger jusqu'au bout dans un dossier d'essai (sans toucher a rien).
function Test-UpdateFiles([string]$dir) {
    $errs = $null
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'ClaudeSwitch*.ps1' -File)) {
        [void][Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
        if (@($errs).Count -gt 0) { throw (T 'update.broken') }
    }
    $lf = Join-Path $dir 'ClaudeSwitch.lang.json'
    if (Test-Path $lf) { try { [void]([IO.File]::ReadAllText($lf, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { throw (T 'update.broken') } }
    try {
        [xml]$x = Get-Content (Join-Path $dir 'ClaudeSwitch.xaml') -Raw -Encoding UTF8
        [void][Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
    } catch { throw (T 'update.badwindow') }
    $old = $env:CLAUDESWITCH_ROOT
    $env:CLAUDESWITCH_ROOT = Join-Path $dir '_essai'
    try {
        $p = Start-Process -FilePath $PsExe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $dir 'ClaudeSwitch.ps1')`" -LoadOnly"
    } finally { $env:CLAUDESWITCH_ROOT = $old }
    [void]$p.Handle   # sans ca, PowerShell 5.1 ne recupere pas le code de sortie
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $p.HasExited -and $sw.Elapsed.TotalSeconds -lt 60) { Wait-Pump 200 }
    if (-not $p.HasExited) { try { $p.Kill() } catch {}; throw (T 'update.noresponse') }
    if ($p.ExitCode -ne 0) { throw (T 'update.nostart') }
}

# Historique des versions (update.json, "history", la plus recente d'abord), texte dans la langue choisie
function Get-NoteText($n) {
    if (-not $n) { return '' }
    foreach ($l in $script:Lang, 'en', 'fr') { if ($n.$l) { return [string]$n.$l } }
    return ''
}
# Une ligne pour le bandeau de mise a jour : ce qu'elle vaut, et combien de changements elle apporte
function Get-UpdateSummary($manifest, [int]$imp) {
    $n = @{ new = 0; better = 0; fix = 0 }
    foreach ($h in @($manifest.history)) {
        try { if (-not $h.version -or [version]$h.version -le [version]$AppVersion) { continue } } catch { continue }
        foreach ($l in ((Get-NoteText $h.notes) -split "`n")) { if ($l -match '^\[(new|better|fix)\]') { $n[$Matches[1]]++ } }
    }
    $parts = @(foreach ($k in 'new', 'better', 'fix') { if ($n[$k]) { T "update.sum.$k" $n[$k] } })
    return (T "update.imp.$imp") + $(if ($parts.Count) { "`n" + ($parts -join '  ·  ') } else { '' })
}
function Get-VersionNotes([string]$since) {
    $all = @()
    try { $all = @($localManifest.history) } catch {}
    # Mise a jour trouvee mais pas encore installee : ses notes sont lisibles dans Nouveautes
    try {
        if ($script:Remote) {
            $have = @($all | ForEach-Object { [string]$_.version })
            $all = @(@($script:Remote.history) | Where-Object { $_.version -and [string]$_.version -notin $have -and [version]$_.version -gt [version]$AppVersion }) + $all
        }
    } catch {}
    foreach ($h in $all) {
        if (-not $h.version) { continue }
        try { if ($since -and [version]$h.version -le [version]$since) { continue } } catch { continue }
        [pscustomobject]@{ Version = [string]$h.version; Date = [string]$h.date; Text = (Get-NoteText $h.notes); Importance = (Get-ImportanceLevel $h.importance); Ref = $(if ([string]$h.ref -match '^[0-9a-f]{40}$') { [string]$h.ref } else { '' }) }
    }
}
# Texte d'une version -> une ligne par changement. "[new] ...", "[better] ...", "[fix] ..." donnent
# l'etiquette Nouveau / Ameliore / Corrige ; une ligne sans etiquette (ancien format) reste telle quelle.
function ConvertFrom-NoteText([string]$text) {
    foreach ($l in ($text -split "`r?`n")) {
        $l = $l.Trim(); if (-not $l) { continue }
        if ($l -match '^\[(new|better|fix)\]\s*(.*)$') { [pscustomobject]@{ Kind = $Matches[1]; Text = $Matches[2] } }
        else { [pscustomobject]@{ Kind = ''; Text = ($l -replace '^[•\-]\s*', '') } }
    }
}
# Versions ou l'on peut revenir : plus anciennes que celle installee, avec le commit de leur update.json signe
# Bandeau "Nouveautes" apres une mise a jour : seulement s'il y a du nouveau (version x.y.0) ou une
# version importante ; une simple correction (x.y.1, x.y.2...) passe sans rien afficher.
function Test-NotesWorthShowing($missed) {
    foreach ($h in @($missed)) {
        try { if (([version]$h.Version).Build -le 0 -or $h.Importance -ge 1) { return $true } } catch { return $true }
    }
    return $false
}
function Test-CanGoBack($h) { [bool]($h.Ref -and $AppVersion -and [version]$h.Version -lt [version]$AppVersion) }
# Importance d'une version (update.json, "importance", signee comme le reste) :
#   0 normale (par defaut)   1 "important" : recommandee   2 "critical" : urgente (faille, perte de donnees...)
function Get-ImportanceLevel($v) { switch ([string]$v) { 'critical' { 2 } 'important' { 1 } default { 0 } } }

# Importance d'une mise a jour proposee : la plus haute de toutes les versions qu'elle apporte
# (sauter une version urgente puis recevoir une version normale reste urgent)
function Get-UpdateImportance($manifest, [string]$from) {
    $lvl = Get-ImportanceLevel $manifest.importance
    foreach ($h in @($manifest.history)) {
        try { if ($h.version -and [version]$h.version -gt [version]$from) { $lvl = [Math]::Max($lvl, (Get-ImportanceLevel $h.importance)) } } catch {}
    }
    return $lvl
}

function Format-NoteDate([string]$d) {
    try { return ([datetime]::ParseExact($d, 'yyyy-MM-dd', $null)).ToString('d MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo($script:Lang)) } catch { return $d }
}

# ---------------------------------------------------------------------
#  Signature des mises a jour
# ---------------------------------------------------------------------
# Une mise a jour n'est installee que si :
#  1. update.json est signe (update.sig) par une de ces cles. Leur partie privee reste sur le PC de
#     l'auteur (outils\Sign-Release.ps1), jamais sur GitHub : un compte GitHub pirate ne suffit pas.
#  2. chaque fichier telecharge a exactement l'empreinte SHA-256 notee dans ce update.json signe.
# Ces verifications passent AVANT que le moindre fichier telecharge soit execute.
# Cles : principale (chiffree par Windows sur le PC de l'auteur), secours (gardee hors du PC).
$UpdateKeys = @(
    '<RSAKeyValue><Modulus>4cVw/lw0uYHnyI3XP1rD7gOOUXCmZIf2g6JtzFlyIQGMyZ3rdJAp2Ye/nczUK8hybM3aUbD16q2gZza5lhoivoR1wKE45/2bBr0a+R1czssLomWqSHqBkaYVfXxMAxx6uy2EVD/yJOQBj+0TBK74IuYjwR+TERDzooxmiBDQc+5DZO3yvxxoLV13xG0D5qm+R/PITZ8UBZMbWfP/zfIHABM5gVReSav/+3mVjOMi5m2QfFC3T5OOOpR+QVJRdPbH+mMJ3fvXcLxltnpsY9iILs/Am0siXwe5qZ0fODpTOhRL/GdtO+tPrmzLiAVNhuWyoH/7eMLdHGLrUgzSRAzxL8EiuCxdNhT0v3+v3aN+1ZZ0AlY4bA58OgnPphTxPKmMzNCpATA5M1GtKzM0riXJ6Kq4bqvfuAW0hw0cvbrpCZ4oWpOhKW+BmgocvLw/fi2hHOeXJfu7Bn7HHjUXNRYE6FYRnUjock7kpHlcEU5k+oAzE7nDTXQMAJw83gg9HYM9</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>',
    '<RSAKeyValue><Modulus>zrrBEPxGKX446v1nMISWPVI+5sU1F4YRdKhpY/MMsD+7Fbqf6AI/fCe1bGJ7DAI29sHX2inKVOozLMYG69OyYr5/aSkL0TkbvTrmfy9TB3h2z3Ag2a8xh7e2741vIutfNXE+4i5TXeaDZpmDQMSH+NtHhyS4yaPjQfO2s9PpGWO1DmOhyKa/QxOX1lYeZMJVaheAQlUaqU29cEA0Nf68pOeQrHQwCRn+ilnu+Z6kEp95ZNJJA5B3Hku/AI2UVirsteZW3xdH0edZTCWNAD5U7J9rPv4pu+u0bxBcVRpwBrobjvWupA7LYU5cNM6A1MK9JRJe3LS68qh4pxgBW88jj+4AK1l3578A2j5Nsf6nOrWYSSJjtW7ZiUTW14PiwStDhkMKLUuJC/1A3fo7Keuy33vhout+CoqnTGcB3l8IlhDqwp1k+rVDHG/b6xlVX8aW6wN8C4X3+bXVgydJofDdzNz/kl5ENukskUKD9e6h0KmGNXRoyTn/S0B/F9OvU1Pt</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'
)

function Test-UpdateSignature([byte[]]$data, [string]$sigText, [string[]]$keys = $UpdateKeys) {
    if (-not $data -or -not $sigText) { return $false }
    try { $sig = [Convert]::FromBase64String($sigText.Trim()) } catch { return $false }
    foreach ($k in $keys) {
        $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
        try { $rsa.FromXmlString($k); if ($rsa.VerifyData($data, 'SHA256', $sig)) { return $true } } catch {} finally { $rsa.Dispose() }
    }
    return $false
}

# update.json telecharge (octets bruts) -> objet ; le BOM eventuel est ignore
# Verification en arriere-plan (icone pres de l'horloge) : meme chemin que la fenetre (dernier commit,
# ses tests, update.json et sa signature), sans rien bloquer. Start-BgUpdateCheck lance, Step-BgUpdateCheck
# avance d'un cran a chaque appel ; une fois fini, $script:BgUpd.Result = manifeste plus recent (ou $null).
# Telechargement d'un fichier de mise a jour, avec jusqu'a 4 essais. Une connexion gardee ouverte peut
# avoir ete coupee pendant la veille du PC ou un changement de Wi-Fi : le premier essai echoue alors
# d'un coup, le suivant passe. A chaque nouvel essai : connexion neuve, et un peu plus de patience.
# La vraie raison de l'echec est notee au journal.
function New-UpdateHttp([int]$sec) {
    $h = New-Object Net.Http.HttpClient; $h.Timeout = [TimeSpan]::FromSeconds($sec)
    $h.DefaultRequestHeaders.UserAgent.ParseAdd('ClaudeSwitch'); $h.DefaultRequestHeaders.ConnectionClose = $true
    return $h
}
function Get-UpdateBytes([string]$name, [int]$tries = 4) {
    $why = ''
    for ($i = 1; $i -le $tries; $i++) {
        $h = $(if ($i -eq 1) { $script:Http } else { New-UpdateHttp (30 * $i) })
        try {
            $t = $h.GetByteArrayAsync((Get-UpdateUrl $name))
            while (-not $t.IsCompleted) { Wait-Pump 100 }
            if ($t.Status -eq 'RanToCompletion') {
                if ($i -gt 1) { Write-Log "Mise a jour : $name telecharge (essai $i)" }
                return [byte[]]$t.Result
            }
            $why = $(if ($t.Exception) { Format-CrashInfo $t.Exception } else { 'delai depasse' })
        } catch { $why = Format-CrashInfo $_.Exception }
        finally { if ($i -gt 1) { $h.Dispose() } }
        Write-Log "Mise a jour : $name, essai $i/$tries echoue ($why)"
        if ($i -lt $tries) { Wait-Pump (1500 * $i) }
    }
    throw (T 'update.dlfail' $name)
}
function Start-BgUpdateCheck {
    $script:BgUpd = $null
    if (-not (Get-Setting 'updateCheck' $true)) { return }
    try {
        if (-not $script:BgHttp) {
            Add-Type -AssemblyName System.Net.Http
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $script:BgHttp = New-Object Net.Http.HttpClient; $script:BgHttp.Timeout = [TimeSpan]::FromSeconds(20)
            $script:BgHttp.DefaultRequestHeaders.UserAgent.ParseAdd('ClaudeSwitch')
        }
        $br = [string](Get-Setting 'updateBranch' 'main'); if ($br -notmatch '^[\w.-]+$') { $br = 'main' }
        $req = New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, "https://api.github.com/repos/$UpdateRepo/commits/$br")
        $req.Headers.Accept.ParseAdd('application/vnd.github.sha')
        $script:BgUpd = @{ Step = 'sha'; Ref = $br; Task = $script:BgHttp.SendAsync($req); Done = $false; Result = $null }
    } catch { Write-Log "Verification de mise a jour : $_" }
}
function Step-BgUpdateCheck {
    $u = $script:BgUpd
    if (-not $u -or $u.Done -or -not $u.Task.IsCompleted) { return }
    $url = { param($f) "https://raw.githubusercontent.com/$UpdateRepo/$($u.Ref)/$f" }
    $ok = $u.Task.Status -eq 'RanToCompletion'
    try {
        switch ($u.Step) {
            'sha' {
                if ($ok -and $u.Task.Result.IsSuccessStatusCode) {
                    $sha = $u.Task.Result.Content.ReadAsStringAsync().Result.Trim()
                    if ($sha -match '^[0-9a-f]{40}$') {
                        $u.Ref = $sha; $u.Step = 'checks'
                        $req = New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, "https://api.github.com/repos/$UpdateRepo/commits/$sha/check-runs")
                        $req.Headers.Accept.ParseAdd('application/vnd.github+json')
                        $u.Task = $script:BgHttp.SendAsync($req); return
                    }
                }
                $u.Step = 'json'; $u.Task = $script:BgHttp.GetByteArrayAsync((& $url 'update.json')); return
            }
            'checks' {
                # Tests pas finis ou en echec : pas proposee (on reessaiera plus tard)
                if ($ok -and $u.Task.Result.IsSuccessStatusCode) {
                    $runs = @(($u.Task.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json).check_runs)
                    if (@($runs | Where-Object { $_.status -ne 'completed' -or $_.conclusion -notin 'success', 'neutral', 'skipped' }).Count) { $u.Done = $true; return }
                }
                $u.Step = 'json'; $u.Task = $script:BgHttp.GetByteArrayAsync((& $url 'update.json')); return
            }
            'json' {
                if (-not $ok) { $u.Done = $true; return }
                $u.Json = [byte[]]$u.Task.Result; $u.Step = 'sig'; $u.Task = $script:BgHttp.GetStringAsync((& $url 'update.sig')); return
            }
            default {
                $u.Done = $true
                $r = ConvertFrom-ManifestBytes $u.Json
                $mine = '0.0.0'
                try { $mine = [string]((Get-Content (Join-Path $AppDir 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).version) } catch {}
                if ([version]$r.version -le [version]$mine) { return }
                if (-not $ok -or -not (Test-UpdateSignature $u.Json ([string]$u.Task.Result))) { Write-Log "Mise a jour v$($r.version) ignoree : signature absente ou invalide"; return }
                $skip = ''; if (Test-Path $SkipFile) { try { $skip = ([IO.File]::ReadAllLines($SkipFile) | Select-Object -First 1).Trim() } catch {} }
                if ([string]$r.version -eq $skip) { return }
                $u.Result = $r; $u.From = $mine
            }
        }
    } catch { $u.Done = $true; Write-Log "Verification de mise a jour : $_" }
}
function New-UpdateToastXml([string]$version, [string]$body) {
    $e = { param($t) [Security.SecurityElement]::Escape([string]$t) }
    $x = '<toast launch="claudeswitch:open" activationType="protocol"><visual><binding template="ToastGeneric">'
    $x += '<text>' + (& $e (T 'update.available.v' $version)) + '</text><text>' + (& $e $body) + '</text></binding></visual>'
    $x += '<actions><action content="' + (& $e (T 'update.install')) + '" activationType="protocol" arguments="claudeswitch:update"/></actions></toast>'
    return $x
}

function ConvertFrom-ManifestBytes([byte[]]$data) {
    $skip = $(if ($data.Length -ge 3 -and $data[0] -eq 0xEF -and $data[1] -eq 0xBB -and $data[2] -eq 0xBF) { 3 } else { 0 })
    return ([Text.Encoding]::UTF8.GetString($data, $skip, $data.Length - $skip) | ConvertFrom-Json)
}

# Chaque fichier de $dir doit avoir l'empreinte notee dans le update.json signe
function Test-UpdateHashes([string]$dir, $manifest) {
    foreach ($f in @($manifest.files)) {
        if ($f -eq 'update.json') { continue }
        $want = $(if ($manifest.sha256) { [string]$manifest.sha256.$f } else { '' })
        if (-not $want) { throw (T 'update.unsigned' $f) }
        $p = Join-Path $dir $f
        if (-not (Test-Path $p) -or (Get-FileHash $p -Algorithm SHA256).Hash -ne $want.ToUpperInvariant()) { throw (T 'update.tampered' $f) }
    }
}
