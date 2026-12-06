# Partie de Claude Switch : l'icone pres de l'horloge (-Tray) et tout ce qu'elle surveille en fond
# (sessions Claude Code, quota, compagnon, mises a jour silencieuses, fenetre preparee).
# Chargee par ClaudeSwitch.ps1 (. Get-AppPart) seulement quand l'app est lancee avec -Tray, dans sa
# portee : memes variables, memes fonctions. Se termine par exit (l'icone vit jusqu'a ce qu'on la quitte).

$created = $false
$script:TrayMutex = New-Object Threading.Mutex($true, $TrayMutexName, [ref]$created)
if (-not $created) { exit }   # deja lancee
$quitEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, $TrayQuitName)
$notifTestEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, $NotifTestName)
$script:NextUpdCheck = (Get-Date).AddMinutes(2); $script:BgUpd = $null
$script:AutoTried = @{}; $script:AutoUpd = $null
[void]$quitEv.Reset()

# Raccourci clavier global (RegisterHotKey) + menu sombre : petit bout de C#
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Windows.Forms;
using System.Runtime.InteropServices;
namespace ClaudeSwitchUi {
    public class HotkeyWindow : NativeWindow {
        [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
        [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr h, int id);
        public event EventHandler Pressed;
        bool registered;
        public HotkeyWindow() { CreateHandle(new CreateParams()); }
        public bool Set(uint mods, uint vk) {
            Clear();
            if (vk == 0) return true;
            registered = RegisterHotKey(Handle, 1, mods | 0x4000, vk);   // 0x4000 = pas de repetition
            return registered;
        }
        public void Clear() { if (registered) { UnregisterHotKey(Handle, 1); registered = false; } }
        protected override void WndProc(ref Message m) {
            if (m.Msg == 0x0312 && Pressed != null) Pressed(this, EventArgs.Empty);
            base.WndProc(ref m);
        }
    }
    public static class Native {
        [DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr h);
    }
    public class DarkColors : ProfessionalColorTable {
        static Color Bg = Color.FromArgb(33, 28, 43), Hover = Color.FromArgb(58, 51, 80), Line = Color.FromArgb(63, 55, 84);
        public override Color ToolStripDropDownBackground { get { return Bg; } }
        public override Color ImageMarginGradientBegin { get { return Bg; } }
        public override Color ImageMarginGradientMiddle { get { return Bg; } }
        public override Color ImageMarginGradientEnd { get { return Bg; } }
        public override Color MenuBorder { get { return Line; } }
        public override Color MenuItemBorder { get { return Hover; } }
        public override Color MenuItemSelected { get { return Hover; } }
        public override Color MenuItemSelectedGradientBegin { get { return Hover; } }
        public override Color MenuItemSelectedGradientEnd { get { return Hover; } }
        public override Color MenuItemPressedGradientBegin { get { return Hover; } }
        public override Color MenuItemPressedGradientEnd { get { return Hover; } }
        public override Color SeparatorDark { get { return Line; } }
        public override Color SeparatorLight { get { return Bg; } }
    }
    public class DarkRenderer : ToolStripProfessionalRenderer {
        public DarkRenderer() : base(new DarkColors()) { RoundedEdges = false; }
        // Fond des lignes dessine ici : le rendu standard garde le bleu de Windows au survol
        protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) {
            Rectangle r = new Rectangle(2, 0, e.Item.Width - 4, e.Item.Height);
            Color c = (e.Item.Selected && e.Item.Enabled) ? Color.FromArgb(58, 51, 80) : Color.FromArgb(33, 28, 43);
            using (SolidBrush b = new SolidBrush(c)) { e.Graphics.FillRectangle(b, r); }
        }
        protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) {
            e.TextColor = e.Item.Enabled ? Color.FromArgb(242, 238, 248) : Color.FromArgb(120, 112, 140);
            base.OnRenderItemText(e);
        }
    }
}
'@

[Windows.Forms.Application]::EnableVisualStyles()
$ni = New-Object Windows.Forms.NotifyIcon
$icoFile = Join-Path $AppDir 'ClaudeSwitch.ico'
# Taille exacte demandee par Windows (16, 20 ou 24 px selon la mise a l'echelle) : icone nette
$script:BaseIcon = $(if (Test-Path $icoFile) { New-Object Drawing.Icon((New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($icoFile))), [Windows.Forms.SystemInformation]::SmallIconSize) } else { [Drawing.SystemIcons]::Application })
$ni.Icon = $script:BaseIcon
$script:TrayHIcon = [IntPtr]::Zero

