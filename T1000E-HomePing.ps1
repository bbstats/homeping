<#
.SYNOPSIS
  T1000-E "HomePing": build + flash a custom Meshtastic firmware so the tracker's button sends text DMs home.

.DESCRIPTION
  Button map after flashing (everything else stays stock):
    tap            -> DM "ok" to home             (1 beep = sent, 2 beeps = home ACKed, low boop = failed)
    double tap     -> DM "Come get me" to home + stock position broadcast (combo tune = sent)
    triple tap     -> DM "I need some help!" to home (stock GPS toggle is disabled in this mode)
    hold ~4 s      -> power off (unchanged)
  All three texts are prompted for; blank disables that press.

  Steps (each one asks before it runs):
    preflight  - python/git check, private .venv with the meshtastic CLI + PlatformIO
    home       - discover the home node's ID over your LAN (meshtastic TCP, port 4403)
    device     - find the tracker's COM port, sanity-check it, back up its config
    source     - clone meshtastic/firmware at the pinned tag
    patch      - write homeping_config.h and patch two source files (anchors verified first)
    build      - pio run -e tracker-t1000-e  (first run downloads ~1 GB of toolchain)
    flash      - enter DFU over USB, copy the UF2, wait for reboot
    test       - listen on the home node while you press the button

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\T1000E-HomePing.ps1

.EXAMPLE
  .\T1000E-HomePing.ps1 -Steps patch,build,flash,test     # change texts later / re-flash

.NOTES
  Requirements : Windows 10/11, Windows PowerShell 5.1 or PowerShell 7, Python 3.9+, Git for Windows,
                 a Seeed T1000-E on Meshtastic 2.7.x, its magnetic USB cable (the stock one carries data),
                 and a home node reachable over TCP (WiFi/ethernet node or meshtasticd).
  Windows only : COM-port and UF2-drive detection use WMI. On macOS/Linux apply homeping.patch by hand,
                 write homeping_config.h (see homeping_config.example.h), 'pio run -e tracker-t1000-e',
                 and copy the UF2 to the bootloader drive.
  Verified tag : v2.7.26.54e0d8d. Other tags are allowed (-Tag) but untested: the script checks every
                 patch anchor and refuses to touch a file that has moved, so the failure mode is "won't
                 patch", not "flashes something broken". Upstream moves these files around, so expect
                 to adjust the snippets for 2.8+.
  Files created next to this script: .venv\ (python), homeping_helper.py, homeping-state.json (your
                 answers), homeping-backup-*.yaml (tracker config incl. CHANNEL KEYS - never share),
                 homeping-<tag>.uf2. Add them to .gitignore if you keep this in a repo.
  Device notes : DMs from the tracker need home's public key in the tracker's node DB (2.7.x refuses
                 legacy DMs); the device step checks. ACK beeps need the ACK to come back on a shared
                 primary channel key. Beeps need buzzer_mode ALL_ENABLED or SYSTEM_ONLY. Any later
                 update via the web flasher or app replaces this build - re-run the script.
  License      : MIT. No warranty; you are flashing firmware you built yourself.
#>
[CmdletBinding()]
param(
    [string]$HomeHost   = "",                    # home node IP/host (prompted if blank)
    [string]$DeviceId   = "",                    # tracker node id, e.g. !54c96987 (blank = learn it from the device)
    [string]$RepoDir    = "C:\mt\fw",            # short path: PlatformIO + Windows long-path limits
    [string]$Tag        = "v2.7.26.54e0d8d",     # the verified tag; the tracker's own version is what matters
    [string]$Python     = "",                    # blank = private .venv next to this script; or a python.exe to use as-is
    [string]$Port       = "",                    # e.g. COM7 (auto-detected if blank)
    [string]$HomeNodeId = "",                    # e.g. !a1b2c3d4 (discovered from $HomeHost if blank)
    [string]$SingleText = $null,
    [string]$DoubleText = $null,
    [ValidateSet("", "text", "nothing", "gps")]
    [string]$TripleMode = "",
    [string]$TripleText = $null,
    [switch]$NoAckBeep,                          # don't beep when home ACKs
    [switch]$NoPositionOnDouble,                 # double tap = DM only (no position broadcast)
    [switch]$AlsoEnableDetectionSensor,          # also un-exclude the Detection Sensor module
    [string[]]$Steps = @("preflight", "home", "device", "source", "patch", "build", "flash", "test"),
    [switch]$Yes,                                # don't ask "run this step?"
    [switch]$LibraryOnly                         # internal: dot-source functions without running
)

$ErrorActionPreference = "Continue"
$script:Here      = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$script:StatePath = Join-Path $script:Here "homeping-state.json"
$script:HelperPath = Join-Path $script:Here "homeping_helper.py"
$script:Env       = "tracker-t1000-e"
$script:VariantDir = "variants/nrf52840/tracker-t1000-e"
$script:State     = @{}
$script:Uf2       = $null
$script:BackupDone = $false
$script:VerifiedTag = "v2.7.26.54e0d8d"

# ----------------------------------------------------------------------------------------------------
# Console helpers
# ----------------------------------------------------------------------------------------------------
function Write-Step([string]$t) { Write-Host ""; Write-Host ("==== " + $t + " ") -ForegroundColor Cyan }
function Write-Ok([string]$t)   { Write-Host ("  [ok] " + $t) -ForegroundColor Green }
function Write-Info([string]$t) { Write-Host ("  " + $t) }
function Write-Warn2([string]$t){ Write-Host ("  [!!] " + $t) -ForegroundColor Yellow }
function Write-Fail([string]$t) { Write-Host ("  [XX] " + $t) -ForegroundColor Red }

function Ask([string]$Prompt, [string]$Default = "") {
    if ($Default -ne "") { $r = Read-Host ("  " + $Prompt + " [" + $Default + "]") } else { $r = Read-Host ("  " + $Prompt) }
    if ($null -eq $r -or $r.Trim() -eq "") { return $Default }
    return $r.Trim()
}

function Confirm-Go([string]$Prompt, [bool]$DefaultYes = $true) {
    if ($Yes) { return $true }
    $hint = if ($DefaultYes) { "[Y/n]" } else { "[y/N]" }
    $r = Read-Host ("  " + $Prompt + " " + $hint)
    if ($null -eq $r -or $r.Trim() -eq "") { return $DefaultYes }
    return ($r.Trim().ToLower() -in @("y", "yes"))
}

function Pause-Enter([string]$Prompt) { [void](Read-Host ("  " + $Prompt + " (press Enter)")) }

