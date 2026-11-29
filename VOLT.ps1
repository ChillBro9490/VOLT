# VOLT 2.0 — saját Windows-hangoló
#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

try {
  Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class VoltNative {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll", SetLastError=true)]
  public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, uint[] pvParam, uint fWinIni);
  [DllImport("ntdll.dll")]
  public static extern uint NtSetTimerResolution(uint desired, bool set, out uint current);
}
"@
  [VoltNative]::SetProcessDPIAware() | Out-Null
} catch {}

function Show-Info([string]$text) { [System.Windows.Forms.MessageBox]::Show($text, 'VOLT', 'OK', 'Information') | Out-Null }
function Show-Warn([string]$text) { [System.Windows.Forms.MessageBox]::Show($text, 'VOLT', 'OK', 'Warning') | Out-Null }
function Confirm-Ask([string]$text) {
  $r = [System.Windows.Forms.MessageBox]::Show($text, 'VOLT', 'YesNo', 'Question')
  return $r -eq [System.Windows.Forms.DialogResult]::Yes
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  try {
    $arg = "-NoProfile -ExecutionPolicy Bypass -STA -File `"$PSCommandPath`""
    Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $arg -Verb RunAs
  } catch { Show-Warn "A VOLT csak rendszergazdaként tud a gépedhez nyúlni. Az UAC ablakban válaszd az Igent." }
  exit
}

$StateDir = Join-Path $env:ProgramData 'VOLT'
$StateFile = Join-Path $StateDir 'state.json'
New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

function ConvertTo-Hashtable($obj) {
  if ($null -eq $obj) { return $null }
  if ($obj -is [string] -or $obj -is [ValueType]) { return $obj }
  if ($obj -is [System.Collections.IDictionary]) {
    $h = @{}; foreach ($k in @($obj.Keys)) { $h[[string]$k] = ConvertTo-Hashtable $obj[$k] }; return $h
  }
  if ($obj -is [System.Management.Automation.PSCustomObject]) {
    $h = @{}; foreach ($p in $obj.PSObject.Properties) { $h[[string]$p.Name] = ConvertTo-Hashtable $p.Value }; return $h
  }
  if ($obj -is [System.Collections.IEnumerable]) {
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($item in $obj) { $list.Add((ConvertTo-Hashtable $item)) }
    return $list.ToArray()
  }
  return $obj
}
function Get-State {
  if (-not (Test-Path -LiteralPath $StateFile)) { return @{ tweaks = @{}; watch = @() } }
  try {
    $json = [System.IO.File]::ReadAllText($StateFile)
    if ([string]::IsNullOrWhiteSpace($json)) { return @{ tweaks = @{}; watch = @() } }
    $ht = ConvertTo-Hashtable ($json | ConvertFrom-Json)
    if ($null -eq $ht) { return @{ tweaks = @{}; watch = @() } }
    if (-not $ht.Contains('tweaks') -or $null -eq $ht['tweaks']) { $ht['tweaks'] = @{} }
    if (-not $ht.Contains('watch') -or $null -eq $ht['watch']) { $ht['watch'] = @() }
    elseif ($ht['watch'] -is [string]) { $ht['watch'] = @($ht['watch']) }
    foreach ($key in @($ht['tweaks'].Keys)) {
      $t = $ht['tweaks'][$key]
      if ($null -eq $t) { continue }
      $entries = $t['entries']
      if ($null -eq $entries) { $t['entries'] = @() }
      elseif ($entries -is [System.Collections.IDictionary]) { $t['entries'] = @($entries) }
    }
    return $ht
  } catch { return @{ tweaks = @{}; watch = @() } }
}
function Set-State($state) {
  $json = $state | ConvertTo-Json -Depth 12
  [System.IO.File]::WriteAllText($StateFile, $json, (New-Object System.Text.UTF8Encoding $false))
}
function Get-Tweak([string]$id) { $s = Get-State; if ($s.tweaks.Contains($id)) { return $s.tweaks[$id] }; return $null }
function Open-HiveKey([string]$path, [bool]$writable) {
  if ($path -notmatch '^(HKCU|HKLM):\\(.+)$') { throw "Rossz útvonal: $path" }
  $hive = if ($Matches[1] -eq 'HKCU') { [Microsoft.Win32.Registry]::CurrentUser } else { [Microsoft.Win32.Registry]::LocalMachine }
  if ($writable) { return $hive.CreateSubKey($Matches[2]) }
  return $hive.OpenSubKey($Matches[2], $false)
}
function Read-Reg([string]$path, [string]$name) {
  $key = $null
  try { $key = Open-HiveKey $path $false } catch { return @{ existed = $false } }
  if ($null -eq $key) { return @{ existed = $false } }
  try {
    if (@($key.GetValueNames()) -notcontains $name) { return @{ existed = $false } }
    return @{ existed = $true; value = $key.GetValue($name, $null, 'DoNotExpandEnvironmentNames'); kind = $key.GetValueKind($name).ToString() }
  } finally { $key.Close() }
}
function Write-Reg([string]$path, [string]$name, $value, [string]$kind) {
  $key = Open-HiveKey $path $true
  try {
    switch ($kind) {
      'DWord' {
        $n = [int64]$value
        if ($n -lt 0) { $n += 4294967296 }
        $u = [uint32]($n -band 4294967295)
        $signed = [System.BitConverter]::ToInt32([System.BitConverter]::GetBytes($u), 0)
        $key.SetValue($name, $signed, [Microsoft.Win32.RegistryValueKind]::DWord)
      }
      'QWord' { $key.SetValue($name, [int64]$value, 'QWord') }
      'ExpandString' { $key.SetValue($name, [string]$value, 'ExpandString') }
      default { $key.SetValue($name, [string]$value, 'String') }
    }
  } finally { $key.Close() }
}
function Remove-Reg([string]$path, [string]$name) {
  $key = $null; try { $key = Open-HiveKey $path $true } catch { return }
  if ($null -eq $key) { return }
  try { if (@($key.GetValueNames()) -contains $name) { $key.DeleteValue($name, $false) } } finally { $key.Close() }
}
function Capture-Reg([string]$path, [string]$name) {
  $info = Read-Reg $path $name
  return @{ path = $path; name = $name; existed = [bool]$info.existed; kind = $(if ($info.existed) { [string]$info.kind } else { $null }); value = $(if ($info.existed) { $info.value } else { $null }) }
}
function Restore-Entries($entries) {
  foreach ($e in @($entries)) {
    if ($null -eq $e) { continue }
    if (-not $e['existed']) { Remove-Reg $e['path'] $e['name'] } else { Write-Reg $e['path'] $e['name'] $e['value'] $e['kind'] }
  }
}
function Set-OwnedTweak([string]$id, $entries, $extra) {
  $state = Get-State
  $bag = @{ applied = $true; entries = @($entries) }
  if ($extra) { foreach ($k in @($extra.Keys)) { $bag[$k] = $extra[$k] } }
  $state.tweaks[$id] = $bag
  Set-State $state
}
function Clear-Tweak([string]$id) { $state = Get-State; if ($state.tweaks.Contains($id)) { $state.tweaks.Remove($id) }; Set-State $state }
function Apply-Registry([string]$id, $changes) {
  $existing = Get-Tweak $id
  if ($existing -and $existing['applied']) { throw 'Ez már be van kapcsolva. Először állítsd vissza.' }
  $snap = New-Object System.Collections.Generic.List[object]
  foreach ($c in @($changes)) { $snap.Add((Capture-Reg $c.path $c.name)) }
  foreach ($c in @($changes)) { Write-Reg $c.path $c.name $c.value $c.kind }
  Set-OwnedTweak $id $snap.ToArray() $null
}
function Revert-Id([string]$id) {
  $t = Get-Tweak $id
  if ($null -eq $t -or -not $t['applied']) { throw 'Nincs mit visszaállítani.' }
  Restore-Entries $t['entries']
  Clear-Tweak $id
}

function Get-ActiveScheme {
  $out = powercfg.exe /getactivescheme | Out-String
  $guid = $null; $name = 'ismeretlen'
  if ($out -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') { $guid = $Matches[1] }
  if ($out -match '\((.+)\)') { $name = $Matches[1].Trim() }
  return @{ guid = $guid; name = $name }
}
function Resolve-Scheme([string]$guid) {
  $list = powercfg.exe /list | Out-String
  if ($list -match $guid) { return $guid }
  $out = powercfg.exe -duplicatescheme $guid | Out-String
  $m = [regex]::Matches($out, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
  if ($m.Count -gt 0) { return $m[$m.Count - 1].Value }
  throw 'Ez az energiaséma nem érhető el ezen a Windows-on.'
}
function Set-MouseAccel([int]$t1, [int]$t2, [int]$speed) {
  Write-Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed' "$speed" 'String'
  Write-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' "$t1" 'String'
  Write-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' "$t2" 'String'
  [VoltNative]::SystemParametersInfo(4, 0, [uint32[]]@([uint32]$t1, [uint32]$t2, [uint32]$speed), 3) | Out-Null
}
function Set-PowerChoice([string]$mode) {
  $names = @{ balanced = 'Kiegyensúlyozott'; high = 'Nagy teljesítmény'; ultimate = 'Maximális teljesítmény' }
  if (-not (Confirm-Ask "Átállítom az energiasémát erre: $($names[$mode])?")) { return }
  $guid = switch ($mode) {
    'balanced' { '381b4222-f694-41f0-9685-ff5bb260df2e' }
    'high' { '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' }
    default { 'e9a42b02-d5df-448d-aa00-03f14749eb61' }
  }
  $current = Get-ActiveScheme
  $owned = Get-Tweak 'power'
  $baseline = $current.guid
  if ($owned -and $owned['previous']) { $baseline = $owned['previous'] }
  $target = Resolve-Scheme $guid
  powercfg.exe /setactive $target | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Az energiasémát nem sikerült aktiválni.' }
  Set-OwnedTweak 'power' @() @{ previous = $baseline; mode = $mode }
  Write-Log "Energiaséma: $($names[$mode])"
}
function Revert-Power {
  $t = Get-Tweak 'power'
  if ($null -eq $t -or -not $t['previous']) { throw 'Nincs mentett energiaséma.' }
  powercfg.exe /setactive $t['previous'] | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'A korábbi sémát nem sikerült visszaállítani.' }
  Clear-Tweak 'power'
  Write-Log 'Energiaséma visszaállítva.'
}
function Set-SchemeValue([string]$scheme, [string]$sub, [string]$setting, [int]$value) {
  powercfg.exe /setacvalueindex $scheme $sub $setting $value | Out-Null
  powercfg.exe /setdcvalueindex $scheme $sub $setting $value | Out-Null
}

function Find-NvidiaSmi {
  foreach ($p in @(
    "$env:SystemRoot\System32\nvidia-smi.exe",
    "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe"
  )) { if (Test-Path -LiteralPath $p) { return $p } }
  return $null
}
function Get-GpuLive {
  $smi = Find-NvidiaSmi
  if (-not $smi) { return $null }
  $line = & $smi --query-gpu=name,utilization.gpu,temperature.gpu,clocks.gr,clocks.mem,power.draw,power.limit,power.max_limit --format=csv,noheader,nounits 2>$null
  if (-not $line) { return $null }
  $c = $line.ToString().Split(',') | ForEach-Object { $_.Trim() }
  if ($c.Count -lt 8) { return $null }
  return @{ name = $c[0]; util = $c[1]; temp = $c[2]; core = $c[3]; mem = $c[4]; draw = $c[5]; limit = $c[6]; max = $c[7] }
}
function Get-Hardware {
  if ($script:HwCache) { return $script:HwCache }
  $os = Get-CimInstance Win32_OperatingSystem
  $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
  $cs = Get-CimInstance Win32_ComputerSystem
  $gpu = Get-CimInstance Win32_VideoController | Select-Object -First 1
  $bios = Get-CimInstance Win32_BIOS
  $board = Get-CimInstance Win32_BaseBoard
  $ram = Get-CimInstance Win32_PhysicalMemory
  $speed = ($ram | Select-Object -First 1).ConfiguredClockSpeed
  $script:HwCache = @{
    os = "$($os.Caption) $($os.OSArchitecture)"
    cpu = [string]$cpu.Name
    cores = [int]$cpu.NumberOfLogicalProcessors
    ramGb = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    gpu = [string]$gpu.Name
    driver = [string]$gpu.DriverVersion
    biosVendor = [string]$bios.Manufacturer
    biosVer = [string]$bios.SMBIOSBIOSVersion
    biosDate = [string]$bios.ReleaseDate
    board = "$($board.Manufacturer) $($board.Product)"
    ramSpeed = $speed
    model = "$($cs.Manufacturer) $($cs.Model)"
  }
  return $script:HwCache
}
function Get-CpuPercent {
  try { return [int](Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average } catch { return 0 }
}
function Get-RamPercent {
  $os = Get-CimInstance Win32_OperatingSystem
  if ($os.TotalVisibleMemorySize -le 0) { return 0 }
  return [int](($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) * 100 / $os.TotalVisibleMemorySize)
}

function Add-Game($list, [string]$name, [string]$source, [string]$exe) {
  if ([string]::IsNullOrWhiteSpace($name)) { return }
  $key = ($name + '|' + $source).ToLower()
  if ($script:GameSeen.Contains($key)) { return }
  $script:GameSeen[$key] = $true
  $proc = $null
  if ($exe) { $proc = [System.IO.Path]::GetFileNameWithoutExtension($exe) }
  $list.Add([pscustomobject]@{ Name = $name; Source = $source; Exe = $exe; Proc = $proc }) | Out-Null
}
function Find-MainExe([string]$root) {
  if (-not (Test-Path -LiteralPath $root)) { return $null }
  $hit = Get-ChildItem -LiteralPath $root -Filter *.exe -Recurse -Depth 2 -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notmatch 'unins|redist|vcredist|crash|easyanticheat|battleye|unitycrash|setup|launcher' } |
    Sort-Object Length -Descending | Select-Object -First 1
  if ($hit) { return $hit.FullName }
  return $null
}
function Get-InstalledGames {
  $list = New-Object System.Collections.Generic.List[object]
  $script:GameSeen = @{}
  $steam = $null
  try { $steam = (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath } catch {}
  if (-not $steam) { $steam = "${env:ProgramFiles(x86)}\Steam" }
  $libs = New-Object System.Collections.Generic.List[string]
  if ($steam) { $libs.Add($steam) }
  $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
  if (Test-Path -LiteralPath $vdf) {
    $raw = Get-Content -LiteralPath $vdf -Raw
    foreach ($m in [regex]::Matches($raw, '"path"\s+"([^"]+)"')) {
      $libs.Add(($m.Groups[1].Value -replace '\\\\', '\'))
    }
  }
  foreach ($lib in ($libs | Select-Object -Unique)) {
    $apps = Join-Path $lib 'steamapps'
    if (-not (Test-Path -LiteralPath $apps)) { continue }
    Get-ChildItem -LiteralPath $apps -Filter '*.acf' -ErrorAction SilentlyContinue | ForEach-Object {
      $t = Get-Content -LiteralPath $_.FullName -Raw -ErrorAction SilentlyContinue
      $name = $null; $dir = $null
      if ($t -match '"name"\s+"([^"]+)"') { $name = $Matches[1] }
      if ($t -match '"installdir"\s+"([^"]+)"') { $dir = $Matches[1] }
      $exe = $null
      if ($dir) { $exe = Find-MainExe (Join-Path $apps "common\$dir") }
      Add-Game $list $name 'Steam' $exe
    }
  }
  $manifests = "$env:ProgramData\Epic\EpicGamesLauncher\Data\Manifests"
  if (Test-Path -LiteralPath $manifests) {
    Get-ChildItem -LiteralPath $manifests -Filter '*.item' -ErrorAction SilentlyContinue | ForEach-Object {
      try {
        $j = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
        $exe = $null
        if ($j.InstallLocation -and $j.LaunchExecutable) { $exe = Join-Path $j.InstallLocation $j.LaunchExecutable }
        Add-Game $list ([string]$j.DisplayName) 'Epic' $exe
      } catch {}
    }
  }
  foreach ($root in @('C:\Riot Games', "$env:ProgramFiles\Riot Games")) {
    if (-not (Test-Path -LiteralPath $root)) { continue }
    Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      Add-Game $list $_.Name 'Riot' (Find-MainExe $_.FullName)
    }
  }
  foreach ($root in @('HKLM:\SOFTWARE\WOW6432Node\Ubisoft\Launcher\Installs', 'HKLM:\SOFTWARE\Ubisoft\Launcher\Installs')) {
    if (-not (Test-Path $root)) { continue }
    Get-ChildItem $root -ErrorAction SilentlyContinue | ForEach-Object {
      $p = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).InstallDir
      if ($p) { Add-Game $list ([System.IO.Path]::GetFileName($p.TrimEnd('\'))) 'Ubisoft' (Find-MainExe $p) }
    }
  }
  foreach ($root in @('HKLM:\SOFTWARE\WOW6432Node\GOG.com\Games', 'HKLM:\SOFTWARE\GOG.com\Games')) {
    if (-not (Test-Path $root)) { continue }
    Get-ChildItem $root -ErrorAction SilentlyContinue | ForEach-Object {
      $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
      if ($p.gameName) { Add-Game $list ([string]$p.gameName) 'GOG' (Find-MainExe ([string]$p.path)) }
    }
  }
  return $list
}

function Set-GamePriority([string]$procName) {
  if ([string]::IsNullOrWhiteSpace($procName)) { throw 'Ehhez a játékhoz nem találtam indítható programot.' }
  $procs = @(Get-Process -Name $procName -ErrorAction SilentlyContinue)
  if ($procs.Count -eq 0) { return $false }
  foreach ($p in $procs) { try { $p.PriorityClass = 'High' } catch {} }
  return $true
}
function Set-GameAffinity([string]$procName) {
  $procs = @(Get-Process -Name $procName -ErrorAction SilentlyContinue)
  if ($procs.Count -eq 0) { return $false }
  $bits = [math]::Min(63, [int]$env:NUMBER_OF_PROCESSORS)
  $mask = [int64]0
  for ($i = 0; $i -lt $bits; $i++) { $mask = $mask -bor (1L -shl $i) }
  foreach ($p in $procs) { try { $p.ProcessorAffinity = [IntPtr]$mask } catch {} }
  return $true
}
function Remember-Watch([string]$procName) {
  if ([string]::IsNullOrWhiteSpace($procName)) { return }
  $state = Get-State
  $watch = @($state.watch)
  if ($watch -notcontains $procName) { $watch += $procName }
  $state.watch = $watch
  Set-State $state
}

$script:LogBox = $null
function Write-Log([string]$msg) {
  $line = '{0:HH:mm:ss}  {1}' -f (Get-Date), $msg
  if ($script:LogBox) {
    $script:LogBox.AppendText($line + [Environment]::NewLine)
    $script:LogBox.SelectionStart = $script:LogBox.TextLength
    $script:LogBox.ScrollToCaret()
  }
}
function Invoke-Safe([scriptblock]$action) {
  try { & $action } catch { Write-Log "Hiba: $($_.Exception.Message)"; Show-Warn $_.Exception.Message }
}

$bg = [System.Drawing.Color]::FromArgb(12, 11, 18)
$sideBg = [System.Drawing.Color]::FromArgb(16, 14, 24)
$card = [System.Drawing.Color]::FromArgb(24, 22, 34)
$line = [System.Drawing.Color]::FromArgb(58, 54, 78)
$fg = [System.Drawing.Color]::FromArgb(244, 244, 247)
$muted = [System.Drawing.Color]::FromArgb(168, 164, 184)
$pink = [System.Drawing.Color]::FromArgb(255, 61, 134)
$green = [System.Drawing.Color]::FromArgb(62, 224, 143)
$violet = [System.Drawing.Color]::FromArgb(139, 124, 255)
$ink = [System.Drawing.Color]::FromArgb(20, 12, 18)
$font = New-Object System.Drawing.Font('Segoe UI', 10)
$fontBold = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$fontTitle = New-Object System.Drawing.Font('Segoe UI', 18, [System.Drawing.FontStyle]::Bold)
$fontSmall = New-Object System.Drawing.Font('Segoe UI', 9)

function New-Btn([string]$text, [bool]$primary) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $text
  $b.FlatStyle = 'Flat'
  $b.Font = $fontBold
  $b.Height = 36
  $b.Width = 168
  $b.Cursor = 'Hand'
  $b.FlatAppearance.BorderSize = 1
  if ($primary) { $b.BackColor = $pink; $b.ForeColor = $ink; $b.FlatAppearance.BorderColor = $pink }
  else { $b.BackColor = $sideBg; $b.ForeColor = $fg; $b.FlatAppearance.BorderColor = $line }
  return $b
}

$script:Content = $null
$script:PageTitle = $null
$script:NavButtons = @{}
$script:CpuHist = @(0) * 60
$script:Chart = $null
$script:GameList = $null
$script:HwLabel = $null
$script:Orb = $null

function Build-Card($parent, [string]$title, [string]$body, [string]$status, [string]$applyText, [string]$revertText, [scriptblock]$onApply, [scriptblock]$onRevert) {
  $box = New-Object System.Windows.Forms.Panel
  $box.Height = 156
  $box.BackColor = $card
  $box.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 10)
  $box.Tag = 'half'
  $flag = ''
  $life = ''
  $detail = $status
  if ($status -match '^(BE|KI)\|([^|]*)\|([\s\S]*)$') {
    $flag = $Matches[1]
    $life = $Matches[2]
    $detail = $Matches[3]
  }
  $badge = New-Object System.Windows.Forms.Label
  $badge.Name = 'badge'
  $badge.Text = $flag
  $badge.Font = $fontBold
  $badge.TextAlign = 'MiddleCenter'
  $badge.Location = New-Object System.Drawing.Point(12, 10)
  $badge.Size = New-Object System.Drawing.Size(42, 24)
  if ($flag -eq 'BE') { $badge.BackColor = $green; $badge.ForeColor = $ink }
  else { $badge.BackColor = $line; $badge.ForeColor = $muted }
  if ([string]::IsNullOrWhiteSpace($flag)) { $badge.Visible = $false }
  $t = New-Object System.Windows.Forms.Label
  $t.Name = 'title'
  $t.Text = $title
  $t.Font = $fontBold
  $t.ForeColor = $fg
  $t.Location = New-Object System.Drawing.Point($(if ($flag) { 62 } else { 14 }), 10)
  $t.Size = New-Object System.Drawing.Size(220, 24)
  $d = New-Object System.Windows.Forms.Label
  $d.Name = 'body'
  $d.Text = $body
  $d.Font = $fontSmall
  $d.ForeColor = $muted
  $d.Location = New-Object System.Drawing.Point(14, 40)
  $d.Size = New-Object System.Drawing.Size(240, 48)
  $s = New-Object System.Windows.Forms.Label
  $s.Name = 'status'
  $s.Text = $detail
  $s.Font = $fontSmall
  $s.ForeColor = $(if ($flag -eq 'BE') { $green } else { $fg })
  $s.Location = New-Object System.Drawing.Point(14, 92)
  $s.Size = New-Object System.Drawing.Size(240, 22)
  $lifeLabel = New-Object System.Windows.Forms.Label
  $lifeLabel.Name = 'life'
  $lifeLabel.Text = $life
  $lifeLabel.Font = $fontSmall
  $lifeLabel.ForeColor = $violet
  $lifeLabel.Location = New-Object System.Drawing.Point(14, 116)
  $lifeLabel.Size = New-Object System.Drawing.Size(240, 28)
  if ([string]::IsNullOrWhiteSpace($life)) { $lifeLabel.Visible = $false }
  $apply = New-Btn $applyText $true
  $apply.Name = 'apply'
  $apply.Size = New-Object System.Drawing.Size(148, 34)
  $revert = New-Btn $revertText $false
  $revert.Name = 'revert'
  $revert.Size = New-Object System.Drawing.Size(148, 34)
  if ([string]::IsNullOrWhiteSpace($applyText)) { $apply.Visible = $false } else { $apply.Tag = $onApply; $apply.Add_Click($script:OnCardClick) }
  if ([string]::IsNullOrWhiteSpace($revertText)) { $revert.Visible = $false } else { $revert.Tag = $onRevert; $revert.Add_Click($script:OnCardClick) }
  $box.Controls.AddRange(@($badge, $t, $d, $s, $lifeLabel, $apply, $revert))
  $box.Add_SizeChanged({
    $w = $this.ClientSize.Width
    $btnW = 148
    $x = [Math]::Max(170, $w - $btnW - 12)
    $applyBtn = $this.Controls['apply']
    $revertBtn = $this.Controls['revert']
    if ($applyBtn.Visible -and $revertBtn.Visible) {
      $applyBtn.Location = New-Object System.Drawing.Point($x, 14)
      $revertBtn.Location = New-Object System.Drawing.Point($x, 56)
    } elseif ($applyBtn.Visible) {
      $applyBtn.Location = New-Object System.Drawing.Point($x, 40)
    } else {
      $revertBtn.Location = New-Object System.Drawing.Point($x, 40)
    }
    $textW = [Math]::Max(120, $x - 22)
    $this.Controls['title'].Width = [Math]::Max(80, $textW - 50)
    $this.Controls['body'].Width = $textW
    $this.Controls['status'].Width = $textW
    $this.Controls['life'].Width = $textW
  })
  $parent.Controls.Add($box)
  return $box
}
function Place-Content {
  if (-not $script:Content) { return }
  $w = $script:Content.ClientSize.Width - 28
  if ($w -lt 240) { return }
  $half = [int](($w - 12) / 2)
  if ($half -lt 340) { $half = $w }
  foreach ($c in @($script:Content.Controls)) {
    if ([string]$c.Tag -eq 'half' -and $half -lt $w) { $c.Width = $half } else { $c.Width = $w }
  }
  if ($script:Chart) { $script:Chart.Invalidate() }
  if ($script:GameList) { $script:GameList.Height = [Math]::Max(320, $script:Content.ClientSize.Height - 70) }
}
function Owned-Label([string]$id, [string]$live, [string]$life = 'Megmarad az X után is') {
  $t = Get-Tweak $id
  if ($t -and $t['applied']) { return "BE|$life|$live" }
  return "KI|$life|$live"
}
function Get-ActiveSummary {
  $map = @{
    gamemode = 'Játékmód'
    gamedvr = 'Háttérfelvétel ki'
    mouse = 'Egérgyorsítás ki'
    gpu = 'GPU-ütemezés'
    power = 'Energiaséma'
    cpumax = 'Processzor plafon'
    nagle = 'Nagle ki'
    throttle = 'Hálózati fojtás ki'
    sysmain = 'SysMain szünet'
    mmcss = 'Játék prioritás'
    nvpstate = 'NVIDIA P-state ki'
    gpupower = 'GPU plafon'
    dns = 'DNS'
    aspm = 'PCIe és USB alvás ki'
  }
  $state = Get-State
  $stay = New-Object System.Collections.Generic.List[string]
  foreach ($k in @($state.tweaks.Keys)) {
    $item = $state.tweaks[$k]
    if ($item -and $item['applied']) {
      $name = if ($map.ContainsKey([string]$k)) { $map[[string]$k] } else { [string]$k }
      if ($k -eq 'dns' -and $item['choice']) { $name = "DNS $($item['choice'])" }
      $stay.Add($name) | Out-Null
    }
  }
  $live = New-Object System.Collections.Generic.List[string]
  if ($script:TimerOn) { $live.Add('0,5 ms időzítő') | Out-Null }
  $watch = @($state.watch | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  if ($watch.Count -gt 0) { $live.Add(('játékfigyelés: ' + ($watch -join ', '))) | Out-Null }
  $lines = @()
  if ($stay.Count -eq 0) { $lines += 'Megmaradó: még nincs.' } else { $lines += ('Megmaradó, az X után is: ' + ($stay -join '  ·  ')) }
  if ($live.Count -eq 0) { $lines += 'Csak a tálcán: még nincs. Az X nem állítja le a VOLT-ot.' }
  else { $lines += ('Csak amíg a VOLT a tálcán fut: ' + ($live -join '  ·  ')) }
  return ($lines -join [Environment]::NewLine)
}

function Show-Page([string]$id) {
  $script:CurrentPage = $id
  $script:Content.SuspendLayout()
  $script:Content.Controls.Clear()
  $script:Chart = $null
  $script:GameList = $null
  foreach ($k in @($script:NavButtons.Keys)) {
    $btn = $script:NavButtons[$k]
    if ($k -eq $id) { $btn.BackColor = $card; $btn.ForeColor = $pink } else { $btn.BackColor = $sideBg; $btn.ForeColor = $fg }
  }
  switch ($id) {
    'home' { Build-Home }
    'power' { Build-Power }
    'games' { Build-Games }
    'hardware' { Build-Hardware }
    'net' { Build-Net }
    'bios' { Build-Bios }
    'boost' { Build-Boost }
    'clean' { Build-Clean }
  }
  $script:Content.ResumeLayout()
  Place-Content
}

function Build-Home {
  $script:PageTitle.Text = 'A géped'
  $hw = Get-Hardware
  $scheme = Get-ActiveScheme
  $info = New-Object System.Windows.Forms.Label
  $info.Font = $font
  $info.ForeColor = $fg
  $info.Tag = 'wide'
  $info.Height = 132
  $info.Text = @(
    $hw.model,
    $hw.os,
    "Processzor: $($hw.cpu)",
    "Memória: $($hw.ramGb) GB  ·  $($hw.ramSpeed) MHz",
    "Videókártya: $($hw.gpu)",
    "Energiaséma: $($scheme.name)"
  ) -join [Environment]::NewLine
  $script:Content.Controls.Add($info)
  $active = New-Object System.Windows.Forms.Label
  $active.Tag = 'wide'
  $active.Height = 68
  $active.Font = $fontBold
  $active.ForeColor = $green
  $active.Text = Get-ActiveSummary
  $script:Content.Controls.Add($active)

  $script:Chart = New-Object System.Windows.Forms.Panel
  $script:Chart.Height = 230
  $script:Chart.Tag = 'wide'
  $script:Chart.BackColor = $card
  $script:Chart.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 10)
  $script:Chart.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear($card)
    $title = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $g.DrawString('Processzor az utolsó percben', $title, (New-Object System.Drawing.SolidBrush($fg)), 16, 12)
    $last = $script:CpuHist[$script:CpuHist.Count - 1]
    $g.DrawString(("{0}%" -f $last), $font, (New-Object System.Drawing.SolidBrush($violet)), ($sender.Width - 70), 14)
    $left = 16; $top = 48; $w = [Math]::Max(40, $sender.Width - 32); $h = 160
    $pen = New-Object System.Drawing.Pen($line, 1)
    $g.DrawLine($pen, $left, ($top + $h), ($left + $w), ($top + $h))
    $pts = New-Object System.Collections.Generic.List[System.Drawing.Point]
    $n = $script:CpuHist.Count
    for ($i = 0; $i -lt $n; $i++) {
      $x = $left + [int]($i * $w / [Math]::Max(1, $n - 1))
      $y = $top + $h - [int](([double]$script:CpuHist[$i] / 100.0) * $h)
      $pts.Add((New-Object System.Drawing.Point($x, $y))) | Out-Null
    }
    if ($pts.Count -gt 1) {
      $g.DrawLines((New-Object System.Drawing.Pen($violet, 2)), $pts.ToArray())
    }
  })
  $script:Content.Controls.Add($script:Chart)

  $row = New-Object System.Windows.Forms.Panel
  $row.Tag = 'wide'
  $row.Height = 180
  $row.BackColor = $bg
  $row.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
  $script:Orb = New-Object System.Windows.Forms.Button
  $script:Orb.Size = New-Object System.Drawing.Size(150, 150)
  $script:Orb.Location = New-Object System.Drawing.Point(8, 10)
  $script:Orb.FlatStyle = 'Flat'
  $script:Orb.Font = $fontBold
  $script:Orb.Cursor = 'Hand'
  $gm = Read-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled'
  $on = $gm.existed -and [int]$gm.value -eq 1
  $script:Orb.Text = $(if ($on) { "Játékmód`r`nbe" } else { "Játékmód`r`nki" })
  $script:Orb.BackColor = $card
  $script:Orb.ForeColor = $(if ($on) { $green } else { $muted })
  $script:Orb.FlatAppearance.BorderColor = $(if ($on) { $green } else { $line })
  $script:Orb.FlatAppearance.BorderSize = 3
  $path = New-Object System.Drawing.Drawing2D.GraphicsPath
  $path.AddEllipse(0, 0, 148, 148)
  $script:Orb.Region = New-Object System.Drawing.Region($path)
  $script:Orb.Add_Click({
    Invoke-Safe { Toggle-GameMode }
    if ($script:Content) { $script:Content.BeginInvoke([action]{ Show-Page 'home' }) }
  })
  $row.Controls.Add($script:Orb)
  $hint = New-Object System.Windows.Forms.Label
  $hint.Location = New-Object System.Drawing.Point(180, 28)
  $hint.Size = New-Object System.Drawing.Size(520, 120)
  $hint.Font = $font
  $hint.ForeColor = $muted
  $hint.Text = "A zöld BE jelenti, hogy az a tétel él. A lila sor megmondja, megmarad-e, ha az X-et nyomod. Az X a tálcára teszi a VOLT-ot, nem állítja le. Teljes kilépés: jobb klikk a tálcaikonon, Kilépés."
  $row.Controls.Add($hint)
  $script:Content.Controls.Add($row)

  Build-Card $script:Content 'Visszaállítási pont' 'Mielőtt bármit átállítasz, készíts egy Windows visszaállítási pontot.' 'Ajánlott első lépés' 'Létrehozás' 'Pontok' {
    if (-not (Confirm-Ask 'Készítsek egy visszaállítási pontot most?')) { return }
    try { Enable-ComputerRestore -Drive "$($env:SystemDrive)\" } catch {}
    try { New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' -Name 'SystemRestorePointCreationFrequency' -Value 0 -PropertyType DWord -Force | Out-Null } catch {}
    Checkpoint-Computer -Description 'VOLT visszaállítási pont' -RestorePointType 'MODIFY_SETTINGS'
    Write-Log 'Visszaállítási pont kész.'
    Show-Info 'Visszaállítási pont elkészült.'
  } { Start-Process "$env:SystemRoot\System32\rstrui.exe"; Write-Log 'Megnyitottam a rendszer-visszaállítást.' }

  Build-Card $script:Content 'Minden VOLT-módosítás vissza' 'Minden mentett állítást visszaad, a figyelt játékok prioritását is leveszi.' 'A naplóban látszik, mi történt' '' 'Mindet vissza' { } { Restore-AllVolt }
}

function Toggle-GameMode {
  $gm = Read-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled'
  $on = $gm.existed -and [int]$gm.value -eq 1
  if ($on) {
    if ((Get-Tweak 'gamemode') -and (Get-Tweak 'gamemode')['applied']) { Revert-Id 'gamemode' }
    else { Write-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 0 'DWord' }
    Write-Log 'Játékmód kikapcsolva.'
  } else {
    Apply-Registry 'gamemode' @(
      @{ path = 'HKCU:\Software\Microsoft\GameBar'; name = 'AutoGameModeEnabled'; kind = 'DWord'; value = 1 },
      @{ path = 'HKCU:\Software\Microsoft\GameBar'; name = 'AllowAutoGameMode'; kind = 'DWord'; value = 1 }
    )
    Write-Log 'Játékmód bekapcsolva.'
  }
}
function Restore-AllVolt {
  if (-not (Confirm-Ask 'Visszaállítsam az összes VOLT által mentett módosítást?')) { return }
  $state = Get-State
  foreach ($tid in @($state.tweaks.Keys)) {
    $t = $state.tweaks[$tid]
    if ($tid -eq 'power' -and $t['previous']) { powercfg.exe /setactive $t['previous'] | Out-Null }
    if ($tid -eq 'sysmain' -and $t['previous']) {
      $mode = switch ($t['previous']) { 'Auto' { 'Automatic' } 'Disabled' { 'Disabled' } default { 'Manual' } }
      Set-Service -Name 'SysMain' -StartupType $mode -ErrorAction SilentlyContinue
      if ($t['previous'] -eq 'Auto') { Start-Service -Name 'SysMain' -ErrorAction SilentlyContinue }
    }
    Restore-Entries $t['entries']
    if ($tid -eq 'mouse') {
      $speed = '1'; $a = '6'; $b = '10'
      foreach ($e in @($t['entries'])) {
        if ($e['name'] -eq 'MouseSpeed' -and $e['existed']) { $speed = [string]$e['value'] }
        if ($e['name'] -eq 'MouseThreshold1' -and $e['existed']) { $a = [string]$e['value'] }
        if ($e['name'] -eq 'MouseThreshold2' -and $e['existed']) { $b = [string]$e['value'] }
      }
      Set-MouseAccel ([int]$a) ([int]$b) ([int]$speed)
    }
  }
  $state = Get-State
  $state.tweaks = @{}
  $state.watch = @()
  Set-State $state
  Write-Log 'Minden mentett VOLT-módosítás visszaállítva.'
  Show-Info 'Visszaállítottam. A GPU-ütemezés és a fogyasztási plafon újraindítás vagy a Vissza gomb után változik.'
}

function Build-Power {
  $script:PageTitle.Text = 'Energia'
  $scheme = Get-ActiveScheme
  $live = "Most: $($scheme.name)"
  Build-Card $script:Content 'Kiegyensúlyozott' 'A Windows alap sémája. Csendesebb, kevesebbet fogyaszt.' $live 'Ezt használom' 'Vissza' { Set-PowerChoice 'balanced' } { Revert-Power }
  Build-Card $script:Content 'Nagy teljesítmény' 'A processzor kevésbé alszik el.' (Owned-Label 'power' $live) 'Ezt használom' 'Vissza' { Set-PowerChoice 'high' } { Revert-Power }
  Build-Card $script:Content 'Maximális teljesítmény' 'Laptopon gyorsabban meríti az akkut.' (Owned-Label 'power' $live) 'Ezt használom' 'Vissza' { Set-PowerChoice 'ultimate' } { Revert-Power }
  Build-Card $script:Content 'Processzor a plafonon' 'A minimum és a maximum is 100%, a magok nem parkolnak le, a boost agresszív. Ez nem BIOS-os túlhajtás. Visszavenni az Energia oldalon tudod, a korábbi sémával.' (Owned-Label 'cpumax' 'Windows energia') 'Maximum' '' { Enable-CpuMax } { }
}

function Enable-CpuMax {
  if (-not (Confirm-Ask 'A processzort Windows felől maximumra állítsam? Melegebb lesz, és többet fogyaszt.')) { return }
  $current = Get-ActiveScheme
  $owned = Get-Tweak 'power'
  $baseline = $current.guid
  if ($owned -and $owned['previous']) { $baseline = $owned['previous'] }
  $target = Resolve-Scheme '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
  Set-SchemeValue $target 'sub_processor' 'PROCTHROTTLEMIN' 100
  Set-SchemeValue $target 'sub_processor' 'PROCTHROTTLEMAX' 100
  Set-SchemeValue $target 'sub_processor' 'CPMINCORES' 100
  Set-SchemeValue $target 'sub_processor' 'PERFBOOSTMODE' 2
  Set-SchemeValue $target 'sub_processor' 'SYSCOOLPOL' 1
  powercfg.exe /setactive $target | Out-Null
  Set-OwnedTweak 'power' @() @{ previous = $baseline; mode = 'high' }
  Set-OwnedTweak 'cpumax' @() @{ previous = $baseline }
  Write-Log 'Processzor Windows felől maximumon.'
}

function Build-Games {
  $script:PageTitle.Text = 'Játékok'
  $bar = New-Object System.Windows.Forms.Panel
  $bar.Tag = 'wide'
  $bar.Height = 52
  $scan = New-Btn 'Keresés' $true
  $scan.Location = New-Object System.Drawing.Point(0, 6)
  $prio = New-Btn 'Magas prioritás' $false
  $prio.Location = New-Object System.Drawing.Point(180, 6)
  $aff = New-Btn 'Minden mag' $false
  $aff.Location = New-Object System.Drawing.Point(360, 6)
  $watch = New-Btn 'Figyelés' $false
  $watch.Location = New-Object System.Drawing.Point(540, 6)
  $scan.Add_Click({ Invoke-Safe { Fill-Games $true } })
  $prio.Add_Click({ Invoke-Safe { Act-OnSelected { param($g) $ok = Set-GamePriority $g.Proc; Remember-Watch $g.Proc; if (-not $ok) { Write-Log "$($g.Name) most nem fut. Ha elindítod, a VOLT magasra veszi." } else { Write-Log "$($g.Name) prioritása magas." } } } })
  $aff.Add_Click({ Invoke-Safe { Act-OnSelected { param($g) if (Set-GameAffinity $g.Proc) { Write-Log "$($g.Name) minden logikai magot használhat." } else { Write-Log "$($g.Name) most nem fut." } } } })
  $watch.Add_Click({ Invoke-Safe { Act-OnSelected { param($g) Remember-Watch $g.Proc; Write-Log "$($g.Name) figyelve. Indítás után magas prioritást kap." } } })
  $bar.Controls.AddRange(@($scan, $prio, $aff, $watch))
  $script:Content.Controls.Add($bar)
  $watchNote = New-Object System.Windows.Forms.Label
  $watchNote.Tag = 'wide'
  $watchNote.Height = 36
  $watchNote.Font = $fontSmall
  $watchNote.ForeColor = $violet
  $watchNote.Text = 'A figyelt játék prioritása csak addig él, amíg a VOLT fut. Az X a tálcára teszi, nem állítja le. Kilépés a tálcaikon jobb klikkjével.'
  $script:Content.Controls.Add($watchNote)
  $script:GameList = New-Object System.Windows.Forms.ListView
  $script:GameList.View = 'Details'
  $script:GameList.FullRowSelect = $true
  $script:GameList.MultiSelect = $true
  $script:GameList.Tag = 'wide'
  $script:GameList.BackColor = $card
  $script:GameList.ForeColor = $fg
  $script:GameList.BorderStyle = 'None'
  $script:GameList.Font = $font
  [void]$script:GameList.Columns.Add('Játék', 280)
  [void]$script:GameList.Columns.Add('Honnan', 90)
  [void]$script:GameList.Columns.Add('Program', 360)
  $script:Content.Controls.Add($script:GameList)
  if ($script:Games) { Fill-Games $false } else { Fill-Games $true }
}
function Act-OnSelected([scriptblock]$action) {
  if (-not $script:GameList -or $script:GameList.SelectedItems.Count -eq 0) { throw 'Jelölj ki legalább egy játékot.' }
  foreach ($item in @($script:GameList.SelectedItems)) { & $action $item.Tag }
}
function Fill-Games([bool]$rescan) {
  if ($rescan -or -not $script:Games) {
    Write-Log 'Játékok keresése...'
    $script:Games = @(Get-InstalledGames)
    Write-Log ("{0} játékot találtam." -f $script:Games.Count)
  }
  if (-not $script:GameList) { return }
  $script:GameList.Items.Clear()
  foreach ($g in $script:Games) {
    $item = New-Object System.Windows.Forms.ListViewItem($g.Name)
    [void]$item.SubItems.Add($g.Source)
    $exeName = if ($g.Exe) { [System.IO.Path]::GetFileName($g.Exe) } else { 'nincs exe' }
    [void]$item.SubItems.Add($exeName)
    $item.Tag = $g
    $item.ForeColor = $fg
    [void]$script:GameList.Items.Add($item)
  }
}

function Build-Hardware {
  $script:PageTitle.Text = 'Hardver'
  $hw = Get-Hardware
  $live = "$($hw.gpu)  ·  meghajtó $($hw.driver)"
  $gm = Read-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled'
  $gmText = if ($gm.existed -and [int]$gm.value -eq 1) { 'Játékmód: be' } else { 'Játékmód: ki' }
  Build-Card $script:Content 'Windows játékmód' 'Játék közben a háttérfeladatokat hátrébb sorolja.' (Owned-Label 'gamemode' $gmText) 'Bekapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Bekapcsoljam a Windows játékmódot?')) { return }
    Apply-Registry 'gamemode' @(
      @{ path = 'HKCU:\Software\Microsoft\GameBar'; name = 'AutoGameModeEnabled'; kind = 'DWord'; value = 1 },
      @{ path = 'HKCU:\Software\Microsoft\GameBar'; name = 'AllowAutoGameMode'; kind = 'DWord'; value = 1 }
    )
    Write-Log 'Játékmód bekapcsolva.'
  } { Revert-Id 'gamemode'; Write-Log 'Játékmód visszaállítva.' }
  $dvr = Read-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled'
  $dvrText = if ($dvr.existed -and [int]$dvr.value -eq 0) { 'Háttérfelvétel: ki' } else { 'Háttérfelvétel: alap' }
  Build-Card $script:Content 'Xbox háttérfelvétel ki' 'A védelmet nem érinti.' (Owned-Label 'gamedvr' $dvrText) 'Kikapcsol' 'Vissza' {
    Apply-Registry 'gamedvr' @(
      @{ path = 'HKCU:\System\GameConfigStore'; name = 'GameDVR_Enabled'; kind = 'DWord'; value = 0 },
      @{ path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'; name = 'AppCaptureEnabled'; kind = 'DWord'; value = 0 }
    )
    Write-Log 'Háttérfelvétel kikapcsolva.'
  } { Revert-Id 'gamedvr'; Write-Log 'Háttérfelvétel visszaállítva.' }
  Build-Card $script:Content '0,5 ms időzítő' 'A rendszeridőzítő 0,5 ms. Ehhez a VOLT-nak futnia kell, ezért az X csak a tálcára teszi.' $(if ($script:TimerOn) { 'BE|Csak amíg a VOLT a tálcán fut|Most 0,5 ms' } else { 'KI|Csak amíg a VOLT a tálcán fut|Most a Windows alapja' }) 'Bekapcsol' 'Ki' {
    $script:TimerOn = $true
    $cur = [uint32]0
    [VoltNative]::NtSetTimerResolution(5000, $true, [ref]$cur) | Out-Null
    Write-Log 'Időzítő 0,5 ms. Az X után is fut, amíg a tálcán van a VOLT.'
  } { $script:TimerOn = $false; $cur = [uint32]0; [VoltNative]::NtSetTimerResolution(5000, $false, [ref]$cur) | Out-Null; Write-Log 'Időzítő visszaállítva.' }
  $ms = Read-Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed'
  $mouseText = if ($ms.existed -and [string]$ms.value -eq '0') { 'Egérgyorsítás: ki' } else { 'Egérgyorsítás: be' }
  Build-Card $script:Content 'Egérgyorsítás ki' 'A kurzor távolsága nem függ a sebességtől.' (Owned-Label 'mouse' $mouseText) 'Kikapcsol' 'Vissza' {
    $existing = Get-Tweak 'mouse'
    if ($existing -and $existing['applied']) { throw 'Már ki van kapcsolva.' }
    $snap = @(
      (Capture-Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed'),
      (Capture-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1'),
      (Capture-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2')
    )
    Set-MouseAccel 0 0 0
    Set-OwnedTweak 'mouse' $snap $null
    Write-Log 'Egérgyorsítás kikapcsolva.'
  } {
    $t = Get-Tweak 'mouse'
    if ($null -eq $t) { throw 'Nincs mit visszaállítani.' }
    $speed = '1'; $a = '6'; $b = '10'
    foreach ($e in @($t['entries'])) {
      if ($e['name'] -eq 'MouseSpeed' -and $e['existed']) { $speed = [string]$e['value'] }
      if ($e['name'] -eq 'MouseThreshold1' -and $e['existed']) { $a = [string]$e['value'] }
      if ($e['name'] -eq 'MouseThreshold2' -and $e['existed']) { $b = [string]$e['value'] }
    }
    Restore-Entries $t['entries']
    Set-MouseAccel ([int]$a) ([int]$b) ([int]$speed)
    Clear-Tweak 'mouse'
    Write-Log 'Egérgyorsítás visszaállítva.'
  }
  $hwSch = Read-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode'
  $hwText = if ($hwSch.existed -and [int]$hwSch.value -eq 2) { 'GPU-ütemezés: be' } else { 'GPU-ütemezés: ki' }
  Build-Card $script:Content 'Hardveres GPU-ütemezés' "$live Újraindítás kell." (Owned-Label 'gpu' $hwText) 'Bekapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Bekapcsoljam a hardveres GPU-ütemezést? Utána újra kell indítani a gépet.')) { return }
    Apply-Registry 'gpu' @(@{ path = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'; name = 'HwSchMode'; kind = 'DWord'; value = 2 })
    Write-Log 'GPU-ütemezés bekapcsolva. Újraindítás kell.'
  } { Revert-Id 'gpu'; Write-Log 'GPU-ütemezés visszaállítva. Újraindítás kell.' }
  $gpuLive = Get-GpuLive
  $clockText = if ($gpuLive) { "$($gpuLive.core) MHz mag  ·  $($gpuLive.mem) MHz memória  ·  $($gpuLive.temp) °C  ·  $($gpuLive.draw)/$($gpuLive.max) W" } else { 'Az nvidia-smi nem elérhető, csak a Windows adatait látom.' }
  Build-Card $script:Content 'GPU a gyári fogyasztási plafonon' 'Az RTX megengedett legnagyobb fogyasztásáig engedi a kártyát. Órajelet a BIOS-ban vagy a gyári határon túl nem emelek, mert az lefagyaszthatja a gépet.' $clockText 'Plafon' 'Vissza' { Set-GpuPowerMax } { Restore-GpuPower }
}

function Set-GpuPowerMax {
  $smi = Find-NvidiaSmi
  if (-not $smi) { throw 'Nem találom az nvidia-smi programot. NVIDIA meghajtó kell hozzá.' }
  $live = Get-GpuLive
  if (-not $live) { throw 'A videókártya állapotát nem tudtam kiolvasni.' }
  $max = 0.0
  [void][double]::TryParse(($live.max -replace ',', '.'), [ref]$max)
  if ($max -le 0) { throw 'A kártya nem adta meg a maximális fogyasztást.' }
  if (-not (Confirm-Ask "A GPU fogyasztási határát $($max) W-ra állítsam? Ez a gyári plafon, nem extra túlhajtás.")) { return }
  $prev = 0.0
  [void][double]::TryParse(($live.limit -replace ',', '.'), [ref]$prev)
  & $smi -pl ([math]::Floor($max)) | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'A fogyasztási plafont nem sikerült átállítani.' }
  Set-OwnedTweak 'gpupower' @() @{ previous = $prev }
  Write-Log "GPU fogyasztási plafon: $max W"
}
function Restore-GpuPower {
  $t = Get-Tweak 'gpupower'
  $smi = Find-NvidiaSmi
  if (-not $t -or -not $smi) { throw 'Nincs mentett GPU-plafon.' }
  & $smi -pl ([math]::Floor([double]$t['previous'])) | Out-Null
  Clear-Tweak 'gpupower'
  Write-Log 'GPU fogyasztási plafon visszaállítva.'
}

function Build-Net {
  $script:PageTitle.Text = 'Hálózat'
  Build-Card $script:Content 'Ping mérése' 'Tíz csomagot küld a 1.1.1.1 címre, és megmutatja az átlagot. Ez mérés, nem csoda.' 'Cloudflare' 'Mérés' '' {
    Write-Log 'Ping indul...'
    $r = Test-Connection -ComputerName 1.1.1.1 -Count 10 -ErrorAction SilentlyContinue
    if (-not $r) { throw 'A ping nem jött vissza. A tűzfal vagy a hálózat blokkolhatja.' }
    $avg = [int]($r | Measure-Object -Property ResponseTime -Average).Average
    $min = [int]($r | Measure-Object -Property ResponseTime -Minimum).Minimum
    $max = [int]($r | Measure-Object -Property ResponseTime -Maximum).Maximum
    Write-Log "Ping: átlag $avg ms, legkisebb $min, legnagyobb $max."
    Show-Info "Átlag: $avg ms`nLegkisebb: $min ms`nLegnagyobb: $max ms"
  } { }
  Build-Card $script:Content 'Nagle kikapcsolása' 'A kis csomagokat az adapter nem gyűjti össze. Játéknál segíthet, nagy másolásnál nem mindig.' (Owned-Label 'nagle' 'Csak a saját adaptereid') 'Kikapcsol' 'Vissza' {
    $existing = Get-Tweak 'nagle'
    if ($existing -and $existing['applied']) { throw 'Már alkalmazva van.' }
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    $snap = New-Object System.Collections.Generic.List[object]
    $changes = New-Object System.Collections.Generic.List[object]
    Get-ChildItem $base | ForEach-Object {
      $p = Get-ItemProperty $_.PSPath
      $liveIp = $false
      if ($p.DhcpIPAddress -and [string]$p.DhcpIPAddress -ne '0.0.0.0') { $liveIp = $true }
      if ($p.IPAddress) { foreach ($ip in @($p.IPAddress)) { if ($ip -and $ip -ne '0.0.0.0') { $liveIp = $true } } }
      if (-not $liveIp) { return }
      $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\' + $_.PSChildName
      foreach ($n in @('TcpAckFrequency', 'TCPNoDelay')) { $snap.Add((Capture-Reg $path $n)); $changes.Add(@{ path = $path; name = $n }) }
    }
    if ($changes.Count -eq 0) { throw 'Nem találtam aktív hálókártyát.' }
    foreach ($c in $changes) { Write-Reg $c.path $c.name 1 'DWord' }
    Set-OwnedTweak 'nagle' $snap.ToArray() $null
    Write-Log 'Nagle kikapcsolva.'
  } { Revert-Id 'nagle'; Write-Log 'Nagle visszaállítva.' }
  Build-Card $script:Content 'Hálózati fojtás' 'A multimédia fojtása ne tartsa vissza a játék forgalmát. A tűzfalat nem kapcsolja ki.' (Owned-Label 'throttle' 'Multimedia profil') 'Kikapcsol' 'Vissza' {
    $existing = Get-Tweak 'throttle'
    if ($existing -and $existing['applied']) { throw 'Már alkalmazva van.' }
    $path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
    $snap = @((Capture-Reg $path 'NetworkThrottlingIndex'), (Capture-Reg $path 'SystemResponsiveness'))
    Write-Reg $path 'NetworkThrottlingIndex' 4294967295 'DWord'
    Write-Reg $path 'SystemResponsiveness' 10 'DWord'
    Set-OwnedTweak 'throttle' $snap $null
    Write-Log 'Hálózati fojtás feloldva.'
  } { Revert-Id 'throttle'; Write-Log 'Hálózati fojtás visszaállítva.' }
  Build-Card $script:Content 'DNS-gyorsítótár ürítése' 'Nem állít semmit véglegesen.' 'Azonnali' 'Ürítés' '' {
    ipconfig.exe /flushdns | Out-Null
    Clear-DnsClientCache -ErrorAction SilentlyContinue
    Write-Log 'DNS-gyorsítótár ürítve.'
    Show-Info 'A DNS-gyorsítótár üres.'
  } { }
}

function Get-NvidiaDriverKey {
  $root = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
  if (-not (Test-Path $root)) { return $null }
  foreach ($k in @(Get-ChildItem $root -ErrorAction SilentlyContinue)) {
    $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
    $desc = [string]$p.DriverDesc + ' ' + [string]$p.ProviderName
    if ($desc -match 'NVIDIA|GeForce') {
      if ($k.Name -match 'HKEY_LOCAL_MACHINE\\(.+)$') { return 'HKLM:\' + $Matches[1] }
    }
  }
  return $null
}
function Enable-Mmcss {
  $games = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games'
  $prio = 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl'
  Apply-Registry 'mmcss' @(
    @{ path = $prio; name = 'Win32PrioritySeparation'; kind = 'DWord'; value = 38 },
    @{ path = $games; name = 'GPU Priority'; kind = 'DWord'; value = 8 },
    @{ path = $games; name = 'Priority'; kind = 'DWord'; value = 6 },
    @{ path = $games; name = 'Scheduling Category'; kind = 'String'; value = 'High' },
    @{ path = $games; name = 'SFIO Priority'; kind = 'String'; value = 'High' }
  )
  Write-Log 'Előtér-prioritás és MMCSS játékprofil beállítva.'
}
function Enable-NvidiaPstate {
  $key = Get-NvidiaDriverKey
  if (-not $key) { throw 'Ezen a gépen nincs NVIDIA meghajtókulcs. AMD vagy Intel kártyán ezt a kapcsolót nem írom.' }
  Apply-Registry 'nvpstate' @(@{ path = $key; name = 'DisableDynamicPstate'; kind = 'DWord'; value = 1 })
  Write-Log 'NVIDIA dinamikus P-state kikapcsolva. Újraindítás után teljes.'
}
function Set-ChosenDns([string]$choice) {
  $map = @{
    cloudflare = @('1.1.1.1', '1.0.0.1')
    google = @('8.8.8.8', '8.8.4.4')
    quad9 = @('9.9.9.9', '149.112.112.112')
  }
  $servers = $map[$choice]
  if (-not $servers) { throw 'Ismeretlen DNS.' }
  $existing = Get-Tweak 'dns'
  if ($existing -and $existing['applied']) { throw 'A DNS már át van állítva. Először állítsd vissza.' }
  $lines = New-Object System.Collections.Generic.List[string]
  $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface })
  if ($adapters.Count -eq 0) { throw 'Nincs aktív hálókártya.' }
  foreach ($a in $adapters) {
    $cur = @()
    try { $cur = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4).ServerAddresses) } catch {}
    $lines.Add(('{0}|{1}|{2}' -f $a.Name, $a.ifIndex, ($cur -join ','))) | Out-Null
    Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $servers
  }
  Set-OwnedTweak 'dns' @() @{ previous = ($lines -join "`n"); choice = $choice }
  Write-Log "DNS: $choice, $($adapters.Count) adapteren."
}
function Revert-Dns {
  $t = Get-Tweak 'dns'
  if ($null -eq $t -or -not $t['previous']) { throw 'Nincs mentett DNS.' }
  foreach ($line in ([string]$t['previous'] -split "`n")) {
    if ($line -notmatch '^[^|]+\|(\d+)\|(.*)$') { continue }
    $idx = [int]$Matches[1]
    $servers = @($Matches[2].Split(',') | Where-Object { $_ })
    if ($servers.Count -eq 0) { Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses }
    else { Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $servers }
  }
  Clear-Tweak 'dns'
  Write-Log 'DNS visszaállítva.'
}
function Get-BiosAdvice($hw) {
  $bits = New-Object System.Collections.Generic.List[string]
  if ($hw.cpu -match 'Ryzen|AMD') { $bits.Add('AMD processzor: a BIOS-ban Precision Boost Overdrive és a memória XMP vagy DOCP profilja.') }
  elseif ($hw.cpu -match 'Intel') { $bits.Add('Intel processzor: a BIOS-ban a memória XMP profilja, és ha van, a Multi-Core Enhancement.') }
  else { $bits.Add('A processzor órajelét a BIOS kezeli, a VOLT Windows felől a 100%-os energiasémát tudja.') }
  if ($hw.gpu -match 'NVIDIA|GeForce') { $bits.Add('NVIDIA kártya: a VOLT a gyári fogyasztási plafont és a dinamikus P-state-et állítja. Plusz órajelet nem ír, mert kártyánként más a stabil határ.') }
  elseif ($hw.gpu -match 'Radeon|AMD') { $bits.Add('AMD videókártya: az órát az Adrenalin kezeli. A VOLT a processzort, a prioritást és a hálózatot állítja.') }
  elseif ($hw.gpu -match 'Intel') { $bits.Add('Intel videó: a VOLT a processzor-energiát és a hálózatot állítja.') }
  $bits.Add('Resizable BAR és Above 4G Decoding a BIOS-ban van, ha az alaplap és a kártya támogatja. A chipet a VOLT sem ezen, sem másik gépen nem írja.')
  return $bits -join ' '
}
function Build-Bios {
  $script:PageTitle.Text = 'BIOS'
  $hw = Get-Hardware
  $date = $hw.biosDate
  try { if ($date) { $date = [Management.ManagementDateTimeConverter]::ToDateTime($date).ToString('yyyy-MM-dd') } } catch {}
  $info = New-Object System.Windows.Forms.Label
  $info.Tag = 'wide'
  $info.Height = 150
  $info.Font = $font
  $info.ForeColor = $fg
  $info.Text = @(
    "Alaplap: $($hw.board)",
    "BIOS gyártó: $($hw.biosVendor)",
    "BIOS verzió: $($hw.biosVer)",
    "BIOS dátum: $date",
    "Memória órajel most: $($hw.ramSpeed) MHz",
    "Ezt mindig az aktuális gépről olvassa. Másik PC-n annak az alaplapját mutatja."
  ) -join [Environment]::NewLine
  $script:Content.Controls.Add($info)
  Build-Card $script:Content 'PCIe és USB alvás ki' 'A jelenlegi energiasémán kikapcsolja a PCI Express alvóállapotot és az USB szelektív felfüggesztést.' (Owned-Label 'aspm' 'Energiatakarékos alvás') 'Kikapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Kapcsoljam ki a PCIe és USB alvóállapotot a jelenlegi sémán?')) { return }
    $scheme = (Get-ActiveScheme).guid
    Set-SchemeValue $scheme 'sub_pciex' 'ASPM' 0
    Set-SchemeValue $scheme '2a737441-1930-4402-8d77-b2bebba308a3' '48e6b7a6-50f5-4782-a5d4-53bb8f07e226' 0
    powercfg.exe /setactive $scheme | Out-Null
    Set-OwnedTweak 'aspm' @() @{ scheme = $scheme }
    Write-Log 'PCIe ASPM és USB felfüggesztés kikapcsolva ezen a sémán.'
  } { Clear-Tweak 'aspm'; Write-Log 'A jelölést töröltem. A korábbi energiaséma visszaállítása hozza vissza az értékeket.' }
  $note = New-Object System.Windows.Forms.Label
  $note.Tag = 'wide'
  $note.Height = 90
  $note.Font = $fontSmall
  $note.ForeColor = $muted
  $note.Text = (Get-BiosAdvice $hw)
  $script:Content.Controls.Add($note)
}

