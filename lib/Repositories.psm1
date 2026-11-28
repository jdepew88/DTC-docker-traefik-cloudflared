#requires -version 5.1
# Application repositories: one adapter interface over every place an application can come from (the DTC Verified
# catalog, LinuxServer.io, Docker Hub, GitHub, Unraid templates, OCI registries, pasted Compose files and plain image
# references), a lightweight metadata cache, verification classes, bundles and resource estimates.
#
# Architecture rules this module keeps:
#   - Metadata only. A repository refresh downloads a small index (JSON) into the deployment's cache folder; it never
#     pulls an image, creates an application folder or changes Docker. Images are pulled only by an approved apply.
#   - One execution path. Every adapter produces the same DTC manifest (schema 1). Curated entries are installed from
#     catalog\apps; everything else becomes an 'imported' draft that the provisioning engine (/api/provision/*) reviews
#     (lib\ProvisionPolicy.psm1), plans, asks approval for, applies with a journal and rolls back.
#   - External content is untrusted data. Fetching goes through lib\SafeFetch.psm1 (allow-list, public addresses only,
#     re-checked redirects, size limits). Descriptions and documentation are displayed, never interpreted as
#     instructions; nothing from a repository is executed.
Set-StrictMode -Version 2.0

# --- Adapter registry -------------------------------------------------------------------------------------------------

# Capabilities every adapter is described by. 'yes' = supported, 'partial' = supported with stated gaps, 'no' = not
# supported (shown as such in the interface and to agents, never silently emulated).
$script:Capabilities = @('search', 'browse', 'resolveUrl', 'metadata', 'templates', 'validate', 'versions', 'preview', 'refresh')

$script:Adapters = @(
  [ordered]@{ id = 'dtc-verified'; name = 'DTC Verified Catalog'; layer = 'C'; trust = 'curated'; builtIn = $true
    description = 'Curated recipes shipped with DTC: pinned images, reviewed settings, compatibility notes and test evidence.'
    capabilities = [ordered]@{ search = 'yes'; browse = 'yes'; resolveUrl = 'partial'; metadata = 'yes'; templates = 'yes'; validate = 'yes'; versions = 'yes'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ resolveUrl = 'A pasted link that matches a catalog entry (by name, alias or image) is answered with the catalog entry.'; refresh = 'Updated with DTC releases (or a future separately downloadable recipe collection), not from the network.' } }
  [ordered]@{ id = 'linuxserver'; name = 'LinuxServer.io'; layer = 'D'; trust = 'external'; builtIn = $false
    description = 'About 220 container images maintained by LinuxServer.io, read from their documented API (api.linuxserver.io, /api/v1/images).'
    capabilities = [ordered]@{ search = 'yes'; browse = 'yes'; resolveUrl = 'yes'; metadata = 'yes'; templates = 'partial'; validate = 'yes'; versions = 'yes'; preview = 'yes'; refresh = 'yes' }
    notes = [ordered]@{ templates = 'Generated from the structured parameters LinuxServer.io publishes (environment, volumes, ports, devices, capabilities). Application-specific setup is linked, never guessed; Docker Mods are not added automatically.'; versions = 'The current version and the documented tags; the chosen tag is pinned to its digest when the draft is created.' } }
  [ordered]@{ id = 'dockerhub'; name = 'Docker Hub'; layer = 'D'; trust = 'external'; builtIn = $false
    description = 'Repository pages and image names on hub.docker.com.'
    capabilities = [ordered]@{ search = 'no'; browse = 'no'; resolveUrl = 'yes'; metadata = 'yes'; templates = 'partial'; validate = 'yes'; versions = 'yes'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ templates = 'Only when the image documentation contains a Compose file; otherwise a single-container draft from the image configuration, with open questions.'; search = 'Not implemented: paste a repository link or an image name.' } }
  [ordered]@{ id = 'github'; name = 'GitHub'; layer = 'D'; trust = 'external'; builtIn = $false
    description = 'Repositories and Compose files on github.com.'
    capabilities = [ordered]@{ search = 'no'; browse = 'no'; resolveUrl = 'yes'; metadata = 'yes'; templates = 'yes'; validate = 'yes'; versions = 'partial'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ versions = 'The branch or tag in the link; images are pinned by digest.' } }
  [ordered]@{ id = 'unraid'; name = 'Unraid Community Apps'; layer = 'D'; trust = 'external'; builtIn = $false
    description = 'Unraid template XML files (raw links on GitHub, or pasted).'
    capabilities = [ordered]@{ search = 'no'; browse = 'no'; resolveUrl = 'partial'; metadata = 'yes'; templates = 'yes'; validate = 'yes'; versions = 'partial'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ resolveUrl = 'Template links (.xml) only; ca.unraid.net pages are not parsed.' } }
  [ordered]@{ id = 'oci'; name = 'OCI registries (GHCR, Quay, lscr.io, others)'; layer = 'D'; trust = 'external'; builtIn = $false
    description = 'Image references on any OCI-compatible registry the importer allows.'
    capabilities = [ordered]@{ search = 'no'; browse = 'no'; resolveUrl = 'yes'; metadata = 'partial'; templates = 'no'; validate = 'yes'; versions = 'yes'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ metadata = 'Image labels only (source, license, description).'; templates = 'A registry has no deployment template: the draft is built from the image configuration and asks for every setting it cannot know.' } }
  [ordered]@{ id = 'compose'; name = 'Custom Docker Compose'; layer = 'D'; trust = 'custom'; builtIn = $true
    description = 'A pasted Compose file (and up to three override files).'
    capabilities = [ordered]@{ search = 'no'; browse = 'no'; resolveUrl = 'no'; metadata = 'partial'; templates = 'yes'; validate = 'yes'; versions = 'no'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ metadata = 'Only what the file and the optional project link say.' } }
  [ordered]@{ id = 'image'; name = 'Direct image reference'; layer = 'D'; trust = 'custom'; builtIn = $true
    description = 'A plain image name such as ghcr.io/owner/app:1.0.'
    capabilities = [ordered]@{ search = 'no'; browse = 'no'; resolveUrl = 'yes'; metadata = 'partial'; templates = 'no'; validate = 'yes'; versions = 'yes'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ templates = 'Single container from the image configuration.' } }
  [ordered]@{ id = 'awesome-selfhosted'; name = 'awesome-selfhosted'; layer = 'D'; trust = 'external'; builtIn = $false
    description = 'Entries of the awesome-selfhosted-data directory.'
    capabilities = [ordered]@{ search = 'no'; browse = 'no'; resolveUrl = 'yes'; metadata = 'yes'; templates = 'partial'; validate = 'yes'; versions = 'no'; preview = 'yes'; refresh = 'no' }
    notes = [ordered]@{ templates = 'Follows the entry to its source repository when that repository publishes a Compose file.' } }
)

function Get-RpProp($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] } else { return $Default } }
  $p = $Object.PSObject.Properties[$Name]
  if ($p -and $null -ne $p.Value) { return $p.Value }
  return $Default
}