# ----------------------------------------------------------------------------------------------------
# State (remembers answers between runs)
# ----------------------------------------------------------------------------------------------------
function Load-State {
    $h = @{}
    if (Test-Path $script:StatePath) {
        try {
            $o = Get-Content -Raw -LiteralPath $script:StatePath | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }
        } catch { Write-Warn2 "Could not read $($script:StatePath) - ignoring it." }
    }
    return $h
}
function Save-State {
    try { ($script:State | ConvertTo-Json) | Set-Content -LiteralPath $script:StatePath -Encoding UTF8 } catch {}
}
function Get-Setting([string]$Name, $ParamValue, $Default) {
    if ($null -ne $ParamValue -and "$ParamValue" -ne "") { return $ParamValue }
    if ($script:State.ContainsKey($Name) -and $null -ne $script:State[$Name] -and "$($script:State[$Name])" -ne "") { return $script:State[$Name] }
    return $Default
}

# ----------------------------------------------------------------------------------------------------
# Process helpers
# ----------------------------------------------------------------------------------------------------
function Quote-Arg([string]$a) {
    if ($a -match '[\s"]' -or $a -eq "") { return ('"' + ($a -replace '"', '\"') + '"') }
    return $a
}
function Invoke-Native {
    # Runs a native command with a timeout; returns ExitCode/StdOut/StdErr/TimedOut.
    param([string]$Exe, [string[]]$ArgList, [int]$TimeoutSec = 120, [string]$WorkDir = "")
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (($ArgList | ForEach-Object { Quote-Arg $_ }) -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if ($WorkDir -ne "") { $psi.WorkingDirectory = $WorkDir }
    try { $p = [System.Diagnostics.Process]::Start($psi) }
    catch { return [pscustomobject]@{ ExitCode = -1; StdOut = ""; StdErr = "$($_.Exception.Message)"; TimedOut = $false } }
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $done = $p.WaitForExit($TimeoutSec * 1000)
    if (-not $done) { try { $p.Kill() } catch {} }
    $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $outTask.Result; StdErr = $errTask.Result; TimedOut = (-not $done) }
}
function Invoke-Cli {
    # meshtastic CLI wrapper (short, timed calls)
    param([string[]]$CliArgs, [int]$TimeoutSec = 90)
    return Invoke-Native -Exe $Python -ArgList (@("-X", "utf8", "-m", "meshtastic") + $CliArgs) -TimeoutSec $TimeoutSec
}
function Invoke-Helper {
    # Runs the embedded python helper; returns the parsed @@JSON@@ object or $null.
    param([string[]]$HelperArgs, [int]$TimeoutSec = 120)
    Write-HelperFile
    $r = Invoke-Native -Exe $Python -ArgList (@("-X", "utf8", $script:HelperPath) + $HelperArgs) -TimeoutSec $TimeoutSec
    $line = $null
    foreach ($l in (($r.StdOut + "`n" + $r.StdErr) -split "`r?`n")) { if ($l -like "@@JSON@@*") { $line = $l } }
    if ($r.TimedOut) { Write-Fail "helper timed out after ${TimeoutSec}s" }
    if (-not $line) {
        $tail = (($r.StdErr -split "`r?`n") | Where-Object { $_ -ne "" } | Select-Object -Last 6) -join "`n  "
        if ($tail) { Write-Host ("  " + $tail) -ForegroundColor DarkGray }
        return $null
    }
    try { return ($line.Substring(8) | ConvertFrom-Json) } catch { return $null }
}

function Resolve-Python {
    # Blank -Python means: use (and if needed create) a private venv next to the script.
    if ($Python -ne "") { return $Python }
    $venv = Join-Path $script:Here ".venv"
    $py = Join-Path $venv "Scripts\python.exe"
    if (-not (Test-Path $py)) {
        Write-Host ("  creating a private Python venv in " + $venv + " (keeps PlatformIO + the meshtastic CLI off your system Python)...")
        $r = Invoke-Native -Exe "python" -ArgList @("-m", "venv", $venv) -TimeoutSec 300
        if ($r.ExitCode -ne 0 -or -not (Test-Path $py)) {
            Write-Host "  [!!] 'python -m venv' failed - falling back to the system 'python'." -ForegroundColor Yellow
            return "python"
        }
    }
    return $py
}

# ----------------------------------------------------------------------------------------------------
# Windows device helpers
# ----------------------------------------------------------------------------------------------------
function Get-ComPorts {
    $list = @()
    try {
        $ents = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\((COM\d+)\)' }
        foreach ($e in $ents) {
            if ($e.Name -match '\((COM\d+)\)') {
                $list += [pscustomobject]@{ Port = $Matches[1]; Name = $e.Name; Id = $e.PNPDeviceID }
            }
        }
    } catch {}
    return $list
}
function Show-ComPorts($ports) {
    if (-not $ports -or $ports.Count -eq 0) { Write-Info "(no COM ports)"; return }
    foreach ($p in $ports) { Write-Info ("  {0,-6} {1}" -f $p.Port, $p.Name) }
}
function Get-Uf2Drive {
    # Returns "E:" when the UF2 bootloader drive is mounted, else $null.
    try {
        $disks = Get-CimInstance Win32_LogicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 2 }
        foreach ($d in $disks) {
            $root = $d.DeviceID + "\"
            if (($d.VolumeName -like "T1000*") -or (Test-Path -LiteralPath (Join-Path $root "INFO_UF2.TXT"))) { return $d.DeviceID }
        }
    } catch {}
    return $null
}
function Wait-Until([scriptblock]$Test, [int]$TimeoutSec, [string]$What) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    Write-Host ("  waiting for " + $What + " ") -NoNewline
    while ((Get-Date) -lt $deadline) {
        $v = & $Test
        if ($v) { Write-Host ""; return $v }
        Write-Host "." -NoNewline
        Start-Sleep -Seconds 1
    }
    Write-Host ""
    return $null
}