# Icone + infobulle : pastille de la couleur du compte actif en bas a droite
function Update-TrayLook {
    $acc = Get-Acc $script:State.desktopActive
    $ni.Text = $(if ($acc) { ("Claude Switch : " + $acc.name) } else { 'Claude Switch' }) -replace '^(.{60}).+$', '$1…'
    $bmp = $script:BaseIcon.ToBitmap()
    if ($acc) {
        $g = [Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'
        $s = $bmp.Width; $d = [Math]::Round($s * 0.5)
        $g.FillEllipse((New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(26, 22, 34))), ($s - $d - 0.5), ($s - $d - 0.5), $d + 0.5, $d + 0.5)
        $g.FillEllipse((New-Object Drawing.SolidBrush([Drawing.ColorTranslator]::FromHtml($acc.color))), ($s - $d + 1), ($s - $d + 1), ($d - 2.5), ($d - 2.5))
        $g.Dispose()
    }
    $h = $bmp.GetHicon(); $bmp.Dispose()
    $ni.Icon = [Drawing.Icon]::FromHandle($h)
    if ($script:TrayHIcon -ne [IntPtr]::Zero) { [void][ClaudeSwitchUi.Native]::DestroyIcon($script:TrayHIcon) }
    $script:TrayHIcon = $h
}

# Raccourci clavier : passe au compte suivant
$hotkey = New-Object ClaudeSwitchUi.HotkeyWindow
$script:HotkeyLabel = ''
function Update-Hotkey {
    $hk = Get-Setting 'hotkey' $null
    $label = $(if ($hk) { [string]$hk.label } else { '' })
    if ($label -eq $script:HotkeyLabel) { return }
    $script:HotkeyLabel = $label
    if (-not $hk) { $hotkey.Clear(); return }
    if ($hotkey.Set([uint32]$hk.mods, [uint32]$hk.vk)) { Write-Log "Raccourci clavier : $label" }
    else {
        Write-Log "Raccourci clavier refuse (deja pris) : $label"
        $ni.ShowBalloonTip(6000, 'Claude Switch', (T 'tray.hotkeytaken' $label), 'Warning')
    }
}
$hotkey.add_Pressed({
    [void](Sync-State)
    $accs = @($script:State.accounts)
    if ($accs.Count -lt 2) { return }
    $ids = @($accs | ForEach-Object { $_.id })
    Invoke-TraySwitch $accs[([array]::IndexOf($ids, $script:State.desktopActive) + 1) % $accs.Count].id
})

function Confirm-TrayClose($acc) {
    $owner = New-Object Windows.Forms.Form
    $owner.TopMost = $true; $owner.ShowInTaskbar = $false; $owner.Opacity = 0; $owner.StartPosition = 'CenterScreen'
    $owner.Show()
    $r = [Windows.Forms.MessageBox]::Show($owner, (T 'confirm.tray' $acc.name), 'Claude Switch', 'YesNo', 'Question')
    $owner.Close()
    return ($r -eq 'Yes')
}

function Invoke-TraySwitch([string]$id) {
    if ($script:Switching) { return }
    [void](Sync-State)
    $acc = Get-Acc $id
    if (-not $acc) { return }
    $kind = Get-SwitchKind $acc
    if ($kind -eq 'already') {
        Start-ClaudeIfClosed
        if ($script:Comp -and (Test-CompCovers)) { Show-CompSay ((Get-SwitchMessage $acc $kind) -replace "`n", ' ') '#8CEBD7' 4 }
        else { $ni.ShowBalloonTip(2000, 'Claude Switch', (Get-SwitchMessage $acc $kind), 'Info') }
        return
    }
    if ((Get-Setting 'confirmClose' $true) -and (Test-ClaudeWillClose $acc)) {
        if (-not (Confirm-TrayClose $acc)) { return }
    }
    try {
        Invoke-Switch $acc { param($m) $ni.Text = "Claude Switch : $m" }
        if ($script:SwitchWarning) { $ni.ShowBalloonTip(8000, 'Claude Switch', (T 'sw.attention' $script:SwitchWarning), 'Warning') }
        # Le compagnon annonce deja le changement de compte (il tourne sur lui-meme) : pas de doublon
        elseif (-not ($script:Comp -and (Test-CompCovers))) { $ni.ShowBalloonTip(3000, 'Claude Switch', ((Get-SwitchMessage $acc $kind) -replace "`n", ' '), 'Info') }
    } catch {
        Write-Log "ERREUR : $_"
        $ni.ShowBalloonTip(6000, 'Claude Switch', (T 'sw.fail' $_.Exception.Message), 'Error')
    } finally {
        [void](Sync-State)
        Update-TrayLook
    }
}

