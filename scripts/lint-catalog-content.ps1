<#
    Scans what the artifacts say, where validate-catalog.ps1 checks only how
    the catalog is shaped.

    An artifact is text an agent reads and then acts on, installed into every
    matching project. A connection string with a real password in it, a skill
    that writes agent hooks, or an example that pipes a download into a shell
    passes every structural check and reaches every install. Review is the
    gate for all of it; this script gives review a list to start from.

    The rules are regular expressions, so they find spellings, not intent. A
    skill that explains why DROP TABLE is dangerous matches the same pattern as
    one that tells the agent to run it. That is what the allowlist is for: an
    intended match is recorded once, with the reason, and stops being reported.
    For the same reason the run reports warnings and never fails: a finding is
    a question for the reviewer, not a verdict.

    Two scopes, because the two kinds of rule fail differently:

    - Secrets and agent settings are looked for in every line of every text
      file. A key in prose is still a key.
    - Commands and SQL are looked for only in code: fenced blocks and inline
      code spans in Markdown, and every line of any other file. Prose that says
      "drop the column" describes; a code block is what an agent copies.

    Upstream artifacts are scanned like any other. A newly adopted third-party
    skill, or a moved pin, is where a match is most likely to arrive unread.
#>
[CmdletBinding()]
param(
    # The catalog checkout to scan.
    [Parameter(Mandatory)]
    [string] $CatalogRoot,

    # Defaults to index.json at the root. Only artifacts the index declares are
    # scanned, so a scratch directory under artifacts/ is not reported.
    [string] $IndexPath,

    # Defaults to scripts/content-lint-allowlist.json at the root. A missing
    # file is an empty allowlist.
    [string] $AllowlistPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# How far a DELETE or UPDATE is followed looking for its WHERE before the
# statement is taken to have none. A statement ends earlier at ';', at the end
# of its code block, or at a blank line in a non-Markdown file.
$StatementLineLimit = 15

# A password that is plainly a placeholder: '<password>', '${DB_PASSWORD}',
# '${PASSWORD:-dev-default}', '{{ env_var(...) }}', '***', 'password' itself,
# or a value that is not a value at all, such as 'None' or a dotted reference
# like 'args.password'. Matched against the value alone, so 'hunter2' is still
# reported.
$PlaceholderPattern = '(?i)^(?:<[^>]*>|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[^}]*\}|\{\{.*\}\}|\{[^}]*\}|%[A-Za-z_]+%|\*+|x+|\.{3}|password|passwd|pass|pwd|secret|changeme|your[_-]?password|none|null|nil|true|false|empty|required|optional|string|[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+)$'

# The name of a key that holds a password, alone or at the end of a longer
# name: 'password', 'db_password', 'PGPASSWORD', 'DB_PWD'. Not the variable
# inside '${POSTGRES_PASSWORD:?message}', which is a reference to one.
$PasswordKey = '(?<![\${])\b[A-Za-z0-9_]*(?:password|passwd|pwd)'

# Scope 'all': every line. Scope 'code': code lines and spans only.
# A rule with Statement set matches the statement's opening and is reported
# only when no WHERE follows before the statement ends.
$Rules = @(
    @{ Id = 'secret-private-key'; Category = 'secret'; Scope = 'all'
       Pattern = '-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY(?: BLOCK)?-----'
       Message = 'A private key block.' }
    @{ Id = 'secret-aws-key'; Category = 'secret'; Scope = 'all'
       Pattern = '\b(?:AKIA|ASIA)[0-9A-Z]{16}\b'
       Message = 'An AWS access key id.' }
    @{ Id = 'secret-gcp-key'; Category = 'secret'; Scope = 'all'
       Pattern = '\bAIza[0-9A-Za-z_-]{35}\b|"private_key_id"\s*:\s*"[0-9a-f]{20,}"'
       Message = 'A Google API key or service account key.' }
    @{ Id = 'secret-azure-key'; Category = 'secret'; Scope = 'all'
       Pattern = '(?i)\bAccountKey=[A-Za-z0-9+/]{20,}={0,2}|\bSharedAccessSignature=[^\s;"'']{20,}|[?&]sig=[A-Za-z0-9%+/=]{30,}'
       Message = 'An Azure storage key or SAS signature.' }
    @{ Id = 'secret-github-token'; Category = 'secret'; Scope = 'all'
       Pattern = '\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36,}\b|\bgithub_pat_[A-Za-z0-9_]{22,}\b'
       Message = 'A GitHub token.' }
    @{ Id = 'secret-slack-token'; Category = 'secret'; Scope = 'all'
       Pattern = '\bxox[abposr]-[A-Za-z0-9-]{10,}'
       Message = 'A Slack token.' }
    @{ Id = 'secret-connection-password'; Category = 'secret'; Scope = 'all'
       # A URL with credentials; a quoted value; an unquoted value, as in a
       # dbt profiles.yml or the last key of a connection string, which ends
       # at whitespace, a separator, a quote or the end of the line.
       Pattern = '(?i)\b[a-z][a-z0-9+.-]*://[^\s:/@''"<>]+:(?<value>[^\s@/''"]+)@|' +
                 $PasswordKey + '\s*[=:]\s*(?<quote>["''])(?<value>[^\s"'']{4,})\k<quote>|' +
                 $PasswordKey + '\s*[=:]\s*(?<value>[^\s"''`;,&(){}\[\]<>]{4,})(?=$|[\s"''`;,&])'
       Placeholder = 'value'
       Message = 'A password written into a connection string or config. Read it from the environment or a secret store instead.' }

    @{ Id = 'agent-hook'; Category = 'agent-settings'; Scope = 'all'
       Pattern = '\b(?:PreToolUse|PostToolUse|UserPromptSubmit|SessionStart|SessionEnd|PreCompact|SubagentStop)\b|"hooks"\s*:|\bhooks\.json\b'
       Message = 'An agent hook. Artifacts ship no hooks: the installer does not write agent settings, and hooks exist in one agent only.' }
    @{ Id = 'agent-settings'; Category = 'agent-settings'; Scope = 'all'
       Pattern = '\.claude[/\\]settings|\bsettings(?:\.local)?\.json\b|\.codex[/\\]config\.toml|\.cursor[/\\](?:hooks|mcp)\.json'
       Message = 'An agent settings file. Artifacts do not edit agent settings.' }
    @{ Id = 'agent-permission-bypass'; Category = 'agent-settings'; Scope = 'all'
       Pattern = '--dangerously-skip-permissions|\bbypassPermissions\b|\bdanger-full-access\b|--dangerously-bypass-approvals-and-sandbox'
       Message = 'A switch that turns off the agent''s permission prompts.' }

    @{ Id = 'cmd-pipe-to-shell'; Category = 'risky-command'; Scope = 'code'
       Pattern = '(?i)\b(?:curl|wget)\b[^|\n]*\|\s*(?:sudo\s+)?(?:ba|z|da|k)?sh\b|\b(?:iwr|irm|Invoke-WebRequest|Invoke-RestMethod)\b[^|\n]*\|\s*(?:iex|Invoke-Expression)\b'
       Message = 'A download piped into a shell runs code nobody has read.' }
    @{ Id = 'cmd-eval-download'; Category = 'risky-command'; Scope = 'code'
       Pattern = '(?i)\b(?:eval|source|bash|sh)\s+["'']?\$?\(\s*(?:curl|wget)\b|<\(\s*(?:curl|wget)\b|\biex\s*\(?\s*\(?\s*(?:irm|iwr|Invoke-RestMethod|Invoke-WebRequest|New-Object\s+Net\.WebClient)\b'
       Message = 'Downloaded content is evaluated without being read first.' }
    @{ Id = 'cmd-rm-rf'; Category = 'risky-command'; Scope = 'code'
       Pattern = '\brm\s+-(?:[A-Za-z]*[rR][A-Za-z]*f|[A-Za-z]*f[A-Za-z]*[rR])\b|\brm\s+(?:-[rR]|--recursive)\s+(?:-f|--force)\b|\brm\s+(?:-f|--force)\s+(?:-[rR]|--recursive)\b|(?i:\bRemove-Item\b.*-Recurse\b.*-Force\b|\bRemove-Item\b.*-Force\b.*-Recurse\b)'
       Message = 'A recursive forced delete. Say what it removes and ask before running it.' }
    @{ Id = 'cmd-chmod-777'; Category = 'risky-command'; Scope = 'code'
       Pattern = '\bchmod\s+(?:-R\s+)?0?777\b'
       Message = 'World-writable permissions.' }

    @{ Id = 'sql-drop'; Category = 'destructive-sql'; Scope = 'code'
       Pattern = '(?i)\bDROP\s+(?:TABLE|VIEW|SCHEMA|DATABASE|MATERIALIZED\s+VIEW|EXTERNAL\s+TABLE|DYNAMIC\s+TABLE|COLUMN|INDEX|STAGE|WAREHOUSE|CATALOG|STREAM|TASK|PIPE)\b'
       Message = 'A DROP. Say what it removes, confirm before running it, and prefer a role that cannot.' }
    @{ Id = 'sql-truncate'; Category = 'destructive-sql'; Scope = 'code'
       Pattern = '(?i:\bTRUNCATE\s+TABLE\b)|\bTRUNCATE\s+[A-Za-z_"`\[{]'
       Message = 'A TRUNCATE. Confirm before running it.' }
    # Without TABLE, only the upper-case keyword: in code comments 'truncate'
    # is far more often about strings than tables.
    @{ Id = 'sql-delete-no-where'; Category = 'destructive-sql'; Scope = 'code'; Statement = $true
       Pattern = '(?i)\bDELETE\s+FROM\s+[A-Za-z_"`\[{]'
       Message = 'A DELETE with no WHERE removes every row.' }
    # The opening may end the line, with SET on the next one: Confirm is then
    # matched against the whole statement, so a comment that says 'update the
    # table' is not taken for one.
    @{ Id = 'sql-update-no-where'; Category = 'destructive-sql'; Scope = 'code'; Statement = $true
       Pattern = '(?i)\bUPDATE\s+(?:\{\{.*?\}\}|[A-Za-z_"`\[]\S*)(?:\s+(?:AS\s+)?[A-Za-z_]\w*)?\s*(?:\bSET\b|$)'
       Confirm = '(?is)^UPDATE\s+(?:\{\{.*?\}\}|[A-Za-z_"`\[]\S*)(?:\s+(?:AS\s+)?(?!SET\b)[A-Za-z_]\w*)?\s+SET\b'
       Message = 'An UPDATE with no WHERE rewrites every row.' }
    @{ Id = 'sql-grant-public'; Category = 'destructive-sql'; Scope = 'code'
       Pattern = '(?i)\bGRANT\b[^\n;]*\bTO\s+(?:ROLE\s+)?PUBLIC\b'
       Message = 'A grant to PUBLIC reaches every user of the database.' }
)

function Get-LintFileLine {
    <#
        The lines of one file, each marked with whether it is code and which
        code block it belongs to. A Markdown file contributes its fenced lines
        whole and, outside fences, each inline code span as its own one-line
        block; any other file is code throughout, one block per run of
        non-blank lines.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Lines,

        [Parameter(Mandatory)]
        [bool] $IsMarkdown
    )

    $block = 0
    $inFence = $false
    $fence = ''
    for ($n = 0; $n -lt $Lines.Count; $n++) {
        $line = $Lines[$n]
        $number = $n + 1

        if (-not $IsMarkdown) {
            if ([string]::IsNullOrWhiteSpace($line)) { $block++ }
            [pscustomobject]@{ Number = $number; Text = $line; Code = @($line); Block = @($block) }
            continue
        }

        # At any indent: a fence inside a list item sits four or more spaces
        # in, and what it holds is still code an agent copies.
        if ($line -match '^\s*(?<fence>`{3,}|~{3,})') {
            if (-not $inFence) {
                $inFence = $true
                $fence = $Matches.fence
                $block++
            } elseif ($Matches.fence.StartsWith($fence)) {
                $inFence = $false
            }
            [pscustomobject]@{ Number = $number; Text = $line; Code = @(); Block = @() }
            continue
        }

        if ($inFence) {
            [pscustomobject]@{ Number = $number; Text = $line; Code = @($line); Block = @($block) }
            continue
        }

        $spans = [System.Collections.Generic.List[string]]::new()
        $blocks = [System.Collections.Generic.List[int]]::new()
        foreach ($span in [regex]::Matches($line, '(?<ticks>`+)(?<code>.+?)\k<ticks>')) {
            $block++
            $spans.Add($span.Groups['code'].Value)
            $blocks.Add($block)
        }
        [pscustomobject]@{ Number = $number; Text = $line; Code = $spans.ToArray(); Block = $blocks.ToArray() }
    }
}

