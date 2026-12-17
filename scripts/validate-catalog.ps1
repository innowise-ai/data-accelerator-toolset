<#
    Validates the catalog's index.json against the matching contract the
    installer enforces.

    The failure this exists to prevent is specific. If the catalog writes
    'lang:ts' where the installer looks for 'lang:typescript', nothing breaks
    loudly - the artifact simply never gets selected, and the developer who
    wrote it has no way to know. That is a success with missing content, which
    the transport spike identified as the dangerous outcome on this system.
    Every check below exists to turn that silence into a CI failure.

    This validator and the installer's Read-AcceleratorCatalogIndex are one rule
    expressed twice. Where the installer is strict, this is strict - notably the
    case-sensitive vocabulary comparison. Being more permissive here would let an
    artifact pass CI and then install nowhere; being stricter would fail an
    artifact that installs fine.

    The one deliberate divergence is the reporting shape. The installer throws on
    the first problem because it must not proceed with a catalog it does not
    understand. CI has no such constraint, and an author who fixes one typo per
    push soon stops trusting the check - so every fault is collected and
    reported together.

    The second half of the contract is about paths rather than tags. TASK-001
    measured which repository paths break a Git checkout on Windows, and those
    findings were written into README.md as a table enforced by review alone.
    Pass -CatalogRoot to have them enforced here instead: a reserved device name
    or a trailing dot fails the checkout outright, so the user cannot install
    anything at all, and a case collision is worse - the clone succeeds and one
    file silently disappears from the worktree.
#>
# Parameter sets so -CatalogRoot and -PathList cannot both be passed: they are
# two answers to "which paths", and silently letting one win would leave the
# caller believing a checkout was walked when it was not.
[CmdletBinding(DefaultParameterSetName = 'IndexOnly')]
param(
    [Parameter(Mandatory)]
    [string] $IndexPath,

    # The catalog checkout whose file paths are checked against the Windows path
    # rules. Opt-in rather than derived from $IndexPath: the test suite writes
    # dozens of index fixtures into one directory, and a scan that switched
    # itself on would report faults about a neighbouring test's files.
    [Parameter(ParameterSetName = 'Checkout')]
    [string] $CatalogRoot,

    # The same check driven from a list of paths instead of a directory. This is
    # how the rules are tested at all: 'CON.md' and 'trailing.' cannot be created
    # on Windows, so a fixture on disk could only ever be built on Linux - for
    # rules that exist to describe Windows. It also lets a caller narrow the scan,
    # e.g. to `git ls-files` output.
    [Parameter(ParameterSetName = 'PathList')]
    [string[]] $PathList
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The five dimensions the installer knows. Deliberately wider than the set
# matching actually filters on, which stops at 'agents': topics is a *selection*
# dimension, not a filter - an artifact's topics decide whether a developer who
# already matched the filter actually wants it. But the vocabulary still
# publishes topics, and this validator still has to check them.
$VocabularyDimensions = @('languages', 'frameworks', 'layout', 'agents', 'topics')

$SupportedSchemaVersions = @('1', '2')

# What an artifact's requires may list, split by what the user does about it:
# tools they install themselves, access (credentials, roles) they usually ask an
# admin for.
$RequiresKinds = @('tools', 'access')

# The Windows path rules, as TASK-001 measured them by cloning deliberately
# invalid trees: a reserved device name and a trailing dot both failed the
# checkout with 'invalid path' and exit 128, and a case collision cloned clean
# with one file missing from the worktree.
#
# 240 is the spike's conservative maximum, not an observed limit: a
# 244-character path worked there only because that machine had
# core.longpaths=true, which must not be assumed of every developer.
$ReservedDeviceNames = @('CON', 'PRN', 'AUX', 'NUL') +
    (1..9 | ForEach-Object { "COM$_" }) +
    (1..9 | ForEach-Object { "LPT$_" })

$MaximumPathLength = 240

# An upstream artifact is the author's skill, unchanged and pinned to a commit.
# The licences are the ones that let this MIT catalog carry a verbatim copy with
# nothing more than the licence text beside it; anything else is a decision for
# review, not for an allowlist edit in passing.
$UpstreamLicenses = @('MIT', 'Apache-2.0', 'BSD-2-Clause', 'BSD-3-Clause')
$UpstreamRequiredFields = @('repo', 'commit', 'path', 'license')
$UpstreamFields = $UpstreamRequiredFields + @('exclude')

# GitHub only, written one way. A second spelling of the same repository (a
# .git suffix, the SSH form) would be a second key for NOTICE and for review to
# miss; another host is a validator change when someone needs it.
$UpstreamRepoPattern = '^https://github\.com/[A-Za-z0-9-]+/[A-Za-z0-9._-]+$'

# The two files the catalog adds to an upstream artifact. Everything else in its
# directory is the author's.
$UpstreamProvenanceFile = 'UPSTREAM.json'
$UpstreamLicenseFile = 'LICENSE'

$errors = [System.Collections.Generic.List[string]]::new()

function Add-CatalogError {
    <#
        Records one fault and writes it to the host as it is found, so a CI log
        reads top to bottom instead of only at the summary.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Message
    )

    $errors.Add($Message)
    Write-Host "ERROR: $Message"
}

function Get-ArtifactId {
    <#
        Resolves an artifact's id for use in diagnostics, falling back to its
        position when the id itself is missing.

        Called before any other property is read, because every message below
        interpolates the id - reading it unguarded under strict mode would kill
        the error path with a bare "property cannot be found" naming nothing.
        The position is the only handle an author has on an artifact that has no
        id, so an error must never come back naming neither.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        $Artifact,

        [Parameter(Mandatory)]
        [int] $Index
    )

    if ($null -ne $Artifact -and
        $Artifact -isnot [string] -and
        $null -ne $Artifact.PSObject.Properties['id'] -and
        -not [string]::IsNullOrWhiteSpace($Artifact.id)) {
        return $Artifact.id
    }

    return "<artifact at index $Index>"
}

function Get-CatalogPathLabel {
    <#
        How a path is named in a diagnostic: by the artifact that owns it where
        one does, and as a catalog path otherwise.

        The owning id is quoted as the *index* spells it rather than as the
        directory does, because the two can differ in case - and when they do,
        the author needs to see both spellings to understand which one to change.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [AllowNull()]
        [hashtable] $DeclaredIds
    )

    $segments = $Path.Split('/')
    if ($segments.Count -ge 2 -and $segments[0] -eq 'artifacts') {
        $directory = $segments[1]
        $key = $directory.ToUpperInvariant()
        if ($null -ne $DeclaredIds -and $DeclaredIds.ContainsKey($key)) {
            return "Artifact $($DeclaredIds[$key]) path '$Path'"
        }

        return "Artifact directory '$directory' path '$Path'"
    }

    return "Catalog path '$Path'"
}

