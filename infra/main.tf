# The whole bunny.net setup of the site: a storage zone holding the files (site/, built by
# src/build.py and deployed by scripts/deploy.py), a pull zone (CDN) in front of it and its
# public hostname. Every value specific to the site comes from site.json.
#
# DNS is not managed here: sleepsteward.mach73.eu is a CNAME to the pull zone system hostname
# (output cdn_hostname) at Infomaniak. site.json "attach_hostname" stays false until that CNAME
# points to bunny.net (README.md "Moving the DNS"): bunny.net issues the certificate then.

locals {
  site = jsondecode(file("${path.module}/../site.json"))

  # Folders of the site (/fr/, /fr/help/...), for the redirect that adds their final slash.
  folders = sort(distinct([
    for f in fileset("${path.module}/../site", "**/index.html") : basename(dirname(f)) if dirname(f) != "."
  ]))
}

resource "bunnynet_storage_zone" "this" {
  name                = local.site.storage_zone
  region              = "DE"
  replication_regions = []
  zone_tier           = "Standard"

  custom_404_file_path = lookup(local.site, "not_found_page", null)
  rewrite_404_to_200   = false

  lifecycle {
    create_before_destroy = true
  }
}

resource "bunnynet_pullzone" "this" {
  name = local.site.pullzone

  origin {
    type        = "StorageZone"
    storagezone = bunnynet_storage_zone.this.id
  }

  # Every region: the site is read worldwide.
  routing {
    tier  = "Standard"
    zones = ["AF", "ASIA", "EU", "SA", "US"]
  }

  # Read-only site: no POST at all (also refused by the edge rule below), and no cookies ever
  # reach the origin.
  block_post_requests = true
  strip_cookies       = true

  block_no_referer = true
  cache_chunked    = true

  # Access logs with full IP addresses, kept 3 days by bunny.net: ChanOJ/Site-Analytics imports
  # them hourly into GoatCounter, which needs the IP to tell visits apart (bunny.net DPA signed).
  # The privacy texts say so (faq.privacy.site_html in src/strings/): change them together.
  log_enabled    = true
  log_anonymized = false

  # CDN cache: 30 days (purged by scripts/deploy.py on each deployment). Browsers: 10 minutes
  # for pages; style sheets, scripts and images carry ?v=<hash> and are kept a year (edge rule
  # "long_cache" below).
  cache_expiration_time         = 2592000
  cache_expiration_time_browser = 600
  # The query string is part of the cache key: each ?v=<hash> is its own file.
  cache_vary = ["querystring"]

  # TLS security level: "Compatible" drops TLS 1.0/1.1 and the weak RSA/CBC cipher suites.
  tls_level   = "Compatible"
  tls_support = []

  lifecycle {
    create_before_destroy = true
  }
}

resource "bunnynet_pullzone_hostname" "this" {
  count       = lookup(local.site, "attach_hostname", true) ? 1 : 0
  pullzone    = bunnynet_pullzone.this.id
  name        = local.site.hostname
  tls_enabled = true
  force_ssl   = true
}

# --- Edge rules (run in priority order) --------------------------------------

locals {
  # What the pages load: site.js, style.css and images of the site, nothing else. The JSON-LD
  # blocks are data, not scripts. Same policy as the <meta> of src/*.html, plus what only a
  # header can set (frame-ancestors).
  csp = join("; ", [
    "default-src 'none'",
    "script-src 'self'",
    "style-src 'self'",
    "img-src 'self'",
    "frame-ancestors 'none'",
    "form-action 'none'",
    "base-uri 'none'",
  ])
}

# 1. Anything but GET/HEAD/OPTIONS is refused at the edge, before the origin.
resource "bunnynet_pullzone_edgerule" "read_only" {
  pullzone    = bunnynet_pullzone.this.id
  description = "Read-only: block every method except GET, HEAD, OPTIONS"
  enabled     = true
  priority    = 1
  match_type  = "MatchAll"

  triggers = [{
    type       = "RequestMethod"
    match_type = "MatchNone"
    patterns   = ["GET", "HEAD", "OPTIONS"]
    parameter1 = null
    parameter2 = null
  }]

  actions = [{ type = "BlockRequest", parameter1 = null, parameter2 = null, parameter3 = null }]
}

