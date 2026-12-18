Set-StrictMode -Version Latest

# Resolved at file scope rather than in BeforeAll: Pester's discovery pass runs
# before any BeforeAll block, and a path resolved too late leaves the tests
# invoking nothing while still reporting green.
$script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$script:ValidatorPath = Join-Path $script:RepoRoot 'scripts/validate-catalog.ps1'

Describe 'validate-catalog.ps1' {
    BeforeAll {
        # Captured from the discovery-time variables above. Pester runs BeforeAll
        # in a fresh scope, so these are re-established here to be visible to
        # every It block below.
        $validator = $PSCommandPath | Split-Path -Parent | Split-Path -Parent |
            Join-Path -ChildPath 'scripts/validate-catalog.ps1'
        $repoRoot = $PSCommandPath | Split-Path -Parent | Split-Path -Parent

        function New-TestIndex {
            <#
                Writes an index.json into $TestDrive and returns its path.

                The defaults describe a valid catalog, so each test below states
                only the single thing it is varying. A test that had to spell out
                a whole index would bury its own subject.
            #>
            param(
                [Parameter(Mandatory)]
                [string] $Name,

                [hashtable] $Vocabulary = @{
                    languages  = @('typescript', 'python')
                    frameworks = @('nestjs')
                    layout     = @('monorepo', 'single')
                    agents     = @('claude-code')
                    topics     = @('code-review', 'testing', 'documentation', 'refactoring')
                },

                [object[]] $Artifacts = @(),

                [string] $SchemaVersion = '1',

                # Set to drop the key entirely rather than write it empty - an
                # index with no artifacts key is a different fault from one
                # publishing an empty list.
                [switch] $OmitArtifacts,

                [switch] $OmitVocabulary
            )

            $index = [ordered]@{
                schema_version = $SchemaVersion
                toolset_ref    = 'refs/tags/v0.1.0'
            }

            if (-not $OmitVocabulary) {
                $index['vocabulary'] = $Vocabulary
            }

            if (-not $OmitArtifacts) {
                $index['artifacts'] = $Artifacts
            }

            $path = Join-Path $TestDrive "$Name.json"
            $index | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
            return $path
        }

        function New-RawIndex {
            <#
                Writes literal JSON text. ConvertTo-Json cannot express the shapes
                some tests need - a bare string in the artifacts array, a scalar
                applies_to, "fixture": "false" as a string - because the
                PowerShell value round-trips into something else.
            #>
            param(
                [Parameter(Mandatory)]
                [string] $Name,

                [Parameter(Mandatory)]
                [string] $Json
            )

            $path = Join-Path $TestDrive "$Name.json"
            Set-Content -LiteralPath $path -Value $Json -Encoding utf8NoBOM
            return $path
        }
    }

    Context 'a catalog that should pass' {
        It 'accepts a valid catalog' {
            $path = New-TestIndex -Name 'valid' -Artifacts @(
                @{
                    id = 'AS-0001'; version = '1.0.0'; source_path = 'artifacts/AS-0001'
                    applies_to = @{}; strength = 'always'; topics = @()
                },
                @{
                    id = 'AS-0002'; version = '1.0.0'; source_path = 'artifacts/AS-0002'
                    applies_to = @{ languages = @('typescript'); layout = @('monorepo') }
                    strength = 'on-demand'; topics = @('code-review')
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeTrue
            @($result.Errors).Count | Should -Be 0
            $result.ArtifactCount | Should -Be 2
        }

        It 'accepts an explicitly empty applies_to as universally applicable' {
            # {} is legal and load-bearing: it is how an author says "everywhere"
            # in a way that cannot be confused with having forgotten the field.
            $path = New-TestIndex -Name 'universal' -Artifacts @(
                @{
                    id = 'AS-0003'; version = '1.0.0'; source_path = 'artifacts/AS-0003'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            (& $validator -IndexPath $path).IsValid | Should -BeTrue
        }

        It 'accepts a catalog that publishes no artifacts yet' {
            $path = New-TestIndex -Name 'empty' -Artifacts @()

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeTrue
            $result.ArtifactCount | Should -Be 0
        }

        It 'accepts a schema 2 user artifact with a questionnaire card' {
            $path = New-TestIndex -Name 'v2-user-card' -SchemaVersion '2' -Artifacts @(
                @{
                    id = 'HUMANIZER'; version = '1.0.0'; source_path = 'artifacts/HUMANIZER'
                    applies_to = @{}; strength = 'on-demand'; scope = 'user'
                    topics = @('documentation')
                    presentation = @{
                        name = 'Humanizer'
                        summary = 'Makes generated prose read naturally.'
                        benefits = @('Removes repetitive AI phrasing', 'Preserves meaning')
                    }
                }
            )

            (& $validator -IndexPath $path).IsValid | Should -BeTrue
        }

        It 'keeps schema 1 artifacts backward compatible without scope or presentation' {
            $path = New-TestIndex -Name 'v1-legacy' -SchemaVersion '1' -Artifacts @(
                @{
                    id = 'AS-LEGACY'; version = '1.0.0'; source_path = 'artifacts/AS-LEGACY'
                    applies_to = @{}; strength = 'on-demand'; topics = @('testing')
                }
            )

            (& $validator -IndexPath $path).IsValid | Should -BeTrue
        }
    }

    Context 'schema 2 questionnaire metadata' {
        It 'requires scope' {
            $path = New-TestIndex -Name 'v2-no-scope' -SchemaVersion '2' -Artifacts @(
                @{
                    id = 'AS-NO-SCOPE'; version = '1.0.0'; source_path = 'artifacts/AS-NO-SCOPE'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path
            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-NO-SCOPE.*scope'
        }

        It 'requires a presentation card for on-demand artifacts' {
            $path = New-TestIndex -Name 'v2-no-card' -SchemaVersion '2' -Artifacts @(
                @{
                    id = 'AS-NO-CARD'; version = '1.0.0'; source_path = 'artifacts/AS-NO-CARD'
                    applies_to = @{}; strength = 'on-demand'; scope = 'project'
                    topics = @('testing')
                }
            )

            $result = & $validator -IndexPath $path
            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-NO-CARD.*presentation'
        }

        It 'rejects always user artifacts because personal installation needs consent' {
            $path = New-TestIndex -Name 'v2-user-always' -SchemaVersion '2' -Artifacts @(
                @{
                    id = 'AS-USER-ALWAYS'; version = '1.0.0'; source_path = 'artifacts/AS-USER-ALWAYS'
                    applies_to = @{}; strength = 'always'; scope = 'user'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path
            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-USER-ALWAYS.*explicit consent'
        }

        It 'rejects scalar benefits because a card must publish a list' {
            $path = New-TestIndex -Name 'v2-scalar-benefits' -SchemaVersion '2' -Artifacts @(
                @{
                    id = 'AS-BAD-CARD'; version = '1.0.0'; source_path = 'artifacts/AS-BAD-CARD'
                    applies_to = @{}; strength = 'on-demand'; scope = 'project'
                    topics = @('documentation')
                    presentation = @{
                        name = 'Bad card'; summary = 'Has the wrong benefits shape.'
                        benefits = 'one scalar benefit'
                    }
                }
            )

            $result = & $validator -IndexPath $path
            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-BAD-CARD.*benefits.*list'
        }
    }

    Context 'vocabulary agreement' {
        It 'rejects a value outside the vocabulary, naming the artifact and the value' {
            # The silent failure this validator exists for. An artifact tagged
            # with a word nobody publishes matches no profile, installs nothing,
            # and without this check reports nothing either.
            $path = New-TestIndex -Name 'badvalue' -Artifacts @(
                @{
                    id = 'AS-0042'; version = '1.0.0'; source_path = 'artifacts/AS-0042'
                    applies_to = @{ languages = @('cobol') }
                    strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0042'
            $result.Errors | Should -Match 'cobol'
        }

        It 'rejects a value differing from the vocabulary only by case' {
            # 'TypeScript' vs 'typescript'. The installer compares with
            # -ccontains, so a value that differs only in case never matches.
            # Accepting it here would let an artifact pass CI and then install
            # nowhere - exactly the divergence this task exists to close.
            $path = New-TestIndex -Name 'casevalue' -Artifacts @(
                @{
                    id = 'AS-0043'; version = '1.0.0'; source_path = 'artifacts/AS-0043'
                    applies_to = @{ languages = @('TypeScript') }
                    strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0043'
            $result.Errors | Should -Match 'TypeScript'
        }

        It 'rejects a dimension name differing from the contract only by case' {
            # 'Languages' is not 'languages'. The installer walks dimensions with
            # -cnotcontains, so a capitalised key is an unknown dimension there
            # and the tags under it are never read - the artifact silently
            # narrows to nothing.
            $path = New-TestIndex -Name 'casedimension' -Artifacts @(
                @{
                    id = 'AS-0047'; version = '1.0.0'; source_path = 'artifacts/AS-0047'
                    applies_to = @{ Languages = @('typescript') }
                    strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $report = @($result.Errors) -join "`n"
            $report | Should -Match 'AS-0047'
            $report | Should -MatchExactly 'Languages'
        }

        It 'rejects a topic differing from the vocabulary only by case' {
            # Topics decide whether a matched developer actually wants the
            # artifact. A capitalised topic matches no profile's request, so the
            # artifact is selectable in principle and never selected in practice.
            $path = New-TestIndex -Name 'casetopic' -Artifacts @(
                @{
                    id = 'AS-0048'; version = '1.0.0'; source_path = 'artifacts/AS-0048'
                    applies_to = @{}; strength = 'on-demand'; topics = @('Code-Review')
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $report = @($result.Errors) -join "`n"
            $report | Should -Match 'AS-0048'
            $report | Should -MatchExactly 'Code-Review'
        }

        It 'rejects a topic outside the vocabulary, naming the artifact and the topic' {
            $path = New-TestIndex -Name 'badtopic' -Artifacts @(
                @{
                    id = 'AS-0044'; version = '1.0.0'; source_path = 'artifacts/AS-0044'
                    applies_to = @{}; strength = 'on-demand'; topics = @('perfomance')
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0044'
            $result.Errors | Should -Match 'perfomance'
        }

        It 'rejects a dimension outside the five the installer knows' {
            # The installer filters on exactly five dimensions. A sixth is not a
            # narrower artifact - it is a dimension nothing reads.
            $path = New-TestIndex -Name 'baddimension' -Artifacts @(
                @{
                    id = 'AS-0045'; version = '1.0.0'; source_path = 'artifacts/AS-0045'
                    applies_to = @{ databases = @('postgres') }
                    strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0045'
            $result.Errors | Should -Match 'databases'
        }

        It 'rejects a dimension the vocabulary does not publish, blaming the vocabulary' {
            # 'layout' is a known dimension, so the artifact is not at fault; the
            # vocabulary omitting it is. Reporting this as merely "value not
            # allowed" would send the author hunting in the wrong file.
            $path = New-TestIndex -Name 'vocabgap' -Vocabulary @{
                languages  = @('typescript')
                frameworks = @('nestjs')
                agents     = @('claude-code')
                topics     = @('code-review')
            } -Artifacts @(
                @{
                    id = 'AS-0046'; version = '1.0.0'; source_path = 'artifacts/AS-0046'
                    applies_to = @{ layout = @('monorepo') }
                    strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0046'
            $result.Errors | Should -Match 'layout'
            $result.Errors | Should -Match 'vocabulary'
        }
    }

    Context 'required fields' {
        It 'rejects a missing applies_to, naming the artifact' {
            # Absent is not the same as {}. Requiring it explicitly means "applies
            # everywhere" can never be confused with "the author forgot".
            $path = New-TestIndex -Name 'noappliesto' -Artifacts @(
                @{
                    id = 'AS-0050'; version = '1.0.0'; source_path = 'artifacts/AS-0050'
                    strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0050'
            $result.Errors | Should -Match 'applies_to'
        }

        It 'rejects a missing strength, naming the artifact' {
            $path = New-TestIndex -Name 'nostrength' -Artifacts @(
                @{
                    id = 'AS-0051'; version = '1.0.0'; source_path = 'artifacts/AS-0051'
                    applies_to = @{}; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0051'
            $result.Errors | Should -Match 'strength'
        }

        It 'rejects a strength that is neither always nor on-demand' {
            $path = New-TestIndex -Name 'badstrength' -Artifacts @(
                @{
                    id = 'AS-0052'; version = '1.0.0'; source_path = 'artifacts/AS-0052'
                    applies_to = @{}; strength = 'sometimes'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0052'
            $result.Errors | Should -Match 'sometimes'
        }

        It 'rejects an on-demand artifact with no topics, naming the artifact' {
            # No profile can ever select it, so it is dead catalog content rather
            # than an artifact that merely happens not to match today.
            $path = New-TestIndex -Name 'ondemandnotopics' -Artifacts @(
                @{
                    id = 'AS-0053'; version = '1.0.0'; source_path = 'artifacts/AS-0053'
                    applies_to = @{ languages = @('typescript') }
                    strength = 'on-demand'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0053'
            $result.Errors | Should -Match 'on-demand'
        }

        It 'rejects an on-demand artifact whose topics key is absent entirely' {
            $path = New-TestIndex -Name 'ondemandnotopicskey' -Artifacts @(
                @{
                    id = 'AS-0054'; version = '1.0.0'; source_path = 'artifacts/AS-0054'
                    applies_to = @{}; strength = 'on-demand'
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0054'
        }

        It 'rejects applies_to written as a scalar rather than an object' {
            # A scalar has no properties to walk, so a validator that only looped
            # would pass it silently - and the installer would then treat the
            # artifact as applying everywhere.
            $path = New-RawIndex -Name 'scalarappliesto' -Json @'
{
  "schema_version": "1",
  "toolset_ref": "refs/tags/v0.1.0",
  "vocabulary": { "languages": ["typescript"], "frameworks": [], "layout": [], "agents": [], "topics": [] },
  "artifacts": [
    { "id": "AS-0055", "version": "1.0.0", "source_path": "artifacts/AS-0055", "applies_to": "typescript", "strength": "always", "topics": [] }
  ]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0055'
            $result.Errors | Should -Match 'applies_to'
        }
    }

    Context 'the fixture escape hatch' {
        It 'exempts a legitimate AS-SPIKE-* fixture' {
            # Transport test data, not catalog content: it carries no applies_to
            # or strength at all and must still pass.
            $path = New-TestIndex -Name 'goodfixture' -Artifacts @(
                @{
                    id = 'AS-SPIKE-042'; version = '0.0.1'
                    source_path = 'artifacts/AS-SPIKE-042'; fixture = $true
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeTrue
            $result.ArtifactCount | Should -Be 1
        }

        It 'rejects a non-AS-SPIKE id claiming fixture: true, naming the id' {
            # The flag suppresses every other check, so a typo'd fixture:true on a
            # real artifact would hide it from every install with no error at all.
            $path = New-TestIndex -Name 'badfixture' -Artifacts @(
                @{
                    id = 'AS-0100'; version = '1.0.0'
                    source_path = 'artifacts/AS-0100'; fixture = $true
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0100'
            $result.Errors | Should -Match 'fixture'
        }

        It 'does not treat the string "false" as a fixture flag' {
            # The string 'false' is truthy in PowerShell. A truthiness test here
            # would exempt this artifact and hide it from every install; the flag
            # must be compared with -eq $true. The artifact below is otherwise
            # invalid - on-demand with no topics - so being validated normally is
            # observable as an error, and being exempted is observable as a pass.
            $path = New-RawIndex -Name 'stringfalsefixture' -Json @'
{
  "schema_version": "1",
  "toolset_ref": "refs/tags/v0.1.0",
  "vocabulary": { "languages": ["typescript"], "frameworks": [], "layout": [], "agents": [], "topics": ["testing"] },
  "artifacts": [
    { "id": "AS-SPIKE-077", "version": "1.0.0", "source_path": "artifacts/AS-SPIKE-077", "fixture": "false", "applies_to": {}, "strength": "on-demand", "topics": [] }
  ]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-SPIKE-077'
        }

        It 'treats the string "true" as a fixture flag, matching the installer' {
            # Documenting a known divergence from JSON's own types rather than
            # asserting a preference. PowerShell coerces the string 'true' to
            # $true, so "fixture": "true" satisfies -eq $true and exempts the
            # artifact - here and in the installer alike, since both express the
            # same test.
            #
            # This is pinned rather than tightened deliberately. The rule that
            # matters is that the two sides agree: a validator stricter than the
            # installer fails an artifact in CI that would have installed
            # perfectly well. The asymmetric case is the dangerous one and is
            # covered above - 'false' must never exempt, because that hides a
            # real artifact from every install. Exempting on 'true' only affects
            # artifacts already claiming to be fixtures, and the AS-SPIKE-*
            # id restriction still bounds who may claim it.
            $path = New-RawIndex -Name 'stringtruefixture' -Json @'
{
  "schema_version": "1",
  "toolset_ref": "refs/tags/v0.1.0",
  "vocabulary": { "languages": ["typescript"], "frameworks": [], "layout": [], "agents": [], "topics": ["testing"] },
  "artifacts": [
    { "id": "AS-SPIKE-078", "version": "1.0.0", "source_path": "artifacts/AS-SPIKE-078", "fixture": "true" }
  ]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeTrue
        }

        It 'still bounds who may claim a string "true" fixture flag' {
            # The coercion above must not become a bypass: a non-AS-SPIKE id
            # claiming "fixture": "true" is still rejected, so the flag cannot
            # hide a real artifact however it is spelled.
            $path = New-RawIndex -Name 'stringtruenonspike' -Json @'
{
  "schema_version": "1",
  "toolset_ref": "refs/tags/v0.1.0",
  "vocabulary": { "languages": ["typescript"], "frameworks": [], "layout": [], "agents": [], "topics": ["testing"] },
  "artifacts": [
    { "id": "AS-0079", "version": "1.0.0", "source_path": "artifacts/AS-0079", "fixture": "true" }
  ]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0079'
        }
    }

    Context 'index-level structure' {
        It 'rejects ids colliding case-insensitively, naming both' {
            # AS-0001 and as-0001 are the same directory on Windows and default
            # macOS: the clone succeeds and one artifact quietly overwrites the
            # other.
            $path = New-TestIndex -Name 'idcollision' -Artifacts @(
                @{
                    id = 'AS-0001'; version = '1.0.0'; source_path = 'artifacts/AS-0001'
                    applies_to = @{}; strength = 'always'; topics = @()
                },
                @{
                    id = 'as-0001'; version = '1.0.0'; source_path = 'artifacts/as-0001'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse

            # Case-sensitive match, or 'as-0001' would be satisfied by the
            # 'AS-0001' already in the message and the test would pass without
            # the second id ever being quoted.
            $report = @($result.Errors) -join "`n"
            $report | Should -MatchExactly 'AS-0001'
            $report | Should -MatchExactly 'as-0001'
        }

        It 'rejects exactly duplicated ids' {
            $path = New-TestIndex -Name 'idduplicate' -Artifacts @(
                @{
                    id = 'AS-0002'; version = '1.0.0'; source_path = 'artifacts/AS-0002'
                    applies_to = @{}; strength = 'always'; topics = @()
                },
                @{
                    id = 'AS-0002'; version = '2.0.0'; source_path = 'artifacts/AS-0002'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'AS-0002'
        }

        It 'rejects an artifact with no id, naming its position' {
            # There is no id to name, so the position is the only handle the
            # author has. An error naming nothing would be unactionable.
            $path = New-TestIndex -Name 'noid' -Artifacts @(
                @{
                    version = '1.0.0'; source_path = 'artifacts/AS-0003'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse

            # Asserts the index-level id sweep specifically, not merely that some
            # message mentions position 0. The per-artifact checks label an
            # id-less artifact '<artifact at index 0>', so a looser assertion
            # passes on that fallback even when the id sweep is gone entirely.
            $report = @($result.Errors) -join "`n"
            $report | Should -Match 'artifact with no id \(at index 0\)'
        }

        It 'rejects a bare string in the artifacts array' {
            $path = New-RawIndex -Name 'barestring' -Json @'
{
  "schema_version": "1",
  "toolset_ref": "refs/tags/v0.1.0",
  "vocabulary": { "languages": [], "frameworks": [], "layout": [], "agents": [], "topics": [] },
  "artifacts": ["AS-0004"]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse

            $report = @($result.Errors) -join "`n"
            $report | Should -Match 'artifact with no id \(at index 0\)'
            $report | Should -Match 'is not an object'
        }

        It 'rejects an index with no artifacts key at all' {
            # Distinct from an empty list: this is a malformed file, not a catalog
            # that legitimately has nothing to offer yet.
            $path = New-TestIndex -Name 'noartifactskey' -OmitArtifacts

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'artifacts'
        }

        It 'rejects an index with no vocabulary block' {
            $path = New-TestIndex -Name 'novocabulary' -OmitVocabulary -Artifacts @(
                @{
                    id = 'AS-0005'; version = '1.0.0'; source_path = 'artifacts/AS-0005'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'vocabulary'
        }

        It 'rejects a schema_version this contract does not cover' {
            $path = New-TestIndex -Name 'futureschema' -SchemaVersion '3'

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            $result.Errors | Should -Match 'schema_version'
        }
    }

    Context 'the Windows path rules over a checkout' {
        # Paths are handed in as data rather than created on disk. 'CON.md' and
        # 'trailing.' cannot exist on Windows at all, so a fixture tree could
        # only be built on Linux - for rules whose whole subject is Windows.
        It 'rejects a Windows reserved device name, naming the artifact, the path and the rule' {
            $path = New-TestIndex -Name 'pathreserved' -Artifacts @(
                @{
                    id = 'AS-0001'; version = '1.0.0'; source_path = 'artifacts/AS-0001'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path -PathList @('artifacts/AS-0001/CON.md')

            $result.IsValid | Should -BeFalse

            # All three, because an error that says only "invalid path" repeats
            # the problem instead of fixing it: the author needs the artifact,
            # the exact path, and which rule it broke.
            $report = @($result.Errors) -join "`n"
            $report | Should -MatchExactly 'AS-0001'
            $report | Should -Match 'artifacts/AS-0001/CON\.md'
            $report | Should -Match 'reserved device name'
        }

        It 'rejects a reserved name in a directory component too' {
            # 'artifacts/CON/skill.md' fails the checkout on the directory. Git
            # reports neither case more precisely than 'invalid path', so the
            # component has to be named.
            $path = New-TestIndex -Name 'pathreserveddir'

            $result = & $validator -IndexPath $path -PathList @('artifacts/CON/skill.md')

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "component 'CON'"
        }

        It 'rejects a trailing <Rule>' -ForEach @(
            @{ Rule = 'dot'; Path = 'artifacts/AS-0001/trailing.' }
            @{ Rule = 'space'; Path = 'artifacts/AS-0001/trailing ' }
        ) {
            $indexPath = New-TestIndex -Name "pathtrailing-$Rule"

            $result = & $validator -IndexPath $indexPath -PathList @($Path)

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'dot or a space'
        }

        It 'rejects a path over the 240-character maximum' {
            $indexPath = New-TestIndex -Name 'pathlong'
            $prefix = 'artifacts/AS-0001/'
            # Exactly 241: one over the limit is the boundary worth testing, and
            # a comfortably-too-long path would pass a rule with an off-by-one.
            $tooLong = $prefix + ('a' * (241 - $prefix.Length))
            $tooLong.Length | Should -Be 241

            $result = & $validator -IndexPath $indexPath -PathList @($tooLong)

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match '240-character maximum'
        }

        It 'accepts a path of exactly 240 characters' {
            # The limit is conservative already; making it off-by-one stricter
            # would fail a path the spike measured as working.
            $indexPath = New-TestIndex -Name 'pathexact'
            $prefix = 'artifacts/AS-0001/'
            $exact = $prefix + ('a' * (240 - $prefix.Length))
            $exact.Length | Should -Be 240

            (& $validator -IndexPath $indexPath -PathList @($exact)).IsValid | Should -BeTrue
        }

        It 'rejects two paths that collide case-insensitively, naming both' {
            # The dangerous one: the clone succeeds and one file silently
            # disappears from the worktree, so nothing fails until a Windows
            # user installs an artifact with a file missing.
            $indexPath = New-TestIndex -Name 'pathcollision' -Artifacts @(
                @{
                    id = 'AS-0001'; version = '1.0.0'; source_path = 'artifacts/AS-0001'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $indexPath -PathList @(
                'artifacts/AS-0001/Case.md'
                'artifacts/AS-0001/case.md'
            )

            $result.IsValid | Should -BeFalse

            # Case-sensitive, or 'case.md' would be satisfied by the 'Case.md'
            # already in the message and the test would pass with only one of
            # the two paths ever quoted.
            $report = @($result.Errors) -join "`n"
            $report | Should -MatchExactly 'Case\.md'
            $report | Should -MatchExactly 'case\.md'
        }

        It 'accepts <_>, which only looks reserved' -ForEach @(
            'artifacts/AS-0001/CONTRIBUTING.md'
            'artifacts/AS-0001/NULL.md'
            'artifacts/AS-0001/AUX-CHECKS.md'
            'artifacts/AS-0001/COM10.md'
        ) {
            # The rule matches the component up to the first dot, so a name that
            # merely starts with a device name is an ordinary file. False
            # positives here are how a path check stops being trusted.
            $indexPath = New-TestIndex -Name ('pathok-' + ($_ -replace '[^A-Za-z0-9]', ''))

            (& $validator -IndexPath $indexPath -PathList @($_)).IsValid | Should -BeTrue
        }

        It 'names an artifact directory the index does not declare' {
            # A file under artifacts/ that belongs to no declared artifact still
            # breaks the checkout for everyone. Naming the directory is the only
            # handle its author has.
            $indexPath = New-TestIndex -Name 'pathorphan'

            $result = & $validator -IndexPath $indexPath -PathList @('artifacts/AS-9999/CON.md')

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "Artifact directory 'AS-9999'"
        }

        It 'checks no paths at all unless asked' {
            # The scan is opt-in, and PathCount is how a caller tells "found
            # nothing" from "never ran" - including this test.
            $indexPath = New-TestIndex -Name 'pathopt-in'

            $result = & $validator -IndexPath $indexPath

            $result.IsValid | Should -BeTrue
            $result.PathCount | Should -Be 0
        }

        It 'refuses a catalog root that holds no files' {
            # The scan was asked for and ran no rules. Reported as a broken
            # invocation, which is what keeps 'PathCount: 0' meaning one thing -
            # nobody asked for the scan - rather than two.
            $indexPath = New-TestIndex -Name 'pathemptyroot'
            $emptyRoot = Join-Path $TestDrive 'empty-checkout'
            [void](New-Item -ItemType Directory -Path $emptyRoot -Force)

            { & $validator -IndexPath $indexPath -CatalogRoot $emptyRoot } |
                Should -Throw -ExpectedMessage '*holds no files to check*'
        }

        It 'refuses a catalog root that is a file, and says so' {
            # 'not found' about a path the caller can see would send them looking
            # for a typo that is not there.
            $indexPath = New-TestIndex -Name 'pathfileroot'

            { & $validator -IndexPath $indexPath -CatalogRoot $indexPath } |
                Should -Throw -ExpectedMessage '*is not a directory*'
        }

        It 'ignores blank entries in -PathList rather than failing to bind' {
            # `git ls-files` output, which the parameter's own comment advertises,
            # arrives with a trailing empty element. PathCount counts what was
            # checked, so the blanks must not show up in it either.
            $indexPath = New-TestIndex -Name 'pathblanks'

            $result = & $validator -IndexPath $indexPath -PathList @(
                'artifacts/AS-0001/SKILL.md'
                ''
                '   '
            )

            $result.IsValid | Should -BeTrue
            $result.PathCount | Should -Be 1
        }

        It 'rejects a name that is a device with a trailing space' {
            # Windows ignores trailing spaces in the name part, so 'CON .md'
            # opens the console device exactly as 'CON.md' does - and Git's own
            # path check lets it through, so nothing downstream would catch it.
            $indexPath = New-TestIndex -Name 'pathdevicespace'

            $result = & $validator -IndexPath $indexPath -PathList @('artifacts/AS-0001/CON .md')

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'reserved device name'
        }

        It 'rejects two directories that differ only in case, once' {
            # Different leaf names, so the paths themselves never collide - but
            # on Windows the two directories are one, and a sparse checkout of
            # one spelling pulls the other's files.
            $indexPath = New-TestIndex -Name 'pathdircollision'

            $result = & $validator -IndexPath $indexPath -PathList @(
                'artifacts/AS-0001/SKILL.md'
                'artifacts/AS-0001/metadata.json'
                'artifacts/as-0001/notes.md'
            )

            $result.IsValid | Should -BeFalse

            $directoryErrors = @($result.Errors | Where-Object { $_ -match 'differ only in case' })
            # One fault, one message: three files under the two spellings must not
            # produce three copies of the same complaint.
            $directoryErrors.Count | Should -Be 1
            $directoryErrors[0] | Should -MatchExactly 'AS-0001'
            $directoryErrors[0] | Should -MatchExactly 'as-0001'
        }

        It 'checks a fixture artifact source_path like any other' {
            # 'fixture: true' exempts an artifact from matching validation, which
            # is metadata a fixture is not required to carry. It cannot exempt one
            # from the path rules: a reserved name fails the checkout for every
            # consumer, whoever owns the artifact.
            $indexPath = New-TestIndex -Name 'pathfixture' -Artifacts @(
                @{
                    id = 'AS-SPIKE-001'; version = '1.0.0'; source_path = 'artifacts/CON'
                    fixture = $true
                }
            )

            $result = & $validator -IndexPath $indexPath

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'reserved device name'
        }

        It 'refuses -CatalogRoot and -PathList together' {
            # Two answers to "which paths". Letting one win silently would leave
            # the caller believing a checkout was walked when it was not.
            $indexPath = New-TestIndex -Name 'pathbothinputs'
            $treeRoot = Join-Path $TestDrive 'both-inputs'
            [void](New-Item -ItemType Directory -Path $treeRoot -Force)
            Set-Content -LiteralPath (Join-Path $treeRoot 'index.json') -Value '{}'

            { & $validator -IndexPath $indexPath -CatalogRoot $treeRoot -PathList @('a/b.md') } |
                Should -Throw -ExpectedMessage '*Parameter set cannot be resolved*'
        }

        It 'walks a checkout given -CatalogRoot, and leaves .git out of it' {
            $indexPath = New-TestIndex -Name 'pathwalk'
            $treeRoot = Join-Path $TestDrive 'checkout'
            # The nested .git stands in for a submodule: the prune has to happen
            # at every depth, not only at the root.
            foreach ($relative in @(
                    'artifacts/AS-0001/SKILL.md'
                    'index.json'
                    '.git/config'
                    'artifacts/AS-0001/vendored/.git/config')) {
                $filePath = Join-Path $treeRoot $relative
                [void](New-Item -ItemType Directory -Path (Split-Path -Parent $filePath) -Force)
                Set-Content -LiteralPath $filePath -Value 'fixture'
            }

            $result = & $validator -IndexPath $indexPath -CatalogRoot $treeRoot

            $result.IsValid | Should -BeTrue

            # Two, not four: neither .git is the catalog's to fix, and neither
            # holds anything a consumer checks out.
            $result.PathCount | Should -Be 2
        }
    }

    Context 'the path rules over a declared source_path' {
        # index.json is the other place a catalog names a path, and the only one
        # where an absolute path or a backslash can appear at all - a path walked
        # out of a checkout is relative and '/'-separated by construction.
        It 'rejects <Case>' -ForEach @(
            @{ Case = 'a backslash separator'; SourcePath = 'artifacts\AS-0001'; Expected = "uses '\\' separators" }
            @{ Case = 'an absolute path'; SourcePath = '/srv/artifacts/AS-0001'; Expected = 'is absolute' }
            @{ Case = 'a parent segment'; SourcePath = '../outside/AS-0001'; Expected = "'\.' or '\.\.' segment" }
            @{ Case = 'a reserved device name'; SourcePath = 'artifacts/CON'; Expected = 'reserved device name' }
        ) {
            $indexPath = New-TestIndex -Name ('sourcepath-' + ($Case -replace '[^A-Za-z0-9]', '')) -Artifacts @(
                @{
                    id = 'AS-0001'; version = '1.0.0'; source_path = $SourcePath
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $indexPath

            $result.IsValid | Should -BeFalse

            $report = @($result.Errors) -join "`n"
            $report | Should -Match 'AS-0001'
            $report | Should -Match $Expected
        }

        It 'reports a parent segment once, and not as a trailing dot' {
            # '..' is a dot segment, not a name that happens to end in a dot.
            # Two errors for one fault, one of them naming the wrong rule, is
            # how an author learns to skim past the output.
            $indexPath = New-TestIndex -Name 'sourcepathdotsonce' -Artifacts @(
                @{
                    id = 'AS-0001'; version = '1.0.0'; source_path = '../outside/AS-0001'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $indexPath

            @($result.Errors).Count | Should -Be 1
            @($result.Errors)[0] | Should -Not -Match 'dot or a space'
        }
    }

    Context 'reporting every fault at once' {
        It 'reports every error rather than stopping at the first' {
            # Unlike the installer, which throws on the first problem because it
            # must not proceed, CI has no reason to stop. An author fixing one
            # typo per push is a bad enough experience that they stop trusting
            # the check.
            $path = New-TestIndex -Name 'twofaults' -Artifacts @(
                @{
                    id = 'AS-0060'; version = '1.0.0'; source_path = 'artifacts/AS-0060'
                    applies_to = @{ languages = @('cobol') }
                    strength = 'always'; topics = @()
                },
                @{
                    id = 'AS-0061'; version = '1.0.0'; source_path = 'artifacts/AS-0061'
                    applies_to = @{ languages = @('typescript') }
                    strength = 'on-demand'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors).Count | Should -BeGreaterOrEqual 2

            # Joined rather than piped: piping an array to Should -Match asserts
            # that *every* element matches, which is not the claim here. Each id
            # must appear somewhere in the report, not in every line of it.
            $report = @($result.Errors) -join "`n"
            $report | Should -Match 'AS-0060'
            $report | Should -Match 'AS-0061'
        }

        It 'reports every fault within a single artifact' {
            # One artifact, two independent problems. Stopping at the first would
            # hide the second behind another CI round-trip.
            $path = New-TestIndex -Name 'twofaultsoneartifact' -Artifacts @(
                @{
                    id = 'AS-0062'; version = '1.0.0'; source_path = 'artifacts/AS-0062'
                    applies_to = @{ languages = @('cobol') }
                    strength = 'on-demand'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors).Count | Should -BeGreaterOrEqual 2
        }

        It 'names an artifact in every error it reports' {
            # A message naming nothing is unactionable in CI, where the author
            # cannot poke at the object. Every error must carry either an id or a
            # position.
            $path = New-TestIndex -Name 'allnamed' -Artifacts @(
                @{
                    id = 'AS-0063'; version = '1.0.0'; source_path = 'artifacts/AS-0063'
                    applies_to = @{ languages = @('cobol') }
                    strength = 'sometimes'
                },
                @{
                    version = '1.0.0'; source_path = 'artifacts/unnamed'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            foreach ($message in @($result.Errors)) {
                $message | Should -Match '(AS-[A-Za-z0-9-]+|index \d+)'
            }
        }
    }

    Context 'a broken invocation rather than broken catalog content' {
        It 'throws naming the path when the index file is missing' {
            $missing = Join-Path $TestDrive 'nosuchfile.json'

            { & $validator -IndexPath $missing } | Should -Throw "*nosuchfile.json*"
        }

        It 'throws naming the path when the index is not valid JSON' {
            # ConvertFrom-Json quotes the offending token but never the file, and
            # a catalog can hold many index files across many refs.
            $path = New-RawIndex -Name 'malformed' -Json '{ "schema_version": "1", '

            { & $validator -IndexPath $path } | Should -Throw "*malformed.json*"
        }
    }

    Context 'the catalog in this repository' {
        It 'validates the real index.json' {
            # The check that makes the other tests worth anything: the rules above
            # are only the contract if the shipped catalog actually satisfies them.
            $result = & $validator -IndexPath (Join-Path $repoRoot 'index.json')

            $result.Errors | Should -Be @()
            $result.IsValid | Should -BeTrue

            # Counted from the file rather than pinned to a literal: the catalog
            # grows as artifacts are published, and a hardcoded total turns every
            # such addition into an unrelated test failure. What is worth asserting
            # is that the validator saw every entry, not how many there are.
            $indexed = @((Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'index.json') |
                ConvertFrom-Json).artifacts).Count
            $result.ArtifactCount | Should -Be $indexed
        }

        It 'validates the real catalog paths against the path rules' {
            # The rules above are a contract only if the catalog that ships
            # satisfies them.
            #
            # Driven from `git ls-files` rather than -CatalogRoot: the walk
            # deliberately includes untracked files, so on a developer's machine
            # a scratch file that happens to collide case-insensitively with a
            # tracked one would fail this test for a reason no reviewer could
            # guess. What ships is what is tracked. The walk itself is covered by
            # the fixture-tree case above.
            $tracked = @(& git -C $repoRoot ls-files)
            if ($LASTEXITCODE -ne 0 -or $tracked.Count -eq 0) {
                Set-ItResult -Skipped -Because 'git could not list the tracked files here'
                return
            }

            $result = & $validator -IndexPath (Join-Path $repoRoot 'index.json') -PathList $tracked

            $result.Errors | Should -Be @()
            $result.IsValid | Should -BeTrue
            $result.PathCount | Should -Be $tracked.Count
        }
    }

    Context 'artifact naming' {
        # The id, the directory and the SKILL.md name are one name. The catalog
        # rename for v1.0.0 changed all three by hand; these rules are what keep
        # the next rename from leaving one of them behind.

        BeforeAll {
            function New-NamedArtifact {
                param([string] $Id, [string] $SourcePath = "artifacts/$Id")
                @{
                    id = $Id; version = '1.0.0'; source_path = $SourcePath
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            }

            function New-SkillTree {
                # A checkout holding one SKILL.md with the given text, for the
                # -CatalogRoot runs below.
                param([string] $Name, [string] $Id, [string] $SkillText)
                $root = Join-Path $TestDrive $Name
                $skillPath = Join-Path $root "artifacts/$Id/SKILL.md"
                [void](New-Item -ItemType Directory -Path (Split-Path -Parent $skillPath) -Force)
                Set-Content -LiteralPath $skillPath -Value $SkillText -Encoding utf8NoBOM
                return $root
            }
        }

        It 'rejects a source_path whose directory is not named for the id' {
            $indexPath = New-TestIndex -Name 'dirname' -Artifacts @(
                (New-NamedArtifact -Id 'AS-0001' -SourcePath 'artifacts/AS-OLD-NAME')
            )

            $result = & $validator -IndexPath $indexPath

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "source_path must be 'artifacts/AS-0001'"
        }

        It 'rejects a directory that matches the id only case-insensitively' {
            # Fine on Windows, a different directory on Linux CI and for every
            # consumer cloning there.
            $indexPath = New-TestIndex -Name 'dircase' -Artifacts @(
                (New-NamedArtifact -Id 'AS-0001' -SourcePath 'artifacts/as-0001')
            )

            $result = & $validator -IndexPath $indexPath

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "source_path must be 'artifacts/AS-0001'"
        }

        It 'exempts the AS-SPIKE transport fixtures from the directory rule' {
            $indexPath = New-TestIndex -Name 'dirspike' -Artifacts @(
                @{ id = 'AS-SPIKE-001'; version = '1.0.0'; source_path = 'artifacts/spike-one'; fixture = $true }
            )

            $result = & $validator -IndexPath $indexPath

            $result.Errors | Should -Be @()
        }

        It 'accepts a SKILL.md whose name is the id in lower case' {
            $indexPath = New-TestIndex -Name 'skillname-ok' -Artifacts @((New-NamedArtifact -Id 'AS-0001'))
            $root = New-SkillTree -Name 'skillname-ok' -Id 'AS-0001' -SkillText "---`nname: as-0001`ndescription: x`n---`n"

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.Errors | Should -Be @()
        }

        It 'rejects a SKILL.md name left over from an old id' {
            $indexPath = New-TestIndex -Name 'skillname-stale' -Artifacts @((New-NamedArtifact -Id 'AS-0001'))
            $root = New-SkillTree -Name 'skillname-stale' -Id 'AS-0001' -SkillText "---`nname: as-old-name`ndescription: x`n---`n"

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "SKILL.md name 'as-old-name'.*'as-0001'"
        }

        It 'rejects a SKILL.md with no name in its frontmatter' {
            $indexPath = New-TestIndex -Name 'skillname-missing' -Artifacts @((New-NamedArtifact -Id 'AS-0001'))
            $root = New-SkillTree -Name 'skillname-missing' -Id 'AS-0001' -SkillText "---`ndescription: x`n---`nname: as-0001`n"

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "no 'name' in its frontmatter"
        }
    }

    Context 'requires' {
        # Optional, and shown on the catalog map rather than matched by the
        # installer. Absent means "nothing beyond the agent", so the rules are
        # about a declared requires being readable, and about an artifact that
        # ships code not leaving it out.

        BeforeAll {
            function New-RequiresArtifact {
                param([string] $Id = 'AS-0001', $Requires)
                $artifact = @{
                    id = $Id; version = '1.0.0'; source_path = "artifacts/$Id"
                    applies_to = @{}; strength = 'always'; topics = @()
                }
                if ($PSBoundParameters.ContainsKey('Requires')) { $artifact['requires'] = $Requires }
                $artifact
            }

            function New-ArtifactTree {
                # A checkout holding a valid SKILL.md plus the given extra files.
                param([string] $Name, [string] $Id = 'AS-0001', [string[]] $Files = @())
                $root = Join-Path $TestDrive $Name
                $dir = Join-Path $root "artifacts/$Id"
                [void](New-Item -ItemType Directory -Path $dir -Force)
                Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Value "---`nname: $($Id.ToLowerInvariant())`ndescription: x`n---`n" -Encoding utf8NoBOM
                foreach ($file in $Files) {
                    $path = Join-Path $dir $file
                    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force)
                    Set-Content -LiteralPath $path -Value 'x' -Encoding utf8NoBOM
                }
                return $root
            }
        }

        It 'accepts tools and access as lists of strings' {
            $path = New-TestIndex -Name 'req-ok' -Artifacts @(
                (New-RequiresArtifact -Requires @{ tools = @('Python 3.11'); access = @('A read role') })
            )

            $result = & $validator -IndexPath $path

            $result.Errors | Should -Be @()
        }

        It 'rejects a scalar requires' {
            $path = New-RawIndex -Name 'req-scalar' -Json @'
{
  "schema_version": "1",
  "vocabulary": { "languages": ["python"], "topics": [] },
  "artifacts": [
    { "id": "AS-0001", "version": "1.0.0", "source_path": "artifacts/AS-0001",
      "applies_to": {}, "strength": "always", "topics": [], "requires": "python" }
  ]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 declares requires as a scalar'
        }

        It 'rejects an empty requires object, which should be omitted instead' {
            $path = New-TestIndex -Name 'req-empty' -Artifacts @((New-RequiresArtifact -Requires @{}))

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 declares an empty requires object'
        }

        It 'rejects an unknown kind, naming the known ones' {
            $path = New-TestIndex -Name 'req-kind' -Artifacts @(
                (New-RequiresArtifact -Requires @{ runtime = @('Python 3.11') })
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "unknown requires kind 'runtime'.*tools, access"
        }

        It 'rejects an empty list and a list holding a blank string' {
            $path = New-TestIndex -Name 'req-blank' -Artifacts @(
                (New-RequiresArtifact -Id 'AS-0001' -Requires @{ tools = @() }),
                (New-RequiresArtifact -Id 'AS-0002' -Requires @{ access = @('A read role', ' ') })
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 requires.tools must be a non-empty list'
            @($result.Errors) -join "`n" | Should -Match 'AS-0002 requires.access must be a non-empty list'
        }

        It 'rejects an artifact that ships scripts but declares no requires' {
            $indexPath = New-TestIndex -Name 'req-scripts' -Artifacts @((New-RequiresArtifact))
            $root = New-ArtifactTree -Name 'req-scripts' -Files @('scripts/run.py')

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 ships scripts or a requirements.txt but declares no requires'
        }

        It 'rejects an artifact that ships a requirements.txt but declares no requires' {
            $indexPath = New-TestIndex -Name 'req-pip' -Artifacts @((New-RequiresArtifact))
            $root = New-ArtifactTree -Name 'req-pip' -Files @('requirements.txt')

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 ships scripts or a requirements.txt'
        }

        It 'accepts shipped scripts once requires is declared' {
            $indexPath = New-TestIndex -Name 'req-scripts-ok' -Artifacts @(
                (New-RequiresArtifact -Requires @{ tools = @('Python 3.11') })
            )
            $root = New-ArtifactTree -Name 'req-scripts-ok' -Files @('scripts/run.py', 'requirements.txt')

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.Errors | Should -Be @()
        }
    }

    Context 'metadata.json agreement' {
        # The index decides what installs; metadata.json ships inside every
        # installed copy and is what a reader of the directory believes. Read
        # from the checkout, so these run with -CatalogRoot.

        BeforeAll {
            $metaVocabulary = @{
                languages  = @('python')
                frameworks = @('dbt')
                layout     = @('single')
                agents     = @('claude-code')
                topics     = @('testing', 'refactoring')
            }

            function New-MetaArtifact {
                # A schema 2 entry carrying every field metadata.json repeats.
                param([string] $Id = 'AS-0001')
                [ordered]@{
                    id = $Id; version = '1.0.0'; source_path = "artifacts/$Id"
                    applies_to = [ordered]@{ languages = @('python') }
                    strength = 'on-demand'; topics = @('testing'); scope = 'project'
                    presentation = [ordered]@{
                        name = 'Example'; summary = 'Does one thing.'
                        benefits = @('First', 'Second')
                    }
                }
            }

            function New-MetaTree {
                <#
                    A checkout holding one artifact with a SKILL.md and, unless
                    -NoMetadata, a metadata.json written from $Metadata or from
                    the literal $MetadataText.
                #>
                param(
                    [string] $Name,
                    [string] $Id = 'AS-0001',
                    $Metadata,
                    [string] $MetadataText,
                    [switch] $NoMetadata
                )
                $root = Join-Path $TestDrive $Name
                $dir = Join-Path $root "artifacts/$Id"
                [void](New-Item -ItemType Directory -Path $dir -Force)
                Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Value "---`nname: $($Id.ToLowerInvariant())`ndescription: x`n---`n" -Encoding utf8NoBOM
                $metadataPath = Join-Path $dir 'metadata.json'
                if ($PSBoundParameters.ContainsKey('MetadataText')) {
                    Set-Content -LiteralPath $metadataPath -Value $MetadataText -Encoding utf8NoBOM
                } elseif (-not $NoMetadata) {
                    $Metadata | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metadataPath -Encoding utf8NoBOM
                }
                return $root
            }
        }

        It 'accepts a metadata.json that matches its index entry' {
            $indexPath = New-TestIndex -Name 'meta-ok' -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            $root = New-MetaTree -Name 'meta-ok' -Metadata (New-MetaArtifact)

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.Errors | Should -Be @()
        }

        It 'compares by meaning, not by key order or layout' {
            $indexPath = New-TestIndex -Name 'meta-order' -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            $root = New-MetaTree -Name 'meta-order' -MetadataText @'
{"presentation": {"benefits": ["First", "Second"], "summary": "Does one thing.", "name": "Example"},
 "scope": "project", "topics": ["testing"], "strength": "on-demand",
 "applies_to": {"languages": ["python"]},
 "source_path": "artifacts/AS-0001", "version": "1.0.0", "id": "AS-0001"}
'@

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.Errors | Should -Be @()
        }

        It 'skips an artifact with no metadata.json' {
            $indexPath = New-TestIndex -Name 'meta-none' -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            $root = New-MetaTree -Name 'meta-none' -NoMetadata

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.Errors | Should -Be @()
        }

        It 'rejects metadata.json whose <Field> differs from the index' -TestCases @(
            @{ Field = 'applies_to'; Value = [ordered]@{ languages = @('python', 'go') }; Expected = 'has applies_to.languages \["python","go"\], but the index says \["python"\]' }
            @{ Field = 'strength'; Value = 'always'; Expected = 'has strength "always", but the index says "on-demand"' }
            @{ Field = 'topics'; Value = @('refactoring'); Expected = 'has topics \["refactoring"\], but the index says \["testing"\]' }
            @{ Field = 'scope'; Value = 'user'; Expected = 'has scope "user", but the index says "project"' }
            @{ Field = 'presentation'; Value = [ordered]@{ name = 'Example'; summary = 'Does another thing.'; benefits = @('First', 'Second') }; Expected = 'has presentation.summary "Does another thing.", but the index says "Does one thing."' }
            @{ Field = 'version'; Value = '1.0.1'; Expected = 'has version "1.0.1", but the index says "1.0.0"' }
        ) {
            param($Field, $Value, $Expected)

            $metadata = New-MetaArtifact
            $metadata[$Field] = $Value
            $indexPath = New-TestIndex -Name "meta-$Field" -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            $root = New-MetaTree -Name "meta-$Field" -Metadata $metadata

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors).Count | Should -Be 1
            @($result.Errors)[0] | Should -Match "^Artifact AS-0001 metadata\.json "
            @($result.Errors)[0] | Should -Match $Expected
        }

        It 'rejects a field the index declares and metadata.json leaves out' {
            $metadata = New-MetaArtifact
            $metadata.Remove('topics')
            $indexPath = New-TestIndex -Name 'meta-missing' -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            $root = New-MetaTree -Name 'meta-missing' -Metadata $metadata

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "metadata.json has no 'topics', which its index entry declares as \[`"testing`"\]"
        }

        It 'rejects a field metadata.json declares and the index does not' {
            $metadata = New-MetaArtifact
            $metadata['requires'] = @{ tools = @('Python 3.11') }
            $indexPath = New-TestIndex -Name 'meta-extra' -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            $root = New-MetaTree -Name 'meta-extra' -Metadata $metadata

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "metadata.json declares 'requires' as .*which its index entry does not"
        }

        It 'rejects a metadata.json that is not valid JSON' {
            $indexPath = New-TestIndex -Name 'meta-bad' -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            $root = New-MetaTree -Name 'meta-bad' -MetadataText '{ "id": '

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 has a metadata.json that is not valid JSON'
        }

        It 'does not read metadata.json without -CatalogRoot' {
            $indexPath = New-TestIndex -Name 'meta-index-only' -SchemaVersion '2' -Vocabulary $metaVocabulary -Artifacts @((New-MetaArtifact))
            [void](New-MetaTree -Name 'meta-index-only' -MetadataText '{ "id": ')

            $result = & $validator -IndexPath $indexPath

            $result.Errors | Should -Be @()
        }

        It 'agrees with every metadata.json in this repository' {
            $result = & $validator -IndexPath (Join-Path $repoRoot 'index.json') -CatalogRoot $repoRoot

            @($result.Errors | Where-Object { $_ -match 'metadata\.json' }) | Should -Be @()
        }
    }

    Context 'upstream artifacts' {
        # An upstream artifact is a third party's skill, unchanged and pinned to
        # a commit. These rules are the offline half: the pin is well formed, and
        # the two files the catalog adds agree with it. Whether the bytes are
        # the author's is sync-upstream.ps1 -Verify.

        BeforeAll {
            $upstreamRepo = 'https://github.com/example-owner/example-skills'
            $upstreamCommit = '0123456789abcdef0123456789abcdef01234567'

            function New-UpstreamArtifact {
                param(
                    [string] $Id = 'AS-0001',
                    [hashtable] $Upstream,
                    [hashtable] $Override = @{}
                )
                if (-not $PSBoundParameters.ContainsKey('Upstream')) {
                    $Upstream = [ordered]@{
                        repo = $upstreamRepo; commit = $upstreamCommit
                        path = 'skills/example'; license = 'MIT'; exclude = @('assets/')
                    }
                }
                $artifact = [ordered]@{
                    id = $Id; version = '1.0.0'; source_path = "artifacts/$Id"
                    upstream = $Upstream
                    applies_to = @{}; strength = 'always'; topics = @()
                }
                foreach ($key in $Override.Keys) { $artifact[$key] = $Override[$key] }
                $artifact
            }

            function New-UpstreamTree {
                <#
                    A checkout holding one upstream artifact as the sync script
                    leaves it: the author's SKILL.md under the author's name,
                    UPSTREAM.json, LICENSE, and a NOTICE naming the repository.
                    Each switch removes or changes one of them.
                #>
                param(
                    [string] $Name,
                    [string] $Id = 'AS-0001',
                    [string] $SkillName = 'example-skill',
                    $Provenance,
                    [string] $Notice = "Upstream:  https://github.com/example-owner/example-skills`n",
                    [switch] $NoLicense,
                    [switch] $NoProvenance,
                    [string] $ProvenanceText
                )
                $root = Join-Path $TestDrive $Name
                $dir = Join-Path $root "artifacts/$Id"
                [void](New-Item -ItemType Directory -Path $dir -Force)
                # The author's description carries no "Use when ..." sentence;
                # that rule does not apply to an upstream artifact either.
                Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Value "---`nname: $SkillName`ndescription: Researches a topic.`n---`n" -Encoding utf8NoBOM
                if (-not $NoLicense) {
                    Set-Content -LiteralPath (Join-Path $dir 'LICENSE') -Value 'MIT License' -Encoding utf8NoBOM
                }
                if (-not $PSBoundParameters.ContainsKey('Provenance')) {
                    $Provenance = [ordered]@{
                        repo = $upstreamRepo; commit = $upstreamCommit
                        path = 'skills/example'; license = 'MIT'; exclude = @('assets/')
                        synced_by = 'scripts/sync-upstream.ps1'
                    }
                }
                if ($PSBoundParameters.ContainsKey('ProvenanceText')) {
                    Set-Content -LiteralPath (Join-Path $dir 'UPSTREAM.json') -Value $ProvenanceText -Encoding utf8NoBOM
                } elseif (-not $NoProvenance) {
                    $Provenance | ConvertTo-Json -Depth 5 |
                        Set-Content -LiteralPath (Join-Path $dir 'UPSTREAM.json') -Encoding utf8NoBOM
                }
                Set-Content -LiteralPath (Join-Path $root 'NOTICE') -Value $Notice -Encoding utf8NoBOM
                return $root
            }
        }

        It 'accepts a well-formed upstream entry from the index alone' {
            $path = New-TestIndex -Name 'up-ok' -Artifacts @((New-UpstreamArtifact))

            $result = & $validator -IndexPath $path

            $result.Errors | Should -Be @()
        }

        It "accepts a synced upstream artifact under its author's skill name" {
            $indexPath = New-TestIndex -Name 'up-tree-ok' -Artifacts @((New-UpstreamArtifact))
            $root = New-UpstreamTree -Name 'up-tree-ok'

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.Errors | Should -Be @()
        }

        It 'rejects upstream as a scalar' {
            $path = New-RawIndex -Name 'up-scalar' -Json @'
{
  "schema_version": "1",
  "vocabulary": { "languages": ["python"], "topics": [] },
  "artifacts": [
    { "id": "AS-0001", "version": "1.0.0", "source_path": "artifacts/AS-0001",
      "applies_to": {}, "strength": "always", "topics": [],
      "upstream": "https://github.com/example-owner/example-skills" }
  ]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 declares upstream as a scalar'
        }

        It 'rejects a missing required field and an unknown one' {
            $path = New-TestIndex -Name 'up-fields' -Artifacts @(
                (New-UpstreamArtifact -Upstream ([ordered]@{
                        repo = $upstreamRepo; commit = $upstreamCommit; path = 'skills/example'; ref = 'main' }))
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "upstream is missing required field 'license'"
            @($result.Errors) -join "`n" | Should -Match "unknown upstream field 'ref'"
        }

        It 'rejects repo <Repo>' -TestCases @(
            @{ Repo = 'https://github.com/example-owner/example-skills.git' }
            @{ Repo = 'git@github.com:example-owner/example-skills' }
            @{ Repo = 'https://gitlab.com/example-owner/example-skills' }
            @{ Repo = 'http://github.com/example-owner/example-skills' }
            @{ Repo = 'https://github.com/example-owner/example-skills/tree/main' }
            @{ Repo = 'https://github.com/example-owner' }
            @{ Repo = 'https://GitHub.com/example-owner/example-skills' }
        ) {
            param($Repo)
            $path = New-TestIndex -Name ('up-repo-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) -Artifacts @(
                (New-UpstreamArtifact -Upstream ([ordered]@{
                        repo = $Repo; commit = $upstreamCommit; path = 'skills/example'; license = 'MIT' }))
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'Write it as https://github.com/<owner>/<repo>'
        }

        It 'rejects commit <Commit>' -TestCases @(
            @{ Commit = 'main' }
            @{ Commit = 'v1.2.0' }
            @{ Commit = '0123456' }
            @{ Commit = '0123456789ABCDEF0123456789ABCDEF01234567' }
            @{ Commit = '0123456789abcdef0123456789abcdef012345678' }
        ) {
            param($Commit)
            $path = New-TestIndex -Name ('up-commit-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) -Artifacts @(
                (New-UpstreamArtifact -Upstream ([ordered]@{
                        repo = $upstreamRepo; commit = $Commit; path = 'skills/example'; license = 'MIT' }))
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'not a full 40-character lower-case commit SHA'
        }

        It 'rejects license <License>' -TestCases @(
            @{ License = 'GPL-3.0' }
            @{ License = 'mit' }
            @{ License = 'NOASSERTION' }
        ) {
            param($License)
            $path = New-TestIndex -Name ('up-lic-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) -Artifacts @(
                (New-UpstreamArtifact -Upstream ([ordered]@{
                        repo = $upstreamRepo; commit = $upstreamCommit; path = 'skills/example'; license = $License }))
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "upstream.license '$License', which is not on the allowlist: MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause"
        }

        It 'accepts every allowlisted licence' {
            $artifacts = @('MIT', 'Apache-2.0', 'BSD-2-Clause', 'BSD-3-Clause') | ForEach-Object -Begin { $n = 0 } -Process {
                $n++
                New-UpstreamArtifact -Id "AS-000$n" -Upstream ([ordered]@{
                        repo = $upstreamRepo; commit = $upstreamCommit; path = 'skills/example'; license = $_ })
            }
            $path = New-TestIndex -Name 'up-lic-ok' -Artifacts $artifacts

            (& $validator -IndexPath $path).Errors | Should -Be @()
        }

        It 'holds path to the source_path rules: <Case>' -TestCases @(
            @{ Case = 'a .. segment'; Path = 'skills/../secrets'; Expected = "upstream.path 'skills/../secrets', which contains a '.' or '..' segment" }
            @{ Case = 'an absolute path'; Path = '/skills/example'; Expected = "upstream.path '/skills/example', which is absolute" }
            @{ Case = 'a backslash'; Path = 'skills\example'; Expected = "upstream.path 'skills\example', which uses '\' separators" }
            @{ Case = 'a reserved device name'; Path = 'skills/CON'; Expected = "upstream.path 'skills/CON' uses the Windows reserved device name 'CON'" }
            @{ Case = 'a trailing dot'; Path = 'skills/example.'; Expected = "upstream.path 'skills/example.' ends component" }
        ) {
            param($Case, $Path, $Expected)
            $index = New-TestIndex -Name ('up-path-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) -Artifacts @(
                (New-UpstreamArtifact -Upstream ([ordered]@{
                        repo = $upstreamRepo; commit = $upstreamCommit; path = $Path; license = 'MIT' }))
            )

            $result = & $validator -IndexPath $index

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match ([regex]::Escape($Expected))
        }

        It 'holds every exclude item to the same rules' {
            $path = New-TestIndex -Name 'up-exclude-path' -Artifacts @(
                (New-UpstreamArtifact -Upstream ([ordered]@{
                        repo = $upstreamRepo; commit = $upstreamCommit; path = 'skills/example'; license = 'MIT'
                        exclude = @('assets/', '../README.md') }))
            )

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "upstream.exclude item '\.\./README.md', which contains a '.' or '..' segment"
        }

        It 'rejects an empty exclude list, which should be omitted instead' {
            $path = New-RawIndex -Name 'up-exclude-empty' -Json @'
{
  "schema_version": "1",
  "vocabulary": { "languages": ["python"], "topics": [] },
  "artifacts": [
    { "id": "AS-0001", "version": "1.0.0", "source_path": "artifacts/AS-0001",
      "applies_to": {}, "strength": "always", "topics": [],
      "upstream": { "repo": "https://github.com/example-owner/example-skills",
        "commit": "0123456789abcdef0123456789abcdef01234567",
        "path": "skills/example", "license": "MIT", "exclude": [] } }
  ]
}
'@

            $result = & $validator -IndexPath $path

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'upstream.exclude must be a non-empty list'
        }

        It 'rejects an upstream artifact with no UPSTREAM.json' {
            $indexPath = New-TestIndex -Name 'up-no-prov' -Artifacts @((New-UpstreamArtifact))
            $root = New-UpstreamTree -Name 'up-no-prov' -NoProvenance

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 is an upstream artifact with no UPSTREAM.json'
        }

        It 'rejects an UPSTREAM.json that is not JSON' {
            $indexPath = New-TestIndex -Name 'up-prov-bad' -Artifacts @((New-UpstreamArtifact))
            $root = New-UpstreamTree -Name 'up-prov-bad' -ProvenanceText '{ not json'

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'UPSTREAM.json that is not valid JSON'
        }

        It 'rejects an UPSTREAM.json that disagrees with the index' {
            # A different commit, no exclude, and a field the index never had:
            # each is reported, so one run shows the whole drift.
            $indexPath = New-TestIndex -Name 'up-prov-drift' -Artifacts @((New-UpstreamArtifact))
            $root = New-UpstreamTree -Name 'up-prov-drift' -Provenance ([ordered]@{
                    repo = $upstreamRepo; commit = 'fedcba9876543210fedcba9876543210fedcba98'
                    path = 'skills/example'; license = 'MIT'; branch = 'main'
                    synced_by = 'scripts/sync-upstream.ps1'
                })

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            $all = @($result.Errors) -join "`n"
            $all | Should -Match "UPSTREAM.json has commit 'fedcba98.*', but the index says '0123456789abcdef"
            $all | Should -Match "UPSTREAM.json has no 'exclude'"
            $all | Should -Match "UPSTREAM.json declares 'branch'"
        }

        It 'rejects an upstream artifact with no LICENSE' {
            $indexPath = New-TestIndex -Name 'up-no-license' -Artifacts @((New-UpstreamArtifact))
            $root = New-UpstreamTree -Name 'up-no-license' -NoLicense

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'AS-0001 is an upstream artifact with no LICENSE file'
        }

        It 'rejects a NOTICE that does not mention the repository, even one naming a longer repository' {
            $indexPath = New-TestIndex -Name 'up-notice' -Artifacts @((New-UpstreamArtifact))
            $root = New-UpstreamTree -Name 'up-notice' -Notice "Upstream:  https://github.com/example-owner/example-skills-extra`n"

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match 'example-skills, which NOTICE does not mention'
        }

        It "rejects an upstream skill name that matches another artifact's case-insensitively" {
            # Two skills answering to one name in an agent's list: the author's
            # name is kept, so it is the one that has to be unique.
            $indexPath = New-TestIndex -Name 'up-name-clash' -Artifacts @(
                (New-UpstreamArtifact -Id 'AS-0001'),
                @{
                    id = 'EXAMPLE-SKILL'; version = '1.0.0'; source_path = 'artifacts/EXAMPLE-SKILL'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )
            $root = New-UpstreamTree -Name 'up-name-clash' -SkillName 'Example-Skill'
            $own = Join-Path $root 'artifacts/EXAMPLE-SKILL'
            [void](New-Item -ItemType Directory -Path $own -Force)
            Set-Content -LiteralPath (Join-Path $own 'SKILL.md') -Value "---`nname: example-skill`ndescription: x`n---`n" -Encoding utf8NoBOM

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "AS-0001 \('Example-Skill'\), EXAMPLE-SKILL \('example-skill'\) have SKILL.md names that are the same case-insensitively"
        }

        It 'still requires a name in an upstream SKILL.md frontmatter' {
            $indexPath = New-TestIndex -Name 'up-no-name' -Artifacts @((New-UpstreamArtifact))
            $root = New-UpstreamTree -Name 'up-no-name'
            Set-Content -LiteralPath (Join-Path $root 'artifacts/AS-0001/SKILL.md') -Value "---`ndescription: x`n---`n" -Encoding utf8NoBOM

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            $result.IsValid | Should -BeFalse
            @($result.Errors) -join "`n" | Should -Match "AS-0001 has a SKILL.md with no 'name' in its frontmatter\.$"
        }

        It 'keeps the lower-case-id name rule for an artifact that is not upstream' {
            $indexPath = New-TestIndex -Name 'up-own-name' -Artifacts @(
                @{
                    id = 'AS-0002'; version = '1.0.0'; source_path = 'artifacts/AS-0002'
                    applies_to = @{}; strength = 'always'; topics = @()
                }
            )
            $root = Join-Path $TestDrive 'up-own-name'
            $dir = Join-Path $root 'artifacts/AS-0002'
            [void](New-Item -ItemType Directory -Path $dir -Force)
            Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Value "---`nname: example-skill`ndescription: x`n---`n" -Encoding utf8NoBOM

            $result = & $validator -IndexPath $indexPath -CatalogRoot $root

            @($result.Errors) -join "`n" | Should -Match "SKILL.md name 'example-skill'. The name is the id in lower case: 'as-0002'"
        }
    }
}
