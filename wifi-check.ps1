<#
.SYNOPSIS
  WLAN-Diagnose fuer Windows: misst Verbindung, Nachbarnetze, Ping/Jitter/Verlust
  und Geschwindigkeit, speichert das Ergebnis und vergleicht Messungen.

.EXAMPLE
  # Messung vor einer Aenderung
  powershell -ExecutionPolicy Bypass -File .\wifi-check.ps1 -Label "vorher"

  # ... Aenderung am Router / Standort / Band ...
  powershell -ExecutionPolicy Bypass -File .\wifi-check.ps1 -Label "5GHz-Kanal36"

  # Alle Messungen nebeneinander vergleichen
  powershell -ExecutionPolicy Bypass -File .\wifi-check.ps1 -Compare
#>
[CmdletBinding()]
param(
    [string]$Label = "messung",
    [switch]$Compare,
    [int]$PingCount = 30,
    [int]$DownloadMB = 25,
    [int]$UploadMB = 10,
    [switch]$SkipSpeed,
    [string]$ResultDir
)

$ErrorActionPreference = "Stop"
if (-not $ResultDir) {
    # In Windows PowerShell 5.1 ist $PSScriptRoot in Parameter-Standardwerten leer.
    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }
    $ResultDir = Join-Path $scriptDir "results"
}
$ProgressPreference = "SilentlyContinue"

# ---------------------------------------------------------------- Hilfsfunktionen

function Get-Field {
    # Liest einen Wert aus netsh-Ausgabe; Muster deckt deutsche und englische Bezeichnungen ab.
    param([string[]]$Lines, [string]$Pattern)
    foreach ($l in $Lines) {
        if ($l -match "^\s*(?:$Pattern)\s*:\s*(.+?)\s*$") { return $Matches[1] }
    }
    return $null
}

function To-Number([string]$s) {
    if (-not $s) { return $null }
    $m = [regex]::Match($s, '[\d]+(?:[.,]\d+)?')
    if (-not $m.Success) { return $null }
    return [double]($m.Value -replace ',', '.')
}

function Get-WifiInterface {
    $out = netsh wlan show interfaces 2>$null
    if (-not $out) { return $null }
    $lines = $out -split "`r?`n"
    $ssidLine = $lines | Where-Object { $_ -match '^\s*SSID\s*:' } | Select-Object -First 1
    [pscustomobject]@{
        Adapter     = Get-Field $lines 'Name'
        Status      = Get-Field $lines 'Status|State'
        SSID        = if ($ssidLine) { ($ssidLine -split ':', 2)[1].Trim() } else { $null }
        BSSID       = Get-Field $lines 'BSSID|AP BSSID'
        Funktyp     = Get-Field $lines 'Funktyp|Radio type'
        Band        = Get-Field $lines 'Band'
        Kanal       = To-Number (Get-Field $lines 'Kanal|Channel')
        SignalPct   = To-Number (Get-Field $lines 'Signal')
        RSSI_dBm    = To-Number (Get-Field $lines 'Rssi')
        EmpfangMbit = To-Number (Get-Field $lines 'Empfangsrate.*|Receive rate.*')
        SendeMbit   = To-Number (Get-Field $lines '.*bertragungsrate.*|Transmit rate.*')
        Auth        = Get-Field $lines 'Authentifizierung|Authentication'
    }
}

function Get-NearbyNetworks {
    # Hinweis: Unter Windows 11 braucht dies ggf. die Standortberechtigung.
    $out = netsh wlan show networks mode=bssid 2>$null
    $list = @()
    if (-not $out) { return $list }
    $ssid = $null; $cur = $null
    foreach ($l in ($out -split "`r?`n")) {
        if ($l -match '^SSID \d+\s*:\s*(.*)$') { $ssid = $Matches[1].Trim(); if ($ssid -eq '') { $ssid = '<versteckt>' }; continue }
        if ($l -match '^\s*BSSID \d+\s*:\s*(.+)$') {
            if ($cur) { $list += $cur }
            $cur = [pscustomobject]@{ SSID = $ssid; BSSID = $Matches[1].Trim(); SignalPct = $null; Kanal = $null; Band = $null }
            continue
        }
        if (-not $cur) { continue }
        if ($l -match '^\s*Signal\s*:\s*(.+)$') { $cur.SignalPct = To-Number $Matches[1] }
        elseif ($l -match '^\s*(?:Kanal|Channel)\s*:\s*(.+)$') { $cur.Kanal = To-Number $Matches[1] }
        elseif ($l -match '^\s*Band\s*:\s*(.+)$') { $cur.Band = $Matches[1].Trim() }
    }
    if ($cur) { $list += $cur }
    foreach ($n in $list) {
        if (-not $n.Band -and $n.Kanal) {
            $n.Band = if ($n.Kanal -le 14) { '2.4 GHz' } else { '5 GHz' }
        }
    }
    return $list
}

