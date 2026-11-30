<#
.SYNOPSIS
    Liest den Autopilot-Hardware-Hash (4K-Hash) des Geräts aus und legt ihn als CSV
    auf einem Fileshare und/oder in einem Azure Blob Storage ab.

.DESCRIPTION
    Gedacht für die Verteilung als SCCM-Anwendung (Kontext: SYSTEM).
    - Hash wird lokal per WMI/CIM (MDM_DevDetail_Ext01) gelesen, ohne Internet oder PowerShell Gallery.
    - Pro Lauf entsteht eine CSV im Autopilot-Importformat
      (Device Serial Number, Windows Product ID, Hardware Hash[, Group Tag]).
    - Upload-Ziel per Parameter: FileShare, Blob oder Both.
    - Nach erfolgreichem Upload wird ein Registry-Marker gesetzt (SCCM-Erkennungsmethode).

    Exit-Codes:
        0 = Erfolg (alle gewählten Ziele erfolgreich)
        1 = Hash konnte nicht gelesen werden
        2 = Mindestens ein Upload fehlgeschlagen
        3 = Parameterfehler

.PARAMETER Target
    FileShare, Blob oder Both.

.PARAMETER SharePath
    UNC-Pfad des Ziel-Shares, z. B. \\fs01\AutopilotHash$ (bei FileShare/Both).

.PARAMETER BlobContainerUrl
    URL des Containers, z. B. https://stautopilot.blob.core.windows.net/hashes (bei Blob/Both).

.PARAMETER SasToken
    SAS-Token für den Container (nur Rechte "Create" und "Write"), mit oder ohne führendes "?".

.PARAMETER GroupTag
    Optionaler Autopilot Group Tag. Leer = keine Group-Tag-Spalte.

.PARAMETER Proxy
    Optionaler Proxy für den Blob-Upload, z. B. http://proxy.firma.local:8080.
    Ohne Angabe wird der System-Proxy (WinHTTP) verwendet.

.PARAMETER Force
    Ignoriert einen vorhandenen Registry-Marker und sammelt erneut.

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\Collect-AutopilotHash.ps1 -Target FileShare -SharePath "\\fs01\AutopilotHash$"

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\Collect-AutopilotHash.ps1 -Target Both -SharePath "\\fs01\AutopilotHash$" -BlobContainerUrl "https://stautopilot.blob.core.windows.net/hashes" -SasToken "sv=...&sig=..." -GroupTag "Standort-Aachen"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('FileShare', 'Blob', 'Both')]
    [string]$Target,

    [string]$SharePath,

    [string]$BlobContainerUrl,

    [string]$SasToken,

    [string]$GroupTag,

    [string]$Proxy,

    [switch]$Force
)

$ScriptVersion = '1.0.0'
$RegPath       = 'HKLM:\SOFTWARE\RegioIT\AutopilotHash'
$LogDir        = Join-Path $env:WINDIR 'Logs\AutopilotHash'
$LogFile       = Join-Path $LogDir 'Collect-AutopilotHash.log'

# --- 64-Bit-Neustart: SCCM kann Skripte als 32-Bit-Prozess starten, dann fehlt der MDM-WMI-Namespace ---
if ($env:PROCESSOR_ARCHITEW6432 -eq 'AMD64' -and -not [Environment]::Is64BitProcess) {
    $ps64 = Join-Path $env:WINDIR 'SysNative\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path $ps64) {
        $argList = @('-ExecutionPolicy', 'Bypass', '-NoProfile', '-File', "`"$PSCommandPath`"")
        foreach ($kv in $PSBoundParameters.GetEnumerator()) {
            if ($kv.Value -is [System.Management.Automation.SwitchParameter]) {
                if ($kv.Value.IsPresent) { $argList += "-$($kv.Key)" }
            } else {
                $argList += "-$($kv.Key)"
                $argList += "`"$($kv.Value)`""
            }
        }
        $p = Start-Process -FilePath $ps64 -ArgumentList $argList -Wait -PassThru -WindowStyle Hidden
        exit $p.ExitCode
    }
}

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        if (-not (Test-Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory -Force | Out-Null }
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch { }
    Write-Output $line
}

