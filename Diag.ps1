<#
================================================================================
 OUTIL DE DIAGNOSTIC SYSTEME - SUPPORT N1
================================================================================
 Cible        : Windows PowerShell 5.1 (PAS PowerShell 7) - Windows 10 / 11
 Lancement    : via Diag.bat  (recommande) ou clic droit > Executer avec PowerShell
 Mode         : STA obligatoire (GUI WinForms) + auto-elevation UAC
 Auteur       : Outil interne support
--------------------------------------------------------------------------------
 PRINCIPE GENERAL
 - Le script se relance automatiquement en administrateur (UAC) puis en STA.
 - La fenetre console est masquee, seule la GUI WinForms reste visible.
 - Les diagnostics tournent dans un RUNSPACE separe (GUI non bloquante).
 - Un Timer WinForms lit un hashtable synchronise pour mettre a jour la
   barre de progression de facon thread-safe.
 - Chaque test est isole dans son propre try/catch : une erreur n'interrompt
   jamais les autres tests, elle est consignee dans le log + le rapport.
 - Sortie : un rapport HTML (UTF-8) + un fichier log .txt, ouverts a la fin.
================================================================================
#>

# ==============================================================================
# 0. BOOTSTRAP : ELEVATION (UAC) + MODE STA + MASQUAGE CONSOLE
# ==============================================================================

# Recupere le chemin reel du script (compatible -File et clic droit)
$ScriptPath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }

# --- 0.1 Detection des droits administrateur --------------------------------
$CurrentIdentity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$CurrentPrincipal = New-Object Security.Principal.WindowsPrincipal($CurrentIdentity)
$IsAdmin          = $CurrentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# Si pas admin -> on se relance AVEC elevation (UAC) en STA + console cachee, puis on quitte.
if (-not $IsAdmin) {
    try {
        $args = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$ScriptPath`""
        Start-Process -FilePath 'powershell.exe' -ArgumentList $args -Verb RunAs
    } catch {
        # L'utilisateur a refuse l'UAC : on previent et on quitte proprement.
        [void][System.Reflection.Assembly]::LoadWithPartialName('System.Windows.Forms')
        [System.Windows.Forms.MessageBox]::Show(
            "L'elevation administrateur a ete refusee.`nCertains tests (S.M.A.R.T., registre HKLM) ne peuvent pas fonctionner sans droits admin.",
            "Diagnostic Support", 'OK', 'Warning') | Out-Null
    }
    exit
}

