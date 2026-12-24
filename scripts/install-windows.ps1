# GitHub Latest per-user client. -Guest creates only a LOCAL, unbound guest.
[CmdletBinding()]
param([switch]$Guest)
$ErrorActionPreference = 'Stop'

function Get-WaLatest {
  # Never follow four independent moving Latest links. Only use GitHub for
  # release selection. Trust comes from the pinned key and signed bytes below.
  $api = 'https://api.github.com/repos/Magaav/wasm-agent'
  $release = Invoke-RestMethod -UseBasicParsing "$api/releases/latest" -TimeoutSec 30
  $tag = $release.tag_name
  if ($release -is [array] -or $tag -isnot [string] -or $tag -cnotmatch '\Av[0-9]+\.[0-9]+\.[0-9]+\z' -or
      $release.draft -ne $false -or $release.prerelease -ne $false) { throw 'invalid_latest_release' }
  $target = Invoke-RestMethod -UseBasicParsing "$api/commits/refs/tags/$tag" -TimeoutSec 30
  if ($target -is [array] -or $target.sha -isnot [string] -or $target.sha -cnotmatch '\A[0-9a-f]{40}\z') {
    throw 'invalid_latest_commit'
  }
  $assets = @{}
  foreach ($item in $release.assets) {
    if ($item.name -isnot [string] -or !$item.name -or $assets.ContainsKey($item.name) -or
        $item.state -cne 'uploaded' -or $item.size -le 0 -or $item.digest -cnotmatch '\Asha256:[0-9a-f]{64}\z') {
      throw 'invalid_latest_inventory'
    }
    $assets[$item.name] = $item.digest.Substring(7)
  }
  foreach ($name in 'install-windows.ps1','wa-windows-x64.zip','wa-windows-x64.zip.sha256','SHA256SUMS','SHA256SUMS.sig') {
    if ($assets.Keys -cnotcontains $name) { throw "missing_latest_asset: $name" }
  }
  return [pscustomobject]@{ Tag = $tag; Commit = $target.sha; Assets = $assets }
}

function Get-WaClientMarker([string]$Bin) {
  $text = [IO.File]::ReadAllText((Join-Path $Bin '.wa-client'))
  # Legacy standalone marker is empty. Only the signed format has a floor.
  if ($text -ceq '' -or $text -ceq 'guest-v1') {
    return [pscustomobject]@{ Guest = ($text -ceq 'guest-v1'); Version = $null; Sums = $null }
  }
  if ($text -cnotmatch '\A(guest|standalone)-v2 v([0-9]+\.[0-9]+\.[0-9]+) ([0-9a-f]{64})\z') {
    throw 'invalid_client_marker: restore the original client from backup'
  }
  return [pscustomobject]@{ Guest = ($Matches[1] -ceq 'guest'); Version = [version]$Matches[2]; Sums = $Matches[3] }
}

function Assert-WaClientUpdate([string]$Bin, $Release) {
  if (!(Test-Path -LiteralPath $Bin)) { return }
  $prior = Get-WaClientMarker $Bin
  if ($null -eq $prior.Version) { return }
  $version = [version]$Release.Tag.Substring(1)
  if ($version -lt $prior.Version) { throw 'client_downgrade_refused' }
  if ($version -eq $prior.Version -and $Release.Assets['SHA256SUMS'] -cne $prior.Sums) {
    throw 'client_version_conflict'
  }
}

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
    if ((Get-WaClientMarker $bin).Guest) {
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
    } elseif ($Guest) { throw 'existing_client: refusing to change modes; use the original standalone installer and wa bind for optional pairing' }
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
  if (!$Guest -and ($env:WASM_AGENT_HOME -or $env:WASM_AGENT_VAULT_DIR)) {
    throw 'standalone_home_override: use a clean shell for the profile client'
  }
  return 'standalone'
}

