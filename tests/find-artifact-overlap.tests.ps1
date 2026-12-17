Set-StrictMode -Version Latest

Describe 'find-artifact-overlap.ps1' {
    BeforeAll {
        $repoRoot = $PSCommandPath | Split-Path -Parent | Split-Path -Parent
        $overlap = Join-Path $repoRoot 'scripts/find-artifact-overlap.ps1'

        function New-OverlapTree {
            <#
                A checkout with one artifact per entry of $Descriptions (id ->
                SKILL.md description). Returns the root.
            #>
            param(
                [Parameter(Mandatory)]
                [string] $Name,

                [Parameter(Mandatory)]
                [System.Collections.Specialized.OrderedDictionary] $Descriptions
            )
            $root = Join-Path $TestDrive $Name
            [void](New-Item -ItemType Directory -Path $root -Force)
            $artifacts = foreach ($id in $Descriptions.Keys) {
                $dir = Join-Path $root "artifacts/$id"
                [void](New-Item -ItemType Directory -Path $dir -Force)
                "---`nname: $($id.ToLowerInvariant())`ndescription: $($Descriptions[$id])`n---`n`nBody.`n" |
                    Set-Content -LiteralPath (Join-Path $dir 'SKILL.md') -Encoding utf8NoBOM -NoNewline
                @{ id = $id; source_path = "artifacts/$id"; topics = @('testing') }
            }
            @{ schema_version = '2'; artifacts = @($artifacts) } | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath (Join-Path $root 'index.json') -Encoding utf8NoBOM
            return $root
        }

        $descriptions = [ordered]@{
            'AS-0001' = 'Review pytest fixtures for data pipeline integration tests and flag shared mutable state.'
            'AS-0002' = 'Reviews pytest fixtures in data pipeline integration tests, flagging shared mutable state.'
            'AS-0003' = 'Draft release notes from merged pull requests grouped by component.'
            'AS-0004' = 'Estimate warehouse credit spend per scheduled job and rank the costliest.'
            'AS-0005' = 'Translate spreadsheet formulas into documented semantic layer metrics.'
        }
    }

    It 'reports a near-duplicate pair with the topics they share' {
        $root = New-OverlapTree -Name 'dup' -Descriptions $descriptions

        $result = & $overlap -CatalogRoot $root 6>$null

        $result.ArtifactCount | Should -Be 5
        $result.Pairs.Count | Should -Be 1
        $result.Pairs[0].Left | Should -Be 'AS-0001'
        $result.Pairs[0].Right | Should -Be 'AS-0002'
        $result.Pairs[0].Score | Should -BeGreaterThan 0.6
        $result.Pairs[0].SharedTags | Should -Be @('topics:testing')
    }

    It 'does not report artifacts that do different jobs' {
        $root = New-OverlapTree -Name 'distinct' -Descriptions $descriptions

        $result = & $overlap -CatalogRoot $root -Id 'AS-0003', 'AS-0004', 'AS-0005' 6>$null

        $result.Pairs.Count | Should -Be 0
    }

    It 'compares only pairs that involve the given ids' {
        $root = New-OverlapTree -Name 'scoped' -Descriptions $descriptions

        $result = & $overlap -CatalogRoot $root -Id 'AS-0002' -Threshold 0 6>$null

        $result.Pairs.Count | Should -Be 4
        foreach ($pair in $result.Pairs) { @($pair.Left, $pair.Right) | Should -Contain 'AS-0002' }
    }

    It 'warns about an id that is not in the index' {
        $root = New-OverlapTree -Name 'unknown' -Descriptions $descriptions

        $output = & $overlap -CatalogRoot $root -Id 'AS-9999' 6>&1
        $messages = @($output | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_ })

        ($messages -join "`n") | Should -Match "'AS-9999' is not an artifact in the index"
    }

    It 'reads a folded block description' {
        $root = New-OverlapTree -Name 'folded' -Descriptions ([ordered]@{
                'AS-0001' = ">`n  Review pytest fixtures for data pipeline integration tests`n  and flag shared mutable state."
                'AS-0002' = 'Reviews pytest fixtures in data pipeline integration tests, flagging shared mutable state.'
                'AS-0003' = 'Draft release notes from merged pull requests grouped by component.'
            })

        $result = & $overlap -CatalogRoot $root 6>$null

        $result.Pairs.Count | Should -Be 1
    }

    It 'runs over the real catalog' {
        $result = & $overlap -CatalogRoot $repoRoot 6>$null

        $result.ArtifactCount | Should -BeGreaterThan 50
        $result.Threshold | Should -Be 0.35
    }
}