# --- 0.2 Verification du mode STA (indispensable pour WinForms) -------------
# Si on est admin mais en MTA, on se relance en STA (sans nouvelle demande UAC,
# on herite deja du jeton eleve du processus parent).
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $args = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$ScriptPath`""
    Start-Process -FilePath 'powershell.exe' -ArgumentList $args
    exit
}

# --- 0.3 Chargement des assemblies GUI --------------------------------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# --- 0.4 Masquage de la fenetre console -------------------------------------
# (le .bat lance deja en -WindowStyle Hidden, mais on force le masquage par API
#  Win32 au cas ou le script serait lance autrement.)
try {
    Add-Type -Name NativeWin -Namespace ConsoleUtil -MemberDefinition @'
        [System.Runtime.InteropServices.DllImport("kernel32.dll")]
        public static extern System.IntPtr GetConsoleWindow();
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);
'@ -ErrorAction SilentlyContinue
    $consoleHandle = [ConsoleUtil.NativeWin]::GetConsoleWindow()
    if ($consoleHandle -ne [System.IntPtr]::Zero) {
        [ConsoleUtil.NativeWin]::ShowWindow($consoleHandle, 0) | Out-Null  # 0 = SW_HIDE
    }
} catch { }

# ==============================================================================
# 1. ETAT PARTAGE (communication thread-safe GUI <-> Runspace)
# ==============================================================================
# Un hashtable synchronise est le canal de communication entre le worker
# (runspace de fond) et l'interface (thread UI). Le worker ecrit Progress/Status,
# le Timer de l'UI les lit. Aucun appel direct aux controles depuis le worker.
$Sync = [hashtable]::Synchronized(@{})
$Sync.Progress   = 0
$Sync.Status     = "Pret."
$Sync.Done       = $false
$Sync.Error      = $null
$Sync.ReportPath = $null
$Sync.Config     = @{}
$Sync.Log        = New-Object System.Collections.ArrayList   # lignes de log

# Objets runspace stockes au scope script pour etre accessibles dans le Timer
$script:psWorker      = $null
$script:psHandle      = $null
$script:psRunspace    = $null

# ==============================================================================
# 2. LE WORKER : TOUTE LA LOGIQUE DE DIAGNOSTIC (s'execute dans un runspace)
# ==============================================================================
# Defini comme scriptblock pour la lisibilite ; converti en texte au moment du
# AddScript(). $Sync est injecte dans le runspace via SetVariable("Sync", ...).
$Worker = {

    # ----------------------------------------------------------------------
    # Fonctions utilitaires internes au worker
    # ----------------------------------------------------------------------

    # Journalisation (ecrit dans la liste partagee $Sync.Log)
    function Add-Log {
        param([string]$Message, [string]$Level = 'INFO')
        $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
        [void]$Sync.Log.Add($line)
    }

    # Mise a jour de la progression (lue par le Timer UI)
    function Set-Step {
        param([int]$Percent, [string]$Text)
        $Sync.Progress = $Percent
        $Sync.Status   = $Text
        Add-Log $Text 'STEP'
    }

    # Echappement HTML pour toute valeur dynamique inseree dans le rapport.
    # (& doit etre remplace en premier)
    function HtmlEnc {
        param([string]$s)
        if ([string]::IsNullOrEmpty($s)) { return '' }
        return ($s -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;' `
                   -replace '"', '&quot;' -replace "'", '&#39;')
    }

    # Formatage lisible d'une taille en octets
    function Format-Bytes {
        param([double]$Bytes)
        if ($Bytes -ge 1TB) { return ('{0:N2} To' -f ($Bytes / 1TB)) }
        if ($Bytes -ge 1GB) { return ('{0:N2} Go' -f ($Bytes / 1GB)) }
        if ($Bytes -ge 1MB) { return ('{0:N2} Mo' -f ($Bytes / 1MB)) }
        if ($Bytes -ge 1KB) { return ('{0:N2} Ko' -f ($Bytes / 1KB)) }
        return ('{0} o' -f [int64]$Bytes)
    }

    # Calcul rapide et robuste d'une taille de dossier via robocopy en mode listing.
    # robocopy /L /E ne copie RIEN ; on parse la ligne "Bytes :" du recapitulatif.
    function Get-FolderSizeRobocopy {
        param([string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        # destination factice : avec /L robocopy n'ecrit jamais dedans
        $dummy = Join-Path $env:TEMP ("__robodummy_" + [guid]::NewGuid().ToString('N'))
        try {
            $out = & robocopy.exe $Path $dummy /L /E /BYTES /NFL /NDL /NJH /NC /NP /R:0 /W:0 2>$null
            $bytesLine = $out | Where-Object { $_ -match '^\s*Bytes\s*:' } | Select-Object -First 1
            if ($bytesLine) {
                $m = [regex]::Match($bytesLine, '(\d+)')
                if ($m.Success) { return [int64]$m.Groups[1].Value }
            }
            return 0
        } catch {
            return $null
        }
    }

    # Calcul du %CPU instantane par PID : on echantillonne le temps CPU cumule
    # (.CPU = secondes) sur un petit intervalle. Methode NON localisee (contrairement
    # aux compteurs Get-Counter dont le nom change selon la langue de l'OS).
    function Get-ProcessCpuMap {
        param([int]$IntervalMs = 600)
        $cores = [Environment]::ProcessorCount
        $snap1 = @{}
        foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
            if ($null -ne $p.CPU) { $snap1[$p.Id] = $p.CPU }
        }
        Start-Sleep -Milliseconds $IntervalMs
        $map = @{}
        foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
            if ($snap1.ContainsKey($p.Id) -and $null -ne $p.CPU) {
                $delta = $p.CPU - $snap1[$p.Id]
                $pct   = ($delta / ($IntervalMs / 1000.0) / $cores) * 100.0
                if ($pct -lt 0) { $pct = 0 }
                $map[$p.Id] = [math]::Round($pct, 1)
            }
        }
        return $map
    }

    # Charge CPU globale : tente Get-Counter (chemin EN), sinon repli sur CIM
    # (Win32_Processor.LoadPercentage) qui n'est pas sensible a la langue.
    function Get-CpuLoadGlobal {
        try {
            $c = Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop
            return [math]::Round(($c.CounterSamples | Select-Object -First 1).CookedValue, 1)
        } catch {
            try {
                $loads = (Get-CimInstance Win32_Processor -ErrorAction Stop).LoadPercentage
                return [math]::Round((($loads | Measure-Object -Average).Average), 1)
            } catch {
                return $null
            }
        }
    }

    # ======================================================================
    # DEBUT DU DIAGNOSTIC
    # ======================================================================
    $cfg  = $Sync.Config
    $html = New-Object System.Collections.Generic.List[string]
    Add-Log "=== Demarrage du diagnostic ==="

    # Helpers de construction HTML (referme une section)
    $openSection  = { param($id,$title) "<section><h2>$title</h2>" }
    $closeSection = { "</section>" }

    try {

        # ------------------------------------------------------------------
        # SECTION 1 : INFOS TICKET / PC  (critique pour garantie + inventaire)
        # ------------------------------------------------------------------
        Set-Step 8 "Collecte des informations machine..."
        $html.Add("<section><h2>Informations PC (Ticket)</h2><table class='kv'>")
        try {
            $cs   = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
            $bios = Get-CimInstance -ClassName Win32_BIOS           -ErrorAction Stop
            $os   = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop

            $pcName   = $env:COMPUTERNAME
            $model    = "$($cs.Manufacturer) $($cs.Model)"
            $serial   = $bios.SerialNumber
            $osCap    = $os.Caption
            $osVer    = $os.Version
            $osBuild  = $os.BuildNumber

            # Uptime reel
            $lastBoot = $os.LastBootUpTime
            $uptime   = (Get-Date) - $lastBoot
            $uptimeStr = "{0}j {1}h {2}m" -f $uptime.Days, $uptime.Hours, $uptime.Minutes

            # Detection du Demarrage rapide (Fast Startup) -> fausse l'uptime
            $fastStartup = $null
            try {
                $fastStartup = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' `
                                 -Name 'HiberbootEnabled' -ErrorAction Stop).HiberbootEnabled
            } catch { $fastStartup = $null }

            $html.Add("<tr><th>Nom du PC</th><td>$(HtmlEnc $pcName)</td></tr>")
            $html.Add("<tr><th>Modele</th><td>$(HtmlEnc $model)</td></tr>")
            $html.Add("<tr><th>N&deg; de serie BIOS</th><td><b>$(HtmlEnc $serial)</b></td></tr>")
            $html.Add("<tr><th>Systeme</th><td>$(HtmlEnc $osCap) (build $(HtmlEnc $osBuild))</td></tr>")
            $html.Add("<tr><th>Version OS</th><td>$(HtmlEnc $osVer)</td></tr>")
            $html.Add("<tr><th>Dernier demarrage</th><td>$(HtmlEnc ($lastBoot.ToString('yyyy-MM-dd HH:mm:ss')))</td></tr>")
            $html.Add("<tr><th>Uptime</th><td>$(HtmlEnc $uptimeStr)</td></tr>")

            if ($fastStartup -eq 1) {
                $html.Add("<tr><th>Demarrage rapide</th><td class='warn'>ACTIVE - l'uptime affiche peut etre fausse (la machine ne s'eteint pas vraiment).</td></tr>")
                Add-Log "Fast Startup active : uptime potentiellement fausse." 'WARN'
            } elseif ($fastStartup -eq 0) {
                $html.Add("<tr><th>Demarrage rapide</th><td class='ok'>Desactive (uptime fiable)</td></tr>")
            } else {
                $html.Add("<tr><th>Demarrage rapide</th><td>Indetermine</td></tr>")
            }

            # On memorise le nom du PC pour nommer les fichiers de sortie
            $Sync.PcName = $pcName
            Add-Log "Infos PC collectees : $model / SN $serial"
        } catch {
            $html.Add("<tr><td colspan='2' class='alert'>Erreur collecte infos PC : $(HtmlEnc $_.Exception.Message)</td></tr>")
            Add-Log "Infos PC : $($_.Exception.Message)" 'ERROR'
            if (-not $Sync.PcName) { $Sync.PcName = $env:COMPUTERNAME }
        }
        $html.Add("</table></section>")

        # ------------------------------------------------------------------
        # SECTION 2 : STOCKAGE - ESPACE DISQUE
        # ------------------------------------------------------------------
        Set-Step 16 "Analyse de l'espace disque..."
        $html.Add("<section><h2>Stockage - Espace disque</h2>")
        try {
            $seuilGo = [double]$cfg.SeuilDisqueGo
            $disks = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop
            $html.Add("<table><tr><th>Lecteur</th><th>Total</th><th>Libre</th><th>% Libre</th><th>Etat</th></tr>")
            foreach ($d in $disks) {
                $total = [double]$d.Size
                $free  = [double]$d.FreeSpace
                $pct   = if ($total -gt 0) { [math]::Round(($free / $total) * 100, 1) } else { 0 }
                $freeGo = $free / 1GB
                if ($freeGo -lt $seuilGo) {
                    $etat = "<span class='alert'>BAS (&lt; $seuilGo Go)</span>"
                    Add-Log "Espace disque bas sur $($d.DeviceID) : $(Format-Bytes $free)" 'WARN'
                } else {
                    $etat = "<span class='ok'>OK</span>"
                }
                $html.Add("<tr><td>$(HtmlEnc $d.DeviceID)</td><td>$(Format-Bytes $total)</td><td>$(Format-Bytes $free)</td><td>$pct %</td><td>$etat</td></tr>")
            }
            $html.Add("</table>")
            Add-Log "Espace disque analyse."
        } catch {
            $html.Add("<p class='alert'>Erreur analyse disque : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "Espace disque : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 3 : STOCKAGE - INDEXATION (robocopy /L /E)
        # ------------------------------------------------------------------
        Set-Step 26 "Mesure de la base d'indexation (robocopy)..."
        $html.Add("<section><h2>Stockage - Base d'indexation Windows Search</h2>")
        try {
            $idxPath = 'C:\ProgramData\Microsoft\Search\Data'
            $idxSize = Get-FolderSizeRobocopy -Path $idxPath
            if ($null -eq $idxSize) {
                $html.Add("<p>Dossier introuvable ou inaccessible : $(HtmlEnc $idxPath)</p>")
                Add-Log "Indexation : dossier introuvable/inaccessible." 'WARN'
            } else {
                $cls = if ($idxSize -gt 5GB) { 'warn' } else { 'ok' }
                $html.Add("<p>Taille de <code>$(HtmlEnc $idxPath)</code> : <span class='$cls'>$(Format-Bytes $idxSize)</span></p>")
                if ($idxSize -gt 5GB) { Add-Log "Base d'indexation volumineuse : $(Format-Bytes $idxSize)" 'WARN' }
                else { Add-Log "Base d'indexation : $(Format-Bytes $idxSize)" }
            }
        } catch {
            $html.Add("<p class='alert'>Erreur mesure indexation : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "Indexation : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 4 : STOCKAGE - RESIDUS MISE A NIVEAU (Windows.old / ~BT / ~WS)
        # ------------------------------------------------------------------
        Set-Step 34 "Recherche des residus de mise a niveau..."
        $html.Add("<section><h2>Stockage - Residus de mise a niveau Windows</h2>")
        try {
            $volumes = (Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop).DeviceID
            $targets = @('Windows.old', '$Windows.~BT', '$Windows.~WS')
            $found = $false
            $html.Add("<table><tr><th>Dossier</th><th>Taille</th></tr>")
            foreach ($vol in $volumes) {
                foreach ($t in $targets) {
                    $p = Join-Path "$vol\" $t
                    if (Test-Path -LiteralPath $p) {
                        $found = $true
                        $sz = Get-FolderSizeRobocopy -Path $p
                        $szTxt = if ($null -ne $sz) { Format-Bytes $sz } else { 'inaccessible' }
                        $html.Add("<tr><td class='warn'>$(HtmlEnc $p)</td><td>$szTxt</td></tr>")
                        Add-Log "Residu trouve : $p ($szTxt)" 'WARN'
                    }
                }
            }
            if (-not $found) {
                $html.Add("<tr><td colspan='2' class='ok'>Aucun residu de mise a niveau detecte.</td></tr>")
                Add-Log "Aucun residu de mise a niveau."
            }
            $html.Add("</table>")
        } catch {
            $html.Add("<p class='alert'>Erreur recherche residus : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "Residus MAJ : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 5 : STOCKAGE - SANTE S.M.A.R.T.
        # ------------------------------------------------------------------
        Set-Step 42 "Lecture de l'etat S.M.A.R.T. des disques..."
        $html.Add("<section><h2>Stockage - Sante des disques (S.M.A.R.T.)</h2>")
        try {
            $pd = Get-PhysicalDisk -ErrorAction Stop
            $html.Add("<table><tr><th>Disque</th><th>Type</th><th>Taille</th><th>Sante</th><th>Usure SSD</th><th>Temp.</th><th>Erreurs lecture</th></tr>")
            foreach ($disk in $pd) {
                $health = $disk.HealthStatus      # Healthy / Warning / Unhealthy
                $wear = ''; $temp = ''; $rdErr = ''
                try {
                    $rc = $disk | Get-StorageReliabilityCounter -ErrorAction Stop
                    if ($null -ne $rc.Wear)              { $wear  = "$($rc.Wear) %" }
                    if ($null -ne $rc.Temperature)       { $temp  = "$($rc.Temperature) C" }
                    if ($null -ne $rc.ReadErrorsTotal)   { $rdErr = "$($rc.ReadErrorsTotal)" }
                } catch {
                    Add-Log "Compteurs fiabilite indisponibles pour $($disk.FriendlyName) : $($_.Exception.Message)" 'WARN'
                }
                $cls = switch ($health) { 'Healthy' { 'ok' } 'Warning' { 'warn' } default { 'alert' } }
                $html.Add("<tr><td>$(HtmlEnc $disk.FriendlyName)</td><td>$(HtmlEnc $disk.MediaType)</td><td>$(Format-Bytes ([double]$disk.Size))</td><td class='$cls'>$(HtmlEnc $health)</td><td>$(HtmlEnc $wear)</td><td>$(HtmlEnc $temp)</td><td>$(HtmlEnc $rdErr)</td></tr>")
                Add-Log "Disque $($disk.FriendlyName) : sante=$health usure=$wear temp=$temp"
            }
            $html.Add("</table>")
        } catch {
            $html.Add("<p class='alert'>Erreur lecture S.M.A.R.T. : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "S.M.A.R.T. : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 6 : STOCKAGE - CORBEILLE (Shell.Application, multilingue)
        # ------------------------------------------------------------------
        Set-Step 50 "Analyse de la corbeille..."
        $html.Add("<section><h2>Stockage - Corbeille</h2>")
        try {
            # namespace 0xA = corbeille, independant de la langue de l'OS
            $shell = New-Object -ComObject Shell.Application
            $bin   = $shell.Namespace(0xA)
            $items = $bin.Items()
            $count = $items.Count
            $size  = 0
            foreach ($it in $items) {
                try { $size += [int64]$it.Size } catch { }
            }
            [System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell) | Out-Null
            $cls = if ($size -gt 2GB) { 'warn' } else { 'ok' }
            $html.Add("<p>Elements : <b>$count</b> &nbsp;|&nbsp; Poids total (approx.) : <span class='$cls'>$(Format-Bytes $size)</span></p>")
            $html.Add("<p class='note'>Note : la taille des sous-dossiers supprimes peut etre sous-estimee par l'API Shell.</p>")
            Add-Log "Corbeille : $count element(s), $(Format-Bytes $size)"
        } catch {
            $html.Add("<p class='alert'>Erreur analyse corbeille : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "Corbeille : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 7 : PLUS GROS DOSSIERS DE C:  (optionnelle - lente)
        # ------------------------------------------------------------------
        $html.Add("<section><h2>Plus gros dossiers de C:\</h2>")
        if (-not $cfg.CheckBigFolders) {
            # Test desactive depuis la GUI : on l'indique et on passe a la suite.
            $html.Add("<p class='note'>Analyse non demandee (case decochee dans l'outil).</p>")
            Add-Log "Analyse des gros dossiers de C: ignoree (option decochee)."
        } else {
            Set-Step 60 "Recherche des plus gros dossiers de C: (peut etre long)..."
            try {
                $topN = [int]$cfg.NbDossiers
                $rootDirs = Get-ChildItem -LiteralPath 'C:\' -Directory -Force -ErrorAction SilentlyContinue
                $results = @()
                foreach ($dir in $rootDirs) {
                    Set-Step 60 "Analyse de $($dir.Name)..."
                    $sz = Get-FolderSizeRobocopy -Path $dir.FullName
                    if ($null -ne $sz) {
                        $results += [pscustomobject]@{ Path = $dir.FullName; Size = $sz }
                    }
                }
                $top = $results | Sort-Object Size -Descending | Select-Object -First $topN
                $html.Add("<table><tr><th>Dossier</th><th>Taille</th></tr>")
                foreach ($r in $top) {
                    $html.Add("<tr><td>$(HtmlEnc $r.Path)</td><td>$(Format-Bytes ([double]$r.Size))</td></tr>")
                }
                $html.Add("</table>")
                Add-Log "Top $topN dossiers de C: calcule."
            } catch {
                $html.Add("<p class='alert'>Erreur analyse dossiers C: : $(HtmlEnc $_.Exception.Message)</p>")
                Add-Log "Gros dossiers C: : $($_.Exception.Message)" 'ERROR'
            }
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 8 : RESSOURCES & PROCESSUS
        # ------------------------------------------------------------------
        Set-Step 72 "Mesure CPU/RAM et processus gourmands..."
        $html.Add("<section><h2>Ressources & Processus</h2>")
        try {
            # Charge CPU globale
            $cpuGlobal = Get-CpuLoadGlobal
            # RAM globale
            $osm   = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $ramTot = [double]$osm.TotalVisibleMemorySize * 1KB
            $ramFree = [double]$osm.FreePhysicalMemory * 1KB
            $ramUsed = $ramTot - $ramFree
            $ramPct  = if ($ramTot -gt 0) { [math]::Round(($ramUsed / $ramTot) * 100, 1) } else { 0 }

            $cpuTxt = if ($null -ne $cpuGlobal) { "$cpuGlobal %" } else { "indisponible" }
            $html.Add("<table class='kv'>")
            $html.Add("<tr><th>Charge CPU globale</th><td>$cpuTxt</td></tr>")
            $html.Add("<tr><th>RAM</th><td>$(Format-Bytes $ramUsed) / $(Format-Bytes $ramTot) ($ramPct % utilise)</td></tr>")
            $html.Add("</table>")
            Add-Log "CPU global=$cpuTxt ; RAM=$ramPct% utilise."

            # Seuils + liste de surveillance
            $seuilCpu = [double]$cfg.SeuilCpu
            $seuilRam = [double]$cfg.SeuilRamMo * 1MB
            $nbProc   = [int]$cfg.NbProcess

            # Antivirus declare (SecurityCenter2) - pour info dans le rapport
            $avNames = @()
            try {
                $av = Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop
                $avNames = @($av | ForEach-Object { $_.displayName })
            } catch { Add-Log "Antivirus SecurityCenter2 illisible : $($_.Exception.Message)" 'WARN' }

            # Mots-cles de processus a surligner (apps sensibles + Windows Update + AV courants)
            $watch = @('onedrive','outlook','excel','tiworker','mousocoreworker',
                       'wuauclt','usoclient','msmpeng','windefend','nissrv',
                       'avp','avast','avgnt','mcshield','ekrn','mbam','sentinelagent')

            # %CPU par PID (echantillonnage)
            $cpuMap = Get-ProcessCpuMap -IntervalMs 600

            $procs = Get-Process -ErrorAction SilentlyContinue |
                     Sort-Object WorkingSet64 -Descending |
                     Select-Object -First $nbProc

            $html.Add("<table><tr><th>Processus</th><th>PID</th><th>RAM</th><th>CPU %</th><th>Remarque</th></tr>")
            foreach ($p in $procs) {
                $pcpu = if ($cpuMap.ContainsKey($p.Id)) { $cpuMap[$p.Id] } else { 0 }
                $pram = [double]$p.WorkingSet64
                $name = $p.ProcessName

                $rowCls = ''
                $remark = @()
                if ($pcpu -ge $seuilCpu) { $rowCls = 'rowalert'; $remark += "CPU > seuil" }
                if ($pram -ge $seuilRam) { $rowCls = 'rowalert'; $remark += "RAM > seuil" }

                $isWatched = $false
                foreach ($w in $watch) { if ($name.ToLower() -like "*$w*") { $isWatched = $true; break } }
                if ($isWatched) {
                    if ($rowCls -eq '') { $rowCls = 'rowwatch' }
                    $remark += "app surveillee"
                }

                $remarkTxt = ($remark -join ', ')
                $html.Add("<tr class='$rowCls'><td>$(HtmlEnc $name)</td><td>$($p.Id)</td><td>$(Format-Bytes $pram)</td><td>$pcpu</td><td>$(HtmlEnc $remarkTxt)</td></tr>")
            }
            $html.Add("</table>")
            if ($avNames.Count -gt 0) {
                $html.Add("<p class='note'>Antivirus declare(s) : $(HtmlEnc ($avNames -join ', '))</p>")
            }
            $html.Add("<p class='note'>Legende : <span class='rowalert-lg'>rouge</span> = depasse un seuil, <span class='rowwatch-lg'>bleu</span> = application surveillee (OneDrive/Outlook/Excel/Windows Update/Antivirus).</p>")
            Add-Log "Top $nbProc processus listes."
        } catch {
            $html.Add("<p class='alert'>Erreur ressources/processus : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "Ressources/processus : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 9 : RESEAU
        # ------------------------------------------------------------------
        Set-Step 82 "Diagnostic reseau (adaptateurs + ping)..."
        $html.Add("<section><h2>Reseau</h2>")
        try {
            $adapters = Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' }
            $html.Add("<table><tr><th>Adaptateur</th><th>Type</th><th>Debit</th><th>Details</th></tr>")
            if (-not $adapters) {
                $html.Add("<tr><td colspan='4' class='warn'>Aucun adaptateur actif detecte.</td></tr>")
            }
            foreach ($a in $adapters) {
                $media = "$($a.PhysicalMediaType) $($a.InterfaceDescription)"
                $isWifi = ($media -match '802\.11' -or $media -match 'Wireless' -or $media -match 'Wi-?Fi')
                $details = ''
                if ($isWifi) {
                    $type = 'Wi-Fi'
                    try {
                        $wlan = & netsh.exe wlan show interfaces 2>$null
                        # Les libelles SSID/Signal sont identiques en FR ; on parse la valeur apres ":"
                        $ssidLine   = $wlan | Where-Object { $_ -match '^\s*SSID\s*:' } | Select-Object -First 1
                        $signalLine = $wlan | Where-Object { $_ -match 'Signal' }       | Select-Object -First 1
                        $ssid   = if ($ssidLine)   { ($ssidLine   -replace '^\s*SSID\s*:\s*', '').Trim() } else { 'N/A' }
                        $signal = if ($signalLine) { ($signalLine  -replace '^[^:]*:\s*', '').Trim() }      else { 'N/A' }
                        $details = "SSID : $(HtmlEnc $ssid) &nbsp;|&nbsp; Signal : $(HtmlEnc $signal)"
                    } catch {
                        $details = 'Details Wi-Fi indisponibles'
                        Add-Log "netsh wlan : $($_.Exception.Message)" 'WARN'
                    }
                } else {
                    $type = 'Ethernet'
                    $details = "-"
                }
                $html.Add("<tr><td>$(HtmlEnc $a.Name)</td><td>$type</td><td>$(HtmlEnc $a.LinkSpeed)</td><td>$details</td></tr>")
                Add-Log "Adaptateur $($a.Name) [$type] debit $($a.LinkSpeed)"
            }
            $html.Add("</table>")

            # Test de connectivite vers 8.8.8.8 (4 paquets)
            try {
                $replies = Test-Connection -ComputerName '8.8.8.8' -Count 4 -ErrorAction SilentlyContinue
                $recv = @($replies).Count
                $loss = [math]::Round((4 - $recv) / 4 * 100, 0)
                if ($recv -gt 0) {
                    $avg = [math]::Round((@($replies) | Measure-Object -Property ResponseTime -Average).Average, 0)
                    $clsP = if ($loss -gt 0 -or $avg -gt 100) { 'warn' } else { 'ok' }
                    $html.Add("<p>Ping 8.8.8.8 : <span class='$clsP'>latence moy. $avg ms, perte $loss %</span> ($recv/4 reponses)</p>")
                    Add-Log "Ping 8.8.8.8 : $avg ms moy, perte $loss%"
                } else {
                    $html.Add("<p class='alert'>Ping 8.8.8.8 : aucune reponse (100 % de perte).</p>")
                    Add-Log "Ping 8.8.8.8 : 100% perte" 'WARN'
                }
            } catch {
                $html.Add("<p class='alert'>Erreur ping : $(HtmlEnc $_.Exception.Message)</p>")
                Add-Log "Ping : $($_.Exception.Message)" 'ERROR'
            }
        } catch {
            $html.Add("<p class='alert'>Erreur reseau : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "Reseau : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # SECTION 10 : AUDIO / VIDEO (si coche) - registre confidentialite
        # ------------------------------------------------------------------
        if ($cfg.CheckAV) {
            Set-Step 88 "Verification des acces Micro / Camera..."
            $html.Add("<section><h2>Confidentialite - Micro & Camera</h2>")
            try {
                # Cles ConsentStore : valeur 'Value' = Allow / Deny
                $bases = @{
                    'Camera (machine)'     = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam'
                    'Camera (utilisateur)' = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam'
                    'Micro (machine)'      = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone'
                    'Micro (utilisateur)'  = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone'
                }
                $html.Add("<table><tr><th>Peripherique</th><th>Etat</th></tr>")
                foreach ($k in $bases.Keys) {
                    $val = $null
                    try { $val = (Get-ItemProperty -Path $bases[$k] -Name 'Value' -ErrorAction Stop).Value } catch { $val = $null }
                    if ($val -eq 'Allow')    { $etat = "<span class='ok'>Autorise</span>" }
                    elseif ($val -eq 'Deny') { $etat = "<span class='alert'>Refuse</span>" }
                    else                     { $etat = "<span class='note'>Non defini ($(HtmlEnc ([string]$val)))</span>" }
                    $html.Add("<tr><td>$(HtmlEnc $k)</td><td>$etat</td></tr>")
                    Add-Log "Acces $k = $val"
                }
                $html.Add("</table>")
            } catch {
                $html.Add("<p class='alert'>Erreur verification Micro/Camera : $(HtmlEnc $_.Exception.Message)</p>")
                Add-Log "Micro/Camera : $($_.Exception.Message)" 'ERROR'
            }
            $html.Add("</section>")
        }

        # ------------------------------------------------------------------
        # SECTION 11 : BATTERIE (si coche) - powercfg /batteryreport
        # ------------------------------------------------------------------
        $batteryRelLink = $null
        if ($cfg.CheckBattery) {
            Set-Step 93 "Generation du rapport de batterie..."
            $html.Add("<section><h2>Batterie</h2>")
            try {
                $hasBattery = $null -ne (Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
                if (-not $hasBattery) {
                    $html.Add("<p class='note'>Aucune batterie detectee : il s'agit probablement d'un poste fixe. Rapport non genere.</p>")
                    Add-Log "Pas de batterie (poste fixe) : rapport batterie ignore."
                } else {
                    $batName = "BatteryReport_$($Sync.PcName)_$($Sync.Stamp).html"
                    $batPath = Join-Path $cfg.ExportPath $batName
                    $null = & powercfg.exe /batteryreport /output "$batPath" 2>&1
                    if (Test-Path -LiteralPath $batPath) {
                        $batteryRelLink = $batName  # lien relatif (meme dossier que le rapport)
                        $html.Add("<p class='ok'>Rapport de batterie genere.</p>")
                        Add-Log "Rapport batterie genere : $batPath"
                    } else {
                        $html.Add("<p class='alert'>Le rapport de batterie n'a pas pu etre cree.</p>")
                        Add-Log "Rapport batterie : fichier non cree." 'WARN'
                    }
                }
            } catch {
                $html.Add("<p class='alert'>Erreur rapport batterie : $(HtmlEnc $_.Exception.Message)</p>")
                Add-Log "Batterie : $($_.Exception.Message)" 'ERROR'
            }
            $html.Add("</section>")
        }

        # ------------------------------------------------------------------
        # SECTION 12 : JOURNAL D'EVENEMENTS (erreurs recentes)
        # ------------------------------------------------------------------
        Set-Step 96 "Lecture du journal d'evenements..."
        $html.Add("<section><h2>Journal d'evenements - erreurs recentes (24h)</h2>")
        try {
            $maxEv = [int]$cfg.NbEvenements
            $since = (Get-Date).AddHours(-24)
            $events = $null
            try {
                $events = Get-WinEvent -FilterHashtable @{
                    LogName   = 'System', 'Application'
                    Level     = 1, 2     # 1=Critique, 2=Erreur
                    StartTime = $since
                } -MaxEvents $maxEv -ErrorAction Stop
            } catch {
                # Get-WinEvent leve une exception "No events were found" s'il n'y a rien : ce n'est pas une erreur.
                if ($_.Exception.Message -match 'No events|Aucun') {
                    $events = @()
                } else { throw }
            }

            if (@($events).Count -eq 0) {
                $html.Add("<p class='ok'>Aucune erreur/critique dans les dernieres 24h.</p>")
                Add-Log "Aucune erreur recente dans le journal."
            } else {
                $html.Add("<table><tr><th>Date</th><th>Journal</th><th>Source</th><th>ID</th><th>Message</th></tr>")
                foreach ($e in $events) {
                    $msg = ($e.Message -split "`n")[0]
                    if ($msg.Length -gt 160) { $msg = $msg.Substring(0, 160) + '...' }
                    $html.Add("<tr><td>$(HtmlEnc ($e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')))</td><td>$(HtmlEnc $e.LogName)</td><td>$(HtmlEnc $e.ProviderName)</td><td>$($e.Id)</td><td>$(HtmlEnc $msg)</td></tr>")
                }
                $html.Add("</table>")
                Add-Log "$(@($events).Count) evenement(s) erreur/critique listes."
            }
        } catch {
            $html.Add("<p class='alert'>Erreur lecture journal : $(HtmlEnc $_.Exception.Message)</p>")
            Add-Log "Journal evenements : $($_.Exception.Message)" 'ERROR'
        }
        $html.Add("</section>")

        # ------------------------------------------------------------------
        # GENERATION DU RAPPORT HTML
        # ------------------------------------------------------------------
        Set-Step 99 "Generation du rapport..."

        $css = @'
<style>
  body { font-family: Segoe UI, Arial, sans-serif; margin: 0; padding: 24px; background:#f4f6f9; color:#1f2933; }
  h1 { color:#1565c0; border-bottom:3px solid #1565c0; padding-bottom:8px; }
  h2 { color:#0d47a1; margin-top:0; }
  section { background:#fff; border:1px solid #e0e4ea; border-radius:8px; padding:16px 20px; margin:18px 0; box-shadow:0 1px 3px rgba(0,0,0,.06); }
  table { border-collapse:collapse; width:100%; margin:8px 0; }
  th, td { border:1px solid #dce1e8; padding:7px 10px; text-align:left; font-size:14px; vertical-align:top; }
  th { background:#eef2f7; }
  table.kv th { width:240px; }
  .ok    { color:#1b8a3a; font-weight:600; }
  .warn  { color:#b76e00; font-weight:600; }
  .alert { color:#c62828; font-weight:700; }
  .note  { color:#5a6877; font-style:italic; font-size:13px; }
  code   { background:#eef2f7; padding:1px 5px; border-radius:4px; }
  tr.rowalert td { background:#fdecea; }
  tr.rowwatch td { background:#e7f0fb; }
  .rowalert-lg { background:#fdecea; padding:1px 6px; border-radius:4px; }
  .rowwatch-lg { background:#e7f0fb; padding:1px 6px; border-radius:4px; }
  .meta { color:#5a6877; font-size:13px; margin-bottom:18px; }
</style>
'@

        $header = "<h1>Rapport de diagnostic - $(HtmlEnc $Sync.PcName)</h1>" +
                  "<p class='meta'>Genere le $(Get-Date -Format 'dd/MM/yyyy a HH:mm:ss') par l'outil de diagnostic support N1.</p>"

        $batBlock = ''
        if ($batteryRelLink) {
            $batBlock = "<section><h2>Rapport de batterie</h2><p><a href='$(HtmlEnc $batteryRelLink)'>Ouvrir le rapport detaille de batterie (powercfg)</a></p></section>"
        }

        $doc = "<!DOCTYPE html><html lang='fr'><head><meta charset='UTF-8'>" +
               "<title>Diag $(HtmlEnc $Sync.PcName)</title>$css</head><body>" +
               $header + ($html -join "`n") + $batBlock +
               "</body></html>"

        # Ecriture UTF-8 (avec BOM) -> accents corrects
        $reportName = "Diag_$($Sync.PcName)_$($Sync.Stamp).html"
        $reportPath = Join-Path $cfg.ExportPath $reportName
        [System.IO.File]::WriteAllText($reportPath, $doc, (New-Object System.Text.UTF8Encoding($true)))
        $Sync.ReportPath = $reportPath
        Add-Log "Rapport HTML ecrit : $reportPath"

        # Ecriture du log .txt
        $logName = "Diag_$($Sync.PcName)_$($Sync.Stamp).log.txt"
        $logPath = Join-Path $cfg.ExportPath $logName
        [System.IO.File]::WriteAllText($logPath, ($Sync.Log -join "`r`n"), (New-Object System.Text.UTF8Encoding($true)))

        Set-Step 100 "Diagnostic termine."
    }
    catch {
        # Filet de securite global : ne devrait jamais arriver (chaque test a son try/catch)
        $Sync.Error = $_.Exception.Message
        Add-Log "ERREUR GLOBALE : $($_.Exception.Message)" 'FATAL'
    }
    finally {
        $Sync.Done = $true
    }
}

# ==============================================================================
# 3. INTERFACE GRAPHIQUE (WinForms)
# ==============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text          = "Diagnostic Systeme - Support N1"
$form.Size          = New-Object System.Drawing.Size(540, 600)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox   = $false
$form.Font          = New-Object System.Drawing.Font("Segoe UI", 9)

# --- GroupBox : parametres ---------------------------------------------------
$gbCfg = New-Object System.Windows.Forms.GroupBox
$gbCfg.Text = "Parametres"
$gbCfg.Location = New-Object System.Drawing.Point(12, 10)
$gbCfg.Size     = New-Object System.Drawing.Size(505, 250)
$form.Controls.Add($gbCfg)

# Helper de creation de label
function New-Label($text, $x, $y, $w = 220) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, 22)
    return $l
}
# Helper de creation de NumericUpDown
function New-Num($x, $y, $min, $max, $val, $w = 80) {
    $n = New-Object System.Windows.Forms.NumericUpDown
    $n.Location = New-Object System.Drawing.Point($x, $y)
    $n.Size = New-Object System.Drawing.Size($w, 22)
    $n.Minimum = $min; $n.Maximum = $max; $n.Value = $val
    return $n
}

# Ligne 1 : nb process
$gbCfg.Controls.Add((New-Label "Processus gourmands a lister :" 15 28))
$nudProc = New-Num 260 26 1 100 5
$gbCfg.Controls.Add($nudProc)
# Ligne 2 : analyse des plus gros dossiers de C: (OPTIONNELLE car lente)
# La case active/desactive le champ numerique associe. Decoche par defaut :
# l'enumeration complete de C:\ (Windows, ProgramData...) est longue par nature.
$chkBigFolders = New-Object System.Windows.Forms.CheckBox
$chkBigFolders.Text = "Plus gros dossiers C: (lent) :"
$chkBigFolders.Location = New-Object System.Drawing.Point(15, 58)
$chkBigFolders.Size = New-Object System.Drawing.Size(235, 22)
$chkBigFolders.Checked = $false
$gbCfg.Controls.Add($chkBigFolders)
$nudDirs = New-Num 260 56 1 50 5
$nudDirs.Enabled = $false   # active uniquement si la case est cochee
$gbCfg.Controls.Add($nudDirs)
# Couplage case <-> champ numerique
$chkBigFolders.Add_CheckedChanged({ $nudDirs.Enabled = $chkBigFolders.Checked })
# Ligne 3 : nb evenements
$gbCfg.Controls.Add((New-Label "Erreurs journal (24h) :" 15 88))
$nudEvt = New-Num 260 86 1 200 20
$gbCfg.Controls.Add($nudEvt)
# Ligne 4 : seuil disque
$gbCfg.Controls.Add((New-Label "Seuil espace disque bas (Go) :" 15 118))
$nudDisk = New-Num 260 116 1 100000 20
$gbCfg.Controls.Add($nudDisk)
# Ligne 5 : seuil CPU
$gbCfg.Controls.Add((New-Label "Seuil CPU par process (%) :" 15 148))
$nudCpu = New-Num 260 146 1 100 15
$gbCfg.Controls.Add($nudCpu)
# Ligne 6 : seuil RAM
$gbCfg.Controls.Add((New-Label "Seuil RAM par process (Mo) :" 15 178))
$nudRam = New-Num 260 176 1 1000000 500 90
$gbCfg.Controls.Add($nudRam)
# Ligne 7 : chemin export + bouton parcourir
$gbCfg.Controls.Add((New-Label "Dossier d'export :" 15 210))
$txtPath = New-Object System.Windows.Forms.TextBox
$txtPath.Location = New-Object System.Drawing.Point(140, 208)
$txtPath.Size = New-Object System.Drawing.Size(280, 22)
$txtPath.Text = $env:TEMP
$gbCfg.Controls.Add($txtPath)
$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = "..."
$btnBrowse.Location = New-Object System.Drawing.Point(425, 207)
$btnBrowse.Size = New-Object System.Drawing.Size(40, 24)
$btnBrowse.Add_Click({
    $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
    $fbd.Description = "Choisir le dossier d'export du rapport"
    if (Test-Path $txtPath.Text) { $fbd.SelectedPath = $txtPath.Text }
    if ($fbd.ShowDialog() -eq 'OK') { $txtPath.Text = $fbd.SelectedPath }
})
$gbCfg.Controls.Add($btnBrowse)

# --- Cases a cocher optionnelles --------------------------------------------
$chkBattery = New-Object System.Windows.Forms.CheckBox
$chkBattery.Text = "Generer un rapport de batterie"
$chkBattery.Location = New-Object System.Drawing.Point(20, 270)
$chkBattery.Size = New-Object System.Drawing.Size(260, 22)
$form.Controls.Add($chkBattery)

$chkAV = New-Object System.Windows.Forms.CheckBox
$chkAV.Text = "Verifier les acces Micro / Camera"
$chkAV.Location = New-Object System.Drawing.Point(290, 270)
$chkAV.Size = New-Object System.Drawing.Size(240, 22)
$form.Controls.Add($chkAV)

# --- Bouton Lancer -----------------------------------------------------------
$btnRun = New-Object System.Windows.Forms.Button
$btnRun.Text = "Lancer le diagnostic"
$btnRun.Location = New-Object System.Drawing.Point(150, 305)
$btnRun.Size = New-Object System.Drawing.Size(220, 38)
$btnRun.Font = New-Object System.Drawing.Font("Segoe UI", 10, [System.Drawing.FontStyle]::Bold)
$btnRun.BackColor = [System.Drawing.Color]::FromArgb(21, 101, 192)
$btnRun.ForeColor = [System.Drawing.Color]::White
$form.Controls.Add($btnRun)

# --- Barre de progression + statut ------------------------------------------
$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Location = New-Object System.Drawing.Point(20, 365)
$progress.Size = New-Object System.Drawing.Size(495, 24)
$progress.Minimum = 0; $progress.Maximum = 100; $progress.Value = 0
$form.Controls.Add($progress)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = "Pret."
$lblStatus.Location = New-Object System.Drawing.Point(20, 395)
$lblStatus.Size = New-Object System.Drawing.Size(495, 40)
$form.Controls.Add($lblStatus)

$lblInfo = New-Object System.Windows.Forms.Label
$lblInfo.Text = "Execute en administrateur. Le rapport HTML s'ouvrira automatiquement a la fin."
$lblInfo.Location = New-Object System.Drawing.Point(20, 445)
$lblInfo.Size = New-Object System.Drawing.Size(495, 60)
$lblInfo.ForeColor = [System.Drawing.Color]::Gray
$form.Controls.Add($lblInfo)

# --- Timer UI : lit l'etat partage et met a jour les controles (thread-safe) -
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200
$timer.Add_Tick({
    # Lecture seule du hashtable synchronise depuis le thread UI
    $progress.Value = [Math]::Max(0, [Math]::Min(100, [int]$Sync.Progress))
    $lblStatus.Text = [string]$Sync.Status

    if ($Sync.Done) {
        $timer.Stop()
        $btnRun.Enabled = $true
        $btnRun.Text = "Lancer le diagnostic"

        # Nettoyage du runspace
        try {
            if ($script:psWorker -and $script:psHandle) { $script:psWorker.EndInvoke($script:psHandle) }
        } catch { }
        try { if ($script:psWorker)   { $script:psWorker.Dispose() } }   catch { }
        try { if ($script:psRunspace) { $script:psRunspace.Close(); $script:psRunspace.Dispose() } } catch { }

        if ($Sync.Error) {
            [System.Windows.Forms.MessageBox]::Show("Une erreur globale est survenue :`n$($Sync.Error)", "Diagnostic", 'OK', 'Error') | Out-Null
        }

        # Ouverture automatique du rapport
        if ($Sync.ReportPath -and (Test-Path -LiteralPath $Sync.ReportPath)) {
            $lblStatus.Text = "Termine. Rapport : $($Sync.ReportPath)"
            try { Start-Process -FilePath $Sync.ReportPath } catch { }
        }
    }
})

# --- Clic sur "Lancer" : prepare la config et demarre le runspace -----------
$btnRun.Add_Click({
    # Verifie le dossier d'export
    if (-not (Test-Path -LiteralPath $txtPath.Text)) {
        try { New-Item -ItemType Directory -Path $txtPath.Text -Force | Out-Null }
        catch {
            [System.Windows.Forms.MessageBox]::Show("Dossier d'export invalide.", "Diagnostic", 'OK', 'Warning') | Out-Null
            return
        }
    }

    # Reinitialise l'etat partage
    $Sync.Progress   = 0
    $Sync.Status     = "Initialisation..."
    $Sync.Done       = $false
    $Sync.Error      = $null
    $Sync.ReportPath = $null
    $Sync.Log.Clear()
    $Sync.PcName     = $env:COMPUTERNAME
    $Sync.Stamp      = (Get-Date -Format 'yyyy-MM-dd_HHmmss')   # pas de ":" dans les noms de fichier

    # Recopie des parametres GUI -> config partagee
    $Sync.Config = @{
        NbProcess      = [int]$nudProc.Value
        NbDossiers     = [int]$nudDirs.Value
        CheckBigFolders = [bool]$chkBigFolders.Checked
        NbEvenements   = [int]$nudEvt.Value
        SeuilDisqueGo  = [double]$nudDisk.Value
        SeuilCpu       = [double]$nudCpu.Value
        SeuilRamMo     = [double]$nudRam.Value
        ExportPath     = $txtPath.Text
        CheckBattery   = [bool]$chkBattery.Checked
        CheckAV        = [bool]$chkAV.Checked
    }

    # Desactive le bouton pendant l'execution
    $btnRun.Enabled = $false
    $btnRun.Text = "Diagnostic en cours..."
    $progress.Value = 0

    # Cree le runspace de fond en STA, injecte $Sync, lance le worker
    $script:psRunspace = [runspacefactory]::CreateRunspace()
    $script:psRunspace.ApartmentState = "STA"
    $script:psRunspace.ThreadOptions  = "ReuseThread"
    $script:psRunspace.Open()
    $script:psRunspace.SessionStateProxy.SetVariable("Sync", $Sync)

    $script:psWorker = [powershell]::Create()
    $script:psWorker.Runspace = $script:psRunspace
    [void]$script:psWorker.AddScript($Worker.ToString())
    $script:psHandle = $script:psWorker.BeginInvoke()

    # Demarre le suivi UI
    $timer.Start()
})

# Securite : a la fermeture, on stoppe le timer et on libere le runspace
$form.Add_FormClosing({
    try { $timer.Stop() } catch { }
    try { if ($script:psWorker)   { $script:psWorker.Dispose() } }   catch { }
    try { if ($script:psRunspace) { $script:psRunspace.Dispose() } } catch { }
})

# ==============================================================================
# 4. AFFICHAGE DE LA FENETRE
# ==============================================================================
[void]$form.ShowDialog()