function Get-SafeName {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'UNKNOWN' }
    return ($Value.Trim() -replace '[^A-Za-z0-9\-_]', '_')
}

function ConvertTo-CsvField {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value -match '[",\r\n]') { return '"' + ($Value -replace '"', '""') + '"' }
    return $Value
}

Write-Log "===== Start Collect-AutopilotHash v$ScriptVersion (Target=$Target, Computer=$env:COMPUTERNAME) ====="

# --- Parameter prüfen ---
$useShare = $Target -in @('FileShare', 'Both')
$useBlob  = $Target -in @('Blob', 'Both')

if ($useShare -and [string]::IsNullOrWhiteSpace($SharePath)) {
    Write-Log 'Parameter -SharePath fehlt.' 'ERROR'; exit 3
}
if ($useBlob -and ([string]::IsNullOrWhiteSpace($BlobContainerUrl) -or [string]::IsNullOrWhiteSpace($SasToken))) {
    Write-Log 'Parameter -BlobContainerUrl und -SasToken werden für Blob benötigt.' 'ERROR'; exit 3
}

# --- Bereits erledigt? ---
if (-not $Force) {
    try {
        $marker = Get-ItemProperty -Path $RegPath -ErrorAction Stop
        if ($marker.Uploaded -eq 1) {
            Write-Log "Hash wurde bereits am $($marker.UploadDate) hochgeladen. Nichts zu tun (mit -Force erneut sammeln)."
            exit 0
        }
    } catch { }
}