# ----------------------------------------------------------------------------------------------------
# File / patch helpers
# ----------------------------------------------------------------------------------------------------
function Write-Utf8NoBom([string]$Path, [string]$Text) {
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
function Get-Lines([string]$Path) {
    $raw = [System.IO.File]::ReadAllText($Path)
    $nl = if ($raw -match "`r`n") { "`r`n" } else { "`n" }
    return @{ Lines = ($raw -split "`r?`n"); Nl = $nl }
}
function Assert-NotPatched([string]$Path, [string[]]$NewLines) {
    # Each snippet carries a unique "// ... HOMEPING ..." comment line; refuse if that exact line is already in the file.
    $marker = $NewLines | Where-Object { $_.Trim().StartsWith("//") -and $_ -match "HOMEPING" } | Select-Object -First 1
    if ($marker -and ([System.IO.File]::ReadAllText($Path).Contains($marker.Trim()))) {
        throw ($Path + " already contains this HOMEPING snippet - refusing to patch twice (git checkout -- <file> to reset).")
    }
}
function Find-OneLine([string[]]$Lines, [string]$Regex, [string]$Path) {
    $hits = @()
    for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match $Regex) { $hits += $i } }
    if ($hits.Count -ne 1) { throw ("Anchor /" + $Regex + "/ found " + $hits.Count + " times in " + $Path + " (expected exactly 1). Source differs from what this script was verified against - not patching.") }
    return $hits[0]
}
function Edit-InsertAfterLine([string]$Path, [string]$AnchorRegex, [string[]]$NewLines) {
    Assert-NotPatched $Path $NewLines
    $f = Get-Lines $Path
    $i = Find-OneLine $f.Lines $AnchorRegex $Path
    $out = @()
    $out += $f.Lines[0..$i]
    $out += $NewLines
    if ($i + 1 -le $f.Lines.Count - 1) { $out += $f.Lines[($i + 1)..($f.Lines.Count - 1)] }
    Write-Utf8NoBom $Path ($out -join $f.Nl)
}
function Edit-InsertAfterLastInclude([string]$Path, [string[]]$NewLines) {
    # Inserts after the last #include of the file's leading include block (ends at the first line that
    # starts with a letter - a definition). Survives includes being added/reordered upstream.
    Assert-NotPatched $Path $NewLines
    $f = Get-Lines $Path
    $last = -1
    for ($i = 0; $i -lt $f.Lines.Count; $i++) {
        $l = $f.Lines[$i]
        if ($l -match '^#include\b') { $last = $i; continue }
        if ($l -match '^[A-Za-z]') { break }
    }
    if ($last -lt 0) { throw ("No #include block found in " + $Path + " - not patching.") }
    $out = @()
    $out += $f.Lines[0..$last]
    $out += $NewLines
    if ($last + 1 -le $f.Lines.Count - 1) { $out += $f.Lines[($last + 1)..($f.Lines.Count - 1)] }
    Write-Utf8NoBom $Path ($out -join $f.Nl)
}
function Edit-ReplaceLine([string]$Path, [string]$AnchorRegex, [string[]]$NewLines) {
    Assert-NotPatched $Path $NewLines
    $f = Get-Lines $Path
    $i = Find-OneLine $f.Lines $AnchorRegex $Path
    $out = @()
    if ($i -gt 0) { $out += $f.Lines[0..($i - 1)] }
    $out += $NewLines
    if ($i + 1 -le $f.Lines.Count - 1) { $out += $f.Lines[($i + 1)..($f.Lines.Count - 1)] }
    Write-Utf8NoBom $Path ($out -join $f.Nl)
}
function Edit-RemoveLine([string]$Path, [string]$AnchorRegex) {
    $f = Get-Lines $Path
    $i = Find-OneLine $f.Lines $AnchorRegex $Path
    $out = @()
    if ($i -gt 0) { $out += $f.Lines[0..($i - 1)] }
    if ($i + 1 -le $f.Lines.Count - 1) { $out += $f.Lines[($i + 1)..($f.Lines.Count - 1)] }
    Write-Utf8NoBom $Path ($out -join $f.Nl)
}
function ConvertTo-CString([string]$s) {
    $t = $s -replace "[`r`n]", " "
    $t = $t -replace '\\', '\\'      # one backslash -> two (regex replacement strings don't unescape)
    $t = $t -replace '"', '\"'
    return ('"' + $t + '"')
}
function Convert-NodeIdToHex([string]$id) {
    $t = $id.Trim()
    if ($t -match '^!?([0-9a-fA-F]{8})$') { return ("0x" + $Matches[1].ToLower() + "u") }
    throw ("'" + $id + "' is not a node id like !a1b2c3d4")
}
function Split-Snippet([string]$s) { return ($s -split "`r?`n") }

# ----------------------------------------------------------------------------------------------------
# Embedded files: python helper + C++ patch snippets
# ----------------------------------------------------------------------------------------------------
$script:HelperSource = @'
# homeping_helper.py - generated by T1000E-HomePing.ps1
import sys, json, time

def out(d):
    print("@@JSON@@" + json.dumps(d), flush=True)

def fw_of(iface):
    try:
        return iface.metadata.firmware_version
    except Exception:
        return None

cmd = sys.argv[1]

if cmd == "home":
    import meshtastic.tcp_interface as tcp
    iface = tcp.TCPInterface(sys.argv[2])
    try:
        me = iface.getMyNodeInfo() or {}
        user = me.get("user", {})
        out({"ok": True, "id": user.get("id"), "num": me.get("num"), "longName": user.get("longName"),
             "shortName": user.get("shortName"), "fw": fw_of(iface)})
    finally:
        iface.close()

elif cmd == "device":
    import meshtastic.serial_interface as ser
    iface = ser.SerialInterface(sys.argv[2])
    try:
        me = iface.getMyNodeInfo() or {}
        user = me.get("user", {})
        home = sys.argv[3] if len(sys.argv) > 3 else ""
        n = iface.nodes.get(home) if home else None
        gps = buzzer = None
        try:
            gps = iface.localNode.localConfig.position.gps_mode
            buzzer = iface.localNode.localConfig.device.buzzer_mode
        except Exception:
            pass
        hu = (n or {}).get("user") or {}
        out({"ok": True, "id": user.get("id"), "longName": user.get("longName"), "fw": fw_of(iface),
             "gpsMode": gps, "buzzerMode": buzzer, "homeKnown": n is not None,
             "homeHasKey": bool(hu.get("publicKey")), "homeName": hu.get("longName")})
    finally:
        iface.close()

elif cmd == "listen":
    from pubsub import pub
    import meshtastic.tcp_interface as tcp
    want = sys.argv[3]
    timeout = float(sys.argv[4])
    got = []
    def on_text(packet, interface):
        try:
            if packet.get("fromId") == want:
                txt = (packet.get("decoded") or {}).get("text", "")
                got.append(txt)
                print("   <- from %s: %r" % (want, txt), flush=True)
        except Exception:
            pass
    pub.subscribe(on_text, "meshtastic.receive.text")
    iface = tcp.TCPInterface(sys.argv[2])
    t0 = time.time()
    try:
        while time.time() - t0 < timeout and not got:
            time.sleep(0.5)
    finally:
        iface.close()
    out({"ok": True, "received": got})

else:
    out({"ok": False, "error": "unknown command"})
'@

function Write-HelperFile { Write-Utf8NoBom $script:HelperPath $script:HelperSource }   # always refresh (cheap)

