<#
.SYNOPSIS
  Jobs sidecar — thin PS7 HttpListener server for the promoted Jobs app.

  Routes:
    GET  /                         -> jobs.html (rail + kanban + detail + ADO Assigned mode)
    GET  /health                   -> {ok:true}
    GET  /config                   -> jobs.config.json (+ local override merge)
    POST /config/repos             -> register a repo ({key,path,trunk?}) in the gitignored
                                       jobs.config.local.json
    GET  /jobs                     -> read jobs.json (the rich board)
    POST /jobs                     -> upsert a job ({label,branch?,repo?,status?,note?,docs?,docsAppend?,pr?,discoveredFrom?,blockedBy?,underminedBy?,id?});
                                       docsAppend merges into docs (dedup by path) instead of replacing
    DELETE /jobs/{id}               -> delete a job
    GET  /ado/assigned             -> my current-sprint ADO work; az-backed, cached ~120s;
                                       ?refresh=1 bypass, ?demo=1 fixture
    GET  /git/branch?repo=KEY      -> current branch of that repo's main checkout
    GET  /git/branches?repo=KEY    -> local branches (recent first) for the add-job picker
    GET  /git/log?repo=KEY&branch=NAME -> up to 15 commits (merge-base..branch), each with files
    POST /open                     -> open a linked .html doc in the host's default browser
    GET  /pr-preview?repo=KEY&branch=NAME -> the branch rendered as a PR-style page (runs the
                                       external prPreview.script; opt-in via config)
    GET  /poll/{script}            -> read {script}.latest.json (phase, pct, done, status) —
                                       a generic status-file reader
    GET  /briefs/{path}            -> static files from ~/.claude/scheduled-prompts/briefs/
                                       (factory briefs + screenshot PNGs); /briefs/latest.html
                                       always resolves to the newest *-factory-brief.html,
                                       or *-morning-brief.html for ones written pre-rename
    GET  /almanac/{path}           -> static files from ~/.claude/almanac/ (the morning
                                       read); /almanac/latest.html always resolves to the
                                       newest *-almanac.html

  A background PR-status sweep also runs invisibly off the main request loop (no route, no
  button): on the configured cadence (prCheck.intervalSec), it checks each PR-status job's
  linked pr and flips it to Done/Parked when the ADO PR merges/is abandoned. See
  check-pr-status.ps1.

  Invoke: pwsh -NoProfile -File jobs-sidecar.ps1 [-Port 7799]
#>
#Requires -Version 7

param([int]$Port = 7799)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptRoot = $PSScriptRoot
$ConfigPath = Join-Path $ScriptRoot 'jobs.config.json'
$LocalConfigPath = Join-Path $ScriptRoot 'jobs.config.local.json'

# Config loading (base + optional per-machine override). Dot-sourced so the merge
# logic is shared with the tests and $ConfigPath/$LocalConfigPath above are in scope.
. (Join-Path $ScriptRoot 'config-layering.ps1')

# Board data store. dataDir (jobs.config.local.json) puts it outside the repo, e.g. in the lane that owns the data.
$DataDir      = if ((Get-JobsConfig).PSObject.Properties['dataDir']) { (Get-JobsConfig).dataDir } else { $ScriptRoot }
$JobsPath     = Join-Path $DataDir 'jobs.json'
$HtmlPath     = Join-Path $ScriptRoot 'jobs.html'
$BriefsDir    = Join-Path $env:USERPROFILE '.claude\scheduled-prompts\briefs'
# The Almanac pages live outside the Almanac repo on purpose: they are per-day
# artefacts carrying personal content, and the repo is machinery. Same split as
# birth data in the Astrology repo.
$AlmanacDir   = Join-Path $env:USERPROFILE '.claude\almanac'

# --- shared helpers ------------------------------------------------------------

function Send-Json {
    param($Ctx, $Obj, [int]$Code = 200)
    $json  = $Obj | ConvertTo-Json -Compress -Depth 10
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Ctx.Response.StatusCode      = $Code
    $Ctx.Response.ContentType     = 'application/json; charset=utf-8'
    $Ctx.Response.ContentLength64 = $bytes.Length
    $Ctx.Response.AddHeader('Access-Control-Allow-Origin', '*')
    $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Ctx.Response.OutputStream.Close()
}

function Send-Err { param($Ctx, [string]$Msg, [int]$Code = 400); Send-Json $Ctx @{error=$Msg} $Code }

function Send-File { param($Ctx, [string]$Path, [string]$ContentType)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $Ctx.Response.StatusCode      = 200
    $Ctx.Response.ContentType     = $ContentType
    $Ctx.Response.ContentLength64 = $bytes.Length
    $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Ctx.Response.OutputStream.Close()
}

function Read-BodyJson {
    param($Ctx)
    $raw = (New-Object System.IO.StreamReader $Ctx.Request.InputStream).ReadToEnd()
    if ($raw) { $raw | ConvertFrom-Json } else { $null }
}

function Get-Prop {
    # Safe property access for ConvertFrom-Json objects under StrictMode.
    param($Obj, [string]$Name, $Default = '')
    if (-not $Obj) { return $Default }
    $p = $Obj.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value) { $p.Value } else { $Default }
}

function Get-StateDir { Join-Path $env:TEMP 'jobs' }   # cache + status files live under TEMP

function Read-LatestJson {
    param([string]$ScriptName)
    $path = Join-Path (Get-StateDir) "$ScriptName.latest.json"
    if (-not (Test-Path $path)) { return $null }
    try { Get-Content $path -Raw | ConvertFrom-Json } catch { $null }
}

# --- rich board: /jobs CRUD (jobs.json) ---------------------------------------

function Read-Jobs {
    if (-not (Test-Path $JobsPath)) { return [pscustomobject]@{jobs=@()} }
    Get-Content $JobsPath -Raw | ConvertFrom-Json
}

function Save-Jobs { param($Data); $Data | ConvertTo-Json -Depth 5 | Set-Content $JobsPath -Encoding utf8 }

function New-JobId { [System.Guid]::NewGuid().ToString('N').Substring(0,8) }

function Repair-JobNums {
    # One-time migration: assign sequential nums to jobs that pre-date this field.
    # Sorts unnumbered jobs by createdAt (ISO 8601 sorts lexicographically).
    $data = Read-Jobs
    $unnumbered = @($data.jobs | Where-Object { -not $_.PSObject.Properties['num'] -or $null -eq $_.num })
    if (-not $unnumbered.Count) { return }
    $maxNum = ($data.jobs | ForEach-Object {
        $p = $_.PSObject.Properties['num']; if ($p -and $null -ne $p.Value) { [int]$p.Value } else { 0 }
    } | Measure-Object -Maximum).Maximum
    foreach ($j in ($unnumbered | Sort-Object { $_.createdAt })) {
        $maxNum++
        $j | Add-Member -NotePropertyName num -NotePropertyValue $maxNum -Force
    }
    Save-Jobs $data
}

function Repair-JobUpdatedAt {
    # One-time migration: seed updatedAt from createdAt for jobs that pre-date the
    # field. From here on the upsert stamps it on every write.
    $data = Read-Jobs
    $stale = @($data.jobs | Where-Object { -not $_.PSObject.Properties['updatedAt'] -or -not $_.updatedAt })
    if (-not $stale.Count) { return }
    foreach ($j in $stale) {
        $j | Add-Member -NotePropertyName updatedAt -NotePropertyValue $j.createdAt -Force
    }
    Save-Jobs $data
}

function Get-NextJobNum {
    # Pure: the num to stamp on the next created job. Monotonic — the stored nextNum acts
    # as a floor so deleting the highest job doesn't hand its number to the next create,
    # which would silently repoint any "#N" cross-reference sitting in a note. Falls back
    # to max+1 on a board written before the field existed, so it self-heals on first write.
    param($Data)
    $maxNum = ($Data.jobs | ForEach-Object {
        $p = $_.PSObject.Properties['num']; if ($p -and $null -ne $p.Value) { [int]$p.Value } else { 0 }
    } | Measure-Object -Maximum).Maximum
    [Math]::Max([int](Get-Prop $Data 'nextNum' 0), [int]$maxNum + 1)
}

function Test-KnownRepo {
    # Pure: is $Key present in the config's repos map? An empty key means "no repo pinned",
    # which is legitimate, so it passes. No I/O, so it's testable without a config file.
    param([string]$Key, $Repos)
    if (-not $Key) { return $true }
    [bool]($Repos -and $Repos.PSObject.Properties[$Key])
}