# --- Hash auslesen ---
try {
    $devDetail = Get-CimInstance -Namespace 'root/cimv2/mdm/dmmap' -ClassName 'MDM_DevDetail_Ext01' `
        -Filter "InstanceID='Ext' AND ParentID='./DevDetail'" -ErrorAction Stop
    $hash = $devDetail.DeviceHardwareData
    if ([string]::IsNullOrWhiteSpace($hash)) { throw 'DeviceHardwareData ist leer.' }

    $serial = (Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop).SerialNumber
    if ($serial) { $serial = $serial.Trim() }
    if ([string]::IsNullOrWhiteSpace($serial)) { Write-Log 'Seriennummer ist leer.' 'WARN' }

    # Product ID bleibt wie bei Get-WindowsAutopilotInfo leer; Autopilot benötigt sie nicht.
    $productId = ''

    Write-Log "Hash gelesen. Seriennummer=$serial, Hash-Länge=$($hash.Length)"
} catch {
    Write-Log "Hash konnte nicht gelesen werden: $($_.Exception.Message)" 'ERROR'
    Write-Log 'Hinweis: Erfordert Windows 10 1703+ / Windows 11, Admin-/SYSTEM-Rechte und 64-Bit-PowerShell.' 'ERROR'
    exit 1
}

# --- CSV erzeugen (Autopilot-Importformat) ---
$includeTag = -not [string]::IsNullOrWhiteSpace($GroupTag)
if ($includeTag) {
    $header = 'Device Serial Number,Windows Product ID,Hardware Hash,Group Tag'
    $row    = ((ConvertTo-CsvField $serial), (ConvertTo-CsvField $productId), (ConvertTo-CsvField $hash), (ConvertTo-CsvField $GroupTag.Trim())) -join ','
} else {
    $header = 'Device Serial Number,Windows Product ID,Hardware Hash'
    $row    = ((ConvertTo-CsvField $serial), (ConvertTo-CsvField $productId), (ConvertTo-CsvField $hash)) -join ','
}
$csvContent = $header + "`r`n" + $row + "`r`n"

# Eindeutiger Dateiname (Share erlaubt i. d. R. nur Anlegen, kein Überschreiben)
$fileName = '{0}_{1}_{2}.csv' -f (Get-SafeName $serial), (Get-SafeName $env:COMPUTERNAME), (Get-Date -Format 'yyyyMMdd-HHmmss')

# Lokale Kopie für Fehlersuche
try {
    $localCsv = Join-Path $LogDir 'AutopilotHash.csv'
    [System.IO.File]::WriteAllText($localCsv, $csvContent, (New-Object System.Text.UTF8Encoding($false)))
    Write-Log "Lokale Kopie: $localCsv"
} catch {
    Write-Log "Lokale Kopie konnte nicht geschrieben werden: $($_.Exception.Message)" 'WARN'
}

$results = @{}

# --- Upload: Fileshare ---
if ($useShare) {
    try {
        $dest = Join-Path $SharePath $fileName
        [System.IO.File]::WriteAllText($dest, $csvContent, (New-Object System.Text.UTF8Encoding($false)))
        Write-Log "Fileshare-Upload erfolgreich: $dest"
        $results['FileShare'] = $true
    } catch {
        Write-Log "Fileshare-Upload fehlgeschlagen ($SharePath): $($_.Exception.Message)" 'ERROR'
        $results['FileShare'] = $false
    }
}

# --- Upload: Azure Blob (REST, ohne Az-Modul) ---
if ($useBlob) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $sas = $SasToken.TrimStart('?')
        $uri = '{0}/{1}?{2}' -f $BlobContainerUrl.TrimEnd('/'), $fileName, $sas
        $headers = @{
            'x-ms-blob-type' = 'BlockBlob'
            'x-ms-version'   = '2020-10-02'
        }
        $irmParams = @{
            Uri             = $uri
            Method          = 'Put'
            Headers         = $headers
            Body            = [System.Text.Encoding]::UTF8.GetBytes($csvContent)
            ContentType     = 'text/csv; charset=utf-8'
            UseBasicParsing = $true
            ErrorAction     = 'Stop'
        }
        if ($Proxy) { $irmParams['Proxy'] = $Proxy }
        Invoke-WebRequest @irmParams | Out-Null
        Write-Log "Blob-Upload erfolgreich: $($BlobContainerUrl.TrimEnd('/'))/$fileName"
        $results['Blob'] = $true
    } catch {
        # SAS-Token nicht ins Log schreiben
        Write-Log "Blob-Upload fehlgeschlagen ($BlobContainerUrl): $($_.Exception.Message)" 'ERROR'
        $results['Blob'] = $false
    }
}

# --- Ergebnis / Registry-Marker ---
if ($results.Values -contains $false) {
    Write-Log 'Mindestens ein Upload ist fehlgeschlagen. Kein Marker gesetzt, SCCM versucht es erneut.' 'ERROR'
    exit 2
}

try {
    if (-not (Test-Path $RegPath)) { New-Item -Path $RegPath -Force | Out-Null }
    Set-ItemProperty -Path $RegPath -Name 'Uploaded'      -Value 1 -Type DWord
    Set-ItemProperty -Path $RegPath -Name 'UploadDate'    -Value (Get-Date -Format 's')
    Set-ItemProperty -Path $RegPath -Name 'Target'        -Value $Target
    Set-ItemProperty -Path $RegPath -Name 'FileName'      -Value $fileName
    Set-ItemProperty -Path $RegPath -Name 'SerialNumber'  -Value ([string]$serial)
    Set-ItemProperty -Path $RegPath -Name 'GroupTag'      -Value ([string]$GroupTag)
    Set-ItemProperty -Path $RegPath -Name 'ScriptVersion' -Value $ScriptVersion
    Write-Log "Registry-Marker gesetzt: $RegPath"
} catch {
    Write-Log "Registry-Marker konnte nicht gesetzt werden: $($_.Exception.Message)" 'WARN'
}

Write-Log '===== Fertig (Exit 0) ====='
exit 0
