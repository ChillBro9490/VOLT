# VOLT 1.0 — saját Windows-hangoló. Nem kapcsol ki vedelmet, tuzfalat, frissitest.
#Requires -Version 5.1
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

try {
  Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class VoltNative {
  [DllImport("user32.dll")]
  public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll", SetLastError=true)]
  public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, uint[] pvParam, uint fWinIni);
}
"@
  [VoltNative]::SetProcessDPIAware() | Out-Null
} catch {}

function Show-Info([string]$text) {
  [System.Windows.Forms.MessageBox]::Show($text, 'VOLT', 'OK', 'Information') | Out-Null
}
function Show-Warn([string]$text) {
  [System.Windows.Forms.MessageBox]::Show($text, 'VOLT', 'OK', 'Warning') | Out-Null
}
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
  } catch {
    Show-Warn "A VOLT csak rendszergazdaként tud módosítani a gépeden. Az UAC ablakban válaszd az Igen-t."
  }
  exit
}

$StateDir = Join-Path $env:ProgramData 'VOLT'
$StateFile = Join-Path $StateDir 'state.json'
New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

function ConvertTo-Hashtable($obj) {
  if ($null -eq $obj) { return $null }
  if ($obj -is [string] -or $obj -is [ValueType]) { return $obj }
  if ($obj -is [System.Collections.IDictionary]) {
    $h = @{}
    foreach ($k in @($obj.Keys)) { $h[[string]$k] = ConvertTo-Hashtable $obj[$k] }
    return $h
  }
  if ($obj -is [System.Management.Automation.PSCustomObject]) {
    $h = @{}
    foreach ($p in $obj.PSObject.Properties) { $h[[string]$p.Name] = ConvertTo-Hashtable $p.Value }
    return $h
  }
  if ($obj -is [System.Collections.IEnumerable]) {
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($item in $obj) { $list.Add((ConvertTo-Hashtable $item)) }
    return $list.ToArray()
  }
  return $obj
}

function Get-State {
  if (-not (Test-Path -LiteralPath $StateFile)) { return @{ tweaks = @{} } }
  try {
    $json = [System.IO.File]::ReadAllText($StateFile)
    if ([string]::IsNullOrWhiteSpace($json)) { return @{ tweaks = @{} } }
    $ht = ConvertTo-Hashtable ($json | ConvertFrom-Json)
    if ($null -eq $ht -or -not ($ht -is [System.Collections.IDictionary])) { return @{ tweaks = @{} } }
    if (-not $ht.Contains('tweaks') -or $null -eq $ht['tweaks']) { $ht['tweaks'] = @{} }
    foreach ($key in @($ht['tweaks'].Keys)) {
      $t = $ht['tweaks'][$key]
      if ($null -eq $t) { continue }
      $entries = $t['entries']
      if ($null -eq $entries) {
        $t['entries'] = @()
      } elseif ($entries -is [System.Collections.IDictionary]) {
        $t['entries'] = @($entries)
      }
    }
    return $ht
  } catch {
    return @{ tweaks = @{} }
  }
}

function Set-State($state) {
  $json = $state | ConvertTo-Json -Depth 12
  [System.IO.File]::WriteAllText($StateFile, $json, (New-Object System.Text.UTF8Encoding $false))
}

function Get-Tweak([string]$id) {
  $state = Get-State
  if ($state.tweaks.Contains($id)) { return $state.tweaks[$id] }
  return $null
}

function Open-HiveKey([string]$path, [bool]$writable) {
  if ($path -notmatch '^(HKCU|HKLM):\\(.+)$') { throw "Rossz utvonal: $path" }
  $hive = if ($Matches[1] -eq 'HKCU') { [Microsoft.Win32.Registry]::CurrentUser } else { [Microsoft.Win32.Registry]::LocalMachine }
  $sub = $Matches[2]
  if ($writable) { return $hive.CreateSubKey($sub) }
  return $hive.OpenSubKey($sub, $false)
}

function Read-Reg([string]$path, [string]$name) {
  $key = $null
  try { $key = Open-HiveKey $path $false } catch { return @{ existed = $false } }
  if ($null -eq $key) { return @{ existed = $false } }
  try {
    $names = @($key.GetValueNames())
    if ($names -notcontains $name) { return @{ existed = $false } }
    return @{
      existed = $true
      value = $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      kind = $key.GetValueKind($name).ToString()
    }
  } finally { $key.Close() }
}