# 2. Security headers on every response.
resource "bunnynet_pullzone_edgerule" "security_headers" {
  pullzone    = bunnynet_pullzone.this.id
  description = "Security headers"
  enabled     = true
  priority    = 2
  match_type  = "MatchAny"

  triggers = [{
    type       = "Url"
    match_type = "MatchAny"
    patterns   = ["*"]
    parameter1 = null
    parameter2 = null
  }]

  actions = [
    { type = "SetResponseHeader", parameter1 = "Content-Security-Policy", parameter2 = local.csp, parameter3 = null },
    { type = "SetResponseHeader", parameter1 = "X-Content-Type-Options", parameter2 = "nosniff", parameter3 = null },
    { type = "SetResponseHeader", parameter1 = "Referrer-Policy", parameter2 = "no-referrer", parameter3 = null },
    { type = "SetResponseHeader", parameter1 = "X-Frame-Options", parameter2 = "DENY", parameter3 = null },
    { type = "SetResponseHeader", parameter1 = "Strict-Transport-Security", parameter2 = "max-age=31536000", parameter3 = null },
    { type = "SetResponseHeader", parameter1 = "Permissions-Policy", parameter2 = "camera=(), microphone=(), geolocation=(), payment=()", parameter3 = null },
  ]
}

# 3. Cross-origin isolation.
resource "bunnynet_pullzone_edgerule" "isolation" {
  pullzone    = bunnynet_pullzone.this.id
  description = "Cross-origin isolation (COOP/CORP)"
  enabled     = true
  priority    = 3
  match_type  = "MatchAny"

  triggers = [{
    type       = "Url"
    match_type = "MatchAny"
    patterns   = ["*"]
    parameter1 = null
    parameter2 = null
  }]

  actions = [
    { type = "SetResponseHeader", parameter1 = "Cross-Origin-Opener-Policy", parameter2 = "same-origin", parameter3 = null },
    { type = "SetResponseHeader", parameter1 = "Cross-Origin-Resource-Policy", parameter2 = "same-origin", parameter3 = null },
  ]
}

# 4. A folder without its final slash (/fr, /fr/help) is redirected to it (/fr/), as GitHub Pages
# did: the pages link to their files with relative paths. {{path}} is the requested path; the
# patterns have no query string, so it has none either.
resource "bunnynet_pullzone_edgerule" "folder_slash" {
  pullzone    = bunnynet_pullzone.this.id
  description = "Add the final slash of a folder"
  enabled     = true
  priority    = 4
  match_type  = "MatchAny"

  # bunny.net takes at most 5 patterns per trigger: one trigger per group of 5 folders.
  triggers = [for group in chunklist(local.folders, 5) : {
    type       = "Url"
    match_type = "MatchAny"
    patterns   = [for f in group : "*/${f}"]
    parameter1 = null
    parameter2 = null
  }]

  actions = [{ type = "Redirect", parameter1 = "https://${local.site.hostname}{{path}}/", parameter2 = "301", parameter3 = null }]
}

# 5. Style sheets, scripts and images: their addresses carry ?v=<hash of the file>
# (src/build.py, versioned_assets), so browsers may keep them a year.
resource "bunnynet_pullzone_edgerule" "long_cache" {
  pullzone    = bunnynet_pullzone.this.id
  description = "Browser cache of a year for versioned files (?v=)"
  enabled     = true
  priority    = 5
  match_type  = "MatchAny"

  triggers = [{
    type       = "UrlQueryString"
    match_type = "MatchAny"
    patterns   = ["v=*"]
    parameter1 = null
    parameter2 = null
  }]

  actions = [{ type = "OverrideBrowserCacheTime", parameter1 = "31536000", parameter2 = null, parameter3 = null }]
}

# 6. Text files (llms.txt holds UTF-8): bunny.net sends text/plain without a charset.
resource "bunnynet_pullzone_edgerule" "text_charset" {
  pullzone    = bunnynet_pullzone.this.id
  description = "Text files: Content-Type with charset utf-8"
  enabled     = true
  priority    = 6
  match_type  = "MatchAny"

  triggers = [{
    type       = "UrlExtension"
    match_type = "MatchAny"
    patterns   = ["txt"]
    parameter1 = null
    parameter2 = null
  }]

  actions = [{ type = "SetResponseHeader", parameter1 = "Content-Type", parameter2 = "text/plain; charset=utf-8", parameter3 = null }]
}

output "storage_zone_name" {
  value = bunnynet_storage_zone.this.name
}

output "pullzone_id" {
  value = bunnynet_pullzone.this.id
}

output "cdn_hostname" {
  description = "bunny.net system hostname, target of the DNS CNAME record."
  value       = "${bunnynet_pullzone.this.name}.${bunnynet_pullzone.this.cdn_domain}"
}
