param(
    [string]$Remote = "origin",
    [string]$RemoteBranch = "trae-sync",
    [int]$MaxRetries = 3,
    [int]$RetryDelaySeconds = 5,
    [switch]$DryRun,
    [string]$LogPath = ".git/sequential-push.log"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "$ts [$Level] $Message"
    $parent = Split-Path -Parent -Path $LogPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path $parent)) { New-Item -Path $parent -ItemType Directory -Force | Out-Null }
    $line | Out-File -FilePath $LogPath -Append -Encoding utf8
    Write-Host $line
}

function Run-Git {
    param([string[]]$Args)
    $output = & git @Args 2>&1
    $code = $LASTEXITCODE
    @{ Code = $code; Output = $output -join "`n" }
}

function Ensure-Remote {
    param([string]$RemoteName)
    $res = Run-Git @("remote","get-url",$RemoteName)
    if ($res.Code -ne 0) { throw "Remote '$RemoteName' is not configured. $($res.Output)" }
    Write-Log "Remote '$RemoteName' -> $(($res.Output).Trim())"
}

function Get-StatusLines {
    $res = Run-Git @("status","--porcelain")
    if ($res.Code -ne 0) { throw "Failed to get Git status. $($res.Output)" }
    $lines = @()
    foreach ($l in ($res.Output -split "`n")) {
        $t = $l.Trim()
        if ($t.Length -gt 0) { $lines += $t }
    }
    $lines
}

function Parse-StatusLine {
    param([string]$Line)
    if ($Line.Length -lt 3) { return $null }
    $status = $Line.Substring(0,2)
    $rest = $Line.Substring(3)
    if ($rest -match "(.+)\s+->\s+(.+)") {
        @{ Type = "Rename"; Old = $Matches[1]; New = $Matches[2]; Raw = $Line; Status = $status.Trim() }
    } else {
        $type = switch -Regex ($status) {
            "^\?\?" { "Add" }
            "^[AM]\s" { "Update" }
            "^\sM"    { "Update" }
            "^\sD"    { "Delete" }
            "^D\s"    { "Delete" }
            default   { "Update" }
        }
        @{ Type = $type; Path = $rest; Raw = $Line; Status = $status.Trim() }
    }
}

function Commit-And-Push {
    param([string]$Message)
    if ($DryRun) {
        Write-Log "DRY RUN commit: $Message"
        return @{ Commit = $null; Pushed = $false }
    }
    $cres = Run-Git @("commit","-m",$Message)
    if ($cres.Code -ne 0) { throw "Commit failed. $($cres.Output)" }
    $hres = Run-Git @("rev-parse","--short","HEAD")
    if ($hres.Code -ne 0) { throw "Failed to read HEAD. $($hres.Output)" }
    $sha = ($hres.Output).Trim()
    Write-Log "Created commit $sha $Message"
    $pushed = $false
    for ($i=1; $i -le $MaxRetries; $i++) {
        $pres = Run-Git @("push",$Remote,"HEAD:$RemoteBranch")
        if ($pres.Code -eq 0) {
            Write-Log "Push succeeded on attempt $i for $sha"
            $pushed = $true
            break
        } else {
            Write-Log "Push attempt $i failed for $($sha): $($pres.Output)" "WARN"
            Start-Sleep -Seconds $RetryDelaySeconds
        }
    }
    if (-not $pushed) { throw "Push failed after $MaxRetries attempts." }
    $lres = Run-Git @("ls-remote","--heads",$Remote,$RemoteBranch)
    if ($lres.Code -ne 0) { throw "Failed to verify remote ref. $($lres.Output)" }
    $remoteSha = ($lres.Output -split "\s+")[0]
    $lfull = Run-Git @("rev-parse","HEAD")
    if ($lfull.Code -ne 0) { throw "Failed to read local full HEAD. $($lfull.Output)" }
    $localSha = ($lfull.Output).Trim()
    if (-not ($remoteSha -and $localSha -and $remoteSha.StartsWith($sha))) {
        Write-Log "Warning: remote $Remote/$RemoteBranch sha '$remoteSha' does not appear to match local '$localSha'" "WARN"
    } else {
        Write-Log "Verified remote updated to $remoteSha"
    }
    @{ Commit = $sha; Pushed = $true }
}