function Write-Reg([string]$path, [string]$name, $value, [string]$kind) {
  $key = Open-HiveKey $path $true
  try {
    switch ($kind) {
      'DWord' {
        $dword = [int]([uint32]$value)
        $key.SetValue($name, $dword, [Microsoft.Win32.RegistryValueKind]::DWord)
      }
      'QWord' { $key.SetValue($name, [int64]$value, [Microsoft.Win32.RegistryValueKind]::QWord) }
      'ExpandString' { $key.SetValue($name, [string]$value, [Microsoft.Win32.RegistryValueKind]::ExpandString) }
      default { $key.SetValue($name, [string]$value, [Microsoft.Win32.RegistryValueKind]::String) }
    }
  } finally { $key.Close() }
}

function Remove-Reg([string]$path, [string]$name) {
  $key = $null
  try { $key = Open-HiveKey $path $true } catch { return }
  if ($null -eq $key) { return }
  try {
    if (@($key.GetValueNames()) -contains $name) { $key.DeleteValue($name, $false) }
  } finally { $key.Close() }
}

function Capture-Reg([string]$path, [string]$name) {
  $info = Read-Reg $path $name
  return @{
    path = $path
    name = $name
    existed = [bool]$info.existed
    kind = $(if ($info.existed) { [string]$info.kind } else { $null })
    value = $(if ($info.existed) { $info.value } else { $null })
  }
}

function Restore-Entries($entries) {
  foreach ($e in @($entries)) {
    if ($null -eq $e) { continue }
    if (-not $e['existed']) {
      Remove-Reg $e['path'] $e['name']
    } else {
      Write-Reg $e['path'] $e['name'] $e['value'] $e['kind']
    }
  }
}

function Set-OwnedTweak([string]$id, $entries, $extra) {
  $state = Get-State
  $bag = @{ applied = $true; entries = @($entries) }
  if ($extra) {
    foreach ($k in @($extra.Keys)) { $bag[$k] = $extra[$k] }
  }
  $state.tweaks[$id] = $bag
  Set-State $state
}

function Clear-Tweak([string]$id) {
  $state = Get-State
  if ($state.tweaks.Contains($id)) { $state.tweaks.Remove($id) }
  Set-State $state
}