function Test-CatalogPathComponent {
    <#
        The two rules that fail a Windows checkout outright, applied to every
        component of one path.

        Both are per-component rather than per-path: 'artifacts/CON/skill.md'
        breaks on the directory, and Git reports neither more precisely than
        'invalid path', so the message has to name the component itself.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $Label
    )

    foreach ($component in $Path.Split('/')) {
        if ([string]::IsNullOrEmpty($component)) { continue }

        # '.' and '..' are dot segments, not names that happen to end in a dot.
        # Test-CatalogSourcePath reports them as what they are; reporting them
        # here as well would hand the author two errors for one fault, one of
        # them naming the wrong rule.
        if ($component -eq '.' -or $component -eq '..') { continue }

        # Compared on the part before the first dot, and case-insensitively:
        # Windows resolves 'CON', 'CON.md' and 'con.txt' all to the console
        # device, while 'CONTRIBUTING.md' and 'NULL.md' are ordinary files.
        # TrimEnd before the lookup: Windows ignores trailing spaces and dots in
        # the name part, so 'CON .md' resolves to the console device just as
        # 'CON.md' does - and Git's own path check lets it through, so nothing
        # downstream would catch it.
        $deviceCandidate = $component.Split('.')[0].TrimEnd(@(' ', '.')).ToUpperInvariant()
        if ($ReservedDeviceNames -contains $deviceCandidate) {
            Add-CatalogError "$Label uses the Windows reserved device name '$deviceCandidate' in component '$component'. Checkout fails on Windows with 'invalid path'; rename it."
        }

        if ($component -ne $component.TrimEnd(@('.', ' '))) {
            Add-CatalogError "$Label ends component '$component' with a dot or a space. Checkout fails on Windows with 'invalid path'; rename it."
        }
    }
}

function Test-CatalogPathRule {
    <#
        The TASK-001 path rules over one list of repository-relative paths.

        Paths arrive as data rather than being discovered here, for the same
        reason the id collision check below folds ids by hand instead of asking
        the filesystem: what is being modelled is Windows, and the runner is not
        Windows. The caller decides where the list came from.
    #>
    param(
        # AllowEmptyString as well as AllowEmptyCollection: a caller narrowing the
        # scan with `git ls-files` output passes a trailing empty element, and a
        # parameter-binding error there names neither the caller's mistake nor
        # this validator's rule.
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Paths,

        [Parameter(Mandatory)]
        [AllowNull()]
        [hashtable] $DeclaredIds
    )

    $seenPaths = @{}
    $seenDirectories = @{}
    $reportedDirectories = @{}
    foreach ($path in ($Paths | Sort-Object)) {
        if ([string]::IsNullOrWhiteSpace($path)) { continue }

        $normalized = $path.Replace('\', '/')
        $label = Get-CatalogPathLabel -Path $normalized -DeclaredIds $DeclaredIds

        Test-CatalogPathComponent -Path $normalized -Label $label

        if ($normalized.Length -gt $MaximumPathLength) {
            Add-CatalogError "$label is $($normalized.Length) characters long, over the $MaximumPathLength-character maximum. Longer paths need core.longpaths=true, which not every developer has; shorten it."
        }

        # Folded to upper case explicitly, the same way artifact ids are below:
        # this states which filesystem behaviour is being modelled rather than
        # leaning on a comparer that happens to be case-insensitive.
        $key = $normalized.ToUpperInvariant()
        if ($seenPaths.ContainsKey($key)) {
            Add-CatalogError "$label collides with '$($seenPaths[$key])' on a case-insensitive filesystem. On Windows the clone succeeds and one of the two files silently disappears from the worktree; rename one of them."
            continue
        }

        $seenPaths[$key] = $normalized

        # Directory prefixes folded separately from whole paths. Two files with
        # different leaf names under 'artifacts/AS-0001' and 'artifacts/as-0001'
        # never collide as paths, but on Windows and default macOS the two are
        # one directory: the worktree gets a layout the index does not describe,
        # and a sparse checkout of one spelling pulls the other's files. The id
        # sweep below catches this only when both spellings are declared as ids.
        $segments = $normalized.Split('/')
        for ($depth = 0; $depth -lt $segments.Count - 1; $depth++) {
            $prefix = ($segments[0..$depth] -join '/')
            $prefixKey = $prefix.ToUpperInvariant()

            if (-not $seenDirectories.ContainsKey($prefixKey)) {
                $seenDirectories[$prefixKey] = $prefix
                continue
            }

            # Reported once per colliding directory, not once per file inside it:
            # a directory with twenty files is one fault with one fix.
            if ($seenDirectories[$prefixKey] -cne $prefix -and
                -not $reportedDirectories.ContainsKey($prefixKey)) {
                $reportedDirectories[$prefixKey] = $true
                Add-CatalogError "Catalog directories '$($seenDirectories[$prefixKey])' and '$prefix' differ only in case, so they are one directory on Windows and default macOS. Rename one of them."
            }
        }
    }
}

function Test-CatalogDeclaredPath {
    <#
        The same rules over a path declared in index.json, plus the three that
        only a declared string can break: an absolute path, a '\' separator, and
        a '.' or '..' segment. A path walked out of a checkout is relative and
        '/'-separated by construction; one typed into index.json is whatever the
        author typed.

        Serves source_path and the paths an upstream entry names in its author's
        repository. The upstream ones become catalog paths once synced, and an
        exclude item that climbs out of 'path' would delete something that is
        not the author's skill.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $Field,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Value
    )

    $label = "Artifact $Id declares $Field '$Value', which"

    if ([string]::IsNullOrWhiteSpace($Value)) {
        Add-CatalogError "$label is empty. Write a repository-relative path."
        return
    }

    if ($Value.Contains('\')) {
        Add-CatalogError "$label uses '\' separators. Catalog paths are repository-relative with '/' separators."
    }

    if ($Value.StartsWith('/') -or $Value -match '^[A-Za-z]:') {
        Add-CatalogError "$label is absolute. Catalog paths are repository-relative."
    }

    $segments = $Value.Replace('\', '/').Split('/')
    if ($segments -contains '.' -or $segments -contains '..') {
        Add-CatalogError "$label contains a '.' or '..' segment. Catalog paths may not point outside their own subtree."
    }

    Test-CatalogPathComponent -Path $Value.Replace('\', '/') -Label "Artifact $Id $Field '$Value'"

    if ($Value.Length -gt $MaximumPathLength) {
        Add-CatalogError "Artifact $Id $Field '$Value' is $($Value.Length) characters long, over the $MaximumPathLength-character maximum. Longer paths need core.longpaths=true, which not every developer has; shorten it."
    }
}

function Test-CatalogSourcePath {
    <#
        The declared-path rules over source_path.

        Still not resolved against the filesystem - an artifact whose
        source_path names a directory that does not exist remains a documented
        gap, and closing it is a separate decision about fixtures.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $SourcePath
    )

    Test-CatalogDeclaredPath -Id $Id -Field 'source_path' -Value $SourcePath
}

function Test-CatalogArtifactDirectory {
    <#
        An artifact lives in a directory named exactly for its id. The id is what
        a profile stores and what a reader sees in the index; a directory under
        another name means the two drift apart on the first rename, and nothing
        at install time would say which one is right.

        The AS-SPIKE-* transport fixtures are exempt: they exist to carry hostile
        paths such as 'artifacts/CON' through the path rules, and a directory
        named for the id would defeat that.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $SourcePath
    )

    if ($Id -like 'AS-SPIKE-*') { return }

    $expected = "artifacts/$Id"
    if ($SourcePath -cne $expected) {
        Add-CatalogError "Artifact $Id declares source_path '$SourcePath'. An artifact's directory is named for its id, so source_path must be '$expected'."
    }
}

function Test-CatalogSkillName {
    <#
        The 'name' in a SKILL.md frontmatter is what an agent shows in its skill
        list and slash menu. It must be the id in lower case, so the name a user
        types, the directory on disk and the id in a profile are one name.

        Read from the checkout, so it runs only with -CatalogRoot. An artifact
        without a SKILL.md is not checked: not every artifact is a skill.

        An upstream artifact keeps its author's name, because enforcing ours
        would mean editing the author's file. The installed directory is still
        named for the id. What it must be instead is unique, which the caller
        checks across the whole catalog.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [hashtable] $Skill,

        [switch] $Upstream
    )

    if (-not $Skill.Exists) { return }

    $expected = $Id.ToLowerInvariant()
    if ($null -eq $Skill.Name) {
        if ($Upstream) {
            Add-CatalogError "Artifact $Id has a SKILL.md with no 'name' in its frontmatter."
        } else {
            Add-CatalogError "Artifact $Id has a SKILL.md with no 'name' in its frontmatter. Expected 'name: $expected'."
        }
    } elseif (-not $Upstream -and $Skill.Name -cne $expected) {
        Add-CatalogError "Artifact $Id has SKILL.md name '$($Skill.Name)'. The name is the id in lower case: '$expected'."
    }
}

