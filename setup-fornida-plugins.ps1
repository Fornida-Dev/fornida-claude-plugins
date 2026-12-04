<#
.SYNOPSIS
    Re-vendor Fornida's curated Claude Code plugins RAW from pinned upstream SHAs.
    Commits to the current branch; never pushes.

.DESCRIPTION
    Each plugin in $Plugins is vendored (copied in) RAW from a specific upstream repo,
    pinned to an auditable commit SHA. No Fornida overlays — all Fornida force/
    customization lives in the kit (fornida-project-kit), not here, so these stay clean
    and re-vendorable. This script:
      1. Resolves the latest upstream SHA on the plugin's branch (gh api).
      2. Downloads the repo tarball at that SHA and extracts the vendored subpath.
      3. Replaces plugins/<name>/ with the fresh tree (clean replace).
      4. Rewrites the matching VENDOR.md provenance line to the new SHA.
      5. Stages + commits on the CURRENT branch and STOPS. It does NOT push.
         Publishing to the fleet is a human decision (org: no deploy without approval).

    Requires: gh (authenticated), tar (bundled with Windows 10+/pwsh), git.

.PARAMETER Plugin
    Optional. Update only this plugin (e.g. -Plugin caveman). Default: all.

.PARAMETER NoCommit
    Vendor but do not git-commit (for inspection / dry compare).

.NOTES
    Owner: Fornida MSP / Systems (it@fornida.com)
    Repo:  fornida-claude-plugins
    Provenance + pinned SHAs: VENDOR.md. Force/customization: the kit (fornida-project-kit).

    `claude plugin validate .` MUTATES the working tree (regenerates skill manifests).
    Run it AFTER this script and clean its churn (git checkout -- <path>) before
    committing — the pre-commit guard below aborts if unrelated paths are dirty so
    validate edits can't ride along in a vendor commit.
#>

param(
    [string]$Plugin = '',
    [switch]$NoCommit
)

$ErrorActionPreference = 'Stop'
$repoRoot = $PSScriptRoot

# Plugin manifest: name, owner/repo, branch, subpath within the upstream repo
# (empty subpath = whole repo is the plugin). Mirrors .claude-plugin/marketplace.json.
# Optional 'exclude' = dir/glob names skipped during extraction (tar --exclude).
#
# compound-engineering lives at the upstream repo ROOT (subpath '') and ships
# dot-prefixed mirror dirs for OTHER tools (Cursor, Codex, Kimi, OpenCode, Pi, Agy,
# Junie) that the Claude marketplace never uses. One of them (.agy/skills) is a
# symlink that Windows tar.exe rejects ("Invalid argument"). Excluding the foreign
# mirrors removes the symlink AND the bloat, and makes CE vendor cleanly on every
# platform. The real Claude tree (.claude-plugin, .claude, skills, agents, commands,
# src, assets, docs, scripts, .compound-engineering, top-level docs) is kept.
$Plugins = @(
    # 'tests' excluded: CE ships tests/fixtures/*/.claude-plugin/plugin.json — nested plugin
    # manifests that the claude.ai-hosted marketplace validator rejects ("plugin.json must be
    # at .claude-plugin/plugin.json at the plugin root; found nested"). Dev-only, not runtime.
    # 'site' excluded (2026-12-04): CE's Jekyll docs site. Not part of the plugin; its Gemfile.lock only drew
    # Dependabot PRs against vendored build tooling.
    @{ name = 'compound-engineering'; repo = 'EveryInc/compound-engineering-plugin'; branch = 'main'; subpath = '';
       exclude = @('.agy', '.cursor-plugin', '.codex-plugin', '.kimi-plugin', '.opencode', '.pi', '.agents', '.junie', 'tests', 'site') },
    # caveman is skip=$true: upstream restructured into a ~1300-file monorepo (Go proxy
    # engine, packages, evals, dist...). Only a small slice is the Claude plugin; the
    # engine/proxy/rewriter/browse/mcp/shrink/shared-platform dirs are the product —
    # irrelevant to the plugin (all Apache-2.0 since caveman 3.0.0). A RAW re-vendor would drag
    # all of it in, so it's skipped from the automated run. Update caveman MANUALLY by cloning
    # and copying ONLY the plugin surface: .claude-plugin, src, commands, skills, agents (+ LICENSE docs).
    @{ name = 'caveman';              repo = 'JuliusBrussee/caveman';                branch = 'main'; subpath = ''; exclude = @('bin'); skip = $true },
    # superclaude ships `"agents": "./agents/"` (a directory string) which the Claude plugin
    # validator REJECTS (`agents: Invalid input`) — it requires an explicit file array. RAW
    # re-vendoring reverts the array fix every run, breaking `claude plugin validate` and the
    # org sync (Required plugins stop distributing). skip=$true keeps it OUT of the automated
    # re-vendor so the committed array form survives. Update it manually with
    # `-Plugin superclaude`, then re-apply the agents array + `claude plugin validate .`.
    @{ name = 'superclaude';          repo = 'SuperClaude-Org/SuperClaude_Framework'; branch = 'master'; subpath = 'plugins/superclaude'; skip = $true },
    @{ name = 'github';               repo = 'anthropics/claude-plugins-official';    branch = 'main'; subpath = 'external_plugins/github' },
    @{ name = 'superpowers';          repo = 'obra/superpowers';                     branch = 'main'; subpath = '' },
    # 'upstream' excluded: vercel ships skills/<name>/ AND skills/<name>/upstream/ — a nested
    # duplicate that the hosted validator rejects ("Duplicate skill name ... in skills/<n> and
    # skills/<n>/upstream"). Keep the primary skill dir; drop the upstream/ copy.
    @{ name = 'vercel';               repo = 'vercel/vercel-plugin';                 branch = 'main'; subpath = ''; exclude = @('upstream') }
)

