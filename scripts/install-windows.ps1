# GitHub Latest per-user client. -Guest creates only a LOCAL, unbound guest.
[CmdletBinding()]
param([switch]$Guest)
$ErrorActionPreference = 'Stop'

function Get-WaClientPlan([string]$Local, [string]$Profile, [bool]$Guest) {
  $root = Join-Path $Local 'WA-Client'
  $bin = Join-Path $root 'bin'
  $shim = Join-Path $Local 'wasm-agent-service-cli/wa.cmd'
  foreach ($homePath in @($Profile, $env:WASM_AGENT_HOME)) {
    if ($homePath -and (Test-Path -LiteralPath (Join-Path $homePath '.wasm-agent/enrollment.json'))) {
      throw "managed_home_exists: preserve $homePath and operator pins. Use the original launcher for doctor, access or disconnect; see docs/ONBOARDING.md (Recovery)."
    }
  }
  foreach ($part in 'wasm-agent-service', 'wasm-agent-service-data', 'wasm-agent-service-cli') {
    if (Test-Path -LiteralPath (Join-Path $Local $part)) {
      throw "managed_installation_exists: no second wa. Use the existing `"$shim`" doctor, access or disconnect. For missing files or upgrade, preserve the service data and pins; see docs/ONBOARDING.md (Recovery)."
    }
  }
  if ($env:WASM_AGENT_MANAGED -eq '1') { throw 'managed_home_exists: use the original launcher; see docs/ONBOARDING.md (Recovery).' }
  foreach ($legacy in 'wasm-agent/wa.cmd','wasm-agent/wa.exe','wasm-agent-preview/bin/wa.cmd') {
    if (Test-Path -LiteralPath (Join-Path $Local $legacy)) {
      throw "wa_command_conflict: keep the original installation at $legacy; refusing a second default"
    }
  }
  $guestHome = Join-Path $root 'guest'
  foreach ($dir in @($root, $bin, $guestHome, (Join-Path $guestHome '.wasm-agent'))) {
    if ((Test-Path -LiteralPath $dir) -and ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "client_reparse_point: $dir"
    }
  }
  if (Test-Path -LiteralPath (Join-Path $bin '.wasm-agent')) { throw 'client_contains_state: refusing to move a data home' }
  $marker = Join-Path $bin '.wa-client'
  $exists = Test-Path -LiteralPath $bin
  $cli = Join-Path $bin 'cli'
  if ($exists) {
    if (!(Test-Path -LiteralPath $marker -PathType Leaf)) { throw "Refusing to replace a directory not owned by this installer: $bin" }
    foreach ($p in @(Get-Process -Name wa,wa-term,wa-window,wa-operations-supervisor -ErrorAction SilentlyContinue)) {
      if ($p.Path -and $p.Path.StartsWith(($bin + '\'), [StringComparison]::OrdinalIgnoreCase)) {
        throw "client_in_use: finish work and close this client's terminals before updating $bin"
      }
    }
    $mode = [IO.File]::ReadAllText($marker)
    if ($mode -ceq 'guest-v1') {
      if (!$Guest) { throw 'guest_client_exists: use the same -Guest installer to update; no switch to standalone' }
      if (Test-Path -LiteralPath (Join-Path $guestHome '.wasm-agent/enrollment.json')) { throw 'managed_state_conflict: preserve the enrollment; see docs/ONBOARDING.md (Recovery)' }
      foreach ($part in 'node.role','node.name','node.key') {
        if (!(Test-Path -LiteralPath (Join-Path $guestHome ".wasm-agent/$part") -PathType Leaf)) {
          throw "guest_state_incomplete: restore $guestHome from backup; do not recreate the identity"
        }
      }
      if ([IO.File]::ReadAllText((Join-Path $guestHome '.wasm-agent/node.role')).Trim() -cne 'guest') {
        throw 'guest_role_conflict: preserve the existing role and state; inspect the guest home'
      }
    } elseif ($mode -or $Guest) { throw 'existing_client: refusing to change modes; use the original standalone installer and wa bind for optional pairing' }
  }
  if ((!$Guest -or !$exists) -and (Test-Path -LiteralPath $guestHome)) {
    throw "guest_state_exists: restore the matching client from backup; refusing to adopt $guestHome"
  }
  if ($Guest -and !$exists -and ($env:WASM_AGENT_HOME -or $env:WASM_AGENT_NODE_KEY -or
      (Test-Path -LiteralPath (Join-Path $Profile '.wasm-agent')))) {
    throw 'existing_identity_or_override: keep your current home and use its wa; wa bind is the separate pairing path'
  }
  $expected = if ($Guest) { Join-Path $cli 'wa.cmd' } else { Join-Path $bin 'wa.exe' }
  foreach ($command in @(Get-Command wa -All -ErrorAction SilentlyContinue)) {
    if (!$exists -or $command.CommandType -ne 'Application' -or $command.Path -ne $expected) {
      throw "wa_command_conflict: keep the existing wa ($($command.Source)); refusing to shadow it"
    }
  }
  if ($Guest -and !$exists) { return 'new-guest' }
  if ($Guest) { return 'update-guest' }
  return 'standalone'
}

function Expand-WaClient([string]$Zip, [string]$Checksum, [string]$Destination) {
  $sum = [IO.File]::ReadAllText($Checksum).Trim()
  if ($sum -cnotmatch '^([a-fA-F0-9]{64})  wa-windows-x64\.zip$' -or
      (Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash -ne $Matches[1]) {
    throw 'Invalid SHA-256 for wa-windows-x64.zip. If Latest changed, retry.'
  }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
  try {
    $seen = @{}
    foreach ($entry in $archive.Entries) {
      $name = $entry.FullName
      if ($name -cnotmatch '^(wa(-term|-operations-supervisor|-window)?\.exe|WebView2Loader\.dll|LICENSE|scripts/lib/windows-bash\.ps1|ui/([a-zA-Z0-9_.-]+/)*[a-zA-Z0-9_.-]+)$' -or
          $name -match '\.(/|$)' -or $seen.ContainsKey($name)) { throw "unexpected_client_member: $name" }
      $seen[$name] = $true
    }
  } finally { $archive.Dispose() }
  [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Destination)
  foreach ($member in @('wa.exe', 'wa-term.exe', 'wa-operations-supervisor.exe', 'wa-window.exe', 'WebView2Loader.dll', 'ui/index.html', 'scripts/lib/windows-bash.ps1')) {
    $file = Get-Item -LiteralPath (Join-Path $Destination $member) -ErrorAction SilentlyContinue
    if (!$file -or $file.PSIsContainer -or !$file.Length) { throw "Missing or empty release member: $member" }
  }
}

function New-WaLocalGuest([string]$Directory, [string]$Name, [string]$Exe) {
  if ([string]::IsNullOrWhiteSpace($Name) -or $Name.Length -gt 80 -or $Name -match '[\x00-\x1f\x7f]') { throw 'invalid_guest_name' }
  New-Item -ItemType Directory -Path $Directory | Out-Null
  $config = Join-Path $Directory '.wasm-agent'
  New-Item -ItemType Directory -Path $config | Out-Null
  # Native role/name files are read before registration. Never import an env or write a grant.
  [IO.File]::WriteAllText((Join-Path $config 'node.role'), "guest`n")
  [IO.File]::WriteAllText((Join-Path $config 'node.name'), ($Name.Trim() + "`n"))
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = $Exe
  $start.Arguments = 'node'
  $start.WorkingDirectory = $Directory
  $start.UseShellExecute = $false
  $start.RedirectStandardOutput = $true
  foreach ($key in @($start.EnvironmentVariables.Keys)) {
    if ($key -match '^(WASM_AGENT_|WA_|(OPENAI|OPENCODE_GO|ANTHROPIC)_API_KEY$)') { $start.EnvironmentVariables.Remove($key) }
  }
  $start.EnvironmentVariables['WASM_AGENT_HOME'] = $Directory
  $start.EnvironmentVariables['PATH'] = [IO.Path]::GetDirectoryName($Exe) + ';' + $start.EnvironmentVariables['PATH']
  return $start
}

function Invoke-WaGuestIdentity([Diagnostics.ProcessStartInfo]$Start, [string]$Config) {
  $process = [Diagnostics.Process]::Start($Start)
  try {
    $reply = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    if ($process.ExitCode -ne 0 -or !(Test-Path -LiteralPath (Join-Path $config 'node.key') -PathType Leaf)) { throw 'guest_identity_failed' }
    $identity = $reply | ConvertFrom-Json
    if ($identity.node_id -cnotmatch '^[0-9a-f]{32}$') { throw 'invalid_guest_identity' }
    return $identity.node_id
  } finally { $process.Dispose() }
}

function Write-WaClientShim([string]$Bin) {
  $cli = Join-Path $Bin 'cli'
  New-Item -ItemType Directory -Path $cli | Out-Null
  # Relative paths keep the user's profile name out of the batch source. As in
  # Write-WaGuestShim, clear overrides on every invocation, not just at install.
  $script = @'
@echo off
setlocal DisableDelayedExpansion
for /f "tokens=1 delims==" %%V in ('set WASM_AGENT_ 2^>nul') do set "%%V="
for /f "tokens=1 delims==" %%V in ('set WA_ 2^>nul') do set "%%V="
set "OPENAI_API_KEY="
set "OPENCODE_GO_API_KEY="
set "ANTHROPIC_API_KEY="
for %%I in ("%~dp0..\..\guest") do set "WASM_AGENT_HOME=%%~fI"
if not defined WASM_AGENT_HOME goto missing
if exist "%WASM_AGENT_HOME%\.wasm-agent\enrollment.json" goto missing
if not exist "%WASM_AGENT_HOME%\.wasm-agent\node.name" goto missing
if not exist "%WASM_AGENT_HOME%\.wasm-agent\node.key" goto missing
if not exist "%WASM_AGENT_HOME%\.wasm-agent\node.role" goto missing
set "WASM_AGENT_NODE_ROLE=guest"
set "PATH=%~dp0;%~dp0..;%PATH%"
if /I "%~1"=="setup" if /I not "%~2"=="fonts" goto setup
"%~dp0..\wa.exe" %*
exit /b %ERRORLEVEL%
:setup
echo Local guest. Run wa to open the terminal. Use wa bind status to inspect pairing.
echo For optional assistance use /bind in wa. Setup cannot grant access or promote this node.
if not "%~2"=="" exit /b 1
"%~dp0..\wa.exe" node
exit /b %ERRORLEVEL%
:missing
echo Missing or incompatible guest state. Restore the original guest home from backup. 1>&2
exit /b 1
'@
  [IO.File]::WriteAllText((Join-Path $cli 'wa.cmd'), ($script.Replace("`r`n","`n").Replace("`n","`r`n") + "`r`n"), [Text.Encoding]::ASCII)
}

$launch = $false
$stage = $null
$lock = $null
try {
  if ($env:OS -ne 'Windows_NT' -or ![Environment]::Is64BitOperatingSystem) { throw 'Unsupported platform: Windows x64 is required.' }
  # CIM reports native hardware even when PowerShell runs under emulation.
  $arch = @(Get-CimInstance Win32_Processor | Select-Object -ExpandProperty Architecture -Unique)
  if ($arch.Count -ne 1 -or $arch[0] -ne 9) {
    throw "Unsupported processor architecture ($arch): Windows x64 is required."
  }
  if (!$env:LOCALAPPDATA -or $env:LOCALAPPDATA -match ';' -or !$env:USERPROFILE) { throw 'USERPROFILE or LOCALAPPDATA missing or unsafe for PATH.' }
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $base = 'https://github.com/Magaav/wasm-agent/releases/latest/download'
  $asset = 'wa-windows-x64.zip'
  $root = Join-Path $env:LOCALAPPDATA 'WA-Client'
  $bin = Join-Path $root 'bin'
  $guestHome = Join-Path $root 'guest'
  $commandDir = if ($Guest) { Join-Path $bin 'cli' } else { $bin }
  $plan = Get-WaClientPlan $env:LOCALAPPDATA $env:USERPROFILE $Guest
  $freshGuest = $plan -eq 'new-guest'
  if ($freshGuest) {
    if ([Console]::IsInputRedirected) { throw 'guest_setup_requires_local_terminal' }
    Write-Host 'Create a local guest and open wa? No enrollment, remote access or model key. Pairing is separate.'
    $nameInput = Read-Host 'Name this guest (blank cancels)'
    if ([string]::IsNullOrWhiteSpace($nameInput)) { throw 'guest_setup_cancelled' }
  }
  New-Item -ItemType Directory -Path $root -Force | Out-Null
  $lock = [IO.File]::Open((Join-Path $root 'install.lock'), 'OpenOrCreate', 'Write', 'None')
  $stage = Join-Path $root ([guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $stage | Out-Null
  $zip = Join-Path $stage $asset
  $checksum = "$zip.sha256"
  foreach ($file in @($zip, $checksum)) {
    $name = Split-Path -Leaf $file
    try { Invoke-WebRequest -UseBasicParsing "$base/$name" -OutFile $file -TimeoutSec 180 }
    catch { throw "Cannot download $name from GitHub Latest: $_" }
  }
  $next = Join-Path $stage 'new'
  Expand-WaClient $zip $checksum $next
  # The paste-once client runs from memory. Load only the checksum-verified package helper.
  . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $next 'scripts/lib/windows-bash.ps1'))))
  Install-WaBash
  # Provision search before the swap, including for fresh or isolated WA homes.
  # Keep the archive pin in sync with rust/wa-capabilities/src/ripgrep.rs.
  $rgVersion = '15.2.0'
  $rgArchiveHash = '71b2fef860abe467217a538ff31de02f5258807c0129f771846f87bd029aafc5'
  $rgExeHash = '14231169855ec5205cf5a1b6f1db358ff4aed4247c86b69ce8aae647c77f6680'
  $rgTarget = Join-Path $next 'rg.exe'
  $rgPrevious = Join-Path $bin 'rg.exe'
  if (!(Test-Path -LiteralPath $rgTarget -PathType Leaf)) {
    if ((Test-Path -LiteralPath $rgPrevious -PathType Leaf) -and
        (Get-FileHash -LiteralPath $rgPrevious -Algorithm SHA256).Hash -eq $rgExeHash) {
      Copy-Item -LiteralPath $rgPrevious -Destination $rgTarget
    } else {
      $rgName = "ripgrep-$rgVersion-x86_64-pc-windows-msvc"
      $rgZip = Join-Path $stage 'rg.zip'
      $rgDir = Join-Path $stage 'rg'
      Invoke-WebRequest -UseBasicParsing "https://github.com/BurntSushi/ripgrep/releases/download/$rgVersion/$rgName.zip" -OutFile $rgZip
      if ((Get-FileHash -LiteralPath $rgZip -Algorithm SHA256).Hash -ne $rgArchiveHash) {
        throw 'Invalid SHA-256 for ripgrep archive'
      }
      Expand-Archive -LiteralPath $rgZip -DestinationPath $rgDir
      Copy-Item -LiteralPath (Join-Path $rgDir "$rgName/rg.exe") -Destination $rgTarget
    }
  }
  if ((Get-FileHash -LiteralPath $rgTarget -Algorithm SHA256).Hash -ne $rgExeHash) {
    throw 'Invalid SHA-256 for rg.exe'
  }
  if ($Guest) {
    Write-WaClientShim $next
    [IO.File]::WriteAllText((Join-Path $next '.wa-client'), 'guest-v1')
  } else { New-Item -ItemType File -Path (Join-Path $next '.wa-client') | Out-Null }
  if ($freshGuest) {
    $guestStage = Join-Path $stage 'guest'
    $probe = New-WaLocalGuest $guestStage $nameInput (Join-Path $next 'wa.exe')
    $id = Invoke-WaGuestIdentity $probe (Join-Path $guestStage '.wasm-agent')
  }
  if ((Get-WaClientPlan $env:LOCALAPPDATA $env:USERPROFILE $Guest) -ne $plan) { throw 'installation_changed: retry' }
  $old = Join-Path $stage 'previous'
  if (Test-Path -LiteralPath $bin) {
    try { [IO.Directory]::Move($bin, $old) }
    catch { throw "Cannot move $bin. Close running WA programs and retry: $_" }
  }
  $swapped = $false
  $created = $false
  try {
    [IO.Directory]::Move($next, $bin)
    $swapped = $true
    if ($freshGuest) {
      [IO.Directory]::Move($guestStage, $guestHome)
      $created = $true
    }
    $path = [Environment]::GetEnvironmentVariable('Path', 'User')
    $other = @($path -split ';' | Where-Object { $_ -and $_.Trim().TrimEnd('\') -ne $commandDir })
    $newPath = (@($commandDir) + $other) -join ';'
    if ($path -cne $newPath) { [Environment]::SetEnvironmentVariable('Path', $newPath, 'User') }
  } catch {
    # Never roll a published identity back into the disposable staging tree.
    if ($created) { throw "Guest installed, but PATH update failed. Run $commandDir\wa.cmd directly or rerun -Guest: $_" }
    if ($swapped) { [IO.Directory]::Move($bin, $next) }
    if (Test-Path -LiteralPath $old) { [IO.Directory]::Move($old, $bin) }
    throw
  }
  # The persisted user PATH is not reloaded by the shell that invoked this script.
  # Keep process-only entries; never write them back to the user's PATH.
  $remaining = @($env:Path -split ';' | Where-Object { $_.Trim().TrimEnd('\') -ne $commandDir })
  $env:Path = (@($commandDir) + $remaining) -join ';'
  if ($Guest) {
    $entry = Join-Path $commandDir 'wa.cmd'
    Write-Output "Guest terminal: $entry (wa in a new terminal). State: $guestHome"
    if ($freshGuest) {
      Write-Output "Local guest $id. Not enrolled. wa setup explains optional pairing; only approve operators you trust."
      $launch = $true
    } else { Write-Output 'Guest client updated; no identity, access or running terminal changed.' }
  } else { Write-Output "Installed to $bin. Run wa --version in this PowerShell session or a new terminal." }
} catch {
  Write-Error "WA install: $_" -ErrorAction Continue
  exit 1
} finally {
  if ($stage -and (Test-Path -LiteralPath $stage)) {
    $old = Join-Path $stage 'previous'
    if (Test-Path -LiteralPath $old) {
      Write-Output "Previous files retained at $old. Remove the backup when no longer needed."
    }
    foreach ($item in @(Get-ChildItem -LiteralPath $stage -Force | Where-Object Name -ne 'previous')) {
      Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (!(Test-Path -LiteralPath $old)) { Remove-Item -LiteralPath $stage -ErrorAction SilentlyContinue }
  }
  if ($lock) { $lock.Dispose() }
}
# Open only a newly created, unbound guest, after releasing the installer lock.
if ($launch) {
  & $entry
  if ($LASTEXITCODE -ne 0) { throw "Guest installed; terminal failed. Retry with $entry" }
}