function Get-CatalogCheckoutPath {
    <#
        Every file under a catalog checkout, as repository-relative
        forward-slash paths.

        The working tree is walked rather than `git ls-files` asked, so the same
        code path serves a fixture directory in the test suite and a real clone,
        and so a file that is present but untracked - the state a half-finished
        artifact is in - is still checked.

        Directories are pruned as the walk descends rather than filtered out of
        the results: '.git' at any depth is somebody's object store, a submodule
        has one of its own, and enumerating one only to discard it is work that
        can fail on a lock file that vanished mid-run. Links are pruned for a
        blunter reason - a link pointing at its own ancestor would never
        terminate.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Root
    )

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        if (Test-Path -LiteralPath $Root) {
            throw "Catalog root is not a directory: $Root"
        }

        throw "Catalog root not found: $Root"
    }

    $resolved = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar)

    $files = [System.Collections.Generic.List[string]]::new()
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push($resolved)

    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()

        # -Force because a dot-prefixed name is hidden to PowerShell on every
        # platform, and .github/ is exactly the kind of directory a bad path
        # lands in. The catch turns an unreadable directory into a message
        # naming it, rather than the raw .NET error $ErrorActionPreference
        # would otherwise surface from the middle of a walk.
        try {
            $children = @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)
        } catch {
            throw "Cannot read $directory while checking catalog paths: $($_.Exception.Message)"
        }

        foreach ($child in $children) {
            if ($child.PSIsContainer) {
                if ($child.Name -eq '.git') { continue }
                if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $pending.Push($child.FullName)
                continue
            }

            $files.Add($child.FullName.Substring($resolved.Length + 1).Replace('\', '/'))
        }
    }

    return $files.ToArray()
}

