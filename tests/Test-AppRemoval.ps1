#requires -version 5.1
<#
.SYNOPSIS
  Application removal (1.6.1): Unpublish, Uninstall and Remove everything, the removal preview, authentik cleanup and
  contextual validation.

.DESCRIPTION
  Part 1 (pure, lib\AppRemoval.psm1): bind-mount paths, data and image inventories (dedicated versus shared volumes,
  folders inside and outside the application folder, linked folders, backups, adopted applications), which operations
  each ownership class permits, default options (data and images off), the preview and its ordered steps, and the split
  of validation findings into this change's own, introduced elsewhere and unchanged.
  Part 2 (in-memory authentik): the cleanup assessment (dedicated, shared provider, not recorded, absent, API failure)
  and that only dedicated objects are deleted; shared providers, other applications, groups and the outpost stay.
  Part 3 (Docker, behind the test Docker guard, Cloudflare API mock): a never-started test instance with four small
  applications made of images already on this PC. Unpublish keeps the application running; Uninstall keeps its data
  and images; Remove everything deletes only the chosen dedicated data and images; a container removal refused by the
  guard leaves a partial result that a retry finishes without repeating finished steps; authentik being unreachable is
  reported as such, never as success; an application DTC did not install can only be unpublished; and the preview of a
  route removal lists other services' existing findings collapsed, not as warnings of the change. Every other container
  keeps its ID, start time and state, and the guard log shows that nothing outside the test was touched.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-AppRemoval.ps1