function Build-Boost {
  $script:PageTitle.Text = 'Boost'
  $hw = Get-Hardware
  $intro = New-Object System.Windows.Forms.Label
  $intro.Tag = 'wide'
  $intro.Height = 48
  $intro.Font = $font
  $intro.ForeColor = $fg
  $intro.Text = "Most ezt látom: $($hw.cpu)  ·  $($hw.gpu). A csomag ezen a gépen fut, nem egy bemásolt konfiguráció."
  $script:Content.Controls.Add($intro)
  $gpuLive = Get-GpuLive
  $clock = if ($gpuLive) { "$($gpuLive.core) MHz  ·  $($gpuLive.temp) °C  ·  $($gpuLive.draw)/$($gpuLive.max) W" } else { 'nvidia-smi nincs, a kártya órajelét a gyártó programja mutatja' }
  Build-Card $script:Content 'Játék prioritás' 'Az előtérben lévő program hosszabb időszeletet kap, a játék MMCSS profilja magas. Ez a szokásos játékos prioritás, nem egy találomra írt szám.' (Owned-Label 'mmcss' 'Win32PrioritySeparation 38') 'Bekapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Átállítsam a játék prioritást és az MMCSS profilt?')) { return }
    Enable-Mmcss
  } { Revert-Id 'mmcss'; Write-Log 'Prioritás és MMCSS visszaállítva.' }
  Build-Card $script:Content 'GPU fogyasztási plafon' 'A kártya saját gyári maximuma, nem egy fix watt. Újraindításig megmarad.' (Owned-Label 'gpupower' $clock) 'Plafon' 'Vissza' { Set-GpuPowerMax } { Restore-GpuPower }
  Build-Card $script:Content 'NVIDIA P-state ki' 'Ha NVIDIA van a gépben, a meghajtó nem lépteti le a kártyát. AMD vagy Intel kártyán ez a gomb hibát ír, és nem nyúl semmihez.' (Owned-Label 'nvpstate' 'Csak NVIDIA meghajtó') 'Bekapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Kikapcsoljam az NVIDIA dinamikus P-state-et? Újraindítás kellhet.')) { return }
    Enable-NvidiaPstate
  } { Revert-Id 'nvpstate'; Write-Log 'NVIDIA P-state visszaállítva.' }
  $dnsNow = Get-Tweak 'dns'
  $dnsText = if ($dnsNow -and $dnsNow['choice']) { "Most: $($dnsNow['choice'])" } else { 'Most a rendszer vagy a router DNS-e' }
  Build-Card $script:Content 'DNS Cloudflare' '1.1.1.1 és 1.0.0.1 minden aktív adapteren. A korábbit elmenti.' $(if ($dnsNow -and $dnsNow['choice'] -eq 'cloudflare') { "BE|Megmarad az X után is|$dnsText" } else { "KI|Megmarad az X után is|$dnsText" }) 'Beállít' 'Vissza' {
    if (-not (Confirm-Ask 'A Cloudflare DNS-t állítsam be az aktív adapterekre?')) { return }
    Set-ChosenDns 'cloudflare'
  } { Revert-Dns }
  Build-Card $script:Content 'DNS Google' '8.8.8.8 és 8.8.4.4. Ugyanígy menti a régit.' $(if ($dnsNow -and $dnsNow['choice'] -eq 'google') { "BE|Megmarad az X után is|$dnsText" } else { "KI|Megmarad az X után is|$dnsText" }) 'Beállít' 'Vissza' {
    if (-not (Confirm-Ask 'A Google DNS-t állítsam be az aktív adapterekre?')) { return }
    Set-ChosenDns 'google'
  } { Revert-Dns }
  Build-Card $script:Content 'DNS Quad9' '9.9.9.9 és 149.112.112.112.' $(if ($dnsNow -and $dnsNow['choice'] -eq 'quad9') { "BE|Megmarad az X után is|$dnsText" } else { "KI|Megmarad az X után is|$dnsText" }) 'Beállít' 'Vissza' {
    if (-not (Confirm-Ask 'A Quad9 DNS-t állítsam be az aktív adapterekre?')) { return }
    Set-ChosenDns 'quad9'
  } { Revert-Dns }
}

