# Shipped in scripts/ next to the package root. No profile changes on package install or bare wa.
# Windows Terminal merges fragments from the per-user Fragments directory.
param([ValidateSet('Preview','Doctor','Apply','Undo')][string]$Mode = 'Preview')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-WaDirectPath([string]$Path) {
  if (![IO.Path]::IsPathRooted($Path)) { throw 'terminal_absolute_path_required' }
  for ($p = [IO.Path]::GetFullPath($Path); $p; $p = [IO.Path]::GetDirectoryName($p)) {
    $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "terminal_indirect_path: $p"
    }
  }
}

function Get-WaTerminalLauncher([string]$Install, [string]$Local) {
  # Never change a guest into a standalone node just because its shim is missing.
  $marker = Join-Path $Install '.wa-client'
  Assert-WaDirectPath $marker
  if ([IO.File]::Exists($marker)) {
    $text = [IO.File]::ReadAllText($marker)
    if ($text -cnotmatch '\A(guest|standalone)-v2 v[0-9]+\.[0-9]+\.[0-9]+ [0-9a-f]{64}\z') { throw 'terminal_invalid_client_marker' }
    if ($Matches[1] -ceq 'guest') { $launcher = Join-Path $Install 'cli/wa.cmd' }
    elseif ($env:WASM_AGENT_HOME -or $env:WASM_AGENT_VAULT_DIR -or [IO.File]::Exists((Join-Path $Install 'cli/wa.cmd'))) {
      throw 'terminal_standalone_environment_conflict'
    } else { $launcher = Join-Path $Install 'wa.exe' }
  } else {
    $entry = Join-Path $Install 'bin/wa.cmd'
    $shim = Join-Path $Local 'wasm-agent-service-cli/wa.cmd'
    Assert-WaDirectPath $shim
    if ([IO.File]::Exists($shim)) {
      # The managed shim restores the isolated home and clears inherited keys.
      $line = '"' + $entry.Replace('%','%%') + '" %*'
      $data = Join-Path $Local 'wasm-agent-service-data'
      $lines = [IO.File]::ReadAllLines($shim)
      if ($lines -notcontains $line -or $lines -notcontains ('set "WASM_AGENT_HOME=' + $data.Replace('%','%%') + '"')) { throw 'terminal_managed_shim_mismatch' }
      $launcher = $shim
    } elseif ($Install -eq (Join-Path $Local 'wasm-agent-service') -or $env:WASM_AGENT_HOME) {
      throw 'terminal_managed_shim_required'
    } else { $launcher = $entry }
    Assert-WaDirectPath $entry
    if (![IO.File]::Exists($entry)) { throw 'terminal_launcher_missing' }
  }
  Assert-WaDirectPath $launcher
  if (![IO.File]::Exists($launcher)) { throw 'terminal_launcher_missing' }
  if ($launcher -match '[%"\r\n]') { throw 'terminal_unsupported_launcher_path' }
  return $launcher
}

function New-WaTerminalFragment($ProfileData, [string]$Launcher, [string]$SystemDir) {
  if ($ProfileData.schema -cne 'wa-terminal/1' -or $ProfileData.family -cne 'WA Mono' -or
      $ProfileData.face -cne 'WA-Mono-Regular.ttf' -or $ProfileData.ansi.Count -ne 16 -or
      $ProfileData.cursorShape -cne 'block' -or $ProfileData.paddingPx -notin (0..64)) { throw 'terminal_invalid_profile' }
  foreach ($color in @($ProfileData.ansi) + @($ProfileData.background,$ProfileData.foreground,$ProfileData.cursor,$ProfileData.selectionBackground)) {
    if ($color -notmatch '\A#[0-9a-f]{6}\z') { throw 'terminal_invalid_color' }
  }
  $scheme = [ordered]@{ name='WA Tokyo Night'; foreground=$ProfileData.foreground; background=$ProfileData.background
    cursorColor=$ProfileData.cursor; selectionBackground=$ProfileData.selectionBackground }
  $keys = 'black','red','green','yellow','blue','purple','cyan','white',
          'brightBlack','brightRed','brightGreen','brightYellow','brightBlue','brightPurple','brightCyan','brightWhite'
  for ($i=0; $i -lt $keys.Count; $i++) { $scheme[$keys[$i]] = $ProfileData.ansi[$i] }
  $command = '"' + $Launcher + '"'
  if ($Launcher.EndsWith('.cmd')) {
    $command = '"' + (Join-Path $SystemDir 'cmd.exe') + '" /d /v:off /s /c "' + $command + '"'
  }
  $entry = [ordered]@{ guid='{3bbb8999-e31a-4479-aa29-c52b815744f7}'; name='WA'; commandline=$command
    font=[ordered]@{ face=$ProfileData.family; size=9 }; padding=[string]$ProfileData.paddingPx
    colorScheme=$scheme.name; cursorShape='filledBox'; useAcrylic=$false; opacity=100 }
  return ([ordered]@{ profiles=@($entry); schemes=@($scheme) } | ConvertTo-Json -Depth 8 -Compress)
}

