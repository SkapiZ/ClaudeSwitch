# =====================================================================
#  Claude Switch - bascule entre plusieurs comptes Claude (Desktop + Code)
#  Windows 10/11 - PowerShell 5.1 + WPF, aucune installation requise.
#
#  ClaudeSwitch.ps1                 -> ouvre la fenetre
#  ClaudeSwitch.ps1 -Next           -> bascule direct sur le compte suivant
#  ClaudeSwitch.ps1 -Account "Nom"  -> bascule direct sur ce compte
#  ClaudeSwitch.ps1 -Tray           -> icone pres de l'horloge (menu des comptes)
#  . ClaudeSwitch.ps1 -LoadOnly     -> charge les fonctions sans rien lancer (tests)
# =====================================================================
param([switch]$Next, [string]$Account, [switch]$Tray, [switch]$LoadOnly, [string]$Focus, [string]$View, [string]$At)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing

# Cache la console si on a ete lance depuis un .bat. Les raccourcis la lancent deja cachee : on
# s'epargne alors la compilation du petit bout de C# (~0,15 s au demarrage).
if (-not $LoadOnly -and (Get-Process -Id $PID).MainWindowHandle -ne [IntPtr]::Zero) {
    try {
        Add-Type -Name Win -Namespace CS -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
'@
        [CS.Win]::ShowWindow([CS.Win]::GetConsoleWindow(), 0) | Out-Null
    } catch {}
}

# ---------------------------------------------------------------------
#  Chemins & etat
#  CLAUDESWITCH_ROOT permet aux tests de travailler dans un dossier jetable.
# ---------------------------------------------------------------------
$AppDir     = $PSScriptRoot
$InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\ClaudeSwitch'
$Root       = $(if ($env:CLAUDESWITCH_ROOT) { $env:CLAUDESWITCH_ROOT } else { Join-Path $env:LOCALAPPDATA 'ClaudeSwitch' })
$StateFile  = Join-Path $Root 'state.json'
$DeskStash  = Join-Path $Root 'desktop'
$CodeRoot   = Join-Path $Root 'code'
$BackupRoot = Join-Path $Root 'backups'
$AvatarRoot = Join-Path $Root 'avatars'
$LogFile    = Join-Path $Root 'switch.log'
$PendingFile = Join-Path $Root 'update-pending.json'   # mise a jour pas encore confirmee (voir Rollback.ps1)
$SkipFile    = Join-Path $Root 'update-skip.txt'       # version qui n'a pas demarre : plus proposee
$CodeHome   = Join-Path $env:USERPROFILE '.claude'
$PsExe      = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$Palette    = @('#FF8CC8', '#8CEBD7', '#B79CFF', '#FFB38A', '#8CC8FF', '#F5E08A')

foreach ($d in $Root, $DeskStash, $CodeRoot, $BackupRoot, $AvatarRoot) { New-Item -ItemType Directory -Force -Path $d | Out-Null }

# Menage des sauvegardes : tout ce qui a plus de $Days jours (date lue dans le nom), sauf les
# 2 dernieres versions de l'app. Les dossiers update-* abandonnes sont retires apres un jour.
# Renvoie la place encore occupee (octets). Tourne en arriere-plan depuis la fenetre.
$CleanupScript = {
    param([string]$backupRoot, [string]$root, [int]$days)
    function Get-NameDate([string]$n) {
        if ($n -match '(\d{8}-\d{6})(\.\w+)?$') { return [datetime]::ParseExact($Matches[1], 'yyyyMMdd-HHmmss', $null) }
        return $null
    }
    function Remove-Safe([string]$p) {
        # rmdir ne suit pas les jonctions : seul le contenu de la sauvegarde est supprime
        if (Test-Path $p -PathType Container) { cmd.exe /c rmdir /s /q "`"$p`"" 2>$null | Out-Null } else { Remove-Item $p -Force -ErrorAction SilentlyContinue }
    }
    $limit = (Get-Date).AddDays(-$days)
    $items = @(Get-ChildItem $backupRoot -Force -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ Item = $_; Date = (Get-NameDate $_.Name) } } | Where-Object { $_.Date })
    $keep = @($items | Where-Object { $_.Item.Name -like 'app-v*' } | Sort-Object Date -Descending | Select-Object -First 2 | ForEach-Object { $_.Item.FullName })
    $removed = 0
    foreach ($i in $items) {
        if ($i.Date -lt $limit -and $keep -notcontains $i.Item.FullName) { Remove-Safe $i.Item.FullName; $removed++ }
    }
    foreach ($u in @(Get-ChildItem $root -Directory -Filter 'update-*' -ErrorAction SilentlyContinue)) {
        $d = Get-NameDate $u.Name
        if ($d -and $d -lt (Get-Date).AddDays(-1)) { Remove-Safe $u.FullName }
    }
    $size = (Get-ChildItem $backupRoot -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    return [pscustomobject]@{ Removed = $removed; Size = [long]$size }
}

function Write-Log([string]$m) {
    try { Add-Content -Path $LogFile -Value ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $m) -Encoding UTF8 } catch {}
}

function New-State {
    [pscustomobject]@{
        accounts      = @()
        desktopActive = ''
        codeActive    = ''
        dataDir       = ''
        settings      = [pscustomobject]@{ switchCode = $true; closeAfter = $true }
    }
}

function Stamp { Get-Date -Format 'yyyyMMdd-HHmmss' }
$StateBak = "$StateFile.bak"

function Read-StateFile([string]$path) {
    $s = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if (-not $s -or -not ($s.PSObject.Properties.Name -contains 'accounts') -or -not $s.settings) { throw 'contenu incomplet' }
    $s.accounts = @($s.accounts | Where-Object { $_ })
    return $s
}

# state.json abime (coupure de courant pendant l'ecriture...) : on reprend la copie de secours
# au lieu de tout oublier, et le fichier abime est garde dans les sauvegardes.
function Read-State {
    if (-not (Test-Path $StateFile)) {
        if (Test-Path $StateBak) { try { $s = Read-StateFile $StateBak; Copy-Item $StateBak $StateFile -Force; Write-Log 'state.json absent : copie de secours reprise'; return $s } catch {} }
        return New-State
    }
    try { return Read-StateFile $StateFile } catch { Write-Log "state.json illisible : $_" }
    # Une autre fenetre est peut-etre en train de l'ecrire : on reessaie une fois
    Start-Sleep -Milliseconds 300
    try { return Read-StateFile $StateFile } catch {}
    try { Copy-Item $StateFile (Join-Path $BackupRoot ('state-illisible-' + (Stamp) + '.json')) -Force } catch {}
    if (Test-Path $StateBak) {
        try {
            $s = Read-StateFile $StateBak
            Copy-Item $StateBak $StateFile -Force
            Write-Log 'state.json illisible : copie de secours reprise'
            return $s
        } catch { Write-Log "Copie de secours illisible aussi : $_" }
    }
    return New-State
}

# Ecriture sure : fichier temporaire puis remplacement d'un coup (jamais de fichier a moitie ecrit).
# L'ancienne version devient la copie de secours state.json.bak.
function Save-State {
    $json = ConvertTo-Json -InputObject $script:State -Depth 6
    $tmp = "$StateFile.tmp"
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    $done = $false
    if (Test-Path $StateFile) {
        for ($i = 0; $i -lt 10 -and -not $done; $i++) {
            try { [IO.File]::Replace($tmp, $StateFile, $StateBak, $true); $done = $true } catch { Start-Sleep -Milliseconds 50 }
        }
    }
    if (-not $done) { [IO.File]::Copy($tmp, $StateFile, $true); Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    $script:StateStamp = (Get-Item $StateFile).LastWriteTimeUtc
}

# La fenetre, l'icone et les raccourcis tournent dans des processus differents :
# avant chaque action, on relit l'etat sur le disque pour ne jamais ecraser
# ce qu'un autre processus vient d'enregistrer. Renvoie $true si l'etat a change.
function Sync-State {
    if (-not (Test-Path $StateFile)) { return $false }
    $stamp = (Get-Item $StateFile).LastWriteTimeUtc
    if ($stamp -eq $script:StateStamp) { return $false }
    $script:State = Read-State
    $script:StateStamp = $stamp
    return $true
}

# Reglage avec valeur par defaut (les anciens state.json n'ont pas les nouveaux reglages)
function Get-Setting([string]$name, $default) {
    if (-not ($script:State.settings.PSObject.Properties.Name -contains $name)) {
        $script:State.settings | Add-Member -NotePropertyName $name -NotePropertyValue $default
    }
    return $script:State.settings.$name
}

$script:StateStamp = $null
$script:State = Read-State
if (Test-Path $StateFile) { $script:StateStamp = (Get-Item $StateFile).LastWriteTimeUtc }

# ---------------------------------------------------------------------
#  Langues : ClaudeSwitch.lang.json = { "fr": { cle: texte }, "pt-BR": {...}, ... }
#  Langue des reglages, sinon celle de Windows (pt-BR, puis pt), sinon l'anglais.
#  Ajouter une langue = ajouter un bloc dans ce fichier, rien d'autre.
#  Packs de langue : tout fichier .json de %LOCALAPPDATA%\ClaudeSwitch\langs (meme format)
#  ajoute une langue ou corrige des textes, sans mise a jour ni connexion. Un texte absent
#  d'une langue s'affiche en anglais.
# ---------------------------------------------------------------------
$LangFile = Join-Path $AppDir 'ClaudeSwitch.lang.json'
$LangPacks = Join-Path $Root 'langs'
function Import-Langs {
    $script:Langs = [ordered]@{}
    $files = @($LangFile) + @(Get-ChildItem $LangPacks -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object FullName)
    foreach ($f in $files) {
        try {
            $j = [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if ($p.Name -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$') { continue }
                if (-not $script:Langs.Contains($p.Name)) { $script:Langs[$p.Name] = @{} }
                foreach ($q in $p.Value.PSObject.Properties) { $script:Langs[$p.Name][$q.Name] = [string]$q.Value }
            }
        } catch { Write-Log "Fichier de langue illisible : $f : $_" }
    }
    foreach ($code in @($script:Langs.Keys)) { if (-not $script:Langs[$code]['lang.name']) { $script:Langs[$code]['lang.name'] = $code } }
}
Import-Langs

function Get-LangCode {
    $want = [string]$env:CLAUDESWITCH_LANG
    if (-not $want) { $want = [string](Get-Setting 'language' '') }
    $cul = [Globalization.CultureInfo]::CurrentUICulture
    foreach ($c in $want, $cul.Name, $cul.TwoLetterISOLanguageName) {
        if ($c -and $script:Langs.Contains($c)) { return $c }
    }
    if ($script:Langs.Contains('en')) { return 'en' }
    return 'fr'
}

function Set-Lang {
    $script:Lang = Get-LangCode
    $script:Str = $script:Langs[$script:Lang]
    $script:StrEn = $script:Langs['en']
}

# Texte dans la langue choisie ; les arguments en plus remplacent {0}, {1}...
function T([string]$key) {
    $s = $null
    if ($script:Str) { $s = $script:Str[$key] }
    if (-not $s -and $script:StrEn) { $s = $script:StrEn[$key] }
    if (-not $s) { $s = $key }
    if ($args.Count) { $s = [string]::Format($s, [object[]]$args) }
    return $s
}
Set-Lang

function Get-Acc([string]$id) { $script:State.accounts | Where-Object { $_.id -eq $id } | Select-Object -First 1 }
function New-Id { 'a' + ([guid]::NewGuid().ToString('N').Substring(0, 8)) }

# Pompe les messages de la fenetre pendant les attentes (l'UI reste fluide)
function Wait-Pump([int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 30
    }
}

# ---------------------------------------------------------------------
#  Claude Desktop : detection, arret, lancement
# ---------------------------------------------------------------------
# Detection gardee une minute : Get-AppxPackage prend ~0,5 s et une bascule en a besoin plusieurs fois
$script:InstallCache = $null
function Get-ClaudeInstall {
    $c = $script:InstallCache
    if ($c -and ((Get-Date) - $c.At).TotalSeconds -lt 60 -and (-not $c.Value -or -not $c.Value.Exe -or (Test-Path $c.Value.Exe))) { return $c.Value }
    $v = Find-ClaudeInstall
    $script:InstallCache = @{ At = Get-Date; Value = $v }
    return $v
}

function Find-ClaudeInstall {
    $pkg = Get-AppxPackage -Name 'Claude' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pkg) {
        $appId  = ((Get-AppxPackageManifest $pkg).Package.Applications.Application | Select-Object -First 1).Id
        $suffix = $pkg.PackageFamilyName.Split('_')[-1]
        $exe    = Get-Item (Join-Path $pkg.InstallLocation 'app\claude.exe') -ErrorAction SilentlyContinue
        if (-not $exe) { $exe = Get-ChildItem $pkg.InstallLocation -Recurse -Filter 'claude.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 }
        return [pscustomobject]@{
            Kind        = 'msix'
            ProcPattern = "*\WindowsApps\Claude_*_$suffix\*"
            Launch      = "shell:AppsFolder\$($pkg.PackageFamilyName)!$appId"
            Exe         = $(if ($exe) { $exe.FullName } else { $null })
            Candidates  = @(
                (Join-Path $env:LOCALAPPDATA "Claude-Data\claude_$suffix"),
                (Join-Path $env:LOCALAPPDATA "Packages\$($pkg.PackageFamilyName)\LocalCache\Roaming\Claude")
            )
        }
    }
    $classic = Join-Path $env:LOCALAPPDATA 'AnthropicClaude\claude.exe'
    if (Test-Path $classic) {
        return [pscustomobject]@{
            Kind        = 'classic'
            ProcPattern = (Join-Path $env:LOCALAPPDATA 'AnthropicClaude') + '\*'
            Launch      = $classic
            Exe         = $classic
            Candidates  = @((Join-Path $env:APPDATA 'Claude'))
        }
    }
    return $null
}

function Get-ClaudeProcs($inst, [string]$dataDir) {
    # -Property : seuls ces champs sont lus (3 a 4 fois plus rapide que tout le processus)
    Get-CimInstance Win32_Process -Property ProcessId, ExecutablePath, CommandLine -ErrorAction SilentlyContinue | Where-Object {
        ($_.ExecutablePath -and $_.ExecutablePath -like $inst.ProcPattern) -or
        ($dataDir -and $_.CommandLine -and $_.CommandLine.IndexOf($dataDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    }
}

function Get-LiveDataDir($inst) {
    foreach ($p in @(Get-ClaudeProcs $inst $null)) {
        if ($p.CommandLine -and $p.CommandLine -match '--user-data-dir="?([^"]+?)"?(\s|$)') { return $Matches[1].TrimEnd('\') }
    }
    foreach ($c in $inst.Candidates) { if (Test-Path (Join-Path $c 'Local State')) { return $c } }
    if ($script:State.dataDir) { return $script:State.dataDir }
    return $inst.Candidates[0]
}

function Stop-Claude($inst, [string]$dataDir) {
    $procs = @(Get-ClaudeProcs $inst $dataDir)
    if ($procs.Count -eq 0) { return $true }
    foreach ($p in $procs) {
        try { $gp = Get-Process -Id $p.ProcessId -ErrorAction SilentlyContinue; if ($gp) { $gp.CloseMainWindow() | Out-Null } } catch {}
    }
    # Fermeture normale : jusqu'a 1,5 s, mais on n'attend pas plus que necessaire
    for ($i = 0; $i -lt 4 -and @(Get-ClaudeProcs $inst $dataDir).Count -gt 0; $i++) { Wait-Pump 250 }
    # Un processus peut deja avoir disparu (tue avec son parent) : ce n'est pas une erreur.
    # Stop-Process plutot que taskkill : sous PowerShell 5.1, le texte d'erreur de taskkill
    # devenait une exception fatale ("le processus ... est introuvable").
    foreach ($p in @(Get-ClaudeProcs $inst $dataDir)) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch {}
    }
    for ($i = 0; $i -lt 40; $i++) {
        # Petit delai pour que Windows libere les fichiers (Move-Dir reessaie de toute facon)
        if (@(Get-ClaudeProcs $inst $dataDir).Count -eq 0) { Wait-Pump 300; return $true }
        Wait-Pump 250
    }
    return $false
}

function Start-Claude($inst) {
    if ($inst.Kind -eq 'msix') { Start-Process explorer.exe $inst.Launch } else { Start-Process -FilePath $inst.Launch }
}

function Get-SessionUuid([string]$dir) {
    try {
        $f = Join-Path $dir 'config.json'
        if (Test-Path $f) { return ([IO.File]::ReadAllText($f) | ConvertFrom-Json).lastKnownAccountUuid }
    } catch {}
    return $null
}

function Move-Dir([string]$from, [string]$to) {
    for ($i = 0; $i -lt 12; $i++) {
        try { [IO.Directory]::Move($from, $to); return } catch { Wait-Pump 500 }
    }
    throw (T 'sw.movefail' $from)
}

function Move-ToBackup([string]$dir, [string]$label) {
    # Deux sauvegardes du meme nom dans la meme seconde : la 2e prend un numero (avant la date,
    # que le menage lit a la fin du nom)
    $stamp = Stamp
    $dest = Join-Path $BackupRoot "$label-$stamp"
    for ($i = 2; Test-Path $dest; $i++) { $dest = Join-Path $BackupRoot "$label-$i-$stamp" }
    Move-Dir $dir $dest
    Write-Log "Dossier mis de cote : $dir -> $dest"
}

# ---------------------------------------------------------------------
#  Bascule Claude Desktop
# ---------------------------------------------------------------------
# $BeforeStart s'execute juste avant de (re)lancer Claude : Claude Code doit deja etre sur le
# nouveau compte a ce moment-la, sinon l'onglet Code de Claude Desktop garde l'ancien compte
# (Claude herite de CLAUDE_CONFIG_DIR au lancement).
function Switch-Desktop($target, [scriptblock]$Progress, [scriptblock]$BeforeStart) {
    $inst = Get-ClaudeInstall
    if (-not $inst) { throw (T 'sw.notinstalled') }

    $live = Get-LiveDataDir $inst
    $script:State.dataDir = $live

    # Qui est vraiment connecte ? (auto-reparation si l'etat a derive)
    $cur = Get-Acc $script:State.desktopActive
    $liveUuid = Get-SessionUuid $live
    if ($liveUuid) {
        $owner = $script:State.accounts | Where-Object { $_.uuid -eq $liveUuid } | Select-Object -First 1
        if ($owner) { $cur = $owner }
        elseif ($cur) { $cur.uuid = $liveUuid }
    }

    $running = @(Get-ClaudeProcs $inst $live).Count -gt 0
    if ($cur -and $cur.id -eq $target.id) {
        $script:State.desktopActive = $target.id
        if (-not $running) {
            if ($BeforeStart) { & $BeforeStart }
            try { Repair-DesktopSessions $live $target } catch { Write-Log "Sessions Code : $_" }
            & $Progress (T 'sw.opening'); Start-Claude $inst
        }
        return
    }

    & $Progress (T 'sw.closing')
    if (-not (Stop-Claude $inst $live)) { throw (T 'sw.wontclose') }

    & $Progress (T 'sw.swapping')
    $stashTarget = Join-Path $DeskStash $target.id
    $cfgSource   = $null

    if (Test-Path $live) {
        if ($cur) {
            $stashCur = Join-Path $DeskStash $cur.id
            if (Test-Path $stashCur) { Move-ToBackup $stashCur "orphelin-$($cur.id)" }
            Move-Dir $live $stashCur
            $cfgSource = Join-Path $stashCur 'claude_desktop_config.json'
        } else {
            Move-ToBackup $live 'session-inconnue'
        }
    }

    if (Test-Path $stashTarget) {
        Move-Dir $stashTarget $live
    } else {
        New-Item -ItemType Directory -Force -Path $live | Out-Null
        if ($cfgSource -and (Test-Path $cfgSource)) { Copy-Item $cfgSource (Join-Path $live 'claude_desktop_config.json') }
    }
    $script:State.desktopActive = $target.id
    Save-State
    Write-Log "Desktop : $(if ($cur) { $cur.name } else { '?' }) -> $($target.name)"

    if ($BeforeStart) { & $BeforeStart }
    try { Repair-DesktopSessions $live $target } catch { Write-Log "Sessions Code : $_" }
    & $Progress (T 'sw.opening')
    $since = Get-Date
    Start-Claude $inst
    & $Progress (T 'sw.verifying')
    $script:SwitchWarning = Test-SwitchResult $inst $live $target $since
    if ($script:SwitchWarning) { Write-Log "ATTENTION : $($script:SwitchWarning)" }
}

# Apres la bascule : Claude s'est-il rouvert, et sur la session qu'on vient de mettre en place ?
# L'app repose sur le fonctionnement interne de Claude (emplacement des donnees, config.json) :
# si une mise a jour de Claude le change, on le dit clairement au lieu d'echouer en silence.
function Test-SwitchResult($inst, [string]$live, $target, [datetime]$since) {
    $procs = @()
    for ($i = 0; $i -lt 60; $i++) {   # jusqu'a 15 s
        $procs = @(Get-ClaudeProcs $inst $live)
        if ($procs.Count) { break }
        Wait-Pump 250
    }
    if (-not $procs.Count) { return (T 'sw.notreopened') }
    foreach ($p in $procs) {
        if ($p.CommandLine -and $p.CommandLine -match '--user-data-dir="?([^"]+?)"?(\s|$)' -and $Matches[1].TrimEnd('\') -ne $live.TrimEnd('\')) {
            return (T 'sw.otherdir')
        }
    }
    foreach ($c in @($inst.Candidates)) {
        $ls = Join-Path $c 'Local State'
        if ($c.TrimEnd('\') -ne $live.TrimEnd('\') -and (Test-Path $ls) -and (Get-Item $ls).LastWriteTime -gt $since) {
            return (T 'sw.otherdir')
        }
    }
    $u = Get-SessionUuid $live
    if ($target.uuid -and $u -and $u -ne $target.uuid) { return (T 'sw.otheraccount' $target.name) }
    return $null
}

# ---------------------------------------------------------------------
#  Bascule Claude Code (CLAUDE_CONFIG_DIR par compte)
# ---------------------------------------------------------------------
# Reglages de Claude Code communs a tous les comptes (la connexion, elle, reste propre a chaque compte).
# Dossiers : un seul exemplaire, celui de ~\.claude ; les autres comptes y pointent (jonction).
# Fichiers : recopies a chaque bascule depuis le compte qu'on quitte, s'ils y sont plus recents.
$SharedCodeDirs  = @('commands', 'agents', 'skills', 'output-styles')
$SharedCodeFiles = @('settings.json', 'CLAUDE.md', 'keybindings.json')
# Historique (conversations, memoire, taches, plans) : propre a chaque compte par defaut (un compte pro
# ne doit pas reprendre une conversation perso), partage seulement entre les comptes choisis
# (groupes, voir Set-HistoryPeers).
$SharedHistoryDirs = @('projects', 'todos', 'plans', 'file-history')

function Get-CodeDir($acc) { if ($acc -and $acc.codeDir) { [string]$acc.codeDir } else { $CodeHome } }

function Test-Junction([string]$path) {
    $i = Get-Item $path -Force -ErrorAction SilentlyContinue
    return [bool]($i -and ($i.Attributes -band [IO.FileAttributes]::ReparsePoint))
}

# Copie dans $to tout ce qui n'y existe pas encore, sous-dossiers compris.
# Un fichier deja present n'est jamais ecrase ; les jonctions ne sont pas suivies.
function Merge-Missing([string]$from, [string]$to) {
    New-Item -ItemType Directory -Force -Path $to | Out-Null
    $null = & robocopy.exe $from $to /E /XC /XN /XO /XJ /R:1 /W:1 /NFL /NDL /NJH /NJS /NP
    if ($LASTEXITCODE -ge 8) { throw "Copie impossible : $from -> $to (robocopy $LASTEXITCODE)" }
}

function Get-SharedCodeDirs {
    if (Get-Setting 'shareCode' $true) { return $SharedCodeDirs }
    return @()
}

# Remplace le dossier $link par une jonction vers $master. Ce qu'il contenait (copie propre au
# compte, ou ancien dossier commun) est d'abord ajoute a $master : rien n'est perdu.
function Set-DirLink([string]$link, [string]$master, [string]$label) {
    New-Item -ItemType Directory -Force -Path $master | Out-Null
    $masterReal = (Get-RealPath $master).ToLower()
    if (Test-Junction $link) {
        $old = Get-RealPath $link
        if ($old -and $old.ToLower() -eq $masterReal) { return }
        if ($old -and (Test-Path $old)) { Merge-Missing $old $master }
        [IO.Directory]::Delete($link)
    } elseif (Test-Path $link) {
        if (@(Get-ChildItem $link -Force).Count -eq 0) { [IO.Directory]::Delete($link) }
        else {
            Merge-Missing $link $master
            Move-ToBackup $link $label
        }
    }
    New-Item -ItemType Junction -Path $link -Target $master | Out-Null
}

function Sync-CodeShared([string]$fromDir, [string]$toDir) {
    New-Item -ItemType Directory -Force -Path $toDir | Out-Null
    # Avec un compte principal choisi, ses fichiers sont recopies dans un seul sens (Sync-SharedSettings) :
    # pas de "le plus recent gagne" a la bascule, qui ferait remonter la modification d'un autre compte
    $files = $(if ((Get-Setting 'shareCode' $true) -and -not (Get-SettingsMaster)) { $SharedCodeFiles } else { @() })
    foreach ($f in $files) {
        $src = Join-Path $fromDir $f; $dst = Join-Path $toDir $f
        if (-not (Test-Path $src) -or $src -eq $dst) { continue }
        if ((Test-Path $dst) -and ((Get-Item $dst).LastWriteTimeUtc -ge (Get-Item $src).LastWriteTimeUtc)) { continue }
        Copy-Item $src $dst -Force
    }
    if ($toDir.TrimEnd('\') -eq $CodeHome.TrimEnd('\')) { return }
    foreach ($d in Get-SharedCodeDirs) {
        Set-DirLink (Join-Path $toDir $d) (Join-Path $CodeHome $d) ("code-$d-" + (Split-Path $toDir -Leaf))
    }
}

# ---------------------------------------------------------------------
#  Historique Claude Code (conversations, memoire, taches, plans) partage par groupes
# ---------------------------------------------------------------------
# Chaque compte a un "historyGroup" : vide = historique propre au compte ; les comptes qui ont le
# meme groupe partagent le meme historique. Le dossier commun est ~\.claude si le premier compte
# (celui qui utilise ~\.claude) est dans le groupe, sinon <donnees>\history\<groupe>.
# Ne sert que si Claude Code est bascule avec les comptes : sinon tous utilisent ~\.claude.
$HistoryRoot = Join-Path $Root 'history'

function Get-HistoryMaster($acc) {
    if (-not $acc -or -not $acc.historyGroup) { return $null }
    $members = @($script:State.accounts | Where-Object { $_.historyGroup -eq $acc.historyGroup })
    if ($members | Where-Object { -not $_.codeDir }) { return $CodeHome }
    return (Join-Path $HistoryRoot $acc.historyGroup)
}

# Met les dossiers d'historique du compte en accord avec son groupe
function Sync-HistoryLinks($acc) {
    if (-not $acc -or -not $acc.codeDir) { return }   # ~\.claude : c'est deja le dossier commun
    New-Item -ItemType Directory -Force -Path $acc.codeDir | Out-Null
    $master = Get-HistoryMaster $acc
    foreach ($d in $SharedHistoryDirs) {
        $link = Join-Path $acc.codeDir $d
        if ($master) {
            Set-DirLink $link (Join-Path $master $d) ("code-$d-" + (Split-Path $acc.codeDir -Leaf))
        } elseif (Test-Junction $link) {
            # Sorti du groupe : historique vide propre au compte ; l'historique commun reste en place
            [IO.Directory]::Delete($link); New-Item -ItemType Directory -Force -Path $link | Out-Null
        }
    }
}

# Apres un changement de groupes : tous les comptes sauf celui qu'utilise Claude Code en ce moment
# (ses fichiers sont ouverts ; il suivra a la prochaine bascule). Les dossiers communs devenus
# inutiles sont ranges dans les sauvegardes.
function Update-HistoryLinks {
    $active = $(if ($script:State.settings.switchCode) { $script:State.codeActive } else { '' })
    foreach ($a in @($script:State.accounts)) {
        if (-not $a.codeDir -or $a.id -eq $active) { continue }
        try { Sync-HistoryLinks $a } catch { Write-Log "Historique Claude Code ($($a.name)) : $_" }
    }
    $used = @($script:State.accounts | ForEach-Object { [string]$_.historyGroup } | Where-Object { $_ })
    foreach ($g in @(Get-ChildItem $HistoryRoot -Directory -ErrorAction SilentlyContinue)) {
        if ($used -contains $g.Name) { continue }
        $gReal = (Get-RealPath $g.FullName).ToLower()
        $linked = @($script:State.accounts | Where-Object { $_.codeDir } | ForEach-Object { Get-RealPath (Join-Path $_.codeDir 'projects') } | Where-Object { $_ -and $_.ToLower().StartsWith($gReal + '\') })
        if (-not $linked.Count) { try { Move-ToBackup $g.FullName "historique-$($g.Name)" } catch { Write-Log "Historique $($g.Name) : $_" } }
    }
}

# Comptes qui partagent leur historique avec $acc (sans lui-meme)
function Get-HistoryPeers($acc) {
    if (-not $acc.historyGroup) { return @() }
    return @($script:State.accounts | Where-Object { $_.id -ne $acc.id -and $_.historyGroup -eq $acc.historyGroup })
}

# Le groupe de $acc devient exactement $acc + $peerIds. Les comptes retires du groupe repartent
# d'un historique propre ; un compte ajoute quitte son ancien groupe.
function Set-HistoryPeers($acc, [string[]]$peerIds) {
    $peerIds = @($peerIds | Where-Object { $_ -and $_ -ne $acc.id })
    foreach ($a in @($script:State.accounts)) { if (-not ($a.PSObject.Properties.Name -contains 'historyGroup')) { $a | Add-Member -NotePropertyName historyGroup -NotePropertyValue '' } }
    $g = [string]$acc.historyGroup
    if (-not $peerIds.Count) { $acc.historyGroup = '' }
    else {
        if (-not $g) { $g = @($script:State.accounts | Where-Object { $peerIds -contains $_.id -and $_.historyGroup } | ForEach-Object { [string]$_.historyGroup })[0] }
        if (-not $g) { $g = 'g' + ([guid]::NewGuid().ToString('N').Substring(0, 6)) }
        $acc.historyGroup = $g
        foreach ($a in @($script:State.accounts)) {
            if ($peerIds -contains $a.id) { $a.historyGroup = $g }
            elseif ($a.id -ne $acc.id -and $a.historyGroup -eq $g) { $a.historyGroup = '' }
        }
    }
    # Un groupe d'un seul compte n'a plus de raison d'etre
    foreach ($grp in @($script:State.accounts | Where-Object { $_.historyGroup } | Group-Object historyGroup | Where-Object { $_.Count -lt 2 })) { $grp.Group[0].historyGroup = '' }
    Save-State
    Update-HistoryLinks
    Write-Log "Historique Claude Code de $($acc.name) partage avec : $(@($peerIds | ForEach-Object { (Get-Acc $_).name }) -join ', ')"
}

# Tous les comptes dans le meme groupe ? (interrupteur "Historique commun" des reglages et du guide)
function Test-HistoryAllShared {
    $accs = @($script:State.accounts)
    if ($accs.Count -lt 2) { return [bool](Get-Setting 'shareHistory' $false) }
    $g = [string]$accs[0].historyGroup
    return [bool]($g -and -not ($accs | Where-Object { $_.historyGroup -ne $g }))
}

function Set-ShareHistory([bool]$on) {
    [void](Sync-State)
    [void](Get-Setting 'shareHistory' $false); $script:State.settings.shareHistory = $on   # garde le choix pour les comptes ajoutes ensuite
    $first = @($script:State.accounts)[0]
    if ($on -and $first) { Set-HistoryPeers $first @($script:State.accounts | ForEach-Object id) }
    else {
        foreach ($a in @($script:State.accounts)) { $a | Add-Member -NotePropertyName historyGroup -NotePropertyValue '' -Force }
        Save-State; Update-HistoryLinks
    }
    Write-Log "Historique Claude Code commun a tous les comptes : $(if ($on) { 'active' } else { 'desactive' })"
}

# Versions <= 1.6 : un seul reglage "shareHistory" pour tous les comptes -> groupe commun
function Convert-HistorySetting {
    if (-not (Get-Setting 'shareHistory' $false)) { return }
    $accs = @($script:State.accounts)
    if ($accs.Count -lt 2 -or ($accs | Where-Object { $_.PSObject.Properties.Name -contains 'historyGroup' })) { return }
    foreach ($a in $accs) { $a | Add-Member -NotePropertyName historyGroup -NotePropertyValue 'commun' -Force }
    Save-State
}

# CLAUDE_CONFIG_DIR : pour les programmes lances ensuite (variable utilisateur) et pour ceux
# que ce processus lance lui-meme, dont Claude Desktop (variable du processus).
function Set-CodeEnv([string]$dir) {
    $v = $(if ($dir) { $dir } else { $null })
    [Environment]::SetEnvironmentVariable('CLAUDE_CONFIG_DIR', $v, 'User')
    [Environment]::SetEnvironmentVariable('CLAUDE_CONFIG_DIR', $v, 'Process')
}

function Switch-Code($target) {
    $dir = Get-CodeDir $target
    if (-not (Get-Setting 'shareCode' $true) -and $target.codeDir -and -not (Test-Path $target.codeDir)) {
        # Reglages non partages : copie unique a la creation du compte
        New-Item -ItemType Directory -Force -Path $target.codeDir | Out-Null
        foreach ($item in $SharedCodeFiles + $SharedCodeDirs) {
            $src = Join-Path $CodeHome $item
            if (Test-Path $src) { Copy-Item $src (Join-Path $target.codeDir $item) -Recurse -Force }
        }
    }
    if ($script:State.codeActive -ne $target.id) {
        try { Sync-CodeShared (Get-CodeDir (Get-Acc $script:State.codeActive)) $dir }
        catch { Write-Log "Reglages Claude Code partages : $_" }
    }
    # Historique du compte selon son groupe (il n'est pas encore utilise : on peut changer ses dossiers)
    try { Sync-HistoryLinks $target } catch { Write-Log "Historique Claude Code : $_" }
    if ($target.codeDir) {
        New-Item -ItemType Directory -Force -Path $target.codeDir | Out-Null
        Set-CodeEnv $target.codeDir
    } else {
        Set-CodeEnv $null
    }
    $script:State.codeActive = $target.id
    Save-State
    Write-Log "Code : -> $($target.name)"
}

# Dossier Claude Code que l'onglet Code de Claude Desktop utilisera a sa prochaine ouverture
function Get-ActiveCodeDir {
    if ($script:State.settings.switchCode -and $script:State.codeActive) { return Get-CodeDir (Get-Acc $script:State.codeActive) }
    return $CodeHome
}

# Chemin complet en noms longs (C:\Users\RUNNER~1\... -> C:\Users\runneradmin\...) : deux ecritures
# du meme dossier doivent se comparer egales. Le petit bout de C# n'est compile qu'a la premiere utilisation.
function Get-LongPath([string]$path) {
    if (-not $path -or $path -notmatch '~') { return $path }
    if (-not ('CS.LongPath' -as [type])) {
        Add-Type -Name LongPath -Namespace CS -MemberDefinition '[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern uint GetLongPathName(string s, System.Text.StringBuilder l, uint n);'
    }
    $sb = New-Object Text.StringBuilder 1024
    if ([CS.LongPath]::GetLongPathName($path, $sb, 1024) -gt 0) { return $sb.ToString() }
    return $path
}

# Dossier reellement designe par $path (cible de la jonction le cas echeant), en noms longs
function Get-RealPath([string]$path) {
    $i = Get-Item $path -Force -ErrorAction SilentlyContinue
    if (-not $i) { return $null }
    if (($i.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $i.Target) { return (Get-LongPath ([string]@($i.Target)[0])).TrimEnd('\') }
    return (Get-LongPath $i.FullName).TrimEnd('\')
}

# Sessions de l'onglet Code de Claude Desktop. Leur fiche (claude-code-sessions\<uuid du compte>)
# est dans le dossier de donnees de Desktop, mais la conversation elle-meme est dans le dossier de
# Claude Code (projects\<projet>\<id>.jsonl). Si ce dossier n'est plus le meme qu'a la creation de la
# session (bascule, reglage Claude Code change, bug des versions <= 1.5), Desktop affiche
# "Session introuvable sur le disque". Avant chaque ouverture de Claude, on remet donc :
#  1. les fiches du compte restees dans le dossier de donnees d'un autre compte (anciennes versions
#     qui ne changeaient pas ce dossier) ;
#  2. les conversations de ces fiches dans le dossier Claude Code que Desktop va utiliser.
function Repair-DesktopSessions([string]$live, $target) {
    if (-not $target -or -not $target.uuid -or -not (Test-Path $live)) { return }
    $mine = Join-Path $live "claude-code-sessions\$($target.uuid)"
    foreach ($s in @(Get-ChildItem $DeskStash -Directory -ErrorAction SilentlyContinue)) {
        $stray = Join-Path $s.FullName "claude-code-sessions\$($target.uuid)"
        if (-not (Test-Path $stray) -or @(Get-ChildItem $stray -Recurse -Filter 'local_*.json').Count -eq 0) { continue }
        Merge-Missing $stray $mine
        Move-ToBackup $stray "fiches-code-$($target.uuid.Substring(0, [Math]::Min(8, $target.uuid.Length)))"
        Write-Log "Sessions Code de $($target.name) recuperees depuis $($s.Name)"
    }
    if (-not (Test-Path $mine)) { return }

    $ids = @{}
    foreach ($f in @(Get-ChildItem $mine -Recurse -File -Filter 'local_*.json' -ErrorAction SilentlyContinue)) {
        try { $id = ([IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json).cliSessionId } catch { continue }
        if ($id -and $id -match '^[\w-]+$') { $ids[$id] = $true }
    }
    if (-not $ids.Count) { return }

    $dest = Get-ActiveCodeDir
    $destProj = Join-Path $dest 'projects'
    $destReal = Get-RealPath $destProj
    $seen = @{}
    if ($destReal) { $seen[$destReal.ToLower()] = $true }
    $sources = @($CodeHome) + @($script:State.accounts | Where-Object { $_.codeDir } | ForEach-Object { [string]$_.codeDir }) + @(Get-ChildItem $HistoryRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName)
    $moved = 0
    foreach ($src in $sources) {
        $proj = Join-Path $src 'projects'
        $real = Get-RealPath $proj
        if (-not $real -or $seen.ContainsKey($real.ToLower())) { continue }
        $seen[$real.ToLower()] = $true
        foreach ($p in @(Get-ChildItem $real -Directory -ErrorAction SilentlyContinue)) {
            foreach ($id in @($ids.Keys)) {
                $from = Join-Path $p.FullName "$id.jsonl"
                if (-not (Test-Path $from)) { continue }
                $toDir = Join-Path $destProj $p.Name
                $to = Join-Path $toDir "$id.jsonl"
                # Deja la, et au moins aussi recente : c'est celle-la que Desktop reprendra
                if ((Test-Path $to) -and (Get-Item $to).LastWriteTimeUtc -ge (Get-Item $from).LastWriteTimeUtc) { continue }
                try {
                    New-Item -ItemType Directory -Force -Path $toDir | Out-Null
                    Move-Item $from $to -Force
                    # Sous-agents de la session, et historique des fichiers (retour en arriere)
                    foreach ($pair in @(@((Join-Path $p.FullName $id), (Join-Path $toDir $id)), @((Join-Path $src "file-history\$id"), (Join-Path $dest "file-history\$id")))) {
                        if (-not (Test-Path $pair[0])) { continue }
                        if (Test-Path $pair[1]) { Merge-Missing $pair[0] $pair[1] }
                        else { New-Item -ItemType Directory -Force -Path (Split-Path $pair[1]) | Out-Null; Move-Item $pair[0] $pair[1] }
                    }
                    $moved++
                } catch { Write-Log "Session Code $id : $_" }
            }
        }
    }
    if ($moved) { Write-Log "Sessions Code de $($target.name) : $moved conversation(s) ramenee(s) dans $dest" }
}

# Une seule bascule a la fois, tous processus confondus (fenetre, icone, raccourcis) :
# deux bascules simultanees deplaceraient les memes dossiers de session.
$script:Switching = $false
$script:SwitchWarning = $null   # probleme constate apres la bascule (Claude pas rouvert...)
$script:SwitchNote = ''         # rappel (redemarrer VS Code...)
function Invoke-Switch($target, [scriptblock]$Progress) {
    if ($script:Switching) { throw (T 'sw.busy') }
    $lock = New-Object Threading.Mutex($false, 'Local\ClaudeSwitchSwitching')
    $got = $false
    try {
        try { $got = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }
        if (-not $got) { throw (T 'sw.busy') }
        $script:Switching = $true
        $script:SwitchWarning = $null
        $script:SwitchNote = ''
        [void](Sync-State)
        $target = Get-Acc $target.id
        if (-not $target) { throw (T 'sw.gone') }
        # Claude Code d'abord (juste avant que Claude Desktop soit relance), Desktop ensuite
        $script:CodeDone = $false
        $codeStep = {
            if ($script:CodeDone) { return }
            $script:CodeDone = $true
            if ($script:State.settings.switchCode) {
                if ($script:State.codeActive -ne $target.id) { $script:SwitchNote = Get-EditorHint }
                Switch-Code $target
            }
        }
        Switch-Desktop $target $Progress $codeStep
        & $codeStep   # Claude deja ouvert sur ce compte : Claude Code est bascule ici
        Save-State
    } finally {
        $script:Switching = $false
        if ($got) { $lock.ReleaseMutex() }
        $lock.Dispose()
    }
}

# Ce qu'une bascule vers ce compte va faire :
#   'already' rien a faire / 'first' session vierge a connecter / 'switch' bascule normale
function Get-SwitchKind($acc) {
    if ($acc.id -eq $script:State.desktopActive -and ($acc.id -eq $script:State.codeActive -or -not $script:State.settings.switchCode)) { return 'already' }
    if ($acc.id -ne $script:State.desktopActive -and -not (Test-Path (Join-Path $DeskStash $acc.id))) { return 'first' }
    return 'switch'
}

# Claude Desktop va-t-il etre ferme par cette bascule ?
function Test-ClaudeWillClose($acc) {
    if ($acc.id -eq $script:State.desktopActive) { return $false }
    $inst = Get-ClaudeInstall
    if (-not $inst) { return $false }
    return @(Get-ClaudeProcs $inst (Get-LiveDataDir $inst)).Count -gt 0
}

function Start-ClaudeIfClosed {
    $inst = Get-ClaudeInstall
    if ($inst -and @(Get-ClaudeProcs $inst (Get-LiveDataDir $inst)).Count -eq 0) { Start-Claude $inst }
}

# Claude Code dans un editeur deja ouvert garde l'ancien compte jusqu'a son redemarrage
function Get-EditorHint {
    $names = @(Get-Process -Name 'Code', 'Cursor', 'Windsurf' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessName -Unique)
    if (-not $names.Count) { return '' }
    $label = (($names | ForEach-Object { if ($_ -eq 'Code') { 'VS Code' } else { $_ } }) -join (T 'sw.and'))
    return (T 'sw.editor' $label)
}

function Get-SwitchMessage($acc, [string]$kind) {
    $msg = switch ($kind) {
        'already' { T 'sw.already' $acc.name }
        'first'   { T 'sw.first' $(if ($acc.email) { $acc.email } else { $acc.name }) }
        default   { T 'sw.done' $acc.name }
    }
    if ($kind -ne 'already' -and $script:SwitchNote) { $msg += "`n$($script:SwitchNote)" }
    return $msg
}

# ---------------------------------------------------------------------
#  Comptes
# ---------------------------------------------------------------------
function Add-Account([string]$name, [string]$email, [string]$color, [bool]$isCurrent) {
    [void](Sync-State)
    $id = New-Id
    $first = ($script:State.accounts.Count -eq 0)
    $shareAll = Test-HistoryAllShared
    $acc = [pscustomobject]@{
        id      = $id
        name    = $name
        email   = $email
        color   = $(if ($color) { $color } else { $Palette[$script:State.accounts.Count % $Palette.Count] })
        uuid    = ''
        codeDir = $(if ($first) { '' } else { Join-Path $CodeRoot $id })
        historyGroup = ''
    }
    $script:State.accounts = @($script:State.accounts) + $acc
    # "Historique commun" active : le nouveau compte rejoint le groupe de tous les autres
    if ($shareAll -and -not $first) {
        $g = [string]@($script:State.accounts)[0].historyGroup
        if (-not $g) { $g = 'commun' }
        foreach ($a in @($script:State.accounts)) { $a | Add-Member -NotePropertyName historyGroup -NotePropertyValue $g -Force }
    }
    if ($isCurrent) {
        $script:State.desktopActive = $id
        if (-not $script:State.codeActive) { $script:State.codeActive = $id }
        $inst = Get-ClaudeInstall
        if ($inst) {
            $live = Get-LiveDataDir $inst
            $script:State.dataDir = $live
            $u = Get-SessionUuid $live
            if ($u) { $acc.uuid = $u }
        }
    }
    Save-State
    return $acc
}

function Remove-Account($acc) {
    if (-not $acc -or -not $acc.id) { return }   # sinon Join-Path $DeskStash '' viserait tout le dossier
    [void](Sync-State)
    if ($acc.id -eq $script:State.desktopActive) { throw (T 'remove.active') }
    $safe = $acc.name -replace '[^\w@.-]', '_'
    $stash = Join-Path $DeskStash $acc.id
    if (Test-Path $stash) { Move-ToBackup $stash "supprime-$safe" }
    if ($script:State.codeActive -eq $acc.id) { Set-CodeEnv $null; $script:State.codeActive = '' }
    # Dossier Claude Code du compte (sa connexion) : range dans les sauvegardes, supprime apres 30 jours.
    # Les jonctions vers les dossiers communs sont retirees avant (elles ne doivent pas suivre).
    if ($acc.codeDir -and (Test-Path $acc.codeDir) -and $acc.codeDir.TrimEnd('\') -ne $CodeHome.TrimEnd('\')) {
        try {
            foreach ($l in @(Get-ChildItem $acc.codeDir -Force -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })) { [IO.Directory]::Delete($l.FullName) }
            Move-ToBackup $acc.codeDir "code-supprime-$safe"
        } catch { Write-Log "Dossier Claude Code de $($acc.name) : $_" }
    }
    Get-ChildItem $AvatarRoot -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -eq $acc.id -or $_.BaseName -eq "$($acc.id)-src" } | Remove-Item -Force -ErrorAction SilentlyContinue
    Get-ChildItem (Join-Path $AvatarRoot 'miniatures') -Filter "$($acc.id)-*.png" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    $script:State.accounts = @($script:State.accounts | Where-Object { $_.id -ne $acc.id })
    Save-State
}

# ---------------------------------------------------------------------
#  Import de l'ancienne version (scripts ClaudeDesktopMultiCompte)
# ---------------------------------------------------------------------
function Import-Legacy {
    $old = Join-Path $env:LOCALAPPDATA 'ClaudeDesktopMultiCompte'
    $oldList = Join-Path $old 'comptes.txt'
    if ($script:State.accounts.Count -gt 0 -or -not (Test-Path $oldList)) { return }

    $names = @(Get-Content $oldList -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $actif = ''
    $af = Join-Path $old 'actif.txt'
    if (Test-Path $af) { $actif = (Get-Content $af -Encoding UTF8 | Select-Object -First 1).Trim() }

    foreach ($n in $names) {
        $label = if ($n -match '^([^@]+)@') { $Matches[1] } else { $n }
        $acc = Add-Account $label $(if ($n -like '*@*') { $n } else { '' }) '' $false
        $src = Join-Path $old "sessions\$n"
        if (Test-Path $src) {
            if (Test-Path (Join-Path $src 'Local State')) {
                $acc.uuid = [string](Get-SessionUuid $src)
                Move-Dir $src (Join-Path $DeskStash $acc.id)
            } else {
                # Morceau de session orphelin (bascule interrompue) : on le garde de cote
                Move-ToBackup $src "ancien-orphelin-$label"
            }
        }
        if ($n -eq $actif) { $script:State.desktopActive = $acc.id }
    }
    if (-not $script:State.desktopActive) { $script:State.desktopActive = $script:State.accounts[0].id }
    # L'ancienne version ne touchait pas a Claude Code : il est sur le 1er compte (dossier par defaut)
    $script:State.codeActive = $script:State.accounts[0].id
    Save-State
    try { Rename-Item $old ("ClaudeDesktopMultiCompte.ancien-" + (Stamp)) } catch {}
    $oldLnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude - Switch compte.lnk'
    if (Test-Path $oldLnk) { Remove-Item $oldLnk -Force -ErrorAction SilentlyContinue }
    Write-Log "Import de l'ancienne version : $($names -join ', ')"
}

if (-not $env:CLAUDESWITCH_ROOT) { try { Import-Legacy } catch { Write-Log "Import ancienne version : $_" } }
try { Convert-HistorySetting } catch { Write-Log "Historique commun (ancien reglage) : $_" }

# Avant d'installer : le script doit etre du PowerShell valide, la fenetre (XAML) doit se charger,
# et le nouveau code doit se charger jusqu'au bout dans un dossier d'essai (sans toucher a rien).
function Test-UpdateFiles([string]$dir) {
    $errs = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $dir 'ClaudeSwitch.ps1'), [ref]$null, [ref]$errs)
    if (@($errs).Count -gt 0) { throw (T 'update.broken') }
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
# Rien n'est demande a Anthropic : c'est le dernier releve de Desktop pour ce compte (fige tant que le compte
# n'est pas ouvert dans Desktop), sans heure de remise a zero. Format interne non documente : au moindre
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
        if ($h -and [string]$h.version -eq '2') {
            $samples = @($h.samples | Where-Object { $_ -and $_.t -and $_.u })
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
function Get-CodeSessions([string]$dir) {
    $files = @(Get-ChildItem (Join-Path $dir 'sessions') -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -match '^\d+$' })
    if (-not $files.Count) { return @() }
    $raw = @($files | ForEach-Object { Read-SessionFile $_ } | Where-Object { $_ -and $_.pid -and $_.spare -ne $true })
    if (-not $raw.Count) { return @() }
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
            Pid = [int]$j.pid; Key = "$($j.pid)-$ft"; Status = $st; WaitingFor = [string]$j.waitingFor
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
function New-ToastXml($alert) {
    $e = { param($t) [Security.SecurityElement]::Escape([string]$t) }
    $go = "claudeswitch:focus/$([int]$alert.Session.Pid)"
    $x = '<toast launch="' + (& $e $go) + '" activationType="protocol">'
    $x += '<visual><binding template="ToastGeneric"><text hint-maxLines="1">' + (& $e (Get-AlertTitle $alert)) + '</text>'
    $x += '<text>' + (& $e (Get-AlertStatus $alert)) + '</text>'
    $x += '<text placement="attribution">' + (& $e $alert.Account.name) + '</text>'
    $x += '</binding></visual><actions><action content="' + (& $e (T 'notif.open')) + '" activationType="protocol" arguments="' + (& $e $go) + '"/></actions></toast>'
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
function Find-ClaudeCli {
    $c = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    $native = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
    if (Test-Path $native) { return $native }
    # Celui fourni avec Claude Desktop (le plus recent)
    $best = $null; $bestV = $null
    foreach ($f in @(Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Claude-Data\*\claude-code\*\*\claude.exe') -ErrorAction SilentlyContinue)) {
        $v = $null; if (-not [version]::TryParse($f.Directory.Parent.Name, [ref]$v)) { continue }
        if (-not $bestV -or $v -gt $bestV) { $best = $f.FullName; $bestV = $v }
    }
    return $best
}
$ClaudeEnvPattern = '^(CLAUDECODE|CLAUDE_CODE_|CLAUDE_AGENT_SDK_|CLAUDE_PID$|CLAUDE_PREVIEW_|ANTHROPIC_|MCP_CONNECTION_|MCP_SERVER_)'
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
function New-TerminalScript($acc, [string]$dir, [string]$cli, [string[]]$cliArgs = @()) {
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
    $l += "Write-Host $(& $q (T 'term.resume')) -ForegroundColor DarkGray"
    $l += "& $(& $q $cli)" + (@($cliArgs | ForEach-Object { ' ' + (& $q $_) }) -join '')
    return ($l -join "`r`n") + "`r`n"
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
# fenetre apparaisse (son titre), puis lui donne un identifiant propre au compte et l'icone.
$TerminalLookScript = @'
param([string]$Title, [string]$Title2, [string]$Ico, [string]$AppId, [string]$Name, [string]$Relaunch)
Add-Type -TypeDefinition @"
using System;
using System.Text;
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
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    [DllImport("shell32.dll")] static extern int SHGetPropertyStoreForWindow(IntPtr h, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore s);
    public static IntPtr Find(string a, string b) {
      IntPtr found = IntPtr.Zero;
      EnumWindows((h, l) => {
        if (!IsWindowVisible(h)) return true;
        var s = new StringBuilder(512); GetWindowText(h, s, 512); string t = s.ToString();
        if (t == a || (b.Length > 0 && t == b)) { found = h; return false; }
        return true; }, IntPtr.Zero);
      return found;
    }
    static void Set(IPropertyStore s, uint pid, string v) {
      var k = new PropKey(); k.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"); k.pid = pid;
      var pv = new PropVariant(); pv.vt = 31; pv.p = Marshal.StringToCoTaskMemUni(v);
      s.SetValue(ref k, ref pv); Marshal.FreeCoTaskMem(pv.p);
    }
    public static void Apply(IntPtr h, string ico, string id, string name, string relaunch) {
      Guid iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"); IPropertyStore s;
      if (SHGetPropertyStoreForWindow(h, ref iid, out s) == 0) {
        Set(s, 2, relaunch); Set(s, 3, ico); Set(s, 4, name); Set(s, 5, id);
        s.Commit(); Marshal.ReleaseComObject(s);
      }
      IntPtr big = LoadImage(IntPtr.Zero, ico, 1, GetSystemMetrics(11), GetSystemMetrics(12), 0x10);
      IntPtr small = LoadImage(IntPtr.Zero, ico, 1, GetSystemMetrics(49), GetSystemMetrics(50), 0x10);
      if (big != IntPtr.Zero) SendMessage(h, 0x80, (IntPtr)1, big);
      if (small != IntPtr.Zero) SendMessage(h, 0x80, IntPtr.Zero, small);
    }
  }
}
"@
for ($i = 0; $i -lt 80; $i++) {
    $h = [CsWin.Look]::Find($Title, $Title2)
    if ($h -ne [IntPtr]::Zero) { Start-Sleep -Milliseconds 300; [CsWin.Look]::Apply($h, $Ico, $AppId, $Name, $Relaunch); return }
    Start-Sleep -Milliseconds 250
}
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
function Start-AccountTerminal($acc, [string]$dir, [string]$name = '') {
    $cli = Find-ClaudeCli
    if (-not $cli) { throw (T 'term.nocli') }
    if (-not (Test-Path -LiteralPath $dir)) { throw (T 'term.nodir' $dir) }
    if ($acc.codeDir) { New-Item -ItemType Directory -Force -Path $acc.codeDir | Out-Null }
    $tdir = Join-Path $Root 'terminal'; New-Item -ItemType Directory -Force -Path $tdir | Out-Null
    $launcher = Join-Path $tdir "$($acc.id).ps1"
    if (-not $name) { $name = Get-TerminalName $acc $dir }
    $cliArgs = @(Get-TerminalArgs $acc) + @('--name', $name)
    [IO.File]::WriteAllText($launcher, (New-TerminalScript $acc $dir $cli $cliArgs),(New-Object Text.UTF8Encoding($true)))
    $psArgs = "-NoExit -NoLogo -ExecutionPolicy Bypass -File `"$launcher`""
    $wt = Get-Command wt.exe -ErrorAction SilentlyContinue
    if ($wt) {
        # Windows Terminal : ";" separe ses commandes, on n'en laisse aucun
        $title = ('Claude Code - ' + $acc.name) -replace '[;"]', ' '
        $prof = ''
        try { $p = Update-TerminalProfiles $acc $launcher; if ($p) { $prof = "-p `"$p`" " } } catch { Write-Log "Profils Windows Terminal : $_" }
        $color = $(if ($acc.color -match '^#[0-9A-Fa-f]{6}$') { "--tabColor `"$($acc.color)`" " } else { '' })
        $wtArgs = "-w new $prof--title `"$title`" --suppressApplicationTitle $color-d `"$dir`" `"$PsExe`" $psArgs"
        Start-Process $wt.Source -ArgumentList $wtArgs
        $relaunch = "`"$($wt.Source)`" $wtArgs"
    } else {
        Start-Process $PsExe -ArgumentList $psArgs -WorkingDirectory $dir
        $title = 'Claude Code · ' + $acc.name
        $relaunch = "`"$PsExe`" $psArgs"
    }
    try { Start-TerminalLook $acc $title ('Claude Code · ' + $acc.name) $relaunch } catch { Write-Log "Icone du terminal : $_" }
    Write-Log "Terminal Claude Code : $($acc.name) dans $dir"
}
# Derniers dossiers ouverts dans un terminal pour ce compte (le plus recent d'abord, 5 au plus)
function Add-TerminalDir($acc, [string]$dir) {
    $list = @($dir) + @(@($acc.termDirs) | Where-Object { $_ -and $_ -ne $dir }) | Select-Object -First 5
    $acc | Add-Member -NotePropertyName termDirs -NotePropertyValue @($list) -Force
}

# ---------------------------------------------------------------------
#  Themes : les couleurs de l'interface (XAML et Brush) passent par Convert-ThemeHex. Chaque theme
#  garde la luminosite des couleurs d'origine et leur donne sa teinte ; l'accent rose devient le
#  sien. Les couleurs qui ont un sens (vert = fini, orange = attend, rouge = plein, drapeaux) et
#  celles des comptes (AccBrush) ne changent pas.
# ---------------------------------------------------------------------
$Themes = [ordered]@{
    prune    = @{ Hue = -1;  Sat = 1.0;  Accent = '#FF8CC8' }
    nuit     = @{ Hue = 222; Sat = 1.15; Accent = '#7FB2FF' }
    foret    = @{ Hue = 158; Sat = 0.85; Accent = '#7FE0A8' }
    braise   = @{ Hue = 14;  Sat = 0.95; Accent = '#FF9E6B' }
    graphite = @{ Hue = 240; Sat = 0.12; Accent = '#D9D6E4' }
    # Clair : clartes inversees (fond clair, texte fonce), couleurs d'etat assombries pour rester lisibles
    clair    = @{ Hue = -1;  Sat = 0.9;  Accent = '#C2186B'; Invert = $true }
}
# Couleurs jamais changees : drapeaux, blanc, noir (ombres) ; et, sauf en theme clair, celles qui ont
# un sens (vert = fini, orange = attend, rouge = plein...)
$ThemeKeepAlways = @{}
foreach ($h in '#C8102E', '#012169', '#009C3B', '#002776', '#FFDF00', '#FFFFFF', '#000000') { $ThemeKeepAlways[$h] = $true }
$ThemeKeep = @{}
foreach ($h in @($ThemeKeepAlways.Keys) + @('#8CEBD7', '#FFB38A', '#FF7A8A', '#B79CFF', '#F5E08A', '#E0485E', '#1F3A36', '#3A2C26', '#8CC8FF', '#FF5C7A', '#FF7A9A', '#FF9EC0')) { $ThemeKeep[$h] = $true }
$script:ThemeName = 'prune'
$script:ThemeCache = @{}
function Set-Theme([string]$name) { $script:ThemeName = $(if ($Themes.Contains($name)) { $name } else { 'prune' }) }
# Le compagnon, sa fiche et le panneau de l'icone restent sombres en theme clair
function Get-CompTheme { if ($Themes[$script:ThemeName].Invert) { 'prune' } else { $script:ThemeName } }
function Convert-ThemeHex([string]$hex, [string]$theme = $script:ThemeName) {
    if ($theme -eq 'prune' -or -not $Themes.Contains($theme) -or $hex -notmatch '^#([0-9A-Fa-f]{2})?([0-9A-Fa-f]{6})$') { return $hex }
    $key = "$theme|$($hex.ToUpper())"
    if ($script:ThemeCache.ContainsKey($key)) { return $script:ThemeCache[$key] }
    $alpha = [string]$Matches[1]; $rgb = $Matches[2].ToUpper(); $th = $Themes[$theme]
    $keep = $(if ($th.Invert) { $ThemeKeepAlways } else { $ThemeKeep })
    if ($keep.ContainsKey("#$rgb")) { $out = $hex }
    elseif ("#$rgb" -eq '#FF8CC8') { $out = '#' + $alpha + $th.Accent.Substring(1) }
    else {
        $r = [Convert]::ToInt32($rgb.Substring(0, 2), 16) / 255.0; $g = [Convert]::ToInt32($rgb.Substring(2, 2), 16) / 255.0; $b = [Convert]::ToInt32($rgb.Substring(4, 2), 16) / 255.0
        $mx = [Math]::Max($r, [Math]::Max($g, $b)); $mn = [Math]::Min($r, [Math]::Min($g, $b)); $l = ($mx + $mn) / 2
        $s = $(if ($mx -eq $mn) { 0.0 } elseif ($l -gt 0.5) { ($mx - $mn) / (2 - $mx - $mn) } else { ($mx - $mn) / ($mx + $mn) })
        # Teinte d'origine (themes qui la gardent) ou teinte du theme
        if ($th.Hue -lt 0) {
            $hh = $(if ($mx -eq $mn) { 0.0 } elseif ($mx -eq $r) { (($g - $b) / ($mx - $mn)) / 6 } elseif ($mx -eq $g) { (2 + ($b - $r) / ($mx - $mn)) / 6 } else { (4 + ($r - $g) / ($mx - $mn)) / 6 })
            if ($hh -lt 0) { $hh += 1 }
        } else { $hh = $th.Hue / 360.0 }
        $s = [Math]::Min(1.0, $s * $th.Sat)
        if ($th.Invert) { $l = 0.06 + (1 - $l) * 0.9 }
        $q = $(if ($l -lt 0.5) { $l * (1 + $s) } else { $l + $s - $l * $s }); $p = 2 * $l - $q
        $conv = { param($t) if ($t -lt 0) { $t += 1 }; if ($t -gt 1) { $t -= 1 }
            if ($t -lt 1 / 6.0) { $p + ($q - $p) * 6 * $t } elseif ($t -lt 0.5) { $q } elseif ($t -lt 2 / 3.0) { $p + ($q - $p) * (2 / 3.0 - $t) * 6 } else { $p } }
        $out = '#' + $alpha + ((@((& $conv ($hh + 1 / 3.0)), (& $conv $hh), (& $conv ($hh - 1 / 3.0))) | ForEach-Object { '{0:X2}' -f [int][Math]::Round([Math]::Max(0.0, [Math]::Min(1.0, $_)) * 255) }) -join '')
    }
    $script:ThemeCache[$key] = $out
    return $out
}
# Couleurs d'un texte XAML passees au theme (les &#xE716; des icones ne sont pas des couleurs)
function Convert-ThemeXaml([string]$text, [string]$theme = $script:ThemeName) {
    if ($theme -eq 'prune') { return $text }
    $sb = New-Object Text.StringBuilder; $at = 0
    foreach ($m in [regex]::Matches($text, '#(?:[0-9A-Fa-f]{8}|[0-9A-Fa-f]{6})\b')) {
        [void]$sb.Append($text, $at, $m.Index - $at); [void]$sb.Append((Convert-ThemeHex $m.Value $theme)); $at = $m.Index + $m.Length
    }
    [void]$sb.Append($text, $at, $text.Length - $at)
    return $sb.ToString()
}
# Pinceau d'une couleur de compte : jamais changee par le theme
function AccBrush([string]$hex) { $b = [Windows.Media.BrushConverter]::new().ConvertFromString($hex); $b.Freeze(); $b }
# Melange de deux couleurs (k = part de la 2e), avec une transparence
function Get-MixColor([string]$a, [string]$b, [double]$k, [int]$alpha = 255) {
    $ca = [Windows.Media.ColorConverter]::ConvertFromString($a); $cb = [Windows.Media.ColorConverter]::ConvertFromString($b)
    [Windows.Media.Color]::FromArgb($alpha, [byte]($ca.R + ($cb.R - $ca.R) * $k), [byte]($ca.G + ($cb.G - $ca.G) * $k), [byte]($ca.B + ($cb.B - $ca.B) * $k))
}

# ---------------------------------------------------------------------
#  Compagnon flottant (reglage "bubble") : petit personnage toujours devant, range au bord de
#  l'ecran. Il respire, cligne des yeux, suit la souris, reflechit quand une session travaille
#  (terminal ou app Claude) et le dit dans une bulle quand elle finit, attend une reponse, ou
#  quand un quota revient. Survol : les comptes se deploient en eventail, chacun avec un anneau de
#  quota et l'etat de ses sessions ; survol d'un compte : sa fiche ; clic : bascule. Clic sur lui :
#  ouvre / ferme l'eventail. Plusieurs allures (onglet Cosmetique). Il vit dans le programme de
#  l'icone pres de l'horloge.
# ---------------------------------------------------------------------
$CompW = 520; $CompH = 480
$CompStyles = @('blob', 'chat', 'lapin', 'robot', 'fantome', 'goutte', 'nuage', 'poussin', 'pixel')
$CompanionXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="{x:Null}" Topmost="True"
        ShowInTaskbar="False" ShowActivated="False" ResizeMode="NoResize" Width="520" Height="480"
        FontFamily="Segoe UI" Title="Claude Switch">
  <Window.Resources>
    <RadialGradientBrush x:Key="ShellFill" GradientOrigin="0.35,0.3" Center="0.45,0.4" RadiusX="0.75" RadiusY="0.75">
      <GradientStop Color="#40365A" Offset="0"/><GradientStop Color="#1C1726" Offset="1"/>
    </RadialGradientBrush>
  </Window.Resources>
  <Canvas x:Name="Root" Width="520" Height="480">
    <Ellipse x:Name="HitPad" Fill="#01FFFFFF" Visibility="Collapsed"/>
    <Canvas x:Name="Fan"/>
    <Border x:Name="Card" Width="262" Background="#F5211C2B" BorderBrush="#3F3754" BorderThickness="1" CornerRadius="16" Padding="12,11,13,11" Visibility="Collapsed" IsHitTestVisible="False">
      <Border.Effect><DropShadowEffect BlurRadius="18" ShadowDepth="3" Opacity="0.5" Color="#000000"/></Border.Effect>
      <StackPanel x:Name="CardBody"/>
    </Border>
    <Border x:Name="Speech" MaxWidth="260" Background="#F2EEF8" CornerRadius="14" Padding="11,7,11,8" Opacity="0" IsHitTestVisible="False" RenderTransformOrigin="0.5,1">
      <Border.Effect><DropShadowEffect BlurRadius="14" ShadowDepth="2" Opacity="0.45" Color="#000000"/></Border.Effect>
      <Border.RenderTransform><ScaleTransform/></Border.RenderTransform>
      <StackPanel Orientation="Horizontal">
        <Ellipse x:Name="SpeechDot" Width="8" Height="8" Margin="0,1,7,0" VerticalAlignment="Center"/>
        <TextBlock x:Name="SpeechText" Foreground="#1A1622" FontSize="12" FontWeight="SemiBold" TextWrapping="Wrap" MaxWidth="215"/>
      </StackPanel>
    </Border>
    <Canvas x:Name="Think" Width="30" Height="10" Visibility="Collapsed" IsHitTestVisible="False">
      <Ellipse x:Name="T1" Width="6" Height="6" Fill="#CFC6E0" Canvas.Left="0"/>
      <Ellipse x:Name="T2" Width="6" Height="6" Fill="#CFC6E0" Canvas.Left="10"/>
      <Ellipse x:Name="T3" Width="6" Height="6" Fill="#CFC6E0" Canvas.Left="20"/>
    </Canvas>
    <Grid x:Name="Body" Width="64" Height="64" Cursor="Hand" RenderTransformOrigin="0.5,0.5">
      <Grid.RenderTransform>
        <TransformGroup><ScaleTransform/><ScaleTransform/><RotateTransform/><TranslateTransform/><TranslateTransform/></TransformGroup>
      </Grid.RenderTransform>
      <Ellipse x:Name="Glow" Margin="-7" Opacity="0.5" IsHitTestVisible="False">
        <Ellipse.Effect><BlurEffect Radius="14"/></Ellipse.Effect>
      </Ellipse>
      <!-- Accessoires des allures (derriere la tete) -->
      <Canvas x:Name="Extras" Width="64" Height="64" IsHitTestVisible="False">
        <Path x:Name="EarL" StrokeThickness="2.5" StrokeLineJoin="Round" Data="M 7,27 Q 6,5 11,-2 Q 22,3 30,10 Z" Visibility="Collapsed"/>
        <Path x:Name="EarR" StrokeThickness="2.5" StrokeLineJoin="Round" Data="M 57,27 Q 58,5 53,-2 Q 42,3 34,10 Z" Visibility="Collapsed"/>
        <Path x:Name="EarInL" Fill="#FF9EC0" Opacity="0.85" Data="M 12,15 Q 12,7 14,4 Q 19,7 23,10 Z" Visibility="Collapsed"/>
        <Path x:Name="EarInR" Fill="#FF9EC0" Opacity="0.85" Data="M 52,15 Q 52,7 50,4 Q 45,7 41,10 Z" Visibility="Collapsed"/>
        <Ellipse x:Name="BunL" Width="13" Height="32" Canvas.Left="13" Canvas.Top="-22" StrokeThickness="2.5" Visibility="Collapsed" RenderTransformOrigin="0.5,1">
          <Ellipse.RenderTransform><RotateTransform Angle="-12"/></Ellipse.RenderTransform>
        </Ellipse>
        <Ellipse x:Name="BunR" Width="13" Height="32" Canvas.Left="38" Canvas.Top="-22" StrokeThickness="2.5" Visibility="Collapsed" RenderTransformOrigin="0.5,1">
          <Ellipse.RenderTransform><RotateTransform Angle="12"/></Ellipse.RenderTransform>
        </Ellipse>
        <Line x:Name="Antenna" X1="32" Y1="4" X2="32" Y2="-9" StrokeThickness="2.5" StrokeStartLineCap="Round" Visibility="Collapsed"/>
        <Ellipse x:Name="AntBall" Width="10" Height="10" Canvas.Left="27" Canvas.Top="-16" StrokeThickness="2" Visibility="Collapsed"/>
        <Path x:Name="Tuft" StrokeThickness="2.2" StrokeLineJoin="Round" Data="M 27,8 Q 21,-4 29,-3 Q 30,2 32,6 Q 32,-8 40,-3 Q 36,2 36,8 Z" Visibility="Collapsed"/>
        <Ellipse x:Name="WingL" Width="13" Height="21" Canvas.Left="-5" Canvas.Top="29" StrokeThickness="2.2" Visibility="Collapsed" RenderTransformOrigin="0.9,0.15">
          <Ellipse.RenderTransform><RotateTransform Angle="28"/></Ellipse.RenderTransform>
        </Ellipse>
        <Ellipse x:Name="WingR" Width="13" Height="21" Canvas.Left="56" Canvas.Top="29" StrokeThickness="2.2" Visibility="Collapsed" RenderTransformOrigin="0.1,0.15">
          <Ellipse.RenderTransform><RotateTransform Angle="-28"/></Ellipse.RenderTransform>
        </Ellipse>
      </Canvas>
      <Path x:Name="Shell" StrokeThickness="2.5" StrokeLineJoin="Round" Data="M 2,33 A 30,30 0 1 1 62,33 A 30,30 0 1 1 2,33 Z"/>
      <Path x:Name="Spinner" StrokeThickness="3" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeDashCap="Round" Stroke="#F2EEF8" StrokeDashArray="9 55"
            Data="M 2,33 A 30,30 0 1 1 62,33 A 30,30 0 1 1 2,33 Z" Visibility="Collapsed" IsHitTestVisible="False"/>
      <Canvas x:Name="Face" Width="64" Height="64" IsHitTestVisible="False">
        <Canvas.RenderTransform><TranslateTransform/></Canvas.RenderTransform>
        <Grid x:Name="EyeL" Width="10" Height="14" Canvas.Left="19" Canvas.Top="21" RenderTransformOrigin="0.5,0.5">
          <Grid.RenderTransform><ScaleTransform/></Grid.RenderTransform>
          <Ellipse x:Name="EyeLO" Fill="#1A1622"/>
          <Rectangle x:Name="EyeLS" Fill="#1A1622" Visibility="Collapsed"/>
          <Ellipse Width="4.2" Height="4.2" Fill="#FFFFFF" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="1.6,2,0,0"/>
          <Ellipse Width="2" Height="2" Fill="#FFFFFF" Opacity="0.85" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,2,2.5"/>
        </Grid>
        <Grid x:Name="EyeR" Width="10" Height="14" Canvas.Left="35" Canvas.Top="21" RenderTransformOrigin="0.5,0.5">
          <Grid.RenderTransform><ScaleTransform/></Grid.RenderTransform>
          <Ellipse x:Name="EyeRO" Fill="#1A1622"/>
          <Rectangle x:Name="EyeRS" Fill="#1A1622" Visibility="Collapsed"/>
          <Ellipse Width="4.2" Height="4.2" Fill="#FFFFFF" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="1.6,2,0,0"/>
          <Ellipse Width="2" Height="2" Fill="#FFFFFF" Opacity="0.85" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,2,2.5"/>
        </Grid>
        <Path x:Name="HappyEyes" Stroke="#1A1622" StrokeThickness="2.6" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Visibility="Collapsed"
              Data="M 19,29 Q 24.5,21 30,29 M 34,29 Q 39.5,21 45,29"/>
        <Path x:Name="DizzyEyes" Stroke="#1A1622" StrokeThickness="1.7" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Visibility="Collapsed"
              Data="M 24,28 A 1,1 0 0 1 26,28 A 2,2 0 0 1 22,28 A 3,3 0 0 1 28,28 A 4,4 0 0 1 20,28 M 40,28 A 1,1 0 0 1 42,28 A 2,2 0 0 1 38,28 A 3,3 0 0 1 44,28 A 4,4 0 0 1 36,28"/>
        <Path x:Name="SquintEyes" Stroke="#1A1622" StrokeThickness="2.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round" Visibility="Collapsed"
              Data="M 20,23 L 28,28 L 20,33 M 44,23 L 36,28 L 44,33"/>
        <Path x:Name="Mouth" Stroke="#1A1622" StrokeThickness="2.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Data="M 27,40 Q 32,44.5 37,40"/>
        <Ellipse x:Name="BlushL" Width="8" Height="5" Fill="#FF7A9A" Opacity="0.55" Canvas.Left="10" Canvas.Top="35"/>
        <Ellipse x:Name="BlushR" Width="8" Height="5" Fill="#FF7A9A" Opacity="0.55" Canvas.Left="46" Canvas.Top="35"/>
      </Canvas>
      <!-- Accessoires : ordinateur (travaille), goutte de sueur (inquiet), ? (attend ta reponse) -->
      <Canvas x:Name="PropLaptop" Width="64" Height="64" IsHitTestVisible="False" Visibility="Collapsed">
        <Ellipse x:Name="ScreenGlow" Width="32" Height="15" Canvas.Left="16" Canvas.Top="38" Opacity="0.35">
          <Ellipse.Fill><RadialGradientBrush><GradientStop Color="#D08CC8FF" Offset="0"/><GradientStop Color="#008CC8FF" Offset="1"/></RadialGradientBrush></Ellipse.Fill>
        </Ellipse>
        <Rectangle Width="30" Height="17" Canvas.Left="17" Canvas.Top="47" RadiusX="3" RadiusY="3" Fill="#3A3150" Stroke="#CFC6E0" StrokeThickness="1.4"/>
        <Ellipse x:Name="LaptopLed" Width="4.5" Height="4.5" Canvas.Left="29.75" Canvas.Top="53" Fill="#FF8CC8"/>
        <Rectangle Width="38" Height="4" Canvas.Left="13" Canvas.Top="63" RadiusX="2" RadiusY="2" Fill="#CFC6E0"/>
      </Canvas>
      <Canvas x:Name="PropSweat" Width="64" Height="64" IsHitTestVisible="False" Visibility="Collapsed">
        <Path x:Name="SweatDrop" Canvas.Left="50" Canvas.Top="9" Fill="#B8E2FF" Stroke="#FFFFFF" StrokeThickness="1" Data="M 4,0 Q 8,6 8,9 A 4,4 0 0 1 0,9 Q 0,6 4,0 Z">
          <Path.RenderTransform><TranslateTransform/></Path.RenderTransform>
        </Path>
      </Canvas>
      <Border x:Name="PropAsk" Width="20" Height="20" CornerRadius="10" Background="#F2EEF8" BorderBrush="#1A1622" BorderThickness="1.5" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,-14,-10,0" Visibility="Collapsed" IsHitTestVisible="False">
        <Border.RenderTransform><TranslateTransform/></Border.RenderTransform>
        <TextBlock Text="?" FontSize="13" FontWeight="Bold" Foreground="#C2186B" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-2,0,0"/>
      </Border>
      <Ellipse x:Name="Badge" Width="24" Height="24" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,-6,-5" Stroke="#1A1622" StrokeThickness="2" IsHitTestVisible="False"/>
      <TextBlock x:Name="BadgeText" Width="24" Height="24" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,-6,-5" TextAlignment="Center" Padding="0,4,0,0" FontSize="11" FontWeight="Bold" Foreground="#1A1622" IsHitTestVisible="False"/>
      <Ellipse x:Name="Dot" Width="14" Height="14" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,-2,-3,0" Stroke="#1A1622" StrokeThickness="2.5" Visibility="Collapsed" IsHitTestVisible="False"/>
    </Grid>
    <Canvas x:Name="Fx" IsHitTestVisible="False"/>
    <Border x:Name="Menu" Background="#F5211C2B" BorderBrush="#3F3754" BorderThickness="1" CornerRadius="14" Padding="5" Visibility="Collapsed">
      <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.5" Color="#000000"/></Border.Effect>
      <StackPanel x:Name="MenuBody" MinWidth="170"/>
    </Border>
  </Canvas>
</Window>
'@
$CompColors = @{ waiting = '#FFB38A'; done = '#8CEBD7'; busy = '#B79CFF' }
$CompGlyphs = @{ waiting = '!'; done = [string][char]0x2713; busy = [string][char]0x22EF }
$CompPartNames = 'Root', 'HitPad', 'Fan', 'Card', 'CardBody', 'Speech', 'SpeechText', 'SpeechDot', 'Think', 'T1', 'T2', 'T3', 'Body', 'Glow', 'Extras', 'EarL', 'EarR', 'EarInL', 'EarInR', 'BunL', 'BunR', 'Antenna', 'AntBall', 'Tuft', 'WingL', 'WingR', 'Shell', 'Spinner', 'Face', 'EyeL', 'EyeR', 'EyeLO', 'EyeLS', 'EyeRO', 'EyeRS', 'HappyEyes', 'DizzyEyes', 'SquintEyes', 'Mouth', 'BlushL', 'BlushR', 'Badge', 'BadgeText', 'Dot', 'Fx', 'Menu', 'MenuBody', 'PropLaptop', 'ScreenGlow', 'LaptopLed', 'PropSweat', 'SweatDrop', 'PropAsk'
function CBrush([string]$hex) { $b = [Windows.Media.BrushConverter]::new().ConvertFromString((Convert-ThemeHex $hex (Get-CompTheme))); $b.Freeze(); $b }
function Get-PctColor([int]$pct) { if ($pct -ge 90) { '#FF7A8A' } elseif ($pct -ge 70) { '#FFB38A' } else { '#8CEBD7' } }
function New-CompEase([string]$kind = 'sine', [string]$mode = 'EaseInOut') {
    $e = $(switch ($kind) { 'back' { $x = New-Object Windows.Media.Animation.BackEase; $x.Amplitude = 0.45; $x } 'cubic' { New-Object Windows.Media.Animation.CubicEase } 'elastic' { $x = New-Object Windows.Media.Animation.ElasticEase; $x.Oscillations = 2; $x.Springiness = 5; $x } default { New-Object Windows.Media.Animation.SineEase } })
    $e.EasingMode = $mode; return $e
}
# Animation d'une propriete (sans animation dans les apercus et les tests : valeur finale directe)
function Start-CompAnim($target, $prop, [double]$to, [int]$ms, $from = $null, [switch]$Loop, $ease = $null, [int]$delay = 0, [int]$repeat = 0) {
    if ($script:CompNoAnim) { $target.BeginAnimation($prop, $null); if (-not $Loop -and -not $repeat) { $target.SetValue($prop, $to) }; return }
    $a = New-Object Windows.Media.Animation.DoubleAnimation
    if ($null -ne $from) { $a.From = [double]$from }
    $a.To = $to; $a.Duration = [Windows.Duration]::new([TimeSpan]::FromMilliseconds($ms))
    if ($delay) { $a.BeginTime = [TimeSpan]::FromMilliseconds($delay) }
    if ($Loop) { $a.AutoReverse = $true; $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever; [Windows.Media.Animation.Timeline]::SetDesiredFrameRate($a, 24) }
    elseif ($repeat) { $a.AutoReverse = $true; $a.RepeatBehavior = New-Object Windows.Media.Animation.RepeatBehavior([double]$repeat); $a.FillBehavior = 'Stop' }
    if ($ease) { $a.EasingFunction = $ease }
    $target.BeginAnimation($prop, $a)
}
function New-CompTimer([int]$ms, [scriptblock]$tick) {
    $t = New-Object Windows.Threading.DispatcherTimer; $t.Interval = [TimeSpan]::FromMilliseconds($ms); $t.Add_Tick($tick); return $t
}
function Get-CompAvatarBrush($acc) {
    if ($acc.avatar -and (Test-Path -LiteralPath $acc.avatar)) {
        try {
            $bi = New-Object Windows.Media.Imaging.BitmapImage
            $bi.BeginInit(); $bi.CacheOption = 'OnLoad'; $bi.DecodePixelWidth = 96
            $bi.StreamSource = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($acc.avatar)); $bi.EndInit(); $bi.Freeze()
            $b = New-Object Windows.Media.ImageBrush($bi); $b.Stretch = 'UniformToFill'; $b.Freeze(); return $b
        } catch {}
    }
    return $null
}
# Sessions suivies par le compagnon : terminaux ET onglet Code de l'app Claude
function Get-CompSessions { @(foreach ($k in @($script:CompSess.Keys)) { @($script:CompSess[$k] | Where-Object { $_ }) }) }
function Get-CompAccSessions([string]$id) { @(Get-CardSessions @($script:CompSess[$id] | Where-Object { $_ })) }
# Arc de cercle (part d'en haut, sens des aiguilles) : jauge de quota
function New-CompArc([double]$cx, [double]$cy, [double]$r, [double]$pct, [string]$color, [double]$th) {
    $pct = [Math]::Max(0.0, [Math]::Min(100.0, $pct))
    if ($pct -le 0) { return $null }
    $p = New-Object Windows.Shapes.Path; $p.Stroke = CBrush $color; $p.StrokeThickness = $th; $p.IsHitTestVisible = $false
    $p.StrokeStartLineCap = 'Round'; $p.StrokeEndLineCap = 'Round'
    if ($pct -ge 99.9) { $p.Data = New-Object Windows.Media.EllipseGeometry((New-Object Windows.Point($cx, $cy)), $r, $r); return $p }
    $a = $pct / 100 * 2 * [Math]::PI
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $p.Data = [Windows.Media.Geometry]::Parse([string]::Format($inv, 'M {0},{1} A {2},{2} 0 {3} 1 {4},{5}', $cx, ($cy - $r), $r, $(if ($pct -gt 50) { 1 } else { 0 }), ($cx + $r * [Math]::Sin($a)), ($cy - $r * [Math]::Cos($a))))
    return $p
}
function New-CompTrack([double]$cx, [double]$cy, [double]$r, [double]$th, [string]$color = '#352D48') {
    $e = New-Object Windows.Shapes.Ellipse; $e.Width = 2 * $r; $e.Height = 2 * $r; $e.Stroke = CBrush $color; $e.StrokeThickness = $th; $e.IsHitTestVisible = $false
    # Trait centre sur le rayon, comme les arcs
    $e.Width = 2 * $r + $th; $e.Height = $e.Width
    [Windows.Controls.Canvas]::SetLeft($e, $cx - $r - $th / 2); [Windows.Controls.Canvas]::SetTop($e, $cy - $r - $th / 2)
    return $e
}
# Pastille d'etat : rond de couleur avec un signe (coche, !, ...), qui pulse quand ca travaille
function New-CompStateBadge([string]$status, [double]$size) {
    $g = New-Object Windows.Controls.Grid; $g.Width = $size; $g.Height = $size; $g.IsHitTestVisible = $false
    $e = New-Object Windows.Shapes.Ellipse; $e.Fill = CBrush $CompColors[$status]; $e.Stroke = CBrush '#1A1622'; $e.StrokeThickness = 2
    [void]$g.Children.Add($e)
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $CompGlyphs[$status]; $t.FontSize = $size * 0.62; $t.FontWeight = 'Bold'; $t.Foreground = CBrush '#1A1622'
    $t.HorizontalAlignment = 'Center'; $t.VerticalAlignment = 'Center'; $t.Margin = $(if ($status -eq 'busy') { '0,-3,0,0' } else { '0,-1,0,0' })
    [void]$g.Children.Add($t)
    if ($status -ne 'done') {
        $g.RenderTransformOrigin = '0.5,0.5'; $sc = New-Object Windows.Media.ScaleTransform; $g.RenderTransform = $sc
        foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $sc $p 1.18 $(if ($status -eq 'waiting') { 420 } else { 700 }) 0.92 -Loop -ease (New-CompEase) }
    }
    return $g
}
# Bulle d'un compte dans l'eventail : image (ou initiale), anneau de quota 5 h (ou semaine),
# pastille de l'etat de ses sessions
function New-CompItem($entry, [double]$size) {
    $g = New-Object Windows.Controls.Grid; $g.Width = $size; $g.Height = $size; $g.Cursor = 'Hand'
    $g.RenderTransformOrigin = '0.5,0.5'
    $sh = New-Object Windows.Media.Effects.DropShadowEffect; $sh.BlurRadius = 10; $sh.ShadowDepth = 2; $sh.Opacity = 0.45
    $e = New-Object Windows.Shapes.Ellipse; $e.Effect = $sh
    if ($entry.Kind -eq 'app') {
        $e.Margin = '3'; $e.Fill = CBrush '#2A2238'; $e.Stroke = CBrush '#FF8CC8'; $e.StrokeThickness = 2
        [void]$g.Children.Add($e)
        $tx = New-Object Windows.Controls.TextBlock; $tx.Text = [string][char]0xE8A7; $tx.FontFamily = 'Segoe MDL2 Assets'; $tx.FontSize = 17
        $tx.Foreground = CBrush '#F2EEF8'; $tx.HorizontalAlignment = 'Center'; $tx.VerticalAlignment = 'Center'; $tx.IsHitTestVisible = $false
        [void]$g.Children.Add($tx)
        return $g
    }
    $acc = $entry.Acc
    $img = Get-CompAvatarBrush $acc
    $e.Fill = $(if ($img) { $img } else { AccBrush $acc.color })
    $e.Margin = '5'
    $active = $acc.id -eq $script:State.desktopActive
    $e.Stroke = CBrush $(if ($active) { '#F2EEF8' } else { '#1A1622' }); $e.StrokeThickness = $(if ($active) { 2.5 } else { 1.5 })
    [void]$g.Children.Add($e)
    if (-not $img) {
        $tx = New-Object Windows.Controls.TextBlock; $tx.Text = $acc.name.Substring(0, 1).ToUpper(); $tx.FontSize = $size * 0.36; $tx.FontWeight = 'Bold'
        $tx.Foreground = CBrush '#1A1622'; $tx.HorizontalAlignment = 'Center'; $tx.VerticalAlignment = 'Center'; $tx.IsHitTestVisible = $false
        [void]$g.Children.Add($tx)
    }
    # Anneau de quota autour de l'image : on voit d'un coup d'oeil qui est plein
    $rc = New-Object Windows.Controls.Canvas; $rc.Width = $size; $rc.Height = $size; $rc.IsHitTestVisible = $false
    $q = $null; try { $q = Get-AccountQuota $acc } catch {}
    $pct = $(if ($q -and $null -ne $q.FiveHour) { $q.FiveHour } elseif ($q -and $null -ne $q.Week) { $q.Week } else { $null })
    $r = $size / 2 - 2
    [void]$rc.Children.Add((New-CompTrack ($size / 2) ($size / 2) $r 3.5 '#211C2B'))
    $arc = $null
    if ($q -and $q.FiveHourBack -and $null -eq $q.FiveHour) { $arc = New-CompArc ($size / 2) ($size / 2) $r 100 '#8CEBD7' 3.5 }
    elseif ($null -ne $pct) { $arc = New-CompArc ($size / 2) ($size / 2) $r ([Math]::Max(3, $pct)) (Get-PctColor $pct) 3.5 }
    if ($arc) { [void]$rc.Children.Add($arc) }
    [void]$g.Children.Add($rc)
    $st = @(Get-CompAccSessions $acc.id | Select-Object -First 1)
    if ($st.Count) {
        $bd = New-CompStateBadge $st[0].Status 18
        $bd.HorizontalAlignment = 'Right'; $bd.VerticalAlignment = 'Top'; $bd.Margin = '0,-4,-4,0'
        [void]$g.Children.Add($bd)
    }
    return $g
}
# Elements nommes d'une fenetre du compagnon
function Get-CompParts($w) {
    $c = @{ Window = $w }
    foreach ($n in $CompPartNames) { $c[$n] = $w.FindName($n) }
    $tg = $c.Body.RenderTransform.Children
    $c.Breath = $tg[0]; $c.Pop = $tg[1]; $c.Rot = $tg[2]; $c.Bob = $tg[3]; $c.Jump = $tg[4]
    $c.Look = $c.Face.RenderTransform; $c.BlinkL = $c.EyeL.RenderTransform; $c.BlinkR = $c.EyeR.RenderTransform
    return $c
}
# Silhouettes (repere 64 x 64)
$CompShapes = @{
    blob    = 'M 2,33 A 30,30 0 1 1 62,33 A 30,30 0 1 1 2,33 Z'
    robot   = 'M 20,3 H 44 A 18,18 0 0 1 62,21 V 44 A 17,17 0 0 1 45,61 H 19 A 17,17 0 0 1 2,44 V 21 A 18,18 0 0 1 20,3 Z'
    fantome = 'M 4,32 A 28,28 0 0 1 60,32 L 60,57 Q 55,51 50,57 Q 45,63 41,57 Q 37,51 32,57 Q 27,63 23,57 Q 19,51 14,57 Q 9,63 4,57 Z'
    goutte  = 'M 32,-1 C 39,10 61,24 61,40 C 61,54 48,63 32,63 C 16,63 3,54 3,40 C 3,24 25,10 32,-1 Z'
    nuage   = 'M 12,58 A 10,10 0 0 1 5,40 A 12,12 0 0 1 17,22 A 16,16 0 0 1 47,20 A 12,12 0 0 1 60,40 A 10,10 0 0 1 52,58 Z'
    pixel   = 'M 16,4 H 48 V 8 H 54 V 12 H 58 V 18 H 62 V 46 H 58 V 52 H 54 V 56 H 48 V 60 H 16 V 56 H 10 V 52 H 6 V 46 H 2 V 18 H 6 V 12 H 10 V 8 H 16 Z'
}
# Allure : la silhouette, les accessoires (oreilles, antenne, plumes, ailes) et les yeux (carres en pixel)
function Set-CompStyle($c, [string]$style) {
    if ($style -notin $CompStyles) { $style = 'blob' }
    $c.Style = $style
    $c.Shell.Data = [Windows.Media.Geometry]::Parse($(if ($CompShapes.ContainsKey($style)) { $CompShapes[$style] } else { $CompShapes.blob }))
    $c.Shell.StrokeLineJoin = $(if ($style -eq 'pixel') { 'Miter' } else { 'Round' })
    $c.Spinner.Data = $c.Shell.Data
    $vis = @{
        EarL = $style -eq 'chat'; EarR = $style -eq 'chat'; EarInL = $style -eq 'chat'; EarInR = $style -eq 'chat'
        BunL = $style -eq 'lapin'; BunR = $style -eq 'lapin'; Antenna = $style -eq 'robot'; AntBall = $style -eq 'robot'
        Tuft = $style -eq 'poussin'; WingL = $style -eq 'poussin'; WingR = $style -eq 'poussin'
        EyeLO = $style -ne 'pixel'; EyeRO = $style -ne 'pixel'; EyeLS = $style -eq 'pixel'; EyeRS = $style -eq 'pixel'
    }
    foreach ($k in $vis.Keys) { $c[$k].Visibility = $(if ($vis[$k]) { 'Visible' } else { 'Collapsed' }) }
}
$CompRainbow = '#FF8CC8', '#FFB38A', '#F5E08A', '#8CEBD7', '#8CC8FF', '#B79CFF', '#FF8CC8'
# Couleur qui passe doucement par l'arc-en-ciel ($map : comment chaque couleur est eclaircie ou foncee)
function Start-CompRainbow($target, $prop, [scriptblock]$map) {
    if ($script:CompNoAnim) { return }
    $a = New-Object Windows.Media.Animation.ColorAnimationUsingKeyFrames
    $a.Duration = [Windows.Duration]::new([TimeSpan]::FromSeconds(9)); $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    [Windows.Media.Animation.Timeline]::SetDesiredFrameRate($a, 15)
    for ($i = 0; $i -lt $CompRainbow.Count; $i++) {
        [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.LinearColorKeyFrame((& $map $CompRainbow[$i]), [Windows.Media.Animation.KeyTime]::FromPercent($i / ($CompRainbow.Count - 1)))))
    }
    $target.BeginAnimation($prop, $a)
}
# Couleur du compagnon (compte actif, theme ou arc-en-ciel) : corps pastel en degrade, contour plus
# fonce, halo. Le reglage "Halo" l'allume ou l'eteint.
function Set-CompColor($c, [string]$col) {
    $mode = [string](Get-Setting 'companionGlow' 'acc')
    $halo = [bool](Get-Setting 'companionHalo' $true) -and $mode -ne 'off'
    $base = $(if ($mode -eq 'theme') { Convert-ThemeHex '#FF8CC8' (Get-CompTheme) } else { $col })
    $c.BaseColor = $base
    $light = { param($h) Get-MixColor $h '#FFFFFF' 0.5 }
    $mid = { param($h) Get-MixColor $h '#FFFFFF' 0.12 }
    $dark = { param($h) Get-MixColor $h '#1A1622' 0.2 }
    $line = { param($h) Get-MixColor $h '#1A1622' 0.5 }
    $fill = New-Object Windows.Media.RadialGradientBrush; $fill.GradientOrigin = '0.35,0.25'; $fill.Center = '0.45,0.38'; $fill.RadiusX = 0.75; $fill.RadiusY = 0.75
    $stops = @(@($light, 0.0), @($mid, 0.5), @($dark, 1.0))
    foreach ($s in $stops) { $fill.GradientStops.Add((New-Object Windows.Media.GradientStop((& $s[0] $base), $s[1]))) }
    $stroke = New-Object Windows.Media.SolidColorBrush((& $line $base))
    $glow = New-Object Windows.Media.SolidColorBrush((Get-MixColor $base $base 0))
    if ($mode -eq 'rainbow') {
        for ($i = 0; $i -lt 3; $i++) { Start-CompRainbow $fill.GradientStops[$i] ([Windows.Media.GradientStop]::ColorProperty) $stops[$i][0] }
        Start-CompRainbow $stroke ([Windows.Media.SolidColorBrush]::ColorProperty) $line
        Start-CompRainbow $glow ([Windows.Media.SolidColorBrush]::ColorProperty) { param($h) Get-MixColor $h $h 0 }
    }
    foreach ($k in 'Shell', 'EarL', 'EarR', 'BunL', 'BunR', 'Tuft', 'WingL', 'WingR', 'AntBall') { $c[$k].Fill = $fill; $c[$k].Stroke = $stroke }
    $c.Antenna.Stroke = $stroke
    $c.Glow.Fill = $glow
    $c.Glow.Visibility = $(if ($halo) { 'Visible' } else { 'Collapsed' })
}
# Apercu fixe d'une allure (onglet Cosmetique) : la tete seule, qui respire
function New-CompPreview([string]$style, [string]$col) {
    $w = [Windows.Markup.XamlReader]::Parse((Convert-ThemeXaml $CompanionXaml (Get-CompTheme)))
    $c = Get-CompParts $w
    Set-CompStyle $c $style; Set-CompColor $c $col
    $c.Badge.Visibility = 'Collapsed'; $c.BadgeText.Visibility = 'Collapsed'
    $c.Root.Children.Remove($c.Body)
    $c.Body.Cursor = $null; $c.Body.Margin = '0,26,0,6'; $c.Body.HorizontalAlignment = 'Center'
    Start-CompAnim $c.Bob ([Windows.Media.TranslateTransform]::YProperty) -2 1700 2 -Loop -ease (New-CompEase)
    return $c.Body
}
# --- Petits gestes : caresse, chatouille, boing, gestes au repos, coeurs ---
# Caresse : la souris va et vient sur lui (plusieurs changements de sens en 2 s)
function Update-CompPet([int]$x) {
    $c = $script:Comp
    if (-not $c.Pet) { $c.Pet = @{ LastX = $x; Dir = 0; Flips = @() }; return }
    $pt = $c.Pet; $mx = $x - $pt.LastX
    if ([Math]::Abs($mx) -lt 5) { return }
    $dir = [Math]::Sign($mx); $now = Get-Date
    if ($pt.Dir -and $dir -ne $pt.Dir) { $pt.Flips = @(@($pt.Flips) + $now | Where-Object { ($now - $_).TotalSeconds -lt 2 }) }
    $pt.Dir = $dir; $pt.LastX = $x
    if (@($pt.Flips).Count -ge 4) { $pt.Flips = @(); Invoke-CompPet }
}
function Invoke-CompPet {
    $c = $script:Comp; Wake-Comp
    Set-CompMood 'happy'; $c.MoodUntil = (Get-Date).AddSeconds(3)
    foreach ($b in $c.BlushL, $c.BlushR) { Start-CompAnim $b ([Windows.UIElement]::OpacityProperty) 1 500 0.55 -repeat 1 }
    Start-CompSquash 1.05 0.92 160 380 'back'
    New-CompFx 3
    if (-not $c.FanOpen -and ((Get-Date) - $c.LastPetSay).TotalSeconds -gt 25) { $c.LastPetSay = Get-Date; Show-CompSay (T 'comp.pet') '#FF8CC8' 3 }
}
# Petits signes qui montrent au-dessus de lui (coeurs, etoiles) puis s'effacent
function New-CompFx([int]$n = 3, [string]$glyph = [string][char]0x2665, [string]$color = '#FF7A9A') {
    $c = $script:Comp
    if ($script:CompNoAnim) { return }
    for ($i = 0; $i -lt $n; $i++) {
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $glyph; $t.FontSize = 11 + (Get-Random -Maximum 7); $t.Foreground = CBrush $color; $t.Opacity = 0
        [Windows.Controls.Canvas]::SetLeft($t, $c.BX - 6 + (Get-Random -Minimum -24 -Maximum 20)); [Windows.Controls.Canvas]::SetTop($t, $c.BY - 36)
        $tt = New-Object Windows.Media.TranslateTransform; $t.RenderTransform = $tt
        [void]$c.Fx.Children.Add($t)
        $d = $i * 150
        Start-CompAnim $tt ([Windows.Media.TranslateTransform]::YProperty) -46 1100 0 -delay $d -ease (New-CompEase 'cubic' 'EaseOut')
        Start-CompAnim $tt ([Windows.Media.TranslateTransform]::XProperty) (Get-Random -Minimum -12 -Maximum 12) 1100 0 -delay $d
        $a = New-Object Windows.Media.Animation.DoubleAnimationUsingKeyFrames; $a.BeginTime = [TimeSpan]::FromMilliseconds($d)
        foreach ($k in @(@(0, 0), @(1, 0.15), @(1, 0.6), @(0, 1))) { [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.LinearDoubleKeyFrame($k[0], [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds(1100 * $k[1]))))) }
        $t.BeginAnimation([Windows.UIElement]::OpacityProperty, $a)
    }
    $c.FxTimer.Stop(); $c.FxTimer.Start()
}
function Invoke-CompBoing {
    $c = $script:Comp; Wake-Comp
    Start-CompSquash 1.2 0.75 80 650 'elastic'
}
# Au repos, de temps en temps : regarde autour, sautille, penche la tete, petites etoiles
function Invoke-CompFidget {
    $c = $script:Comp
    if ($script:CompNoAnim) { return }
    switch (Get-Random -Maximum 4) {
        0 { Start-CompWiggle $c.Look ([Windows.Media.TranslateTransform]::XProperty) 3.2 1 450 }
        1 { Start-CompAnim $c.Jump ([Windows.Media.TranslateTransform]::YProperty) -9 190 0 -repeat 1 -ease (New-CompEase 'cubic' 'EaseOut') }
        2 { Start-CompAnim $c.Rot ([Windows.Media.RotateTransform]::AngleProperty) 9 340 0 -repeat 1 -ease (New-CompEase) }
        3 { New-CompFx 2 ([string][char]0x2726) '#F5E08A' }
    }
}

# --- Petit menu du clic droit ---
function Show-CompMenu {
    $c = $script:Comp; Hide-CompSay; Close-CompFan
    $c.MenuBody.Children.Clear()
    $items = @(@('open', [char]0xE8A7, (T 'tray.open')), @('style', [char]0xE790, (T 'nav.style')), @('dnd', [char]0xE708, $(if (Test-CompDnd) { T 'comp.dnd.off' } else { T 'comp.dnd.on' })), @('hide', [char]0xED1A, (T 'tray.bubble.hide')))
    foreach ($it in $items) {
        $b = New-Object Windows.Controls.Border; $b.CornerRadius = 9; $b.Padding = '9,7'; $b.Cursor = 'Hand'; $b.Tag = $it[0]
        $b.Background = [Windows.Media.Brushes]::Transparent
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        $g = New-Object Windows.Controls.TextBlock; $g.Text = [string]$it[1]; $g.FontFamily = 'Segoe MDL2 Assets'; $g.FontSize = 13; $g.Margin = '0,1,10,0'; $g.Foreground = CBrush '#FF8CC8'
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $it[2]; $t.FontSize = 12.5; $t.Foreground = CBrush '#F2EEF8'
        [void]$sp.Children.Add($g); [void]$sp.Children.Add($t); $b.Child = $sp
        $b.Add_MouseEnter({ param($s, $e) $s.Background = CBrush '#2E2740' })
        $b.Add_MouseLeave({ param($s, $e) $s.Background = [Windows.Media.Brushes]::Transparent })
        $b.Add_MouseLeftButtonUp({ param($s, $e) $e.Handled = $true; Hide-CompMenu; if ([string]$s.Tag -eq 'dnd') { Set-CompDnd (-not (Test-CompDnd)) } elseif ($script:CompOnMenu) { & $script:CompOnMenu ([string]$s.Tag) } })
        [void]$c.MenuBody.Children.Add($b)
    }
    $c.Menu.Opacity = 0; $c.Menu.Visibility = 'Visible'
    $c.MenuBody.InvalidateMeasure(); $c.Menu.InvalidateMeasure(); $c.Menu.UpdateLayout()
    $c.Menu.Measure((New-Object Windows.Size([double]::PositiveInfinity, [double]::PositiveInfinity)))
    $mw = $c.Menu.DesiredSize.Width; $mh = $c.Menu.DesiredSize.Height
    $x = $c.BX + 40 * $c.DX - $mw / 2 + $c.DX * ($mw / 2); $y = $c.BY + 40 * $c.DY - $mh / 2 + $c.DY * ($mh / 2)
    $minX = 4.0; $maxX = $CompW - $mw - 4; $minY = 4.0; $maxY = $CompH - $mh - 4
    try { $wa = Get-CompScreen; $minX = [Math]::Max($minX, $wa.L - $c.Window.Left + 4); $maxX = [Math]::Min($maxX, $wa.R - $c.Window.Left - $mw - 4); $minY = [Math]::Max($minY, $wa.T - $c.Window.Top + 4); $maxY = [Math]::Min($maxY, $wa.B - $c.Window.Top - $mh - 4) } catch {}
    [Windows.Controls.Canvas]::SetLeft($c.Menu, [Math]::Max($minX, [Math]::Min($x, $maxX))); [Windows.Controls.Canvas]::SetTop($c.Menu, [Math]::Max($minY, [Math]::Min($y, $maxY)))
    Start-CompAnim $c.Menu ([Windows.UIElement]::OpacityProperty) 1 130 0
}
function Hide-CompMenu { $script:Comp.Menu.Visibility = 'Collapsed' }

# --- Rangement : libre partout ; pres d'un bord (moins de $CompMagnet), un aimant l'y colle ---
$CompMagnet = 110
$CompGap = 60   # centre a 60 px du bord : une petite marge entre lui et le bord
function Get-CompSnapTarget([double]$cx, [double]$cy, $wa) {
    $dist = [ordered]@{ left = $cx - $wa.L; right = $wa.R - $cx; top = $cy - $wa.T; bottom = $wa.B - $cy }
    $near = @($dist.GetEnumerator() | Sort-Object Value)[0]
    $x = [Math]::Max($wa.L + $CompGap, [Math]::Min($cx, $wa.R - $CompGap)); $y = [Math]::Max($wa.T + $CompGap, [Math]::Min($cy, $wa.B - $CompGap))
    # Coin : pres de deux bords a la fois
    $hx = $(if ($dist.left -le $dist.right) { 'left' } else { 'right' }); $vy = $(if ($dist.top -le $dist.bottom) { 'top' } else { 'bottom' })
    if ($dist[$hx] -le $CompMagnet -and $dist[$vy] -le $CompMagnet) {
        $k = [Math]::Sqrt(0.5)
        return @{ Dock = "$vy-$hx"; TX = $(if ($hx -eq 'left') { $wa.L + $CompGap } else { $wa.R - $CompGap }); TY = $(if ($vy -eq 'top') { $wa.T + $CompGap } else { $wa.B - $CompGap })
            DX = $(if ($hx -eq 'left') { $k } else { - $k }); DY = $(if ($vy -eq 'top') { $k } else { - $k }); Dist = [Math]::Max($dist[$hx], $dist[$vy]) }
    }
    if ($near.Value -gt $CompMagnet) {
        # Libre : l'eventail s'ouvre vers le centre de l'ecran
        $vx = ($wa.L + $wa.R) / 2 - $x; $vy = ($wa.T + $wa.B) / 2 - $y; $len = [Math]::Sqrt($vx * $vx + $vy * $vy)
        if ($len -lt 1) { $vx = -1; $vy = 0; $len = 1 }
        return @{ Dock = 'free'; TX = $x; TY = $y; DX = $vx / $len; DY = $vy / $len; Dist = $near.Value }
    }
    switch ($near.Name) {
        'left' { return @{ Dock = 'left'; TX = $wa.L + $CompGap; TY = $y; DX = 1; DY = 0; Dist = $near.Value } }
        'right' { return @{ Dock = 'right'; TX = $wa.R - $CompGap; TY = $y; DX = -1; DY = 0; Dist = $near.Value } }
        'top' { return @{ Dock = 'top'; TX = $x; TY = $wa.T + $CompGap; DX = 0; DY = 1; Dist = $near.Value } }
        default { return @{ Dock = 'bottom'; TX = $x; TY = $wa.B - $CompGap; DX = 0; DY = -1; Dist = $near.Value } }
    }
}
# Rend la position finale (pixels)
function Set-CompSnap([switch]$Animate) {
    $c = $script:Comp; $wa = Get-CompScreen
    $cx = $c.Window.Left + $c.BX; $cy = $c.Window.Top + $c.BY
    $t = Get-CompSnapTarget $cx $cy $wa
    # Change de cote sans que le compagnon saute, puis glisse jusqu'a sa place
    Set-CompDock $t.Dock $t.DX $t.DY
    $c.Window.Left = $cx - $c.BX; $c.Window.Top = $cy - $c.BY
    $toL = $t.TX - $c.BX; $toT = $t.TY - $c.BY
    if ($Animate -and -not $script:CompNoAnim -and ([Math]::Abs($t.TX - $cx) + [Math]::Abs($t.TY - $cy)) -gt 2) { Start-CompMove $toL $toT }
    else { $c.Window.Left = $toL; $c.Window.Top = $toT }
    return ('{0},{1}' -f [int]($t.TX * $c.Scale), [int]($t.TY * $c.Scale))
}
# Effet d'aimant pendant qu'on le glisse : le bord vise s'allume et un fantome montre sa future place
function Show-CompMagnet {
    $c = $script:Comp
    if ($script:CompNoAnim) { return }
    if (-not $c.Mag) {
        $w = New-Object Windows.Window
        $w.WindowStyle = 'None'; $w.AllowsTransparency = $true; $w.Background = [Windows.Media.Brushes]::Transparent
        $w.Topmost = $true; $w.ShowInTaskbar = $false; $w.ShowActivated = $false; $w.IsHitTestVisible = $false; $w.Title = 'Claude Switch'
        $cv = New-Object Windows.Controls.Canvas; $cv.IsHitTestVisible = $false; $w.Content = $cv
        $bar = New-Object Windows.Shapes.Rectangle; $bar.RadiusX = 4; $bar.RadiusY = 4; $bar.Opacity = 0
        $be = New-Object Windows.Media.Effects.BlurEffect; $be.Radius = 7; $bar.Effect = $be
        $core = New-Object Windows.Shapes.Rectangle; $core.RadiusX = 2; $core.RadiusY = 2; $core.Opacity = 0
        $ghost = New-Object Windows.Shapes.Ellipse; $ghost.Width = 68; $ghost.Height = 68; $ghost.StrokeThickness = 2.5; $ghost.StrokeDashArray = [Windows.Media.DoubleCollection]::Parse('3 2'); $ghost.Opacity = 0
        $ghost.RenderTransformOrigin = '0.5,0.5'; $ghost.RenderTransform = New-Object Windows.Media.ScaleTransform
        $ring = New-Object Windows.Shapes.Ellipse; $ring.Width = 68; $ring.Height = 68; $ring.StrokeThickness = 2; $ring.Opacity = 0
        $ring.RenderTransformOrigin = '0.5,0.5'; $rs = New-Object Windows.Media.ScaleTransform; $ring.RenderTransform = $rs
        $bar2 = New-Object Windows.Shapes.Rectangle; $bar2.RadiusX = 4; $bar2.RadiusY = 4; $bar2.Opacity = 0
        $be2 = New-Object Windows.Media.Effects.BlurEffect; $be2.Radius = 7; $bar2.Effect = $be2
        $core2 = New-Object Windows.Shapes.Rectangle; $core2.RadiusX = 2; $core2.RadiusY = 2; $core2.Opacity = 0
        foreach ($el in $bar, $core, $bar2, $core2, $ring, $ghost) { [void]$cv.Children.Add($el) }
        foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) {
            $a = New-Object Windows.Media.Animation.DoubleAnimation(1, 1.55, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(900))); $a.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
            $rs.BeginAnimation($p, $a)
        }
        $w.Add_SourceInitialized({ param($s, $e)
            try { $h = (New-Object Windows.Interop.WindowInteropHelper($s)).Handle; [void][CsComp.Win]::SetWindowLong($h, -20, ([CsComp.Win]::GetWindowLong($h, -20) -bor 0x080000A0)) } catch {}
        })
        $c.Mag = @{ Window = $w; Bar = $bar; Core = $core; Bar2 = $bar2; Core2 = $core2; Ghost = $ghost; Ring = $ring; Key = ''; HideTimer = (New-CompTimer 480 { $m = $script:Comp.Mag; $m.HideTimer.Stop(); $m.Window.Hide() }) }
        $c.Timers += $c.Mag.HideTimer
    }
    $m = $c.Mag; $m.HideTimer.Stop(); $m.Key = ''
    $col = CBrush $(if ($c.BaseColor) { $c.BaseColor } else { '#FF8CC8' })
    $m.Ghost.Stroke = $col; $m.Ring.Stroke = $col; $m.Core.Fill = $col
    $m.Ghost.Fill = New-Object Windows.Media.SolidColorBrush((Get-MixColor $c.BaseColor $c.BaseColor 0 40))
    $ring = $m.Ring
    $ra = New-Object Windows.Media.Animation.DoubleAnimation(0.7, 0, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(900))); $ra.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $m.RingAnim = $ra
    $m.WA = Get-CompScreen
    $m.Window.Left = $m.WA.L; $m.Window.Top = $m.WA.T; $m.Window.Width = $m.WA.R - $m.WA.L; $m.Window.Height = $m.WA.B - $m.WA.T
    foreach ($el in $m.Bar, $m.Core, $m.Bar2, $m.Core2, $m.Ghost) { $el.BeginAnimation([Windows.UIElement]::OpacityProperty, $null); $el.Opacity = 0 }
    $m.Ring.BeginAnimation([Windows.UIElement]::OpacityProperty, $null); $m.Ring.Opacity = 0
    $m.Window.Show()
}
function Update-CompMagnet {
    $c = $script:Comp; $m = $c.Mag
    if (-not $m -or -not $m.Window.IsVisible) { return }
    $wa = $m.WA
    $t = Get-CompSnapTarget ($c.Window.Left + $c.BX) ($c.Window.Top + $c.BY) $wa
    $all = $m.Bar, $m.Core, $m.Bar2, $m.Core2, $m.Ghost, $m.Ring
    if ($t.Dock -eq 'free') {
        if ($m.Key) { $m.Key = ''; foreach ($el in $all) { Start-CompAnim $el ([Windows.UIElement]::OpacityProperty) 0 150 } }
        return
    }
    $W = $wa.R - $wa.L; $H = $wa.B - $wa.T; $gx = $t.TX - $wa.L; $gy = $t.TY - $wa.T
    $len = 260.0
    # Bords qui brillent : un seul le long d'un bord, deux (en L) dans un coin
    $segs = @(switch ($t.Dock) {
            { $_ -in 'left', 'right' } { @{ V = $true; Side = $t.Dock; Pos = $gy } }
            { $_ -in 'top', 'bottom' } { @{ V = $false; Side = $t.Dock; Pos = $gx } }
            default {
                $vs, $hs = $t.Dock.Split('-')
                @{ V = $true; Side = $hs; Pos = $(if ($vs -eq 'top') { $len / 2 } else { $H - $len / 2 }) }
                @{ V = $false; Side = $vs; Pos = $(if ($hs -eq 'left') { $len / 2 } else { $W - $len / 2 }) }
            }
        })
    $cc = [Windows.Media.ColorConverter]::ConvertFromString($c.BaseColor)
    $k = [Math]::Max(0.0, [Math]::Min(1.0, 1 - $t.Dist / $CompMagnet))
    $pairs = @(@($m.Bar, $m.Core), @($m.Bar2, $m.Core2))
    for ($i = 0; $i -lt 2; $i++) {
        $bar = $pairs[$i][0]; $core = $pairs[$i][1]
        if ($i -ge $segs.Count) { foreach ($el in $bar, $core) { $el.BeginAnimation([Windows.UIElement]::OpacityProperty, $null); $el.Opacity = 0 }; continue }
        $sg = $segs[$i]
        $g = New-Object Windows.Media.LinearGradientBrush; $g.StartPoint = '0,0'; $g.EndPoint = $(if ($sg.V) { '0,1' } else { '1,0' })
        foreach ($s in @(@(0, 0.0), @(255, 0.5), @(0, 1.0))) { $g.GradientStops.Add((New-Object Windows.Media.GradientStop([Windows.Media.Color]::FromArgb($s[0], $cc.R, $cc.G, $cc.B), $s[1]))) }
        foreach ($pair in @(@($bar, 12.0), @($core, 4.0))) {
            $el = $pair[0]; $th = $pair[1]; $el.Fill = $g
            if ($sg.V) { $el.Width = $th; $el.Height = $len; [Windows.Controls.Canvas]::SetLeft($el, $(if ($sg.Side -eq 'left') { 0 } else { $W - $th })); [Windows.Controls.Canvas]::SetTop($el, $sg.Pos - $len / 2) }
            else { $el.Height = $th; $el.Width = $len; [Windows.Controls.Canvas]::SetTop($el, $(if ($sg.Side -eq 'top') { 0 } else { $H - $th })); [Windows.Controls.Canvas]::SetLeft($el, $sg.Pos - $len / 2) }
        }
        # Plus il est pres, plus le bord brille
        $bar.BeginAnimation([Windows.UIElement]::OpacityProperty, $null); $bar.Opacity = 0.45 + 0.55 * $k
    }
    foreach ($el in $m.Ghost, $m.Ring) { [Windows.Controls.Canvas]::SetLeft($el, $gx - 34); [Windows.Controls.Canvas]::SetTop($el, $gy - 34) }
    if ($m.Key -ne $t.Dock) {
        $m.Key = $t.Dock
        foreach ($i in 0..($segs.Count - 1)) { Start-CompAnim $pairs[$i][1] ([Windows.UIElement]::OpacityProperty) 1 160 }
        Start-CompAnim $m.Ghost ([Windows.UIElement]::OpacityProperty) 0.9 160
        $m.Ring.BeginAnimation([Windows.UIElement]::OpacityProperty, $m.RingAnim)
        foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $m.Ghost.RenderTransform $p 1 260 0.6 -ease (New-CompEase 'back' 'EaseOut') }
    }
}
# Glisse jusqu'a sa place (synchronise avec l'affichage : sans a-coups), depasse un peu, puis
# s'ecrase contre le bord et reprend sa forme
function Stop-CompMove {
    $c = $script:Comp
    if ($c -and $c.MoveHandler) { [Windows.Media.CompositionTarget]::remove_Rendering($c.MoveHandler); $c.MoveHandler = $null }
}
function Start-CompMove([double]$toL, [double]$toT) {
    $c = $script:Comp
    Stop-CompMove
    $c.Move = @{ L0 = $c.Window.Left; T0 = $c.Window.Top; L1 = $toL; T1 = $toT; W = [Diagnostics.Stopwatch]::StartNew() }
    $c.MoveHandler = [EventHandler] {
        $cc = $script:Comp; if (-not $cc) { return }
        $m = $cc.Move; $t = [Math]::Min(1.0, $m.W.ElapsedMilliseconds / 320.0)
        $u = $t - 1; $e = 1 + 2.4 * $u * $u * $u + 1.4 * $u * $u   # depasse un peu, puis revient
        $cc.Window.Left = $m.L0 + ($m.L1 - $m.L0) * $e; $cc.Window.Top = $m.T0 + ($m.T1 - $m.T0) * $e
        if ($t -ge 1) {
            Stop-CompMove
            $h = [Math]::Abs($cc.DX) -gt [Math]::Abs($cc.DY) + 0.01; $v = [Math]::Abs($cc.DY) -gt [Math]::Abs($cc.DX) + 0.01
            if ($h) { Start-CompSquash 0.86 1.1 70 460 'back' } elseif ($v) { Start-CompSquash 1.1 0.86 70 460 'back' } else { Start-CompSquash 0.9 0.9 70 460 'back' }
        }
    }
    [Windows.Media.CompositionTarget]::add_Rendering($c.MoveHandler)
}
# S'ecrase puis reprend sa forme, en partant de sa taille du moment (pas de saut)
function Start-CompSquash([double]$sx, [double]$sy, [int]$inMs = 90, [int]$outMs = 520, [string]$ease = 'elastic') {
    $c = $script:Comp
    foreach ($pair in @(@([Windows.Media.ScaleTransform]::ScaleXProperty, $sx), @([Windows.Media.ScaleTransform]::ScaleYProperty, $sy))) {
        if ($script:CompNoAnim) { $c.Pop.BeginAnimation($pair[0], $null); continue }
        $a = New-Object Windows.Media.Animation.DoubleAnimationUsingKeyFrames
        [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.EasingDoubleKeyFrame($pair[1], [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($inMs)), (New-CompEase 'cubic' 'EaseOut'))))
        [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.EasingDoubleKeyFrame(1.0, [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($inMs + $outMs)), (New-CompEase $ease 'EaseOut'))))
        $c.Pop.BeginAnimation($pair[0], $a)
    }
}
# Va-et-vient qui part de 0 et y revient en douceur (tortille, tete qui tourne, regard)
function Start-CompWiggle($target, $prop, [double]$amp, [int]$count, [int]$ms) {
    if ($script:CompNoAnim) { return }
    $a = New-Object Windows.Media.Animation.DoubleAnimationUsingKeyFrames; $a.FillBehavior = 'Stop'
    $t = 0
    for ($i = 0; $i -lt $count; $i++) {
        $k = 1 - $i / ($count + 1.0)
        foreach ($v in $amp, - $amp) { $t += $ms; [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.EasingDoubleKeyFrame(($v * $k), [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($t)), (New-CompEase)))) }
    }
    $t += $ms; [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.EasingDoubleKeyFrame(0.0, [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($t)), (New-CompEase))))
    $target.BeginAnimation($prop, $a)
}
# Lache : s'il s'ancre, le fantome eclate en douceur et le bord s'eteint
function Hide-CompMagnet([switch]$Snapped) {
    $c = $script:Comp; $m = $c.Mag
    if (-not $m -or -not $m.Window.IsVisible) { return }
    if ($Snapped -and $m.Key) {
        foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $m.Ghost.RenderTransform $p 1.6 420 -ease (New-CompEase 'cubic' 'EaseOut') }
        foreach ($el in $m.Ghost, $m.Bar, $m.Core, $m.Bar2, $m.Core2, $m.Ring) { Start-CompAnim $el ([Windows.UIElement]::OpacityProperty) 0 420 }
        $m.HideTimer.Stop(); $m.HideTimer.Start()
    } else { $m.Window.Hide() }
}
# --- Accessoires et effets selon ce qu'il fait ---
# Confettis : une session vient de finir, un quota revient
function New-CompConfetti([int]$n = 12) {
    $c = $script:Comp
    if ($script:CompNoAnim -or $c.Hidden) { return }
    $cols = '#FF8CC8', '#8CEBD7', '#F5E08A', '#B79CFF', '#8CC8FF', '#FFB38A'
    for ($i = 0; $i -lt $n; $i++) {
        $r = New-Object Windows.Shapes.Rectangle; $r.Width = 4; $r.Height = 7; $r.RadiusX = 1; $r.RadiusY = 1; $r.Fill = CBrush $cols[$i % $cols.Count]
        [Windows.Controls.Canvas]::SetLeft($r, $c.BX - 2); [Windows.Controls.Canvas]::SetTop($r, $c.BY - 30)
        $r.RenderTransformOrigin = '0.5,0.5'
        $grp = New-Object Windows.Media.TransformGroup; $rot = New-Object Windows.Media.RotateTransform; $mv = New-Object Windows.Media.TranslateTransform
        $grp.Children.Add($rot); $grp.Children.Add($mv); $r.RenderTransform = $grp
        [void]$c.Fx.Children.Add($r)
        $ang = (Get-Random -Minimum -160 -Maximum -20) * [Math]::PI / 180; $sp = Get-Random -Minimum 35 -Maximum 70
        $ms = Get-Random -Minimum 900 -Maximum 1300
        Start-CompAnim $mv ([Windows.Media.TranslateTransform]::XProperty) ($sp * [Math]::Cos($ang)) $ms 0 -ease (New-CompEase 'cubic' 'EaseOut')
        $ay = New-Object Windows.Media.Animation.DoubleAnimationUsingKeyFrames
        [void]$ay.KeyFrames.Add((New-Object Windows.Media.Animation.EasingDoubleKeyFrame(($sp * [Math]::Sin($ang)), [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($ms * 0.4)), (New-CompEase 'cubic' 'EaseOut'))))
        [void]$ay.KeyFrames.Add((New-Object Windows.Media.Animation.EasingDoubleKeyFrame(($sp * [Math]::Sin($ang) + 45), [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($ms)), (New-CompEase 'cubic' 'EaseIn'))))
        $mv.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, $ay)
        Start-CompAnim $rot ([Windows.Media.RotateTransform]::AngleProperty) (Get-Random -Minimum -540 -Maximum 540) $ms 0
        $ao = New-Object Windows.Media.Animation.DoubleAnimationUsingKeyFrames
        [void]$ao.KeyFrames.Add((New-Object Windows.Media.Animation.LinearDoubleKeyFrame(1, [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($ms * 0.7)))))
        [void]$ao.KeyFrames.Add((New-Object Windows.Media.Animation.LinearDoubleKeyFrame(0, [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($ms)))))
        $r.BeginAnimation([Windows.UIElement]::OpacityProperty, $ao)
    }
    $c.FxTimer.Stop(); $c.FxTimer.Start()
}
# Accessoires visibles selon l'humeur : ordinateur (travaille), ? (attend ta reponse), goutte de
# sueur (inquiet), contour qui s'illumine en tournant (travaille)
function Set-CompProps($c, [string]$mood) {
    $show = @{ PropLaptop = $mood -eq 'busy'; Spinner = $mood -eq 'busy'; PropAsk = $mood -eq 'waiting'; PropSweat = $mood -eq 'worried' }
    foreach ($k in $show.Keys) {
        $el = $c[$k]
        if ($show[$k]) { if ($el.Visibility -ne 'Visible') { $el.Visibility = 'Visible'; Start-CompAnim $el ([Windows.UIElement]::OpacityProperty) 1 260 0 } }
        else { $el.Visibility = 'Collapsed' }
    }
    $c.Think.Visibility = 'Collapsed'
}

# --- Plein ecran (jeu, video, presentation) : il se cache ; ne pas deranger : il se tait ---
if (-not ('CsComp.Fs' -as [type])) {
    Add-Type -Name Fs -Namespace CsComp -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
public struct RECT { public int Left, Top, Right, Bottom; }
'@
}
# Une fenetre d'une autre app couvre tout l'ecran ou se trouve le compagnon ?
function Test-CompFullscreen {
    $c = $script:Comp
    try {
        $h = [CsComp.Fs]::GetForegroundWindow()
        if ($h -eq [IntPtr]::Zero) { return $false }
        $fp = [uint32]0; [void][CsComp.Fs]::GetWindowThreadProcessId($h, [ref]$fp)
        if ($fp -eq $PID) { return $false }
        $sb = New-Object Text.StringBuilder 64; [void][CsComp.Fs]::GetClassName($h, $sb, 64)
        if ($sb.ToString() -in 'Progman', 'WorkerW', 'Shell_TrayWnd', 'Shell_SecondaryTrayWnd') { return $false }
        $r = New-Object CsComp.Fs+RECT
        if (-not [CsComp.Fs]::GetWindowRect($h, [ref]$r)) { return $false }
        $scr = [Windows.Forms.Screen]::FromHandle($h)
        $pt = New-Object Drawing.Point([int](($c.Window.Left + $c.BX) * $c.Scale), [int](($c.Window.Top + $c.BY) * $c.Scale))
        if ($scr.DeviceName -ne [Windows.Forms.Screen]::FromPoint($pt).DeviceName) { return $false }
        $b = $scr.Bounds
        return ($r.Left -le $b.Left -and $r.Top -le $b.Top -and $r.Right -ge $b.Right -and $r.Bottom -ge $b.Bottom)
    } catch { return $false }
}
function Test-CompDnd {
    $u = [string](Get-Setting 'dndUntil' '')
    if (-not $u) { return $false }
    $t = [datetime]::MinValue
    return ([datetime]::TryParse($u, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$t) -and $t -gt (Get-Date))
}
function Set-CompDnd([bool]$on) {
    [void](Sync-State); [void](Get-Setting 'dndUntil' '')
    $script:State.settings.dndUntil = $(if ($on) { (Get-Date).AddHours(1).ToString('o') } else { '' })
    Save-State
    if ($script:Comp) { Update-Companion }
}
# Le compagnon parle a la place des notifications Windows : visible, pas en plein ecran, pas en
# "ne pas deranger", et le reglage le veut
function Test-CompCovers {
    $c = $script:Comp
    return [bool]($c -and -not $c.Hidden -and -not (Test-CompDnd) -and [bool](Get-Setting 'compInsteadOfNotif' $true))
}
function Update-CompVisibility {
    $c = $script:Comp
    if ($script:CompNoAnim -or $c.Drag) { return }
    $full = Test-CompFullscreen
    if ($full -and -not $c.Hidden) {
        $c.Hidden = $true; Close-CompFan; Hide-CompMenu; Hide-CompSay
        $c.Window.Hide()
    } elseif (-not $full -and $c.Hidden) {
        $c.Hidden = $false; $c.Window.Show()
        Start-CompAnim $c.Root ([Windows.UIElement]::OpacityProperty) $(if (Test-CompDnd) { 0.6 } else { 1 }) 300 0
    }
}

# --- Astuces : les premiers temps, il montre de lui-meme ce qu'on peut lui faire ---
$CompTips = 'comp.tip1', 'comp.tip2', 'comp.tip3', 'comp.tip4'
function Invoke-CompTip {
    $c = $script:Comp
    if ($c.Hidden -or $c.FanOpen -or (Test-CompDnd) -or ((Get-Date) - $c.Born).TotalMinutes -lt 3) { return }
    if ($c.LastTip -and ((Get-Date) - $c.LastTip).TotalMinutes -lt 90) { return }
    $seen = @(([string](Get-Setting 'compTips' '')).Split(',') | Where-Object { $_ })
    $next = @($CompTips | Where-Object { $seen -notcontains $_ }) | Select-Object -First 1
    if (-not $next) { return }
    $c.LastTip = Get-Date
    [void](Sync-State); [void](Get-Setting 'compTips' ''); $script:State.settings.compTips = (@($seen) + $next) -join ','; Save-State
    Show-CompSay (T $next) '#F5E08A' 8
}
function New-Companion {
    $w = [Windows.Markup.XamlReader]::Parse((Convert-ThemeXaml $CompanionXaml (Get-CompTheme)))
    $c = Get-CompParts $w
    foreach ($k in @{ Born = Get-Date; Hidden = $false; Tick = 0; LastTip = $null; Side = 'right'; FanOpen = $false; Drag = $null; Scale = 1.0; LastAcc = $null; AccSig = ''; Mood = ''; MoodUntil = [datetime]::MinValue; LastEvent = Get-Date; Sleeping = $false; BX = 0; BY = 0 }.GetEnumerator()) { $c[$k.Key] = $k.Value }
    $w.Left = 0; $w.Top = 0
    $script:Comp = $c
    Set-CompStyle $c ([string](Get-Setting 'companionStyle' 'blob'))
    Set-CompSide 'right'
    $c.MoveHandler = $null
    # Respire et flotte, sans fin
    Start-CompAnim $c.Bob ([Windows.Media.TranslateTransform]::YProperty) -3 1700 3 -Loop -ease (New-CompEase)
    Start-CompAnim $c.Breath ([Windows.Media.ScaleTransform]::ScaleYProperty) 1.035 2300 0.975 -Loop -ease (New-CompEase)
    Start-CompAnim $c.Breath ([Windows.Media.ScaleTransform]::ScaleXProperty) 0.985 2300 1.02 -Loop -ease (New-CompEase)
    # Reflexion : trois points qui sautillent, arc qui tourne
    $i = 0; foreach ($t in $c.T1, $c.T2, $c.T3) {
        $t.RenderTransform = New-Object Windows.Media.TranslateTransform
        Start-CompAnim $t.RenderTransform ([Windows.Media.TranslateTransform]::YProperty) -4 380 2 -Loop -ease (New-CompEase) -delay ($i * 130); $i++
    }
    # Accessoires : lumiere de l'ecran qui vacille (il tape), voyant, goutte qui glisse, ? qui sautille,
    # trait lumineux qui fait le tour de la silhouette
    Start-CompAnim $c.ScreenGlow ([Windows.UIElement]::OpacityProperty) 0.5 260 0.2 -Loop
    Start-CompAnim $c.LaptopLed ([Windows.UIElement]::OpacityProperty) 1 700 0.35 -Loop -ease (New-CompEase)
    Start-CompAnim $c.SweatDrop.RenderTransform ([Windows.Media.TranslateTransform]::YProperty) 7 900 0 -Loop -ease (New-CompEase)
    Start-CompAnim $c.PropAsk.RenderTransform ([Windows.Media.TranslateTransform]::YProperty) -4 420 0 -Loop -ease (New-CompEase)
    if (-not $script:CompNoAnim) {
        $sa = New-Object Windows.Media.Animation.DoubleAnimation(0, -64, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(1300)))
        $sa.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
        [Windows.Media.Animation.Timeline]::SetDesiredFrameRate($sa, 20)
        $c.Spinner.BeginAnimation([Windows.Shapes.Shape]::StrokeDashOffsetProperty, $sa)
    }
    # Souris : survol = eventail ; glisser = le poser ou on veut (aimant pres d'un bord) ; clic = ouvre /
    # ferme l'eventail ; caresse (va-et-vient) = content ; secoue en glissant = tete qui tourne ;
    # clics en rafale = chatouille ; molette = boing ; clic droit = petit menu
    $c.Body.Add_MouseEnter({ if (-not $script:Comp.Drag) { Wake-Comp; if ($script:Comp.Menu.Visibility -ne 'Visible') { Open-CompFan } } })
    $c.Body.Add_MouseLeftButtonDown({ param($s, $e)
        $cc = $script:Comp; $p = [Windows.Forms.Cursor]::Position
        Stop-CompMove
        Hide-CompMenu
        $cc.Drag = @{ X = $p.X; Y = $p.Y; L = $cc.Window.Left; T = $cc.Window.Top; Moved = $false; PX = $p.X; PY = $p.Y; DirX = 0; DirY = 0; Flips = @(); Dizzy = $false }
        [void]$cc.Body.CaptureMouse(); $e.Handled = $true
    })
    $c.Body.Add_MouseMove({
        $cc = $script:Comp; $d = $cc.Drag
        $p = [Windows.Forms.Cursor]::Position
        if (-not $d) { Update-CompPet $p.X; return }
        $dx = ($p.X - $d.X) / $cc.Scale; $dy = ($p.Y - $d.Y) / $cc.Scale
        if (-not $d.Moved -and ([Math]::Abs($dx) + [Math]::Abs($dy)) -gt 5) {
            $d.Moved = $true; Close-CompFan; Hide-CompSay
            Start-CompAnim $cc.Pop ([Windows.Media.ScaleTransform]::ScaleXProperty) 1.12 120; Start-CompAnim $cc.Pop ([Windows.Media.ScaleTransform]::ScaleYProperty) 0.9 120
            Show-CompMagnet
        }
        if ($d.Moved) {
            $cc.Window.Left = $d.L + $dx; $cc.Window.Top = $d.T + $dy
            # Secoue : demi-tours rapides (gauche-droite ou haut-bas) ; il reagit tout de suite
            foreach ($ax in 'X', 'Y') {
                $v = $(if ($ax -eq 'X') { $p.X } else { $p.Y }); $pv = $d["P$ax"]; $dr = $d["Dir$ax"]; $delta = $v - $pv
                if ($dr -eq 0) { if ([Math]::Abs($delta) -gt 40) { $d["Dir$ax"] = [Math]::Sign($delta); $d["P$ax"] = $v } }
                elseif ([Math]::Sign($delta) -eq $dr) { $d["P$ax"] = $v }
                elseif ([Math]::Abs($delta) -gt 40) { $d.Flips += Get-Date; $d["Dir$ax"] = - $dr; $d["P$ax"] = $v }
            }
            $now = Get-Date
            if (-not $d.Dizzy -and @($d.Flips | Where-Object { ($now - $_).TotalSeconds -lt 1.6 }).Count -ge 5) { $d.Dizzy = $true; Invoke-CompReact 'dizzy' (T 'comp.dizzy') '#B79CFF' 4 }
            Update-CompMagnet
        }
    })
    $c.Body.Add_MouseLeftButtonUp({ param($s, $e)
        $cc = $script:Comp; $d = $cc.Drag; $cc.Drag = $null; $cc.Body.ReleaseMouseCapture(); $e.Handled = $true
        if (-not $d) { return }
        if ($d.Moved) {
            foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $cc.Pop $p 1 300 -ease (New-CompEase 'back' 'EaseOut') }
            $pos = Set-CompSnap -Animate
            Hide-CompMagnet -Snapped:($cc.Dock -ne 'free')
            if ($script:CompOnMoved) { & $script:CompOnMoved $pos }
            return
        }
        # Clics en rafale : chatouille (l'eventail ne s'ouvre et ne se ferme pas a chaque clic)
        $now = Get-Date
        $cc.Clicks = @(@($cc.Clicks) + $now | Where-Object { ($now - $_).TotalSeconds -lt 1.4 })
        if ($cc.Clicks.Count -ge 3) { $cc.Clicks = @(); Close-CompFan; Invoke-CompReact 'poke' (T 'comp.poke') '#FFB38A' 3; return }
        if ($cc.FanOpen) { Close-CompFan } else { Open-CompFan }
    })
    $c.Body.Add_MouseRightButtonUp({ param($s, $e) $e.Handled = $true; Show-CompMenu })
    $c.Body.Add_MouseWheel({ param($s, $e) $e.Handled = $true; Invoke-CompBoing })
    # Eventail ferme un instant apres que la souris est partie
    $c.CloseTimer = New-CompTimer 450 { $script:Comp.CloseTimer.Stop(); Close-CompFan; Hide-CompMenu }
    $c.CardTimer = New-CompTimer 140 { $script:Comp.CardTimer.Stop(); $script:Comp.Card.Visibility = 'Collapsed' }
    $c.FxTimer = New-CompTimer 1900 { $script:Comp.FxTimer.Stop(); $script:Comp.Fx.Children.Clear() }
    $c.Clicks = @(); $c.LastPetSay = [datetime]::MinValue; $c.Mag = $null
    $c.ClearTimer = New-CompTimer 200 { $script:Comp.ClearTimer.Stop(); if (-not $script:Comp.FanOpen) { $script:Comp.Fan.Children.Clear() } }
    $w.Add_MouseEnter({ $script:Comp.CloseTimer.Stop() })
    $w.Add_MouseLeave({ $cc = $script:Comp; if ($cc.FanOpen -or $cc.Menu.Visibility -eq 'Visible') { $cc.CloseTimer.Stop(); $cc.CloseTimer.Start() } })
    # Clignement, regard qui suit la souris, bulle qui disparait, humeur
    $c.BlinkTimer = New-CompTimer 3000 { Invoke-CompBlink; $script:Comp.BlinkTimer.Interval = [TimeSpan]::FromMilliseconds((Get-Random -Minimum 2200 -Maximum 6500)) }
    $c.LookTimer = New-CompTimer 100 { if (-not $script:Comp.Hidden) { Update-CompLook } }
    $c.SayTimer = New-CompTimer 5000 { $script:Comp.SayTimer.Stop(); Hide-CompSay }
    $c.MoodTimer = New-CompTimer 1000 { Update-CompMood }
    if (-not $script:CompNoAnim) { foreach ($t in $c.BlinkTimer, $c.LookTimer, $c.MoodTimer) { $t.Start() } }
    $w.Add_SourceInitialized({
        $cc = $script:Comp
        try { $cc.Scale = [Windows.PresentationSource]::FromVisual($cc.Window).CompositionTarget.TransformToDevice.M11 } catch {}
        # Ni bouton dans la barre des taches, ni Alt+Tab, et ne prend jamais le clavier
        try {
            if (-not ('CsComp.Win' -as [type])) { Add-Type -Name Win -Namespace CsComp -MemberDefinition '[DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int i); [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int i, int v);' }
            $h = (New-Object Windows.Interop.WindowInteropHelper($cc.Window)).Handle
            [void][CsComp.Win]::SetWindowLong($h, -20, ([CsComp.Win]::GetWindowLong($h, -20) -bor 0x08000080))
        } catch {}
    })
    # Fenetre fermee (compagnon masque, ou refait pour une autre allure) : ses minuteurs s'arretent
    $c.Timers = @($c.BlinkTimer, $c.LookTimer, $c.MoodTimer, $c.SayTimer, $c.CloseTimer, $c.ClearTimer, $c.FxTimer, $c.CardTimer)
    $c.Window.Add_Closed({ Stop-CompMove })
    return $c
}
function Close-Companion {
    $c = $script:Comp
    if (-not $c) { return }
    foreach ($t in @($c.Timers)) { $t.Stop() }
    Stop-CompMove
    if ($c.Mag) { try { $c.Mag.Window.Close() } catch {} }
    $c.Window.Close(); $script:Comp = $null
}
function Set-CompDock([string]$dock, [double]$dx, [double]$dy) {
    $c = $script:Comp; $c.Dock = $dock; $c.DX = $dx; $c.DY = $dy
    # Le compagnon se place dans sa fenetre du cote du bord : l'eventail et la fiche ont la place vers l'interieur
    $c.BX = $CompW / 2 - $dx * ($CompW / 2 - 46); $c.BY = $CompH / 2 - $dy * ($CompH / 2 - 46)
    [Windows.Controls.Canvas]::SetLeft($c.Body, $c.BX - 32); [Windows.Controls.Canvas]::SetTop($c.Body, $c.BY - 32)
    [Windows.Controls.Canvas]::SetLeft($c.Think, $c.BX - 15); [Windows.Controls.Canvas]::SetTop($c.Think, $(if ($dy -gt 0.5) { $c.BY + 42 } else { $c.BY - 58 }))
}
function Set-CompSide([string]$side) {
    $v = @{ left = @(1, 0); right = @(-1, 0); top = @(0, 1); bottom = @(0, -1) }[$side]
    if (-not $v) { $v = @(-1, 0); $side = 'right' }
    Set-CompDock $side $v[0] $v[1]
}
function Get-CompScreen {
    $c = $script:Comp; $s = $c.Scale
    $pt = New-Object Drawing.Point([int](($c.Window.Left + $c.BX) * $s), [int](($c.Window.Top + $c.BY) * $s))
    $wa = [Windows.Forms.Screen]::FromPoint($pt).WorkingArea
    return @{ L = $wa.Left / $s; T = $wa.Top / $s; R = $wa.Right / $s; B = $wa.Bottom / $s }
}
function Get-CompPosText { $c = $script:Comp; '{0},{1}' -f [int](($c.Window.Left + $c.BX) * $c.Scale), [int](($c.Window.Top + $c.BY) * $c.Scale) }
function Set-CompPos([string]$pos) {
    $c = $script:Comp; $s = $c.Scale
    $pt = $null
    if ($pos -match '^(-?\d+),(-?\d+)$') {
        $p = New-Object Drawing.Point([int]$Matches[1], [int]$Matches[2])
        if (@([Windows.Forms.Screen]::AllScreens | Where-Object { $_.WorkingArea.Contains($p) }).Count) { $pt = $p }   # ecran encore branche
    }
    if (-not $pt) { $wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea; $pt = New-Object Drawing.Point(($wa.Right - 40), ($wa.Top + [int]($wa.Height * 0.35))) }
    $c.Window.Left = $pt.X / $s - $c.BX; $c.Window.Top = $pt.Y / $s - $c.BY
    [void](Set-CompSnap)
}
function Invoke-CompBlink {
    $c = $script:Comp
    if ($c.Hidden -or $c.Sleeping -or $c.EyeL.Visibility -ne 'Visible' -or $c.Mood -eq 'worried') { return }
    if ($script:CompNoAnim) { return }
    # Ferme puis rouvre a l'ouverture de son humeur (mi-clos, grands ouverts...)
    $lvl = $(if ($c.EyeLevel) { [double]$c.EyeLevel } else { 1.0 })
    foreach ($b in $c.BlinkL, $c.BlinkR) {
        $a = New-Object Windows.Media.Animation.DoubleAnimationUsingKeyFrames
        [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.LinearDoubleKeyFrame(0.1, [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds(70)))))
        [void]$a.KeyFrames.Add((New-Object Windows.Media.Animation.EasingDoubleKeyFrame($lvl, [Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds(170)), (New-CompEase 'sine' 'EaseOut'))))
        $b.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $a)
    }
}
# Regard : il ne suit la souris que quand elle s'approche (ou que l'eventail est ouvert). Sinon ses
# yeux montrent ce qu'il fait : il lit (une session travaille), guette (une session attend ta
# reponse), regarde devant lui (repos), ou dort.
function Get-CompGaze([string]$mood, [double]$ms) {
    switch ($mood) {
        'busy' { return @{ X = 2.6 * [Math]::Sin($ms / 650.0); Y = 1.2 + 0.6 * [Math]::Sin($ms / 330.0) } }   # lit des lignes
        'waiting' { $c = $script:Comp; return @{ X = 2.6 * $c.DX; Y = 2.6 * $c.DY - 0.5 } }                     # guette vers l'ecran
        'sleep' { return @{ X = 0; Y = 1.5 } }
        'worried' { return @{ X = 0; Y = -1 } }
        default { return @{ X = 0; Y = 0 } }
    }
}
function Update-CompLook {
    $c = $script:Comp
    if ($c.Drag) { return }
    $p = [Windows.Forms.Cursor]::Position
    $dx = $p.X / $c.Scale - ($c.Window.Left + $c.BX); $dy = $p.Y / $c.Scale - ($c.Window.Top + $c.BY)
    $dist = [Math]::Sqrt($dx * $dx + $dy * $dy)
    if ($c.FanOpen -or $dist -lt 170) {
        $k = $(if ($dist -gt 1) { [Math]::Min(3.2, $dist / 50) / $dist } else { 0 })
        $tx = $dx * $k; $ty = $dy * $k
    } else {
        $g = Get-CompGaze $c.Mood ([Environment]::TickCount)
        $tx = $g.X; $ty = $g.Y
    }
    if (-not $c.LookDirty -and $null -ne $c.LookTo -and [Math]::Abs($tx - $c.LookTo.X) + [Math]::Abs($ty - $c.LookTo.Y) -lt 0.15) { return }
    $c.LookTo = @{ X = $tx; Y = $ty }; $c.LookDirty = $false
    Start-CompAnim $c.Look ([Windows.Media.TranslateTransform]::XProperty) $tx 240 -ease (New-CompEase 'sine' 'EaseOut')
    Start-CompAnim $c.Look ([Windows.Media.TranslateTransform]::YProperty) $ty 240 -ease (New-CompEase 'sine' 'EaseOut')
}
function Wake-Comp {
    $c = $script:Comp; $c.LastEvent = Get-Date
    if ($c.Sleeping) { $c.MoodUntil = [datetime]::MinValue; $c.Mood = ''; Update-CompMood }
}
# Humeur de fond : reflechit (une session travaille), dort (rien depuis 15 min), ou normal.
# Une humeur passagere (content, inquiet) passe avant, jusqu'a sa fin.
function Update-CompMood {
    $c = $script:Comp
    Update-CompVisibility
    if ($c.Hidden) { return }
    $c.Tick++
    $busy = [bool]@(Get-CompSessions | Where-Object { $_.Status -eq 'busy' }).Count
    if ($busy -or $c.FanOpen) { $c.LastEvent = Get-Date }
    if ((Get-Date) -lt $c.MoodUntil) { return }
    $waiting = [bool]@(Get-CompSessions | Where-Object { $_.Status -eq 'waiting' }).Count
    if ($waiting) { $c.LastEvent = Get-Date }
    $mood = $(if ($waiting) { 'waiting' } elseif ($busy) { 'busy' } else { 'idle' })
    if ($mood -eq 'idle' -and ((Get-Date) - $c.LastEvent).TotalMinutes -ge 15) { $mood = 'sleep' }
    Set-CompMood $mood
    if ($mood -eq 'idle' -and -not $c.FanOpen -and -not $c.Drag -and (Get-Random -Maximum 35) -eq 0) { Invoke-CompFidget }
    if ($mood -eq 'sleep' -and $c.Tick % 3 -eq 0) { New-CompFx 1 'z' '#CFC6E0' }
    if ($mood -eq 'idle' -and -not $c.Drag -and (Get-Random -Maximum 20) -eq 0) { Invoke-CompTip }
}
function Set-CompMood([string]$mood) {
    $c = $script:Comp
    if ($c.Mood -eq $mood) { return }
    $c.Mood = $mood; $c.LookDirty = $true
    Set-CompProps $c $mood
    $c.HappyEyes.Visibility = $(if ($mood -eq 'happy') { 'Visible' } else { 'Collapsed' })
    $c.DizzyEyes.Visibility = $(if ($mood -eq 'dizzy') { 'Visible' } else { 'Collapsed' })
    $c.SquintEyes.Visibility = $(if ($mood -eq 'poke') { 'Visible' } else { 'Collapsed' })
    $c.EyeL.Visibility = $(if ($mood -in 'happy', 'dizzy', 'poke') { 'Collapsed' } else { 'Visible' }); $c.EyeR.Visibility = $c.EyeL.Visibility
    $mouth = @{ happy = 'M 26,38 Q 32,46 38,38'; worried = 'M 27,43 Q 32,39 37,43'; sleep = 'M 28,41 L 36,41'; busy = 'M 29,41 Q 32,43 35,41'; waiting = 'M 30,41.5 A 2,2.4 0 1 1 34,41.5 A 2,2.4 0 1 1 30,41.5 Z'; dizzy = 'M 26,42 Q 29,39 32,42 Q 35,45 38,42'; poke = 'M 27,39 Q 32,46 37,39 Z' }[$mood]
    $c.Mouth.Data = [Windows.Media.Geometry]::Parse($(if ($mouth) { $mouth } else { 'M 27,40 Q 32,44.5 37,40' }))
    $c.Sleeping = $mood -eq 'sleep'
    $eye = $(switch ($mood) { 'sleep' { 0.22 } 'worried' { 1.15 } 'waiting' { 1.15 } 'busy' { 0.72 } default { 1 } })   # concentre : yeux mi-clos ; guette : grands ouverts
    $c.EyeLevel = $eye
    foreach ($b in $c.BlinkL, $c.BlinkR) { Start-CompAnim $b ([Windows.Media.ScaleTransform]::ScaleYProperty) $eye 300 }
}
# Reaction passagere : content (saute), inquiet (se tortille), tourne (changement de compte)
function Invoke-CompReact([string]$kind, [string]$text, [string]$color = '#8CEBD7', [int]$seconds = 6) {
    $c = $script:Comp
    if ($c.Hidden -or (Test-CompDnd)) { return }   # plein ecran ou ne pas deranger : il ne bronche pas
    Wake-Comp
    switch ($kind) {
        'happy' {
            Set-CompMood 'happy'; $c.MoodUntil = (Get-Date).AddSeconds(4)
            New-CompConfetti
            Start-CompAnim $c.Jump ([Windows.Media.TranslateTransform]::YProperty) -15 230 0 -repeat 2 -ease (New-CompEase 'cubic' 'EaseOut')
        }
        'worried' {
            Set-CompMood 'worried'; $c.MoodUntil = (Get-Date).AddSeconds(6)
            Start-CompWiggle $c.Rot ([Windows.Media.RotateTransform]::AngleProperty) 9 3 90
        }
        'dizzy' {
            Set-CompMood 'dizzy'; $c.MoodUntil = (Get-Date).AddSeconds(3.5)
            Start-CompWiggle $c.Rot ([Windows.Media.RotateTransform]::AngleProperty) 15 4 230
            New-CompFx 3 ([string][char]0x2605) '#F5E08A'
        }
        'poke' {
            Set-CompMood 'poke'; $c.MoodUntil = (Get-Date).AddSeconds(2.5)
            Start-CompSquash 1.14 0.88 90 420 'back'
            foreach ($b in $c.BlushL, $c.BlushR) { Start-CompAnim $b ([Windows.UIElement]::OpacityProperty) 1 400 0.55 -repeat 1 }
        }
        'spin' {
            if (-not $script:CompNoAnim) {
                $a = New-Object Windows.Media.Animation.DoubleAnimation(0, 360, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(650)))
                $a.EasingFunction = New-CompEase 'cubic' 'EaseInOut'; $a.FillBehavior = 'Stop'
                $c.Rot.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $a)
            }
        }
    }
    if ($text -and -not $c.FanOpen) { Show-CompSay $text $color $seconds }
}
function Show-CompSay([string]$text, [string]$color = '#8CEBD7', [int]$seconds = 6) {
    $c = $script:Comp
    if ($c.Hidden -or (Test-CompDnd)) { return }
    $c.SpeechText.Text = $text; $c.SpeechDot.Fill = AccBrush (Convert-ThemeHex $color)
    $c.SpeechText.InvalidateMeasure(); $c.Speech.InvalidateMeasure(); $c.Speech.UpdateLayout()   # sinon : taille du texte precedent
    $c.Speech.Measure((New-Object Windows.Size([double]::PositiveInfinity, [double]::PositiveInfinity)))
    $sw = $c.Speech.DesiredSize.Width; $sh = $c.Speech.DesiredSize.Height
    if ([Math]::Abs($c.DX) -gt [Math]::Abs($c.DY) + 0.01) {
        $x = $(if ($c.DX -gt 0) { $c.BX + 20 } else { $c.BX - 20 - $sw })
        $y = $c.BY - 40 - $sh
        try { $wa = Get-CompScreen; if ($c.Window.Top + $y -lt $wa.T + 4) { $y = $c.BY + 38 } } catch {}
        $c.Speech.RenderTransformOrigin = $(if ($c.DX -gt 0) { '0,1' } else { '1,1' })
    } else {
        $x = [Math]::Max(6, [Math]::Min($c.BX - $sw / 2, $CompW - $sw - 6))
        try { $wa = Get-CompScreen; $x = [Math]::Max($x, $wa.L - $c.Window.Left + 6); $x = [Math]::Min($x, $wa.R - $c.Window.Left - $sw - 6) } catch {}
        $y = $(if ($c.DY -gt 0) { $c.BY + 42 } else { $c.BY - 42 - $sh })
        $c.Speech.RenderTransformOrigin = $(if ($c.DY -gt 0) { '0.5,0' } else { '0.5,1' })
    }
    [Windows.Controls.Canvas]::SetLeft($c.Speech, $x); [Windows.Controls.Canvas]::SetTop($c.Speech, $y)
    if ($c.Speech.Opacity -lt 0.3) {
        Start-CompAnim $c.Speech ([Windows.UIElement]::OpacityProperty) 1 160 0
        foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $c.Speech.RenderTransform $p 1 320 0.5 -ease (New-CompEase 'back' 'EaseOut') }
    } else { Start-CompAnim $c.Speech ([Windows.UIElement]::OpacityProperty) 1 120 }
    $c.SayTimer.Stop(); $c.SayTimer.Interval = [TimeSpan]::FromSeconds($seconds); if (-not $script:CompNoAnim) { $c.SayTimer.Start() }
}
function Hide-CompSay { $script:Comp.SayTimer.Stop(); Start-CompAnim $script:Comp.Speech ([Windows.UIElement]::OpacityProperty) 0 220 }
# Place des bulles de l'eventail : arc tourne vers l'interieur de l'ecran, decale s'il depasse en
# haut ou en bas. Rend @{ R; Points = @(@{X;Y}) } dans le repere de la fenetre.
function Get-CompFanLayout([int]$n, [double]$waTop, [double]$waBottom, [double]$waLeft = -1e9, [double]$waRight = 1e9) {
    $c = $script:Comp
    $R = 100.0
    do { $step = 2 * [Math]::Asin([Math]::Min(1.0, 32.0 / $R)) * 180 / [Math]::PI; if (($n - 1) * $step -le 150) { break }; $R += 8 } while ($R -lt 220)
    $base = [Math]::Atan2($c.DY, $c.DX) * 180 / [Math]::PI
    $mid = ($n - 1) / 2
    $at = { param($i, $s) $a = ($base + ($i - $mid) * $step + $s) * [Math]::PI / 180; @{ X = $c.BX + $R * [Math]::Cos($a); Y = $c.BY + $R * [Math]::Sin($a) } }
    $shift = 0
    foreach ($s in 0, 10, -10, 20, -20, 30, -30, 40, -40, 50, -50, 60, -60, 70, -70, 80, -80, 90, -90) {
        $ok = $true
        for ($i = 0; $i -lt $n; $i++) {
            $pt = & $at $i $s; $x = $c.Window.Left + $pt.X; $y = $c.Window.Top + $pt.Y
            if ($y -lt $waTop + 30 -or $y -gt $waBottom - 30 -or $x -lt $waLeft + 30 -or $x -gt $waRight - 30) { $ok = $false; break }
        }
        if ($ok) { $shift = $s; break }
    }
    $pts = @(for ($i = 0; $i -lt $n; $i++) { & $at $i $shift })
    # Ordre de lecture : de haut en bas le long d'un bord vertical, de gauche a droite sinon
    $vert = [Math]::Abs($c.DX) -ge [Math]::Abs($c.DY)
    if (($vert -and $pts[0].Y -gt $pts[-1].Y) -or (-not $vert -and $pts[0].X -gt $pts[-1].X)) { [array]::Reverse($pts) }
    return @{ R = $R; Points = $pts }
}
function Open-CompFan {
    $c = $script:Comp
    if ($c.FanOpen) { return }
    $c.FanOpen = $true; $c.CloseTimer.Stop(); $c.ClearTimer.Stop()
    $c.Fan.Children.Clear(); $c.Card.Visibility = 'Collapsed'
    Hide-CompSay
    $entries = @(@($script:State.accounts) | ForEach-Object { [pscustomobject]@{ Kind = 'acc'; Acc = $_ } }) + @([pscustomobject]@{ Kind = 'app'; Acc = $null })
    $n = $entries.Count; $size = 52
    $waT = -1e9; $waB = 1e9; $waL = -1e9; $waR = 1e9
    try { $wa = Get-CompScreen; $waT = $wa.T; $waB = $wa.B; $waL = $wa.L; $waR = $wa.R } catch {}
    $lay = Get-CompFanLayout $n $waT $waB $waL $waR
    $R = $lay.R
    # Bord interieur de l'eventail : la fiche d'un compte se place au-dela, sans cacher les autres
    $xs = @($lay.Points | ForEach-Object { $_.X }) | Measure-Object -Minimum -Maximum
    $ys = @($lay.Points | ForEach-Object { $_.Y }) | Measure-Object -Minimum -Maximum
    $c.Fan4 = @{ X0 = $xs.Minimum; X1 = $xs.Maximum; Y0 = $ys.Minimum; Y1 = $ys.Maximum }
    $c.HitPad.Width = 2 * ($R + 46); $c.HitPad.Height = $c.HitPad.Width
    [Windows.Controls.Canvas]::SetLeft($c.HitPad, $c.BX - $R - 46); [Windows.Controls.Canvas]::SetTop($c.HitPad, $c.BY - $R - 46)
    $c.HitPad.Visibility = 'Visible'
    for ($i = 0; $i -lt $n; $i++) {
        $x = $lay.Points[$i].X; $y = $lay.Points[$i].Y
        $it = New-CompItem $entries[$i] $size
        $it.Tag = [pscustomobject]@{ Entry = $entries[$i]; X = $x; Y = $y }
        [Windows.Controls.Canvas]::SetLeft($it, $x - $size / 2); [Windows.Controls.Canvas]::SetTop($it, $y - $size / 2)
        $grp = New-Object Windows.Media.TransformGroup
        $sc = New-Object Windows.Media.ScaleTransform; $mv = New-Object Windows.Media.TranslateTransform
        $grp.Children.Add($sc); $grp.Children.Add($mv); $it.RenderTransform = $grp
        $it.Opacity = 0
        $d = $i * 40
        Start-CompAnim $it ([Windows.UIElement]::OpacityProperty) 1 160 0 -delay $d
        foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $sc $p 1 300 0.3 -delay $d -ease (New-CompEase 'back' 'EaseOut') }
        Start-CompAnim $mv ([Windows.Media.TranslateTransform]::XProperty) 0 300 ($c.BX - $x) -delay $d -ease (New-CompEase 'back' 'EaseOut')
        Start-CompAnim $mv ([Windows.Media.TranslateTransform]::YProperty) 0 300 ($c.BY - $y) -delay $d -ease (New-CompEase 'back' 'EaseOut')
        $it.Add_MouseEnter({ param($s, $e)
            $sc2 = $s.RenderTransform.Children[0]
            foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $sc2 $p 1.12 140 -ease (New-CompEase 'back' 'EaseOut') }
            $script:Comp.CardTimer.Stop()
            try { Show-CompCard $s.Tag.Entry $s.Tag.X $s.Tag.Y } catch { Write-Log "Compagnon : $_" }
        })
        $it.Add_MouseLeave({ param($s, $e)
            $sc2 = $s.RenderTransform.Children[0]
            foreach ($p in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-CompAnim $sc2 $p 1 160 }
            $script:Comp.CardTimer.Stop(); $script:Comp.CardTimer.Start()
        })
        $it.Add_MouseLeftButtonUp({ param($s, $e)
            $e.Handled = $true
            $entry = $s.Tag.Entry
            Close-CompFan
            if ($script:CompOnPick) { & $script:CompOnPick $entry }
        })
        [void]$c.Fan.Children.Add($it)
    }
}
function Close-CompFan {
    $c = $script:Comp
    if (-not $c.FanOpen) { return }
    $c.FanOpen = $false; $c.CloseTimer.Stop()
    $c.Card.Visibility = 'Collapsed'; $c.HitPad.Visibility = 'Collapsed'
    if ($script:CompNoAnim) { $c.Fan.Children.Clear(); return }
    foreach ($it in @($c.Fan.Children)) {
        $it.IsHitTestVisible = $false
        Start-CompAnim $it ([Windows.UIElement]::OpacityProperty) 0 150
        $mv = $it.RenderTransform.Children[1]
        Start-CompAnim $mv ([Windows.Media.TranslateTransform]::XProperty) ($c.BX - $it.Tag.X) 170 -ease (New-CompEase 'cubic' 'EaseIn')
        Start-CompAnim $mv ([Windows.Media.TranslateTransform]::YProperty) ($c.BY - $it.Tag.Y) 170 -ease (New-CompEase 'cubic' 'EaseIn')
    }
    $c.ClearTimer.Stop(); $c.ClearTimer.Start()
}
function Add-CompText($panel, [string]$text, [double]$size, [string]$color, [switch]$Bold, [string]$margin = '0') {
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = $size; $t.Foreground = CBrush $color
    $t.TextTrimming = 'CharacterEllipsis'; $t.TextWrapping = 'NoWrap'; $t.Margin = $margin
    if ($Bold) { $t.FontWeight = 'SemiBold' }
    [void]$panel.Children.Add($t); return $t
}
# Jauge double : anneau exterieur = fenetre de 5 h, interieur = semaine ; au centre, le 5 h
function New-CompGauge($q) {
    $sz = 76.0; $cv = New-Object Windows.Controls.Canvas; $cv.Width = $sz; $cv.Height = $sz
    $m = $sz / 2
    [void]$cv.Children.Add((New-CompTrack $m $m 33 6.5))
    [void]$cv.Children.Add((New-CompTrack $m $m 24 4.5))
    $fh = $(if ($q) { $q.FiveHour } else { $null }); $wk = $(if ($q) { $q.Week } else { $null })
    if ($null -ne $fh) { $a = New-CompArc $m $m 33 ([Math]::Max(2, $fh)) (Get-PctColor $fh) 6.5; if ($a) { [void]$cv.Children.Add($a) } }
    elseif ($q -and $q.FiveHourBack) { [void]$cv.Children.Add((New-CompArc $m $m 33 100 '#8CEBD7' 6.5)) }
    if ($null -ne $wk) { $a = New-CompArc $m $m 24 ([Math]::Max(2, $wk)) (Get-PctColor $wk) 4.5; if ($a) { $a.Opacity = 0.8; [void]$cv.Children.Add($a) } }
    $sp = New-Object Windows.Controls.StackPanel; $sp.Width = $sz
    [Windows.Controls.Canvas]::SetTop($sp, $m - 14)
    $big = New-Object Windows.Controls.TextBlock; $big.HorizontalAlignment = 'Center'; $big.FontSize = 16; $big.FontWeight = 'Bold'
    if ($null -ne $fh) { $big.Text = "$fh"; $big.Foreground = CBrush (Get-PctColor $fh) }
    elseif ($q -and $q.FiveHourBack) { $big.Text = [string][char]0x2713; $big.Foreground = CBrush '#8CEBD7' }
    else { $big.Text = '?'; $big.Foreground = CBrush '#9890AE' }
    $small = New-Object Windows.Controls.TextBlock; $small.HorizontalAlignment = 'Center'; $small.FontSize = 9; $small.Margin = '0,-4,0,0'
    $small.Text = $(if ($null -ne $fh) { '% ' + (T 'quota.fh') } else { T 'quota.fh' }); $small.Foreground = CBrush '#9C93AE'
    [void]$sp.Children.Add($big); [void]$sp.Children.Add($small)
    [void]$cv.Children.Add($sp)
    return $cv
}
# Ligne de la fiche : pastille de la couleur de l'anneau, nom, pourcentage, heure de remise a zero
function Add-CompQuotaLine($panel, [string]$label, $pct, [string]$when, [string]$margin = '0,6,0,0') {
    $tb = New-Object Windows.Controls.TextBlock; $tb.FontSize = 11.5; $tb.Margin = $margin; $tb.TextTrimming = 'CharacterEllipsis'
    $col = $(if ($null -ne $pct) { Get-PctColor $pct } else { '#9890AE' })
    $r0 = New-Object Windows.Documents.Run(([string][char]0x25CF + ' ')); $r0.Foreground = CBrush $col; $r0.FontSize = 9
    $r1 = New-Object Windows.Documents.Run("$label "); $r1.Foreground = CBrush '#9C93AE'
    $tb.Inlines.Add($r0); $tb.Inlines.Add($r1)
    if ($null -ne $pct) { $r2 = New-Object Windows.Documents.Run((T 'quota.pct' $pct)); $r2.Foreground = CBrush $col; $r2.FontWeight = 'SemiBold'; $tb.Inlines.Add($r2) }
    if ($when) { $r3 = New-Object Windows.Documents.Run("  $([char]0x2192) $when"); $r3.Foreground = CBrush '#CFC6E0'; $tb.Inlines.Add($r3) }
    [void]$panel.Children.Add($tb)
}
function Show-CompCard($entry, [double]$x, [double]$y) {
    $c = $script:Comp; $p = $c.CardBody; $p.Children.Clear()
    $ci = [Globalization.CultureInfo]::GetCultureInfo($script:Lang)
    if ($entry.Kind -eq 'app') {
        [void](Add-CompText $p 'Claude Switch' 13.5 '#F2EEF8' -Bold)
        [void](Add-CompText $p (T 'comp.open') 11.5 '#9C93AE' -margin '0,2,0,0')
    } else {
        $acc = $entry.Acc; $active = $acc.id -eq $script:State.desktopActive
        $q = $null; try { $q = Get-AccountQuota $acc } catch {}
        $top = New-Object Windows.Controls.Grid
        foreach ($wd in 86, 0) { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $(if ($wd) { [Windows.GridLength]::new($wd) } else { [Windows.GridLength]::new(1, 'Star') }); $top.ColumnDefinitions.Add($cd) }
        $gauge = New-CompGauge $q; $gauge.VerticalAlignment = 'Center'; $gauge.HorizontalAlignment = 'Left'
        [void]$top.Children.Add($gauge)
        $info = New-Object Windows.Controls.StackPanel; $info.VerticalAlignment = 'Center'
        [Windows.Controls.Grid]::SetColumn($info, 1)
        $hd = New-Object Windows.Controls.DockPanel
        if ($active) {
            $tag = New-Object Windows.Controls.Border; $tag.Background = CBrush '#FF8CC8'; $tag.CornerRadius = 7; $tag.Padding = '6,1'; $tag.Margin = '6,0,0,0'; $tag.VerticalAlignment = 'Center'
            $tt = New-Object Windows.Controls.TextBlock; $tt.Text = T 'card.active'; $tt.FontSize = 9; $tt.FontWeight = 'Bold'; $tt.Foreground = CBrush '#1A1622'; $tag.Child = $tt
            [Windows.Controls.DockPanel]::SetDock($tag, 'Right'); [void]$hd.Children.Add($tag)
        }
        $nm = New-Object Windows.Controls.TextBlock; $nm.Text = $acc.name; $nm.FontSize = 13.5; $nm.FontWeight = 'SemiBold'; $nm.Foreground = CBrush '#F2EEF8'; $nm.TextTrimming = 'CharacterEllipsis'
        [void]$hd.Children.Add($nm); [void]$info.Children.Add($hd)
        if ($acc.email) { [void](Add-CompText $info ([string]$acc.email) 10.5 '#9890AE') }
        if ($q) {
            if ($q.FiveHourBack) { [void](Add-CompText $info ((T 'quota.back' (T 'quota.fh') $q.FiveHourBack.ToString('t', $ci))) 11.5 '#8CEBD7' -Bold -margin '0,6,0,0') }
            elseif ($null -ne $q.FiveHour) {
                Add-CompQuotaLine $info (T 'quota.fh') $q.FiveHour $(if ($q.FiveHourReset) { $(if ($q.FiveHourEstimated) { '~' } else { '' }) + $q.FiveHourReset.ToString('t', $ci) } else { '' })
                if ($q.FiveHourFull) { [void](Add-CompText $info (T 'quota.full' $q.FiveHourFull.ToString('t', $ci)) 11 '#FFB38A' -Bold -margin '0,2,0,0') }
            }
            if ($q.WeekBack) { [void](Add-CompText $info ((T 'quota.back' (T 'quota.week') $q.WeekBack.ToString('t', $ci))) 11.5 '#8CEBD7' -Bold -margin '0,3,0,0') }
            elseif ($null -ne $q.Week) { Add-CompQuotaLine $info (T 'quota.week') $q.Week $(if ($q.WeekReset) { $q.WeekReset.ToString('ddd HH:mm', $ci) } else { '' }) '0,3,0,0' }
            [void](Add-CompText $info (T 'quota.ago' (Format-Ago $q.At)) 10.5 '#9890AE' -margin '0,4,0,0')
        } else { [void](Add-CompText $info (T 'comp.noquota') 11 '#9890AE' -margin '0,6,0,0') }
        [void]$top.Children.Add($info)
        [void]$p.Children.Add($top)
        $ss = @(Get-CompAccSessions $acc.id | Select-Object -First 3)
        if ($ss.Count) {
            $sep = New-Object Windows.Controls.Border; $sep.Height = 1; $sep.Background = CBrush '#3F3754'; $sep.Margin = '0,9,0,6'; [void]$p.Children.Add($sep)
            foreach ($s in $ss) {
                $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; $row.Margin = '0,2,0,0'
                $bd = New-CompStateBadge $s.Status 15; $bd.Margin = '0,0,7,0'; [void]$row.Children.Add($bd)
                $tb = New-Object Windows.Controls.TextBlock; $tb.FontSize = 11.5; $tb.TextTrimming = 'CharacterEllipsis'; $tb.MaxWidth = 210; $tb.VerticalAlignment = 'Center'
                $r1 = New-Object Windows.Documents.Run((T "status.$($s.Status)")); $r1.Foreground = CBrush $CompColors[$s.Status]; $r1.FontWeight = 'SemiBold'
                $r2 = New-Object Windows.Documents.Run(" · $($s.Name)"); $r2.Foreground = CBrush '#CFC6E0'
                $tb.Inlines.Add($r1); $tb.Inlines.Add($r2); [void]$row.Children.Add($tb)
                [void]$p.Children.Add($row)
            }
        }
    }
    # Visible (transparente) avant de mesurer : une fiche repliee mesure 0 de haut
    $wasShown = $c.Card.Visibility -eq 'Visible'
    if (-not $wasShown) { $c.Card.Opacity = 0 }; $c.Card.Visibility = 'Visible'
    $c.CardBody.InvalidateMeasure(); $c.Card.InvalidateMeasure(); $c.Card.UpdateLayout()
    $c.Card.Measure((New-Object Windows.Size(262, [double]::PositiveInfinity)))
    $h = $c.Card.DesiredSize.Height
    $f = $(if ($c.Fan4) { $c.Fan4 } else { @{ X0 = $x; X1 = $x; Y0 = $y; Y1 = $y } })
    $minX = 6.0; $maxX = [double]$CompW - 268; $minY = 6.0; $maxY = [double]$CompH - $h - 6
    try {
        $wa = Get-CompScreen
        $minX = [Math]::Max($minX, $wa.L - $c.Window.Left + 6); $maxX = [Math]::Min($maxX, $wa.R - $c.Window.Left - 268)
        $minY = [Math]::Max($minY, $wa.T - $c.Window.Top + 6); $maxY = [Math]::Min($maxY, $wa.B - $c.Window.Top - $h - 6)
    } catch {}
    if ([Math]::Abs($c.DX) -gt [Math]::Abs($c.DY) + 0.01) {
        $cx = $(if ($c.DX -gt 0) { $f.X1 + 26 + 12 } else { $f.X0 - 26 - 12 - 262 })
        $cy = [Math]::Max($minY, [Math]::Min($y - $h / 2, $maxY))
    } else {
        $cy = $(if ($c.DY -gt 0) { $f.Y1 + 26 + 12 } else { $f.Y0 - 26 - 12 - $h })
        $cx = [Math]::Max($minX, [Math]::Min($x - 131, $maxX))
    }
    [Windows.Controls.Canvas]::SetLeft($c.Card, $cx); [Windows.Controls.Canvas]::SetTop($c.Card, $cy)
    $c.Card.Visibility = 'Visible'
    Start-CompAnim $c.Card ([Windows.UIElement]::OpacityProperty) 1 130 $(if ($wasShown) { $null } else { 0 })
}
# Etat a jour : couleur et image du compte actif, pastille des sessions ; bascule = il tourne et le dit
function Update-Companion {
    $c = $script:Comp
    $acc = Get-Acc $script:State.desktopActive
    $col = $(if ($acc) { [string]$acc.color } else { Convert-ThemeHex '#FF8CC8' })
    $sig = "$($script:State.desktopActive)|$col|$($acc.avatar)|$($acc.name)"
    if ($sig -ne $c.AccSig) {
        $c.AccSig = $sig
        Set-CompColor $c $col
        $img = $(if ($acc) { Get-CompAvatarBrush $acc } else { $null })
        $c.Badge.Fill = $(if ($img) { $img } else { AccBrush $col })
        $c.BadgeText.Text = $(if ($acc -and -not $img) { $acc.name.Substring(0, 1).ToUpper() } else { '' })
        $c.Badge.Visibility = $(if ($acc) { 'Visible' } else { 'Collapsed' }); $c.BadgeText.Visibility = $c.Badge.Visibility
        if ($c.LastAcc -and $acc -and $c.LastAcc -ne $acc.id) { Invoke-CompReact 'spin' (T 'comp.switched' $acc.name) $col 4 }
        $c.LastAcc = $(if ($acc) { $acc.id } else { $null })
    }
    $all = Get-CompSessions
    $dot = $null
    foreach ($st in 'waiting', 'done', 'busy') { if (@($all | Where-Object { $_.Status -eq $st }).Count) { $dot = $CompColors[$st]; break } }
    $c.Dot.Visibility = $(if ($dot) { 'Visible' } else { 'Collapsed' })
    if ($dot) { $c.Dot.Fill = CBrush $dot }
    # Ne pas deranger : plus discret
    if (-not $c.Hidden) { $c.Root.BeginAnimation([Windows.UIElement]::OpacityProperty, $null); $c.Root.Opacity = $(if (Test-CompDnd) { 0.6 } else { 1 }) }
    Update-CompMood
}

# ---------------------------------------------------------------------
#  Panneau de l'icone pres de l'horloge (clic gauche ou droit) : les comptes avec leur anneau de
#  quota et l'etat de leurs sessions, les terminaux en cours, quelques actions. Se ferme des qu'on
#  clique ailleurs, avec Echap, ou peu apres que la souris est partie. Ses gestes passent par
#  $script:PanelOnPick (@{ Kind = 'acc' | 'session' | 'open' | 'bubble' | 'hide'; Id }).
# ---------------------------------------------------------------------
$TrayPanelXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="{x:Null}" Topmost="True"
        ShowInTaskbar="False" ResizeMode="NoResize" SizeToContent="WidthAndHeight"
        FontFamily="Segoe UI" Title="Claude Switch">
  <Border Margin="14" Width="304" Background="#FA16131D" BorderBrush="#3F3754" BorderThickness="1" CornerRadius="16" Padding="8,10,8,8">
    <Border.Effect><DropShadowEffect BlurRadius="20" ShadowDepth="3" Opacity="0.55" Color="#000000"/></Border.Effect>
    <StackPanel x:Name="P"/>
  </Border>
</Window>
'@
function Add-PanelRow($panel, $content, $pick, [string]$padding = '8,6') {
    $b = New-Object Windows.Controls.Border; $b.CornerRadius = 10; $b.Padding = $padding; $b.Margin = '0,1'; $b.Cursor = 'Hand'
    $b.Background = [Windows.Media.Brushes]::Transparent; $b.Child = $content; $b.Tag = $pick
    $b.Add_MouseEnter({ param($s, $e) $s.Background = CBrush '#2A2438' })
    $b.Add_MouseLeave({ param($s, $e) $s.Background = [Windows.Media.Brushes]::Transparent })
    $b.Add_MouseLeftButtonUp({ param($s, $e) $e.Handled = $true; if ($script:PanelOnPick) { & $script:PanelOnPick $s.Tag } })
    [void]$panel.Children.Add($b)
    return $b
}
function Add-PanelHeader($panel, [string]$text) {
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = 11; $t.FontWeight = 'SemiBold'; $t.Foreground = CBrush '#FF8CC8'; $t.Margin = '8,8,0,3'
    [void]$panel.Children.Add($t)
}
# Quota en une ligne : "5 h 47 %  ·  semaine 19 %" (couleur selon le remplissage)
function New-PanelQuota($q) {
    $tb = New-Object Windows.Controls.TextBlock; $tb.FontSize = 11.5; $tb.TextTrimming = 'CharacterEllipsis'; $tb.Margin = '0,1,0,0'
    $ci = [Globalization.CultureInfo]::GetCultureInfo($script:Lang)
    $add = { param($text, $color, [switch]$Bold) $r = New-Object Windows.Documents.Run($text); $r.Foreground = CBrush $color; if ($Bold) { $r.FontWeight = 'SemiBold' }; $tb.Inlines.Add($r) }
    if (-not $q) { & $add (T 'comp.noquota') '#9890AE'; return $tb }
    $parts = 0
    if ($q.FiveHourBack) { & $add (T 'quota.back' (T 'quota.fh') $q.FiveHourBack.ToString('t', $ci)) '#8CEBD7' -Bold; $parts++ }
    elseif ($null -ne $q.FiveHour) { & $add ((T 'quota.fh') + ' ') '#9C93AE'; & $add (T 'quota.pct' $q.FiveHour) (Get-PctColor $q.FiveHour) -Bold; $parts++ }
    if ($null -ne $q.Week -and -not $q.WeekBack) {
        if ($parts) { & $add '  ·  ' '#5E5672' }
        & $add ((T 'quota.week') + ' ') '#9C93AE'; & $add (T 'quota.pct' $q.Week) (Get-PctColor $q.Week) -Bold
    }
    return $tb
}
function New-TrayPanel([bool]$switching = $false) {
    $w = [Windows.Markup.XamlReader]::Parse((Convert-ThemeXaml $TrayPanelXaml (Get-CompTheme)))
    $p = $w.FindName('P')
    $hd = New-Object Windows.Controls.TextBlock; $hd.Text = 'Claude Switch'; $hd.FontSize = 13; $hd.FontWeight = 'SemiBold'; $hd.Foreground = CBrush '#F2EEF8'; $hd.Margin = '8,0,0,4'
    [void]$p.Children.Add($hd)
    foreach ($a in @($script:State.accounts)) {
        $active = $a.id -eq $script:State.desktopActive
        $g = New-Object Windows.Controls.Grid
        foreach ($wd in 50, 0) { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $(if ($wd) { [Windows.GridLength]::new($wd) } else { [Windows.GridLength]::new(1, 'Star') }); $g.ColumnDefinitions.Add($cd) }
        $av = New-CompItem ([pscustomobject]@{ Kind = 'acc'; Acc = $a }) 42
        $av.Cursor = $null; $av.HorizontalAlignment = 'Left'; $av.VerticalAlignment = 'Center'
        [void]$g.Children.Add($av)
        $info = New-Object Windows.Controls.StackPanel; $info.VerticalAlignment = 'Center'; [Windows.Controls.Grid]::SetColumn($info, 1)
        $top = New-Object Windows.Controls.DockPanel
        if ($active) {
            $tag = New-Object Windows.Controls.Border; $tag.Background = CBrush '#FF8CC8'; $tag.CornerRadius = 7; $tag.Padding = '6,1'; $tag.Margin = '6,0,0,0'; $tag.VerticalAlignment = 'Center'
            $tt = New-Object Windows.Controls.TextBlock; $tt.Text = T 'card.active'; $tt.FontSize = 9; $tt.FontWeight = 'Bold'; $tt.Foreground = CBrush '#1A1622'; $tag.Child = $tt
            [Windows.Controls.DockPanel]::SetDock($tag, 'Right'); [void]$top.Children.Add($tag)
        }
        $nm = New-Object Windows.Controls.TextBlock; $nm.Text = $a.name; $nm.FontSize = 13; $nm.FontWeight = 'SemiBold'; $nm.Foreground = CBrush '#F2EEF8'; $nm.TextTrimming = 'CharacterEllipsis'
        [void]$top.Children.Add($nm); [void]$info.Children.Add($top)
        $q = $null; try { $q = Get-AccountQuota $a } catch {}
        [void]$info.Children.Add((New-PanelQuota $q))
        $ss = @(Get-CompAccSessions $a.id)
        if ($ss.Count) {
            $tb = New-Object Windows.Controls.TextBlock; $tb.FontSize = 11; $tb.TextTrimming = 'CharacterEllipsis'; $tb.Margin = '0,1,0,0'
            $r1 = New-Object Windows.Documents.Run((T "status.$($ss[0].Status)")); $r1.Foreground = CBrush $CompColors[$ss[0].Status]; $r1.FontWeight = 'SemiBold'
            $r2 = New-Object Windows.Documents.Run(" · $($ss[0].Name)" + $(if ($ss.Count -gt 1) { "  +$($ss.Count - 1)" } else { '' })); $r2.Foreground = CBrush '#CFC6E0'
            $tb.Inlines.Add($r1); $tb.Inlines.Add($r2); [void]$info.Children.Add($tb)
        }
        [void]$g.Children.Add($info)
        $row = Add-PanelRow $p $g @{ Kind = 'acc'; Id = $a.id }
        if ($switching) { $row.IsEnabled = $false; $row.Opacity = 0.5 }
    }
    if (-not @($script:State.accounts).Count) {
        $e0 = New-Object Windows.Controls.TextBlock; $e0.Text = T 'tray.noaccounts'; $e0.Foreground = CBrush '#9C93AE'; $e0.Margin = '8,4'; [void]$p.Children.Add($e0)
    }
    # Terminaux en cours, en attente ou qui viennent de finir : clic = sa fenetre devant
    $ts = @(foreach ($a in @($script:State.accounts)) { foreach ($s in @(Get-CardSessions @($script:CompSess[$a.id] | Where-Object { $_ -and -not $_.Desktop }))) { [pscustomobject]@{ Acc = $a; S = $s } } }) | Select-Object -First 6
    if (@($ts).Count) {
        Add-PanelHeader $p (T 'tray.sessions')
        foreach ($x in @($ts)) {
            $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
            $bd = New-CompStateBadge $x.S.Status 15; $bd.Margin = '2,0,9,0'; [void]$sp.Children.Add($bd)
            $tb = New-Object Windows.Controls.TextBlock; $tb.FontSize = 12; $tb.VerticalAlignment = 'Center'; $tb.TextTrimming = 'CharacterEllipsis'; $tb.MaxWidth = 240
            $r1 = New-Object Windows.Documents.Run([string]$x.S.Name); $r1.Foreground = CBrush '#F2EEF8'
            $r2 = New-Object Windows.Documents.Run("  $((T "status.$($x.S.Status)")) · $($x.Acc.name)"); $r2.Foreground = CBrush '#9C93AE'; $r2.FontSize = 11
            $tb.Inlines.Add($r1); $tb.Inlines.Add($r2); [void]$sp.Children.Add($tb)
            [void](Add-PanelRow $p $sp @{ Kind = 'session'; Id = [int]$x.S.Pid } '8,5')
        }
    }
    $sep = New-Object Windows.Controls.Border; $sep.Height = 1; $sep.Background = CBrush '#332C42'; $sep.Margin = '6,8,6,4'; [void]$p.Children.Add($sep)
    $acts = @(
        @('open', [char]0xE8A7, (T 'tray.open')),
        @('bubble', [char]0xE76E, $(if (Get-Setting 'bubble' $false) { T 'tray.bubble.hide' } else { T 'tray.bubble.show' })),
        @('dnd', [char]0xE708, $(if (Test-CompDnd) { T 'comp.dnd.off' } else { T 'comp.dnd.on' })),
        @('hide', [char]0xE711, (T 'tray.hide')))
    foreach ($ac in $acts) {
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
        $gl = New-Object Windows.Controls.TextBlock; $gl.Text = [string]$ac[1]; $gl.FontFamily = 'Segoe MDL2 Assets'; $gl.FontSize = 12; $gl.Width = 22; $gl.Margin = '2,1,6,0'; $gl.Foreground = CBrush '#FF8CC8'
        $tx = New-Object Windows.Controls.TextBlock; $tx.Text = $ac[2]; $tx.FontSize = 12.5; $tx.Foreground = CBrush '#CFC6E0'
        [void]$sp.Children.Add($gl); [void]$sp.Children.Add($tx)
        [void](Add-PanelRow $p $sp @{ Kind = $ac[0] } '8,5')
    }
    return $w
}

# Clic sur une notification : ramener la fenetre de la session, puis s'arreter
if ($Focus) {
    if ($Focus -match 'focus/(\d+)') {
        try { [void](Show-SessionWindow ([int]$Matches[1])) } catch { Write-Log "Fenetre de la session : $_" }
        exit
    }
}

if ($LoadOnly) { return }

# ---------------------------------------------------------------------
#  Mode sans fenetre (-Next / -Account)
# ---------------------------------------------------------------------
function Show-Toast([string]$msg, [int]$sec = 2) {
    (New-Object -ComObject WScript.Shell).Popup($msg, $sec, 'Claude Switch', 64) | Out-Null
}

if ($Next -or $Account) {
    $accs = @($script:State.accounts)
    if ($accs.Count -lt 2) { Show-Toast (T 'cli.needaccounts') 4; exit }
    if ($Account) {
        $t = $accs | Where-Object { $_.name -eq $Account -or $_.email -eq $Account } | Select-Object -First 1
        if (-not $t) { Show-Toast (T 'cli.notfound' $Account) 4; exit }
    } else {
        $ids = @($accs | ForEach-Object { $_.id })
        $t = $accs[([array]::IndexOf($ids, $script:State.desktopActive) + 1) % $accs.Count]
    }
    try {
        Invoke-Switch $t { param($m) }
        if ($script:SwitchWarning) { Show-Toast ((T 'sw.toast' $t.name) + "`n`n" + (T 'sw.attention' $script:SwitchWarning)) 10 }
        else { Show-Toast ((T 'sw.toast' $t.name) + $(if ($script:SwitchNote) { "`n$($script:SwitchNote)" } else { '' })) $(if ($script:SwitchNote) { 4 } else { 2 }) }
    }
    catch { Write-Log "ERREUR : $_"; Show-Toast (T 'sw.fail' $_.Exception.Message) 8 }
    exit
}

# ---------------------------------------------------------------------
#  Icone pres de l'horloge (zone de notification)
#  Un processus "-Tray" lance a l'ouverture de session (dossier Demarrage).
# ---------------------------------------------------------------------
$TrayLink     = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Switch (icône).lnk'
$TrayQuitName = 'Local\ClaudeSwitchTrayQuit'

function Get-TraySetting { [bool](Get-Setting 'tray' $true) }


function Start-AppProcess([string]$extra) {
    Start-Process -FilePath $PsExe -WindowStyle Hidden -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $AppDir 'ClaudeSwitch.ps1')`" $extra"
}

function Test-TrayRunning {
    $m = $null
    if ([Threading.Mutex]::TryOpenExisting('Local\ClaudeSwitchTray', [ref]$m)) { $m.Dispose(); return $true }
    return $false
}

# Demande a l'icone en cours de se fermer (elle verifie chaque seconde)
function Stop-Tray {
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting($TrayQuitName, [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() }
}

function Set-TrayEnabled([bool]$on) {
    if ($on) {
        $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($TrayLink)
        $lnk.TargetPath       = $PsExe
        $lnk.Arguments        = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $AppDir 'ClaudeSwitch.ps1')`" -Tray"
        $lnk.WorkingDirectory = $AppDir
        $lnk.IconLocation     = "$(Join-Path $AppDir 'ClaudeSwitch.ico'),0"
        $lnk.WindowStyle      = 7
        $lnk.Save()
        if (-not (Test-TrayRunning)) { Start-AppProcess '-Tray' }
    } else {
        if (Test-Path $TrayLink) { Remove-Item $TrayLink -Force }
        Stop-Tray
    }
}

# Petite pastille ronde (image ou couleur + initiale) pour le menu
function New-TrayAvatar($acc, [int]$size = 32) {
    $bmp = New-Object Drawing.Bitmap($size, $size)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.InterpolationMode = 'HighQualityBicubic'; $g.TextRenderingHint = 'AntiAliasGridFit'
    $rect = New-Object Drawing.Rectangle(0, 0, ($size - 1), ($size - 1))
    $path = New-Object Drawing.Drawing2D.GraphicsPath; $path.AddEllipse($rect)
    $drawn = $false
    if ($acc.avatar -and (Test-Path $acc.avatar)) {
        try {
            $ms = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($acc.avatar))
            $img = [Drawing.Image]::FromStream($ms)
            $g.SetClip($path)
            $side = [Math]::Min($img.Width, $img.Height)
            $src = New-Object Drawing.Rectangle([int](($img.Width - $side) / 2), [int](($img.Height - $side) / 2), $side, $side)
            $g.DrawImage($img, $rect, $src, [Drawing.GraphicsUnit]::Pixel)
            $g.ResetClip(); $img.Dispose(); $drawn = $true
        } catch {}
    }
    if (-not $drawn) {
        $g.FillPath((New-Object Drawing.SolidBrush([Drawing.ColorTranslator]::FromHtml($acc.color))), $path)
        $font = New-Object Drawing.Font('Segoe UI', ($size * 0.42), [Drawing.FontStyle]::Bold, [Drawing.GraphicsUnit]::Pixel)
        $fmt = New-Object Drawing.StringFormat; $fmt.Alignment = 'Center'; $fmt.LineAlignment = 'Center'
        $g.DrawString($acc.name.Substring(0, 1).ToUpper(), $font, (New-Object Drawing.SolidBrush([Drawing.ColorTranslator]::FromHtml('#1A1622'))), [Drawing.RectangleF]$rect, $fmt)
    }
    $g.Dispose()
    return $bmp
}

if ($Tray) {
    $created = $false
    $script:TrayMutex = New-Object Threading.Mutex($true, 'Local\ClaudeSwitchTray', [ref]$created)
    if (-not $created) { exit }   # deja lancee
    $quitEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, $TrayQuitName)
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
            $ni.ShowBalloonTip(2000, 'Claude Switch', (Get-SwitchMessage $acc $kind), 'Info')
            return
        }
        if ((Get-Setting 'confirmClose' $true) -and (Test-ClaudeWillClose $acc)) {
            if (-not (Confirm-TrayClose $acc)) { return }
        }
        try {
            Invoke-Switch $acc { param($m) $ni.Text = "Claude Switch : $m" }
            if ($script:SwitchWarning) { $ni.ShowBalloonTip(8000, 'Claude Switch', (T 'sw.attention' $script:SwitchWarning), 'Warning') }
            else { $ni.ShowBalloonTip(3000, 'Claude Switch', ((Get-SwitchMessage $acc $kind) -replace "`n", ' '), 'Info') }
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
    function Update-CodeWatch {
        $all = Get-AllCodeSessions
        $script:TraySess = $all
        $r = Get-SessionAlert $script:SessPrev $all $script:SessBusy
        $script:SessPrev = $r.Seen
        $script:SessBusy = $r.Busy
        if ($r.Alert -and $script:Comp) {
            try {
                $script:CompSess = $all
                if ($r.Alert.Kind -eq 'waiting') { Invoke-CompReact 'worried' (T 'comp.waiting' (Get-AlertTitle $r.Alert)) '#FFB38A' 9 }
                else { Invoke-CompReact 'happy' (T 'comp.done' (Get-AlertTitle $r.Alert)) '#8CEBD7' 7 }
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
                if ($script:Comp -and (Test-CompCovers)) { Invoke-CompReact 'worried' $msg '#FFB38A' 10 }
                elseif ((Get-Setting 'notifyQuota' $true) -and -not (Test-CompDnd)) { $script:NotifPid = 0; $ni.ShowBalloonTip(6000, $accA.name, $msg, 'Info') }
            }
        } catch { Write-Log "Prevision quota : $_" }
        $r = Get-QuotaAlerts $script:QuotaPrev $qs
        $script:QuotaPrev = $r.State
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
    $script:PanelOnPick = { param($pick)
        Close-TrayPanel
        switch ($pick.Kind) {
            'acc' { Invoke-TraySwitch $pick.Id }
            'session' { try { [void](Show-SessionWindow $pick.Id) } catch { Write-Log "Fenetre de la session : $_" } }
            'open' { Start-AppProcess '' }
            'bubble' { [void](Sync-State); $script:State.settings.bubble = -not [bool](Get-Setting 'bubble' $false); Save-State; Update-Bubble }
            'dnd' { Set-CompDnd (-not (Test-CompDnd)) }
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
    $script:CompOnPick = { param($entry) if ($entry.Kind -eq 'app') { Start-AppProcess '' } else { Invoke-TraySwitch $entry.Acc.id } }
    $script:CompOnMenu = { param($what)
        switch ($what) {
            'open' { Start-AppProcess '' }
            'style' { Start-AppProcess '-View style' }
            'hide' { [void](Sync-State); [void](Get-Setting 'bubble' $false); $script:State.settings.bubble = $false; Save-State; Update-Bubble }
        }
    }
    $script:CompOnMoved = { param($pos) [void](Sync-State); [void](Get-Setting 'bubblePos' ''); $script:State.settings.bubblePos = $pos; Save-State }
    function Update-Bubble {
        if (-not [bool](Get-Setting 'bubble' $false)) { Close-Companion; $script:CompLook = ''; return }
        $script:CompSess = $script:TraySess
        # Allure ou theme change dans l'onglet Cosmetique : il est refait, a la meme place
        $look = "$(Get-Setting 'companionStyle' 'blob')|$(Get-Setting 'theme' 'prune')|$(Get-Setting 'companionGlow' 'acc')|$(Get-Setting 'companionHalo' $true)"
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
            if ($script:TrayReady) { Invoke-CompReact 'happy' $(if ($fresh) { T 'comp.hello' } else { T 'comp.newlook' }) '#FF8CC8' 5 }
            return
        }
        Update-Companion
    }

    # Clic gauche ou droit : le panneau
    $ni.Add_MouseUp({ param($s, $e) if ($e.Button -eq [Windows.Forms.MouseButtons]::Left -or $e.Button -eq [Windows.Forms.MouseButtons]::Right) { Show-TrayPanel } })

    # Chaque seconde : demande de fermeture ? etat change par la fenetre (compte actif, raccourci) ?
    $timer = New-Object Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({
        if ($quitEv.WaitOne(0)) {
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
    [Windows.Forms.Application]::Run()
    $script:TrayMutex.ReleaseMutex()
    exit
}

# ---------------------------------------------------------------------
#  Interface
# ---------------------------------------------------------------------
# L'app vit dans %LOCALAPPDATA%\Programs\ClaudeSwitch. Lancee depuis ailleurs (Telechargements,
# dossier dezippe...), elle s'y copie, refait ses raccourcis et se relance depuis la-bas.
# Un dossier de developpement (.git) n'est jamais deplace.
if ($AppDir -ne $InstallDir -and -not (Test-Path (Join-Path $AppDir '.git'))) {
    try {
        $files = @((Get-Content (Join-Path $AppDir 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).files)
        New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
        foreach ($f in $files) { Copy-Item (Join-Path $AppDir $f) (Join-Path $InstallDir $f) -Force }
        Get-ChildItem $InstallDir -File | Unblock-File -ErrorAction SilentlyContinue
        Stop-Tray
        Write-Log "App installee dans $InstallDir (depuis $AppDir)"
        Start-Process -FilePath $PsExe -WindowStyle Hidden -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $InstallDir 'Install.ps1')`""
        exit
    } catch { Write-Log "Installation dans $InstallDir impossible, l'app reste ici : $_" }
}

# Une seule fenetre a la fois : si elle est deja ouverte, on la ramene devant et on s'arrete.
# On attend un peu avant d'abandonner : apres une mise a jour, l'ancienne version lance la nouvelle
# juste avant de se fermer. Les essais (tests, captures) ont leur propre dossier : pas concernes.
$WindowShowName = 'Local\ClaudeSwitchWindowShow'
if (-not $env:CLAUDESWITCH_ROOT -and -not $env:CLAUDESWITCH_SNAPSHOT) {
    $script:WindowMutex = New-Object Threading.Mutex($false, 'Local\ClaudeSwitchWindow')
    $mine = $false
    # Relance apres un changement de theme : l'ancienne fenetre reste ouverte jusqu'a ce que celle-ci soit
    # prete, elle rend la main a ce moment-la
    if ($At) { $mine = $true }
    else { try { $mine = $script:WindowMutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true } }
    if (-not $mine) {
        try {
            # La fenetre deja ouverte a le droit de passer devant (c'est l'utilisateur qui vient de cliquer)
            Add-Type -Name Fg -Namespace CS -MemberDefinition '[DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int p);'
            [void][CS.Fg]::AllowSetForegroundWindow(-1)
        } catch {}
        $ev = $null
        if ([Threading.EventWaitHandle]::TryOpenExisting($WindowShowName, [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() }
        try { $mine = $script:WindowMutex.WaitOne(4000) } catch [Threading.AbandonedMutexException] { $mine = $true }
        if (-not $mine) { exit }
    }
    $script:WindowShowEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, $WindowShowName)
}

# CLAUDESWITCH_THEME : apercus d'un theme sans toucher aux reglages
Set-Theme $(if ($env:CLAUDESWITCH_THEME) { $env:CLAUDESWITCH_THEME } else { [string](Get-Setting 'theme' 'prune') })
[xml]$Xaml = Convert-ThemeXaml (Get-Content (Join-Path $AppDir 'ClaudeSwitch.xaml') -Raw -Encoding UTF8)

# Textes du XAML ecrits @@cle@@ : traduits directement dans le XML avant le chargement (bien plus
# rapide que de parcourir la fenetre ensuite). Chaque element concerne recoit un nom pour pouvoir
# changer de langue sans rouvrir la fenetre (Update-I18n).
$script:I18nTargets = New-Object Collections.ArrayList
$xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
$i18nN = 0
foreach ($node in $Xaml.SelectNodes('//*')) {
    foreach ($attr in @($node.Attributes)) {
        if ($attr.LocalName -notin 'Text', 'Content', 'ToolTip', 'Header' -or $attr.Value -notmatch '^@@(.+)@@$') { continue }
        $key = $Matches[1]
        $name = $node.GetAttribute('Name', $xNs); if (-not $name) { $name = $node.GetAttribute('Name') }
        if (-not $name) { $name = 'i18n' + (++$i18nN); [void]$node.SetAttribute('Name', $xNs, $name) }
        [void]$script:I18nTargets.Add(@($name, $attr.LocalName, $key))
        $v = T $key
        $attr.Value = $(if ($v.StartsWith('{')) { '{}' + $v } else { $v })
    }
}
$Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $Xaml))
$ui = @{}
foreach ($node in $Xaml.SelectNodes('//*')) {
    foreach ($attr in @($node.Attributes)) { if ($attr.LocalName -eq 'Name') { $ui[$attr.Value] = $Window.FindName($attr.Value) } }
}

function Update-I18n {
    foreach ($t in $script:I18nTargets) { $el = $Window.FindName($t[0]); if ($el) { $el.($t[1]) = T $t[2] } }
}

# Images chargees en memoire : le fichier n'est pas verrouille (sinon la mise a jour ne peut pas le remplacer)
function Read-Bitmap([string]$path) {
    $ms = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($path))
    [Windows.Media.Imaging.BitmapFrame]::Create($ms, [Windows.Media.Imaging.BitmapCreateOptions]::None, [Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
}
$icoPath = Join-Path $AppDir 'ClaudeSwitch.ico'
if (Test-Path $icoPath) { try { $Window.Icon = Read-Bitmap $icoPath } catch {} }
$pngPath = Join-Path $AppDir 'ClaudeSwitch.png'
if (Test-Path $pngPath) { try { $ui.LogoImg.Source = Read-Bitmap $pngPath } catch {} }

function Brush([string]$hex) { [Windows.Media.BrushConverter]::new().ConvertFromString((Convert-ThemeHex $hex)) }

# Petit drapeau dessine (Windows n'affiche pas les emojis de drapeaux), decrit par "lang.flag" :
#   v:#coul1,#coul2*2,...  bandes verticales (*poids facultatif)   h:...  bandes horizontales
#   uk, br                 drapeaux du Royaume-Uni et du Bresil
function New-Flag([string]$spec) {
    $w = 20.0; $h = 14.0
    $box = New-Object Windows.Controls.Border
    $box.Width = $w; $box.Height = $h; $box.CornerRadius = 2.5; $box.ClipToBounds = $true
    $box.BorderBrush = Brush '#55FFFFFF'; $box.BorderThickness = 0.5; $box.VerticalAlignment = 'Center'
    if ($spec -eq 'uk') {
        $c = New-Object Windows.Controls.Canvas
        $c.Background = Brush '#012169'; $c.ClipToBounds = $true
        foreach ($s in @(@('#FFFFFF', 3.0), @('#C8102E', 1.2))) {
            foreach ($p in @(@(0, 0, $w, $h), @(0, $h, $w, 0))) {
                $ln = New-Object Windows.Shapes.Line
                $ln.X1 = $p[0]; $ln.Y1 = $p[1]; $ln.X2 = $p[2]; $ln.Y2 = $p[3]
                $ln.Stroke = Brush $s[0]; $ln.StrokeThickness = $s[1]
                [void]$c.Children.Add($ln)
            }
        }
        foreach ($s in @(@('#FFFFFF', 4.6), @('#C8102E', 2.6))) {
            foreach ($horiz in $true, $false) {
                $r = New-Object Windows.Shapes.Rectangle
                $r.Fill = Brush $s[0]
                if ($horiz) { $r.Width = $w; $r.Height = $s[1]; [Windows.Controls.Canvas]::SetTop($r, ($h - $s[1]) / 2) }
                else { $r.Width = $s[1]; $r.Height = $h; [Windows.Controls.Canvas]::SetLeft($r, ($w - $s[1]) / 2) }
                [void]$c.Children.Add($r)
            }
        }
        $box.Child = $c
    } elseif ($spec -eq 'br') {
        $c = New-Object Windows.Controls.Canvas
        $c.Background = Brush '#009C3B'
        $dia = New-Object Windows.Shapes.Polygon
        $dia.Points = [Windows.Media.PointCollection]::Parse('10,1.6 18.4,7 10,12.4 1.6,7')
        $dia.Fill = Brush '#FFDF00'
        $disc = New-Object Windows.Shapes.Ellipse
        $disc.Width = 7; $disc.Height = 7; $disc.Fill = Brush '#002776'
        [Windows.Controls.Canvas]::SetLeft($disc, 6.5); [Windows.Controls.Canvas]::SetTop($disc, 3.5)
        [void]$c.Children.Add($dia); [void]$c.Children.Add($disc)
        $box.Child = $c
    } elseif ($spec -match '^([vh]):(.+)$') {
        $vertical = ($Matches[1] -eq 'v'); $parts = $Matches[2].Split(',')
        $g = New-Object Windows.Controls.Grid
        $i = 0
        foreach ($part in $parts) {
            $color, $weight = $part.Trim().Split('*')
            $len = New-Object Windows.GridLength($(if ($weight) { [double]$weight } else { 1.0 }), [Windows.GridUnitType]::Star)
            $r = New-Object Windows.Shapes.Rectangle
            $r.Fill = AccBrush $color
            if ($vertical) { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $len; [void]$g.ColumnDefinitions.Add($cd); [Windows.Controls.Grid]::SetColumn($r, $i) }
            else { $rd = New-Object Windows.Controls.RowDefinition; $rd.Height = $len; [void]$g.RowDefinitions.Add($rd); [Windows.Controls.Grid]::SetRow($r, $i) }
            [void]$g.Children.Add($r)
            $i++
        }
        $box.Child = $g
    } else { $box.Background = Brush '#4A4160' }
    return $box
}

# Drapeau + nom de la langue (boutons et menu des langues)
function New-LangLabel([string]$code, [string]$suffix) {
    $sp = New-Object Windows.Controls.StackPanel
    $sp.Orientation = 'Horizontal'
    $f = New-Flag ([string]$script:Langs[$code]['lang.flag']); $f.Margin = '0,0,8,0'
    $t = New-Object Windows.Controls.TextBlock
    $t.Text = [string]$script:Langs[$code]['lang.name'] + $suffix; $t.VerticalAlignment = 'Center'
    [void]$sp.Children.Add($f); [void]$sp.Children.Add($t)
    return $sp
}

# ---------------------------------------------------------------------
#  Mises a jour (depot GitHub public SkapiZ/ClaudeSwitch)
#  update.json donne la version et la liste des fichiers de l'app.
# ---------------------------------------------------------------------
$UpdateRepo = 'SkapiZ/ClaudeSwitch'
$script:UpdRef = 'main'
$AppVersion = '0.0.0'
$script:LocalNotes = ''
# Copie de developpement (dossier git) : revenir a une ancienne version ecraserait les sources
$script:IsDevCopy = Test-Path (Join-Path $AppDir '.git')
# Notes de version dans la langue choisie (notesI18n), sinon en anglais, sinon "notes" (francais)
function Show-Notes {
    $script:NewsDot = $false; Update-NavDots
    $ui.NotesList.Children.Clear()
    $lastSeen = $script:NotesSince
    foreach ($h in @(Get-VersionNotes '')) {
        $card = New-Object Windows.Controls.Border
        $card.Background = Brush '#211C2B'; $card.CornerRadius = 14; $card.Padding = '14,11'; $card.Margin = '0,0,0,8'
        if ($lastSeen -and [version]$h.Version -gt [version]$lastSeen) { $card.BorderBrush = Brush '#FF8CC8'; $card.BorderThickness = 1 }
        $sp = New-Object Windows.Controls.StackPanel
        $head = New-Object Windows.Controls.TextBlock
        $head.Inlines.Add((New-Object Windows.Documents.Run("v$($h.Version)")))
        $head.FontSize = 14; $head.FontWeight = [Windows.FontWeights]::SemiBold; $head.Foreground = Brush '#F2EEF8'
        if ($h.Date) { $r = New-Object Windows.Documents.Run("   " + (Format-NoteDate $h.Date)); $r.FontSize = 11; $r.FontWeight = [Windows.FontWeights]::Normal; $r.Foreground = Brush '#9C93AE'; $head.Inlines.Add($r) }
        if ($h.Importance -ge 1) { $r = New-Object Windows.Documents.Run("   " + (T (@('', 'notes.important', 'notes.critical')[$h.Importance]))); $r.FontSize = 11; $r.Foreground = Brush (@('', '#FFB38A', '#FF7A8A')[$h.Importance]); $head.Inlines.Add($r) }
        if ($h.Version -eq $AppVersion) { $r = New-Object Windows.Documents.Run("   " + (T 'notes.current')); $r.FontSize = 11; $r.Foreground = Brush '#FF8CC8'; $head.Inlines.Add($r) }
        [void]$sp.Children.Add($head)
        # Une ligne par changement, avec son etiquette de couleur
        $tags = @{ new = @('#8CEBD7', '#1F3A36'); better = @('#B79CFF', '#2E2645'); fix = @('#FFB38A', '#3A2C26') }
        $first = $true
        foreach ($ln in @(ConvertFrom-NoteText $h.Text)) {
            $g = New-Object Windows.Controls.Grid; $g.Margin = $(if ($first) { '0,7,0,0' } else { '0,5,0,0' }); $first = $false
            $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength(80)
            $c1 = New-Object Windows.Controls.ColumnDefinition
            [void]$g.ColumnDefinitions.Add($c0); [void]$g.ColumnDefinitions.Add($c1)
            if ($ln.Kind) {
                $pill = New-Object Windows.Controls.Border; $pill.CornerRadius = 7; $pill.Padding = '6,1,6,2'; $pill.HorizontalAlignment = 'Left'; $pill.VerticalAlignment = 'Top'; $pill.Margin = '0,1,0,0'
                $pill.Background = Brush $tags[$ln.Kind][1]
                $pt = New-Object Windows.Controls.TextBlock; $pt.Text = T "notes.tag.$($ln.Kind)"; $pt.FontSize = 10.5; $pt.FontWeight = [Windows.FontWeights]::SemiBold; $pt.Foreground = Brush $tags[$ln.Kind][0]
                $pill.Child = $pt; [void]$g.Children.Add($pill)
            } else {
                $dot = New-Object Windows.Controls.TextBlock; $dot.Text = '•'; $dot.Foreground = Brush '#9890AE'; $dot.FontSize = 12; $dot.Margin = '6,0,0,0'
                [void]$g.Children.Add($dot)
            }
            $body = New-Object Windows.Controls.TextBlock
            $body.Text = $ln.Text; $body.TextWrapping = 'Wrap'; $body.FontSize = 12; $body.Foreground = Brush '#CFC6E0'; $body.LineHeight = 17
            [Windows.Controls.Grid]::SetColumn($body, 1); [void]$g.Children.Add($body)
            [void]$sp.Children.Add($g)
        }
        if ($script:Http -and -not $script:IsDevCopy -and (Test-CanGoBack $h)) {
            $back = New-Object Windows.Controls.TextBlock
            $back.Text = '↶  ' + (T 'notes.goback'); $back.FontSize = 11.5; $back.Foreground = Brush '#9C93AE'; $back.Margin = '0,9,0,0'; $back.HorizontalAlignment = 'Right'
            $back.Cursor = [Windows.Input.Cursors]::Hand; $back.Tag = $h
            $back.Add_MouseEnter({ param($o, $e) $o.Foreground = Brush '#FF8CC8'; $o.TextDecorations = [Windows.TextDecorations]::Underline })
            $back.Add_MouseLeave({ param($o, $e) $o.Foreground = Brush '#9C93AE'; $o.TextDecorations = $null })
            $back.Add_MouseLeftButtonUp({ param($o, $e) Install-OldVersion $o.Tag })
            [void]$sp.Children.Add($back)
        }
        $card.Child = $sp
        [void]$ui.NotesList.Children.Add($card)
    }
    Set-View 'ViewNotes'
}

function Get-Notes($m) {
    if ($m.notesI18n) {
        foreach ($l in $script:Lang, 'en') { if ($m.notesI18n.$l) { return [string]$m.notesI18n.$l } }
    }
    return [string]$m.notes
}
try {
    $localManifest = Get-Content (Join-Path $AppDir 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $AppVersion = [string]$localManifest.version
    $script:LocalNotes = Get-Notes $localManifest
} catch {}
$ui.BtnVersion.Content = "v$AppVersion"
$script:Remote = $null
$script:Http = $null
try {
    Add-Type -AssemblyName System.Net.Http
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $script:Http = New-Object Net.Http.HttpClient
    $script:Http.Timeout = [TimeSpan]::FromSeconds(20)
    $script:Http.DefaultRequestHeaders.UserAgent.ParseAdd('ClaudeSwitch')
} catch { Write-Log "HttpClient indisponible : $_" }

# Les fichiers sont lus au commit exact (UpdRef) : ces adresses ne changent jamais,
# donc pas de vieille copie en cache ni de melange entre deux versions.
function Get-UpdateUrl([string]$name) { "https://raw.githubusercontent.com/$UpdateRepo/$($script:UpdRef)/$([Uri]::EscapeDataString($name))" }

function New-GitHubRequest([string]$path, [string]$accept) {
    $req = New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, "https://api.github.com/repos/$UpdateRepo/$path")
    $req.Headers.Accept.ParseAdd($accept)
    return $script:Http.SendAsync($req)
}

# Version qui n'a pas demarre chez toi (retour automatique) : on ne la repropose pas
function Get-SkippedVersion {
    if (Test-Path $SkipFile) { try { return ([IO.File]::ReadAllLines($SkipFile) | Select-Object -First 1).Trim() } catch {} }
    return ''
}

function Start-UpdateCheck {
    if (-not $script:Http) { return }
    # Seul echange avec Internet de toute l'app ; desactivable dans les reglages
    if (-not (Get-Setting 'updateCheck' $true)) { return }
    # Canal : 'main' pour tout le monde ; 'dev' pour tester une version avant de la publier
    $script:UpdBranch = [string](Get-Setting 'updateBranch' 'main')
    if ($script:UpdBranch -notmatch '^[\w.-]+$') { $script:UpdBranch = 'main' }
    $script:UpdRef = $script:UpdBranch
    # 1) dernier commit (API GitHub, pas de cache)  2) ses tests automatiques  3) update.json de ce commit
    try { $script:UpdTask = New-GitHubRequest "commits/$($script:UpdBranch)" 'application/vnd.github.sha' } catch { return }
    $script:UpdStep = 'sha'
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(300)
    $timer.Add_Tick({ param($s, $e)
        if (-not $script:UpdTask.IsCompleted) { return }
        if ($script:UpdStep -eq 'sha') {
            $script:UpdStep = 'json'
            if ($script:UpdTask.Status -eq 'RanToCompletion' -and $script:UpdTask.Result.IsSuccessStatusCode) {
                $sha = $script:UpdTask.Result.Content.ReadAsStringAsync().Result.Trim()
                if ($sha -match '^[0-9a-f]{40}$') {
                    $script:UpdRef = $sha
                    $script:UpdStep = 'checks'
                    try { $script:UpdTask = New-GitHubRequest "commits/$sha/check-runs" 'application/vnd.github+json'; return } catch { $script:UpdStep = 'json' }
                }
            }
            # Si l'API ne repond pas (hors ligne, limite atteinte), on se rabat sur la branche
            try { $script:UpdTask = $script:Http.GetByteArrayAsync((Get-UpdateUrl 'update.json')) } catch { $s.Stop() }
            return
        }
        if ($script:UpdStep -eq 'checks') {
            # Tests automatiques en echec ou pas encore finis : cette version n'est pas proposee
            if ($script:UpdTask.Status -eq 'RanToCompletion' -and $script:UpdTask.Result.IsSuccessStatusCode) {
                try {
                    $runs = @(($script:UpdTask.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json).check_runs)
                    if (@($runs | Where-Object { $_.status -ne 'completed' }).Count -gt 0) { $s.Stop(); Write-Log 'Mise a jour : tests encore en cours, on attend'; return }
                    if (@($runs | Where-Object { $_.conclusion -notin 'success', 'neutral', 'skipped' }).Count -gt 0) { $s.Stop(); Write-Log 'Mise a jour ignoree : tests en echec'; return }
                } catch {}
            }
            $script:UpdStep = 'json'
            try { $script:UpdTask = $script:Http.GetByteArrayAsync((Get-UpdateUrl 'update.json')) } catch { $s.Stop() }
            return
        }
        if ($script:UpdStep -eq 'json') {
            if ($script:UpdTask.Status -ne 'RanToCompletion') { $s.Stop(); Write-Log "Verification de mise a jour impossible (hors ligne ?)"; return }
            $script:UpdJson = [byte[]]$script:UpdTask.Result
            $script:UpdStep = 'sig'
            try { $script:UpdTask = $script:Http.GetStringAsync((Get-UpdateUrl 'update.sig')) } catch { $s.Stop() }
            return
        }
        $s.Stop()
        try {
            $r = ConvertFrom-ManifestBytes $script:UpdJson
            if ([version]$r.version -le [version]$AppVersion) { return }
            # Signature absente ou fausse : la version n'est meme pas proposee
            $sigText = $(if ($script:UpdTask.Status -eq 'RanToCompletion') { [string]$script:UpdTask.Result } else { '' })
            if (-not (Test-UpdateSignature $script:UpdJson $sigText)) { Write-Log "Mise a jour v$($r.version) ignoree : signature absente ou invalide"; return }
            $script:RemoteSig = $sigText
            if ([string]$r.version -eq (Get-SkippedVersion)) { return }
            if ([version]$r.version -gt [version]$AppVersion) {
                $script:Remote = $r
                $script:RemoteJson = $script:UpdJson
                $script:WhatsNew = $false
                $ui.BtnUpdate.Content = T 'update.install'
                $imp = Get-UpdateImportance $r $AppVersion
                $ui.UpdateText.Text = T (@('update.available.v', 'update.important.v', 'update.critical.v')[$imp]) $r.version
                $ui.UpdateBar.BorderBrush = Brush (@('#FF8CC8', '#FFB38A', '#FF7A8A')[$imp])
                $ui.UpdateBar.Background = Brush (@('#2E2840', '#33283A', '#3A2530')[$imp])
                if ($imp -ge 2) { $ui.UpdateBar.BorderThickness = 2 }
                # Bandeau court : importance + nombre de changements ; le detail est dans Nouveautes
                $ui.UpdateNotes.Text = Get-UpdateSummary $r $imp
                $ui.UpdateNotes.Visibility = 'Visible'
                $ui.BtnAllNotes.Visibility = 'Visible'
                $ui.UpdateBar.Visibility = 'Visible'
                $script:NewsDot = $true; Update-NavDots
            }
        } catch { Write-Log "update.json distant illisible : $_" }
    })
    $timer.Start()
}

function Install-Update {
    $r = $script:Remote
    if (-not $r) { return }
    Show-Busy (T 'update.downloading' $r.version)
    $tmp = Join-Path $Root ('update-' + (Stamp))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        $files = @($r.files)
        foreach ($f in $files) {
            if ($f -match '[\\/:]' -or $f -like '*..*') { throw (T 'update.badname' $f) }
            # update.json : exactement celui dont la signature a ete verifiee
            if ($f -eq 'update.json') { [IO.File]::WriteAllBytes((Join-Path $tmp $f), $script:RemoteJson); continue }
            $t = $script:Http.GetByteArrayAsync((Get-UpdateUrl $f))
            while (-not $t.IsCompleted) { Wait-Pump 100 }
            if ($t.Status -ne 'RanToCompletion') { throw (T 'update.dlfail' $f) }
            [IO.File]::WriteAllBytes((Join-Path $tmp $f), $t.Result)
        }
        Show-Busy (T 'update.checking')
        # Empreintes d'abord : aucun fichier n'est lance (Test-UpdateFiles le fait) avant d'etre verifie
        if (-not (Test-UpdateSignature $script:RemoteJson ([string]$script:RemoteSig))) { throw (T 'update.unsigned' 'update.json') }
        Test-UpdateHashes $tmp $r
        Test-UpdateFiles $tmp

        # Surveillant du premier demarrage : copie hors du dossier de l'app (celle de la version
        # actuelle, deja eprouvee ; sinon celle de la nouvelle version)
        $script:Watcher = $null
        foreach ($w in (Join-Path $AppDir 'Rollback.ps1'), (Join-Path $tmp 'Rollback.ps1')) {
            if (Test-Path $w) { $script:Watcher = Join-Path $Root 'rollback.ps1'; Copy-Item $w $script:Watcher -Force; break }
        }

        Show-Busy (T 'update.installing')
        $bak = Join-Path $BackupRoot ("app-v$AppVersion-" + (Stamp))
        New-Item -ItemType Directory -Force -Path $bak | Out-Null
        # update.json en dernier : tant qu'il n'est pas copie, l'app se croit dans l'ancienne version
        $files = @($files | Where-Object { $_ -ne 'update.json' }) + @($files | Where-Object { $_ -eq 'update.json' })
        $done = @(); $added = @()
        try {
            foreach ($f in $files) {
                $cur = Join-Path $AppDir $f
                $new = Join-Path $tmp $f
                if ((Test-Path $cur) -and ((Get-FileHash $cur).Hash -eq (Get-FileHash $new).Hash)) { continue }
                if (Test-Path $cur) { Copy-Item $cur $bak -Force } else { $added += $f }
                Copy-Item $new $cur -Force
                $done += $f
            }
        } catch {
            # Retour a l'ancienne version : jamais d'app a moitie mise a jour
            foreach ($f in $done) {
                $old = Join-Path $bak $f
                if (Test-Path $old) { Copy-Item $old (Join-Path $AppDir $f) -Force } else { Remove-Item (Join-Path $AppDir $f) -Force -ErrorAction SilentlyContinue }
            }
            throw (T 'update.inuse')
        }
        Get-ChildItem $AppDir -File | Unblock-File -ErrorAction SilentlyContinue
        # Nouvelle icone : on demande a Windows de rafraichir les icones des raccourcis
        if ($done -contains 'ClaudeSwitch.ico') { try { Start-Process ie4uinit.exe -ArgumentList '-show' -WindowStyle Hidden } catch {} }
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Write-Log "Mise a jour : v$AppVersion -> v$($r.version) (ancienne version : $bak)"

        if ($script:GoingBack) {
            # Ancienne version demandee : pas de mise a jour automatique qui la remplacerait aussitot
            Set-UpdateCheck $false
            Write-Log "Retour a la v$($r.version) : verification des mises a jour en pause"
            Show-Result (T 'goback.done' $r.version) $true
        } else { Show-Result (T 'update.done' $r.version) $true }
        # L'icone tourne encore avec l'ancien code : on la ferme, la fenetre relancee la redemarre
        Stop-Tray
        for ($i = 0; $i -lt 20 -and (Test-TrayRunning); $i++) { Wait-Pump 200 }
        Wait-Pump 600
        # Filet de securite : si la nouvelle fenetre ne s'ouvre pas, l'ancienne version revient toute seule.
        # Le marqueur est ecrit avant le lancement (la nouvelle version l'efface des que sa fenetre s'affiche).
        $pending = [pscustomobject]@{ pid = 0; appDir = $AppDir; backup = $bak; changed = @($done | Where-Object { $added -notcontains $_ }); added = @($added); from = $AppVersion; to = [string]$r.version }
        $utf8 = New-Object Text.UTF8Encoding($false)
        if ($script:Watcher) { [IO.File]::WriteAllText($PendingFile, (ConvertTo-Json $pending -Depth 3), $utf8) }
        $newApp = Start-Process -FilePath $PsExe -PassThru -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $AppDir 'ClaudeSwitch.ps1')`"" -WindowStyle Hidden
        if ($script:Watcher -and (Test-Path $PendingFile)) {
            $pending.pid = $newApp.Id
            [IO.File]::WriteAllText($PendingFile, (ConvertTo-Json $pending -Depth 3), $utf8)
            Start-Process -FilePath $PsExe -WindowStyle Hidden -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$($script:Watcher)`" -Root `"$Root`""
        }
        $Window.Close()
    } catch {
        Write-Log "ERREUR mise a jour : $_"
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Show-Result (T 'update.failed' $_.Exception.Message) $false
    }
}

# Retour a une ancienne version (notes de patch). Meme chemin qu'une mise a jour : update.json de
# cette version lu a son commit exact (ref, notee dans le update.json signe installe), signature
# verifiee avec nos cles, puis chaque fichier verifie et essaye avant l'installation, et retour
# automatique si elle ne demarre pas. Les mises a jour automatiques sont mises en pause, sinon
# l'ancienne version se remettrait aussitot a jour.
function Install-OldVersion($h) {
    if (-not $script:Http -or $script:IsDevCopy -or -not (Test-CanGoBack $h)) { return }
    if ([Windows.MessageBox]::Show((T 'goback.confirm' $h.Version), 'Claude Switch', 'YesNo', 'Question') -ne 'Yes') { return }
    $saved = @($script:Remote, $script:RemoteJson, $script:RemoteSig, $script:UpdRef)
    Show-Busy (T 'update.downloading' $h.Version)
    try {
        $script:UpdRef = $h.Ref
        $tj = $script:Http.GetByteArrayAsync((Get-UpdateUrl 'update.json'))
        $ts = $script:Http.GetStringAsync((Get-UpdateUrl 'update.sig'))
        while (-not ($tj.IsCompleted -and $ts.IsCompleted)) { Wait-Pump 100 }
        if ($tj.Status -ne 'RanToCompletion') { throw (T 'update.dlfail' 'update.json') }
        if ($ts.Status -ne 'RanToCompletion') { throw (T 'update.unsigned' 'update.json') }
        $json = [byte[]]$tj.Result
        if (-not (Test-UpdateSignature $json ([string]$ts.Result))) { throw (T 'update.unsigned' 'update.json') }
        $m = ConvertFrom-ManifestBytes $json
        if ([string]$m.version -ne $h.Version) { throw (T 'update.tampered' 'update.json') }
        $script:Remote = $m; $script:RemoteJson = $json; $script:RemoteSig = [string]$ts.Result
    } catch {
        Write-Log "ERREUR retour a la v$($h.Version) : $_"
        $script:Remote, $script:RemoteJson, $script:RemoteSig, $script:UpdRef = $saved
        Show-Result (T 'update.failed' $_.Exception.Message) $false
        return
    }
    $script:GoingBack = $true
    try { Install-Update } finally {
        # Si l'installation a echoue, la fenetre reste ouverte : la mise a jour proposee redevient celle d'avant
        $script:GoingBack = $false
        $script:Remote, $script:RemoteJson, $script:RemoteSig, $script:UpdRef = $saved
    }
}

$ui.BtnUpdate.Add_Click({
    if ($script:WhatsNew) { $script:WhatsNew = $false; $ui.UpdateBar.Visibility = 'Collapsed'; $ui.BtnUpdate.Content = T 'update.install' }
    else { Install-Update }
})

# Gros avatar (photo de plusieurs Mo) : decode une seule fois en miniature 128 px, gardee dans
# avatars\miniatures. Le fichier d'origine n'est jamais modifie.
function Get-AvatarThumb([string]$path) {
    $f = Get-Item $path -ErrorAction SilentlyContinue
    if (-not $f -or $f.Length -lt 300KB) { return $path }
    $dir = Join-Path $AvatarRoot 'miniatures'
    $thumb = Join-Path $dir ("$($f.BaseName)-$($f.LastWriteTimeUtc.Ticks).png")
    if (Test-Path $thumb) { return $thumb }
    try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $bmp = New-Object Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.StreamSource = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($path))
        $bmp.DecodePixelWidth = 128
        $bmp.EndInit()
        $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
        $fs = [IO.File]::Create($thumb)
        try { $enc.Save($fs) } finally { $fs.Close() }
        Get-ChildItem $dir -Filter "$($f.BaseName)-*.png" | Where-Object { $_.FullName -ne $thumb } | Remove-Item -Force -ErrorAction SilentlyContinue
        return $thumb
    } catch { return $path }
}

function Get-AvatarFill($acc, [string]$color, [string]$imgPath) {
    if ($imgPath -and (Test-Path $imgPath)) {
        $imgPath = Get-AvatarThumb $imgPath
        try {
            $bmp = New-Object Windows.Media.Imaging.BitmapImage
            $bmp.BeginInit()
            $bmp.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bmp.StreamSource = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($imgPath))
            $bmp.DecodePixelWidth = 128
            $bmp.EndInit()
            $ib = New-Object Windows.Media.ImageBrush($bmp)
            $ib.Stretch = [Windows.Media.Stretch]::UniformToFill
            return $ib
        } catch {}
    }
    return (AccBrush $color)
}

# --- Animations : courtes, lancees apres l'affichage, jamais pendant une bascule (rien n'attend leur fin) ---
$script:NoAnim = [bool]$env:CLAUDESWITCH_SNAPSHOT
function Start-Anim($el, $prop, [double]$from, [double]$to, [int]$ms) {
    $a = New-Object Windows.Media.Animation.DoubleAnimation
    if (-not [double]::IsNaN($from)) { $a.From = $from }
    $a.To = $to
    $a.Duration = New-Object Windows.Duration([TimeSpan]::FromMilliseconds($ms))
    $ease = New-Object Windows.Media.Animation.CubicEase; $ease.EasingMode = 'EaseOut'; $a.EasingFunction = $ease
    $el.BeginAnimation($prop, $a)
}

# Fenetre interne (ajout, confirmation) : fondu + leger zoom
function Show-Layer($g) {
    $g.Visibility = 'Visible'
    if ($script:NoAnim) { return }
    Start-Anim $g ([Windows.UIElement]::OpacityProperty) 0 1 140
    $card = $g.Children[1]
    if ($card.RenderTransform -isnot [Windows.Media.ScaleTransform]) { $card.RenderTransformOrigin = '0.5,0.5'; $card.RenderTransform = New-Object Windows.Media.ScaleTransform }
    foreach ($sp in [Windows.Media.ScaleTransform]::ScaleXProperty, [Windows.Media.ScaleTransform]::ScaleYProperty) { Start-Anim $card.RenderTransform $sp 0.96 1 180 }
}

# Onglets : ordre de la barre du bas (Journal et Dossier ouvrent un fichier / l'explorateur, pas une page)
$script:NavViews = [ordered]@{ ViewAccounts = 0; ViewSettings = 1; ViewStyle = 2; ViewNotes = 3; ViewOnboard = 4 }
$script:NavIndex = 0
function Update-NavPill([bool]$animate) {
    $w = $ui.NavTabs.ActualWidth
    if ($w -le 0) { return }
    $cell = $w / $ui.NavTabs.Children.Count
    $ui.NavPill.Width = [Math]::Max(0, $cell - 2)
    $tr = $ui.NavPill.RenderTransform
    $x = $cell * $script:NavIndex
    if ($animate -and -not $script:NoAnim) { Start-Anim $tr ([Windows.Media.TranslateTransform]::XProperty) ([double]::NaN) $x 260 }
    else { $tr.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $null); $tr.X = $x }
}

function Set-View([string]$view) {
    $el = $ui[$view]
    $was = $el.Visibility -eq 'Visible'
    foreach ($v in $script:NavViews.Keys) { if ($v -ne $view) { $ui[$v].Visibility = 'Collapsed' } }
    $el.Visibility = 'Visible'
    # Premier lancement : le guide occupe toute la fenetre, sans onglets
    $ui.NavBar.Visibility = $(if ($view -eq 'ViewOnboard' -and $script:GuideFirstRun) { 'Collapsed' } else { 'Visible' })
    $script:NavIndex = $script:NavViews[$view]
    $n = 0
    foreach ($b in $ui.NavTabs.Children) { $b.Foreground = Brush $(if ($n -eq $script:NavIndex) { '#F2EEF8' } else { '#9C93AE' }); $n++ }
    Update-NavPill (-not $was)
    if ($was -or $script:NoAnim) { return }
    if ($el.RenderTransform -isnot [Windows.Media.TranslateTransform]) { $el.RenderTransform = New-Object Windows.Media.TranslateTransform }
    Start-Anim $el ([Windows.UIElement]::OpacityProperty) 0 1 180
    Start-Anim $el.RenderTransform ([Windows.Media.TranslateTransform]::YProperty) 10 0 220
}

function Show-Busy([string]$msg) {
    $ui.BusyText.Text = $msg
    $ui.BusySpinner.Visibility = 'Visible'
    $ui.BusyIcon.Visibility = 'Collapsed'
    $ui.BusyClose.Visibility = 'Collapsed'
    $ui.Overlay.Visibility = 'Visible'
    [System.Windows.Forms.Application]::DoEvents()
}

function Show-Result([string]$msg, [bool]$ok) {
    $ui.BusyText.Text = $msg
    $ui.BusySpinner.Visibility = 'Collapsed'
    $ui.BusyIcon.Text = $(if ($ok) { [char]0xE73E } else { [char]0xE783 })
    $ui.BusyIcon.Foreground = Brush $(if ($ok) { '#8CEBD7' } else { '#FF7A8A' })
    $ui.BusyIcon.Visibility = 'Visible'
    $ui.BusyClose.Visibility = $(if ($ok) { 'Collapsed' } else { 'Visible' })
    $ui.Overlay.Visibility = 'Visible'
}

# --- Dialogue ajout / modification ---
$script:EditAcc = $null
$script:EditColor = $Palette[0]
$script:EditSrc = ''        # image d'origine choisie
$script:CropBmp = $null     # image d'origine chargee en memoire
$script:CropX = 0.5; $script:CropY = 0.5; $script:CropZoom = 1.0   # centre du cercle (0..1) et zoom
$CropSize = 120
$Inv = [Globalization.CultureInfo]::InvariantCulture

function Read-BitmapSource([string]$path) {
    $bi = New-Object Windows.Media.Imaging.BitmapImage
    $bi.BeginInit()
    $bi.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $bi.StreamSource = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($path))
    $bi.EndInit(); $bi.Freeze()
    return $bi
}

# Cote du carré visible, en pixels de l'image d'origine
function Get-CropSide { [Math]::Min($script:CropBmp.PixelWidth, $script:CropBmp.PixelHeight) / $script:CropZoom }

function Update-Crop {
    if (-not $script:CropBmp) { return }
    $w = $script:CropBmp.PixelWidth; $h = $script:CropBmp.PixelHeight
    $side = Get-CropSide
    # L'image doit toujours couvrir tout le cercle
    $mx = ($side / 2) / $w; $my = ($side / 2) / $h
    $script:CropX = [Math]::Min([Math]::Max($script:CropX, $mx), 1 - $mx)
    $script:CropY = [Math]::Min([Math]::Max($script:CropY, $my), 1 - $my)
    $k = $CropSize / $side
    $ui.CropImg.Width = $w * $k; $ui.CropImg.Height = $h * $k
    [Windows.Controls.Canvas]::SetLeft($ui.CropImg, $CropSize / 2 - $script:CropX * $w * $k)
    [Windows.Controls.Canvas]::SetTop($ui.CropImg, $CropSize / 2 - $script:CropY * $h * $k)
}

function Set-EditImage([string]$path, [string]$crop) {
    $script:CropBmp = $null; $script:EditSrc = ''
    if ($path -and (Test-Path $path)) {
        try { $script:CropBmp = Read-BitmapSource $path; $script:EditSrc = $path } catch { Write-Log "Image illisible : $path" }
    }
    $script:CropX = 0.5; $script:CropY = 0.5; $z = 1.0
    if ($crop -and $crop -match '^([\d.]+);([\d.]+);([\d.]+)$') {
        $script:CropX = [double]::Parse($Matches[1], $Inv); $script:CropY = [double]::Parse($Matches[2], $Inv); $z = [double]::Parse($Matches[3], $Inv)
    }
    if ($script:CropBmp) { $ui.CropImg.Source = $script:CropBmp }
    $script:CropZoom = $z
    $ui.CropZoom.Value = $z
    Update-DlgAvatar
}

# Image finale : carre 256 px decoupe dans l'original
function Save-CroppedAvatar([string]$dest) {
    $w = $script:CropBmp.PixelWidth; $h = $script:CropBmp.PixelHeight
    $side = [int][Math]::Max(1, [Math]::Floor((Get-CropSide)))
    $x = [int][Math]::Min([Math]::Max(0, [Math]::Round($script:CropX * $w - $side / 2)), $w - $side)
    $y = [int][Math]::Min([Math]::Max(0, [Math]::Round($script:CropY * $h - $side / 2)), $h - $side)
    $cb = New-Object Windows.Media.Imaging.CroppedBitmap($script:CropBmp, (New-Object Windows.Int32Rect($x, $y, $side, $side)))
    $k = 256.0 / $side
    $tb = New-Object Windows.Media.Imaging.TransformedBitmap($cb, (New-Object Windows.Media.ScaleTransform($k, $k)))
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($tb))
    $fs = [IO.File]::Create($dest)
    try { $enc.Save($fs) } finally { $fs.Close() }
}

function Build-Swatches {
    $ui.Swatches.Children.Clear()
    foreach ($c in $Palette) {
        $b = New-Object Windows.Controls.Border
        $b.Width = 26; $b.Height = 26; $b.CornerRadius = 13; $b.Margin = '0,0,8,0'; $b.Cursor = 'Hand'
        $b.Background = Brush $c
        $b.BorderThickness = $(if ($c -eq $script:EditColor) { 3 } else { 0 })
        $b.BorderBrush = Brush '#FFFFFF'
        $b.Tag = $c
        $b.Add_MouseLeftButtonUp({ param($s, $e) $script:EditColor = $s.Tag; Build-Swatches })
        [void]$ui.Swatches.Children.Add($b)
    }
    Update-DlgAvatar
}

function Update-DlgAvatar {
    $hasImg = [bool]$script:CropBmp
    $ui.DlgAvatar.Fill = Brush $script:EditColor
    $n = $ui.DlgName.Text.Trim()
    $ui.DlgInitial.Text = $(if ($n) { $n.Substring(0, 1).ToUpper() } else { '?' })
    $ui.DlgAvatarBox.Visibility = $(if ($hasImg) { 'Collapsed' } else { 'Visible' })
    $ui.Swatches.Visibility     = $(if ($hasImg) { 'Collapsed' } else { 'Visible' })
    $ui.CropBox.Visibility      = $(if ($hasImg) { 'Visible' } else { 'Collapsed' })
    $ui.CropTools.Visibility    = $(if ($hasImg) { 'Visible' } else { 'Collapsed' })
    $ui.DlgClearImg.Visibility  = $(if ($hasImg) { 'Visible' } else { 'Collapsed' })
    $ui.DlgPickImg.Content      = $(if ($hasImg) { T 'dlg.change' } else { T 'dlg.pick' })
    Update-Crop
}

# Avec quels comptes ce compte partage son historique Claude Code (un interrupteur par compte)
function Build-HistoryPeers($acc) {
    $ui.DlgHistoryPeers.Children.Clear()
    $others = @($script:State.accounts | Where-Object { $acc -and $_.id -ne $acc.id })
    if (-not $acc -or -not $others.Count) { $ui.DlgHistoryBox.Visibility = 'Collapsed'; return }
    $peers = @(Get-HistoryPeers $acc | ForEach-Object id)
    foreach ($o in $others) {
        $cb = New-Object Windows.Controls.CheckBox
        $cb.Style = $Window.FindResource('Switch'); $cb.Margin = '0,6,0,0'
        $cb.Content = $o.name; $cb.Foreground = Brush '#F2EEF8'; $cb.Tag = $o.id
        $cb.IsChecked = ($peers -contains $o.id)
        [void]$ui.DlgHistoryPeers.Children.Add($cb)
    }
    $ui.DlgHistoryHint.Text = $(if ($script:State.settings.switchCode) { T 'dlg.history.hint' } else { T 'dlg.history.off' })
    $ui.DlgHistoryBox.Visibility = 'Visible'
}

function Open-Dialog($acc) {
    $script:EditAcc = $acc
    if ($acc) {
        $ui.DlgTitle.Text = T 'dlg.edit.title'
        $ui.DlgName.Text = $acc.name; $ui.DlgEmail.Text = $acc.email
        $script:EditColor = $acc.color
        # On reprend l'image d'origine et son cadrage (ou l'ancienne image si pas d'origine gardee)
        $src = $(if ($acc.avatarSrc -and (Test-Path $acc.avatarSrc)) { [string]$acc.avatarSrc } else { [string]$acc.avatar })
        Set-EditImage $src $(if ($src -eq $acc.avatarSrc) { [string]$acc.avatarCrop } else { '' })
        $ui.DlgOk.Content = T 'dlg.save'
        $ui.DlgHint.Visibility = 'Collapsed'
    } else {
        $ui.DlgTitle.Text = T 'dlg.add.title'
        $ui.DlgName.Text = ''; $ui.DlgEmail.Text = ''
        $script:EditColor = $Palette[$script:State.accounts.Count % $Palette.Count]
        Set-EditImage '' ''
        $ui.DlgOk.Content = T 'dlg.add'
        $ui.DlgHint.Visibility = 'Visible'
    }
    Build-HistoryPeers $acc
    Build-Swatches
    Show-Layer $ui.Dialog
    $ui.DlgName.Focus() | Out-Null
}

$ui.DlgCancel.Add_Click({ $ui.Dialog.Visibility = 'Collapsed' })
$ui.DlgName.Add_TextChanged({ Update-DlgAvatar })
$ui.DlgClearImg.Add_Click({ Set-EditImage '' '' })
$ui.DlgPickImg.Add_Click({
    $ofd = New-Object Microsoft.Win32.OpenFileDialog
    $ofd.Title = T 'dlg.pick.title'
    $ofd.Filter = 'Images|*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp'
    if ($ofd.ShowDialog($Window)) {
        $dest = Join-Path $AvatarRoot ('tmp-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + [IO.Path]::GetExtension($ofd.FileName))
        Copy-Item $ofd.FileName $dest -Force
        Set-EditImage $dest ''
        if (-not $script:CropBmp) { [Windows.MessageBox]::Show((T 'dlg.imgfail'), 'Claude Switch') | Out-Null }
    }
})

# Recadrage a la souris
$ui.CropCanvas.Add_MouseLeftButtonDown({ param($s, $e)
    $script:DragPt = $e.GetPosition($ui.CropCanvas); [void]$ui.CropCanvas.CaptureMouse(); $e.Handled = $true
})
$ui.CropCanvas.Add_MouseMove({ param($s, $e)
    if (-not $ui.CropCanvas.IsMouseCaptured -or -not $script:CropBmp) { return }
    $p = $e.GetPosition($ui.CropCanvas)
    $script:CropX -= ($p.X - $script:DragPt.X) / $ui.CropImg.Width
    $script:CropY -= ($p.Y - $script:DragPt.Y) / $ui.CropImg.Height
    $script:DragPt = $p
    Update-Crop
})
$ui.CropCanvas.Add_MouseLeftButtonUp({ $ui.CropCanvas.ReleaseMouseCapture() })
$ui.CropCanvas.Add_MouseWheel({ param($s, $e)
    $ui.CropZoom.Value = [Math]::Min(5, [Math]::Max(1, $ui.CropZoom.Value * [Math]::Pow(1.12, $e.Delta / 120)))
    $e.Handled = $true
})
$ui.CropZoom.Add_ValueChanged({ $script:CropZoom = $ui.CropZoom.Value; Update-Crop })

$ui.DlgOk.Add_Click({
    $name = $ui.DlgName.Text.Trim()
    if (-not $name) { $ui.DlgName.Focus() | Out-Null; return }
    [void](Sync-State)
    if ($script:EditAcc) { $script:EditAcc = Get-Acc $script:EditAcc.id; if (-not $script:EditAcc) { $ui.Dialog.Visibility = 'Collapsed'; Render-Accounts; return } }
    try {
        if ($script:EditAcc) {
            $script:EditAcc.name = $name; $script:EditAcc.email = $ui.DlgEmail.Text.Trim(); $script:EditAcc.color = $script:EditColor
            Set-AccAvatar $script:EditAcc
            if ($ui.DlgHistoryBox.Visibility -eq 'Visible') {
                $want = @($ui.DlgHistoryPeers.Children | Where-Object { $_.IsChecked } | ForEach-Object { [string]$_.Tag } | Sort-Object)
                $have = @(Get-HistoryPeers $script:EditAcc | ForEach-Object id | Sort-Object)
                if (($want -join ',') -ne ($have -join ',')) { Set-HistoryPeers $script:EditAcc $want }
            }
        } else {
            $new = Add-Account $name $ui.DlgEmail.Text.Trim() $script:EditColor $false
            Set-AccAvatar $new
        }
    } catch { Write-Log "Avatar : $_"; [Windows.MessageBox]::Show((T 'dlg.savefail' $_.Exception.Message), 'Claude Switch') | Out-Null }
    Save-State
    $ui.Dialog.Visibility = 'Collapsed'
    Render-Accounts
})

# Garde l'original (<id>-src.ext) + le cadrage, et ecrit l'image finale <id>.png
function Set-AccAvatar($acc) {
    foreach ($p in 'avatar', 'avatarSrc', 'avatarCrop') {
        if (-not ($acc.PSObject.Properties.Name -contains $p)) { $acc | Add-Member -NotePropertyName $p -NotePropertyValue '' }
    }
    if (-not $script:CropBmp) {
        Get-ChildItem $AvatarRoot -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -eq $acc.id -or $_.BaseName -eq "$($acc.id)-src" } | Remove-Item -Force -ErrorAction SilentlyContinue
        $acc.avatar = ''; $acc.avatarSrc = ''; $acc.avatarCrop = ''
        return
    }
    $src = Join-Path $AvatarRoot ("$($acc.id)-src" + [IO.Path]::GetExtension($script:EditSrc).ToLower())
    if ($script:EditSrc -ne $src) {
        Get-ChildItem $AvatarRoot -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -eq "$($acc.id)-src" } | Remove-Item -Force -ErrorAction SilentlyContinue
        Copy-Item $script:EditSrc $src -Force
        if ((Split-Path $script:EditSrc -Leaf) -like 'tmp-*') { Remove-Item $script:EditSrc -Force -ErrorAction SilentlyContinue }
        $script:EditSrc = $src
    }
    Get-ChildItem $AvatarRoot -File -ErrorAction SilentlyContinue | Where-Object { $_.BaseName -eq $acc.id } | Remove-Item -Force -ErrorAction SilentlyContinue
    $final = Join-Path $AvatarRoot "$($acc.id).png"
    Save-CroppedAvatar $final
    $acc.avatar = $final
    $acc.avatarSrc = $src
    $acc.avatarCrop = [string]::Format($Inv, '{0:0.####};{1:0.####};{2:0.###}', $script:CropX, $script:CropY, $script:CropZoom)
}

# --- Cartes de comptes ---
function New-Card($acc) {
    $isActive = ($acc.id -eq $script:State.desktopActive)
    $codeActive = ($acc.id -eq $script:State.codeActive)

    $card = New-Object Windows.Controls.Border
    $card.Style = $Window.FindResource('Card')
    if ($isActive) { $card.BorderBrush = AccBrush $acc.color }
    $card.Tag = $acc.id

    $g = New-Object Windows.Controls.Grid
    foreach ($star in $false, $true, $false, $false) {
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = $(if ($star) { New-Object Windows.GridLength(1, [Windows.GridUnitType]::Star) } else { [Windows.GridLength]::Auto })
        [void]$g.ColumnDefinitions.Add($cd)
    }

    # Avatar
    $av = New-Object Windows.Controls.Grid; $av.Width = 52; $av.Height = 52; $av.Margin = '-4,0,10,0'
    $el = New-Object Windows.Shapes.Ellipse; $el.Fill = Get-AvatarFill $acc $acc.color ([string]$acc.avatar); $el.Margin = '6'; [void]$av.Children.Add($el)
    $qr = $script:Quota[$acc.id]
    $rpct = $(if ($qr -and $null -ne $qr.FiveHour) { $qr.FiveHour } elseif ($qr -and $null -ne $qr.Week) { $qr.Week } else { $null })
    if ($qr) {
        $rc = New-Object Windows.Controls.Canvas; $rc.Width = 52; $rc.Height = 52; $rc.IsHitTestVisible = $false
        $tr = New-CompTrack 26 26 24 3 '#2A2238'; $tr.Stroke = Brush '#2A2238'; [void]$rc.Children.Add($tr)
        $arc = $null
        if ($qr.FiveHourBack -and $null -eq $qr.FiveHour) { $arc = New-CompArc 26 26 24 100 '#8CEBD7' 3; $arc.Stroke = Brush '#8CEBD7' }
        elseif ($null -ne $rpct) { $arc = New-CompArc 26 26 24 ([Math]::Max(3, $rpct)) (Get-PctColor $rpct) 3; $arc.Stroke = Brush (Get-PctColor $rpct) }
        if ($arc) { [void]$rc.Children.Add($arc) }
        [void]$av.Children.Add($rc)
    }
    $hasImg = [bool]($acc.avatar -and (Test-Path $acc.avatar))
    $ini = New-Object Windows.Controls.TextBlock
    $ini.Text = $acc.name.Substring(0, 1).ToUpper(); $ini.FontSize = 19; $ini.FontWeight = [Windows.FontWeights]::Bold
    $ini.Foreground = AccBrush '#1A1622'; $ini.HorizontalAlignment = 'Center'; $ini.VerticalAlignment = 'Center'
    if (-not $hasImg) { [void]$av.Children.Add($ini) }
    [Windows.Controls.Grid]::SetColumn($av, 0); [void]$g.Children.Add($av)

    # Nom + email + etat
    $sp = New-Object Windows.Controls.StackPanel; $sp.VerticalAlignment = 'Center'
    $t1 = New-Object Windows.Controls.TextBlock; $t1.Text = $acc.name; $t1.FontSize = 15; $t1.FontWeight = [Windows.FontWeights]::SemiBold; $t1.Foreground = Brush '#F2EEF8'
    $t1.TextTrimming = 'CharacterEllipsis'
    [void]$sp.Children.Add($t1)
    if ($acc.email) {
        $t2 = New-Object Windows.Controls.TextBlock; $t2.Text = $acc.email; $t2.FontSize = 12; $t2.Foreground = Brush '#9C93AE'; $t2.Margin = '0,2,0,0'
        $t2.TextTrimming = 'CharacterEllipsis'
        [void]$sp.Children.Add($t2)
    }
    $hasSession = $isActive -or (Test-Path (Join-Path $DeskStash $acc.id))
    if (-not $hasSession) {
        $t3 = New-Object Windows.Controls.TextBlock; $t3.Text = T 'card.notconnected'; $t3.FontSize = 11; $t3.Foreground = Brush '#FFB38A'; $t3.Margin = '0,3,0,0'
        [void]$sp.Children.Add($t3)
    }
    [Windows.Controls.Grid]::SetColumn($sp, 1); [void]$g.Children.Add($sp)

    # Sous le nom, sur toute la largeur de la carte (sous le badge et le menu aussi) : quota et sessions
    foreach ($i in 1, 2) { [void]$g.RowDefinitions.Add((New-Object Windows.Controls.RowDefinition -Property @{ Height = [Windows.GridLength]::Auto })) }
    $extra = New-Object Windows.Controls.StackPanel
    [Windows.Controls.Grid]::SetRow($extra, 1); [Windows.Controls.Grid]::SetColumn($extra, 1); [Windows.Controls.Grid]::SetColumnSpan($extra, 3)

    # Quota (dernier releve de Claude Desktop ou d'un terminal de ce compte) : chiffres, heure de remise a
    # zero de la fenetre de 5 h, et "revenu" (pastille verte) quand cette heure est passee
    $q = $script:Quota[$acc.id]
    if ($q) {
        $qt = New-Object Windows.Controls.TextBlock; $qt.FontSize = 11.5; $qt.Margin = '0,5,0,0'; $qt.TextTrimming = 'CharacterEllipsis'
        $ci = [Globalization.CultureInfo]::GetCultureInfo($script:Lang)
        $addRun = { param($text, $color, [bool]$bold = $false)
            $r = New-Object Windows.Documents.Run($text); $r.Foreground = Brush $color
            if ($bold) { $r.FontWeight = [Windows.FontWeights]::SemiBold }
            $qt.Inlines.Add($r)
        }
        $first = $true
        $sep = { if (-not $first) { & $addRun '  ·  ' '#5E5672' }; Set-Variable -Name first -Value $false -Scope 1 }
        if ($q.FiveHourBack -or $q.WeekBack) {
            & $addRun ([string][char]0x25CF + ' ') '#8CEBD7'
            $which = @(); if ($q.FiveHourBack) { $which += T 'quota.fh' }; if ($q.WeekBack) { $which += T 'quota.week' }
            & $addRun (T 'quota.back' ($which -join ', ') ($(if ($q.FiveHourBack) { $q.FiveHourBack } else { $q.WeekBack }).ToString('t', $ci))) '#8CEBD7' $true
            $first = $false
        }
        foreach ($pp in @(@('fh', $q.FiveHour, $q.FiveHourReset), @('week', $q.Week, $null))) {
            if ($null -eq $pp[1]) { continue }
            & $sep
            & $addRun ((T "quota.$($pp[0])") + ' ') '#9C93AE'
            & $addRun (T 'quota.pct' $pp[1]) $(if ($pp[1] -ge 90) { '#FF7A8A' } elseif ($pp[1] -ge 70) { '#FFB38A' } else { '#CFC6E0' }) $true
            if ($pp[2]) { & $addRun (' ' + (T $(if ($q.FiveHourEstimated) { 'quota.until.est' } else { 'quota.until' }) $pp[2].ToString('t', $ci))) '#9C93AE' }
            if ($pp[0] -eq 'fh' -and $q.FiveHourFull) { & $addRun ('  ·  ' + (T 'quota.full' $q.FiveHourFull.ToString('t', $ci))) '#FFB38A' $true }
        }
        # Age du quota : seulement s'il date un peu (le detail est dans l'info-bulle), et pas s'il dit la
        # meme chose que la session terminee juste en dessous
        $qAgo = Format-Ago $q.At
        $sessAgo = @(Get-CardSessions $script:CodeSess[$acc.id] | Select-Object -First 3 | Where-Object { $_.Status -eq 'done' -and $_.Since } | ForEach-Object { Format-Ago $_.Since })
        if (((Get-Date) - $q.At).TotalMinutes -ge 10 -and $sessAgo -notcontains $qAgo) { & $addRun ('  ·  ' + (T 'quota.ago' $qAgo)) '#9890AE' }
        $tip = T 'quota.tip' $q.At.ToString('g', $ci)
        if ($q.FiveHourReset) { $tip += "`n" + (T 'quota.reset' (T 'quota.fh') $q.FiveHourReset.ToString('t', $ci)) + $(if ($q.FiveHourEstimated) { ' ' + (T 'quota.estimated') } else { '' }) }
        if ($q.WeekReset) { $tip += "`n" + (T 'quota.reset' (T 'quota.week') $q.WeekReset.ToString('ddd d MMM HH:mm', $ci)) }
        $qt.ToolTip = $tip
        [void]$extra.Children.Add($qt)
    }

    # Sessions Claude Code du compte : une ligne par session (etat, nom).
    # Clic sur une ligne = sa fenetre revient devant (pas de bascule de compte).
    $shown = @(Get-CardSessions $script:CodeSess[$acc.id])
    if ($shown.Count) {
        $box = New-Object Windows.Controls.StackPanel; $box.Margin = '0,5,0,0'
        $colors = @{ waiting = '#FFB38A'; done = '#8CEBD7'; busy = '#B79CFF' }
        foreach ($s in ($shown | Select-Object -First 3)) {
            $row = New-Object Windows.Controls.Border
            $row.Tag = "pid:$($s.Pid)"; $row.Cursor = [Windows.Input.Cursors]::Hand
            $row.Background = [Windows.Media.Brushes]::Transparent; $row.CornerRadius = 6; $row.Padding = '4,1,4,1'; $row.Margin = '-4,0,0,0'
            $row.ToolTip = (Get-SessionLine $s) + "`n" + (T 'status.click')
            $row.Add_MouseEnter({ param($o, $e) $o.Background = Brush '#2E2840' })
            $row.Add_MouseLeave({ param($o, $e) $o.Background = [Windows.Media.Brushes]::Transparent })
            $rg = New-Object Windows.Controls.Grid
            foreach ($w in 'Auto', '*') { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $(if ($w -eq '*') { New-Object Windows.GridLength(1, [Windows.GridUnitType]::Star) } else { [Windows.GridLength]::Auto }); [void]$rg.ColumnDefinitions.Add($cd) }
            $dot = New-Object Windows.Shapes.Ellipse; $dot.Width = 7; $dot.Height = 7; $dot.Fill = Brush $colors[$s.Status]; $dot.Margin = '0,1,7,0'; $dot.VerticalAlignment = 'Center'
            if ($s.Status -eq 'busy') {
                # Point qui respire : ca travaille
                $an = New-Object Windows.Media.Animation.DoubleAnimation(1, 0.25, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(900)))
                $an.AutoReverse = $true; $an.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
                $dot.BeginAnimation([Windows.UIElement]::OpacityProperty, $an)
            }
            [void]$rg.Children.Add($dot)
            $tx = New-Object Windows.Controls.TextBlock; $tx.FontSize = 11.5; $tx.TextTrimming = 'CharacterEllipsis'
            $r1 = New-Object Windows.Documents.Run((T "status.$($s.Status)")); $r1.Foreground = Brush $colors[$s.Status]; $r1.FontWeight = [Windows.FontWeights]::SemiBold
            $r2 = New-Object Windows.Documents.Run(" · $($s.Name)"); $r2.Foreground = Brush '#CFC6E0'
            foreach ($r in $r1, $r2) { $tx.Inlines.Add($r) }
            # Terminee : depuis quand, pour savoir si c'est tout frais ou deja ancien
            if ($s.Status -eq 'done' -and $s.Since) { $r3 = New-Object Windows.Documents.Run('  ·  ' + (T 'quota.ago' (Format-Ago $s.Since))); $r3.Foreground = Brush '#9890AE'; $tx.Inlines.Add($r3) }
            # Ou elle tourne (terminal, VS Code, app) : seulement dans l'info-bulle, la place va au nom
            [Windows.Controls.Grid]::SetColumn($tx, 1); [void]$rg.Children.Add($tx)
            $row.Child = $rg
            [void]$box.Children.Add($row)
        }
        if ($shown.Count -gt 3) {
            $more3 = New-Object Windows.Controls.TextBlock; $more3.FontSize = 11; $more3.Foreground = Brush '#9890AE'; $more3.Margin = '14,1,0,0'
            $more3.Text = T 'status.more' ($shown.Count - 3)
            $more3.ToolTip = (@($shown | Select-Object -Skip 3 | ForEach-Object { Get-SessionLine $_ })) -join "`n"
            [void]$box.Children.Add($more3)
        }
        [void]$extra.Children.Add($box)
    }
    if ($extra.Children.Count) { [void]$g.Children.Add($extra) }

    # Badges
    $badges = New-Object Windows.Controls.StackPanel; $badges.Orientation = 'Horizontal'; $badges.VerticalAlignment = 'Center'
    $codeOn = $codeActive -and $script:State.settings.switchCode
    if ($isActive) {
        $bd = New-Badge (T 'card.active') $acc.color '#1A1622'
        $bd.ToolTip = $(if ($codeOn) { T 'card.active.both' } else { T 'card.active.desk' })
        [void]$badges.Children.Add($bd)
    } elseif ($codeOn) {
        # Cas rare : Claude Code est reste sur un autre compte que Claude Desktop
        $bc = New-Badge (T 'card.code') '#2E2840' '#CFC6E0'
        $bc.ToolTip = T 'card.code.tip'
        [void]$badges.Children.Add($bc)
    }
    [Windows.Controls.Grid]::SetColumn($badges, 2); [void]$g.Children.Add($badges)

    # Menu ...
    $more = New-Object Windows.Controls.Button
    $more.Style = $Window.FindResource('IconBtn'); $more.Content = [string][char]0xE712; $more.Margin = '6,0,0,0'
    $more.ToolTip = T 'card.options'
    $menu = New-Object Windows.Controls.ContextMenu
    $mEdit = New-Object Windows.Controls.MenuItem; $mEdit.Header = T 'card.edit'; $mEdit.Tag = $acc.id
    $mEdit.Add_Click({ param($s, $e) [void](Sync-State); $a = Get-Acc $s.Tag; if ($a) { Open-Dialog $a } else { Render-Accounts } })
    $mUp = New-Object Windows.Controls.MenuItem; $mUp.Header = T 'card.up'; $mUp.Tag = $acc.id
    $mUp.Add_Click({ param($s, $e) Move-AccountUp $s.Tag })
    $mDel = New-Object Windows.Controls.MenuItem; $mDel.Header = T 'card.remove'; $mDel.Tag = $acc.id
    $mDel.Add_Click({ param($s, $e) [void](Sync-State); Confirm-Remove (Get-Acc $s.Tag) })
    $menu.Style = $Window.FindResource([Windows.Controls.ContextMenu])
    foreach ($mi in $mEdit, $mUp, $mDel) { $mi.Style = $Window.FindResource([Windows.Controls.MenuItem]); [void]$menu.Items.Add($mi) }
    $more.ContextMenu = $menu
    $more.Add_Click({ param($s, $e) $s.ContextMenu.PlacementTarget = $s; $s.ContextMenu.IsOpen = $true; $e.Handled = $true })

    # Terminal Claude Code sur ce compte (sans basculer Claude Desktop)
    $term = New-Object Windows.Controls.Button
    $term.Style = $Window.FindResource('IconBtn'); $term.Content = [string][char]0xE756; $term.Margin = '6,0,0,0'
    $term.ToolTip = T 'card.terminal'; $term.Tag = $acc.id
    $term.Add_Click({ param($s, $e)
        $e.Handled = $true
        $s.ContextMenu = New-TerminalMenu (Get-Acc $s.Tag)
        $s.ContextMenu.PlacementTarget = $s; $s.ContextMenu.IsOpen = $true
    })
    $btns = New-Object Windows.Controls.StackPanel; $btns.Orientation = 'Horizontal'; $btns.VerticalAlignment = 'Center'
    [void]$btns.Children.Add($term); [void]$btns.Children.Add($more)
    [Windows.Controls.Grid]::SetColumn($btns, 3); [void]$g.Children.Add($btns)

    $card.Child = $g
    $card.Add_MouseLeftButtonUp({ param($s, $e)
        if ($e.OriginalSource -is [Windows.Controls.Primitives.ButtonBase]) { return }
        # Clic sur un badge de session : sa fenetre, pas de bascule
        $el = $e.OriginalSource
        while ($el -and $el -ne $s) {
            if ($el -is [Windows.FrameworkElement] -and "$($el.Tag)" -match '^pid:(\d+)$') {
                if (-not (Show-SessionWindow ([int]$Matches[1]))) { Write-Log "Fenetre de la session $($Matches[1]) introuvable" }
                return
            }
            $el = $(if ($el -is [Windows.Media.Visual]) { [Windows.Media.VisualTreeHelper]::GetParent($el) } else { $el.Parent })
        }
        Start-SwitchUi (Get-Acc $s.Tag)
    })
    return $card
}

function New-Badge([string]$text, [string]$bg, [string]$fg) {
    $b = New-Object Windows.Controls.Border
    $b.Background = Brush $bg; $b.CornerRadius = 9; $b.Padding = '8,2,8,2'; $b.Margin = '6,0,0,0'
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = 10; $t.FontWeight = [Windows.FontWeights]::Bold; $t.Foreground = Brush $fg
    $b.Child = $t
    return $b
}

function Move-AccountUp([string]$id) {
    [void](Sync-State)
    $list = [Collections.ArrayList]@($script:State.accounts)
    $i = -1; for ($k = 0; $k -lt $list.Count; $k++) { if ($list[$k].id -eq $id) { $i = $k } }
    if ($i -gt 0) { $tmp = $list[$i - 1]; $list[$i - 1] = $list[$i]; $list[$i] = $tmp }
    $script:State.accounts = @($list)
    Save-State; Render-Accounts
}

# Terminal Claude Code d'un compte : $dir vide = choisir le dossier
# Nom de la session a l'ouverture d'un terminal (propose : dossier + date). $null = annule.
function New-TerminalNameDialog($acc, [string]$default) {
    $w = New-Object Windows.Window
    $w.WindowStyle = 'None'; $w.AllowsTransparency = $true; $w.Background = [Windows.Media.Brushes]::Transparent
    $w.SizeToContent = 'Height'; $w.Width = 380; $w.ResizeMode = 'NoResize'; $w.ShowInTaskbar = $false
    if ($Window.IsVisible) { $w.Owner = $Window; $w.WindowStartupLocation = 'CenterOwner' } else { $w.WindowStartupLocation = 'CenterScreen' }
    $w.FontFamily = $Window.FontFamily
    $bd = New-Object Windows.Controls.Border
    $bd.Background = Brush '#211C2B'; $bd.BorderBrush = Brush '#3F3754'; $bd.BorderThickness = 1; $bd.CornerRadius = 12; $bd.Padding = 18
    $sp = New-Object Windows.Controls.StackPanel
    $tt = New-Object Windows.Controls.TextBlock; $tt.Text = T 'term.name.title' $acc.name; $tt.Foreground = Brush '#F2EEF8'; $tt.FontSize = 14; $tt.FontWeight = 'SemiBold'; $tt.TextWrapping = 'Wrap'
    $hint = New-Object Windows.Controls.TextBlock; $hint.Text = T 'term.name.hint'; $hint.Foreground = Brush '#9C93AE'; $hint.FontSize = 11; $hint.TextWrapping = 'Wrap'; $hint.Margin = '0,4,0,10'
    $tb = New-Object Windows.Controls.TextBox; $tb.Text = $default; $tb.FontSize = 13; $tb.Padding = '8,6'
    $tb.Background = Brush '#2C2539'; $tb.Foreground = Brush '#F2EEF8'; $tb.CaretBrush = Brush '#F2EEF8'; $tb.BorderBrush = Brush '#4A4060'
    $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; $row.HorizontalAlignment = 'Right'; $row.Margin = '0,14,0,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = T 'dlg.cancel'; $cancel.Style = $Window.FindResource('GhostBtn'); $cancel.Padding = '14,6'; $cancel.IsCancel = $true
    $ok = New-Object Windows.Controls.Button; $ok.Content = T 'term.name.open'; $ok.Style = $Window.FindResource('GhostBtn'); $ok.Padding = '14,6'; $ok.Margin = '8,0,0,0'; $ok.IsDefault = $true
    $ok.Add_Click({ $w.DialogResult = $true })
    [void]$row.Children.Add($cancel); [void]$row.Children.Add($ok)
    foreach ($c in $tt, $hint, $tb, $row) { [void]$sp.Children.Add($c) }
    $bd.Child = $sp; $w.Content = $bd
    $w.Add_MouseLeftButtonDown({ try { $w.DragMove() } catch {} })
    $w.Add_ContentRendered({ $tb.Focus(); $tb.SelectAll() })
    return [pscustomobject]@{ Window = $w; Box = $tb }
}
function Read-TerminalName($acc, [string]$default) {
    $d = New-TerminalNameDialog $acc $default
    $tb = $d.Box
    if (-not $d.Window.ShowDialog()) { return $null }
    $n = ($tb.Text -replace '\s+', ' ').Trim()
    if (-not $n) { $n = $default }
    return $n
}
function Open-AccountTerminal([string]$id, [string]$dir) {
    [void](Sync-State)
    $acc = Get-Acc $id
    if (-not $acc) { Render-Accounts; return }
    if (-not $dir) {
        Add-Type -AssemblyName System.Windows.Forms
        $dlg = New-Object Windows.Forms.FolderBrowserDialog
        $dlg.Description = T 'term.pick' $acc.name
        $dlg.ShowNewFolderButton = $true
        $last = @(@($acc.termDirs) | Where-Object { $_ -and (Test-Path -LiteralPath $_) })[0]
        $dlg.SelectedPath = $(if ($last) { $last } else { Join-Path $env:USERPROFILE 'Downloads' })
        if ($dlg.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return }
        $dir = $dlg.SelectedPath
    }
    $name = Read-TerminalName $acc (Get-TerminalName $acc $dir)
    if ($null -eq $name) { return }
    try {
        Start-AccountTerminal $acc $dir $name
        Add-TerminalDir $acc $dir
        Save-State
    } catch { Write-Log "Terminal : $_"; [Windows.MessageBox]::Show("$($_.Exception.Message)", 'Claude Switch') | Out-Null }
}
# Menu du bouton terminal d'une carte : derniers dossiers, puis "Autre dossier..."
function New-TerminalMenu($acc) {
    $menu = New-Object Windows.Controls.ContextMenu
    $menu.Style = $Window.FindResource([Windows.Controls.ContextMenu])
    $items = @()
    foreach ($d in @(@($acc.termDirs) | Where-Object { $_ -and (Test-Path -LiteralPath $_) })) {
        $hd = New-Object Windows.Controls.TextBlock; $hd.Text = $d   # TextBlock : un "_" du chemin reste un "_"
        $items += , @($hd, $d)
    }
    $other = New-Object Windows.Controls.TextBlock; $other.Text = $(if ($items.Count) { T 'term.other' } else { T 'term.choose' })
    $items += , @($other, '')
    foreach ($it in $items) {
        $mi = New-Object Windows.Controls.MenuItem; $mi.Header = $it[0]; $mi.Tag = "$($acc.id)|$($it[1])"
        $mi.Style = $Window.FindResource([Windows.Controls.MenuItem])
        $mi.Add_Click({ param($s, $e) $p = ([string]$s.Tag).Split([char]'|', 2); Open-AccountTerminal $p[0] $p[1] })
        [void]$menu.Items.Add($mi)
    }
    return $menu
}

function Confirm-Remove($acc) {
    if (-not $acc) { return }
    $r = [Windows.MessageBox]::Show((T 'remove.confirm' $acc.name), 'Claude Switch', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    try { Remove-Account $acc; Render-Accounts } catch { [Windows.MessageBox]::Show("$_", 'Claude Switch') | Out-Null }
}

# Pastilles des onglets : Nouveautes (mise a jour sortie, nouveautes pas encore vues) et Comptes
# (quota revenu pendant qu'on regardait un autre onglet ; vu des qu'on revient sur les comptes)
$script:NewsDot = $false
$script:QuotaBackSeen = @{}
function Set-NavDot($btn, [bool]$on) {
    try { [void]$btn.ApplyTemplate(); $d = $btn.Template.FindName('dot', $btn); if ($d) { $d.Visibility = $(if ($on) { 'Visible' } else { 'Collapsed' }) } } catch {}
}
function Get-QuotaBackKeys {
    @(foreach ($id in @($script:Quota.Keys)) {
        $q = $script:Quota[$id]
        if ($q.FiveHourBack) { "$id|fh|$($q.FiveHourBack.Ticks)" }
        if ($q.WeekBack) { "$id|w|$($q.WeekBack.Ticks)" }
    })
}
function Update-NavDots {
    if ($ui.ViewAccounts.Visibility -eq 'Visible') { foreach ($k in Get-QuotaBackKeys) { $script:QuotaBackSeen[$k] = $true } }
    Set-NavDot $ui.NavAccounts ([bool]@(Get-QuotaBackKeys | Where-Object { -not $script:QuotaBackSeen[$_] }).Count)
    Set-NavDot $ui.NavNotes ([bool]$script:NewsDot)
    Set-NavDot $ui.NavStyle (-not [bool](Get-Setting 'styleTabSeen' $false))
}
function Update-CodeSess {
    try { $script:CodeSess = Get-AllCodeSessions } catch { $script:CodeSess = @{}; Write-Log "Suivi des sessions Claude Code : $_" }
    $script:CodeSessSig = (@($script:CodeSess.Keys | Sort-Object | ForEach-Object { "$_=" + (@($script:CodeSess[$_] | ForEach-Object { "$($_.Key):$($_.Status)" + $(if ($_.Status -eq 'done' -and $_.Since) { ':' + (Format-Ago $_.Since) }) }) -join ',') })) -join ';'
    # Quota : les fichiers ne sont relus que s'ils ont change ; "il y a 2 h" compte aussi dans la signature
    $script:Quota = @{}
    foreach ($a in @($script:State.accounts)) {
        try { $script:Quota[$a.id] = Get-AccountQuota $a } catch { Write-Log "Quota de $($a.name) : $_" }
        $qq = $script:Quota[$a.id]
        if ($qq) { $script:CodeSessSig += "|$($a.id):$($qq.FiveHour)/$($qq.Week)/$(Format-Ago $qq.At)/$($qq.FiveHourReset)/$($qq.FiveHourBack)/$($qq.WeekBack)" }
    }
}

function Render-Accounts {
    Update-CodeSess
    $ui.AccountList.Children.Clear()
    $n = 0
    foreach ($a in @($script:State.accounts)) {
        $n++
        $c = New-Card $a
        if ($n -le 9) { $c.ToolTip = T 'card.key' $n }
        [void]$ui.AccountList.Children.Add($c)
    }
    $ui.ToggleCode.IsChecked = [bool]$script:State.settings.switchCode
    $ui.ToggleClose.IsChecked = [bool]$script:State.settings.closeAfter
    $ui.ToggleTray.IsChecked = Get-TraySetting
    $ui.ToggleBubble.IsChecked = [bool](Get-Setting 'bubble' $false)
    $ui.ToggleConfirm.IsChecked = [bool](Get-Setting 'confirmClose' $true)
    $ui.ToggleHistory.IsChecked = Test-HistoryAllShared
    $ui.ToggleUpdates.IsChecked = [bool](Get-Setting 'updateCheck' $true)
    $ui.ToggleNotify.IsChecked = [bool](Get-Setting 'notifyCode' $true)
    Show-TermPrefs
    $ui.ToggleNotify.IsEnabled = Get-TraySetting; $ui.ToggleNotify.Opacity = $(if ($ui.ToggleNotify.IsEnabled) { 1 } else { 0.5 })
    $ui.ToggleNotifyQuota.IsChecked = [bool](Get-Setting 'notifyQuota' $true)
    $ui.ToggleNotifyQuota.IsEnabled = $ui.ToggleNotify.IsEnabled; $ui.ToggleNotifyQuota.Opacity = $ui.ToggleNotify.Opacity
    $ui.ToggleCompNotif.IsChecked = [bool](Get-Setting 'compInsteadOfNotif' $true)
    $ui.ToggleCompNotif.IsEnabled = $ui.ToggleNotify.IsEnabled -and [bool](Get-Setting 'bubble' $false); $ui.ToggleCompNotif.Opacity = $(if ($ui.ToggleCompNotif.IsEnabled) { 1 } else { 0.5 })
    try { Show-Health } catch { Write-Log "Etat : $_" }
    Show-SharedMaster
    $ui.BtnLang.Content = New-LangLabel $script:Lang ''
    Show-Hotkey
    $cur = Get-Acc $script:State.desktopActive
    $ui.Subtitle.Text = $(if ($cur) { T 'subtitle.connected' $cur.name } else { T 'subtitle.default' })
    Update-NavDots
}

# --- Bascule depuis l'UI ---
function Start-SwitchUi($acc) {
    if (-not $acc -or $script:Switching) { return }
    [void](Sync-State)
    $acc = Get-Acc $acc.id
    if (-not $acc) { Render-Accounts; return }
    $kind = Get-SwitchKind $acc
    if ($kind -eq 'already') {
        Start-ClaudeIfClosed
        Show-Result (Get-SwitchMessage $acc $kind) $true; Wait-Pump 900; $ui.Overlay.Visibility = 'Collapsed'
        return
    }
    if ((Get-Setting 'confirmClose' $true) -and (Test-ClaudeWillClose $acc)) {
        $script:PendingAcc = $acc.id
        $ui.ConfirmTitle.Text = T 'confirm.title' $acc.name
        $ui.ConfirmText.Text = T 'confirm.text'
        $ui.ConfirmNever.IsChecked = $false
        Show-Layer $ui.Confirm
        return
    }
    Invoke-SwitchUi $acc $kind
}

function Invoke-SwitchUi($acc, [string]$kind) {
    try {
        Invoke-Switch $acc { param($m) Show-Busy $m }
        [void](Sync-State)
        Render-Accounts
        if ($script:SwitchWarning) { Show-Result (T 'sw.warn' $script:SwitchWarning) $false; return }
        Show-Result (Get-SwitchMessage $acc $kind) $true
        Wait-Pump $(if ($kind -eq 'first') { 3500 } elseif ($script:SwitchNote) { 3000 } else { 1200 })
        # Reduite plutot que fermee : elle reste dans la barre des taches, prete pour la prochaine bascule
        $ui.Overlay.Visibility = 'Collapsed'
        if ($script:State.settings.closeAfter) { $Window.WindowState = 'Minimized' }
    } catch {
        Write-Log "ERREUR : $_"
        [void](Sync-State)
        Render-Accounts
        Show-Result (T 'sw.error' $_.Exception.Message) $false
    }
}

$ui.ConfirmCancel.Add_Click({ $ui.Confirm.Visibility = 'Collapsed' })
$ui.ConfirmOk.Add_Click({
    $ui.Confirm.Visibility = 'Collapsed'
    [void](Sync-State)
    if ($ui.ConfirmNever.IsChecked) { [void](Get-Setting 'confirmClose' $true); $script:State.settings.confirmClose = $false; Save-State }
    $acc = Get-Acc $script:PendingAcc
    if ($acc) { Invoke-SwitchUi $acc (Get-SwitchKind $acc) }
})

# --- Raccourci clavier : capture de la combinaison ---
# Verifie que la combinaison est libre (Windows ou une autre app peut deja l'utiliser)
# (compile seulement quand on choisit un raccourci : pas de cout au demarrage)
function Initialize-HkApi {
    if ('CS.Hk' -as [type]) { return }
    Add-Type -Name Hk -Namespace CS -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
[DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h, int id);
'@
}
$script:CapturingHotkey = $false

function Show-Hotkey {
    $hk = Get-Setting 'hotkey' $null
    $ui.BtnHotkey.Content = $(if ($hk) { [string]$hk.label } else { T 'set.hotkey.none' })
    $ui.HotkeyHint.Text = $(if (-not (Get-TraySetting)) { T 'set.hotkey.needtray' } else { T 'set.hotkey.hint' })
}

function Get-KeyLabel([Windows.Input.Key]$key) {
    $n = $key.ToString()
    if ($n -match '^D(\d)$') { return $Matches[1] }
    if ($n -match '^NumPad(\d)$') { return (T 'key.numpad' $Matches[1]) }
    switch ($n) { 'Space' { return (T 'key.space') } 'Return' { return (T 'key.enter') } 'Tab' { return 'Tab' } }
    return $n
}

function Get-ModsLabel([int]$mods) {
    $parts = @()
    if ($mods -band 2) { $parts += 'Ctrl' }
    if ($mods -band 1) { $parts += 'Alt' }
    if ($mods -band 4) { $parts += (T 'key.shift') }
    if ($mods -band 8) { $parts += 'Win' }
    return ($parts -join '+')
}

function Stop-HotkeyCapture { $script:CapturingHotkey = $false; Show-Hotkey }

$ui.BtnHotkey.Add_Click({
    $script:CapturingHotkey = $true
    $ui.BtnHotkey.Content = T 'set.hotkey.press'
    $ui.HotkeyHint.Text = T 'set.hotkey.capture'
})
$ui.BtnHotkey.Add_LostKeyboardFocus({ if ($script:CapturingHotkey) { Stop-HotkeyCapture } })

$Window.Add_PreviewKeyDown({ param($s, $e)
    if (-not $script:CapturingHotkey) { return }
    $e.Handled = $true
    $key = $(if ($e.Key -eq 'System') { $e.SystemKey } else { $e.Key })
    if ($key -eq 'Escape') { Stop-HotkeyCapture; return }
    if ($key -eq 'Back' -or $key -eq 'Delete') {
        [void](Sync-State); [void](Get-Setting 'hotkey' $null); $script:State.settings.hotkey = $null; Save-State
        Stop-HotkeyCapture; return
    }
    $mods = [int][Windows.Input.Keyboard]::Modifiers
    if ($key -in 'LeftCtrl', 'RightCtrl', 'LeftAlt', 'RightAlt', 'LeftShift', 'RightShift', 'LWin', 'RWin') {
        $ui.BtnHotkey.Content = (Get-ModsLabel $mods) + ' + …'; return
    }
    if (($mods -band 11) -eq 0) { $ui.HotkeyHint.Text = T 'set.hotkey.addmod'; return }
    $vk = [Windows.Input.KeyInterop]::VirtualKeyFromKey($key)
    $label = (Get-ModsLabel $mods) + '+' + (Get-KeyLabel $key)
    $cur = Get-Setting 'hotkey' $null
    if (-not $cur -or $cur.label -ne $label) {
        Initialize-HkApi
        if (-not [CS.Hk]::RegisterHotKey([IntPtr]::Zero, 77, ($mods -bor 0x4000), $vk)) {
            $ui.BtnHotkey.Content = $label
            $ui.HotkeyHint.Text = T 'set.hotkey.taken' $label
            return
        }
        [void][CS.Hk]::UnregisterHotKey([IntPtr]::Zero, 77)
    }
    [void](Sync-State); [void](Get-Setting 'hotkey' $null)
    $script:State.settings.hotkey = [pscustomobject]@{ mods = $mods; vk = $vk; label = $label }
    Save-State
    Stop-HotkeyCapture
})

# --- Guide : au premier lancement (4 etapes, la derniere nomme le compte actuel),
#     et a tout moment depuis le lien « Guide » (3 etapes) ---
$script:GuideStep = 1
$script:GuideFirstRun = $false
function Get-GuideCount { $(if ($script:GuideFirstRun) { 4 } else { 3 }) }

function New-GuideItem([int]$glyph, [string]$text) {
    $g = New-Object Windows.Controls.Grid; $g.Margin = '0,0,0,14'
    foreach ($w in 'Auto', '*') {
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = $(if ($w -eq '*') { New-Object Windows.GridLength(1, [Windows.GridUnitType]::Star) } else { [Windows.GridLength]::Auto })
        [void]$g.ColumnDefinitions.Add($cd)
    }
    $i = New-Object Windows.Controls.TextBlock
    $i.Text = [string][char]$glyph; $i.FontFamily = 'Segoe MDL2 Assets'; $i.FontSize = 16
    $i.Foreground = Brush '#FF8CC8'; $i.Margin = '0,2,14,0'; $i.Width = 18
    $t = New-Object Windows.Controls.TextBlock
    $t.Text = $text; $t.TextWrapping = 'Wrap'; $t.FontSize = 13; $t.LineHeight = 19; $t.Foreground = Brush '#E4DEEE'
    [Windows.Controls.Grid]::SetColumn($t, 1)
    [void]$g.Children.Add($i); [void]$g.Children.Add($t)
    return $g
}

function Build-Guide {
    $ui.GuideHowList.Children.Clear()
    foreach ($p in @(@(0xE8AB, 'guide.how.1'), @(0xE77B, 'guide.how.2'), @(0xE823, 'guide.how.3'), @(0xE8EF, 'guide.how.3b'), @(0xE765, 'guide.how.3c'), @(0xE7BA, 'guide.how.4'))) {
        [void]$ui.GuideHowList.Children.Add((New-GuideItem $p[0] (T $p[1])))
    }
    $ui.GuidePrivacyList.Children.Clear()
    foreach ($p in @(@(0xE72E, 'guide.privacy.1'), @(0xE774, 'guide.privacy.2'), @(0xE821, 'guide.privacy.3'))) {
        [void]$ui.GuidePrivacyList.Children.Add((New-GuideItem $p[0] (T $p[1])))
    }
    $ui.GuideLangs.Children.Clear()
    foreach ($code in $script:Langs.Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Style = $Window.FindResource($(if ($code -eq $script:Lang) { 'PrimaryBtn' } else { 'GhostBtn' }))
        $b.Content = New-LangLabel $code ''; $b.Tag = $code
        $b.Margin = '0,0,8,8'; $b.Padding = '14,7'
        $b.Add_Click({ param($s, $e) Set-Language $s.Tag })
        [void]$ui.GuideLangs.Children.Add($b)
    }
}

function Set-GuideStep([int]$n) {
    $count = Get-GuideCount
    $n = [Math]::Max(1, [Math]::Min($n, $count))
    $script:GuideStep = $n
    for ($i = 1; $i -le 4; $i++) { $ui["GuideStep$i"].Visibility = $(if ($i -eq $n) { 'Visible' } else { 'Collapsed' }) }
    $ui.GuideBack.Visibility = $(if ($n -gt 1) { 'Visible' } else { 'Collapsed' })
    $ui.GuideNext.Content = $(if ($n -lt $count) { T 'guide.next' } elseif ($script:GuideFirstRun) { T 'guide.account.go' } else { T 'guide.finish' })
    $ui.GuideStepText.Text = T 'guide.step' $n $count
    $ui.GuideDots.Children.Clear()
    for ($i = 1; $i -le $count; $i++) {
        # Etape en cours : pilule allongee ; les autres : point
        $dot = New-Object Windows.Controls.Border
        $dot.Width = $(if ($i -eq $n) { 18 } else { 7 }); $dot.Height = 7; $dot.CornerRadius = 3.5; $dot.Margin = '0,0,5,0'
        $dot.Background = Brush $(if ($i -eq $n) { '#FF8CC8' } else { '#4A4160' })
        [void]$ui.GuideDots.Children.Add($dot)
    }
    if ($n -eq 4) {
        $ui.GuideNoClaude.Visibility = $(if (Get-ClaudeInstall) { 'Collapsed' } else { 'Visible' })
        $ui.OnbName.Focus() | Out-Null
    }
}

function Show-Guide([bool]$firstRun) {
    $script:GuideFirstRun = $firstRun
    $ui.GuideCode.IsChecked = [bool]$script:State.settings.switchCode
    $ui.GuideHistory.IsChecked = Test-HistoryAllShared
    $ui.GuideUpdates.IsChecked = [bool](Get-Setting 'updateCheck' $true)
    Build-Guide
    Set-View 'ViewOnboard'
    Set-GuideStep 1
}

# Les interrupteurs du guide et ceux des reglages modifient les memes reglages
function Set-SwitchCode([bool]$on) {
    [void](Sync-State)
    $script:State.settings.switchCode = $on
    if (-not $on) { Set-CodeEnv $null; $script:State.codeActive = '' }
    Save-State
}
function Set-UpdateCheck([bool]$on) {
    [void](Sync-State); [void](Get-Setting 'updateCheck' $true)
    $script:State.settings.updateCheck = $on
    Save-State
    if (-not $on) { $ui.UpdateBar.Visibility = 'Collapsed' }
}

function Save-GuideChoices {
    if ([bool]$ui.GuideCode.IsChecked -ne [bool]$script:State.settings.switchCode) { Set-SwitchCode ([bool]$ui.GuideCode.IsChecked) }
    if ([bool]$ui.GuideHistory.IsChecked -ne (Test-HistoryAllShared)) { Set-ShareHistory ([bool]$ui.GuideHistory.IsChecked) }
    if ([bool]$ui.GuideUpdates.IsChecked -ne [bool](Get-Setting 'updateCheck' $true)) { Set-UpdateCheck ([bool]$ui.GuideUpdates.IsChecked) }
}

# Changement de langue : tout est retraduit sur place
function Set-Language([string]$code) {
    [void](Sync-State); [void](Get-Setting 'language' '')
    $script:State.settings.language = $code
    Save-State
    Set-Lang
    Update-I18n
    if ($ui.ViewOnboard.Visibility -eq 'Visible') { Build-Guide; Set-GuideStep $script:GuideStep }
    if ($script:State.accounts.Count) { Render-Accounts }
    Update-NavPill $false
    Write-Log "Langue : $code"
}

$ui.GuideBack.Add_Click({ Set-GuideStep ($script:GuideStep - 1) })
$ui.GuideNext.Add_Click({
    if ($script:GuideStep -lt (Get-GuideCount)) {
        if ($script:GuideStep -eq 3) { Save-GuideChoices }
        Set-GuideStep ($script:GuideStep + 1)
        return
    }
    Save-GuideChoices
    if (-not $script:GuideFirstRun) { Set-View 'ViewAccounts'; Render-Accounts; return }
    $name = $ui.OnbName.Text.Trim()
    if (-not $name) { $ui.OnbName.Focus() | Out-Null; return }
    [void](Add-Account $name $ui.OnbEmail.Text.Trim() '' $true)
    Set-View 'ViewAccounts'; Render-Accounts
    if (Get-TraySetting) { try { Set-TrayEnabled $true } catch { Write-Log "Icone : $_" } }
    Open-Dialog $null
})
# Barre d'onglets
$ui.NavAccounts.Add_Click({ Set-View 'ViewAccounts'; Render-Accounts })
$ui.NavSettings.Add_Click({ Set-View 'ViewSettings' })
$ui.NavStyle.Add_Click({ Set-View 'ViewStyle'; Render-Cosmetics })
$ui.NavNotes.Add_Click({ Show-Notes })
$ui.NavGuide.Add_Click({ if ($ui.ViewOnboard.Visibility -ne 'Visible') { Show-Guide $false } })
$ui.NavTabs.Add_SizeChanged({ Update-NavPill $false })
$ui.BtnVersion.Add_Click({ Show-Notes })
$ui.BtnAllNotes.Add_Click({ Show-Notes })

# Choix de la langue : menu sous le bouton
# Modele et effort des terminaux Claude Code (vide = choix par defaut de Claude Code)
function Get-TermPrefLabel([string]$kind, [string]$v) {
    if (-not $v) { return T 'set.term.default' }
    if ($kind -eq 'termModel') { return (Get-Culture).TextInfo.ToTitleCase($v) }
    return T "effort.$v"
}
function Show-TermPrefs {
    $ui.BtnTermModel.Content = Get-TermPrefLabel 'termModel' ([string](Get-Setting 'termModel' ''))
    $ui.BtnTermEffort.Content = Get-TermPrefLabel 'termEffort' ([string](Get-Setting 'termEffort' ''))
}
foreach ($pair in @(@($ui.BtnTermModel, 'termModel', $TermModels), @($ui.BtnTermEffort, 'termEffort', $TermEfforts))) {
    $pair[0].Tag = @($pair[1], $pair[2])
    $pair[0].Add_Click({ param($s, $e)
        $kind = $s.Tag[0]
        $cur = [string](Get-Setting $kind '')
        $m = New-Object Windows.Controls.ContextMenu
        $m.Style = $Window.FindResource([Windows.Controls.ContextMenu])
        foreach ($v in $s.Tag[1]) {
            $mi = New-Object Windows.Controls.MenuItem
            $mi.Style = $Window.FindResource([Windows.Controls.MenuItem])
            $mi.Header = (Get-TermPrefLabel $kind $v) + $(if ($v -eq $cur) { '   ✓' } else { '' })
            $mi.Tag = "$kind|$v"
            $mi.Add_Click({ param($s2, $e2)
                $p = ([string]$s2.Tag).Split([char]'|', 2)
                [void](Sync-State); [void](Get-Setting $p[0] ''); $script:State.settings.($p[0]) = $p[1]; Save-State
                Show-TermPrefs
            })
            [void]$m.Items.Add($mi)
        }
        $m.PlacementTarget = $s; $m.IsOpen = $true
    })
}

$ui.ToggleCompNotif.Add_Click({ [void](Sync-State); [void](Get-Setting 'compInsteadOfNotif' $true); $script:State.settings.compInsteadOfNotif = [bool]$ui.ToggleCompNotif.IsChecked; Save-State })
# "Tout fonctionne ?" : ce que l'app voit en ce moment, en clair
function Show-Health {
    $ui.HealthList.Children.Clear()
    $add = { param([string]$text, [bool]$ok)
        $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'; $sp.Margin = '0,2,0,2'
        $d = New-Object Windows.Controls.TextBlock; $d.Text = $(if ($ok) { [char]0xE73E } else { [char]0xE7BA }); $d.FontFamily = 'Segoe MDL2 Assets'; $d.FontSize = 12; $d.Width = 22; $d.Margin = '0,2,4,0'
        $d.Foreground = Brush $(if ($ok) { '#8CEBD7' } else { '#FFB38A' })
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = 12.5; $t.Foreground = Brush '#CFC6E0'; $t.TextWrapping = 'Wrap'
        [void]$sp.Children.Add($d); [void]$sp.Children.Add($t); [void]$ui.HealthList.Children.Add($sp)
    }
    $tray = Test-TrayRunning
    & $add $(if ($tray) { T 'health.tray.on' } else { T 'health.tray.off' }) $tray
    if ([bool](Get-Setting 'bubble' $false)) {
        if (Test-CompDnd) {
            $u = [datetime]::Parse([string](Get-Setting 'dndUntil' ''), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
            & $add (T 'health.comp.dnd' $u.ToString('t', [Globalization.CultureInfo]::GetCultureInfo($script:Lang))) $true
        } else { & $add (T 'health.comp.on') $true }
    } else { & $add (T 'health.comp.off') $true }
    $n = 0; try { $n = @((Get-AllCodeSessions).Values | ForEach-Object { $_ }).Count } catch {}
    & $add (T 'health.sessions' $n) $true
    foreach ($a in @($script:State.accounts)) {
        $q = $script:Quota[$a.id]
        if ($q -and $q.At) { & $add (T 'health.quota' $a.name (T 'quota.ago' (Format-Ago $q.At))) (((Get-Date) - $q.At).TotalDays -lt 2) }
        else { & $add (T 'health.noquota' $a.name) $false }
    }
}
$ui.ToggleNotifyQuota.Add_Click({ [void](Sync-State); [void](Get-Setting 'notifyQuota' $true); $script:State.settings.notifyQuota = [bool]$ui.ToggleNotifyQuota.IsChecked; Save-State })

# Reglages Claude Code partages : choix du compte principal
function Show-SharedMaster {
    $m = Get-SettingsMaster
    $ui.BtnSharedMaster.Content = $(if ($m) { $m.name } else { T 'set.shared.none' })
}
$ui.BtnSharedMaster.Add_Click({ param($s, $e)
    $cur = [string](Get-Setting 'settingsMaster' '')
    $m = New-Object Windows.Controls.ContextMenu
    $m.Style = $Window.FindResource([Windows.Controls.ContextMenu])
    foreach ($o in @([pscustomobject]@{ id = ''; name = (T 'set.shared.none') }) + @($script:State.accounts)) {
        $mi = New-Object Windows.Controls.MenuItem
        $mi.Style = $Window.FindResource([Windows.Controls.MenuItem])
        $mi.Header = [string]$o.name + $(if ([string]$o.id -eq $cur) { '   ✓' } else { '' })
        $mi.Tag = [string]$o.id
        $mi.Add_Click({ param($s2, $e2)
            $id = [string]$s2.Tag
            [void](Sync-State)
            $acc = Get-Acc $id
            if ($acc -and [Windows.MessageBox]::Show((T 'shared.confirm' $acc.name), 'Claude Switch', 'YesNo', 'Question') -ne 'Yes') { return }
            [void](Get-Setting 'settingsMaster' ''); $script:State.settings.settingsMaster = $id; Save-State
            Show-SharedMaster
            if ($acc) {
                try { [void](Sync-SharedSettings -Force); Show-Result (T 'shared.done' $acc.name) $true; Wait-Pump 1600; $ui.Overlay.Visibility = 'Collapsed' }
                catch { Write-Log "Reglages partages : $_"; Show-Result $_.Exception.Message $false }
            }
        })
        [void]$m.Items.Add($mi)
    }
    $m.PlacementTarget = $s; $m.IsOpen = $true
})

$ui.BtnLang.Add_Click({ param($s, $e)
    $m = New-Object Windows.Controls.ContextMenu
    $m.Style = $Window.FindResource([Windows.Controls.ContextMenu])
    foreach ($code in $script:Langs.Keys) {
        $mi = New-Object Windows.Controls.MenuItem
        $mi.Style = $Window.FindResource([Windows.Controls.MenuItem])
        $mi.Header = New-LangLabel $code $(if ($code -eq $script:Lang) { '   ✓' } else { '' })
        $mi.Tag = $code
        $mi.Add_Click({ param($s2, $e2) Set-Language $s2.Tag })
        [void]$m.Items.Add($mi)
    }
    $m.PlacementTarget = $s; $m.IsOpen = $true
})

# --- Boutons fenetre / reglages ---
$ui.TitleBar.Add_MouseLeftButtonDown({ $Window.DragMove() })
$ui.BtnClose.Add_Click({ $Window.Close() })
$ui.BtnMin.Add_Click({ $Window.WindowState = 'Minimized' })
$ui.BtnAdd.Add_Click({ Open-Dialog $null })
$ui.BusyClose.Add_Click({ $ui.Overlay.Visibility = 'Collapsed' })
# Un resultat affiche (pas une attente en cours) se ferme aussi d'un clic n'importe ou : jamais bloque
$ui.Overlay.Add_MouseLeftButtonUp({ if ($ui.BusyIcon.Visibility -eq 'Visible' -and $ui.BusySpinner.Visibility -ne 'Visible') { $ui.Overlay.Visibility = 'Collapsed' } })
$ui.BtnLog.Add_Click({ if (Test-Path $LogFile) { Start-Process notepad.exe $LogFile } })
$ui.BtnFolder.Add_Click({ Start-Process explorer.exe $Root })
$ui.ToggleCode.Add_Click({ Set-SwitchCode ([bool]$ui.ToggleCode.IsChecked); Render-Accounts })
$ui.ToggleHistory.Add_Click({ Set-ShareHistory ([bool]$ui.ToggleHistory.IsChecked); Render-Accounts })
$ui.ToggleUpdates.Add_Click({ Set-UpdateCheck ([bool]$ui.ToggleUpdates.IsChecked); if ($ui.ToggleUpdates.IsChecked) { Start-UpdateCheck } })
$ui.ToggleClose.Add_Click({ [void](Sync-State); $script:State.settings.closeAfter = [bool]$ui.ToggleClose.IsChecked; Save-State })
$ui.ToggleConfirm.Add_Click({ [void](Sync-State); [void](Get-Setting 'confirmClose' $true); $script:State.settings.confirmClose = [bool]$ui.ToggleConfirm.IsChecked; Save-State })
$ui.ToggleNotify.Add_Click({ [void](Sync-State); [void](Get-Setting 'notifyCode' $true); $script:State.settings.notifyCode = [bool]$ui.ToggleNotify.IsChecked; Save-State })
$ui.ToggleTray.Add_Click({
    [void](Sync-State)
    [void](Get-TraySetting)
    $script:State.settings.tray = [bool]$ui.ToggleTray.IsChecked
    Save-State
    Show-Hotkey
    $ui.ToggleNotify.IsEnabled = $script:State.settings.tray; $ui.ToggleNotify.Opacity = $(if ($script:State.settings.tray) { 1 } else { 0.5 })
    $ui.ToggleNotifyQuota.IsEnabled = $ui.ToggleNotify.IsEnabled; $ui.ToggleNotifyQuota.Opacity = $ui.ToggleNotify.Opacity
    try { Set-TrayEnabled $script:State.settings.tray } catch { Write-Log "Icone : $_" }
})
# La bulle vit dans le meme programme que l'icone pres de l'horloge : l'allumer allume l'icone
# La bulle vit dans le meme programme que l'icone pres de l'horloge : l'allumer allume l'icone
function Set-BubbleEnabled([bool]$on) {
    [void](Sync-State); [void](Get-Setting 'bubble' $false)
    $script:State.settings.bubble = $on; $ui.ToggleBubble.IsChecked = $on
    if ($on -and -not (Get-TraySetting)) {
        $script:State.settings.tray = $true; $ui.ToggleTray.IsChecked = $true
        Save-State
        try { Set-TrayEnabled $true } catch { Write-Log "Icone : $_" }
        Show-Hotkey
        $ui.ToggleNotify.IsEnabled = $true; $ui.ToggleNotify.Opacity = 1; $ui.ToggleNotifyQuota.IsEnabled = $true; $ui.ToggleNotifyQuota.Opacity = 1
    } else { Save-State }
}
$ui.ToggleBubble.Add_Click({ Set-BubbleEnabled ([bool]$ui.ToggleBubble.IsChecked) })

# --- Cosmetique : allure du compagnon (le compagnon se refait tout seul) et theme (la fenetre se
#     relance pour le prendre) ---
function New-CosmeticCard([string]$tag, [double]$height, [bool]$selected) {
    $b = New-Object Windows.Controls.Border; $b.Width = 132; $b.Height = $height; $b.Margin = '0,0,8,8'; $b.CornerRadius = 14; $b.Cursor = 'Hand'
    $b.Background = Brush '#211C2B'; $b.BorderThickness = 2; $b.BorderBrush = Brush $(if ($selected) { '#FF8CC8' } else { '#211C2B' })
    $b.Tag = $tag
    $b.Add_MouseEnter({ param($s, $e) $s.Background = Brush '#29233A' })
    $b.Add_MouseLeave({ param($s, $e) $s.Background = Brush '#211C2B' })
    return $b
}
function New-CosmeticLabel([string]$text, [bool]$selected) {
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.HorizontalAlignment = 'Center'; $t.FontSize = 12.5
    $t.Foreground = Brush $(if ($selected) { '#F2EEF8' } else { '#CFC6E0' }); if ($selected) { $t.FontWeight = 'SemiBold' }
    return $t
}
function Render-Cosmetics {
    [void](Sync-State)
    if (-not (Get-Setting 'styleTabSeen' $false)) { $script:State.settings.styleTabSeen = $true; Save-State; Update-NavDots }
    Render-CosmeticOptions
    $ui.StyleOff.Visibility = $(if (Get-Setting 'bubble' $false) { 'Collapsed' } else { 'Visible' })
    $cur = [string](Get-Setting 'companionStyle' 'blob')
    $acc = Get-Acc $script:State.desktopActive
    $col = $(if ($acc) { [string]$acc.color } else { Convert-ThemeHex '#FF8CC8' })
    $ui.StyleList.Children.Clear()
    foreach ($s in $CompStyles) {
        $b = New-CosmeticCard $s 132 ($s -eq $cur)
        $sp = New-Object Windows.Controls.StackPanel
        try { [void]$sp.Children.Add((New-CompPreview $s $col)) } catch { Write-Log "Apercu du compagnon ($s) : $_" }
        [void]$sp.Children.Add((New-CosmeticLabel (T "style.$s") ($s -eq $cur)))
        $b.Child = $sp
        $b.Add_MouseLeftButtonUp({ param($x, $e)
            [void](Sync-State); [void](Get-Setting 'companionStyle' 'blob')
            $script:State.settings.companionStyle = [string]$x.Tag; Save-State
            Render-Cosmetics
        })
        [void]$ui.StyleList.Children.Add($b)
    }
    $curTheme = [string](Get-Setting 'theme' 'prune')
    $ui.ThemeList.Children.Clear()
    foreach ($name in $Themes.Keys) {
        $sel = $name -eq $curTheme
        $b = New-CosmeticCard $name 104 $sel
        $sp = New-Object Windows.Controls.StackPanel
        # Petite fenetre aux couleurs du theme : fond, carte, bouton, texte
        $mock = New-Object Windows.Controls.Border; $mock.Height = 58; $mock.Margin = '10,10,10,7'; $mock.CornerRadius = 9
        $mock.Background = AccBrush (Convert-ThemeHex '#16131D' $name); $mock.BorderBrush = AccBrush (Convert-ThemeHex '#332C42' $name); $mock.BorderThickness = 1
        $mg = New-Object Windows.Controls.Grid
        $card = New-Object Windows.Controls.Border; $card.Height = 22; $card.CornerRadius = 6; $card.Margin = '7,7,7,0'; $card.VerticalAlignment = 'Top'
        $card.Background = AccBrush (Convert-ThemeHex '#211C2B' $name)
        $line = New-Object Windows.Controls.Border; $line.Height = 4; $line.Width = 40; $line.CornerRadius = 2; $line.HorizontalAlignment = 'Left'; $line.Margin = '7,0,0,0'
        $line.Background = AccBrush (Convert-ThemeHex '#F2EEF8' $name); $card.Child = $line
        $pill = New-Object Windows.Controls.Border; $pill.Height = 11; $pill.Width = 34; $pill.CornerRadius = 5.5; $pill.HorizontalAlignment = 'Right'; $pill.VerticalAlignment = 'Bottom'; $pill.Margin = '0,0,8,7'
        $pill.Background = AccBrush (Convert-ThemeHex '#FF8CC8' $name)
        $dot = New-Object Windows.Controls.Border; $dot.Height = 4; $dot.Width = 26; $dot.CornerRadius = 2; $dot.HorizontalAlignment = 'Left'; $dot.VerticalAlignment = 'Bottom'; $dot.Margin = '8,0,0,10'
        $dot.Background = AccBrush (Convert-ThemeHex '#9C93AE' $name)
        foreach ($el in $card, $pill, $dot) { [void]$mg.Children.Add($el) }
        $mock.Child = $mg
        [void]$sp.Children.Add($mock)
        [void]$sp.Children.Add((New-CosmeticLabel (T "theme.$name") $sel))
        $b.Child = $sp
        $b.Add_MouseLeftButtonUp({ param($x, $e)
            [void](Sync-State); [void](Get-Setting 'theme' 'prune')
            if ([string]$script:State.settings.theme -eq [string]$x.Tag) { return }
            $script:State.settings.theme = [string]$x.Tag; Save-State
            # Les couleurs sont posees au chargement : une nouvelle fenetre s'ouvre a la meme place, sur cet
            # onglet ; celle-ci se ferme des que l'autre est affichee (pas d'ecran vide entre les deux)
            $script:ThemeReady = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, 'Local\ClaudeSwitchThemeReady')
            [void]$script:ThemeReady.Reset()
            Start-AppProcess ('-View style -At {0},{1},{2},{3}' -f [int]$Window.Left, [int]$Window.Top, [int]$Window.ActualWidth, [int]$Window.ActualHeight)
            $script:ThemeWaitStart = Get-Date
            $script:ThemeWait = New-Object Windows.Threading.DispatcherTimer; $script:ThemeWait.Interval = [TimeSpan]::FromMilliseconds(120)
            $script:ThemeWait.Add_Tick({
                if ($script:ThemeReady.WaitOne(0) -or ((Get-Date) - $script:ThemeWaitStart).TotalSeconds -gt 15) { $script:ThemeWait.Stop(); $Window.Close() }
            })
            $script:ThemeWait.Start()
        })
        [void]$ui.ThemeList.Children.Add($b)
    }
}
$ui.BtnStyleEnable.Add_Click({ Set-BubbleEnabled $true; Render-Cosmetics })
$BackImage = Join-Path $Root 'fond'
function Get-BackImagePath { @(Get-ChildItem -Path "$BackImage.*" -File -ErrorAction SilentlyContinue | Select-Object -First 1 | ForEach-Object { $_.FullName })[0] }
# Pose le fond choisi derriere toute la fenetre (le cadre arrondi le decoupe)
function Select-BackImage {
    $ofd = New-Object Microsoft.Win32.OpenFileDialog
    $ofd.Title = T 'style.back.pick'
    $ofd.Filter = 'Images|*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp'
    if (-not $ofd.ShowDialog($Window)) { return $false }
    Get-ChildItem -Path "$BackImage.*" -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    Copy-Item -LiteralPath $ofd.FileName ($BackImage + [IO.Path]::GetExtension($ofd.FileName).ToLower()) -Force
    $script:BackBmpPath = $null
    return $true
}
# Pastille de choix (halo, ancrage, fond)
function New-CosmeticPill([string]$text, [string]$tag, [bool]$selected, [scriptblock]$onPick, [string]$glyph = '') {
    $b = New-Object Windows.Controls.Border; $b.CornerRadius = 15; $b.Padding = '12,6'; $b.Margin = '0,0,6,6'; $b.Cursor = 'Hand'; $b.Tag = $tag
    $b.Background = Brush '#211C2B'; $b.BorderThickness = 1.5; $b.BorderBrush = Brush $(if ($selected) { '#FF8CC8' } else { '#332C42' })
    $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'
    if ($glyph) { $g = New-Object Windows.Controls.TextBlock; $g.Text = $glyph; $g.FontFamily = 'Segoe MDL2 Assets'; $g.FontSize = 12; $g.Margin = '0,1,7,0'; $g.VerticalAlignment = 'Center'; $g.Foreground = Brush $(if ($selected) { '#FF8CC8' } else { '#9C93AE' }); [void]$sp.Children.Add($g) }
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = 12; $t.VerticalAlignment = 'Center'
    $t.Foreground = Brush $(if ($selected) { '#F2EEF8' } else { '#CFC6E0' }); if ($selected) { $t.FontWeight = 'SemiBold' }
    [void]$sp.Children.Add($t); $b.Child = $sp
    $b.Add_MouseEnter({ param($s, $e) $s.Background = Brush '#29233A' })
    $b.Add_MouseLeave({ param($s, $e) $s.Background = Brush '#211C2B' })
    $b.Add_MouseLeftButtonUp($onPick)
    return $b
}
function Set-CosmeticSetting([string]$name, $value, $default) {
    [void](Sync-State); [void](Get-Setting $name $default)
    $script:State.settings.$name = $value; Save-State
}
function Set-WindowBackground {
    $mode = [string](Get-Setting 'background' 'plain')
    $bg = Convert-ThemeHex '#16131D'
    $brush = $null
    if ($mode -in 'gradient', 'animated') {
        # De la couleur A a la couleur B (assombries pour que tout reste lisible)
        $ca = Get-MixColor $bg ([string](Get-Setting 'gradA' (Convert-ThemeHex '#FF8CC8'))) 0.34
        $cb = Get-MixColor $bg ([string](Get-Setting 'gradB' '#8CC8FF')) 0.3
        $g = New-Object Windows.Media.LinearGradientBrush; $g.StartPoint = '0,0'; $g.EndPoint = '1,1'
        $g.GradientStops.Add((New-Object Windows.Media.GradientStop($ca, 0)))
        $g.GradientStops.Add((New-Object Windows.Media.GradientStop((Get-MixColor $bg $bg 0), 0.5)))
        $g.GradientStops.Add((New-Object Windows.Media.GradientStop($cb, 1)))
        $brush = $g
    } elseif ($mode -eq 'image' -and ($img = Get-BackImagePath)) {
        try {
            if ($script:BackBmpPath -ne $img) {
                $bi = New-Object Windows.Media.Imaging.BitmapImage
                $bi.BeginInit(); $bi.CacheOption = 'OnLoad'; $bi.DecodePixelWidth = 1200
                $bi.StreamSource = New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($img)); $bi.EndInit(); $bi.Freeze()
                $script:BackBmp = $bi; $script:BackBmpPath = $img
            }
            $bi = $script:BackBmp
            # Image + voile de la couleur du fond ; zoom et cadrage reglables
            $veil = [Math]::Max(0, [Math]::Min(95, [int](Get-Setting 'imgVeil' 70)))
            $zoom = [Math]::Max(100, [Math]::Min(300, [int](Get-Setting 'imgZoom' 100))) / 100.0
            $px = [Math]::Max(0, [Math]::Min(100, [int](Get-Setting 'imgX' 50))) / 100.0; $py = [Math]::Max(0, [Math]::Min(100, [int](Get-Setting 'imgY' 50))) / 100.0
            $dg = New-Object Windows.Media.DrawingGroup
            $r = New-Object Windows.Rect(0, 0, $bi.PixelWidth, $bi.PixelHeight)
            $dg.Children.Add((New-Object Windows.Media.ImageDrawing($bi, $r)))
            $vb = New-Object Windows.Media.SolidColorBrush((Get-MixColor $bg $bg 0 ([int]($veil * 2.55))))
            $dg.Children.Add((New-Object Windows.Media.GeometryDrawing($vb, $null, (New-Object Windows.Media.RectangleGeometry($r)))))
            $brush = New-Object Windows.Media.DrawingBrush($dg); $brush.Stretch = 'UniformToFill'
            # Partie de l'image montree (zoom) ; UniformToFill la cadre ensuite au centre
            $sz = 1 / $zoom
            $brush.Viewbox = New-Object Windows.Rect(((1 - $sz) * $px), ((1 - $sz) * $py), $sz, $sz)
            # Sans zoom, le cadrage choisit quelle partie de l'image depasse
            $brush.AlignmentX = $(if ($px -lt 0.34) { 'Left' } elseif ($px -gt 0.66) { 'Right' } else { 'Center' })
            $brush.AlignmentY = $(if ($py -lt 0.34) { 'Top' } elseif ($py -gt 0.66) { 'Bottom' } else { 'Center' })
        } catch { Write-Log "Fond : $_" }
    }
    $ui.RootBorder.Background = $(if ($brush) { $brush } else { $Window.FindResource('Bg') })
}
$GradSwatches = @('#FF8CC8', '#B79CFF', '#8CC8FF', '#8CEBD7', '#F5E08A', '#FFB38A', '#FF7A8A', '#FFFFFF', '#16131D')
function Render-CosmeticOptions {
    # Couleur du compagnon + halo
    $ui.GlowList.Children.Clear()
    $cur = [string](Get-Setting 'companionGlow' 'acc'); if ($cur -eq 'off') { $cur = 'acc' }
    foreach ($o in 'acc', 'theme', 'rainbow') {
        [void]$ui.GlowList.Children.Add((New-CosmeticPill (T "style.glow.$o") $o ($o -eq $cur) { param($s, $e) Set-CosmeticSetting 'companionGlow' ([string]$s.Tag) 'acc'; Render-Cosmetics }))
    }
    $halo = [bool](Get-Setting 'companionHalo' $true) -and [string](Get-Setting 'companionGlow' 'acc') -ne 'off'
    [void]$ui.GlowList.Children.Add((New-CosmeticPill (T 'style.halo') 'halo' $halo {
        param($s, $e)
        $on = -not ([bool](Get-Setting 'companionHalo' $true) -and [string](Get-Setting 'companionGlow' 'acc') -ne 'off')
        if ([string](Get-Setting 'companionGlow' 'acc') -eq 'off') { Set-CosmeticSetting 'companionGlow' 'acc' 'acc' }
        Set-CosmeticSetting 'companionHalo' $on $true; Render-Cosmetics
    } $(if ($halo) { [string][char]0xE73E } else { [string][char]0xE711 })))
    # Fond
    $ui.BackList.Children.Clear()
    $cur = [string](Get-Setting 'background' 'plain'); if ($cur -eq 'animated') { $cur = 'gradient' }
    foreach ($o in @(@('plain', [string][char]0xE91F), @('gradient', [string][char]0xE790), @('image', [string][char]0xEB9F))) {
        [void]$ui.BackList.Children.Add((New-CosmeticPill (T "style.back.$($o[0])") $o[0] ($o[0] -eq $cur) {
            param($s, $e)
            $m = [string]$s.Tag
            if ($m -eq 'image' -and -not (Get-BackImagePath) -and -not (Select-BackImage)) { return }
            Set-CosmeticSetting 'background' $m 'plain'; Set-WindowBackground; Render-Cosmetics
        } $o[1]))
    }
    # Degrade : couleur de depart et d'arrivee
    $ui.GradPanel.Visibility = $(if ($cur -in 'gradient', 'animated') { 'Visible' } else { 'Collapsed' })
    foreach ($pair in @(@($ui.GradFrom, 'gradA', (Convert-ThemeHex '#FF8CC8')), @($ui.GradTo, 'gradB', '#8CC8FF'))) {
        $list = $pair[0]; $key = $pair[1]; $sel = [string](Get-Setting $key $pair[2])
        $list.Children.Clear()
        foreach ($h in @($GradSwatches + $(if ($GradSwatches -notcontains $sel) { $sel }))) {
            $e = New-Object Windows.Shapes.Ellipse; $e.Width = 24; $e.Height = 24; $e.Margin = '0,0,7,6'; $e.Cursor = 'Hand'
            $e.Fill = AccBrush $h; $e.Stroke = Brush $(if ($h -eq $sel) { '#F2EEF8' } else { '#332C42' }); $e.StrokeThickness = $(if ($h -eq $sel) { 2.5 } else { 1.5 })
            $e.Tag = "$key|$h"
            $e.Add_MouseLeftButtonUp({ param($s, $ev) $k, $v = ([string]$s.Tag).Split('|'); Set-CosmeticSetting $k $v ''; Set-WindowBackground; Render-CosmeticOptions })
            [void]$list.Children.Add($e)
        }
    }
    # Image : voile, zoom, cadrage
    $ui.ImgPanel.Visibility = $(if ($cur -eq 'image') { 'Visible' } else { 'Collapsed' })
    $script:ImgSliding = $true
    $ui.ImgVeil.Value = [int](Get-Setting 'imgVeil' 70); $ui.ImgZoom.Value = [int](Get-Setting 'imgZoom' 100)
    $ui.ImgX.Value = [int](Get-Setting 'imgX' 50); $ui.ImgY.Value = [int](Get-Setting 'imgY' 50)
    $script:ImgSliding = $false
}
# Reglages de l'image : appliques en direct, enregistres un instant apres
$script:ImgSave = New-Object Windows.Threading.DispatcherTimer; $script:ImgSave.Interval = [TimeSpan]::FromMilliseconds(500)
$script:ImgSave.Add_Tick({ $script:ImgSave.Stop(); Save-State })
foreach ($pair in @(@('ImgVeil', 'imgVeil'), @('ImgZoom', 'imgZoom'), @('ImgX', 'imgX'), @('ImgY', 'imgY'))) {
    $ui[$pair[0]].Tag = $pair[1]
    $ui[$pair[0]].Add_ValueChanged({ param($s, $e)
        if ($script:ImgSliding) { return }
        [void](Get-Setting ([string]$s.Tag) 0); $script:State.settings.([string]$s.Tag) = [int]$s.Value
        Set-WindowBackground
        $script:ImgSave.Stop(); $script:ImgSave.Start()
    })
}
$ui.BtnBackImg.Add_Click({ if (Select-BackImage) { $script:BackBmpPath = $null; Set-CosmeticSetting 'background' 'image' 'plain'; Set-WindowBackground; Render-Cosmetics } })
$Window.Add_KeyDown({ param($s, $e)
    if ($e.Key -eq 'Escape') {
        if ($ui.Confirm.Visibility -eq 'Visible') { $ui.Confirm.Visibility = 'Collapsed' }
        elseif ($ui.Dialog.Visibility -eq 'Visible') { $ui.Dialog.Visibility = 'Collapsed' }
        elseif ($ui.ViewAccounts.Visibility -ne 'Visible' -and $ui.NavBar.Visibility -eq 'Visible') { Set-View 'ViewAccounts'; Render-Accounts }
        else { $Window.Close() }
    }
    if ($e.Key -eq 'Return' -and $ui.Dialog.Visibility -eq 'Visible') { $ui.DlgOk.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
    elseif ($e.Key -eq 'Return' -and $ui.ViewOnboard.Visibility -eq 'Visible' -and -not ($e.OriginalSource -is [Windows.Controls.Button])) { $ui.GuideNext.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
    # Touches 1 a 9 : bascule sur le compte de cette position dans la liste
    if ($script:CapturingHotkey -or $ui.ViewAccounts.Visibility -ne 'Visible') { return }
    if ($ui.Dialog.Visibility -eq 'Visible' -or $ui.Confirm.Visibility -eq 'Visible' -or $ui.Overlay.Visibility -eq 'Visible') { return }
    if ([Windows.Input.Keyboard]::Modifiers -ne 'None') { return }
    if ("$($e.Key)" -match '^(D|NumPad)([1-9])$') {
        $accs = @($script:State.accounts)
        $n = [int]$Matches[2]
        if ($n -le $accs.Count) { $e.Handled = $true; Start-SwitchUi $accs[$n - 1] }
    }
})

# Rafraichit la fenetre si l'icone (ou un raccourci) a change l'etat pendant qu'elle est ouverte
$stateTimer = New-Object Windows.Threading.DispatcherTimer
$stateTimer.Interval = [TimeSpan]::FromSeconds(1)
$stateTimer.Add_Tick({
    if ($script:Switching -or $script:CapturingHotkey) { return }
    if ($ui.Dialog.Visibility -eq 'Visible' -or $ui.Confirm.Visibility -eq 'Visible' -or $ui.Overlay.Visibility -eq 'Visible') { return }
    if ($ui.ViewAccounts.Visibility -ne 'Visible') {
        $script:DotTick = ($script:DotTick + 1) % 10
        if ($script:DotTick -eq 0) { try { Update-CodeSess; Update-NavDots } catch { Write-Log "Pastilles : $_" } }
        return
    }
    if (Sync-State) { Render-Accounts; return }
    # Etat des sessions Claude Code : toutes les 2 s, cartes redessinees seulement s'il a change
    $script:SessTick = -not $script:SessTick
    if (-not $script:SessTick) { return }
    $old = $script:CodeSessSig
    Update-CodeSess
    if ($script:CodeSessSig -ne $old) { Render-Accounts }
})

# --- Quoi de neuf : apres une mise a jour, on affiche une fois les nouveautes ---
$script:WhatsNew = $false
$lastSeen = [string](Get-Setting 'lastSeenVersion' '')
$script:NotesSince = $lastSeen
if ($lastSeen -ne $AppVersion) {
    # Plusieurs versions sautees (PC eteint, mises a jour ignorees) : on les resume toutes
    $missed = @(Get-VersionNotes $lastSeen)
    if (-not (Test-NotesWorthShowing $missed)) {
        # Petites corrections seulement : pas de bandeau (elles restent dans les notes de patch)
    } elseif ($lastSeen -and ($missed.Count -gt 1)) {
        $script:WhatsNew = $true; $script:NewsDot = $true
        # Juste un titre et le lien vers les notes de patch : le detail est sur leur page
        $ui.UpdateText.Text = T 'whatsnew.since' $lastSeen
        $ui.UpdateNotes.Visibility = 'Collapsed'
        $ui.BtnAllNotes.Visibility = 'Visible'
        $ui.BtnUpdate.Content = T 'update.ok'
        $ui.UpdateBar.Visibility = 'Visible'
    } elseif ($lastSeen -and $script:LocalNotes) {
        $script:WhatsNew = $true; $script:NewsDot = $true
        $ui.UpdateText.Text = T 'whatsnew.title' $AppVersion
        $ui.UpdateNotes.Visibility = 'Collapsed'
        $ui.BtnAllNotes.Visibility = 'Visible'
        $ui.BtnUpdate.Content = T 'update.ok'
        $ui.UpdateBar.Visibility = 'Visible'
    }
    [void](Sync-State); [void](Get-Setting 'lastSeenVersion' ''); $script:State.settings.lastSeenVersion = $AppVersion; Save-State
}
# Reglages Claude Code partages : rattrape une modification du compte principal faite depuis
try { [void](Sync-SharedSettings) } catch { Write-Log "Reglages partages : $_" }
try { Set-WindowBackground } catch { Write-Log "Fond : $_" }
$Window.Add_ContentRendered({ Update-NavDots; if ($View -eq 'style') { Set-View 'ViewStyle'; Render-Cosmetics }
    if ($At) {
        $ev = $null
        try { if ([Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchThemeReady', [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() } } catch {}
        if ($script:WindowMutex) { try { [void]$script:WindowMutex.WaitOne(10000) } catch [Threading.AbandonedMutexException] {} }
    }
})
if ($At -match '^(-?\d+),(-?\d+),(\d+),(\d+)$') {
    $Window.WindowStartupLocation = 'Manual'; $Window.Left = [int]$Matches[1]; $Window.Top = [int]$Matches[2]; $Window.Width = [int]$Matches[3]; $Window.Height = [int]$Matches[4]
}

# Une mise a jour n'a pas demarre et l'ancienne version a ete remise : on le dit une fois
if (Test-Path $SkipFile) {
    try {
        $lines = @([IO.File]::ReadAllLines($SkipFile))
        if ($lines.Count -eq 1 -and $lines[0].Trim()) {
            $script:WhatsNew = $true; $script:NewsDot = $true
            $ui.UpdateText.Text = T 'rollback.title' $lines[0].Trim()
            $ui.UpdateNotes.Text = T 'rollback.text'
            $ui.UpdateNotes.Visibility = 'Visible'
            $ui.BtnUpdate.Content = T 'update.ok'
            $ui.UpdateBar.Visibility = 'Visible'
            [IO.File]::AppendAllText($SkipFile, "`r`nvu")
        }
    } catch {}
}

# Nouvelle version qui vient d'etre installee : sa fenetre s'affiche, la mise a jour est confirmee
$Window.Add_ContentRendered({
    if (Test-Path $PendingFile) { Remove-Item $PendingFile -Force -ErrorAction SilentlyContinue; Write-Log "Version $AppVersion demarree correctement" }
})

# Menage des sauvegardes en arriere-plan ; la place occupee s'affiche sur « Dossier des sessions »
function Start-BackupCleanup {
    try {
        $ps = [PowerShell]::Create()
        [void]$ps.AddScript($CleanupScript.ToString()).AddArgument($BackupRoot).AddArgument($Root).AddArgument(30)
        $script:Cleanup = @{ Ps = $ps; Handle = $ps.BeginInvoke() }
    } catch { Write-Log "Menage des sauvegardes : $_"; return }
    $t = New-Object Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromMilliseconds(500)
    $t.Add_Tick({ param($s, $e)
        if (-not $script:Cleanup.Handle.IsCompleted) { return }
        $s.Stop()
        try {
            $r = @($script:Cleanup.Ps.EndInvoke($script:Cleanup.Handle))[0]
            if ($r.Removed) { Write-Log "Menage : $($r.Removed) sauvegarde(s) de plus de 30 jours supprimee(s)" }
            $mb = $r.Size / 1MB
            $txt = $(if ($mb -ge 1024) { '{0:0.0} Go' -f ($mb / 1024) } else { '{0:0} Mo' -f $mb })
            $ui.BtnFolder.ToolTip = T 'backup.size' $txt
        } catch { Write-Log "Menage des sauvegardes : $_" }
        $script:Cleanup.Ps.Dispose()
    })
    $t.Start()
}

if ($script:State.accounts.Count -eq 0) { Show-Guide $true } else { Set-View 'ViewAccounts'; Render-Accounts }
Start-UpdateCheck
Start-BackupCleanup
$stateTimer.Start()
# Icone active par defaut : raccourci de demarrage (re)cree, icone lancee si absente
if ((Get-TraySetting) -and $script:State.accounts.Count -gt 0) { try { Set-TrayEnabled $true } catch { Write-Log "Icone : $_" } }

# Windows garde en cache l'icone d'un raccourci par chemin de fichier : quand l'icone change,
# on la copie sous un nouveau nom (empreinte du fichier) et on y fait pointer nos raccourcis.
function Update-ShortcutIcons {
    $ico = Join-Path $AppDir 'ClaudeSwitch.ico'
    if (-not (Test-Path $ico)) { return }
    $iconDir = Join-Path $Root 'icons'
    New-Item -ItemType Directory -Force -Path $iconDir | Out-Null
    $stamped = Join-Path $iconDir ('ClaudeSwitch-' + (Get-FileHash $ico -Algorithm MD5).Hash.Substring(0, 8).ToLower() + '.ico')
    if (-not (Test-Path $stamped)) { Copy-Item $ico $stamped -Force }
    $sh = New-Object -ComObject WScript.Shell
    $me = Join-Path $AppDir 'ClaudeSwitch.ps1'
    $changed = $false
    foreach ($dir in [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('Startup')) {
        foreach ($f in Get-ChildItem $dir -Filter 'Claude Switch*.lnk' -ErrorAction SilentlyContinue) {
            $l = $sh.CreateShortcut($f.FullName)
            if ($l.Arguments -notlike "*$me*") { continue }
            if ($l.IconLocation -ne "$stamped,0") { $l.IconLocation = "$stamped,0"; $l.Save(); $changed = $true }
        }
    }
    Get-ChildItem $iconDir -Filter '*.ico' | Where-Object { $_.FullName -ne $stamped } | Remove-Item -Force -ErrorAction SilentlyContinue
    if ($changed) { try { Start-Process ie4uinit.exe -ArgumentList '-show' -WindowStyle Hidden } catch {} }
}
try { Update-ShortcutIcons } catch { Write-Log "Icones des raccourcis : $_" }

# Outil de verification (outils\Snapshot.ps1) : chaque ecran est enregistre en PNG, hors de l'ecran
if ($env:CLAUDESWITCH_SNAPSHOT) {
    $Window.WindowStartupLocation = 'Manual'; $Window.Left = -30000; $Window.Top = -30000; $Window.ShowInTaskbar = $false
    $Window.Add_ContentRendered({
        function Save-Snap([string]$name) {
            # laisse finir les animations du XAML (interrupteurs) avant la capture
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt 300) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 15 }
            $Window.UpdateLayout()
            $c = $Window.Content
            $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]$c.ActualWidth, [int]$c.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
            $bmp.Render($c)
            $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
            $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
            $fs = [IO.File]::Create((Join-Path $env:CLAUDESWITCH_SNAPSHOT "$script:Lang-$name.png"))
            try { $enc.Save($fs) } finally { $fs.Close() }
        }
        try {
            if ($script:State.accounts.Count) {
                Save-Snap 'comptes'
                Set-View 'ViewSettings'; Save-Snap 'reglages'
                $ui.ViewSettings.Children[1].ScrollToEnd(); Save-Snap 'reglages2'; Set-View 'ViewAccounts'
                Open-Dialog $null; Save-Snap 'ajout'; $ui.Dialog.Visibility = 'Collapsed'
                Show-Notes; Save-Snap 'notes'; Set-View 'ViewAccounts'
                Set-View 'ViewStyle'; Render-Cosmetics; Save-Snap 'style'; $ui.StyleScroll.ScrollToBottom(); $ui.StyleScroll.UpdateLayout(); Save-Snap 'style2'; $ui.StyleScroll.ScrollToTop(); Set-View 'ViewAccounts'
                # Bandeau de mise a jour (exemple : la version actuelle vue depuis la precedente)
                $kv = $AppVersion; $AppVersion = '1.16.0'
                $ui.UpdateText.Text = T 'update.available.v' $localManifest.version; $ui.BtnUpdate.Content = T 'update.install'
                $ui.UpdateNotes.Text = Get-UpdateSummary $localManifest 0; $ui.UpdateNotes.Visibility = 'Visible'; $ui.BtnAllNotes.Visibility = 'Visible'
                $ui.UpdateBar.Visibility = 'Visible'; Save-Snap 'maj'; $ui.UpdateBar.Visibility = 'Collapsed'; $AppVersion = $kv
                Open-Dialog @($script:State.accounts)[1]; Save-Snap 'modifier'; $ui.Dialog.Visibility = 'Collapsed'
                # Nom de la conversation a l'ouverture d'un terminal (fenetre a part : rendue hors ecran)
                $nd = New-TerminalNameDialog @($script:State.accounts)[0] 'ClaudeSwitch · 4 déc. 18:15'
                $nc = $nd.Window.Content; $nd.Window.Content = $null
                $nc.Measure((New-Object Windows.Size(380, [double]::PositiveInfinity))); $nc.Arrange((New-Object Windows.Rect(0, 0, 380, $nc.DesiredSize.Height))); $nc.UpdateLayout()
                $nb = New-Object Windows.Media.Imaging.RenderTargetBitmap(380, [int]$nc.DesiredSize.Height, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $nb.Render($nc)
                $ne = New-Object Windows.Media.Imaging.PngBitmapEncoder; $ne.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($nb))
                $nf = [IO.File]::Create((Join-Path $env:CLAUDESWITCH_SNAPSHOT "$script:Lang-nom-terminal.png")); try { $ne.Save($nf) } finally { $nf.Close() }
                Show-Guide $false
            } else { Show-Guide $true }
            for ($i = 1; $i -le (Get-GuideCount); $i++) { Set-GuideStep $i; Save-Snap "guide$i" }
        } catch { Write-Log "Snapshot : $_" }
        $Window.Close()
    })
}
# Une autre ouverture de l'app demande la fenetre : on la ramene devant
if ($script:WindowShowEv) {
    $showTimer = New-Object Windows.Threading.DispatcherTimer
    $showTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $showTimer.Add_Tick({
        if (-not $script:WindowShowEv.WaitOne(0)) { return }
        if ($Window.WindowState -eq 'Minimized') { $Window.WindowState = 'Normal' }
        $Window.Topmost = $true; [void]$Window.Activate(); $Window.Topmost = $false
    })
    $showTimer.Start()
}
$Window.ShowDialog() | Out-Null
if ($script:WindowMutex) { try { $script:WindowMutex.ReleaseMutex() } catch {} }
# Theme change : la fenetre revient aussitot, avec ses nouvelles couleurs
if ($script:Relaunch) { Start-AppProcess $script:Relaunch }