function Get-RpSha256([string]$Text) { $sha = [Security.Cryptography.SHA256]::Create(); try { return (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $sha.Dispose() } }

function Get-RepositoryAdapters { return @($script:Adapters | ForEach-Object { $a = [ordered]@{}; foreach ($k in $_.Keys) { $a[$k] = $_[$k] }; $a }) }
function Get-RepositoryCapabilityNames { return $script:Capabilities }

# Pure: whether an adapter supports a capability ('yes', 'partial' or 'no'; unknown adapters and capabilities are 'no').
function Get-RepositoryCapability([string]$AdapterId, [string]$Capability) {
  $a = @($script:Adapters | Where-Object { $_.id -eq $AdapterId })
  if (-not $a.Count) { return 'no' }
  return [string](Get-RpProp $a[0].capabilities $Capability 'no')
}

# Pure: the adapter a pasted link or image reference belongs to (LinuxServer.io links win over the generic Docker Hub,
# GitHub and registry adapters, because their metadata is structured). Returns { adapter; reference } or $null.
function Resolve-RepositoryReference([string]$Text) {
  $t = ([string]$Text).Trim()
  if (-not $t) { return $null }
  $ls = Resolve-LinuxServerReference $t
  if ($ls) { return [ordered]@{ adapter = 'linuxserver'; reference = $ls } }
  $k = Get-AppSourceKind $t
  $map = @{ dockerhub = 'dockerhub'; image = 'image'; 'github-repo' = 'github'; 'github-file' = 'github'; 'unraid-xml' = 'unraid'; 'unraid-ca' = 'unraid'; directory = 'awesome-selfhosted' }
  if ($map.ContainsKey([string]$k.Kind)) {
    $id = $map[[string]$k.Kind]
    if ($id -eq 'image') { $r = ConvertTo-ImageReference $k.Image; if ($r.Registry -ne 'docker.io') { $id = 'oci' } }
    return [ordered]@{ adapter = $id; reference = [ordered]@{ kind = [string]$k.Kind; url = [string]$k.Url } }
  }
  return $null
}

# --- Repository settings and cache -----------------------------------------------------------------------------------

$script:DefaultSettings = [ordered]@{ linuxserver = [ordered]@{ enabled = $true; cacheHours = 24 } }
$script:LinuxServerApi = 'https://api.linuxserver.io/api/v1/images?include_config=true&include_deprecated=true'
$script:LinuxServerMaxBytes = 4MB

function Get-RepositorySettingsPath($Settings) { return (Join-Path $Settings.InstallPath 'config\repositories.json') }

# Repository preferences of a deployment (config\repositories.json, optional): which external repositories are
# enabled and how long their cached index stays fresh. Missing or invalid values fall back to the defaults.
function Get-RepositorySettings($Settings) {
  $s = [ordered]@{ linuxserver = [ordered]@{ enabled = $true; cacheHours = 24 } }
  $p = Get-RepositorySettingsPath $Settings
  if (Test-Path -LiteralPath $p) {
    try {
      $j = [IO.File]::ReadAllText($p) | ConvertFrom-Json
      $ls = Get-RpProp $j 'linuxserver' $null
      if ($ls) {
        $e = Get-RpProp $ls 'enabled' $null; if ($e -is [bool]) { $s.linuxserver.enabled = $e }
        $h = Get-RpProp $ls 'cacheHours' $null; if ($null -ne $h -and [double]$h -ge 1 -and [double]$h -le 720) { $s.linuxserver.cacheHours = [double]$h }
      }
    } catch { }
  }
  return $s
}

function Save-RepositorySettings($Settings, $Values) {
  $cur = Get-RepositorySettings $Settings
  $ls = Get-RpProp $Values 'linuxserver' $null
  if ($ls) {
    $e = Get-RpProp $ls 'enabled' $null; if ($null -ne $e) { $cur.linuxserver.enabled = [bool]$e }
    $h = Get-RpProp $ls 'cacheHours' $null
    if ($null -ne $h) { if ([double]$h -lt 1 -or [double]$h -gt 720) { throw 'The cache lifetime must be between 1 and 720 hours.' }; $cur.linuxserver.cacheHours = [double]$h }
  }
  $p = Get-RepositorySettingsPath $Settings
  $dir = Split-Path -Parent $p; if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
  [IO.File]::WriteAllText($p, ($cur | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
  return $cur
}

# The cache lives in the deployment (never in the installation package): <install>\cache\repositories\<id>.json.
function Get-RepositoryCacheDir($Settings) { return (Join-Path $Settings.InstallPath 'cache\repositories') }
function Get-RepositoryCachePath($Settings, [string]$AdapterId) { return (Join-Path (Get-RepositoryCacheDir $Settings) "$AdapterId.json") }

function Read-RepositoryCache($Settings, [string]$AdapterId) {
  $p = Get-RepositoryCachePath $Settings $AdapterId
  if (-not (Test-Path -LiteralPath $p)) { return $null }
  try { return ([IO.File]::ReadAllText($p) | ConvertFrom-Json) } catch { return $null }
}

function Write-RepositoryCache($Settings, [string]$AdapterId, $Cache) {
  $dir = Get-RepositoryCacheDir $Settings
  if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
  $p = Get-RepositoryCachePath $Settings $AdapterId
  $tmp = "$p.tmp"
  [IO.File]::WriteAllText($tmp, ($Cache | ConvertTo-Json -Depth 12 -Compress), (New-Object Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $tmp -Destination $p -Force
}

# Pure: freshness of a cache entry. { fetchedAt; ageHours; stale; never }.
function Get-CacheFreshness($Cache, [double]$CacheHours, [datetime]$Now = (Get-Date).ToUniversalTime()) {
  $raw = Get-RpProp $Cache 'fetchedAt' ''
  if (-not $raw) { return [ordered]@{ fetchedAt = ''; ageHours = $null; stale = $true; never = $true } }
  if ($raw -is [datetime]) { $t = $raw.ToUniversalTime() } else { $t = [datetime]::Parse([string]$raw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) }
  $at = $t.ToString('yyyy-MM-ddTHH:mm:ssZ')
  $age = [Math]::Round(($Now - $t).TotalHours, 1)
  return [ordered]@{ fetchedAt = $at; ageHours = $age; stale = ($age -gt $CacheHours); never = $false }
}

# --- LinuxServer.io ----------------------------------------------------------------------------------------------------

# LinuxServer.io categories (free text, comma-separated) -> DTC categories and catalog sections.
$script:LsCategoryMap = [ordered]@{
  'download' = @('downloading', 'downloading'); 'usenet' = @('downloading', 'downloading'); 'torrent' = @('downloading', 'downloading'); 'indexer' = @('downloading', 'downloading')
  'media request' = @('media', 'downloading'); 'media management' = @('media', 'downloading'); 'media server' = @('media', 'media'); 'music' = @('media', 'media'); 'audio' = @('media', 'media'); 'books' = @('media', 'media'); 'video' = @('media', 'media'); 'photo' = @('photos', 'storage'); 'media' = @('media', 'media')
  'dns' = @('networking', 'infrastructure'); 'network' = @('networking', 'infrastructure'); 'vpn' = @('networking', 'identity'); 'remote' = @('tools', 'identity'); 'desktop' = @('tools', 'identity')
  'monitor' = @('monitoring', 'infrastructure'); 'dashboard' = @('dashboard', 'infrastructure'); 'administration' = @('management', 'infrastructure'); 'docker' = @('management', 'infrastructure'); 'backup' = @('management', 'infrastructure')
  'auth' = @('authentication', 'identity'); 'password' = @('passwords', 'storage'); 'file' = @('files', 'storage'); 'cloud' = @('files', 'storage'); 'sync' = @('files', 'storage'); 'document' = @('productivity', 'storage'); 'finance' = @('productivity', 'storage')
  'programming' = @('development', 'development'); 'development' = @('development', 'development'); 'ide' = @('development', 'development'); 'automation' = @('automation', 'development'); 'chat' = @('communication', 'development'); 'communication' = @('communication', 'development')
  'home automation' = @('automation', 'household'); 'recipe' = @('productivity', 'household'); 'household' = @('productivity', 'household'); 'camera' = @('surveillance', 'household'); 'games' = @('games', 'media'); 'gaming' = @('games', 'media')
}

function ConvertTo-LsCategory([string]$Category) {
  $c = $Category.ToLowerInvariant()
  foreach ($k in $script:LsCategoryMap.Keys) { if ($c.Contains($k)) { return [ordered]@{ category = $script:LsCategoryMap[$k][0]; section = $script:LsCategoryMap[$k][1] } } }
  return [ordered]@{ category = 'tools'; section = 'infrastructure' }
}

$script:LsName = '^[a-z0-9][a-z0-9._-]{0,63}$'

# Pure: the LinuxServer.io image a pasted text refers to, or $null. Documented forms:
#   https://docs.linuxserver.io/images/docker-<name>/ (and /deprecated_images/docker-<name>/)
#   https://github.com/linuxserver/docker-<name>[/...]
#   https://hub.docker.com/r/linuxserver/<name>[/...]
#   lscr.io/linuxserver/<name>[:tag], ghcr.io/linuxserver/<name>[:tag], linuxserver/<name>[:tag] (Docker Hub)
#   https://lscr.io/linuxserver/<name>, https://github.com/orgs/linuxserver/packages/container/package/<name>
# www.linuxserver.io/our-images is the list of all images and has no page per image: it opens the browser instead.
# Returns { name; tag; form; url }.
function Resolve-LinuxServerReference([string]$Text) {
  $t = ([string]$Text).Trim()
  if ($t.Length -gt 512) { return $null }
  $r = { param($n, $tag, $form) if ($n -notmatch $script:LsName) { return $null }; [ordered]@{ name = $n.ToLowerInvariant(); tag = $tag; form = $form; url = $t } }
  if ($t -match '^https://docs\.linuxserver\.io/(images|deprecated_images)/docker-([A-Za-z0-9._-]+?)/?(?:[?#].*)?$') { return (& $r $Matches[2] '' 'documentation') }
  if ($t -match '^https://github\.com/linuxserver/docker-([A-Za-z0-9._-]+?)(?:\.git)?(?:/.*)?$') { return (& $r $Matches[1] '' 'github') }
  if ($t -match '^https://github\.com/orgs/linuxserver/packages/container/package/([A-Za-z0-9._-]+?)/?(?:[?#].*)?$') { return (& $r $Matches[1] '' 'ghcr-page') }
  if ($t -match '^https://hub\.docker\.com/r/linuxserver/([A-Za-z0-9._-]+?)/?(?:[/?#].*)?$') { return (& $r $Matches[1] '' 'dockerhub') }
  if ($t -match '^https://lscr\.io/linuxserver/([A-Za-z0-9._-]+?)/?$') { return (& $r $Matches[1] '' 'lscr-page') }
  if ($t -match '^(?:(lscr\.io|ghcr\.io|docker\.io)/)?linuxserver/([a-z0-9][a-z0-9._-]*)(?::([A-Za-z0-9_][A-Za-z0-9_.-]{0,127}))?$') {
    $form = $(if ($Matches[1]) { $Matches[1] } else { 'docker.io' })
    $tag = $(if ($Matches.Count -gt 3 -and $Matches[3]) { $Matches[3] } else { '' })
    return (& $r $Matches[2] $tag $form)
  }
  return $null
}

# Pure: one image of the LinuxServer.io API as the compact form DTC caches and shows. Unknown or missing fields stay
# empty; nothing is inferred.
function ConvertFrom-LinuxServerImage($Image) {
  $name = [string](Get-RpProp $Image 'name' '')
  if ($name -notmatch $script:LsName) { return $null }
  $cat = [string](Get-RpProp $Image 'category' '')
  $map = ConvertTo-LsCategory $cat
  $archMap = @{ x86_64 = 'linux/amd64'; amd64 = 'linux/amd64'; arm64 = 'linux/arm64'; aarch64 = 'linux/arm64'; armhf = 'linux/arm/v7'; riscv64 = 'linux/riscv64' }
  $arch = @(@(Get-RpProp $Image 'architectures' @()) | ForEach-Object { $a = [string](Get-RpProp $_ 'arch' ''); if ($archMap.ContainsKey($a)) { $archMap[$a] } elseif ($a) { $a } } | Select-Object -Unique)
  $https = { param($u) $s = [string]$u; if ($s -match '^https://[^\s"<>]+$') { $s } else { '' } }
  $cfg = Get-RpProp $Image 'config' $null
  $c = [ordered]@{}
  if ($cfg) {
    $c.env = @(@(Get-RpProp $cfg 'env_vars' @()) | ForEach-Object { [ordered]@{ name = [string](Get-RpProp $_ 'name' ''); value = [string](Get-RpProp $_ 'value' ''); desc = [string](Get-RpProp $_ 'desc' ''); optional = [bool](Get-RpProp $_ 'optional' $false) } } | Where-Object { $_.name })
    $c.volumes = @(@(Get-RpProp $cfg 'volumes' @()) | ForEach-Object { [ordered]@{ path = [string](Get-RpProp $_ 'path' ''); hostPath = [string](Get-RpProp $_ 'host_path' ''); desc = [string](Get-RpProp $_ 'desc' ''); optional = [bool](Get-RpProp $_ 'optional' $false) } } | Where-Object { $_.path })
    $c.ports = @(@(Get-RpProp $cfg 'ports' @()) | ForEach-Object { [ordered]@{ internal = [string](Get-RpProp $_ 'internal' ''); external = [string](Get-RpProp $_ 'external' ''); desc = [string](Get-RpProp $_ 'desc' ''); optional = [bool](Get-RpProp $_ 'optional' $false) } } | Where-Object { $_.internal })
    $c.devices = @(@(Get-RpProp $cfg 'devices' @()) | ForEach-Object { [ordered]@{ path = [string](Get-RpProp $_ 'path' ''); desc = [string](Get-RpProp $_ 'desc' ''); optional = [bool](Get-RpProp $_ 'optional' $false) } } | Where-Object { $_.path })
    $c.caps = @(@(Get-RpProp $cfg 'caps' @()) | ForEach-Object { [ordered]@{ cap = [string](Get-RpProp $_ 'cap_add' ''); desc = [string](Get-RpProp $_ 'desc' ''); optional = [bool](Get-RpProp $_ 'optional' $false) } } | Where-Object { $_.cap })
    $c.securityOpt = @(@(Get-RpProp $cfg 'security_opt' @()) | ForEach-Object { [ordered]@{ value = [string](Get-RpProp $_ 'compose_var' ''); desc = [string](Get-RpProp $_ 'desc' ''); optional = [bool](Get-RpProp $_ 'optional' $false) } })
    $c.custom = @(@(Get-RpProp $cfg 'custom' @()) | ForEach-Object { [ordered]@{ name = [string](Get-RpProp $_ 'name_compose' (Get-RpProp $_ 'name' '')); value = ((Get-RpProp $_ 'value' '') | ConvertTo-Json -Compress -Depth 3); desc = [string](Get-RpProp $_ 'desc' ''); optional = [bool](Get-RpProp $_ 'optional' $false) } })
    $c.networking = [string](Get-RpProp $cfg 'networking' '')
    $c.privileged = [bool](Get-RpProp $cfg 'privileged' $false)
    $c.readonlySupported = [bool](Get-RpProp $cfg 'readonly_supported' $false)
    $c.nonrootSupported = [bool](Get-RpProp $cfg 'nonroot_supported' $false)
    $c.setupUrl = (& $https (Get-RpProp $cfg 'application_setup' ''))
  }
  $desc = [string](Get-RpProp $Image 'description' '')
  if ($desc.Length -gt 600) { $desc = $desc.Substring(0, 600) }
  return [ordered]@{
    name = $name; description = $desc; category = $cat; dtcCategory = $map.category; section = $map.section
    version = [string](Get-RpProp $Image 'version' ''); versionDate = [string](Get-RpProp $Image 'version_timestamp' '')
    deprecated = [bool](Get-RpProp $Image 'deprecated' $false); stable = [bool](Get-RpProp $Image 'stable' $true)
    architectures = $arch
    tags = @(@(Get-RpProp $Image 'tags' @()) | ForEach-Object { [ordered]@{ tag = [string](Get-RpProp $_ 'tag' ''); desc = [string](Get-RpProp $_ 'desc' '') } } | Where-Object { $_.tag -match '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' })
    image = "lscr.io/linuxserver/$name"
    docsUrl = "https://docs.linuxserver.io/$(if ([bool](Get-RpProp $Image 'deprecated' $false)) { 'deprecated_images' } else { 'images' })/docker-$name/"
    githubUrl = (& $https (Get-RpProp $Image 'github_url' '')); projectUrl = (& $https (Get-RpProp $Image 'project_url' '')); logo = (& $https (Get-RpProp $Image 'project_logo' ''))
    monthlyPulls = [int64](Get-RpProp $Image 'monthly_pulls' 0)
    config = $c
  }
}

# Pure: the response of GET /api/v1/images as the cache document (compact images, the API's own timestamp, a digest).
function ConvertFrom-LinuxServerIndex($Response, [string]$RawText = '') {
  if ([string](Get-RpProp $Response 'status' '') -ne 'OK') { throw 'The LinuxServer.io API did not answer with status OK.' }
  $repos = Get-RpProp (Get-RpProp $Response 'data' $null) 'repositories' $null
  $list = @(Get-RpProp $repos 'linuxserver' @())
  if (-not $list.Count) { throw 'The LinuxServer.io API returned no images.' }
  if ($list.Count -gt 2000) { throw 'The LinuxServer.io API returned an unexpectedly large list; it was not cached.' }
  $images = @($list | ForEach-Object { ConvertFrom-LinuxServerImage $_ } | Where-Object { $_ } | Sort-Object { $_.name })
  return [ordered]@{ version = 1; adapter = 'linuxserver'; source = $script:LinuxServerApi; upstreamUpdated = [string](Get-RpProp $Response 'last_updated' '')
    fetchedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); sha256 = $(if ($RawText) { Get-RpSha256 $RawText } else { '' }); count = $images.Count; images = $images }
}

# Downloads the LinuxServer.io index (metadata only) and replaces the cache. On failure the previous cache is kept
# and the error is recorded next to it, so browsing keeps working offline.
function Update-LinuxServerIndex($Settings) {
  $state = Read-RepositoryCache $Settings 'linuxserver-state'
  $st = [ordered]@{ lastAttempt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); lastError = ''; lastSuccess = [string](Get-RpProp $state 'lastSuccess' '') }
  try {
    $r = Invoke-SafeFetch -Url $script:LinuxServerApi -MaxBytes $script:LinuxServerMaxBytes -TimeoutSeconds 30
    if ($r.Status -ge 400) { throw "HTTP $($r.Status) from api.linuxserver.io" }
    if ($r.Text.Length -ge $script:LinuxServerMaxBytes) { throw 'The LinuxServer.io index is larger than the 4 MB limit.' }
    $doc = ConvertFrom-LinuxServerIndex ($r.Text | ConvertFrom-Json) $r.Text
    Write-RepositoryCache $Settings 'linuxserver' $doc
    $st.lastSuccess = $doc.fetchedAt
    Write-RepositoryCache $Settings 'linuxserver-state' $st
    return [ordered]@{ ok = $true; count = $doc.count; fetchedAt = $doc.fetchedAt; upstreamUpdated = $doc.upstreamUpdated }
  } catch {
    $st.lastError = [string]$_.Exception.Message
    Write-RepositoryCache $Settings 'linuxserver-state' $st
    return [ordered]@{ ok = $false; error = $st.lastError; cached = [bool](Read-RepositoryCache $Settings 'linuxserver') }
  }
}

# The cached index with its freshness. -Refresh: refresh first when it is missing or stale (a failure falls back to
# the cache). Never pulls images.
function Get-LinuxServerIndex($Settings, [switch]$Refresh, [switch]$Force) {
  $rs = Get-RepositorySettings $Settings
  $cache = Read-RepositoryCache $Settings 'linuxserver'
  $fresh = Get-CacheFreshness $cache $rs.linuxserver.cacheHours
  $refresh = $null
  if ($rs.linuxserver.enabled -and ($Force -or ($Refresh -and $fresh.stale))) {
    $refresh = Update-LinuxServerIndex $Settings
    $cache = Read-RepositoryCache $Settings 'linuxserver'
    $fresh = Get-CacheFreshness $cache $rs.linuxserver.cacheHours
  }
  $state = Read-RepositoryCache $Settings 'linuxserver-state'
  return [ordered]@{ enabled = [bool]$rs.linuxserver.enabled; cacheHours = $rs.linuxserver.cacheHours; fetchedAt = $fresh.fetchedAt; ageHours = $fresh.ageHours; stale = [bool]$fresh.stale; available = [bool]$cache
    upstreamUpdated = [string](Get-RpProp $cache 'upstreamUpdated' ''); lastAttempt = [string](Get-RpProp $state 'lastAttempt' ''); lastError = [string](Get-RpProp $state 'lastError' ''); refresh = $refresh
    images = @(if ($cache) { @(Get-RpProp $cache 'images' @()) }) }
}

# Pure: catalog entries that install the same application as a LinuxServer.io image (by identifiedBy image
# repository, alias, id or display name), so the verified recipe can be recommended instead of a duplicate.
function Find-VerifiedRecipeFor([string]$Name, $CatalogApps, [string]$ProjectUrl = '') {
  $key = ($Name.ToLowerInvariant() -replace '[^a-z0-9]', '')
  foreach ($a in @($CatalogApps)) {
    $m = $a.manifest; if (-not $m) { continue }
    $ids = @(@(Get-RpProp $m 'identifiedBy' @()) | ForEach-Object { [string]$_ })
    $refs = @([string]$m.id, [string](Get-RpProp $m 'name' '')) + @(Get-RpProp $m 'aliases' @())
    $byImage = @($ids | Where-Object { $_ -in "linuxserver/$Name", "lscr.io/linuxserver/$Name", "ghcr.io/linuxserver/$Name" }).Count
    $byName = @($refs | Where-Object { (([string]$_).ToLowerInvariant() -replace '[^a-z0-9]', '') -eq $key }).Count
    if ($byImage -or $byName) { return [ordered]@{ id = [string]$m.id; name = [string]$m.name; installable = [bool](Get-RpProp $m 'installable' $false); match = $(if ($byImage) { 'image' } else { 'name' }) } }
  }
  return $null
}

# Pure: search and filter the cached images. Deprecated images are hidden unless asked for.
function Search-LinuxServerImages($Images, [string]$Query = '', [string]$Category = '', [switch]$IncludeDeprecated, [int]$Limit = 300) {
  $q = $Query.Trim().ToLowerInvariant()
  $list = @($Images | Where-Object {
      ($IncludeDeprecated -or -not $_.deprecated) -and
      (-not $Category -or [string]$_.dtcCategory -eq $Category -or [string]$_.section -eq $Category -or ([string]$_.category).ToLowerInvariant().Contains($Category.ToLowerInvariant())) -and
      (-not $q -or ("$($_.name) $($_.description) $($_.category)").ToLowerInvariant().Contains($q)) })
  # Exact name first, then names that start with the query, then the rest by popularity.
  $sorted = @($list | Sort-Object @{ Expression = { if ($q -and $_.name -eq $q) { 0 } elseif ($q -and $_.name.StartsWith($q)) { 1 } else { 2 } } }, @{ Expression = { -[int64]$_.monthlyPulls } })
  return @($sorted | Select-Object -First $Limit)
}

# Pure: a Compose model (the shape `docker compose config --format json` produces) built from the structured
# LinuxServer.io parameters of one image, so the normal importer converts it (inputs, privileges, open questions).
# Only documented parameters are used: required ones are included; optional ones are included when they are plain
# storage or ports, and listed as optional settings otherwise. Nothing is guessed.
function ConvertTo-LinuxServerComposeModel($Image, [string]$Tag = 'latest') {
  $name = [string]$Image.name
  $svc = [ordered]@{ image = "lscr.io/linuxserver/${name}:$Tag"; restart = 'unless-stopped' }
  $cfg = $Image.config
  $env = [ordered]@{}
  $optional = New-Object System.Collections.ArrayList
  foreach ($e in @(Get-RpProp $cfg 'env' @())) {
    $n = [string]$e.name
    if ($n -notmatch '^[A-Z][A-Z0-9_]{0,63}$') { $null = $optional.Add("Environment variable '$n' (not a supported name; left out)."); continue }
    if ($e.optional) { $null = $optional.Add("Optional environment variable ${n}: $($e.desc)"); continue }
    $v = ([string]$e.value).Replace('$', '$$')
    $env[$n] = '${' + $n + ':-' + $v + '}'
  }
  if ($env.Count) { $svc.environment = $env }
  $vols = @()
  foreach ($v in @(Get-RpProp $cfg 'volumes' @())) {
    $path = [string]$v.path
    if ($path -notmatch '^/[A-Za-z0-9._/-]*$' -or $path -match '(^|/)\.\.(/|$)') { $null = $optional.Add("Volume '$path' (unsupported path; left out)."); continue }
    if ($path -match 'docker\.sock$') { if ($v.optional) { $null = $optional.Add("Optional Docker socket mount ${path}: $($v.desc) Not added: it would give the application control of Docker."); continue } }
    if ($v.optional -and $path -notmatch '^/(config|data|downloads|incomplete-downloads|watch|media|movies|tv|music|books|audiobooks|podcasts|photos|backups?|storage|content|files)(/|$)') { $null = $optional.Add("Optional volume ${path}: $($v.desc)"); continue }
    $src = $(if ($path -eq '/config') { "$name-config" } else { [string]$v.hostPath })
    if ($path -eq '/config' -or -not $src -or $src -notmatch '^/') { $vols += [ordered]@{ type = 'volume'; source = $(if ($path -eq '/config') { 'config' } else { ($path.Trim('/') -replace '[^A-Za-z0-9]+', '-') }); target = $path } }
    else { $vols += [ordered]@{ type = 'bind'; source = $src; target = $path } }
  }
  if ($vols.Count) { $svc.volumes = $vols }
  $ports = @()
  foreach ($p in @(Get-RpProp $cfg 'ports' @())) {
    $in = [string]$p.internal
    if ($in -notmatch '^(\d{1,5})(/(tcp|udp))?$') { $null = $optional.Add("Port '$in' (unsupported format; left out)."); continue }
    $num = [int]$Matches[1]; $proto = $(if ($Matches.Count -gt 3 -and $Matches[3]) { $Matches[3] } else { 'tcp' })
    if ($p.optional) { $null = $optional.Add("Optional port $in ($proto): $($p.desc)"); continue }
    $ext = 0; [void][int]::TryParse(([string]$p.external -replace '/.*$', ''), [ref]$ext)
    $ports += [ordered]@{ target = $num; protocol = $proto; published = $(if ($ext -ge 1) { [string]$ext } else { '' }) }
  }
  if ($ports.Count) { $svc.ports = $ports }
  $devs = @(@(Get-RpProp $cfg 'devices' @()) | Where-Object { -not $_.optional } | ForEach-Object { [ordered]@{ source = [string]$_.path; target = [string]$_.path; permissions = 'rwm' } })
  foreach ($d in @(Get-RpProp $cfg 'devices' @() | Where-Object { $_.optional })) { $null = $optional.Add("Optional device $($d.path): $($d.desc)") }
  if ($devs.Count) { $svc.devices = $devs }
  $caps = @(@(Get-RpProp $cfg 'caps' @()) | Where-Object { -not $_.optional } | ForEach-Object { [string]$_.cap })
  foreach ($c in @(Get-RpProp $cfg 'caps' @() | Where-Object { $_.optional })) { $null = $optional.Add("Optional capability $($c.cap): $($c.desc)") }
  if ($caps.Count) { $svc.cap_add = $caps }
  $sec = @(@(Get-RpProp $cfg 'securityOpt' @()) | Where-Object { -not $_.optional } | ForEach-Object { [string]$_.value })
  foreach ($s in @(Get-RpProp $cfg 'securityOpt' @() | Where-Object { $_.optional })) { $null = $optional.Add("Optional security option $($s.value): $($s.desc)") }
  if ($sec.Count) { $svc.security_opt = $sec }
  foreach ($c in @(Get-RpProp $cfg 'custom' @())) {
    if ($c.optional) { $null = $optional.Add("Optional Compose setting $($c.name) = $($c.value): $($c.desc)"); continue }
    if ($c.name -eq 'sysctls') { $svc.sysctls = @($c.value | ConvertFrom-Json) } else { $null = $optional.Add("Recommended Compose setting $($c.name) = $($c.value): $($c.desc) (not generated by DTC)") }
  }
  if ([bool](Get-RpProp $cfg 'privileged' $false)) { $svc.privileged = $true }
  if ([string](Get-RpProp $cfg 'networking' '') -eq 'host') { $svc.network_mode = 'host' }
  return [pscustomobject]@{ Model = [ordered]@{ services = [ordered]@{ $name = $svc } }; Optional = @($optional) }
}

# Network: a LinuxServer.io image as an 'imported' DTC draft manifest, for the provisioning engine. Uses the cached
# index (refreshing it when missing), pins the chosen tag by digest and records every LinuxServer.io convention that
# applies on Docker Desktop. Returns { Manifest; Kind; CatalogMatch; ImportKey } like Import-AppSource.
function Import-LinuxServerSource {
  param([Parameter(Mandatory = $true)]$Settings, [Parameter(Mandatory = $true)][string]$Text, $CatalogApps = @(), [string]$Tag = '', [switch]$NoPin)
  $ref = Resolve-LinuxServerReference $Text
  if (-not $ref) { $ref = [ordered]@{ name = ([string]$Text).Trim().ToLowerInvariant(); tag = ''; form = 'name'; url = '' } }
  if ($ref.name -notmatch $script:LsName) { throw 'That is not a LinuxServer.io image name or link.' }
  $idx = Get-LinuxServerIndex $Settings -Refresh
  $img = @($idx.images | Where-Object { $_.name -eq $ref.name })
  if (-not $img.Count) {
    if (-not $idx.available) { throw "The LinuxServer.io index is not available$(if ($idx.lastError) { " ($($idx.lastError))" }); refresh it when this PC is online." }
    throw "LinuxServer.io has no image named '$($ref.name)'."
  }
  $i = $img[0]
  $tag = $(if ($Tag) { $Tag } elseif ($ref.tag) { $ref.tag } else { 'latest' })
  if ($tag -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$') { throw "The tag '$tag' is not valid." }
  $documented = @($i.tags | ForEach-Object { $_.tag })
  $cm = ConvertTo-LinuxServerComposeModel $i $tag
  $conv = ConvertFrom-ComposeModel -Model (ConvertTo-PlainObject $cm.Model) -Origin 'LinuxServer.io API (structured parameters)'
  # TZ is the manager's own timezone setting, not a separate question.
  foreach ($k in @($conv.Services.Keys)) {
    $s = $conv.Services[$k]
    if ($s.Contains('environment') -and $s.environment.Contains('TZ')) { $s.environment['TZ'] = '{{timezone}}' }
  }
  $conv.Inputs = @($conv.Inputs | Where-Object { [string](Get-RpProp $_ 'env' '') -ne 'TZ' })
  $docs = @([ordered]@{ title = 'LinuxServer.io documentation'; url = $i.docsUrl })
  if ($i.config -and [string](Get-RpProp $i.config 'setupUrl' '')) { $docs += [ordered]@{ title = 'Application setup'; url = [string]$i.config.setupUrl } }
  if ($i.githubUrl) { $docs += [ordered]@{ title = 'Container source (GitHub)'; url = $i.githubUrl } }
  if ($i.projectUrl) { $docs += [ordered]@{ title = 'Upstream project'; url = $i.projectUrl } }
  $notes = New-Object System.Collections.ArrayList
  $null = $notes.Add('LinuxServer.io conventions: PUID/PGID set the user the application runs as inside the container (default 1000). On Docker Desktop, files in Windows folders are accessed through file sharing, which ignores Linux ownership; settings in /config are kept in a Docker volume, which keeps permissions and file locking reliable.')
  $null = $notes.Add('UMASK (optional) and Docker Mods (DOCKER_MODS) are supported by LinuxServer.io images but are not added automatically: a Docker Mod downloads and runs extra code when the container starts.')
  if ($tag -ne 'latest' -and $documented.Count -and $documented -notcontains $tag -and $tag -notmatch '^\d') { $null = $notes.Add("The tag '$tag' is not one of the documented tags ($($documented -join ', ')).") }
  foreach ($o in @($cm.Optional)) { $null = $notes.Add($o) }
  if ($i.deprecated) { $null = $notes.Add('LinuxServer.io has deprecated this image: it receives no updates. Its documentation names the recommended replacement.') }
  $catMap = ConvertTo-LsCategory ([string]$i.category)
  $facts = @{ Name = $i.name; Description = $i.description; Publisher = 'LinuxServer.io'; License = 'NOASSERTION'; Docs = $docs; SourceUrl = $i.docsUrl; SourceKind = 'linuxserver'; SourceKindLabel = 'LinuxServer.io'
    Upstream = $i.projectUrl; Documents = @([ordered]@{ url = $script:LinuxServerApi; kind = 'linuxserver-api'; sha256 = '' }); Evidence = @(); Notes = @($notes); Category = $catMap.category
    Architectures = @($i.architectures); Attribution = 'Container image maintained by LinuxServer.io (GPL-3.0 build files); the application keeps its own license.' }
  $m = New-NormalizedManifest -Conversion $conv -Facts $facts
  $m.section = $catMap.section
  $m.identifiedBy = @("lscr.io/linuxserver/$($i.name)", "linuxserver/$($i.name)")
  $m.repository = [ordered]@{ adapter = 'linuxserver'; name = $i.name; tag = $tag; version = $i.version; documentedTags = $documented; deprecated = [bool]$i.deprecated; indexFetchedAt = $idx.fetchedAt }
  $m.draft.evidence = @(@($m.draft.evidence) + [ordered]@{ field = 'source'; value = $i.image; source = 'LinuxServer.io API'; how = "image $($i.name), version $($i.version), from the index fetched $($idx.fetchedAt)" })
  if ($i.deprecated) { $m.installable = $false; $m.installNote = 'LinuxServer.io has deprecated this image; it is shown for reference only.' }
  if (-not $NoPin) { $m = Complete-ImportedImages $m }
  $verified = Find-VerifiedRecipeFor $i.name $CatalogApps $i.projectUrl
  $match = $(if ($verified) { [ordered]@{ id = $verified.id; name = $verified.name; installable = $verified.installable } } else { Find-CatalogMatch $m $CatalogApps })
  return [pscustomobject]@{ Manifest = $m; Kind = 'linuxserver'; CatalogMatch = $match; ImportKey = (Get-RpSha256 ("linuxserver|$($i.name)|$tag")) }
}

# Pure: the read-only preview of one LinuxServer.io image (what an import would contain), without pinning or
# creating a draft.
function Get-LinuxServerPreview($Image, $CatalogApps = @()) {
  $cm = ConvertTo-LinuxServerComposeModel $Image 'latest'
  $c = $Image.config
  $warn = New-Object System.Collections.ArrayList
  if ($Image.deprecated) { $null = $warn.Add('Deprecated by LinuxServer.io: no further updates.') }
  if ($c -and [bool](Get-RpProp $c 'privileged' $false)) { $null = $warn.Add('Runs privileged (full access to the Docker Desktop VM).') }
  if ($c -and [string](Get-RpProp $c 'networking' '') -eq 'host') { $null = $warn.Add('Uses host networking, which Docker Desktop does not provide like a Linux host (the container joins the VM network, not the LAN).') }
  foreach ($d in @(Get-RpProp $c 'devices' @())) { $null = $warn.Add("$(if ($d.optional) { 'Optional device' } else { 'Needs device' }) $($d.path): Docker Desktop has no access to host USB, tuner or GPU device nodes.") }
  foreach ($k in @(Get-RpProp $c 'caps' @())) { $null = $warn.Add("$(if ($k.optional) { 'Optional' } else { 'Needs' }) Linux capability $($k.cap).") }
  if (-not @($Image.architectures | Where-Object { $_ -eq 'linux/amd64' }).Count) { $null = $warn.Add('Not published for x86-64 (linux/amd64).') }
  $verified = Find-VerifiedRecipeFor $Image.name $CatalogApps $Image.projectUrl
  return [ordered]@{ image = $Image; compose = $cm.Model; optional = @($cm.Optional); warnings = @($warn); verified = $verified
    note = 'Preview only: nothing is downloaded or installed. Importing creates a draft that is reviewed, planned and approved like any other application.' }
}

# --- Verification classes ---------------------------------------------------------------------------------------------

$script:ClassLabels = [ordered]@{
  verified = 'DTC Verified'; recipe = 'DTC Recipe Available'; external = 'External Repository'; custom = 'Custom Import'; limited = 'Limited Compatibility'; reference = 'Reference only'
}
function Get-VerificationClassLabels { return $script:ClassLabels }

# Pure: the verification class of a manifest on a platform. 'verified' needs evidence: a passed live installation
# (testStatus.live = passed) and platform support 'supported'. Curated entries without that evidence are 'recipe';
# entries that need extra configuration or host capabilities this platform lacks are 'limited'.
function Get-VerificationClass($Manifest, [string]$Platform = 'windows-docker-desktop') {
  $src = [string](Get-RpProp (Get-RpProp $Manifest 'source' $null) 'type' 'curated')
  $kind = [string](Get-RpProp (Get-RpProp $Manifest 'source' $null) 'kind' '')
  if ($src -ne 'curated') { if ($kind -in 'compose', 'unraid', 'pasted') { return 'custom' } else { return 'external' } }
  $avail = [string](Get-RpProp $Manifest 'availability' 'offered')
  if ($avail -ne 'offered') { return 'reference' }
  $support = [string](Get-RpProp (Get-RpProp $Manifest 'platforms' $null) $Platform 'untested')
  if ($support -in 'limited', 'unsupported') { return 'limited' }
  if (-not [bool](Get-RpProp $Manifest 'installable' $false)) { return 'limited' }
  $ts = Get-RpProp $Manifest 'testStatus' $null
  if ([string](Get-RpProp $ts 'live' '') -eq 'passed' -and $support -eq 'supported') { return 'verified' }
  return 'recipe'
}

# --- Catalog index and sections ---------------------------------------------------------------------------------------

$script:Sections = [ordered]@{
  infrastructure = 'Infrastructure and system management'; identity = 'Authentication, networking and remote access'; media = 'Media and entertainment'
  downloading = 'Downloading and media acquisition'; storage = 'Storage, documents and productivity'; development = 'Development, automation and communication'
  household = 'Smart home and household management'; 'building-blocks' = 'Building blocks (used inside other apps)'
}
function Get-CatalogSections { return $script:Sections }

# Pure: the lightweight index of the curated catalog (no services, no templates): what browsing, filtering, bundles
# and size accounting need. Written to catalog\index.json by scripts\Build-CatalogIndex.ps1 and checked by the tests.
function New-CatalogIndex($CatalogApps) {
  $apps = @(foreach ($a in @($CatalogApps | Where-Object { $_.manifest } | Sort-Object id)) {
      $m = $a.manifest
      $res = Get-RpProp $m 'resources' $null
      [ordered]@{ id = [string]$m.id; name = [string]$m.name; section = [string](Get-RpProp $m 'section' ''); category = [string]$m.category
        class = (Get-VerificationClass $m); installable = [bool](Get-RpProp $m 'installable' $false); availability = [string](Get-RpProp $m 'availability' 'offered')
        windows = [string](Get-RpProp (Get-RpProp $m 'platforms' $null) 'windows-docker-desktop' 'untested'); variantOf = [string](Get-RpProp $m 'variantOf' '')
        memoryMB = [int](Get-RpProp $res 'memoryMB' 0); diskMB = [int](Get-RpProp $res 'diskMB' 0); services = $(if (Get-RpProp $m 'services' $null) { @($m.services.PSObject.Properties).Count } else { 0 }) }
    })
  $counts = [ordered]@{}; foreach ($k in $script:ClassLabels.Keys) { $counts[$k] = @($apps | Where-Object { $_.class -eq $k }).Count }
  return [ordered]@{ schema = 1; generatedFrom = 'catalog/apps/*.json'; sections = $script:Sections; classes = $script:ClassLabels; counts = $counts; apps = $apps }
}

# --- Bundles ----------------------------------------------------------------------------------------------------------

function Get-CatalogBundles([string]$CatalogDir) {
  $p = Join-Path $CatalogDir 'bundles.json'
  if (-not (Test-Path -LiteralPath $p)) { return @() }
  return @(([IO.File]::ReadAllText($p) | ConvertFrom-Json).bundles)
}

# Pure: problems in the bundle definitions (unknown or duplicated ids, apps that are not installable, empty bundles).
function Test-CatalogBundles($Bundles, $CatalogApps) {
  $e = New-Object System.Collections.ArrayList
  $ids = @{}
  foreach ($b in @($Bundles)) {
    $id = [string](Get-RpProp $b 'id' '')
    if ($id -notmatch '^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$') { $null = $e.Add("bundle id '$id' is invalid"); continue }
    if ($ids.ContainsKey($id)) { $null = $e.Add("bundle '$id' is defined twice") }; $ids[$id] = $true
    if (-not [string](Get-RpProp $b 'name' '') -or -not [string](Get-RpProp $b 'description' '')) { $null = $e.Add("bundle '$id' needs name and description") }
    $apps = @(Get-RpProp $b 'apps' @())
    if (-not $apps.Count) { $null = $e.Add("bundle '$id' lists no apps") }
    $seen = @{}
    foreach ($x in $apps) {
      $aid = [string](Get-RpProp $x 'id' $x)
      if ($seen.ContainsKey($aid)) { $null = $e.Add("bundle '$id' lists '$aid' twice") }; $seen[$aid] = $true
      $hit = @($CatalogApps | Where-Object { $_.manifest -and $_.id -eq $aid })
      if (-not $hit.Count) { $null = $e.Add("bundle '$id' names '$aid', which is not in the catalog") }
      elseif ([string](Get-RpProp $hit[0].manifest 'availability' 'offered') -ne 'offered') { $null = $e.Add("bundle '$id' names '$aid', which is not offered") }
    }
  }
  return @($e)
}

# Pure: the combined plan of a bundle selection: per-app and total resources, dependencies (each app keeps its own),
# images shared by several apps, local-port clashes, platform limits and whether this host has room. Nothing is
# installed: each selected app is then installed through its own reviewed plan.
function Get-BundlePlan($Bundle, $CatalogApps, [string[]]$Selected = @(), $HostResources = $null) {
  $all = @(@(Get-RpProp $Bundle 'apps' @()) | ForEach-Object { [string](Get-RpProp $_ 'id' $_) })
  $optional = @(@(Get-RpProp $Bundle 'apps' @()) | Where-Object { [bool](Get-RpProp $_ 'optional' $false) } | ForEach-Object { [string]$_.id })
  $chosen = @(if ($PSBoundParameters.ContainsKey('Selected') -and $null -ne $Selected) { @($Selected | Where-Object { $all -contains $_ }) } else { @($all | Where-Object { $optional -notcontains $_ }) })
  $rows = @(); $images = @{}; $ports = @{}; $warnings = New-Object System.Collections.ArrayList
  $mem = 0; $disk = 0
  foreach ($id in $all) {
    $hit = @($CatalogApps | Where-Object { $_.manifest -and $_.id -eq $id }); if (-not $hit.Count) { continue }
    $m = $hit[0].manifest
    $sel = $chosen -contains $id
    $res = Get-RpProp $m 'resources' $null
    $svcs = @((Get-RpProp $m 'services' $null).PSObject.Properties | Where-Object { $_ })
    $deps = @($svcs | Where-Object { [string](Get-RpProp $_.Value 'role' '') -in 'database', 'cache', 'messaging', 'support' } | ForEach-Object { "$($_.Name) ($(([string]$_.Value.image -replace '@sha256:[0-9a-f]{64}$', '')))" })
    $row = [ordered]@{ id = $id; name = [string]$m.name; selected = $sel; optional = ($optional -contains $id); class = (Get-VerificationClass $m); installable = [bool](Get-RpProp $m 'installable' $false)
      windows = [string](Get-RpProp (Get-RpProp $m 'platforms' $null) 'windows-docker-desktop' 'untested'); memoryMB = [int](Get-RpProp $res 'memoryMB' 0); diskMB = [int](Get-RpProp $res 'diskMB' 0); dependencies = $deps
      localPort = [int](Get-RpProp (Get-RpProp $m 'web' $null) 'localPort' 0); limitations = @(Get-RpProp $m 'limitations' @()) }
    $rows += $row
    if (-not $sel) { continue }
    $mem += $row.memoryMB; $disk += $row.diskMB
    if (-not $row.installable) { $null = $warnings.Add("$($row.name) cannot be installed automatically: $([string](Get-RpProp $m 'installNote' 'see its catalog entry'))") }
    if ($row.windows -in 'limited', 'unsupported') { $null = $warnings.Add("$($row.name) has $($row.windows) support on Windows Docker Desktop.") }
    foreach ($s in $svcs) { $img = ([string]$s.Value.image -replace '@sha256:.*$', ''); if (-not $images.ContainsKey($img)) { $images[$img] = @() }; $images[$img] = @($images[$img]) + $id }
    if ($row.localPort) { if ($ports.ContainsKey($row.localPort)) { $null = $warnings.Add("$($row.name) and $($ports[$row.localPort]) both default to local port $($row.localPort); the plan of the second one picks another port.") } else { $ports[$row.localPort] = $row.name } }
  }
  $shared = @($images.Keys | Where-Object { @($images[$_] | Select-Object -Unique).Count -gt 1 } | Sort-Object | ForEach-Object { [ordered]@{ image = $_; apps = @($images[$_] | Select-Object -Unique) } })
  $fit = [ordered]@{ known = $false }
  if ($HostResources) {
    $freeMem = [int](Get-RpProp $HostResources 'freeMemoryMB' 0); $freeDisk = [int](Get-RpProp $HostResources 'freeDiskMB' 0)
    $fit = [ordered]@{ known = $true; freeMemoryMB = $freeMem; freeDiskMB = $freeDisk; memoryOk = ($freeMem -ge ($mem + 2048)); diskOk = ($freeDisk -ge ($disk + 5120)) }
    if (-not $fit.memoryOk) { $null = $warnings.Add("The selection needs about $mem MB of memory; $freeMem MB is free and DTC keeps 2 GB in reserve. Deselect apps or stop others first.") }
    if (-not $fit.diskOk) { $null = $warnings.Add("The selection needs about $disk MB of disk plus image downloads; $freeDisk MB is free.") }
  }
  return [ordered]@{ id = [string]$Bundle.id; name = [string]$Bundle.name; description = [string]$Bundle.description; apps = $rows; selected = $chosen
    totals = [ordered]@{ memoryMB = $mem; diskMB = $disk; apps = $chosen.Count; estimate = 'Manifest estimates (measured for live-tested apps, upstream guidance otherwise), not guarantees.' }
    sharedImages = $shared; warnings = @($warnings); hostFit = $fit
    note = 'A bundle never installs anything by itself. Each selected application is installed through its own reviewed plan and approval.' }
}

# --- Resource estimates -----------------------------------------------------------------------------------------------

# Network (read-only): the compressed download size of one image for linux/amd64, from the registry manifest (sum of
# layer sizes). { image; compressedBytes; source = 'registry manifest' } or { error }.
function Get-ImageDownloadSize([string]$Image) {
  try {
    $ref = ConvertTo-ImageReference $Image
    $apiHost = $(if ($ref.Registry -eq 'docker.io') { 'registry-1.docker.io' } else { $ref.Registry })
    $tok = Get-RegistryToken $ref.Registry $ref.Repository
    $h = @{ Accept = 'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' }
    if ($tok) { $h['Authorization'] = "Bearer $tok" }
    $sel = $(if ($ref.Digest) { $ref.Digest } else { $ref.Tag })
    $r = Invoke-SafeFetch -Url "https://$apiHost/v2/$($ref.Repository)/manifests/$sel" -Headers $h -MaxBytes 1MB
    if ($r.Status -ge 400) { throw "HTTP $($r.Status)" }
    $doc = $r.Text | ConvertFrom-Json
    $list = @(Get-RpProp $doc 'manifests' @())
    if ($list.Count) {
      $pick = @($list | Where-Object { (Get-RpProp $_ 'platform' $null) -and $_.platform.os -eq 'linux' -and $_.platform.architecture -eq 'amd64' })
      if (-not $pick.Count) { throw 'no linux/amd64 image' }
      $r = Invoke-SafeFetch -Url "https://$apiHost/v2/$($ref.Repository)/manifests/$($pick[0].digest)" -Headers $h -MaxBytes 1MB
      $doc = $r.Text | ConvertFrom-Json
    }
    $bytes = [int64]0; foreach ($l in @(Get-RpProp $doc 'layers' @())) { $bytes += [int64](Get-RpProp $l 'size' 0) }
    return [ordered]@{ image = $ref.Short; compressedBytes = $bytes; source = 'registry manifest (linux/amd64)' }
  } catch { return [ordered]@{ image = $Image; error = [string]$_.Exception.Message } }
}

Export-ModuleMember -Function Get-RepositoryAdapters, Get-RepositoryCapabilityNames, Get-RepositoryCapability, Resolve-RepositoryReference, Get-RepositorySettings, Save-RepositorySettings, Get-RepositoryCacheDir,
  Get-RepositoryCachePath, Read-RepositoryCache, Write-RepositoryCache, Get-CacheFreshness, ConvertTo-LsCategory, Resolve-LinuxServerReference, ConvertFrom-LinuxServerImage, ConvertFrom-LinuxServerIndex,
  Update-LinuxServerIndex, Get-LinuxServerIndex, Find-VerifiedRecipeFor, Search-LinuxServerImages, ConvertTo-LinuxServerComposeModel, Import-LinuxServerSource, Get-LinuxServerPreview,
  Get-VerificationClassLabels, Get-VerificationClass, Get-CatalogSections, New-CatalogIndex, Get-CatalogBundles, Test-CatalogBundles, Get-BundlePlan, Get-ImageDownloadSize