function Get-WaTerminalFontRegistration {
  $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows NT\CurrentVersion\Fonts')
  if (!$key) { return $null }
  try { return $key.GetValue('WA Mono Regular (TrueType)', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
  finally { $key.Dispose() }
}

function Set-WaTerminalFontRegistration([string]$Path) {
  $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Software\Microsoft\Windows NT\CurrentVersion\Fonts')
  try {
    $name = 'WA Mono Regular (TrueType)'
    if ($null -ne $key.GetValue($name)) { throw 'terminal_font_conflict' }
    $key.SetValue($name, $Path, [Microsoft.Win32.RegistryValueKind]::String)
  } finally { $key.Dispose() }
}

function Remove-WaTerminalFontRegistration([string]$Path) {
  $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows NT\CurrentVersion\Fonts', $true)
  if (!$key) { return }
  try {
    $name = 'WA Mono Regular (TrueType)'
    if ($key.GetValue($name) -cne $Path) { throw 'terminal_registration_changed' }
    $key.DeleteValue($name)
  } finally { $key.Dispose() }
}

function Get-WaTerminalDigest([byte[]]$Bytes) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-','') }
  finally { $sha.Dispose() }
}

function Write-WaNewFile([string]$Path, [byte[]]$Bytes) {
  [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
  $stage = $Path + '.' + [guid]::NewGuid() + '.tmp'
  try {
    [IO.File]::WriteAllBytes($stage,$Bytes)
    [IO.File]::Move($stage,$Path) # no replace; publish only complete files
  } finally { if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) } }
}

function Invoke-WaTerminal([string]$Action, [string]$Install, [string]$Local, [string]$SystemDir) {
  if (!$Local -or !$SystemDir -or !$Install) { throw 'terminal_paths_missing' }
  # Serialize competing setup/undo calls from different consoles. A kernel
  # mutex leaves no lock file after a crash, preview, or a no-op undo.
  $id = Get-WaTerminalDigest ([Text.Encoding]::UTF8.GetBytes($Local.ToUpperInvariant()))
  $mutex = [Threading.Mutex]::new($false,"wa-terminal-$id")
  $held = $false
  try {
    try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { throw 'terminal_busy' }
    Invoke-WaTerminalLocked $Action $Install $Local $SystemDir
  } finally {
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
  }
}

