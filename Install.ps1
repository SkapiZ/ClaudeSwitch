# Installe (ou retire) les raccourcis de Claude Switch. L'app reste dans ce dossier.
param([switch]$Uninstall)
$ErrorActionPreference = 'Stop'
$dir   = $PSScriptRoot
$ps1   = Join-Path $dir 'ClaudeSwitch.ps1'
$ico   = Join-Path $dir 'ClaudeSwitch.ico'
$shell = New-Object -ComObject WScript.Shell
$desk  = [Environment]::GetFolderPath('Desktop')
$menu  = [Environment]::GetFolderPath('Programs')
$links = @(
    @{ Path = (Join-Path $desk 'Claude Switch.lnk');                    Args = '';      Desc = 'Basculer de compte Claude' },
    @{ Path = (Join-Path $menu 'Claude Switch.lnk');                    Args = '';      Desc = 'Basculer de compte Claude' },
    @{ Path = (Join-Path $menu 'Claude Switch - compte suivant.lnk');   Args = ' -Next'; Desc = 'Passer directement au compte suivant' }
)

if ($Uninstall) {
    foreach ($l in $links) { if (Test-Path $l.Path) { Remove-Item $l.Path -Force } }
    # Icone pres de l'horloge : raccourci de demarrage + fermeture de l'icone en cours
    $trayLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Switch (icône).lnk'
    if (Test-Path $trayLnk) { Remove-Item $trayLnk -Force }
    $ev = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting('Local\ClaudeSwitchTrayQuit', [ref]$ev)) { [void]$ev.Set() }
    [Environment]::SetEnvironmentVariable('CLAUDE_CONFIG_DIR', $null, 'User')
    $shell.Popup("Raccourcis retirés.`n`nTes sessions sont toujours dans :`n$env:LOCALAPPDATA\ClaudeSwitch`n(supprime ce dossier si tu n'en as plus besoin).", 0, 'Claude Switch', 64) | Out-Null
    exit
}

Get-ChildItem $dir -File | Unblock-File -ErrorAction SilentlyContinue
foreach ($l in $links) {
    $lnk = $shell.CreateShortcut($l.Path)
    $lnk.TargetPath       = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $lnk.Arguments        = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ps1`"$($l.Args)"
    $lnk.WorkingDirectory = $dir
    $lnk.IconLocation     = "$ico,0"
    $lnk.Description      = $l.Desc
    $lnk.WindowStyle      = 7
    $lnk.Save()
}
Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ps1`"" -WindowStyle Hidden