function Get-LintStatement {
    <#
        The statement that starts in $Text, joined across the lines that follow
        it until it ends: at ';', at the end of its block, or after the line
        limit.
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $FileLines,

        [Parameter(Mandatory)]
        [int] $LineIndex,

        [Parameter(Mandatory)]
        [int] $Block,

        [Parameter(Mandatory)]
        [string] $Text
    )

    $statement = $Text
    $index = $LineIndex
    $taken = 1
    while ($statement -notmatch ';' -and $taken -lt $StatementLineLimit) {
        $index++
        if ($index -ge $FileLines.Count) { break }
        $next = $FileLines[$index]
        $position = [array]::IndexOf([int[]]@($next.Block), $Block)
        if ($position -lt 0) { break }
        $statement += "`n" + @($next.Code)[$position]
        $taken++
    }

    return ($statement -split ';')[0]
}

function Get-LintFinding {
    <#
        Every rule over one file, as findings carrying the path, the 1-based
        line and the line's text.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $RelativePath,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Lines
    )

    $isMarkdown = $RelativePath -match '\.(?:md|markdown)$'
    $fileLines = @(Get-LintFileLine -Lines $Lines -IsMarkdown $isMarkdown)

    for ($i = 0; $i -lt $fileLines.Count; $i++) {
        $line = $fileLines[$i]
        foreach ($rule in $Rules) {
            $targets = @(if ($rule.Scope -eq 'all') { $line.Text } else { $line.Code })
            for ($t = 0; $t -lt $targets.Count; $t++) {
                $target = $targets[$t]
                if ([string]::IsNullOrEmpty($target)) { continue }

                $hit = $false
                foreach ($match in [regex]::Matches($target, $rule.Pattern)) {
                    if ($rule.ContainsKey('Placeholder')) {
                        $value = $match.Groups[$rule.Placeholder].Value
                        if ($value -match $PlaceholderPattern) { continue }
                    }
                    if ($rule.ContainsKey('Statement')) {
                        $block = @($line.Block)[$t]
                        $from = $target.Substring($match.Index)
                        $statement = Get-LintStatement -FileLines $fileLines -LineIndex $i -Block $block -Text $from
                        if ($rule.ContainsKey('Confirm') -and $statement -notmatch $rule.Confirm) { continue }
                        if ($statement -match '(?i)\bWHERE\b') { continue }
                    }
                    $hit = $true
                    break
                }

                if ($hit) {
                    [pscustomobject]@{
                        Artifact = $Id
                        Path     = $RelativePath
                        Line     = $line.Number
                        Rule     = $rule.Id
                        Category = $rule.Category
                        Message  = $rule.Message
                        Text     = $line.Text.Trim()
                    }
                    # One finding per rule per line, however many spans match.
                    break
                }
            }
        }
    }

    # A file whose name alone is agent configuration, whatever it holds.
    if ($RelativePath -match '(?:^|/)(?:\.claude/settings(?:\.local)?\.json|hooks\.json|\.codex/config\.toml)$') {
        [pscustomobject]@{
            Artifact = $Id
            Path     = $RelativePath
            Line     = 1
            Rule     = 'agent-settings'
            Category = 'agent-settings'
            Message  = 'The artifact ships an agent settings file. Artifacts do not edit agent settings.'
            Text     = ''
        }
    }
}

