# SCCM-Paket: Autopilot-Hardware-Hash sammeln

Sammelt den 4K-Hardware-Hash der SCCM-Clients, legt ihn auf einem Fileshare und/oder in einem Azure Blob Storage ab und bereitet ihn für den manuellen Import in Windows Autopilot vor.

| Datei | Zweck | Läuft auf |
|---|---|---|
| `Collect-AutopilotHash.ps1` | Hash auslesen, CSV erzeugen, hochladen, Registry-Marker setzen | Client (SCCM, SYSTEM) |
| `Merge-AutopilotHashes.ps1` | CSVs zusammenführen, Duplikate entfernen, in Dateien mit je 500 Geräten aufteilen | Admin-PC |

## Voraussetzungen

- Windows 10 ab 1703 oder Windows 11 auf den Clients
- Ausführung als SYSTEM (SCCM-Standard bei „Installieren für System“)
- Für Blob: Clients erreichen `*.blob.core.windows.net` über 443 (direkt oder per Proxy)

## 1. Ablageort vorbereiten

### Variante Fileshare

Freigabe anlegen, z. B. `\\fs01\AutopilotHash$` (versteckt). Ziel: Clients dürfen **nur Dateien anlegen**, aber nichts lesen oder löschen.

- **Freigabeberechtigungen:** Domänencomputer = Ändern, Admin-Gruppe = Vollzugriff
- **NTFS (Erweitert):**
  - Domänencomputer, *Nur dieser Ordner*: „Ordner durchsuchen“, „Dateien erstellen / Daten schreiben“
  - ERSTELLER-BESITZER: entfernen
  - Admin-Gruppe: Vollzugriff

Jeder Lauf schreibt eine neue Datei `SERIENNR_COMPUTER_ZEITSTEMPEL.csv`, Überschreiben ist daher nicht nötig.

### Variante Blob Storage

1. Storage Account und Container anlegen, z. B. `hashes`, Zugriffsebene **Privat**.
2. **SAS für die Clients:** auf Container-Ebene, nur Rechte **Create + Write**, HTTPS only, Ablauf passend zur Rollout-Dauer (z. B. 3 Monate).
3. **Zweites SAS für den Admin:** Rechte **Read + List** für das Merge-Skript.

> Hinweis: Das SAS-Token steht in der SCCM-Befehlszeile und damit in `AppEnforce.log` auf den Clients. Mit Create/Write-Rechten kann damit niemand Hashes lesen. Trotzdem das Token kurz befristen und nach dem Rollout widerrufen (Stored Access Policy oder Schlüsselrotation).

## 2. SCCM-Anwendung anlegen

1. Inhaltsquelle: Ordner mit `Collect-AutopilotHash.ps1`.
2. Deployment-Typ **Skriptinstallationsprogramm**, Installationsprogramm z. B.:

   **Nur Fileshare**
   ```
   powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\Collect-AutopilotHash.ps1 -Target FileShare -SharePath "\\fs01\AutopilotHash$"
   ```
   **Nur Blob**
   ```
   powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\Collect-AutopilotHash.ps1 -Target Blob -BlobContainerUrl "https://stautopilot.blob.core.windows.net/hashes" -SasToken "sv=...&sp=cw&sig=..."
   ```
   **Beides, mit Group Tag**
   ```
   powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\Collect-AutopilotHash.ps1 -Target Both -SharePath "\\fs01\AutopilotHash$" -BlobContainerUrl "https://stautopilot.blob.core.windows.net/hashes" -SasToken "sv=...&sp=cw&sig=..." -GroupTag "Standort-Aachen"
   ```
   Optional: `-Proxy "http://proxy.firma.local:8080"` für den Blob-Upload.

3. **Deinstallationsprogramm** (setzt nur den Marker zurück, damit erneut gesammelt werden kann):
   ```
   reg.exe delete "HKLM\SOFTWARE\RegioIT\AutopilotHash" /f
   ```
4. **Erkennungsmethode:** Registry
   - Struktur: `HKEY_LOCAL_MACHINE`, Schlüssel `SOFTWARE\RegioIT\AutopilotHash`, Wert `Uploaded`
   - Datentyp Ganzzahl, *Gleich* `1`
   - Haken „64-Bit-Registrierungsschlüssel auf 64-Bit-Clients“ setzen
5. **Benutzererfahrung:** Für System installieren, unabhängig von Benutzeranmeldung, Sichtbarkeit Ausgeblendet, max. Laufzeit 15 Minuten.
6. **Rückgabecodes:** 0 = Erfolg (Standard). 1, 2 und 3 als Fehler belassen, damit SCCM es erneut versucht.
7. Als **Erforderlich** an eine Test-Collection verteilen, danach schrittweise an die Migrations-Collections.

Mit verschiedenen Group Tags (z. B. pro Standort) legt man einfach mehrere Deployment-Typen oder Anwendungen mit unterschiedlichem `-GroupTag` an.

### Exit-Codes

| Code | Bedeutung |
|---|---|
| 0 | Erfolg (oder bereits erledigt) |
| 1 | Hash konnte nicht gelesen werden |
| 2 | Mindestens ein Upload fehlgeschlagen, kein Marker gesetzt |
| 3 | Parameterfehler |

### Fehlersuche auf dem Client

- Log: `C:\Windows\Logs\AutopilotHash\Collect-AutopilotHash.log`
- Lokale Kopie der CSV: `C:\Windows\Logs\AutopilotHash\AutopilotHash.csv`
- Marker: `HKLM\SOFTWARE\RegioIT\AutopilotHash`
- Erneut sammeln: Parameter `-Force` oder Marker löschen

## 3. Zusammenführen und manuell importieren

Auf einem Admin-PC mit Zugriff auf den Share:

```powershell
.\Merge-AutopilotHashes.ps1 -InputPath "\\fs01\AutopilotHash$" -OutputPath "C:\Temp\AutopilotImport"
```

Aus dem Blob (mit Read+List-SAS):

```powershell
.\Merge-AutopilotHashes.ps1 -InputPath "C:\Temp\BlobDownload" -BlobContainerUrl "https://stautopilot.blob.core.windows.net/hashes" -SasToken "sv=...&sp=rl&sig=..." -OutputPath "C:\Temp\AutopilotImport"
```

Optional `-GroupTag "XYZ"`, um den Group Tag für alle Geräte zu setzen oder zu überschreiben.

Ergebnis: `AutopilotImport_<Datum>_01.csv`, `_02.csv`, … mit je höchstens 500 Geräten. Doppelte Seriennummern werden entfernt, die neueste Datei gewinnt.

**Import:** Intune Admin Center > Geräte > Windows > Registrierung > Geräte (Windows Autopilot) > **Importieren** > CSV auswählen. Der Import kann bis zu 15 Minuten dauern. Danach mit „Synchronisieren“ aktualisieren.

## Hinweise zur Migration

- Nach dem Import das Autopilot-Profil per Group Tag oder dynamischer Gruppe zuweisen, z. B. `(device.devicePhysicalIds -any (_ -eq "[OrderID]:Standort-Aachen"))`.
- Der Hash allein migriert das Gerät nicht. Das Profil greift erst beim nächsten OOBE, also nach einem Reset oder einer Neuinstallation. Für eine Migration ohne Neuinstallation wäre Co-Management bzw. Hybrid Join der Weg.
- Hashes ändern sich nach einem Mainboard-Tausch. Betroffene Geräte einfach erneut sammeln (`-Force`).
