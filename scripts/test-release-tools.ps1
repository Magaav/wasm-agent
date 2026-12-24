# Hermetic mutation tests. Synthetic files prove the verifier, not a working agent.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/release-package.ps1')
$work = Join-Path ([IO.Path]::GetTempPath()) ('wa-release-test-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
$utf8 = New-Object Text.UTF8Encoding($false)
$checks = 0

function New-Fixture([string]$Name, [switch]$Legacy, [switch]$ImportOnly) {
  $folder = Join-Path $work $Name
  New-Item -ItemType Directory -Path $folder | Out-Null
  $assets = @(Get-WaReleaseFiles)
  if ($Legacy) {
    $assets = @($assets | Where-Object { $_ -cne 'scripts/terminal-profile.ps1' -and $_ -cnotlike 'assets/terminal/*' })
    $assets = ($assets -cne 'scripts/lib/windows-bash.ps1' -cne 'wa-term.exe') -replace '^scripts/upgrade-managed\.ps1$', 'scripts/upgrade.sh'
  }
  if ($Legacy -or $ImportOnly) {
    $assets = @($assets | Where-Object { $_ -cne 'ui/omni.js' -and $_ -cnotlike 'ui/terminal/*' })
  }
  $records = @(foreach ($asset in $assets) {
    $path = Join-Path $folder $asset
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    if ($ImportOnly -and $asset -ceq 'ui/app.js') {
      [IO.File]::WriteAllText($path, 'import("./omni.js")', $utf8)
    } elseif (!$Legacy -and $asset -like 'scripts/*.ps1' -and $asset -ne 'scripts/first-run.ps1') {
      Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot) $asset) -Destination $path
    } else {
      [IO.File]::WriteAllText($path, "synthetic fixture: $Name $asset`n", $utf8)
    }
    [ordered]@{
      path = $asset; bytes = (Get-Item -LiteralPath $path).Length
      sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
  })
  $revision = if ($Legacy) { 'b' * 40 } else { 'a' * 40 }
  $manifest = [ordered]@{
    schema = 1; version = '0.1.0-test.1'; status = 'candidate-unverified'
    source_commit = $revision; target = 'x86_64-pc-windows-msvc'; files = $records
  }
  [IO.File]::WriteAllText((Join-Path $folder 'manifest.json'),
    ($manifest | ConvertTo-Json -Depth 5), $utf8)
  return $folder
}

function Change-Manifest([string]$Folder, [scriptblock]$Change) {
  $path = Join-Path $Folder 'manifest.json'
  $manifest = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
  & $Change $manifest
  [IO.File]::WriteAllText($path, ($manifest | ConvertTo-Json -Depth 5), $utf8)
}

function Reject([string]$Name, [scriptblock]$Mutate, [string]$Expected) {
  $folder = New-Fixture $Name
  & $Mutate $folder
  $caught = $null
  try { Test-WaReleasePackage $folder | Out-Null }
  catch { $caught = $_.Exception.Message }
  if (-not $caught -or $caught -notlike "*$Expected*") {
    throw "negative_control_failed: $Name expected $Expected; got $caught"
  }
  $script:checks++
  Write-Output "PASS refuses $Name"
}

