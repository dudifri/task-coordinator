<#
.SYNOPSIS
  Starts Task Coordinator with Docker Compose in one step.

.DESCRIPTION
  1. Checks that Docker is installed and running.
  2. Creates .env with random passwords and API keys, if there is no .env yet. An existing .env is
     never changed. .env is ignored by git; keep it private.
  3. Runs "docker compose up -d --build".
  4. Sends three real requests (create, next, complete) to check that the API works.

  Works in Windows PowerShell 5.1 and in PowerShell 7 (Windows, Linux, macOS).
  SQL Server has no ARM image: use an x86-64 machine.

.PARAMETER NoStart
  Only create .env, then stop.
#>
[CmdletBinding()]
param([switch]$NoStart)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

function Fail([string]$Message) { Write-Host "ERROR: $Message" -ForegroundColor Red; exit 1 }

# Random text from letters and digits only (the connection string cannot hold other characters).
# Letters that look alike (0 O 1 l I) are left out. A password must have upper case, lower case and a digit.
function New-Secret([int]$Length) {
    $alphabet = 'abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789'
    $limit = 256 - (256 % $alphabet.Length)   # bytes at or above this would favour some letters
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        while ($true) {
            $text = New-Object System.Text.StringBuilder
            $buffer = New-Object byte[] 1
            while ($text.Length -lt $Length) {
                $rng.GetBytes($buffer)
                if ($buffer[0] -lt $limit) { [void]$text.Append($alphabet[$buffer[0] % $alphabet.Length]) }
            }
            $value = $text.ToString()
            if ($value -cmatch '[a-z]' -and $value -cmatch '[A-Z]' -and $value -match '[0-9]') { return $value }
        }
    } finally { $rng.Dispose() }
}

function Read-EnvFile([string]$Path) {
    $values = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$') { $values[$Matches[1]] = $Matches[2] }
    }
    return $values
}

# A native command that fails must not stop the script by itself in Windows PowerShell 5.1.
function Test-Command([scriptblock]$Command) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Command *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } finally { $ErrorActionPreference = $previous }
}

$envFile = Join-Path $PSScriptRoot '.env'
$required = 'SA_PASSWORD', 'API_DB_PASSWORD', 'OWNER_API_KEY', 'AGENT_API_KEY'

if (-not (Test-Path -LiteralPath $envFile)) {
    $lines = @(
        ('SA_PASSWORD=' + (New-Secret 24)),
        ('API_DB_PASSWORD=' + (New-Secret 24)),
        ('OWNER_API_KEY=' + (New-Secret 40)),
        ('AGENT_API_KEY=' + (New-Secret 40))
    )
    # UTF-8 without a byte order mark, one line per setting.
    [System.IO.File]::WriteAllText($envFile, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host 'Created .env with random passwords and API keys (git ignores this file; keep it private).'
} else {
    Write-Host 'Using the existing .env (not changed).'
}

$settings = Read-EnvFile $envFile
foreach ($name in $required) {
    if (-not $settings[$name]) { Fail "$name is empty or missing in .env. Fill it in, or delete .env and run this script again." }
}
if ($NoStart) { Write-Host 'Done (-NoStart): nothing was started.'; exit 0 }

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Fail 'Docker is not installed. Install Docker Desktop from https://docs.docker.com/desktop/ and run this script again.'
}
if (-not (Test-Command { docker compose version })) { Fail 'Docker Compose is missing. Update Docker Desktop.' }
if (-not (Test-Command { docker info })) { Fail 'Docker is installed but not running. Start Docker Desktop, wait until it is ready, and run this script again.' }

Write-Host 'Starting. The first start downloads several GB of images: from a few minutes to half an hour,'
Write-Host 'depending on the connection. The output below can look stuck for a while; it is not.'
# Docker writes its progress to stderr. Turning each line into plain text keeps Windows PowerShell 5.1
# from showing it as a red error block, and the exit code of docker is still the one we check.
$previous = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& docker compose up -d --build 2>&1 | ForEach-Object { "$_" }
$composeExit = $LASTEXITCODE
$ErrorActionPreference = $previous
if ($composeExit -ne 0) { Fail 'docker compose up failed. See the messages above; "docker compose logs" shows more.' }

$port = if ($settings['API_PORT']) { $settings['API_PORT'] } else { '8080' }
# The check goes to the address the API listens on. 0.0.0.0 (the default) includes this machine.
$address = $settings['API_BIND']
if (-not $address -or $address -eq '0.0.0.0') { $address = '127.0.0.1' }
$base = "http://${address}:$port"
$id = 'quick-start-' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

# The API answers only after the database is created, which can take a minute.
$created = $false
for ($attempt = 1; $attempt -le 90 -and -not $created; $attempt++) {
    try {
        # A high priority, so that "next" returns this task and not an older one.
        $body = @{ id = $id; priority = 1000000 } | ConvertTo-Json
        Invoke-RestMethod -Method Post -Uri "$base/tasks" -Headers @{ 'X-Api-Key' = $settings['OWNER_API_KEY'] } `
            -ContentType 'application/json' -Body $body | Out-Null
        $created = $true
    } catch { Start-Sleep -Seconds 2 }
}
if (-not $created) { Fail "The API did not answer at $base in time. Run 'docker compose logs' to see why." }

$agent = @{ 'X-Api-Key' = $settings['AGENT_API_KEY']; 'X-Station' = 'quick-start' }
$next = Invoke-RestMethod -Method Post -Uri "$base/tasks/next" -Headers $agent -ContentType 'application/json' -Body '{"leaseSeconds":60}'
if ($next.taskId -ne $id) { Fail "Unexpected answer from /tasks/next: $($next | ConvertTo-Json -Compress)" }
Invoke-RestMethod -Method Post -Uri "$base/tasks/$id/complete" -Headers $agent -ContentType 'application/json' `
    -Body (@{ claimToken = $next.claimToken } | ConvertTo-Json) | Out-Null

Write-Host ''
Write-Host 'Task Coordinator is running and passed a real create / next / complete check.' -ForegroundColor Green
Write-Host "  API:        $base"
Write-Host '  Keys:       in .env (OWNER_API_KEY, AGENT_API_KEY), sent in the X-Api-Key header'
Write-Host '  Stop:       docker compose down      (the data is kept)'
Write-Host '  Delete all: docker compose down -v   (also deletes the data)'