function Build-Clean {
  $script:PageTitle.Text = 'Takarítás'
  Build-Card $script:Content 'Háttérprogramok becsukása' 'Discord, Spotify, Epic és a Xbox Game Bar bezárása, ha futnak. Nem törli őket.' 'Csak a futó példány' 'Becsuk' '' {
    if (-not (Confirm-Ask 'Bezárjam a Discördöt, a Spotifyt, az Epicet és a Game Bart?')) { return }
    $names = @('Discord', 'Spotify', 'EpicGamesLauncher', 'GameBar', 'GameBarFTServer')
    $n = 0
    foreach ($name in $names) {
      $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
      foreach ($p in $procs) { try { $p.CloseMainWindow() | Out-Null; $n++ } catch {} }
    }
    Write-Log "$n ablaknak küldtem bezárást."
  } { }
  $svc = Get-Service -Name 'SysMain' -ErrorAction SilentlyContinue
  $svcText = if ($svc) { "SysMain: $($svc.Status)" } else { 'SysMain nem található' }
  Build-Card $script:Content 'SysMain szüneteltetése' 'SSD-n gyakran felesleges. HDD-n hagyd békén.' (Owned-Label 'sysmain' $svcText) 'Szünet' 'Vissza' {
    if (-not $svc) { throw 'A SysMain nincs a gépeden.' }
    $existing = Get-Tweak 'sysmain'
    if ($existing -and $existing['applied']) { throw 'Már szünetel.' }
    $w = Get-CimInstance Win32_Service -Filter "Name='SysMain'"
    Set-Service -Name 'SysMain' -StartupType Manual
    Stop-Service -Name 'SysMain' -Force -ErrorAction SilentlyContinue
    Set-OwnedTweak 'sysmain' @() @{ previous = [string]$w.StartMode }
    Write-Log 'SysMain szüneteltetve.'
  } {
    $t = Get-Tweak 'sysmain'
    if ($null -eq $t -or -not $t['previous']) { throw 'Nincs mit visszaállítani.' }
    $mode = switch ($t['previous']) { 'Auto' { 'Automatic' } 'Disabled' { 'Disabled' } default { 'Manual' } }
    Set-Service -Name 'SysMain' -StartupType $mode
    if ($t['previous'] -eq 'Auto') { Start-Service -Name 'SysMain' -ErrorAction SilentlyContinue }
    Clear-Tweak 'sysmain'
    Write-Log 'SysMain visszaállítva.'
  }
  Build-Card $script:Content 'Ideiglenes fájlok' 'A saját Temp mappádat és a Windows Temp mappát üríti.' 'A használt fájlokat kihagyja' 'Takarítás' '' {
    if (-not (Confirm-Ask 'Töröljem az ideiglenes fájlokat?')) { return }
    $n = 0; $s = 0
    foreach ($path in @($env:TEMP, (Join-Path $env:SystemRoot 'Temp'))) {
      if (-not (Test-Path -LiteralPath $path)) { continue }
      Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue | ForEach-Object {
        try { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction Stop; $n++ } catch { $s++ }
      }
    }
    Write-Log "Ideiglenes fájlok: $n törölve, $s kihagyva."
    Show-Info "Törölve: $n. Meghagyva, mert használatban volt: $s."
  } { }
  Build-Card $script:Content 'Lomtár' 'Ami a lomtárban van, utána innen nem hozható vissza.' 'Végleges' 'Ürítés' '' {
    if (-not (Confirm-Ask 'Kiürítsem a lomtárat? Ez végleges.')) { return }
    Clear-RecycleBin -Force -ErrorAction SilentlyContinue
    Write-Log 'Lomtár ürítve.'
  } { }
}

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
$form = New-Object System.Windows.Forms.Form
$form.Text = 'VOLT'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(1180, 780)
$form.MinimumSize = New-Object System.Drawing.Size(980, 640)
$form.BackColor = $bg
$form.ForeColor = $fg
$form.Font = $font