function Stage-Path {
    param([string]$Path, [string]$Action)
    if ($DryRun) {
        Write-Log "DRY RUN stage $Action $Path"
        return
    }
    if ($Action -eq "Delete") {
        $rm = Run-Git @("rm","--",$Path)
        if ($rm.Code -ne 0) { throw "Failed to stage deletion '$Path'. $($rm.Output)" }
    } else {
        $add = Run-Git @("add","--",$Path)
        if ($add.Code -ne 0) { throw "Failed to stage '$Path'. $($add.Output)" }
    }
}

function Stage-Rename {
    param([string]$Old, [string]$New)
    if ($DryRun) {
        Write-Log "DRY RUN stage rename $Old -> $New"
        return
    }
    $a1 = Run-Git @("add","--",$Old)
    if ($a1.Code -ne 0) { throw "Failed to stage old path '$Old'. $($a1.Output)" }
    $a2 = Run-Git @("add","--",$New)
    if ($a2.Code -ne 0) { throw "Failed to stage new path '$New'. $($a2.Output)" }
}

try {
    Write-Log "Starting sequential push. Remote=$Remote Branch=$RemoteBranch DryRun=$($DryRun.IsPresent)"
    Ensure-Remote -RemoteName $Remote
    $processed = 0
    while ($true) {
        $lines = Get-StatusLines
        if ($lines.Count -eq 0) { break }
        $line = $lines[0]
        $parsed = Parse-StatusLine -Line $line
        if ($null -eq $parsed) {
            Write-Log "Skipping unrecognized status line: $line" "WARN"
            if (-not $DryRun) { Start-Sleep -Milliseconds 200 }
            continue
        }
        if ($parsed.Type -eq "Rename") {
            Write-Log "Processing rename: $($parsed.Old) -> $($parsed.New)"
            try {
                Stage-Rename -Old $parsed.Old -New $parsed.New
                $msg = "Rename $($parsed.Old) to $($parsed.New)"
                $res = Commit-And-Push -Message $msg
                $processed++
            } catch {
                Write-Log "Failed rename '$($parsed.Old)' -> '$($parsed.New)': $($_.Exception.Message)" "ERROR"
            }
        } elseif ($parsed.Type -eq "Delete") {
            Write-Log "Processing deletion: $($parsed.Path)"
            try {
                Stage-Path -Path $parsed.Path -Action "Delete"
                $msg = "Delete $($parsed.Path)"
                $res = Commit-And-Push -Message $msg
                $processed++
            } catch {
                Write-Log "Failed deletion '$($parsed.Path)': $($_.Exception.Message)" "ERROR"
            }
        } elseif ($parsed.Type -eq "Add") {
            Write-Log "Processing addition: $($parsed.Path)"
            try {
                Stage-Path -Path $parsed.Path -Action "Add"
                $msg = "Add $($parsed.Path)"
                $res = Commit-And-Push -Message $msg
                $processed++
            } catch {
                Write-Log "Failed addition '$($parsed.Path)': $($_.Exception.Message)" "ERROR"
            }
        } else {
            Write-Log "Processing update: $($parsed.Path)"
            try {
                Stage-Path -Path $parsed.Path -Action "Update"
                $msg = "Update $($parsed.Path)"
                $res = Commit-And-Push -Message $msg
                $processed++
            } catch {
                Write-Log "Failed update '$($parsed.Path)': $($_.Exception.Message)" "ERROR"
            }
        }
        if (-not $DryRun) { Start-Sleep -Milliseconds 200 }
    }
    Write-Log "Sequential push completed. Processed=$processed"
    exit 0
} catch {
    Write-Log "Fatal error: $($_.Exception.Message)" "ERROR"
    exit 1
}
