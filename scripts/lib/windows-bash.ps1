# Shared by the verified Windows guest and client packages. Keep MSYS off the
# user's PATH: only WA children need its Unix tools (wa-operation/shell_env.rs).
function Test-WaBash([string]$Path) {
  if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = $Path
  $start.Arguments = '--noprofile --norc -c "test x${BASH_VERSION:+yes} = xyes"'
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.EnvironmentVariables.Remove('BASH_ENV')
  $process = $null
  try {
    $process = [Diagnostics.Process]::Start($start)
    if (!$process.WaitForExit(10000)) { $process.Kill(); return $false }
    return $process.ExitCode -eq 0
  } catch { return $false }
  finally { if ($process) { $process.Dispose() } }
}

function Find-WaBash {
  # Same search order as windows_bash in wa-operation. Skip the Windows WSL
  # launcher: it may prompt for a distro install and is not a native MSYS shell.
  foreach ($root in @('C:/Program Files/Git', 'C:/Program Files (x86)/Git',
                       (Join-Path $env:LOCALAPPDATA 'Programs/Git'))) {
    foreach ($name in @('usr/bin/bash.exe', 'bin/bash.exe')) {
      $candidate = Join-Path $root $name
      if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
  }
  foreach ($dir in $env:Path -split ';') {
    $dir = $dir.Trim('"').TrimEnd('\','/')
    if ($dir -notmatch '^[A-Za-z]:[\\/]' -or $dir -match '[\\/](System32|SysWOW64|WindowsApps)$') { continue }
    $candidate = [IO.Path]::Combine($dir, 'bash.exe')
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
  }
}

function Install-WaBash {
  $ErrorActionPreference = 'Stop'
  if (!$env:LOCALAPPDATA) { throw 'LOCALAPPDATA is not set.' }
  $tools = Join-Path $env:LOCALAPPDATA 'wa-tools'
  $name = 'MinGit-2.56.1.2'
  $dest = Join-Path $tools $name
  $archiveHash = 'e9a9cad9be796c049d2bf709aadb728d85615011675b8e0c67548bda66f30d28'
  $bashHash = '3fdb5db63b4182ae86a531fdcd26493dc3df92577c1f09a47bcf7a3f804acbef'
  $relative = 'usr/bin/bash.exe'
  if (Test-Path -LiteralPath $dest) {
    $bash = Join-Path $dest $relative
    if (!(Test-Path -LiteralPath $bash -PathType Leaf) -or
        (Get-FileHash -LiteralPath $bash -Algorithm SHA256).Hash -ne $bashHash -or
        !(Test-WaBash $bash)) { throw "Invalid WA Bash installation: $dest" }
    return
  }
  $existing = Find-WaBash
  if ($existing -and (Test-WaBash $existing)) { return }

  Write-Host 'Installing a private copy of Bash for WA (Git for Windows MinGit x64).'
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $stage = Join-Path $tools ([guid]::NewGuid().ToString('N'))
  [IO.Directory]::CreateDirectory($stage) | Out-Null
  try {
    $zip = Join-Path $stage 'git.zip'
    $next = Join-Path $stage 'new'
    $url = "https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/$name-64-bit.zip"
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zip -TimeoutSec 180
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $archiveHash) {
      throw 'Invalid SHA-256 for MinGit archive'
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $next)
    # Non-BusyBox MinGit ships GNU Bash only as sh.exe. Keep sh for Git;
    # invoking the same binary as bash.exe selects Bash rather than POSIX mode.
    $bash = Join-Path $next $relative
    [IO.File]::Copy((Join-Path $next 'usr/bin/sh.exe'), $bash)
    if ((Get-FileHash -LiteralPath $bash -Algorithm SHA256).Hash -ne $bashHash -or
        !(Test-WaBash $bash)) { throw 'MinGit Bash verification failed' }
    [IO.Directory]::Move($next, $dest)
  } finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
  }
}