$side = New-Object System.Windows.Forms.Panel
$side.Dock = 'Left'
$side.Width = 210
$side.BackColor = $sideBg
$form.Controls.Add($side)
$brand = New-Object System.Windows.Forms.Label
$brand.Text = 'VOLT'
$brand.Font = $fontTitle
$brand.ForeColor = $pink
$brand.Location = New-Object System.Drawing.Point(22, 18)
$brand.AutoSize = $true
$side.Controls.Add($brand)
$sub = New-Object System.Windows.Forms.Label
$sub.Text = 'saját Windows-hangoló'
$sub.Font = $fontSmall
$sub.ForeColor = $muted
$sub.Location = New-Object System.Drawing.Point(24, 52)
$sub.AutoSize = $true
$side.Controls.Add($sub)

$navItems = @(
  @{ id = 'home'; label = 'A géped' },
  @{ id = 'power'; label = 'Energia' },
  @{ id = 'games'; label = 'Játékok' },
  @{ id = 'hardware'; label = 'Hardver' },
  @{ id = 'boost'; label = 'Boost' },
  @{ id = 'net'; label = 'Hálózat' },
  @{ id = 'bios'; label = 'BIOS' },
  @{ id = 'clean'; label = 'Takarítás' }
)
$y = 100
foreach ($item in $navItems) {
  $nb = New-Object System.Windows.Forms.Button
  $nb.Text = $item.label
  $nb.Tag = [string]$item.id
  $nb.FlatStyle = 'Flat'
  $nb.FlatAppearance.BorderSize = 0
  $nb.TextAlign = 'MiddleLeft'
  $nb.Font = $fontBold
  $nb.ForeColor = $fg
  $nb.BackColor = $sideBg
  $nb.Location = New-Object System.Drawing.Point(12, $y)
  $nb.Size = New-Object System.Drawing.Size(186, 40)
  $nb.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
  $nb.Cursor = 'Hand'
  $nb.Add_Click({ Show-Page ([string]$this.Tag) })
  $side.Controls.Add($nb)
  $script:NavButtons[[string]$item.id] = $nb
  $y += 46
}