function Invoke-WaTerminalLocked([string]$Action, [string]$Install, [string]$Local, [string]$SystemDir) {
  $fragment = Join-Path $Local 'Microsoft/Windows Terminal/Fragments/wasm-agent/wa.json'
  $font = Join-Path $Local 'Microsoft/Windows/Fonts/WA-Mono-Regular.ttf'
  $receipt = Join-Path $Local 'wasm-agent-terminal/ownership.json'
  foreach ($file in $receipt,$fragment,$font) {
    Assert-WaDirectPath $file
    if ([IO.Directory]::Exists($file)) { throw "terminal_path_conflict: $file" }
  }
  $present = [IO.File]::Exists($fragment)
  $installed = [IO.File]::Exists($font)
  $registered = Get-WaTerminalFontRegistration
  $owned = [IO.File]::Exists($receipt)
  if ($owned) {
    # The receipt stores digests, never paths to act on. Undo works even
    # after an upgrade, a missing shim or an interrupted installation.
    $record = [IO.File]::ReadAllText($receipt) | ConvertFrom-Json
    if ($record.schema -cne 'wa-fragment/1' -or $record.face -cnotmatch '\A[A-F0-9]{64}\z' -or
        $record.fragment -cnotmatch '\A[A-F0-9]{64}\z') { throw 'terminal_invalid_receipt' }
    if (($present -and (Get-WaTerminalDigest ([IO.File]::ReadAllBytes($fragment))) -cne $record.fragment) -or
        ($installed -and (Get-WaTerminalDigest ([IO.File]::ReadAllBytes($font))) -cne $record.face) -or
        ($null -ne $registered -and $registered -cne $font)) { throw 'terminal_edited: preserving changes' }
  } elseif ($present -or $installed -or $null -ne $registered) {
    throw 'terminal_conflict: found existing files or font registration without a WA receipt'
  }
  if ($Action -ceq 'Undo') {
    if (!$owned) { return 'WA profile not installed' }
    # Remove the receipt last. A locked file or a crash is safe to retry.
    if ($present) { [IO.File]::Delete($fragment) }
    if ($null -ne $registered) { Remove-WaTerminalFontRegistration $font }
    if ($installed) { [IO.File]::Delete($font) }
    [IO.File]::Delete($receipt)
    return 'WA profile removed. Close and reopen Windows Terminal.'
  }

  $launcher = Get-WaTerminalLauncher $Install $Local
  $source = Join-Path $Install 'assets/terminal/WA-Mono-Regular.ttf'
  $manifest = Join-Path $Install 'assets/terminal/profile.json'
  foreach ($file in $manifest,$source) {
    Assert-WaDirectPath $file
    if (![IO.File]::Exists($file)) { throw "terminal_asset_missing: $file" }
  }
  $profileData = [IO.File]::ReadAllText($manifest) | ConvertFrom-Json
  $json = New-WaTerminalFragment $profileData $launcher $SystemDir
  $faceBytes = [IO.File]::ReadAllBytes($source)
  # Reject a truncated or substituted non-TrueType file before publication.
  if ($faceBytes.Length -lt 12 -or [BitConverter]::ToString($faceBytes,0,4) -cne '00-01-00-00' -or
      12 + 16 * (256 * $faceBytes[4] + $faceBytes[5]) -gt $faceBytes.Length) { throw 'terminal_invalid_face' }
  # A complete directory can still point past EOF. Read big-endian uint32
  # fields as Int64 so the end of a table cannot wrap.
  $tables = 256 * $faceBytes[4] + $faceBytes[5]
  if (!$tables) { throw 'terminal_invalid_face' }
  for ($i = 20; $i -lt 12 + 16 * $tables; $i += 16) {
    $offset = [Convert]::ToInt64([BitConverter]::ToString($faceBytes,$i,4).Replace('-',''),16)
    $length = [Convert]::ToInt64([BitConverter]::ToString($faceBytes,($i+4),4).Replace('-',''),16)
    if ($offset + $length -gt $faceBytes.Length) { throw 'terminal_invalid_face' }
  }
  $fragmentBytes = [Text.Encoding]::UTF8.GetBytes($json)
  $wanted = [ordered]@{ schema='wa-fragment/1'; face=(Get-WaTerminalDigest $faceBytes); fragment=(Get-WaTerminalDigest $fragmentBytes) }
  $status = 'not installed'
  if ($owned) {
    if (!$present -or !$installed -or $null -eq $registered) { $status = 'incomplete' }
    elseif ($record.face -cne $wanted.face -or $record.fragment -cne $wanted.fragment) { $status = 'out of date' }
    else { $status = 'installed' }
  }
  $summary = "Windows Terminal / WA / WA Mono: $status; launcher: $launcher; fragment: $fragment; font: $font"
  if ($Action -ceq 'Preview') { return "$summary`n$json" }
  if ($Action -ceq 'Doctor') {
    return "$summary`nWT_SESSION: $([bool]$env:WT_SESSION) (host hint only; not a glyph check). Bare wa is unchanged."
  }
  if ($Action -cne 'Apply') { throw 'terminal_invalid_action' }
  if ($status -ceq 'installed') { return $summary }
  if ($owned) { throw "terminal_${status}: run wa setup terminal --undo before applying again" }

  $metadata = [Text.Encoding]::UTF8.GetBytes(($wanted | ConvertTo-Json -Compress))
  Write-WaNewFile $receipt $metadata
  $wroteFont = $false; $wroteRegistration = $false
  try {
    Write-WaNewFile $font $faceBytes
    $wroteFont = $true
    Set-WaTerminalFontRegistration $font
    $wroteRegistration = $true
    if ((Get-WaTerminalFontRegistration) -cne $font) { throw 'terminal_font_readback_failed' }
    Write-WaNewFile $fragment $fragmentBytes
  } catch {
    if ($wroteRegistration) { Remove-WaTerminalFontRegistration $font }
    if ($wroteFont) {
      if ((Get-WaTerminalDigest ([IO.File]::ReadAllBytes($font))) -cne $wanted.face) { throw 'terminal_font_changed' }
      [IO.File]::Delete($font)
    }
    [IO.File]::Delete($receipt)
    throw
  }
  return 'WA profile installed. Fully reopen Windows Terminal and choose WA. If WA Mono is unavailable, sign out and back in.'
}

# Dot sourcing only defines the functions for isolated fixtures. No registry
# or desktop calls are made by the tests.
if ($MyInvocation.InvocationName -ne '.') {
  try {
    Invoke-WaTerminal $Mode ([IO.Directory]::GetParent($PSScriptRoot).FullName) `
      ([Environment]::GetFolderPath('LocalApplicationData')) ([Environment]::SystemDirectory)
  } catch {
    [Console]::Error.WriteLine("WA profile: $($_.Exception.Message). Bare wa is unchanged.")
    exit 1
  }
}