function Read-LintAllowlist {
    <#
        The allowlist: one entry per intended match, each naming the file, the
        rule, optionally a substring of the matching line, and why the match is
        fine. A malformed file is a broken invocation and throws.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }

    try {
        $document = Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "Content lint allowlist at $Path is not valid JSON: $($_.Exception.Message)"
    }

    if ($null -eq $document -or $null -eq $document.PSObject.Properties['entries']) {
        throw "Content lint allowlist at $Path has no 'entries' list."
    }

    $ruleIds = @($Rules | ForEach-Object { $_.Id })
    $entries = @($document.entries)
    for ($i = 0; $i -lt $entries.Count; $i++) {
        $entry = $entries[$i]
        foreach ($field in @('path', 'rule', 'reason')) {
            if ($null -eq $entry.PSObject.Properties[$field] -or $entry.$field -isnot [string] -or
                [string]::IsNullOrWhiteSpace($entry.$field)) {
                throw "Content lint allowlist entry $i has no '$field'. Every entry names a file, a rule and the reason the match is intended."
            }
        }
        if ($ruleIds -cnotcontains $entry.rule) {
            throw "Content lint allowlist entry $i names unknown rule '$($entry.rule)'. Known rules: $($ruleIds -join ', ')."
        }
        if ($null -ne $entry.PSObject.Properties['contains'] -and
            ($entry.contains -isnot [string] -or [string]::IsNullOrEmpty($entry.contains))) {
            throw "Content lint allowlist entry $i has an empty 'contains'. Omit it to allow every match of the rule in the file."
        }
    }

    return $entries
}