try {
  $files = @(Get-WaReleaseFiles)
  if ($files -contains 'scripts/upgrade.sh' -or $files -cnotcontains 'scripts/upgrade-managed.ps1') {
    throw 'standalone_managed_upgrade_required'
  }
  $good = New-Fixture 'valid package with spaces'
  $result = Test-WaReleasePackage $good
  if ($result.files -ne @(Get-WaReleaseFiles).Count -or $result.status -cne 'integrity-only') { throw 'positive_control_failed' }
  $checks++
  Write-Output 'PASS complete synthetic candidate (integrity only)'

  Reject 'changed-bytes-same-size' {
    param($p)
    $path = Join-Path $p 'wa.exe'
    $bytes = [IO.File]::ReadAllBytes($path); $bytes[0] = 88
    [IO.File]::WriteAllBytes($path, $bytes)
  } 'asset_hash_mismatch'
  foreach ($member in @('ui/omni.js', 'ui/terminal/display.wasm', 'ui/terminal/profile.json',
                         'ui/terminal/WA-Mono-Regular.ttf', 'ui/terminal/LICENSE.txt')) {
    if ($files -cnotcontains $member) { throw "missing_view_inventory: $member" }
  }
  Reject 'missing-display-guest' { param($p); Remove-Item -LiteralPath (Join-Path $p 'ui/terminal/display.wasm') } 'does not exist'
  Reject 'truncated-file' {
    param($p); [IO.File]::WriteAllText((Join-Path $p 'ui/app.js'), 'x', $utf8)
  } 'asset_size_mismatch'
  Reject 'missing-asset' { param($p); Remove-Item -LiteralPath (Join-Path $p 'WebView2Loader.dll') } 'does not exist'
  Reject 'missing-terminal-font' { param($p); Remove-Item -LiteralPath (Join-Path $p 'assets/terminal/WA-Mono-Regular.ttf') } 'does not exist'
  Reject 'unexpected-config' {
    param($p); [IO.File]::WriteAllText((Join-Path $p 'env'), 'not-a-real-secret', $utf8)
  } 'unexpected_asset'
  Reject 'maintainer-instructions' {
    param($p); [IO.File]::WriteAllText((Join-Path $p 'AGENTS.md'), 'developer-only', $utf8)
  } 'unexpected_asset'
  Reject 'missing-manifest-entry' {
    param($p); Change-Manifest $p { param($m); $m.files = @($m.files | Select-Object -Skip 1) }
  } 'manifest_file_count'
  Reject 'duplicate-manifest-entry' {
    param($p); Change-Manifest $p { param($m); $m.files[1] = $m.files[0] }
  } 'invalid_or_duplicate_asset'
  Reject 'path-traversal' {
    param($p); Change-Manifest $p { param($m); $m.files[0].path = '../wa.exe' }
  } 'invalid_or_duplicate_asset'
  Reject 'absolute-path' {
    param($p); Change-Manifest $p { param($m); $m.files[0].path = 'C:/wa.exe' }
  } 'invalid_or_duplicate_asset'
  Reject 'malformed-hash' {
    param($p); Change-Manifest $p { param($m); $m.files[0].sha256 = 'unknown' }
  } 'invalid_asset_record'
  Reject 'unproven-release-status' {
    param($p); Change-Manifest $p { param($m); $m.status = 'release-ready' }
  } 'unsupported_manifest'
  Reject 'unknown-schema' {
    param($p); Change-Manifest $p { param($m); $m.schema = 2 }
  } 'unsupported_manifest'
  Reject 'unknown-source' {
    param($p); Change-Manifest $p { param($m); $m.source_commit = 'unknown' }
  } 'invalid_candidate_identity'
  Reject 'wrong-target' {
    param($p); Change-Manifest $p { param($m); $m.target = 'aarch64-unknown-linux-gnu' }
  } 'invalid_candidate_identity'
  Reject 'stable-release-label' {
    param($p); Change-Manifest $p { param($m); $m.version = '1.0.0' }
  } 'invalid_candidate_identity'

  # Archive extraction must preserve the same bytes/inventory.
  $zip = Join-Path $work 'candidate.zip'
  Compress-Archive -Path (Join-Path $good '*') -DestinationPath $zip
  $extracted = Join-Path $work 'extracted'
  Expand-Archive -LiteralPath $zip -DestinationPath $extracted
  Test-WaReleasePackage $extracted | Out-Null
  $checks++
  Write-Output 'PASS synthetic archive round trip'

  # Run only the packaged maintenance script and its actual helpers; no native binaries.
  $root = Join-Path $work 'Local AppData'
  $installed = New-Fixture 'Local AppData/wasm-agent-service' -ImportOnly
  $homeDir = Join-Path $root 'wasm-agent-service-data'
  $private = Join-Path $homeDir '.wasm-agent'
  $cli = Join-Path $root 'wasm-agent-service-cli'
  foreach ($directory in @($private,$cli)) { [IO.Directory]::CreateDirectory($directory) | Out-Null }
  foreach ($leaf in @('node.key','memory.db','node.name')) {
    [IO.File]::WriteAllText((Join-Path $private $leaf), "fixture $leaf")
  }
  $envFile = Join-Path $private 'env'
  [IO.File]::WriteAllText($envFile, "WASM_AGENT_NODE_ROLE=guest`nWASM_AGENT_MANAGED=1`n")
  $enrollment = @{schema=1; local_role='guest'; active=$false; expires_at=1; consent_id='revoked'
    operators=@(@{node_id='a'*32; public_key='b'*64})}
  [IO.File]::WriteAllText((Join-Path $private 'enrollment.json'), ($enrollment | ConvertTo-Json -Depth 5))
  $shimFile = Join-Path $cli 'wa.cmd'
  $command = Join-Path $installed 'bin/wa.cmd'
  [IO.File]::WriteAllText($shimFile, ('set "WASM_AGENT_HOME=' + $homeDir + '"' + "`r`n" + '"' + $command + '" %*'))
  function Snapshot($Folder) {
    $rows = foreach ($item in Get-ChildItem -LiteralPath $Folder -File -Force -Recurse) {
      $item.FullName.Substring($Folder.Length) + ':' + (Get-FileHash -LiteralPath $item.FullName).Hash
    }
    ($rows | Sort-Object) -join ';'
  }
  $oldProgram = Snapshot $installed
  $oldHome = Snapshot $homeDir
  $oldShim = Snapshot $cli
  $upgrade = Join-Path $extracted 'scripts/upgrade-managed.ps1'
  $digest = (Get-FileHash -LiteralPath $zip).Hash
  $options = @{LocalRoot=$root; ArchivePath=$zip; ExpectedSha256=$digest}
  $response = 'UPGRADE'
  # Never depend on other WA processes (or their visibility) on the build machine.
  $processPath = Join-Path $work 'unrelated/wa.exe'
  function Get-Process { [pscustomobject]@{ ProcessName='wa'; Id=123; Path=$processPath } }
  function Read-Host {
    if ($response -eq 'manifest') {
      $pending = Get-ChildItem -LiteralPath $root -Directory -Filter '*.stage-*'
      [IO.File]::AppendAllText((Join-Path $pending.FullName 'manifest.json'), ' ')
      return 'UPGRADE'
    }
    if ($response -eq 'damage') {
      $pending = Get-ChildItem -LiteralPath $root -Directory -Filter '*.stage-*'
      [IO.File]::AppendAllText((Join-Path $pending.FullName 'wa-term.exe'), 'damage')
      return 'UPGRADE'
    }
    return $response
  }
  function Refuse-Upgrade($Reason) {
    $message = ''
    try { & $upgrade @options | Out-Null } catch { $message = $_.Exception.Message }
    if ($message -notlike "*$Reason*") { throw "expected $Reason, got $message" }
    if ((Snapshot $installed) -cne $oldProgram -or (Test-Path -LiteralPath "$installed.previous") -or
        (Get-ChildItem -LiteralPath $root -Directory -Filter '*.stage-*')) { throw 'upgrade_not_rolled_back' }
    $script:checks++; Write-Output "PASS managed upgrade refuses $Reason"
  }
  Push-Location $work
  try {
    # The prior manifest and all file hashes match, but the page needs the missing view.
    $response = 'cancel'
    Refuse-Upgrade 'incomplete_terminal_view'
    [IO.Directory]::Move($installed, (Join-Path $work 'import-only'))
    $installed = New-Fixture 'Local AppData/wasm-agent-service' -Legacy
    $oldProgram = Snapshot $installed
    $response = 'UPGRADE'
    [IO.File]::WriteAllText($envFile, "WASM_AGENT_NODE_ROLE=master`nWASM_AGENT_MANAGED=1`n")
    Refuse-Upgrade 'managed_guest_required'
    [IO.File]::WriteAllText($envFile, "WASM_AGENT_NODE_ROLE=guest`nWASM_AGENT_MANAGED=1`n")
    $key = Join-Path $private 'node.key'
    [IO.File]::Move($key, "$key.saved")
    Refuse-Upgrade 'node.key'
    [IO.File]::Move("$key.saved", $key)
    $options.ExpectedSha256 = '0' * 64
    Refuse-Upgrade 'archive_checksum_mismatch'
    $options.ExpectedSha256 = $digest
    $bad = New-Fixture 'bad upgrade'
    Remove-Item -LiteralPath (Join-Path $bad 'scripts/lib/windows-bash.ps1')
    $options.ArchivePath = Join-Path $work 'missing-helper.zip'
    Compress-Archive -Path (Join-Path $bad '*') -DestinationPath $options.ArchivePath
    $options.ExpectedSha256 = (Get-FileHash -LiteralPath $options.ArchivePath).Hash
    Refuse-Upgrade 'windows-bash.ps1'
    $options.ArchivePath = $zip; $options.ExpectedSha256 = $digest
    $response = 'cancel'
    Refuse-Upgrade 'maintenance_cancelled'
    $response = 'manifest'
    Refuse-Upgrade 'package_changed'
    $response = 'damage'
    Refuse-Upgrade 'asset_size_mismatch'
    $response = 'UPGRADE'
    $processPath = Join-Path $installed 'wa.exe'
    Refuse-Upgrade 'managed_program_in_use'
    $processPath = $null
    Refuse-Upgrade 'managed_program_in_use'
    $processPath = Join-Path $work 'unrelated/wa.exe'
    $busy = [IO.File]::OpenRead((Join-Path $installed 'wa.exe'))
    try { Refuse-Upgrade 'managed_program_in_use' } finally { $busy.Dispose() }
    & $upgrade @options
    Test-WaReleasePackage $installed | Out-Null
    $refusal = ''
    try { & $upgrade @options | Out-Null } catch { $refusal = $_.Exception.Message }
    if ($refusal -notlike '*rollback_exists*') { throw 'existing_backup_not_protected' }
    $checks++; Write-Output 'PASS second upgrade refuses to overwrite rollback'
    if ((Snapshot $installed) -cne (Snapshot $good) -or (Snapshot "$installed.previous") -cne $oldProgram -or
        (Snapshot $homeDir) -cne $oldHome -or (Snapshot $cli) -cne $oldShim) { throw 'maintenance_bytes_changed' }
    $checks++; Write-Output 'PASS legacy upgrade adds renderer; preserves previous program, key, DB, role, pins, revoked consent and launcher'
  } finally { Pop-Location }
  Write-Output "release tools: $checks passed; runtime and user journeys NOT TESTED"
} finally {
  Remove-Item -LiteralPath $work -Recurse -Force
}
