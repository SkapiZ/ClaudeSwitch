# Claude Switch : a deux (Discord), sons utiles du compagnon, et ce qui se passe autour (reunion,
# absence, musique, batterie). Charge par ClaudeSwitch.ps1 juste apres le compagnon.

# ---------------------------------------------------------------------
#  A deux : un petit robot Discord, dans un serveur prive a vous deux. Deux salons : les rapports
#  (Signaler un souci) et "a deux" (coucous). L'app ecrit et lit ces
#  salons par l'API de Discord, rien d'autre.
#  Le jeton du robot est chiffre pour l'utilisateur Windows (DPAPI) : recopie ailleurs, il ne sert
#  a rien. Il n'est jamais dans le code, ni dans Ma configuration.
#  Reglages : duoKey (jeton chiffre), duoReports et duoChat (numeros des salons), duoName (mon prenom),
#  duoPartner (prenom de l'autre, appris de ses messages), duoId (cette installation), duoLast (dernier message lu)
# ---------------------------------------------------------------------
$script:DuoApi = 'https://discord.com/api/v10'
$DuoKinds = 'heart', 'hug', 'coffee', 'think'
function Protect-DuoText([string]$s) {
    Add-Type -AssemblyName System.Security
    [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($s), $null, 'CurrentUser'))
}
function Unprotect-DuoText([string]$s) {
    if (-not $s) { return '' }
    Add-Type -AssemblyName System.Security
    try { return [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($s), $null, 'CurrentUser')) } catch { return '' }
}
function Test-DuoToken([string]$t) { return ($t -match '^[A-Za-z0-9_-]{18,40}\.[A-Za-z0-9_-]{4,10}\.[A-Za-z0-9_-]{20,80}$') }
function Test-DuoChannel([string]$c) { return ($c -match '^\d{15,22}$') }
# Texte venu de Discord ou d'un prenom : sans caracteres de controle ni mise en forme, coupe
function Get-DuoClean([string]$s, [int]$max = 40) {
    $s = (($s -replace '\p{Cc}', ' ') -replace '<a?:(\w+):\d+>', ':$1:' -replace '[*_`~|<>]', '' -replace '\s+', ' ').Trim()
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max - 1).TrimEnd() + [char]0x2026 }
    return $s
}
# Code d'invitation : jeton + salons, a coller une fois chez l'autre (a envoyer en prive)
function ConvertTo-DuoInvite([string]$token, [string]$reports, [string]$chat) {
    $j = ConvertTo-Json ([ordered]@{ t = $token; r = $reports; c = $chat }) -Compress
    return 'csduo1-' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($j)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}
function ConvertFrom-DuoInvite([string]$code) {
    $code = $code -replace '\s', ''
    if ($code -notmatch '^csduo1-([A-Za-z0-9_-]{40,400})$') { return $null }
    $b = $Matches[1].Replace('-', '+').Replace('_', '/'); while ($b.Length % 4) { $b += '=' }
    try { $o = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b)) | ConvertFrom-Json } catch { return $null }
    if (-not (Test-DuoToken ([string]$o.t)) -or -not (Test-DuoChannel ([string]$o.c)) -or ([string]$o.r -and -not (Test-DuoChannel ([string]$o.r)))) { return $null }
    return [pscustomobject]@{ Token = [string]$o.t; Reports = [string]$o.r; Chat = [string]$o.c }
}
$script:DuoCfgCache = @{ Key = $null; Token = '' }
function Get-DuoConfig {
    $k = [string](Get-Setting 'duoKey' '')
    if (-not $k) { return $null }
    if ($script:DuoCfgCache.Key -ne $k) { $script:DuoCfgCache = @{ Key = $k; Token = (Unprotect-DuoText $k) } }
    $t = $script:DuoCfgCache.Token; $c = [string](Get-Setting 'duoChat' ''); $r = [string](Get-Setting 'duoReports' '')
    if (-not (Test-DuoToken $t) -or -not (Test-DuoChannel $c)) { return $null }
    return [pscustomobject]@{ Token = $t; Chat = $c; Reports = $(if (Test-DuoChannel $r) { $r } else { '' }); Id = [string](Get-Setting 'duoId' '') }
}
# $inv : objet de ConvertFrom-DuoInvite ; $null = se deconnecter
function Set-DuoConfig($inv) {
    [void](Sync-State)
    foreach ($k in 'duoKey', 'duoReports', 'duoChat', 'duoLast', 'duoId', 'duoPartner') { [void](Get-Setting $k '') }
    $s = $script:State.settings
    if ($inv) {
        $s.duoKey = Protect-DuoText $inv.Token; $s.duoReports = [string]$inv.Reports; $s.duoChat = [string]$inv.Chat
        if (-not $s.duoId) { $s.duoId = [guid]::NewGuid().ToString('N').Substring(0, 12) }
    } else { $s.duoKey = ''; $s.duoReports = ''; $s.duoChat = ''; $s.duoPartner = '' }
    $s.duoLast = ''
    Save-State
}
function Get-DuoName { $n = Get-DuoClean ([string](Get-Setting 'duoName' '')) 30; if ($n) { return $n } else { return (Get-DuoClean $env:USERNAME 30) } }
function Get-DuoPartner { return (Get-DuoClean ([string](Get-Setting 'duoPartner' '')) 30) }