function Apply-Registry([string]$id, $changes) {
  $existing = Get-Tweak $id
  if ($existing -and $existing['applied']) {
    throw 'Ez már be van kapcsolva. Először állítsd vissza, ha más értéket szeretnél.'
  }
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
  $guid = $null
  $name = 'ismeretlen'
  if ($out -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') { $guid = $Matches[1] }
  if ($out -match '\((.+)\)') { $name = $Matches[1].Trim() }
  return @{ guid = $guid; name = $name }
}

function Resolve-Scheme([string]$guid) {
  $list = powercfg.exe /list | Out-String
  if ($list -match $guid) { return $guid }
  $out = powercfg.exe -duplicatescheme $guid | Out-String
  $matches = [regex]::Matches($out, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
  if ($matches.Count -gt 0) { return $matches[$matches.Count - 1].Value }
  throw 'Ez az energiaséma nem érhető el ezen a Windows-on.'
}

function Set-MouseAccel([int]$t1, [int]$t2, [int]$speed) {
  Write-Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed' "$speed" 'String'
  Write-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' "$t1" 'String'
  Write-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' "$t2" 'String'
  $arr = [uint32[]]@([uint32]$t1, [uint32]$t2, [uint32]$speed)
  [VoltNative]::SystemParametersInfo(4, 0, $arr, 3) | Out-Null
}

function Get-MachineInfo {
  $os = Get-CimInstance Win32_OperatingSystem
  $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
  $cs = Get-CimInstance Win32_ComputerSystem
  $gpu = Get-CimInstance Win32_VideoController | Select-Object -First 1
  $ram = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
  $scheme = Get-ActiveScheme
  return @(
    "Gep: $($cs.Manufacturer) $($cs.Model)",
    "Rendszer: $($os.Caption) $($os.OSArchitecture)",
    "Processzor: $($cpu.Name)",
    "Memoria: $ram GB",
    "Videokartya: $($gpu.Name)",
    "Energiaséma: $($scheme.name)"
  )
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
  try {
    & $action
  } catch {
    $m = $_.Exception.Message
    Write-Log "Hiba: $m"
    Show-Warn $m
  }
}

$bg = [System.Drawing.Color]::FromArgb(18, 17, 14)
$panel = [System.Drawing.Color]::FromArgb(28, 27, 23)
$card = [System.Drawing.Color]::FromArgb(36, 34, 29)
$line = [System.Drawing.Color]::FromArgb(68, 62, 52)
$fg = [System.Drawing.Color]::FromArgb(243, 239, 230)
$muted = [System.Drawing.Color]::FromArgb(176, 166, 148)
$accent = [System.Drawing.Color]::FromArgb(228, 161, 90)
$ink = [System.Drawing.Color]::FromArgb(26, 20, 12)
$ok = [System.Drawing.Color]::FromArgb(143, 191, 138)

$font = New-Object System.Drawing.Font('Segoe UI', 10)
$fontBold = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$fontTitle = New-Object System.Drawing.Font('Segoe UI', 18, [System.Drawing.FontStyle]::Bold)
$fontSmall = New-Object System.Drawing.Font('Segoe UI', 9)

function New-FlatButton([string]$text, [bool]$primary) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $text
  $b.FlatStyle = 'Flat'
  $b.Font = $fontBold
  $b.Height = 36
  $b.Width = 148
  $b.Cursor = 'Hand'
  $b.FlatAppearance.BorderSize = 1
  if ($primary) {
    $b.BackColor = $accent
    $b.ForeColor = $ink
    $b.FlatAppearance.BorderColor = $accent
  } else {
    $b.BackColor = $panel
    $b.ForeColor = $fg
    $b.FlatAppearance.BorderColor = $line
  }
  return $b
}

$script:Content = $null
$script:PageTitle = $null
$script:NavButtons = @{}

function Build-Card($parent, [string]$title, [string]$body, [string]$status, [string]$applyText, [string]$revertText, [scriptblock]$onApply, [scriptblock]$onRevert) {
  $box = New-Object System.Windows.Forms.Panel
  $box.Height = 132
  $box.BackColor = $card
  $box.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
  $box.Padding = New-Object System.Windows.Forms.Padding(16)

  $t = New-Object System.Windows.Forms.Label
  $t.Text = $title
  $t.Font = $fontBold
  $t.ForeColor = $fg
  $t.AutoSize = $false
  $t.Location = New-Object System.Drawing.Point(16, 12)
  $t.Height = 22
  $box.Controls.Add($t)

  $d = New-Object System.Windows.Forms.Label
  $d.Text = $body
  $d.Font = $fontSmall
  $d.ForeColor = $muted
  $d.AutoSize = $false
  $d.Location = New-Object System.Drawing.Point(16, 36)
  $d.Height = 40
  $box.Controls.Add($d)

  $s = New-Object System.Windows.Forms.Label
  $s.Text = $status
  $s.Font = $fontSmall
  $s.ForeColor = $ok
  $s.AutoSize = $false
  $s.Location = New-Object System.Drawing.Point(16, 88)
  $s.Height = 28
  $box.Controls.Add($s)

  $apply = New-FlatButton $applyText $true
  $apply.Anchor = 'Top,Right'
  $revert = New-FlatButton $revertText $false
  $revert.Anchor = 'Top,Right'
  $doApply = $onApply
  $doRevert = $onRevert
  $apply.Tag = $doApply
  $revert.Tag = $doRevert
  if (-not [string]::IsNullOrWhiteSpace($applyText)) {
    $apply.Add_Click($script:OnCardClick)
  } else {
    $apply.Visible = $false
  }
  if (-not [string]::IsNullOrWhiteSpace($revertText)) {
    $revert.Add_Click($script:OnCardClick)
  } else {
    $revert.Visible = $false
  }
  $box.Controls.Add($apply)
  $box.Controls.Add($revert)

  $layout = {
    param($sender, $e)
    $w = $sender.Width
    $sender.Controls[0].Width = $w - 340
    $sender.Controls[1].Width = $w - 32
    $sender.Controls[2].Width = [Math]::Max(80, $w - 340)
    $applyBtn = $sender.Controls[3]
    $revertBtn = $sender.Controls[4]
    if ($applyBtn.Visible -and $revertBtn.Visible) {
      $applyBtn.Location = New-Object System.Drawing.Point(($w - 164), 84)
      $revertBtn.Location = New-Object System.Drawing.Point(($w - 320), 84)
    } elseif ($applyBtn.Visible) {
      $applyBtn.Location = New-Object System.Drawing.Point(($w - 164), 84)
    } else {
      $revertBtn.Location = New-Object System.Drawing.Point(($w - 164), 84)
    }
  }
  $box.Add_SizeChanged($layout)
  $parent.Controls.Add($box)
  return $box
}

function Owned-Label([string]$id, [string]$live) {
  $t = Get-Tweak $id
  if ($t -and $t['applied']) { return "$live  ·  VOLT módosította, visszaállítható" }
  return $live
}

function Show-Page([string]$id) {
  $script:CurrentPage = $id
  $script:Content.SuspendLayout()
  $script:Content.Controls.Clear()
  foreach ($k in @($script:NavButtons.Keys)) {
    $btn = $script:NavButtons[$k]
    if ($k -eq $id) { $btn.BackColor = $card; $btn.ForeColor = $accent }
    else { $btn.BackColor = $panel; $btn.ForeColor = $fg }
  }
  switch ($id) {
    'home' { Build-Home }
    'power' { Build-Power }
    'game' { Build-Game }
    'feel' { Build-Feel }
    'net' { Build-Net }
    'clean' { Build-Clean }
  }
  $script:Content.ResumeLayout()
  foreach ($c in @($script:Content.Controls)) { $c.Width = $script:Content.ClientSize.Width - 28 }
}

function Build-Home {
  $script:PageTitle.Text = 'A géped'
  $lines = Get-MachineInfo
  $info = New-Object System.Windows.Forms.Label
  $info.Text = ($lines -join [Environment]::NewLine)
  $info.Font = $font
  $info.ForeColor = $fg
  $info.AutoSize = $false
  $info.Height = 150
  $info.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
  $script:Content.Controls.Add($info)

  $note = New-Object System.Windows.Forms.Label
  $note.Text = "A VOLT a saját programod. Először készíts visszaállítási pontot. A Windows Védelmet, a tűzfalat, a SmartScreen-t és a Windows Update-et szándékosan nem kapcsolja ki, BIOS-t nem ír."
  $note.Font = $fontSmall
  $note.ForeColor = $muted
  $note.AutoSize = $false
  $note.Height = 52
  $script:Content.Controls.Add($note)

  Build-Card $script:Content 'Visszaállítási pont' 'Egy Windows visszaállítási pontot készít, mielőtt bármit átállítasz.' 'Ajánlott első lépés' 'Létrehozás' 'Pontok' {
    if (-not (Confirm-Ask 'Készítsek egy visszaállítási pontot most?')) { return }
    try { Enable-ComputerRestore -Drive "$($env:SystemDrive)\" } catch {}
    try {
      New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' -Name 'SystemRestorePointCreationFrequency' -Value 0 -PropertyType DWord -Force | Out-Null
    } catch {}
    Checkpoint-Computer -Description 'VOLT visszaállítási pont' -RestorePointType 'MODIFY_SETTINGS'
    Write-Log 'Visszaállítási pont kész.'
    Show-Info 'Visszaállítási pont elkészült.'
  } {
    Start-Process "$env:SystemRoot\System32\rstrui.exe"
    Write-Log 'Megnyitottam a rendszer-visszaállítást.'
  }

  Build-Card $script:Content 'Minden VOLT-módosítás vissza' 'Minden olyan állítást visszaad, amit ebből a programból kapcsoltál be.' 'A naplóban látszik, mi történt' '' 'Mindet vissza' { } {
    if (-not (Confirm-Ask 'Visszaállítsam az összes VOLT által mentett módosítást?')) { return }
    $state = Get-State
    $ids = @($state.tweaks.Keys)
    foreach ($tid in $ids) {
      $t = $state.tweaks[$tid]
      if ($tid -eq 'power' -and $t['previous']) {
        powercfg.exe /setactive $t['previous'] | Out-Null
      }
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
    Set-State @{ tweaks = @{} }
    Write-Log 'Minden mentett VOLT-módosítás visszaállítva.'
    Show-Info 'Visszaállítottam, amit a VOLT mentett. A GPU-ütemezés csak újraindítás után változik.'
  }
}

function Build-Power {
  $script:PageTitle.Text = 'Energia'
  $scheme = Get-ActiveScheme
  $live = "Most: $($scheme.name)"
  Build-Card $script:Content 'Kiegyensúlyozott' 'A Windows alap energiasémája. Csendesebb, kevesebbet fogyaszt.' $live 'Ezt használom' 'Vissza' {
    Set-PowerChoice 'balanced'
  } { Revert-Power }
  Build-Card $script:Content 'Nagy teljesítmény' 'A processzor kevésbé alszik el. Asztali gépen ez a szokásos játékos séma.' (Owned-Label 'power' $live) 'Ezt használom' 'Vissza' {
    Set-PowerChoice 'high'
  } { Revert-Power }
  Build-Card $script:Content 'Maximális teljesítmény' 'Még kevesebb energiatakarékosság. Laptopon gyorsabban meríti az akkut.' (Owned-Label 'power' $live) 'Ezt használom' 'Vissza' {
    Set-PowerChoice 'ultimate'
  } { Revert-Power }
}

function Set-PowerChoice([string]$mode) {
  $names = @{ balanced = 'Kiegyensúlyozott'; high = 'Nagy teljesítmény'; ultimate = 'Maximális teljesítmény' }
  if (-not (Confirm-Ask "Átállítom az energiasémát erre: $($names[$mode])?")) { return }
  $guid = switch ($mode) {
    'balanced' { '381b4222-f694-41f0-9685-ff5bb260df2e' }
    'high' { '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' }
    'ultimate' { 'e9a42b02-d5df-448d-aa00-03f14749eb61' }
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

function Build-Game {
  $script:PageTitle.Text = 'Játék'
  $gm = Read-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled'
  $gmText = if ($gm.existed -and [int]$gm.value -eq 1) { 'Játékmód: be' } else { 'Játékmód: ki vagy alap' }
  Build-Card $script:Content 'Windows játékmód' 'A Windows saját játékmódja. Játék közben a háttérfeladatokat hátrébb sorolja.' (Owned-Label 'gamemode' $gmText) 'Bekapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Bekapcsoljam a Windows játékmódot?')) { return }
    Apply-Registry 'gamemode' @(
      @{ path = 'HKCU:\Software\Microsoft\GameBar'; name = 'AutoGameModeEnabled'; kind = 'DWord'; value = 1 },
      @{ path = 'HKCU:\Software\Microsoft\GameBar'; name = 'AllowAutoGameMode'; kind = 'DWord'; value = 1 }
    )
    Write-Log 'Játékmód bekapcsolva.'
  } { Revert-Id 'gamemode'; Write-Log 'Játékmód visszaállítva.' }

  $dvr = Read-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled'
  $dvrText = if ($dvr.existed -and [int]$dvr.value -eq 0) { 'Háttérfelvétel: ki' } else { 'Háttérfelvétel: alap' }
  Build-Card $script:Content 'Xbox háttérfelvétel ki' 'Kikapcsolja a háttérben futó játékfelvételt. A Windows Védelmet nem érinti.' (Owned-Label 'gamedvr' $dvrText) 'Kikapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Kikapcsoljam a háttérben futó játékfelvételt?')) { return }
    Apply-Registry 'gamedvr' @(
      @{ path = 'HKCU:\System\GameConfigStore'; name = 'GameDVR_Enabled'; kind = 'DWord'; value = 0 },
      @{ path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'; name = 'AppCaptureEnabled'; kind = 'DWord'; value = 0 }
    )
    Write-Log 'Háttérfelvétel kikapcsolva.'
  } { Revert-Id 'gamedvr'; Write-Log 'Háttérfelvétel visszaállítva.' }

  Build-Card $script:Content 'Teljes képernyős optimalizálás' 'A Windows ne írja felül a játék saját teljes képernyős módját. Új játék indításakor érvényesül.' (Owned-Label 'fse' 'Játékonként eltérő') 'Kikapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Állítsuk a teljes képernyős viselkedést a játék saját módjára?')) { return }
    Apply-Registry 'fse' @(
      @{ path = 'HKCU:\System\GameConfigStore'; name = 'GameDVR_FSEBehaviorMode'; kind = 'DWord'; value = 2 },
      @{ path = 'HKCU:\System\GameConfigStore'; name = 'GameDVR_HonorUserFSEBehaviorMode'; kind = 'DWord'; value = 1 }
    )
    Write-Log 'Teljes képernyős viselkedés átállítva.'
  } { Revert-Id 'fse'; Write-Log 'Teljes képernyős viselkedés visszaállítva.' }

  $hw = Read-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode'
  $hwText = if ($hw.existed -and [int]$hw.value -eq 2) { 'GPU-ütemezés: be (újraindítás kellhet)' } else { 'GPU-ütemezés: ki vagy alap' }
  Build-Card $script:Content 'Hardveres GPU-ütemezés' 'A videókártya ütemezi a saját munkáját. Csak újraindítás után látod a hatást.' (Owned-Label 'gpu' $hwText) 'Bekapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Bekapcsoljam a hardveres GPU-ütemezést? Utána újra kell indítani a gépet.')) { return }
    Apply-Registry 'gpu' @(
      @{ path = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'; name = 'HwSchMode'; kind = 'DWord'; value = 2 }
    )
    Write-Log 'GPU-ütemezés bekapcsolva. Újraindítás kell.'
    Show-Info 'Bekapcsoltam. Indítsd újra a gépet, hogy érvényesüljön.'
  } { Revert-Id 'gpu'; Write-Log 'GPU-ütemezés visszaállítva. Újraindítás kell.'; Show-Info 'Visszaállítottam. Indítsd újra a gépet.' }
}