function Test-CatalogArtifact {
    <#
        Validates one artifact against the catalog vocabulary, recording every
        problem it finds rather than returning at the first.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        $Artifact,

        [Parameter(Mandatory)]
        [AllowNull()]
        $Vocabulary,

        [Parameter(Mandatory)]
        [string] $SchemaVersion,

        [Parameter(Mandatory)]
        [int] $Index
    )

    $id = Get-ArtifactId -Artifact $Artifact -Index $Index

    if ($null -eq $Artifact -or $Artifact -is [string] -or $Artifact -is [ValueType]) {
        Add-CatalogError "Catalog artifact at index $Index is not an object. Each entry in the artifacts list must be a JSON object with an id."
        return
    }

    # Fixtures are transport test data, not catalog content. The flag suppresses
    # every check below it, so who may claim it is constrained: a typo'd
    # fixture:true on a real artifact would make that artifact vanish from every
    # install with no error anywhere.
    #
    # -eq $true rather than a truthiness test. The string 'false' is truthy in
    # PowerShell, so "fixture": "false" would otherwise read as a fixture and
    # silently hide a real artifact - the precise shape of the failure this
    # whole validator exists to prevent.
    if ($null -ne $Artifact.PSObject.Properties['fixture'] -and $Artifact.fixture -eq $true) {
        if ($id -notlike 'AS-SPIKE-*') {
            Add-CatalogError "Artifact $id declares fixture: true, but only AS-SPIKE-* artifacts may. The flag exempts an artifact from all matching validation and hides it from every install."
        }
        return
    }

    $hasAppliesTo = $null -ne $Artifact.PSObject.Properties['applies_to'] -and $null -ne $Artifact.applies_to
    $hasStrength = $null -ne $Artifact.PSObject.Properties['strength'] -and $null -ne $Artifact.strength

    if (-not $hasAppliesTo) {
        # Absent is not the same as {}. Requiring it explicitly means "applies
        # everywhere" can never be confused with "the author forgot".
        Add-CatalogError "Artifact $id is missing required field 'applies_to'. Write applies_to as {} for a universally applicable artifact."
    }

    if (-not $hasStrength) {
        Add-CatalogError "Artifact $id is missing required field 'strength'. Expected 'always' or 'on-demand'."
    }

    if ($hasStrength -and $Artifact.strength -cne 'always' -and $Artifact.strength -cne 'on-demand') {
        Add-CatalogError "Artifact $id has unknown strength '$($Artifact.strength)'. Expected 'always' or 'on-demand'."
    }

    $hasScope = $null -ne $Artifact.PSObject.Properties['scope'] -and
        -not [string]::IsNullOrWhiteSpace($Artifact.scope)
    if ($SchemaVersion -ceq '2' -and -not $hasScope) {
        Add-CatalogError "Artifact $id is missing required field 'scope'. Catalog schema 2 requires 'project' or 'user'."
    }
    if ($hasScope -and $Artifact.scope -cnotin @('project', 'user')) {
        Add-CatalogError "Artifact $id has unknown scope '$($Artifact.scope)'. Expected 'project' or 'user'."
    }
    if ($hasScope -and $Artifact.scope -ceq 'user' -and
        $hasStrength -and $Artifact.strength -ceq 'always') {
        Add-CatalogError "Artifact $id is always but has user scope. User artifacts require explicit consent and must be on-demand."
    }

    if ($hasAppliesTo) {
        # A scalar applies_to - "applies_to": "typescript" - has no properties to
        # walk, so the loop below would pass it silently and the installer would
        # then treat the artifact as applying to every profile.
        if ($Artifact.applies_to -is [string] -or $Artifact.applies_to -is [ValueType] -or $Artifact.applies_to -is [array]) {
            Add-CatalogError "Artifact $id declares applies_to as the scalar '$($Artifact.applies_to)' rather than an object. Write applies_to as {} for a universally applicable artifact."
        } else {
            foreach ($declared in $Artifact.applies_to.PSObject.Properties) {
                # Case-sensitive throughout: the vocabulary is a closed lower-case
                # set and the installer compares with -ccontains. Being more
                # permissive here means an artifact passes CI and then matches
                # nothing.
                if ($VocabularyDimensions -cnotcontains $declared.Name) {
                    Add-CatalogError "Artifact $id declares unknown dimension '$($declared.Name)'. Known dimensions: $($VocabularyDimensions -join ', ')."
                    continue
                }

                # A dimension the artifact references but the vocabulary omits
                # leaves the allowed set empty, which would report the value as
                # merely "not allowed" and send the author hunting in the
                # artifact when the vocabulary is at fault.
                if ($null -eq $Vocabulary -or $null -eq $Vocabulary.PSObject.Properties[$declared.Name]) {
                    Add-CatalogError "Artifact $id declares dimension '$($declared.Name)', which the catalog vocabulary does not publish."
                    continue
                }

                $allowed = @($Vocabulary.($declared.Name))
                foreach ($value in @($declared.Value)) {
                    if ($allowed -cnotcontains $value) {
                        Add-CatalogError "Artifact $id declares '$value' in dimension '$($declared.Name)', which is not in the catalog vocabulary. Allowed: $($allowed -join ', ')."
                    }
                }
            }
        }
    }

    $topics = @()
    if ($null -ne $Artifact.PSObject.Properties['topics'] -and $null -ne $Artifact.topics) {
        $topics = @($Artifact.topics)
    }

    if ($topics.Count -gt 0 -and ($null -eq $Vocabulary -or $null -eq $Vocabulary.PSObject.Properties['topics'])) {
        Add-CatalogError "Artifact $id declares topics, which the catalog vocabulary does not publish."
    } else {
        foreach ($topic in $topics) {
            if (@($Vocabulary.topics) -cnotcontains $topic) {
                Add-CatalogError "Artifact $id declares topic '$topic', which is not in the catalog vocabulary. Allowed: $(@($Vocabulary.topics) -join ', ')."
            }
        }
    }

    # An on-demand artifact with no topics can never be selected by any profile,
    # so it is dead catalog content rather than an artifact that merely happens
    # not to match today.
    if ($hasStrength -and $Artifact.strength -ceq 'on-demand' -and $topics.Count -eq 0) {
        Add-CatalogError "Artifact $id is on-demand but declares no topics, so no profile could ever select it."
    }

    $hasPresentation = $null -ne $Artifact.PSObject.Properties['presentation'] -and
        $null -ne $Artifact.presentation
    if ($SchemaVersion -ceq '2' -and $hasStrength -and
        $Artifact.strength -ceq 'on-demand' -and -not $hasPresentation) {
        Add-CatalogError "Artifact $id is on-demand but has no presentation card. Catalog schema 2 requires name, summary and benefits."
    }
    if ($hasPresentation) {
        if ($Artifact.presentation -is [string] -or $Artifact.presentation -is [ValueType] -or
            $Artifact.presentation -is [array]) {
            Add-CatalogError "Artifact $id declares presentation as a scalar rather than an object."
        } else {
            foreach ($field in @('name', 'summary', 'benefits')) {
                if ($null -eq $Artifact.presentation.PSObject.Properties[$field] -or
                    $null -eq $Artifact.presentation.$field) {
                    Add-CatalogError "Artifact $id presentation is missing required field '$field'."
                }
            }

            if ($null -ne $Artifact.presentation.PSObject.Properties['name'] -and
                ($Artifact.presentation.name -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($Artifact.presentation.name))) {
                Add-CatalogError "Artifact $id presentation name must be non-empty."
            }
            if ($null -ne $Artifact.presentation.PSObject.Properties['summary'] -and
                ($Artifact.presentation.summary -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($Artifact.presentation.summary))) {
                Add-CatalogError "Artifact $id presentation summary must be non-empty."
            }
            if ($null -ne $Artifact.presentation.PSObject.Properties['benefits']) {
                $benefits = @($Artifact.presentation.benefits)
                if ($Artifact.presentation.benefits -is [string] -or
                    $Artifact.presentation.benefits -is [ValueType] -or
                    $benefits.Count -eq 0 -or
                    @($benefits | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
                    Add-CatalogError "Artifact $id presentation benefits must be a non-empty list of non-empty strings."
                }
            }
        }
    }

    # Optional: absent means the artifact needs nothing beyond the agent. The
    # installer does not match on it, but the catalog map shows it, so a wrong
    # shape is a card that lies about what a user has to set up.
    if ($null -ne $Artifact.PSObject.Properties['requires']) {
        $requires = $Artifact.requires
        if ($null -eq $requires -or $requires -is [string] -or $requires -is [ValueType] -or
            $requires -is [array]) {
            Add-CatalogError "Artifact $id declares requires as a scalar rather than an object with 'tools' and/or 'access'."
        } else {
            # Not .Properties.Name: on an object with no properties, member
            # enumeration under strict mode throws instead of yielding nothing.
            $declaredKinds = @($requires.PSObject.Properties | ForEach-Object { $_.Name })
            if ($declaredKinds.Count -eq 0) {
                Add-CatalogError "Artifact $id declares an empty requires object. Omit requires when the artifact needs nothing beyond the agent."
            }
            foreach ($kind in $declaredKinds) {
                if ($RequiresKinds -cnotcontains $kind) {
                    Add-CatalogError "Artifact $id declares unknown requires kind '$kind'. Known kinds: $($RequiresKinds -join ', ')."
                    continue
                }
                $values = @($requires.$kind)
                if ($requires.$kind -is [string] -or $requires.$kind -is [ValueType] -or
                    $values.Count -eq 0 -or
                    @($values | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
                    Add-CatalogError "Artifact $id requires.$kind must be a non-empty list of non-empty strings."
                }
            }
        }
    }

    # Optional: present only on an artifact whose content is a third party's
    # skill, unchanged. The installer ignores it and reads source_path as for
    # any other artifact.
    if ($null -ne $Artifact.PSObject.Properties['upstream']) {
        Test-CatalogUpstreamEntry -Id $id -Upstream $Artifact.upstream
    }
}

function Test-CatalogUpstreamEntry {
    <#
        The shape of an upstream object in index.json: where the author's skill
        lives and which exact commit of it the catalog carries. Read from the
        index alone, so it runs on every invocation; whether the files match
        that commit is scripts/sync-upstream.ps1 -Verify, which needs the
        network.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [AllowNull()]
        $Upstream
    )

    if ($null -eq $Upstream -or $Upstream -is [string] -or $Upstream -is [ValueType] -or
        $Upstream -is [array]) {
        Add-CatalogError "Artifact $Id declares upstream as a scalar rather than an object with $($UpstreamRequiredFields -join ', ')."
        return
    }

    $declared = @($Upstream.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($field in $declared) {
        if ($UpstreamFields -cnotcontains $field) {
            Add-CatalogError "Artifact $Id declares unknown upstream field '$field'. Known fields: $($UpstreamFields -join ', ')."
        }
    }

    foreach ($field in $UpstreamRequiredFields) {
        if ($declared -cnotcontains $field -or $Upstream.$field -isnot [string] -or
            [string]::IsNullOrWhiteSpace($Upstream.$field)) {
            Add-CatalogError "Artifact $Id upstream is missing required field '$field', or it is not a non-empty string."
        }
    }

    if ($declared -ccontains 'repo' -and $Upstream.repo -is [string] -and
        -not [string]::IsNullOrWhiteSpace($Upstream.repo)) {
        $repoName = $Upstream.repo.Split('/')[-1]
        if ($Upstream.repo -cnotmatch $UpstreamRepoPattern -or $repoName -like '*.git' -or
            $repoName -match '^\.+$') {
            Add-CatalogError "Artifact $Id declares upstream.repo '$($Upstream.repo)'. Write it as https://github.com/<owner>/<repo>: no .git suffix, no SSH form, no other host."
        }
    }

    if ($declared -ccontains 'commit' -and $Upstream.commit -is [string] -and
        -not [string]::IsNullOrWhiteSpace($Upstream.commit) -and
        $Upstream.commit -cnotmatch '^[0-9a-f]{40}$') {
        Add-CatalogError "Artifact $Id declares upstream.commit '$($Upstream.commit)', which is not a full 40-character lower-case commit SHA. A branch or tag can move; pin the commit."
    }

    if ($declared -ccontains 'license' -and $Upstream.license -is [string] -and
        -not [string]::IsNullOrWhiteSpace($Upstream.license) -and
        $UpstreamLicenses -cnotcontains $Upstream.license) {
        Add-CatalogError "Artifact $Id declares upstream.license '$($Upstream.license)', which is not on the allowlist: $($UpstreamLicenses -join ', ')."
    }

    if ($declared -ccontains 'path' -and $Upstream.path -is [string] -and
        -not [string]::IsNullOrWhiteSpace($Upstream.path)) {
        Test-CatalogDeclaredPath -Id $Id -Field 'upstream.path' -Value $Upstream.path
    }

    if ($declared -ccontains 'exclude') {
        $items = @($Upstream.exclude)
        if ($null -eq $Upstream.exclude -or $Upstream.exclude -is [string] -or
            $Upstream.exclude -is [ValueType] -or $items.Count -eq 0 -or
            @($items | Where-Object { $_ -isnot [string] }).Count -gt 0) {
            Add-CatalogError "Artifact $Id upstream.exclude must be a non-empty list of paths. Omit it when nothing is left out."
        } else {
            foreach ($item in $items) {
                Test-CatalogDeclaredPath -Id $Id -Field 'upstream.exclude item' -Value $item
            }
        }
    }
}

function Get-CatalogSkillName {
    <#
        The 'name' in an artifact's SKILL.md frontmatter. Exists is false when
        there is no SKILL.md; Name is $null when the frontmatter has no name.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string] $SourcePath
    )

    $skillPath = Join-Path (Join-Path $Root $SourcePath) 'SKILL.md'
    if (-not (Test-Path -LiteralPath $skillPath -PathType Leaf)) {
        return @{ Exists = $false; Name = $null }
    }

    $lines = @(Get-Content -LiteralPath $skillPath -TotalCount 50 -Encoding utf8)
    $name = $null
    if ($lines.Count -gt 0 -and $lines[0].Trim() -eq '---') {
        for ($n = 1; $n -lt $lines.Count; $n++) {
            if ($lines[$n].Trim() -eq '---') { break }
            if ($lines[$n] -match '^name:\s*(?<name>.*?)\s*$') {
                $name = $Matches.name.Trim('"', "'")
                break
            }
        }
    }

    return @{ Exists = $true; Name = $name }
}