$main = New-Object System.Windows.Forms.Panel
$main.Dock = 'Fill'
$main.BackColor = $bg
$main.Padding = New-Object System.Windows.Forms.Padding(18, 14, 18, 8)
$form.Controls.Add($main)
$main.BringToFront()
$script:PageTitle = New-Object System.Windows.Forms.Label
$script:PageTitle.Text = 'A géped'
$script:PageTitle.Font = $fontTitle
$script:PageTitle.ForeColor = $fg
$script:PageTitle.Dock = 'Top'
$script:PageTitle.Height = 44
$main.Controls.Add($script:PageTitle)
$logWrap = New-Object System.Windows.Forms.Panel
$logWrap.Dock = 'Bottom'
$logWrap.Height = 110
$logWrap.BackColor = $bg
$main.Controls.Add($logWrap)
$logLabel = New-Object System.Windows.Forms.Label
$logLabel.Text = 'Napló'
$logLabel.Font = $fontSmall
$logLabel.ForeColor = $muted
$logLabel.Dock = 'Top'
$logLabel.Height = 20
$logWrap.Controls.Add($logLabel)
$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true
$script:LogBox.ReadOnly = $true
$script:LogBox.ScrollBars = 'Vertical'
$script:LogBox.Dock = 'Fill'
$script:LogBox.BackColor = $sideBg
$script:LogBox.ForeColor = $fg
$script:LogBox.BorderStyle = 'FixedSingle'
$script:LogBox.Font = $fontSmall
$logWrap.Controls.Add($script:LogBox)
$script:LogBox.BringToFront()
$script:Content = New-Object System.Windows.Forms.FlowLayoutPanel
$script:Content.Dock = 'Fill'
$script:Content.FlowDirection = 'LeftToRight'
$script:Content.WrapContents = $true
$script:Content.AutoScroll = $true
$script:Content.BackColor = $bg
$main.Controls.Add($script:Content)
$script:Content.BringToFront()
$script:Content.Add_SizeChanged({ Place-Content })

