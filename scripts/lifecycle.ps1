param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('start', 'stop', 'status', 'doctor', 'destroy')]
    [string]$Action
)

$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
$EnvFile = Join-Path $Repo '.env'
$Runtime = Join-Path $Repo '.runtime'
$NgrokPidFile = Join-Path $Runtime 'ngrok.pid'
$NgrokLog = Join-Path $Runtime 'ngrok.log'
$NgrokErrorLog = Join-Path $Runtime 'ngrok.error.log'
$GitlabCompose = Join-Path $Repo 'compose.yml'
$RunnerCompose = Join-Path $Repo 'runner.compose.yml'
$Volumes = @('gitlab-lab-config', 'gitlab-lab-logs', 'gitlab-lab-data', 'gitlab-runner-config')

function Write-Info([string]$Message) { Write-Host "[INFO] $Message" -ForegroundColor Cyan }
function Write-Okay([string]$Message) { Write-Host "[ OK ] $Message" -ForegroundColor Green }
function Write-Warn([string]$Message) { Write-Host "[WARN] $Message" -ForegroundColor Yellow }
function Write-Fail([string]$Message) { Write-Host "[FAIL] $Message" -ForegroundColor Red }

function Test-Executable([string]$Name) {
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Read-EnvFile {
    if (-not (Test-Path -LiteralPath $EnvFile)) { throw "Missing .env. Copy .env.example to .env first." }
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $EnvFile) {
        if ($line -match '^\s*#' -or $line -match '^\s*$') { continue }
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\s*$') {
            $values[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
        }
    }
    foreach ($key in @('GITLAB_EXTERNAL_URL', 'GITLAB_IMAGE', 'RUNNER_IMAGE')) {
        if (-not $values.ContainsKey($key) -or [string]::IsNullOrWhiteSpace($values[$key])) { throw "Missing required .env value: $key" }
    }
    return $values
}

function Invoke-Compose([string]$ComposeFile, [string[]]$Arguments) {
    & docker compose --env-file $EnvFile -f $ComposeFile @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Docker Compose failed for $(Split-Path -Leaf $ComposeFile)." }
}

function Get-NgrokPid {
    if (-not (Test-Path -LiteralPath $NgrokPidFile)) { return $null }
    $text = (Get-Content -LiteralPath $NgrokPidFile -Raw).Trim()
    $ngrokPid = 0
    if ([int]::TryParse($text, [ref]$ngrokPid)) { return $ngrokPid }
    return $null
}

function Stop-ManagedNgrok {
    $ngrokPid = Get-NgrokPid
    if ($null -eq $ngrokPid) { return }
    try {
        $process = Get-Process -Id $ngrokPid -ErrorAction Stop
        if ($process.ProcessName -notin @('ngrok', 'ngrok.exe')) { Write-Warn "PID $ngrokPid is not an ngrok process. Leaving it untouched."; return }
        Stop-Process -Id $ngrokPid -ErrorAction Stop
        Write-Okay "Stopped managed ngrok process $ngrokPid."
    } catch [System.ArgumentException] {
        Write-Info "Managed ngrok process is already stopped."
    } catch {
        Write-Warn "Could not stop managed ngrok process ${ngrokPid}: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $NgrokPidFile -Force -ErrorAction SilentlyContinue
    }
}

function Get-NgrokTunnels {
    try { return (Invoke-RestMethod -Uri 'http://127.0.0.1:4040/api/tunnels' -TimeoutSec 3).tunnels }
    catch { return @() }
}

function Start-ManagedNgrok([string]$PublicUrl) {
    $existingPid = Get-NgrokPid
    if ($null -ne $existingPid) {
        try {
            $existing = Get-Process -Id $existingPid -ErrorAction Stop
            if ($existing.ProcessName -in @('ngrok', 'ngrok.exe')) { Write-Info "Managed ngrok is already running with PID $existingPid."; return }
        } catch { }
        Remove-Item -LiteralPath $NgrokPidFile -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Path $Runtime -Force | Out-Null
    $process = Start-Process -FilePath 'ngrok' -ArgumentList @('http', '80', '--url', $PublicUrl) -WorkingDirectory $Repo -RedirectStandardOutput $NgrokLog -RedirectStandardError $NgrokErrorLog -WindowStyle Hidden -PassThru
    Set-Content -LiteralPath $NgrokPidFile -Value $process.Id -NoNewline
    Write-Info "Started ngrok with PID $($process.Id)."
}

function Wait-ForNgrok([string]$ExpectedUrl) {
    for ($i = 0; $i -lt 30; $i++) {
        $tunnels = @(Get-NgrokTunnels)
        $https = $tunnels | Where-Object { $_.public_url -like 'https://*' } | Select-Object -First 1
        if ($null -ne $https) {
            if ($https.public_url.TrimEnd('/') -ne $ExpectedUrl.TrimEnd('/')) { throw "ngrok is forwarding to $($https.public_url), expected $ExpectedUrl." }
            Write-Okay "ngrok forwarding is active at $($https.public_url)."
            return
        }
        Start-Sleep -Seconds 2
    }
    throw "ngrok did not expose an HTTPS tunnel within 60 seconds. See $NgrokLog."
}

function Test-GitlabPort {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync('127.0.0.1', 80)
        if (-not $task.Wait(3000)) { return $false }
        return $client.Connected
    } catch { return $false } finally { $client.Dispose() }
}