function Build-Feel {
  $script:PageTitle.Text = 'Érzet'
  $ms = Read-Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed'
  $mouseText = if ($ms.existed -and [string]$ms.value -eq '0') { 'Egérgyorsítás: ki' } else { 'Egérgyorsítás: be vagy alap' }
  Build-Card $script:Content 'Egérgyorsítás ki' 'A kurzor távolsága nem függ a mozgás sebességétől. Célzáshoz ezt szokás kikapcsolni.' (Owned-Label 'mouse' $mouseText) 'Kikapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Kikapcsoljam az egérgyorsítást?')) { return }
    $existing = Get-Tweak 'mouse'
    if ($existing -and $existing['applied']) { throw 'Már ki van kapcsolva. Először állítsd vissza.' }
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

  $fx = Read-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting'
  $fxText = if ($fx.existed -and [int]$fx.value -eq 2) { 'Animációk: teljesítmény' } else { 'Animációk: Windows alap' }
  Build-Card $script:Content 'Kevesebb animáció' 'Ablakanimáció, feladat-előnézet és áthúzás egyszerűbb lesz. A tálca egy pillanatra újraindul.' (Owned-Label 'visual' $fxText) 'Teljesítmény' 'Vissza' {
    if (-not (Confirm-Ask 'Átállítom a vizuális effekteket teljesítményre. A tálca egy pillanatra eltűnik. Mehet?')) { return }
    Apply-Registry 'visual' @(
      @{ path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'; name = 'VisualFXSetting'; kind = 'DWord'; value = 2 },
      @{ path = 'HKCU:\Control Panel\Desktop\WindowMetrics'; name = 'MinAnimate'; kind = 'String'; value = '0' },
      @{ path = 'HKCU:\Control Panel\Desktop'; name = 'DragFullWindows'; kind = 'String'; value = '0' },
      @{ path = 'HKCU:\Control Panel\Desktop'; name = 'MenuShowDelay'; kind = 'String'; value = '0' },
      @{ path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; name = 'TaskbarAnimations'; kind = 'DWord'; value = 0 },
      @{ path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; name = 'ListviewAlphaSelect'; kind = 'DWord'; value = 0 },
      @{ path = 'HKCU:\Software\Microsoft\Windows\DWM'; name = 'EnableAeroPeek'; kind = 'DWord'; value = 0 }
    )
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 700
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
    Write-Log 'Vizuális effektek: teljesítmény.'
  } {
    Revert-Id 'visual'
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 700
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
    Write-Log 'Vizuális effektek visszaállítva.'
  }

  $svc = Get-Service -Name 'SysMain' -ErrorAction SilentlyContinue
  $svcText = if ($svc) { "SysMain: $($svc.Status) / $($svc.StartType)" } else { 'SysMain nem található' }
  Build-Card $script:Content 'SysMain szüneteltetése' 'A Windows előre betölti a gyakran használt programokat. SSD-n sokszor felesleges. HDD-n inkább hagyd bekapcsolva.' (Owned-Label 'sysmain' $svcText) 'Szünet' 'Vissza' {
    if (-not $svc) { throw 'A SysMain szolgáltatás nincs a gépeden.' }
    if (-not (Confirm-Ask 'Szüneteltessem a SysMain szolgáltatást? HDD-s gépen ez lassíthat.')) { return }
    $existing = Get-Tweak 'sysmain'
    if ($existing -and $existing['applied']) { throw 'Már szünetel. Először állítsd vissza.' }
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
}

function Build-Net {
  $script:PageTitle.Text = 'Hálózat'
  Build-Card $script:Content 'Nagle kikapcsolása' 'Az adapterek nem gyűjtik össze a kis csomagokat. Egyes játékoknál kisebb késleltetést adhat, nagy másolásnál nem mindig jobb.' (Owned-Label 'nagle' 'Csak a saját adaptereid') 'Kikapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Kikapcsoljam a Nagle-algoritmust a hálókártyákon?')) { return }
    $existing = Get-Tweak 'nagle'
    if ($existing -and $existing['applied']) { throw 'Már alkalmazva van. Először állítsd vissza.' }
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    $snap = New-Object System.Collections.Generic.List[object]
    $changes = New-Object System.Collections.Generic.List[object]
    Get-ChildItem $base | ForEach-Object {
      $p = Get-ItemProperty $_.PSPath
      $liveIp = $false
      if ($p.DhcpIPAddress -and [string]$p.DhcpIPAddress -ne '0.0.0.0') { $liveIp = $true }
      if ($p.IPAddress) {
        foreach ($ip in @($p.IPAddress)) { if ($ip -and $ip -ne '0.0.0.0') { $liveIp = $true } }
      }
      if (-not $liveIp) { return }
      $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\' + $_.PSChildName
      foreach ($n in @('TcpAckFrequency', 'TCPNoDelay')) {
        $snap.Add((Capture-Reg $path $n))
        $changes.Add(@{ path = $path; name = $n })
      }
    }
    if ($changes.Count -eq 0) { throw 'Nem találtam aktív hálókártyát.' }
    foreach ($c in $changes) { Write-Reg $c.path $c.name 1 'DWord' }
    Set-OwnedTweak 'nagle' $snap.ToArray() $null
    Write-Log 'Nagle kikapcsolva az aktív adaptereken.'
  } { Revert-Id 'nagle'; Write-Log 'Nagle visszaállítva.' }

  Build-Card $script:Content 'Hálózati fojtás' 'A Windows multimédia fojtása ne tartsa vissza a játék forgalmát. A tűzfalat nem kapcsolja ki.' (Owned-Label 'throttle' 'Multimedia profil') 'Kikapcsol' 'Vissza' {
    if (-not (Confirm-Ask 'Feloldjam a multimédia hálózati fojtást?')) { return }
    $existing = Get-Tweak 'throttle'
    if ($existing -and $existing['applied']) { throw 'Már alkalmazva van. Először állítsd vissza.' }
    $path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
    $snap = @(
      (Capture-Reg $path 'NetworkThrottlingIndex'),
      (Capture-Reg $path 'SystemResponsiveness')
    )
    Write-Reg $path 'NetworkThrottlingIndex' 4294967295 'DWord'
    Write-Reg $path 'SystemResponsiveness' 10 'DWord'
    Set-OwnedTweak 'throttle' $snap $null
    Write-Log 'Hálózati fojtás feloldva.'
  } { Revert-Id 'throttle'; Write-Log 'Hálózati fojtás visszaállítva.' }

  Build-Card $script:Content 'DNS-gyorsítótár ürítése' 'Elfelejti a régi címfeloldásokat. Oldalak és szerverek címe frissül. Nem állít semmit véglegesen.' 'Azonnali, nincs mit visszaállítani' 'Ürítés' '' {
    ipconfig.exe /flushdns | Out-Null
    Clear-DnsClientCache -ErrorAction SilentlyContinue
    Write-Log 'DNS-gyorsítótár ürítve.'
    Show-Info 'A DNS-gyorsítótár üres.'
  } { }
}