# --- SystemCommandsModule.cpp: helper block, inserted after the last stock #include ---
$script:SnipSysIncludes = @'
// ---- HOMEPING (custom, generated by T1000E-HomePing.ps1) ----
#if __has_include("homeping_config.h")
#include "homeping_config.h"
#endif
#ifdef HOMEPING_NODE
#include "Router.h"
#include "buzz/buzz.h"
#include <cstring>
extern void homePingRemember(uint32_t id);
static bool homePingBuzzerOk()
{
    return !(config.device.buzzer_mode == meshtastic_Config_DeviceConfig_BuzzerMode_DISABLED ||
             config.device.buzzer_mode == meshtastic_Config_DeviceConfig_BuzzerMode_NOTIFICATIONS_ONLY ||
             config.device.buzzer_mode == meshtastic_Config_DeviceConfig_BuzzerMode_DIRECT_MSG_ONLY);
}
static bool homePingSend(const char *txt)
{
    if (!txt || !*txt)
        return false;
    meshtastic_MeshPacket *p = router->allocForSending();
    p->to = (NodeNum)HOMEPING_NODE;
    p->want_ack = true;
    p->decoded.portnum = meshtastic_PortNum_TEXT_MESSAGE_APP;
    size_t n = strlen(txt);
    if (n > sizeof(p->decoded.payload.bytes))
        n = sizeof(p->decoded.payload.bytes);
    p->decoded.payload.size = n;
    memcpy(p->decoded.payload.bytes, txt, n);
    homePingRemember(p->id);
    LOG_INFO("HomePing: DM to 0x%08x id=0x%08x '%s'", (unsigned)p->to, (unsigned)p->id, txt);
    service->sendToMesh(p, RX_SRC_LOCAL, true);
    return true;
}
#endif
// ---- /HOMEPING ----
'@

# --- SystemCommandsModule.cpp: triple press (inserted right after "case INPUT_BROKER_GPS_TOGGLE:") ---
$script:SnipSysTriple = @'
#if defined(HOMEPING_NODE) && !HOMEPING_GPS_TOGGLE
        // HOMEPING: triple tap repurposed; stock GPS toggle disabled so tracking can't be switched off by accident
        if (homePingSend(HOMEPING_TEXT_TRIPLE) && homePingBuzzerOk())
            playComboTune();
        return true;
#endif
'@

# --- SystemCommandsModule.cpp: single + double press (replaces the "case INPUT_BROKER_SEND_PING:" line) ---
$script:SnipSysPress = @'
#ifdef HOMEPING_NODE
    case INPUT_BROKER_USER_PRESS:
        // HOMEPING: single tap -> DM home. Return false so BuzzerFeedbackThread still plays the stock beep.
        homePingSend(HOMEPING_TEXT_SINGLE);
        return false;
#endif
    case INPUT_BROKER_SEND_PING:
#ifdef HOMEPING_NODE
        // HOMEPING: double tap -> DM home (stock position broadcast follows unless disabled)
        if (homePingSend(HOMEPING_TEXT_DOUBLE) && homePingBuzzerOk())
            playComboTune();
#if !HOMEPING_DOUBLE_SENDS_POSITION
        return true;
#endif
#endif
'@

# --- RoutingModule.cpp: globals (inserted after #include "main.h") ---
$script:SnipRoutingIncludes = @'
// ---- HOMEPING (custom, generated by T1000E-HomePing.ps1) ----
#if __has_include("homeping_config.h")
#include "homeping_config.h"
#endif
#ifdef HOMEPING_NODE
#include "buzz/buzz.h"
// Remember the last few button-message ids so quick repeated taps each get their own ACK/NAK beep.
#define HOMEPING_TRACK 4
static uint32_t homePingIds[HOMEPING_TRACK] = {0, 0, 0, 0};
void homePingRemember(uint32_t id)
{
    static uint8_t next = 0;
    homePingIds[next] = id;
    next = (uint8_t)((next + 1) % HOMEPING_TRACK);
}
static bool homePingForget(uint32_t id)
{
    if (id == 0)
        return false;
    for (uint8_t i = 0; i < HOMEPING_TRACK; i++) {
        if (homePingIds[i] == id) {
            homePingIds[i] = 0;
            return true;
        }
    }
    return false;
}
#endif
// ---- /HOMEPING ----
'@

# --- RoutingModule.cpp: ACK/NAK feedback (inserted after printPacket("Routing sniffing", &mp);) ---
$script:SnipRoutingAck = @'
#ifdef HOMEPING_NODE
    // HOMEPING: audible ACK / NAK for recent button messages
    if (HOMEPING_ACK_BEEP && r != NULL && mp.which_payload_variant == meshtastic_MeshPacket_decoded_tag &&
        isToUs(&mp) && r->which_variant == meshtastic_Routing_error_reason_tag &&
        config.device.buzzer_mode != meshtastic_Config_DeviceConfig_BuzzerMode_DISABLED) {
        if (r->error_reason == meshtastic_Routing_Error_NONE) {
            if (mp.from == (NodeNum)HOMEPING_NODE && homePingForget(mp.decoded.request_id)) {
                LOG_INFO("HomePing: ACK from home for id=0x%08x", (unsigned)mp.decoded.request_id);
                playBeep();
                playBeep();
            }
        } else if (homePingForget(mp.decoded.request_id)) {
            LOG_WARN("HomePing: NAK %d for id=0x%08x", (int)r->error_reason, (unsigned)mp.decoded.request_id);
            playBoop();
        }
    }
#endif
'@

# ----------------------------------------------------------------------------------------------------
# Steps
# ----------------------------------------------------------------------------------------------------
function Step-Preflight {
    Write-Step "preflight"
    Write-Info ("PowerShell " + $PSVersionTable.PSVersion.ToString())

    $r = Invoke-Native -Exe $Python -ArgList @("--version") -TimeoutSec 20
    if ($r.ExitCode -ne 0) { Write-Fail "'$Python' not found. Install Python 3 (python.org) or pass -Python <path>."; return $false }
    Write-Ok (($r.StdOut + $r.StdErr).Trim() + "  (" + $Python + ")")

    $r = Invoke-Native -Exe "git" -ArgList @("--version") -TimeoutSec 20
    if ($r.ExitCode -ne 0) { Write-Fail "git not found. Install Git for Windows (git-scm.com) and re-run."; return $false }
    Write-Ok $r.StdOut.Trim()
    [void](Invoke-Native -Exe "git" -ArgList @("config", "--global", "core.longpaths", "true") -TimeoutSec 20)
    Write-Ok "git core.longpaths=true (the firmware tree has deep paths)"

    $r = Invoke-Cli -CliArgs @("--version") -TimeoutSec 60
    if ($r.ExitCode -ne 0) {
        Write-Warn2 "meshtastic CLI not found for this python - installing"
        $i = Invoke-Native -Exe $Python -ArgList @("-m", "pip", "install", "-U", "meshtastic") -TimeoutSec 600
        if ($i.ExitCode -ne 0) { Write-Fail ("pip install meshtastic failed:`n" + $i.StdErr); return $false }
        $r = Invoke-Cli -CliArgs @("--version") -TimeoutSec 60
    }
    Write-Ok ("meshtastic CLI " + ($r.StdOut + $r.StdErr).Trim())

    $r = Invoke-Native -Exe $Python -ArgList @("-m", "platformio", "--version") -TimeoutSec 60
    if ($r.ExitCode -ne 0) {
        Write-Info "PlatformIO not installed for this python."
        if (-not (Confirm-Go "Install it now (python -m pip install -U platformio)?")) { return $false }
        $i = Invoke-Native -Exe $Python -ArgList @("-m", "pip", "install", "-U", "platformio") -TimeoutSec 900
        if ($i.ExitCode -ne 0) { Write-Fail ("pip install platformio failed:`n" + $i.StdErr); return $false }
        $r = Invoke-Native -Exe $Python -ArgList @("-m", "platformio", "--version") -TimeoutSec 60
    }
    Write-Ok ($r.StdOut.Trim())

    Write-Info "Tips: Windows Defender real-time scanning makes the first build much slower - an exclusion for"
    Write-Info ("      " + $RepoDir + " and %USERPROFILE%\.platformio helps. Close the Meshtastic web flasher / serial")
    Write-Info "      monitors before the device steps so the COM port is free."
    return $true
}