function Test-CatalogUpstreamFiles {
    <#
        What the catalog adds to an upstream artifact, checked against the
        index: UPSTREAM.json says where the files came from and must say what
        the index says, LICENSE travels with every installed copy because MIT
        and Apache-2.0 require it, and NOTICE records the repository for the
        catalog as a whole. Offline: whether the files are the author's bytes
        is sync-upstream.ps1 -Verify.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $SourcePath,

        [Parameter(Mandatory)]
        $Upstream,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $NoticeText
    )

    $artifactRoot = Join-Path $Root $SourcePath
    if (-not (Test-Path -LiteralPath $artifactRoot -PathType Container)) {
        Add-CatalogError "Artifact $Id is an upstream artifact but '$SourcePath' does not exist. Run scripts/sync-upstream.ps1 -Id $Id."
        return
    }

    # Compared by enumeration rather than Test-Path, so the answer is the same
    # on a case-sensitive runner and a case-insensitive laptop: an author's
    # 'license' satisfies the rule, and the sync script does not add a second
    # file that would collide with it on Windows.
    $topLevelFiles = @(Get-ChildItem -LiteralPath $artifactRoot -File -Force | ForEach-Object { $_.Name })
    if (@($topLevelFiles | Where-Object { $_ -ieq $UpstreamLicenseFile }).Count -eq 0) {
        Add-CatalogError "Artifact $Id is an upstream artifact with no $UpstreamLicenseFile file. The licence has to travel with every installed copy; run scripts/sync-upstream.ps1 -Id $Id."
    }

    $provenancePath = Join-Path $artifactRoot $UpstreamProvenanceFile
    if ($topLevelFiles -cnotcontains $UpstreamProvenanceFile) {
        Add-CatalogError "Artifact $Id is an upstream artifact with no $UpstreamProvenanceFile. Run scripts/sync-upstream.ps1 -Id $Id."
    } else {
        $provenance = $null
        try {
            $provenance = Get-Content -LiteralPath $provenancePath -Raw -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
        } catch {
            Add-CatalogError "Artifact $Id has an $UpstreamProvenanceFile that is not valid JSON: $($_.Exception.Message)"
        }

        if ($null -ne $provenance -and ($provenance -is [string] -or $provenance -is [ValueType] -or $provenance -is [array])) {
            Add-CatalogError "Artifact $Id has an $UpstreamProvenanceFile that is not a JSON object."
        } elseif ($null -ne $provenance) {
            $provenanceFields = @($provenance.PSObject.Properties | ForEach-Object { $_.Name })
            $indexFields = @($Upstream.PSObject.Properties | ForEach-Object { $_.Name })

            # synced_by is the one field the index has no counterpart for.
            foreach ($field in $provenanceFields) {
                if ($field -cne 'synced_by' -and $indexFields -cnotcontains $field) {
                    Add-CatalogError "Artifact $Id $UpstreamProvenanceFile declares '$field', which its index entry's upstream does not. The two must agree field for field."
                }
            }

            foreach ($field in $indexFields) {
                if ($provenanceFields -cnotcontains $field) {
                    Add-CatalogError "Artifact $Id $UpstreamProvenanceFile has no '$field', which its index entry's upstream declares. The two must agree field for field."
                    continue
                }

                # Lists compared element by element in order: the file records
                # what the sync script was told, and a reordered list is a
                # different instruction to a reader comparing the two.
                $expected = @($Upstream.$field) -join "`n"
                $actual = @($provenance.$field) -join "`n"
                if (@($Upstream.$field).Count -ne @($provenance.$field).Count -or $expected -cne $actual) {
                    Add-CatalogError "Artifact $Id $UpstreamProvenanceFile has $field '$(@($provenance.$field) -join ', ')', but the index says '$(@($Upstream.$field) -join ', ')'. Run scripts/sync-upstream.ps1 -Id $Id."
                }
            }
        }
    }

    if ($null -ne $Upstream.PSObject.Properties['repo'] -and $Upstream.repo -is [string] -and
        -not [string]::IsNullOrWhiteSpace($Upstream.repo)) {
        # Bounded on the right so 'owner/skills' is not satisfied by a NOTICE
        # that only mentions 'owner/skills-extra'.
        $pattern = [regex]::Escape($Upstream.repo) + '(?![A-Za-z0-9_-]|\.[A-Za-z0-9])'
        if ($NoticeText -notmatch $pattern) {
            Add-CatalogError "Artifact $Id takes its content from $($Upstream.repo), which NOTICE does not mention. Add an entry for the repository with its licence text."
        }
    }
}