function Clear-Folder([string]$path) {
  $removed = 0
  $skipped = 0
  if (-not (Test-Path -LiteralPath $path)) { return @{ removed = 0; skipped = 0 } }
  Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue | ForEach-Object {
    try {
      Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction Stop
      $removed++
    } catch { $skipped++ }
  }
  return @{ removed = $removed; skipped = $skipped }
}

function Build-Clean {
  $script:PageTitle.Text = 'Takarítás'
  Build-Card $script:Content 'Ideiglenes fájlok' 'A saját Temp mappádat és a Windows Temp mappát üríti. A használatban lévő fájlokat kihagyja.' 'Nem módosít beállítást' 'Takarítás' ' ' {
    if (-not (Confirm-Ask 'Töröljem az ideiglenes fájlokat?')) { return }
    $a = Clear-Folder $env:TEMP
    $b = Clear-Folder (Join-Path $env:SystemRoot 'Temp')
    $n = $a.removed + $b.removed
    $s = $a.skipped + $b.skipped
    Write-Log "Ideiglenes fájlok: $n elem törölve, $s kihagyva."
    Show-Info "Kész. Törölve: $n. Használatban, ezért meghagyva: $s."
  } { }

  Build-Card $script:Content 'Lomtár' 'Kiüríti a lomtárat. Ami a lomtárba került, utána innen nem hozható vissza.' 'Végleges a lomtáron belül' 'Ürítés' ' ' {
    if (-not (Confirm-Ask 'Kiürítsem a lomtárat? Ez végleges.')) { return }
    Clear-RecycleBin -Force -ErrorAction SilentlyContinue
    Write-Log 'Lomtár ürítve.'
    Show-Info 'A lomtár üres.'
  } { }
}

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