$script:OnCardClick = {
  $fn = $this.Tag
  if ($fn -is [scriptblock]) { Invoke-Safe $fn }
  if ($script:Content -and $script:CurrentPage -ne 'games') {
    $script:Content.BeginInvoke([action]{ Show-Page $script:CurrentPage })
  }
}
$script:Tick = 0
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
  $script:Tick++
  if ($script:TimerOn) {
    $cur = [uint32]0
    try { [VoltNative]::NtSetTimerResolution(5000, $true, [ref]$cur) | Out-Null } catch {}
  }
  if (($script:Tick % 2) -eq 0) {
    $cpu = Get-CpuPercent
    $script:CpuHist = @($script:CpuHist | Select-Object -Skip 1) + $cpu
    if ($script:Chart) { $script:Chart.Invalidate() }
    $state = Get-State
    foreach ($name in @($state.watch)) {
      if ($name) { Set-GamePriority $name | Out-Null }
    }
  }
})
$timer.Start()
$script:AllowExit = $false
$script:ToldTray = $false
$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = [System.Drawing.SystemIcons]::Application
$script:Tray.Visible = $true
$script:Tray.Text = 'VOLT fut'
$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$openItem = $trayMenu.Items.Add('Megnyitás')
$exitItem = $trayMenu.Items.Add('Kilépés')
$openItem.Add_Click({ $form.Show(); $form.WindowState = 'Normal'; $form.Activate() })
$exitItem.Add_Click({ $script:AllowExit = $true; $form.Close() })
$script:Tray.ContextMenuStrip = $trayMenu
$script:Tray.Add_DoubleClick({ $form.Show(); $form.WindowState = 'Normal'; $form.Activate() })
$form.Add_FormClosing({
  param($sender, $e)
  if (-not $script:AllowExit) {
    $e.Cancel = $true
    $form.Hide()
    if (-not $script:ToldTray) {
      $script:Tray.BalloonTipTitle = 'VOLT'
      $script:Tray.BalloonTipText = 'A háttérben fut. Az időzítő és a játékfigyelés így marad. Kilépés: jobb klikk, Kilépés.'
      $script:Tray.ShowBalloonTip(3000)
      $script:ToldTray = $true
    }
    Write-Log 'Az ablak a tálcára került. A VOLT tovább fut.'
  } else {
    $timer.Stop()
    if ($script:TimerOn) {
      $cur = [uint32]0
      try { [VoltNative]::NtSetTimerResolution(5000, $false, [ref]$cur) | Out-Null } catch {}
    }
    $script:Tray.Visible = $false
    $script:Tray.Dispose()
  }
})

Write-Log 'VOLT elindult. A zöld BE a bekapcsolt tétel. Az X a tálcára teszi, nem állítja le.'
Show-Page 'home'
[System.Windows.Forms.Application]::Run($form)
