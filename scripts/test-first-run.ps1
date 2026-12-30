# Hermetic configuration tests. No provider calls, live user state or installations.
param([switch]$ClientOnly, [string]$VerifierPackage, [string]$SignedCut, [string]$CutTag, [string]$CutCommit)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/first-run.ps1')
$work = Join-Path ([IO.Path]::GetTempPath()) ('wa-first-run-' + [guid]::NewGuid())
$config = Join-Path $work '.wasm-agent'
$workspace = Join-Path $work 'workspace with spaces'
$oldEnvironment = @{}
$checks = 0
function Check([bool]$Value, [string]$Label) {
  if (-not $Value) { throw "FAIL: $Label" }
  $script:checks++; Write-Output "PASS $Label"
}
function Refuse([scriptblock]$Action, [string]$Reason) {
  $message = ''
  try { & $Action } catch { $message = $_.Exception.Message }
  Check ($message -like "*$Reason*") "refuses $Reason"
}
# Invoked by test-linux-channel.sh against the real stager and test-key signer.
# Work on copies only. Never dot-source, launch or install fixture contents.
function Test-PublishedClient([byte[]]$Installer) {
  $stage = Join-Path $work 'signed release'
  $out = Join-Path $work 'extracted'
  [void][IO.Directory]::CreateDirectory($stage)
  $items = foreach ($f in Get-ChildItem -LiteralPath $SignedCut -File) {
    [IO.File]::Copy($f.FullName, (Join-Path $stage $f.Name))
    [pscustomobject]@{name=$f.Name;state='uploaded';size=$f.Length;digest=('sha256:' + (Get-FileHash -LiteralPath $f.FullName).Hash.ToLowerInvariant())}
  }
  $latest = [pscustomobject]@{tag_name=$CutTag;draft=$false;prerelease=$false;assets=$items}
  function Invoke-RestMethod([string]$Uri, [switch]$UseBasicParsing, [int]$TimeoutSec) {
    if ($Uri -ceq 'https://api.github.com/repos/Magaav/wasm-agent/releases/latest') { return $latest }
    if ($Uri -ceq "https://api.github.com/repos/Magaav/wasm-agent/commits/refs/tags/$CutTag") { return @{sha=$CutCommit} }
    throw "unexpected_request: $Uri"
  }
  $latest.prerelease = $true
  Refuse { Get-WaLatest } 'invalid_latest_release'
  $latest.prerelease = $false; $latest.assets = @($items + $items[0])
  Refuse { Get-WaLatest } 'invalid_latest_inventory'
  $latest.assets = $items
  $release = Get-WaLatest
  $zip = Join-Path $stage 'wa-windows-x64.zip'
  $sum = Join-Path $stage 'SHA256SUMS'
  $sig = [IO.File]::ReadAllText("$sum.sig")
  [IO.File]::Delete("$sum.sig")
  Refuse { Expand-WaClient $stage $Installer $out $release } 'missing_or_oversized_release_metadata'
  [IO.File]::WriteAllText("$sum.sig",$sig)
  $release.Tag = 'v1.1.1'
  Refuse { Expand-WaClient $stage $Installer $out $release } 'client_release_mismatch'
  $release.Tag = $CutTag; $release.Commit = $CutCommit.Substring(0,12) + ('0'*28)
  Refuse { Expand-WaClient $stage $Installer $out $release } 'client_release_mismatch'
  $release.Commit = $CutCommit
  Refuse { Expand-WaClient $stage ([byte[]](1,2,3)) $out $release } 'signed_installer_mismatch'
  $release.Assets['extra'] = '0' * 64
  Refuse { Expand-WaClient $stage $Installer $out $release } 'invalid_release_manifest'
  $release.Assets.Remove('extra')
  $zipBytes = [IO.File]::ReadAllBytes($zip)
  $sidecar = [IO.File]::ReadAllBytes("$zip.sha256")
  [IO.File]::AppendAllText($zip,'changed')
  Refuse { Expand-WaClient $stage $Installer $out $release } 'signed_zip_mismatch'
  [IO.File]::WriteAllText("$zip.sha256", ((Get-FileHash $zip).Hash.ToLowerInvariant() + "  wa-windows-x64.zip`n"))
  Refuse { Expand-WaClient $stage $Installer $out $release } 'signed_checksum_mismatch'
  [IO.File]::WriteAllBytes($zip,$zipBytes); [IO.File]::WriteAllBytes("$zip.sha256",$sidecar)
  $original = [IO.File]::ReadAllBytes($sum)
  [IO.File]::AppendAllText($sum,"extra`n")
  Refuse { Expand-WaClient $stage $Installer $out $release } 'release_metadata_changed'
  $release.Assets.SHA256SUMS = (Get-FileHash $sum).Hash.ToLowerInvariant()
  Refuse { Expand-WaClient $stage $Installer $out $release } 'release_manifest_digest_mismatch'
  Check (!(Test-Path -LiteralPath $out)) 'all mismatches refused before extraction'
  [IO.File]::WriteAllBytes($sum,$original)
  Expand-WaClient $stage $Installer $out (Get-WaLatest)
  Check (Test-Path -LiteralPath (Join-Path $out 'wa-term.exe')) 'exact signed publisher output extracted without executing any member'
  $requests = [Collections.Generic.List[string]]::new()
  function Invoke-WebRequest([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [int]$TimeoutSec) {
    if ($Uri -cne 'https://example.invalid/wa-windows-x64.zip') { throw 'unexpected_download' }
    $requests.Add($Uri)
    [IO.File]::WriteAllBytes($OutFile,$zipBytes)
  }
  $base = 'https://example.invalid'
  $release = Get-WaLatest
  [IO.File]::Delete($zip)
  Refuse { Expand-WaClient $stage ([byte[]](0)) $out $release $base } 'signed_installer_mismatch'
  Check ($requests.Count -eq 0) 'reject mismatched installer before downloading ZIP'
  Expand-WaClient $stage $Installer "$out-cold" $release $base
  [IO.File]::Delete($zip)
  Expand-WaClient $stage $Installer "$out-warm" $release $base
  Check ($requests.Count -eq 1 -and (Test-WaClientFiles $out "$out-cold") -and (Test-WaClientFiles $out "$out-warm")) 'one ZIP request across two identical signed installs'
  [IO.File]::Delete("$sum.sig")
  Refuse { Expand-WaClient $stage $Installer "$out-missing-signature" $release $base } 'missing_or_oversized_release_metadata'
  Check ($requests.Count -eq 1 -and !(Test-Path -LiteralPath "$out-missing-signature")) 'cached ZIP cannot authorize unsigned installation'
}

# Actual script and profile; all paths are disposable. Never invoke a launcher
# or access HKCU, even on a native Windows test runner.
function Test-TerminalProfile {
  . (Join-Path $PSScriptRoot 'terminal-profile.ps1')
  $reg = @{ path=$null; fail=$false; writes=0 }
  function Get-WaTerminalFontRegistration { return $reg.path }
  function Set-WaTerminalFontRegistration([string]$Path) {
    if ($reg.fail) { throw 'fixture_registration_failed' }
    $reg.path = $Path; $reg.writes++
  }
  function Remove-WaTerminalFontRegistration([string]$Path) {
    if ($reg.path -cne $Path) { throw 'unexpected_registry_removal' }
    $reg.path = $null
  }
  $localRoot = Join-Path $work 'Local & App Data'
  $bin = Join-Path $localRoot 'WA-Client/bin'
  $marker = Join-Path $bin '.wa-client'
  $settings = Join-Path $localRoot 'Microsoft/Windows Terminal/settings.json'
  $fragment = Join-Path $localRoot 'Microsoft/Windows Terminal/Fragments/wasm-agent/wa.json'
  $receipt = Join-Path $localRoot 'wasm-agent-terminal/ownership.json'
  $font = Join-Path $localRoot 'Microsoft/Windows/Fonts/WA-Mono-Regular.ttf'
  $assets = Join-Path $bin 'assets/terminal'
  [void][IO.Directory]::CreateDirectory($assets)
  [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($settings))
  [IO.File]::WriteAllText($settings,'// my settings')
  [IO.File]::WriteAllText((Join-Path $bin 'wa.exe'),'fixture')
  foreach ($file in 'profile.json','WA-Mono-Regular.ttf') {
    [IO.File]::Copy((Join-Path $PSScriptRoot "../assets/terminal/$file"), (Join-Path $assets $file))
  }
  function Run-Profile($Action) { Invoke-WaTerminal $Action $bin $localRoot $work }
  [IO.File]::WriteAllText($marker,('standalone-v2 v1.0.0 ' + ('a'*64)))
  Check ((Run-Profile Preview).Contains((Join-Path $bin 'wa.exe'))) 'standalone uses installed exe'
  [IO.File]::WriteAllText($marker,'guest')
  Refuse { Run-Profile Apply } 'terminal_invalid_client_marker'
  [IO.File]::WriteAllText($marker,('guest-v2 v1.0.0 ' + ('a'*64)))
  Refuse { Run-Profile Apply } 'terminal_launcher_missing'
  Write-WaClientShim $bin
  $shim = Join-Path $bin 'cli/wa.cmd'
  Check ([IO.File]::ReadAllText($shim).Contains('not "%~2"=="terminal"')) 'generated guest forwards terminal setup'
  Check ((Run-Profile Preview).Contains($shim) -and (Run-Profile Doctor).Contains('not installed')) 'guest preview and doctor select shim'
  Check (![IO.File]::Exists($receipt) -and ![IO.File]::Exists($font) -and ![IO.File]::Exists($fragment) -and !$reg.writes) 'preview and doctor read only'
  $sourceFace = Join-Path $assets 'WA-Mono-Regular.ttf'
  $originalFace = [IO.File]::ReadAllBytes($sourceFace)
  [IO.File]::WriteAllText($sourceFace,'not a font')
  Refuse { Run-Profile Apply } 'terminal_invalid_face'
  # Keep the real directory but strip every table payload.
  $directorySize = 12 + 16 * (256 * $originalFace[4] + $originalFace[5])
  [IO.File]::WriteAllBytes($sourceFace,$originalFace[0..($directorySize-1)])
  foreach ($profileMode in 'Doctor','Preview','Apply') {
    Refuse { Run-Profile $profileMode } 'terminal_invalid_face'
  }
  Check (![IO.File]::Exists($receipt) -and ![IO.File]::Exists($font) -and ![IO.File]::Exists($fragment) -and !$reg.writes) 'truncated tables refused before publication'
  [IO.File]::WriteAllBytes($sourceFace,$originalFace)
  # Hold the same lock from another thread; no sleeps or timing assumptions.
  $id = Get-WaTerminalDigest ([Text.Encoding]::UTF8.GetBytes($localRoot.ToUpperInvariant()))
  $lock = [Threading.Mutex]::new($true,"wa-terminal-$id")
  $worker = [PowerShell]::Create()
  try {
    [void]$worker.AddScript({
      param($scriptFile,$localRoot,$work,$bin)
      . $scriptFile
      function Invoke-WaTerminalLocked { throw 'fixture_lock_bypassed' }
      try { Invoke-WaTerminal Apply $bin $localRoot $work } catch { $_.Exception.Message }
    }.ToString())
    [void]$worker.AddArgument((Join-Path $PSScriptRoot 'terminal-profile.ps1')).AddArgument($localRoot).AddArgument($work).AddArgument($bin)
    $job = $worker.BeginInvoke()
    Check (($worker.EndInvoke($job) -join '') -ceq 'terminal_busy') 'competing command refuses before touching files or registry'
  } finally { $lock.ReleaseMutex(); $lock.Dispose(); $worker.Dispose() }
  $reg.fail = $true
  Refuse { Run-Profile Apply } 'fixture_registration_failed'
  Check (![IO.File]::Exists($font) -and ![IO.File]::Exists($fragment) -and ![IO.File]::Exists($receipt)) 'failed registration rolls back'
  $reg.fail = $false
  [void](Run-Profile Apply)
  $bytes = [IO.File]::ReadAllText($fragment)
  $data = $bytes | ConvertFrom-Json
  $entry = $data.profiles[0]; $scheme = $data.schemes[0]
  Check ($entry.commandline.EndsWith(('/d /v:off /s /c ""' + $shim + '""'))) 'cmd path preserves spaces and metacharacters'
  Check ($data.profiles.Count -eq 1 -and $entry.font.face -ceq 'WA Mono' -and $entry.cursorShape -ceq 'filledBox' -and $entry.padding -ceq '14') 'one dedicated WA profile, face, cursor and padding'
  Check ($scheme.name -ceq $entry.colorScheme -and $scheme.background -ceq '#1a1b26' -and $scheme.purple -ceq '#ad8ee6' -and $scheme.brightWhite -ceq '#c0caf5') 'Windows Terminal uses the shared palette'
  Check ($reg.path -ceq $font -and (Get-FileHash -LiteralPath $font).Hash -eq (Get-FileHash -LiteralPath (Join-Path $assets 'WA-Mono-Regular.ttf')).Hash) 'WA Mono registered from package bytes'
  Check ((Run-Profile Apply).Contains(': installed;') -and $reg.writes -eq 1 -and (Run-Profile Doctor).Contains(': installed;')) 'apply idempotent, doctor checks receipt'
  [IO.File]::AppendAllText($fragment,' ')
  Refuse { Run-Profile Undo } 'terminal_edited'
  Refuse { Run-Profile Apply } 'terminal_edited'
  Check ([IO.File]::ReadAllText($fragment) -ceq ($bytes + ' ') -and $reg.path -ceq $font) 'edited profile preserved'
  [IO.File]::WriteAllText($fragment,$bytes)
  $reg.path = 'another font'
  Refuse { Run-Profile Undo } 'terminal_edited'
  $reg.path = $font
  [IO.File]::AppendAllText($font,'modified')
  Refuse { Run-Profile Undo } 'terminal_edited'
  Check ([IO.File]::Exists($fragment) -and [IO.File]::Exists($receipt)) 'font edit prevents partial undo'
  [IO.File]::WriteAllBytes($font,$originalFace)
  [IO.File]::Delete($fragment)
  Check ((Run-Profile Doctor).Contains('incomplete')) 'detect interrupted install before fragment publication'
  Refuse { Run-Profile Apply } 'terminal_incomplete'
  [IO.File]::Delete($shim)
  [void](Run-Profile Undo)
  Check ((Run-Profile Undo).Contains('not installed') -and !$reg.path -and ![IO.File]::Exists($font) -and ![IO.File]::Exists($fragment)) 'undo works twice even if launcher removed'
  [IO.File]::WriteAllText($fragment,$bytes)
  Refuse { Run-Profile Undo } 'terminal_conflict'
  Refuse { Run-Profile Apply } 'terminal_conflict'
  Check ([IO.File]::ReadAllText($fragment) -ceq $bytes -and [IO.File]::ReadAllText($settings) -ceq '// my settings') 'unowned fragment and settings.json left untouched'
  $managed = Join-Path $localRoot 'wasm-agent-service'
  $entrypoint = Join-Path $managed 'bin/wa.cmd'
  $managedShim = Join-Path $localRoot 'wasm-agent-service-cli/wa.cmd'
  [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($entrypoint))
  [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($managedShim))
  [IO.File]::WriteAllText($entrypoint,'fixture')
  Refuse { Get-WaTerminalLauncher $managed $localRoot } 'terminal_managed_shim_required'
  $commandLine = '"' + $entrypoint + '" %*'
  [IO.File]::WriteAllText($managedShim,$commandLine)
  Refuse { Get-WaTerminalLauncher $managed $localRoot } 'terminal_managed_shim_mismatch'
  $homeLine = 'set "WASM_AGENT_HOME=' + (Join-Path $localRoot 'wasm-agent-service-data') + '"'
  [IO.File]::WriteAllLines($managedShim, [string[]]@($homeLine,$commandLine))
  Check ((Get-WaTerminalLauncher $managed $localRoot) -ceq $managedShim) 'managed profile preserves the isolated home through original shim'
}

# Parse just the functions; never run the installer, download, execute a ZIP
# member or change PATH. Also runs under pwsh on non-Windows (-ClientOnly).
function Test-Client {
  $errors = $null
  $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'install-windows.ps1'), [ref]$null, [ref]$errors)
  if ($errors) { throw ($errors | Out-String) }
  foreach ($def in $ast.EndBlock.Statements) {
    if ($def -is [Management.Automation.Language.FunctionDefinitionAst]) { . ([scriptblock]::Create($def.Extent.Text)) }
  }
  # Intercept only native invocation. The actual installer selects arguments,
  # isolates the guest/profile environment and decides whether to initialize.
  function Test-ClientVault {
    $fixture = @{ calls=@(); mode='new' }
    function Invoke-WaVaultProbe($Start) {
      if ($Start.FileName -ne $fixture.exe -or $Start.WorkingDirectory -ne $fixture.home -or
          $Start.EnvironmentVariables['WASM_AGENT_HOME'] -ne $fixture.home -or
          $Start.EnvironmentVariables['WASM_AGENT_VAULT_DIR'] -ne (Join-Path $fixture.home '.wasm-agent/vault') -or
          $Start.EnvironmentVariables.ContainsKey('WASM_AGENT_VAULT_PASSPHRASE')) { throw 'ambient_vault_leaked' }
      $fixture.calls += $Start.Arguments
      if ($Start.Arguments -eq 'vault --help') {
        $usage = "usage: wa vault <command>`n  status read`n  init create"
        if ($fixture.mode -like 'native*') { return "$usage`n  ensure [--check]" }
        return $usage
      }
      if ($Start.Arguments -eq 'vault ensure --json') {
        if ($fixture.mode -eq 'native-broken') { throw 'vault_command_failed' }
        if ($fixture.mode -eq 'native-unknown') { return '{"state":"unknown","provisioned":true}' }
        return '{"state":"ready","provisioned":true,"verified":true}'
      }
      if ($Start.Arguments -eq 'vault init --no-recovery') {
        if ($fixture.mode -ne 'new') { throw 'unexpected_init' }
        $fixture.mode = 'present'
        return 'private-fixture-output'
      }
      if ($Start.Arguments -ne 'vault status') { throw 'unexpected_command' }
      switch ($fixture.mode) {
        'new' { return 'root: missing' }
        'unknown' { return 'root: unknown' }
        'broken' { throw 'vault_command_failed' }
        'volatile' { return "root: present`ndurable slots: 0 (automatic: 0)" }
        'damaged' { return "root: present`nslot a`tdpapi`tfile_missing`tcreated 0`ndurable slots: 1 (automatic: 1)" }
        'present' { return "root: present`r`nslot a`tdpapi`tautomatic`tcreated 0`r`ndurable slots: 1 (automatic: 1)`r`n" }
      }
    }
    $exe = Join-Path $work 'verified bin/wa.exe'
    foreach ($part in 'guest','profile') {
      $dir = Join-Path $work "vault fixture/$part"
      $fixture.home = $dir; $fixture.exe = $exe
      $fixture.mode = 'new'; $fixture.calls = @()
      $answer = @(Initialize-WaClientVault $dir $exe; Initialize-WaClientVault $dir $exe)
      Check ($answer.Count -eq 2 -and ($fixture.calls -join ',') -eq 'vault --help,vault status,vault init --no-recovery,vault status,vault --help,vault status') "vault: isolated $part init once, verify and rerun without output leak"
    }
    $fixture.mode = 'native'; $fixture.calls = @()
    $answer = Initialize-WaClientVault $dir $exe
    Check ($answer -match 'verified' -and ($fixture.calls -join ',') -eq 'vault --help,vault ensure --json') 'verified client uses native ensure'
    foreach ($mode in 'native-broken','native-unknown','unknown','broken','volatile','damaged') {
      $fixture.mode = $mode; $fixture.calls = @()
      Refuse { Initialize-WaClientVault $dir $exe } 'vault_'
      $expected = if ($mode -like 'native*') { 'vault --help,vault ensure --json' } else { 'vault --help,vault status' }
      Check (($fixture.calls -join ',') -eq $expected) "vault: never initializes over $mode state"
    }
  }
  Test-ClientVault
  Test-TerminalProfile
  $docs = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../docs/INSTALL.md'))
  $line = [regex]::Match($docs,'(?m)^powershell.exe -NoProfile -Command "(.+ -Guest)"').Groups[1].Value
  $pin = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'install-windows.ps1')).Hash
  [void][Management.Automation.Language.Parser]::ParseInput($line, [ref]$null, [ref]$errors)
  Check (!$errors -and !$line.Contains('$') -and $line -match "ComputeHash.*$pin.*throw.*scriptblock.*-Guest") 'paste line parses, avoids caller interpolation and pins staged installer before invocation'
  # Exercise only the hash condition from the line against local bytes.
  # No WebClient, script invocation or fixture data is evaluated as a command.
  $condition = [regex]::Match($line, '; if \((\[BitConverter\].+?)\) \{ throw ').Groups[1].Value
  $expected = "[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([byte[]](Get-Variable waBytes -ValueOnly))).Replace('-','') -notin '$pin','db0d9336b87ab719209510e38b196fa835c0d2978977a7af436e0d2d36d1a9a9'"
  if ($condition -ne $expected) { throw 'unexpected_paste_condition' }
  $mismatch = [scriptblock]::Create($condition)
  Set-Variable waBytes ([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'install-windows.ps1')))
  Check (!(& $mismatch)) 'paste condition accepts reviewed script'
  $waBytes[0] = $waBytes[0] -bxor 1
  Check (& $mismatch) 'paste condition rejects changed script'
  $waBytes[0] = $waBytes[0] -bxor 1
  $block = [scriptblock]::Create([Text.Encoding]::UTF8.GetString($waBytes))
  Check ((Get-WaDigest ([Text.Encoding]::UTF8.GetBytes($block.ToString()))) -eq $pin) 'paste preserves installer bytes for signed manifest check'
  $anchors = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot '../config/release-keys.txt') | Where-Object { $_ -cmatch '^key ' })
  $anchor = $anchors[0].Substring(4)
  $verifier = (Get-Item Function:Assert-WaReleaseSignature).ScriptBlock.ToString()
  Check ($anchors.Count -eq 1 -and $verifier.Contains($anchor)) 'reviewed verifier key matches repository trust anchor'
  Refuse { Import-WaEd25519 ([byte[]](1,2,3)) } 'release_verifier_package_mismatch'
  $fixtures = Join-Path $PSScriptRoot '../tests/fixtures/release-sign'
  $fixtureSums = [IO.File]::ReadAllBytes((Join-Path $fixtures 'good/SHA256SUMS'))
  $envelope = [IO.File]::ReadAllText((Join-Path $fixtures 'good/SHA256SUMS.sig'))
  if ($VerifierPackage) {
    # Exercise the real cached import with downloading forbidden. The signature
    # tests below replace only the fixture trust anchor and the verifier getter.
    $probeDir = Join-Path $work 'verifier cache'
    $probeStage = Join-Path $probeDir 'staging'
    [void][IO.Directory]::CreateDirectory($probeStage)
    [IO.File]::Copy($VerifierPackage,(Join-Path $probeDir '.wa-cache-verifier.nupkg'))
    function Invoke-WebRequest { throw 'unexpected_network_call' }
    $cachedEd = Get-WaEd25519 $probeStage
    Check ($cachedEd.FullName -eq 'Org.BouncyCastle.Math.EC.Rfc8032.Ed25519') 'verified import reuses pinned package without network'
  }
  # Never touch the network. Only the test's local function scope uses the fixture anchor.
  function Get-WaEd25519 { if (!$VerifierPackage) { throw 'verifier_unavailable' }; return $fixtureEd }
  Refuse { Assert-WaReleaseSignature $fixtureSums $envelope } 'untrusted_release_key'
  $fixtureAnchor = ([IO.File]::ReadAllLines((Join-Path $fixtures 'keys.txt'))[1]).Substring(4)
  Set-Item Function:Assert-WaReleaseSignature ([scriptblock]::Create($verifier.Replace($anchor, $fixtureAnchor)))
  Refuse { Assert-WaReleaseSignature $fixtureSums ($envelope + "alg ed25519`n") } 'invalid_release_signature_envelope'
  Refuse { Assert-WaReleaseSignature $fixtureSums ($envelope.Replace('ed25519','other')) } 'invalid_release_signature_envelope'
  Refuse { Assert-WaReleaseSignature ([byte[]](1,2)) $envelope } 'release_manifest_digest_mismatch'
  if ($VerifierPackage) {
    $fixtureEd = Import-WaEd25519 ([IO.File]::ReadAllBytes($VerifierPackage))
    Assert-WaReleaseSignature $fixtureSums $envelope
    Check ($true) 'pinned Ed25519 verifies existing vault fixture'
    $badEnvelope = $envelope.Substring(0, $envelope.Length - 3) + "ff`n"
    Refuse { Assert-WaReleaseSignature $fixtureSums $badEnvelope } 'invalid_release_signature'
  } else {
    Refuse { Assert-WaReleaseSignature $fixtureSums $envelope } 'verifier_unavailable'
    Write-Output 'SKIP Ed25519 positive: supply pinned local -VerifierPackage to exercise the actual library'
  }
  if ($SignedCut) { Test-PublishedClient $waBytes }
  $bootDocs = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../docs/ONBOARDING.md'))
  Check ($bootDocs -match (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'bootstrap-windows.ps1')).Hash) 'managed script pin matches reviewed bytes'
  $local = Join-Path $work 'local with spaces'
  $profileDir = Join-Path $work 'profile'
  $bin = Join-Path $local 'WA-Client/bin'
  $data = Join-Path $local 'WA-Client/guest'
  $config = Join-Path $data '.wasm-agent'
  $commandFixture = $null
  $processFixture = $null
  function Get-Command { if ($commandFixture) { $commandFixture } }
  function Get-Process { if ($processFixture) { $processFixture } }
  Check ((Get-WaClientPlan $local $profileDir $true) -eq 'new-guest') 'fresh guest plan'
  Check ((Get-WaClientPlan $local $profileDir $false) -eq 'standalone') 'standalone plan'
  $standalone = Join-Path $work 'standalone'
  $owned = Join-Path $standalone 'WA-Client/bin'
  [IO.Directory]::CreateDirectory($owned) | Out-Null
  [IO.File]::WriteAllText((Join-Path $owned '.wa-client'),'')
  Check ((Get-WaClientPlan $standalone $profileDir $false) -eq 'standalone') 'prior standalone marker compatible'
  Refuse { Get-WaClientPlan $standalone $profileDir $true } 'existing_client'
  foreach ($part in 'wasm-agent-service', 'wasm-agent-service-data', 'wasm-agent-service-cli') {
    $path = Join-Path $local $part
    [IO.Directory]::CreateDirectory($path) | Out-Null
    Refuse { Get-WaClientPlan $local $profileDir $true } 'managed_installation_exists*doctor*disconnect*Recovery'
    Refuse { Get-WaClientPlan $local $profileDir $false } 'managed_installation_exists'
    [IO.Directory]::Delete($path)
  }
  $preview = Join-Path $local 'wasm-agent-preview/bin/wa.cmd'
  [IO.Directory]::CreateDirectory((Split-Path $preview)) | Out-Null
  [IO.File]::WriteAllText($preview,'fixture')
  Refuse { Get-WaClientPlan $local $profileDir $true } 'wa_command_conflict'
  $managedDir = Join-Path $local 'wasm-agent-service-data'
  [IO.Directory]::CreateDirectory($managedDir) | Out-Null
  Refuse { Get-WaClientPlan $local $profileDir $true } 'managed_installation_exists*Recovery'
  [IO.Directory]::Delete($managedDir)
  Remove-Item -LiteralPath $preview
  $commandFixture = [pscustomobject]@{CommandType='Application';Source='other';Path='other'}
  Refuse { Get-WaClientPlan $local $profileDir $true } 'wa_command_conflict'
  $commandFixture = $null
  $legacy = Join-Path $profileDir '.wasm-agent'
  [IO.Directory]::CreateDirectory($legacy) | Out-Null
  [IO.File]::WriteAllText((Join-Path $legacy 'node.key'),'unchanged')
  Refuse { Get-WaClientPlan $local $profileDir $true } 'existing_identity_or_override'
  [IO.File]::WriteAllText((Join-Path $legacy 'enrollment.json'),'existing')
  Refuse { Get-WaClientPlan $local $profileDir $false } 'managed_home_exists'
  Remove-Item -LiteralPath (Join-Path $legacy 'enrollment.json')
  Refuse { Assert-WaSetupAllowed $legacy personal } 'unmanaged_configuration'
  $profileDir = Join-Path $work 'new profile'
  $env:WASM_AGENT_HOME = $legacy
  Refuse { Get-WaClientPlan $local $profileDir $false } 'standalone_home_override'
  $env:WASM_AGENT_NODE_ROLE = 'master'
  $env:WASM_AGENT_RENDEZVOUS = 'https://unused.invalid'
  $env:WASM_AGENT_NODE_KEY = Join-Path $legacy 'node.key'
  Refuse { Get-WaClientPlan $local $profileDir $true } 'existing_identity_or_override'
  Refuse { New-WaLocalGuest $data "bad`nname" 'unused' } 'invalid_guest_name'
  $probe = New-WaLocalGuest $data 'My guest' 'unused'
  Check ($probe.Arguments -eq 'node' -and $probe.EnvironmentVariables['WASM_AGENT_HOME'] -eq $data -and
    !@($probe.EnvironmentVariables.Keys | Where-Object { $_ -match '^(WASM_AGENT_|WA_|(OPENAI|OPENCODE_GO|ANTHROPIC)_API_KEY$)' -and $_ -ne 'WASM_AGENT_HOME' }).Count) 'identity probe isolates ambient state'
  Check ([IO.File]::ReadAllText((Join-Path $config 'node.role')).Trim() -ceq 'guest' -and
    [IO.File]::ReadAllText((Join-Path $config 'node.name')).Trim() -ceq 'My guest' -and
    @(Get-ChildItem -LiteralPath $config -Force).Count -eq 2) 'only guest role and name, no access or credentials'
  Check ([IO.File]::ReadAllText((Join-Path $legacy 'node.key')) -eq 'unchanged') 'legacy key unchanged'
  Refuse { Get-WaClientPlan $local $profileDir $true } 'guest_state_exists'
  [IO.Directory]::CreateDirectory($bin) | Out-Null
  $marker = Join-Path $bin '.wa-client'
  Refuse { Get-WaClientPlan $local $profileDir $true } 'not owned'
  [IO.File]::WriteAllText($marker,'guest-v1')
  Refuse { Get-WaClientPlan $local $profileDir $true } 'guest_state_incomplete'
  [IO.File]::WriteAllText((Join-Path $config 'node.key'),'original')
  [IO.File]::WriteAllText((Join-Path $config 'binding.json'),'pinned')
  Refuse { Assert-WaSetupAllowed $config personal } 'bound_setup_refused'
  Refuse { Get-WaClientPlan $local $profileDir $false } 'guest_client_exists'
  Write-WaClientShim $bin
  $shim = Join-Path $bin 'cli/wa.cmd'
  $cmd = [IO.File]::ReadAllText($shim)
  Check ($cmd.Contains('WASM_AGENT_NODE_ROLE=guest') -and $cmd.Contains('wa.exe" %*') -and !$cmd.Contains('wa.exe" bind')) 'shim chooses guest and forwards native CLI without binding'
  $commandFixture = [pscustomobject]@{CommandType='Application';Path=$shim;Source=$shim}
  Check ((Get-WaClientPlan $local $profileDir $true) -eq 'update-guest' -and [IO.File]::ReadAllText((Join-Path $config 'binding.json')) -eq 'pinned') 'update preserves guest and pins'
  [IO.File]::WriteAllText((Join-Path $config 'enrollment.json'),'pinned')
  Refuse { Get-WaClientPlan $local $profileDir $true } 'managed_state_conflict'
  Remove-Item -LiteralPath (Join-Path $config 'enrollment.json')
  $processFixture = [pscustomobject]@{Path=($bin + '\wa-term.exe')}
  Refuse { Get-WaClientPlan $local $profileDir $true } 'client_in_use'
  $processFixture = $null
  [IO.File]::WriteAllText((Join-Path $config 'node.role'),'master')
  Refuse { Get-WaClientPlan $local $profileDir $true } 'guest_role_conflict'
  $managed = Join-Path $work 'managed'
  [IO.Directory]::CreateDirectory($managed) | Out-Null
  $pins = Join-Path $managed 'enrollment.json'
  [IO.File]::WriteAllText($pins,'keep-promoted-role-and-pins')
  Refuse { Save-WaSetup -Config $managed -Mode personal } 'managed_setup_refused'
  Refuse { Save-WaSetup -Config $managed -Mode guest } 'managed_setup_refused'
  . (Join-Path $PSScriptRoot 'lib/managed-guest.ps1')
  Refuse { Save-WaEnrollment -Config $managed } 'explicit_remote_access_consent_required'
  Refuse { Save-WaEnrollment -Config $managed -Consent } 'fresh_guest_home_required'
  Check ([IO.File]::ReadAllText($pins) -eq 'keep-promoted-role-and-pins') 'managed state not touched'
  [IO.File]::WriteAllText((Join-Path $managed 'env'),"WASM_AGENT_ONBOARDING_MODE=guest`nWASM_AGENT_NODE_ROLE=guest`n")
  Remove-Item -LiteralPath $pins
  Refuse { Save-WaSetup -Config $managed -Mode personal } 'role_change_refused'

  Add-Content -LiteralPath (Join-Path $managed 'env') -Value 'WASM_AGENT_RELAY=https://unused.invalid'
  Refuse { Save-WaSetup -Config $managed -Mode guest } 'network_configuration_exists'
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = Join-Path $work 'wa-windows-x64.zip'
  $out = Join-Path $work 'out'
  $archive = [IO.Compression.ZipFile]::Open($zip, 'Create')
  try {
    foreach ($member in 'wa.exe','wa-term.exe','wa-window.exe','wa-operations-supervisor.exe','WebView2Loader.dll','LICENSE','ui/index.html','scripts/lib/windows-bash.ps1',
                         'assets/terminal/WA-Mono-Regular.ttf', 'assets/terminal/profile.json', 'assets/terminal/LICENSE.txt', 'scripts/terminal-profile.ps1') {
      $stream = $archive.CreateEntry($member).Open()
      try { $stream.WriteByte(1) } finally { $stream.Dispose() }
    }
  } finally { $archive.Dispose() }
  $release = [pscustomobject]@{Tag='v0.2.10'; Commit=('a'*40); Assets=@{SHA256SUMS=('b'*64)}}
  [IO.File]::WriteAllText("$zip.sha256", ((Get-FileHash $zip).Hash + "  wa-windows-x64.zip`n"))
  Refuse { Expand-WaClient $work $waBytes $out $release } 'missing_or_oversized_release_metadata'
  Check (!(Test-Path -LiteralPath $out)) 'matching checksum alone does not permit extraction'
  [IO.File]::WriteAllText($marker,('guest-v2 v0.2.10 ' + ('b' * 64)))
  Assert-WaClientUpdate $bin $release
  Check ((Get-WaClientMarker $bin).Guest) 'same signed cut may repair guest files'
  $release.Tag = 'v0.2.9'
  Refuse { Assert-WaClientUpdate $bin $release } 'client_downgrade_refused'
  $release.Tag = 'v0.2.10'; $release.Assets.SHA256SUMS = 'a' * 64
  Refuse { Assert-WaClientUpdate $bin $release } 'client_version_conflict'
  $release.Tag = 'v0.3.0'; Assert-WaClientUpdate $bin $release
  Check ([IO.File]::ReadAllText($marker) -ceq ('guest-v2 v0.2.10 ' + ('b' * 64))) 'newer release check does not change installed metadata'
  [IO.File]::WriteAllText($marker,'guest-v2 incomplete')
  Refuse { Assert-WaClientUpdate $bin $release } 'invalid_client_marker'
  Expand-WaVerifiedArchive $zip $out
  Check (Test-Path -LiteralPath (Join-Path $out 'wa-term.exe')) 'valid fixture includes native terminal'
  foreach ($asset in 'assets/terminal/WA-Mono-Regular.ttf', 'assets/terminal/profile.json', 'assets/terminal/LICENSE.txt', 'scripts/terminal-profile.ps1') {
    Check (Test-Path -LiteralPath (Join-Path $out $asset) -PathType Leaf) "terminal payload extracted: $asset"
  }
  # An on-disk download is an optimization, never a trust anchor.
  $cacheRoot = Join-Path $work 'cache test'
  $tmp = Join-Path $cacheRoot 'staging'
  [void][IO.Directory]::CreateDirectory($tmp)
  $cache = Join-Path $cacheRoot '.wa-cache-client.zip'
  $file = Join-Path $tmp 'client.zip'
  $requests = [Collections.Generic.List[string]]::new()
  $response = [byte[]](1,2,3,4)
  $digest = Get-WaDigest $response
  function Invoke-WebRequest([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing, [int]$TimeoutSec) {
    if ($Uri -cne 'https://example.invalid/client.zip') { throw 'unexpected_download' }
    $requests.Add($Uri)
    [IO.File]::WriteAllBytes($OutFile,$response)
  }
  $uri = 'https://example.invalid/client.zip'
  $got = Get-WaClientAsset $file $uri $digest
  Check ($requests.Count -eq 1 -and $got -eq $file -and [IO.File]::Exists($cache)) 'cold asset fetched and cached'
  [IO.File]::Delete($file)
  $got = Get-WaClientAsset $file $uri $digest
  Check ($requests.Count -eq 1 -and $got -eq $cache) 'verified hit skips asset download'
  [IO.File]::WriteAllBytes($cache,[byte[]](4,3,2,1))
  $got = Get-WaClientAsset $file $uri $digest
  Check ($requests.Count -eq 2 -and $got -eq $file -and (Get-WaDigest ([IO.File]::ReadAllBytes($cache))) -eq $digest) 'corrupt cache refetched and replaced'
  $response = [byte[]](9,9,9,9)
  Refuse { Get-WaClientAsset $file $uri ('0'*64) } 'download_digest_mismatch'
  Check ($requests.Count -eq 3 -and (Get-WaDigest ([IO.File]::ReadAllBytes($cache))) -eq $digest) 'bad download cannot displace valid cache'
  $new = Get-WaDigest $response
  $got = Get-WaClientAsset $file $uri $new
  Check ($requests.Count -eq 4 -and $got -eq $file -and (Get-WaDigest ([IO.File]::ReadAllBytes($cache))) -eq $new) 'new digest replaces only that asset'
  [IO.File]::Delete($cache)
  [void][IO.Directory]::CreateDirectory($cache)
  $got = Get-WaClientAsset $file $uri $new
  Check ($requests.Count -eq 5 -and $got -eq $file -and [IO.Directory]::Exists($cache)) 'unusable cache slot does not prevent verified download'
  # The marker cannot attest to the files currently on disk. Include files
  # generated by the installer as well as all signed archive members.
  $live = Join-Path $work 'live client with spaces'
  Check (!(Test-WaClientFiles $out $live)) 'absent installation needs a swap'
  Write-WaClientShim $out
  [IO.File]::WriteAllText((Join-Path $out '.wa-client'),'guest-v2 fixture')
  Copy-Item -LiteralPath $out -Destination $live -Recurse -Force
  Check (Test-WaClientFiles $out $live) 'identical client and generated files need no swap'
  foreach ($part in 'wa-term.exe','ui/index.html','cli/wa.cmd','.wa-client') {
    $path = Join-Path $live $part
    $bytes = [IO.File]::ReadAllBytes($path)
    $bytes[0] = $bytes[0] -bxor 1
    [IO.File]::WriteAllBytes($path,$bytes)
    Check (!(Test-WaClientFiles $out $live)) "same-length damage to $part requires repair"
    [IO.File]::Copy((Join-Path $out $part),$path,$true)
  }
  [IO.File]::WriteAllText((Join-Path $live 'extra.dll'),'unexpected')
  Check (!(Test-WaClientFiles $out $live)) 'unexpected file prevents no-op'
  [IO.File]::Delete((Join-Path $live 'extra.dll'))
  [IO.File]::Delete((Join-Path $live 'ui/index.html'))
  Check (!(Test-WaClientFiles $out $live)) 'missing nested file requires repair'
  # Exercise the actual directory transaction, not just the equality test.
  # Only the user PATH write is simulated. Never install or start a program.
  $root = Join-Path $work 'swap fixture'
  $scratch = Join-Path $root 'attempt'
  $candidate = Join-Path $scratch 'new'
  $current = Join-Path $root 'bin'
  $previous = Join-Path $scratch 'previous'
  $guest = Join-Path $root 'guest'
  $identity = Join-Path $guest 'keep'
  [void][IO.Directory]::CreateDirectory((Join-Path $scratch 'guest'))
  [IO.File]::WriteAllText((Join-Path $scratch 'guest/keep'),'same identity')
  Copy-Item -LiteralPath $out -Destination $candidate -Recurse -Force
  $writes = [Collections.Generic.List[string]]::new()
  $failPath = $false
  function Set-WaClientPath([string]$Directory) {
    $writes.Add($Directory)
    if ($failPath) { throw 'fixture_path_failure' }
  }
  $commandDir = Join-Path $current 'cli'
  Check (!(Install-WaClientFiles $scratch $current $commandDir $true)) 'fresh client is installed'
  Check ([IO.File]::Exists($identity) -and [IO.Directory]::Exists($current)) 'first install publishes guest once'
  Copy-Item -LiteralPath $out -Destination $candidate -Recurse -Force
  Check (Install-WaClientFiles $scratch $current $commandDir $false) 'repeat skips directory moves'
  Check ($writes.Count -eq 2 -and $writes[1] -eq $commandDir -and [IO.Directory]::Exists($candidate) -and ![IO.Directory]::Exists($previous)) 'no-op still checks PATH without adding a backup'
  [IO.File]::WriteAllText((Join-Path $current 'wa.exe'),'damaged')
  $failPath = $true
  Refuse { Install-WaClientFiles $scratch $current $commandDir $false } 'fixture_path_failure'
  Check ([IO.File]::ReadAllText((Join-Path $current 'wa.exe')) -eq 'damaged' -and [IO.Directory]::Exists($candidate)) 'failed repair rolls client swap back'
  $failPath = $false
  Check (!(Install-WaClientFiles $scratch $current $commandDir $false)) 'repair swaps in verified client'
  Check ((Test-WaClientFiles $out $current) -and [IO.File]::ReadAllText((Join-Path $previous 'wa.exe')) -eq 'damaged' -and [IO.File]::ReadAllText($identity) -eq 'same identity') 'repair keeps backup and original guest'
  $bad = [IO.Compression.ZipFile]::Open($zip, 'Update')
  try { [void]$bad.CreateEntry('ui/../other') } finally { $bad.Dispose() }
  Refuse { Expand-WaVerifiedArchive $zip "$out-bad" } 'unexpected_client_member'
  Remove-Item Env:WASM_AGENT_HOME,Env:WASM_AGENT_NODE_ROLE,Env:WASM_AGENT_RENDEZVOUS,Env:WASM_AGENT_NODE_KEY
}
try {
  foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'WASM_AGENT_*' })) {
    $oldEnvironment[$entry.Name] = $entry.Value
    [Environment]::SetEnvironmentVariable($entry.Name, $null, 'Process')
  }
  Test-Client
  if ($ClientOnly) { Write-Output "client fixtures: $checks passed; no Windows execution"; return }
  $env:WASM_AGENT_HOME = $work
  New-Item -ItemType Directory -Force -Path $workspace | Out-Null
  Check ((Get-WaConfigDirectory) -eq $config) 'native isolated config directory'
  $secret = ConvertTo-SecureString 'fixture-key-not-a-credential' -AsPlainText -Force
  Save-WaSetup -Config $config -Mode personal -Name 'My Agent' -Workspace $workspace `
    -BaseUrl 'https://provider.invalid/v1' -Model 'fixture' -ApiKey $secret
  $secret.Dispose()
  $values = Read-WaConfiguration $config
  Check ($values.WASM_AGENT_DISPLAY_NAME -eq 'My Agent') 'friendly name saved separately from node/branch'
  Check ($values.WASM_AGENT_LLM_API_KEY -eq 'fixture-key-not-a-credential') 'credential saved through masked-input path'
  Check ($values.WASM_AGENT_RENDEZVOUS -eq '' -and $values.WASM_AGENT_SYNC_TO -eq '') 'no implicit enrollment or sync'
  $acl = Get-Acl -LiteralPath (Join-Path $config 'env')
  Check $acl.AreAccessRulesProtected 'credential file disables inherited permissions'
  Check (@($acl.Access).Count -eq 1) 'only current user explicitly granted access to credential file'
  Check (-not (Test-Path -LiteralPath (Join-Path $config 'node.name'))) 'setup never renames a node'
  foreach ($file in @('node.key', 'memory.db', 'node.name', 'AGENTS.md')) {
    [IO.File]::WriteAllText((Join-Path $config $file), "preserve-$file")
  }
  Add-Content -LiteralPath (Join-Path $config 'env') -Value '# keep this comment'
  Add-Content -LiteralPath (Join-Path $config 'env') -Value 'CUSTOM_SETTING=keep-me'
  Save-WaSetup -Config $config -Mode personal -Name 'Renamed Display' -Workspace $workspace `
    -BaseUrl 'https://provider.invalid/v1' -Model 'fixture'
  $again = Read-WaConfiguration $config
  Check ($again.WASM_AGENT_LLM_API_KEY -eq 'fixture-key-not-a-credential') 'rerun preserves existing key'
  Check ($again.CUSTOM_SETTING -eq 'keep-me') 'rerun preserves unrelated configuration'
  Check ([IO.File]::ReadAllText((Join-Path $config 'env')).Contains('# keep this comment')) 'rerun preserves comments'
  foreach ($file in @('node.key', 'memory.db', 'node.name', 'AGENTS.md')) {
    Check ([IO.File]::ReadAllText((Join-Path $config $file)) -eq "preserve-$file") "rerun preserves $file bytes"
  }
  $before = (Get-FileHash -LiteralPath (Join-Path $config 'env')).Hash
  Refuse { Save-WaSetup -Config $config -Mode personal -Name "bad`nname" -Workspace $workspace -BaseUrl 'https://provider.invalid/v1' -Model fixture } 'invalid_name'
  Refuse { Assert-WaProviderUrl 'http://provider.invalid/v1' } 'provider_url_requires'
  Refuse { Assert-WaProviderUrl 'https://user:password@provider.invalid/v1' } 'provider_url_requires'
  Refuse { Assert-WaProviderUrl 'https://provider.invalid/v1?key=secret' } 'provider_url_requires'
  Refuse { Save-WaSetup -Config $config -Mode personal -Name 'Test' -Workspace (Join-Path $work 'missing') -BaseUrl 'https://provider.invalid/v1' -Model fixture } 'existing_native_workspace_required'
  Check ((Get-FileHash -LiteralPath (Join-Path $config 'env')).Hash -eq $before) 'refused setup does not change config'
  $env:WASM_AGENT_LLM_MODEL = 'other-model'
  Refuse { Save-WaSetup -Config $config -Mode personal -Name 'Test' -Workspace $workspace -BaseUrl 'https://provider.invalid/v1' -Model fixture } 'process_environment_overrides_config'
  Remove-Item Env:WASM_AGENT_LLM_MODEL
  $unmanaged = Join-Path $work 'unmanaged'
  New-Item -ItemType Directory -Path $unmanaged | Out-Null
  [IO.File]::WriteAllText((Join-Path $unmanaged 'env'), 'WASM_AGENT_LLM_API_KEY=fixture-only')
  Refuse { Save-WaSetup -Config $unmanaged -Mode guest -Name 'Guest' -Workspace $workspace } 'unmanaged_configuration'
  $launchers = Join-Path $config 'launchers/test'
  New-Item -ItemType Directory -Force -Path $launchers | Out-Null
  [IO.File]::WriteAllText((Join-Path $launchers 'serve.pid'), [string]$PID)
  Refuse { Save-WaSetup -Config $config -Mode personal -Name 'Me' -Workspace $workspace } 'server_still_running'
  Remove-Item -LiteralPath (Join-Path $config 'launchers') -Recurse -Force
  Refuse { Save-WaSetup -Config $config -Mode guest -Name 'Guest' -Workspace $workspace } 'role_change_refused'
  Check ((Get-FileHash -LiteralPath (Join-Path $config 'env')).Hash -eq $before) 'guest mode never inherits personal configuration'
  $config = Join-Path $work 'fresh guest/.wasm-agent'
  Save-WaSetup -Config $config -Mode guest -Name 'Guest' -Workspace $workspace
  Refuse { Save-WaSetup -Config $config -Mode personal -Name 'Me' -Workspace $workspace } 'role_change_refused'
  $guest = Read-WaConfiguration $config
  Check ($guest.WASM_AGENT_NODE_ROLE -eq 'guest' -and $guest.WASM_AGENT_RENDEZVOUS -eq '') 'guest staged offline, never implicitly authorized'
  Refuse { Start-WaLocalUi -Install $work -Config $config -Port 18990 -Browser } 'personal_setup_required'
  Check (-not (Test-Path -LiteralPath (Join-Path $config 'launchers'))) 'refused guest launch starts no server'
  Check (@(Get-ChildItem -LiteralPath $config -Filter '.setup-*' -Force).Count -eq 0) 'no temporary credential files remain'
  Write-Output "first run: $checks passed; no live provider or customer used"
} finally {
  foreach ($entry in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'WASM_AGENT_*' })) {
    [Environment]::SetEnvironmentVariable($entry.Name, $null, 'Process')
  }
  foreach ($key in $oldEnvironment.Keys) { [Environment]::SetEnvironmentVariable($key, $oldEnvironment[$key], 'Process') }
  if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