function Step-Home {
    Write-Step "home node"
    $hostName = Get-Setting "HomeHost" $HomeHost ""
    $hostName = Ask "Home node IP/host (the node you --host today)" $hostName
    if ($hostName -eq "") { Write-Fail "Need a home node address."; return $false }
    $script:State["HomeHost"] = $hostName
    Save-State

    $known = Get-Setting "HomeNodeId" $HomeNodeId ""
    if ($known -ne "" -and -not (Confirm-Go ("Use remembered home node id " + $known + "?"))) { $known = "" }

    if ($known -eq "") {
        Write-Info ("Asking " + $hostName + " for its node id (TCP 4403)...")
        $h = Invoke-Helper -HelperArgs @("home", $hostName) -TimeoutSec 90
        if ($h -and $h.id) {
            Write-Ok ("home is " + $h.id + "  (" + $h.longName + " / " + $h.shortName + ", fw " + $h.fw + ")")
            $known = $h.id
        } else {
            Write-Warn2 "Couldn't reach it (another client holding the TCP connection? wrong IP?)."
            $known = Ask "Type the home node id by hand (e.g. !a1b2c3d4), or blank to abort"
            if ($known -eq "") { return $false }
        }
    }
    try { [void](Convert-NodeIdToHex $known) } catch { Write-Fail $_.Exception.Message; return $false }
    if (-not $known.StartsWith("!")) { $known = "!" + $known }
    $script:State["HomeNodeId"] = $known.ToLower()
    Save-State
    Write-Ok ("DM target = " + $script:State["HomeNodeId"])
    return $true
}

function Get-HomeId {
    $h = Get-Setting "HomeNodeId" $HomeNodeId ""
    if ($h -and -not $h.StartsWith("!")) { $h = "!" + $h }
    $h = $h.ToLower()
    if ($h -and $script:State["HomeNodeId"] -ne $h) { $script:State["HomeNodeId"] = $h; Save-State }   # remember a -HomeNodeId given on the command line
    return $h
}
function Find-DevicePort {
    $p = Get-Setting "Port" $Port ""
    $ports = Get-ComPorts
    if ($p -ne "" -and ($ports | Where-Object { $_.Port -eq $p })) {
        if (Confirm-Go ("Use " + $p + " for the tracker?")) { return $p }
    }
    Write-Info "Let's find the tracker's COM port. Make sure the tracker is ON (tap the button: rising melody)."
    Write-Info "Close anything else that might hold the port (web flasher, serial monitor, another CLI)."
    if (Confirm-Go "Is the tracker's USB (magnetic pogo cable) currently UNPLUGGED from the PC?") {
        $before = Get-ComPorts
        Pause-Enter "Plug the tracker in now, wait for the Windows chime"
        Start-Sleep -Seconds 4
        $after = Get-ComPorts
        $new = @($after | Where-Object { $n = $_.Port; -not ($before | Where-Object { $_.Port -eq $n }) })
        if ($new.Count -eq 1) { Write-Ok ("new port: " + $new[0].Port + "  " + $new[0].Name); return $new[0].Port }
        if ($new.Count -eq 0) { Write-Warn2 "No new COM port appeared. Charge-only cable? Tracker off? Driver still installing?" }
        $ports = $after
    }
    Write-Info "COM ports right now:"
    Show-ComPorts $ports
    $p = Ask "Which port is the tracker? (e.g. COM7, blank to abort)"
    if ($p -eq "") { return $null }
    return $p.ToUpper()
}

function Verify-Device([string]$p, [bool]$Quiet = $false) {
    $homeId = Get-HomeId
    $d = Invoke-Helper -HelperArgs @("device", $p, "$homeId") -TimeoutSec 150
    if (-not $d -or -not $d.id) { Write-Fail ("No answer from " + $p + " (port busy? tracker asleep/off? wrong port?)"); return $null }
    $gps = switch ("$($d.gpsMode)") { "1" { "ENABLED" } "0" { "DISABLED" } "2" { "NOT_PRESENT" } default { "?" } }
    $bz  = switch ("$($d.buzzerMode)") { "0" { "ALL_ENABLED" } "1" { "DISABLED" } "2" { "NOTIFICATIONS_ONLY" } "3" { "SYSTEM_ONLY" } "4" { "DIRECT_MSG_ONLY" } default { "?" } }
    Write-Ok ("tracker " + $d.id + " (" + $d.longName + ")  fw " + $d.fw + "  gps=" + $gps + "  buzzer=" + $bz)
    $expected = Get-Setting "DeviceId" $DeviceId ""
    if ($expected -and ($d.id.ToLower() -ne $expected.ToLower())) {
        Write-Warn2 ("This is NOT " + $expected + ". Wrong device?")
        if (-not (Confirm-Go "Continue with this device anyway?" $false)) { return $null }
    }
    $script:State["DeviceId"] = $d.id.ToLower()
    Save-State
    if ($gps -eq "DISABLED") { Write-Warn2 "GPS is DISABLED on the tracker (triple-press or config). Enable it in the app if you want positions." }
    if ($bz -in @("DISABLED", "NOTIFICATIONS_ONLY", "DIRECT_MSG_ONLY")) { Write-Warn2 ("buzzer_mode=" + $bz + " means no press/ACK beeps. ALL_ENABLED or SYSTEM_ONLY gives feedback.") }
    if ($homeId) {
        if ($d.homeHasKey) { Write-Ok ("tracker knows home " + $homeId + " (" + $d.homeName + ") incl. public key - DMs will encrypt fine") }
        elseif ($d.homeKnown) { Write-Warn2 ("tracker knows " + $homeId + " but has NO public key for it -> DMs from the tracker will fail (PKI required on 2.7.x).") }
        else { Write-Warn2 ("tracker has never heard " + $homeId + " -> DMs from the tracker will fail until it does.") }
        if (-not $d.homeHasKey) {
            Write-Info "Fix: have home send the tracker a DM / make sure both are on the same primary channel, wait a minute, re-run this step."
            if (-not (Confirm-Go "Continue anyway?" $false)) { return $null }
        }
    }
    return $d
}