function Merge-DocsAppend {
    # Merge docsAppend entries into docs instead of replacing the array (dedup by path,
    # the incoming entry winning so a re-link can rename). This is the agent-safe write:
    # a replace-shaped `docs` from a worker is how a job silently loses its other links.
    param($Docs, $Append)
    $append = @(@($Append) | Where-Object { $_ -ne $null })
    $incomingPaths = @($append | ForEach-Object { $_.path })
    $kept = @(@($Docs) | Where-Object { $_ -ne $null -and $_.path -notin $incomingPaths })
    return @($kept + $append)
}

function Get-BlockedByProblem {
    # Pure: $null when $Value is an acceptable job-number array, else the sentence to 400
    # with. Entries are job NUMBERS, not ids — that's how a note already cross-references a
    # job ("GATED BY #137"), and it's what the card chips render. An id looks close enough
    # to a number that passing one silently would point at nothing, so say which entry is
    # wrong. Shared by blockedBy and underminedBy; $FieldName names the field in the message.
    param($Value, [string]$FieldName = 'blockedBy')
    if ($null -eq $Value) { return $null }
    if ($Value -is [string] -or $Value -isnot [System.Collections.IEnumerable]) {
        return "$FieldName must be an array of job numbers, got '$Value'"
    }
    foreach ($n in $Value) {
        if ($null -eq $n -or "$n" -notmatch '^\s*\d+\s*$') { return "$FieldName entry '$n' is not a job number" }
    }
    return $null
}

function Get-TypeProblem {
    # Pure: $null when $Value is an acceptable type. The type names the artefact that
    # closes the job (task -> a merged change, research -> prose), and the Done gate keys
    # off it — an unknown value would silently exempt a job from the gate, so reject it
    # by name. Absent/empty is untyped, the truthful reading for every job predating the
    # field.
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ("$Value" -in @('task', 'research')) { return $null }
    return "type must be 'task' or 'research', got '$Value'"
}

function Get-NextProblem {
    # Pure: $null when $Value is an acceptable next flag. next is the curated short list —
    # the deliberate aiming act — so only a real boolean counts; a truthy string sneaking
    # through would put a job on the list nobody chose.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [bool]) { return $null }
    return "next must be true or false, got '$Value'"
}

function Get-DoneGateProblem {
    # Pure: $null when this upsert may proceed, else the 400 sentence. Fires only on a
    # transition INTO Done, so nothing already closed is held hostage and the hourly
    # PR-merge sweep (task jobs carry pr by construction) sails through. The artefact
    # required is the type's closing contract: research closes with prose, anything else
    # closes with a pr or prose. "Effective" values are post-merge — body wins when the
    # key is present, else the stored value.
    param($Job, $Existing)
    $effStatus = if ($Job.PSObject.Properties['status'] -and $Job.status) { $Job.status }
                 elseif ($Existing) { Get-Prop $Existing 'status' } else { 'Planned' }
    if ($effStatus -ne 'Done') { return $null }
    if ($Existing -and (Get-Prop $Existing 'status') -eq 'Done') { return $null }

    $effType = if ($Job.PSObject.Properties['type']) { $Job.type } elseif ($Existing) { Get-Prop $Existing 'type' } else { $null }
    $effNote = if ($Job.PSObject.Properties['note']) { $Job.note } elseif ($Existing) { Get-Prop $Existing 'note' } else { $null }
    $effPr   = if ($Job.PSObject.Properties['pr'])   { $Job.pr }   elseif ($Existing) { Get-Prop $Existing 'pr' }   else { $null }
    $hasNote = -not [string]::IsNullOrWhiteSpace("$effNote")
    $hasPr   = -not [string]::IsNullOrWhiteSpace("$effPr")

    if ("$effType" -eq 'research') {
        if (-not $hasNote) { return 'research closes with a finding - Done needs a non-empty note' }
        return $null
    }
    if (-not ($hasPr -or $hasNote)) { return 'Done needs a pr or a non-empty note - the artefact that closed it' }
    return $null
}

