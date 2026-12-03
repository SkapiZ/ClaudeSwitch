# Installe (ou retire) Claude Switch.
# L'app est copiee dans %LOCALAPPDATA%\Programs\ClaudeSwitch : le dossier telecharge
# peut ensuite etre supprime sans rien casser.
param([switch]$Uninstall)
$ErrorActionPreference = 'Stop'
$src   = $PSScriptRoot
$dir   = Join-Path $env:LOCALAPPDATA 'Programs\ClaudeSwitch'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$shell = New-Object -ComObject WScript.Shell
$desk  = [Environment]::GetFolderPath('Desktop')
$menu  = [Environment]::GetFolderPath('Programs')
$links = @(
    @{ Path = (Join-Path $desk 'Claude Switch.lnk');                    Args = '';      Desc = 'Basculer de compte Claude' },
    @{ Path = (Join-Path $menu 'Claude Switch.lnk');                    Args = '';      Desc = 'Basculer de compte Claude' },
    @{ Path = (Join-Path $menu 'Claude Switch - compte suivant.lnk');   Args = ' -Next'; Desc = 'Passer directement au compte suivant' }
)
$trayLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Switch (icône).lnk'

# Ferme l'icone pres de l'horloge et attend qu'elle soit partie
function Stop-TrayIcon {
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchTrayQuit', [ref]$ev)) { [void]$ev.Set() }
    for ($i = 0; $i -lt 20; $i++) {
        $m = $null
        if (-not [Threading.Mutex]::TryOpenExisting('Local\ClaudeSwitchTray', [ref]$m)) { return }
        $m.Dispose(); Start-Sleep -Milliseconds 250
    }
}

if ($Uninstall) {
    foreach ($l in $links) { if (Test-Path $l.Path) { Remove-Item $l.Path -Force } }
    if (Test-Path $trayLnk) { Remove-Item $trayLnk -Force }
    Stop-TrayIcon
    [Environment]::SetEnvironmentVariable('CLAUDE_CONFIG_DIR', $null, 'User')
    # Le dossier de l'app est retire juste apres la fin de ce script (il peut etre celui qui tourne)
    if ((Test-Path $dir) -and -not (Test-Path (Join-Path $dir '.git'))) {
        Start-Process cmd.exe -ArgumentList "/c timeout /t 2 /nobreak >nul & rmdir /s /q `"$dir`"" -WindowStyle Hidden
    }
    $shell.Popup("Claude Switch est désinstallé.`n`nTes sessions sont toujours dans :`n$env:LOCALAPPDATA\ClaudeSwitch`n(supprime ce dossier si tu n'en as plus besoin).", 0, 'Claude Switch', 64) | Out-Null
    exit
}

# Copie de l'app a sa place definitive (sauf si on y est deja)
if ($src -ne $dir) {
    $files = @((Get-Content (Join-Path $src 'update.json') -Raw -Encoding UTF8 | ConvertFrom-Json).files)
    Stop-TrayIcon
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    foreach ($f in $files) { Copy-Item (Join-Path $src $f) (Join-Path $dir $f) -Force }
}
Get-ChildItem $dir -File | Unblock-File -ErrorAction SilentlyContinue
Stop-TrayIcon

$ps1 = Join-Path $dir 'ClaudeSwitch.ps1'
$ico = Join-Path $dir 'ClaudeSwitch.ico'
foreach ($l in $links) {
    $lnk = $shell.CreateShortcut($l.Path)
    $lnk.TargetPath       = $psExe
    $lnk.Arguments        = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ps1`"$($l.Args)"
    $lnk.WorkingDirectory = $dir
    $lnk.IconLocation     = "$ico,0"
    $lnk.Description      = $l.Desc
    $lnk.WindowStyle      = 7
    $lnk.Save()
}
# Ancien raccourci de demarrage (il pointait peut-etre vers l'ancien dossier) : la fenetre le recree
if (Test-Path $trayLnk) { Remove-Item $trayLnk -Force }
Start-Process -FilePath $psExe -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ps1`"" -WindowStyle Hidden