$form = New-Object System.Windows.Forms.Form
$form.Text = 'VOLT'
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object System.Drawing.Size(1080, 720)
$form.MinimumSize = New-Object System.Drawing.Size(880, 560)
$form.BackColor = $bg
$form.ForeColor = $fg
$form.Font = $font

$side = New-Object System.Windows.Forms.Panel
$side.Dock = 'Left'
$side.Width = 220
$side.BackColor = $panel
$form.Controls.Add($side)

$brand = New-Object System.Windows.Forms.Label
$brand.Text = 'VOLT'
$brand.Font = $fontTitle
$brand.ForeColor = $accent
$brand.Location = New-Object System.Drawing.Point(22, 22)
$brand.AutoSize = $true
$side.Controls.Add($brand)

$sub = New-Object System.Windows.Forms.Label
$sub.Text = 'saját Windows-hangoló'
$sub.Font = $fontSmall
$sub.ForeColor = $muted
$sub.Location = New-Object System.Drawing.Point(24, 58)
$sub.AutoSize = $true
$side.Controls.Add($sub)

$navItems = @(
  @{ id = 'home'; label = 'A géped' },
  @{ id = 'power'; label = 'Energia' },
  @{ id = 'game'; label = 'Játék' },
  @{ id = 'feel'; label = 'Érzet' },
  @{ id = 'net'; label = 'Hálózat' },
  @{ id = 'clean'; label = 'Takarítás' }
)
  $y = 110
  foreach ($item in $navItems) {
    $nb = New-Object System.Windows.Forms.Button
    $nb.Text = $item.label
    $nb.Tag = [string]$item.id
    $nb.FlatStyle = 'Flat'
    $nb.FlatAppearance.BorderSize = 0
    $nb.TextAlign = 'MiddleLeft'
    $nb.Font = $fontBold
    $nb.ForeColor = $fg
    $nb.BackColor = $panel
    $nb.Location = New-Object System.Drawing.Point(12, $y)
    $nb.Size = New-Object System.Drawing.Size(196, 42)
    $nb.Padding = New-Object System.Windows.Forms.Padding(12, 0, 0, 0)
    $nb.Cursor = 'Hand'
    $nb.Add_Click({ Show-Page ([string]$this.Tag) })
    $side.Controls.Add($nb)
    $script:NavButtons[[string]$item.id] = $nb
    $y += 48
  }

