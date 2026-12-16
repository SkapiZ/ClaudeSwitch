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
param([switch]$Next, [string]$Account, [switch]$Tray, [switch]$LoadOnly, [string]$Focus, [string]$View, [string]$At, [switch]$Standby)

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
# Morceaux de l'app (fichiers ClaudeSwitch.*.ps1 a cote de celui-ci), charges dans la meme portee
$AppParts = 'ClaudeSwitch.Updates.ps1', 'ClaudeSwitch.Sessions.ps1', 'ClaudeSwitch.Compagnon.ps1', 'ClaudeSwitch.Duo.ps1', 'ClaudeSwitch.Icone.ps1'
function Get-AppPart([string]$name) {
    $f = Join-Path $AppDir $name
    if (-not (Test-Path -LiteralPath $f)) { throw "Fichier de l'app manquant : $name" }
    return $f
}
# Dossier d'installation : celui choisi a l'installation (retenu dans les applis de Windows), sinon celui par defaut
$AppRegKey  = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Uninstall\ClaudeSwitch'
$InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\ClaudeSwitch'
try {
    $v = [string][Microsoft.Win32.Registry]::GetValue($AppRegKey, 'InstallLocation', $null)
    if ($v -and (Test-Path -LiteralPath (Join-Path $v 'ClaudeSwitch.ps1'))) { $InstallDir = $v.TrimEnd('\') }
} catch {}
$Root       = $(if ($env:CLAUDESWITCH_ROOT) { $env:CLAUDESWITCH_ROOT } else { Join-Path $env:LOCALAPPDATA 'ClaudeSwitch' })
$StateFile  = Join-Path $Root 'state.json'
$DeskStash  = Join-Path $Root 'desktop'
# Dossiers Claude Code des comptes : hors d'AppData. Claude Desktop est un paquet Windows (MSIX) : a travers
# une jonction placee dans AppData\Local, il ne peut creer aucun sous-dossier (et Windows ne renvoie pas
# d'erreur). Une conversation dans un nouveau projet n'etait alors pas enregistree.
$OldCodeRoot = Join-Path $Root 'code'   # versions <= 1.52.5, voir Move-CodeDirs
$CodeRoot   = $(if ($env:CLAUDESWITCH_ROOT) { $OldCodeRoot } else { Join-Path $env:USERPROFILE '.claudeswitch\code' })
$BackupRoot = Join-Path $Root 'backups'
$AvatarRoot = Join-Path $Root 'avatars'
$LogFile    = Join-Path $Root 'switch.log'
$PendingFile = Join-Path $Root 'update-pending.json'   # mise a jour pas encore confirmee (voir Rollback.ps1)
$UpdateRepo  = 'SkapiZ/ClaudeSwitch'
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
# Erreur imprevue (dans un clic, une animation...) : message et ligne du script ou elle est nee
function Format-CrashInfo($ex) {
    $where = ''
    for ($e = $ex; $e; $e = $e.InnerException) {
        if ($e -is [Management.Automation.IContainsErrorRecord] -and $e.ErrorRecord.InvocationInfo -and $e.ErrorRecord.InvocationInfo.ScriptName) {
            $ii = $e.ErrorRecord.InvocationInfo; $where = " ($(Split-Path $ii.ScriptName -Leaf):$($ii.ScriptLineNumber))"
        }
        $ex = $e
    }
    return ($ex.Message -replace '\s+', ' ').Trim() + $where
}
# Moteur d'affichage de Windows (WPF) tombe, souvent a cause du pilote graphique : UCEERR_RENDERTHREADFAILURE.
# La meme panne sort aussi en "Memoire insuffisante" (OutOfMemoryException), selon l'endroit ou WPF la voit.
# Le processus ne peut plus rien dessiner, seul un redemarrage le repare.
function Test-RenderDeath($ex) {
    for ($e = $ex; $e; $e = $e.InnerException) { if ($e -is [OutOfMemoryException] -or $e.HResult -eq 0x88980406 -or $e.Message -match 'UCEERR_RENDERTHREADFAILURE') { return $true } }
    return $false
}
# Pour le journal : est-ce nous, ou tout le PC, qui manque de memoire ?
function Get-MemoryInfo {
    try {
        $p = [Diagnostics.Process]::GetCurrentProcess()
        $os = Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 3 -ErrorAction Stop
        return "app $([int]($p.PrivateMemorySize64 / 1MB)) Mo, $($p.HandleCount) handles ; PC : $([int]($os.FreePhysicalMemory / 1KB)) Mo de RAM libres, $([int]($os.FreeVirtualMemory / 1KB)) Mo avec le fichier d'echange"
    } catch { return 'inconnue' }
}
$RenderFile = Join-Path $Root 'affichage.txt'   # dates (UTC) des dernieres pannes d'affichage
function Get-RenderDeaths([double]$minutes) {
    $now = [DateTime]::UtcNow
    $t = @(try { [IO.File]::ReadAllLines($RenderFile) } catch {})
    return @($t | Where-Object { $_ -match '^\d{15,19}$' } | Where-Object { [Math]::Abs(($now - [DateTime][long]$_).TotalMinutes) -lt $minutes })
}
# Note une panne ; $false = trop de pannes de suite, inutile de redemarrer encore
function Add-RenderDeath {
    $l = @(Get-RenderDeaths 1440) + [string][DateTime]::UtcNow.Ticks
    try { [IO.File]::WriteAllLines($RenderFile, [string[]]$l) } catch { return $false }
    return (@(Get-RenderDeaths 10).Count -lt 3)
}
# Filet de securite : une erreur imprevue est notee au journal au lieu de fermer l'app
function Register-CrashNet([string]$who) {
    $script:CrashWho = $who
    # Panne d'affichage depuis moins de 24 h : dessin sans la carte graphique
    if (@(Get-RenderDeaths 1440).Count) {
        [Windows.Media.RenderOptions]::ProcessRenderMode = [Windows.Interop.RenderMode]::SoftwareOnly
        Write-Log "Affichage sans la carte graphique ($who) : panne recente"
    }
    [Windows.Threading.Dispatcher]::CurrentDispatcher.Add_UnhandledException({ param($s, $e)
        $e.Handled = $true
        # La meme panne revient a chaque dessin : notee une seule fois
        if (Test-RenderDeath $e.Exception) { if ($script:RenderDead) { return }; $script:RenderDead = $true }
        Write-Log "ERREUR rattrapee ($script:CrashWho) : $(Format-CrashInfo $e.Exception)"
    })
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
            $text = [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8)
            # Lecteur JSON de .NET : 5 fois plus rapide que ConvertFrom-Json sur ce gros fichier (~35 ms au lieu
            # de ~180 ms, a chaque lancement de l'app, de l'icone ou d'une bascule)
            $d = $null
            try {
                Add-Type -AssemblyName System.Web.Extensions
                $js = New-Object Web.Script.Serialization.JavaScriptSerializer; $js.MaxJsonLength = 64MB
                $d = $js.DeserializeObject($text)
            } catch { $d = $null }
            if ($d -is [Collections.IDictionary]) {
                foreach ($lang in $d.Keys) {
                    if ($lang -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$' -or $d[$lang] -isnot [Collections.IDictionary]) { continue }
                    if (-not $script:Langs.Contains($lang)) { $script:Langs[$lang] = @{} }
                    foreach ($e in $d[$lang].GetEnumerator()) { $script:Langs[$lang][[string]$e.Key] = [string]$e.Value }
                }
            } else {
                $j = $text | ConvertFrom-Json
                foreach ($p in $j.PSObject.Properties) {
                    if ($p.Name -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$') { continue }
                    if (-not $script:Langs.Contains($p.Name)) { $script:Langs[$p.Name] = @{} }
                    foreach ($q in $p.Value.PSObject.Properties) { $script:Langs[$p.Name][$q.Name] = [string]$q.Value }
                }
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

# Claude installe en paquet Windows (MSIX, l'installeur actuel et le Microsoft Store)
function New-MsixInstall([string]$name, [string]$family, [string]$location, [string]$appId) {
    $suffix = $family.Split('_')[-1]
    $exe = $null
    if ($location) {
        $exe = Get-Item -LiteralPath (Join-Path $location 'app\claude.exe') -ErrorAction SilentlyContinue
        if (-not $exe) { $exe = Get-ChildItem -LiteralPath $location -Recurse -Filter 'claude.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 }
    }
    if (-not $appId) { $appId = 'Claude' }
    return [pscustomobject]@{
        Kind        = 'msix'
        ProcPattern = "*\WindowsApps\$($name)_*_$suffix\*"
        Launch      = "shell:AppsFolder\$family!$appId"
        Exe         = $(if ($exe) { $exe.FullName } else { $null })
        # Donnees : Claude-Data\<nom du paquet en minuscules>_<suffixe> (claude_pzs8sxrjxfjjc pour le site,
        # anthropicpbc.claude_fnn82j28hfe8t pour le Microsoft Store), sinon le dossier virtualise du paquet
        Candidates  = @(
            (Join-Path $env:LOCALAPPDATA "Claude-Data\$($name.ToLower())_$suffix"),
            (Join-Path $env:LOCALAPPDATA "Packages\$family\LocalCache\Roaming\Claude")
        )
    }
}
# Paquets Windows de Claude connus : celui du site (Claude) et celui du Microsoft Store (AnthropicPBC.Claude)
$ClaudePackageNames = @('Claude', 'AnthropicPBC.Claude')
# Claude installe en programme classique (claude.exe donne)
function New-ClassicInstall([string]$exe) {
    $dir = Split-Path $exe
    # Installeur Squirrel : claude.exe lance app-<version>\claude.exe, dans le meme dossier
    if ((Split-Path $dir -Leaf) -like 'app-*') { $dir = Split-Path $dir; $top = Join-Path $dir 'claude.exe'; if (Test-Path -LiteralPath $top) { $exe = $top } }
    return [pscustomobject]@{
        Kind        = 'classic'
        ProcPattern = $dir + '\*'
        Launch      = $exe
        Exe         = $exe
        Candidates  = @((Join-Path $env:APPDATA 'Claude'))
    }
}
# Chemin d'un claude.exe -> installation (paquet ou classique). $null pour Claude Code (claude.exe en
# ligne de commande, sans les fichiers de l'app a cote).
function ConvertFrom-ClaudeExe([string]$exe) {
    if (-not $exe) { return $null }
    if ($exe -match '\\WindowsApps\\(([^\\_]+)_[^\\]*__([a-z0-9]+))\\') {
        $root = $exe.Substring(0, $exe.IndexOf($Matches[1]) + $Matches[1].Length)
        $appId = $null
        try { $appId = ([xml][IO.File]::ReadAllText((Join-Path $root 'AppxManifest.xml'))).Package.Applications.Application | Select-Object -First 1 -ExpandProperty Id } catch {}
        return (New-MsixInstall $Matches[2] "$($Matches[2])_$($Matches[3])" $root $appId)
    }
    $dir = Split-Path $exe
    if (-not ((Test-Path -LiteralPath (Join-Path $dir 'resources\app.asar')) -or (Test-Path -LiteralPath (Join-Path $dir 'Update.exe')) -or @(Get-ChildItem -LiteralPath $dir -Directory -Filter 'app-*' -ErrorAction SilentlyContinue).Count)) { return $null }
    return (New-ClassicInstall $exe)
}

# Plusieurs pistes, de la plus sure a la plus large : sur certains PC le paquet n'est pas vu par
# Get-AppxPackage (module Appx en panne, autre nom de paquet) ou Claude est installe ailleurs.
$script:InstallWhyLogged = $false
function Find-ClaudeInstall {
    $why = @()
    # 1. Paquet Windows : un nom connu (site ou Microsoft Store), sinon tout paquet « Claude » qui contient
    #    l'app (le Store signe avec son propre editeur : le nom d'Anthropic n'y est pas toujours)
    $pkg = $null
    try {
        $pkgs = @(foreach ($n in $ClaudePackageNames) { Get-AppxPackage -Name $n -ErrorAction Stop })
        if (-not $pkgs) { $pkgs = @(Get-AppxPackage -ErrorAction Stop | Where-Object { $_.Name -like '*Claude*' -and -not $_.IsFramework -and $_.InstallLocation -and (Test-Path -LiteralPath (Join-Path $_.InstallLocation 'app\claude.exe')) }) }
        # Les deux installes : celui qui tourne, sinon le plus recent
        if ($pkgs.Count -gt 1) {
            $run = @(Get-CimInstance Win32_Process -Filter "Name = 'claude.exe'" -Property ExecutablePath -ErrorAction SilentlyContinue | ForEach-Object ExecutablePath)
            $pkg = @($pkgs | Where-Object { $loc = $_.InstallLocation; $run | Where-Object { $_ -and $_.StartsWith($loc, [StringComparison]::OrdinalIgnoreCase) } }) | Select-Object -First 1
            if (-not $pkg) { $pkg = $pkgs | Sort-Object { try { [version]$_.Version } catch { [version]'0.0' } } -Descending | Select-Object -First 1 }
        } elseif ($pkgs) { $pkg = $pkgs[0] }
    } catch { $why += "Get-AppxPackage : $($_.Exception.Message)" }
    if ($pkg) {
        $appId = $null
        try { $appId = ((Get-AppxPackageManifest $pkg).Package.Applications.Application | Select-Object -First 1).Id } catch {}
        return (New-MsixInstall $pkg.Name $pkg.PackageFamilyName $pkg.InstallLocation $appId)
    }
    # 2. Claude ouvert en ce moment : son chemin dit comment il est installe
    # (Get-Process en plus : sur certains PC, Windows ne donne pas le chemin d'une app du Store par WMI)
    $paths = @(Get-CimInstance Win32_Process -Filter "Name = 'claude.exe'" -Property ExecutablePath -ErrorAction SilentlyContinue | ForEach-Object ExecutablePath) +
             @(Get-Process -Name 'claude' -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Path } catch {} })
    foreach ($x in @($paths | Where-Object { $_ } | Sort-Object -Unique)) {
        $i = ConvertFrom-ClaudeExe $x
        if ($i) { return $i }
        $why += "ignore : $x"
    }
    # 3. Dossiers connus d'une installation classique
    foreach ($exe in @(
        (Join-Path $env:LOCALAPPDATA 'AnthropicClaude\claude.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Claude\Claude.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\claude-desktop\Claude.exe'),
        (Join-Path $env:ProgramFiles 'Claude\Claude.exe'),
        (Join-Path $env:ProgramFiles 'AnthropicClaude\claude.exe')
    )) { if (Test-Path -LiteralPath $exe) { return (New-ClassicInstall $exe) } }
    # 4. Raccourci « Claude » du menu Demarrer (pour cet utilisateur ou pour tous)
    try {
        $sh = New-Object -ComObject WScript.Shell
        foreach ($m in [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('CommonPrograms')) {
            foreach ($f in @(Get-ChildItem -LiteralPath $m -Recurse -Filter 'Claude.lnk' -ErrorAction SilentlyContinue)) {
                $t = $sh.CreateShortcut($f.FullName).TargetPath
                if ($t -and $t -like '*claude.exe' -and (Test-Path -LiteralPath $t)) { $i = ConvertFrom-ClaudeExe $t; if ($i) { return $i } }
            }
        }
    } catch {}
    # 5. Dossier de donnees d'un paquet Claude connu, sans le paquet lui-meme (Appx en panne)
    foreach ($n in $ClaudePackageNames) {
        $pk = @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter "$($n)_*" -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^$([regex]::Escape($n))_[a-z0-9]+$" }) | Select-Object -First 1
        if ($pk) { return (New-MsixInstall $n $pk.Name $null $null) }
    }
    # Introuvable : ce qui a ete essaye, une fois par lancement (pour comprendre depuis le journal)
    if (-not $script:InstallWhyLogged) {
        $script:InstallWhyLogged = $true
        $seen = @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter '*laude*' -ErrorAction SilentlyContinue | ForEach-Object Name)
        Write-Log ("Claude Desktop introuvable (paquets $($ClaudePackageNames -join '/'), Claude ouvert, AnthropicClaude, Programs, menu Demarrer)" + $(if ($seen) { ' ; Packages : ' + ($seen -join ', ') } else { '' }) + $(if ($why) { ' ; ' + ($why -join ' ; ') } else { '' }))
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

# Sort d'AppData les dossiers Claude Code crees par les versions <= 1.52.5 (voir $CodeRoot). C'est un simple
# changement de nom : tout passe, ou rien (fichier ouvert : on reessaie a la prochaine bascule). Une jonction
# reste a l'ancien endroit pour les terminaux deja ouverts et les chemins notes par Claude Code.
function Move-CodeDirs {
    if ($OldCodeRoot -eq $CodeRoot) { return }
    foreach ($a in @($script:State.accounts)) {
        $old = Join-Path $OldCodeRoot $a.id; $new = Join-Path $CodeRoot $a.id
        if (-not $a.codeDir -or ([string]$a.codeDir).TrimEnd('\') -ne $old) { continue }
        try {
            if ((Test-Path -LiteralPath $old) -and -not (Test-Junction $old)) {
                if (Test-Path -LiteralPath $new) { throw "$new existe deja" }
                New-Item -ItemType Directory -Force -Path $CodeRoot | Out-Null
                [IO.Directory]::Move($old, $new)
            }
            $a.codeDir = $new
            Save-State
            if ($script:State.settings.switchCode -and $script:State.codeActive -eq $a.id) { Set-CodeEnv $new }
            Write-Log "Dossier Claude Code de $($a.name) : $old -> $new"
        } catch { Write-Log "Dossier Claude Code de $($a.name) pas encore deplace : $($_.Exception.Message)"; continue }
        try { if ((Test-Path -LiteralPath $new) -and -not (Test-Path -LiteralPath $old)) { New-Item -ItemType Junction -Path $old -Target $new | Out-Null } }
        catch { Write-Log "Lien $old : $_" }
    }
}

# Au demarrage de l'app : seulement si aucun Claude ne tourne et qu'aucune bascule n'est en cours
function Start-CodeDirsMove {
    if ($OldCodeRoot -eq $CodeRoot -or @(Get-Process -Name 'claude' -ErrorAction SilentlyContinue).Count) { return }
    $lock = New-Object Threading.Mutex($false, 'Local\ClaudeSwitchSwitching'); $got = $false
    try {
        try { $got = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }
        if ($got) { [void](Sync-State); Move-CodeDirs }
    } finally { if ($got) { $lock.ReleaseMutex() }; $lock.Dispose() }
}

function Switch-Code($target) {
    Move-CodeDirs   # Claude est ferme a ce moment d'une bascule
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
# Couleur d'un nouveau compte : la premiere qu'aucun autre n'a (apres un retrait, le nombre de comptes
# redonnait une couleur deja prise)
function Get-NextColor {
    $used = @($script:State.accounts | ForEach-Object { [string]$_.color })
    $free = @($Palette | Where-Object { $used -notcontains $_ })
    if ($free.Count) { return $free[0] }
    return $Palette[@($script:State.accounts).Count % $Palette.Count]
}
function Add-Account([string]$name, [string]$email, [string]$color, [bool]$isCurrent) {
    [void](Sync-State)
    $id = New-Id
    $first = ($script:State.accounts.Count -eq 0)
    $shareAll = Test-HistoryAllShared
    $acc = [pscustomobject]@{
        id      = $id
        name    = $name
        email   = $email
        color   = $(if ($color) { $color } else { Get-NextColor })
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
            $link = Join-Path $OldCodeRoot $acc.id   # jonction laissee par Move-CodeDirs
            if (Test-Junction $link) { [IO.Directory]::Delete($link) }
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
try { Start-CodeDirsMove } catch { Write-Log "Dossiers Claude Code : $_" }

. (Get-AppPart 'ClaudeSwitch.Updates.ps1')

. (Get-AppPart 'ClaudeSwitch.Sessions.ps1')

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

. (Get-AppPart 'ClaudeSwitch.Compagnon.ps1')
. (Get-AppPart 'ClaudeSwitch.Duo.ps1')

# Clic sur une notification : ramener la fenetre de la session, puis s'arreter
if ($Focus) {
    # Un lien claudeswitch: peut venir de n'importe quelle page web : il ne decide de rien d'autre
    # (pas de bascule de compte, pas d'icone, pas de vue choisie), meme si des options s'y sont glissees
    $Next = $false; $Account = ''; $Tray = $false; $At = ''; $View = ''; $Standby = $false
    if ($Focus -match '^claudeswitch:update/?$') { $View = 'update' }   # la fenetre s'ouvre et installe (version signee seulement)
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
        Show-Loader (T 'load.switch' $t.name)
        Invoke-Switch $t { param($m) Set-LoaderText $m }
        Hide-Loader
        if ($script:SwitchWarning) { Show-Toast ((T 'sw.toast' $t.name) + "`n`n" + (T 'sw.attention' $script:SwitchWarning)) 10 }
        else { Show-Toast ((T 'sw.toast' $t.name) + $(if ($script:SwitchNote) { "`n$($script:SwitchNote)" } else { '' })) $(if ($script:SwitchNote) { 4 } else { 2 }) }
    }
    catch { Hide-Loader; Write-Log "ERREUR : $_"; Show-Toast (T 'sw.fail' $_.Exception.Message) 8 }
    exit
}

# ---------------------------------------------------------------------
#  Icone pres de l'horloge (zone de notification)
#  Un processus "-Tray" lance a l'ouverture de session (dossier Demarrage).
# ---------------------------------------------------------------------
$TrayLink     = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Switch (icône).lnk'
# Copie d'essai qui teste la fenetre (CLAUDESWITCH_WINTEST) : ses propres signaux, jamais ceux de l'app installee
$NameSfx = $(if ($env:CLAUDESWITCH_ROOT -and $env:CLAUDESWITCH_WINTEST) { '-essai' } else { '' })
$TrayMutexName = 'Local\ClaudeSwitchTray' + $NameSfx
$TrayQuitName = 'Local\ClaudeSwitchTrayQuit' + $NameSfx
$WindowQuitName = 'Local\ClaudeSwitchWindowQuit' + $NameSfx
$WindowShowName = 'Local\ClaudeSwitchWindowShow' + $NameSfx
$WindowVisibleName = 'Local\ClaudeSwitchWindowVisible' + $NameSfx   # existe tant qu'une fenetre est a l'ecran
$WindowReadyName = 'Local\ClaudeSwitchWindowReady' + $NameSfx   # cree quand la fenetre est vraiment dessinee (fin du chargement)
$AutoUpdFile = Join-Path $Root 'fenetre-maj.txt'   # l'icone demande a la fenetre preparee de se mettre a jour
# Demande pour la fenetre deja ouverte (ou preparee en avance) : quel ecran montrer
function Set-WindowRequest([string]$view) { try { [IO.File]::WriteAllText((Join-Path $Root 'fenetre-demande.txt'), $view) } catch {} }
function Get-WindowRequest {
    $f = Join-Path $Root 'fenetre-demande.txt'
    if (-not (Test-Path $f)) { return '' }
    $v = ''; try { $v = ([IO.File]::ReadAllText($f)).Trim(); Remove-Item $f -Force } catch {}
    return $v
}
function Grant-Foreground {
    try {
        if (-not ('CS.Fg' -as [type])) { Add-Type -Name Fg -Namespace CS -MemberDefinition '[DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int p);' }
        [void][CS.Fg]::AllowSetForegroundWindow(-1)
    } catch {}
}
# Ouvre la fenetre : si elle existe deja (ouverte, ou preparee en avance par l'icone), on la montre
# tout de suite au lieu de lancer un nouveau PowerShell (~2,5 s)
function Open-AppWindow([string]$view = '') {
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting($WindowShowName, [ref]$ev)) {
        Grant-Foreground
        if ($view) { Set-WindowRequest $view }
        [void]$ev.Set(); $ev.Dispose(); return
    }
    Show-Loader (T 'load.app') 0 15 $WindowReadyName
    Start-AppProcess $(if ($view) { "-View $view" } else { '' })
}
$NotifTestName = 'Local\ClaudeSwitchNotifTest'
function New-TestToastXml {
    $e = { param($t) [Security.SecurityElement]::Escape([string]$t) }
    '<toast launch="claudeswitch:open" activationType="protocol"><visual><binding template="ToastGeneric"><text>' + (& $e (T 'notif.test.title')) + '</text><text>' + (& $e (T 'notif.test.body')) + '</text></binding></visual></toast>'
}

function Get-TraySetting { [bool](Get-Setting 'tray' $true) }


function Start-AppProcess([string]$extra) {
    Start-Process -FilePath $PsExe -WindowStyle Hidden -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $AppDir 'ClaudeSwitch.ps1')`" $extra"
}

function Test-TrayRunning {
    $m = $null
    if ([Threading.Mutex]::TryOpenExisting($TrayMutexName, [ref]$m)) { $m.Dispose(); return $true }
    return $false
}

# Demande a l'icone en cours de se fermer (elle verifie chaque seconde)
function Stop-Tray {
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting($TrayQuitName, [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() }
}
# Quitter Claude Switch : la fenetre ouverte se ferme aussi (elle verifie 4 fois par seconde)
function Stop-AppWindow {
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting($WindowQuitName, [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() }
}

function Set-TrayEnabled([bool]$on) {
    # Copie d'essai (dossier de donnees a part) : jamais le raccourci de demarrage ni l'icone de l'utilisateur
    if ($env:CLAUDESWITCH_ROOT) { return }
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

# Icone pres de l'horloge : sa partie est dans ClaudeSwitch.Icone.ps1
# (exit dans un fichier charge avec . ne sort que de ce fichier : on sort de l'app ici)
if ($Tray) {
    . (Get-AppPart 'ClaudeSwitch.Icone.ps1')
    exit
}

# ---------------------------------------------------------------------
#  Interface
# ---------------------------------------------------------------------
# L'app vit dans son dossier d'installation. Lancee depuis ailleurs (Telechargements, dossier dezippe...),
# elle ouvre l'installation (choix du dossier, menage du dossier telecharge), qui la relance depuis la-bas.
# Un dossier de developpement (.git) n'est jamais concerne.
if ($AppDir -ne $InstallDir -and -not (Test-Path (Join-Path $AppDir '.git')) -and -not $env:CLAUDESWITCH_ROOT) {
    try {
        Write-Log "Lancee depuis $AppDir (installee dans $InstallDir) : installation proposee"
        Start-Process -FilePath $PsExe -WindowStyle Hidden -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $AppDir 'Install.ps1')`""
        exit
    } catch { Write-Log "Installation impossible depuis $AppDir, l'app reste ici : $_" }
}

# Une seule fenetre a la fois : si elle est deja ouverte, on la ramene devant et on s'arrete.
# On attend un peu avant d'abandonner : apres une mise a jour, l'ancienne version lance la nouvelle
# juste avant de se fermer. Les essais (tests, captures) ont leur propre dossier : pas concernes.
if ((-not $env:CLAUDESWITCH_ROOT -or $NameSfx) -and -not $env:CLAUDESWITCH_SNAPSHOT) {
    $script:WindowMutex = New-Object Threading.Mutex($false, ('Local\ClaudeSwitchWindow' + $NameSfx))
    $mine = $false
    # Relance apres un changement de theme : l'ancienne fenetre reste ouverte jusqu'a ce que celle-ci soit
    # prete, elle rend la main a ce moment-la
    if ($At) { $mine = $true }
    else { try { $mine = $script:WindowMutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true } }
    if (-not $mine -and $Standby) {
        # Fenetre preparee : si une fenetre existe deja, pas besoin d'en preparer une. Mais apres une mise a
        # jour silencieuse, l'ancienne fenetre se ferme juste apres nous avoir lancee : on lui laisse le temps.
        try { $mine = $script:WindowMutex.WaitOne(8000) } catch [Threading.AbandonedMutexException] { $mine = $true }
        if (-not $mine) { exit }
    }
    if (-not $mine) {
        # La fenetre deja ouverte a le droit de passer devant (c'est l'utilisateur qui vient de cliquer)
        Grant-Foreground
        if ($View) { Set-WindowRequest $View }
        $ev = $null
        if ([Threading.EventWaitHandle]::TryOpenExisting($WindowShowName, [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() }
        try { $mine = $script:WindowMutex.WaitOne(4000) } catch [Threading.AbandonedMutexException] { $mine = $true }
        if (-not $mine) { exit }
    }
    $script:WindowShowEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, $WindowShowName)
    # Fenetre preparee : une demande "montrer" restee d'une fenetre precedente ne la concerne pas
    if ($Standby) { [void]$script:WindowShowEv.Reset() }
    if (-not $Standby) { $script:WindowVisibleEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, $WindowVisibleName) }
    $script:WindowQuitEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, $WindowQuitName)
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
# Fenetre opaque (une fenetre transparente fait recopier toute l'image a chaque animation : 15 % d'un
# coeur au repos, des ralentissements sur un portable). Coins arrondis par Windows 11 ; carres sur Windows 10
$script:RoundCorners = [Environment]::OSVersion.Version.Build -ge 22000
# Identite propre dans la barre des taches (la meme que le raccourci du menu Demarrer et les notifications) :
# sinon Windows range la fenetre avec PowerShell et montre son icone bleue a la place de la notre
try {
    Add-Type -Name Dwm -Namespace CS -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr h, int a, ref int v, int s); [DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string id);'
    [void][CS.Dwm]::SetCurrentProcessExplicitAppUserModelID($ToastAppId)
} catch { Write-Log "Identite de la fenetre : $_" }
$Window.Add_SourceInitialized({
    if (-not $script:RoundCorners) { return }
    try {
        $v = 2; [void][CS.Dwm]::DwmSetWindowAttribute((New-Object Windows.Interop.WindowInteropHelper($Window)).Handle, 33, [ref]$v, 4)
    } catch {}
})
foreach ($node in $Xaml.SelectNodes('//*')) {
    foreach ($attr in @($node.Attributes)) { if ($attr.LocalName -eq 'Name') { $ui[$attr.Value] = $Window.FindName($attr.Value) } }
}
if (-not $script:RoundCorners) { $ui.RootBorder.CornerRadius = 0 }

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
$script:UpdRef = 'main'
$AppVersion = '0.0.0'
$script:LocalNotes = ''
# Copie de developpement (dossier git) : revenir a une ancienne version ecraserait les sources
$script:IsDevCopy = Test-Path (Join-Path $AppDir '.git')
# Notes de version dans la langue choisie (notesI18n), sinon en anglais, sinon "notes" (francais)
# Nouveautes : les 6 dernieres versions (ou toutes celles pas encore vues), puis "Voir plus" par paquets de 8
function Show-Notes {
    $script:NewsDot = $false; Update-NavDots
    $ui.NotesList.Children.Clear()
    $script:NotesAll = @(Get-VersionNotes ''); $script:NotesShown = 0
    $unseen = 0; if ($script:NotesSince) { $unseen = @($script:NotesAll | Where-Object { [version]$_.Version -gt [version]$script:NotesSince }).Count }
    Add-NotesBatch ([Math]::Max(6, $unseen))
    Set-View 'ViewNotes'
}
function Add-NotesBatch([int]$count) {
    $old = @($ui.NotesList.Children | Where-Object { $_.Tag -eq 'more' }); foreach ($o in $old) { $ui.NotesList.Children.Remove($o) }
    $lastSeen = $script:NotesSince
    foreach ($h in @($script:NotesAll | Select-Object -Skip $script:NotesShown -First $count)) {
        $script:NotesShown++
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
    $left = $script:NotesAll.Count - $script:NotesShown
    if ($left -gt 0) {
        $more = New-Object Windows.Controls.Button; $more.Tag = 'more'
        $more.Style = $Window.FindResource('GhostBtn'); $more.Padding = '14,6'; $more.Margin = '0,2,0,8'; $more.HorizontalAlignment = 'Center'
        $more.Content = T 'notes.more' $left
        $more.Add_Click({ Add-NotesBatch 8 })
        [void]$ui.NotesList.Children.Add($more)
    }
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
# Version affichee dans Parametres > Applications, a jour apres une mise a jour
if ($AppDir -eq $InstallDir -and -not $env:CLAUDESWITCH_ROOT) {
    try {
        $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Uninstall\ClaudeSwitch', $true)
        if ($k) { if ([string]$k.GetValue('DisplayVersion') -ne $AppVersion) { $k.SetValue('DisplayVersion', $AppVersion) }; $k.Dispose() }
    } catch {}
}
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
                if ($View -eq 'update' -and -not $script:UpdAuto) { $script:UpdAuto = $true; Install-Update }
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
            [IO.File]::WriteAllBytes((Join-Path $tmp $f), (Get-UpdateBytes $f))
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
        # Silencieuse : la nouvelle version revient cachee (fenetre preparee) et le compagnon le dira.
        # Sinon la fenetre se rouvre sur la page ou on etait.
        $relArgs = ''
        if ($script:SilentUpd) {
            $relArgs = '-Standby'
            [void](Sync-State); [void](Get-Setting 'updateJustDone' ''); $script:State.settings.updateJustDone = [string]$r.version; Save-State
        } else {
            $cv = @{ ViewSettings = 'settings'; ViewStyle = 'style'; ViewNotes = 'notes' }.GetEnumerator() | Where-Object { $ui[$_.Key].Visibility -eq 'Visible' } | Select-Object -First 1
            if ($cv) { $relArgs = "-View $($cv.Value)" }
        }
        $newApp = Start-Process -FilePath $PsExe -PassThru -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $AppDir 'ClaudeSwitch.ps1')`" $relArgs" -WindowStyle Hidden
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
        # Silencieuse : rien a l'ecran ; l'icone l'annoncera normalement a la prochaine verification
        if ($script:SilentUpd) { $ui.Overlay.Visibility = 'Collapsed'; $script:SilentUpd = $false }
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

# Onglets : ordre de la barre du bas (Journal et Dossier sont dans les reglages)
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
    if ($view -eq 'ViewSettings' -and $script:SettingsDirty) { Update-SettingsView }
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
        $script:EditColor = Get-NextColor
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
        if (((Get-Date) - $q.At).TotalMinutes -ge 10 -and $sessAgo -notcontains $qAgo) { & $addRun ('  ·  ' + (T 'quota.read.ago' $qAgo)) '#9890AE' }
        $tip = T 'quota.tip' (Format-Ago $q.At)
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
            # Liste d'etapes de Claude : ou il en est (3/7 · etape en cours)
            $pc = Format-PlanCount $s.Plan
            if ($pc -and $s.Status -eq 'busy') {
                $rp = New-Object Windows.Documents.Run("  ·  $pc"); $rp.Foreground = Brush '#B79CFF'; $rp.FontWeight = [Windows.FontWeights]::SemiBold; $tx.Inlines.Add($rp)
                if ($s.Plan.Current) { $rc = New-Object Windows.Documents.Run("  $($s.Plan.Current)"); $rc.Foreground = Brush '#9890AE'; $tx.Inlines.Add($rc) }
                $row.ToolTip = (Get-SessionLine $s) + "`n" + (@($s.Plan.Items | ForEach-Object { $(if ($_.Status -eq 'completed') { [string][char]0x2713 } elseif ($_.Status -eq 'in_progress') { [string][char]0x25B8 } else { [string][char]0x00B7 }) + ' ' + $_.Text }) -join "`n") + "`n" + (T 'status.click')
            }
            # Terminee : depuis quand, pour savoir si c'est tout frais ou deja ancien
            if ($s.Status -eq 'done' -and $s.Since) { $r3 = New-Object Windows.Documents.Run('  ·  ' + (T 'quota.ago' (Format-Ago $s.Since))); $r3.Foreground = Brush '#9890AE'; $tx.Inlines.Add($r3) }
            # Ou elle tourne (terminal, VS Code, app) : seulement dans l'info-bulle, la place va au nom
            [Windows.Controls.Grid]::SetColumn($tx, 1); [void]$rg.Children.Add($tx)
            $row.Child = $rg
            [void]$box.Children.Add($row)
            # Ce qu'il demande (attend) ou le debut de sa reponse (fini)
            $det = $(if ($s.Reply) { if ($s.Status -eq 'waiting') { $(if ($s.Reply.Ask) { $s.Reply.Ask } else { $s.Reply.Last }) } elseif ($s.Status -eq 'done') { $s.Reply.Last } })
            if ($det) {
                $dtb = New-Object Windows.Controls.TextBlock; $dtb.FontSize = 11; $dtb.Margin = '14,0,0,2'; $dtb.TextTrimming = 'CharacterEllipsis'; $dtb.FontStyle = 'Italic'
                $dtb.Text = $det; $dtb.ToolTip = $det; $dtb.Foreground = Brush $(if ($s.Status -eq 'waiting') { '#E8B896' } else { '#9890AE' })
                [void]$box.Children.Add($dtb)
            }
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
        $Window.Cursor = [Windows.Input.Cursors]::Wait; $s.Cursor = [Windows.Input.Cursors]::Wait
        Show-Loader (T 'load.conv') 150
        try { $s.ContextMenu = New-TerminalMenu (Get-Acc $s.Tag) } finally { Hide-Loader; $Window.Cursor = $null; $s.Cursor = [Windows.Input.Cursors]::Hand }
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
function New-TerminalNameDialog($acc, [string]$default, [string]$title = '', [string]$hintText = '', [string]$okText = '') {
    $w = New-Object Windows.Window
    $w.WindowStyle = 'None'; $w.AllowsTransparency = $true; $w.Background = [Windows.Media.Brushes]::Transparent
    $w.SizeToContent = 'Height'; $w.Width = 380; $w.ResizeMode = 'NoResize'; $w.ShowInTaskbar = $false
    if ($Window.IsVisible) { $w.Owner = $Window; $w.WindowStartupLocation = 'CenterOwner' } else { $w.WindowStartupLocation = 'CenterScreen' }
    $w.FontFamily = $Window.FontFamily
    $bd = New-Object Windows.Controls.Border
    $bd.Background = Brush '#211C2B'; $bd.BorderBrush = Brush '#3F3754'; $bd.BorderThickness = 1; $bd.CornerRadius = 12; $bd.Padding = 18
    $sp = New-Object Windows.Controls.StackPanel
    $tt = New-Object Windows.Controls.TextBlock; $tt.Text = $(if ($title) { $title } else { T 'term.name.title' $acc.name }); $tt.Foreground = Brush '#F2EEF8'; $tt.FontSize = 14; $tt.FontWeight = 'SemiBold'; $tt.TextWrapping = 'Wrap'
    $hint = New-Object Windows.Controls.TextBlock; $hint.Text = $(if ($hintText) { $hintText } else { T 'term.name.hint' }); $hint.Foreground = Brush '#9C93AE'; $hint.FontSize = 11; $hint.TextWrapping = 'Wrap'; $hint.Margin = '0,4,0,10'
    $tb = New-Object Windows.Controls.TextBox; $tb.Text = $default; $tb.FontSize = 13; $tb.Padding = '8,6'
    $tb.Background = Brush '#2C2539'; $tb.Foreground = Brush '#F2EEF8'; $tb.CaretBrush = Brush '#F2EEF8'; $tb.BorderBrush = Brush '#4A4060'
    $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; $row.HorizontalAlignment = 'Right'; $row.Margin = '0,14,0,0'
    $cancel = New-Object Windows.Controls.Button; $cancel.Content = T 'dlg.cancel'; $cancel.Style = $Window.FindResource('GhostBtn'); $cancel.Padding = '14,6'; $cancel.IsCancel = $true
    $ok = New-Object Windows.Controls.Button; $ok.Content = $(if ($okText) { $okText } else { T 'term.name.open' }); $ok.Style = $Window.FindResource('GhostBtn'); $ok.Padding = '14,6'; $ok.Margin = '8,0,0,0'; $ok.IsDefault = $true
    # Les gestionnaires passent par la fenetre recue en parametre : $w n'existe plus quand ils s'executent
    $ok.Add_Click({ param($s) ([Windows.Window]::GetWindow($s)).DialogResult = $true })
    [void]$row.Children.Add($cancel); [void]$row.Children.Add($ok)
    foreach ($c in $tt, $hint, $tb, $row) { [void]$sp.Children.Add($c) }
    $bd.Child = $sp; $w.Content = $bd
    $w.Tag = $tb
    $w.Add_MouseLeftButtonDown({ param($s) try { $s.DragMove() } catch {} })
    $w.Add_ContentRendered({ param($s) [void]$s.Tag.Focus(); $s.Tag.SelectAll() })
    return [pscustomobject]@{ Window = $w; Box = $tb }
}
function Read-TerminalName($acc, [string]$default, [string]$title = '', [string]$hintText = '', [string]$okText = '') {
    $d = New-TerminalNameDialog $acc $default $title $hintText $okText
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
# Titre de section dans un menu (pas cliquable)
function New-MenuSection([string]$text, [bool]$first = $false) {
    $tb = New-Object Windows.Controls.TextBlock; $tb.Text = $text.ToUpper(); $tb.FontSize = 10.5; $tb.FontWeight = 'SemiBold'; $tb.Foreground = Brush '#9890AE'
    $mi = New-Object Windows.Controls.MenuItem; $mi.Header = $tb; $mi.IsEnabled = $false; $mi.Cursor = [Windows.Input.Cursors]::Arrow
    $mi.Style = $Window.FindResource([Windows.Controls.MenuItem]); $mi.Margin = $(if ($first) { '0' } else { '0,6,0,0' }); $mi.Padding = '0'
    return $mi
}
# Menu du bouton terminal d'une carte :
#   Nouvelle conversation : derniers dossiers, puis "Autre dossier..."
#   Reprendre : conversations recentes du compte (titre, dossier, il y a...), rouvertes la ou on les avait laissees
function New-TerminalMenu($acc) {
    $menu = New-Object Windows.Controls.ContextMenu
    $menu.Style = $Window.FindResource([Windows.Controls.ContextMenu])
    $menu.Tag = $acc.id
    [void]$menu.Items.Add((New-MenuSection (T 'term.menu.new') $true))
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
    [void]$menu.Items.Add((New-MenuSection (T 'term.menu.resume')))
    $list = @(); try { $list = @(Get-AccountConversations $acc 8) } catch { Write-Log "Conversations : $_" }
    # Conversations deja ouvertes (app Claude, terminal, VS Code) : signalees, et on demande avant de les rouvrir
    $openIds = @{}
    try { foreach ($os in @(Get-CodeSessions (Get-CodeDir $acc))) { if ($os.SessionId) { $openIds[$os.SessionId] = $os.Where } } } catch {}
    if (-not $list.Count) {
        $tb = New-Object Windows.Controls.TextBlock; $tb.Text = T 'resume.none'; $tb.Foreground = Brush '#9890AE'
        $mi = New-Object Windows.Controls.MenuItem; $mi.Header = $tb; $mi.IsEnabled = $false; $mi.Cursor = [Windows.Input.Cursors]::Arrow
        $mi.Style = $Window.FindResource([Windows.Controls.MenuItem]); [void]$menu.Items.Add($mi)
    }
    foreach ($cv in $list) {
        $sp = New-Object Windows.Controls.StackPanel; $sp.MaxWidth = 330
        $t1 = New-Object Windows.Controls.TextBlock; $t1.FontWeight = 'SemiBold'; $t1.TextTrimming = 'CharacterEllipsis'
        if ($cv.Untitled) { $t1.Text = T 'resume.untitled'; $t1.FontStyle = 'Italic' } else { $t1.Text = $cv.Title }
        $leaf = $(try { Split-Path -Path $cv.Cwd -Leaf } catch { $cv.Cwd }); if (-not $leaf) { $leaf = $cv.Cwd }
        $t2 = New-Object Windows.Controls.TextBlock; $t2.Text = $leaf + '  ·  ' + (T 'quota.ago' (Format-Ago $cv.At)); $t2.FontSize = 11; $t2.Foreground = Brush '#9890AE'
        $cv | Add-Member OpenWhere ([string]$openIds[$cv.Id]) -Force
        if ($cv.OpenWhere) {
            $ro = New-Object Windows.Documents.Run('  ·  ' + (T 'resume.open' (T "status.where.$($cv.OpenWhere)"))); $ro.Foreground = Brush '#FFB38A'
            $t2.Inlines.Add($ro)
        }
        [void]$sp.Children.Add($t1); [void]$sp.Children.Add($t2)
        # Crayon a droite : renommer la conversation (pas si elle est ouverte ailleurs)
        $row = New-Object Windows.Controls.Grid
        $c0 = New-Object Windows.Controls.ColumnDefinition; $c1 = New-Object Windows.Controls.ColumnDefinition; $c1.Width = 'Auto'
        [void]$row.ColumnDefinitions.Add($c0); [void]$row.ColumnDefinitions.Add($c1)
        $ren = New-Object Windows.Controls.Button; $ren.Style = $Window.FindResource('IconBtn'); $ren.Content = [string][char]0xE70F; $ren.FontSize = 11
        $ren.Margin = '10,0,0,0'; $ren.VerticalAlignment = 'Center'; $ren.ToolTip = T 'resume.rename'; $ren.Tag = $cv
        $ren.Add_Click({ param($s, $e)
            $e.Handled = $true
            $cv = $s.Tag
            try { $s.Parent.Parent.Parent.IsOpen = $false } catch {}   # bouton > ligne > element > menu
            if ($cv.OpenWhere) { [Windows.MessageBox]::Show((T 'resume.rename.open' (T "status.where.$($cv.OpenWhere)")), 'Claude Switch') | Out-Null; return }
            $acc = [pscustomobject]@{ name = '' }
            $n = Read-TerminalName $acc $(if ($cv.Untitled) { '' } else { $cv.Title }) (T 'resume.rename.title') (T 'term.name.hint') (T 'resume.rename.ok')
            if ($n) { try { [void](Rename-Conversation $cv $n) } catch { Write-Log "Renommer : $_"; [Windows.MessageBox]::Show("$($_.Exception.Message)", 'Claude Switch') | Out-Null } }
        })
        [Windows.Controls.Grid]::SetColumn($ren, 1)
        [void]$row.Children.Add($sp); [void]$row.Children.Add($ren)
        $mi = New-Object Windows.Controls.MenuItem; $mi.Header = $row; $mi.Tag = $cv
        $mi.ToolTip = $(if ($cv.Untitled) { "« $($cv.Title) »`n$($cv.Cwd)" } else { $cv.Cwd })
        $mi.Style = $Window.FindResource([Windows.Controls.MenuItem])
        $mi.Add_Click({ param($s, $e) Resume-Conversation (Get-Acc ([string]$s.Parent.Tag)) $s.Tag })
        [void]$menu.Items.Add($mi)
    }
    if ($list.Count) {
        $st = New-Object Windows.Controls.StackPanel; $st.Orientation = 'Horizontal'
        $sg = New-Object Windows.Controls.TextBlock; $sg.Text = [string][char]0xE721; $sg.FontFamily = 'Segoe MDL2 Assets'; $sg.FontSize = 12; $sg.Margin = '0,1,8,0'; $sg.Foreground = $Window.FindResource('Accent')
        $sx = New-Object Windows.Controls.TextBlock; $sx.Text = T 'term.search'
        [void]$st.Children.Add($sg); [void]$st.Children.Add($sx)
        $mi = New-Object Windows.Controls.MenuItem; $mi.Header = $st; $mi.Tag = $acc.id
        $mi.Style = $Window.FindResource([Windows.Controls.MenuItem])
        $mi.Add_Click({ param($s, $e) Show-ConversationSearch (Get-Acc ([string]$s.Tag)) })
        [void]$menu.Items.Add($mi)
    }
    return $menu
}
function Resume-Conversation($a, $cv) {
    if (-not $a -or -not $cv) { return }
    if ($cv.OpenWhere -and [Windows.MessageBox]::Show((T 'resume.open.confirm' (T "status.where.$($cv.OpenWhere)")), 'Claude Switch', 'YesNo', 'Warning') -ne 'Yes') { return }
    try { Start-AccountTerminal $a $cv.Cwd '' $cv.Id; Add-TerminalDir $a $cv.Cwd; Save-State }
    catch { Write-Log "Terminal : $_"; [Windows.MessageBox]::Show("$($_.Exception.Message)", 'Claude Switch') | Out-Null }
}
function Update-ConvSearchList($lb, $all, [string]$q) {
    $lb.Items.Clear()
    foreach ($cv in @($all | Where-Object { Test-ConversationMatch $_ $q })) {
        $it = New-Object Windows.Controls.StackPanel; $it.Margin = '2,3'; $it.Tag = $cv; $it.ToolTip = $cv.Cwd
        $t1 = New-Object Windows.Controls.TextBlock; $t1.FontWeight = 'SemiBold'; $t1.TextTrimming = 'CharacterEllipsis'; $t1.MaxWidth = 400
        if ($cv.Untitled) { $t1.Text = $cv.Title; $t1.FontStyle = 'Italic' } else { $t1.Text = $cv.Title }
        $leaf = $(try { Split-Path -Path $cv.Cwd -Leaf } catch { $cv.Cwd })
        $t2 = New-Object Windows.Controls.TextBlock; $t2.FontSize = 11; $t2.Foreground = Brush '#9890AE'
        $t2.Text = $leaf + '  ·  ' + (T 'quota.ago' (Format-Ago $cv.At)) + $(if ($cv.OpenWhere) { '  ·  ' + (T 'resume.open' (T "status.where.$($cv.OpenWhere)")) } else { '' })
        [void]$it.Children.Add($t1); [void]$it.Children.Add($t2)
        [void]$lb.Items.Add($it)
    }
    if (-not $lb.Items.Count) {
        $none = New-Object Windows.Controls.TextBlock; $none.Text = T 'search.none'; $none.Foreground = Brush '#9890AE'; $none.Margin = '4'
        [void]$lb.Items.Add($none)
    } else { $lb.SelectedIndex = 0 }
}
# Chercher parmi toutes les conversations recentes d'un compte (60 au plus) : Entree ou double-clic = reprendre
function Show-ConversationSearch($acc) {
    if (-not $acc) { return }
    $Window.Cursor = [Windows.Input.Cursors]::Wait
    Show-Loader (T 'load.conv') 150
    try { $d = New-ConversationSearchDialog $acc } finally { Hide-Loader; $Window.Cursor = $null }
    if (-not $d.Window.ShowDialog()) { return }
    $sel = $d.List.SelectedItem
    if ($sel -is [Windows.Controls.StackPanel]) { Resume-Conversation $acc $sel.Tag }
}
function New-ConversationSearchDialog($acc) {
    $all = @(); try { $all = @(Get-AccountConversations $acc 60) } catch { Write-Log "Conversations : $_" }
    $openIds = @{}
    try { foreach ($os in @(Get-CodeSessions (Get-CodeDir $acc))) { if ($os.SessionId) { $openIds[$os.SessionId] = $os.Where } } } catch {}
    foreach ($cv in $all) { $cv | Add-Member OpenWhere ([string]$openIds[$cv.Id]) -Force }
    $d = New-TerminalNameDialog $acc '' (T 'search.title' $acc.name) (T 'search.hint') (T 'resume.rename.ok')
    $w = $d.Window; $w.Width = 460
    $lb = New-Object Windows.Controls.ListBox; $lb.Height = 300; $lb.Margin = '0,10,0,0'
    $lb.Background = Brush '#1A1622'; $lb.BorderBrush = Brush '#3F3754'; $lb.Foreground = Brush '#F2EEF8'
    [Windows.Controls.ScrollViewer]::SetHorizontalScrollBarVisibility($lb, 'Disabled')
    $sp = $d.Box.Parent; $sp.Children.Insert($sp.Children.IndexOf($d.Box) + 1, $lb)
    $d.Box.Tag = @{ Lb = $lb; All = $all }
    Update-ConvSearchList $lb $all ''
    $d.Box.Add_TextChanged({ param($s) Update-ConvSearchList $s.Tag.Lb $s.Tag.All $s.Text })
    # Fleches dans la case de recherche : on se deplace dans la liste
    $d.Box.Add_PreviewKeyDown({ param($s, $e)
        $lb = $s.Tag.Lb
        if ($e.Key -eq 'Down' -and $lb.SelectedIndex -lt $lb.Items.Count - 1) { $lb.SelectedIndex++; $lb.ScrollIntoView($lb.SelectedItem); $e.Handled = $true }
        elseif ($e.Key -eq 'Up' -and $lb.SelectedIndex -gt 0) { $lb.SelectedIndex--; $lb.ScrollIntoView($lb.SelectedItem); $e.Handled = $true }
    })
    $lb.Add_MouseDoubleClick({ param($s) if ($s.SelectedItem -is [Windows.Controls.StackPanel]) { ([Windows.Window]::GetWindow($s)).DialogResult = $true } })
    return [pscustomobject]@{ Window = $w; Box = $d.Box; List = $lb }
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
# -FromBg (minuteur) : prend la lecture faite en fond si elle est prete ($false sinon) ; sinon lit tout de suite
function Update-CodeSess([switch]$FromBg) {
    $data = $null
    if (-not $script:BgOff) {
        if ($FromBg) { $data = Receive-BgRead; if (-not $data -and -not $script:BgOff) { return $false } }
        else { [void](Receive-BgRead -Wait); Start-BgRead; $data = Receive-BgRead -Wait }
    }
    if ($data) { $script:CodeSess = $data.Sess; $script:Quota = $data.Quota }
    else {
        try { $script:CodeSess = Get-AllCodeSessions; Add-SessionPlans $script:CodeSess } catch { $script:CodeSess = @{}; Write-Log "Suivi des sessions Claude Code : $_" }
        $script:Quota = @{}
        foreach ($a in @($script:State.accounts)) { try { $script:Quota[$a.id] = Get-AccountQuota $a } catch { Write-Log "Quota de $($a.name) : $_" } }
    }
    # Signature par compte (sessions + quota, "il y a 2 h" compris) : seules les cartes qui changent sont refaites
    $script:AccSig = @{}
    foreach ($a in @($script:State.accounts)) {
        $sig = (@($script:CodeSess[$a.id] | Where-Object { $_ } | ForEach-Object { "$($_.Key):$($_.Status):$($_.Name):$(Format-PlanCount $_.Plan)" + $(if ($_.Status -eq 'done' -and $_.Since) { ':' + (Format-Ago $_.Since) }) }) -join ',')
        $qq = $script:Quota[$a.id]
        if ($qq) { $sig += "|$($qq.FiveHour)/$($qq.Week)/$(Format-Ago $qq.At)/$($qq.FiveHourReset)/$($qq.FiveHourBack)/$($qq.WeekBack)/$($qq.FiveHourFull)" }
        $script:AccSig[$a.id] = $sig
    }
    $script:CodeSessSig = (@($script:State.accounts | ForEach-Object { "$($_.id)=$($script:AccSig[$_.id])" })) -join ';'
    return $true
}

# -Partial (minuteur) : les donnees viennent d'etre lues ; seules les cartes dont la signature a change sont
# refaites (avant : toutes les cartes refaites, petit a-coup a chaque changement et chaque minute)
function Render-Accounts([switch]$Partial) {
    if (-not $Partial) { [void](Update-CodeSess) }
    try { Update-TrayBanner } catch {}
    $accs = @($script:State.accounts)
    $base = "$($script:Lang)|$($script:State.desktopActive)|$($script:State.codeActive)|" + ($script:State.settings | ConvertTo-Json -Compress -Depth 4)
    $full = -not $Partial -or -not $script:CardCache -or $script:CardBase -ne $base -or $ui.AccountList.Children.Count -ne $accs.Count -or
        (@($accs | ForEach-Object { $_.id }) -join ',') -ne $script:CardIds
    if ($full) { $ui.AccountList.Children.Clear(); $script:CardCache = @{} }
    $n = 0
    foreach ($a in $accs) {
        $n++
        $sig = ($a | ConvertTo-Json -Compress -Depth 4) + '#' + $script:AccSig[$a.id]
        if (-not $full -and $script:CardCache[$a.id] -and $script:CardCache[$a.id].Sig -eq $sig) { continue }
        $c = New-Card $a
        if ($n -le 9) { $c.ToolTip = T 'card.key' $n }
        if ($full) { [void]$ui.AccountList.Children.Add($c) }
        else { $ui.AccountList.Children.RemoveAt($n - 1); $ui.AccountList.Children.Insert($n - 1, $c) }
        $script:CardCache[$a.id] = @{ Sig = $sig }
    }
    $script:CardBase = $base; $script:CardIds = (@($accs | ForEach-Object { $_.id })) -join ','
    if ($null -ne $script:KbSel) { if ($script:KbSel -ge $accs.Count) { $script:KbSel = $null }; Show-KbSel }
    $cur = Get-Acc $script:State.desktopActive
    $ui.Subtitle.Text = $(if ($cur) { T 'subtitle.connected' $cur.name } else { T 'subtitle.default' })
    Update-NavDots
    # Page Reglages : remise a jour seulement si elle est affichee (sinon a son ouverture). Elle coutait
    # ~0,2 s a chaque rafraichissement des cartes, meme cachee.
    if ($ui.ViewSettings.Visibility -eq 'Visible') { Update-SettingsView } else { $script:SettingsDirty = $true }
}
function Update-SettingsView {
    $script:SettingsDirty = $false
    $ui.ToggleCode.IsChecked = [bool]$script:State.settings.switchCode
    $ui.ToggleClose.IsChecked = [bool]$script:State.settings.closeAfter
    $ui.ToggleTray.IsChecked = Get-TraySetting
    $ui.ToggleBubble.IsChecked = [bool](Get-Setting 'bubble' $false)
    $ui.ToggleConfirm.IsChecked = [bool](Get-Setting 'confirmClose' $true)
    $ui.ToggleHistory.IsChecked = Test-HistoryAllShared
    $ui.TogglePrewarm.IsChecked = [bool](Get-Setting 'prewarm' $true)
    Show-UpdMode
    Show-TermPrefs
    Update-NotifyToggles
    try { Show-Health } catch { Write-Log "Etat : $_" }
    Show-SharedMaster
    $ui.BtnLang.Content = New-LangLabel $script:Lang ''
    Show-Hotkey
    try { Show-DuoView } catch { Write-Log "A deux : $_" }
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
# Etape affichee -> panneau (le panneau 3 n'est plus utilise : son contenu est sur la page 2)
$GuidePanels = @(0, 1, 2, 4, 5)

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
    foreach ($p in @(@(0xE8AB, 'guide.how.1'), @(0xE823, 'guide.how.3'))) {
        [void]$ui.GuideHowList.Children.Add((New-GuideItem $p[0] (T $p[1])))
    }
    foreach ($p in @(@(0xE9D9, 'guide.more.1'), @(0xE899, 'guide.more.3'), @(0xE713, 'guide.more.5'))) {
        [void]$ui.GuideHowList.Children.Add((New-GuideItem $p[0] (T $p[1])))
    }
    $ui.GuidePrivacyList.Children.Clear()
    foreach ($p in @(, @(0xE72E, 'guide.privacy.1'))) {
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
    for ($i = 1; $i -le 5; $i++) { $ui["GuideStep$i"].Visibility = $(if ($i -eq $GuidePanels[$n]) { 'Visible' } else { 'Collapsed' }) }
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
    if ($GuidePanels[$n] -eq 5) {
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
        if ($GuidePanels[$script:GuideStep] -eq 4) { Save-GuideChoices }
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

$ui.BtnNotifTest.Add_Click({
    $ok = $false
    $ev = $null
    if ((Test-TrayRunning) -and [Threading.EventWaitHandle]::TryOpenExisting($NotifTestName, [ref]$ev)) { [void]$ev.Set(); $ev.Dispose(); $ok = $true }
    if (-not $ok) {
        # Icone pres de l'horloge arretee : notification Windows envoyee d'ici
        try { Register-Notifications; Send-ToastXml (New-TestToastXml) 'test'; $ok = $true } catch { Write-Log "Test de notification : $_" }
    }
    $ui.BtnNotifTest.Content = $(if ($ok) { T 'notif.test.sent' } else { T 'notif.test.fail' })
    $script:NotifTestReset = New-Object Windows.Threading.DispatcherTimer; $script:NotifTestReset.Interval = [TimeSpan]::FromSeconds(3)
    $script:NotifTestReset.Add_Tick({ $script:NotifTestReset.Stop(); $ui.BtnNotifTest.Content = T 'set.notiftest' })
    $script:NotifTestReset.Start()
})
$ui.ToggleCompNotif.Add_Click({
    [void](Sync-State); [void](Get-Setting 'compInsteadOfNotif' $true); $script:State.settings.compInsteadOfNotif = [bool]$ui.ToggleCompNotif.IsChecked; Save-State
    if ($ui.ToggleCompNotif.IsChecked -and -not [bool](Get-Setting 'bubble' $false)) { Set-BubbleEnabled $true }   # il faut le compagnon (et donc l'icone)
    Update-NotifyToggles
})
# "Tout fonctionne ?" : ce que l'app voit en ce moment, en clair
function Show-Health {
    $ui.HealthList.Children.Clear(); $script:HealthLines = New-Object Collections.ArrayList
    $script:HealthBad = 0
    $add = { param([string]$text, [bool]$ok)
        if (-not $ok) { $script:HealthBad++ }
        $sp = New-Object Windows.Controls.DockPanel; $sp.Margin = '0,2,0,2'
        $d = New-Object Windows.Controls.TextBlock; $d.Text = $(if ($ok) { [char]0xE73E } else { [char]0xE7BA }); $d.FontFamily = 'Segoe MDL2 Assets'; $d.FontSize = 12; $d.Width = 22; $d.Margin = '0,2,4,0'; $d.VerticalAlignment = 'Top'
        $d.Foreground = Brush $(if ($ok) { '#8CEBD7' } else { '#FFB38A' })
        $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = 12.5; $t.Foreground = Brush '#CFC6E0'; $t.TextWrapping = 'Wrap'
        [void]$sp.Children.Add($d); [void]$sp.Children.Add($t); [void]$ui.HealthList.Children.Add($sp)
        [void]$script:HealthLines.Add($(if ($ok) { "[ok] $text" } else { "[!] $text" }))
    }
    $tray = Test-TrayRunning
    & $add $(if ($tray) { T 'health.tray.on' } else { T 'health.tray.off' }) $tray
    if ([bool](Get-Setting 'bubble' $false)) {
        if (Test-CompDnd) {
            $u = [datetime]::Parse([string](Get-Setting 'dndUntil' ''), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
            & $add (T 'health.comp.dnd' $u.ToString('t', [Globalization.CultureInfo]::GetCultureInfo($script:Lang))) $true
        } else { & $add (T 'health.comp.on') $true }
    } else { & $add (T 'health.comp.off') $true }
    $n = 0; try { $hs = Get-AllCodeSessions; Add-SessionPlans $hs; $n = @($hs.Values | ForEach-Object { $_ }).Count } catch {}
    & $add (T 'health.sessions' $n) $true
    # Claude a change la forme de ses fichiers : dit clairement ce qui peut etre faux
    foreach ($a in @($script:State.accounts)) { try { [void](Get-AccountQuota $a) } catch {} }
    foreach ($z in Get-FormatIssues) { & $add (T 'health.format' (T "format.area.$z")) $false }
    foreach ($a in @($script:State.accounts)) {
        $q = $script:Quota[$a.id]
        # Le quota ne se lit que quand le compte sert : vieux releve d'un compte au repos = normal
        $rest = $a.id -ne $script:State.desktopActive
        if ($q -and $q.At) {
            $old = ((Get-Date) - $q.At).TotalDays -ge 2; $ago = T 'quota.ago' (Format-Ago $q.At)
            & $add $(if ($old -and $rest) { T 'health.quota.rest' $a.name $ago } else { T 'health.quota' $a.name $ago }) ($rest -or -not $old)
        }
        else { & $add $(if ($rest) { T 'health.noquota.rest' $a.name } else { T 'health.noquota' $a.name }) $rest }
        if ((Get-Setting 'quotaAsk' $true) -and -not (Test-QuotaLogin $a)) { & $add (T 'health.quota.login' $a.name) $rest }
    }
    # Erreurs du journal : visibles ici plutot que de rester cachees dans le fichier
    $le = Get-LogErrors 7
    if ($le.Count) { & $add (T 'health.errors' $le.Count $(if ($le.Last.Length -gt 90) { $le.Last.Substring(0, 90) + '…' } else { $le.Last })) $false }
    else { & $add (T 'health.noerrors') $true }
    # Resume : une ligne verte, ou orange et deja ouverte s'il y a quelque chose a regarder
    $bad = $script:HealthBad
    $ui.HealthSummary.Text = $(if ($bad) { T 'health.summary.bad' $bad } else { T 'health.summary.ok' })
    $ui.HealthIcon.Text = $(if ($bad) { [string][char]0xE7BA } else { [string][char]0xE73E })
    $ui.HealthIcon.Foreground = Brush $(if ($bad) { '#FFB38A' } else { '#8CEBD7' })
    if ($bad -and -not $script:HealthToggled) { Set-HealthOpen $true }
}
function Set-HealthOpen([bool]$open) {
    $ui.HealthBody.Visibility = $(if ($open) { 'Visible' } else { 'Collapsed' })
    $ui.HealthArrow.Text = $(if ($open) { [string][char]0xE70E } else { [string][char]0xE70D })
}
$ui.HealthHead.Add_MouseLeftButtonUp({ $script:HealthToggled = $true; Set-HealthOpen ($ui.HealthBody.Visibility -ne 'Visible') })
$ui.ToggleNotifyQuota.Add_Click({ [void](Sync-State); [void](Get-Setting 'notifyQuota' $true); $script:State.settings.notifyQuota = [bool]$ui.ToggleNotifyQuota.IsChecked; Save-State; if ($ui.ToggleNotifyQuota.IsChecked) { Enable-TrayIfOff }; Update-NotifyToggles })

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
# Signaler un souci : une phrase (ou rien), et le rapport part dans votre salon Discord des rapports,
# en fichier joint. Sans Discord relie : rapport copie. Toujours garde aussi en fichier.
function New-ReportDialog([string]$report) {
    $duo = $false; try { $c = Get-DuoConfig; $duo = [bool]($c -and $c.Reports) } catch {}
    $d = New-TerminalNameDialog $null '' (T 'report.title') (T 'report.desc.hint') $(if ($duo) { T 'report.send' } else { T 'report.copy' })
    $w = $d.Window; $w.Width = 460
    $desc = $d.Box; $desc.AcceptsReturn = $true; $desc.TextWrapping = 'Wrap'; $desc.Height = 80; $desc.VerticalScrollBarVisibility = 'Auto'; $desc.VerticalContentAlignment = 'Top'
    $sp = $desc.Parent; $i = $sp.Children.IndexOf($desc) + 1
    $ex = New-Object Windows.Controls.Expander; $ex.Header = T 'report.show'; $ex.Foreground = Brush '#9C93AE'; $ex.Margin = '0,10,0,0'; $ex.FontSize = 11.5
    $rb = New-Object Windows.Controls.TextBox; $rb.Text = $report; $rb.IsReadOnly = $true; $rb.FontFamily = 'Consolas'; $rb.FontSize = 10.5; $rb.Height = 160; $rb.Margin = '0,6,0,0'
    $rb.VerticalScrollBarVisibility = 'Auto'; $rb.HorizontalScrollBarVisibility = 'Auto'; $rb.Background = Brush '#1A1622'; $rb.Foreground = Brush '#CFC6E0'; $rb.BorderBrush = Brush '#3F3754'
    $ex.Content = $rb
    $sp.Children.Insert($i++, $ex)
    $l = New-Object Windows.Controls.TextBlock; $l.Text = $(if ($duo) { T 'report.dest.duo' } else { T 'report.dest.none' }); $l.Foreground = Brush '#9C93AE'; $l.FontSize = 11; $l.Margin = '0,10,0,0'; $l.TextWrapping = 'Wrap'
    $sp.Children.Insert($i++, $l)
    return [pscustomobject]@{ Window = $w; Desc = $desc; Expander = $ex; Duo = $duo }
}
function Show-ReportDialog {
    if (-not $script:HealthLines) { Show-Health }
    $report = Get-ProblemReport @($script:HealthLines)
    $d = New-ReportDialog $report
    if (-not $d.Window.ShowDialog()) { return }
    $text = $d.Desc.Text.Trim()
    $full = $(if ($text) { $text + "`r`n`r`n---`r`n" } else { '' }) + $report
    try { [void](Save-ProblemReport $full) } catch { Write-Log "Rapport : $_" }
    if ($d.Duo) {
        $Window.Cursor = [Windows.Input.Cursors]::Wait
        Show-Loader (T 'load.send') 150
        try { $r = Send-DuoReport $text $report } finally { Hide-Loader; $Window.Cursor = $null }
        if ($r -and $r.Ok) { Show-Toast (T 'report.sent') 4; return }
        Write-Log "Rapport : envoi refuse ($($r.Status) $($r.Error))"
        try { [Windows.Clipboard]::SetText($full) } catch {}
        Show-Toast (T 'report.sendfail') 6; return
    }
    try { [Windows.Clipboard]::SetText($full); Show-Toast (T 'report.copied') 4 } catch { Show-Toast (T 'report.fail') 3 }
}
$ui.BtnReport.Add_Click({ try { Show-ReportDialog } catch { Write-Log "Rapport : $_"; Show-Toast (T 'report.fail') 3 } })
# Desinstaller : la fenetre de l'installeur demande confirmation, puis ferme l'app elle-meme
$ui.BtnUninstall.Add_Click({
    try {
        if ($env:CLAUDESWITCH_ROOT) { Write-Log 'Desinstallation : ignoree (dossier d''essai)'; return }
        $inst = Join-Path $AppDir 'Install.ps1'
        if (-not (Test-Path -LiteralPath $inst)) { throw "Install.ps1 manquant dans $AppDir" }
        Write-Log 'Desinstallation demandee depuis l''app'
        Start-Process -FilePath $PsExe -WindowStyle Hidden -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$inst`" -Uninstall"
    } catch { Write-Log "Desinstallation : $_"; Show-Toast (T 'set.uninstall.fail' $_.Exception.Message) 4 }
})

# A deux (Discord) : coller le code d'invitation recu, ou relier le robot quand c'est toi qui l'as cree
function Show-DuoView {
    $on = $false; try { $on = [bool](Get-DuoConfig) } catch {}
    $ui.DuoStatus.Text = $(if ($on) { T 'duo.status.on' } else { T 'duo.status.off' })
    $ui.DuoStatus.Foreground = Brush $(if ($on) { '#8CEBD7' } else { '#9C93AE' })
    foreach ($b in $ui.BtnDuoTest, $ui.BtnDuoLeave) { $b.Visibility = $(if ($on) { 'Visible' } else { 'Collapsed' }) }
    $ui.BtnDuoJoin.Visibility = $(if ($on) { 'Collapsed' } else { 'Visible' })
    $ui.DuoOptions.Visibility = $(if ($on) { 'Visible' } else { 'Collapsed' })
    $ui.DuoName.Text = [string](Get-Setting 'duoName' '')
    $ui.ToggleCompSounds.IsChecked = [bool](Get-Setting 'compSounds' $true)
    $ui.ToggleCompFull.IsChecked = [bool](Get-Setting 'compFullscreen' $false)
}
function Invoke-DuoTestUi {
    $Window.Cursor = [Windows.Input.Cursors]::Wait
    Show-Loader (T 'load.duo') 150
    try { $r = Test-DuoLink } finally { Hide-Loader; $Window.Cursor = $null }
    $ui.DuoStatus.Text = $r.Text; $ui.DuoStatus.Foreground = Brush $(if ($r.Ok) { '#8CEBD7' } else { '#FF7A8A' })
    return $r.Ok
}
$ui.BtnDuoJoin.Add_Click({
    $code = Read-TerminalName $null '' (T 'duo.join.title') (T 'duo.join.hint') (T 'duo.join.ok')
    if (-not $code) { return }
    $inv = ConvertFrom-DuoInvite $code
    if (-not $inv) { Show-Toast (T 'duo.join.bad') 4; return }
    Set-DuoConfig $inv; Show-DuoView
    if (Invoke-DuoTestUi) { Show-Toast (T 'duo.joined') 5 }
})
$ui.BtnDuoTest.Add_Click({ [void](Invoke-DuoTestUi) })
$ui.BtnDuoLeave.Add_Click({
    if ([Windows.MessageBox]::Show((T 'duo.leave.confirm'), 'Claude Switch', 'YesNo', 'Question') -ne 'Yes') { return }
    Set-DuoConfig $null; Show-DuoView; Show-Toast (T 'duo.left') 3
})
$ui.BtnDuoSetup.Add_Click({ try { Show-DuoSetup } catch { Write-Log "A deux : $_"; Show-Toast (T 'duo.setup.bad') 4 } })
function Show-DuoSetup {
    $cur = Get-DuoConfig
    $d = New-TerminalNameDialog $null '' (T 'duo.setup.title') (T 'duo.setup.hint') (T 'duo.setup.ok')
    $w = $d.Window; $w.Width = 460
    $sp = $d.Box.Parent; $i = $sp.Children.IndexOf($d.Box)
    $boxes = @{}
    foreach ($f in @(@('token', $(if ($cur) { $cur.Token } else { '' })), @('chat', $(if ($cur) { $cur.Chat } else { '' })), @('reports', $(if ($cur) { $cur.Reports } else { '' })))) {
        $l = New-Object Windows.Controls.TextBlock; $l.Text = T "duo.setup.$($f[0])"; $l.Foreground = Brush '#CFC6E0'; $l.FontSize = 11.5; $l.Margin = '0,8,0,3'
        $tb = New-Object Windows.Controls.TextBox; $tb.Text = $f[1]; $tb.FontSize = 12; $tb.Padding = '8,5'; $tb.FontFamily = 'Consolas'
        $tb.Background = Brush '#2C2539'; $tb.Foreground = Brush '#F2EEF8'; $tb.CaretBrush = Brush '#F2EEF8'; $tb.BorderBrush = Brush '#4A4060'
        $sp.Children.Insert($i++, $l); $sp.Children.Insert($i++, $tb); $boxes[$f[0]] = $tb
    }
    $sp.Children.Remove($d.Box)
    $w.Tag = $boxes.token
    if (-not $w.ShowDialog()) { return }
    $inv = [pscustomobject]@{ Token = $boxes.token.Text.Trim(); Chat = $boxes.chat.Text.Trim(); Reports = $boxes.reports.Text.Trim() }
    if (-not (Test-DuoToken $inv.Token) -or -not (Test-DuoChannel $inv.Chat) -or ($inv.Reports -and -not (Test-DuoChannel $inv.Reports))) { Show-Toast (T 'duo.setup.bad') 5; return }
    Set-DuoConfig $inv; Show-DuoView
    if (Invoke-DuoTestUi) {
        [Windows.Clipboard]::SetText((ConvertTo-DuoInvite $inv.Token $inv.Reports $inv.Chat))
        Show-Toast (T 'duo.setup.done') 8
    }
}
$ui.DuoName.Add_LostFocus({
    $n = Get-DuoClean $ui.DuoName.Text 30
    [void](Sync-State); [void](Get-Setting 'duoName' ''); if ($script:State.settings.duoName -ne $n) { $script:State.settings.duoName = $n; Save-State }
})
$ui.ToggleCompFull.Add_Click({ [void](Sync-State); [void](Get-Setting 'compFullscreen' $false); $script:State.settings.compFullscreen = [bool]$ui.ToggleCompFull.IsChecked; Save-State })
$ui.ToggleCompSounds.Add_Click({ [void](Sync-State); [void](Get-Setting 'compSounds' $true); $script:State.settings.compSounds = [bool]$ui.ToggleCompSounds.IsChecked; Save-State })
$ui.BtnExport.Add_Click({
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.FileName = (T 'config.file') + ' ' + (Get-Date -Format 'yyyy-MM-dd') + '.zip'; $dlg.Filter = 'Claude Switch (*.zip)|*.zip'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('MyDocuments')
    if (-not $dlg.ShowDialog($Window)) { return }
    try { Export-Config $dlg.FileName; [Windows.MessageBox]::Show((T 'config.exported' $dlg.FileName), 'Claude Switch') | Out-Null }
    catch { Write-Log "Sauvegarde de la configuration : $_"; [Windows.MessageBox]::Show("$($_.Exception.Message)", 'Claude Switch') | Out-Null }
})
$ui.BtnImport.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog; $dlg.Filter = 'Claude Switch (*.zip)|*.zip'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('MyDocuments')
    if (-not $dlg.ShowDialog($Window)) { return }
    try { $r = Import-Config $dlg.FileName }
    catch { Write-Log "Restauration de la configuration : $_"; [Windows.MessageBox]::Show("$($_.Exception.Message)", 'Claude Switch') | Out-Null; return }
    $msg = T 'config.imported' $r.Updated
    if ($r.Missing) { $msg += "`n`n" + (T 'config.missing' $r.Missing) }
    [Windows.MessageBox]::Show($msg, 'Claude Switch') | Out-Null
    # Theme, langue, fond : la fenetre se rouvre avec tout
    $script:Relaunch = ' '; $Window.Close()
})
# Mises a jour : 'auto' (installees quand l'app ne sert pas), 'ask' (annoncees), 'off' (aucun echange avec Internet)
function Get-UpdMode { if (-not [bool](Get-Setting 'updateCheck' $true)) { 'off' } elseif ([bool](Get-Setting 'autoUpdate' $true)) { 'auto' } else { 'ask' } }
function Set-UpdMode([string]$mode) {
    Set-UpdateCheck ($mode -ne 'off')
    [void](Sync-State); [void](Get-Setting 'autoUpdate' $true); $script:State.settings.autoUpdate = ($mode -eq 'auto'); Save-State
    if ($mode -ne 'off') { Start-UpdateCheck }
    Show-UpdMode
}
function Show-UpdMode {
    $m = Get-UpdMode
    $ui.BtnUpdMode.Content = T "updmode.$m"
    $ui.UpdModeHint.Text = T "updmode.$m.hint"
}
$ui.BtnUpdMode.Add_Click({ param($s, $e)
    $cur = Get-UpdMode
    $m = New-Object Windows.Controls.ContextMenu
    $m.Style = $Window.FindResource([Windows.Controls.ContextMenu])
    foreach ($v in 'auto', 'ask', 'off') {
        $mi = New-Object Windows.Controls.MenuItem
        $mi.Style = $Window.FindResource([Windows.Controls.MenuItem])
        $mi.Header = (T "updmode.$v") + $(if ($v -eq $cur) { '   ✓' } else { '' })
        $mi.Tag = $v
        $mi.Add_Click({ param($s2, $e2) Set-UpdMode ([string]$s2.Tag) })
        [void]$m.Items.Add($mi)
    }
    $m.PlacementTarget = $s; $m.IsOpen = $true
})
$ui.TogglePrewarm.Add_Click({
    [void](Sync-State); [void](Get-Setting 'prewarm' $true); $script:State.settings.prewarm = [bool]$ui.TogglePrewarm.IsChecked; Save-State
})
$ui.BtnQuit.Add_Click({ Write-Log 'Quitter (fenetre)'; Stop-Tray; $Window.Close() })
$ui.ToggleCode.Add_Click({ Set-SwitchCode ([bool]$ui.ToggleCode.IsChecked); Render-Accounts })
$ui.ToggleHistory.Add_Click({ Set-ShareHistory ([bool]$ui.ToggleHistory.IsChecked); Render-Accounts })
$ui.ToggleQuotaAsk.Add_Click({ [void](Sync-State); [void](Get-Setting 'quotaAsk' $true); $script:State.settings.quotaAsk = [bool]$ui.ToggleQuotaAsk.IsChecked; Save-State; if ($ui.ToggleQuotaAsk.IsChecked) { Enable-TrayIfOff }; Update-NotifyToggles })
$ui.ToggleClose.Add_Click({ [void](Sync-State); $script:State.settings.closeAfter = [bool]$ui.ToggleClose.IsChecked; Save-State })
$ui.ToggleConfirm.Add_Click({ [void](Sync-State); [void](Get-Setting 'confirmClose' $true); $script:State.settings.confirmClose = [bool]$ui.ToggleConfirm.IsChecked; Save-State })
$ui.ToggleNotify.Add_Click({ [void](Sync-State); [void](Get-Setting 'notifyCode' $true); $script:State.settings.notifyCode = [bool]$ui.ToggleNotify.IsChecked; Save-State; if ($ui.ToggleNotify.IsChecked) { Enable-TrayIfOff }; Update-NotifyToggles })
# Alertes : elles passent par l'icone pres de l'horloge. Plus d'options grisees : chaque interrupteur montre
# ce qui marche vraiment (allume seulement si l'icone tourne), et l'allumer demarre l'icone si besoin.
function Update-NotifyToggles {
    $tray = [bool](Get-TraySetting); $bub = [bool](Get-Setting 'bubble' $false)
    $ui.ToggleNotify.IsChecked = $tray -and [bool](Get-Setting 'notifyCode' $true)
    $ui.ToggleNotifyQuota.IsChecked = $tray -and [bool](Get-Setting 'notifyQuota' $true)
    $ui.ToggleQuotaAsk.IsChecked = $tray -and [bool](Get-Setting 'quotaAsk' $true)
    $ui.ToggleCompNotif.IsChecked = $tray -and $bub -and [bool](Get-Setting 'compInsteadOfNotif' $true)
    foreach ($t in $ui.ToggleNotify, $ui.ToggleNotifyQuota, $ui.ToggleQuotaAsk, $ui.ToggleCompNotif) { $t.IsEnabled = $true; $t.Opacity = 1 }
    try { Update-TrayBanner } catch {}
}
function Update-TrayBanner { $ui.TrayBanner.Visibility = $(if ((Get-TraySetting) -or -not @($script:State.accounts).Count) { 'Collapsed' } else { 'Visible' }) }
$ui.BtnTrayOn.Add_Click({ Enable-TrayIfOff; Update-NotifyToggles })
function Enable-TrayIfOff {
    if (Get-TraySetting) { return }
    [void](Sync-State); $script:State.settings.tray = $true; Save-State
    $ui.ToggleTray.IsChecked = $true
    try { Set-TrayEnabled $true } catch { Write-Log "Icone : $_" }
    Show-Hotkey
}
$ui.ToggleTray.Add_Click({
    [void](Sync-State)
    [void](Get-TraySetting)
    $script:State.settings.tray = [bool]$ui.ToggleTray.IsChecked
    Save-State
    Show-Hotkey
    try { Set-TrayEnabled $script:State.settings.tray } catch { Write-Log "Icone : $_" }
    Update-NotifyToggles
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
    } else { Save-State }
    Update-NotifyToggles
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
$CompPalette = '#FF8CC8', '#FF7A8A', '#FFB38A', '#F5E08A', '#9BE38C', '#8CEBD7', '#8CC8FF', '#B79CFF', '#F2EEF8', '#8E869E'
$script:TileCache = @{}; $script:TileLast = @{}; $script:TileQueue = New-Object Collections.Queue; $script:TileBusy = $false; $script:TileSig = ''
# Images des choix : dessinees une a une quand la fenetre n'a rien d'autre a faire (un clic repond tout de suite)
function Invoke-TileStep {
    if (-not $script:TileQueue.Count) { $script:TileBusy = $false; return }
    $q = $script:TileQueue.Dequeue()
    try {
        if ($script:TileCache.Count -gt 300) { $script:TileCache.Clear() }
        $q.Im.Source = $script:TileCache[$q.Sig] = $script:TileLast[$q.Id] = Get-CompTile $q.Style $q.Col $q.Try $q.Crop
    } catch { Write-Log "Image du choix $($q.Id) : $_" }
    [void]$Window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{ Invoke-TileStep })
}
function Start-TileQueue { if (-not $script:TileBusy -and $script:TileQueue.Count) { $script:TileBusy = $true; [void]$Window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{ Invoke-TileStep }) } }
# Choix en image (allure ou option) : clic = applique et enregistre
function New-CosmeticTile([string]$key, [string]$value, [string]$name, [bool]$selected, [string]$style, [string]$col, [hashtable]$try, $crop = $null) {
    $b = New-Object Windows.Controls.Border; $b.Width = 63; $b.Height = 63; $b.Margin = '0,0,7,7'; $b.CornerRadius = 13; $b.Cursor = 'Hand'; $b.ToolTip = $name; $b.Tag = "$key|$value"
    $b.Background = Brush $(if ($selected) { '#332C42' } else { '#211C2B' }); $b.BorderThickness = 2; $b.BorderBrush = Brush $(if ($selected) { '#FF8CC8' } else { '#211C2B' })
    [Windows.Automation.AutomationProperties]::SetName($b, $name)
    try {
        $im = New-Object Windows.Controls.Image; $im.Stretch = 'Uniform'
        # Deja dessinee avec ces reglages : tout de suite. Sinon la precedente en attendant, refaite juste apres.
        $id = "$style|$key|$value"; $sig = "$id|$col|$script:TileSig"
        if ($script:TileCache.ContainsKey($sig)) { $im.Source = $script:TileCache[$sig] }
        else { $im.Source = $script:TileLast[$id]; $script:TileQueue.Enqueue(@{ Im = $im; Id = $id; Sig = $sig; Style = $style; Col = $col; Try = $try; Crop = $crop }) }
        [Windows.Media.RenderOptions]::SetBitmapScalingMode($im, 'HighQuality')
        if ($crop) { $im.Margin = '3'; $im.Clip = New-Object Windows.Media.RectangleGeometry((New-Object Windows.Rect(0, 0, 53, 53)), 9, 9) }
        $b.Child = $im
    } catch { Write-Log "Image du choix $key $value : $_" }
    if (-not $selected) {
        $b.Add_MouseEnter({ param($s, $e) $s.Background = Brush '#332C42' })
        $b.Add_MouseLeave({ param($s, $e) $s.Background = Brush '#211C2B' })
    }
    $b.Add_MouseLeftButtonUp({ param($s, $e) $k, $v = ([string]$s.Tag).Split('|'); Set-CosmeticSetting $k $v ''; Render-Cosmetics })
    return $b
}
# --- Tes creations : accessoires inventes d'une phrase, portes, partages, supprimes ---
function New-CreationButton([string]$text, [string]$tag, [scriptblock]$click, [bool]$glyph = $false) {
    $b = New-Object Windows.Controls.Button; $b.Style = $Window.FindResource('GhostBtn'); $b.Content = $text; $b.Tag = $tag; $b.Padding = '10,5'; $b.FontSize = 12; $b.Margin = '6,0,0,0'; $b.VerticalAlignment = 'Center'
    if ($glyph) { $b.FontFamily = 'Segoe MDL2 Assets' }
    $b.Add_Click($click)
    return $b
}
function Set-CreationWorn($c, [bool]$on) { $k = $CreationSlots[$c.slot]; Set-CosmeticSetting $k $(if ($on) { "c-$($c.id)" } else { 'none' }) 'none' }
function Render-Creations([string]$style, [string]$col) {
    $ui.CreList.Children.Clear()
    foreach ($c in Get-Creations) {
        $k = $CreationSlots[$c.slot]; $v = "c-$($c.id)"; $worn = (Get-CompOpt $k $style) -eq $v
        $row = New-Object Windows.Controls.DockPanel; $row.Margin = '0,6,0,0'
        $tile = New-CosmeticTile $k $v $c.name $worn $style $col @{ $k = $v } $CompOptions[$k].Crop; $tile.Margin = '0'
        $del = New-CreationButton ([string][char]0xE74D) $c.id { param($s, $e)
            $c = Get-Creation ([string]$s.Tag); if (-not $c) { return }
            if ([Windows.MessageBox]::Show((T 'create.delete.ask' $c.name), 'Claude Switch', 'YesNo', 'Question') -ne 'Yes') { return }
            if ([string](Get-Setting $CreationSlots[$c.slot] 'none') -eq "c-$($c.id)") { Set-CreationWorn $c $false }
            Remove-Creation $c.id; Render-Cosmetics
        } $true
        $del.ToolTip = T 'create.delete'; [Windows.Automation.AutomationProperties]::SetName($del, (T 'create.delete'))
        $share = New-CreationButton (T 'create.share') $c.id { param($s, $e) try { Show-CreationShare $s (Get-Creation ([string]$s.Tag)) } catch { Write-Log "Partage : $_"; Show-Toast (T 'create.share.fail') 4 } }
        $wear = New-CreationButton $(if ($worn) { T 'create.off' } else { T 'create.wear' }) "$($c.id)|$worn" { param($s, $e)
            $id, $w = ([string]$s.Tag).Split('|'); $c = Get-Creation $id; if ($c) { Set-CreationWorn $c ($w -ne 'True'); Render-Cosmetics }
        }
        foreach ($x in $del, $share, $wear) { [Windows.Controls.DockPanel]::SetDock($x, 'Right'); [void]$row.Children.Add($x) }
        [Windows.Controls.DockPanel]::SetDock($tile, 'Left'); [void]$row.Children.Add($tile)
        $t = New-Object Windows.Controls.StackPanel; $t.VerticalAlignment = 'Center'; $t.Margin = '10,0,0,0'
        $n = New-Object Windows.Controls.TextBlock; $n.Text = $c.name; $n.Foreground = Brush '#F2EEF8'; $n.FontSize = 12.5; $n.TextWrapping = 'Wrap'; [void]$t.Children.Add($n)
        if ($c.by) { $y = New-Object Windows.Controls.TextBlock; $y.Text = T 'create.by' $c.by; $y.Foreground = Brush '#9C93AE'; $y.FontSize = 11; [void]$t.Children.Add($y) }
        [void]$row.Children.Add($t); [void]$ui.CreList.Children.Add($row)
    }
}
# Partager : un code a coller dans une messagerie ; avec Discord relie, l'envoi direct en plus
function Copy-CreationCode($c) { [Windows.Clipboard]::SetText((ConvertTo-CreationCode $c)); Show-Toast (T 'create.copied') 6 }
function Show-CreationShare($button, $c) {
    if (-not $c) { return }
    if (-not (Get-DuoConfig)) { Copy-CreationCode $c; return }
    $m = New-Object Windows.Controls.ContextMenu; $m.Style = $Window.FindResource([Windows.Controls.ContextMenu])
    $pn = Get-DuoPartner; if (-not $pn) { $pn = T 'duo.someone' }
    foreach ($o in @(@('send', (T 'create.send' $pn)), @('copy', (T 'create.copy')))) {
        $mi = New-Object Windows.Controls.MenuItem; $mi.Style = $Window.FindResource([Windows.Controls.MenuItem]); $mi.Header = $o[1]; $mi.Tag = "$($o[0])|$($c.id)"
        $mi.Add_Click({ param($s, $e)
            $a, $id = ([string]$s.Tag).Split('|'); $c = Get-Creation $id; if (-not $c) { return }
            try {
                if ($a -eq 'copy') { Copy-CreationCode $c; return }
                Show-Loader (T 'load.send') 150
                try { $r = Send-DuoGift $c } finally { Hide-Loader }
                if ($r -and $r.Ok) { Show-Toast (T 'create.sent') 4 } else { Copy-CreationCode $c }
            } catch { Write-Log "Partage : $_"; Show-Toast (T 'create.share.fail') 4 }
        })
        [void]$m.Items.Add($mi)
    }
    $m.PlacementTarget = $button; $m.IsOpen = $true
}
# Fenetre "Inventer un accessoire" : une phrase, le dessin sur ton compagnon, garder ou redessiner
function New-CreationDialog {
    $d = New-TerminalNameDialog $null '' (T 'create.dlg.title') (T 'create.dlg.hint') (T 'create.draw')
    $w = $d.Window; $w.Width = 420; $d.Box.MaxLength = 200; $sp = $d.Box.Parent
    $sp.Children.RemoveAt($sp.Children.Count - 1)
    $im = New-Object Windows.Controls.Image; $im.Width = 190; $im.Height = 190; $im.Margin = '0,12,0,0'; $im.Visibility = 'Collapsed'
    $st = New-Object Windows.Controls.TextBlock; $st.Foreground = Brush '#CFC6E0'; $st.FontSize = 12; $st.TextWrapping = 'Wrap'; $st.Margin = '0,10,0,0'
    # Compte dont le quota sert, au choix : d'abord un compte deja connecte a Claude Code, l'actif si possible
    $accs = @(@($script:State.accounts) | Sort-Object @{ Expression = { -not (Test-CodeReady $_) } }, @{ Expression = { $_.id -ne $script:State.codeActive } }, @{ Expression = { $_.id -ne $script:State.desktopActive } }); $acc = $accs[0]
    $al = New-Object Windows.Controls.WrapPanel; $al.Margin = '0,10,0,0'
    $row = New-Object Windows.Controls.StackPanel; $row.Orientation = 'Horizontal'; $row.HorizontalAlignment = 'Right'; $row.Margin = '0,14,0,0'
    $cancel = New-CreationButton (T 'dlg.cancel') '' { param($s, $e) [Windows.Window]::GetWindow($s).Close() }; $cancel.IsCancel = $true
    $draw = New-CreationButton (T 'create.draw') '' { try { if (Test-CodeReady $script:Cre.Acc) { Start-CreationUi } else { Start-CreationLogin } } catch { Write-Log "Creation : $_"; Set-CreationState 'error' (T 'create.err.draw') } }; $draw.IsDefault = $true
    $keep = New-CreationButton (T 'create.keep') '' { param($s, $e)
        $c = $script:Cre.Draft; if (-not $c) { return }
        if (-not (Save-Creation $c)) { Set-CreationState 'error' (T 'create.full' $CreationMax); return }
        Set-CreationWorn $c $true; $script:Cre.Kept = $true; [Windows.Window]::GetWindow($s).Close()
    }
    $keep.Visibility = 'Collapsed'
    foreach ($x in $cancel, $draw, $keep) { [void]$row.Children.Add($x) }
    foreach ($x in $im, $al, $st, $row) { [void]$sp.Children.Add($x) }
    $tm = New-Object Windows.Threading.DispatcherTimer; $tm.Interval = [TimeSpan]::FromMilliseconds(200); $tm.Add_Tick({ try { Update-CreationUi } catch { $script:Cre.Timer.Stop(); Write-Log "Creation : $_"; Set-CreationState 'error' (T 'create.err.draw') } })
    $script:Cre = @{ Window = $w; Box = $d.Box; Image = $im; Status = $st; Draw = $draw; Keep = $keep; Timer = $tm; Job = $null; Draft = $null; LastIdea = ''; Kept = $false; Accounts = $al; Acc = $acc; Login = $null }
    Show-CreationAccounts; Set-CreationReady
    $w.Add_Closed({ $script:Cre.Timer.Stop(); Stop-CreationDraw $script:Cre.Job; $script:CompDraft = $null })
}
function Show-CreationAccounts {
    $c = $script:Cre; $c.Accounts.Children.Clear(); $accs = @($script:State.accounts)
    if ($accs.Count -lt 2) { return }
    foreach ($a in $accs) {
        [void]$c.Accounts.Children.Add((New-CosmeticPill $a.name $a.id ($a.id -eq $c.Acc.id) { param($s, $e)
                    if (-not $script:Cre.Box.IsEnabled) { return }
                    $script:Cre.Acc = Get-Acc ([string]$s.Tag); Show-CreationAccounts; Set-CreationReady }))
    }
}
# Texte de depart : le quota utilise, ou la connexion a faire une fois
function Set-CreationReady {
    $c = $script:Cre; $n = $(if ($c.Acc) { $c.Acc.name } else { 'Claude Code' })
    Set-CreationState 'ready' $(if (Test-CodeReady $c.Acc) { T 'create.quota' $n } else { T 'create.login.why' $n })
}
function Start-CreationLogin {
    $c = $script:Cre; $cli = Find-ClaudeCli -Any
    if (-not $cli) { Write-Log 'Creation : Claude Code introuvable'; Set-CreationState 'error' (T 'term.nocli'); return }
    $c.Login = Start-CodeLogin $c.Acc $cli
    Set-CreationState 'busy' (T 'create.login.wait'); $c.Timer.Start()
}
function Update-CreationLogin {
    $c = $script:Cre; $r = Get-CodeLoginResult $c.Login
    if (-not $r) { return }
    $c.Timer.Stop(); $a = $c.Login.Acc; $c.Login = $null
    if ($r -eq 'fail') { Set-CreationState 'error' (T 'create.login.fail'); return }
    if ($r -eq 'other') { Set-CreationState 'error' (T 'create.login.other' (Get-CodeEmail $a) $a.name); return }
    Set-CreationReady; [void]$c.Window.Activate()
    if ($c.Box.Text.Trim()) { Start-CreationUi } else { [void]$c.Box.Focus() }
}
function Set-CreationState([string]$state, [string]$text) {
    $c = $script:Cre; $busy = $state -eq 'busy'
    $c.Status.Text = $text; $c.Status.Foreground = Brush $(if ($state -eq 'error') { '#FF7A8A' } else { '#CFC6E0' })
    $c.Box.IsEnabled = -not $busy; $c.Draw.IsEnabled = -not $busy; $c.Image.Opacity = $(if ($busy) { 0.35 } else { 1 })
    $c.Draw.Content = $(if (-not (Test-CodeReady $c.Acc)) { T 'create.login' } elseif ($c.Draft) { T 'create.redraw' } else { T 'create.draw' })
    $c.Keep.Visibility = $(if ($c.Draft -and -not $busy) { 'Visible' } else { 'Collapsed' })
}
function Start-CreationUi {
    $c = $script:Cre; $idea = $c.Box.Text.Trim()
    if (-not $idea) { [void]$c.Box.Focus(); return }
    # Phrase changee apres un premier dessin : c'est une retouche. La meme phrase : un autre essai.
    $prev = $(if ($c.Draft -and $idea -ne $c.LastIdea) { $c.Draft } else { $null })
    $c.Job = Start-CreationDraw $idea $prev $false $c.Acc
    if (-not $c.Job) { Write-Log 'Creation : Claude Code introuvable'; Set-CreationState 'error' (T 'term.nocli'); return }
    $c.LastIdea = $idea; Set-CreationState 'busy' (T 'create.wait'); $c.Timer.Start()
}
function Update-CreationUi {
    $c = $script:Cre; if ($c.Login) { Update-CreationLogin; return }
    $r = Get-CreationResult $c.Job
    if (-not $r) { return }
    if ($r.Retry) { $c.Job = Start-CreationDraw $c.Job.Idea $c.Job.Previous $true $c.Job.Account; return }
    $c.Timer.Stop()
    if ($r.Error) { Set-CreationState 'error' (T $r.Error); return }
    Show-CreationDraft $r.Creation
}
function Show-CreationDraft($cr) {
    $c = $script:Cre; $c.Draft = $cr; $script:CompDraft = $cr
    $cur = [string](Get-Setting 'companionStyle' 'blob'); if ($cur -notin $CompStyles) { $cur = 'blob' }
    $acc = Get-Acc $script:State.desktopActive; $col = $(if ($acc) { [string]$acc.color } else { Convert-ThemeHex '#FF8CC8' })
    $c.Image.Source = Get-CompTile $cur $col @{ $CreationSlots[$cr.slot] = "c-$($cr.id)" } @(-20, -26, 104) 380
    $c.Image.Visibility = 'Visible'; Set-CreationState 'done' (T 'create.done' $cr.name)
}
# Compte actif et sa couleur : l'onglet est refait s'ils changent pendant qu'il est ouvert
function Get-CosmeticAccSig { $a = Get-Acc $script:State.desktopActive; "$($script:State.desktopActive)|$($a.color)" }
function Update-CosmeticAccount {
    if ($ui.ViewStyle.Visibility -ne 'Visible') { return }
    [void](Sync-State)
    if ((Get-CosmeticAccSig) -ne $script:CosAccSig) { Render-Cosmetics }
}
function Render-Cosmetics {
    [void](Sync-State); $script:CosAccSig = Get-CosmeticAccSig
    if (-not (Get-Setting 'styleTabSeen' $false)) { $script:State.settings.styleTabSeen = $true; Save-State; Update-NavDots }
    Render-CosmeticOptions
    $ui.StyleOff.Visibility = $(if (Get-Setting 'bubble' $false) { 'Collapsed' } else { 'Visible' })
    if (-not $ui.CompName.IsKeyboardFocusWithin) { $ui.CompName.Text = [string](Get-Setting 'companionName' '') }
    $cur = [string](Get-Setting 'companionStyle' 'blob'); if ($cur -notin $CompStyles) { $cur = 'blob' }
    $acc = Get-Acc $script:State.desktopActive
    $col = $(if ($acc) { [string]$acc.color } else { Convert-ThemeHex '#FF8CC8' })
    # Allures et options : l'image de ce que ca donne (le nom est dans l'info-bulle)
    $ui.StyleList.Children.Clear(); $script:FacePreviews = @(); $script:TileQueue.Clear()
    $script:TileSig = "$(Get-Setting 'companionGlow' 'acc')|$(Get-Setting 'theme' 'prune')|" + (@(foreach ($k in $CompOptions.Keys) { Get-Setting $k '' }) -join '|')
    foreach ($s in $CompStyles) { [void]$ui.StyleList.Children.Add((New-CosmeticTile 'companionStyle' $s (T "style.$s") ($s -eq $cur) $s $col @{})) }
    $ui.OptList.Children.Clear(); $special = $false
    foreach ($k in $CompOptions.Keys) {
        $o = $CompOptions[$k]
        if ($o.Style -and $o.Style -ne $cur) { continue }
        # Les options propres a l'allure sont reunies sous un seul titre
        if (-not $o.Style -or -not $special) {
            $h = New-Object Windows.Controls.TextBlock; $h.Style = $Window.FindResource('Section')
            $h.Text = $(if ($o.Style) { T 'opt.special' (T "style.$cur") } else { T "opt.$k" }); [void]$ui.OptList.Children.Add($h)
        }
        if ($o.Style) { $special = $true }
        $wp = New-Object Windows.Controls.WrapPanel; $now = Get-CompOpt $k $cur
        foreach ($v in $o.Values) { [void]$wp.Children.Add((New-CosmeticTile $k $v (T "opt.$k.$v") ($v -eq $now) $cur $col @{ $k = $v } $o.Crop)) }
        [void]$ui.OptList.Children.Add($wp)
    }
    Render-Creations $cur $col
    Start-TileQueue
    # Grand apercu a cote des reglages du visage
    try {
        $big = New-CompPreview $cur $col $true; $big.Margin = '0,16,0,0'; $big.VerticalAlignment = 'Center'
        $big.LayoutTransform = New-Object Windows.Media.ScaleTransform(1.45, 1.45)
        $ui.FacePreview.Child = $big; $script:FacePreviews += $script:LastPreview
    } catch { Write-Log "Apercu du visage : $_" }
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
            Start-AppProcess ('-View style -At {0},{1},{2},{3},{4}' -f [int]$Window.Left, [int]$Window.Top, [int]$Window.ActualWidth, [int]$Window.ActualHeight, [int]$ui.StyleScroll.VerticalOffset)
            Show-Busy (T 'style.theme.applying')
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
function Save-CompName {
    $n = ($ui.CompName.Text -replace '\s+', ' ').Trim()
    [void](Sync-State); [void](Get-Setting 'companionName' '')
    if ([string]$script:State.settings.companionName -ne $n) { $script:State.settings.companionName = $n; Save-State }
}
$ui.CompName.Add_LostFocus({ Save-CompName })
$ui.CompName.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $e.Handled = $true; Save-CompName; [void]$ui.StyleScroll.Focus() } })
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
    # Dans une petite fenetre qu'on deplace en cliquant dessus, le deplacement avalerait le clic
    $b.Add_MouseLeftButtonDown({ param($s, $e) $e.Handled = $true })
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
# Fait defiler la page pour que le panneau qui vient de s'ouvrir (couleurs du degrade, reglages de
# l'image) soit visible en entier, sans avoir a le chercher plus bas
function Show-CosmeticPanel($panel) {
    if (-not $panel -or $panel.Visibility -ne 'Visible') { return }
    $ui.StyleScroll.UpdateLayout()
    try {
        $y = $panel.TransformToAncestor($ui.StyleScroll).Transform((New-Object Windows.Point(0, 0))).Y
        $bottom = $y + $panel.ActualHeight + 12 - $ui.StyleScroll.ViewportHeight
        if ($bottom -gt 0) { $ui.StyleScroll.ScrollToVerticalOffset($ui.StyleScroll.VerticalOffset + $bottom) }
    } catch {}
}
$GradSwatches = @('#FF8CC8', '#B79CFF', '#8CC8FF', '#8CEBD7', '#F5E08A', '#FFB38A', '#FF7A8A', '#FFFFFF', '#16131D')
function Render-CosmeticOptions {
    # Taille du compagnon
    $ui.SizeList.Children.Clear()
    $curS = [string](Get-Setting 'companionSize' 'medium')
    foreach ($o in 'small', 'medium', 'large') {
        [void]$ui.SizeList.Children.Add((New-CosmeticPill (T "style.size.$o") $o ($o -eq $curS) { param($s, $e) Set-CosmeticSetting 'companionSize' ([string]$s.Tag) 'medium'; Render-Cosmetics }))
    }
    # Visage : curseurs, forme de la bouche, accessoire
    $script:ImgSliding = $true
    foreach ($p in @(@('FaceMouth', 'compMouth'), @('FaceEyes', 'compEyes'), @('FaceCheeks', 'compCheeks'))) { $ui[$p[0]].Value = 100 * (Get-CompFaceK $p[1]) }
    $script:ImgSliding = $false
    # Couleur du compagnon + halo
    $ui.GlowList.Children.Clear()
    $cur = [string](Get-Setting 'companionGlow' 'acc'); if ($cur -eq 'off') { $cur = 'acc' }
    $acc = Get-Acc $script:State.desktopActive
    $rain = New-Object Windows.Media.LinearGradientBrush; $rain.EndPoint = '1,1'
    for ($i = 0; $i -lt $CompRainbow.Count; $i++) { $rain.GradientStops.Add((New-Object Windows.Media.GradientStop([Windows.Media.ColorConverter]::ConvertFromString($CompRainbow[$i]), ($i / ($CompRainbow.Count - 1))))) }
    # Du compte (petit bonhomme), du theme (palette), arc-en-ciel, puis les couleurs fixes
    foreach ($o in @(@('acc', (AccBrush $(if ($acc) { [string]$acc.color } else { '#FF8CC8' })), [char]0xE77B), @('theme', (AccBrush (Convert-ThemeHex '#FF8CC8' (Get-CompTheme))), [char]0xE790), @('rainbow', $rain, '')) + @($CompPalette | ForEach-Object { , @($_, (AccBrush $_), '') })) {
        $g = New-Object Windows.Controls.Grid; $g.Width = 34; $g.Height = 34; $g.Margin = '0,0,8,8'; $g.Cursor = 'Hand'; $g.Tag = $o[0]
        $e = New-Object Windows.Shapes.Ellipse; $e.Fill = $o[1]; $e.Stroke = Brush $(if ($o[0] -eq $cur) { '#F2EEF8' } else { '#332C42' }); $e.StrokeThickness = $(if ($o[0] -eq $cur) { 3 } else { 1.5 }); [void]$g.Children.Add($e)
        if ($o[2]) { $t = New-Object Windows.Controls.TextBlock; $t.Text = [string]$o[2]; $t.FontFamily = 'Segoe MDL2 Assets'; $t.FontSize = 13; $t.Foreground = AccBrush '#1A1622'; $t.HorizontalAlignment = 'Center'; $t.VerticalAlignment = 'Center'; [void]$g.Children.Add($t) }
        if ($o[0] -notlike '#*') { $g.ToolTip = T "style.glow.$($o[0])" }
        $g.Add_MouseLeftButtonUp({ param($s, $e) Set-CosmeticSetting 'companionGlow' ([string]$s.Tag) 'acc'; Render-Cosmetics })
        [void]$ui.GlowList.Children.Add($g)
    }
    $halo = [bool](Get-Setting 'companionHalo' $true) -and [string](Get-Setting 'companionGlow' 'acc') -ne 'off'
    # Halo : sa propre ligne (allume / eteint)
    $ui.HaloList.Children.Clear()
    foreach ($o in 'on', 'off') {
        [void]$ui.HaloList.Children.Add((New-CosmeticPill (T "style.halo.$o") $o (($o -eq 'on') -eq $halo) {
            param($s, $e)
            if ([string](Get-Setting 'companionGlow' 'acc') -eq 'off') { Set-CosmeticSetting 'companionGlow' 'acc' 'acc' }
            Set-CosmeticSetting 'companionHalo' ([string]$s.Tag -eq 'on') $true; Render-Cosmetics
        }))
    }
    # Fond
    $ui.BackList.Children.Clear()
    $cur = [string](Get-Setting 'background' 'plain'); if ($cur -eq 'animated') { $cur = 'gradient' }
    foreach ($o in @(@('plain', [string][char]0xE91F), @('gradient', [string][char]0xE790), @('image', [string][char]0xEB9F))) {
        [void]$ui.BackList.Children.Add((New-CosmeticPill (T "style.back.$($o[0])") $o[0] ($o[0] -eq $cur) {
            param($s, $e)
            $m = [string]$s.Tag
            if ($m -eq 'image' -and -not (Get-BackImagePath) -and -not (Select-BackImage)) { return }
            Set-CosmeticSetting 'background' $m 'plain'; Set-WindowBackground; Render-Cosmetics
            Show-CosmeticPanel $(if ($m -eq 'image') { $ui.ImgPanel } elseif ($m -eq 'gradient') { $ui.GradPanel })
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
$ui.BtnCreNew.Add_Click({
    try { New-CreationDialog; [void]$script:Cre.Window.ShowDialog(); if ($script:Cre.Kept) { Render-Cosmetics } } catch { Write-Log "Creation : $_"; Show-Toast (T 'create.err.draw') 4 }
})
$ui.BtnCrePaste.Add_Click({
    try {
        $def = ''; try { $x = [Windows.Clipboard]::GetText(); if (ConvertFrom-CreationCode $x) { $def = $x } } catch {}
        $t = Read-TerminalName $null $def (T 'create.paste') (T 'create.paste.hint') (T 'create.paste.ok')
        if (-not $t) { return }
        $c = ConvertFrom-CreationCode $t
        if (-not $c) { Show-Toast (T 'create.paste.bad') 5; return }
        if (-not (Save-Creation $c)) { Show-Toast (T 'create.full' $CreationMax) 5; return }
        Set-CreationWorn $c $true; Render-Cosmetics
    } catch { Write-Log "Code de creation : $_"; Show-Toast (T 'create.paste.bad') 5 }
})
function Update-FacePreviews { foreach ($c in @($script:FacePreviews)) { try { Set-CompFace $c } catch { Write-Log "Visage : $_" } } }
$ui.BtnFaceReset.Add_Click({
    [void](Sync-State)
    foreach ($k in @('compMouth', 'compEyes', 'compCheeks') + @($CompOptions.Keys)) { $script:State.settings.PSObject.Properties.Remove($k) }
    Save-State; Render-Cosmetics
})
# Reglages de l'image et du visage : appliques en direct, enregistres un instant apres
$script:ImgSave = New-Object Windows.Threading.DispatcherTimer; $script:ImgSave.Interval = [TimeSpan]::FromMilliseconds(500)
$script:ImgSave.Add_Tick({ $script:ImgSave.Stop(); Save-State })
foreach ($pair in @(@('ImgVeil', 'imgVeil'), @('ImgZoom', 'imgZoom'), @('ImgX', 'imgX'), @('ImgY', 'imgY'), @('FaceMouth', 'compMouth'), @('FaceEyes', 'compEyes'), @('FaceCheeks', 'compCheeks'))) {
    $ui[$pair[0]].Tag = $pair[1]
    $ui[$pair[0]].Add_ValueChanged({ param($s, $e)
        if ($script:ImgSliding) { return }
        [void](Get-Setting ([string]$s.Tag) 0); $script:State.settings.([string]$s.Tag) = [int]$s.Value
        if ([string]$s.Tag -like 'img*') { Set-WindowBackground } else { Update-FacePreviews }
        $script:ImgSave.Stop(); $script:ImgSave.Start()
    })
}
$ui.BtnBackImg.Add_Click({ if (Select-BackImage) { $script:BackBmpPath = $null; Set-CosmeticSetting 'background' 'image' 'plain'; Set-WindowBackground; Render-Cosmetics; Show-CosmeticPanel $ui.ImgPanel } })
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
    if ([int][Windows.Input.Keyboard]::Modifiers -ne 0) { return }
    if ("$($e.Key)" -match '^(D|NumPad)([1-9])$') {
        $accs = @($script:State.accounts)
        $n = [int]$Matches[2]
        if ($n -le $accs.Count) { $e.Handled = $true; Start-SwitchUi $accs[$n - 1] }
    }
})

# Fleches haut/bas : choisir une carte (halo), Entree : basculer dessus
$script:KbSel = $null
function Show-KbSel {
    $i = 0
    foreach ($c in @($ui.AccountList.Children)) {
        if ($null -ne $script:KbSel -and $i -eq $script:KbSel) {
            $fx = New-Object Windows.Media.Effects.DropShadowEffect
            $fx.Color = $(try { $Window.FindResource('Accent').Color } catch { [Windows.Media.Colors]::White }); $fx.ShadowDepth = 0; $fx.BlurRadius = 16; $fx.Opacity = 0.95
            $c.Effect = $fx; $c.BringIntoView()
        } elseif ($c.Effect -is [Windows.Media.Effects.DropShadowEffect]) { $c.Effect = $null }
        $i++
    }
}
$Window.Add_PreviewKeyDown({ param($s, $e)
    if ($script:CapturingHotkey -or $ui.ViewAccounts.Visibility -ne 'Visible') { return }
    if ($ui.Dialog.Visibility -eq 'Visible' -or $ui.Confirm.Visibility -eq 'Visible' -or $ui.Overlay.Visibility -eq 'Visible') { return }
    if ($e.OriginalSource -is [Windows.Controls.TextBox] -or [int][Windows.Input.Keyboard]::Modifiers -ne 0) { return }
    $n = $ui.AccountList.Children.Count
    if (-not $n) { return }
    if ($e.Key -eq 'Down' -or $e.Key -eq 'Up') {
        $d = $(if ($e.Key -eq 'Down') { 1 } else { -1 })
        $i = $(if ($null -eq $script:KbSel) { if ($d -gt 0) { 0 } else { $n - 1 } } else { $script:KbSel + $d })
        $script:KbSel = [Math]::Max(0, [Math]::Min($n - 1, $i))
        Show-KbSel; $e.Handled = $true
    } elseif ($e.Key -eq 'Return' -and $null -ne $script:KbSel) {
        $acc = @($script:State.accounts)[$script:KbSel]
        if ($acc) { $e.Handled = $true; Start-SwitchUi $acc }
    }
})
# La souris reprend la main : plus de carte choisie au clavier
$ui.AccountList.Add_PreviewMouseDown({ if ($null -ne $script:KbSel) { $script:KbSel = $null; Show-KbSel } })

# Rafraichit la fenetre si l'icone (ou un raccourci) a change l'etat pendant qu'elle est ouverte
$stateTimer = New-Object Windows.Threading.DispatcherTimer
$stateTimer.Interval = [TimeSpan]::FromSeconds(1)
$stateTimer.Add_Tick({
    if ($script:Standby -or $script:Switching -or $script:CapturingHotkey) { return }
    if ($ui.Dialog.Visibility -eq 'Visible' -or $ui.Confirm.Visibility -eq 'Visible' -or $ui.Overlay.Visibility -eq 'Visible') { return }
    if ($ui.ViewAccounts.Visibility -ne 'Visible') {
        try { Update-CosmeticAccount } catch { Write-Log "Cosmetique : $_" }
        $script:DotTick = ($script:DotTick + 1) % 10
        if ($script:DotTick -eq 0) { try { [void](Update-CodeSess); Update-NavDots } catch { Write-Log "Pastilles : $_" } }
        return
    }
    if (Sync-State) { Render-Accounts; return }
    # Etat des sessions Claude Code : toutes les 2 s, cartes redessinees seulement s'il a change
    $script:SessTick = -not $script:SessTick
    if (-not $script:SessTick) { return }
    $old = $script:CodeSessSig
    # Lecture faite en fond pendant les 2 dernieres secondes ; la suivante part tout de suite
    $got = Update-CodeSess -FromBg
    Start-BgRead
    if ($got -and $script:CodeSessSig -ne $old) { Render-Accounts -Partial }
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
$Window.Add_ContentRendered({ Update-NavDots
    if ($View -eq 'style') {
        Set-View 'ViewStyle'; Render-Cosmetics
        # Relance apres un changement de theme : la page reprend la ou elle etait
        if ($script:AtScroll) { $Window.UpdateLayout(); $ui.StyleScroll.ScrollToVerticalOffset($script:AtScroll) }
    }
    elseif ($View -eq 'settings' -and -not $script:Standby) { Set-View 'ViewSettings' }
    elseif ($View -eq 'notes' -and -not $script:Standby) { Show-Notes }
    if ($At) {
        $ev = $null
        try { if ([Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchThemeReady', [ref]$ev)) { [void]$ev.Set(); $ev.Dispose() } } catch {}
        if ($script:WindowMutex) { try { [void]$script:WindowMutex.WaitOne(10000) } catch [Threading.AbandonedMutexException] {} }
    }
})
if ($At -match '^(-?\d+),(-?\d+),(\d+),(\d+)(?:,(\d+))?$') {
    $Window.WindowStartupLocation = 'Manual'; $Window.Left = [int]$Matches[1]; $Window.Top = [int]$Matches[2]; $Window.Width = [int]$Matches[3]; $Window.Height = [int]$Matches[4]
    $script:AtScroll = $(if ($Matches[5]) { [int]$Matches[5] } else { 0 })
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
    if (-not $script:Standby -and -not $script:WindowReadyEv) { try { $script:WindowReadyEv = New-Object Threading.EventWaitHandle($true, [Threading.EventResetMode]::ManualReset, $WindowReadyName) } catch {} }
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

# Barre de chargement (va-et-vient) pendant une attente sans autre signe
function Show-LoadBar([bool]$on) {
    if (-not $on) { $ui.LoadBarX.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $null); $ui.LoadBar.Visibility = 'Collapsed'; return }
    $ui.LoadBar.Visibility = 'Visible'
    $an = New-Object Windows.Media.Animation.DoubleAnimation(-90, 420, [TimeSpan]::FromMilliseconds(900))
    $an.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
    $an.EasingFunction = New-Object Windows.Media.Animation.SineEase
    $ui.LoadBarX.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $an)
}
# Cartes remplies juste apres le premier affichage (la fenetre apparait ~0,8 s plus tot), en fondu
if ($null -eq $script:Quota) { $script:Quota = @{} }; if ($null -eq $script:CodeSess) { $script:CodeSess = @{} }; if ($null -eq $script:AccSig) { $script:AccSig = @{} }
if ($script:State.accounts.Count -eq 0) { Show-Guide $true }
else {
    Set-View 'ViewAccounts'
    if ($env:CLAUDESWITCH_SNAPSHOT) { Render-Accounts }
    else {
        $ui.AccountList.Opacity = 0
        Show-LoadBar $true
        $Window.Add_ContentRendered({
            if ($script:FirstCards) { return }; $script:FirstCards = $true
            [void]$Window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{
                try { Render-Accounts } catch { Write-Log "Comptes : $_" }
                Show-LoadBar $false
                $fa = New-Object Windows.Media.Animation.DoubleAnimation(0, 1, [TimeSpan]::FromMilliseconds(160))
                $fa.FillBehavior = 'Stop'; $ui.AccountList.Opacity = 1
                $ui.AccountList.BeginAnimation([Windows.UIElement]::OpacityProperty, $fa)
            })
        })
    }
}
# Fenetre laissee ouverte : on revérifie toutes les heures, le bandeau apparait tout seul
$script:UpdHourly = New-Object Windows.Threading.DispatcherTimer; $script:UpdHourly.Interval = [TimeSpan]::FromHours(1)
$script:UpdHourly.Add_Tick({ if (-not $script:Remote) { Start-UpdateCheck } })
$script:UpdHourly.Start()
$stateTimer.Start()
# Icone active par defaut : raccourci de demarrage (re)cree, icone lancee si absente
if ((Get-TraySetting) -and $script:State.accounts.Count -gt 0) { try { Set-TrayEnabled $true } catch { Write-Log "Icone : $_" } }

# Windows garde en cache l'icone d'un raccourci par chemin de fichier : quand l'icone change,
# on la copie sous un nouveau nom (empreinte du fichier) et on y fait pointer nos raccourcis.
function Update-ShortcutIcons {
    if ($env:CLAUDESWITCH_ROOT) { return }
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
# Apres l'affichage (la fenetre apparait ~0,3 s plus tot) : mises a jour, menage, icones, page Reglages
$Window.Add_ContentRendered({
    [void]$Window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::ApplicationIdle, [Action]{
        Start-UpdateCheck
        Start-BackupCleanup
        try { Update-ShortcutIcons } catch { Write-Log "Icones des raccourcis : $_" }
        if ($script:SettingsDirty) { try { Update-SettingsView } catch { Write-Log "Reglages : $_" } }
    })
})

# Outil de verification (outils\Snapshot.ps1) : chaque ecran est enregistre en PNG, hors de l'ecran
if ($env:CLAUDESWITCH_SNAPSHOT) {
    $Window.WindowStartupLocation = 'Manual'; $Window.Left = -30000; $Window.Top = -30000; $Window.ShowInTaskbar = $false
    $Window.Add_ContentRendered({
        function Save-Snap([string]$name) {
            # laisse finir les animations du XAML (interrupteurs) avant la capture
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.ElapsedMilliseconds -lt 300 -or ($script:TileBusy -and $sw.ElapsedMilliseconds -lt 8000)) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 15 }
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
                $ui.ViewSettings.Children[1].ScrollToEnd(); Save-Snap 'reglages2'
                $ui.ViewSettings.Children[1].UpdateLayout(); $ui.DuoStatus.BringIntoView(); $ui.ViewSettings.Children[1].UpdateLayout(); Save-Snap 'reglages-duo'; Set-View 'ViewAccounts'
                Open-Dialog $null; Save-Snap 'ajout'; $ui.Dialog.Visibility = 'Collapsed'
                Show-Notes; Save-Snap 'notes'; Set-View 'ViewAccounts'
                Set-View 'ViewStyle'; Render-Cosmetics; Save-Snap 'style'; $ui.StyleScroll.ScrollToVerticalOffset(330); $ui.StyleScroll.UpdateLayout(); Save-Snap 'style-options'; $ui.StyleScroll.ScrollToBottom(); $ui.StyleScroll.UpdateLayout(); Save-Snap 'style2'; $ui.StyleScroll.ScrollToTop(); Set-View 'ViewAccounts'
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
                # Signaler un souci (rapport deplie)
                $rd = New-ReportDialog (Get-ProblemReport @('[ok] ' + (T 'health.noerrors'))); $rd.Desc.Text = 'Le compagnon a disparu après la mise à jour.'; $rd.Expander.IsExpanded = $true
                $rc = $rd.Window.Content; $rd.Window.Content = $null
                $rc.Measure((New-Object Windows.Size(480, [double]::PositiveInfinity))); $rc.Arrange((New-Object Windows.Rect(0, 0, 480, $rc.DesiredSize.Height))); $rc.UpdateLayout()
                $rbm = New-Object Windows.Media.Imaging.RenderTargetBitmap(480, [int]$rc.DesiredSize.Height, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $rbm.Render($rc)
                $re = New-Object Windows.Media.Imaging.PngBitmapEncoder; $re.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rbm))
                $rf = [IO.File]::Create((Join-Path $env:CLAUDESWITCH_SNAPSHOT "$script:Lang-signaler.png")); try { $re.Save($rf) } finally { $rf.Close() }
                # Menu du bouton terminal : nouvelle conversation / reprendre
                $tm = New-TerminalMenu @($script:State.accounts)[0]; $its = @($tm.Items); $tm.Items.Clear()
                $mb = $tm.Template.LoadContent(); $sp = $mb.Child; $sp.IsItemsHost = $false
                foreach ($it in $its) { [void]$sp.Children.Add($it) }
                $mb.Measure((New-Object Windows.Size(380, [double]::PositiveInfinity))); $mb.Arrange((New-Object Windows.Rect(0, 0, 380, $mb.DesiredSize.Height))); $mb.UpdateLayout()
                $mbb = New-Object Windows.Media.Imaging.RenderTargetBitmap(380, [int]$mb.DesiredSize.Height, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $mbb.Render($mb)
                $me = New-Object Windows.Media.Imaging.PngBitmapEncoder; $me.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($mbb))
                $mf = [IO.File]::Create((Join-Path $env:CLAUDESWITCH_SNAPSHOT "$script:Lang-menu-terminal.png")); try { $me.Save($mf) } finally { $mf.Close() }
                # --- Verifications automatiques (outils\Test-Fenetre.ps1 lit verifs-<langue>.txt) ---
                $vf = Join-Path $env:CLAUDESWITCH_SNAPSHOT "verifs-$script:Lang.txt"; Set-Content $vf '' -Encoding UTF8
                function Write-Verif([string]$name, [bool]$ok) { Add-Content $vf ($(if ($ok) { 'OK    ' } else { 'ECHEC ' }) + $name) -Encoding UTF8 }
                function Save-Element($el, [int]$w, [string]$name) {
                    $el.Measure((New-Object Windows.Size($w, [double]::PositiveInfinity))); $el.Arrange((New-Object Windows.Rect(0, 0, $w, $el.DesiredSize.Height))); $el.UpdateLayout()
                    $eb = New-Object Windows.Media.Imaging.RenderTargetBitmap($w, [int]$el.DesiredSize.Height, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $eb.Render($el)
                    $ee = New-Object Windows.Media.Imaging.PngBitmapEncoder; $ee.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($eb))
                    $ef = [IO.File]::Create((Join-Path $env:CLAUDESWITCH_SNAPSHOT "$script:Lang-$name.png")); try { $ee.Save($ef) } finally { $ef.Close() }
                }
                function Send-Key([string]$k) {
                    # Comme une vraie touche : d'abord PreviewKeyDown, puis KeyDown si personne ne l'a prise
                    $src = [Windows.PresentationSource]::FromVisual($Window)
                    $ka = New-Object Windows.Input.KeyEventArgs([Windows.Input.Keyboard]::PrimaryDevice, $src, 0, [Windows.Input.Key]$k)
                    $ka.RoutedEvent = [Windows.UIElement]::PreviewKeyDownEvent; $Window.RaiseEvent($ka)
                    if ($ka.Handled) { return $true }
                    $kb = New-Object Windows.Input.KeyEventArgs([Windows.Input.Keyboard]::PrimaryDevice, $src, 0, [Windows.Input.Key]$k)
                    $kb.RoutedEvent = [Windows.UIElement]::KeyDownEvent; $Window.RaiseEvent($kb)
                    return $kb.Handled
                }
                # Clavier : fleches pour choisir, Entree pour basculer (bascule remplacee le temps du test)
                try {
                    $cards = @($ui.AccountList.Children)
                    $h1 = Send-Key 'Down'
                    Write-Verif 'clavier : fleche bas choisit la 1re carte (halo)' ($h1 -and $script:KbSel -eq 0 -and $cards[0].Effect -is [Windows.Media.Effects.DropShadowEffect])
                    [void](Send-Key 'Down'); [void](Send-Key 'Down'); [void](Send-Key 'Down')
                    Write-Verif 'clavier : reste sur la derniere carte' ($script:KbSel -eq $cards.Count - 1 -and $cards[0].Effect -eq $null)
                    Save-Snap 'clavier'
                    [void](Send-Key 'Up')
                    $realSwitch = ${function:Start-SwitchUi}; $script:SwitchedTo = $null
                    ${function:script:Start-SwitchUi} = { param($acc) $script:SwitchedTo = $acc.id }
                    try {
                        [void](Send-Key 'Return')
                        Write-Verif 'clavier : Entree bascule sur la carte choisie' ($script:SwitchedTo -eq @($script:State.accounts)[$cards.Count - 2].id)
                        $script:SwitchedTo = $null; [void](Send-Key 'D2')
                        Write-Verif 'clavier : touche 2 bascule sur le 2e compte' ($script:SwitchedTo -eq @($script:State.accounts)[1].id)
                        $script:SwitchedTo = $null; [void](Send-Key 'NumPad1')
                        Write-Verif 'clavier : pave numerique 1 bascule sur le 1er compte' ($script:SwitchedTo -eq @($script:State.accounts)[0].id)
                    } finally { ${function:script:Start-SwitchUi} = $realSwitch }
                    Render-Accounts
                    Write-Verif 'clavier : le halo survit au rafraichissement des cartes' (@($ui.AccountList.Children)[$script:KbSel].Effect -is [Windows.Media.Effects.DropShadowEffect])
                    $script:KbSel = $null; Show-KbSel
                } catch { Write-Verif "clavier : erreur $_" $false }
                # Recherche dans Reprendre
                try {
                    $sd = New-ConversationSearchDialog @($script:State.accounts)[0]
                    $nAll = $sd.List.Items.Count
                    Write-Verif "recherche : toutes les conversations listees ($nAll)" ($nAll -eq 4 -and $sd.List.SelectedIndex -eq 0)
                    $sd.Box.Text = 'MENU'
                    Write-Verif 'recherche : filtre en tapant (sans casse)' ($sd.List.Items.Count -eq 1 -and $sd.List.Items[0].Tag.Untitled)
                    $sd.Box.Text = 'corriger notif'
                    Write-Verif 'recherche : plusieurs mots' ($sd.List.Items.Count -eq 1 -and $sd.List.Items[0].Tag.Title -like 'Corriger*')
                    $sd.Box.Text = ''
                    $sc = $sd.Window.Content; $sd.Window.Content = $null; Save-Element $sc 460 'recherche'
                    $sd.Box.Text = 'zzzz'
                    Write-Verif 'recherche : message si rien ne correspond' ($sd.List.Items.Count -eq 1 -and $sd.List.Items[0] -is [Windows.Controls.TextBlock])
                } catch { Write-Verif "recherche : erreur $_" $false }
                # Panneau de l'icone
                try {
                    $script:CompSess = $script:CodeSess
                    $tp = New-TrayPanel $false
                    $pc = $tp.Content; $tp.Content = $null; Save-Element $pc 340 'panneau-icone'
                    $txt = @(); $stack = New-Object Collections.Stack; $stack.Push($pc)
                    while ($stack.Count) { $o = $stack.Pop(); if ($o -is [Windows.Controls.TextBlock]) { $txt += $(if ($o.Inlines.Count) { (@($o.Inlines | ForEach-Object { if ($_ -is [Windows.Documents.Run]) { $_.Text } }) -join '') } else { $o.Text }) }; for ($ci = 0; $ci -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($o); $ci++) { $stack.Push([Windows.Media.VisualTreeHelper]::GetChild($o, $ci)) } }
                    $all = $txt -join '|'
                    Write-Verif 'icone : comptes et bouton ouvrir' ($all -like "*$(T 'tray.open')*" -and $all -like '*Travail*')
                    $tp.Close()
                } catch { Write-Verif "icone : erreur $_" $false }
                # Cosmetique : un curseur du visage change l'apercu en direct
                try {
                    $swc = [Diagnostics.Stopwatch]::StartNew(); Set-CosmeticSetting 'compAcc' 'crown' 'none'; Render-Cosmetics; $msc = $swc.ElapsedMilliseconds
                    while ($script:TileBusy -and $swc.ElapsedMilliseconds -lt 8000) { [System.Windows.Forms.Application]::DoEvents() }
                    $noImg = @(foreach ($p in @($ui.StyleList) + @($ui.OptList.Children | Where-Object { $_ -is [Windows.Controls.WrapPanel] })) { foreach ($b in $p.Children) { if (-not $b.Child.Source) { [string]$b.Tag } } })
                    Write-Verif "cosmetique : toutes les images des choix (clic $msc ms, images $($swc.ElapsedMilliseconds) ms) $noImg" (-not $noImg.Count -and -not $script:TileBusy)
                    $ui.FaceMouth.Value = 180
                    $fp = @($script:FacePreviews)
                    Write-Verif 'cosmetique : bouche reglee en direct' ($fp.Count -eq 1 -and $fp[-1].Mouth.RenderTransform.ScaleX -eq 1.8 -and [int](Get-Setting 'compMouth' 100) -eq 180)
                    $ui.BtnFaceReset.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                    $fp = @($script:FacePreviews)
                    Write-Verif 'cosmetique : visage remis d''origine' ($ui.FaceMouth.Value -eq 100 -and $fp[-1].Mouth.RenderTransform.ScaleX -eq 1)
                } catch { Write-Verif "cosmetique : erreur $_" $false }
                # Creations : liste, fenetre de dessin (sans appeler Claude), garder
                try {
                    $mk = { param($n, $by, $d, $f) ConvertTo-Creation ([pscustomobject]@{ name = $n; slot = 'head'; by = $by; shapes = @([pscustomobject]@{ d = $d; fill = $f; stroke = '#2A1650'; width = 1.8 }) }) }
                    [void](Save-Creation (& $mk 'Petit chapeau' 'Léa' 'M 14,8 L 32,-18 L 50,8 Z' '#7A4FC0'))
                    $snapCre = { param($n)
                        $cb = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]$cw.ActualWidth, [int]$cw.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32); $cb.Render($cw.Content)
                        $ce = New-Object Windows.Media.Imaging.PngBitmapEncoder; $ce.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($cb)); $cf = [IO.File]::Create((Join-Path $env:CLAUDESWITCH_SNAPSHOT "$script:Lang-$n.png")); try { $ce.Save($cf) } finally { $cf.Close() }
                    }
                    New-CreationDialog; $cw = $script:Cre.Window; $cw.Owner = $null; $cw.WindowStartupLocation = 'Manual'; $cw.Left = -30000; $cw.Top = -30000; $cw.Show()
                    # Clic sur un autre compte : choisi, sans que la fenetre prenne le clic pour un deplacement
                    Write-Verif 'creations : compte pas connecte = bouton Se connecter, tous les comptes au choix' ([string]$script:Cre.Draw.Content -eq (T 'create.login') -and $script:Cre.Accounts.Children.Count -eq @($script:State.accounts).Count)
                    $cw.UpdateLayout(); & $snapCre 'creation-connexion'
                    $gca = ${function:Test-CodeReady}; ${function:script:Test-CodeReady} = { $true }
                    try {
                        $script:Cre.Acc = $script:State.accounts[0]; Show-CreationAccounts
                        $hit = $script:Cre.Accounts.Children[1]; $hd = $false
                        foreach ($re in [Windows.Input.Mouse]::MouseDownEvent, [Windows.Input.Mouse]::MouseUpEvent) {
                            $ma = New-Object Windows.Input.MouseButtonEventArgs([Windows.Input.Mouse]::PrimaryDevice, 0, [Windows.Input.MouseButton]::Left); $ma.RoutedEvent = $re
                            $hit.RaiseEvent($ma); if ($re -eq [Windows.Input.Mouse]::MouseDownEvent) { $hd = $ma.Handled }
                        }
                        Write-Verif 'creations : autre compte choisi d''un clic' ($hd -and $script:Cre.Acc.id -eq $script:State.accounts[1].id)
                    } catch { Write-Verif "creations : erreur $_" $false }
                    $script:Cre.Box.Text = 'un beret rouge'; Show-CreationDraft (& $mk 'Beret rouge' '' 'M 8,8 C 8,-12 56,-12 56,8 Z' '#D0304A'); $cw.UpdateLayout()
                    & $snapCre 'creation-fenetre'; ${function:script:Test-CodeReady} = $gca
                    $script:Cre.Keep.RaiseEvent((New-Object Windows.RoutedEventArgs([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                    Set-View 'ViewStyle'; Render-Cosmetics; $ui.StyleScroll.ScrollToVerticalOffset(300); $ui.StyleScroll.UpdateLayout(); Save-Snap 'creations'
                    Write-Verif 'creations : gardee, portee et listee' ($ui.CreList.Children.Count -eq 2 -and [string](Get-Setting 'compAcc' 'none') -like 'c-*' -and $script:FacePreviews[-1].C_compAcc.Children.Count -eq 1 -and $null -eq $script:CompDraft)
                    # Compte change pendant que l'onglet est ouvert : "couleur du compte" suit
                    $o0 = $script:State.desktopActive; $oth = @($script:State.accounts | Where-Object { $_.id -ne $o0 -and $_.color -ne (Get-Acc $o0).color })[0]
                    $script:State.desktopActive = $oth.id; Save-State; Update-CosmeticAccount
                    Write-Verif 'cosmetique : couleur du compte suit le changement de compte' ([string]$ui.GlowList.Children[0].Children[0].Fill.Color -eq [string][Windows.Media.ColorConverter]::ConvertFromString([string]$oth.color) -and $script:FacePreviews[-1].BaseColor -eq [string]$oth.color)
                    $script:State.desktopActive = $o0; Save-State; Update-CosmeticAccount
                    Set-CosmeticSetting 'compAcc' 'none' 'none'; $ui.StyleScroll.ScrollToTop(); Set-View 'ViewAccounts'
                } catch { Write-Verif "creations : erreur $_" $false }
                # Reglages : nouveaux elements presents et traduits
                Write-Verif 'reglages : fenetre prete en avance (active par defaut)' ([bool]$ui.TogglePrewarm.IsChecked)
                Write-Verif 'reglages : boutons sauvegarder / restaurer' ($ui.BtnExport.Content -eq (T 'set.export') -and $ui.BtnImport.Content -eq (T 'set.import') -and $ui.BtnExport.Content -notlike '*@@*')
                Show-Guide $false
            } else { Show-Guide $true }
            for ($i = 1; $i -le (Get-GuideCount); $i++) { Set-GuideStep $i; Save-Snap "guide$i" }
        } catch { Write-Log "Snapshot : $_" }
        $Window.Close()
    })
}
# Fenetre preparee en avance par l'icone : chargee hors de l'ecran, ni dans la barre des taches ni dans
# Alt+Tab, jusqu'a ce qu'on la demande
function Set-ToolWindow([bool]$on) {
    try {
        if (-not ('CS.WinEx' -as [type])) { Add-Type -Name WinEx -Namespace CS -MemberDefinition '[DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int i); [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int i, int v);' }
        $h = (New-Object Windows.Interop.WindowInteropHelper($Window)).Handle
        $st = [CS.WinEx]::GetWindowLong($h, -20)
        $st = $(if ($on) { $st -bor 0x80 } else { $st -band (-bnot 0x80) })
        [void][CS.WinEx]::SetWindowLong($h, -20, $st)
    } catch {}
}
$script:Standby = [bool]$Standby -and -not $env:CLAUDESWITCH_SNAPSHOT
if ($script:Standby) {
    $Window.WindowStartupLocation = 'Manual'; $Window.Left = -32000; $Window.Top = -32000
    $Window.ShowInTaskbar = $false; $Window.ShowActivated = $false
    $script:StandbyStamp = (Get-Item (Join-Path $AppDir 'ClaudeSwitch.ps1')).LastWriteTimeUtc
    $script:StandbyBorn = Get-Date
    # Lancee par l'icone pour une mise a jour silencieuse (pas de fenetre preparee avant)
    if ($View -eq 'update') { $script:SilentUpd = $true; $script:SilentAt = Get-Date }
    $Window.Add_SourceInitialized({ Set-ToolWindow $true })
    Write-Log 'Fenetre preparee en avance'
}
function Show-StandbyWindow {
    $script:Standby = $false
    [void](Sync-State); Set-Lang
    if (@($script:State.accounts).Count) {
        Set-View 'ViewAccounts'
        # Cartes remises a jour juste apres l'apparition (sinon ~0,3 s d'attente de plus)
        [void]$Window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background, [Action]{ try { Render-Accounts } catch { Write-Log "Comptes : $_" } })
    }
    $wa = [Windows.SystemParameters]::WorkArea
    $Window.Left = $wa.Left + [Math]::Max(0, ($wa.Width - $Window.ActualWidth) / 2)
    $Window.Top = $wa.Top + [Math]::Max(0, ($wa.Height - $Window.ActualHeight) / 2)
    Set-ToolWindow $false
    $Window.ShowInTaskbar = $true
    # Tu ouvres la fenetre pendant qu'une mise a jour silencieuse se prepare : elle attend (la carte
    # « mise a jour » reste proposee normalement)
    if ($script:SilentUpd -and -not $script:UpdAuto) { $script:SilentUpd = $false; $script:UpdAuto = $true; $script:View = '' }
    if (-not $script:WindowVisibleEv) { try { $script:WindowVisibleEv = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::ManualReset, $WindowVisibleName) } catch {} }
}
# Une autre ouverture de l'app demande la fenetre : on la ramene devant
if ($script:WindowShowEv) {
    $showTimer = New-Object Windows.Threading.DispatcherTimer
    $showTimer.Interval = [TimeSpan]::FromMilliseconds(100)
    $showTimer.Add_Tick({
        if ($script:WindowQuitEv -and $script:WindowQuitEv.WaitOne(0)) { $Window.Close(); return }
        if ($script:Standby) {
            # Plus d'icone, ou app mise a jour : cette fenetre preparee n'a plus lieu d'etre
            $script:StandbyTick = ($script:StandbyTick + 1) % 8
            if ($script:StandbyTick -eq 0 -and -not $script:SilentUpd -and (-not (Test-TrayRunning) -or (Get-Item (Join-Path $AppDir 'ClaudeSwitch.ps1')).LastWriteTimeUtc -ne $script:StandbyStamp)) { Write-Log 'Fenetre preparee : plus utile, elle se ferme'; $Window.Close(); return }
            # Mise a jour silencieuse demandee par l'icone (personne n'utilise l'app)
            if ($script:StandbyTick -eq 4 -and -not $script:SilentUpd -and (Test-Path $AutoUpdFile)) {
                Remove-Item $AutoUpdFile -Force -ErrorAction SilentlyContinue
                Write-Log 'Mise a jour silencieuse demandee'
                $script:SilentUpd = $true; $script:SilentAt = Get-Date; $script:View = 'update'; $script:UpdAuto = $false; Start-UpdateCheck
            }
            # Rien a installer finalement (tests pas encore passes, reseau) : la fenetre redevient normale
            if ($script:SilentUpd -and $script:SilentAt -and ((Get-Date) - $script:SilentAt).TotalMinutes -gt 5) { $script:SilentUpd = $false; $script:View = '' }
            # Prete et cachee depuis 20 s : la memoire du chargement est rendue a Windows (elle revient
            # d'elle-meme, en memoire vive, quand on montre la fenetre)
            if (-not $script:StandbyTrimmed -and ((Get-Date) - $script:StandbyBorn).TotalSeconds -gt 20) {
                $script:StandbyTrimmed = $true
                try {
                    [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()
                    if (-not ('CS.Mem' -as [type])) { Add-Type -Name Mem -Namespace CS -MemberDefinition '[DllImport("kernel32.dll")] public static extern bool SetProcessWorkingSetSize(IntPtr p, IntPtr min, IntPtr max);' }
                    [void][CS.Mem]::SetProcessWorkingSetSize((Get-Process -Id $PID).Handle, [IntPtr](-1), [IntPtr](-1))
                } catch {}
            }
            # Fenetre preparee alors que le reglage est coupe (lancee pour une mise a jour) : elle s'en va ensuite
            if ($script:StandbyTick -eq 2 -and -not $script:SilentUpd -and -not [bool](Get-Setting 'prewarm' $true) -and ((Get-Date) - $script:StandbyBorn).TotalMinutes -gt 3) { $Window.Close(); return }
        }
        if (-not $script:WindowShowEv.WaitOne(0)) { return }
        if ($script:Standby) { try { Show-StandbyWindow } catch { Write-Log "Fenetre preparee : $_"; $Window.Left = 100; $Window.Top = 100; $Window.ShowInTaskbar = $true } }
        $req = Get-WindowRequest
        if ($req -eq 'style') { Set-View 'ViewStyle'; Render-Cosmetics }
        elseif ($req -eq 'update') { $script:View = 'update'; Start-UpdateCheck }
        if ($Window.WindowState -eq 'Minimized') { $Window.WindowState = 'Normal' }
        $Window.Topmost = $true; [void]$Window.Activate(); $Window.Topmost = $false
    })
    $showTimer.Start()
}
Register-CrashNet 'fenetre'
$Window.ShowDialog() | Out-Null
if ($script:WindowMutex) { try { $script:WindowMutex.ReleaseMutex() } catch {} }
# Theme change : la fenetre revient aussitot, avec ses nouvelles couleurs
if ($script:Relaunch) { Start-AppProcess $script:Relaunch }