# Sessions Claude Code : notification quand une session passe de "en cours" a "fini", ou se met
# a attendre une reponse. Pas pour celles de l'onglet Code de l'app Claude : l'app previent deja.
# Au premier passage on ne fait que noter l'etat (pas de notification pour ce qui etait deja la).
$script:SessPrev = $null
$script:TraySess = @{}
$script:NotifPid = 0
$script:SessBusy = @{}
# Vraie notification Windows : seulement depuis la copie installee (l'adresse du clic pointe vers elle)
$script:Toasts = $false
if ($AppDir -eq $InstallDir -and -not $env:CLAUDESWITCH_ROOT) {
    try { Register-Notifications; $script:Toasts = $true } catch { Write-Log "Notifications Windows : $_" }
}
$script:PlanSeen = @{}; $script:PlanSaidAt = [datetime]::MinValue; $script:TestSeen = @{}
$script:WorkLast = $null; $script:WorkPend = @{}; $script:WorkSaved = Get-Date
function Update-CodeWatch {
    $all = Get-AllCodeSessions
    try { Add-SessionPlans $all } catch { Write-Log "Avancement des sessions : $_" }
    $script:TraySess = $all
    try { Update-PlanTalk $all } catch { Write-Log "Avancement : $_" }
    try { Update-FormatWarn } catch {}
    try { Update-WorkTime $all } catch { Write-Log "Temps de travail : $_" }
    $r = Get-SessionAlert $script:SessPrev $all $script:SessBusy
    $script:SessPrev = $r.Seen
    $script:SessBusy = $r.Busy
    $script:ToastSilent = $false
    if ($r.Alert) {
        $wait = $r.Alert.Kind -eq 'waiting'
        try { Add-ContextAlert $r.Alert.Kind } catch {}
        Add-AlertHistory ((T $(if ($wait) { 'comp.waiting' } else { 'comp.done' }) (Get-AlertTitle $r.Alert)) + ' · ' + $r.Alert.Account.name) $(if ($wait) { '#FFB38A' } else { '#8CEBD7' }) ([int]$r.Alert.Session.Pid)
    }
    if ($r.Alert -and $script:Comp) {
        try {
            $script:CompSess = $all
            $pl = $r.Alert.Session.Plan
            $ad = Get-AlertDetail $r.Alert
            if ($r.Alert.Kind -eq 'waiting') { Invoke-CompReact 'worried' $(if ($ad) { T 'comp.waiting.ask' (Get-AlertTitle $r.Alert) $ad } else { T 'comp.waiting' (Get-AlertTitle $r.Alert) }) '#FFB38A' 9 }
            elseif ($pl -and $pl.Total -gt 1 -and $pl.Done -eq $pl.Total) { Invoke-CompReact 'happy' (T 'comp.done.plan' (Get-AlertTitle $r.Alert) $pl.Total) '#8CEBD7' 7 }
            else { Invoke-CompReact 'happy' (T 'comp.done' (Get-AlertTitle $r.Alert)) '#8CEBD7' 7 }
            # Son utile (fini / t'attend) ; la notification Windows eventuelle reste alors muette
            if (-not (Test-SessionInFront $r.Alert.Session $all)) { $script:ToastSilent = Play-CompSound $(if ($r.Alert.Kind -eq 'waiting') { 'ask' } else { 'done' }) }
        } catch { Write-Log "Compagnon : $_" }
    }
    if (-not $r.Alert -or -not (Get-Setting 'notifyCode' $true) -or (Test-CompDnd)) { return }
    if ($script:Comp -and (Test-CompCovers)) { return }   # le compagnon vient de le dire
    # Deja sous tes yeux : pas la peine de te prevenir
    try { if (Test-SessionInFront $r.Alert.Session $all) { return } } catch {}
    $script:NotifPid = $r.Alert.Session.Pid
    if ($script:Toasts) {
        try { Show-CodeToast $r.Alert; return } catch { Write-Log "Notification Windows : $_" ; $script:Toasts = $false }
    }
    $ni.ShowBalloonTip(6000, (Get-AlertTitle $r.Alert), ((Get-AlertStatus $r.Alert) + ' · ' + $r.Alert.Account.name), 'Info')
}
# Temps de travail de Claude : chaque passage ajoute le temps ecoule aux comptes qui ont une session en
# cours (30 s au plus : un PC en veille ne compte pas). Ecrit sur le disque une fois par minute.
function Update-WorkTime($all) {
    $now = Get-Date
    if ($script:WorkLast) {
        $dt = [Math]::Min(30, ($now - $script:WorkLast).TotalSeconds)
        foreach ($a in @($script:State.accounts)) {
            if (@($all[$a.id] | Where-Object { $_ -and $_.Status -eq 'busy' }).Count) { $script:WorkPend[$a.id] = [double]$script:WorkPend[$a.id] + $dt }
        }
    }
    $script:WorkLast = $now
    if ($script:WorkPend.Count -and ($now - $script:WorkSaved).TotalSeconds -ge 60) { Add-WorkTime $script:WorkPend $now; $script:WorkPend = @{}; $script:WorkSaved = $now }
}
# Forme des fichiers de Claude changee depuis plus de 3 min : on previent une fois (par zone et par
# version de Claude Switch), avec le detail dans le journal pour la corriger
function Update-FormatWarn {
    $warned = @(([string](Get-Setting 'formatWarned' '')).Split(';') | Where-Object { $_ })
    foreach ($z in Get-FormatIssues 180) {
        $key = "$z@$AppVersion"
        if ($warned -contains $key) { continue }
        Write-Log "ERREUR format de Claude change ($z) : $($script:FormatSeen[$z].Detail)"
        [void](Sync-State); [void](Get-Setting 'formatWarned' ''); $script:State.settings.formatWarned = (@($warned + $key) | Select-Object -Last 12) -join ';'; Save-State
        $warned += $key
        $txt = T 'format.warn' (T "format.area.$z")
        Add-AlertHistory $txt '#FFB38A'
        if ($script:Comp -and -not (Test-CompDnd)) { Invoke-CompReact 'worried' $txt '#FFB38A' 10 }
    }
}
# Etape terminee dans la liste de Claude : une petite phrase du compagnon ("3/7 faites, maintenant : ...").
# Pas plus d'une toutes les 2 min 30, jamais en "ne pas deranger", rien pour la derniere (le "fini" le dit).
function Update-PlanTalk($all) {
    $now = Get-Date
    foreach ($a in @($script:State.accounts)) {
        foreach ($s in @($all[$a.id] | Where-Object { $_ -and $_.Plan -and $_.Status -eq 'busy' -and -not $_.Desktop })) {
            $p = $s.Plan; $prev = $script:PlanSeen[$s.SessionId]
            $script:PlanSeen[$s.SessionId] = $p.Done
            if ($null -eq $prev -or $p.Done -le $prev -or $p.Total -lt 3 -or $p.Done -ge $p.Total) { continue }
            if (($now - $script:PlanSaidAt).TotalSeconds -lt 150) { continue }
            if (-not $script:Comp -or (Test-CompDnd)) { continue }
            $script:PlanSaidAt = $now
            $txt = $(if ($p.Current) { T 'comp.step.next' $s.Name $p.Done $p.Total $p.Current } else { T 'comp.step' $s.Name $p.Done $p.Total })
            Show-CompSay $txt '#B79CFF' 7 'low'
        }
        # Tests lances par Claude : seulement les moments qui comptent (lance, echec, tout passe).
        # Un echec passe avant le reste (45 s d'ecart suffisent) ; "lance" seulement sans liste d'etapes.
        foreach ($s in @($all[$a.id] | Where-Object { $_ -and $_.Tests -and $_.Status -eq 'busy' -and -not $_.Desktop })) {
            $t = $s.Tests
            $state = "$($t.Id)|$(if ($t.Running) { 'run' } elseif ($t.Failed) { 'fail' } else { 'ok' })"
            $prev = $script:TestSeen[$s.SessionId]; $script:TestSeen[$s.SessionId] = $state
            if ($null -eq $prev -or $prev -eq $state) { continue }
            if (-not $script:Comp -or (Test-CompDnd)) { continue }
            $gap = ($now - $script:PlanSaidAt).TotalSeconds
            $txt = $null; $col = '#B79CFF'
            if ($t.Running) { if (-not $s.Plan -and $gap -ge 150) { $txt = T 'comp.tests.run' $s.Name } }
            elseif ($t.Failed -gt 0) { if ($gap -ge 45) { $txt = T 'comp.tests.fail' $s.Name $t.Failed; $col = '#FFB38A' } }
            elseif ($t.Failed -lt 0) { if ($gap -ge 45) { $txt = T 'comp.tests.failx' $s.Name; $col = '#FFB38A' } }
            elseif ($gap -ge 150) { $txt = $(if ($t.Passed) { T 'comp.tests.ok' $s.Name $t.Passed } else { T 'comp.tests.okx' $s.Name }); $col = '#8CEBD7' }
            if ($txt) { $script:PlanSaidAt = $now; Show-CompSay $txt $col 7 'low' }
        }
    }
}
# Quota de chaque compte : alerte a 90 %, puis quand il revient (toutes les 30 s, lectures en cache)
$script:QuotaPrev = $null
$script:TrayQuota = @{}
function Get-AllQuotas {
    $qs = @{}
    foreach ($a in @($script:State.accounts)) { $q = Get-AccountQuota $a; if ($q) { $qs[$a.id] = $q } }
    return $qs
}
function Update-QuotaWatch {
    $qs = Get-AllQuotas
    $script:TrayQuota = $qs
    try {
        $act = $script:State.desktopActive; $qa = $qs[$act]
        if ($act -and $qa -and $qa.FiveHourFull -and ($qa.FiveHourFull - (Get-Date)).TotalMinutes -le 30 -and $script:EtaWarned -ne "$act|$($qa.FiveHourReset)") {
            $script:EtaWarned = "$act|$($qa.FiveHourReset)"
            $alt = Get-BestAccount $qs $act; $accA = @($script:State.accounts | Where-Object { $_.id -eq $act })[0]
            $hh = $qa.FiveHourFull.ToString('t', [Globalization.CultureInfo]::GetCultureInfo($script:Lang))
            $msg = $(if ($alt) { T 'comp.eta.switch' $accA.name $hh $alt.name } else { T 'comp.eta' $accA.name $hh })
            Write-Log "Quota : $($accA.name) plein vers $hh"
            Add-AlertHistory $msg '#FFB38A'
            if ($script:Comp -and (Test-CompCovers)) { Invoke-CompReact 'worried' $msg '#FFB38A' 10 }
            elseif ((Get-Setting 'notifyQuota' $true) -and -not (Test-CompDnd)) { $script:NotifPid = 0; $ni.ShowBalloonTip(6000, $accA.name, $msg, 'Info') }
        }
    } catch { Write-Log "Prevision quota : $_" }
    $r = Get-QuotaAlerts $script:QuotaPrev $qs
    $script:QuotaPrev = $r.State
    foreach ($al in @($r.Alerts)) {
        if ($al.Kind -eq 'back') { Add-AlertHistory (T 'comp.quotaback' $al.Account.name) '#8CEBD7' }
        else { Add-AlertHistory (T 'comp.quotahigh' $al.Account.name $al.Pct) '#FF7A8A' }
    }
    if ($script:Comp) {
        foreach ($al in @($r.Alerts)) {
            try {
                if ($al.Kind -eq 'back') { Invoke-CompReact 'happy' (T 'comp.quotaback' $al.Account.name) '#8CEBD7' 8 }
                else { Invoke-CompReact 'worried' (T 'comp.quotahigh' $al.Account.name $al.Pct) '#FF7A8A' 8 }
            } catch { Write-Log "Compagnon : $_" }
        }
    }
    if (-not (Get-Setting 'notifyQuota' $true) -or (Test-CompDnd)) { return }
    if ($script:Comp -and (Test-CompCovers)) { return }   # le compagnon vient de le dire
    foreach ($al in @($r.Alerts)) {
        Write-Log "Quota : $($al.Account.name) $($al.Kind) $($al.Window) $($al.Pct)"
        if ($script:Toasts) {
            try { Send-ToastXml (New-QuotaToastXml $al $qs) "quota-$($al.Account.id)"; continue } catch { Write-Log "Notification Windows : $_"; $script:Toasts = $false }
        }
        $tx = Get-QuotaAlertText $al $qs
        $script:NotifPid = 0
        $ni.ShowBalloonTip(6000, "$($al.Account.name) : $($tx.Title)", $(if ($tx.Body) { $tx.Body } else { ' ' }), 'Info')
    }
}
$ni.Add_BalloonTipClicked({ if ($script:NotifPid) { try { [void](Show-SessionWindow $script:NotifPid) } catch { Write-Log "Fenetre de la session : $_" } } })

