<#
    Lists pairs of artifacts whose descriptions read alike, so a reviewer sees
    "this new skill is close to X" before deciding whether it is a duplicate.

    Rejecting a duplicate is a review judgement, and this does not make it. Two
    skills can share most of their words and still do different jobs - writing
    a dbt model description and reviewing one - and two that overlap can be
    worded apart. What the script does is make the comparison nobody does by
    hand: every new artifact against every existing one.

    The text compared is what an agent reads when it decides whether to load a
    skill: the SKILL.md description, with the presentation card's name and
    summary. Each is reduced to word stems, weighted by how rare the stem is
    across the catalog (TF-IDF), and pairs are scored by cosine similarity.
    Shared topics and applies_to values are reported beside the score, because
    an overlap that also shares topics is one the installer will offer to the
    same people.

    Advisory: the result is a list of pairs, never a failure.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $CatalogRoot,

    # Defaults to index.json at the root.
    [string] $IndexPath,

    # Report only pairs involving these ids: the artifacts a change adds or
    # edits. Without it, every pair in the catalog is compared.
    [string[]] $Id,

    # Cosine similarity at or above which a pair is reported. Calibrated on
    # the catalog as it stands: deliberate twins (the same skill for two BI
    # tools) and close neighbours score about 0.4 to 0.6, unrelated skills
    # below 0.2.
    [ValidateRange(0.0, 1.0)]
    [double] $Threshold = 0.35
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Words that say nothing about what a skill does. Generic catalog words ('use',
# 'when', 'data') are left to the IDF weighting rather than listed here.
$StopWords = [System.Collections.Generic.HashSet[string]]::new([string[]]@(
    'a', 'about', 'after', 'all', 'also', 'an', 'and', 'any', 'are', 'as', 'at',
    'be', 'before', 'between', 'but', 'by', 'can', 'do', 'does', 'each', 'for',
    'from', 'has', 'have', 'how', 'if', 'in', 'into', 'is', 'it', 'its', 'not',
    'of', 'on', 'one', 'or', 'other', 'so', 'such', 'than', 'that', 'the',
    'their', 'them', 'then', 'there', 'these', 'they', 'this', 'those', 'to',
    'up', 'what', 'which', 'while', 'who', 'with', 'without', 'you', 'your'
), [StringComparer]::Ordinal)

function Get-OverlapStem {
    <#
        A crude English stem, enough that 'reviews', 'reviewing' and 'reviewed'
        count as one word. Precision does not matter here: the score is a hint
        for a reader, not a decision.
    #>
    param([Parameter(Mandatory)] [string] $Word)

    if ($Word.Length -gt 5 -and $Word.EndsWith('ing')) { return $Word.Substring(0, $Word.Length - 3) }
    if ($Word.Length -gt 4 -and $Word.EndsWith('ies')) { return $Word.Substring(0, $Word.Length - 3) + 'y' }
    if ($Word.Length -gt 4 -and $Word.EndsWith('ed')) { return $Word.Substring(0, $Word.Length - 2) }
    if ($Word.Length -gt 3 -and $Word.EndsWith('s') -and -not $Word.EndsWith('ss')) { return $Word.Substring(0, $Word.Length - 1) }
    return $Word
}

function Get-OverlapDescription {
    <#
        The description from a SKILL.md frontmatter: a plain or quoted scalar
        on one line, or a folded or literal block below 'description:'.
    #>
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $lines = @(Get-Content -LiteralPath $Path -TotalCount 80 -Encoding utf8)
    if ($lines.Count -eq 0 -or $lines[0].Trim() -ne '---') { return '' }

    for ($n = 1; $n -lt $lines.Count; $n++) {
        if ($lines[$n].Trim() -eq '---') { break }
        if ($lines[$n] -notmatch '^description:\s*(?<value>.*)$') { continue }

        $value = $Matches.value.Trim()
        if ($value -match '^[>|][+-]?$') {
            $block = for ($m = $n + 1; $m -lt $lines.Count -and $lines[$m] -match '^\s+\S'; $m++) { $lines[$m].Trim() }
            return (@($block) -join ' ')
        }
        return $value.Trim('"', "'")
    }
    return ''
}

function Get-OverlapToken {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    foreach ($match in [regex]::Matches($Text.ToLowerInvariant(), '[a-z][a-z0-9]+')) {
        $word = $match.Value
        if ($word.Length -lt 3 -or $StopWords.Contains($word)) { continue }
        Get-OverlapStem -Word $word
    }
}

function Get-OverlapDimensionValue {
    <#
        Topics and applies_to values as 'dimension:value' strings, so two
        artifacts' shared tags can be listed with one intersection.
    #>
    param([Parameter(Mandatory)] $Artifact)

    if ($null -ne $Artifact.PSObject.Properties['topics']) {
        foreach ($topic in @($Artifact.topics)) { if ($topic) { "topics:$topic" } }
    }
    if ($null -ne $Artifact.PSObject.Properties['applies_to'] -and $null -ne $Artifact.applies_to -and
        $Artifact.applies_to -isnot [string] -and $Artifact.applies_to -isnot [ValueType]) {
        foreach ($dimension in $Artifact.applies_to.PSObject.Properties) {
            foreach ($value in @($dimension.Value)) { if ($value) { "$($dimension.Name):$value" } }
        }
    }
}

$root = (Resolve-Path -LiteralPath $CatalogRoot).ProviderPath
if (-not $PSBoundParameters.ContainsKey('IndexPath')) { $IndexPath = Join-Path $root 'index.json' }
if (-not (Test-Path -LiteralPath $IndexPath -PathType Leaf)) {
    throw "Catalog index not found: $IndexPath"
}
$index = Get-Content -LiteralPath $IndexPath -Raw -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop

# One record per artifact: its term counts and its tags.
$documents = [System.Collections.Generic.List[object]]::new()
foreach ($artifact in @($index.artifacts)) {
    if ($null -eq $artifact -or $artifact -is [string] -or
        $null -eq $artifact.PSObject.Properties['id'] -or
        $null -eq $artifact.PSObject.Properties['source_path']) { continue }
    $artifactId = [string]$artifact.id
    if ($null -ne $artifact.PSObject.Properties['fixture'] -and $artifact.fixture -eq $true) { continue }
    if ([string]$artifact.source_path -cne "artifacts/$artifactId") { continue }

    $text = Get-OverlapDescription -Path (Join-Path (Join-Path $root $artifact.source_path) 'SKILL.md')
    if ($null -ne $artifact.PSObject.Properties['presentation'] -and $null -ne $artifact.presentation -and
        $artifact.presentation -isnot [string]) {
        foreach ($field in @('name', 'summary')) {
            if ($null -ne $artifact.presentation.PSObject.Properties[$field]) {
                $text += ' ' + [string]$artifact.presentation.$field
            }
        }
    }

    $counts = @{}
    foreach ($token in @(Get-OverlapToken -Text $text)) {
        $counts[$token] = 1 + $(if ($counts.ContainsKey($token)) { $counts[$token] } else { 0 })
    }

    $documents.Add([pscustomobject]@{
        Id     = $artifactId
        Counts = $counts
        Tags   = @(Get-OverlapDimensionValue -Artifact $artifact)
        Vector = $null
        Norm   = 0.0
    })
}

$unknown = @($Id | Where-Object { $_ -and @($documents | Where-Object Id -ceq $_).Count -eq 0 })
foreach ($missing in $unknown) {
    Write-Host "WARNING: '$missing' is not an artifact in the index, so it was not compared."
}

# Inverse document frequency: a stem in every description says nothing about
# any one of them.
$documentFrequency = @{}
foreach ($document in $documents) {
    foreach ($term in $document.Counts.Keys) {
        $documentFrequency[$term] = 1 + $(if ($documentFrequency.ContainsKey($term)) { $documentFrequency[$term] } else { 0 })
    }
}
$total = [double]$documents.Count
foreach ($document in $documents) {
    $vector = @{}
    $sum = 0.0
    foreach ($term in $document.Counts.Keys) {
        $weight = $document.Counts[$term] * [Math]::Log(($total + 1.0) / ($documentFrequency[$term] + 1.0))
        $vector[$term] = $weight
        $sum += $weight * $weight
    }
    $document.Vector = $vector
    $document.Norm = [Math]::Sqrt($sum)
}

$pairs = [System.Collections.Generic.List[object]]::new()
for ($i = 0; $i -lt $documents.Count; $i++) {
    for ($j = $i + 1; $j -lt $documents.Count; $j++) {
        $left = $documents[$i]
        $right = $documents[$j]
        if ($Id -and $Id -cnotcontains $left.Id -and $Id -cnotcontains $right.Id) { continue }
        if ($left.Norm -eq 0 -or $right.Norm -eq 0) { continue }

        $dot = 0.0
        foreach ($term in $left.Vector.Keys) {
            if ($right.Vector.ContainsKey($term)) { $dot += $left.Vector[$term] * $right.Vector[$term] }
        }
        $score = $dot / ($left.Norm * $right.Norm)
        if ($score -lt $Threshold) { continue }

        $pairs.Add([pscustomobject]@{
            Left       = $left.Id
            Right      = $right.Id
            Score      = [Math]::Round($score, 2)
            SharedTags = @($left.Tags | Where-Object { $right.Tags -ccontains $_ })
        })
    }
}

$sorted = @($pairs | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, Left, Right)
foreach ($pair in $sorted) {
    $shared = if ($pair.SharedTags.Count -gt 0) { "shared: $($pair.SharedTags -join ', ')" } else { 'no shared topics or applies_to' }
    Write-Host ("WARNING: {0} and {1} have similar descriptions (score {2:0.00}; {3}). Check that one is not a duplicate of the other." -f $pair.Left, $pair.Right, $pair.Score, $shared)
}

return [pscustomobject]@{
    Pairs         = $sorted
    ArtifactCount = $documents.Count
    Threshold     = $Threshold
}