# Two fixed slots beside (never in) bin: the verifier and the client ZIP.
# Callers supply a compiled-in pin or a signed digest, then verify the bytes
# again at import/extraction. A cache path never confers trust.
function Get-WaClientAsset([string]$File, [string]$Uri, [string]$Digest) {
  $target = [IO.FileInfo]::new($File)
  $cache = Join-Path $target.Directory.Parent.FullName ('.wa-cache-' + $target.Name)
  try {
    $prior = [IO.FileInfo]::new($cache)
    if ($prior.Exists -and !($prior.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        (Get-FileHash -LiteralPath $cache -Algorithm SHA256).Hash -eq $Digest) { return $cache }
  } catch { Write-Verbose 'Unreadable cache; downloading instead.' }
  Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $File -TimeoutSec 180
  if ((Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash -ne $Digest) { throw 'download_digest_mismatch' }
  # Write only to fresh files in this attempt's staging directory. A failed
  # cache update must not invalidate an otherwise verified download.
  try {
    $copy = $File + '.copy'
    [IO.File]::Copy($File,$copy)
    if (![IO.File]::Exists($cache)) { [IO.File]::Move($copy,$cache) }
    elseif (!([IO.File]::GetAttributes($cache) -band [IO.FileAttributes]::ReparsePoint)) {
      [IO.File]::Replace($copy,$cache,($File + '.old'))
    }
  } catch { Write-Verbose 'Cannot update cache; using verified download.' }
  return $File
}

function Get-WaVerifierPin { return 'f091ffccab4d03993e660bace277659a79dee0972f54d7f1f4bd46d680966241' }

# Windows PowerShell 5.1 has no Ed25519 API. Pin the NuGet package before
# parsing it, and load just the dependency-free .NET Framework assembly from
# verified memory. Never resolve a verifier via PATH or the untrusted client.
function Get-WaEd25519([string]$Stage) {
  $url = 'https://api.nuget.org/v3-flatcontainer/bouncycastle.cryptography/2.7.0/bouncycastle.cryptography.2.7.0.nupkg'
  $file = Get-WaClientAsset (Join-Path $Stage 'verifier.nupkg') $url (Get-WaVerifierPin)
  return Import-WaEd25519 ([IO.File]::ReadAllBytes($file))
}

function Get-WaDigest([byte[]]$Bytes) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-','').ToLowerInvariant() }
  finally { $sha.Dispose() }
}

function Import-WaEd25519([byte[]]$Package) {
  if ((Get-WaDigest $Package) -cne (Get-WaVerifierPin)) {
    throw 'release_verifier_package_mismatch'
  }
  Add-Type -AssemblyName System.IO.Compression
  $stream = [IO.MemoryStream]::new($Package, $false)
  $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read)
  try {
    $entry = $archive.GetEntry('lib/net461/BouncyCastle.Cryptography.dll').Open()
    $buffer = [IO.MemoryStream]::new()
    try { $entry.CopyTo($buffer); $dll = $buffer.ToArray() }
    finally { $entry.Dispose(); $buffer.Dispose() }
  } finally { $archive.Dispose(); $stream.Dispose() }
  if ((Get-WaDigest $dll) -cne '4f96977e9c67334742c683410b3a361258219f0d3084a5e0bc10fba96cf23a0d') {
    throw 'release_verifier_assembly_mismatch'
  }
  return [Reflection.Assembly]::Load($dll).GetType('Org.BouncyCastle.Math.EC.Rfc8032.Ed25519', $true)
}

function ConvertFrom-WaHex([string]$Hex) {
  # Only called with fixed-length, validated hex. FromHexString needs .NET 5.
  for ($i = 0; $i -lt $Hex.Length; $i += 2) { [Convert]::ToByte($Hex.Substring($i, 2), 16) }
}

function Assert-WaReleaseSignature([byte[]]$Sums, [string]$Envelope, [string]$Stage) {
  # Reviewed public anchor from config/release-keys.txt, not from Latest.
  $anchor = 'release-signing-9356608c52260ed9 ba764ea07822bf540b63305705d7771c8dde8eaa536b110e8b586a462e7424dc'
  $keyId, $keyHex = $anchor.Split(' ')
  if ($Envelope -cnotmatch '\Awa-release-signature v1\nkey (release-signing-[0-9a-f]{16})\nalg ed25519\nsha256 ([0-9a-f]{64})\nsig ([0-9a-f]{128})\n\z') {
    throw 'invalid_release_signature_envelope'
  }
  if ($Matches[1] -cne $keyId) { throw 'untrusted_release_key' }
  $digest = Get-WaDigest $Sums
  if ($Matches[2] -cne $digest) { throw 'release_manifest_digest_mismatch' }
  # scripts/lib/release-signing.sh signs the 32 digest bytes, not the hex.
  [byte[]]$signature = ConvertFrom-WaHex $Matches[3]
  [byte[]]$key = ConvertFrom-WaHex $keyHex
  [byte[]]$message = ConvertFrom-WaHex $digest
  $ed = Get-WaEd25519 $Stage
  if (!$ed::Verify($signature, 0, $key, 0, $message, 0, $message.Length)) { throw 'invalid_release_signature' }
}

