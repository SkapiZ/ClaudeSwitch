# Installe (ou retire) Claude Switch.
# Une petite fenetre laisse choisir le dossier d'installation (par defaut %LOCALAPPDATA%\Programs\ClaudeSwitch)
# et retire ensuite le dossier telecharge. L'app est inscrite dans les applis de Windows (Parametres >
# Applications), ou ce dossier est retenu. A la desinstallation, « Tout supprimer » retire aussi ses donnees.
#   -Quiet          : sans fenetre (pour les tests et les reinstallations depuis le dossier installe)
#   -Dir <dossier>  : dossier d'installation choisi d'avance ; -KeepDownload : garde le dossier telecharge
#   -Purge          : avec -Uninstall -Quiet, supprime aussi les donnees
#   -LoadOnly       : ne fait que definir les fonctions (tests)
param([switch]$Uninstall, [switch]$Quiet, [string]$Dir, [switch]$KeepDownload, [switch]$Purge, [switch]$LoadOnly)
$ErrorActionPreference = 'Stop'
$src        = $PSScriptRoot
$defaultDir = Join-Path $env:LOCALAPPDATA 'Programs\ClaudeSwitch'
$dataDir    = Join-Path $env:LOCALAPPDATA 'ClaudeSwitch'
$codeData   = Join-Path $env:USERPROFILE '.claudeswitch'   # dossiers Claude Code des comptes (hors d'AppData)
$regKey     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ClaudeSwitch'
$psExe      = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$desk       = [Environment]::GetFolderPath('Desktop')
$menu       = [Environment]::GetFolderPath('Programs')
$startup    = [Environment]::GetFolderPath('Startup')
$codeHome   = Join-Path $env:USERPROFILE '.claude'
# Bac a sable des tests : tout se passe dans ce dossier (et une cle de registre a part). L'app ouverte,
# les reglages de Windows et de Claude Code ne sont jamais touches, et l'app n'est pas lancee a la fin.
$sandbox = $env:CLAUDESWITCH_INSTALL_TEST
if ($sandbox) {
    $defaultDir = Join-Path $sandbox 'Programs\ClaudeSwitch'; $dataDir = Join-Path $sandbox 'data'; $codeData = Join-Path $sandbox '.claudeswitch'
    $regKey = 'HKCU:\Software\ClaudeSwitchTest\Uninstall'
    $desk = Join-Path $sandbox 'Bureau'; $menu = Join-Path $sandbox 'Menu'; $startup = Join-Path $sandbox 'Demarrage'; $codeHome = Join-Path $sandbox '.claude'
}
$links = @(
    @{ Path = (Join-Path $desk 'Claude Switch.lnk');                    Args = '';      Desc = 'inst.desc' },
    @{ Path = (Join-Path $menu 'Claude Switch.lnk');                    Args = '';      Desc = 'inst.desc' },
    @{ Path = (Join-Path $menu 'Claude Switch - compte suivant.lnk');   Args = ' -Next'; Desc = 'inst.next.desc' }
)
$trayLnk = Join-Path $startup 'Claude Switch (icône).lnk'
# Fichiers de l'app qu'une ancienne version a pu laisser (en plus de ceux d'update.json)
$extraFiles = @('update.sig', 'ClaudeSwitch.Updates.ps1', 'ClaudeSwitch.Sessions.ps1', 'ClaudeSwitch.Compagnon.ps1', 'ClaudeSwitch.Duo.ps1', 'ClaudeSwitch.Icone.ps1', 'Rollback.ps1', 'Installer.cmd', 'Désinstaller.cmd', 'LISEZMOI.txt')