function Backup-Config([string]$p) {
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $file = Join-Path $script:Here ("homeping-backup-" + $stamp + ".yaml")
    Write-Info "Backing up tracker config..."
    $r = Invoke-Cli -CliArgs @("--port", $p, "--export-config", $file) -TimeoutSec 150
    if (-not (Test-Path $file) -and $r.StdOut -match "(?m)^\s*(config|channels|channelUrl|owner):") {
        Write-Utf8NoBom $file $r.StdOut      # older CLIs print the YAML to stdout instead of writing the file
    }
    if ((Test-Path $file) -and (Get-Item $file).Length -gt 100) { Write-Ok ("config backup: " + $file); $script:BackupDone = $true; return $true }
    Write-Warn2 ("Backup did not produce a file. CLI said: " + (($r.StdOut + $r.StdErr) -split "`r?`n" | Select-Object -Last 3) -join " | ")
    return (Confirm-Go "Continue without a config backup?" $false)
}

function Step-Device {
    Write-Step "tracker (USB)"
    $p = Find-DevicePort
    if (-not $p) { return $false }
    $script:State["Port"] = $p
    Save-State
    $d = Verify-Device $p
    if (-not $d) { return $false }
    return (Backup-Config $p)
}

function Step-Source {
    Write-Step ("firmware source @ " + $Tag)
    $want = ($Tag -replace '^v?\d+\.\d+\.\d+\.', '')      # hash part of the tag
    if (Test-Path (Join-Path $RepoDir ".git")) {
        $r = Invoke-Native -Exe "git" -ArgList @("rev-parse", "--short=7", "HEAD") -TimeoutSec 30 -WorkDir $RepoDir
        $have = $r.StdOut.Trim()
        if ($have -eq $want) {
            Write-Ok ("already cloned at " + $have + " in " + $RepoDir)
            return $true
        }
        Write-Warn2 ($RepoDir + " exists but is at " + $have + ", not " + $want + ".")
        if (-not (Confirm-Go "Delete it and re-clone?" $false)) { return $false }
        Remove-Item -LiteralPath $RepoDir -Recurse -Force
    } elseif (Test-Path $RepoDir) {
        Write-Fail ($RepoDir + " exists and is not a git checkout. Move it or pass -RepoDir.")
        return $false
    }
    $parent = Split-Path $RepoDir -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
    Write-Info "Cloning (shallow, with submodules) - a minute or two..."
    & git clone -c core.autocrlf=false -c core.longpaths=true --depth 1 --branch $Tag --recurse-submodules --shallow-submodules https://github.com/meshtastic/firmware.git $RepoDir
    if ($LASTEXITCODE -ne 0) { Write-Fail "git clone failed"; return $false }
    $r = Invoke-Native -Exe "git" -ArgList @("rev-parse", "--short=7", "HEAD") -TimeoutSec 30 -WorkDir $RepoDir
    if ($r.StdOut.Trim() -ne $want) { Write-Fail ("checkout is " + $r.StdOut.Trim() + ", expected " + $want); return $false }
    Write-Ok ("cloned " + $Tag)
    return $true
}

function Step-Patch {
    Write-Step "patch"
    if (-not (Test-Path (Join-Path $RepoDir ".git"))) { Write-Fail "No source tree - run the 'source' step first."; return $false }
    $homeId = Get-HomeId
    if (-not $homeId) { Write-Fail "No home node id - run the 'home' step first (or pass -HomeNodeId)."; return $false }

    # --- texts ---
    $single = Get-Setting "SingleText" $SingleText "ok"
    $double = Get-Setting "DoubleText" $DoubleText "Come get me"
    $tmode  = Get-Setting "TripleMode" $TripleMode "text"
    $triple = Get-Setting "TripleText" $TripleText "I need some help!"
    Write-Info "Texts (ASCII is safest; blank = that press sends nothing):"
    $single = Ask "  single tap sends" $single
    $double = Ask "  double tap sends" $double
    Write-Info "  triple tap: text = send a third message | nothing = disabled (protects GPS) | gps = stock GPS on/off toggle"
    do { $tmode = (Ask "  triple tap mode (text/nothing/gps)" $tmode).ToLower() } while ($tmode -notin @("text", "nothing", "gps"))
    if ($tmode -eq "text") { $triple = Ask "  triple tap sends" $triple } else { $triple = "" }
    $ackBeep = if ($NoAckBeep) { 0 } else { 1 }
    $posOnDouble = if ($NoPositionOnDouble) { 0 } else { 1 }
    $gpsToggle = if ($tmode -eq "gps") { 1 } else { 0 }
    foreach ($t in @($single, $double, $triple)) {
        if ([System.Text.Encoding]::UTF8.GetByteCount($t) -gt 200) { Write-Fail "Keep each text under 200 bytes."; return $false }
    }
    $script:State["SingleText"] = $single; $script:State["DoubleText"] = $double
    $script:State["TripleMode"] = $tmode;  $script:State["TripleText"] = $triple
    Save-State

    Write-Info ""
    Write-Info ("  DM target   : " + $homeId)
    Write-Info ("  tap         : " + $(if ($single) { "'" + $single + "'" } else { "(nothing)" }))
    Write-Info ("  double tap  : " + $(if ($double) { "'" + $double + "'" } else { "(nothing)" }) + $(if ($posOnDouble) { " + position broadcast" } else { "" }))
    Write-Info ("  triple tap  : " + $(if ($tmode -eq "text") { "'" + $triple + "'" } elseif ($tmode -eq "gps") { "stock GPS toggle" } else { "disabled" }))
    Write-Info ("  ACK beeps   : " + $(if ($ackBeep) { "yes" } else { "no" }))
    Write-Info ("  detection sensor module: " + $(if ($AlsoEnableDetectionSensor) { "re-enabled" } else { "left excluded (stock)" }))
    if (-not (Confirm-Go "Write this config and patch the source?")) { return $false }

    $sys  = Join-Path $RepoDir "src/modules/SystemCommandsModule.cpp"
    $rout = Join-Path $RepoDir "src/modules/RoutingModule.cpp"
    $pini = Join-Path $RepoDir ($script:VariantDir + "/platformio.ini")
    $hdr  = Join-Path $RepoDir ($script:VariantDir + "/homeping_config.h")

    # start from pristine files so re-runs are idempotent
    $r = Invoke-Native -Exe "git" -ArgList @("checkout", "--", "src/modules/SystemCommandsModule.cpp", "src/modules/RoutingModule.cpp", ($script:VariantDir + "/platformio.ini")) -TimeoutSec 60 -WorkDir $RepoDir
    if ($r.ExitCode -ne 0) { Write-Fail ("git checkout failed: " + $r.StdErr); return $false }

    try {
        $h = @(
            "// Generated by T1000E-HomePing.ps1 - re-run the script instead of editing by hand",
            "#pragma once",
            ("#define HOMEPING_NODE " + (Convert-NodeIdToHex $homeId)),
            ("#define HOMEPING_TEXT_SINGLE " + (ConvertTo-CString $single)),
            ("#define HOMEPING_TEXT_DOUBLE " + (ConvertTo-CString $double)),
            ("#define HOMEPING_TEXT_TRIPLE " + (ConvertTo-CString $triple)),
            ("#define HOMEPING_GPS_TOGGLE " + $gpsToggle + "  // 1 = keep stock triple-tap GPS on/off"),
            ("#define HOMEPING_DOUBLE_SENDS_POSITION " + $posOnDouble),
            ("#define HOMEPING_ACK_BEEP " + $ackBeep),
            ""
        )
        Write-Utf8NoBom $hdr ($h -join "`n")
        Write-Ok ("wrote " + $hdr)

        Edit-InsertAfterLastInclude $sys (Split-Snippet $script:SnipSysIncludes)
        Edit-InsertAfterLine $sys '^\s*case INPUT_BROKER_GPS_TOGGLE:\s*$'                 (Split-Snippet $script:SnipSysTriple)
        Edit-ReplaceLine     $sys '^\s*case INPUT_BROKER_SEND_PING:\s*$'                  (Split-Snippet $script:SnipSysPress)
        Write-Ok "patched src/modules/SystemCommandsModule.cpp (button -> DM)"

        Edit-InsertAfterLastInclude $rout (Split-Snippet $script:SnipRoutingIncludes)
        Edit-InsertAfterLine $rout '^\s*printPacket\("Routing sniffing", &mp\);\s*$'      (Split-Snippet $script:SnipRoutingAck)
        Write-Ok "patched src/modules/RoutingModule.cpp (ACK/NAK beeps)"

        if ($AlsoEnableDetectionSensor) {
            Edit-RemoveLine $pini '^\s*-DMESHTASTIC_EXCLUDE_DETECTIONSENSOR=1\s*$'
            Write-Ok "removed -DMESHTASTIC_EXCLUDE_DETECTIONSENSOR=1 from the variant"
        }
    } catch {
        Write-Fail $_.Exception.Message
        return $false
    }
    $r = Invoke-Native -Exe "git" -ArgList @("diff", "--stat") -TimeoutSec 30 -WorkDir $RepoDir
    Write-Host $r.StdOut -ForegroundColor DarkGray
    return $true
}

