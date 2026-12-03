# WLAN-Optimierung

`wifi-check.ps1` misst deine Netzwerkverbindung unter Windows und vergleicht Messungen vor/nach Änderungen.
Es erkennt automatisch, ob du per **LAN-Kabel** oder **WLAN** verbunden bist, und testet passend dazu
(LAN: Linkgeschwindigkeit, Duplex, Energiespar-Einstellungen; WLAN: Band, Kanal, Signal).

## Benutzung (PowerShell im Repo-Ordner)

```powershell
# 1. Ausgangsmessung
powershell -ExecutionPolicy Bypass -File .\wifi-check.ps1 -Label vorher

# 2. Eine Sache ändern (Kanal, Band, Router-Standort ...) und erneut messen
powershell -ExecutionPolicy Bypass -File .\wifi-check.ps1 -Label kanal-36

# 3. Alle Messungen vergleichen (erzeugt results\vergleich.csv)
powershell -ExecutionPolicy Bypass -File .\wifi-check.ps1 -Compare
```

Gemessen wird: SSID, Band, Kanal, Signal, Linkrate, Nachbarnetze pro Kanal,
Ping/Jitter/Paketverlust zum Router und ins Internet, Download/Upload (Cloudflare),
relevante Treibereinstellungen. Daraus werden Empfehlungen abgeleitet.

Optionen: `-SkipSpeed` (ohne Speedtest), `-PingCount 50`, `-DownloadMB 50`.

Hinweis: Unter Windows 11 braucht die Nachbarnetz-Liste ggf. die Standortfreigabe
(Einstellungen → Datenschutz → Standort).