# Fenetre preparee en avance (reglage "prewarm") : un PowerShell cache a deja tout charge, la fenetre
# hors de l'ecran ; un clic la montre en un instant. Refaite apres chaque fermeture.
$script:StandbyNext = (Get-Date).AddSeconds(25); $script:WindowSeen = $false
# Mise a jour en attente : lancee des que personne n'utilise l'app (pas de fenetre a l'ecran, aucune
# session qui attend une reponse, pas de bascule). Par la fenetre preparee si elle est la.
function Invoke-AutoUpdate {
    if (-not $script:AutoUpd -or $script:Switching) { return }
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting($WindowVisibleName, [ref]$ev)) { $ev.Dispose(); return }
    foreach ($k in @($script:TraySess.Keys)) { if (@($script:TraySess[$k] | Where-Object { $_ -and $_.Status -eq 'waiting' }).Count) { return } }
    $v = $script:AutoUpd; $script:AutoUpd = $null
    Write-Log "Mise a jour silencieuse vers v$v"
    if ([Threading.EventWaitHandle]::TryOpenExisting($WindowShowName, [ref]$ev)) { $ev.Dispose(); [IO.File]::WriteAllText($AutoUpdFile, $v) }
    else { Start-AppProcess '-Standby -View update' }
}
function Update-Standby {
    if (-not [bool](Get-Setting 'prewarm' $true) -or ($env:CLAUDESWITCH_ROOT -and -not $NameSfx) -or -not @($script:State.accounts).Count) { return }
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting($WindowShowName, [ref]$ev)) { $ev.Dispose(); $script:WindowSeen = $true; return }
    # La fenetre vient de se fermer : on laisse souffler le PC quelques secondes
    if ($script:WindowSeen) { $script:WindowSeen = $false; $soon = (Get-Date).AddSeconds(8); if ($soon -gt $script:StandbyNext) { $script:StandbyNext = $soon } }
    if ((Get-Date) -lt $script:StandbyNext) { return }
    $script:StandbyNext = (Get-Date).AddSeconds(60)   # si elle n'arrive pas a demarrer : un essai par minute
    Start-AppProcess '-Standby'
}