function Wait-ForGitlab {
    for ($i = 0; $i -lt 450; $i++) {
        if (Test-GitlabPort) { Write-Okay 'GitLab local port 80 is accepting connections.'; return }
        if ($i -gt 0 -and $i % 30 -eq 0) { Write-Info "GitLab is still initializing ($([int]($i * 2 / 60)) minutes elapsed)." }
        Start-Sleep -Seconds 2
    }
    throw 'GitLab did not respond locally within 900 seconds (15 minutes). Check docker logs gitlab-lab if it remains unavailable.'
}

function Sync-RunnerUrl([string]$PublicUrl) {
    $runnerLine = (& docker exec gitlab-runner sh -lc "grep -m1 '^[[:space:]]*url[[:space:]]*=' /etc/gitlab-runner/config.toml" 2>$null)
    if ([string]::IsNullOrWhiteSpace(($runnerLine -join ''))) { Write-Info 'Runner config.toml is not present yet. URL sync will occur after registration.'; return }
    $currentUrl = $null
    if (($runnerLine -join ' ') -match '=\s*"([^"]+)"') { $currentUrl = $Matches[1] }
    if ($currentUrl -eq $PublicUrl) { Write-Okay 'Runner URL already matches GitLab URL.'; return }
    $updateScript = @'
if [ -f /etc/gitlab-runner/config.toml ]; then
  sed -i -E "s#^[[:space:]]*url[[:space:]]*=.*#url = \"${NEW_RUNNER_URL}\"#" /etc/gitlab-runner/config.toml
else
  exit 3
fi
'@
    $encodedScript = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($updateScript))
    & docker exec -e "NEW_RUNNER_URL=$PublicUrl" gitlab-runner sh -lc "echo $encodedScript | base64 -d | sh"
    if ($LASTEXITCODE -ne 0) { throw 'Could not update the Runner URL in config.toml.' }
    & docker restart gitlab-runner | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Runner URL changed, but the Runner could not be restarted.' }
    Write-Okay "Runner URL updated to $PublicUrl and Runner restarted."
}

function Show-Status([hashtable]$Values) {
    Write-Host "`nGitLab URL: $($Values.GITLAB_EXTERNAL_URL)"
    try { & docker ps --format '{{.Names}}' *> $null; $dockerReady = ($LASTEXITCODE -eq 0) } catch { $dockerReady = $false }
    if ($dockerReady) {
        Write-Host '--- Docker containers ---'
        & docker ps -a --filter 'name=^gitlab-lab$' --filter 'name=^gitlab-runner$' --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
        Write-Host '--- Volumes ---'
        foreach ($volume in $Volumes) { & docker volume inspect $volume *> $null; if ($LASTEXITCODE -eq 0) { Write-Host "[present] $volume" } else { Write-Host "[missing] $volume" } }
    } else {
        Write-Warn 'Docker Engine is unavailable. Container and volume checks were skipped.'
    }
    $ngrokPid = Get-NgrokPid
    if ($null -ne $ngrokPid) { Write-Host "ngrok PID: $ngrokPid" } else { Write-Host 'ngrok PID: not managed by this repository' }
    $tunnels = @(Get-NgrokTunnels)
    $https = $tunnels | Where-Object { $_.public_url -like 'https://*' } | Select-Object -First 1
    if ($null -ne $https) { Write-Host "ngrok HTTPS: $($https.public_url)" } else { Write-Host 'ngrok HTTPS: unavailable' }
    if (Test-GitlabPort) { Write-Host 'GitLab local port 80: accepting connections' } else { Write-Host 'GitLab local port 80: unavailable' }
    if ($dockerReady) {
        & docker inspect gitlab-runner *> $null
        if ($LASTEXITCODE -eq 0) {
            & docker exec gitlab-runner test -f /etc/gitlab-runner/config.toml *> $null
            if ($LASTEXITCODE -eq 0) {
                $runnerLine = (& docker exec gitlab-runner sh -lc "grep -m1 '^[[:space:]]*url[[:space:]]*=' /etc/gitlab-runner/config.toml" 2>$null) -join ' '
                if ($runnerLine -match '=\s*"([^"]+)"') { Write-Host "Runner URL: $($Matches[1])"; if ($Matches[1] -eq $Values.GITLAB_EXTERNAL_URL) { Write-Host 'Runner URL match: yes' } else { Write-Host 'Runner URL match: no' } }
                Write-Host 'Runner config: present'
            } else { Write-Host 'Runner config: missing' }
        } else { Write-Host 'Runner config: Runner container unavailable' }
    }
}