# Textes dans la langue de l'app (reglage enregistre, sinon langue de Windows, sinon anglais)
$L = $null
try {
    $all = [IO.File]::ReadAllText((Join-Path $src 'ClaudeSwitch.lang.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
    $code = ''
    try { $code = [string]([IO.File]::ReadAllText((Join-Path $dataDir 'state.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).settings.language } catch {}
    $cul = [Globalization.CultureInfo]::CurrentUICulture
    foreach ($c in $env:CLAUDESWITCH_LANG, $code, $cul.Name, $cul.TwoLetterISOLanguageName, 'en') { if ($c -and $all.$c) { $L = $all.$c; break } }
} catch {}
function Tx([string]$key, [string]$fallback) { if ($L -and $L.$key) { [string]$L.$key } else { $fallback } }

function Get-FullPath([string]$p) { try { return [IO.Path]::GetFullPath($p).TrimEnd('\') } catch { return $p.TrimEnd('\') } }
function Test-SamePath([string]$a, [string]$b) { return ($a -and $b -and (Get-FullPath $a) -ieq (Get-FullPath $b)) }
function Test-Inside([string]$child, [string]$parent) { return ($child -and $parent -and (Get-FullPath $child).StartsWith((Get-FullPath $parent) + '\', [StringComparison]::OrdinalIgnoreCase)) }

# Dossier ou l'app est installee : celui inscrit dans les applis de Windows, s'il contient bien l'app
function Get-RegisteredDir {
    try {
        $v = [string](Get-ItemProperty $regKey -Name InstallLocation -ErrorAction Stop).InstallLocation
        if ($v -and (Test-Path -LiteralPath (Join-Path $v 'ClaudeSwitch.ps1'))) { return $v.TrimEnd('\') }
    } catch {}
    return $null
}

# Le dossier choisi recoit un sous-dossier ClaudeSwitch (jamais l'app en vrac dans Documents ou sur D:\)
function Get-InstallTarget([string]$picked) {
    $p = Get-FullPath ([Environment]::ExpandEnvironmentVariables($picked.Trim().Trim('"')))
    if ((Split-Path $p -Leaf) -ieq 'ClaudeSwitch' -or (Test-Path -LiteralPath (Join-Path $p 'ClaudeSwitch.ps1'))) { return $p }
    return (Join-Path $p 'ClaudeSwitch')
}

# '' si on peut installer dans $target, sinon la cle du texte qui explique pourquoi
function Test-InstallTarget([string]$target) {
    if (-not $target -or -not [IO.Path]::IsPathRooted($target) -or $target.StartsWith('\\')) { return 'inst.err.write' }
    if ((Test-SamePath $target $dataDir) -or (Test-Inside $target $dataDir) -or (Test-SamePath $target $codeData) -or (Test-Inside $target $codeData)) { return 'inst.err.data' }
    if ((Test-Inside $target $src) -and -not (Test-SamePath $target $src)) { return 'inst.err.src' }
    try {
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        $probe = Join-Path $target ('.essai-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [IO.File]::WriteAllText($probe, 'ok'); Remove-Item -LiteralPath $probe -Force
    } catch { return 'inst.err.write' }
    return ''
}

# Ce qu'on peut retirer apres l'installation : le dossier dezippe (et son dossier parent du meme nom,
# que l'extraction de Windows ajoute), plus le zip a cote. Seulement un dossier « ClaudeSwitch... » :
# jamais Telechargements lui-meme, ni un dossier de developpement.
function Get-DownloadLeftovers([string]$from, [string]$target) {
    $from = Get-FullPath $from
    if ((Test-Path -LiteralPath (Join-Path $from '.git')) -or (Test-SamePath $from $target) -or (Test-Inside $target $from)) { return @() }
    if ((Split-Path $from -Leaf) -notlike 'ClaudeSwitch*' -or -not (Split-Path $from)) { return @() }
    $top = $from
    $parent = Split-Path $from
    if ((Split-Path $parent -Leaf) -ieq (Split-Path $from -Leaf) -and @(Get-ChildItem -LiteralPath $parent -Force).Count -eq 1 -and -not (Test-Inside $target $parent)) { $top = $parent }
    $out = @($top)
    $zip = Join-Path (Split-Path $top) ((Split-Path $top -Leaf) + '.zip')
    if (Test-Path -LiteralPath $zip) { $out += $zip }
    return $out
}

# Fichiers de l'app dans $dir (rien d'autre n'est jamais supprime : le dossier n'est retire que s'il est vide)
function Get-AppFiles([string]$dir) {
    $names = @($extraFiles)
    try { $names += @((Get-Content (Join-Path $dir 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).files) } catch {}
    $names += 'update.json', 'ClaudeSwitch.ps1', 'ClaudeSwitch.xaml', 'ClaudeSwitch.lang.json', 'ClaudeSwitch.ico', 'ClaudeSwitch.png', 'Install.ps1'
    return @($names | Sort-Object -Unique | ForEach-Object { Join-Path $dir $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
}

# Commandes lancees juste apres la fin de ce script (il peut tourner depuis le dossier a retirer).
# Plusieurs essais : la fenetre noire d'Installer.cmd tient encore son dossier une seconde ou deux.
function Start-LaterCleanup([string[]]$files, [string[]]$dirs, [string[]]$emptyDirs) {
    $c = @('timeout /t 2 /nobreak >nul')
    if ($files) { $c += 'del /f /q ' + (($files | ForEach-Object { "`"$_`"" }) -join ' ') + ' 2>nul' }
    foreach ($d in $dirs) { $c += "for /l %i in (1,1,8) do @if exist `"$d`" (rmdir /s /q `"$d`" 2>nul & timeout /t 1 /nobreak >nul)" }
    foreach ($d in $emptyDirs) { $c += "rmdir `"$d`" 2>nul" }
    if ($c.Count -eq 1) { return }
    Start-Process cmd.exe -ArgumentList ('/c ' + ($c -join ' & ')) -WindowStyle Hidden -WorkingDirectory $env:TEMP
}

# Ferme l'icone pres de l'horloge (proprement), puis les fenetres de l'app encore ouvertes.
# Une copie de developpement (dossier .git) n'est jamais touchee.
function Stop-App {
    if ($sandbox) { return }
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchTrayQuit', [ref]$ev)) { [void]$ev.Set() }
    for ($i = 0; $i -lt 20; $i++) {
        $m = $null
        if (-not [Threading.Mutex]::TryOpenExisting('Local\ClaudeSwitchTray', [ref]$m)) { break }
        $m.Dispose(); Start-Sleep -Milliseconds 250
    }
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -Property ProcessId, CommandLine -ErrorAction SilentlyContinue)) {
        if ($p.ProcessId -eq $PID -or -not $p.CommandLine -or $p.CommandLine -notmatch '-File\s+"?([^"]*\\)ClaudeSwitch\.ps1') { continue }
        if (Test-Path -LiteralPath (Join-Path $Matches[1] '.git')) { continue }
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch {}
    }
}

# Inscription dans Parametres > Applications (desinstallation, version, dossier retenu pour la prochaine fois)
function Register-App([string]$dir) {
    $ver = ''
    try { $ver = [string](Get-Content (Join-Path $dir 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).version } catch {}
    $size = 0
    try { $size = [int](((Get-ChildItem -LiteralPath $dir -File | Measure-Object Length -Sum).Sum) / 1KB) } catch {}
    New-Item -Path $regKey -Force | Out-Null
    $p = [ordered]@{
        DisplayName     = 'Claude Switch'
        DisplayVersion  = $ver
        Publisher       = 'Claude Switch'
        DisplayIcon     = (Join-Path $dir 'ClaudeSwitch.ico')
        InstallLocation = $dir
        UninstallString = "`"$psExe`" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $dir 'Install.ps1')`" -Uninstall"
    }
    foreach ($k in $p.Keys) { Set-ItemProperty -Path $regKey -Name $k -Value $p[$k] }
    foreach ($k in 'NoModify', 'NoRepair') { New-ItemProperty -Path $regKey -Name $k -Value 1 -PropertyType DWord -Force | Out-Null }
    New-ItemProperty -Path $regKey -Name EstimatedSize -Value $size -PropertyType DWord -Force | Out-Null
}

# Raccourcis de l'app (Bureau, menu Demarrer, demarrage), meme renommes ou vers un ancien dossier,
# sauf ceux d'une copie de developpement
function Get-AppShortcuts {
    $sh = New-Object -ComObject WScript.Shell
    $out = @()
    foreach ($d in $desk, $menu, $startup) {
        foreach ($f in @(Get-ChildItem -LiteralPath $d -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            $a = ''; try { $a = [string]$sh.CreateShortcut($f.FullName).Arguments } catch {}
            if ($a -match '-File\s+"?([^"]*)\\ClaudeSwitch\.ps1' -and -not (Test-Path -LiteralPath (Join-Path $Matches[1] '.git'))) {
                $out += [pscustomobject]@{ Path = $f.FullName; Dir = $Matches[1] }
            }
        }
    }
    return $out
}

# Copies de l'app deja installees (sauf $except) : dossier inscrit, dossier par defaut, cibles des
# raccourcis, app ouverte. Jamais une copie de developpement.
function Get-ExistingInstalls([string]$except) {
    $dirs = @((Get-RegisteredDir), $defaultDir) + @(Get-AppShortcuts | ForEach-Object Dir)
    foreach ($p in @($(if (-not $sandbox) { Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -Property CommandLine -ErrorAction SilentlyContinue }))) {
        if ($p.CommandLine -match '-File\s+"?([^"]*)\\ClaudeSwitch\.ps1') { $dirs += $Matches[1] }
    }
    $seen = @{}; $out = @()
    foreach ($d in $dirs) {
        if (-not $d) { continue }
        $f = Get-FullPath $d
        if ($seen[$f.ToLower()] -or (Test-SamePath $f $except)) { continue }
        $seen[$f.ToLower()] = $true
        if (-not (Test-Path -LiteralPath (Join-Path $f 'ClaudeSwitch.ps1')) -or (Test-Path -LiteralPath (Join-Path $f '.git'))) { continue }
        $v = ''; try { $v = [string](Get-Content (Join-Path $f 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).version } catch {}
        $out += [pscustomobject]@{ Dir = $f; Version = $v }
    }
    return $out
}

# Retire les fichiers de l'app d'un dossier (pas ceux qu'on y a mis soi-meme), puis le dossier s'il est vide.
# Ce qui est encore verrouille est renvoye, pour le menage d'apres la fin du script.
function Remove-AppFiles([string]$dir, [switch]$KeepDir) {
    $left = @()
    foreach ($f in Get-AppFiles $dir) { try { Remove-Item -LiteralPath $f -Force -ErrorAction Stop } catch { $left += $f } }
    if (-not $KeepDir -and -not $left -and -not @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue).Count) { try { [IO.Directory]::Delete($dir) } catch {} }
    return $left
}

# Tout ce que l'app a mis dans Windows hors de ses dossiers : raccourcis, compte Claude Code choisi,
# notifications et adresse claudeswitch:, profils Windows Terminal (et l'inscription dans les applis)
function Remove-AppTraces([switch]$KeepRegistration) {
    foreach ($l in @($links | ForEach-Object { $_.Path }) + @($trayLnk) + @(Get-AppShortcuts | ForEach-Object Path)) {
        if ($l -and (Test-Path -LiteralPath $l)) { Remove-Item -LiteralPath $l -Force -ErrorAction SilentlyContinue }
    }
    if ($sandbox) { if (-not $KeepRegistration) { Remove-Item $regKey -Recurse -Force -ErrorAction SilentlyContinue }; return }
    # Compte Claude Code : seulement s'il pointe vers un compte de l'app (jamais un reglage a soi)
    $cfg = [Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR', 'User')
    if ($cfg -and ((Test-SamePath $cfg $dataDir) -or (Test-Inside $cfg $dataDir) -or (Test-Inside $cfg $codeData))) { [Environment]::SetEnvironmentVariable('CLAUDE_CONFIG_DIR', $null, 'User') }
    $keys = @('HKCU:\Software\Classes\AppUserModelId\ClaudeSwitch.App', 'HKCU:\Software\Classes\claudeswitch')
    if (-not $KeepRegistration) { $keys += $regKey }
    foreach ($k in $keys) { Remove-Item $k -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Item (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\ClaudeSwitch') -Recurse -Force -ErrorAction SilentlyContinue
}

# Donnees de l'app (comptes enregistres, sauvegardes, reglages, journal) et sa note de quota dans ~\.claude.
# rmdir ne suit pas les jonctions (dossiers partages de Claude Code), contrairement a Remove-Item de
# PowerShell 5.1 qui pourrait vider ~\.claude. Renvoie $true si tout est parti.
function Remove-AppData {
    Remove-Item -LiteralPath (Join-Path $codeHome 'claudeswitch-usage.json') -Force -ErrorAction SilentlyContinue
    foreach ($d in $dataDir, $codeData) {
        for ($i = 0; $i -lt 6 -and (Test-Path -LiteralPath $d); $i++) {
            if ($i) { Start-Sleep -Milliseconds 700 }
            cmd.exe /c "rmdir /s /q `"$d`" 2>nul" | Out-Null
        }
    }
    return (-not (Test-Path -LiteralPath $dataDir) -and -not (Test-Path -LiteralPath $codeData))
}
# Dossiers de donnees presents, pour les messages
function Get-DataText([string]$sep) {
    $d = @($dataDir, $codeData | Where-Object { Test-Path -LiteralPath $_ })
    return $(if ($d) { $d -join $sep } else { $dataDir })
}

# ---------------------------------------------------------------------
#  Fenetre (installation ou desinstallation)
# ---------------------------------------------------------------------
function Show-InstallDialog([string]$mode, [string]$target, [string[]]$leftovers, [object[]]$existing) {
    Add-Type -AssemblyName PresentationFramework, System.Windows.Forms
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="540" SizeToContent="Height" ResizeMode="NoResize" WindowStartupLocation="CenterScreen"
        Background="#16131D" Foreground="#F2EEF8" FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True">
  <Window.Resources>
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="#F2EEF8"/><Setter Property="Background" Value="#211C2B"/>
      <Setter Property="Padding" Value="16,7"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="#332C42" BorderThickness="1" CornerRadius="8" Padding="{TemplateBinding Padding}">
          <ContentPresenter HorizontalAlignment="Center"/></Border>
        <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.85"/></Trigger></ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="CheckBox"><Setter Property="Foreground" Value="#F2EEF8"/><Setter Property="Cursor" Value="Hand"/></Style>
  </Window.Resources>
  <Border Padding="26,22,26,22"><StackPanel>
    <TextBlock x:Name="Head" FontSize="19" FontWeight="SemiBold" Margin="0,0,0,14"/>
    <StackPanel x:Name="InstallPart">
      <TextBlock x:Name="WhereLabel" Foreground="#9C93AE" Margin="0,0,0,6"/>
      <Grid>
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <TextBox x:Name="PathBox" Background="#211C2B" Foreground="#F2EEF8" CaretBrush="#F2EEF8" BorderBrush="#332C42" Padding="8,6" VerticalContentAlignment="Center"/>
        <Button x:Name="BtnBrowse" Grid.Column="1" Style="{StaticResource Btn}" Margin="8,0,0,0"/>
      </Grid>
      <TextBlock x:Name="ErrText" Foreground="#FF7A8A" TextWrapping="Wrap" Margin="0,8,0,0" Visibility="Collapsed"/>
      <Border x:Name="ExistingPart" Background="#211C2B" BorderBrush="#332C42" BorderThickness="1" CornerRadius="8" Padding="12,10" Margin="0,16,0,0">
        <StackPanel>
          <TextBlock x:Name="ExistingText" TextWrapping="Wrap"/>
          <CheckBox x:Name="FreshBox" Margin="0,10,0,0"/>
          <TextBlock x:Name="FreshHint" Foreground="#9C93AE" FontSize="12" TextWrapping="Wrap" Margin="22,4,0,0"/>
        </StackPanel>
      </Border>
      <CheckBox x:Name="CleanBox" Margin="0,16,0,0"/>
      <TextBlock x:Name="CleanHint" Foreground="#9C93AE" FontSize="12" TextWrapping="Wrap" Margin="22,4,0,0"/>
    </StackPanel>
    <StackPanel x:Name="UninstallPart">
      <TextBlock x:Name="UnText" TextWrapping="Wrap"/>
      <CheckBox x:Name="PurgeBox" Margin="0,16,0,0" FontWeight="SemiBold"/>
      <TextBlock x:Name="PurgeHint" Foreground="#9C93AE" FontSize="12" TextWrapping="Wrap" Margin="22,4,0,0"/>
    </StackPanel>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,22,0,0">
      <Button x:Name="BtnCancel" Style="{StaticResource Btn}" IsCancel="True"/>
      <Button x:Name="BtnGo" Style="{StaticResource Btn}" Margin="10,0,0,0" Background="#FF8CC8" Foreground="#1A1622" FontWeight="SemiBold" IsDefault="True"/>
    </StackPanel>
  </StackPanel></Border>
</Window>
'@
    $w = [Windows.Markup.XamlReader]::Parse($xaml)
    $u = @{}
    foreach ($n in 'Head', 'InstallPart', 'WhereLabel', 'PathBox', 'BtnBrowse', 'ErrText', 'ExistingPart', 'ExistingText', 'FreshBox', 'FreshHint', 'CleanBox', 'CleanHint', 'UninstallPart', 'UnText', 'PurgeBox', 'PurgeHint', 'BtnCancel', 'BtnGo') { $u[$n] = $w.FindName($n) }
    try { $w.Icon = [Windows.Media.Imaging.BitmapFrame]::Create([Uri](Join-Path $src 'ClaudeSwitch.ico')) } catch {}
    $u.BtnCancel.Content = Tx 'inst.cancel' 'Annuler'
    $res = @{ Ok = $false; Target = $target; Clean = $false; Purge = $false; Fresh = $false }
    if ($mode -eq 'install') {
        $w.Title = $u.Head.Text = Tx 'inst.title' 'Installer Claude Switch'
        $u.UninstallPart.Visibility = 'Collapsed'
        $u.WhereLabel.Text = Tx 'inst.where' "Dossier d'installation"
        $u.PathBox.Text = $target
        $u.BtnBrowse.Content = Tx 'inst.browse' 'Changer…'
        $u.BtnGo.Content = Tx 'inst.go' 'Installer'
        if ($leftovers) {
            $u.CleanBox.Content = Tx 'inst.cleandl' 'Supprimer le dossier téléchargé après l''installation'
            $u.CleanBox.IsChecked = $true
            $u.CleanHint.Text = $leftovers -join "`n"
        } else { $u.CleanBox.Visibility = $u.CleanHint.Visibility = 'Collapsed' }
        # Version deja installee : remplacee proprement ; option pour repartir de zero
        $hasData = (Test-Path -LiteralPath $dataDir) -or (Test-Path -LiteralPath $codeData)
        if ($existing -or $hasData) {
            $u.ExistingText.Text = $(if ($existing) {
                (@($existing | ForEach-Object { (Tx 'inst.existing' 'Claude Switch {0} est déjà installé dans {1} : il sera remplacé proprement.') -f $(if ($_.Version) { $_.Version } else { '?' }), $_.Dir })) -join "`n"
            } else { Tx 'inst.existing.data' 'Des réglages d''une ancienne installation sont encore sur ce PC.' })
            $u.FreshBox.Content = Tx 'inst.fresh' 'Repartir de zéro'
            $u.FreshHint.Text = (Tx 'inst.fresh.hint' 'Efface aussi les comptes enregistrés, les sauvegardes, les réglages et le journal de l''ancienne installation ({0}). Sinon, ils sont gardés.') -f (Get-DataText ', ')
            if (-not $hasData) { $u.FreshBox.Visibility = $u.FreshHint.Visibility = 'Collapsed' }
        } else { $u.ExistingPart.Visibility = 'Collapsed' }
        $u.BtnBrowse.Add_Click({
            $fb = New-Object System.Windows.Forms.FolderBrowserDialog
            $fb.Description = Tx 'inst.pick' 'Choisis où installer Claude Switch (un dossier ClaudeSwitch y sera créé).'
            $cur = Get-FullPath $u.PathBox.Text
            if ((Split-Path $cur -Leaf) -ieq 'ClaudeSwitch') { $cur = Split-Path $cur }
            if ($cur -and (Test-Path -LiteralPath $cur)) { $fb.SelectedPath = $cur }
            if ($fb.ShowDialog() -eq 'OK') { $u.PathBox.Text = Get-InstallTarget $fb.SelectedPath; $u.ErrText.Visibility = 'Collapsed' }
        })
        $u.BtnGo.Add_Click({
            $t = Get-InstallTarget $u.PathBox.Text
            $err = Test-InstallTarget $t
            if ($err) {
                $u.ErrText.Text = Tx $err 'Impossible d''installer ici.'
                $u.ErrText.Visibility = 'Visible'; return
            }
            $res.Ok = $true; $res.Target = $t; $res.Clean = [bool]$u.CleanBox.IsChecked; $res.Fresh = [bool]$u.FreshBox.IsChecked
            $w.Close()
        })
        $w.Add_ContentRendered({ $u.BtnGo.Focus() | Out-Null })
    } else {
        $w.Title = $u.Head.Text = Tx 'inst.un.title' 'Désinstaller Claude Switch'
        $u.InstallPart.Visibility = 'Collapsed'
        $u.UnText.Text = Tx 'inst.un.text' "L'app, ses raccourcis et son icône près de l'horloge vont être retirés."
        $u.PurgeBox.Content = Tx 'inst.un.purge' 'Tout supprimer'
        $u.PurgeBox.IsChecked = $true
        $u.PurgeHint.Text = (Tx 'inst.un.purge.hint' 'Retire aussi les comptes enregistrés, les sauvegardes, les réglages et le journal ({0}).') -f (Get-DataText ', ')
        $u.BtnGo.Content = Tx 'inst.un.go' 'Désinstaller'
        $u.BtnGo.Add_Click({ $res.Ok = $true; $res.Purge = [bool]$u.PurgeBox.IsChecked; $w.Close() })
    }
    # Captures (outils\Snapshot.ps1) : l'image de la fenetre, puis elle se ferme toute seule
    if ($env:CLAUDESWITCH_SNAPSHOT) {
        $w.Add_ContentRendered({
            $c = $w.Content
            $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]$c.ActualWidth, [int]$c.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
            $bg = New-Object Windows.Media.DrawingVisual; $dc = $bg.RenderOpen()
            $dc.DrawRectangle($w.Background, $null, (New-Object Windows.Rect(0, 0, $c.ActualWidth, $c.ActualHeight))); $dc.Close()
            $bmp.Render($bg); $bmp.Render($c)
            $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
            $fs = [IO.File]::Create((Join-Path $env:CLAUDESWITCH_SNAPSHOT ("{0}-installeur-{1}.png" -f $(if ($env:CLAUDESWITCH_LANG) { $env:CLAUDESWITCH_LANG } else { 'xx' }), $mode)))
            $enc.Save($fs); $fs.Close(); $w.Close()
        })
    }
    [void]$w.ShowDialog()
    return $res
}

if ($LoadOnly) { return }
# Captures : les deux fenetres, sans rien installer ni retirer
if ($env:CLAUDESWITCH_SNAPSHOT) {
    $dlx = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads\ClaudeSwitch-main'
    [void](Show-InstallDialog 'install' $defaultDir @($dlx, "$dlx.zip") @([pscustomobject]@{ Dir = $defaultDir; Version = '1.34.0' }))
    [void](Show-InstallDialog 'uninstall' $defaultDir @())
    exit
}
$shell = New-Object -ComObject WScript.Shell

# ---------------------------------------------------------------------
#  Desinstallation
# ---------------------------------------------------------------------
if ($Uninstall) {
    $dir = Get-RegisteredDir
    if (-not $dir) { $dir = $(if ((Test-Path -LiteralPath (Join-Path $src 'ClaudeSwitch.ps1')) -and -not (Test-Path -LiteralPath (Join-Path $src '.git'))) { $src } else { $defaultDir }) }
    if (-not $Quiet) {
        $r = Show-InstallDialog 'uninstall' $dir @()
        if (-not $r.Ok) { exit }
        $Purge = [switch]$r.Purge
    }
    $others = @(Get-ExistingInstalls $dir)
    Stop-App
    Remove-AppTraces
    $left = $false
    if ($Purge) { $left = -not (Remove-AppData) }
    # Autres copies installees (ancien dossier, autre emplacement) : retirees tout de suite
    $later = @(); $laterDirs = @()
    foreach ($o in $others) {
        $l2 = $(if (Test-SamePath $o.Dir $src) { @(Get-AppFiles $o.Dir) } else { @(Remove-AppFiles $o.Dir) })
        if ($l2) { $later += $l2; $laterDirs += $o.Dir }
    }
    # L'app elle-meme : retiree juste apres la fin de ce script (il tourne peut-etre depuis ce dossier)
    if ((Test-Path -LiteralPath $dir) -and -not (Test-Path -LiteralPath (Join-Path $dir '.git'))) { $later += @(Get-AppFiles $dir); $laterDirs += $dir }
    Start-LaterCleanup $later @() $laterDirs
    if ($Quiet) { exit }
    $msg = $(if (-not $Purge) { (Tx 'inst.uninstalled' "Claude Switch est désinstallé.`n`nTes sessions sont toujours dans :`n{0}`n(supprime ce dossier si tu n'en as plus besoin).") -f (Get-DataText "`n") }
        elseif ($left) { (Tx 'inst.purge.left' "Claude Switch est désinstallé.`n`nCertains fichiers sont encore utilisés et sont restés dans :`n{0}") -f (Get-DataText "`n") }
        else { Tx 'inst.purged' 'Claude Switch est désinstallé, et toutes ses données ont été supprimées.' })
    $shell.Popup($msg, 0, 'Claude Switch', 64) | Out-Null
    exit
}

# ---------------------------------------------------------------------
#  Installation
# ---------------------------------------------------------------------
$old = Get-RegisteredDir
# Relance depuis le dossier installe (Installer.cmd de l'app installee) : on refait juste les raccourcis
$inPlace = (Test-SamePath $src $old) -or (-not $old -and (Test-SamePath $src $defaultDir))
$target = $src; $leftovers = @(); $existing = @(); $fresh = $false
if (-not $inPlace) {
    $existing = @(Get-ExistingInstalls $src)
    $target = $(if ($Dir) { Get-InstallTarget $Dir } elseif ($old) { $old } elseif ($existing) { $existing[0].Dir } else { $defaultDir })
    $leftovers = @(Get-DownloadLeftovers $src $target)
    $clean = -not $KeepDownload
    $fresh = [bool]$Purge
    if (-not $Quiet) {
        $r = Show-InstallDialog 'install' $target $leftovers $existing
        if (-not $r.Ok) { exit }
        $target = $r.Target; $clean = $r.Clean; $fresh = $r.Fresh
        $leftovers = @(Get-DownloadLeftovers $src $target)
    } else {
        $err = Test-InstallTarget $target
        if ($err) { throw (Tx $err 'Impossible d''installer ici.') }
    }
    if (-not $clean) { $leftovers = @() }
}

Stop-App
$later = @(); $laterDirs = @()
if (-not $inPlace) {
    # Installation propre : raccourcis et fichiers des copies deja installees retires (dossier choisi compris,
    # pour ne pas garder de fichiers d'une ancienne version) ; donnees aussi pour repartir de zero
    # Raccourcis (ils sont refaits juste apres) ; pour repartir de zero, aussi le reste et les donnees
    if ($fresh) { Remove-AppTraces -KeepRegistration; [void](Remove-AppData) }
    else { foreach ($l in @(Get-AppShortcuts | ForEach-Object Path)) { Remove-Item -LiteralPath $l -Force -ErrorAction SilentlyContinue } }
    foreach ($e in $existing) {
        $isTarget = Test-SamePath $e.Dir $target
        $l2 = @(Remove-AppFiles $e.Dir -KeepDir:$isTarget)
        if ($l2 -and -not $isTarget) { $later += $l2; $laterDirs += $e.Dir }
    }
}
if (-not (Test-SamePath $src $target)) {
    $files = @((Get-Content (Join-Path $src 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).files)
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    foreach ($f in $files) { Copy-Item (Join-Path $src $f) (Join-Path $target $f) -Force }
}
Get-ChildItem -LiteralPath $target -File | Unblock-File -ErrorAction SilentlyContinue

$ps1 = Join-Path $target 'ClaudeSwitch.ps1'
$ico = Join-Path $target 'ClaudeSwitch.ico'
foreach ($l in $links) {
    $lnk = $shell.CreateShortcut($l.Path)
    $lnk.TargetPath       = $psExe
    $lnk.Arguments        = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ps1`"$($l.Args)"
    $lnk.WorkingDirectory = $target
    $lnk.IconLocation     = "$ico,0"
    $lnk.Description      = Tx $l.Desc 'Claude Switch'
    $lnk.WindowStyle      = 7
    $lnk.Save()
}
# Ancien raccourci de demarrage (il pointait peut-etre vers l'ancien dossier) : la fenetre le recree
if (Test-Path -LiteralPath $trayLnk) { Remove-Item -LiteralPath $trayLnk -Force }
Register-App $target

# Dossier telecharge (et ce qui etait encore verrouille) : retires apres ce script
$dlDirs = @($leftovers | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
$dlFiles = @($leftovers | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
Start-LaterCleanup (@($later) + @($dlFiles)) $dlDirs $laterDirs

if (-not $sandbox) { Start-Process -FilePath $psExe -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ps1`"" -WindowStyle Hidden }
