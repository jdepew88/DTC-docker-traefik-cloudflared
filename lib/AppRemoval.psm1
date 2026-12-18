#requires -version 5.1
# Application removal (1.6.1): what Unpublish, Uninstall and Remove everything would touch, decided from facts only.
# Pure functions: no Docker, Cloudflare, authentik or file system call is made here. webui.ps1 gathers the facts
# (container inspect data, route plans, authentik assessment, folder links) and executes the steps in order.
#
# Rules (docs\app-removal.md):
#   - Only DTC-managed applications can be uninstalled; integrated, observed and outside-Docker applications can only be
#     unpublished (DTC owns the route, sign-in and publication it created, never their containers).
#   - The DTC stack (Traefik, cloudflared, socket proxy) and the identity provider are never removed here.
#   - Data and images are kept unless explicitly chosen; then only what is dedicated to the application is deleted:
#     a volume no other container uses and that DTC created; a bind-mounted folder inside the application's own folder
#     that no other container uses and that contains no link; an image no other container (in any state) uses.
#   - Folders outside the application's folder (media libraries, shares) and its backups folder are never deleted.
Set-StrictMode -Version 2.0

$script:Operations = [ordered]@{
  unpublish  = [ordered]@{ label = 'Unpublish'; title = 'Unpublish application'; summary = 'Removes its published addresses (Traefik route, DNS record, tunnel hostname route) and its sign-in protection. The application keeps running and its data stays.' }
  uninstall  = [ordered]@{ label = 'Uninstall'; title = 'Uninstall application'; summary = 'Unpublishes it and removes its containers. Its data and downloaded Docker images are kept, so it can be installed again with the same data.' }
  everything = [ordered]@{ label = 'Remove everything'; title = 'Remove everything'; summary = 'Uninstalls it and, only where you choose, permanently deletes its data, its unused Docker images and the sign-in resources created for it.' }
}

function Get-RmProp($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] } else { return $Default } }
  $p = $Object.PSObject.Properties[$Name]
  if ($p -and $null -ne $p.Value) { return $p.Value }
  return $Default
}

function Get-RemovalOperationInfo { return $script:Operations }

