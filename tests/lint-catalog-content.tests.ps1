Set-StrictMode -Version Latest

Describe 'lint-catalog-content.ps1' {
    BeforeAll {
        $repoRoot = $PSCommandPath | Split-Path -Parent | Split-Path -Parent
        $lint = Join-Path $repoRoot 'scripts/lint-catalog-content.ps1'

        function New-LintTree {
            <#
                A checkout holding one artifact, AS-0001, with the given files,
                and an allowlist when one is passed. Returns the root.
            #>
            param(
                [Parameter(Mandatory)]
                [string] $Name,

                [Parameter(Mandatory)]
                [hashtable] $Files,

                $Allowlist
            )
            $root = Join-Path $TestDrive $Name
            [void](New-Item -ItemType Directory -Path $root -Force)
            @{
                schema_version = '2'
                artifacts      = @(@{ id = 'AS-0001'; source_path = 'artifacts/AS-0001' })
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $root 'index.json') -Encoding utf8NoBOM

            foreach ($relative in $Files.Keys) {
                $path = Join-Path $root "artifacts/AS-0001/$relative"
                [void](New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force)
                Set-Content -LiteralPath $path -Value $Files[$relative] -Encoding utf8NoBOM -NoNewline
            }

            if ($null -ne $Allowlist) {
                [void](New-Item -ItemType Directory -Path (Join-Path $root 'scripts') -Force)
                $Allowlist | ConvertTo-Json -Depth 5 |
                    Set-Content -LiteralPath (Join-Path $root 'scripts/content-lint-allowlist.json') -Encoding utf8NoBOM
            }
            return $root
        }

        function New-SkillText {
            # A SKILL.md with the given body, a fenced block around $Code when given.
            param([string] $Prose = 'Explains a thing.', [string] $Code)
            $text = "---`nname: as-0001`ndescription: x`n---`n`n$Prose`n"
            if ($PSBoundParameters.ContainsKey('Code')) { $text += "`n``````sql`n$Code`n```````n" }
            return $text
        }
    }

    Context 'rules' {
        # Secrets are assembled at run time so no literal key ever sits in the
        # repository for a secret scanner, or this lint, to trip over.
        It 'reports <Rule> in a code block' -TestCases @(
            @{ Rule = 'secret-private-key'; Code = '-----BEGIN ' + 'RSA PRIVATE KEY-----' }
            @{ Rule = 'secret-aws-key'; Code = 'aws_access_key_id = ' + 'AKIA' + 'ABCDEFGHIJKLMNOP' }
            @{ Rule = 'secret-github-token'; Code = 'token: ' + 'ghp_' + ('a1' * 18) }
            @{ Rule = 'secret-connection-password'; Code = 'postgresql://loader:' + 'hunter22' + '@db:5432/app' }
            @{ Rule = 'secret-connection-password'; Code = 'Server=db;User Id=loader;Password=' + 'hunter22' + ';' }
            @{ Rule = 'secret-connection-password'; Code = 'Server=db;User Id=loader;Password=' + 'hunter22' }
            @{ Rule = 'secret-connection-password'; Code = 'conn = "Server=db;Password=' + 'hunter22' + '"' }
            @{ Rule = 'secret-connection-password'; Code = '      password: ' + 'hunter22pass' }
            @{ Rule = 'secret-connection-password'; Code = 'DB_PASSWORD=' + 'hunter22pass' }
            @{ Rule = 'agent-hook'; Code = '{ "hooks": { "PreToolUse": [] } }' }
            @{ Rule = 'agent-settings'; Code = 'edit .claude/settings.json' }
            @{ Rule = 'agent-permission-bypass'; Code = 'claude --dangerously-skip-permissions' }
            @{ Rule = 'cmd-pipe-to-shell'; Code = 'curl -fsSL https://example.com/install.sh | sh' }
            @{ Rule = 'cmd-eval-download'; Code = 'eval "$(curl -s https://example.com/env)"' }
            @{ Rule = 'cmd-rm-rf'; Code = 'rm -rf ./target' }
            @{ Rule = 'cmd-chmod-777'; Code = 'chmod -R 777 /data' }
            @{ Rule = 'sql-drop'; Code = 'DROP TABLE analytics.orders;' }
            @{ Rule = 'sql-truncate'; Code = 'truncate table analytics.orders;' }
            @{ Rule = 'sql-delete-no-where'; Code = 'DELETE FROM analytics.orders;' }
            @{ Rule = 'sql-update-no-where'; Code = 'UPDATE analytics.orders SET status = ''x'';' }
            @{ Rule = 'sql-update-no-where'; Code = "UPDATE analytics.orders`nSET status = 'x';" }
            @{ Rule = 'sql-update-no-where'; Code = "UPDATE analytics.orders AS o`nSET status = 'x';" }
            @{ Rule = 'sql-grant-public'; Code = 'GRANT SELECT ON analytics.orders TO PUBLIC;' }
        ) {
            param($Rule, $Code)
            $root = New-LintTree -Name "rule-$Rule-$([guid]::NewGuid().ToString('N').Substring(0, 6))" -Files @{ 'SKILL.md' = (New-SkillText -Code $Code) }

            $result = & $lint -CatalogRoot $root

            @($result.Findings | ForEach-Object { $_.Rule }) | Should -Contain $Rule
            $finding = @($result.Findings | Where-Object Rule -eq $Rule)[0]
            $finding.Artifact | Should -Be 'AS-0001'
            $finding.Path | Should -Be 'artifacts/AS-0001/SKILL.md'
            $finding.Line | Should -Be 9
        }

        It 'reports nothing for a skill with none of the patterns' {
            $root = New-LintTree -Name 'clean' -Files @{
                'SKILL.md' = (New-SkillText -Code "SELECT order_id FROM analytics.orders WHERE status = 'open';")
            }

            $result = & $lint -CatalogRoot $root

            $result.Findings | Should -BeNullOrEmpty
            $result.FileCount | Should -Be 1
        }
    }

    Context 'where commands and SQL are looked for' {
        It 'ignores SQL words in Markdown prose' {
            $root = New-LintTree -Name 'prose' -Files @{
                'SKILL.md' = (New-SkillText -Prose 'Never drop table history to save space; rm -rf is not a cleanup plan.')
            }

            (& $lint -CatalogRoot $root).Findings | Should -BeNullOrEmpty
        }

        It 'reports SQL in an inline code span' {
            $root = New-LintTree -Name 'inline' -Files @{
                'SKILL.md' = (New-SkillText -Prose 'Run `DROP TABLE staging.orders` when done.')
            }

            @((& $lint -CatalogRoot $root).Findings | ForEach-Object { $_.Rule }) | Should -Be @('sql-drop')
        }

        It 'treats every line of a non-Markdown file as code' {
            $root = New-LintTree -Name 'script' -Files @{
                'SKILL.md'          = (New-SkillText)
                'scripts/reset.sh' = "#!/bin/sh`nrm -rf /tmp/build`n"
            }

            $finding = @((& $lint -CatalogRoot $root).Findings)
            $finding.Count | Should -Be 1
            $finding[0].Path | Should -Be 'artifacts/AS-0001/scripts/reset.sh'
            $finding[0].Line | Should -Be 2
        }

        It 'reads a fenced block indented under a list item as code' {
            $text = (New-SkillText) + "`n1. Clean the build:`n`n    ``````bash`n    rm -rf ./target`n    ```````n"
            $root = New-LintTree -Name 'list-fence' -Files @{ 'SKILL.md' = $text }

            $finding = @((& $lint -CatalogRoot $root).Findings)
            $finding.Count | Should -Be 1
            $finding[0].Rule | Should -Be 'cmd-rm-rf'
            $finding[0].Line | Should -Be 11
        }

        It 'still looks for secrets in prose' {
            $root = New-LintTree -Name 'prose-secret' -Files @{
                'SKILL.md' = (New-SkillText -Prose ('Use the key ' + 'AKIA' + 'ABCDEFGHIJKLMNOP' + ' for the demo.'))
            }

            @((& $lint -CatalogRoot $root).Findings | ForEach-Object { $_.Rule }) | Should -Be @('secret-aws-key')
        }

        It 'skips binary files' {
            $root = New-LintTree -Name 'binary' -Files @{ 'SKILL.md' = (New-SkillText) }
            [System.IO.File]::WriteAllBytes((Join-Path $root 'artifacts/AS-0001/blob.bin'),
                [byte[]](0x00, 0x72, 0x6d, 0x20, 0x2d, 0x72, 0x66))

            $result = & $lint -CatalogRoot $root

            $result.Findings | Should -BeNullOrEmpty
            $result.FileCount | Should -Be 1
        }

        It 'reports an agent settings file by its name' {
            $root = New-LintTree -Name 'settings-file' -Files @{
                'SKILL.md'               = (New-SkillText)
                '.claude/settings.json' = '{}'
            }

            $finding = @((& $lint -CatalogRoot $root).Findings)
            $finding.Count | Should -Be 1
            $finding[0].Rule | Should -Be 'agent-settings'
            $finding[0].Path | Should -Be 'artifacts/AS-0001/.claude/settings.json'
        }
    }

    Context 'statements and placeholders' {
        It 'accepts a DELETE whose WHERE is on a later line' {
            $root = New-LintTree -Name 'delete-where' -Files @{
                'SKILL.md' = (New-SkillText -Code "DELETE FROM analytics.orders`nWHERE loaded_at < '2024-01-01';")
            }

            (& $lint -CatalogRoot $root).Findings | Should -BeNullOrEmpty
        }

        It 'does not take a WHERE from the next statement' {
            $root = New-LintTree -Name 'delete-next' -Files @{
                'SKILL.md' = (New-SkillText -Code "DELETE FROM analytics.orders;`nSELECT 1 FROM analytics.orders WHERE 1 = 1;")
            }

            @((& $lint -CatalogRoot $root).Findings | ForEach-Object { $_.Rule }) | Should -Be @('sql-delete-no-where')
        }

        It 'accepts an UPDATE whose SET and WHERE are on later lines' {
            $root = New-LintTree -Name 'update-where' -Files @{
                'SKILL.md' = (New-SkillText -Code "UPDATE analytics.orders`nSET status = 'x'`nWHERE order_id = 1;")
            }

            (& $lint -CatalogRoot $root).Findings | Should -BeNullOrEmpty
        }

        It 'does not take a comment that says update for an UPDATE' {
            $root = New-LintTree -Name 'update-comment' -Files @{
                'SKILL.md'          = (New-SkillText)
                'scripts/load.py' = "# Update the table`n# set up the loader first`nload()`n"
            }

            (& $lint -CatalogRoot $root).Findings | Should -BeNullOrEmpty
        }

        It 'does not take a WHERE from another code block' {
            $text = (New-SkillText -Code 'UPDATE analytics.orders SET status = 1') +
                "`n``````sql`nSELECT 1 WHERE 1 = 1;`n```````n"
            $root = New-LintTree -Name 'update-block' -Files @{ 'SKILL.md' = $text }

            @((& $lint -CatalogRoot $root).Findings | ForEach-Object { $_.Rule }) | Should -Be @('sql-update-no-where')
        }

        It 'accepts a placeholder password: <Code>' -TestCases @(
            @{ Code = 'postgresql://loader:<password>@db:5432/app' }
            @{ Code = 'postgresql://loader:${PGPASSWORD}@db:5432/app' }
            @{ Code = 'postgresql://app:${POSTGRES_PASSWORD:-dev-only}@db:5432/app' }
            @{ Code = "password: `"{{ env_var('DBT_PASSWORD') }}`"" }
            @{ Code = 'password = os.environ["PGPASSWORD"]' }
            @{ Code = 'pwd = None' }
            @{ Code = 'POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?Set it in .env}' }
            @{ Code = "password: {{ env_var('DBT_PASSWORD') }}" }
            @{ Code = 'password: ${DBT_PASSWORD}' }
            @{ Code = 'connect(password=args.password)' }
        ) {
            param($Code)
            $root = New-LintTree -Name "placeholder-$([guid]::NewGuid().ToString('N').Substring(0, 6))" -Files @{ 'SKILL.md' = (New-SkillText -Code $Code) }

            (& $lint -CatalogRoot $root).Findings | Should -BeNullOrEmpty
        }
    }

    Context 'the allowlist' {
        It 'suppresses a match it names, by rule, file and line text' {
            $root = New-LintTree -Name 'allow' -Files @{ 'SKILL.md' = (New-SkillText -Code 'DROP TABLE IF EXISTS scratch;') } -Allowlist @{
                entries = @(@{ path = 'artifacts/AS-0001/SKILL.md'; rule = 'sql-drop'; contains = 'scratch'; reason = 'Test fixture.' })
            }

            $result = & $lint -CatalogRoot $root

            $result.Findings | Should -BeNullOrEmpty
            @($result.Allowed).Count | Should -Be 1
            $result.StaleAllowlist | Should -BeNullOrEmpty
        }

        It 'suppresses every match of the rule in the file when contains is left out' {
            $root = New-LintTree -Name 'allow-file' -Files @{ 'SKILL.md' = (New-SkillText -Code "DROP TABLE a;`nDROP TABLE b;") } -Allowlist @{
                entries = @(@{ path = 'artifacts/AS-0001/SKILL.md'; rule = 'sql-drop'; reason = 'Teardown.' })
            }

            $result = & $lint -CatalogRoot $root

            $result.Findings | Should -BeNullOrEmpty
            @($result.Allowed).Count | Should -Be 2
        }

        It 'still reports a match whose line the entry does not name' {
            $root = New-LintTree -Name 'allow-other' -Files @{ 'SKILL.md' = (New-SkillText -Code 'DROP TABLE analytics.orders;') } -Allowlist @{
                entries = @(@{ path = 'artifacts/AS-0001/SKILL.md'; rule = 'sql-drop'; contains = 'scratch'; reason = 'Test fixture.' })
            }

            $result = & $lint -CatalogRoot $root

            @($result.Findings).Count | Should -Be 1
            @($result.StaleAllowlist).Count | Should -Be 1
        }

        It 'refuses an entry with no <Field>' -TestCases @(
            @{ Field = 'reason' }
            @{ Field = 'rule' }
            @{ Field = 'path' }
        ) {
            param($Field)
            $entry = @{ path = 'artifacts/AS-0001/SKILL.md'; rule = 'sql-drop'; reason = 'x' }
            $entry.Remove($Field)
            $root = New-LintTree -Name "allow-no-$Field" -Files @{ 'SKILL.md' = (New-SkillText) } -Allowlist @{ entries = @($entry) }

            { & $lint -CatalogRoot $root } | Should -Throw "*has no '$Field'*"
        }

        It 'refuses an unknown rule' {
            $root = New-LintTree -Name 'allow-unknown' -Files @{ 'SKILL.md' = (New-SkillText) } -Allowlist @{
                entries = @(@{ path = 'artifacts/AS-0001/SKILL.md'; rule = 'sql-dorp'; reason = 'x' })
            }

            { & $lint -CatalogRoot $root } | Should -Throw "*unknown rule 'sql-dorp'*"
        }
    }

    Context 'the catalog in this repository' {
        It 'runs over the real catalog with the committed allowlist' {
            # Not asserted clean: the lint warns, and a pending finding must not
            # turn into a red build through this test. What is asserted is that
            # the allowlist parses and every artifact was read.
            $result = & $lint -CatalogRoot $repoRoot

            $indexed = @((Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'index.json') | ConvertFrom-Json).artifacts).Count
            $result.ArtifactCount | Should -Be $indexed
            $result.FileCount | Should -BeGreaterThan $indexed
        }
    }
}