function Get-ActiveConnection {
    # Ermittelt den Adapter, ueber den der Internetverkehr tatsaechlich laeuft.
    try {
        $routes = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop
    } catch { return $null }
    $best = $null; $bestMetric = [int]::MaxValue
    foreach ($r in $routes) {
        $ad = Get-NetAdapter -InterfaceIndex $r.InterfaceIndex -ErrorAction SilentlyContinue
        if (-not $ad -or $ad.Status -ne 'Up') { continue }
        $ipif = Get-NetIPInterface -InterfaceIndex $r.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $m = [int]$r.RouteMetric + [int]$ipif.InterfaceMetric
        if ($m -lt $bestMetric) {
            $bestMetric = $m
            $isWifi = ($ad.NdisPhysicalMedium -eq 9) -or ($ad.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN|802\.11')
            $isEth  = (-not $isWifi) -and (($ad.NdisPhysicalMedium -eq 14) -or ($ad.InterfaceDescription -match 'Ethernet|GbE|Gigabit|LAN|Realtek|Intel.*I2\d\d'))
            $typ = if ($isWifi) { 'WLAN' } elseif ($isEth) { 'LAN' } else { 'Andere' }
            $best = [pscustomobject]@{ Gateway = $r.NextHop; Adapter = $ad; Typ = $typ }
        }
    }
    return $best
}

function Get-EthernetInfo($ad) {
    [pscustomobject]@{
        Typ          = 'LAN'
        Adapter      = $ad.Name
        Beschreibung = $ad.InterfaceDescription
        LinkMbit     = [math]::Round([double]$ad.ReceiveLinkSpeed / 1e6)
        Duplex       = if ($ad.FullDuplex) { 'Voll' } else { 'Halb' }
        MAC          = $ad.MacAddress
        Treiber      = $ad.DriverVersionString
    }
}

function Measure-Ping {
    param([string]$Target, [int]$Count)
    $p = New-Object System.Net.NetworkInformation.Ping
    $times = New-Object System.Collections.Generic.List[double]
    $lost = 0
    for ($i = 0; $i -lt $Count; $i++) {
        try {
            $r = $p.Send($Target, 1000)
            if ($r.Status -eq 'Success') { $times.Add([double]$r.RoundtripTime) } else { $lost++ }
        } catch { $lost++ }
        Start-Sleep -Milliseconds 200
    }
    $avg = $null; $jitter = $null; $max = $null
    if ($times.Count -gt 0) {
        $avg = [math]::Round(($times | Measure-Object -Average).Average, 1)
        $max = ($times | Measure-Object -Maximum).Maximum
        if ($times.Count -gt 1) {
            $d = 0.0
            for ($i = 1; $i -lt $times.Count; $i++) { $d += [math]::Abs($times[$i] - $times[$i - 1]) }
            $jitter = [math]::Round($d / ($times.Count - 1), 1)
        }
    }
    [pscustomobject]@{
        Ziel       = $Target
        AvgMs      = $avg
        MaxMs      = $max
        JitterMs   = $jitter
        VerlustPct = [math]::Round(100 * $lost / $Count, 1)
    }
}

function Measure-Download([int]$MB) {
    $url = "https://speed.cloudflare.com/__down?bytes=$($MB * 1000000)"
    $wc = New-Object System.Net.WebClient
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $data = $wc.DownloadData($url)
    $sw.Stop()
    return [math]::Round(($data.Length * 8 / 1e6) / $sw.Elapsed.TotalSeconds, 1)
}

function Measure-Upload([int]$MB) {
    $url = "https://speed.cloudflare.com/__up"
    $payload = New-Object byte[] ($MB * 1000000)
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add('Content-Type', 'application/octet-stream')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    [void]$wc.UploadData($url, 'POST', $payload)
    $sw.Stop()
    return [math]::Round(($payload.Length * 8 / 1e6) / $sw.Elapsed.TotalSeconds, 1)
}

function Get-AdapterSettings($ad, [string]$typ) {
    # Zeigt relevante erweiterte Treiber-Einstellungen (nur lesen).
    if (-not $ad) { return @() }
    $pattern = if ($typ -eq 'WLAN') {
        'Band|Roam|Energie|Power|MIMO|Kanalbreite|Channel Width|Bandwidth|802\.11|Wireless Mode|Throughput|Durchsatz'
    } else {
        'Speed|Duplex|Geschwindigkeit|Energie|Energy|Power|Green|EEE|Flow|Fluss|Interrupt|Jumbo|Offload'
    }
    try {
        Get-NetAdapterAdvancedProperty -Name $ad.Name -ErrorAction Stop |
            Where-Object { $_.DisplayName -match $pattern } |
            Select-Object DisplayName, DisplayValue, RegistryKeyword
    } catch { return @() }
}

# ---------------------------------------------------------------- Vergleich

if ($Compare) {
    $files = Get-ChildItem -Path $ResultDir -Filter '*.json' -ErrorAction SilentlyContinue | Sort-Object Name
    if (-not $files) { Write-Host "Keine Messungen in $ResultDir gefunden."; exit 1 }
    $rows = foreach ($f in $files) {
        $r = Get-Content $f.FullName -Raw | ConvertFrom-Json
        [pscustomobject]@{
            Label        = $r.Label
            Zeit         = $r.Zeit
            Typ          = if ($r.Typ) { $r.Typ } else { 'WLAN' }
            Band         = $r.Verbindung.Band
            Kanal        = $r.Verbindung.Kanal
            'Signal%'    = $r.Verbindung.SignalPct
            'Link Mbit'  = if ($r.Verbindung.LinkMbit) { $r.Verbindung.LinkMbit } else { $r.Verbindung.EmpfangMbit }
            'Router ms'  = $r.PingRouter.AvgMs
            'Router Jit' = $r.PingRouter.JitterMs
            'Router Verl%' = $r.PingRouter.VerlustPct
            'Inet ms'    = $r.PingInternet.AvgMs
            'Inet Verl%' = $r.PingInternet.VerlustPct
            'Down Mbit'  = $r.DownloadMbit
            'Up Mbit'    = $r.UploadMbit
        }
    }
    $rows | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
    $csv = Join-Path $ResultDir 'vergleich.csv'
    $rows | Export-Csv -Path $csv -NoTypeInformation -Delimiter ';' -Encoding UTF8
    Write-Host "Vergleich gespeichert: $csv"
    exit 0
}

# ---------------------------------------------------------------- Messung

$conn = Get-ActiveConnection
$typ = if ($conn) { $conn.Typ } else { 'Unbekannt' }
$gateway = if ($conn) { $conn.Gateway } else { $null }

Write-Host "== Netzwerk-Diagnose ($typ): $Label ==" -ForegroundColor Cyan

$iface = $null
if ($typ -eq 'WLAN') {
    $iface = Get-WifiInterface
    if ($iface) { $iface | Add-Member -NotePropertyName Typ -NotePropertyValue 'WLAN' }
} elseif ($typ -eq 'LAN') {
    $iface = Get-EthernetInfo $conn.Adapter
} else {
    Write-Warning "Aktive Verbindung ist weder LAN noch WLAN erkennbar (evtl. VPN). Adapter: $($conn.Adapter.InterfaceDescription)"
}
$iface | Format-List | Out-String | Write-Host

# WLAN-Umgebung wird auch im LAN-Modus gescannt (falls ein WLAN-Adapter vorhanden ist),
# damit man den besten Kanal fuer den Router waehlen kann.
$nearby = Get-NearbyNetworks

Write-Host "Ping zum Router ($gateway) ..." -ForegroundColor Cyan
$pingRouter = if ($gateway) { Measure-Ping $gateway $PingCount } else { $null }
Write-Host "Ping ins Internet (1.1.1.1) ..." -ForegroundColor Cyan
$pingInet = Measure-Ping '1.1.1.1' $PingCount

$down = $null; $up = $null
if (-not $SkipSpeed) {
    try { Write-Host "Download-Test ($DownloadMB MB) ..." -ForegroundColor Cyan; $down = Measure-Download $DownloadMB }
    catch { Write-Warning "Download-Test fehlgeschlagen: $($_.Exception.Message)" }
    try { Write-Host "Upload-Test ($UploadMB MB) ..." -ForegroundColor Cyan; $up = Measure-Upload $UploadMB }
    catch { Write-Warning "Upload-Test fehlgeschlagen: $($_.Exception.Message)" }
}

$adapter = if ($conn) { Get-AdapterSettings $conn.Adapter $typ } else { @() }

# ---------------------------------------------------------------- Auswertung

$hinweise = New-Object System.Collections.Generic.List[string]

if ($typ -eq 'LAN' -and $iface) {
    if ($iface.LinkMbit -le 100) {
        $hinweise.Add("LAN-Link nur $($iface.LinkMbit) Mbit/s -> Kabel (mind. Cat5e/Cat6, nicht beschaedigt) und Router-Port pruefen; Gigabit sollte moeglich sein.")
    }
    if ($iface.Duplex -eq 'Halb') { $hinweise.Add("LAN laeuft im Halbduplex -> Kabel/Port defekt oder Geschwindigkeit falsch fest eingestellt (auf 'Automatisch' stellen).") }
    if ($down -and $iface.LinkMbit -and $down -gt 0.8 * $iface.LinkMbit) {
        $hinweise.Add("Download ($down Mbit/s) nahe an der LAN-Linkrate ($($iface.LinkMbit) Mbit/s) -> der LAN-Link ist der Engpass.")
    }
    if ($pingRouter -and $pingRouter.VerlustPct -gt 0) { $hinweise.Add("Paketverlust zum Router per Kabel ($($pingRouter.VerlustPct)%) -> Kabel, Stecker oder Switch pruefen.") }
    if ($pingRouter -and $pingRouter.AvgMs -gt 3) { $hinweise.Add("Router-Ping per Kabel ungewoehnlich hoch ($($pingRouter.AvgMs) ms, normal < 2 ms) -> Router ausgelastet oder Energiespar-Einstellung (EEE/Green Ethernet) am Adapter.") }
    # Exakter Vergleich, sonst passt 'Deaktiviert' auf 'aktiv'.
    $saving = @($adapter | Where-Object { $_.DisplayName -match 'EEE|Energy.?Efficient|Green|Energieeffiz|Power Saving|Energiespar' -and $_.DisplayValue -match '^\s*(Ein|An|Enabled|On|Aktiviert)\s*$' })
    foreach ($e in $saving) { $hinweise.Add("Energiesparfunktion aktiv: '$($e.DisplayName)' -> fuer stabilere Latenz deaktivieren.") }
}

if ($typ -eq 'WLAN' -and $iface -and $iface.Kanal) {
    $sameChannel = @($nearby | Where-Object { $_.Kanal -eq $iface.Kanal -and $_.BSSID -ne $iface.BSSID })
    if ($sameChannel.Count -ge 2) {
        $hinweise.Add("$($sameChannel.Count) fremde Netze auf deinem Kanal $($iface.Kanal) -> anderen Kanal waehlen.")
    }
    if ($iface.Kanal -le 14) {
        if ($iface.Kanal -notin 1, 6, 11) { $hinweise.Add("2,4-GHz-Kanal $($iface.Kanal) ueberlappt mit Nachbarn -> nur 1, 6 oder 11 verwenden.") }
        $five = @($nearby | Where-Object { $_.SSID -eq $iface.SSID -and $_.Kanal -gt 14 })
        if ($five.Count -gt 0) { $hinweise.Add("Du bist im 2,4-GHz-Band, obwohl dein Netz auch 5 GHz anbietet -> 5 GHz bevorzugen.") }
        else { $hinweise.Add("Du nutzt 2,4 GHz. Falls dein Router 5 GHz kann: aktivieren und bevorzugen.") }
    }
    if ($iface.SignalPct -and $iface.SignalPct -lt 60) {
        $hinweise.Add("Signal nur $($iface.SignalPct)% -> Router umstellen, naeher ran, oder Mesh/Access Point.")
    }
    if ($pingRouter -and $pingRouter.VerlustPct -gt 1) { $hinweise.Add("Paketverlust zum Router ($($pingRouter.VerlustPct)%) -> Funkproblem (Stoerung/Entfernung).") }
    if ($pingRouter -and $pingRouter.JitterMs -gt 10) { $hinweise.Add("Hoher Jitter zum Router ($($pingRouter.JitterMs) ms) -> ueberfuellter Kanal oder Energiesparmodus des Adapters.") }
    if ($iface.EmpfangMbit -and $down -and $down -gt 0.7 * $iface.EmpfangMbit) {
        $hinweise.Add("Download nahe an der WLAN-Linkrate -> WLAN ist der Engpass.")
    }
}

if ($pingRouter -and $pingInet -and $pingRouter.VerlustPct -le 1 -and $pingInet.VerlustPct -gt 2) {
    $hinweise.Add("Heimnetz ok, aber Verluste ins Internet ($($pingInet.VerlustPct)%) -> eher Problem beim Anschluss/Provider.")
}
if ($pingInet -and $pingRouter -and $pingInet.AvgMs -and $pingRouter.AvgMs -and ($pingInet.AvgMs - $pingRouter.AvgMs) -gt 40) {
    $hinweise.Add("Hohe Latenz hinter dem Router ($($pingInet.AvgMs) ms ins Internet) -> Leitung/Provider oder Router-Auslastung (z. B. laufende Uploads).")
}

# Kanal-Empfehlung fuer das Router-WLAN (gilt auch, wenn du gerade per LAN misst)
if ($nearby.Count -gt 0) {
    $ownSsid = if ($typ -eq 'WLAN' -and $iface) { $iface.SSID } else { $null }
    $counts = @{}
    foreach ($c in 1, 6, 11) { $counts[$c] = @($nearby | Where-Object { $_.Kanal -ge ($c - 2) -and $_.Kanal -le ($c + 2) -and $_.SSID -ne $ownSsid }).Count }
    $bestCh = ($counts.GetEnumerator() | Sort-Object Value | Select-Object -First 1).Key
    $hinweise.Add("WLAN-Router: am wenigsten belegter 2,4-GHz-Kanal ist $bestCh (Belegung 1/6/11: $($counts[1])/$($counts[6])/$($counts[11])).")
}

$result = [pscustomobject]@{
    Label         = $Label
    Zeit          = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    Typ           = $typ
    Verbindung    = $iface
    Gateway       = $gateway
    PingRouter    = $pingRouter
    PingInternet  = $pingInet
    DownloadMbit  = $down
    UploadMbit    = $up
    Nachbarnetze  = $nearby
    AdapterEinstellungen = $adapter
    Hinweise      = $hinweise
}

# ---------------------------------------------------------------- Ausgabe

Write-Host "`n== Ergebnis ==" -ForegroundColor Green
"{0,-22} {1}" -f 'Router-Ping (avg/jit):', "$($pingRouter.AvgMs) ms / $($pingRouter.JitterMs) ms, Verlust $($pingRouter.VerlustPct)%" | Write-Host
"{0,-22} {1}" -f 'Internet-Ping:', "$($pingInet.AvgMs) ms / $($pingInet.JitterMs) ms, Verlust $($pingInet.VerlustPct)%" | Write-Host
"{0,-22} {1}" -f 'Download / Upload:', "$down / $up Mbit/s" | Write-Host

Write-Host "`nNachbarnetze nach Kanal:" -ForegroundColor Green
$nearby | Group-Object Kanal | Sort-Object { [int]$_.Name } |
    ForEach-Object { "  Kanal {0,-4} {1,2} Netz(e)" -f $_.Name, $_.Count } | Write-Host

if ($nearby.Count -eq 0) { Write-Host "  (keine WLAN-Netze gefunden - kein WLAN-Adapter oder Standortzugriff aus)" }

if ($adapter) {
    Write-Host "`nRelevante Adapter-Einstellungen:" -ForegroundColor Green
    $adapter | Format-Table -AutoSize | Out-String | Write-Host
}

Write-Host "Empfehlungen:" -ForegroundColor Yellow
if ($hinweise.Count -eq 0) { Write-Host "  Keine Auffaelligkeiten." }
foreach ($h in $hinweise) { Write-Host "  - $h" }

New-Item -ItemType Directory -Path $ResultDir -Force | Out-Null
$safe = ($Label -replace '[^\w\-]', '_')
$file = Join-Path $ResultDir ("{0}_{1}.json" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $safe)
$result | ConvertTo-Json -Depth 5 | Set-Content -Path $file -Encoding UTF8
Write-Host "`nGespeichert: $file"
Write-Host "Vergleich aller Messungen: .\wifi-check.ps1 -Compare"
