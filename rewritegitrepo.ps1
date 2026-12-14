#Requires -Version 5.1
<#
.SYNOPSIS
    Removes files matching the current .gitignore rules from Git history,
    with optional restoration of their existing local copies.
.DESCRIPTION
    Examines file paths across Git history, checks them against the current
    ignore rules, backs up matching local files OUTSIDE the repository,
    and rewrites history with git-filter-repo.

    -Mode Restore (default): restore local ignored files after rewriting.
    -Mode Remove: delete matching local files after a successful rewrite.
    Backups are kept outside the repository in BOTH modes.
    On failure, files are restored even in Remove mode.

    Only historical paths matched by the CURRENT .gitignore are targeted.
    Files never committed to Git are not deleted by this script.

    Requires Git and git-filter-repo. Run from within a clean Git working tree.
    WARNING: Rewrites ALL local branches and tags. Commit hashes will change.
.PARAMETER Mode
    Restore: keep local ignored files. Remove: delete matching local files.
.EXAMPLE
    .\rewritegitrepo.ps1 -WhatIf
.EXAMPLE
    .\rewritegitrepo.ps1 -Mode Restore
.EXAMPLE
    .\rewritegitrepo.ps1 -Mode Remove -WhatIf
.EXAMPLE
    .\rewritegitrepo.ps1 -Mode Remove
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [ValidateSet('Restore', 'Remove')]
    [string]$Mode = 'Restore'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Run Git with binary-safe NUL-separated filenames, preserving UTF-8 paths.
function Invoke-GitText {
    param(
        [Parameter(Mandatory)][string]$Arguments,
        [AllowNull()][string]$StandardInput,
        [switch]$AllowExitOne
    )

    $encoding = New-Object System.Text.UTF8Encoding($false)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = 'git'
    $info.Arguments = $Arguments
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.RedirectStandardInput = $true
    $info.StandardOutputEncoding = $encoding
    $info.StandardErrorEncoding = $encoding
    $info.StandardInputEncoding = $encoding

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $info
    try {
        if (-not $process.Start()) { throw "Could not start git $Arguments" }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if ($null -ne $StandardInput) {
            $process.StandardInput.Write($StandardInput)
        }
        $process.StandardInput.Close()
        $process.WaitForExit()
        $result = $stdoutTask.GetAwaiter().GetResult()
        $errorText = $stderrTask.GetAwaiter().GetResult()

        if ($process.ExitCode -ne 0 -and -not ($AllowExitOne -and $process.ExitCode -eq 1)) {
            throw "git $Arguments failed (exit $($process.ExitCode)): $errorText"
        }
        return $result
    }
    finally {
        $process.Dispose()
    }
}

# Validate location and dependencies before doing anything destructive.
& git rev-parse --is-inside-work-tree *> $null
if ($LASTEXITCODE -ne 0) { throw 'Current directory is not a Git repository.' }

$repoRoot = (& git rev-parse --show-toplevel).Trim()
if ($LASTEXITCODE -ne 0 -or -not $repoRoot) { throw 'Cannot determine repository root.' }

# Git may return C:/project, whereas [IO.Path]::GetFullPath returns C:\project.
# Normalize the root before comparing it to canonical local file paths.
$repoRoot = [IO.Path]::GetFullPath($repoRoot)

& git filter-repo --version *> $null
if ($LASTEXITCODE -ne 0) {
    throw 'git-filter-repo is missing. Install with: py -m pip install git-filter-repo'
}