# Pure: the Windows path of a bind-mount source as Docker Desktop reports it, or '' when the folder lives inside the
# Docker VM (it is then not a Windows folder and is never deleted by DTC).
function ConvertFrom-DockerBindSource([string]$Source) {
  if (-not $Source) { return '' }
  if ($Source -match '^(?:/run/desktop/mnt/host|/host_mnt|/mnt)/([a-zA-Z])(?:/(.*))?$') {
    $rest = $(if ($Matches.Count -gt 2 -and $Matches[2]) { $Matches[2] -replace '/', '\' } else { '' })
    return ('{0}:\{1}' -f $Matches[1].ToUpperInvariant(), $rest).TrimEnd('\') + $(if (-not $rest) { '\' } else { '' })
  }
  if ($Source -match '^[A-Za-z]:[\\/]') { return ($Source -replace '/', '\').TrimEnd('\') }
  return ''
}

function ConvertTo-RmNormalPath([string]$Path) {
  if (-not $Path) { return '' }
  return (($Path -replace '/', '\').TrimEnd('\') + '\').ToLowerInvariant()
}

# Pure: $Child is $Parent or below it (case-insensitive, separator-aware: C:\a\bc is not inside C:\a\b).
function Test-RmPathInside([string]$Child, [string]$Parent, [switch]$Strict) {
  $c = ConvertTo-RmNormalPath $Child; $p = ConvertTo-RmNormalPath $Parent
  if (-not $c -or -not $p) { return $false }
  if ($Strict -and $c -eq $p) { return $false }
  return $c.StartsWith($p)
}

# Pure: the application's data. $Containers / $All: container facts (lib\ComposeLifecycle.psm1). $LinkedPaths: Windows
# folders (bind sources) that contain a junction or symbolic link somewhere below them (found by webui.ps1); such a
# folder is never deleted, because deleting through a link could reach data elsewhere. $FolderFiles: files DTC generated
# in the application's folder.
function Get-RemovalDataInventory {
  param([string]$Project, [string]$Folder, [bool]$CreatedByManager, [object[]]$Containers = @(), [object[]]$All = @(), [string[]]$LinkedPaths = @(), [string[]]$FolderFiles = @())
  $mine = @($Containers | ForEach-Object { [string](Get-RmProp $_ 'name' '') })
  $others = @($All | Where-Object { $mine -notcontains [string](Get-RmProp $_ 'name' '') })
  $volumes = New-Object System.Collections.ArrayList; $folders = New-Object System.Collections.ArrayList
  $vseen = @{}; $fseen = @{}
  $backups = $(if ($Folder) { Join-Path $Folder 'backups' } else { '' })
  foreach ($c in $Containers) {
    foreach ($m in @(Get-RmProp $c 'mounts' @())) {
      $type = [string](Get-RmProp $m 'type' '')
      if ($type -eq 'volume') {
        $name = [string](Get-RmProp $m 'name' ''); if (-not $name -or $vseen.ContainsKey($name)) { continue }; $vseen[$name] = $true
        $users = @($others | Where-Object { @(Get-RmProp $_ 'mounts' @() | Where-Object { [string](Get-RmProp $_ 'name' '') -eq $name }).Count } | ForEach-Object { [string]$_.name })
        $anonymous = [bool]($name -match '^[0-9a-f]{64}$')
        $ours = $CreatedByManager -and ($anonymous -or ($Project -and $name -like "$($Project)_*"))
        $reason = $(if ($users.Count) { "also used by $($users -join ', ')" } elseif (-not $CreatedByManager) { 'DTC did not create this application''s data (adopted)' } elseif (-not $ours) { 'not created for this application (its name does not carry the project name)' } else { '' })
        $null = $volumes.Add([ordered]@{ kind = 'volume'; name = $name; target = [string](Get-RmProp $m 'target' ''); anonymous = $anonymous; usedBy = [string]$c.name; sharedWith = @($users); deletable = (-not $reason); reason = $reason })
      } elseif ($type -eq 'bind') {
        $src = [string](Get-RmProp $m 'source' ''); $win = ConvertFrom-DockerBindSource $src
        $key = $(if ($win) { ConvertTo-RmNormalPath $win } else { $src })
        if (-not $key -or $fseen.ContainsKey($key)) { continue }; $fseen[$key] = $true
        $users = @($others | Where-Object { $o = $_; @(Get-RmProp $o 'mounts' @() | Where-Object { [string](Get-RmProp $_ 'type' '') -eq 'bind' -and $(
                  $ow = ConvertFrom-DockerBindSource ([string](Get-RmProp $_ 'source' ''))
                  if ($win -and $ow) { (Test-RmPathInside $ow $win) -or (Test-RmPathInside $win $ow) } else { [string](Get-RmProp $_ 'source' '') -eq $src }) }).Count } | ForEach-Object { [string]$_.name })
        $inside = [bool]($win -and $Folder -and (Test-RmPathInside $win $Folder -Strict))
        $linked = [bool]($win -and @($LinkedPaths | Where-Object { (Test-RmPathInside $_ $win) -or (Test-RmPathInside $win $_) }).Count)
        $reason = $(if (-not $win) { 'inside the Docker VM, not a Windows folder' }
          elseif ($backups -and (Test-RmPathInside $win $backups)) { 'the application''s backups are never deleted here' }
          elseif (-not $inside) { 'outside the application''s folder (for example media, recordings or a share): never deleted by DTC' }
          elseif ($users.Count) { "also used by $($users -join ', ')" }
          elseif (-not $CreatedByManager) { 'DTC did not create this application''s data (adopted)' }
          elseif ($linked) { 'contains a link to another location; delete it yourself if you are sure' }
          else { '' })
        $null = $folders.Add([ordered]@{ kind = 'folder'; path = $(if ($win) { $win } else { $src }); target = [string](Get-RmProp $m 'target' ''); readOnly = [bool](Get-RmProp $m 'readOnly' $false); usedBy = [string]$c.name; sharedWith = @($users); inside = $inside; deletable = (-not $reason); reason = $reason })
      }
    }
  }
  return [ordered]@{
    volumes = $volumes.ToArray(); folders = $folders.ToArray()
    files = @($FolderFiles | ForEach-Object { [ordered]@{ name = $_; deletable = $CreatedByManager; reason = $(if ($CreatedByManager) { '' } else { 'DTC did not create these files (adopted)' }) } })
    folder = $Folder; backupsFolder = $backups
  }
}

# Pure: the application's Docker images. $Images: @{ <imageId> = { id; refs (repo:tag or repo@digest); size } } from
# `docker image inspect`. An image is dedicated when no other container, running or stopped, uses the same image ID.
function Get-RemovalImageInventory {
  param([object[]]$Containers = @(), [object[]]$All = @(), [hashtable]$Images = @{})
  $mine = @($Containers | ForEach-Object { [string](Get-RmProp $_ 'name' '') })
  $others = @($All | Where-Object { $mine -notcontains [string](Get-RmProp $_ 'name' '') })
  $out = New-Object System.Collections.ArrayList; $seen = @{}
  foreach ($c in $Containers) {
    $id = [string](Get-RmProp $c 'imageId' ''); if (-not $id -or $seen.ContainsKey($id)) { continue }; $seen[$id] = $true
    $users = @($others | Where-Object { [string](Get-RmProp $_ 'imageId' '') -eq $id } | ForEach-Object { [string]$_.name })
    $info = $(if ($Images.ContainsKey($id)) { $Images[$id] } else { $null })
    $refs = @(@(Get-RmProp $info 'refs' @()) | Where-Object { $_ })
    $reason = $(if ($users.Count) { "also used by $(@($users | Select-Object -First 5) -join ', ')$(if ($users.Count -gt 5) { " and $($users.Count - 5) more" })" } elseif (-not $info) { 'no longer present' } elseif (-not $refs.Count) { 'has no name to remove it by' } else { '' })
    $null = $out.Add([ordered]@{ id = $id; image = [string](Get-RmProp $c 'image' ''); refs = $refs; size = [long](Get-RmProp $info 'size' 0); sharedWith = @($users); deletable = (-not $reason); reason = $reason })
  }
  return $out.ToArray()
}

# Pure: which operations the application's ownership permits. $App: { kind ('managed' | 'integrated' | 'observed' |
# 'external' | 'outside'); protectedReason; routes (count) }.
function Get-RemovalOperations($App) {
  $kind = [string](Get-RmProp $App 'kind' '')
  $protect = [string](Get-RmProp $App 'protectedReason' '')
  $routes = [int](Get-RmProp $App 'routeCount' 0)
  $managedOnly = $(switch ($kind) {
      'managed' { '' }
      'integrated' { "$([string](Get-RmProp $App 'managedBy' 'Another tool')) owns its containers: DTC removes only the route, sign-in and publication it created. Uninstall it where it was created." }
      'observed' { 'DTC only observes this application; it did not install it. Uninstall it where it was created.' }
      'outside' { 'It runs outside Docker (on Windows or another computer). DTC only routes to it.' }
      default { 'DTC did not install this application. Remove its containers where they were created (Docker Desktop, Compose, Portainer, Arcane).' } })
  $out = @()
  foreach ($k in $script:Operations.Keys) {
    $why = $(if ($protect) { $protect } elseif ($k -eq 'unpublish') { $(if ($routes -gt 0) { '' } else { 'It is not published by DTC (no route).' }) } else { $managedOnly })
    $out += [ordered]@{ id = $k; label = $script:Operations[$k].label; title = $script:Operations[$k].title; summary = $script:Operations[$k].summary; available = (-not $why); reason = $why }
  }
  return $out
}

# Pure: the effective options of an operation. Data and image deletion exist only for Remove everything and are off
# unless chosen; removing the dedicated sign-in resources is on by default only for Remove everything.
function Get-RemovalOptions([string]$Operation, $Requested) {
  $everything = ($Operation -eq 'everything')
  $auth = Get-RmProp $Requested 'removeAuth' $null
  return [ordered]@{
    deleteData = ($everything -and [bool](Get-RmProp $Requested 'deleteData' $false))
    deleteImages = ($everything -and [bool](Get-RmProp $Requested 'deleteImages' $false))
    removeAuth = $(if ($null -eq $auth) { $everything } else { [bool]$auth })
  }
}

function New-RmItem([string]$Action, [string]$Text, [string]$Detail = '', [bool]$Permanent = $false, [string]$Id = '') {
  return [ordered]@{ action = $Action; text = $Text; detail = $Detail; permanent = $Permanent; id = $Id }
}

# Pure: the removal plan shown before anything happens, and the ordered steps that carry it out.
#   $App: { id; name; kind; project; folder; createdByManager; protectedReason; routeCount; managedBy; record }
#   $Routes: per route { name; hostnames; files (Traefik files changed); cloudflare = { connected; actions; notes;
#     manualSteps; errors; tunnelName }; auth = { provider; assessment = { state; slug; reason; objects } } ; blockers }
#   $Data: Get-RemovalDataInventory; $Images: Get-RemovalImageInventory; $Credentials: { name; label } per stored
#   credential of the application (deleted only with its data).
function Get-AppRemovalPlanModel {
  param($App, [string]$Operation, $Options, [object[]]$Containers = @(), [object[]]$Routes = @(), $Data = $null, [object[]]$Images = @(), [object[]]$Credentials = @(),
    [object[]]$Networks = @(), [object[]]$Extra = @(), [bool]$HasBackup = $false, [int]$UnrelatedFindings = 0)
  $ops = @(Get-RemovalOperations $App)
  $op = @($ops | Where-Object { $_.id -eq $Operation })[0]
  if (-not $op) { throw "Unknown removal operation '$Operation'." }
  $o = Get-RemovalOptions $Operation $Options
  $blockers = New-Object System.Collections.ArrayList; $warnings = New-Object System.Collections.ArrayList
  if (-not $op.available) { $null = $blockers.Add([ordered]@{ id = 'operation.unavailable'; message = $op.reason; preExisting = $true }) }
  $uninstall = ($Operation -in 'uninstall', 'everything')
  $sections = New-Object System.Collections.ArrayList
  $steps = New-Object System.Collections.ArrayList
  $keep = New-Object System.Collections.ArrayList
  $add = { param($Id, $Title, $Items) if (@($Items).Count) { $null = $sections.Add([ordered]@{ id = $Id; title = $Title; items = @($Items) }) } }

  # Containers
  $cItems = @(foreach ($c in $Containers) {
      if ($uninstall) { New-RmItem 'remove' "$($c.name)$(if ($c.state -eq 'running') { ' (running: stopped first)' })" "Image $($c.image)" $false $c.name }
      else { New-RmItem 'keep' "$($c.name) keeps running" '' $false $c.name } })
  & $add 'containers' 'Containers' $cItems

  # Published addresses, Traefik and sign-in, per route
  $dnsItems = @(); $tunnelItems = @(); $traefikItems = @(); $authItems = @(); $accessItems = @(); $manual = @()
  foreach ($r in $Routes) {
    $hosts = @($r.hostnames)
    $leftover = [bool](Get-RmProp $r 'leftover' $false)
    if (-not $leftover) { $traefikItems += New-RmItem 'remove' "Route $($r.name) ($($hosts -join ', '))" ((@($r.files) | ForEach-Object { "traefik\dynamic\$_" }) -join ', ') $false $r.name }
    $cf = $r.cloudflare
    foreach ($a in @(Get-RmProp $cf 'actions' @())) {
      $kind = [string]$a.kind; $step = [string]$a.step
      $act = $(if ($kind -eq 'delete') { 'remove' } elseif ($kind -eq 'blocked') { 'blocked' } else { 'keep' })
      if ($step -eq 'dns') { $dnsItems += New-RmItem $act $a.summary $a.detail $false $a.hostname }
      elseif ($step -eq 'tunnel') {
        $t = [string](Get-RmProp $cf 'tunnelName' '')
        $tunnelItems += New-RmItem $act $a.summary $(if ($kind -eq 'delete') { "Only this hostname's route is removed from the tunnel$(if ($t) { " '$t'" }). The tunnel itself stays and keeps serving your other hostnames." } else { [string]$a.detail }) $false $a.hostname
      }
      elseif ($step -eq 'access') { $accessItems += New-RmItem $act $a.summary $a.detail $false $a.hostname }
    }
    foreach ($n in @(Get-RmProp $cf 'notes' @())) { if ($n -match 'not created by this tool|left alone') { $null = $keep.Add((New-RmItem 'keep' $n)) } }
    foreach ($e in @(Get-RmProp $cf 'errors' @())) { $null = $blockers.Add([ordered]@{ id = 'cloudflare.error'; message = "Cloudflare: $e"; resolution = 'Check the Cloudflare connection (Infrastructure > Cloudflare) and preview again.'; preExisting = $false }) }
    if (-not [bool](Get-RmProp $cf 'connected' $true)) {
      foreach ($m in @(Get-RmProp $cf 'manualSteps' @())) { $manual += New-RmItem 'manual' $m }
      if ([bool](Get-RmProp $r 'publish' $false)) { $null = $warnings.Add([ordered]@{ id = 'cloudflare.not-connected'; message = "DTC is not connected to Cloudflare, so the DNS record and tunnel hostname route of $($hosts -join ', ') cannot be removed automatically. The steps to do it in the Cloudflare dashboard are listed."; preExisting = $true }) }
    }
    foreach ($b in @(Get-RmProp $r 'blockers' @())) { $null = $blockers.Add($b) }
    $auth = Get-RmProp $r 'auth' $null
    if ($auth -and [string]$auth.provider -eq 'authentik') {
      $as = Get-RmProp $auth 'assessment' $null; $state = [string](Get-RmProp $as 'state' 'unavailable'); $slug = [string](Get-RmProp $as 'slug' '')
      if ($leftover) { $authItems += New-RmItem 'manual' "authentik cleanup left over from an earlier removal of route $($r.name)" 'The route is already gone; only authentik is cleaned up now.' $false $r.name }
      else { $authItems += New-RmItem 'remove' "Sign-in check (authentik ForwardAuth) on $($hosts -join ', ')" 'Removed together with the route, so the address never answers without sign-in.' $false $r.name }
      switch ($state) {
        'unavailable' {
          $authItems += New-RmItem 'blocked' "authentik application '$slug': not checked" ([string](Get-RmProp $as 'reason' 'authentik''s API cannot be reached.'))
          $null = $warnings.Add([ordered]@{ id = 'authentik.unavailable'; message = "authentik's API cannot be reached, so its objects for $($r.name) stay in authentik for now ($([string](Get-RmProp $as 'reason' ''))). The route is still removed, so nothing becomes reachable without sign-in. Retry later to clean up authentik."; preExisting = $true })
        }
        'absent' { $authItems += New-RmItem 'keep' "No authentik application '$slug' exists" }
        default {
          # A provider another authentik application also uses stays assigned: unassigning it would break that application.
          if ([bool](Get-RmProp $as 'inOutpost' $false) -and $state -ne 'shared') { $authItems += New-RmItem 'remove' "Unassign provider '$slug' from the authentik outpost" 'The outpost stops serving it; the outpost itself stays.' $false $slug }
          if ($state -eq 'dedicated' -and $o.removeAuth) {
            $authItems += New-RmItem 'remove' "Delete authentik application and proxy provider '$slug'" "Created by DTC for this route only.$(if ([int](Get-RmProp $as 'bindings' 0)) { " Its $([int]$as.bindings) access rule(s) go with it; the groups and users they name stay." })" $true $slug
          } elseif ($state -eq 'dedicated') {
            $null = $keep.Add((New-RmItem 'keep' "authentik application and provider '$slug' (created for this route; kept because you did not choose to remove sign-in resources)"))
          } else {
            $null = $keep.Add((New-RmItem 'keep' "authentik application '$slug': $([string](Get-RmProp $as 'reason' 'kept'))"))
          }
        }
      }
    }
  }
  & $add 'traefik' 'Traefik configuration' $traefikItems
  & $add 'dns' 'DNS records' $dnsItems
  & $add 'tunnel' 'Tunnel hostname routes' $tunnelItems
  & $add 'auth' 'Sign-in (authentik)' $authItems
  & $add 'access' 'Cloudflare Access' $accessItems
  & $add 'manual' 'Do this in the Cloudflare dashboard' $manual

  # Data, images and credentials
  $dataItems = @(); $deleteData = $o.deleteData -and $uninstall
  if ($Data) {
    foreach ($v in @($Data.volumes)) {
      $label = $(if ($v.anonymous) { "Anonymous volume of $($v.usedBy) at $($v.target)" } else { "Volume $($v.name)" })
      if ($deleteData -and $v.deletable) { $dataItems += New-RmItem 'delete' $label "Permanently deleted (mounted at $($v.target))." $true $v.name }
      elseif ($v.deletable) { $dataItems += New-RmItem 'keep' $label 'Kept.' $false $v.name }
      else { $dataItems += New-RmItem 'keep' $label "Kept: $($v.reason)." $false $v.name }
    }
    foreach ($f in @($Data.folders)) {
      if ($deleteData -and $f.deletable) { $dataItems += New-RmItem 'delete' "Folder $($f.path)" "Permanently deleted with everything in it (mounted at $($f.target))." $true $f.path }
      else { $dataItems += New-RmItem 'keep' "Folder $($f.path)" $(if ($f.deletable) { 'Kept.' } else { "Kept: $($f.reason)." }) $false $f.path }
    }
    $files = @($Data.files | ForEach-Object { $_.name })
    if ($files.Count) {
      if ($deleteData -and @($Data.files | Where-Object { $_.deletable }).Count) { $dataItems += New-RmItem 'delete' "Files DTC generated in $($Data.folder): $($files -join ', ')" 'Deleted. The folder itself is removed only when nothing else (for example backups) is left in it.' $true 'files' }
      else { $dataItems += New-RmItem 'keep' "Application folder $($Data.folder) ($($files -join ', '))" 'Kept.' }
    }
    if ($Data.backupsFolder -and $HasBackup) { $dataItems += New-RmItem 'keep' "Backups in $($Data.backupsFolder)" 'Never deleted here.' }
  }
  if ($uninstall) { & $add 'data' 'Application data' $dataItems }
  $credItems = @(foreach ($c in $Credentials) { if ($deleteData) { New-RmItem 'delete' "Stored credential: $($c.label)" 'It belongs to the deleted data.' $true $c.name } else { New-RmItem 'keep' "Stored credential: $($c.label)" 'Kept with the data.' $false $c.name } })
  if ($uninstall) { & $add 'credentials' 'Stored credentials' $credItems }
  $imgItems = @(foreach ($i in $Images) {
      $label = "Image $(@($i.refs + $i.image | Where-Object { $_ })[0])"
      if ($o.deleteImages -and $i.deletable) { New-RmItem 'delete' $label 'Deleted (it can be downloaded again).' $false $i.id }
      elseif ($i.deletable) { New-RmItem 'keep' $label 'Kept.' $false $i.id }
      else { New-RmItem 'keep' $label "Kept: $($i.reason)." $false $i.id } })
  if ($uninstall) { & $add 'images' 'Docker images' $imgItems }

  # Shared resources that stay
  foreach ($n in @($Networks)) { if ([string]$n.action -notmatch '^removed') { $null = $keep.Add((New-RmItem 'keep' "Network $($n.name)" ([string]$n.action))) } }
  $null = $keep.Add((New-RmItem 'keep' 'Docker, Traefik, cloudflared, the socket proxy and authentik (outpost, flows, users, groups, policies) are never changed by a removal.'))
  & $add 'kept' 'Left untouched' $keep.ToArray()

  # Steps, in execution order: routes first (the hostname stops answering), then authentik, then containers, then data.
  $step = { param($Kind, $Target, $Label, [bool]$Destructive = $false, $Extra2 = $null) $s = [ordered]@{ id = "$Kind`:$Target"; kind = $Kind; target = $Target; label = $Label; destructive = $Destructive }; if ($Extra2) { foreach ($k in $Extra2.Keys) { $s[$k] = $Extra2[$k] } }; $null = $steps.Add($s) }
  & $step 'recovery-point' 'config' 'Save a recovery point of the configuration'
  foreach ($r in @($Routes | Where-Object { -not [bool](Get-RmProp $_ 'leftover' $false) })) { & $step 'route' $r.name "Remove route $($r.name) and its Cloudflare records" $false @{ cloudflare = [bool](Get-RmProp $r.cloudflare 'connected' $false) } }
  foreach ($r in $Routes) {
    $auth = Get-RmProp $r 'auth' $null
    if ($auth -and [string]$auth.provider -eq 'authentik') {
      $state = [string](Get-RmProp (Get-RmProp $auth 'assessment' $null) 'state' 'unavailable')
      if ($state -ne 'absent') { & $step 'authentik' $r.name "Clean up authentik for $($r.name)" ($state -eq 'dedicated' -and $o.removeAuth) @{ deleteObjects = ($state -eq 'dedicated' -and $o.removeAuth) } }
    }
  }
  if ($Operation -eq 'unpublish' -and [string](Get-RmProp $App 'kind' '') -eq 'integrated') { & $step 'integration' ([string](Get-RmProp $App 'instanceId' '')) 'Record the application as observed (no DTC routes left)' }
  if ($uninstall) {
    & $step 'containers' ([string]$App.project) "Remove the containers of $($App.project)" $true
    if ($deleteData) {
      foreach ($v in @($Data.volumes | Where-Object { $_.deletable })) { & $step 'volume' $v.name "Delete volume $($v.name)" $true }
      foreach ($f in @($Data.folders | Where-Object { $_.deletable })) { & $step 'folder' $f.path "Delete folder $($f.path)" $true }
      if (@($Data.files | Where-Object { $_.deletable }).Count) { & $step 'files' ([string]$Data.folder) "Delete the files DTC generated in $($Data.folder)" $true }
      foreach ($c in $Credentials) { & $step 'credential' $c.name "Delete stored credential: $($c.label)" $true }
    }
    if ($o.deleteImages) { foreach ($i in @($Images | Where-Object { $_.deletable })) { & $step 'image' $i.id "Delete image $(@($i.refs)[0])" $false @{ refs = @($i.refs) } } }
    & $step 'record' ([string]$App.project) "Remove $($App.project) from DTC's application list"
  }

  # Findings for this removal only. Other services' existing findings are counted, not listed.
  foreach ($x in @($Extra)) { if ($x) { $null = $warnings.Add($x) } }
  if ($uninstall -and @($Containers | Where-Object { $_.state -eq 'running' }).Count) { $null = $warnings.Add([ordered]@{ id = 'containers.running'; severity = 'info'; message = 'Its running containers are stopped and removed.'; preExisting = $false }) }
  $permanent = @($steps | Where-Object { $_.kind -in 'volume', 'folder', 'files', 'credential' })
  if ($permanent.Count -and -not $HasBackup) { $null = $warnings.Add([ordered]@{ id = 'data.no-backup'; message = 'No DTC backup of this application exists. Deleted data cannot be recovered unless you have another backup.'; preExisting = $false }) }
  elseif ($permanent.Count) { $null = $warnings.Add([ordered]@{ id = 'data.backup-kept'; severity = 'info'; message = 'Its DTC backups are kept, but deleted data can only be restored from them or another backup.'; preExisting = $false }) }
  if ($uninstall -and @($steps | Where-Object { $_.kind -eq 'containers' }).Count -and -not @($Containers).Count) { $null = $warnings.Add([ordered]@{ id = 'containers.none'; severity = 'info'; message = 'No container of this application exists any more; only its record and the chosen data are removed.'; preExisting = $true }) }

  $typed = $(if ($permanent.Count) { [string]$App.project } else { '' })
  $keyText = (@($steps | ForEach-Object { "$($_.id)|$($_.destructive)" }) + @($sections | ForEach-Object { $s = $_; @($s.items | ForEach-Object { "$($s.id)|$($_.action)|$($_.text)" }) })) -join "`n"
  return [ordered]@{
    app = [ordered]@{ id = $App.id; name = $App.name; kind = $App.kind; project = [string](Get-RmProp $App 'project' ''); folder = [string](Get-RmProp $App 'folder' '') }
    operation = $Operation; operations = $ops; options = $o
    sections = $sections.ToArray(); steps = $steps.ToArray(); blockers = $blockers.ToArray(); warnings = $warnings.ToArray()
    unrelatedFindings = $UnrelatedFindings
    permanent = [bool]$permanent.Count; typedConfirmation = $typed
    canApply = (-not $blockers.Count -and @($steps | Where-Object { $_.kind -ne 'recovery-point' }).Count -gt 0)
    keyText = $keyText
  }
}

# Pure: findings of one service change, split for the preview. $Before / $After: validation issues of the registry
# before and after the change; $Names: the services this change touches. Returns the findings of this change (each
# marked new or existing), the number of findings it resolves, and the unchanged findings of other services.
function Split-ChangeFindings([object[]]$Before = @(), [object[]]$After = @(), [string[]]$Names = @()) {
  $key = { param($i) "$([string](Get-RmProp $i 'Service' ''))|$([string](Get-RmProp $i 'Field' ''))|$([string](Get-RmProp $i 'Message' ''))" }
  $mineOf = { param($i) $svc = [string](Get-RmProp $i 'Service' ''); $msg = [string](Get-RmProp $i 'Message' ''); ($Names -contains $svc) -or @($Names | Where-Object { $_ -and $msg -match "service '$([regex]::Escape($_))'" }).Count -gt 0 }
  $beforeKeys = @{}; foreach ($i in @($Before | Where-Object { $_ })) { $beforeKeys[(& $key $i)] = $true }
  $afterKeys = @{}; foreach ($i in @($After | Where-Object { $_ })) { $afterKeys[(& $key $i)] = $true }
  $change = @(); $others = @()
  foreach ($i in @($After | Where-Object { $_ })) {
    $entry = [ordered]@{ service = [string](Get-RmProp $i 'Service' ''); level = [string](Get-RmProp $i 'Level' ''); field = [string](Get-RmProp $i 'Field' ''); message = [string](Get-RmProp $i 'Message' ''); preExisting = $beforeKeys.ContainsKey((& $key $i)) }
    if (& $mineOf $i) { $change += $entry } else { $others += $entry }
  }
  $resolved = @($Before | Where-Object { $_ -and (& $mineOf $_) -and -not $afterKeys.ContainsKey((& $key $_)) }).Count
  return [ordered]@{ change = $change; resolved = $resolved; others = $others; otherErrors = @($others | Where-Object { $_.level -eq 'Error' }).Count
    introducedOthers = @($others | Where-Object { -not $_.preExisting }) }
}

Export-ModuleMember -Function Get-RemovalOperationInfo, ConvertFrom-DockerBindSource, Test-RmPathInside, Get-RemovalDataInventory, Get-RemovalImageInventory, Get-RemovalOperations, Get-RemovalOptions, Get-AppRemovalPlanModel, Split-ChangeFindings