if ($Plugin) {
    # Explicit -Plugin overrides skip: you can still manually re-vendor a skipped plugin.
    $Plugins = $Plugins | Where-Object { $_.name -eq $Plugin }
    if (-not $Plugins) { Write-Error "Unknown plugin: $Plugin"; exit 1 }
} else {
    # Default (automated) run: skip plugins flagged skip=$true (they need a manual step,
    # e.g. superclaude's agents-array schema fix, that RAW re-vendoring would revert).
    $Plugins = $Plugins | Where-Object { -not $_.skip }
}

$vendorMd = Join-Path $repoRoot 'VENDOR.md'
$tmpRoot  = Join-Path $repoRoot '.vendor-tmp'

foreach ($p in $Plugins) {
    Write-Host "=== $($p.name)  <=  $($p.repo) ($($p.branch)) ===" -ForegroundColor Cyan

    # 1. Resolve SHA
    $sha = (gh api "repos/$($p.repo)/commits/$($p.branch)" --jq '.sha').Trim()
    if (-not $sha) { Write-Error "Could not resolve SHA for $($p.repo)"; exit 1 }
    Write-Host "  SHA: $sha"

    # 2. Clone at SHA (Windows-safe). The gh-tarball + tar.exe path chokes on symlinks
    #    and long paths ("Can't create ... Invalid argument") for CE/superpowers, leaving
    #    a partial tree. git clone handles both (core.longpaths + symlink-as-file fallback).
    #    branch HEAD == the $sha just resolved (both from the same branch), so the shallow
    #    clone content matches the pinned SHA.
    if (Test-Path $tmpRoot) { Remove-Item -Recurse -Force $tmpRoot }
    New-Item -ItemType Directory -Path $tmpRoot | Out-Null
    $clone = Join-Path $tmpRoot 'repo'
    #    core.symlinks=false: check symlinks out as small text files on EVERY OS, as Windows git already does.
    #    The committed tree has them that way (e.g. CE's .claude/skills -> ../.agents/skills, whose target
    #    is an excluded mirror dir); on Linux a real symlink would dangle and Copy-Item fails on it.
    git -c core.longpaths=true -c core.symlinks=false clone --quiet --depth 1 --branch $p.branch "https://github.com/$($p.repo).git" $clone
    if ($LASTEXITCODE -ne 0) { Write-Error "git clone failed for $($p.repo)"; exit 1 }
    Remove-Item -Recurse -Force (Join-Path $clone '.git')
    $srcPath = if ($p.subpath) { Join-Path $clone ($p.subpath -replace '/', [IO.Path]::DirectorySeparatorChar) } else { $clone }
    if (-not (Test-Path $srcPath)) { Write-Error "Subpath not found in upstream: $($p.subpath)"; exit 1 }
    # Excludes: remove any file/dir whose name matches, at any depth — matches the old
    # `tar --exclude=*/<name>` semantics (foreign-tool mirror dirs, tests, bin, upstream).
    if ($p.exclude) {
        foreach ($ex in $p.exclude) {
            Get-ChildItem -LiteralPath $srcPath -Recurse -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq $ex } |
                Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # 3. Clean replace plugins/<name>/
    $dest = Join-Path (Join-Path $repoRoot 'plugins') $p.name   # not "plugins\<name>": on Linux (CI) a backslash is part of the name
    if (Test-Path $dest) { Remove-Item -Recurse -Force $dest }
    New-Item -ItemType Directory -Path $dest | Out-Null
    Copy-Item -Path (Join-Path $srcPath '*') -Destination $dest -Recurse -Force
    Write-Host "  vendored -> plugins/$($p.name)"

    # 4. Rewrite VENDOR.md provenance line (replace trailing SHA on the matching name line)
    $lines = Get-Content -LiteralPath $vendorMd
    $pattern = "^(- $([regex]::Escape($p.name))\s+<=.*@\s*)[0-9a-f]{7,40}\s*$"
    $updated = $false
    $lines = $lines | ForEach-Object {
        if ($_ -match $pattern) { $updated = $true; "$($Matches[1])$sha" } else { $_ }
    }
    if ($updated) { $lines | Set-Content -LiteralPath $vendorMd; Write-Host "  VENDOR.md updated" }
    else { Write-Warning "  VENDOR.md: no provenance line matched for $($p.name) (left unchanged)" }
}

if (Test-Path $tmpRoot) { Remove-Item -Recurse -Force $tmpRoot }

# (Plugins are vendored RAW — no Fornida overlays. Fornida force/customization lives in
#  the kit, fornida-project-kit, via its own forced output style. See VENDOR.md.)

# Commit on current branch; never push.
#    Scope the commit to ONLY the vendored plugin(s) + VENDOR.md, and abort if any
#    OTHER tracked/untracked path is dirty. This guards against `claude plugin
#    validate` (run separately) mutating the working tree and having its stray edits
#    to unrelated plugins ride along in a vendor commit.
if (-not $NoCommit) {
    # Guard: a vendor commit must contain ONLY the vendored plugin(s) + VENDOR.md.
    # Only TRACKED modifications outside that scope are dangerous (they could be
    # validate-induced churn in unrelated plugins); untracked files ('??') can't
    # ride along because staging below is explicit, so they're ignored here.
    $allowed = @('VENDOR.md') + ($Plugins | ForEach-Object { "plugins/$($_.name)/" })
    $unexpected = git -C $repoRoot status --porcelain | Where-Object { $_ -notmatch '^\?\?' } | ForEach-Object {
        $path = $_.Substring(3).Trim('"')
        if (($allowed | Where-Object { $path -eq 'VENDOR.md' -or $path.StartsWith($_) })) { $null } else { $path }
    } | Where-Object { $_ }
    if ($unexpected) {
        Write-Host "ABORT: tracked changes outside the vendored plugin(s):" -ForegroundColor Red
        $unexpected | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        Write-Host "Resolve these (e.g. 'git checkout -- <path>' to discard validate churn) and re-run." -ForegroundColor Red
        exit 1
    }

    $names = ($Plugins | ForEach-Object { $_.name }) -join ', '
    foreach ($p in $Plugins) { git -C $repoRoot add "plugins/$($p.name)" }
    git -C $repoRoot add VENDOR.md
    git -C $repoRoot commit -m "chore(vendor): re-pin $names to latest upstream; overlays re-applied"
    Write-Host "Committed to current branch (NOT pushed). Publish is a human decision." -ForegroundColor Green
} else {
    Write-Host "NoCommit set - changes staged in working tree only." -ForegroundColor Yellow
}
