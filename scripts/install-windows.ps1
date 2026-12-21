# Normal per-user client. Never provisions a node, service, task or credentials.
$ErrorActionPreference = 'Stop'
$stage = $null
$lock = $null
try {
  if ($env:OS -ne 'Windows_NT' -or ![Environment]::Is64BitOperatingSystem) { throw 'Unsupported platform: Windows x64 is required.' }
  # CIM reports native hardware even when PowerShell runs under emulation.
  $arch = @(Get-CimInstance Win32_Processor | Select-Object -ExpandProperty Architecture -Unique)
  if ($arch.Count -ne 1 -or $arch[0] -ne 9) {
    throw "Unsupported processor architecture ($arch): Windows x64 is required."
  }
  if (!$env:LOCALAPPDATA) { throw 'LOCALAPPDATA is not set.' }
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $base = 'https://github.com/Magaav/wasm-agent/releases/latest/download'
  $asset = 'wa-windows-x64.zip'
  $root = Join-Path $env:LOCALAPPDATA 'WA-Client'
  New-Item -ItemType Directory -Path $root -Force | Out-Null
  $lock = [IO.File]::Open((Join-Path $root 'install.lock'), 'OpenOrCreate', 'Write', 'None')
  $bin = Join-Path $root 'bin'
  $stage = Join-Path $root ([guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $stage -Force | Out-Null
  $zip = Join-Path $stage $asset
  $checksum = "$zip.sha256"
  foreach ($file in @($zip, $checksum)) {
    $name = Split-Path -Leaf $file
    try { Invoke-WebRequest -UseBasicParsing "$base/$name" -OutFile $file }
    catch { throw "Cannot download $name from GitHub Latest: $_" }
  }
  $sum = (Get-Content -LiteralPath $checksum -Raw).Trim()
  if ($sum -notmatch '^([a-fA-F0-9]{64})  wa-windows-x64\.zip$' -or
      (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $Matches[1]) {
    throw "Invalid SHA-256 for $asset. If Latest changed, retry."
  }
  $next = Join-Path $stage 'new'
  Expand-Archive -LiteralPath $zip -DestinationPath $next
  foreach ($member in @('wa.exe', 'wa-term.exe', 'wa-operations-supervisor.exe', 'wa-window.exe', 'WebView2Loader.dll', 'ui/index.html', 'scripts/lib/windows-bash.ps1')) {
    $file = Get-Item -LiteralPath (Join-Path $next $member) -ErrorAction SilentlyContinue
    if (!$file -or $file.PSIsContainer -or !$file.Length) { throw "Missing or empty release member: $member" }
  }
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
  New-Item -ItemType File -Path (Join-Path $next '.wa-client') | Out-Null
  $old = Join-Path $stage 'previous'
  if (Test-Path -LiteralPath $bin) {
    if (!(Test-Path -LiteralPath (Join-Path $bin '.wa-client') -PathType Leaf)) {
      throw "Refusing to replace a directory not owned by this installer: $bin"
    }
    try { [IO.Directory]::Move($bin, $old) }
    catch { throw "Cannot move $bin. Close running WA programs and retry: $_" }
  }
  try {
    [IO.Directory]::Move($next, $bin)
    $path = [Environment]::GetEnvironmentVariable('Path', 'User')
    $other = @($path -split ';' | Where-Object { $_ -and $_.Trim().TrimEnd('\') -ne $bin })
    $newPath = (@($bin) + $other) -join ';'
    if ($path -cne $newPath) { [Environment]::SetEnvironmentVariable('Path', $newPath, 'User') }
  } catch {
    if (Test-Path -LiteralPath $bin) { [IO.Directory]::Move($bin, $next) }
    if (Test-Path -LiteralPath $old) { [IO.Directory]::Move($old, $bin) }
    throw
  }
  # The persisted user PATH is not reloaded by the shell that invoked this script.
  # Keep process-only entries; never write them back to the user's PATH.
  $remaining = @($env:Path -split ';' | Where-Object { $_.Trim().TrimEnd('\') -ne $bin })
  $env:Path = (@($bin) + $remaining) -join ';'
  Write-Output "Installed to $bin. Run wa --version in this PowerShell session or a new terminal."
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