function ConvertTo-BlockedBy {
    # Pure: normalise a validated blockedBy to an int array, so a blocker written as "137"
    # still matches job #137 when the board looks it up.
    param($Value)
    # Comma-wrapped: a bare empty array leaves a function as $null, which would land in
    # jobs.json as a null blockedBy rather than "no blockers".
    ,@(@($Value) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
}

function Merge-JobUpsert {
    # Pure: computes the job to persist for a POST /jobs body. $Existing -> update (mutated
    # in place, field-by-field, an omitted field falling back to its current value); $null ->
    # create (a fresh job, $NextNum stamped as its sequential num). No I/O, so it's testable
    # without an HttpListenerContext.
    param($Job, $Existing, [int] $NextNum)
    if ($Existing) {
        $Existing.label  = Get-Prop $Job 'label' $Existing.label
        $Existing.branch = Get-Prop $Job 'branch' $Existing.branch
        if ($Existing.PSObject.Properties['repo']) { $Existing.repo = Get-Prop $Job 'repo' $Existing.repo }
        else { $Existing | Add-Member -NotePropertyName repo -NotePropertyValue (Get-Prop $Job 'repo') }
        if ($Existing.PSObject.Properties['pr']) { $Existing.pr = Get-Prop $Job 'pr' $Existing.pr }
        else { $Existing | Add-Member -NotePropertyName pr -NotePropertyValue (Get-Prop $Job 'pr') }
        # Points at the id of the job this one was discovered while working on. Absent means a
        # root job, which is the truthful reading for every job predating the field — so unlike
        # num and updatedAt there is nothing to backfill.
        if ($Existing.PSObject.Properties['discoveredFrom']) { $Existing.discoveredFrom = Get-Prop $Job 'discoveredFrom' $Existing.discoveredFrom }
        else { $Existing | Add-Member -NotePropertyName discoveredFrom -NotePropertyValue (Get-Prop $Job 'discoveredFrom') }
        # Binary type naming the artefact that closes the job (task -> merged change, research -> prose).
        # Absent/empty is untyped, the truthful reading for every job predating the field.
        if ($Existing.PSObject.Properties['type']) { $Existing.type = Get-Prop $Job 'type' $Existing.type }
        else { $Existing | Add-Member -NotePropertyName type -NotePropertyValue (Get-Prop $Job 'type') }
        # On the curated short list? Presence-tested so an explicit false takes a job off
        # the list; an omitted key leaves the list alone.
        $next = if ($Job.PSObject.Properties['next']) { [bool]$Job.next } else { [bool](Get-Prop $Existing 'next' $false) }
        $Existing | Add-Member -NotePropertyName next -NotePropertyValue $next -Force
        # The job numbers gating this one. An omitted key keeps the current blockers, an explicit
        # [] clears them — which is the common edit, since a gate lifting is what blockedBy is for.
        # That's why presence is tested rather than leaning on Get-Prop's default: an empty array
        # reads as absent there, so the fallback would make blockers unclearable. Old jobs have no
        # such property at all, hence Add-Member over assignment.
        $blockedBy = if ($Job.PSObject.Properties['blockedBy']) { $Job.blockedBy } else { Get-Prop $Existing 'blockedBy' @() }
        $Existing | Add-Member -NotePropertyName blockedBy -NotePropertyValue (ConvertTo-BlockedBy $blockedBy) -Force
        # The job numbers whose findings challenge this one's premise. Same merge shape as
        # blockedBy (omitted keeps, explicit [] clears — clearing is how a human records
        # "premise survived re-examination"). Unlike a gate, an undermining never lifts by
        # itself, so the only writers are the finding's recorder and the human who clears it.
        $underminedBy = if ($Job.PSObject.Properties['underminedBy']) { $Job.underminedBy } else { Get-Prop $Existing 'underminedBy' @() }
        $Existing | Add-Member -NotePropertyName underminedBy -NotePropertyValue (ConvertTo-BlockedBy $underminedBy) -Force
        $Existing.status = Get-Prop $Job 'status' $Existing.status
        $Existing.note   = Get-Prop $Job 'note'   $Existing.note
        $Existing.docs   = @(@(Get-Prop $Job 'docs'   (Get-Prop $Existing 'docs' @())) | Where-Object { $_ -ne $null })
        if ($Job.PSObject.Properties['docsAppend']) { $Existing.docs = @(Merge-DocsAppend $Existing.docs $Job.docsAppend) }
        $Existing | Add-Member -NotePropertyName updatedAt -NotePropertyValue (Get-Date -Format 'o') -Force
        return $Existing
    }
    return [pscustomobject]@{
        id        = New-JobId
        num       = $NextNum
        label     = Get-Prop $Job 'label'
        branch    = Get-Prop $Job 'branch'
        repo      = Get-Prop $Job 'repo'
        pr        = Get-Prop $Job 'pr'
        discoveredFrom = Get-Prop $Job 'discoveredFrom'
        type      = Get-Prop $Job 'type'
        next      = [bool](Get-Prop $Job 'next' $false)
        blockedBy = ConvertTo-BlockedBy (Get-Prop $Job 'blockedBy' @())
        underminedBy = ConvertTo-BlockedBy (Get-Prop $Job 'underminedBy' @())
        status    = Get-Prop $Job 'status' 'Planned'
        note      = Get-Prop $Job 'note'
        # Wrapped because an if used as a value unrolls: a lone doc would be saved as an object, and
        # the board only renders an array.
        docs      = @(if ($Job.PSObject.Properties['docsAppend']) { Merge-DocsAppend @(@(Get-Prop $Job 'docs' @()) | Where-Object { $_ -ne $null }) $Job.docsAppend }
                    else { @(Get-Prop $Job 'docs' @()) | Where-Object { $_ -ne $null } })
        createdAt = (Get-Date -Format 'o')
        updatedAt = (Get-Date -Format 'o')
    }
}

function Handle-GetJobs { param($Ctx); Send-Json $Ctx (Read-Jobs) }

function Handle-PostJob { param($Ctx)
    $job = Read-BodyJson $Ctx
    if (-not $job) { Send-Err $Ctx 'body required'; return }

    # A repo key missing from config.repos costs nothing at write time and then renders as
    # "unknown repo" in the commit graph much later, far from the typo. Reject it here and
    # name the valid keys, so the error is self-correcting. Only checked when the body
    # actually carries a repo — an update that omits it keeps whatever the job already had,
    # which may legitimately name a repo this machine's config doesn't know.
    $repoKey = Get-Prop $job 'repo'
    $repos   = Get-Prop (Get-JobsConfig) 'repos' $null
    if (-not (Test-KnownRepo $repoKey $repos)) {
        $valid = (($repos.PSObject.Properties.Name | Sort-Object) -join ', ')
        Send-Err $Ctx "unknown repo key '$repoKey' - valid keys: $valid"; return
    }

    # Read straight off the object rather than through Get-Prop: returning a value from a
    # function unrolls it, so a one-blocker [137] would arrive here as a bare 137 and be
    # rejected as "not an array" — which is the single commonest body this endpoint gets.
    $blockedProblem = if ($job.PSObject.Properties['blockedBy']) { Get-BlockedByProblem $job.blockedBy } else { $null }
    if ($blockedProblem) { Send-Err $Ctx $blockedProblem; return }

    $underminedProblem = if ($job.PSObject.Properties['underminedBy']) { Get-BlockedByProblem $job.underminedBy -FieldName 'underminedBy' } else { $null }
    if ($underminedProblem) { Send-Err $Ctx $underminedProblem; return }

    $typeProblem = Get-TypeProblem (Get-Prop $job 'type')
    if ($typeProblem) { Send-Err $Ctx $typeProblem; return }

    $nextProblem = if ($job.PSObject.Properties['next']) { Get-NextProblem $job.next } else { $null }
    if ($nextProblem) { Send-Err $Ctx $nextProblem; return }

    $data = Read-Jobs
    $jobs = [System.Collections.Generic.List[object]] @($data.jobs)

    $jobId    = Get-Prop $job 'id'
    $existing = $jobs | Where-Object { $_.id -eq $jobId } | Select-Object -First 1
    if (-not $existing -and -not (Get-Prop $job 'label')) { Send-Err $Ctx 'label required for new jobs'; return }

    $doneProblem = Get-DoneGateProblem $job $existing
    if ($doneProblem) { Send-Err $Ctx $doneProblem; return }

    $next     = Get-NextJobNum $data
    $upserted = Merge-JobUpsert -Job $job -Existing $existing -NextNum $next
    if (-not $existing) {
        $jobs.Add($upserted)
        $data | Add-Member -NotePropertyName nextNum -NotePropertyValue ($next + 1) -Force
    }

    $data.jobs = $jobs.ToArray()
    Save-Jobs $data
    Send-Json $Ctx $upserted
}

function Handle-DeleteJob { param($Ctx, [string]$Id)
    $data = Read-Jobs
    $data.jobs = @($data.jobs | Where-Object { $_.id -ne $Id })
    Save-Jobs $data
    Send-Json $Ctx $data
}

# --- /config -------------------------------------------------------------------

function Handle-GetConfig { param($Ctx)
    $cfg = Get-JobsConfig
    Send-Json $Ctx $cfg
}

function Handle-PostConfigRepo { param($Ctx)
    # Register a repo from the UI's "+ Add repo" affordance. Writes to the GITIGNORED
    # jobs.config.local.json only — the committed config ships no repos, so a fresh clone
    # wires up its own without a code or tracked-file change.
    $body = Read-BodyJson $Ctx
    if (-not $body) { Send-Err $Ctx 'body required'; return }

    $key   = ([string](Get-Prop $body 'key')).Trim()
    $path  = ([string](Get-Prop $body 'path')).Trim()
    $trunk = ([string](Get-Prop $body 'trunk')).Trim()
    if (-not $trunk) { $trunk = 'master' }

    if (-not $key)  { Send-Err $Ctx 'key required'; return }
    if (-not $path) { Send-Err $Ctx 'path required'; return }
    # The key becomes a JSON property and travels in query strings (/git/log?repo=KEY), so
    # keep it to characters that survive both without escaping.
    if ($key -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        Send-Err $Ctx 'key must start alphanumeric and contain only letters, digits, dot, dash or underscore'
        return
    }
    if (-not (Test-Path -LiteralPath $path -PathType Container)) { Send-Err $Ctx "path not found: $path"; return }
    # A path that isn't a work tree would register fine and then draw an empty commit graph
    # for ever, with nothing to point at. Rejecting it here is the only honest moment.
    if (-not (Invoke-Git $path @('rev-parse','--is-inside-work-tree')).ok) {
        Send-Err $Ctx "not a git repository: $path"
        return
    }

    $local = $null
    if (Test-Path $LocalConfigPath) {
        try { $local = Get-Content $LocalConfigPath -Raw | ConvertFrom-Json }
        catch { Send-Err $Ctx 'jobs.config.local.json is not valid JSON — fix it by hand before adding a repo' 409; return }
    }

    $updated = Merge-RepoUpsert -LocalConfig $local -Key $key -Path $path -Trunk $trunk
    $updated | ConvertTo-Json -Depth 10 | Set-Content $LocalConfigPath -Encoding utf8

    Send-Json $Ctx @{ key = $key; path = $path; trunk = $trunk; repos = (Get-JobsConfig).repos }
}

# --- git graph -------------------------------------------------------------------
# Jobs pin a repo KEY; we resolve path + trunk from config.repos and shell out to
# git. Worktrees are a non-issue: a branch checked out in a worktree still lives in
# the main repo's ref store, so `git -C <root> log <branch>` reads it fine.

function Resolve-Repo {
    param([string]$Key)
    if (-not $Key) { return $null }
    $cfg   = Get-JobsConfig
    $repos = Get-Prop $cfg 'repos' $null
    if (-not $repos) { return $null }
    $entry = $repos.PSObject.Properties[$Key]
    if ($entry) { $entry.Value } else { $null }
}

function Invoke-Git {
    # Returns {ok,out[]}. Non-zero exit (e.g. an intentional rev-parse --verify miss)
    # is data, not an error — try/catch absorbs PSNativeCommand error-action quirks.
    # git writes UTF-8, but PowerShell decodes native stdout via [Console]::OutputEncoding
    # (an OEM codepage by default on Windows) — em dashes in commit messages come out as
    # mojibake. Force UTF-8 for the call, restore after.
    param([string]$Path, [string[]]$GitArgs)
    $prevEnc = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $out = & git -C $Path @GitArgs 2>$null
        [pscustomobject]@{ ok = ($LASTEXITCODE -eq 0); out = @($out) }
    } catch {
        [pscustomobject]@{ ok = $false; out = @() }
    } finally {
        [Console]::OutputEncoding = $prevEnc
    }
}

function Handle-GitBranch { param($Ctx)
    $key  = $Ctx.Request.QueryString['repo']
    $repo = Resolve-Repo $key
    if (-not $repo) { Send-Err $Ctx "unknown repo: $key" 404; return }
    $r = Invoke-Git $repo.path @('rev-parse','--abbrev-ref','HEAD')
    if (-not $r.ok) { Send-Json $Ctx @{repo=$key; branch=$null; error='not a git repo'}; return }
    Send-Json $Ctx @{repo=$key; branch=($r.out | Select-Object -First 1)}
}

function Handle-GitBranches { param($Ctx)
    $key  = $Ctx.Request.QueryString['repo']
    $repo = Resolve-Repo $key
    if (-not $repo) { Send-Err $Ctx "unknown repo: $key" 404; return }
    $r = Invoke-Git $repo.path @('branch','--format=%(refname:short)','--sort=-committerdate')
    $branches = if ($r.ok) { @($r.out | Where-Object { $_ }) } else { @() }
    Send-Json $Ctx @{repo=$key; branches=$branches}
}