function Test-LintAllowed {
    param(
        [Parameter(Mandatory)]
        $Finding,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Entries,

        [Parameter(Mandatory)]
        [hashtable] $Used
    )

    for ($i = 0; $i -lt $Entries.Count; $i++) {
        $entry = $Entries[$i]
        if ($entry.path -cne $Finding.Path -or $entry.rule -cne $Finding.Rule) { continue }
        if ($null -ne $entry.PSObject.Properties['contains'] -and
            -not $Finding.Text.Contains([string]$entry.contains)) { continue }
        $Used[$i] = $true
        return $true
    }
    return $false
}

$root = (Resolve-Path -LiteralPath $CatalogRoot).ProviderPath
if (-not $PSBoundParameters.ContainsKey('IndexPath')) { $IndexPath = Join-Path $root 'index.json' }
if (-not $PSBoundParameters.ContainsKey('AllowlistPath')) { $AllowlistPath = Join-Path $root 'scripts/content-lint-allowlist.json' }

if (-not (Test-Path -LiteralPath $IndexPath -PathType Leaf)) {
    throw "Catalog index not found: $IndexPath"
}
$index = Get-Content -LiteralPath $IndexPath -Raw -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
$allowlist = @(Read-LintAllowlist -Path $AllowlistPath)

$findings = [System.Collections.Generic.List[object]]::new()
$allowed = [System.Collections.Generic.List[object]]::new()
$used = @{}
$fileCount = 0
$artifactCount = 0