function Step-Build {
    Write-Step ("build " + $script:Env)
    if (-not (Test-Path (Join-Path $RepoDir ($script:VariantDir + "/homeping_config.h")))) { Write-Fail "homeping_config.h missing - run the 'patch' step first."; return $false }
    Write-Info "First build downloads the ARM toolchain + framework (~1 GB) and takes 5-20 min. Later builds are ~1-3 min."
    if (-not (Confirm-Go "Build now?")) { return $false }
    Push-Location $RepoDir
    try {
        & $Python -m platformio run -e $script:Env
        $code = $LASTEXITCODE
    } finally { Pop-Location }
    if ($code -ne 0) { Write-Fail "Build failed (see output above). Nothing was flashed."; return $false }
    $dir = Join-Path $RepoDir (".pio/build/" + $script:Env)
    $uf2 = Get-ChildItem -LiteralPath $dir -Filter "*.uf2" -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch "factory" } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $uf2) { Write-Fail ("Build said OK but no .uf2 in " + $dir); return $false }
    $keep = Join-Path $script:Here ("homeping-" + $Tag + ".uf2")
    Copy-Item -LiteralPath $uf2.FullName -Destination $keep -Force
    $script:Uf2 = $keep
    $script:State["Uf2"] = $keep
    Save-State
    Write-Ok ("UF2: " + $keep + "  (" + [math]::Round($uf2.Length / 1KB) + " KB)")
    return $true
}

