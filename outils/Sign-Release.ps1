# Signe une version de Claude Switch avant de l'envoyer sur GitHub.
#
# L'app n'installe une mise a jour que si update.json est signe par une des cles dont la partie
# publique est ecrite dans ClaudeSwitch.ps1 ($UpdateKeys), et que chaque fichier correspond a
# l'empreinte (SHA-256) notee dans ce update.json signe. Quelqu'un qui prendrait le controle du
# compte GitHub ne peut donc pas faire installer autre chose : il lui manque la cle privee.
#
#   powershell -ExecutionPolicy Bypass -File outils\Sign-Release.ps1            signe la version
#   powershell -ExecutionPolicy Bypass -File outils\Sign-Release.ps1 -Secours   signe avec la cle de secours
#   powershell -ExecutionPolicy Bypass -File outils\Sign-Release.ps1 -NewKeys   cree les cles (une seule fois)
#
# Les cles privees ne sont jamais dans le depot :
#   %USERPROFILE%\.claudeswitch-cles\principale.cle   chiffree par Windows (DPAPI) : inutilisable
#                                                      si on la copie sur un autre PC ou un autre compte Windows
#   %USERPROFILE%\.claudeswitch-cles\secours.xml       en clair : a copier sur une cle USB ou dans un
#                                                      gestionnaire de mots de passe, puis a retirer du PC
param([switch]$NewKeys, [switch]$Secours, [string]$SecoursFile, [string]$KeyDir = (Join-Path $env:USERPROFILE '.claudeswitch-cles'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security
$repo = Split-Path $PSScriptRoot -Parent
$mainKey = Join-Path $KeyDir 'principale.cle'
$backupKey = $(if ($SecoursFile) { $SecoursFile } else { Join-Path $KeyDir 'secours.xml' })
$utf8 = New-Object Text.UTF8Encoding($false)

function New-Rsa { $r = New-Object Security.Cryptography.RSACryptoServiceProvider(3072); $r.PersistKeyInCsp = $false; $r }

if ($NewKeys) {
    if ((Test-Path $mainKey) -or (Test-Path $backupKey)) { throw "Des cles existent deja dans $KeyDir : rien n'est remplace." }
    New-Item -ItemType Directory -Force -Path $KeyDir | Out-Null
    $main = New-Rsa; $bk = New-Rsa
    $protected = [Security.Cryptography.ProtectedData]::Protect($utf8.GetBytes($main.ToXmlString($true)), $null, 'CurrentUser')
    [IO.File]::WriteAllBytes($mainKey, $protected)
    [IO.File]::WriteAllText($backupKey, $bk.ToXmlString($true), $utf8)
    $pub = "principale`r`n" + $main.ToXmlString($false) + "`r`n`r`nsecours`r`n" + $bk.ToXmlString($false) + "`r`n"
    [IO.File]::WriteAllText((Join-Path $KeyDir 'cles-publiques.txt'), $pub, $utf8)
    [IO.File]::WriteAllText((Join-Path $KeyDir 'LISEZMOI.txt'), @"
Cles de signature des mises a jour de Claude Switch
===================================================
principale.cle   sert a chaque nouvelle version. Chiffree par Windows : elle ne marche que sur ce PC,
                 avec ce compte Windows. Copiee ailleurs, elle est inutilisable.
secours.xml      sert seulement si la cle principale est perdue (PC reinstalle, change...) ou volee.
                 A COPIER sur une cle USB ou dans un gestionnaire de mots de passe, puis a supprimer d'ici.
                 Elle n'est jamais envoyee sur GitHub.
cles-publiques.txt  partie publique des deux cles (deja ecrite dans ClaudeSwitch.ps1) : sans secret.

Si les deux cles sont perdues : l'app continue de marcher, mais n'accepte plus les mises a jour
automatiques. Il suffit alors de reinstaller une fois la nouvelle version a la main (Installer.cmd).
"@, $utf8)
    $main.Dispose(); $bk.Dispose()
    Write-Host "Cles creees dans $KeyDir (cles publiques : cles-publiques.txt)."
    return
}

# --- Cle privee ---
$rsa = New-Rsa
if ($Secours) {
    if (-not (Test-Path $backupKey)) { throw "Cle de secours introuvable : $backupKey (donne son chemin avec -SecoursFile)." }
    $rsa.FromXmlString([IO.File]::ReadAllText($backupKey))
} else {
    if (-not (Test-Path $mainKey)) { throw "Cle principale introuvable : $mainKey. Si elle est perdue, signe avec -Secours." }
    try { $xml = $utf8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($mainKey), $null, 'CurrentUser')) }
    catch { throw "La cle principale ne peut pas etre ouverte ici (autre PC ou autre compte Windows ?). Signe avec -Secours." }
    $rsa.FromXmlString($xml)
}

# --- Empreintes des fichiers, ecrites dans update.json ---
$manifestPath = Join-Path $repo 'update.json'
$raw = [IO.File]::ReadAllBytes($manifestPath)
$bom = ($raw.Length -ge 3 -and $raw[0] -eq 0xEF -and $raw[1] -eq 0xBB -and $raw[2] -eq 0xBF)
$text = $utf8.GetString($raw, $(if ($bom) { 3 } else { 0 }), $raw.Length - $(if ($bom) { 3 } else { 0 }))
$m = $text | ConvertFrom-Json
$nl = $(if ($text.Contains("`r`n")) { "`r`n" } else { "`n" })
$lines = @()
foreach ($f in @($m.files)) {
    if ($f -eq 'update.json') { continue }
    $p = Join-Path $repo $f
    if (-not (Test-Path $p)) { throw "Fichier de la version introuvable : $f" }
    $lines += '        "' + $f + '": "' + (Get-FileHash $p -Algorithm SHA256).Hash + '"'
}
$block = '"sha256": {' + $nl + ($lines -join (',' + $nl)) + $nl + '    }'
if ($text -notmatch '(?s)"sha256":\s*\{[^}]*\}') { throw 'update.json doit contenir une entree "sha256": { } a remplir.' }
$text = [regex]::Replace($text, '(?s)"sha256":\s*\{[^}]*\}', { param($x) $block })
[void]($text | ConvertFrom-Json)   # toujours du JSON valide
$bytes = $utf8.GetBytes($text)
if ($bom) { $bytes = [byte[]](0xEF, 0xBB, 0xBF) + $bytes }
[IO.File]::WriteAllBytes($manifestPath, $bytes)

# --- Signature de update.json, octet pour octet ---
$sig = [Convert]::ToBase64String($rsa.SignData($bytes, 'SHA256'))
[IO.File]::WriteAllText((Join-Path $repo 'update.sig'), $sig, (New-Object Text.ASCIIEncoding))
$rsa.Dispose()

# --- Verification avec les cles publiques de l'app, comme le fera l'app ---
# Les cles sont dans un des fichiers de l'app ($UpdateKeys, dans ClaudeSwitch.Updates.ps1 aujourd'hui)
$code = (Get-ChildItem $repo -Filter 'ClaudeSwitch*.ps1' | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
$keys = @([regex]::Matches($code, '<RSAKeyValue>.*?</RSAKeyValue>') | ForEach-Object Value)
$ok = $false
foreach ($k in $keys) {
    $v = New-Object Security.Cryptography.RSACryptoServiceProvider
    try { $v.FromXmlString($k); if ($v.VerifyData($bytes, 'SHA256', [Convert]::FromBase64String($sig))) { $ok = $true } } finally { $v.Dispose() }
}
if (-not $ok) { throw "Signature faite, mais aucune cle publique de l'app ne la reconnait : l'app la refuserait." }
Write-Host "v$($m.version) signee ($(@($lines).Count) fichiers) avec la cle $(if ($Secours) { 'de secours' } else { 'principale' })."