# Panneau de l'icone (voir New-TrayPanel), refait a chaque ouverture
$script:TrayPanel = $null
function Close-TrayPanel { $w = $script:TrayPanel; $script:TrayPanel = $null; if ($w) { try { $w.Close() } catch {} } }
function Show-TrayPanel {
    Close-TrayPanel
    [void](Sync-State); Set-Lang
    try { $script:TrayQuota = Get-AllQuotas } catch {}
    $script:CompSess = $script:TraySess
    Set-Theme ([string](Get-Setting 'theme' 'prune'))
    $w = New-TrayPanel ([bool]$script:Switching)
    $w.Opacity = 0
    $w.Add_Deactivated({ Close-TrayPanel })
    $w.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { Close-TrayPanel } })
    # Souris partie (ou jamais venue) : il se ferme tout seul
    $lt = New-CompTimer 1600 { $script:TrayLeave.Stop(); Close-TrayPanel }
    $script:TrayLeave = $lt
    $w.Add_MouseEnter({ $script:TrayLeave.Stop() })
    $w.Add_MouseLeave({ $script:TrayLeave.Stop(); $script:TrayLeave.Interval = [TimeSpan]::FromMilliseconds(900); $script:TrayLeave.Start() })
    $w.Add_Closed({ $script:TrayLeave.Stop() })
    $w.Show(); $w.UpdateLayout()
    $sc = 1.0; try { $sc = [Windows.PresentationSource]::FromVisual($w).CompositionTarget.TransformToDevice.M11 } catch {}
    $cur = [Windows.Forms.Cursor]::Position; $wa = [Windows.Forms.Screen]::FromPoint($cur).WorkingArea
    $pw = $w.ActualWidth; $ph = $w.ActualHeight
    $x = $cur.X / $sc - $pw + 14; $y = $cur.Y / $sc - $ph + 14
    $w.Left = [Math]::Max($wa.Left / $sc - 14, [Math]::Min($x, $wa.Right / $sc - $pw + 14))
    $w.Top = [Math]::Max($wa.Top / $sc - 14, [Math]::Min($y, $wa.Bottom / $sc - $ph + 14))
    [void]$w.Activate()
    Start-CompAnim $w ([Windows.UIElement]::OpacityProperty) 1 120 0
    $lt.Start()
    $script:TrayPanel = $w
}
# Bouton terminal du panneau et des bulles du compagnon : dernier dossier du compte, sinon on le demande
function Open-TrayTerminal([string]$id) {
    [void](Sync-State)
    $acc = Get-Acc $id; if (-not $acc) { return }
    try {
        $dir = Get-LastTermDir $acc
        if (-not $dir) {
            $dlg = New-Object Windows.Forms.FolderBrowserDialog
            $dlg.Description = T 'term.pick' $acc.name; $dlg.SelectedPath = Join-Path $env:USERPROFILE 'Downloads'
            if ($dlg.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return }
            $dir = $dlg.SelectedPath
            [void](Sync-State); $acc = Get-Acc $id; if (-not $acc) { return }
        }
        Start-AccountTerminal $acc $dir
        Add-TerminalDir $acc $dir; Save-State
    } catch { Write-Log "Terminal : $_"; [void][Windows.Forms.MessageBox]::Show("$($_.Exception.Message)", 'Claude Switch') }
}
$script:PanelOnPick = { param($pick)
    Close-TrayPanel
    switch ($pick.Kind) {
        'acc' { Invoke-TraySwitch $pick.Id }
        'term' { Open-TrayTerminal $pick.Id }
        'session' { try { [void](Show-SessionWindow $pick.Id) } catch { Write-Log "Fenetre de la session : $_" } }
        'open' { Open-AppWindow }
        'bubble' { [void](Sync-State); $script:State.settings.bubble = -not [bool](Get-Setting 'bubble' $false); Save-State; Update-Bubble }
        'dnd' { Set-CompDnd (-not (Test-CompDnd)) }
        'quit' { Write-Log 'Quitter (icone)'; Stop-AppWindow; [void]$quitEv.Set() }
        'hide' {
            [void](Sync-State)
            [void](Get-Setting 'tray' $true); $script:State.settings.tray = $false; Save-State
            if (Test-Path $TrayLink) { Remove-Item $TrayLink -Force }
            [void]$quitEv.Set()
        }
    }
}