function Step-Flash {
    Write-Step "flash"
    $uf2 = $script:Uf2
    if (-not $uf2) { $uf2 = Get-Setting "Uf2" $null "" }
    if (-not $uf2 -or -not (Test-Path $uf2)) { Write-Fail "No UF2 - run the 'build' step first."; return $false }
    Write-Info ("firmware: " + $uf2)

    $p = $script:State["Port"]
    if (-not $p -or -not (Get-ComPorts | Where-Object { $_.Port -eq $p })) {
        $p = Find-DevicePort
        if (-not $p) { return $false }
        $script:State["Port"] = $p; Save-State
    }
    if (-not $script:BackupDone) { if (-not (Backup-Config $p)) { return $false } }

    Write-Warn2 "Do not unplug or press the button while the drive is mounted. Flashing keeps your config, keys and node DB."
    if (-not (Confirm-Go ("Reboot " + $p + " into DFU and flash now?"))) { return $false }

    $before = Get-ComPorts
    Write-Info "Sending --enter-dfu..."
    $r = Invoke-Cli -CliArgs @("--port", $p, "--enter-dfu") -TimeoutSec 60
    $drive = Wait-Until { Get-Uf2Drive } 45 "the T1000-E drive"
    if (-not $drive) {
        Write-Warn2 "Drive didn't appear. Manual DFU: unplug the cable, hold the button, and connect the cable twice"
        Write-Warn2 "in quick succession while holding; the green LED goes solid and the drive appears."
        $drive = Wait-Until { Get-Uf2Drive } 180 "the T1000-E drive (manual DFU)"
        if (-not $drive) { Write-Fail "Still no drive. Tracker is probably still running normally - nothing changed."; return $false }
    }
    Write-Ok ("DFU drive at " + $drive)
    $during = Get-ComPorts

    # The bootloader writes each UF2 block as it lands and only reboots after the last one, so a stalled
    # copy leaves the drive mounted (retry), never a half-flashed running device.
    $written = $false
    for ($attempt = 1; $attempt -le 3 -and -not $written; $attempt++) {
        Write-Info ("Copying UF2, attempt " + $attempt + " (the device reboots itself when the copy completes; a 'device not ready' error at the very end is normal)...")
        try {
            if ($attempt -eq 1) { Copy-Item -LiteralPath $uf2 -Destination ($drive + "\") -ErrorAction Stop }
            else { & cmd.exe /c copy /B /Y $uf2 ($drive + "\") | Out-Null }
        } catch { Write-Info ("  copy ended with: " + $_.Exception.Message) }
        $gone = Wait-Until { if (Get-Uf2Drive) { $null } else { $true } } 45 "the drive to disappear (= firmware written)"
        if ($gone) { $written = $true; break }
        Write-Warn2 "Drive is still mounted, so the write didn't finish (Defender/indexing can stall it). Retrying..."
        $drive = Get-Uf2Drive
        if (-not $drive) { break }
    }
    if (-not $written) {
        Write-Fail ("Couldn't complete the copy. The bootloader is intact: drag " + $uf2 + " onto the drive in Explorer, or unplug/replug and re-run -Steps flash.")
        return $false
    }
    Write-Ok "written; tracker is rebooting"
    $newPort = Wait-Until {
        $now = Get-ComPorts
        $orig = $now | Where-Object { $_.Port -eq $p }
        if ($orig) { $p } else {
            $fresh = @($now | Where-Object { $n = $_.Port; -not ($during | Where-Object { $_.Port -eq $n }) })
            if ($fresh.Count -eq 1) { $fresh[0].Port } else { $null }
        }
    } 90 "the tracker's COM port"
    if (-not $newPort) {
        Write-Warn2 "No COM port came back yet. If the tracker plays its startup melody it's fine - just re-run with -Steps device,test."
        return $true
    }
    $script:State["Port"] = $newPort; Save-State
    Start-Sleep -Seconds 8
    Write-Info "Checking the tracker after reboot..."
    $d = Verify-Device $newPort
    if ($d) { Write-Ok ("flashed. (Version string stays " + $d.fw + " - custom builds don't change it; the test step proves the patch.)") }
    return $true
}

function Step-Test {
    Write-Step "test"
    $homeId = Get-HomeId
    $hostName = Get-Setting "HomeHost" $HomeHost ""
    $dev = Get-Setting "DeviceId" $DeviceId ""
    if (-not $dev) { $dev = Ask "tracker node id (e.g. !54c96987)" }
    if (-not $dev -or -not $hostName) { Write-Fail "Need the tracker id and the home host (run the home + device steps)."; return $false }
    if (-not $dev.StartsWith("!")) { $dev = "!" + $dev }
    Write-Info "Button map now:"
    Write-Info ("  tap          -> '" + $script:State["SingleText"] + "'   (1 beep = sent, 2 beeps = home ACKed, low boop = failed)")
    Write-Info ("  double tap   -> '" + $script:State["DoubleText"] + "'   + position broadcast (combo tune = sent)")
    Write-Info ("  triple tap   -> " + $(if ($script:State["TripleMode"] -eq "text") { "'" + $script:State["TripleText"] + "'" } elseif ($script:State["TripleMode"] -eq "gps") { "stock GPS toggle" } else { "nothing" }))
    Write-Info "  hold ~4 s    -> power off (unchanged).  Keep taps short: holding >0.5 s counts as a long press, not a tap."
    Write-Info "You can unplug the tracker from USB now if you like; the tests go over the mesh via the home node."
    while ($true) {
        Write-Info ""
        Write-Info "  1) listen on home for 90 s while you TAP the tracker button"
        Write-Info "  2) send a test DM from home to the tracker (it should buzz/light if you've set that up)"
        Write-Info "  q) done"
        $c = Ask "choice" "1"
        switch ($c) {
            "1" {
                if (-not $homeId) { Write-Fail "no home node id"; break }
                Write-Info ("Listening on " + $hostName + " for texts from " + $dev + "... tap the button now.")
                $h = Invoke-Helper -HelperArgs @("listen", $hostName, $dev, "90") -TimeoutSec 130
                if ($h -and $h.received -and $h.received.Count -gt 0) { Write-Ok ("home received: " + ($h.received -join " | ") + "   <- the patch works") }
                elseif ($h) { Write-Warn2 "Nothing arrived in 90 s. Check: tracker on and in range? buzzer gave 1 beep? home's key known (device step)?" }
                else { Write-Fail "Couldn't listen on the home node (another client connected to it over TCP?)." }
            }
            "2" {
                $msg = Ask "text to send" "test from home"
                $r = Invoke-Cli -CliArgs @("--host", $hostName, "--sendtext", $msg, "--dest", $dev, "--ack") -TimeoutSec 120
                Write-Host ((($r.StdOut + $r.StdErr) -split "`r?`n" | Where-Object { $_ -ne "" } | Select-Object -Last 6) -join "`n") -ForegroundColor DarkGray
            }
            default { return $true }
        }
    }
}

# ----------------------------------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------------------------------
function Run-Step([string]$Name, [scriptblock]$Body) {
    if ($Steps -notcontains $Name) { return $true }
    if (-not $Yes) {
        $r = Read-Host ("`nRun step '" + $Name + "'? [Y/n/q]")
        if ($r -and $r.Trim().ToLower() -in @("q", "quit")) { Write-Host "bye"; exit 0 }
        if ($r -and $r.Trim().ToLower() -in @("n", "no", "s", "skip")) { Write-Host ("  skipping " + $Name); return $true }
    }
    $ok = & $Body
    if (-not $ok) {
        Write-Fail ("step '" + $Name + "' did not complete.")
        if (-not (Confirm-Go "Continue with the remaining steps anyway?" $false)) { exit 1 }
    }
    return $ok
}

if (-not $LibraryOnly) {
    Write-Host ""
    Write-Host "T1000-E HomePing - button -> text DM to home" -ForegroundColor Cyan
    Write-Host ("tag " + $Tag + "   repo " + $RepoDir + $(if ($DeviceId) { "   tracker " + $DeviceId } else { "" }) + $(if ($HomeHost) { "   home " + $HomeHost } else { "" }))
    $script:State = Load-State
    if ($script:State.Count -gt 0) { Write-Host ("(remembered settings from " + $script:StatePath + ")") -ForegroundColor DarkGray }
    if ($Tag -ne $script:VerifiedTag) {
        Write-Host ("[!!] " + $Tag + " is not the verified tag (" + $script:VerifiedTag + "). Anchors are checked, so at worst the patch step refuses; the build and behaviour are untested.") -ForegroundColor Yellow
    }
    $Python = Resolve-Python
    Write-HelperFile

    [void](Run-Step "preflight" { Step-Preflight })
    [void](Run-Step "home"      { Step-Home })
    [void](Run-Step "device"    { Step-Device })
    [void](Run-Step "source"    { Step-Source })
    [void](Run-Step "patch"     { Step-Patch })
    [void](Run-Step "build"     { Step-Build })
    [void](Run-Step "flash"     { Step-Flash })
    [void](Run-Step "test"      { Step-Test })

    Write-Host ""
    Write-Host "Done. Re-run any time; answers are remembered in homeping-state.json." -ForegroundColor Cyan
    Write-Host "To change texts later: .\T1000E-HomePing.ps1 -Steps patch,build,flash,test"
}
