# Runs the full validation gates strictly one after another. See AGENTS.md.
#
#   pwsh -NoProfile -File tools/gate.ps1 -Task build202
#
# Logs and temporary files go to <TempRoot>\<Task>\. The first step that fails
# or times out stops everything. Do not edit any file while it runs.
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$Task,
    [ValidateRange(1, 9)]
    [int]$Rounds = 2,
    [string]$TempRoot = 'D:\dev-cache\tmp',
    [string]$GradleUserHome = 'D:\dev-cache\gradle'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path $TempRoot $Task
New-Item -ItemType Directory -Force -Path $work > $null

$env:TEMP = $env:TMP = $env:TMPDIR = $work
$env:GRADLE_USER_HOME = $GradleUserHome
$env:JAVA_TOOL_OPTIONS = "-Djava.io.tmpdir=$work -Djdk.net.unixdomain.tmpdir=$work " +
    "-XX:ErrorFile=$($work.Replace('\', '/'))/hs_err_%p.log"

# The limits find hangs; they are not performance targets.
$steps = @(
    @{ Name = 'extension'; Dir = 'extension'; Limit = 600; Command = 'npm test' }
    @{ Name = 'qr'; Dir = '.'; Limit = 600; Command = 'node --test tools/xhs_qr_login.test.cjs' }
    @{ Name = 'candidate'; Dir = 'extension'; Limit = 600; Command = 'npm run build:candidate' }
    @{ Name = 'extbuild'; Dir = 'extension'; Limit = 600; Command = 'npm run build' }
    @{ Name = 'analyze'; Dir = 'app'; Limit = 600; Command = 'flutter analyze --no-pub --no-fatal-infos --no-fatal-warnings' }
    # 1800 s: decided by James on 2026-12-29, other work often runs meanwhile.
    @{ Name = 'flutter'; Dir = 'app'; Limit = 1800; Command = 'flutter test --no-pub --file-reporter "json:{out}/flutter.json"' }
    @{ Name = 'android'; Dir = 'app/android'; Limit = 600; Command = '.\gradlew.bat :app:testDebugUnitTest --rerun' }
    @{ Name = 'apk'; Dir = 'app'; Limit = 600; Command = 'flutter build apk --debug --no-pub' }
)

# Killing the tree misses a process whose parent has already ended. Only what
# this step started and what works in this task's directory counts.
function Stop-Leftover([datetime]$since) {
    $marks = $work, $work.Replace('\', '/')
    $left = @(Get-CimInstance Win32_Process | Where-Object {
        $line = $_.CommandLine
        $_.ProcessId -ne $PID -and $_.CreationDate -ge $since -and $line -and
            @($marks | Where-Object { $line.Contains($_, 'OrdinalIgnoreCase') }).Count
    })
    foreach ($item in $left) {
        Stop-Process -Id $item.ProcessId -Force -ErrorAction SilentlyContinue
        "leftover stopped name=$($item.Name) pid=$($item.ProcessId)"
    }
}

# An idle Gradle daemon keeps up to several GB for hours, which slows down the
# Flutter tests. This ends every daemon of this Gradle version and home.
function Stop-GradleDaemon([string]$log) {
    $info = [Diagnostics.ProcessStartInfo]::new($env:ComSpec)
    $info.Arguments = "/d /s /c `".\gradlew.bat --stop >> `"$log`" 2>&1 < nul`""
    $info.WorkingDirectory = Join-Path $repo 'app/android'
    $info.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($info)
    if ($process.WaitForExit(60000)) { return "exit=$($process.ExitCode)" }
    $process.Kill($true)
    'TIMEOUT'
}

function Get-FreeMemory {
    $free = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB
    $free.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
}

# Changes when a tracked or a new file does.
function Get-Fingerprint {
    $lines = @(git -C $repo rev-parse HEAD) + @(git -C $repo diff HEAD --binary)
    if ($LASTEXITCODE -ne 0) { throw 'git diff failed' }
    foreach ($file in @(git -C $repo -c core.quotePath=false ls-files -o --exclude-standard | Sort-Object)) {
        $lines += "$file $((Get-FileHash -LiteralPath (Join-Path $repo $file)).Hash)"
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($lines -join "`n")
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).Substring(0, 16).ToLower()
}

$start = Get-Fingerprint
foreach ($round in 1..$Rounds) {
    $out = Join-Path $work "gate$round"
    New-Item -ItemType Directory -Force -Path $out > $null
    $summary = Join-Path $out 'summary.txt'
    Set-Content -LiteralPath $summary -Value "round=$round fingerprint=$start"
    function Write-Summary([string]$text) {
        Add-Content -LiteralPath $summary -Value $text
        Write-Host $text
    }
    Write-Host "round=$round fingerprint=$start"
    Write-Summary "free_memory_gb at=start value=$(Get-FreeMemory)"
    foreach ($step in $steps) {
        $command = $step.Command.Replace('{out}', $out.Replace('\', '/'))
        $log = Join-Path $out "$($step.Name).log"
        $since = Get-Date
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $info = [Diagnostics.ProcessStartInfo]::new($env:ComSpec)
        $info.Arguments = "/d /s /c `"$command > `"$log`" 2>&1 < nul`""
        $info.WorkingDirectory = Join-Path $repo $step.Dir
        $info.UseShellExecute = $false
        $process = [Diagnostics.Process]::Start($info)
        if ($process.WaitForExit($step.Limit * 1000)) {
            $result = "exit=$($process.ExitCode)"
        } else {
            $process.Kill($true)
            Start-Sleep -Seconds 1
            Stop-Leftover $since | ForEach-Object { Write-Summary $_ }
            $result = 'TIMEOUT'
        }
        Write-Summary "$($step.Name) $result sec=$([int]$watch.Elapsed.TotalSeconds) limit=$($step.Limit)"
        if ($step.Name -eq 'flutter') {
            # Each one is an open that never finished: find out why.
            $warnings = @(Select-String -LiteralPath $log -Pattern 'delete_database_timeout file=.*' |
                ForEach-Object { $_.Matches[0].Value })
            Write-Summary "delete_database_timeouts=$($warnings.Count)"
            $warnings | ForEach-Object { Write-Summary "  $_" }
        }
        # The next round starts with tests that need the memory.
        if ($step.Name -in 'android', 'apk') {
            $stopped = Stop-GradleDaemon (Join-Path $out 'gradle_stop.log')
            Write-Summary "gradle_stop after=$($step.Name) $stopped"
        }
        if ($result -ne 'exit=0') {
            Write-Summary "free_memory_gb at=end value=$(Get-FreeMemory)"
            Write-Summary "STOPPED, see $log"
            exit 1
        }
    }
    Write-Summary "free_memory_gb at=end value=$(Get-FreeMemory)"
    if ((Get-Fingerprint) -ne $start) {
        Write-Summary 'STOPPED, files changed during the gates'
        exit 1
    }
    Write-Summary 'ALL_OK'
}