function Test-CatalogJsonObject {
    <#
        Whether a value parsed from JSON is an object rather than a scalar, a
        list or null - the one shape whose fields can be compared one by one.
    #>
    param(
        [AllowNull()]
        $Value
    )

    return $null -ne $Value -and $Value -isnot [string] -and $Value -isnot [ValueType] -and
        $Value -isnot [System.Collections.IList]
}

function ConvertTo-CatalogCanonicalJson {
    <#
        One spelling of a parsed JSON value, so two files can be compared by
        meaning rather than by layout: object keys sorted ordinally, no
        whitespace. List order is kept, because it is meaning - the order of
        presentation benefits is the order a user reads them in.
    #>
    param(
        [AllowNull()]
        $Value
    )

    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return (ConvertTo-Json -InputObject $Value -Compress) }
    if ($Value -is [bool]) { return $Value.ToString().ToLowerInvariant() }
    if ($Value -is [ValueType]) { return [string]$Value }

    if ($Value -is [System.Collections.IList]) {
        $items = foreach ($item in $Value) { ConvertTo-CatalogCanonicalJson -Value $item }
        return '[' + (@($items) -join ',') + ']'
    }

    $names = [string[]]@($Value.PSObject.Properties | ForEach-Object { $_.Name })
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $pairs = foreach ($name in $names) {
        (ConvertTo-Json -InputObject $name -Compress) + ':' + (ConvertTo-CatalogCanonicalJson -Value $Value.$name)
    }
    return '{' + (@($pairs) -join ',') + '}'
}

function Compare-CatalogJsonValue {
    <#
        The differences between two parsed JSON values, as one record per
        differing field path. Objects are walked so a difference is reported
        where it is - 'presentation.summary', not the whole card; anything else
        is compared whole.
    #>
    param(
        # Empty at the top level; nested fields are joined to it with '.'.
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Path,

        [AllowNull()]
        $Expected,

        [AllowNull()]
        $Actual
    )

    if ((Test-CatalogJsonObject $Expected) -and (Test-CatalogJsonObject $Actual)) {
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($property in @($Expected.PSObject.Properties) + @($Actual.PSObject.Properties)) {
            if (-not $names.Contains($property.Name)) { $names.Add($property.Name) }
        }

        foreach ($name in $names) {
            $inExpected = $null -ne $Expected.PSObject.Properties[$name]
            $inActual = $null -ne $Actual.PSObject.Properties[$name]
            if (-not $inActual) {
                [pscustomobject]@{ Path = "$Path.$name"; Kind = 'Missing'; Expected = (ConvertTo-CatalogCanonicalJson $Expected.$name); Actual = $null }
            } elseif (-not $inExpected) {
                [pscustomobject]@{ Path = "$Path.$name"; Kind = 'Extra'; Expected = $null; Actual = (ConvertTo-CatalogCanonicalJson $Actual.$name) }
            } else {
                Compare-CatalogJsonValue -Path "$Path.$name" -Expected $Expected.$name -Actual $Actual.$name
            }
        }
        return
    }

    $expectedJson = ConvertTo-CatalogCanonicalJson -Value $Expected
    $actualJson = ConvertTo-CatalogCanonicalJson -Value $Actual
    if ($expectedJson -cne $actualJson) {
        [pscustomobject]@{ Path = $Path; Kind = 'Different'; Expected = $expectedJson; Actual = $actualJson }
    }
}

