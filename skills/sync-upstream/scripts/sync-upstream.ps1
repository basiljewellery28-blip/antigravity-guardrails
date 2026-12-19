<#
.SYNOPSIS
    Updates the upstream skill clones and the skills installed from them, and reports what needs a human.
.DESCRIPTION
    Reads sync-manifest.json in -Root. For each clone it checks for local edits, fetches, and
    fast-forwards only a clean clone that is simply behind. Then, by the clone's kind:
      copy       copy the listed skill folders into every skill dir and verify every file's hash
      cli        run the listed update commands (pip upgrade, reinstall, mirror)
      review     report upstream commits and files changed since reviewedAt; change nothing
      reference  pull only
    A clone's optional 'projects' list names copies of its skills in other repos; each is compared with upstream,
    ignoring line endings, and reported current or STALE. Project copies are never written.
    Optional top-level 'localSkills' (skill folder paths) are copied into every skill dir and hash-verified;
    optional top-level 'mirrors' ({ from, to } file pairs) are copied and hash-verified. Both run unless -Only is set.
    It never resets, deletes or force-pulls. A dirty, diverged or unfetchable clone is reported and left alone.
    -DryRun fetches and reports, and writes nothing.
    -MarkReviewed <names> only sets reviewedAt to each clone's HEAD, after the human has reviewed it.
    Exits 1 on a bad manifest, a missing clone folder, a failed fetch or pull, a failed command, a skill folder the
    manifest names but upstream lacks, or a hash mismatch. A dirty, diverged or ahead clone alone still exits 0.
.EXAMPLE
    .\sync-upstream.ps1 -DryRun
    .\sync-upstream.ps1
    .\sync-upstream.ps1 -MarkReviewed gstack