function Get-WaVerifiedSums([string]$Stage, $Release) {
  $file = Join-Path $Stage 'SHA256SUMS'
  $sig = "$file.sig"
  foreach ($path in $file, $sig) {
    if (!(Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -gt 65536) {
      throw 'missing_or_oversized_release_metadata'
    }
  }
  $sums = [IO.File]::ReadAllBytes($file)
  $envelope = [IO.File]::ReadAllBytes($sig)
  if ((Get-WaDigest $sums) -cne $Release.Assets['SHA256SUMS'] -or
      (Get-WaDigest $envelope) -cne $Release.Assets['SHA256SUMS.sig']) { throw 'release_metadata_changed' }
  Assert-WaReleaseSignature $sums ([Text.Encoding]::ASCII.GetString($envelope)) $Stage
  $text = [Text.Encoding]::ASCII.GetString($sums)
  if (!$text.EndsWith("`n")) { throw 'invalid_release_manifest' }
  $short = $Release.Commit.Substring(0,12)
  $expected = @('install-windows.ps1')
  foreach ($arch in 'arm64','x64') {
    $linux = "wa-linux-$arch-musl-$short.tar.gz"
    if ($Release.Assets.Keys -ccontains $linux) { $expected += $linux }
  }
  if ($expected.Count -eq 1) { throw 'missing_release_bundle' }
  $expected += 'wa-windows-x64.zip','wa-windows-x64.zip.sha256'
  # Reconstruct the publisher's entire canonical, C-sorted manifest. No
  # aliases, duplicate rows, other targets, hidden entries or extra assets.
  $canonical = foreach ($name in $expected) { $Release.Assets[$name] + '  ' + $name + "`n" }
  if ($Release.Assets.Count -ne $expected.Count + 2 -or $text -cne ($canonical -join '')) {
    throw 'invalid_release_manifest'
  }
  return $Release.Assets
}

function Assert-WaZipBinding([IO.Stream]$Stream, $Release) {
  # .NET Framework ZipArchive lacks Comment. The publisher writes this exact
  # ASCII comment on the end-of-central-directory record, with no trailer.
  $expected = 'wa-windows-x64 ' + $Release.Commit + ' ' + $Release.Tag.Substring(1) + '-' + $Release.Commit.Substring(0,12)
  $length = 22 + $expected.Length
  if ($Stream.Length -lt $length) { throw 'client_release_mismatch' }
  $Stream.Position = $Stream.Length - $length
  $reader = [IO.BinaryReader]::new($Stream, [Text.Encoding]::ASCII, $true)
  try {
    $end = $reader.ReadBytes($length)
    if ([BitConverter]::ToUInt32($end, 0) -ne 0x06054b50 -or
        [BitConverter]::ToUInt16($end, 20) -ne $expected.Length -or
        [Text.Encoding]::ASCII.GetString($end, 22, $expected.Length) -cne $expected) { throw 'client_release_mismatch' }
  } finally { $reader.Dispose() }
}

function Expand-WaClient([string]$Stage, [byte[]]$Installer, [string]$Destination, $Release, [string]$Base) {
  $hashes = Get-WaVerifiedSums $Stage $Release
  $asset = 'wa-windows-x64.zip'
  $zip = Join-Path $Stage $asset
  $checksum = [IO.File]::ReadAllBytes("$zip.sha256")
  if ((Get-WaDigest $Installer) -cne $hashes['install-windows.ps1']) { throw 'signed_installer_mismatch' }
  if ((Get-WaDigest $checksum) -cne $hashes["$asset.sha256"]) { throw 'signed_checksum_mismatch' }
  if ([Text.Encoding]::ASCII.GetString($checksum) -cne ($hashes[$asset] + "  $asset`n")) { throw 'invalid_client_checksum' }
  if ($Base) { $zip = Get-WaClientAsset $zip "$Base/$asset" $hashes[$asset] }
  # Deny replacement between hashing, member inspection and extraction on Windows.
  $lock = [IO.File]::Open($zip, 'Open', 'Read', 'Read')
  try {
    if ((Get-FileHash -InputStream $lock -Algorithm SHA256).Hash -ne $hashes[$asset]) { throw 'signed_zip_mismatch' }
    Assert-WaZipBinding $lock $Release
    Expand-WaVerifiedArchive $zip $Destination
  } finally { $lock.Dispose() }
}

function Expand-WaVerifiedArchive([string]$Zip, [string]$Destination) {
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
  try {
    $seen = @{}
    foreach ($entry in $archive.Entries) {
      $name = $entry.FullName
      if ($name -cnotmatch '^(wa(-term|-operations-supervisor|-window)?\.exe|WebView2Loader\.dll|LICENSE|scripts/lib/windows-bash\.ps1|scripts/terminal-profile\.ps1|assets/terminal/(WA-Mono-Regular\.ttf|profile\.json|LICENSE\.txt)|ui/([a-zA-Z0-9_.-]+/)*[a-zA-Z0-9_.-]+)$' -or
          $name -match '\.(/|$)' -or $seen.ContainsKey($name)) { throw "unexpected_client_member: $name" }
      $seen[$name] = $true
    }
  } finally { $archive.Dispose() }
  [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Destination)
  foreach ($member in @('wa.exe', 'wa-term.exe', 'wa-operations-supervisor.exe', 'wa-window.exe', 'WebView2Loader.dll', 'LICENSE', 'ui/index.html', 'scripts/lib/windows-bash.ps1',
                        'assets/terminal/WA-Mono-Regular.ttf', 'assets/terminal/profile.json', 'assets/terminal/LICENSE.txt', 'scripts/terminal-profile.ps1')) {
    $file = Get-Item -LiteralPath (Join-Path $Destination $member) -ErrorAction SilentlyContinue
    if (!$file -or $file.PSIsContainer -or !$file.Length) { throw "Missing or empty release member: $member" }
  }
}

# Compare the entire verified staging tree, including generated files, before
# deciding not to swap. Never follow an installed junction into another tree.
function Test-WaClientFiles([string]$Next, [string]$Bin) {
  if (![IO.Directory]::Exists($Bin)) { return $false }
  $installed = [IO.DirectoryInfo]::new($Bin)
  if ($installed.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
  $expected = [IO.DirectoryInfo]::new($Next).GetFileSystemInfos()
  if ($expected.Length -ne $installed.GetFileSystemInfos().Length) { return $false }
  foreach ($item in $expected) {
    $path = [IO.Path]::Combine($Bin, $item.Name)
    if ($item -is [IO.DirectoryInfo]) {
      if (!(Test-WaClientFiles $item.FullName $path)) { return $false }
    } else {
      $live = [IO.FileInfo]::new($path)
      if (!$live.Exists -or ($live.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
          $live.Length -ne $item.Length) { return $false }
      $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
      if (!$hash -or $hash -cne (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash) { return $false }
    }
  }
  return $true
}

function Set-WaClientPath([string]$CommandDir) {
  $path = [Environment]::GetEnvironmentVariable('Path', 'User')
  $other = @($path -split ';' | Where-Object { $_ -and $_.Trim().TrimEnd('\') -ne $commandDir })
  $newPath = (@($commandDir) + $other) -join ';'
  if ($path -cne $newPath) { [Environment]::SetEnvironmentVariable('Path', $newPath, 'User') }
}

function Install-WaClientFiles([string]$Stage, [string]$Bin, [string]$CommandDir, [bool]$FreshGuest) {
  $next = Join-Path $Stage 'new'
  $old = Join-Path $stage 'previous'
  $unchanged = !$freshGuest -and (Test-WaClientFiles $next $bin)
  if (!$unchanged -and (Test-Path -LiteralPath $bin)) {
    try { [IO.Directory]::Move($bin, $old) }
    catch { throw "Cannot move $bin. Close running WA programs and retry: $_" }
  }
  $swapped = $false
  $created = $false
  try {
    if (!$unchanged) {
      [IO.Directory]::Move($next, $bin)
      $swapped = $true
    }
    if ($freshGuest) {
      $guestHome = Join-Path ([IO.Directory]::GetParent($Bin).FullName) 'guest'
      [IO.Directory]::Move((Join-Path $Stage 'guest'), $guestHome)
      $created = $true
    }
    Set-WaClientPath $CommandDir
  } catch {
    # Never roll a published identity back into the disposable staging tree.
    if ($created) { throw "Guest installed, but PATH update failed. Run $commandDir\wa.cmd directly or rerun -Guest: $_" }
    if ($swapped) { [IO.Directory]::Move($bin, $next) }
    if (Test-Path -LiteralPath $old) { [IO.Directory]::Move($old, $bin) }
    throw
  }
  return $unchanged
}

function New-WaLocalGuest([string]$Directory, [string]$Name, [string]$Exe) {
  if ([string]::IsNullOrWhiteSpace($Name) -or $Name.Length -gt 80 -or $Name -match '[\x00-\x1f\x7f]') { throw 'invalid_guest_name' }
  New-Item -ItemType Directory -Path $Directory | Out-Null
  $config = Join-Path $Directory '.wasm-agent'
  New-Item -ItemType Directory -Path $config | Out-Null
  # Native role/name files are read before registration. Never import an env or write a grant.
  [IO.File]::WriteAllText((Join-Path $config 'node.role'), "guest`n")
  [IO.File]::WriteAllText((Join-Path $config 'node.name'), ($Name.Trim() + "`n"))
  return New-WaClientProbe $Directory $Exe 'node'
}

function New-WaClientProbe([string]$Directory, [string]$Exe, [string]$Arguments) {
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = $Exe
  $start.Arguments = $Arguments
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

# Use the verified native client in the node's final home, never a PATH entry
# or an inherited vault. Windows has durable user-scope DPAPI; no printed code.
function Invoke-WaVaultProbe([Diagnostics.ProcessStartInfo]$Start) {
  $process = [Diagnostics.Process]::Start($Start)
  try {
    $reply = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw "vault_command_failed: $($Start.Arguments); check wa vault status" }
    if ($Start.Arguments -ne 'vault init --no-recovery') { return $reply }
  } finally { $process.Dispose() }
}

function Initialize-WaClientVault([string]$Directory, [string]$Exe) {
  $config = Join-Path $Directory '.wasm-agent'
  $vault = Join-Path $config 'vault'
  foreach ($dir in @($config, $vault)) {
    if ((Test-Path -LiteralPath $dir) -and ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "vault_reparse_point: $dir"
    }
  }
  $start = New-WaClientProbe $Directory $Exe 'vault --help'
  $start.EnvironmentVariables['WASM_AGENT_VAULT_DIR'] = $vault
  $usage = Invoke-WaVaultProbe $start
  if ($usage -cnotmatch '(?m)^usage: wa vault <command>') { throw 'vault_help_failed' }
  if ($usage -cmatch '(?m)^  ensure ') {
    $start.Arguments = 'vault ensure --json'
    $result = (Invoke-WaVaultProbe $start) | ConvertFrom-Json
    if ($result.provisioned -ne $true) { throw 'vault_not_ready' }
    if ($result.state -ceq 'owner_required') {
      Write-Output 'Node vault: owner_required; verify saved recovery or passphrase privately.'
    } elseif ($result.state -ceq 'ready' -and $result.verified -eq $true) {
      Write-Output 'Node vault: present, durable slot verified.'
    } else { throw 'vault_not_ready' }
    return
  }
  if ($usage -cnotmatch '(?m)^  status ' -or $usage -cnotmatch '(?m)^  init ') { throw 'vault_help_failed' }
  $start.Arguments = 'vault status'
  $state = (Invoke-WaVaultProbe $start) -split '\r?\n'
  if ((($state -cmatch '^root:') -join ',') -ceq 'root: missing') {
    $start.Arguments = 'vault init --no-recovery'
    [void](Invoke-WaVaultProbe $start)
    $start.Arguments = 'vault status'
    $state = (Invoke-WaVaultProbe $start) -split '\r?\n'
  }
  if ((($state -cmatch '^root:') -join ',') -cne 'root: present' -or
      (($state -cmatch '^durable slots:') -join ',') -cnotmatch '^durable slots: [1-9][0-9]* \(automatic: [0-9]+\)$' -or
      !($state -cmatch '^slot [^\t]+\t(dpapi|passphrase|recovery)\t(automatic|needs a human \(wa vault unlock\))\t')) {
    throw 'vault_not_ready: preserve the existing vault; inspect wa vault status'
  }
  Write-Output 'Node vault: legacy release, durable slot present; unlock not verified.'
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
if /I "%~1"=="setup" if /I not "%~2"=="fonts" if /I not "%~2"=="terminal" goto setup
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
  $release = Get-WaLatest
  $base = "https://github.com/Magaav/wasm-agent/releases/download/$($release.Tag)"
  Assert-WaClientUpdate $bin $release
  $stage = Join-Path $root ([guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $stage | Out-Null
  $zip = Join-Path $stage $asset
  $checksum = "$zip.sha256"
  $manifest = Join-Path $stage 'SHA256SUMS'
  foreach ($file in @($manifest, "$manifest.sig", $checksum)) {
    $name = Split-Path -Leaf $file
    try { Invoke-WebRequest -UseBasicParsing "$base/$name" -OutFile $file -TimeoutSec 180 }
    catch { throw "Cannot download $name from GitHub Latest: $_" }
  }
  $next = Join-Path $stage 'new'
  # The pinned paste line creates a script block from the exact UTF-8 script.
  # Bind the running copy to the release, not a second download of the script.
  $installer = [Text.Encoding]::UTF8.GetBytes($MyInvocation.MyCommand.ScriptBlock.ToString())
  Expand-WaClient $stage $installer $next $release $base
  # Only signed, validated package members may run from here on.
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
  if ($Guest) { Write-WaClientShim $next }
  $mode = if ($Guest) { 'guest' } else { 'standalone' }
  $marker = "$mode-v2 $($release.Tag) $($release.Assets['SHA256SUMS'])"
  [IO.File]::WriteAllText((Join-Path $next '.wa-client'), $marker)
  if ($freshGuest) {
    $guestStage = Join-Path $stage 'guest'
    $probe = New-WaLocalGuest $guestStage $nameInput (Join-Path $next 'wa.exe')
    $id = Invoke-WaGuestIdentity $probe (Join-Path $guestStage '.wasm-agent')
  }
  if ((Get-WaClientPlan $env:LOCALAPPDATA $env:USERPROFILE $Guest) -ne $plan) { throw 'installation_changed: retry' }
  Assert-WaClientUpdate $bin $release
  $unchanged = Install-WaClientFiles $stage $bin $commandDir $freshGuest
  $nodeHome = if ($Guest) { $guestHome } else { $env:USERPROFILE }
  Initialize-WaClientVault $nodeHome (Join-Path $bin 'wa.exe')
  # The persisted user PATH is not reloaded by the shell that invoked this script.
  # Keep process-only entries; never write them back to the user's PATH.
  $remaining = @($env:Path -split ';' | Where-Object { $_.Trim().TrimEnd('\') -ne $commandDir })
  $env:Path = (@($commandDir) + $remaining) -join ';'
  # The bundled faces (ui/fonts) are installed and registered for this user, so the terminal can draw
  # the icons; the record lands in the home this install uses. Never fails the install.
  $waFonts = Join-Path $bin 'wa.exe'
  if (Test-Path -LiteralPath $waFonts) {
    $previousHome = $env:WASM_AGENT_HOME
    if ($Guest) { $env:WASM_AGENT_HOME = $guestHome } else { Remove-Item Env:WASM_AGENT_HOME -ErrorAction SilentlyContinue }
    try { & $waFonts setup fonts --register-only 2>&1 | ForEach-Object { Write-Output $_ } }
    catch { Write-Warning "wa setup fonts failed: $($_.Exception.Message)" }
    finally {
      if ($null -eq $previousHome) { Remove-Item Env:WASM_AGENT_HOME -ErrorAction SilentlyContinue }
      else { $env:WASM_AGENT_HOME = $previousHome }
    }
  }
  Write-Output 'Optional Windows Terminal profile (WA only): wa setup terminal --preview. Check: wa doctor terminal.'
  if ($unchanged) { Write-Output 'Client already matches the verified release; no swap or new backup.' }
  if ($Guest) {
    $entry = Join-Path $commandDir 'wa.cmd'
    Write-Output "Guest terminal: $entry (wa in a new terminal). State: $guestHome"
    if ($freshGuest) {
      Write-Output "Local guest $id. Not enrolled. wa setup explains optional pairing; only approve operators you trust."
      $launch = $true
    } elseif (!$unchanged) { Write-Output 'Guest client updated; no identity, access or running terminal changed.' }
  } elseif (!$unchanged) { Write-Output "Installed to $bin. Run wa --version in this PowerShell session or a new terminal." }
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
