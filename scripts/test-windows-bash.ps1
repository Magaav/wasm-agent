# Offline. No real user directories, downloads, or Windows binaries required.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Join-Path ([IO.Path]::GetTempPath()) ('WA user ' + [guid]::NewGuid())
$local = $env:LOCALAPPDATA
$oldPath = $env:Path
$script:downloads = 0
$script:existing = $null
$script:broken = $false
$script:badArchive = $false
function Check([bool]$ok, [string]$label) {
  if (!$ok) { throw "FAIL: $label" }
  Write-Output "PASS $label"
}
try {
  $env:LOCALAPPDATA = $root
  $tools = Join-Path $root 'wa-tools'
  $private = Join-Path $tools 'MinGit-2.56.1.2/usr/bin/bash.exe'
  $source = Join-Path $root 'fixture/usr/bin'
  [IO.Directory]::CreateDirectory($source) | Out-Null
  [IO.File]::WriteAllText((Join-Path $source 'sh.exe'), 'fixture bash')
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $fixture = Join-Path $root 'fixture.zip'
  [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $root 'fixture'), $fixture)
  # Substitute just the pins for this local ZIP; keep hashing, extraction and publishing real.
  $helper = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'lib/windows-bash.ps1'))
  $helper = $helper -replace "archiveHash = '[0-9a-f]{64}'", ("archiveHash = '" + (Get-FileHash $fixture).Hash + "'")
  $helper = $helper -replace "bashHash = '[0-9a-f]{64}'", ("bashHash = '" + (Get-FileHash (Join-Path $source 'sh.exe')).Hash + "'")
  . ([scriptblock]::Create($helper))
  Check (!(Test-WaBash (Join-Path $root 'missing.exe'))) 'missing interpreter fails probe'
  if ($env:OS -ne 'Windows_NT') {
    Check ((Test-WaBash '/bin/bash') -and !(Test-WaBash '/bin/false')) 'probe exercises real Bash'
  }
  # The native runtime and setup must agree even across a release pin bump.
  $runtime = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../rust/wa-operation/src/shell_env.rs'))
  Check ($runtime.Contains('wa-tools/MinGit-2.56.1.2/usr/bin/bash.exe')) 'runtime and installer agree on private shell location'
  function Find-WaBash { return $script:existing }
  function Test-WaBash([string]$Path) { return !$script:broken -and (Test-Path -LiteralPath $Path -PathType Leaf) }
  function Invoke-WebRequest([switch]$UseBasicParsing, $Uri, $OutFile, $TimeoutSec) {
    if ($Uri -notmatch '^https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/MinGit-2.56.1.2-64-bit.zip$') { throw 'unexpected URL' }
    $script:downloads++
    if ($script:badArchive) { [IO.File]::WriteAllText($OutFile, 'bad archive') }
    else { [IO.File]::Copy($fixture, $OutFile) }
  }
  $script:existing = Join-Path $source 'sh.exe'
  Install-WaBash
  Check ($script:downloads -eq 0 -and !(Test-Path -LiteralPath $tools)) 'existing Bash needs no download or writes'
  $script:existing = $null
  $script:badArchive = $true
  $errorText = ''
  try { Install-WaBash } catch { $errorText = $_.Exception.Message }
  Check ($errorText -like '*Invalid SHA-256*' -and !(Get-ChildItem -LiteralPath $tools)) 'bad ZIP fails before extraction; staging cleaned'
  $script:badArchive = $false
  $script:broken = $true
  $errorText = ''
  try { Install-WaBash } catch { $errorText = $_.Exception.Message }
  Check ($errorText -like '*Bash verification failed*' -and !(Get-ChildItem -LiteralPath $tools)) 'failed probe does not publish a shell'
  $script:broken = $false
  Install-WaBash
  Check ((Get-Content -LiteralPath $private -Raw) -eq 'fixture bash') 'missing Bash installs to per-user location'
  Install-WaBash
  Check ($script:downloads -eq 3 -and $env:Path -ceq $oldPath) 'rerun reuses private Bash without changing PATH'
  [IO.File]::WriteAllText($private, 'changed')
  $errorText = ''
  try { Install-WaBash } catch { $errorText = $_.Exception.Message }
  Check ($errorText -like '*Invalid WA Bash installation*' -and $script:downloads -eq 3) 'refuses corrupt cache without executing or replacing it'
} finally {
  $env:LOCALAPPDATA = $local
  if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