function Handle-GitLog { param($Ctx)
    $key    = $Ctx.Request.QueryString['repo']
    $branch = $Ctx.Request.QueryString['branch']
    $repo   = Resolve-Repo $key
    if (-not $repo)    { Send-Err $Ctx "unknown repo: $key" 404; return }
    if (-not $branch)  { Send-Err $Ctx 'branch required'; return }

    $path  = $repo.path
    $trunk = Get-Prop $repo 'trunk' 'master'

    $chk = Invoke-Git $path @('rev-parse','--verify','--quiet', "$branch^{commit}")
    if (-not $chk.ok) { Send-Json $Ctx @{repo=$key; branch=$branch; commits=@(); error='branch not found'}; return }

    # Feature branch -> show only its own commits (merge-base..branch). Trunk, or a
    # branch with no shared base, falls back to its last 15 commits. Always capped at 15.
    $range = $branch
    if ($branch -ne $trunk) {
        $mb = Invoke-Git $path @('merge-base', $trunk, $branch)
        $base = if ($mb.ok) { ($mb.out | Select-Object -First 1) } else { $null }
        if ($base) { $range = "$($base.Trim())..$branch" }
    }

    $US = [char]0x1f; $RS = [char]0x1e
    $fmt  = "%H$US%h$US%an$US%ar$US%s$US%b$RS"
    $meta = Invoke-Git $path @('log', $range, '-n', '15', "--format=$fmt")
    if (-not $meta.ok) {
        $range = $branch
        $meta  = Invoke-Git $path @('log', $range, '-n', '15', "--format=$fmt")
    }

    # File lists in one call: %x1e<hash> then the commit's name-status lines.
    $files = @{}
    $fr = Invoke-Git $path @('log', $range, '-n', '15', '--name-status', "--format=$RS%H")
    if ($fr.ok) {
        foreach ($chunk in (($fr.out -join "`n") -split [string]$RS)) {
            $lines = @($chunk -split "`n" | Where-Object { $_ -ne '' })
            if ($lines.Count -lt 1) { continue }
            $hash = $lines[0].Trim()
            $fl = @()
            if ($lines.Count -gt 1) {
                foreach ($ln in $lines[1..($lines.Count-1)]) {
                    if ($ln -match '^(\S+)\t(.+)$') { $fl += [pscustomobject]@{ status=$Matches[1]; path=$Matches[2] } }
                }
            }
            $files[$hash] = $fl
        }
    }

    $commits = @()
    foreach ($rec in (($meta.out -join "`n") -split [string]$RS)) {
        if (-not $rec.Trim()) { continue }
        $parts = $rec -split [string]$US
        if ($parts.Count -lt 6) { continue }
        $hash = $parts[0].Trim()
        $commits += [pscustomobject]@{
            hash    = $hash
            short   = $parts[1]
            author  = $parts[2]
            relDate = $parts[3]
            subject = $parts[4]
            body    = $parts[5].Trim()
            files   = @($files[$hash])
        }
    }

    Send-Json $Ctx @{repo=$key; branch=$branch; trunk=$trunk; range=$range; commits=$commits}
}

function Handle-OpenDoc { param($Ctx)
    # Open a linked job document in the host's default browser. The detail card only
    # routes LOCAL .html here (URLs and editor files it opens itself), so we allowlist
    # html/htm and Start-Process the file — no file bytes over the wire.
    $body = Read-BodyJson $Ctx
    $p = if ($body) { [string]$body.path } else { $null }
    if (-not $p) { Send-Err $Ctx 'path required'; return }
    if ($p -notmatch '\.html?$') { Send-Err $Ctx 'only .html/.htm can be opened in the browser' 400; return }
    if (-not (Test-Path -LiteralPath $p)) { Send-Err $Ctx "file not found: $p" 404; return }
    Start-Process -FilePath $p
    Send-Json $Ctx @{opened = $true; path = $p}
}

# --- PR preview --------------------------------------------------------------------
# Renders a job's branch as the PR it would become, by shelling out to an external preview
# script (Show-PrPreview.ps1 in dot-pwsh) and serving the page it writes. Gated by
# prPreview.enabled + prPreview.script in config, as the script lives outside this repo.

function Get-PrPreviewScript {
    param($Config)
    $c = Get-Prop $Config 'prPreview' $null
    $script = [string](Get-Prop $c 'script')
    if ((Get-Prop $c 'enabled' $false) -and $script -and (Test-Path -LiteralPath $script -PathType Leaf)) { $script } else { $null }
}

function Invoke-PrPreview {
    # Returns {ok, html, output}. -NoOpen matters: without it the script opens the page in
    # the host's browser as well as handing it back to whoever asked.
    param([string]$Script, [string]$RepoPath, [string]$Branch, [string]$Base)
    $outFile = Join-Path (Get-StateDir) "pr-preview-$([guid]::NewGuid().ToString('N')).html"
    try {
        $output = & "$PSHOME\pwsh.exe" -NoProfile -File $Script -Repo $RepoPath -Branch $Branch -Base $Base -OutFile $outFile -NoOpen 2>&1
        $ok = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $outFile)
        [pscustomobject]@{
            ok     = $ok
            html   = if ($ok) { [IO.File]::ReadAllText($outFile) } else { $null }
            output = ($output | Out-String).Trim()
        }
    } finally {
        Remove-Item -LiteralPath $outFile -ErrorAction SilentlyContinue
    }
}

function Send-Html { param($Ctx, [string]$Html, [int]$Code = 200)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Html)
    $Ctx.Response.StatusCode      = $Code
    $Ctx.Response.ContentType     = 'text/html; charset=utf-8'
    $Ctx.Response.ContentLength64 = $bytes.Length
    $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Ctx.Response.OutputStream.Close()
}

function Handle-GetPrPreview { param($Ctx)
    # Opened as a plain link in a new tab, so failures come back as a readable page, not JSON.
    $fail = { param($Msg, $Code)
        $body = [System.Net.WebUtility]::HtmlEncode($Msg)
        Send-Html $Ctx "<!doctype html><meta charset=utf-8><title>PR preview failed</title><body style='font:14px system-ui;padding:24px'><h3>PR preview failed</h3><pre style='white-space:pre-wrap'>$body</pre>" $Code
    }
    $script = Get-PrPreviewScript (Get-JobsConfig)
    if (-not $script) { & $fail 'PR preview not enabled (prPreview.enabled + prPreview.script in jobs.config.local.json).' 404; return }
    $key    = $Ctx.Request.QueryString['repo']
    $branch = $Ctx.Request.QueryString['branch']
    $repo   = Resolve-Repo $key
    if (-not $repo)   { & $fail "unknown repo: $key" 404; return }
    if (-not $branch) { & $fail 'branch required' 400; return }
    $trunk = [string](Get-Prop $repo 'trunk' 'master')
    $r = Invoke-PrPreview -Script $script -RepoPath $repo.path -Branch $branch -Base $trunk
    if ($r.ok) { Send-Html $Ctx $r.html } else { & $fail $r.output 500 }
}

# --- dated-artefact static routes ------------------------------------------------
# Serves folders of dated HTML pages (plus their images) over the same localhost +
# Tailscale route as everything else, each with a `latest.html` that always resolves to
# the newest page so nothing has to be edited per run. Two consumers today:
#   /briefs/   -> ~/.claude/scheduled-prompts/briefs/  (the factory brief + screenshots)
#   /almanac/  -> ~/.claude/almanac/                   (the morning read)
# Path-traversal guarded since this port can be Tailscale-exposed.
#
# One resolver, parametrised by the newest-file glob, rather than a copy per consumer:
# the traversal guard below is the security boundary for anything served here, and a
# second copy of it is a second thing to get right.

# Takes a list of globs, not one, so a renamed artefact doesn't orphan its history:
# the factory brief used to be written as *-morning-brief.html and every existing one
# still is. Matching both keeps latest.html resolving across the rename.
function Get-LatestFile {
    param([string]$Dir, [string[]]$Patterns)
    if (-not (Test-Path -LiteralPath $Dir)) { return $null }
    $found = foreach ($pattern in $Patterns) {
        Get-ChildItem -LiteralPath $Dir -Filter $pattern -File -ErrorAction SilentlyContinue
    }
    $found | Sort-Object Name -Descending | Select-Object -First 1
}