$main = New-Object System.Windows.Forms.Panel
$main.Dock = 'Fill'
$main.BackColor = $bg
$main.Padding = New-Object System.Windows.Forms.Padding(22, 18, 22, 8)
$form.Controls.Add($main)
$main.BringToFront()

$script:PageTitle = New-Object System.Windows.Forms.Label
$script:PageTitle.Text = 'A géped'
$script:PageTitle.Font = $fontTitle
$script:PageTitle.ForeColor = $fg
$script:PageTitle.Dock = 'Top'
$script:PageTitle.Height = 48
$main.Controls.Add($script:PageTitle)

$logWrap = New-Object System.Windows.Forms.Panel
$logWrap.Dock = 'Bottom'
$logWrap.Height = 128
$logWrap.BackColor = $bg
$main.Controls.Add($logWrap)

$logLabel = New-Object System.Windows.Forms.Label
$logLabel.Text = 'Napló'
$logLabel.Font = $fontSmall
$logLabel.ForeColor = $muted
$logLabel.Dock = 'Top'
$logLabel.Height = 22
$logWrap.Controls.Add($logLabel)

$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true
$script:LogBox.ReadOnly = $true
$script:LogBox.ScrollBars = 'Vertical'
$script:LogBox.Dock = 'Fill'
$script:LogBox.BackColor = $panel
$script:LogBox.ForeColor = $fg
$script:LogBox.BorderStyle = 'FixedSingle'
$script:LogBox.Font = $fontSmall
$logWrap.Controls.Add($script:LogBox)
$script:LogBox.BringToFront()

$script:Content = New-Object System.Windows.Forms.FlowLayoutPanel
$script:Content.Dock = 'Fill'
$script:Content.FlowDirection = 'TopDown'
$script:Content.WrapContents = $false
$script:Content.AutoScroll = $true
$script:Content.BackColor = $bg
$script:Content.Padding = New-Object System.Windows.Forms.Padding(0, 8, 0, 0)
$main.Controls.Add($script:Content)
$script:Content.BringToFront()

$script:Content.Add_SizeChanged({
  $w = $script:Content.ClientSize.Width - 28
  if ($w -lt 200) { return }
  foreach ($c in @($script:Content.Controls)) { $c.Width = $w }
})

$form.Add_Shown({ Show-Page 'home' })

$script:OnCardClick = {
  $fn = $this.Tag
  if ($fn -is [scriptblock]) { Invoke-Safe $fn }
  if ($script:Content) {
    $script:Content.BeginInvoke([action]{ Show-Page $script:CurrentPage })
  }
}

Write-Log 'VOLT elindult. Védelmet, tűzfalat, frissítést és BIOS-t nem módosít.'
Show-Page 'home'
[System.Windows.Forms.Application]::Run($form)