$script:DuoHttp = $null
function Get-DuoHttp {
    if (-not $script:DuoHttp) {
        Add-Type -AssemblyName System.Net.Http
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $h = New-Object Net.Http.HttpClient; $h.Timeout = [TimeSpan]::FromSeconds(20)
        [void]$h.DefaultRequestHeaders.TryAddWithoutValidation('User-Agent', "DiscordBot (https://github.com/SkapiZ/ClaudeSwitch, $AppVersion)")
        $script:DuoHttp = $h
    }
    return $script:DuoHttp
}
function New-DuoRequest([string]$method, [string]$path, $content, [string]$token) {
    $rq = New-Object Net.Http.HttpRequestMessage((New-Object Net.Http.HttpMethod($method)), ($script:DuoApi + $path))
    [void]$rq.Headers.TryAddWithoutValidation('Authorization', "Bot $token")
    if ($content) { $rq.Content = $content }
    return $rq
}
# Message (et fichier joint) : jamais de mention (@everyone et compagnie ne sonnent pas)
function New-DuoMessageContent([string]$text, [string]$fileName = '', [string]$fileText = '') {
    $payload = '{"content":' + (ConvertTo-Json $text -Compress) + ',"allowed_mentions":{"parse":[]}}'
    if (-not $fileName) { return (New-Object Net.Http.StringContent($payload, [Text.Encoding]::UTF8, 'application/json')) }
    $mp = New-Object Net.Http.MultipartFormDataContent
    $mp.Add((New-Object Net.Http.StringContent($payload, [Text.Encoding]::UTF8, 'application/json')), 'payload_json')
    $fc = New-Object Net.Http.ByteArrayContent(, [Text.Encoding]::UTF8.GetBytes($fileText))
    $fc.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::Parse('text/plain; charset=utf-8')
    $mp.Add($fc, 'files[0]', $fileName)
    return , $mp
}
function Send-DuoMessage($cfg, [string]$channel, [string]$text, [string]$fileName = '', [string]$fileText = '') {
    return (Get-DuoHttp).SendAsync((New-DuoRequest 'POST' "/channels/$channel/messages" (New-DuoMessageContent $text $fileName $fileText) $cfg.Token))
}
# Resultat d'un envoi : $null tant qu'il n'est pas fini
function Get-DuoResult($task) {
    if (-not $task.IsCompleted) { return $null }
    if ($task.IsFaulted -or $task.IsCanceled) {
        $m = $(if ($task.Exception) { $task.Exception.GetBaseException().Message } else { 'annule' })
        return [pscustomobject]@{ Ok = $false; Status = 0; Body = ''; Error = $m }
    }
    $r = $task.Result; $b = ''
    try { $b = $r.Content.ReadAsStringAsync().Result } catch {}
    return [pscustomobject]@{ Ok = [bool]$r.IsSuccessStatusCode; Status = [int]$r.StatusCode; Body = $b; Error = '' }
}
function Wait-DuoResult($task, [int]$ms = 20000) {
    try { [void]$task.Wait($ms) } catch {}
    $r = Get-DuoResult $task
    if (-not $r) { return [pscustomobject]@{ Ok = $false; Status = 0; Body = ''; Error = 'delai depasse' } }
    return $r
}
# Verifie le salon "a deux" : @{ Ok ; Text } (nom du salon, ou ce qui ne va pas)
function Test-DuoLink {
    $cfg = Get-DuoConfig
    if (-not $cfg) { return [pscustomobject]@{ Ok = $false; Text = (T 'duo.status.off') } }
    $r = Wait-DuoResult ((Get-DuoHttp).SendAsync((New-DuoRequest 'GET' "/channels/$($cfg.Chat)" $null $cfg.Token))) 15000
    if ($r.Ok) { $n = ''; try { $n = Get-DuoClean ([string]($r.Body | ConvertFrom-Json).name) 40 } catch {}; return [pscustomobject]@{ Ok = $true; Text = (T 'duo.test.ok' $n) } }
    $k = $(switch ($r.Status) { 0 { 'duo.test.net' } 401 { 'duo.test.401' } 403 { 'duo.test.403' } 404 { 'duo.test.404' } default { 'duo.test.other' } })
    Write-Log "A deux : test refuse ($($r.Status) $($r.Error))"
    return [pscustomobject]@{ Ok = $false; Text = (T $k $r.Status) }
}
# Ce qu'on envoie : lisible dans Discord, avec une petite ligne que l'autre app reconnait
function Format-DuoOut([string]$kind, [string]$name, [string]$id) {
    return (T "duo.out.$kind" $name) + "`n-# cs:$($kind):$id"
}
# Messages recus (reponse de l'API) -> @{ Events ; Last }. Les miens sont ignores ; ceux de l'autre app
# sont reconnus a leur ligne cs: ; ceux tapes a la main dans le salon (telephone) sont du texte.
function ConvertFrom-DuoMessages([string]$json, [string]$myId) {
    # ConvertFrom-Json (PowerShell 5.1) rend la liste d'un bloc : on la deballe
    $arr = @(); try { $parsed = $json | ConvertFrom-Json; $arr = @($parsed) } catch { return [pscustomobject]@{ Events = @(); Last = '' } }
    $arr = @($arr | Where-Object { [string]$_.id -match '^\d{1,22}$' } | Sort-Object { [decimal][string]$_.id })
    $ev = foreach ($m in $arr) {
        $content = [string]$m.content
        $tag = [regex]::Match($content, '(?m)^-# cs:([a-z]+):([0-9a-f]{0,32})\s*$')
        if ($tag.Success) {
            if ($myId -and $tag.Groups[2].Value -eq $myId) { continue }
            $kind = $tag.Groups[1].Value
            if ($kind -eq 'gift') {
                $cr = ConvertFrom-CreationCode $content; if (-not $cr) { continue }
                $nm = [regex]::Match($content, '\*\*([^*\r\n]{1,40})\*\*'); $who = $(if ($nm.Success) { Get-DuoClean $nm.Groups[1].Value 30 } else { '' })
                [pscustomobject]@{ Id = [string]$m.id; Kind = 'gift'; From = $who; Text = $cr.name; Creation = $cr }
                continue
            }
            if ($DuoKinds -notcontains $kind) { continue }
            $nm = [regex]::Match($content, '\*\*([^*\r\n]{1,40})\*\*')
            [pscustomobject]@{ Id = [string]$m.id; Kind = $kind; From = $(if ($nm.Success) { Get-DuoClean $nm.Groups[1].Value 30 } else { '' }); Text = '' }
        } elseif (-not $m.author.bot -and $content.Trim()) {
            $who = $(if ($m.author.global_name) { [string]$m.author.global_name } else { [string]$m.author.username })
            [pscustomobject]@{ Id = [string]$m.id; Kind = 'text'; From = (Get-DuoClean $who 30); Text = (Get-DuoClean $content 160) }
        }
    }
    return [pscustomobject]@{ Events = @($ev); Last = $(if ($arr.Count) { [string]$arr[-1].id } else { '' }) }
}

