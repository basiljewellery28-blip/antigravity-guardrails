<#
.SYNOPSIS
    Regression tests for the verification gates: a gate that could not verify anything must not pass.
.DESCRIPTION
    Each case runs a gate as its own process, under the same PowerShell that runs this file,
    against a throwaway fixture, and asserts on the exit code. Run under both Windows PowerShell 5.1
    and pwsh 7 to cover both hosts.
#>
$ErrorActionPreference = "Stop"

$repo = Split-Path -Parent $PSScriptRoot
# Not the process path: a dotnet-tool pwsh reports dotnet.exe, which can't run -File.
if ($PSVersionTable.PSEdition -eq "Desktop") {
    $psHost = Join-Path $PSHOME "powershell.exe"
} else {
    $psHost = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
}
$failures = 0
$fixtures = New-Object System.Collections.Generic.List[string]

function New-Fixture {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("gate-test-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $fixtures.Add($dir)
    return $dir
}

# Repo-relative by default; absolute for a script copied out on its own into a fixture.
function Resolve-GateScript([string]$Script) {
    if ([System.IO.Path]::IsPathRooted($Script)) { return $Script }
    return Join-Path $repo $Script
}

# Runs a gate script in a fresh process with $WorkDir as its cwd.
function Invoke-Gate([string]$Script, [string]$WorkDir, [string[]]$GateArgs = @()) {
    # Continue: under Stop, 5.1 would turn a gate's stderr line into a runner crash instead of a result.
    $ErrorActionPreference = "Continue"
    Push-Location $WorkDir
    try {
        $output = & $psHost -NoProfile -ExecutionPolicy Bypass -File (Resolve-GateScript $Script) @GateArgs 2>&1 | Out-String
        return [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    } finally {
        Pop-Location
    }
}

# The message check proves the gate itself refused; a crash or a bad launch also exits non-zero.
# $ForbiddenMessage catches a right verdict for a wrong reason, e.g. flagging an excluded folder.
function Assert-GateFailure([string]$Name, $Result, [string]$ExpectedMessage, [string]$ForbiddenMessage = "") {
    if ($Result.ExitCode -ne 0 -and $Result.Output -match $ExpectedMessage -and
        -not ($ForbiddenMessage -and $Result.Output -match $ForbiddenMessage)) {
        Write-Host "PASS  $Name (exit $($Result.ExitCode))"
    } else {
        $why = "expected non-zero with /$ExpectedMessage/"
        if ($ForbiddenMessage) { $why += " and without /$ForbiddenMessage/" }
        Write-Host "FAIL  $Name (exit $($Result.ExitCode); $why)"
        Write-Host ($Result.Output.Trim() -replace '(?m)^', '      ')
        $script:failures++
    }
}

# Guards against false positives: a clean fixture must pass.
function Assert-GatePass([string]$Name, $Result) {
    if ($Result.ExitCode -eq 0) {
        Write-Host "PASS  $Name (exit 0)"
    } else {
        Write-Host "FAIL  $Name (exit $($Result.ExitCode); expected 0 on a clean fixture)"
        Write-Host ($Result.Output.Trim() -replace '(?m)^', '      ')
        $script:failures++
    }
}

function Write-FixtureFile([string]$Path, [string]$Content) {
    New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
    [System.IO.File]::WriteAllText($Path, $Content)
}

Write-Host "Running gate tests under $psHost"

$dir = New-Fixture
# Stop git searching upward, in case the temp folder itself sits inside some repository.
$env:GIT_CEILING_DIRECTORIES = Split-Path $dir
try {
    Assert-GateFailure "surgical diff gate outside a git repo" `
        (Invoke-Gate "skills/karpathy-surgical-coder/scripts/verify_surgical_diff.ps1" $dir) `
        "Not a git repository"
} finally {
    Remove-Item Env:GIT_CEILING_DIRECTORIES
}

$dir = New-Fixture
Assert-GateFailure "API surface gate with no route files" `
    (Invoke-Gate "skills/api-interface-design/scripts/verify_api_surface.ps1" $dir @("-ProjectPath", $dir)) `
    "No API/route files detected"

# A stand-in python, first on PATH, that has no mypy but whose tests "pass": only the mypy path decides.
$dir = New-Fixture
$bin = New-Item -ItemType Directory -Path (Join-Path $dir "bin")
if ([System.IO.Path]::DirectorySeparatorChar -eq '\') {
    Set-Content -Path (Join-Path $bin "python.cmd") -Encoding Ascii -Value @(
        '@echo off'
        'if "%2"=="mypy" (echo No module named mypy 1>&2 & exit /b 1)'
        'exit /b 0')
} else {
    $fake = Join-Path $bin "python"
    Set-Content -Path $fake -Encoding Ascii -Value @(
        '#!/bin/sh'
        'if [ "$2" = mypy ]; then echo "No module named mypy" >&2; exit 1; fi'
        'exit 0')
    chmod +x $fake
}
$savedPath = $env:PATH
$env:PATH = "$bin$([System.IO.Path]::PathSeparator)$savedPath"
try {
    Assert-GateFailure "python gate with mypy not installed" `
        (Invoke-Gate "skills/python-guardian/scripts/verify_py.ps1" $dir @("-ProjectPath", $dir)) `
        "mypy not installed"
} finally {
    $env:PATH = $savedPath
}

# The hook is POSIX sh and the .sh twins need bash. On Windows use Git's own: a bare "bash" there
# can resolve to WSL.
if ([System.IO.Path]::DirectorySeparatorChar -eq '\') {
    # git.exe may live in Git\cmd or Git\mingw64\bin depending on PATH; walk up to the Git root.
    $gitRoot = Split-Path (Get-Command git -CommandType Application | Select-Object -First 1).Source
    while ($gitRoot -and -not (Test-Path (Join-Path $gitRoot "bin\bash.exe"))) { $gitRoot = Split-Path $gitRoot }
    if (-not $gitRoot) { throw "Git's bin\bash.exe not found; it is needed for the hook and .sh tests." }
    $sh = Join-Path $gitRoot "bin\sh.exe"
    $bash = Join-Path $gitRoot "bin\bash.exe"
} else {
    # Absolute paths: one test empties PATH before calling sh.
    $sh = (Get-Command sh -CommandType Application | Select-Object -First 1).Source
    $bash = (Get-Command bash -CommandType Application | Select-Object -First 1).Source
}

# Runs a bash twin of a gate with $WorkDir as its cwd.
function Invoke-BashGate([string]$Script, [string]$WorkDir, [string[]]$GateArgs = @()) {
    $ErrorActionPreference = "Continue"
    Push-Location $WorkDir
    try {
        $output = & $bash (Resolve-GateScript $Script) @GateArgs 2>&1 | Out-String
        return [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    } finally {
        Pop-Location
    }
}

# Runs the pre-commit hook from an empty project with an empty home, so no scanner can be found.
function Invoke-Hook([string]$PathOverride) {
    $ErrorActionPreference = "Continue"
    $dir = New-Fixture
    $saved = @{ PATH = $env:PATH; HOME = $env:HOME; USERPROFILE = $env:USERPROFILE }
    $env:HOME = $dir; $env:USERPROFILE = $dir
    if ($PathOverride) { $env:PATH = $PathOverride }
    Push-Location $dir
    try {
        $output = & $sh (Join-Path $repo "scripts/git-hooks/pre-commit") 2>&1 | Out-String
        return [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    } finally {
        Pop-Location
        $env:PATH = $saved.PATH; $env:HOME = $saved.HOME; $env:USERPROFILE = $saved.USERPROFILE
    }
}

Assert-GateFailure "pre-commit hook with no scanner scripts installed" (Invoke-Hook) "No scanner scripts found"
# An empty directory as PATH: neither pwsh nor powershell can be found.
Assert-GateFailure "pre-commit hook without PowerShell" (Invoke-Hook (New-Fixture)) "PowerShell not located"

# --- Scanner detection ---------------------------------------------------------------------------
# Fake credentials are assembled here so this file never contains a token the scanner would flag.
$awsTail = "Z7Q2M4X9W1R8T3Y6"
$awsKey = "AKIA" + $awsTail
$ghToken = "ghp_" + ("Ab3dE6" * 6)

# "cabinet" contains "bin": the old substring exclusion skipped every file under such a path.
$proj = Join-Path (New-Fixture) "cabinet-app"
Write-FixtureFile (Join-Path $proj "src/keys.ts") "export const awsKey = `"$awsKey`";`n"
Write-FixtureFile (Join-Path $proj "node_modules/dep/index.js") "module.exports = `"$ghToken`";`n"
Write-FixtureFile (Join-Path $proj "src/clean.ts") "export const greeting = 'hello';`n"
Assert-GateFailure "secret scanner finds a key under a 'cabinet' path, skips node_modules, redacts it" `
    (Invoke-Gate "skills/security-secret-sentinel/scripts/scan_secrets.ps1" $proj @("-ProjectPath", $proj)) `
    "keys\.ts" "node_modules|$awsTail"

$proj = New-Fixture
Write-FixtureFile (Join-Path $proj "src/clean.ts") "export const greeting = 'hello';`n"
Assert-GatePass "secret scanner passes a clean project" `
    (Invoke-Gate "skills/security-secret-sentinel/scripts/scan_secrets.ps1" $proj @("-ProjectPath", $proj))

# Each clean line resembles a rule but is safe: regex .exec, a method named eval, a comparison, localhost.
$cleanJs = "const m = /a(b)/.exec(text);`nmodel.eval();`nif (el.innerHTML === '') {}`nconst url = 'http://localhost:3000/x';`n"
$proj = Join-Path (New-Fixture) "cabinet-app"
Write-FixtureFile (Join-Path $proj "src/danger.js") "eval(userInput);`n"
Write-FixtureFile (Join-Path $proj "src/clean.js") $cleanJs
Assert-GateFailure "SAST scanner flags eval() and not the look-alikes" `
    (Invoke-Gate "skills/owasp-secure-coding/scripts/verify_sast_patterns.ps1" $proj @("-ProjectPath", $proj)) `
    "danger\.js" "clean\.js"

$proj = New-Fixture
Write-FixtureFile (Join-Path $proj "src/clean.js") $cleanJs
Assert-GatePass "SAST scanner passes look-alike code" `
    (Invoke-Gate "skills/owasp-secure-coding/scripts/verify_sast_patterns.ps1" $proj @("-ProjectPath", $proj))

# Five levels of 4-space indentation exceeds the gate's default 16-space limit.
$proj = New-Fixture
Write-FixtureFile (Join-Path $proj "src/deep.js") ("function f() {`n" + (" " * 20) + "return 1;`n}`n")
Assert-GateFailure "complexity gate blocks deeply nested code" `
    (Invoke-Gate "skills/code-simplification/scripts/verify_cognitive_complexity.ps1" $proj @("-ProjectPath", $proj)) `
    "deep\.js"
$proj = New-Fixture
Write-FixtureFile (Join-Path $proj "src/flat.js") "function f() {`n    return 1;`n}`n"
Assert-GatePass "complexity gate passes shallow code" `
    (Invoke-Gate "skills/code-simplification/scripts/verify_cognitive_complexity.ps1" $proj @("-ProjectPath", $proj))

# --- .ps1 / .sh parity: both twins must reach the same verdict on the same fixture -----------------
$slopDir = New-Fixture
Write-FixtureFile (Join-Path $slopDir "src/slop.ts") "try { run(); } catch (e) {}`n"
Write-FixtureFile (Join-Path $slopDir "src/clean.ts") "export const todo: Todo[] = [];`n"
$cleanDir = New-Fixture
Write-FixtureFile (Join-Path $cleanDir "src/clean.ts") "export const todo: Todo[] = [];`n"
$deslop = "skills/deslop-codebase/scripts/verify_codebase_slop"
Assert-GateFailure "deslop .ps1 flags an empty catch" (Invoke-Gate "$deslop.ps1" $slopDir @("-TargetDirectory", $slopDir)) `
    "slop\.ts" "clean\.ts"
Assert-GateFailure "deslop .sh flags an empty catch" (Invoke-BashGate "$deslop.sh" $slopDir @(".")) "empty catch blocks: 1"
Assert-GatePass "deslop .ps1 passes clean code" (Invoke-Gate "$deslop.ps1" $cleanDir @("-TargetDirectory", $cleanDir))
Assert-GatePass "deslop .sh passes clean code" (Invoke-BashGate "$deslop.sh" $cleanDir @("."))

function New-RepoWithCommit([string]$Message) {
    $dir = New-Fixture
    git -C $dir init -q
    git -C $dir -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m $Message
    return $dir
}
$badRepo = New-RepoWithCommit "bad message here"
$goodRepo = New-RepoWithCommit "feat: add greeting"
$hygiene = "skills/git-workflow-and-versioning/scripts/verify_git_hygiene"
Assert-GateFailure "git hygiene .ps1 rejects a non-conventional commit" (Invoke-Gate "$hygiene.ps1" $badRepo) "bad message here"
Assert-GateFailure "git hygiene .sh rejects a non-conventional commit" (Invoke-BashGate "$hygiene.sh" $badRepo) "bad message here"
Assert-GatePass "git hygiene .ps1 accepts a conventional commit" (Invoke-Gate "$hygiene.ps1" $goodRepo)
Assert-GatePass "git hygiene .sh accepts a conventional commit" (Invoke-BashGate "$hygiene.sh" $goodRepo)

$bigLogDir = New-Fixture
[System.IO.File]::WriteAllBytes((Join-Path $bigLogDir "runaway.log"), (New-Object byte[] (2MB)))
$smallLogDir = New-Fixture
Write-FixtureFile (Join-Path $smallLogDir "app.log") "started`n"
$breaker = "skills/runaway-stopper/scripts/check_circuit_breaker"
Assert-GateFailure "circuit breaker .ps1 trips on a 2MB log over a 1MB limit" `
    (Invoke-Gate "$breaker.ps1" $bigLogDir @("-TargetDirectory", $bigLogDir, "-MaxLogSizeMb", "1")) "runaway\.log"
Assert-GateFailure "circuit breaker .sh trips on a 2MB log over a 1MB limit" `
    (Invoke-BashGate "$breaker.sh" $bigLogDir @(".", "1")) "runaway\.log"
Assert-GatePass "circuit breaker .ps1 passes small logs" `
    (Invoke-Gate "$breaker.ps1" $smallLogDir @("-TargetDirectory", $smallLogDir, "-MaxLogSizeMb", "1"))
Assert-GatePass "circuit breaker .sh passes small logs" (Invoke-BashGate "$breaker.sh" $smallLogDir @(".", "1"))

$bigAssetDir = New-Fixture
[System.IO.File]::WriteAllBytes((Join-Path (New-Item -ItemType Directory -Path (Join-Path $bigAssetDir "dist")) "big.js"), (New-Object byte[] (600KB)))
$smallAssetDir = New-Fixture
Write-FixtureFile (Join-Path $smallAssetDir "dist/small.js") "console.log(1);`n"
$perf = "skills/performance-optimization/scripts/verify_performance"
Assert-GateFailure "performance .ps1 rejects a 600KB asset over the 512KB budget" (Invoke-Gate "$perf.ps1" $bigAssetDir) "big\.js"
Assert-GateFailure "performance .sh rejects a 600KB asset over the 512KB budget" (Invoke-BashGate "$perf.sh" $bigAssetDir) "big\.js"
Assert-GatePass "performance .ps1 passes a small asset" (Invoke-Gate "$perf.ps1" $smallAssetDir)
Assert-GatePass "performance .sh passes a small asset" (Invoke-BashGate "$perf.sh" $smallAssetDir)

# Nothing to verify: no specs and nothing listening (port 9 is the discard port, normally closed).
$emptyDir = New-Fixture
$browser = "skills/browser-testing-with-devtools/scripts/verify_browser_suite"
Assert-GateFailure "browser .ps1 fails with no specs and an unreachable URL" `
    (Invoke-Gate "$browser.ps1" $emptyDir @("-Url", "http://127.0.0.1:9")) "nothing could be verified"
Assert-GateFailure "browser .sh fails with no specs and an unreachable URL" `
    (Invoke-BashGate "$browser.sh" $emptyDir @("--url", "http://127.0.0.1:9")) "nothing could be verified"

$leakyRelease = New-Fixture
Write-FixtureFile (Join-Path $leakyRelease "package.json") "{}`n"
Write-FixtureFile (Join-Path $leakyRelease "src/keys.ts") "export const awsKey = `"$awsKey`";`n"
$cleanRelease = New-Fixture
Write-FixtureFile (Join-Path $cleanRelease "package.json") "{}`n"
$release = "suites/founder-suite/ship-release/scripts/verify_release_readiness"
Assert-GateFailure "release .ps1 blocks a project with a leaked key" `
    (Invoke-Gate "$release.ps1" $leakyRelease @("-TargetDirectory", $leakyRelease)) "BLOCKED"
Assert-GateFailure "release .sh blocks a project with a leaked key" `
    (Invoke-BashGate "$release.sh" $leakyRelease @($leakyRelease)) "BLOCKED"
Assert-GatePass "release .ps1 passes a clean project" (Invoke-Gate "$release.ps1" $cleanRelease @("-TargetDirectory", $cleanRelease))
Assert-GatePass "release .sh passes a clean project" (Invoke-BashGate "$release.sh" $cleanRelease @($cleanRelease))

# Copied out on their own, the release scripts cannot find the secret scanner: that must block, not skip.
$lonelyScripts = Join-Path (New-Fixture) "ship-release/scripts"
New-Item -ItemType Directory -Force -Path $lonelyScripts | Out-Null
Copy-Item (Join-Path $repo "$release.ps1"), (Join-Path $repo "$release.sh") $lonelyScripts
Assert-GateFailure "release .ps1 blocks when the secret scanner is missing" `
    (Invoke-Gate (Join-Path $lonelyScripts "verify_release_readiness.ps1") $cleanRelease @("-TargetDirectory", $cleanRelease)) "BLOCKED"
Assert-GateFailure "release .sh blocks when the secret scanner is missing" `
    (Invoke-BashGate (Join-Path $lonelyScripts "verify_release_readiness.sh") $cleanRelease @($cleanRelease)) "BLOCKED"

# --- sync-upstream: pulls clones, copies plain-copy skills, reports the rest -----------------------
$sync = "skills/sync-upstream/scripts/sync-upstream.ps1"

function Assert-That([string]$Name, [bool]$Condition, $Result) {
    if ($Condition) {
        Write-Host "PASS  $Name"
    } else {
        Write-Host "FAIL  $Name"
        if ($Result) { Write-Host ($Result.Output.Trim() -replace '(?m)^', '      ') }
        $script:failures++
    }
}

# A seed repo (where "upstream" commits are made), its bare remote, and a clone under $Root.
function New-UpstreamClone([string]$Base, [string]$Root, [string]$Name, [hashtable]$Files) {
    $seed = Join-Path $Base "$Name-seed"
    git -c init.defaultBranch=main init -q $seed | Out-Null
    foreach ($k in $Files.Keys) { Write-FixtureFile (Join-Path $seed $k) $Files[$k] }
    git -C $seed -c core.autocrlf=false add -A | Out-Null
    git -C $seed commit -q -m "init" | Out-Null
    $bare = Join-Path $Base "$Name.git"
    git clone -q --bare $seed $bare | Out-Null
    git -C $seed remote add origin $bare | Out-Null
    git clone -q $bare (Join-Path $Root $Name) | Out-Null
    return $seed
}

function Push-UpstreamChange([string]$Seed, [hashtable]$Files, [string[]]$Remove = @()) {
    foreach ($k in $Files.Keys) { Write-FixtureFile (Join-Path $Seed $k) $Files[$k] }
    foreach ($r in $Remove) { git -C $Seed rm -q -r $r | Out-Null }
    git -C $Seed -c core.autocrlf=false add -A | Out-Null
    git -C $Seed commit -q -m "upstream change" | Out-Null
    git -C $Seed push -q origin main | Out-Null
}

function Get-Head([string]$Repo) { return (git -C $Repo rev-parse HEAD) }

$savedGitEnv = @{}
foreach ($v in "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL") {
    $savedGitEnv[$v] = [Environment]::GetEnvironmentVariable($v)
    [Environment]::SetEnvironmentVariable($v, $(if ($v -like "*EMAIL") { "test@example.invalid" } else { "test" }))
}
try {
    $base = New-Fixture
    $root = Join-Path $base "upstream-skills"
    New-Item -ItemType Directory -Path $root | Out-Null
    $skillDirA = Join-Path $base "claude-skills"
    $skillDirB = Join-Path $base "gemini-skills"
    $skillDirsArg = $skillDirA + [System.IO.Path]::PathSeparator + $skillDirB

    # A non-ASCII name: git quotes it unless told not to, and a quoted name must still match.
    $cafe = "caf$([char]0xE9).md"
    $alphaSeed = New-UpstreamClone $base $root "alpha" @{
        "skills/skill-a/SKILL.md" = "a v1`n"; "skills/skill-b/SKILL.md" = "b v1`n"; "README.md" = "alpha`n"
        "skills/skill-a/old.md" = "old`n"; "skills/skill-a/$cafe" = "c`n" }
    $betaSeed = New-UpstreamClone $base $root "beta" @{ "docs/guide.md" = "guide v1`n"; "other.txt" = "x`n" }
    $gammaSeed = New-UpstreamClone $base $root "gamma" @{ "g.txt" = "g`n" }
    $deltaSeed = New-UpstreamClone $base $root "delta" @{ "d.txt" = "d`n" }
    $alpha = Join-Path $root "alpha"; $beta = Join-Path $root "beta"
    $gamma = Join-Path $root "gamma"; $delta = Join-Path $root "delta"
    $old = @{ alpha = Get-Head $alpha; beta = Get-Head $beta; gamma = Get-Head $gamma; delta = Get-Head $delta }

    # skill-b is installed and then deleted upstream: it must be reported, never removed.
    foreach ($d in $skillDirA, $skillDirB) { Write-FixtureFile (Join-Path $d "skill-b/SKILL.md") "b v1`n" }

    Push-UpstreamChange $alphaSeed @{ "skills/skill-a/SKILL.md" = "a v2`n"; "skills/skill-a/ref.md" = "ref`n"
        "skills/skill-a/crlf.md" = "x`r`ny`r`n" } @("skills/skill-b")
    Push-UpstreamChange $betaSeed @{ "docs/guide.md" = "guide v2`n"; "other.txt" = "y`n" }
    Push-UpstreamChange $gammaSeed @{ "g.txt" = "g upstream`n" }
    Write-FixtureFile (Join-Path $gamma "local.txt") "local`n"
    git -C $gamma -c core.autocrlf=false add -A | Out-Null
    git -C $gamma commit -q -m "local commit" | Out-Null
    $old.gamma = Get-Head $gamma
    Push-UpstreamChange $deltaSeed @{ "d.txt" = "d upstream`n" }
    Write-FixtureFile (Join-Path $delta "d.txt") "local edit`n"

    # Project copies of skill-a, compared with upstream and never written to. Line endings do not count.
    $proj = Join-Path $base "projects"
    Write-FixtureFile (Join-Path $proj "current/skill-a/SKILL.md") "a v2`r`n"
    Write-FixtureFile (Join-Path $proj "current/skill-a/ref.md") "ref`n"
    Write-FixtureFile (Join-Path $proj "current/skill-a/crlf.md") "x`ny`n"
    Write-FixtureFile (Join-Path $proj "current/skill-a/old.md") "old`n"
    Write-FixtureFile (Join-Path $proj "current/skill-a/$cafe") "c`n"
    Write-FixtureFile (Join-Path $proj "stale/skill-a/SKILL.md") "a v1`n"
    Write-FixtureFile (Join-Path $proj "stale/skill-a/ref.md") "ref`n"
    Write-FixtureFile (Join-Path $proj "stale/skill-a/crlf.md") "x`r`ny`r`n"
    Write-FixtureFile (Join-Path $proj "stale/skill-a/old.md") "old`n"
    Write-FixtureFile (Join-Path $proj "stale/skill-a/$cafe") "c`n"
    Write-FixtureFile (Join-Path $proj "lacking/skill-a/SKILL.md") "a v2`n"
    # File names compare case-sensitively, as on Linux.
    Write-FixtureFile (Join-Path $proj "cased/skill-a/skill.md") "a v2`n"
    Write-FixtureFile (Join-Path $proj "file.txt") "not a folder`n"
    Write-FixtureFile (Join-Path $proj "blocked/delta/d.txt") "d`n"
    # A copy of a whole repo (from the root) that holds only the files it needs.
    Write-FixtureFile (Join-Path $proj "rooted/beta/docs/guide.md") "guide v2`n"
    $projBefore = @(Get-ChildItem $proj -Recurse -File | ForEach-Object { "$($_.FullName) $((Get-FileHash $_.FullName).Hash)" })

    $manifestPath = Join-Path $root "sync-manifest.json"
    $manifest = [ordered]@{ clones = @(
        [ordered]@{ name = "alpha"; kind = "copy"; skills = @("skills/*"); syncedAt = $old.alpha
                    projects = @(
                        [ordered]@{ from = "skills/skill-a"; to = (Join-Path $proj "current/skill-a") }
                        [ordered]@{ from = "skills/skill-a"; to = (Join-Path $proj "stale/skill-a") }
                        [ordered]@{ from = "skills/skill-a"; to = (Join-Path $proj "lacking/skill-a") }
                        [ordered]@{ from = "skills/skill-a"; to = (Join-Path $proj "gone/skill-a") }
                        [ordered]@{ from = "skills/skill-a"; to = (Join-Path $proj "cased/skill-a") }
                        [ordered]@{ from = "skills/skill-a"; to = (Join-Path $proj "file.txt") }) }
        [ordered]@{ name = "beta"; kind = "review"; watch = @("docs"); notes = "rewritten in guardrails"
                    syncedAt = $old.beta; reviewedAt = $old.beta
                    projects = @([ordered]@{ from = ""; to = (Join-Path $proj "rooted/beta") }) }
        [ordered]@{ name = "gamma"; kind = "reference"; syncedAt = $old.gamma }
        [ordered]@{ name = "delta"; kind = "reference"; syncedAt = $old.delta
                    projects = @([ordered]@{ from = ""; to = (Join-Path $proj "blocked/delta") }) }
    ) }
    [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 5))
    $manifestBefore = [System.IO.File]::ReadAllText($manifestPath)
    $syncArgs = @("-Root", $root, "-SkillDirs", $skillDirsArg)

    # Dry run: report everything, change nothing.
    $r = Invoke-Gate $sync $base ($syncArgs + "-DryRun")
    Assert-That "sync dry run exits 0" ($r.ExitCode -eq 0) $r
    Assert-That "sync dry run reports alpha behind" ($r.Output -match "alpha \| copy \| behind 1") $r
    Assert-That "sync dry run reports gamma diverged" ($r.Output -match "gamma \| reference \| blocked: diverged") $r
    Assert-That "sync dry run reports delta dirty" ($r.Output -match "delta \| reference \| blocked: dirty") $r
    Assert-That "sync dry run lists the watched file for review" ($r.Output -match "docs/guide\.md") $r
    Assert-That "sync dry run leaves out unwatched files" ($r.Output -notmatch "other\.txt") $r
    Assert-That "sync dry run reports skill-b removed upstream" ($r.Output -match "removed upstream.*skill-b") $r
    Assert-That "sync dry run moves no HEAD" ((Get-Head $alpha) -eq $old.alpha -and (Get-Head $beta) -eq $old.beta) $r
    Assert-That "sync dry run copies nothing" (-not (Test-Path (Join-Path $skillDirA "skill-a"))) $r
    Assert-That "sync dry run leaves the manifest alone" ([System.IO.File]::ReadAllText($manifestPath) -eq $manifestBefore) $r
    Assert-That "sync dry run writes no report file" (-not (Test-Path (Join-Path $root "sync-reports"))) $r
    # The dry run compares project copies with the fetched upstream, not the unmoved clone.
    Assert-That "sync reports a project copy that matches upstream as current" ($r.Output -match "current[\\/]skill-a: current") $r
    Assert-That "sync ignores line endings when comparing a project copy" ($r.Output -notmatch "current[\\/]skill-a: STALE") $r
    Assert-That "sync lists the differing file of a stale project copy" ($r.Output -match "stale[\\/]skill-a: STALE.*SKILL\.md") $r
    Assert-That "sync lists a file upstream added that a project copy lacks" ($r.Output -match "lacking[\\/]skill-a: STALE.*missing:.*ref\.md") $r
    Assert-That "sync lists a file a skill-folder copy never had" ($r.Output -match "lacking[\\/]skill-a: STALE.*missing:.*old\.md") $r
    Assert-That "sync matches a non-ASCII file name" ($r.Output -notmatch "(current|stale)[\\/]skill-a: STALE.*caf") $r
    Assert-That "sync compares file names case-sensitively" ($r.Output -match "cased[\\/]skill-a: STALE.*not upstream: skill\.md") $r
    Assert-That "sync reports a project path that is a file" ($r.Output -match "file\.txt: not a folder") $r
    Assert-That "sync lists a blocked clone's project copies as not checked" ($r.Output -match "blocked[\\/]delta: not checked") $r
    Assert-That "sync puts a missing project copy under Needs attention" ($r.Output -match "(?s)## Needs attention.*gone[\\/]skill-a") $r
    Assert-That "sync reports a project copy that is not found" ($r.Output -match "gone[\\/]skill-a: not found") $r
    Assert-That "sync compares a whole-repo copy only on the files it holds" ($r.Output -match "rooted[\\/]beta: current") $r

    # Real run, with paths relative to the working directory: copies must still verify.
    $r = Invoke-Gate $sync $base @("-Root", "upstream-skills",
        "-SkillDirs", ("claude-skills" + [System.IO.Path]::PathSeparator + "gemini-skills"))
    Assert-That "sync run exits 0" ($r.ExitCode -eq 0) $r
    Assert-That "sync run fast-forwards a clone that is behind" ((Get-Head $alpha) -eq (Get-Head $alphaSeed)) $r
    Assert-That "sync run fast-forwards the review clone" ((Get-Head $beta) -eq (Get-Head $betaSeed)) $r
    Assert-That "sync run leaves the diverged clone alone" ((Get-Head $gamma) -eq $old.gamma) $r
    Assert-That "sync run leaves the dirty clone alone" ((Get-Head $delta) -eq $old.delta -and
        [System.IO.File]::ReadAllText((Join-Path $delta "d.txt")) -eq "local edit`n") $r
    $srcHash = (Get-FileHash (Join-Path $alpha "skills/skill-a/SKILL.md")).Hash
    $copiedOk = $true
    foreach ($d in $skillDirA, $skillDirB) {
        $f = Join-Path $d "skill-a/SKILL.md"
        if (-not (Test-Path $f) -or (Get-FileHash $f).Hash -ne $srcHash -or -not (Test-Path (Join-Path $d "skill-a/ref.md"))) { $copiedOk = $false }
    }
    Assert-That "sync run copies the skill into both skill dirs with matching hashes" $copiedOk $r
    Assert-That "sync run keeps a skill deleted upstream" ((Test-Path (Join-Path $skillDirA "skill-b/SKILL.md")) -and
        (Test-Path (Join-Path $skillDirB "skill-b/SKILL.md"))) $r
    $m = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
    $byName = @{}; foreach ($c in $m.clones) { $byName[$c.name] = $c }
    Assert-That "sync run records the new syncedAt" ($byName["alpha"].syncedAt -eq (Get-Head $alpha)) $r
    Assert-That "sync run does not advance reviewedAt" ($byName["beta"].reviewedAt -eq $old.beta) $r
    Assert-That "sync run keeps syncedAt of a blocked clone" ($byName["gamma"].syncedAt -eq $old.gamma) $r
    Assert-That "sync run writes a report file" (@(Get-ChildItem (Join-Path $root "sync-reports") -Filter *.md -ErrorAction SilentlyContinue).Count -eq 1) $r
    Assert-That "sync run still reports the stale project copy" ($r.Output -match "stale[\\/]skill-a: STALE") $r
    $projAfter = @(Get-ChildItem $proj -Recurse -File | ForEach-Object { "$($_.FullName) $((Get-FileHash $_.FullName).Hash)" })
    Assert-That "sync run never writes to a project copy" (@(Compare-Object $projBefore $projAfter).Count -eq 0) $r

    $r = Invoke-Gate $sync $base @("-Root", $root, "-MarkReviewed", "beta")
    $m = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
    $betaEntry = @($m.clones | Where-Object { $_.name -eq "beta" })[0]
    Assert-That "sync -MarkReviewed advances reviewedAt to HEAD" ($r.ExitCode -eq 0 -and $betaEntry.reviewedAt -eq (Get-Head $beta)) $r

    $badRoot = New-Fixture
    [System.IO.File]::WriteAllText((Join-Path $badRoot "sync-manifest.json"), '{ "clones": [ { "name": "x", "kind": "bogus" } ] }')
    Assert-GateFailure "sync rejects an unknown kind" (Invoke-Gate $sync $badRoot @("-Root", $badRoot, "-DryRun")) "unknown kind 'bogus'"
    [System.IO.File]::WriteAllText((Join-Path $badRoot "sync-manifest.json"), '{ "clones": [ { "name": "nope", "kind": "reference", "syncedAt": "" } ] }')
    Assert-GateFailure "sync fails on a missing clone folder" (Invoke-Gate $sync $badRoot @("-Root", $badRoot, "-DryRun")) "nope.*not found"
    foreach ($case in @(
            @("copy without skills", '{ "name": "x", "kind": "copy", "syncedAt": "" }', "needs a 'skills' list"),
            @("review without reviewedAt", '{ "name": "x", "kind": "review", "syncedAt": "" }', "needs 'reviewedAt'"),
            @("reference entry without syncedAt", '{ "name": "x", "kind": "reference" }', "needs 'syncedAt'"),
            @("project copy with a null from", '{ "name": "x", "kind": "reference", "syncedAt": "", "projects": [ { "from": null, "to": "t" } ] }', "needs 'from' and 'to'"),
            @("project copy with a trailing slash in from", '{ "name": "x", "kind": "reference", "syncedAt": "", "projects": [ { "from": "s/", "to": "t" } ] }', "repo-relative folder"),
            @("project copy without a destination", '{ "name": "x", "kind": "reference", "syncedAt": "", "projects": [ { "from": "s" } ] }', "needs 'from' and 'to'"))) {
        [System.IO.File]::WriteAllText((Join-Path $badRoot "sync-manifest.json"), "{ `"clones`": [ $($case[1]) ] }")
        Assert-GateFailure "sync rejects a $($case[0])" (Invoke-Gate $sync $badRoot @("-Root", $badRoot, "-DryRun")) $case[2]
    }
    Assert-GateFailure "sync refuses -MarkReviewed with -DryRun" `
        (Invoke-Gate $sync $base @("-Root", $root, "-MarkReviewed", "beta", "-DryRun")) "cannot be combined"

    # A clone whose remote is gone must fail the run, not pass it.
    $lostBase = New-Fixture
    $lostRoot = Join-Path $lostBase "upstream-skills"
    New-Item -ItemType Directory -Path $lostRoot | Out-Null
    $null = New-UpstreamClone $lostBase $lostRoot "lost" @{ "skills/s/SKILL.md" = "s`n" }
    $lost = Join-Path $lostRoot "lost"
    git -C $lost remote set-url origin (Join-Path $lostBase "no-such-remote.git") | Out-Null
    $lostManifest = Join-Path $lostRoot "sync-manifest.json"
    [System.IO.File]::WriteAllText($lostManifest, (@{ clones = @(@{ name = "lost"; kind = "reference"; syncedAt = (Get-Head $lost) }) } | ConvertTo-Json -Depth 5))
    Assert-GateFailure "sync fails when a fetch fails" (Invoke-Gate $sync $lostBase @("-Root", $lostRoot, "-DryRun")) "fetch failed"

    # A named skill folder missing upstream fails the run and keeps syncedAt.
    git -C $lost remote set-url origin (Join-Path $lostBase "lost.git") | Out-Null
    $lostHead = Get-Head $lost
    [System.IO.File]::WriteAllText($lostManifest, (@{ clones = @(@{ name = "lost"; kind = "copy"; skills = @("skills/s", "skills/gone"); syncedAt = "" }) } | ConvertTo-Json -Depth 5))
    $r = Invoke-Gate $sync $lostBase @("-Root", $lostRoot, "-SkillDirs", (Join-Path $lostBase "skills-out"))
    Assert-GateFailure "sync fails when a named skill folder is missing upstream" $r "skills/gone.*no such folder"
    $lostEntry = @(([System.IO.File]::ReadAllText($lostManifest) | ConvertFrom-Json).clones)[0]
    Assert-That "sync keeps syncedAt when a named skill folder is missing" ($lostEntry.syncedAt -ne $lostHead) $r

    # A project copy whose upstream folder does not exist is a manifest error: the run fails.
    New-Item -ItemType Directory -Force -Path (Join-Path $lostBase "copy") | Out-Null
    [System.IO.File]::WriteAllText($lostManifest, (@{ clones = @(@{ name = "lost"; kind = "reference"; syncedAt = ""
        projects = @(@{ from = "skills/none"; to = (Join-Path $lostBase "copy") }) }) } | ConvertTo-Json -Depth 5))
    Assert-GateFailure "sync fails when a project copy's upstream folder is missing" (Invoke-Gate $sync $lostBase @("-Root", $lostRoot, "-DryRun")) "upstream has no folder 'skills/none'"

    # localSkills and mirrors: dry run reports drift without writing; apply copies and verifies hashes.
    $localBase = New-Fixture
    $localRoot = Join-Path $localBase "upstream-skills"
    New-Item -ItemType Directory -Path $localRoot | Out-Null
    $null = New-UpstreamClone $localBase $localRoot "solo" @{ "README.md" = "solo`n" }
    $vaultSkill = Join-Path $localBase "vault/skills/my-skill"
    Write-FixtureFile (Join-Path $vaultSkill "SKILL.md") "v2`n"
    $localDirA = Join-Path $localBase "claude-skills"
    $localDirB = Join-Path $localBase "gemini-skills"
    $localDirsArg = $localDirA + [System.IO.Path]::PathSeparator + $localDirB
    Write-FixtureFile (Join-Path $localDirA "my-skill/SKILL.md") "v1`n"
    $mirrorSrc = Join-Path $localBase "home/CLAUDE.md"
    $mirrorDst = Join-Path $localRoot "global-CLAUDE.md"
    Write-FixtureFile $mirrorSrc "global v2`n"
    Write-FixtureFile $mirrorDst "global v1`n"
    $localManifest = Join-Path $localRoot "sync-manifest.json"
    [System.IO.File]::WriteAllText($localManifest, ([ordered]@{
        clones = @([ordered]@{ name = "solo"; kind = "reference"; syncedAt = (Get-Head (Join-Path $localRoot "solo")) })
        localSkills = @($vaultSkill)
        mirrors = @([ordered]@{ from = $mirrorSrc; to = $mirrorDst })
    } | ConvertTo-Json -Depth 5))

    $r = Invoke-Gate $sync $localBase @("-Root", $localRoot, "-SkillDirs", $localDirsArg, "-DryRun")
    Assert-That "sync dry run exits 0 with local drift" ($r.ExitCode -eq 0) $r
    Assert-That "sync dry run reports localSkills drift" ($r.Output -match "my-skill: DRIFT") $r
    Assert-That "sync dry run reports mirror drift" ($r.Output -match "global-CLAUDE\.md: DRIFT \(hash differs") $r
    Assert-That "sync dry run leaves localSkills and mirrors untouched" (
        [System.IO.File]::ReadAllText((Join-Path $localDirA "my-skill/SKILL.md")) -eq "v1`n" -and
        -not (Test-Path (Join-Path $localDirB "my-skill/SKILL.md")) -and
        [System.IO.File]::ReadAllText($mirrorDst) -eq "global v1`n") $r

    $r = Invoke-Gate $sync $localBase @("-Root", $localRoot, "-SkillDirs", $localDirsArg)
    Assert-That "sync run exits 0 after copying local mirrors" ($r.ExitCode -eq 0) $r
    Assert-That "sync run copies localSkills to both dirs with matching hash" (
        (Get-FileHash (Join-Path $localDirA "my-skill/SKILL.md")).Hash -eq (Get-FileHash (Join-Path $vaultSkill "SKILL.md")).Hash -and
        (Get-FileHash (Join-Path $localDirB "my-skill/SKILL.md")).Hash -eq (Get-FileHash (Join-Path $vaultSkill "SKILL.md")).Hash) $r
    Assert-That "sync run copies mirror file with matching hash" (
        (Get-FileHash $mirrorDst).Hash -eq (Get-FileHash $mirrorSrc).Hash) $r

    [System.IO.File]::WriteAllText($localManifest, ([ordered]@{
        clones = @([ordered]@{ name = "solo"; kind = "reference"; syncedAt = (Get-Head (Join-Path $localRoot "solo")) })
        localSkills = @((Join-Path $localBase "missing-skill"))
    } | ConvertTo-Json -Depth 5))
    Assert-GateFailure "sync fails when a localSkills folder is missing" `
        (Invoke-Gate $sync $localBase @("-Root", $localRoot, "-SkillDirs", $localDirsArg, "-DryRun")) "missing-skill: not found"

    [System.IO.File]::WriteAllText($localManifest, '{ "clones": [ { "name": "solo", "kind": "reference", "syncedAt": "" } ], "mirrors": [ { "from": "a" } ] }')
    Assert-GateFailure "sync rejects a mirror entry without to" `
        (Invoke-Gate $sync $localBase @("-Root", $localRoot, "-DryRun")) "needs non-empty 'from' and 'to'"
} finally {
    foreach ($v in $savedGitEnv.Keys) { [Environment]::SetEnvironmentVariable($v, $savedGitEnv[$v]) }
}

foreach ($f in $fixtures) { Remove-Item -LiteralPath $f -Recurse -Force -ErrorAction SilentlyContinue }

if ($failures -gt 0) {
    Write-Host "$failures test(s) failed."
    exit 1
}
Write-Host "All tests passed."
exit 0