# Compagnon flottant (reglage "bubble") : voir New-Companion. Ses gestes passent par ici.
$script:Comp = $null; $script:CompSess = @{}; $script:TrayReady = $false
$script:CompOnPick = { param($entry) if ($entry.Kind -eq 'app') { Open-AppWindow } elseif ($entry.Kind -eq 'term') { Open-TrayTerminal $entry.Acc.id } else { Invoke-TraySwitch $entry.Acc.id } }
$script:CompOnMenu = { param($what)
    switch ($what) {
        'open' { Open-AppWindow }
        'style' { Open-AppWindow 'style' }
        'quit' { Write-Log 'Quitter (compagnon)'; Stop-AppWindow; [void]$quitEv.Set() }
        'hide' { [void](Sync-State); [void](Get-Setting 'bubble' $false); $script:State.settings.bubble = $false; Save-State; Update-Bubble }
    }
}
$script:CompOnMoved = { param($pos) [void](Sync-State); [void](Get-Setting 'bubblePos' ''); $script:State.settings.bubblePos = $pos; Save-State }
function Update-Bubble {
    if (-not [bool](Get-Setting 'bubble' $false)) { Close-Companion; $script:CompLook = ''; return }
    $script:CompSess = $script:TraySess
    # Allure ou theme change dans l'onglet Cosmetique : il est refait, a la meme place
    $look = "$(Get-Setting 'companionStyle' 'blob')|$(Get-Setting 'theme' 'prune')|$(Get-Setting 'companionGlow' 'acc')|$(Get-Setting 'companionHalo' $true)|$(Get-Setting 'companionSize' 'medium')"
    if ($script:Comp -and $look -ne $script:CompLook) { Close-Companion }
    if (-not $script:Comp) {
        $fresh = -not $script:CompLook
        $script:CompLook = $look
        Set-Theme ([string](Get-Setting 'theme' 'prune'))
        [void](New-Companion)
        $script:Comp.Window.Show()
        Set-CompPos ([string](Get-Setting 'bubblePos' ''))
        Update-Companion
        # Allume a l'instant (pas au demarrage de Windows) : il se presente
        if ($script:TrayReady) { Invoke-CompReact 'happy' (Add-CompName $(if ($fresh) { T 'comp.hello' } else { T 'comp.newlook' })) '#FF8CC8' 5 }
        $script:CompNameSeen = Get-CompName
        return
    }
    # Nouveau nom donne dans l'onglet Cosmetique : il le dit
    $nm = Get-CompName
    if ($nm -ne $script:CompNameSeen) { $script:CompNameSeen = $nm; if ($nm) { Invoke-CompReact 'happy' (T 'comp.named' $nm) '#FF8CC8' 5 } }
    Update-Companion
}