# Maps a requested <subpath> onto a real file under $Root, or returns $null if it
# doesn't resolve to one (missing file, empty folder, or an escape attempt like
# '../jobs.config.local.json' trying to resolve outside the served folder).
function Resolve-StaticFile {
    param([string]$Root, [string]$RequestedPath, [string[]]$LatestPattern)

    if ([string]::IsNullOrWhiteSpace($RequestedPath) -or $RequestedPath -eq 'latest.html') {
        $latest = Get-LatestFile -Dir $Root -Patterns $LatestPattern
        return $(if ($latest) { $latest.FullName } else { $null })
    }

    $decoded = [System.Uri]::UnescapeDataString($RequestedPath)
    if ($decoded -match '\.\.') { return $null }  # reject outright; belt-and-braces on top of the resolve check below

    $base = [System.IO.Path]::GetFullPath($Root).TrimEnd([System.IO.Path]::DirectorySeparatorChar)
    $full = [System.IO.Path]::GetFullPath((Join-Path $Root $decoded))
    if ($full -ne $base -and -not $full.StartsWith($base + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
    return $full
}

function Get-StaticContentType {
    param([string]$Path)
    switch ([System.IO.Path]::GetExtension($Path).ToLowerInvariant()) {
        '.html' { 'text/html; charset=utf-8' }
        '.png'  { 'image/png' }
        '.jpg'  { 'image/jpeg' }
        '.jpeg' { 'image/jpeg' }
        '.svg'  { 'image/svg+xml' }
        default { 'application/octet-stream' }
    }
}

function Handle-GetStatic {
    param($Ctx, [string]$RequestedPath, [string]$Root, [string[]]$LatestPattern, [string]$Label)
    $file = Resolve-StaticFile -Root $Root -RequestedPath $RequestedPath -LatestPattern $LatestPattern
    if (-not $file) { Send-Err $Ctx "$Label not found: $RequestedPath" 404; return }
    Send-File $Ctx $file (Get-StaticContentType $file)
}

function Handle-GetBrief {
    param($Ctx, [string]$RequestedPath, [string]$BriefsDir)
    Handle-GetStatic $Ctx $RequestedPath $BriefsDir @('*-factory-brief.html', '*-morning-brief.html') 'brief'
}

function Handle-GetAlmanac {
    param($Ctx, [string]$RequestedPath, [string]$AlmanacDir)
    Handle-GetStatic $Ctx $RequestedPath $AlmanacDir @('*-almanac.html') 'almanac'
}

# --- Shadow day pane ---------------------------------------------------------
# View-only window onto the shadow-day loop (jobs #183 / #184). Everything is parsed from the
# files the runs wrote (day markdown, stage-lined logs, ledger.json) plus the two scheduled
# tasks; nothing here writes. Gated by shadow.enabled in config because the folder is personal
# and this repo is public.
function Get-ShadowConfig {
    $c = (Get-JobsConfig).shadow
    if ($c -and $c.enabled -and $c.dir -and (Test-Path -LiteralPath $c.dir -PathType Container)) { $c } else { $null }
}

function Get-MdSection {
    param([string]$Text, [string]$Heading)
    $m = [regex]::Match($Text, '(?ms)^## ' + [regex]::Escape($Heading) + '\s*$(.*?)(?=^## |\z)')
    if ($m.Success) { $m.Groups[1].Value } else { '' }
}

function Read-ShadowLog {
    param([string]$Path, [string]$Mode)
    $defs = if ($Mode -eq 'morning') {
        @(@{k='gather'; m='gathering inputs'}, @{k='board'; m='board snapshot'}, @{k='claude'; m='running claude'},
          @{k='out'; m='\[OK\] .*\.md \('}, @{k='dm'; m='DM sent'}, @{k='ledger'; m='ledger appended'})
    } else {
        @(@{k='gather'; m='gathering inputs'}, @{k='board'; m='board snapshot'}, @{k='flatten'; m='flattening transcripts'},
          @{k='claude'; m='running claude'}, @{k='out'; m='\[OK\] .*\.md \('}, @{k='dm'; m='DM sent'}, @{k='ledger'; m='ledger appended'})
    }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $lines = @(Get-Content -LiteralPath $Path | Where-Object { $_ -match '^\[\d\d:\d\d:\d\d\] ' })
    if (-not $lines.Count) { return $null }
    $failed = [bool]($lines | Where-Object { $_ -match '\[FAIL\]' })
    $skipped = [bool]($lines | Where-Object { $_ -match 'weekend or leave day|already has a Compare section' })
    $stages = @(); $lastDone = -1
    for ($i = 0; $i -lt $defs.Count; $i++) {
        $hit = $lines | Where-Object { $_ -match $defs[$i].m } | Select-Object -First 1
        $stages += [ordered]@{ key = $defs[$i].k; state = $(if ($hit) { 'done' } else { 'pending' }); at = $(if ($hit) { $hit.Substring(1, 8) } else { $null }) }
        if ($hit) { $lastDone = $i }
    }
    if ($failed -and $lastDone + 1 -lt $stages.Count) { $stages[$lastDone + 1].state = 'failed' }
    [ordered]@{
        mode = $Mode; startedAt = $lines[0].Substring(1, 8); finishedAt = $lines[-1].Substring(1, 8)
        ok = (-not $failed) -and (($stages | Where-Object key -eq 'out').state -eq 'done')
        failed = $failed; skipped = $skipped; stages = $stages; lines = $lines.Count
    }
}

function Read-ShadowDay {
    param([string]$ShadowDir, [string]$Date, $Ledger)
    $text = Get-Content -LiteralPath (Join-Path $ShadowDir "$Date.md") -Raw
    $plan = @()
    foreach ($m in [regex]::Matches((Get-MdSection $text 'Plan'), '(?m)^\s*-\s+\*\*(.+?)\*\*\s*(?:--|-|:)?\s*(.*)$')) {
        $why = $m.Groups[2].Value.Trim()
        $disp = if ($why -match "(?i)doesn'?t fire|nothing to shadow|does not fire") { 'off' }
                elseif ($why -match '(?i)shadow-safe') { 'do' }
                else { 'note' }
        $plan += [ordered]@{ task = $m.Groups[1].Value.Trim(); why = $why; disposition = $disp }
    }
    # Days before the bullet contract laid the plan out as a table (time | task | why | safe?).
    if (-not $plan.Count) {
        foreach ($line in ((Get-MdSection $text 'Plan') -split "`n")) {
            if ($line -notmatch '^\s*\|') { continue }
            $cells = @(($line.Trim().Trim('|') -split '\|') | ForEach-Object { $_.Trim() })
            if ($cells.Count -lt 4 -or $cells[0] -match '^-+$' -or $cells[1] -in 'Task', 'task') { continue }
            $safe = $cells[-1]
            $disp = if ($safe -match "(?i)doesn'?t fire|nothing to shadow|does not fire|^no\b") { 'off' } elseif ($safe -match '(?i)^do\b|shadow-safe|^yes') { 'do' } else { 'note' }
            $plan += [ordered]@{ task = ($cells[1] -replace '`', ''); why = "$($cells[0]) - $($cells[2])"; disposition = $disp }
        }
    }
    $rowsFor = @(); if ($Ledger) { $rowsFor = @($Ledger.tasks | Where-Object date -eq $Date) }
    $sc = Get-MdSection $text 'Scorecard'
    $score = [ordered]@{}
    foreach ($k in 'matched', 'missed', 'extra', 'deferred') {
        $n = [regex]::Match($sc, "(?i)\b$k\W{0,3}(\d+)").Groups[1].Value
        if (-not $n -and $rowsFor.Count) { $n = @($rowsFor | Where-Object verdict -eq $k).Count }
        $score[$k] = $(if ($n) { [int]$n } else { 0 })
    }
    $nss = [regex]::Match($sc, '(?i)not-shadow-safe\W{0,3}(\d+)').Groups[1].Value
    if (-not $nss -and $rowsFor.Count) { $nss = @($rowsFor | Where-Object verdict -eq 'not-shadow-safe').Count }
    $score['notShadowSafe'] = $(if ($nss) { [int]$nss } else { 0 })
    $bullets = { param($s) @([regex]::Matches($s, '(?m)^\s*-\s+(.+)$') | ForEach-Object { $_.Groups[1].Value.Trim() }) }
    $questions = @([regex]::Matches((Get-MdSection $text 'Questions for Gerhard'), '(?m)^\s*(\d+)[.)]\s+(.+)$') | ForEach-Object { [ordered]@{ n = [int]$_.Groups[1].Value; text = $_.Groups[2].Value.Trim() } })
    $scLines = @($sc -split "`n" | Where-Object { $_ -match '\S' })
    [ordered]@{
        date = $Date
        leave = [bool]($text -match 'Weekend or leave day')
        noPlan = [bool]($text -match 'no morning plan was produced')
        sections = @([regex]::Matches($text, '(?m)^## (.+)$') | ForEach-Object { $_.Groups[1].Value.Trim() })
        hasCompare = [bool]($text -match '(?m)^## Compare')
        fromGerhard = @(& $bullets (Get-MdSection $text 'From Gerhard'))
        plan = $plan
        needs = @(& $bullets (Get-MdSection $text 'Needs Gerhard'))
        score = $score
        scorecard = $(if ($scLines.Count) { ($scLines -join ' ').Trim() } else { '' })
        tweaks = @(& $bullets (Get-MdSection $text 'Tweaks'))
        questions = $questions
        compare = @($rowsFor | ForEach-Object { [ordered]@{ task = $_.task; plan = $_.plan; actual = $_.actual; verdict = $_.verdict; note = $_.note } })
        runs = [ordered]@{
            morning = Read-ShadowLog (Join-Path $ShadowDir "$Date-morning.log") 'morning'
            evening = Read-ShadowLog (Join-Path $ShadowDir "$Date-evening.log") 'evening'
        }
        slack = @($(if ($Ledger) { $Ledger.runs | Where-Object { $_.date -eq $Date -and $_.slackPermalink } | ForEach-Object { [ordered]@{ mode = $_.mode; url = $_.slackPermalink } } }))
        files = @(Get-ChildItem -LiteralPath $ShadowDir -Filter "$Date*" -File | Sort-Object Name | ForEach-Object { $_.Name })
    }
}

function Get-ShadowSchedule {
    $out = @()
    foreach ($name in 'shadow-day-compare', 'shadow-day-morning') {
        try {
            $csv = schtasks /query /tn $name /fo csv /v 2>$null | ConvertFrom-Csv
            if ($csv) { $out += [ordered]@{ name = $name; next = $csv.'Next Run Time'; last = $csv.'Last Run Time'; result = $csv.'Last Result'; status = $csv.Status } }
        } catch { }
    }
    $out
}

$script:ShadowCache = $null
function Get-ShadowState {
    param($Cfg)
    if ($script:ShadowCache -and ((Get-Date) - $script:ShadowCache.at).TotalSeconds -lt 30) { return $script:ShadowCache.state }
    $shadowDir = Join-Path $Cfg.dir 'shadow'
    $ledger = $null; $lp = Join-Path $Cfg.dir 'ledger.json'
    if (Test-Path -LiteralPath $lp) { try { $ledger = Get-Content -LiteralPath $lp -Raw | ConvertFrom-Json } catch { } }
    $days = @()
    if (Test-Path -LiteralPath $shadowDir) {
        $dates = Get-ChildItem -LiteralPath $shadowDir -Filter '????-??-??.md' -File | Where-Object { $_.BaseName -match '^\d{4}-\d{2}-\d{2}$' } |
            Sort-Object BaseName -Descending | Select-Object -First 30
        foreach ($f in $dates) { try { $days += Read-ShadowDay $shadowDir $f.BaseName $ledger } catch { Write-Warning "shadow day $($f.BaseName): $_" } }
    }
    $state = [ordered]@{
        generatedAt = (Get-Date).ToString('s'); today = (Get-Date).ToString('yyyy-MM-dd')
        schedule = @(Get-ShadowSchedule)
        days = $days
        ledger = [ordered]@{ runs = $(if ($ledger) { @($ledger.runs).Count } else { 0 }); tasks = $(if ($ledger) { @($ledger.tasks).Count } else { 0 }) }
    }
    $script:ShadowCache = @{ at = Get-Date; state = $state }
    $state
}

function Handle-GetShadowFile {
    param($Ctx, [string]$Name, $Cfg)
    $root = Join-Path $Cfg.dir 'shadow'
    if ($Name -notmatch '^[\w.-]+\.(md|log|json)$') { Send-Err $Ctx 'bad file name' 400; return }
    $file = Resolve-StaticFile -Root $root -RequestedPath $Name -LatestPattern @()
    if (-not $file) { Send-Err $Ctx "shadow file not found: $Name" 404; return }
    Send-File $Ctx $file 'text/plain; charset=utf-8'
}

# --- ADO assigned rail -------------------------------------------------------
# Jobs panel "Assigned (ADO)" mode shows my current-sprint Azure DevOps work: Stories
# (Product Backlog Items) with the Tasks assigned to me nested under them. We shell out to
# `az` (same pattern as Invoke-Git), inheriting the signed-in user's cached creds — no auth
# wiring, az stays on the machine, never the browser.

function Invoke-Az {
    # Returns {ok,out,err}. `out` is raw stdout; `err` is stderr (string).
    # az writes a cp1252 encoding warning to stderr for unicode titles — force UTF-8 so titles
    # aren't mangled, but we capture stderr rather than discard it so auth/token errors surface.
    # Non-zero exit -> ok:$false (e.g. not logged in, token expired).
    param([string[]]$AzArgs)
    $prev = $env:PYTHONIOENCODING
    $env:PYTHONIOENCODING = 'utf-8'
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $out = & az @AzArgs 2>$errFile
        $exitCode = $LASTEXITCODE
        $err = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue) ?? ''
        # Strip the benign cp1252 encoding advisory so it doesn't pollute real errors.
        $err = ($err -replace '(?m)^.*WARNING: The default encoding.*\r?\n?', '').Trim()
        [pscustomobject]@{ ok = ($exitCode -eq 0); out = $out; err = $err }
    } catch {
        [pscustomobject]@{ ok = $false; out = $null; err = $_.Exception.Message }
    } finally {
        $env:PYTHONIOENCODING = $prev
        Remove-Item $errFile -ErrorAction SilentlyContinue
    }
}