# Envoi d'un rapport (Signaler un souci) : la description en message, le rapport en fichier joint
function Send-DuoReport([string]$desc, [string]$report) {
    $cfg = Get-DuoConfig
    if (-not $cfg -or -not $cfg.Reports) { return $null }
    $text = "**$(Get-DuoName)** · Claude Switch v$AppVersion`n" + $(if ($desc) { Get-DuoClean $desc 1500 } else { '-' })
    return (Wait-DuoResult (Send-DuoMessage $cfg $cfg.Reports $text ('rapport-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.txt') $report))
}

# Offrir une creation : le code est dans le message ($null s'il est trop long pour Discord)
function Send-DuoGift($c) {
    $cfg = Get-DuoConfig; if (-not $cfg) { return $null }
    $text = (T 'create.gift.out' (Get-DuoName) $c.name) + "`n``$(ConvertTo-CreationCode $c)```n-# cs:gift:$($cfg.Id)"
    if ($text.Length -gt 1990) { return $null }
    return (Wait-DuoResult (Send-DuoMessage $cfg $cfg.Chat $text))
}

# Cote icone : lecture du salon toutes les 20 s, sans jamais bloquer (une requete a la fois, resultat
# pris au passage suivant), envois en attente, et ce qu'on montre quand l'autre ecrit
$script:Duo = @{ Task = $null; Kind = ''; NextPoll = [datetime]::MinValue; Fail = 0; Sends = (New-Object Collections.ArrayList); LastDone = [datetime]::MinValue; Said401 = $false }
function Send-DuoKind([string]$kind) {
    $cfg = Get-DuoConfig
    if (-not $cfg) { return }
    $p = Get-DuoPartner
    $say = $(if ($p) { T 'duo.sent' $p } else { T 'duo.sent.anon' })
    [void]$script:Duo.Sends.Add(@{ Task = (Send-DuoMessage $cfg $cfg.Chat (Format-DuoOut $kind (Get-DuoName) $cfg.Id)); Say = $say })
    if ($say -and $script:Comp) { New-CompFx 3 ([string][char]0x2665) '#FF7A9A' }
}
function Update-Duo {
    $cfg = Get-DuoConfig
    if (-not $cfg) { return }
    $d = $script:Duo
    foreach ($s in @($d.Sends)) {
        $r = Get-DuoResult $s.Task
        if (-not $r) { continue }
        [void]$d.Sends.Remove($s)
        if (-not $r.Ok) { Write-Log "A deux : envoi refuse ($($r.Status) $($r.Error))"; if ($s.Say -and $script:Comp) { Show-CompSay (T 'duo.sendfail') '#FF7A8A' 6 } }
        elseif ($s.Say -and $script:Comp) { Show-CompSay $s.Say '#FF8CC8' 4 }
    }
    if ($d.Task) {
        $r = Get-DuoResult $d.Task
        if (-not $r) { return }
        $d.Task = $null
        if ($r.Ok) {
            $d.Fail = 0; $d.Said401 = $false
            $res = ConvertFrom-DuoMessages $r.Body $cfg.Id
            if ($res.Last -and $res.Last -ne [string](Get-Setting 'duoLast' '')) { [void](Sync-State); [void](Get-Setting 'duoLast' ''); $script:State.settings.duoLast = $res.Last; Save-State }
            # Premiere lecture : on part du dernier message, sans rejouer l'historique
            if ($d.Kind -eq 'poll') { foreach ($e in @($res.Events | Select-Object -Last 5)) { try { Invoke-DuoEvent $e } catch { Write-Log "A deux : $_" } } }
        } else {
            $d.Fail++
            $wait = $(if ($r.Status -eq 429) { 60 } elseif ($r.Status -in 401, 403, 404) { 600 } else { [Math]::Min(300, 20 * [Math]::Pow(2, $d.Fail)) })
            $d.NextPoll = (Get-Date).AddSeconds($wait)
            if (-not $d.Said401 -or $r.Status -notin 401, 403, 404) { Write-Log "A deux : lecture refusee ($($r.Status) $($r.Error)), nouvel essai dans $([int]$wait) s" }
            if ($r.Status -in 401, 403, 404) { $d.Said401 = $true }
        }
        return
    }
    if ((Get-Date) -lt $d.NextPoll) { return }
    $d.NextPoll = (Get-Date).AddSeconds(20)
    $last = [string](Get-Setting 'duoLast' '')
    $d.Kind = $(if ($last) { 'poll' } else { 'first' })
    $path = "/channels/$($cfg.Chat)/messages?limit=" + $(if ($last) { "20&after=$last" } else { '1' })
    $d.Task = (Get-DuoHttp).SendAsync((New-DuoRequest 'GET' $path $null $cfg.Token))
}
function Invoke-DuoEvent($e) {
    if ($e.From -and $e.Kind -ne 'text' -and $e.From -ne (Get-DuoPartner)) { [void](Sync-State); [void](Get-Setting 'duoPartner' ''); $script:State.settings.duoPartner = $e.From; Save-State }
    $name = $(if ($e.From) { $e.From } else { T 'duo.someone' })
    if ($e.Kind -eq 'gift') { $e.Creation.by = $name; if (-not (Save-Creation $e.Creation)) { Write-Log 'Cadeau recu : trop de creations'; return } }
    $text = $(if ($e.Kind -eq 'gift') { T 'create.gift.in' $name $e.Text } elseif ($e.Kind -eq 'text') { T 'duo.in.text' $name $e.Text } else { T "duo.in.$($e.Kind)" $name })
    if ($script:Comp -and -not (Test-CompDnd)) {
        Invoke-CompReact 'happy' $text '#FF8CC8' $(if ($e.Kind -in 'text', 'gift') { 10 } else { 7 })
        $g = $(switch ($e.Kind) { 'coffee' { [string][char]0x2615 } 'think' { [string][char]0x2601 } 'text' { [string][char]0x2709 } default { [string][char]0x2665 } })
        New-CompFx 5 $g '#FF7A9A'
        [void](Play-CompSound 'duo')
        return
    }
    if (Test-CompDnd) { return }
    try {
        if ($script:Toasts) { Send-ToastXml (New-DuoToastXml $text) 'duo'; return }
    } catch { Write-Log "Notification (a deux) : $_" }
    if ($ni) { $ni.ShowBalloonTip(6000, 'Claude Switch', $text, 'Info') }
}
function New-DuoToastXml([string]$text) {
    $e = [Security.SecurityElement]::Escape($text)
    return '<toast launch="claudeswitch:open" activationType="protocol"><visual><binding template="ToastGeneric"><text>' + $e + '</text></binding></visual></toast>'
}
# ---------------------------------------------------------------------
#  Sons : seulement les utiles (Claude a fini, Claude t'attend, un coucou). Petits sons fabriques ici,
#  doux et courts. Jamais en ne pas deranger, en reunion, en plein ecran.
# ---------------------------------------------------------------------
$CompSoundNotes = @{
    done = @(@(880, 90), @(1318.5, 240))
    ask  = @(@(659.3, 110), @(987.8, 230))
    duo  = @(@(1046.5, 90), @(1318.5, 90), @(1568, 280))
}
$script:CompSoundCache = @{}
function New-ToneWav([object[]]$notes, [double]$vol = 0.16) {
    $rate = 22050; $ms = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter($ms)
    $total = 0; foreach ($n in $notes) { $total += [int]($rate * $n[1] / 1000) }
    $a = [Text.Encoding]::ASCII
    $w.Write($a.GetBytes('RIFF')); $w.Write([int](36 + $total * 2)); $w.Write($a.GetBytes('WAVEfmt ')); $w.Write([int]16); $w.Write([int16]1); $w.Write([int16]1)
    $w.Write([int]$rate); $w.Write([int]($rate * 2)); $w.Write([int16]2); $w.Write([int16]16); $w.Write($a.GetBytes('data')); $w.Write([int]($total * 2))
    foreach ($n in $notes) {
        $f = [double]$n[0]; $cnt = [int]($rate * $n[1] / 1000); $k = 2 * [Math]::PI * $f / $rate
        for ($i = 0; $i -lt $cnt; $i++) {
            $env = [Math]::Min(1.0, $i / 180.0) * [Math]::Exp(-3.0 * $i / $cnt)
            $w.Write([int16](([Math]::Sin($k * $i) * 0.82 + [Math]::Sin(2 * $k * $i) * 0.18) * $env * $vol * 32767))
        }
    }
    $w.Flush(); $ms.Position = 0
    return $ms
}
function Play-CompSound([string]$kind) {
    if (-not $CompSoundNotes.ContainsKey($kind) -or -not [bool](Get-Setting 'compSounds' $true) -or $script:CompNoAnim) { return $false }
    if ((Test-CompDnd) -or $script:Ctx.Meeting) { return $false }
    try { if (Test-CompFullscreen) { return $false } } catch {}
    try {
        if (-not $script:CompSoundCache[$kind]) { $p = New-Object Media.SoundPlayer((New-ToneWav $CompSoundNotes[$kind])); $p.Load(); $script:CompSoundCache[$kind] = $p }
        $script:CompSoundCache[$kind].Play()
        return $true
    } catch { Write-Log "Son du compagnon : $_"; return $false }
}