# Clic gauche ou droit : le panneau
$ni.Add_MouseUp({ param($s, $e) if ($e.Button -eq [Windows.Forms.MouseButtons]::Left -or $e.Button -eq [Windows.Forms.MouseButtons]::Right) { Show-TrayPanel } })

# Chaque seconde : demande de fermeture ? etat change par la fenetre (compte actif, raccourci) ?
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
    if ((Get-Date) -ge $script:NextUpdCheck) { $script:NextUpdCheck = (Get-Date).AddHours(3); Start-BgUpdateCheck }
    if ($script:BgUpd -and -not $script:BgUpd.Done) {
        Step-BgUpdateCheck
        $nu = $script:BgUpd.Result
        # Installee toute seule quand personne n'utilise l'app (une fois par version ; si ca n'a pas
        # marche, on revient a l'annonce habituelle)
        if ($script:BgUpd.Done -and $nu -and [bool](Get-Setting 'autoUpdate' $true) -and -not $script:AutoTried[[string]$nu.version] -and -not $env:CLAUDESWITCH_ROOT) {
            $script:AutoTried[[string]$nu.version] = $true; $script:AutoUpd = [string]$nu.version; $script:AutoUpdSince = Get-Date
            Write-Log "Mise a jour v$($nu.version) : installation quand l'app ne sert pas"
        }
        elseif ($script:BgUpd.Done -and $nu -and [string](Get-Setting 'updateAnnounced' '') -ne [string]$nu.version) {
            try {
                [void](Sync-State); [void](Get-Setting 'updateAnnounced' ''); $script:State.settings.updateAnnounced = [string]$nu.version; Save-State
                $AppVersion = $script:BgUpd.From
                $imp = Get-UpdateImportance $nu $script:BgUpd.From
                $body = (Get-UpdateSummary $nu $imp) -replace "`n", ' · '
                Write-Log "Mise a jour v$($nu.version) annoncee"
                if ($script:Toasts) { Send-ToastXml (New-UpdateToastXml ([string]$nu.version) $body) 'update' }
                else { $script:NotifPid = 0; $ni.ShowBalloonTip(8000, (T 'update.available.v' $nu.version), $body, 'Info') }
                if ($script:Comp -and -not (Test-CompDnd)) { Invoke-CompReact 'happy' (T 'comp.update' $nu.version) '#FF8CC8' 8 }
            } catch { Write-Log "Annonce de mise a jour : $_" }
        }
    }
    if ($notifTestEv.WaitOne(0)) {
        try {
            if ($script:Comp -and (Test-CompCovers)) { Invoke-CompReact 'happy' (T 'notif.test.comp') '#8CEBD7' 6 }
            elseif ($script:Toasts) { Send-ToastXml (New-TestToastXml) 'test' }
            else { $ni.ShowBalloonTip(5000, (T 'notif.test.title'), (T 'notif.test.body'), 'Info') }
        } catch { Write-Log "Test de notification : $_" }
    }
    if ($quitEv.WaitOne(0)) {
        try { Add-WorkTime $script:WorkPend } catch {}
        $timer.Stop(); $hotkey.Clear(); $hotkey.DestroyHandle()
        Close-Companion
        $ni.Visible = $false; $ni.Dispose()
        [Windows.Forms.Application]::Exit()
        return
    }
    if (-not $script:Switching -and (Sync-State)) { Update-TrayLook; Update-Hotkey; try { Update-Bubble } catch { Write-Log "Bulle : $_" } }
    $script:SessTick = ($script:SessTick + 1) % 2
    if ($script:SessTick -eq 0) {
        try { Update-CodeWatch } catch { Write-Log "Suivi des sessions Claude Code : $_" }
        try { Update-Bubble } catch { Write-Log "Bulle : $_" }
    }
    $script:SlowTick = ($script:SlowTick + 1) % 60
    if ($script:SlowTick % 5 -eq 3) { try { Update-Standby } catch { Write-Log "Fenetre preparee : $_" } }
    if ($script:SlowTick % 5 -eq 1) { try { Invoke-AutoUpdate } catch { Write-Log "Mise a jour silencieuse : $_" } }
    if ($script:TrayReady -and -not $script:UpdSaid -and $script:SlowTick -ge 4) {
        $script:UpdSaid = $true
        $jd = [string](Get-Setting 'updateJustDone' '')
        if ($jd) {
            [void](Sync-State); $script:State.settings.updateJustDone = ''; Save-State
            if ($jd -eq $AppVersion -or -not $AppVersion -or $AppVersion -eq '0.0.0') {
                if ($script:Comp -and -not (Test-CompDnd)) { Invoke-CompReact 'happy' (T 'comp.updated' $jd) '#FF8CC8' 7 }
                Add-AlertHistory (T 'comp.updated' $jd) '#FF8CC8'
            }
        }
    }
    try { Update-Duo } catch { Write-Log "A deux : $_" }
    if ($script:SlowTick % 5 -eq 4) { try { Update-Context } catch { Write-Log "Contexte : $_" } }
    if ($script:SlowTick % 30 -eq 1) { try { Update-QuotaWatch } catch { Write-Log "Suivi du quota : $_" } }
    if ($script:SlowTick -eq 2) { try { [void](Sync-SharedSettings) } catch { Write-Log "Reglages partages : $_" } }
})
Update-TrayLook
Update-Hotkey
try { Update-Bubble } catch { Write-Log "Bulle : $_" }
$script:TrayReady = $true
$timer.Start()
$ni.Visible = $true
Write-Log "Icone pres de l'horloge lancee"
# Filet de securite : une erreur dans le compagnon, le menu ou une notification ne ferme plus l'icone.
# Elle est notee au journal (avec sa ligne) et l'icone continue ; trop d'erreurs d'affilee : elle s'arrete.
Register-CrashNet 'icone'
$crashes = @()
while ($true) {
    try { [Windows.Forms.Application]::Run(); break }
    catch {
        Write-Log "ERREUR rattrapee (icone) : $(Format-CrashInfo $_.Exception)"
        $now = Get-Date; $crashes = @(@($crashes) + $now | Where-Object { ($now - $_).TotalSeconds -lt 60 })
        if ($crashes.Count -ge 5) { Write-Log "Icone arretee : 5 erreurs en une minute"; break }
    }
}
$script:TrayMutex.ReleaseMutex()
exit