function Invoke-AzJson {
    param([string[]]$AzArgs)
    $r = Invoke-Az ($AzArgs + @('-o', 'json'))
    if (-not $r.ok) { return $null }
    try { ($r.out -join "`n") | ConvertFrom-Json } catch { $null }
}

function ConvertTo-PlainText {
    # ADO Description/Acceptance Criteria come back as HTML on legacy items and as plain
    # markdown on items authored in the newer editor. Strip tags + decode entities so HTML
    # collapses to readable text; markdown/plain text passes through untouched (no tags to
    # strip). Dumb and dependency-free by design. The frontend still HTML-escapes before it
    # hits the DOM, so this is about readability, not safety.
    param([string]$Html)
    if (-not $Html) { return '' }
    $t = $Html
    $t = $t -replace '(?i)<br\s*/?>', "`n"
    $t = $t -replace '(?i)</(p|div|li|tr|h[1-6])\s*>', "`n"
    $t = $t -replace '(?i)<li[^>]*>', '- '
    $t = $t -replace '<[^>]+>', ''                 # strip every remaining tag
    $t = $t -replace '&nbsp;', ' '
    $t = $t -replace '&amp;', '&'
    $t = $t -replace '&lt;', '<'
    $t = $t -replace '&gt;', '>'
    $t = $t -replace '&quot;', '"'
    $t = $t -replace '&#39;', "'"
    $t = $t -replace '&apos;', "'"
    $t = $t -replace '[ \t]+\n', "`n"              # trailing spaces per line
    $t = $t -replace '\n{3,}', "`n`n"              # collapse blank-line runs
    $t.Trim()
}

function Get-WiField {
    # Safe access to a work item's fields.<ref> under StrictMode (fields are sparse).
    param($Item, [string]$Ref, $Default = $null)
    if (-not $Item) { return $Default }
    $f = $Item.PSObject.Properties['fields']
    if (-not $f) { return $Default }
    $p = $f.Value.PSObject.Properties[$Ref]
    if ($p -and $null -ne $p.Value) { $p.Value } else { $Default }
}

function ConvertTo-AdoTasks {
    # Pure: split my sprint tasks into open (To Do / In Progress) + a Done count. Unit-testable.
    param($TaskItems)
    $open = [System.Collections.Generic.List[object]]::new()
    $done = 0
    foreach ($t in @($TaskItems)) {
        $state = [string](Get-WiField $t 'System.State')
        if ($state -eq 'Done') { $done++; continue }
        if ($state -eq 'To Do' -or $state -eq 'In Progress') {
            $open.Add([pscustomobject]@{
                id          = Get-WiField $t 'System.Id'
                title       = Get-WiField $t 'System.Title'
                state       = $state
                parent      = Get-WiField $t 'System.Parent'
                description = ConvertTo-PlainText ([string](Get-WiField $t 'System.Description'))
            })
        }
    }
    [pscustomobject]@{ open = @($open); done = $done }
}