# ---------------------------------------------------------------------
#  Autour : reunion (micro utilise), absence (rien touche depuis 10 min), musique ou video en cours,
#  batterie faible, tard le soir. Regarde toutes les 5 s par l'icone.
# ---------------------------------------------------------------------
$script:Ctx = @{ Away = $false; AwayDone = 0; AwayWait = 0; Meeting = $false; Music = $false; Eco = $false; Tick = 0 }
function Get-IdleSeconds {
    if (-not ('CS.Input' -as [type])) {
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; namespace CS { public static class Input { [StructLayout(LayoutKind.Sequential)] struct LII { public uint cbSize; public uint dwTime; } [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LII p); public static double IdleSeconds() { LII l = new LII(); l.cbSize = (uint)Marshal.SizeOf(l); if (!GetLastInputInfo(ref l)) return 0; return unchecked((uint)Environment.TickCount - l.dwTime) / 1000.0; } } }'
    }
    return [CS.Input]::IdleSeconds()
}
# Micro en cours d'utilisation par une appli (Windows le note pour l'icone de confidentialite)
function Test-MicInUse {
    $base = 'Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone'
    foreach ($sub in $base, "$base\NonPackaged") {
        $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($sub)
        if (-not $k) { continue }
        try {
            foreach ($n in $k.GetSubKeyNames()) {
                $a = $k.OpenSubKey($n); if (-not $a) { continue }
                try { $st = $a.GetValue('LastUsedTimeStop'); if ($null -ne $st -and [long]$st -eq 0 -and [long]$a.GetValue('LastUsedTimeStart', 0) -gt 0) { return $true } } finally { $a.Close() }
            }
        } finally { $k.Close() }
    }
    return $false
}
# Musique ou video en lecture (commandes multimedia de Windows) ; coupe pour de bon si indisponible
$script:MediaMgr = $null; $script:MediaOff = $false
function Test-MediaPlaying {
    if ($script:MediaOff) { return $false }
    try {
        if (-not $script:MediaMgr) {
            Add-Type -AssemblyName System.Runtime.WindowsRuntime
            $mt = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime]
            $asTask = @([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
            $t = $asTask.MakeGenericMethod($mt).Invoke($null, @($mt::RequestAsync()))
            if (-not $t.Wait(3000)) { throw 'delai depasse' }
            $script:MediaMgr = $t.Result
        }
        foreach ($s in @($script:MediaMgr.GetSessions())) { if ([string]$s.GetPlaybackInfo().PlaybackStatus -eq 'Playing') { return $true } }
        return $false
    } catch { $script:MediaOff = $true; Write-Log "Musique : indisponible ($_)"; return $false }
}
function Test-LowBattery {
    $ps = [Windows.Forms.SystemInformation]::PowerStatus
    return ([string]$ps.PowerLineStatus -eq 'Offline' -and $ps.BatteryLifePercent -le 0.2)
}
function Update-Context {
    $x = $script:Ctx; $x.Tick++
    $c = $script:Comp
    # Absence : 10 min sans clavier ni souris. Au retour, ce qui s'est passe entre-temps.
    $idle = 0; try { $idle = Get-IdleSeconds } catch {}
    if (-not $x.Away -and $idle -ge 600) { $x.Away = $true; $x.AwayDone = 0; $x.AwayWait = 0 }
    elseif ($x.Away -and $idle -lt 5) {
        $x.Away = $false
        if ($c -and ($x.AwayDone -or $x.AwayWait) -and -not (Test-CompDnd)) {
            $parts = @(); if ($x.AwayDone) { $parts += T 'ctx.back.done' $x.AwayDone }; if ($x.AwayWait) { $parts += T 'ctx.back.wait' $x.AwayWait }
            Wake-Comp
            Invoke-CompReact 'happy' (T 'ctx.back' ($parts -join ', ')) $(if ($x.AwayWait) { '#FFB38A' } else { '#8CEBD7' }) 9
        }
    }
    # Reunion : micro pris. Le compagnon se tait (pas de son, pas de fredonnement)
    if ($x.Tick % 2 -eq 0) {
        $m = $false; try { $m = Test-MicInUse } catch {}
        if ($m -and -not $x.Meeting -and $c -and -not $c.Hidden -and -not (Test-CompDnd)) { Show-CompSay (T 'ctx.meeting') '#9C93AE' 4 }
        $x.Meeting = $m
    }
    $x.Eco = $false; try { $x.Eco = Test-LowBattery } catch {}
    if (-not $c) { return }
    $c.Quiet = $x.Meeting -or $x.Eco
    # Musique : il se dandine (seulement au repos, pas en economie de batterie)
    if ($x.Tick % 2 -eq 1) { $x.Music = Test-MediaPlaying }
    Set-CompDance $c ($x.Music -and -not $x.Eco -and -not $c.Hidden -and $c.Mood -eq 'idle' -and -not $c.Drag)
    if ($c.Dancing -and $x.Tick % 3 -eq 0) { New-CompFx 1 ([string][char]0x266A) '#B79CFF' }
    # Tard le soir, Claude travaille encore : une fois par nuit
    $h = (Get-Date).Hour
    if ($h -lt 5 -and -not $c.Hidden -and -not (Test-CompDnd) -and @(Get-CompSessions | Where-Object { $_.Status -eq 'busy' }).Count) {
        $night = (Get-Date).ToString('yyyy-MM-dd')
        if ([string](Get-Setting 'compLate' '') -ne $night) {
            [void](Sync-State); [void](Get-Setting 'compLate' ''); $script:State.settings.compLate = $night; Save-State
            Show-CompSay (T 'ctx.late') '#B79CFF' 7
        }
    }
}
# Sessions qui finissent ou attendent pendant l'absence (compte pour le "Re !")
function Add-ContextAlert([string]$kind) {
    if (-not $script:Ctx.Away) { return }
    if ($kind -eq 'waiting') { $script:Ctx.AwayWait++ } else { $script:Ctx.AwayDone++ }
}