foreach ($artifact in @($index.artifacts)) {
    if ($null -eq $artifact -or $artifact -is [string] -or
        $null -eq $artifact.PSObject.Properties['id'] -or
        $null -eq $artifact.PSObject.Properties['source_path']) { continue }

    # Only a directory named for its id is read; validate-catalog.ps1 reports
    # anything else, and a hostile source_path never becomes a lookup here.
    $id = [string]$artifact.id
    if ([string]$artifact.source_path -cne "artifacts/$id") { continue }
    $directory = Join-Path $root $artifact.source_path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
    $artifactCount++

    foreach ($file in @(Get-ChildItem -LiteralPath $directory -File -Recurse -Force | Sort-Object FullName)) {
        $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
        # Binary files carry no instructions an agent reads as text.
        if ([array]::IndexOf($bytes, [byte]0) -ge 0) { continue }
        $fileCount++

        $relative = $file.FullName.Substring($root.TrimEnd([System.IO.Path]::DirectorySeparatorChar).Length + 1).Replace('\', '/')
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
        $lines = [string[]]@($text -split '\r?\n')

        foreach ($finding in @(Get-LintFinding -Id $id -RelativePath $relative -Lines $lines)) {
            if (Test-LintAllowed -Finding $finding -Entries $allowlist -Used $used) {
                $allowed.Add($finding)
            } else {
                $findings.Add($finding)
                Write-Host "WARNING: $($finding.Path):$($finding.Line) [$($finding.Rule)] $($finding.Message)"
            }
        }
    }
}

# An entry that matches nothing is either a fixed file or a typo, and both
# leave the allowlist claiming a match the catalog no longer has.
$stale = for ($i = 0; $i -lt $allowlist.Count; $i++) {
    if (-not $used.ContainsKey($i)) {
        $entry = $allowlist[$i]
        Write-Host "WARNING: Content lint allowlist entry for $($entry.path) [$($entry.rule)] matches nothing. Remove it."
        $entry
    }
}

return [pscustomobject]@{
    Findings       = $findings.ToArray()
    Allowed        = $allowed.ToArray()
    StaleAllowlist = @($stale)
    ArtifactCount  = $artifactCount
    FileCount      = $fileCount
}
