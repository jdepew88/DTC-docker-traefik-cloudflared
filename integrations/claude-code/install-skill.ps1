#requires -version 5.1
<#
.SYNOPSIS
  Installs the DTC skill for Claude Code (/dtc) into your personal skills folder or into another project.

.DESCRIPTION
  Copies .claude\skills\dtc from this DTC folder to:
    -Scope User     %USERPROFILE%\.claude\skills\dtc (or $env:CLAUDE_CONFIG_DIR\skills\dtc when that is set)
    -Scope Project  <ProjectPath>\.claude\skills\dtc
  Inside the DTC repository itself nothing needs installing: Claude Code finds .claude\skills\dtc there.

  Idempotent: an identical installed copy is left alone. A different copy is replaced only after confirmation (or
  with -Force), and it is first moved to a dated backup folder next to it (dtc.backup-<timestamp>). Links and junctions
  are refused. Nothing else is changed: no settings, no tokens, no other skills. -Uninstall moves the installed copy to
  a backup folder in the same way.

  The skill talks to a DTC Deployment Manager on this PC only after a person creates an agent token on the manager's
  "Claude Code" page; see integrations\claude-code\README.md.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\integrations\claude-code\install-skill.ps1
  powershell -ExecutionPolicy Bypass -File .\integrations\claude-code\install-skill.ps1 -Scope Project -ProjectPath D:\code\homelab
  powershell -ExecutionPolicy Bypass -File .\integrations\claude-code\install-skill.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
  [ValidateSet('User', 'Project')][string]$Scope = 'User',
  [string]$ProjectPath,
  [switch]$Force,
  [switch]$Uninstall,
  # Tests: install into this skills folder instead of the user's.
  [string]$SkillsRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$source = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\.claude\skills\dtc'))

function Get-TreeHash([string]$Dir) {
  if (-not (Test-Path -LiteralPath $Dir)) { return '' }
  $lines = @(Get-ChildItem -LiteralPath $Dir -Recurse -File | Sort-Object FullName | ForEach-Object {
      $rel = $_.FullName.Substring($Dir.Length).TrimStart('\')
      # Line endings may differ between a Git checkout and a copy; compare the text, not the bytes.
      $text = [IO.File]::ReadAllText($_.FullName) -replace "`r`n", "`n"
      $sha = [Security.Cryptography.SHA256]::Create()
      try { $h = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) | ForEach-Object { $_.ToString('x2') }) -join '' } finally { $sha.Dispose() }
      "$rel $h"
    })
  return ($lines -join "`n")
}

function Test-Link([string]$Path) {
  $i = Get-Item -LiteralPath $Path -Force
  return [bool]($i.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

if (-not (Test-Path -LiteralPath (Join-Path $source 'SKILL.md'))) { throw "The skill source is missing: $source\SKILL.md. Run this script from a DTC folder." }
if ([IO.File]::ReadAllText((Join-Path $source 'SKILL.md')) -notmatch '(?m)^name:\s*dtc\s*$') { throw "$source\SKILL.md is not the DTC skill." }

if ($SkillsRoot) { $root = [IO.Path]::GetFullPath($SkillsRoot) }
elseif ($Scope -eq 'Project') {
  if (-not $ProjectPath) { throw 'Give -ProjectPath with -Scope Project.' }
  if (-not (Test-Path -LiteralPath $ProjectPath -PathType Container)) { throw "The project folder $ProjectPath does not exist." }
  $root = Join-Path ([IO.Path]::GetFullPath($ProjectPath)) '.claude\skills'
} else {
  $base = $(if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' })
  $root = Join-Path $base 'skills'
}
$dest = Join-Path $root 'dtc'
if ([IO.Path]::GetFullPath($dest).TrimEnd('\') -eq $source.TrimEnd('\')) { Write-Host "Nothing to do: $dest is the skill source itself (Claude Code finds it in this repository)."; exit 0 }
# The skills folder and the folder above it (.claude) must be real folders: a link or junction would redirect the copy.
foreach ($f in @($root, (Split-Path -Parent $root))) {
  if ($f -and (Test-Path -LiteralPath $f) -and (Test-Link $f)) { throw "$f is a link or junction; refusing to write through it." }
}

function Move-ToBackup([string]$Path) {
  $stamp = "$Path.backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
  $backup = $stamp; $n = 1
  while (Test-Path -LiteralPath $backup) { $backup = "$stamp-$n"; $n++ }
  if ($PSCmdlet.ShouldProcess($Path, "Move to $backup")) { Move-Item -LiteralPath $Path -Destination $backup; Write-Host "Previous copy kept in $backup" }
  return $backup
}

if ($Uninstall) {
  if (-not (Test-Path -LiteralPath $dest)) { Write-Host "Not installed: $dest does not exist."; exit 0 }
  if (Test-Link $dest) { throw "$dest is a link or junction; remove it yourself." }
  $null = Move-ToBackup $dest
  Write-Host 'The DTC skill is uninstalled (its files are in the backup folder above; delete it when you no longer need it).'
  exit 0
}

if (Test-Path -LiteralPath $dest) {
  if (Test-Link $dest) { throw "$dest is a link or junction; refusing to replace it." }
  if ((Get-TreeHash $dest) -eq (Get-TreeHash $source)) { Write-Host "The DTC skill in $dest is already up to date."; exit 0 }
  $ok = [bool]($Force -or $WhatIfPreference)
  if (-not $ok) {
    try { $ok = $PSCmdlet.ShouldContinue("$dest exists and differs from this DTC version. Replace it? The current copy is moved to a backup folder first.", 'Replace the DTC skill') }
    catch { Write-Host "$dest exists and differs from this DTC version. Run again with -Force to replace it (the current copy is kept as a backup)."; exit 1 }
  }
  if (-not $ok) { Write-Host 'Nothing changed.'; exit 1 }
  $null = Move-ToBackup $dest
}

if ($PSCmdlet.ShouldProcess($dest, "Copy the DTC skill from $source")) {
  New-Item -ItemType Directory -Force -Path $root | Out-Null
  Copy-Item -LiteralPath $source -Destination $dest -Recurse
  Write-Host "Installed the DTC skill in $dest"
}
Write-Host ''
Write-Host 'Next (once): open the Deployment Manager, page "Claude Code", and create a token. Tick "apply" only if Claude'
Write-Host 'may run plans after you approve each one on that page. Then ask Claude Code: /dtc status'
exit 0
