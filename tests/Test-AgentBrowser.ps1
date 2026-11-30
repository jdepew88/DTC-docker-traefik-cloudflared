#requires -version 5.1
<#
.SYNOPSIS
  The Claude Code page in headless Edge against a throwaway manager (Cloudflare mock, temporary agent files): pending
  requests rendered from the server summary, separate confirmations gating Approve, approve and deny through the page,
  token creation and revocation, accessible names, unique ids and the 390 px layout.

.DESCRIPTION
  Needs Microsoft Edge and Docker (a disposable network only; no container is created). One browser at a time.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-AgentBrowser.ps1 -ScreenshotDir .\screens
#>
[CmdletBinding()]
param([string]$ScreenshotDir)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
foreach ($m in @('TraefikProxy', 'AgentAccess')) { Import-Module (Join-Path $repo "lib\$m.psm1") -Force }
Import-Module (Join-Path $repo 'tests\WebUiTestHelpers.psm1') -Force
Import-Module (Join-Path $repo 'tests\EdgeCdp.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor (@{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status])
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
if ($ScreenshotDir) { New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null }

$id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$work = Join-Path ([IO.Path]::GetTempPath()) "tpm-agentb-$id"
New-Item -ItemType Directory -Force -Path $work | Out-Null
$apiToken = 'mockTok_' + [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$ui = $null; $mock = $null; $cdp = $null; $net = ''
function Js([string]$Expr) { return (Invoke-PageScript $cdp $Expr) }
function Shot([string]$Name) { if ($ScreenshotDir) { try { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir "$Name.png") } catch { } } }
try {
  $install = New-TestInstance -Repo $repo -Path (Join-Path $work 'instance') -StackName "tpm-agentb-$id"
  $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token $apiToken
  $net = "tpm-agentb-$id-proxy"; $null = Invoke-Docker network create $net
  $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base -ExtraArgs @('-AgentAccessFile', "`"$work\agent-access.json`"", '-AgentClientDir', "`"$work\agent`"")
  $null = Connect-WebUi $ui
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $apiToken }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/domains' @{ zoneIds = @('zone00000000000000000000000000001') }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/select' @{ accountId = 'acc0000000000000000000000000001'; tunnelId = '11111111-2222-3333-4444-555555555555' }
  $t = Invoke-WebUi $ui POST '/api/agent-access/token' @{ label = 'Claude Code'; scopes = @('read', 'plan', 'apply'); days = 7; confirm = $true }
  $tok = Read-AgentClientToken $t.Data.clientFile
  $agent = { param($m, $p, $b) $j = $(if ($b) { ConvertTo-Json -InputObject $b -Depth 8 -Compress } else { $null }); $h = @{ Authorization = "Bearer $tok" }; if ($m -ne 'GET') { $h['Content-Type'] = 'application/json' }; (Invoke-RawHttp -Port $ui.Port -Method $m -Path $p -Headers $h -Body $j).Body | ConvertFrom-Json }
  # A catalog app without a documented default login (a default credential blocks public publication, as it should).
  $d = & $agent POST '/api/agent/catalog-draft' @{ appId = 'echo' }
  $mk = { param($h, $proj) $p = & $agent POST '/api/agent/plan' @{ draftId = $d.draftId; access = 'public'; auth = 'native'; acknowledge = @('auth:native'); hostname = $h; project = $proj; anotherInstance = $true }; $r = & $agent POST '/api/agent/approval/request' @{ planId = $p.agent.planId; digest = $p.agent.digest }; $r }
  $r1 = & $mk 'recipes.example.test' "m1-$id"
  $r2 = & $mk 'food.example.test' "m2-$id"
  Test-Condition 'setup: two pending public-hostname requests' ($r1.state -eq 'pending' -and $r2.state -eq 'pending') "$($r1.state) $($r2.state)"

  $cdp = Start-EdgeSession -WorkDir $work
  Set-Viewport $cdp 1366 900
  Open-Page $cdp $ui.LaunchUrl
  $null = Wait-PageCondition $cdp "document.readyState === 'complete' && !!window.TPMPages && !!window.TPMPages.agent" 30
  Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#agent?level=intermediate"
  $ok = Wait-PageCondition $cdp "document.querySelectorAll('[data-request]').length === 2" 30
  Shot 'agent-1366'
  $card = "document.querySelector('[data-request=""$($r1.requestId)""]')"
  Test-Condition 'page: the nav has a Claude Code entry and both pending requests are shown with their code' ($ok -and (Js "!!Array.from(document.querySelectorAll('#rail a')).find((a) => /Claude Code/.test(a.textContent))") -and (Js "$card.textContent.includes('$($r1.code)')")) ''
  Test-Condition 'page: the server summary is rendered (new public exposure callout, what will change, ownership)' ((Js "$card.querySelector('.callout.warn') !== null && /NEW PUBLIC HOSTNAME/.test($card.textContent) && /What will change/.test($card.textContent) && /DTC Managed/.test($card.textContent)")) ''
  $overflow = Js "Array.from(document.querySelectorAll('[data-request]')).filter((c) => c.scrollWidth > c.clientWidth + 1).length"
  Test-Condition 'layout: long image references and paths wrap inside each request card (no overflow)' ($overflow -eq 0) "$overflow card(s) overflow"
  $approveSel = "Array.from($card.querySelectorAll('button')).find((b) => /Approve/.test(b.textContent))"
  Test-Condition 'page: Approve stays disabled; publication and the agent''s sign-in acknowledgement are separate confirmations' ((Js "$approveSel.disabled === true") -and (Js "$card.querySelectorAll('.agent-confirm input[type=checkbox]').length === 2") -and (Js "/sign-in choice/.test($card.querySelector('.agent-confirm').textContent)")) ''
  $null = Js "(() => { $card.querySelector('.agent-confirm input[type=checkbox]').click(); return true; })()"
  Test-Condition 'page: one confirmation of two is not enough' (Js "$approveSel.disabled === true") ''
  $null = Js "(() => { Array.from($card.querySelectorAll('.agent-confirm input[type=checkbox]')).filter((b) => !b.checked).forEach((b) => b.click()); return true; })()"
  Test-Condition 'page: ticking every confirmation enables Approve' (Js "$approveSel.disabled === false") ''
  $null = Js "$approveSel.click()"
  $null = Wait-PageCondition $cdp "document.querySelectorAll('[data-request]').length === 1" 20
  $st1 = & $agent GET "/api/agent/approval?id=$($r1.requestId)"
  Test-Condition 'page: Approve records the decision on the server (approved, with the publication granted)' ($st1.state -eq 'approved') "$($st1.state)"
  $card2 = "document.querySelector('[data-request=""$($r2.requestId)""]')"
  $null = Js "Array.from($card2.querySelectorAll('button')).find((b) => /^Deny/.test(b.textContent.trim())).click()"
  $null = Wait-PageCondition $cdp "document.querySelectorAll('[data-request]').length === 0" 20
  $st2 = & $agent GET "/api/agent/approval?id=$($r2.requestId)"
  Test-Condition 'page: Deny records a denial; decided requests move to Recent requests' ($st2.state -eq 'denied' -and (Js "/Recent requests/.test(document.body.textContent)")) "$($st2.state)"

  $a11y = Js @"
(() => {
  const ids = Array.from(document.querySelectorAll('[id]')).map((e) => e.id);
  const dup = ids.filter((x, i) => ids.indexOf(x) !== i);
  const unnamedBtn = Array.from(document.querySelectorAll('#main button')).filter((b) => !(b.textContent.trim() || b.getAttribute('aria-label')));
  const unlabeled = Array.from(document.querySelectorAll('#main input, #main select')).filter((c) => !(c.closest('label') || (c.id && document.querySelector('label[for="' + c.id + '"]')) || c.getAttribute('aria-label')));
  return JSON.stringify({ dup, unnamedBtn: unnamedBtn.length, unlabeled: unlabeled.map((c) => c.id || c.type) });
})()
"@ | ConvertFrom-Json
  Test-Condition 'a11y: unique ids, every button named, every form control labelled' (-not @($a11y.dup).Count -and $a11y.unnamedBtn -eq 0 -and -not @($a11y.unlabeled).Count) ($a11y | ConvertTo-Json -Compress)

  # Token: replace from the page (confirmation dialog).
  $before = (Invoke-WebUi $ui GET '/api/agent-access').Data.tokens[0].id
  $null = Js "Array.from(document.querySelectorAll('#main button')).find((b) => /Replace the token/.test(b.textContent)).click()"
  $null = Wait-PageCondition $cdp "!!document.querySelector('dialog[open]')" 10
  $null = Js "(() => { const d = document.querySelector('dialog[open]'); const ok = Array.from(d.querySelectorAll('button')).find((b) => /Replace/.test(b.textContent)); ok.click(); return true; })()"
  $null = Wait-PageCondition $cdp "!document.querySelector('dialog[open]')" 10
  Start-Sleep -Milliseconds 1500
  $after = (Invoke-WebUi $ui GET '/api/agent-access').Data.tokens
  Test-Condition 'page: replacing the token through the confirmation dialog creates a new token (the old one stops working)' (@($after).Count -eq 1 -and $after[0].id -ne $before -and (& $agent GET '/api/agent/status').code -eq 'unknown') "$before -> $(@($after | ForEach-Object { $_.id }) -join ',')"

  Set-Viewport $cdp 390 844 -Mobile
  Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#agent?level=beginner"
  $null = Wait-PageCondition $cdp "/Access token/.test(document.body.textContent)" 20
  Shot 'agent-390'
  Test-Condition 'layout: no horizontal scrolling at 390 px' (Js "document.documentElement.scrollWidth <= window.innerWidth + 1") (Js "document.documentElement.scrollWidth + ' > ' + window.innerWidth")
  $errs = @($cdp.Errors)
  Test-Condition 'console: no script errors' (-not $errs.Count) (($errs | Select-Object -First 3) -join ' | ')
} catch {
  Add-Result 'FAIL' 'run' $_.Exception.Message
} finally {
  if ($cdp) { Stop-EdgeSession $cdp }
  if ($ui) { Stop-TestServer $ui }
  if ($mock) { New-Item -ItemType File -Force -Path $mock.StopFile | Out-Null; Start-Sleep -Milliseconds 300; Stop-Process -Id $mock.Process.Id -Force -ErrorAction SilentlyContinue }
  if ($net) { $null = Invoke-Docker network rm $net }
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
$failed = @($script:Results | Where-Object { $_.Status -eq 'FAIL' })
Write-Host ''
Write-Host ('{0} passed, {1} failed, {2} skipped' -f @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count, $failed.Count, @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count)
if ($failed.Count) { exit 1 }
