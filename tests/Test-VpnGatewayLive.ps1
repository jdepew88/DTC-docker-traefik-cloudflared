#requires -version 5.1
<#
.SYNOPSIS
  Live fail-closed check of the Deluge-through-Gluetun recipe (catalog\apps\deluge-vpn.json) without a VPN account.

.DESCRIPTION
  Generates the recipe's Compose files with the catalog engine into a temporary folder and starts only the Gluetun
  gateway with a deliberately invalid WireGuard key, so the tunnel can never come up. Then, with containers in the
  gateway's network namespace (exactly how Deluge runs):
    - HTTPS to the internet fails, by name and by address (kill switch: no direct egress);
    - DNS through Docker's resolver does not answer (no DNS leak);
    - the gateway never reports healthy, so Deluge (depends_on service_healthy) is never started;
    - the web port is published on 127.0.0.1 only.
  As a positive control the same request succeeds from a container on a normal network. Pulls the two images if
  they are missing (-AllowPull). Everything is removed afterwards; other containers must be unchanged.
  The tunnel itself (a real provider connection) needs your VPN account and is not part of this test.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-VpnGatewayLive.ps1 -AllowPull
#>
[CmdletBinding()]
param([switch]$AllowPull, [int]$WaitSeconds = 75)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'lib\AppCatalog.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
function Invoke-D { $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'; try { $o = & docker @args 2>&1 | ForEach-Object { "$_" }; return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($o) -join "`n") } } finally { $ErrorActionPreference = $prev } }

$free = [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1024)
if ($free -lt 2500) { Add-Result 'SKIP' 'vpn gateway' "only $free MB free (2 GB floor plus headroom)"; exit 0 }
if ((Invoke-D info --format '{{.ServerVersion}}').Code -ne 0) { Add-Result 'SKIP' 'vpn gateway' 'Docker engine not running'; exit 0 }

$m = Get-CatalogApp (Join-Path $repo 'catalog') 'deluge-vpn'
$gwImage = [string]$m.services.vpn.image; $clientImage = [string]$m.services.deluge.image
foreach ($img in @($gwImage, $clientImage)) {
  if ((Invoke-D image inspect $img --format '{{.Id}}').Code -ne 0) {
    if (-not $AllowPull) { Add-Result 'SKIP' 'vpn gateway' "image $img is not on this PC (-AllowPull)"; exit 0 }
    $p = Invoke-D pull $img; if ($p.Code -ne 0) { Add-Result 'FAIL' 'pull' $p.Out; exit 1 }
  }
}
$id = 'dtcvpntest' + [guid]::NewGuid().ToString('N').Substring(0, 6)
$dir = Join-Path ([IO.Path]::GetTempPath()) $id
$null = New-Item -ItemType Directory -Path $dir
$before = (Invoke-D ps -a --format '{{.ID}} {{.Status}}').Out -split "`n" | Where-Object { $_ } | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object
$port = 0; $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
# A syntactically valid but useless WireGuard key: the handshake can never succeed.
$bytes = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$vals = Resolve-AppValues -Manifest $m -Inputs @{ vpnProvider = 'mullvad'; vpnType = 'wireguard'; wireguardKey = [Convert]::ToBase64String($bytes); wireguardAddresses = '10.64.0.2/32'; serverCountries = 'Sweden' } -Project $id -AppUrl "http://127.0.0.1:$port" -LocalPort $port
$netName = "$id-proxy"
try {
  Test-Condition 'recipe: values resolve without errors' (-not @($vals.Errors).Count) (@($vals.Errors) -join '; ')
  $set = @(ConvertTo-AppComposeSet -Manifest $m -Project $id -Resolved $vals -ProxyNetwork $netName -LocalPort $port)
  foreach ($f in $set) { [IO.File]::WriteAllText((Join-Path $dir $f.file), [string]$f.content) }
  $envAll = [ordered]@{}; foreach ($svc in $vals.Env.Keys) { foreach ($k in $vals.Env[$svc].Keys) { $envAll[$k] = $vals.Env[$svc][$k] } }
  $envAll['COMPOSE_FILE'] = (@($set | ForEach-Object { $_.file }) -join ';')
  [IO.File]::WriteAllText((Join-Path $dir '.env'), (ConvertTo-EnvFileText $envAll))
  $null = Invoke-D network create $netName
  Push-Location $dir
  try { $up = Invoke-D compose -p $id up -d vpn } finally { Pop-Location }
  Test-Condition 'gateway: Gluetun starts from the generated Compose files' ($up.Code -eq 0) $up.Out
  $gw = "$id-vpn"
  $names = (Invoke-D ps -a --filter "label=com.docker.compose.project=$id" --format '{{.Names}}').Out
  $gw = @($names -split "`n" | Where-Object { $_ -match 'vpn' })[0]
  Start-Sleep -Seconds 20
  $ports = (Invoke-D port $gw).Out
  Test-Condition 'gateway: the web port is published on 127.0.0.1 only' ($ports -match "127\.0\.0\.1:$port" -and $ports -notmatch '0\.0\.0\.0') $ports
  $curl = { param($net, $url) Invoke-D run --rm --network $net --entrypoint '' $clientImage sh -c "curl -sS -m 8 -o /dev/null -w '%{http_code}' $url" }
  $ctl = & $curl 'bridge' 'https://cloudflare.com'
  Test-Condition 'control: the same request succeeds from a container on a normal network' ($ctl.Code -eq 0 -and $ctl.Out -match '^\d{3}$') $ctl.Out
  $byName = & $curl "container:$gw" 'https://cloudflare.com'
  Test-Condition 'fail-closed: no HTTPS by name from inside the gateway namespace while the tunnel is down' ($byName.Code -ne 0) $byName.Out
  $byIp = & $curl "container:$gw" 'https://1.1.1.1'
  Test-Condition 'fail-closed: no HTTPS by address either (kill switch, not just DNS)' ($byIp.Code -ne 0) $byIp.Out
  $dns = Invoke-D run --rm --network "container:$gw" --entrypoint '' $clientImage sh -c 'nslookup -timeout=4 example.com 127.0.0.11 || nslookup -timeout=4 example.com 8.8.8.8'
  Test-Condition 'no DNS leak: neither Docker''s resolver nor a public resolver answers outside the tunnel' ($dns.Code -ne 0 -or $dns.Out -notmatch 'Address:\s+\d+\.\d+\.\d+\.\d+\s*$') ($dns.Out -replace "`n", ' ')
  Start-Sleep -Seconds ([Math]::Max(0, $WaitSeconds - 40))
  $health = (Invoke-D inspect $gw --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}').Out.Trim()
  Test-Condition 'gateway: never reports healthy without a tunnel' ($health -ne 'healthy') "health=$health"
  Push-Location $dir
  try { $up2 = Invoke-D compose -p $id up -d --wait --wait-timeout 25 deluge } finally { Pop-Location }
  $delugeState = (Invoke-D ps -a --filter "label=com.docker.compose.project=$id" --filter 'label=com.docker.compose.service=deluge' --format '{{.State}}').Out.Trim()
  Test-Condition 'client: Deluge does not run while the gateway is unhealthy (depends_on service_healthy)' ($delugeState -ne 'running') "deluge state=$delugeState; compose: $(($up2.Out -split "`n" | Select-Object -Last 2) -join ' ')"
} finally {
  Push-Location $dir; try { $null = Invoke-D compose -p $id down -v --remove-orphans } finally { Pop-Location }
  $null = Invoke-D network rm $netName
  Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}
$left = (Invoke-D ps -a --filter "label=com.docker.compose.project=$id" --format '{{.Names}}').Out.Trim()
Test-Condition 'teardown: nothing of this run is left' (-not $left -and (Invoke-D volume ls -q --filter "name=$id").Out.Trim() -eq '') $left
$after = (Invoke-D ps -a --format '{{.ID}} {{.Status}}').Out -split "`n" | Where-Object { $_ } | ForEach-Object { ($_ -split ' ')[0] } | Sort-Object
Test-Condition 'other containers untouched (same IDs before and after)' ((($before) -join ',') -eq (($after) -join ',')) ''
$pass = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
Write-Host ''
Write-Host "$pass passed, $fail failed"
if ($fail) { exit 1 }