function Invoke-Doctor([hashtable]$Values) {
    $failed = $false
    foreach ($tool in @('docker', 'ngrok')) { if (Test-Executable $tool) { Write-Okay "$tool is installed." } else { Write-Fail "$tool is not installed or not on PATH."; $failed = $true } }
    if (Test-Executable 'docker') { try { & docker compose version *> $null; if ($LASTEXITCODE -eq 0) { Write-Okay 'Docker Compose v2 is available.' } else { throw 'unavailable' } } catch { Write-Fail 'Docker Compose v2 is unavailable.'; $failed = $true } }
    if (Test-Executable 'ngrok') { try { & ngrok config check *> $null; if ($LASTEXITCODE -eq 0) { Write-Okay 'ngrok configuration is valid.' } else { throw 'invalid' } } catch { Write-Fail 'ngrok configuration is missing or invalid.'; $failed = $true } }
    if (Test-Path -LiteralPath $GitlabCompose) { Write-Okay 'compose.yml exists.' } else { Write-Fail 'compose.yml is missing.'; $failed = $true }
    if (Test-Path -LiteralPath $RunnerCompose) { Write-Okay 'runner.compose.yml exists.' } else { Write-Fail 'runner.compose.yml is missing.'; $failed = $true }
    try { & docker ps --format '{{.Names}}' *> $null; if ($LASTEXITCODE -eq 0) { Write-Okay 'Docker Engine is reachable.' } else { throw 'unreachable' } } catch { Write-Fail 'Docker Engine is not reachable.'; $failed = $true }
    foreach ($port in @(80, 2222)) { try { $listeners = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop; if ($listeners) { Write-Info "Port $port has a listener." } else { Write-Okay "Port $port is available." } } catch { Write-Info "Port $port could not be checked from this session." } }
    if ((Get-NgrokTunnels | Measure-Object).Count -gt 0) { Write-Okay 'ngrok local API is responding.' } else { Write-Info 'ngrok local API is not responding.' }
    if ($Values.GITLAB_EXTERNAL_URL -match '^https://[^/]+$') { Write-Okay 'GITLAB_EXTERNAL_URL has a valid HTTPS shape.' } else { Write-Fail 'GITLAB_EXTERNAL_URL must be a single HTTPS URL.'; $failed = $true }
    if ($failed) { exit 1 }
}

try {
    $values = Read-EnvFile
    switch ($Action) {
        'start' {
            if (-not (Test-Executable 'docker')) { throw 'Docker is not installed or not on PATH.' }
            if (-not (Test-Executable 'ngrok')) { throw 'ngrok is not installed or not on PATH.' }
            New-Item -ItemType Directory -Path $Runtime -Force | Out-Null
            Start-ManagedNgrok $values.GITLAB_EXTERNAL_URL
            Wait-ForNgrok $values.GITLAB_EXTERNAL_URL
            Invoke-Compose $GitlabCompose @('up', '-d')
            Wait-ForGitlab
            Invoke-Compose $RunnerCompose @('up', '-d')
            Sync-RunnerUrl $values.GITLAB_EXTERNAL_URL
            Write-Okay 'GitLab and Runner are started.'
            Show-Status $values
        }
        'stop' {
            try {
                Invoke-Compose $RunnerCompose @('down')
                Invoke-Compose $GitlabCompose @('down')
            } finally {
                Stop-ManagedNgrok
            }
            Write-Okay 'Temporary stop complete. Volumes and images were preserved.'
        }
        'status' { Show-Status $values }
        'doctor' { Invoke-Doctor $values }
        'destroy' {
            $confirmation = Read-Host 'This removes GitLab data volumes permanently. Type DESTROY GITLAB LAB to continue'
            if ($confirmation -cne 'DESTROY GITLAB LAB') { Write-Warn 'Cancelled.'; exit 0 }
            try {
                Invoke-Compose $RunnerCompose @('down')
                Invoke-Compose $GitlabCompose @('down')
            } finally {
                Stop-ManagedNgrok
            }
            foreach ($volume in $Volumes) { & docker volume rm $volume; if ($LASTEXITCODE -ne 0) { Write-Warn "Volume $volume was not removed." } }
            $removeImages = Read-Host 'Remove the configured GitLab and Runner images too? (y/N)'
            if ($removeImages -match '^(y|yes)$') {
                foreach ($image in @($values.GITLAB_IMAGE, $values.RUNNER_IMAGE)) { & docker image rm $image; if ($LASTEXITCODE -ne 0) { Write-Warn "Image $image was retained, likely because it is still in use." } }
            }
            Write-Okay 'Permanent lab cleanup complete. ngrok itself was not uninstalled.'
        }
    }
} catch {
    Write-Fail $_.Exception.Message
    exit 1
}