#>
[CmdletBinding()]
param([switch]$SkipDocker, [string]$TunnelSubnet = '172.31.235.0/28')

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'lib\TraefikProxy.psm1') -Force
Import-Module (Join-Path $repo 'lib\AppRemoval.psm1') -Force
Import-Module (Join-Path $repo 'tests\WebUiTestHelpers.psm1') -Force
Import-Module (Join-Path $repo 'tests\TestResources.psm1') -Force
Import-Module (Join-Path $repo 'tests\DockerGuard.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
function Short($Text, [int]$Max = 600) { $t = [string]$Text; if (-not $t) { return '' }; return $t.Substring(0, [Math]::Min($Max, $t.Length)) }
function Finish { $p = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count; $f = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count; $s = @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count; Write-Host ''; Write-Host "$p passed, $f failed, $s skipped"; exit $(if ($f) { 1 } else { 0 }) }
function Ctr([string]$Name, [string]$Project, [string]$ImageId, [object[]]$Mounts = @(), [string]$State = 'running', [string[]]$Networks = @()) {
  return [ordered]@{ name = $Name; project = $Project; service = 'web'; image = "img/$ImageId"; imageId = $ImageId; state = $State; oneoff = $false; mounts = @($Mounts); networks = @($Networks | ForEach-Object { [ordered]@{ name = $_ } }) }
}
function Vol([string]$Name, [string]$Target) { return [ordered]@{ type = 'volume'; name = $Name; source = ''; target = $Target; readOnly = $false } }
function Bind([string]$Source, [string]$Target) { return [ordered]@{ type = 'bind'; name = ''; source = $Source; target = $Target; readOnly = $false } }

# ===== Part 1: pure rules ===============================================================================================
Test-Condition 'paths: Docker Desktop bind sources become Windows paths; folders inside the Docker VM are not Windows folders' (
  (ConvertFrom-DockerBindSource '/run/desktop/mnt/host/l/DVR') -eq 'L:\DVR' -and (ConvertFrom-DockerBindSource '/host_mnt/c/Users/x/app/config') -eq 'C:\Users\x\app\config' -and
  (ConvertFrom-DockerBindSource 'C:\apps\x') -eq 'C:\apps\x' -and (ConvertFrom-DockerBindSource '/var/lib/data') -eq '' -and (ConvertFrom-DockerBindSource '/run/desktop/mnt/host/c') -eq 'C:\') ''
Test-Condition 'paths: inside means below the folder, separator-aware (C:\a\bc is not inside C:\a\b)' ((Test-RmPathInside 'C:\a\b\c' 'C:\A\B') -and -not (Test-RmPathInside 'C:\a\bc' 'C:\a\b') -and -not (Test-RmPathInside 'C:\a\b' 'C:\a\b' -Strict) -and (Test-RmPathInside 'C:\a\b' 'C:\a\b')) ''

$folder = 'C:\apps\shop'
$web = Ctr 'shop-web' 'shop' 'sha256:dedicated' @((Vol 'shop_data' '/data'), (Vol 'common-media-cache' '/cache'), (Vol ('a' * 64) '/anon'), (Bind '/run/desktop/mnt/host/c/apps/shop/config' '/config'),
  (Bind '/run/desktop/mnt/host/l/DVR' '/recordings'), (Bind '/run/desktop/mnt/host/c/apps/shop/shared' '/shared'), (Bind '/run/desktop/mnt/host/c/apps/shop/linked' '/linked'), (Bind '/run/desktop/mnt/host/c/apps/shop/backups' '/b'))
$db = Ctr 'shop-db' 'shop' 'sha256:postgres' @((Vol 'shop_db' '/var/lib/postgresql/data'), (Vol 'shared-vol' '/x'))
$other = Ctr 'other-app' 'other' 'sha256:postgres' @((Vol 'shared-vol' '/y'), (Bind '/run/desktop/mnt/host/c/apps/shop/shared/sub' '/z')) 'exited'
$all = @($web, $db, $other)
$data = Get-RemovalDataInventory -Project 'shop' -Folder $folder -CreatedByManager $true -Containers @($web, $db) -All $all -LinkedPaths @('C:\apps\shop\linked\junction') -FolderFiles @('compose.yaml', '.env')
$vol = { param($n) @($data.volumes | Where-Object { $_.name -eq $n })[0] }
$fold = { param($p) @($data.folders | Where-Object { $_.path -eq $p })[0] }
Test-Condition 'data: volumes created for the application (project name, or anonymous) are deletable; a shared volume and one without the project name are not' (
  (& $vol 'shop_data').deletable -and (& $vol 'shop_db').deletable -and (& $vol ('a' * 64)).deletable -and -not (& $vol 'shared-vol').deletable -and (& $vol 'shared-vol').reason -match 'other-app' -and
  -not (& $vol 'common-media-cache').deletable -and (& $vol 'common-media-cache').reason -match 'not created for this application') (($data.volumes | ForEach-Object { "$($_.name)=$($_.deletable)" }) -join ', ')
Test-Condition 'data: a folder inside the application folder is deletable; recordings outside it, a folder another container uses, a linked folder and the backups folder are never deleted' (
  (& $fold 'C:\apps\shop\config').deletable -and -not (& $fold 'L:\DVR').deletable -and (& $fold 'L:\DVR').reason -match 'outside the application' -and -not (& $fold 'C:\apps\shop\shared').deletable -and
  (& $fold 'C:\apps\shop\shared').reason -match 'other-app' -and -not (& $fold 'C:\apps\shop\linked').deletable -and (& $fold 'C:\apps\shop\linked').reason -match 'link' -and -not (& $fold 'C:\apps\shop\backups').deletable) (($data.folders | ForEach-Object { "$($_.path)=$($_.deletable):$($_.reason)" }) -join ' | ')
$adopted = Get-RemovalDataInventory -Project 'shop' -Folder $folder -CreatedByManager $false -Containers @($web) -All $all -FolderFiles @('compose.yaml')
Test-Condition 'data: nothing of an adopted application (DTC did not create its data) is deletable' (-not @($adopted.volumes + $adopted.folders + $adopted.files | Where-Object { $_.deletable }).Count) ''
$imgs = @(Get-RemovalImageInventory -Containers @($web, $db) -All $all -Images @{ 'sha256:dedicated' = @{ id = 'sha256:dedicated'; refs = @('acme/shop:1'); size = 1000 }; 'sha256:postgres' = @{ id = 'sha256:postgres'; refs = @('postgres:16'); size = 2000 } })
Test-Condition 'images: an image only this application uses is deletable; one a stopped container of another application uses is kept' ((@($imgs | Where-Object { $_.id -eq 'sha256:dedicated' })[0]).deletable -and -not (@($imgs | Where-Object { $_.id -eq 'sha256:postgres' })[0]).deletable -and (@($imgs | Where-Object { $_.id -eq 'sha256:postgres' })[0]).reason -match 'other-app') ''

$ops = { param($kind, $routes, $protect = '') @(Get-RemovalOperations ([pscustomobject]@{ kind = $kind; routeCount = $routes; protectedReason = $protect; managedBy = 'Portainer' }) | Where-Object { $_.available } | ForEach-Object { $_.id }) -join ',' }
Test-Condition 'ownership: managed -> all three; integrated and observed with routes -> unpublish only (with the reason); unpublished observed -> none; protected -> none' (
  (& $ops 'managed' 1) -eq 'unpublish,uninstall,everything' -and (& $ops 'managed' 0) -eq 'uninstall,everything' -and (& $ops 'integrated' 1) -eq 'unpublish' -and (& $ops 'observed' 0) -eq '' -and (& $ops 'outside' 1) -eq 'unpublish' -and
  (& $ops 'managed' 1 'stack') -eq '' -and (@(Get-RemovalOperations ([pscustomobject]@{ kind = 'integrated'; routeCount = 1; managedBy = 'Portainer' }) | Where-Object { $_.id -eq 'uninstall' })[0].reason -match 'Portainer owns its containers')) "$(& $ops 'managed' 1) / $(& $ops 'integrated' 1) / $(& $ops 'observed' 0)"
$o1 = Get-RemovalOptions 'uninstall' ([pscustomobject]@{ deleteData = $true; deleteImages = $true })
$o2 = Get-RemovalOptions 'everything' ([pscustomobject]@{})
$o3 = Get-RemovalOptions 'everything' ([pscustomobject]@{ removeAuth = $false })
Test-Condition 'options: data and image deletion exist only for Remove everything and are off by default; sign-in cleanup defaults on only for Remove everything' (-not $o1.deleteData -and -not $o1.deleteImages -and -not $o1.removeAuth -and -not $o2.deleteData -and -not $o2.deleteImages -and $o2.removeAuth -and -not $o3.removeAuth) ''

$app = [pscustomobject]@{ id = 'dtc:shop'; name = 'Shop'; kind = 'managed'; project = 'shop'; folder = $folder; createdByManager = $true; protectedReason = ''; routeCount = 1; managedBy = ''; instanceId = '' }
$cf = [ordered]@{ connected = $true; tunnelName = 'home-tunnel'; notes = @("A Cloudflare Access application not created by this tool covers shop.example.test; it is left alone."); errors = @(); manualSteps = @()
  actions = @([ordered]@{ step = 'dns'; kind = 'delete'; hostname = 'shop.example.test'; summary = 'Delete DNS record shop.example.test CNAME t.cfargotunnel.com'; detail = 'The hostname stops resolving.' },
    [ordered]@{ step = 'tunnel'; kind = 'delete'; hostname = 'shop.example.test'; summary = 'Remove tunnel route shop.example.test -> traefik:80'; detail = '' }) }
$route = [ordered]@{ name = 'shop'; hostnames = @('shop.example.test'); publish = $true; files = @('svc-shop.yml'); cloudflare = $cf; blockers = @()
  auth = [ordered]@{ provider = 'authentik'; assessment = [ordered]@{ state = 'dedicated'; slug = 'dm-shop'; reason = 'created by DTC'; inOutpost = $true; bindings = 1 } } }
$plan = { param($op, $opts, [object[]]$rs = @($route), [bool]$backup = $false) Get-AppRemovalPlanModel -App $app -Operation $op -Options ([pscustomobject]$opts) -Containers @($web, $db) -Routes $rs -Data $data -Images $imgs -Credentials @([ordered]@{ name = 'init-x-admin'; label = 'first-run administrator of shop-web' }) -HasBackup $backup -UnrelatedFindings 17 }
$sec = { param($p, $id) @($p.sections | Where-Object { $_.id -eq $id })[0] }
$kinds = { param($p) (@($p.steps | ForEach-Object { $_.kind }) -join ',') }
$un = & $plan 'unpublish' @{}
Test-Condition 'unpublish: removes route, DNS record, tunnel hostname route and sign-in; containers keep running; no data, image or container step' (
  (& $kinds $un) -eq 'recovery-point,route,authentik' -and @((& $sec $un 'containers').items | Where-Object { $_.action -eq 'keep' }).Count -eq 2 -and -not (& $sec $un 'data') -and -not (& $sec $un 'images') -and
  (& $sec $un 'dns').items[0].action -eq 'remove' -and (& $sec $un 'tunnel').items[0].action -eq 'remove' -and -not @($un.steps | Where-Object { $_.destructive }).Count) (& $kinds $un)
Test-Condition 'tunnel: removing a hostname route says the tunnel itself stays (never "delete tunnel")' ((& $sec $un 'tunnel').items[0].detail -match "The tunnel itself stays" -and (& $sec $un 'tunnel').items[0].detail -match 'home-tunnel' -and (ConvertTo-Json -Depth 8 $un) -notmatch 'Delete tunnel') ''
Test-Condition 'kept: an Access application not created by DTC and the shared infrastructure are listed as left untouched' (@((& $sec $un 'kept').items | Where-Object { $_.text -match 'not created by this tool' }).Count -eq 1 -and @((& $sec $un 'kept').items | Where-Object { $_.text -match 'never changed by a removal' }).Count -eq 1) ''
$ui = & $plan 'uninstall' @{ deleteData = $true; deleteImages = $true }
Test-Condition 'uninstall: steps route -> authentik -> containers -> record; data, images and credentials are listed as kept even if deletion was requested' (
  (& $kinds $ui) -eq 'recovery-point,route,authentik,containers,record' -and -not @((& $sec $ui 'data').items | Where-Object { $_.action -eq 'delete' }).Count -and -not @((& $sec $ui 'images').items | Where-Object { $_.action -eq 'delete' }).Count -and
  (& $sec $ui 'credentials').items[0].action -eq 'keep' -and -not $ui.typedConfirmation -and @(@($ui.steps | Where-Object { $_.kind -eq 'authentik' })[0]).Count -and -not @($ui.steps | Where-Object { $_.kind -eq 'authentik' })[0].deleteObjects) (& $kinds $ui)
$ev = & $plan 'everything' @{}
Test-Condition 'remove everything (defaults): data and images kept, dedicated sign-in resources deleted, no typed confirmation' (-not @((& $sec $ev 'data').items | Where-Object { $_.action -eq 'delete' }).Count -and -not @($ev.steps | Where-Object { $_.kind -in 'volume', 'folder', 'image' }).Count -and @($ev.steps | Where-Object { $_.kind -eq 'authentik' })[0].deleteObjects -and -not $ev.typedConfirmation) (& $kinds $ev)
$ed = & $plan 'everything' @{ deleteData = $true; deleteImages = $true }
$delVols = @($ed.steps | Where-Object { $_.kind -eq 'volume' } | ForEach-Object { $_.target }) -join ','
$delDirs = @($ed.steps | Where-Object { $_.kind -eq 'folder' } | ForEach-Object { $_.target }) -join ','
Test-Condition 'remove everything (data, images): only dedicated volumes, folders and images are deleted, credentials go with the data, the project name must be typed' (
  $delVols -eq "shop_data,$('a' * 64),shop_db" -and $delDirs -eq 'C:\apps\shop\config' -and (@($ed.steps | Where-Object { $_.kind -eq 'image' } | ForEach-Object { $_.target }) -join ',') -eq 'sha256:dedicated' -and
  @($ed.steps | Where-Object { $_.kind -eq 'credential' }).Count -eq 1 -and @($ed.steps | Where-Object { $_.kind -eq 'files' }).Count -eq 1 -and $ed.typedConfirmation -eq 'shop' -and $ed.permanent) "vols=$delVols dirs=$delDirs"
Test-Condition 'remove everything (data): exact folders and volumes are named; recordings outside the folder stay; no backup -> an explicit warning that deleted data cannot be recovered' (
  @((& $sec $ed 'data').items | Where-Object { $_.action -eq 'delete' -and $_.text -eq 'Folder C:\apps\shop\config' }).Count -eq 1 -and @((& $sec $ed 'data').items | Where-Object { $_.action -eq 'keep' -and $_.text -eq 'Folder L:\DVR' -and $_.detail -match 'never deleted' }).Count -eq 1 -and
  @($ed.warnings | Where-Object { $_.id -eq 'data.no-backup' }).Count -eq 1) ''
Test-Condition 'order: routes before authentik before containers; data, credentials and images only after the containers; the record last' (
  ((@($ed.steps | ForEach-Object { $_.kind }) | Select-Object -Unique) -join ',') -eq 'recovery-point,route,authentik,containers,volume,folder,files,credential,image,record') (& $kinds $ed)
$edb = & $plan 'everything' @{ deleteData = $true } @($route) $true
Test-Condition 'backups: with a DTC backup the warning says backups are kept; the backups folder is never in the deletion' (@($edb.warnings | Where-Object { $_.id -eq 'data.backup-kept' }).Count -eq 1 -and -not @($edb.steps | Where-Object { $_.target -match 'backups' }).Count) ''
$shared = [ordered]@{ provider = 'authentik'; assessment = [ordered]@{ state = 'shared'; slug = 'dm-shop'; reason = 'its provider is also used by wiki; kept'; inOutpost = $true; bindings = 0 } }
$r2 = [ordered]@{}; foreach ($k in $route.Keys) { $r2[$k] = $route[$k] }; $r2.auth = $shared
$sh = & $plan 'everything' @{} @($r2)
Test-Condition 'authentik: a provider another application uses is never deleted nor unassigned from the outpost; the reason is shown' (-not @($sh.steps | Where-Object { $_.kind -eq 'authentik' -and $_.deleteObjects }).Count -and -not @((& $sec $sh 'auth').items | Where-Object { $_.text -match 'Unassign' }).Count -and @((& $sec $sh 'kept').items | Where-Object { $_.text -match 'also used by wiki' }).Count -eq 1) ''
$r3 = [ordered]@{}; foreach ($k in $route.Keys) { $r3[$k] = $route[$k] }; $r3.auth = [ordered]@{ provider = 'authentik'; assessment = [ordered]@{ state = 'unavailable'; slug = 'dm-shop'; reason = 'authentik is not running'; inOutpost = $false } }
$na = & $plan 'unpublish' @{} @($r3)
Test-Condition 'authentik unreachable: a warning says its objects stay for now and nothing becomes reachable without sign-in; the step is still planned (and reported honestly when it fails)' (@($na.warnings | Where-Object { $_.id -eq 'authentik.unavailable' -and $_.message -match 'nothing becomes reachable without sign-in' }).Count -eq 1 -and @($na.steps | Where-Object { $_.kind -eq 'authentik' }).Count -eq 1 -and @((& $sec $na 'auth').items | Where-Object { $_.action -eq 'blocked' }).Count -eq 1) ''
$r4 = [ordered]@{}; foreach ($k in $route.Keys) { $r4[$k] = $route[$k] }; $r4.leftover = $true; $r4.hostnames = @()
$lo = & $plan 'unpublish' @{} @($r4)
Test-Condition 'retry: authentik cleanup left over from an earlier removal is offered without a route step' ((& $kinds $lo) -eq 'recovery-point,authentik' -and -not (& $sec $lo 'traefik')) (& $kinds $lo)
$r5 = [ordered]@{}; foreach ($k in $route.Keys) { $r5[$k] = $route[$k] }; $r5.cloudflare = [ordered]@{ connected = $false; tunnelName = ''; actions = @(); notes = @(); errors = @(); manualSteps = @('Delete the DNS record shop.example.test.', 'Remove the public hostname shop.example.test from the tunnel.') }
$nc = & $plan 'unpublish' @{} @($r5)
Test-Condition 'Cloudflare not connected: the manual steps are listed and a warning says they are not automatic' (@((& $sec $nc 'manual').items).Count -eq 2 -and @($nc.warnings | Where-Object { $_.id -eq 'cloudflare.not-connected' }).Count -eq 1) ''
$app2 = [pscustomobject]@{ id = 'registry:i-1'; name = 'Wiki'; kind = 'integrated'; project = 'wiki'; folder = ''; createdByManager = $false; protectedReason = ''; routeCount = 1; managedBy = 'Portainer'; instanceId = 'i-1' }
$ig = Get-AppRemovalPlanModel -App $app2 -Operation 'uninstall' -Options ([pscustomobject]@{}) -Containers @($web) -Routes @($route)
$igu = Get-AppRemovalPlanModel -App $app2 -Operation 'unpublish' -Options ([pscustomobject]@{}) -Containers @($web) -Routes @($route)
Test-Condition 'integrated: uninstall is refused with the owning tool named; unpublish removes the route and records the application as observed' (-not $ig.canApply -and @($ig.blockers | Where-Object { $_.message -match 'Portainer' }).Count -eq 1 -and $igu.canApply -and (& $kinds $igu) -eq 'recovery-point,route,authentik,integration') (& $kinds $igu)
Test-Condition 'unrelated findings: other services'' existing findings are only counted (17), never listed as warnings of this removal' ($un.unrelatedFindings -eq 17 -and -not @($un.warnings | Where-Object { $_.message -match 'other service' }).Count) ''
$ka = (& $plan 'unpublish' @{}).keyText; $kb = (& $plan 'unpublish' @{}).keyText; $kc = (& $plan 'uninstall' @{}).keyText
Test-Condition 'key: the same facts give the same preview key; another operation gives another' ($ka -eq $kb -and $ka -ne $kc) ''

$before = @([pscustomobject]@{ Level = 'Warning'; Service = 'nas'; Field = 'target.tlsSkipVerify'; Message = 'Certificate verification is disabled' }, [pscustomobject]@{ Level = 'Warning'; Service = 'pc'; Field = 'target.host'; Message = 'The Windows app must listen on 0.0.0.0' },
  [pscustomobject]@{ Level = 'Warning'; Service = 'shop'; Field = 'cloudflare.access'; Message = 'Public without authentication' })
$after = @($before[0], $before[1])
$s1 = Split-ChangeFindings $before $after @('shop')
Test-Condition 'findings: removing a service lists none of its own, counts the one it resolves, and keeps the others as existing' (-not @($s1.change).Count -and $s1.resolved -eq 1 -and @($s1.others).Count -eq 2 -and -not @($s1.others | Where-Object { -not $_.preExisting }).Count -and -not @($s1.introducedOthers).Count) ''
$after2 = @($before + [pscustomobject]@{ Level = 'Error'; Service = 'other'; Field = 'hostnames'; Message = "a.example.test is already routed by service 'shop'" } + [pscustomobject]@{ Level = 'Warning'; Service = 'shop'; Field = 'middlewares'; Message = 'default-headers is not applied' })
$s2 = Split-ChangeFindings $before $after2 @('shop')
Test-Condition 'findings: an issue of the changed service is new or existing; a mirror finding naming it counts as its own; an error elsewhere is counted for blocking' (@($s2.change | Where-Object { -not $_.preExisting }).Count -eq 2 -and @($s2.change | Where-Object { $_.preExisting }).Count -eq 1 -and $s2.otherErrors -eq 0) (ConvertTo-Json -Compress -Depth 4 $s2)

# ===== Part 2: authentik cleanup against an in-memory authentik =========================================================
Import-Module (Join-Path $repo 'lib\Authentik.psm1') -Force
$ak = Get-Module Authentik
$fake = @{ fail = $false; next = 100; calls = New-Object System.Collections.ArrayList
  providers = New-Object System.Collections.ArrayList; apps = New-Object System.Collections.ArrayList; bindings = New-Object System.Collections.ArrayList
  outpost = [pscustomobject]@{ pk = 'op1'; name = 'authentik Embedded Outpost'; managed = 'goauthentik.io/outposts/embedded'; providers = @(11, 12, 13, 99); config = [pscustomobject]@{ authentik_host = 'https://auth.example.test/'; authentik_host_browser = '' } }
  groups = @([pscustomobject]@{ pk = 'g-owners'; name = 'DTC owners' }) }
foreach ($p in @(@(11, 'dm-alpha'), @(12, 'dm-shared'), @(13, 'dm-handmade'), @(99, 'unrelated-provider'))) { $null = $fake.providers.Add([pscustomobject]@{ pk = $p[0]; name = $p[1]; mode = 'forward_single' }) }
foreach ($a in @(@('a1', 'dm-alpha', 11), @('a2', 'dm-shared', 12), @('a3', 'wiki-app', 12), @('a4', 'dm-handmade', 13), @('a5', 'other', 99))) { $null = $fake.apps.Add([pscustomobject]@{ pk = $a[0]; slug = $a[1]; name = $a[1]; provider = $a[2]; pbm_uuid = "pbm-$($a[0])" }) }
foreach ($b in @('pbm-a1', 'pbm-a5')) { $null = $fake.bindings.Add([pscustomobject]@{ pk = "b-$b"; target = $b; group = 'g-owners' }) }
$flows = @('default-provider-authorization-implicit-consent', 'default-provider-invalidation-flow', 'default-authentication-flow', 'default-invalidation-flow', 'default-source-authentication', 'default-source-enrollment', 'default-user-settings-flow') | ForEach-Object { [pscustomobject]@{ pk = "f-$_"; slug = $_; designation = 'x'; policybindingmodel_ptr_id = "p-$_" } }
& $ak { param($F, $Fl) $script:FakeAk = $F; $script:FakeFlows = $Fl } $fake $flows
& $ak {
  function script:Invoke-AkHttp {
    param([string]$Url, [string]$Method = 'GET', [string]$Token, $Body)
    $F = $script:FakeAk
    $path = ($Url -replace '^https?://[^/]+/api/v3', '')
    $null = $F.calls.Add("$Method $path")
    if ($F.fail) { return [pscustomobject]@{ Status = 500; Body = '{"detail":"server error"}' } }
    $list = { param($items) [pscustomobject]@{ Status = 200; Body = ([ordered]@{ pagination = @{ next = 0 }; results = @($items) } | ConvertTo-Json -Depth 8) } }
    $ok = { param($o) [pscustomobject]@{ Status = 200; Body = ($o | ConvertTo-Json -Depth 8) } }
    $p = $path -replace '\?.*$', ''
    $q = $(if ($path -match '\?(.*)$') { $Matches[1] } else { '' })
    $qv = { param($k) if ($q -match "(^|&)$k=([^&]*)") { [Uri]::UnescapeDataString($Matches[2]) } else { '' } }
    switch -Regex ("$Method $p") {
      '^GET /flows/instances/$' { return (& $list $script:FakeFlows) }
      '^GET /flows/bindings/$' { return (& $list @()) }
      '^GET /outposts/instances/$' { return (& $list @($F.outpost)) }
      '^PATCH /outposts/instances/op1/$' { $b = $Body; if ($b -is [System.Collections.IDictionary] -and $b.Contains('providers')) { $F.outpost.providers = @($b.providers | ForEach-Object { [int]$_ }) }; return (& $ok $F.outpost) }
      '^GET /admin/settings/$' { return (& $ok @{ default_user_change_email = $true }) }
      '^GET /sources/oauth/$' { return (& $list @()) }
      '^GET /core/users/me/$' { return (& $ok @{ user = @{ username = 'akadmin'; is_superuser = $true } }) }
      '^GET /admin/version/$' { return (& $ok @{ version_current = '2026.8.5' }) }
      '^GET /core/groups/$' { return (& $list @($F.groups)) }
      '^GET /providers/proxy/$' { $n = & $qv 'name'; return (& $list @($F.providers | Where-Object { $_.name -eq $n })) }
      '^DELETE /providers/proxy/(\d+)/$' { $pk = [int]$Matches[1]; foreach ($i in @($F.providers | Where-Object { $_.pk -eq $pk })) { $F.providers.Remove($i) }; return [pscustomobject]@{ Status = 204; Body = '' } }
      '^GET /core/applications/$' { $pv = & $qv 'provider'; return (& $list @($F.apps | Where-Object { -not $pv -or [string]$_.provider -eq $pv })) }
      '^GET /core/applications/([^/]+)/$' { $sl = $Matches[1]; $a = @($F.apps | Where-Object { $_.slug -eq $sl }); if ($a.Count) { return (& $ok $a[0]) }; return [pscustomobject]@{ Status = 404; Body = '{"detail":"Not found."}' } }
      '^DELETE /core/applications/([^/]+)/$' { $sl = $Matches[1]; foreach ($i in @($F.apps | Where-Object { $_.slug -eq $sl })) { $F.apps.Remove($i); foreach ($b in @($F.bindings | Where-Object { $_.target -eq $i.pbm_uuid })) { $F.bindings.Remove($b) } }; return [pscustomobject]@{ Status = 204; Body = '' } }
      '^GET /policies/bindings/$' { $t = & $qv 'target'; return (& $list @($F.bindings | Where-Object { $_.target -eq $t })) }
      default { return [pscustomobject]@{ Status = 501; Body = "{`"detail`":`"fake: $Method $p`"}" } }
    }
  }
}
$conn = New-AuthentikConnection -BaseUrl 'http://authentik.fake:9000' -Token 'fake'
$writes = { @($fake.calls | Where-Object { $_ -match '^(POST|PATCH|PUT|DELETE)' }) }
$aA = Get-AuthentikAppCleanupAssessment -Conn $conn -Service 'alpha' -Record ([pscustomobject]@{ applicationPk = 'a1'; providerPk = 11 })
$aS = Get-AuthentikAppCleanupAssessment -Conn $conn -Service 'shared' -Record ([pscustomobject]@{ applicationPk = 'a2'; providerPk = 12 })
$aH = Get-AuthentikAppCleanupAssessment -Conn $conn -Service 'handmade' -Record $null
$aM = Get-AuthentikAppCleanupAssessment -Conn $conn -Service 'alpha' -Record ([pscustomobject]@{ applicationPk = 'a1'; providerPk = 99 })
$aX = Get-AuthentikAppCleanupAssessment -Conn $conn -Service 'missing' -Record $null
Test-Condition 'authentik: dedicated (recorded by DTC, provider used by nothing else), with its outpost assignment and access rules' ($aA.state -eq 'dedicated' -and $aA.inOutpost -and $aA.bindings -eq 1) ($aA | ConvertTo-Json -Compress)
Test-Condition 'authentik: a provider another application uses is "shared"; objects DTC has no matching record of are "not-recorded"; nothing at all is "absent"' ($aS.state -eq 'shared' -and @($aS.otherApplications) -contains 'wiki-app' -and $aH.state -eq 'not-recorded' -and $aM.state -eq 'not-recorded' -and $aX.state -eq 'absent') "$($aS.state) $($aH.state) $($aM.state) $($aX.state)"
Test-Condition 'authentik: the assessment is read-only' (-not @(& $writes).Count) (@(& $writes) -join ' ')
$fake.fail = $true
$aF = Get-AuthentikAppCleanupAssessment -Conn $conn -Service 'alpha' -Record ([pscustomobject]@{ applicationPk = 'a1'; providerPk = 11 })
$aN = Get-AuthentikAppCleanupAssessment -Conn $null -Service 'alpha' -Record $null
$fake.fail = $false
Test-Condition 'authentik: an API failure or no connection is "unavailable" with the reason, never dedicated or absent' ($aF.state -eq 'unavailable' -and $aF.reason -match '500' -and $aN.state -eq 'unavailable' -and $aN.reason -match 'not connected') "$($aF.reason) | $($aN.reason)"
$null = Remove-AuthentikAppProtection -Conn $conn -Service 'alpha' -DeleteObjects
Test-Condition 'authentik: deleting a dedicated application removes only dm-alpha, its provider and access rule; the shared provider, other applications, their rules, groups and the outpost stay' (
  -not @($fake.apps | Where-Object { $_.slug -eq 'dm-alpha' }).Count -and -not @($fake.providers | Where-Object { $_.pk -eq 11 }).Count -and @($fake.apps).Count -eq 4 -and @($fake.providers).Count -eq 3 -and
  (@($fake.outpost.providers) -join ',') -eq '12,13,99' -and @($fake.bindings).Count -eq 1 -and @($fake.groups).Count -eq 1 -and -not @(@(& $writes) | Where-Object { $_ -match 'groups|users|flows' }).Count) (@(& $writes) -join ' ')
Remove-Module Authentik -Force

# ===== Part 3: live, behind the test Docker guard ========================================================================
if ($SkipDocker) { Add-Result 'SKIP' 'live removal' '-SkipDocker'; Finish }
if (-not (Get-DockerStatus).EngineRunning) { Add-Result 'SKIP' 'live removal' 'Docker engine not running'; Finish }
$freeGB = [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 2)
if ($freeGB -lt 2) { Add-Result 'SKIP' 'live removal' "only $freeGB GB of memory free (2 GB needed); nothing was started"; Finish }
$whoami = 'traefik/whoami:v1.12.0@sha256:c4717a8d1f0134a7444e24f881160e033991f23027c6c5a9a3f8fd22e70d1d44'
if ((Invoke-Docker image inspect $whoami).ExitCode -ne 0) { Add-Result 'SKIP' 'live removal' "image not present (never pulled): $whoami"; Finish }
$null = Invoke-TestOrphanSweep
$id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$prefix = "tpx-rm-$id"; $gammaP = "tpx-rmx-$id"; $stack = "$prefix-stack"; $network = "$stack-proxy"
Register-TestRun -Prefix $prefix -Suite 'Test-AppRemoval'; Register-TestRun -Prefix $gammaP -Suite 'Test-AppRemoval'
$work = Join-Path ([IO.Path]::GetTempPath()) $prefix; $gwork = Join-Path ([IO.Path]::GetTempPath()) $gammaP
New-Item -ItemType Directory -Force -Path $work, $gwork | Out-Null
$guardLog = Join-Path $work 'guard.log'
function Get-Snapshot { $m = @{}; foreach ($l in (Invoke-Docker ps -a --format '{{.Names}}').Output) { if ($l -and -not $l.StartsWith('tpx-') -and -not $l.StartsWith('tpm-') -and $l -notmatch '-validate-|-probe-') { $m[$l] = ((Invoke-Docker inspect $l --format '{{.Id}} {{.State.StartedAt}} {{.State.Status}}').Output -join '').Trim() } }; return $m }
function Exists([string]$Kind, [string]$Name) { return ((Invoke-Docker $Kind inspect $Name).ExitCode -eq 0) }
function Up([string]$Dir) { $r = Invoke-Docker compose --project-directory $Dir up -d; if ($r.ExitCode -ne 0) { throw "compose up failed in ${Dir}: $(@($r.Output) -join ' ')" } }
$prodBefore = Get-Snapshot
$ui = $null; $mock = $null; $guardPrev = $null
try {
  # --- Guard ---------------------------------------------------------------------------------------------------------
  $gdir = New-DockerGuard (Join-Path $work 'guard')
  $dec = { param($cl) Test-DockerGuardDecision $gdir $prefix $cl }
  Test-Condition 'guard: refuses changes to other containers, volumes, images and Compose projects; allows only this test''s objects' (
    (& $dec 'rm -f channels-dvr') -and (& $dec 'volume rm channels-dvr_config') -and (& $dec 'image rm fancybits/channels-dvr:latest') -and (& $dec 'compose --project-directory C:\Users\x\.docker\projects\channels-dvr down') -and
    (& $dec "compose --project-directory C:\Temp\$gammaP down") -and -not (& $dec "volume rm $prefix-alpha_data") -and -not (& $dec "image rm $prefix-img:1") -and -not (& $dec 'ps -a') -and -not (& $dec "compose --project-directory $work\apps\$prefix-alpha down")) ''

  # --- Fixtures (created directly by the test) ----------------------------------------------------------------------
  $inst = New-TestInstance -Repo $repo -Path (Join-Path $work 'instance') -StackName $stack -Subnet $TunnelSubnet
  $null = Invoke-Docker network create $network
  $null = Invoke-Docker create --name "$prefix-seed" $whoami
  $null = Invoke-Docker commit "$prefix-seed" "$prefix-img:1"
  $null = Invoke-Docker rm -f "$prefix-seed"
  $imgId = ((Invoke-Docker image inspect "$prefix-img:1" --format '{{.Id}}').Output -join '').Trim()
  $null = Invoke-Docker volume create "$prefix-shared"
  $null = Invoke-Docker create --name "$prefix-other" -v "$prefix-shared:/s" $whoami
  $media = Join-Path $work 'media'; New-Item -ItemType Directory -Force -Path $media | Out-Null; [IO.File]::WriteAllText((Join-Path $media 'recording.txt'), 'keep me')
  $apps = Join-Path $work 'apps'
  $mk = {
    param([string]$Project, [string]$Dir, [string]$Image, [string[]]$Volumes, [string]$VolumeDefs)
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $vl = $(if ($Volumes.Count) { "    volumes: [$(($Volumes | ForEach-Object { "'$_'" }) -join ', ')]`n" } else { '' })
    [IO.File]::WriteAllText((Join-Path $Dir 'compose.yaml'), "name: $Project`nservices:`n  web:`n    image: $Image`n    container_name: $Project-web`n    networks: [default, proxy]`n    mem_limit: 32m`n$($vl)networks:`n  proxy: { external: true, name: $network }`n$VolumeDefs")
    [IO.File]::WriteAllText((Join-Path $Dir 'README.md'), "Test application $Project")
    return [ordered]@{ project = $Project; appId = 'echo'; name = "Test $Project"; folder = $Dir; installedAt = (Get-Date -Format s); images = @($Image); origin = 'installed'; prepared = $true }
  }
  $alphaDir = Join-Path $apps "$prefix-alpha"
  $recA = & $mk "$prefix-alpha" $alphaDir "$prefix-img:1" @('data:/data', './config:/config', "$($media -replace '\\', '/'):/media", 'shared:/shared') "volumes:`n  data: {}`n  shared: { external: true, name: $prefix-shared }`n"
  New-Item -ItemType Directory -Force -Path (Join-Path $alphaDir 'config'), (Join-Path $alphaDir 'backups\20260101-000000') | Out-Null
  [IO.File]::WriteAllText((Join-Path $alphaDir 'config\settings.txt'), 'app settings'); [IO.File]::WriteAllText((Join-Path $alphaDir 'backups\20260101-000000\backup.json'), '{"app":"alpha"}')
  $recB = & $mk "$prefix-beta" (Join-Path $apps "$prefix-beta") $whoami @('data:/data') "volumes:`n  data: {}`n"
  $recG = & $mk $gammaP (Join-Path $gwork 'app') $whoami @() ''
  foreach ($d in @($alphaDir, (Join-Path $apps "$prefix-beta"), (Join-Path $gwork 'app'))) { Up $d }
  $null = Invoke-Docker run -d --name "$prefix-ext" --network $network --memory 32m $whoami
  [IO.File]::WriteAllText((Join-Path $inst 'config\apps.json'), (([ordered]@{ version = 1; apps = @($recA, $recB, $recG) } | ConvertTo-Json -Depth 6) + "`n"))

  # --- Manager under test, behind the guard ---------------------------------------------------------------------------
  $token = 'mockTok_' + [Guid]::NewGuid().ToString('N')
  $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token $token
  $startUi = {
    param([string]$GuardPrefix, [string]$Name)
    $prev = Use-DockerGuard $gdir $GuardPrefix $guardLog
    try { $s = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $inst -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work $Name)).FullName -ApiBase $mock.Base }
    finally { Restore-DockerGuard $prev }
    $null = Connect-WebUi $s
    return $s
  }
  $ui = & $startUi $prefix 'ui'
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $token }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/domains' @{ zoneIds = @('zone00000000000000000000000000001') }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/select' @{ accountId = 'acc0000000000000000000000000001'; tunnelId = '11111111-2222-3333-4444-555555555555' }
  $hn = { param($n) "$n-$id.example.test" }
  foreach ($r in @(@('alpha', "$prefix-alpha-web"), @('beta', "$prefix-beta-web"), @('gamma', "$gammaP-web"), @('ext', "$prefix-ext"))) {
    $c = Invoke-WebUiChange $ui @{ op = 'add'; name = $r[0]; service = @{ name = $r[0]; hostnames = @((& $hn $r[0])); middlewares = @('default-headers@file'); target = @{ type = 'docker'; host = $r[1]; port = 80; protocol = 'http' }; cloudflare = @{ publish = $true; access = $false } }; cloudflare = @{ automate = $true } }
    if (-not $c.Apply -or $c.Apply.Status -ne 200 -or -not $c.Apply.Data.ok) { throw "Could not publish $($r[0]): $(Short $c.Plan.Body) $(if ($c.Apply) { Short $c.Apply.Body })" }
  }
  # Unrelated routes with existing findings (an HTTPS LAN backend without verification, a Windows app reminder).
  $null = Invoke-WebUiChange $ui @{ op = 'add'; name = 'nas'; service = @{ name = 'nas'; hostnames = @((& $hn 'nas')); middlewares = @('default-headers@file'); target = @{ type = 'lan'; host = '192.0.2.10'; port = 5001; protocol = 'https'; tlsSkipVerify = $true }; cloudflare = @{ publish = $false; access = $false } }; cloudflare = @{ automate = $false } }
  $null = Invoke-WebUiChange $ui @{ op = 'add'; name = 'pcapp'; service = @{ name = 'pcapp'; hostnames = @((& $hn 'pcapp')); middlewares = @('default-headers@file'); target = @{ type = 'host'; host = 'host.docker.internal'; port = 18999; protocol = 'http' }; cloudflare = @{ publish = $false; access = $false } }; cloudflare = @{ automate = $false } }
  # alpha is protected by authentik (as a real protected route is), but no authentik runs here: its API is unreachable.
  $svcFile = Join-Path $inst 'config\services.json'
  $reg = [IO.File]::ReadAllText($svcFile) | ConvertFrom-Json
  foreach ($s in @($reg.services | Where-Object { $_.name -eq 'alpha' })) { $s | Add-Member -NotePropertyName auth -NotePropertyValue ([pscustomobject]@{ provider = 'authentik'; endpoint = 'http://authentik-server:9000' }) -Force }
  [IO.File]::WriteAllText($svcFile, (($reg | ConvertTo-Json -Depth 10) + "`n"))
  $dnsOf = { param($n) @((Get-MockState $mock).dns | Where-Object { $_.name -eq (& $hn $n) }).Count }
  $ingressOf = { param($n) @(@((Get-MockState $mock).configs.'11111111-2222-3333-4444-555555555555'.ingress) | Where-Object { [string](Get-Prop2x $_ 'hostname') -eq (& $hn $n) }).Count }
  function Get-Prop2x($o, $n) { if ($o -and $o.PSObject.Properties[$n]) { return $o.$n }; return $null }
  Test-Condition 'setup: four applications published through the Cloudflare mock (DNS record and tunnel hostname route each)' ((& $dnsOf 'alpha') -eq 1 -and (& $dnsOf 'gamma') -eq 1 -and (& $ingressOf 'beta') -eq 1 -and (& $ingressOf 'ext') -eq 1) ''

  # --- Contextual validation on Published Services --------------------------------------------------------------------
  $sp = Invoke-WebUi $ui POST '/api/services/plan' @{ op = 'remove'; name = 'beta'; cloudflare = @{ automate = $true; cleanup = $true } }
  $ctx = $sp.Data.context
  Test-Condition 'services: removing one route lists no findings of other services as its own; their existing findings are separate and marked existing' (
    $sp.Status -eq 200 -and -not @($ctx.change).Count -and @($ctx.others | Where-Object { $_.service -in 'nas', 'pcapp' }).Count -ge 2 -and -not @($ctx.others | Where-Object { -not $_.preExisting }).Count -and -not @($sp.Data.diagnostics | Where-Object { $_.subject -match 'nas|pcapp' }).Count) (Short ($ctx | ConvertTo-Json -Compress -Depth 5))

  # --- Unpublish alpha (authentik unreachable) --------------------------------------------------------------------------
  $p1 = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "dtc:$prefix-alpha"; operation = 'unpublish' }
  $sx = { param($p, $sid) @($p.Data.sections | Where-Object { $_.id -eq $sid })[0] }
  Test-Condition 'unpublish preview: DNS record and tunnel hostname route removed (the tunnel stays), container kept, authentik reported unreachable, other services only counted' (
    $p1.Status -eq 200 -and (& $sx $p1 'dns').items[0].action -eq 'remove' -and (& $sx $p1 'tunnel').items[0].detail -match 'tunnel itself stays' -and @((& $sx $p1 'containers').items | Where-Object { $_.action -eq 'keep' }).Count -eq 1 -and
    @($p1.Data.warnings | Where-Object { $_.id -eq 'authentik.unavailable' }).Count -eq 1 -and $p1.Data.unrelatedFindings -ge 2 -and -not (& $sx $p1 'data')) (Short $p1.Body 900)
  $bad = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "dtc:$prefix-alpha"; operation = 'unpublish'; key = 'stale'; confirm = $true }
  Test-Condition 'apply: a preview that no longer matches is refused (409) and nothing changes' ($bad.Status -eq 409 -and (& $dnsOf 'alpha') -eq 1) "$($bad.Status)"
  $a1 = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "dtc:$prefix-alpha"; operation = 'unpublish'; key = $p1.Data.key; confirm = $true }
  $st = { param($r, $k) @($r.Data.steps | Where-Object { $_.kind -eq $k } | ForEach-Object { $_.status }) -join ',' }
  $regNow = { [IO.File]::ReadAllText($svcFile) | ConvertFrom-Json }
  $appsNow = { @(([IO.File]::ReadAllText((Join-Path $inst 'config\apps.json')) | ConvertFrom-Json).apps | ForEach-Object { $_.project }) }
  Test-Condition 'unpublish: route, DNS record and tunnel route removed; the container keeps running; the application and its data stay' (
    $a1.Status -eq 200 -and (& $st $a1 'route') -eq 'done' -and -not @((& $regNow).services | Where-Object { $_.name -eq 'alpha' }).Count -and (& $dnsOf 'alpha') -eq 0 -and (& $ingressOf 'alpha') -eq 0 -and
    ((Invoke-Docker inspect "$prefix-alpha-web" --format '{{.State.Status}}').Output -join '') -eq 'running' -and (& $appsNow) -contains "$prefix-alpha" -and (Exists volume "$prefix-alpha_data")) (Short $a1.Body 900)
  Test-Condition 'unpublish: authentik being unreachable is reported as failed (not as success), with a retry offered' ((& $st $a1 'authentik') -eq 'failed' -and -not $a1.Data.ok -and $a1.Data.retry) (& $st $a1 'authentik')
  $idj = [IO.File]::ReadAllText((Join-Path $inst 'config\identity.json')) | ConvertFrom-Json
  Test-Condition 'retry: the unfinished authentik cleanup is recorded for this application' ([string]$idj.authentik.apps.alpha.pendingRemoval.app -eq "dtc:$prefix-alpha") ''
  $p1b = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "dtc:$prefix-alpha"; operation = 'unpublish' }
  Test-Condition 'retry: the next preview offers only the left-over authentik cleanup (no route step, nothing repeated)' ($p1b.Status -eq 200 -and (@($p1b.Data.steps | ForEach-Object { $_.kind }) -join ',') -eq 'recovery-point,authentik') (Short $p1b.Body 600)

  # --- Uninstall beta (data and images kept) ----------------------------------------------------------------------------
  $p2 = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "dtc:$prefix-beta"; operation = 'uninstall'; deleteData = $true; deleteImages = $true }
  Test-Condition 'uninstall preview: containers removed; data volume and the shared image kept; no typed confirmation' ($p2.Status -eq 200 -and -not $p2.Data.typedConfirmation -and @((& $sx $p2 'data').items | Where-Object { $_.action -eq 'keep' -and $_.text -eq "Volume $prefix-beta_data" }).Count -eq 1 -and
    -not @((& $sx $p2 'images').items | Where-Object { $_.action -eq 'delete' }).Count -and @((& $sx $p2 'containers').items | Where-Object { $_.action -eq 'remove' }).Count -eq 1) (Short $p2.Body 900)
  $a2 = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "dtc:$prefix-beta"; operation = 'uninstall'; deleteData = $true; deleteImages = $true; key = $p2.Data.key; confirm = $true }
  Test-Condition 'uninstall: route, DNS and container removed, record gone; data volume and image kept' ($a2.Status -eq 200 -and $a2.Data.ok -and -not (Exists container "$prefix-beta-web") -and (Exists volume "$prefix-beta_data") -and (Exists image $whoami) -and (& $dnsOf 'beta') -eq 0 -and -not ((& $appsNow) -contains "$prefix-beta")) (Short $a2.Body 900)

  # --- Remove everything for alpha (data and images) ---------------------------------------------------------------------
  $p3 = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "dtc:$prefix-alpha"; operation = 'everything'; deleteData = $true; deleteImages = $true }
  $dItems = @((& $sx $p3 'data').items)
  Test-Condition 'everything preview: exact data named - own volume and config folder deleted; shared volume, recordings folder and backups kept; dedicated image deleted' (
    $p3.Status -eq 200 -and $p3.Data.typedConfirmation -eq "$prefix-alpha" -and @($dItems | Where-Object { $_.action -eq 'delete' -and $_.text -eq "Volume $prefix-alpha_data" }).Count -eq 1 -and
    @($dItems | Where-Object { $_.action -eq 'delete' -and $_.text -match 'config$' }).Count -eq 1 -and @($dItems | Where-Object { $_.action -eq 'keep' -and $_.text -eq "Volume $prefix-shared" -and $_.detail -match "$prefix-other" }).Count -eq 1 -and
    @($dItems | Where-Object { $_.action -eq 'keep' -and $_.text -match 'media$' -and $_.detail -match 'never deleted' }).Count -eq 1 -and @($dItems | Where-Object { $_.text -match '^Backups' }).Count -eq 1 -and
    @((& $sx $p3 'images').items | Where-Object { $_.action -eq 'delete' }).Count -eq 1 -and @($p3.Data.warnings | Where-Object { $_.id -eq 'data.backup-kept' }).Count -eq 1) (Short (($dItems | ForEach-Object { "$($_.action):$($_.text)" }) -join ' | ') 900)
  $wrong = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "dtc:$prefix-alpha"; operation = 'everything'; deleteData = $true; deleteImages = $true; key = $p3.Data.key; confirm = $true; confirmText = 'alpha' }
  Test-Condition 'everything: without the exact project name typed nothing is deleted (400)' ($wrong.Status -eq 400 -and (Exists volume "$prefix-alpha_data") -and (Exists container "$prefix-alpha-web")) "$($wrong.Status)"
  $a3 = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "dtc:$prefix-alpha"; operation = 'everything'; deleteData = $true; deleteImages = $true; key = $p3.Data.key; confirm = $true; confirmText = "$prefix-alpha" }
  Test-Condition 'everything: container, own volume, config folder and dedicated image deleted' ($a3.Status -eq 200 -and -not (Exists container "$prefix-alpha-web") -and -not (Exists volume "$prefix-alpha_data") -and -not (Test-Path (Join-Path $alphaDir 'config')) -and -not (Exists image "$prefix-img:1")) (Short $a3.Body 1200)
  Test-Condition 'everything: shared volume, the other application''s container, the recordings folder, backups and the shared image are untouched' ((Exists volume "$prefix-shared") -and (Exists container "$prefix-other") -and (Test-Path (Join-Path $media 'recording.txt')) -and (Test-Path (Join-Path $alphaDir 'backups\20260101-000000\backup.json')) -and (Test-Path $alphaDir) -and (Exists image $whoami)) ''
  Test-Condition 'everything: authentik still unreachable -> reported failed; the application stays listed so the cleanup can be retried' ((& $st $a3 'authentik') -eq 'failed' -and (& $st $a3 'record') -eq 'not-run' -and (& $appsNow) -contains "$prefix-alpha" -and -not $a3.Data.ok) "$(& $st $a3 'authentik') / $(& $st $a3 'record')"

  # --- Partial failure and retry: the guard refuses the container removal of gamma ---------------------------------------
  $p4 = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "dtc:$gammaP"; operation = 'uninstall' }
  $a4 = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "dtc:$gammaP"; operation = 'uninstall'; key = $p4.Data.key; confirm = $true }
  Test-Condition 'partial failure: route and DNS removed, the refused container removal is reported failed and the record step is not run' ($a4.Status -eq 200 -and (& $st $a4 'route') -eq 'done' -and (& $st $a4 'containers') -eq 'failed' -and (& $st $a4 'record') -eq 'not-run' -and (& $dnsOf 'gamma') -eq 0 -and (Exists container "$gammaP-web") -and (& $appsNow) -contains $gammaP) (Short $a4.Body 900)
  $dnsDeletes = @(Get-MockRequests $mock | Where-Object { $_.method -eq 'DELETE' -and [string]$_.path -match '/dns_records/' }).Count
  Stop-TestServer $ui; $ui = $null
  $ui = & $startUi 'tpx-rm' 'ui2'
  $p5 = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "dtc:$gammaP"; operation = 'uninstall' }
  Test-Condition 'retry: the preview contains only what is left (containers and record), not the finished route' ($p5.Status -eq 200 -and (@($p5.Data.steps | ForEach-Object { $_.kind }) -join ',') -eq 'recovery-point,containers,record') (@($p5.Data.steps | ForEach-Object { $_.kind }) -join ',')
  $a5 = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "dtc:$gammaP"; operation = 'uninstall'; key = $p5.Data.key; confirm = $true }
  Test-Condition 'retry: completes; no Cloudflare record was deleted a second time' ($a5.Status -eq 200 -and $a5.Data.ok -and -not (Exists container "$gammaP-web") -and -not ((& $appsNow) -contains $gammaP) -and @(Get-MockRequests $mock | Where-Object { $_.method -eq 'DELETE' -and [string]$_.path -match '/dns_records/' }).Count -eq $dnsDeletes) (Short $a5.Body 600)

  # --- An application DTC did not install ---------------------------------------------------------------------------------
  $p6 = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "docker:$prefix-ext"; operation = 'uninstall' }
  Test-Condition 'not installed by DTC: uninstall is refused with the reason; unpublish is offered' ($p6.Status -eq 200 -and -not $p6.Data.canApply -and @($p6.Data.operations | Where-Object { $_.available } | ForEach-Object { $_.id }) -join ',' -eq 'unpublish' -and @($p6.Data.blockers | Where-Object { $_.message -match 'did not install' }).Count -eq 1) (Short $p6.Body 600)
  $p7 = Invoke-WebUi $ui POST '/api/apps/removal/plan' @{ app = "docker:$prefix-ext"; operation = 'unpublish' }
  $a7 = Invoke-WebUi $ui POST '/api/apps/removal/apply' @{ app = "docker:$prefix-ext"; operation = 'unpublish'; key = $p7.Data.key; confirm = $true }
  Test-Condition 'not installed by DTC: unpublish removes the route and DNS; the container keeps running' ($a7.Status -eq 200 -and $a7.Data.ok -and (& $dnsOf 'ext') -eq 0 -and ((Invoke-Docker inspect "$prefix-ext" --format '{{.State.Status}}').Output -join '') -eq 'running') (Short $a7.Body 600)

  # --- Nothing outside the test was touched ------------------------------------------------------------------------------
  $glog = @(if (Test-Path $guardLog) { Get-Content $guardLog })
  Test-Condition 'guard: the only refused Docker command was the deliberate one (gamma''s compose down)' ($glog.Count -ge 1 -and -not @($glog | Where-Object { $_ -notmatch [regex]::Escape($gammaP) }).Count) (($glog | Select-Object -First 5) -join ' | ')
} catch {
  Add-Result 'FAIL' 'live removal: unexpected error' "$($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
  Stop-TestServer $ui
  if ($mock) { try { New-Item -ItemType File -Force -Path $mock.StopFile | Out-Null } catch { } }
  foreach ($c in @(Invoke-TrDocker ps -a --format '{{.Names}}' | Where-Object { $_ -like "$prefix*" -or $_ -like "$gammaP*" })) { $null = Invoke-Docker rm -f $c }
  foreach ($v in @(Invoke-TrDocker volume ls -q | Where-Object { $_ -like "$prefix*" -or $_ -like "$gammaP*" })) { $null = Invoke-Docker volume rm $v }
  foreach ($n in @(Invoke-TrDocker network ls --format '{{.Name}}' | Where-Object { $_ -like "$prefix*" -or $_ -like "$gammaP*" })) { $null = Invoke-Docker network rm $n }
  if (Exists image "$prefix-img:1") { $null = Invoke-Docker image rm "$prefix-img:1" }
  Start-Sleep -Seconds 1
  foreach ($d in @($work, $gwork)) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue } }
  $left = @(Complete-TestRun $prefix) + @(Complete-TestRun $gammaP)
  $prodAfter = Get-Snapshot
  $changed = @($prodBefore.Keys | Where-Object { $prodAfter[$_] -ne $prodBefore[$_] })
  Test-Condition 'production: every other container keeps its ID, start time and state' (-not $changed.Count -and $prodAfter.Count -eq $prodBefore.Count) (($changed | Select-Object -First 5) -join ', ')
  Test-Condition 'cleanup: no test container, volume, network or folder is left' (-not @($left | Where-Object { $_ }).Count) (($left | Select-Object -First 5) -join ', ')
}
Finish
