<#
.SYNOPSIS
    Führt die gesammelten Autopilot-Hash-CSVs zu importfähigen Dateien für Intune zusammen.

.DESCRIPTION
    Admin-Skript (nicht für SCCM-Clients).
    - Liest alle CSVs aus einem Ordner (Fileshare) und/oder lädt sie vorher aus einem Blob-Container.
    - Entfernt Duplikate pro Seriennummer (die neueste Datei gewinnt).
    - Teilt das Ergebnis in Dateien mit höchstens 500 Geräten (Grenze des Intune-Portals).
    - Ausgabe im Format: Device Serial Number,Windows Product ID,Hardware Hash[,Group Tag]

    Import danach manuell:
    Intune Admin Center > Geräte > Windows > Registrierung > Geräte (Windows Autopilot) > Importieren

.PARAMETER InputPath
    Ordner mit den gesammelten CSVs (z. B. der Fileshare). Bei Blob-Download wird hier hinein geladen.

.PARAMETER BlobContainerUrl
    Optional: Container-URL, aus der zuerst alle CSVs nach InputPath geladen werden.

.PARAMETER SasToken
    SAS-Token mit Rechten "Read" und "List" (ein anderes Token als auf den Clients).

.PARAMETER OutputPath
    Zielordner für die Import-Dateien.

.PARAMETER GroupTag
    Optional: überschreibt den Group Tag für alle Geräte.

.PARAMETER BatchSize
    Geräte pro Datei, Standard 500.

.EXAMPLE
    .\Merge-AutopilotHashes.ps1 -InputPath "\\fs01\AutopilotHash$" -OutputPath "C:\Temp\AutopilotImport"

.EXAMPLE
    .\Merge-AutopilotHashes.ps1 -InputPath "C:\Temp\BlobDownload" -BlobContainerUrl "https://stautopilot.blob.core.windows.net/hashes" -SasToken "sv=...&sp=rl&sig=..." -OutputPath "C:\Temp\AutopilotImport"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$InputPath,

    [string]$BlobContainerUrl,

    [string]$SasToken,

    [Parameter(Mandatory = $true)]
    [string]$OutputPath,

    [string]$GroupTag,

    [ValidateRange(1, 500)]
    [int]$BatchSize = 500
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

if (-not (Test-Path $InputPath))  { New-Item -Path $InputPath  -ItemType Directory -Force | Out-Null }
if (-not (Test-Path $OutputPath)) { New-Item -Path $OutputPath -ItemType Directory -Force | Out-Null }

# --- Optional: Download aus Blob ---
if ($BlobContainerUrl) {
    if (-not $SasToken) { throw 'Für den Blob-Download wird -SasToken (Read + List) benötigt.' }
    $sas  = $SasToken.TrimStart('?')
    $base = $BlobContainerUrl.TrimEnd('/')
    $marker = $null
    $count  = 0
    do {
        $listUri = "$base`?restype=container&comp=list&$sas"
        if ($marker) { $listUri += "&marker=$([uri]::EscapeDataString($marker))" }
        $resp = Invoke-WebRequest -Uri $listUri -Method Get -UseBasicParsing
        $text = $resp.Content
        if ($text -is [byte[]]) { $text = [System.Text.Encoding]::UTF8.GetString($text) }
        $text = $text.TrimStart([char]0xFEFF)
        [xml]$xml = $text
        foreach ($blob in $xml.EnumerationResults.Blobs.Blob) {
            if ($blob.Name -notlike '*.csv') { continue }
            $local = Join-Path $InputPath ([IO.Path]::GetFileName($blob.Name))
            if (Test-Path $local) { continue }
            $blobUri = "$base/$([uri]::EscapeDataString($blob.Name))?$sas"
            Invoke-WebRequest -Uri $blobUri -OutFile $local -UseBasicParsing
            $count++
        }
        $marker = $xml.EnumerationResults.NextMarker
    } while ($marker)
    Write-Host "$count neue Datei(en) aus dem Blob geladen nach $InputPath"
}

# --- CSVs einlesen ---
$files = Get-ChildItem -Path $InputPath -Filter '*.csv' -File
if (-not $files) { throw "Keine CSV-Dateien in $InputPath gefunden." }

$devices = @{}
$errors  = New-Object System.Collections.Generic.List[string]

foreach ($f in ($files | Sort-Object LastWriteTime)) {
    try {
        $rows = Import-Csv -Path $f.FullName
        foreach ($r in $rows) {
            $serial = [string]$r.'Device Serial Number'
            $hash   = [string]$r.'Hardware Hash'
            if ([string]::IsNullOrWhiteSpace($hash)) { $errors.Add("$($f.Name): kein Hash"); continue }
            $serial = $serial.Trim()
            $key = if ($serial) { $serial } else { "NOSERIAL_$($f.BaseName)" }

            $tag = if ($GroupTag) { $GroupTag } else { [string]$r.'Group Tag' }
            # Spätere (neuere) Dateien überschreiben ältere Einträge derselben Seriennummer
            $devices[$key] = [pscustomobject]@{
                'Device Serial Number' = $serial
                'Windows Product ID'   = [string]$r.'Windows Product ID'
                'Hardware Hash'        = $hash.Trim()
                'Group Tag'            = $tag.Trim()
            }
        }
    } catch {
        $errors.Add("$($f.Name): $($_.Exception.Message)")
    }
}

$list = @($devices.Values | Sort-Object 'Device Serial Number')
Write-Host "$($files.Count) Datei(en) gelesen, $($list.Count) eindeutige Geräte."

$includeTag = @($list | Where-Object { $_.'Group Tag' }).Count -gt 0
$columns = @('Device Serial Number', 'Windows Product ID', 'Hardware Hash')
if ($includeTag) { $columns += 'Group Tag' }

# --- In Pakete zu max. $BatchSize aufteilen ---
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$batchNo = 0
for ($i = 0; $i -lt $list.Count; $i += $BatchSize) {
    $batchNo++
    $chunk = $list[$i..([Math]::Min($i + $BatchSize, $list.Count) - 1)]
    $out = Join-Path $OutputPath ('AutopilotImport_{0}_{1:D2}.csv' -f $stamp, $batchNo)

    # Intune erwartet eine einfache CSV ohne Anführungszeichen um die Header (ASCII/UTF-8 ohne BOM)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($columns -join ',')
    foreach ($d in $chunk) {
        $vals = foreach ($c in $columns) {
            $v = [string]$d.$c
            if ($v -match '[",\r\n]') { '"' + ($v -replace '"', '""') + '"' } else { $v }
        }
        $lines.Add($vals -join ',')
    }
    [System.IO.File]::WriteAllLines($out, $lines, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "Geschrieben: $out ($($chunk.Count) Geräte)"
}

if ($errors.Count) {
    $errFile = Join-Path $OutputPath "Fehler_$stamp.txt"
    $errors | Set-Content -Path $errFile -Encoding UTF8
    Write-Warning "$($errors.Count) Problem(e), siehe $errFile"
}