function Test-CatalogMetadataAgreement {
    <#
        An artifact's metadata.json against its index entry, field for field.

        The index is authoritative: it is the only file the installer holds when
        it decides what to fetch, so a metadata.json that disagrees changes
        nothing at install time. It still ships inside every installed copy and
        is what a reader of the directory believes, so a disagreement is a file
        that lies about the artifact it sits in.

        An artifact without a metadata.json is not checked. An upstream artifact
        has none by design, and the transport fixtures carry none.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $SourcePath,

        [Parameter(Mandatory)]
        $Artifact
    )

    $metadataPath = Join-Path (Join-Path $Root $SourcePath) 'metadata.json'
    if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) { return }

    $metadata = $null
    try {
        $metadata = Get-Content -LiteralPath $metadataPath -Raw -Encoding utf8 | ConvertFrom-Json -ErrorAction Stop
    } catch {
        Add-CatalogError "Artifact $Id has a metadata.json that is not valid JSON: $($_.Exception.Message)"
        return
    }

    if (-not (Test-CatalogJsonObject $metadata)) {
        Add-CatalogError "Artifact $Id has a metadata.json that is not a JSON object."
        return
    }

    # upstream is the one index field with no counterpart: an upstream
    # artifact's directory holds no metadata.json, and a house artifact has no
    # upstream to repeat.
    $indexView = [pscustomobject]@{}
    foreach ($property in $Artifact.PSObject.Properties) {
        if ($property.Name -cne 'upstream') {
            $indexView | Add-Member -NotePropertyName $property.Name -NotePropertyValue $property.Value
        }
    }

    foreach ($difference in @(Compare-CatalogJsonValue -Path '' -Expected $indexView -Actual $metadata)) {
        $field = $difference.Path.TrimStart('.')
        switch ($difference.Kind) {
            'Missing' {
                Add-CatalogError "Artifact $Id metadata.json has no '$field', which its index entry declares as $($difference.Expected). The two must agree field for field."
            }
            'Extra' {
                Add-CatalogError "Artifact $Id metadata.json declares '$field' as $($difference.Actual), which its index entry does not. The two must agree field for field."
            }
            default {
                Add-CatalogError "Artifact $Id metadata.json has $field $($difference.Actual), but the index says $($difference.Expected). The index decides what installs; make metadata.json say the same."
            }
        }
    }
}

function Test-CatalogRequiresDeclared {
    <#
        An artifact that ships code to run - a scripts directory or a Python
        requirements.txt - needs at least an interpreter, so an absent requires
        is the author forgetting rather than "nothing beyond the agent". Read
        from the checkout, so it runs only with -CatalogRoot.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string] $Id,

        [Parameter(Mandatory)]
        [string] $SourcePath
    )

    $artifactRoot = Join-Path $Root $SourcePath
    $shipsCode = (Test-Path -LiteralPath (Join-Path $artifactRoot 'scripts') -PathType Container) -or
        (Test-Path -LiteralPath (Join-Path $artifactRoot 'requirements.txt') -PathType Leaf)
    if ($shipsCode) {
        Add-CatalogError "Artifact $Id ships scripts or a requirements.txt but declares no requires. Declare what a user must install to run them."
    }
}

# A missing or malformed file is a broken invocation, not catalog content that
# failed validation, so these throw rather than joining the error list. There is
# nothing here for an author to fix in the catalog.
if (-not (Test-Path -LiteralPath $IndexPath -PathType Leaf)) {
    throw "Catalog index not found: $IndexPath"
}

try {
    # ConvertFrom-Json's own parse error quotes the offending token but never the
    # file, and a catalog can hold many index files across many refs.
    $index = Get-Content -LiteralPath $IndexPath -Raw | ConvertFrom-Json -ErrorAction Stop
} catch {
    throw "Catalog index at $IndexPath is not valid JSON: $($_.Exception.Message)"
}

if ($null -eq $index) {
    throw "Catalog index at $IndexPath is empty."
}

# Checked before anything else reads the index: a version this contract does not
# cover makes every field below it a guess, and "the contract moved" is more
# useful than a vocabulary complaint about a field that was renamed.
if ($null -eq $index.PSObject.Properties['schema_version'] -or
    $SupportedSchemaVersions -cnotcontains $index.schema_version) {
    $declaredVersion = if ($null -ne $index.PSObject.Properties['schema_version']) { $index.schema_version } else { '<missing>' }
    Add-CatalogError "Catalog index schema_version '$declaredVersion' is not covered by this validator (supports '$($SupportedSchemaVersions -join ', ')')."
}

$vocabulary = $null
if ($null -eq $index.PSObject.Properties['vocabulary'] -or $null -eq $index.vocabulary) {
    Add-CatalogError "Catalog index at $IndexPath has no vocabulary block. No artifact tag can be validated without it."
} else {
    $vocabulary = $index.vocabulary
}

# An index with no artifacts key at all is a different fault from one that
# publishes an empty list: the first is a malformed file, the second is a
# catalog that legitimately has nothing to offer yet.
$artifacts = @()
if ($null -eq $index.PSObject.Properties['artifacts']) {
    Add-CatalogError "Catalog index at $IndexPath has no artifacts list. Write an empty list for a catalog with no artifacts."
} elseif ($null -ne $index.artifacts) {
    $artifacts = @($index.artifacts)
}

# Duplicate ids are checked across the whole index because this is the only
# place the whole index is visible. Two ids differing only in case become the
# same directory on Windows and default macOS - the clone succeeds and one
# artifact quietly overwrites the other.
#
# The fold to upper case is explicit rather than left to the hashtable's own
# comparer, which is already case-insensitive. Folding here states which
# filesystem behaviour is being modelled instead of leaning on a property of the
# container, and keeps the key stable if the table is ever swapped.
$seenIds = @{}
for ($i = 0; $i -lt $artifacts.Count; $i++) {
    $artifact = $artifacts[$i]

    # A bare string in the artifacts array answers PSObject.Properties['id'] with
    # nothing, so this also catches "artifacts": ["AS-0001"].
    if ($null -eq $artifact -or
        $artifact -is [string] -or
        $null -eq $artifact.PSObject.Properties['id'] -or
        [string]::IsNullOrWhiteSpace($artifact.id)) {
        Add-CatalogError "Catalog index at $IndexPath contains an artifact with no id (at index $i)."
        continue
    }

    # Upper-cased rather than compared case-insensitively so the message can
    # quote both ids exactly as the catalog wrote them.
    $key = $artifact.id.ToUpperInvariant()
    if ($seenIds.ContainsKey($key)) {
        Add-CatalogError "Catalog index declares '$($seenIds[$key])' and '$($artifact.id)', which collide on a case-insensitive filesystem. Artifact ids must be unique."
        continue
    }

    $seenIds[$key] = $artifact.id
}