#>
[CmdletBinding()]
param(
    [string]$Root = (Join-Path $HOME "Dev Projects/upstream-skills"),
    [string]$Manifest = "",
    # With -File, arrays arrive as one string: separate dirs with the path separator (; on Windows).
    [string[]]$SkillDirs = @((Join-Path $HOME ".claude/skills"), (Join-Path (Join-Path $HOME ".gemini") "config/skills")),
    [switch]$DryRun,
    # Clone names, comma-separated.
    [string[]]$Only = @(),
    [string[]]$MarkReviewed = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Kinds = @("copy", "cli", "review", "reference")
$MaxListed = 40

function Split-List([string[]]$Values, [string]$Separator) {
    return @($Values | ForEach-Object { $_ -split [regex]::Escape($Separator) } |
        ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Stop-Sync([string]$Message) {
    Write-Host "ERROR: $Message"
    exit 1
}

# Native git under Stop would turn a stderr line into a crash on 5.1; capture it as text instead.
# Lines is stdout only, so a git warning on stderr never reads as data.
function Invoke-Git([string]$Repo, [string[]]$GitArgs) {
    $ErrorActionPreference = "Continue"
    $all = @(& git -C $Repo @GitArgs 2>&1)
    $code = $LASTEXITCODE
    $isErr = { $_ -is [System.Management.Automation.ErrorRecord] }
    return [PSCustomObject]@{
        Ok     = ($code -eq 0)
        Lines  = @($all | Where-Object { -not (& $isErr) } | ForEach-Object { "$_" })
        Errors = @($all | Where-Object $isErr | ForEach-Object { "$_" })
    }
}

# For git calls that must work: stops the run with git's own message instead of reading a failure as data.
function Get-GitLine([string]$Repo, [string[]]$GitArgs) {
    $r = Invoke-Git $Repo $GitArgs
    if (-not $r.Ok) { Stop-Sync "git $($GitArgs -join ' ') failed in ${Repo}: $($r.Errors -join ' ')" }
    return $r.Lines
}

function Get-Field([psobject]$Entry, [string]$Name) {
    $p = $Entry.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

# A manifest list with empty and missing values dropped: @($null) would otherwise count as one item.
function Get-ListField([psobject]$Entry, [string]$Name) {
    return @(@(Get-Field $Entry $Name) | Where-Object { $_ })
}

function Set-Field([psobject]$Entry, [string]$Name, [object]$Value) {
    $Entry | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

# The one place that reads the "dir/*" pattern: returns dir for "dir/*", or "" for a plain folder path.
function Get-PatternBase([string]$Pattern) {
    if ($Pattern.EndsWith("/*")) { return $Pattern.Substring(0, $Pattern.Length - 2) }
    return ""
}

# Relative paths are resolved against the PowerShell location, as the caller typed them.
function Resolve-FullPath([string]$Path) {
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Test-Commit([string]$Repo, [string]$Sha) {
    if (-not $Sha) { return $false }
    return (Invoke-Git $Repo @("cat-file", "-e", "$Sha^{commit}")).Ok
}

function Get-ShortSha([string]$Sha) {
    if ($Sha.Length -gt 8) { return $Sha.Substring(0, 8) }
    return $Sha
}

# Lines beyond $MaxListed are summarised, so one huge upstream change cannot flood the report.
function Limit-Lines([string[]]$Lines, [string]$Indent) {
    $out = @($Lines | Select-Object -First $MaxListed | ForEach-Object { "$Indent$_" })
    if ($Lines.Count -gt $MaxListed) { $out += "$Indent... and $($Lines.Count - $MaxListed) more" }
    return $out
}

# Commits and files changed between two commits, limited to $Paths (whole repo when empty).
function Get-UpstreamChange([string]$Repo, [string]$From, [string]$To, [string[]]$Paths) {
    $logArgs = @("log", "--format=%h %cs %s", "$From..$To", "--") + $Paths
    $diffArgs = @("diff", "--name-status", $From, $To, "--") + $Paths
    return [PSCustomObject]@{
        Commits = @(Get-GitLine $Repo $logArgs)
        Files   = @(Get-GitLine $Repo $diffArgs)
    }
}

# Folder names directly under $Dir at commit $Ref, or none when it does not exist there.
function Get-ChildFolder([string]$Repo, [string]$Ref, [string]$Dir) {
    $r = Invoke-Git $Repo @("ls-tree", "-d", "--name-only", "${Ref}:$Dir")
    if (-not $r.Ok) { return @() }
    return $r.Lines
}

# Skill folders (repo-relative) named by the manifest's patterns at $Ref; "dir/*" means every child folder.
function Resolve-SkillFolder([string]$Repo, [string]$Ref, [string[]]$Patterns) {
    $found = New-Object System.Collections.Generic.List[string]
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($p in $Patterns) {
        $dir = Get-PatternBase $p
        if ($dir) {
            foreach ($n in (Get-ChildFolder $Repo $Ref $dir)) { $found.Add("$dir/$n") }
        } elseif ((Invoke-Git $Repo @("cat-file", "-e", "${Ref}:$p")).Ok) {
            $found.Add($p)
        } else {
            $missing.Add($p)
        }
    }
    return [PSCustomObject]@{ Found = $found.ToArray(); Missing = $missing.ToArray() }
}

function Get-HostExe {
    if ($PSVersionTable.PSEdition -eq "Desktop") { return Join-Path $PSHOME "powershell.exe" }
    # Not the process path: a dotnet-tool pwsh reports dotnet.exe, which cannot run -Command.
    return (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
}

# Checks a local skill folder against each skill dir without writing anything.
function Compare-LocalSkillFolder([string]$Source, [string[]]$Dirs) {
    $drift = New-Object System.Collections.Generic.List[string]
    $Source = (Get-Item -LiteralPath $Source).FullName.TrimEnd('\', '/')
    $leaf = Split-Path $Source -Leaf
    $srcRel = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $Source -Recurse -File)) {
        $srcRel[$f.FullName.Substring($Source.Length).TrimStart('\', '/')] = (Get-FileHash -LiteralPath $f.FullName).Hash
    }
    foreach ($d in $Dirs) {
        $dest = Join-Path $d $leaf
        if (-not (Test-Path -LiteralPath $dest -PathType Container)) {
            $drift.Add("missing in $d")
            continue
        }
        foreach ($rel in ($srcRel.Keys | Sort-Object)) {
            $target = Join-Path $dest $rel
            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
                $drift.Add("missing: $target")
            } elseif ((Get-FileHash -LiteralPath $target).Hash -ne $srcRel[$rel]) {
                $drift.Add("differs: $target")
            }
        }
        foreach ($f in @(Get-ChildItem -LiteralPath $dest -Recurse -File)) {
            $rel = $f.FullName.Substring($dest.Length).TrimStart('\', '/')
            if (-not $srcRel.ContainsKey($rel)) { $drift.Add("extra: $($f.FullName)") }
        }
    }
    return $drift.ToArray()
}

# Copies one skill folder into each skill dir, then checks every source file arrived with the same hash.
# Files in an installed copy that upstream no longer has are listed, never deleted.
function Copy-SkillFolder([string]$Source, [string[]]$Dirs) {
    $problems = New-Object System.Collections.Generic.List[string]
    # The exact form Get-ChildItem reports, so the relative paths below cut at the right place.
    $Source = (Get-Item -LiteralPath $Source).FullName.TrimEnd('\', '/')
    $leaf = Split-Path $Source -Leaf
    $srcFiles = @(Get-ChildItem -LiteralPath $Source -Recurse -File)
    $srcRel = @{}
    foreach ($f in $srcFiles) { $srcRel[$f.FullName.Substring($Source.Length).TrimStart('\', '/')] = $f.FullName }
    foreach ($d in $Dirs) {
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        Copy-Item -LiteralPath $Source -Destination $d -Recurse -Force
        $dest = Join-Path $d $leaf
        foreach ($rel in $srcRel.Keys) {
            $target = Join-Path $dest $rel
            if (-not (Test-Path -LiteralPath $target) -or
                (Get-FileHash -LiteralPath $target).Hash -ne (Get-FileHash -LiteralPath $srcRel[$rel]).Hash) {
                $problems.Add("hash mismatch after copy: $target")
            }
        }
        foreach ($f in @(Get-ChildItem -LiteralPath $dest -Recurse -File)) {
            $rel = $f.FullName.Substring($dest.Length).TrimStart('\', '/')
            if (-not $srcRel.ContainsKey($rel)) { $problems.Add("not upstream any more, left in place: $($f.FullName)") }
        }
    }
    return $problems.ToArray()
}

# Git blob ids of files on disk, in path order. Paths go as arguments in batches: piped stdin would carry a BOM on 5.1.
function Get-FileBlobId([string]$Repo, [string[]]$Paths, [string[]]$HashArgs) {
    $ids = @()
    for ($i = 0; $i -lt $Paths.Count; $i += 50) {
        $batch = @($Paths[$i..([Math]::Min($i + 49, $Paths.Count - 1))])
        $ids += @(Get-GitLine $Repo ($HashArgs + @("--") + $batch))
    }
    return $ids
}

# A blob as Latin-1 text (one char per byte, so nothing is lost), CR removed, so CRLF and LF compare equal.
# Read through a process stream: PowerShell's pipeline would decode the bytes with the console encoding.
function Get-ComparableBlob([string]$Repo, [string]$Sha) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo "git"
    $psi.Arguments = "-C `"$Repo`" cat-file blob $Sha"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $buffer = New-Object System.IO.MemoryStream
        $proc.StandardOutput.BaseStream.CopyTo($buffer)
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { Stop-Sync "git cat-file blob $Sha failed in $Repo (exit $($proc.ExitCode))." }
    } finally {
        $proc.Dispose()
    }
    return [System.Text.Encoding]::GetEncoding(28591).GetString($buffer.ToArray()).Replace("`r", "")
}

# Names joined for one report line, cut at $MaxListed.
function Join-Limited([string[]]$Names) {
    $shown = ($Names | Select-Object -First $MaxListed) -join ", "
    if ($Names.Count -gt $MaxListed) { $shown += " and $($Names.Count - $MaxListed) more" }
    return $shown
}

function Get-ComparableFile([string]$Path) {
    return [System.Text.Encoding]::GetEncoding(28591).GetString([System.IO.File]::ReadAllBytes($Path)).Replace("`r", "")
}

# Compares a project's copy of a skill with upstream folder $From at $Ref, never writing to it. Line endings do
# not count; file names compare case-sensitively. Returns a status: "current", "STALE (...)", or a problem.
# A skill folder copy must hold every upstream file. A whole-repo copy ($From "") may leave out repo files such as
# README and LICENSE, so only files upstream added since $Since count as missing.
function Compare-ProjectCopy([string]$Repo, [string]$Ref, [string]$Since, [string]$From, [string]$To) {
    if (-not (Test-Path -LiteralPath $To)) { return [PSCustomObject]@{ Status = "not found"; Problem = $true; Failed = $false } }
    if (-not (Test-Path -LiteralPath $To -PathType Container)) {
        return [PSCustomObject]@{ Status = "not a folder"; Problem = $true; Failed = $false }
    }
    # quotePath off: otherwise git prints a non-ASCII name as an escaped, quoted string.
    $tree = Invoke-Git $Repo @("-c", "core.quotePath=false", "ls-tree", "-r", "${Ref}:$From")
    if (-not $tree.Ok) {
        return [PSCustomObject]@{ Status = "upstream has no folder '$From'; fix the manifest"; Problem = $true; Failed = $true }
    }
    $blobs = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
    foreach ($l in $tree.Lines) {
        $parts = $l -split "`t", 2
        $blobs[$parts[1]] = ($parts[0] -split ' ')[2]
    }
    $root = (Get-Item -LiteralPath $To).FullName.TrimEnd('\', '/')
    $held = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
    foreach ($f in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force)) {
        $rel = $f.FullName.Substring($root.Length + 1).Replace('\', '/')
        if ($rel -notmatch '(^|/)(__pycache__|\.git)(/|$)') { $held[$rel] = $f.FullName }
    }

    $notUpstream = @($held.Keys | Where-Object { -not $blobs.ContainsKey($_) } | Sort-Object)
    $shared = @($held.Keys | Where-Object { $blobs.ContainsKey($_) } | Sort-Object)
    $differs = New-Object System.Collections.Generic.List[string]
    if ($shared.Count -gt 0) {
        $paths = @($shared | ForEach-Object { $held[$_] })
        $normalised = @(Get-FileBlobId $Repo $paths @("-c", "core.autocrlf=true", "hash-object"))
        $raw = @(Get-FileBlobId $Repo $paths @("hash-object", "--no-filters"))
        for ($i = 0; $i -lt $shared.Count; $i++) {
            $want = $blobs[$shared[$i]]
            if ($normalised[$i] -eq $want -or $raw[$i] -eq $want) { continue }
            # Upstream stored CRLF while the copy has LF: only a text compare can tell.
            if ((Get-ComparableFile $paths[$i]) -ne (Get-ComparableBlob $Repo $want)) { $differs.Add($shared[$i]) }
        }
    }
    if ($From) {
        $missing = @($blobs.Keys | Where-Object { -not $held.ContainsKey($_) } | Sort-Object)
    } elseif (Test-Commit $Repo $Since) {
        $missing = @(Get-GitLine $Repo @("-c", "core.quotePath=false", "diff", "--name-only", "--diff-filter=A", $Since, $Ref) |
            Where-Object { -not $held.ContainsKey($_) } | Sort-Object)
    } else {
        $missing = @()
    }

    $reasons = @()
    foreach ($part in @(@("differs", @($differs)), @("not upstream", $notUpstream), @("missing", $missing))) {
        $names = @($part[1])
        if ($names.Count -gt 0) { $reasons += "$($part[0]): $(Join-Limited $names)" }
    }
    $status = if ($reasons.Count -eq 0) { "current" } else { "STALE (upstream $(Get-ShortSha $Ref)): $($reasons -join '; ')" }
    return [PSCustomObject]@{ Status = $status; Problem = $false; Failed = $false }
}

# --- Load and validate the manifest -------------------------------------------------------------
$SkillDirs = @(Split-List $SkillDirs ([System.IO.Path]::PathSeparator))
$Only = @(Split-List $Only ",")
$MarkReviewed = @(Split-List $MarkReviewed ",")
if ($MarkReviewed.Count -gt 0 -and $DryRun) {
    Stop-Sync "-MarkReviewed and -DryRun cannot be combined: -MarkReviewed only writes the manifest."
}
$Root = Resolve-FullPath $Root
$SkillDirs = @($SkillDirs | ForEach-Object { Resolve-FullPath $_ })
if (-not $Manifest) { $Manifest = Join-Path $Root "sync-manifest.json" }
$Manifest = Resolve-FullPath $Manifest
if (-not (Test-Path -LiteralPath $Manifest)) { Stop-Sync "Manifest not found: $Manifest" }
try {
    $data = [System.IO.File]::ReadAllText($Manifest) | ConvertFrom-Json
} catch {
    Stop-Sync "Manifest is not valid JSON: $Manifest ($($_.Exception.Message))"
}
$clones = @(Get-Field $data "clones")
if ($clones.Count -eq 0 -or $null -eq $clones[0]) { Stop-Sync "Manifest has no 'clones' list: $Manifest" }
$localSkills = @(Get-ListField $data "localSkills")
foreach ($ls in $localSkills) {
    if ($ls -isnot [string] -or -not $ls.Trim()) {
        Stop-Sync "Each 'localSkills' entry must be a non-empty folder path."
    }
}
$mirrors = @(Get-ListField $data "mirrors")
foreach ($mr in $mirrors) {
    $from = Get-Field $mr "from"
    $to = Get-Field $mr "to"
    if ($from -isnot [string] -or -not $from.Trim() -or $to -isnot [string] -or -not $to.Trim()) {
        Stop-Sync "Each 'mirrors' entry needs non-empty 'from' and 'to' file paths."
    }
}

foreach ($c in $clones) {
    $name = Get-Field $c "name"
    $kind = Get-Field $c "kind"
    if (-not $name) { Stop-Sync "A manifest entry has no name." }
    if ($Kinds -notcontains $kind) {
        Stop-Sync "Clone '$name': unknown kind '$kind' (expected $($Kinds -join ', '))."
    }
    if ($null -eq $c.PSObject.Properties["syncedAt"]) {
        Stop-Sync "Clone '$name': needs 'syncedAt' (the commit last synced, or an empty string)."
    }
    if ($kind -eq "review" -and $null -eq $c.PSObject.Properties["reviewedAt"]) {
        Stop-Sync "Clone '$name': kind review needs 'reviewedAt' (the commit last reviewed)."
    }
    if ($kind -eq "copy" -and @(Get-ListField $c "skills").Count -eq 0) { Stop-Sync "Clone '$name': kind copy needs a 'skills' list." }
    if ($kind -eq "cli" -and @(Get-ListField $c "commands").Count -eq 0) { Stop-Sync "Clone '$name': kind cli needs a 'commands' list." }
    foreach ($p in @(Get-ListField $c "projects")) {
        $from = Get-Field $p "from"
        if ($from -isnot [string] -or -not (Get-Field $p "to")) {
            Stop-Sync "Clone '$name': each 'projects' entry needs 'from' and 'to' (from is `"`" for the repo root)."
        }
        if ($from -match '\\|/$|^/') {
            Stop-Sync "Clone '$name': project 'from' '$from' must be a repo-relative folder with / separators and no trailing /."
        }
    }
    $path = Join-Path $Root $name
    if (-not (Test-Path -LiteralPath (Join-Path $path ".git"))) { Stop-Sync "Clone '$name' not found at $path (no .git folder)." }
}
$byName = @{}
foreach ($c in $clones) { $byName[$c.name] = $c }
foreach ($n in $Only + $MarkReviewed) {
    if (-not $byName.ContainsKey($n)) { Stop-Sync "'$n' is not in the manifest." }
}

function Save-Manifest {
    [System.IO.File]::WriteAllText($Manifest, ($data | ConvertTo-Json -Depth 6) + "`n")
}

# --- -MarkReviewed: record that the human has reviewed a clone up to its HEAD ----------------------
if ($MarkReviewed.Count -gt 0) {
    foreach ($n in $MarkReviewed) {
        $c = $byName[$n]
        if ($c.kind -ne "review") { Stop-Sync "'$n' is kind $($c.kind); only review clones have reviewedAt." }
        $head = @(Get-GitLine (Join-Path $Root $n) @("rev-parse", "HEAD"))[0]
        Set-Field $c "reviewedAt" $head
        Write-Host "reviewedAt for $n set to $(Get-ShortSha $head)"
    }
    Save-Manifest
    exit 0
}

# --- Sync each clone ------------------------------------------------------------------------------
$rows = New-Object System.Collections.Generic.List[string]
$installed = New-Object System.Collections.Generic.List[string]
$cliOut = New-Object System.Collections.Generic.List[string]
$review = New-Object System.Collections.Generic.List[string]
$projects = New-Object System.Collections.Generic.List[string]
$localOut = New-Object System.Collections.Generic.List[string]
$attention = New-Object System.Collections.Generic.List[string]
$failed = $false
$selected = @($clones | Where-Object { $Only.Count -eq 0 -or $Only -contains $_.name })

foreach ($c in $selected) {
    $name = $c.name
    $kind = $c.kind
    $repo = Join-Path $Root $name
    $state = ""
    $detail = ""
    $blocked = $true
    $ok = $true

    $dirty = @(Get-GitLine $repo @("status", "--porcelain"))
    $fetch = $null
    if ($dirty.Count -gt 0) {
        $state = "blocked: dirty"
        $detail = "$($dirty.Count) changed files; left alone"
    } else {
        $fetch = Invoke-Git $repo @("-c", "core.symlinks=false", "fetch", "--quiet", "origin")
    }
    if ($fetch -and -not $fetch.Ok) {
        $state = "blocked: fetch failed"
        $detail = "$($fetch.Errors | Select-Object -First 1)"
        $failed = $true
    } elseif ($fetch) {
        $up = Invoke-Git $repo @("rev-parse", "@{u}")
        if (-not $up.Ok) {
            $state = "blocked: no upstream branch"
            $detail = "left alone"
        } else {
            $counts = @(Get-GitLine $repo @("rev-list", "--left-right", "--count", "HEAD...@{u}"))[0] -split '\s+'
            $ahead = [int]$counts[0]
            $behind = [int]$counts[1]
            if ($ahead -gt 0 -and $behind -gt 0) {
                $state = "blocked: diverged"
                $detail = "$ahead ahead, $behind behind; upstream may have rewritten history; left alone"
            } elseif ($ahead -gt 0) {
                $state = "blocked: ahead"
                $detail = "$ahead local commits not upstream; left alone"
            } elseif ($behind -gt 0) {
                $blocked = $false
                $state = "behind $behind"
                $detail = "would fast-forward"
                if (-not $DryRun) {
                    $pull = Invoke-Git $repo @("-c", "core.symlinks=false", "merge", "--ff-only", "--quiet", "@{u}")
                    if ($pull.Ok) {
                        $detail = "fast-forwarded"
                    } else {
                        $blocked = $true
                        $failed = $true
                        $detail = "fast-forward failed: $($pull.Errors | Select-Object -First 1)"
                    }
                }
            } else {
                $blocked = $false
                $state = "up to date"
            }
        }
    }
    $rows.Add("| $name | $kind | $state | $detail |")
    if ($blocked) {
        $attention.Add("$name ($state): $detail")
        foreach ($p in @(Get-ListField $c "projects")) {
            $projects.Add("- $(Resolve-FullPath ([string](Get-Field $p 'to'))): not checked ($name is blocked)")
        }
        continue
    }

    # In a dry run the clone has not moved, so compare against the fetched upstream instead of HEAD.
    $toRef = if ($DryRun) { "@{u}" } else { "HEAD" }
    $to = @(Get-GitLine $repo @("rev-parse", $toRef))[0]
    $syncedAt = [string](Get-Field $c "syncedAt")
    $fromOk = Test-Commit $repo $syncedAt

    switch ($kind) {
        "copy" {
            $patterns = @(Get-ListField $c "skills")
            $skills = Resolve-SkillFolder $repo $to $patterns
            foreach ($m in $skills.Missing) {
                $attention.Add("${name}: manifest lists '$m' but upstream has no such folder; fix the manifest")
                $failed = $true
                $ok = $false
            }
            if ($fromOk) {
                foreach ($dir in @($patterns | ForEach-Object { Get-PatternBase $_ } | Where-Object { $_ })) {
                    $now = @(Get-ChildFolder $repo $to $dir)
                    foreach ($gone in (Get-ChildFolder $repo $syncedAt $dir) | Where-Object { $now -notcontains $_ }) {
                        $where = @($SkillDirs | Where-Object { Test-Path -LiteralPath (Join-Path $_ $gone) })
                        if ($where.Count -gt 0) {
                            $attention.Add("${name}: removed upstream, still installed: $gone (in $($where -join ', ')); delete by hand if intended")
                        }
                    }
                }
                $bases = @($patterns | ForEach-Object { $b = Get-PatternBase $_; if ($b) { $b } else { $_ } })
                $change = Get-UpstreamChange $repo $syncedAt $to $bases
                if ($change.Files.Count -gt 0) {
                    $installed.Add("- ${name}: $($change.Files.Count) files changed upstream in the copied skills since $(Get-ShortSha $syncedAt)")
                    foreach ($l in (Limit-Lines $change.Files "    ")) { $installed.Add($l) }
                }
            }
            if ($DryRun) {
                $installed.Add("- ${name}: would copy $($skills.Found.Count) skill folders into $($SkillDirs.Count) skill dirs")
            } else {
                $problems = @()
                foreach ($s in $skills.Found) { $problems += @(Copy-SkillFolder (Join-Path $repo $s) $SkillDirs) }
                $mismatch = @($problems | Where-Object { $_ -like "hash mismatch*" })
                if ($mismatch.Count -gt 0) { $failed = $true; $ok = $false }
                foreach ($p in $problems) { $attention.Add("${name}: $p") }
                $installed.Add("- ${name}: copied $($skills.Found.Count) skill folders into $($SkillDirs.Count) skill dirs; " +
                    $(if ($mismatch.Count -eq 0) { "every file hash matches" } else { "$($mismatch.Count) HASH MISMATCHES" }))
            }
        }
        "cli" {
            foreach ($cmd in @(Get-ListField $c "commands")) {
                if ($DryRun) {
                    $cliOut.Add("- ${name}: would run: $cmd")
                    continue
                }
                $ErrorActionPreference = "Continue"
                # Stop, so a failure in any statement of a multi-statement command sets the exit code.
                $out = @(& (Get-HostExe) -NoProfile -ExecutionPolicy Bypass -Command "`$ErrorActionPreference = 'Stop'; $cmd" 2>&1 |
                    ForEach-Object { "$_" })
                $code = $LASTEXITCODE
                $ErrorActionPreference = "Stop"
                if ($code -eq 0) {
                    $cliOut.Add("- ${name}: ok: $cmd")
                } else {
                    $failed = $true
                    $ok = $false
                    $cliOut.Add("- ${name}: FAILED (exit $code): $cmd")
                    foreach ($l in ($out | Select-Object -Last 5)) { $cliOut.Add("    $l") }
                    $attention.Add("${name}: command failed: $cmd")
                    break
                }
            }
        }
        "review" {
            $reviewedAt = [string](Get-Field $c "reviewedAt")
            $notes = [string](Get-Field $c "notes")
            $watch = @(Get-ListField $c "watch")
            $review.Add("### $name")
            if ($notes) { $review.Add($notes) }
            if ($watch.Count -gt 0) { $review.Add("Watched: $($watch -join ', ')") }
            if (-not (Test-Commit $repo $reviewedAt)) {
                $review.Add("reviewedAt '$reviewedAt' is not in this clone's history (upstream may have rewritten it). " +
                    "Look at the recent log by hand, then run -MarkReviewed $name.")
                $attention.Add("${name}: reviewedAt not in history")
            } else {
                $change = Get-UpstreamChange $repo $reviewedAt $to $watch
                if ($change.Commits.Count -eq 0) {
                    $review.Add("Nothing new since the last review ($(Get-ShortSha $reviewedAt)).")
                } else {
                    $review.Add("$($change.Commits.Count) upstream commits since the last review ($(Get-ShortSha $reviewedAt) -> $(Get-ShortSha $to)):")
                    foreach ($l in (Limit-Lines $change.Commits "- ")) { $review.Add($l) }
                    $review.Add("Files:")
                    foreach ($l in (Limit-Lines $change.Files "- ")) { $review.Add($l) }
                }
            }
            $review.Add("")
        }
        "reference" { }
    }

    # Uses the syncedAt from before this run, so files upstream added in this run are counted.
    foreach ($p in @(Get-ListField $c "projects")) {
        $dest = Resolve-FullPath ([string](Get-Field $p "to"))
        $result = Compare-ProjectCopy $repo $to $syncedAt ([string](Get-Field $p "from")) $dest
        $projects.Add("- ${dest}: $($result.Status)")
        if ($result.Problem) { $attention.Add("${name}: project copy ${dest}: $($result.Status)") }
        if ($result.Failed) { $failed = $true; $ok = $false }
    }

    if (-not $DryRun -and $ok) { Set-Field $c "syncedAt" $to }
}

if ($Only.Count -eq 0) {
    foreach ($d in @(Get-ChildItem -LiteralPath $Root -Directory)) {
        if ((Test-Path -LiteralPath (Join-Path $d.FullName ".git")) -and -not $byName.ContainsKey($d.Name)) {
            $attention.Add("$($d.Name): a clone on disk that is not in the manifest")
        }
    }
    foreach ($ls in $localSkills) {
        $src = Resolve-FullPath ([string]$ls)
        if (-not (Test-Path -LiteralPath $src -PathType Container)) {
            $localOut.Add("- ${src}: not found")
            $attention.Add("localSkills: ${src}: not found")
            $failed = $true
            continue
        }
        if ($DryRun) {
            $drift = @(Compare-LocalSkillFolder $src $SkillDirs)
            if ($drift.Count -eq 0) {
                $localOut.Add("- ${src}: current ($($SkillDirs.Count) skill dirs)")
            } else {
                $localOut.Add("- ${src}: DRIFT (would copy into $($SkillDirs.Count) skill dirs): $(Join-Limited $drift)")
                $attention.Add("localSkills: ${src}: DRIFT ($(Join-Limited $drift))")
            }
        } else {
            $problems = @(Copy-SkillFolder $src $SkillDirs)
            $mismatch = @($problems | Where-Object { $_ -like "hash mismatch*" })
            if ($mismatch.Count -gt 0) { $failed = $true }
            foreach ($p in $problems) { $attention.Add("localSkills: ${src}: $p") }
            $localOut.Add("- ${src}: copied into $($SkillDirs.Count) skill dirs; " +
                $(if ($mismatch.Count -eq 0) { "every file hash matches" } else { "$($mismatch.Count) HASH MISMATCHES" }))
        }
    }
    foreach ($mr in $mirrors) {
        $from = Resolve-FullPath ([string](Get-Field $mr "from"))
        $to = Resolve-FullPath ([string](Get-Field $mr "to"))
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) {
            $localOut.Add("- ${from} -> ${to}: source not found")
            $attention.Add("mirrors: ${from}: not found")
            $failed = $true
            continue
        }
        $fromHash = (Get-FileHash -LiteralPath $from).Hash
        $toExists = Test-Path -LiteralPath $to -PathType Leaf
        $inSync = $toExists -and ((Get-FileHash -LiteralPath $to).Hash -eq $fromHash)
        if ($inSync) {
            $localOut.Add("- ${from} -> ${to}: current")
        } elseif ($DryRun) {
            $why = if (-not $toExists) { "missing" } else { "hash differs" }
            $localOut.Add("- ${from} -> ${to}: DRIFT ($why; would copy)")
            $attention.Add("mirrors: ${from} -> ${to}: $why")
        } else {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to) | Out-Null
            Copy-Item -LiteralPath $from -Destination $to -Force
            if ((Test-Path -LiteralPath $to -PathType Leaf) -and (Get-FileHash -LiteralPath $to).Hash -eq $fromHash) {
                $localOut.Add("- ${from} -> ${to}: copied; hash matches")
            } else {
                $localOut.Add("- ${from} -> ${to}: HASH MISMATCH after copy")
                $attention.Add("mirrors: ${from} -> ${to}: hash mismatch after copy")
                $failed = $true
            }
        }
    }
}

# --- Report ---------------------------------------------------------------------------------------
$mode = if ($DryRun) { "dry run, nothing changed" } else { "applied" }
$report = New-Object System.Collections.Generic.List[string]
$report.Add("# Upstream sync report ($mode) $(Get-Date -Format 'yyyy-MM-dd HH:mm')")
$report.Add("")
$report.Add("## Clones")
$report.Add("| clone | kind | state | detail |")
$report.Add("| --- | --- | --- | --- |")
foreach ($r in $rows) { $report.Add($r) }
foreach ($section in @(
        @("Installed copies", $installed),
        @("CLI updates", $cliOut),
        @("For your review (nothing applied)", $review),
        @("Project copies (compared with upstream, never written)", $projects),
        @("Local mirrors", $localOut),
        @("Needs attention", @($attention | ForEach-Object { "- $_" })))) {
    if (@($section[1]).Count -gt 0) {
        $report.Add("")
        $report.Add("## $($section[0])")
        foreach ($l in $section[1]) { $report.Add($l) }
    }
}
$text = $report -join "`n"
Write-Host $text

if (-not $DryRun) {
    Save-Manifest
    $reportDir = Join-Path $Root "sync-reports"
    New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
    $reportFile = Join-Path $reportDir "$(Get-Date -Format 'yyyy-MM-dd-HHmm').md"
    [System.IO.File]::WriteAllText($reportFile, $text + "`n")
    Write-Host ""
    Write-Host "Report saved: $reportFile"
}

if ($failed) { exit 1 }
exit 0