Push-Location -LiteralPath $repoRoot
try {
    # Uncommitted changes can be lost when filter-repo checks out a new HEAD.
    $status = @(& git status --porcelain --untracked-files=all)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot check Git status.' }
    if ($status.Count -gt 0) {
        throw 'Working tree is not clean. Commit/stash changes (including .gitignore) before rewriting history.'
    }

    # Include historical-only paths, not just files tracked in HEAD.
    $rawHistory = Invoke-GitText -Arguments 'log --all --format= --name-only --no-renames -z'
    $historyPaths = @($rawHistory.Split([char]0) | Where-Object { $_.Length -gt 0 } | Sort-Object -Unique)
    if ($historyPaths.Count -eq 0) {
        Write-Host 'No files found in Git history.'
        return
    }

    # git check-ignore --no-index checks ignored paths even if they are tracked.
    $inputPaths = [string]::Join([string][char]0, [string[]]$historyPaths) + [char]0
    $ignoredRaw = Invoke-GitText -Arguments 'check-ignore --no-index --stdin -z' `
        -StandardInput $inputPaths -AllowExitOne
    $ignoredPaths = @($ignoredRaw.Split([char]0) | Where-Object { $_.Length -gt 0 } | Sort-Object -Unique)

    if ($ignoredPaths.Count -eq 0) {
        Write-Host 'Nothing to remove from history under the current .gitignore rules.'
        return
    }

    # paths-from-file is line based; refuse names it cannot represent safely.
    # Validate canonical paths BEFORE creating any backup directory.
    $repoPrefix = $repoRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    foreach ($path in $ignoredPaths) {
        if ($path.Contains("`n") -or $path.Contains("`r") -or $path.Contains('==>')) {
            throw "Unsupported path for git-filter-repo paths-from-file: $path"
        }
        $relative = $path.Replace('/', [string][IO.Path]::DirectorySeparatorChar)
        $fullPath = [IO.Path]::GetFullPath((Join-Path $repoRoot $relative))
        if (-not $fullPath.StartsWith($repoPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Path escapes repository: $path"
        }
    }

    Write-Host "Found $($ignoredPaths.Count) ignored historical file path(s):" -ForegroundColor Cyan
    $ignoredPaths | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }
    if ($ignoredPaths.Count -gt 20) { Write-Host '  ...' }

    $action = if ($Mode -eq 'Restore') {
        'Back up ignored files, rewrite ALL Git history, then restore local files'
    }
    else {
        'Back up ignored files, rewrite ALL Git history, and remove matching local files'
    }
    if (-not $PSCmdlet.ShouldProcess($repoRoot, $action)) {
        return
    }

    # Persistent backup is intentionally placed next to, NOT inside, the repo.
    $name = Split-Path -Leaf $repoRoot
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupRoot = Join-Path (Split-Path -Parent $repoRoot) `
        ("${name}.git-history-backup-${stamp}-" + [guid]::NewGuid().ToString('N').Substring(0,8))
    $filesRoot = Join-Path $backupRoot 'files'
    New-Item -ItemType Directory -Path $filesRoot -Force | Out-Null

    $saved = New-Object System.Collections.Generic.List[object]
    $rewritten = $false
    try {
        foreach ($path in $ignoredPaths) {
            $relative = $path.Replace('/', [string][IO.Path]::DirectorySeparatorChar)
            $original = [IO.Path]::GetFullPath((Join-Path $repoRoot $relative))
            $prefix = $repoRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
            if (-not $original.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Path escapes repository: $path"
            }
            if (-not (Test-Path -LiteralPath $original)) { continue }

            $file = Get-Item -LiteralPath $original -Force
            if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Cannot safely back up a directory or symbolic link: $path"
            }

            $copy = Join-Path $filesRoot $relative
            $folder = Split-Path -Parent $copy
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            Copy-Item -LiteralPath $original -Destination $copy -Force -ErrorAction Stop
            $saved.Add([pscustomobject]@{ Original = $original; Backup = $copy })
        }

        # 'literal:' avoids glob interpretation of path names.
        $rulesFile = Join-Path $backupRoot 'excluded-paths.txt'
        $rules = [string[]]@($ignoredPaths | ForEach-Object { "literal:$_" })
        [IO.File]::WriteAllLines($rulesFile, $rules, (New-Object Text.UTF8Encoding($false)))

        Write-Host "Saved $($saved.Count) local file(s) in: $backupRoot" -ForegroundColor Yellow
        & git filter-repo --force --invert-paths --paths-from-file $rulesFile
        if ($LASTEXITCODE -ne 0) { throw 'git filter-repo failed.' }
        $rewritten = $true
    }
    finally {
        # Restore on failure; on success, restore only in Restore mode.
        # Backups are deliberately kept regardless of the selected mode.
        if (-not $rewritten -or $Mode -eq 'Restore') {
            $restoreFailures = New-Object System.Collections.Generic.List[string]
            foreach ($entry in $saved) {
                try {
                    $dir = Split-Path -Parent $entry.Original
                    New-Item -ItemType Directory -Path $dir -Force | Out-Null
                    Copy-Item -LiteralPath $entry.Backup -Destination $entry.Original -Force -ErrorAction Stop
                }
                catch {
                    $restoreFailures.Add("$($entry.Original): $($_.Exception.Message)")
                }
            }
            if ($restoreFailures.Count -gt 0) {
                Write-Warning "Some files could not be restored. Use the backup at: $backupRoot"
                $restoreFailures | ForEach-Object { Write-Warning $_ }
                throw "Local restoration failed. Files remain in backup: $backupRoot"
            }
            else {
                Write-Host "Restored $($saved.Count) local file(s). Backup kept at: $backupRoot" -ForegroundColor Green
            }
        }
        else {
            # The history rewrite may leave ignored untracked files on disk.
            # Explicitly remove files backed up earlier in Remove mode.
            $removeFailures = New-Object System.Collections.Generic.List[string]
            foreach ($entry in $saved) {
                try {
                    if (Test-Path -LiteralPath $entry.Original) {
                        Remove-Item -LiteralPath $entry.Original -Force -ErrorAction Stop
                    }
                }
                catch {
                    $removeFailures.Add("$($entry.Original): $($_.Exception.Message)")
                }
            }
            if ($removeFailures.Count -gt 0) {
                Write-Warning "Some local files could not be removed. Backup kept at: $backupRoot"
                $removeFailures | ForEach-Object { Write-Warning $_ }
                throw "Local removal was incomplete. Backups are available at: $backupRoot"
            }
            Write-Host "Mode Remove: removed matching local files. Backup kept at: $backupRoot" -ForegroundColor Yellow
        }
    }

    if ($rewritten) {
        if ($Mode -eq 'Restore') {
            Write-Host 'Git history rewritten. Existing local ignored files were restored.' -ForegroundColor Green
        }
        else {
            Write-Host 'Git history rewritten. Matching local files were removed from the working tree.' -ForegroundColor Green
        }
        Write-Warning 'Commit IDs changed. git-filter-repo may remove the origin remote; check git remote -v.'
        Write-Warning 'Other clones and remote branches still contain the old history until explicitly updated.'
    }
}
finally {
    Pop-Location
}