for ($i = 0; $i -lt $artifacts.Count; $i++) {
    $schemaVersion = if ($null -ne $index.PSObject.Properties['schema_version']) { [string]$index.schema_version } else { '<missing>' }
    Test-CatalogArtifact -Artifact $artifacts[$i] -Vocabulary $vocabulary `
        -SchemaVersion $schemaVersion -Index $i
}

# --------------------------------------------------------------------------
# The TASK-001 path rules. Two inputs, because a catalog names paths in two
# places: index.json declares a source_path per artifact, and the checkout holds
# the files themselves. A rule enforced on one and not the other is a rule an
# author can still break.
# --------------------------------------------------------------------------
for ($i = 0; $i -lt $artifacts.Count; $i++) {
    $artifact = $artifacts[$i]
    if ($null -eq $artifact -or $artifact -is [string] -or $artifact -is [ValueType]) { continue }

    # No fixture escape hatch here, unlike every check in Test-CatalogArtifact.
    # 'fixture: true' exempts an artifact from matching validation because a
    # fixture carries no matching metadata; it cannot exempt one from the path
    # rules, because a reserved name or a trailing dot fails the checkout for
    # every consumer of the catalog regardless of whose artifact it is - and the
    # transport fixtures are the entries most likely to carry a hostile path.

    if ($null -eq $artifact.PSObject.Properties['source_path'] -or
        [string]::IsNullOrWhiteSpace($artifact.source_path)) {
        continue
    }

    $artifactId = Get-ArtifactId -Artifact $artifact -Index $i
    $errorsBefore = $errors.Count
    Test-CatalogSourcePath -Id $artifactId -SourcePath ([string]$artifact.source_path)
    # One fault, one message: a path the rules above already rejected is not
    # also reported for its directory name.
    if ($errors.Count -eq $errorsBefore) {
        Test-CatalogArtifactDirectory -Id $artifactId -SourcePath ([string]$artifact.source_path)
    }
}

# Reported so a caller can tell a scan that found nothing from a scan that never
# ran - the cost of making the checkout scan opt-in.
$checkoutPaths = @()
if ($PSBoundParameters.ContainsKey('PathList')) {
    # Blanks dropped here rather than in the rule loop, so PathCount reports what
    # was actually checked. `git ls-files` output arrives with a trailing empty
    # element, and an empty string is not a path that either passed or failed.
    $checkoutPaths = @($PathList | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
} elseif (-not [string]::IsNullOrWhiteSpace($CatalogRoot)) {
    # Wrapped in @() because PowerShell unrolls an empty array on return: without
    # it, a root holding no files hands back $null and the .Count below dies under
    # Set-StrictMode with a message naming nothing.
    $checkoutPaths = @(Get-CatalogCheckoutPath -Root $CatalogRoot)

    # A root that exists and holds nothing is a broken invocation, not a clean
    # catalog: the caller asked for the path rules and got no rules run. Thrown
    # rather than collected, so `PathCount: 0` keeps its one meaning - the scan
    # was never asked for.
    if ($checkoutPaths.Count -eq 0) {
        throw "Catalog root holds no files to check: $CatalogRoot"
    }
}

if ($checkoutPaths.Count -gt 0) {
    Test-CatalogPathRule -Paths $checkoutPaths -DeclaredIds $seenIds
}

# Frontmatter names and shipped scripts need the files themselves, which only a
# walked checkout provides; a -PathList run has paths and nothing else.
if (-not [string]::IsNullOrWhiteSpace($CatalogRoot)) {
    $noticePath = Join-Path $CatalogRoot 'NOTICE'
    $noticeText = ''
    if (Test-Path -LiteralPath $noticePath -PathType Leaf) {
        $noticeText = [string](Get-Content -LiteralPath $noticePath -Raw -Encoding utf8)
    }

    # Every SKILL.md name, folded the way ids are, so an upstream artifact's
    # name - which is its author's, not our id - cannot shadow another skill in
    # an agent's skill list.
    $skillNames = [ordered]@{}

    for ($i = 0; $i -lt $artifacts.Count; $i++) {
        $artifact = $artifacts[$i]
        if ($null -eq $artifact -or $artifact -is [string] -or $artifact -is [ValueType]) { continue }
        if ($null -eq $artifact.PSObject.Properties['source_path'] -or
            [string]::IsNullOrWhiteSpace($artifact.source_path)) {
            continue
        }

        $artifactId = Get-ArtifactId -Artifact $artifact -Index $i
        # Only a source_path that already passed the directory rule is read, so
        # a hostile path in the index never becomes a filesystem lookup.
        if ([string]$artifact.source_path -cne "artifacts/$artifactId") { continue }

        $isUpstream = $null -ne $artifact.PSObject.Properties['upstream'] -and
            $null -ne $artifact.upstream -and $artifact.upstream -isnot [string] -and
            $artifact.upstream -isnot [ValueType] -and $artifact.upstream -isnot [array]

        $skill = Get-CatalogSkillName -Root $CatalogRoot -SourcePath ([string]$artifact.source_path)
        Test-CatalogSkillName -Id $artifactId -Skill $skill -Upstream:$isUpstream
        if ($skill.Exists -and $null -ne $skill.Name) {
            $nameKey = $skill.Name.ToUpperInvariant()
            if (-not $skillNames.Contains($nameKey)) { $skillNames[$nameKey] = @() }
            $skillNames[$nameKey] += , @{ Id = $artifactId; Name = $skill.Name; Upstream = $isUpstream }
        }

        $isFixture = $null -ne $artifact.PSObject.Properties['fixture'] -and $artifact.fixture -eq $true
        if (-not $isUpstream -and -not $isFixture) {
            Test-CatalogMetadataAgreement -Root $CatalogRoot -Id $artifactId -SourcePath ([string]$artifact.source_path) `
                -Artifact $artifact
        }

        if ($null -eq $artifact.PSObject.Properties['requires']) {
            Test-CatalogRequiresDeclared -Root $CatalogRoot -Id $artifactId -SourcePath ([string]$artifact.source_path)
        }

        if ($isUpstream) {
            Test-CatalogUpstreamFiles -Root $CatalogRoot -Id $artifactId -SourcePath ([string]$artifact.source_path) `
                -Upstream $artifact.upstream -NoticeText $noticeText
        }
    }

    # Only collisions involving an upstream artifact are reported: between two
    # of our own, the names are the ids in lower case, and a duplicate there is
    # already a wrong name reported above.
    foreach ($owners in $skillNames.Values) {
        if ($owners.Count -lt 2 -or @($owners | Where-Object { $_.Upstream }).Count -eq 0) { continue }
        $described = ($owners | ForEach-Object { "$($_.Id) ('$($_.Name)')" }) -join ', '
        Add-CatalogError "Artifacts $described have SKILL.md names that are the same case-insensitively. An upstream artifact keeps its author's name, so that name must be unique across the catalog."
    }
}

return [pscustomobject]@{
    IsValid       = ($errors.Count -eq 0)
    Errors        = $errors.ToArray()
    ArtifactCount = $artifacts.Count
    PathCount     = $checkoutPaths.Count
}
