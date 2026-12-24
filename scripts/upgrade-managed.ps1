# Run externally from an independently verified, extracted managed Windows ZIP.
# Never load code from the installed tree, launch WA or write to the private home.
[CmdletBinding()]
param(
  [Parameter(Mandatory=$true)][string]$ArchivePath,
  [Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedSha256,
  [string]$LocalRoot = [Environment]::GetFolderPath('LocalApplicationData')
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/release-package.ps1')
. (Join-Path $PSScriptRoot 'lib/first-run.ps1')
. (Join-Path $PSScriptRoot 'lib/managed-guest.ps1')

function Assert-GuestLayout {
  foreach ($path in @($local, $data, $config, $cli, $shim, (Join-Path $config 'env'),
                     (Join-Path $config 'enrollment.json'), (Join-Path $config 'node.key'))) {
    $item = Get-Item -Force -LiteralPath $path
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'indirect_guest_path' }
    if ($path -notin @($local,$data,$config,$cli) -and ($item.PSIsContainer -or !$item.Length)) { throw 'invalid_guest_file' }
  }
  $settings = Read-WaConfiguration $config
  $profile = Read-WaEnrollment $config
  if ($settings['WASM_AGENT_NODE_ROLE'] -cne 'guest' -or $profile.local_role -cne 'guest' -or
      !$profile.operators -or $profile.operators -isnot [array]) { throw 'managed_guest_required' }
  foreach ($pin in $profile.operators) {
    if ($pin.node_id -cnotmatch '^[0-9a-f]{32}$' -or $pin.public_key -cnotmatch '^[0-9a-f]{64}$') {
      throw 'invalid_operator_pin'
    }
  }
  $lines = [IO.File]::ReadAllLines($shim)
  if ($lines -notcontains ('set "WASM_AGENT_HOME=' + $data.Replace('%','%%') + '"') -or
      $lines -notcontains ('"' + (Join-Path $install 'bin/wa.cmd').Replace('%','%%') + '" %*')) {
    throw 'managed_shim_mismatch'
  }
}

function Test-InstalledPackage([string]$Path) {
  # Only the old side may have the shell stub, pre-MinGit or pre-renderer inventory.
  $files = @(Get-WaReleaseFiles)
  # Only a complete pre-profile inventory is a valid predecessor. The full
  # manifest and file hashes below still reject a partial or damaged profile.
  if (!(Test-Path -LiteralPath (Join-Path $Path 'scripts/terminal-profile.ps1'))) {
    $files = @($files | Where-Object { $_ -cne 'scripts/terminal-profile.ps1' -and $_ -cnotlike 'assets/terminal/*' })
  }
  if (Test-Path -LiteralPath (Join-Path $Path 'scripts/upgrade.sh')) {
    $files = $files -replace '^scripts/upgrade-managed\.ps1$', 'scripts/upgrade.sh'
    if (!(Test-Path -LiteralPath (Join-Path $Path 'scripts/lib/windows-bash.ps1'))) {
      $files = $files -cne 'scripts/lib/windows-bash.ps1'
      if (!(Test-Path -LiteralPath (Join-Path $Path 'wa-term.exe'))) { $files = $files -cne 'wa-term.exe' }
    }
  }
  # A pre-view installation must match the entire prior inventory. Keeping
  # even one view asset or a manifest record will fail the checks below.
  if (!(Test-Path -LiteralPath (Join-Path $Path 'ui/omni.js'))) {
    $files = @($files | Where-Object { $_ -cne 'ui/omni.js' -and $_ -cnotlike 'ui/terminal/*' })
  }
  $verified = Test-WaPackageInventory $Path $files
  # Read only after the inventory has rejected links and verified the files.
  if ($files -cnotcontains 'ui/omni.js' -and
      (Select-String -LiteralPath (Join-Path $Path 'ui/app.js') -SimpleMatch -CaseSensitive -Quiet -Pattern './omni.js')) {
    throw 'incomplete_terminal_view'
  }
  $verified
}

function Assert-Stopped {
  $prefix = $install + [IO.Path]::DirectorySeparatorChar
  foreach ($process in Get-Process) {
    if ($process.ProcessName -notin @('wa','wa-term','wa-window','wa-sentinel','wa-operations-supervisor')) { continue }
    if (!$process.Path -or $process.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
      throw "managed_program_in_use: PID $($process.Id)"
    }
  }
  foreach ($file in Get-ChildItem -LiteralPath $install -File -Filter '*.exe') {
    try { [IO.File]::Open($file.FullName, 'Open', 'Read', 'None').Dispose() }
    catch { throw "managed_program_in_use: $($file.Name)" }
  }
}

function Expand-ApprovedPackage([string]$Destination) {
  Add-Type -AssemblyName System.IO.Compression
  $inputFile = [IO.File]::OpenRead($ArchivePath)
  try {
    if ((Get-FileHash -InputStream $inputFile -Algorithm SHA256).Hash -ne $ExpectedSha256) {
      throw 'archive_checksum_mismatch'
    }
    $inputFile.Position = 0
    $zip = [IO.Compression.ZipArchive]::new($inputFile, [IO.Compression.ZipArchiveMode]::Read)
    try {
      $allowed = @(Get-WaReleaseFiles) + 'manifest.json'
      $total = 0L
      foreach ($entry in $zip.Entries) {
        $name = $entry.FullName.Replace('\','/')
        if ($allowed -cnotcontains $name) { throw "unexpected_archive_member: $name" }
        $total += $entry.Length
        if ($total -gt 1GB) { throw 'archive_too_large' }
        $path = Join-Path $Destination $name
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
        $outputFile = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
        try {
          $stream = $entry.Open()
          try { $stream.CopyTo($outputFile) } finally { $stream.Dispose() }
        } finally { $outputFile.Dispose() }
      }
    } finally { $zip.Dispose() }
  } finally { $inputFile.Dispose() }
  Test-WaReleasePackage $Destination
}

if (![IO.Path]::IsPathRooted($LocalRoot) -or ![IO.Path]::IsPathRooted($ArchivePath)) { throw 'absolute_paths_required' }
$local = [IO.Path]::GetFullPath($LocalRoot)
$install = Join-Path $local 'wasm-agent-service'
$data = Join-Path $local 'wasm-agent-service-data'
$config = Join-Path $data '.wasm-agent'
$cli = Join-Path $local 'wasm-agent-service-cli'
$shim = Join-Path $cli 'wa.cmd'
$backup = "$install.previous"
$stage = "$install.stage-$([guid]::NewGuid().ToString('N'))"
if (Test-Path -LiteralPath $backup) { throw "rollback_exists: preserve $backup" }
Assert-GuestLayout
$before = Test-InstalledPackage $install
Assert-Stopped
try {
  $candidate = Expand-ApprovedPackage $stage
  $manifestHash = (Get-FileHash -LiteralPath (Join-Path $stage 'manifest.json') -Algorithm SHA256).Hash
  Write-Host "Replace stopped $install ($($before.version)) with $($candidate.version) from $($candidate.source_commit)?"
  Write-Host "Old program will remain at $backup. No changes to guest data or access."
  if ((Read-Host 'After backing up program, shim and private state, type UPGRADE to confirm') -cne 'UPGRADE') {
    throw 'maintenance_cancelled'
  }
  Assert-GuestLayout
  $placed = $false
  Assert-Stopped
  [IO.Directory]::Move($install, $backup)
  try {
    Test-InstalledPackage $backup | Out-Null
    [IO.Directory]::Move($stage, $install)
    $placed = $true
    $after = Test-WaReleasePackage $install
    if ((Get-FileHash -LiteralPath (Join-Path $install 'manifest.json') -Algorithm SHA256).Hash -cne $manifestHash) {
      throw 'package_changed'
    }
  } catch {
    $failure = $_
    try {
      if ($placed) { [IO.Directory]::Move($install, $stage) }
      [IO.Directory]::Move($backup, $install)
    } catch { throw "rollback_failed: preserve $backup and $install; do not launch WA" }
    throw $failure
  }
  Write-Output "Verified program files: $($after.version) $($after.source_commit). WA remains stopped. Rollback: $backup"
  try { Install-WaFonts -Install $install -Config $config } catch { Write-Warning "wa setup fonts failed: $($_.Exception.Message)" }
} finally {
  if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