function ConvertTo-AdoStories {
    # Pure shaping: keep stories in {In Progress, Ready} that still have >=1 of my open tasks;
    # sort stories by sprint order (BacklogPriority asc — the drag-rank shared by the product
    # and sprint backlogs), then id; nest tasks (In Progress before To Do); build ADO urls.
    # Unit-testable — no az calls, no HTTP.
    param($OpenTasks, $StoryItems, [string]$WorkItemUrl)
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($p in @($StoryItems)) {
        $pstate = [string](Get-WiField $p 'System.State')
        if ($pstate -ne 'In Progress' -and $pstate -ne 'Ready') { continue }
        $storyId = Get-WiField $p 'System.Id'
        $kids = @($OpenTasks | Where-Object { $_.parent -eq $storyId })
        if ($kids.Count -eq 0) { continue }
        $kids = @($kids | Sort-Object @{ Expression = { if ($_.state -eq 'In Progress') { 0 } else { 1 } } }, id)
        $tagsRaw = [string](Get-WiField $p 'System.Tags')
        # [string[]] forces an array: PowerShell unwraps a single-element pipeline result to a
        # scalar on assignment, which would send the frontend a bare string for one-tag stories.
        [string[]]$tags = if ($tagsRaw) { @($tagsRaw -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } else { @() }
        $ac = ConvertTo-PlainText ([string](Get-WiField $p 'Microsoft.VSTS.Common.AcceptanceCriteria'))
        # Sprint order = BacklogPriority asc. Items without a rank (shouldn't happen for a
        # backlogged story) sort last rather than crash the comparison.
        $bpRaw = Get-WiField $p 'Microsoft.VSTS.Common.BacklogPriority'
        $bp = if ($null -ne $bpRaw) { [double]$bpRaw } else { [double]::MaxValue }
        $out.Add([pscustomobject]@{
            id              = $storyId
            title           = Get-WiField $p 'System.Title'
            state           = $pstate
            backlogPriority = $bp
            tags            = $tags
            description     = ConvertTo-PlainText ([string](Get-WiField $p 'System.Description'))
            ac              = if ($ac) { $ac } else { $null }
            url             = "$WorkItemUrl$storyId"
            tasks           = @($kids | ForEach-Object {
                [pscustomobject]@{ id = $_.id; title = $_.title; state = $_.state; description = $_.description; url = "$WorkItemUrl$($_.id)" }
            })
        })
    }
    @($out | Sort-Object backlogPriority, id)
}

function Get-AdoIdentity {
    # Initials from the az signed-in UPN local part: first.last -> FL. No Graph call.
    $r = Invoke-Az @('account', 'show', '--query', 'user.name', '-o', 'tsv')
    $upn = if ($r.ok) { [string]($r.out | Select-Object -First 1) } else { $null }
    $initials = '?'
    if ($upn) {
        $local = ($upn -split '@')[0]
        $parts = @($local -split '[._-]' | Where-Object { $_ })
        if ($parts.Count -ge 2)      { $initials = ($parts[0].Substring(0,1) + $parts[1].Substring(0,1)).ToUpper() }
        elseif ($parts.Count -eq 1)  { $initials = $parts[0].Substring(0, [Math]::Min(2, $parts[0].Length)).ToUpper() }
    }
    [pscustomobject]@{ upn = $upn; initials = $initials }
}

function Get-AdoDemoFixture {
    # Static fixture behind ?demo=1 — exercises sprint-order sort, the Ready filter, and multi-task
    # nesting that the sparse live data can't. Never touches az; never pollutes the real cache.
    [ordered]@{
        fetchedAt = (Get-Date).ToUniversalTime().ToString('o')
        iteration = 'Sprint DEMO'
        identity  = @{ upn = 'demo.user@example.com'; initials = 'DU' }
        counts    = @{ stories = 3; tasks = 5; done = 7 }
        stories   = @(
            [ordered]@{
                id = 50001; title = 'Validate form input on submit'; state = 'In Progress'; backlogPriority = 1001
                tags = @('frontend', 'validation'); description = "Check required fields against the schema on submit.`n`nInline errors should point at the offending field."; ac = "- Invalid input blocks submit`n- Error names the bad field"
                url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50001'
                tasks = @(
                    [ordered]@{ id = 50010; title = 'Validate each field on submit'; state = 'In Progress'; description = 'Check each value against the schema.'; url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50010' }
                    [ordered]@{ id = 50011; title = 'Inline validation errors in the form'; state = 'To Do'; description = 'Surface the first invalid field inline.'; url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50011' }
                )
            },
            [ordered]@{
                id = 50002; title = 'Reconcile nightly data export'; state = 'In Progress'; backlogPriority = 1002
                tags = @('backend'); description = 'Diff the exported records against the source and flag drift.'; ac = $null
                url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50002'
                tasks = @(
                    [ordered]@{ id = 50020; title = 'Diff export against source'; state = 'To Do'; description = 'Nightly batch comparison.'; url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50020' }
                    [ordered]@{ id = 50021; title = 'Report drift to the log'; state = 'To Do'; description = ''; url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50021' }
                )
            },
            [ordered]@{
                id = 50003; title = 'Add approval step to the transfer flow'; state = 'Ready'; backlogPriority = 1003
                tags = @('backend', 'internal-tech'); description = 'Route transfer requests through an approval step.'; ac = "- Transfer requires approval`n- Confirmation email sent"
                url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50003'
                tasks = @(
                    [ordered]@{ id = 50030; title = 'Wire the approval handoff'; state = 'To Do'; description = 'Route the request to the approver.'; url = 'https://dev.azure.com/your-org/YourProject/_workitems/edit/50030' }
                )
            }
        )
    }
}

function Send-StaleCacheOrError { param($Ctx, $CachePath, $ErrorMsg)
    # On az failure, serve stale cache rather than a hard error when we have prior data.
    if (Test-Path $CachePath) {
        try {
            $stale = Get-Content $CachePath -Raw | ConvertFrom-Json
            $stale | Add-Member -NotePropertyName stale -NotePropertyValue $true -Force
            $stale | Add-Member -NotePropertyName staleReason -NotePropertyValue $ErrorMsg -Force
            Send-Json $Ctx $stale
            return
        } catch { }
    }
    Send-Json $Ctx @{ error = $ErrorMsg; fetchedAt = (Get-Date).ToUniversalTime().ToString('o') }
}

function Handle-GetAdoAssigned { param($Ctx)
    $demo    = $Ctx.Request.QueryString['demo'] -eq '1'
    $refresh = $Ctx.Request.QueryString['refresh'] -eq '1'

    if ($demo) { Send-Json $Ctx (Get-AdoDemoFixture); return }

    $cachePath = Join-Path (Get-StateDir) 'jobs-ado-rail.json'
    if (-not $refresh -and (Test-Path $cachePath)) {
        $age = ([datetime]::UtcNow - (Get-Item $cachePath).LastWriteTimeUtc).TotalSeconds
        if ($age -lt 120) {
            try { Send-Json $Ctx (Get-Content $cachePath -Raw | ConvertFrom-Json); return } catch { }
        }
    }

    $cfg = Get-JobsConfig
    $ado = Get-Prop $cfg 'ado' $null
    $team        = if ($ado) { Get-Prop $ado 'currentSprintTeam' 'Your Team' } else { 'Your Team' }
    $project     = if ($ado) { Get-Prop $ado 'project' 'YourProject' } else { 'YourProject' }
    $workItemUrl = if ($ado) { Get-Prop $ado 'workItemUrl' 'https://dev.azure.com/your-org/YourProject/_workitems/edit/' } else { 'https://dev.azure.com/your-org/YourProject/_workitems/edit/' }
    # Pin the org from config — az's machine-default org can drift, which 404s
    # every call. Passing --org explicitly makes the app independent of that default.
    $org         = if ($ado) { Get-Prop $ado 'org' 'https://dev.azure.com/your-org' } else { 'https://dev.azure.com/your-org' }

    # Resolve the current sprint live so the feature keeps working next sprint.
    $iter = Invoke-Az @('boards', 'iteration', 'team', 'list', '--team', $team, '--project', $project, '--org', $org, '--timeframe', 'current', '--query', '[0].path', '-o', 'tsv')
    $iterPath = if ($iter.ok) { [string]($iter.out | Select-Object -First 1) } else { $null }
    if ($iterPath) { $iterPath = $iterPath.Trim() }
    if (-not $iterPath) {
        $detail = if ($iter.err) { " ($($iter.err))" } else { '' }
        Send-StaleCacheOrError $Ctx $cachePath "Could not resolve the current sprint — check ``az login``.$detail"
        return
    }
    $iterName = ($iterPath -split '\\')[-1]

    # Query 1 — my tasks this sprint (flat SELECT includes Description to avoid a third call).
    $wiqlTasks = "SELECT [System.Id],[System.Title],[System.State],[System.Parent],[System.Description] FROM WorkItems WHERE [System.AssignedTo]=@Me AND [System.IterationPath]='$iterPath' AND [System.WorkItemType]='Task'"
    $taskR = Invoke-Az (@('boards', 'query', '--wiql', $wiqlTasks, '--org', $org) + @('-o', 'json'))
    $taskItems = if ($taskR.ok) { try { ($taskR.out -join "`n") | ConvertFrom-Json } catch { $null } } else { $null }
    if ($null -eq $taskItems) {
        $detail = if ($taskR.err) { " ($($taskR.err))" } else { '' }
        Send-StaleCacheOrError $Ctx $cachePath "Could not query ADO work items — check ``az login``.$detail"
        return
    }

    $split = ConvertTo-AdoTasks $taskItems
    $parentIds = @($split.open | ForEach-Object { $_.parent } | Where-Object { $_ } | Select-Object -Unique)

    # Query 2 — the parent stories, by id, one call. Skip if no open tasks.
    $storyItems = @()
    if ($parentIds.Count -gt 0) {
        $idList = ($parentIds -join ',')
        $wiqlStories = "SELECT [System.Id],[System.Title],[System.State],[Microsoft.VSTS.Common.BacklogPriority],[System.Tags],[System.Description],[Microsoft.VSTS.Common.AcceptanceCriteria] FROM WorkItems WHERE [System.Id] IN ($idList)"
        $storyItems = Invoke-AzJson @('boards', 'query', '--wiql', $wiqlStories, '--org', $org)
    }

    $stories = ConvertTo-AdoStories $split.open $storyItems $workItemUrl
    $renderedTasks = ($stories | ForEach-Object { $_.tasks.Count } | Measure-Object -Sum).Sum
    if (-not $renderedTasks) { $renderedTasks = 0 }

    $identity = Get-AdoIdentity

    $payload = [ordered]@{
        fetchedAt = (Get-Date).ToUniversalTime().ToString('o')
        iteration = $iterName
        identity  = @{ upn = $identity.upn; initials = $identity.initials }
        counts    = @{ stories = @($stories).Count; tasks = [int]$renderedTasks; done = [int]$split.done }
        stories   = @($stories)
    }

    $stateDir = Get-StateDir
    if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
    try { $payload | ConvertTo-Json -Depth 10 | Set-Content $cachePath -Encoding utf8 } catch { }

    Send-Json $Ctx $payload
}

# --- background PR sweep -------------------------------------------------------------
# Fire check-pr-status.ps1 hidden, on a due-check cadence tracked by a guard file's mtime.

function Invoke-PrSweepIfDue {
    try {
        $cfg         = Get-JobsConfig
        $prCheck     = Get-Prop $cfg 'prCheck' $null
        $intervalSec = if ($prCheck) { Get-Prop $prCheck 'intervalSec' 3600 } else { 3600 }

        $stateDir  = Get-StateDir
        $guardPath = Join-Path $stateDir 'jobs-pr-sweep.last'
        if (Test-Path $guardPath) {
            $age = ([datetime]::UtcNow - (Get-Item $guardPath).LastWriteTimeUtc).TotalSeconds
            if ($age -lt $intervalSec) { return }
        }

        if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
        # Stamp the current time as the content, NOT an empty string — an unchanged mtime would
        # make the age check see the guard as perpetually stale and fire on every request.
        Set-Content -LiteralPath $guardPath -Value ([datetime]::UtcNow.ToString('o')) -NoNewline

        $data = Read-Jobs
        $hasPrJob = [bool]($data.jobs | Where-Object { $_.status -eq 'PR' -and $_.PSObject.Properties['pr'] -and $_.pr })
        if (-not $hasPrJob) { return }

        $scriptPath = Join-Path $ScriptRoot 'check-pr-status.ps1'
        $pwshExe    = [Environment]::ProcessPath   # this sidecar's own pwsh — guaranteed present, right version
        Start-Process $pwshExe -ArgumentList @('-NoProfile', '-File', $scriptPath) -WindowStyle Hidden
    } catch { }
}

# --- main loop ---------------------------------------------------------------
# Only stand up the listener when run as a script. Dot-sourcing (how the Pester tests
# load the pure helpers) sets InvocationName to '.' and skips this block.
if ($MyInvocation.InvocationName -ne '.') {

Repair-JobNums
Repair-JobUpdatedAt

$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://+:$Port/")
try {
    $listener.Start()
    Write-Host "Jobs sidecar on http://localhost:$Port (Ctrl+C to stop)"
} catch [System.Net.HttpListenerException] {
    if ($_.Exception.ErrorCode -ne 5) { throw }  # 5 = ERROR_ACCESS_DENIED; anything else fails loudly
    $listener.Close()
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://localhost:$Port/")
    $listener.Start()
    Write-Host "Jobs sidecar on http://localhost:$Port (local only — wildcard prefix unavailable)  (Ctrl+C to stop)"
}

try {
    while ($listener.IsListening) {
        $ctx    = $listener.GetContext()
        $method = $ctx.Request.HttpMethod
        $path   = $ctx.Request.Url.AbsolutePath.TrimEnd('/')

        Write-Host "$method $path"
        Invoke-PrSweepIfDue

        if ($method -eq 'OPTIONS') {
            $ctx.Response.AddHeader('Access-Control-Allow-Origin',  '*')
            $ctx.Response.AddHeader('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS')
            $ctx.Response.AddHeader('Access-Control-Allow-Headers', 'Content-Type')
            $ctx.Response.StatusCode = 204
            $ctx.Response.Close()
            continue
        }

        try {
            switch -Regex ($path) {
                '^/?$'                    { Send-File $ctx $HtmlPath 'text/html; charset=utf-8'; break }
                '^/jobs-mark\.ico$'       { Send-File $ctx (Join-Path $ScriptRoot 'jobs-mark.ico') 'image/x-icon'; break }
                '^/apple-touch-icon\.png$' { Send-File $ctx (Join-Path $ScriptRoot 'apple-touch-icon.png') 'image/png'; break }
                '^/health$'               { Send-Json $ctx @{ok=$true}; break }
                '^/config$'               { Handle-GetConfig $ctx; break }
                '^/config/repos$'         { if ($method -eq 'POST') { Handle-PostConfigRepo $ctx }; break }
                '^/ado/assigned$'         { if ($method -eq 'GET') { Handle-GetAdoAssigned $ctx }; break }
                '^/jobs$' {
                    if ($method -eq 'GET')  { Handle-GetJobs $ctx }
                    elseif ($method -eq 'POST') { Handle-PostJob $ctx }
                    break
                }
                '^/jobs/([^/]+)$' {
                    if ($method -eq 'DELETE') { Handle-DeleteJob $ctx $Matches[1] }
                    break
                }
                '^/git/branch$'           { Handle-GitBranch $ctx; break }
                '^/git/branches$'         { Handle-GitBranches $ctx; break }
                '^/git/log$'              { Handle-GitLog $ctx; break }
                '^/open$'                 { if ($method -eq 'POST') { Handle-OpenDoc $ctx }; break }
                '^/pr-preview$'           { if ($method -eq 'GET') { Handle-GetPrPreview $ctx }; break }
                '^/briefs/?(.*)$'         { if ($method -eq 'GET') { Handle-GetBrief $ctx $Matches[1] $BriefsDir }; break }
                '^/almanac/?(.*)$'        { if ($method -eq 'GET') { Handle-GetAlmanac $ctx $Matches[1] $AlmanacDir }; break }
                '^/shadow(?:/(state|file/([^/]+)))?$' {
                    $scfg = Get-ShadowConfig
                    if (-not $scfg) { Send-Err $ctx 'shadow pane not enabled (shadow.enabled in jobs.config.local.json)' 404; break }
                    if (-not $Matches[1]) { Send-File $ctx (Join-Path $ScriptRoot 'shadow.html') 'text/html; charset=utf-8' }
                    elseif ($Matches[1] -eq 'state') { Send-Json $ctx (Get-ShadowState $scfg) }
                    else { Handle-GetShadowFile $ctx $Matches[2] $scfg }
                    break
                }
                '^/poll/([^/]+)$'        { $ctx | Out-Null; $latest = Read-LatestJson $Matches[1]; if ($latest) { Send-Json $ctx $latest } else { Send-Json $ctx @{done=$false; status=$null; phase='not-started'; script=$Matches[1]} }; break }
                default                   { Send-Err $ctx "not found: $path" 404 }
            }
        } catch {
            Write-Warning "Error handling $method $path : $_"
            try { Send-Err $ctx "internal error: $_" 500 } catch { }
        }
    }
} finally {
    $listener.Stop()
    Write-Host 'Jobs sidecar stopped.'
}

}  # end: run-as-script guard




