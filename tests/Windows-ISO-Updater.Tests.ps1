# The script mounts images and registers tasks when it runs, so it is never run or dot-sourced here. Only
# the function definitions are lifted out of its AST.
BeforeAll {
    $ScriptFile = Join-Path -Path $PSScriptRoot -ChildPath '..\Windows-ISO-Updater.ps1'
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path -LiteralPath $ScriptFile).Path, [ref]$null, [ref]$null)
    $Names = @(
        'ConvertFrom-HotpatchCalendar', 'Read-ConfigFile', 'Format-ShortHash', 'Get-BuildParameterHash', 'Get-DefaultIsoName', 'Get-EditionRank', 'Get-EditionShortName', 'Get-FeatureUpdateName',
        'Get-DismErrorCode', 'Get-DismErrorMeaning', 'Get-DismLogError', 'Get-DismMessage', 'Save-DismLog', 'Format-ExitCode', 'Test-DismImageUnserviceable', 'Test-DismEsuOfflineRefusal', 'Get-OfflineLcuCap', 'Get-OfflineLcuCutoff', 'Get-OfflineLcuCapNote', 'Write-OfflineLcuCapNote', 'Get-LcuTitleExclude', 'Search-UpdateCatalogUpTo', 'Get-CatalogLatestEntry', 'Get-DynamicUpdateKind', 'Select-DynamicUpdateEntry', 'Get-DynamicUpdateSearch', 'Get-CabFileList', 'Expand-ServicingStack', 'Test-StandaloneServicingStack', 'Add-UpdateGroup', 'Remove-ImageResidue', 'Test-SetupHostFitsEngine', 'Sync-SetupEngine', 'Test-NewerFileVersion',
        'Format-ByteProgress', 'Format-DismProgressDetail', 'Get-LiveFileLength', 'Format-Duration', 'Format-ProgressLine', 'Format-WrappedText', 'Get-DismPercent', 'Get-FileDownload', 'Get-RobocopyPercent', 'Test-BitsUsable', 'Test-PathInList', 'Get-WinHttpProxy', 'Test-VirtualMachineModel', 'Format-Gigabytes', 'Format-Uptime', 'Get-HotpatchBaselineKb', 'Get-PatchTuesdayStart', 'Get-ScheduledTaskArgumentString', 'Get-ScriptCommandLine', 'Get-TextSha256',
        'Resolve-EditionIndexes', 'Search-UpdateCatalog', 'Select-DefaultEditions', 'Select-HotpatchBaselineEntry', 'Test-FidoUrl', 'Test-IsHotpatchBaseline',
        'Test-MicrosoftDownloadUrl', 'Test-RebuildNeeded', 'Test-SameWriteTime', 'Test-UpdatePackageFile',
        'Compare-ScriptVersion', 'Receive-VersionCheck', 'Write-VersionCheckResult',
        'Get-ConsoleStyleSet', 'Get-ConsoleSymbol', 'Format-StepHeader', 'Format-SummaryBox',
        'Get-OscdimgSummary', 'Get-OscdimgLogLines', 'Format-OscdimgSummary',
        'Add-WimSizeSample', 'Show-WimSizeComparison',
        'Get-TimeStamp', 'Get-MessageColumn', 'Get-ConsoleIndent', 'New-ProgressLine'
    )
    foreach ($Name in $Names) {
        $Definition = $Ast.Find({
                param($Node)
                $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name
            }, $true)
        if (-not $Definition) { throw "The script no longer defines $Name." }
        . ([scriptblock]::Create($Definition.Extent.Text))
    }
    function Write-HostTimestamp { param($Message, $ForegroundColor) }
    $script:FidoDefaultUrl = ($Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'FidoUrl' }).DefaultValue.Value
    $script:FidoDefaultHash = ($Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'FidoSha256' }).DefaultValue.Value

    function New-EditionList {
        param([string[]]$Name)
        $Index = 0
        foreach ($Item in $Name) {
            $Index++
            [pscustomobject]@{ ImageIndex = $Index; ImageName = $Item }
        }
    }
}

Describe 'Test-MicrosoftDownloadUrl' {
    It 'accepts <Url>' -TestCases @(
        @{ Url = 'https://download.microsoft.com/a.iso' }
        @{ Url = 'https://catalog.s.download.windowsupdate.com/c/a.msu' }
        @{ Url = 'https://software.download.prss.microsoft.com/a.iso' }
    ) {
        Test-MicrosoftDownloadUrl -Url $Url | Should -BeTrue
    }

    It 'rejects <Url>' -TestCases @(
        @{ Url = 'http://download.microsoft.com/a.iso' }
        @{ Url = 'https://microsoft.com.evil.example/a.iso' }
        @{ Url = 'https://evilmicrosoft.com/a.iso' }
        @{ Url = 'https://evil.example/microsoft.com/a.iso' }
        @{ Url = 'not a url' }
        @{ Url = '' }
    ) {
        Test-MicrosoftDownloadUrl -Url $Url | Should -BeFalse
    }
}

Describe 'Test-FidoUrl' {
    It 'accepts the default URL' {
        Test-FidoUrl -Url $script:FidoDefaultUrl | Should -BeTrue
    }

    It 'rejects <Url>' -TestCases @(
        @{ Url = 'http://github.com/pbatard/Fido/raw/master/Fido.ps1' }
        @{ Url = 'https://github.com.evil.example/pbatard/Fido/Fido.ps1' }
        @{ Url = 'https://github.com/evil/pbatard/Fido/Fido.ps1' }
        @{ Url = '' }
    ) {
        Test-FidoUrl -Url $Url | Should -BeFalse
    }
}

Describe 'The Fido pin' {
    It 'names one commit rather than a branch' {
        $script:FidoDefaultUrl | Should -Match '/raw/[0-9a-f]{40}/Fido\.ps1$'
    }

    It 'carries a SHA-256' {
        $script:FidoDefaultHash | Should -Match '^[0-9A-Fa-f]{64}$'
    }
}

Describe 'Test-IsHotpatchBaseline' {
    It 'returns <Expected> for <Title>' -TestCases @(
        @{ Title = '2026-01 Cumulative Update'; Expected = $true }
        @{ Title = '2026-04 Cumulative Update'; Expected = $true }
        @{ Title = '2026-07 Cumulative Update'; Expected = $true }
        @{ Title = '2026-10 Cumulative Update'; Expected = $true }
        @{ Title = '2026-09 Cumulative Update'; Expected = $false }
        @{ Title = '2026-11 Cumulative Update'; Expected = $false }
    ) {
        Test-IsHotpatchBaseline -Entry ([pscustomobject]@{ Title = $Title; LastUpdated = [datetime]'2026-11-10' }) | Should -Be $Expected
    }

    It 'falls back to the release date when the title has no month' {
        Test-IsHotpatchBaseline -Entry ([pscustomobject]@{ Title = 'Cumulative Update'; LastUpdated = [datetime]'2026-04-14' }) | Should -BeTrue
    }

    It 'is false with no month at all' {
        Test-IsHotpatchBaseline -Entry ([pscustomobject]@{ Title = 'Cumulative Update'; LastUpdated = $null }) | Should -BeFalse
    }
}

Describe 'The hotpatch calendar' {
    BeforeAll {
        # Row markup copied from Microsoft's page, including an unplanned baseline and months not yet shipped.
        function New-CalendarRow {
            param($Month, $Release, $Type, $Kb)
            $KbCell = if ($Kb) { "<a href=`"/en-us/help/$Kb`" data-linktype=`"absolute-path`">KB$Kb</a>" } else { '' }
            "<tr>`n<td>$Month</td>`n<td>$Release B</td>`n<td>$Type</td>`n<td>$KbCell</td>`n</tr>"
        }
        $Year = (Get-Date).Year
        $script:CurrentRelease = (Get-Date).ToString('yyyy.MM')
        $script:CalendarHtml = (
            '<table><thead><tr><th>Month</th><th>Update</th><th>Type</th><th>KB</th></tr></thead><tbody>',
            (New-CalendarRow 'January' "$($Year - 1).01" 'Baseline (Restart)' '5000001'),
            (New-CalendarRow 'August' "$($Year - 1).08" 'Hotpatch' '5000002'),
            (New-CalendarRow 'Now' $script:CurrentRelease 'Baseline (Restart)' '5000003'),
            (New-CalendarRow 'Next' "$($Year + 1).01" 'Baseline (Restart)' $null),
            (New-CalendarRow 'After' "$($Year + 1).02" 'Hotpatch' $null),
            '</tbody></table>'
        ) -join "`n"
    }

    BeforeEach {
        $script:HotpatchBaselineChecked = $false
        $script:HotpatchBaseline = $null
    }

    It 'takes the newest baseline that has a KB' {
        $Baseline = ConvertFrom-HotpatchCalendar -Html $script:CalendarHtml
        $Baseline.Kb | Should -Be '5000003'
        $Baseline.Release | Should -Be $script:CurrentRelease
    }

    It 'ignores a hotpatch month even when it is the newest row with a KB' {
        $Html = (New-CalendarRow 'A' '2026.07' 'Baseline (Restart)' '5000010') + (New-CalendarRow 'B' '2026.08' 'Hotpatch' '5000011')
        (ConvertFrom-HotpatchCalendar -Html $Html).Kb | Should -Be '5000010'
    }

    It 'honors a baseline outside the planned months' {
        $Html = (New-CalendarRow 'A' '2026.07' 'Baseline (Restart)' '5000010') + (New-CalendarRow 'B' '2026.09' 'Baseline (Restart)' '5000012')
        (ConvertFrom-HotpatchCalendar -Html $Html).Kb | Should -Be '5000012'
    }

    It 'finds nothing in a page without the table' {
        ConvertFrom-HotpatchCalendar -Html '<html><body>Moved</body></html>' | Should -BeNullOrEmpty
    }

    It 'returns nothing when the page cannot be fetched' {
        Mock Invoke-WebRequest { throw 'blocked' }
        Get-HotpatchBaselineKb | Should -BeNullOrEmpty
    }

    It 'distrusts a calendar that has stopped being updated' {
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = New-CalendarRow 'A' '2020.01' 'Baseline (Restart)' '5000010' } }
        Get-HotpatchBaselineKb | Should -BeNullOrEmpty
    }

    It 'only fetches the page once in a run' {
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = $script:CalendarHtml } }
        (Get-HotpatchBaselineKb).Kb | Should -Be '5000003'
        (Get-HotpatchBaselineKb).Kb | Should -Be '5000003'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly
    }

    Context 'Selecting the package' {
        BeforeAll {
            $script:OutOfBand = [pscustomobject]@{ Title = '2026-10 Cumulative Update (KB5134133)'; Classification = 'Updates'; LastUpdated = [datetime]'2026-10-26' }
            $script:October = [pscustomobject]@{ Title = '2026-10 Cumulative Update (KB5127648)'; Classification = 'Security Updates'; LastUpdated = [datetime]'2026-10-13' }
            $script:September = [pscustomobject]@{ Title = '2026-09 Cumulative Update (KB5124008)'; Classification = 'Security Updates'; LastUpdated = [datetime]'2026-09-08' }
        }

        It 'searches for the KB the calendar names' {
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = New-CalendarRow 'Now' (Get-Date).ToString('yyyy.MM') 'Baseline (Restart)' '5124008' } }
            Mock Search-UpdateCatalog { @($script:September) }
            $Selected = Select-HotpatchBaselineEntry -Query 'Cumulative Update' -Candidates @($script:OutOfBand, $script:October)
            $Selected.Title | Should -Match 'KB5124008'
            Should -Invoke Search-UpdateCatalog -ParameterFilter { $Query -eq 'Cumulative Update KB5124008' }
        }

        It 'falls back to a planned-month security update, passing over out-of-band ones' {
            Mock Invoke-WebRequest { throw 'blocked' }
            $Selected = @(Select-HotpatchBaselineEntry -Query 'Cumulative Update' -Candidates @($script:OutOfBand, $script:October, $script:September))
            $Selected.Count | Should -Be 1
            $Selected[0].Title | Should -Match 'KB5127648'
        }

        It 'falls back when the catalog has no package for the KB' {
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = New-CalendarRow 'Now' (Get-Date).ToString('yyyy.MM') 'Baseline (Restart)' '5999999' } }
            Mock Search-UpdateCatalog { @() }
            (Select-HotpatchBaselineEntry -Query 'Cumulative Update' -Candidates @($script:October)).Title | Should -Match 'KB5127648'
        }
    }
}

Describe 'The offline cumulative update cap' {
    It 'caps build <Build> at October 2025' -TestCases @(
        @{ Build = 19041 }, @{ Build = 19044 }, @{ Build = 19045 }
    ) {
        Get-OfflineLcuCutoff -Build $Build | Should -Be ([datetime]'2025-10-31')
    }

    It 'caps <Name> (build <Build>) at the end of its support month' -TestCases @(
        @{ Name = 'Windows 10 LTSB 2016'; Build = 14393; Server = $false; Cutoff = '2026-10-31' }
        @{ Name = 'Windows Server 2016';  Build = 14393; Server = $true;  Cutoff = '2027-01-31' }
        @{ Name = 'Windows Server 2019';  Build = 17763; Server = $true;  Cutoff = '2029-01-31' }
        @{ Name = 'Windows 10 LTSC 2019'; Build = 17763; Server = $false; Cutoff = '2029-01-31' }
        @{ Name = 'Windows Server 2022';  Build = 20348; Server = $true;  Cutoff = '2031-10-31' }
        @{ Name = 'Windows Server 2025';  Build = 26100; Server = $true;  Cutoff = '2034-11-30' }
    ) {
        Get-OfflineLcuCutoff -Build $Build -Server $Server | Should -Be ([datetime]$Cutoff)
    }

    It 'names the release that matches the media for the shared 1607 build' {
        (Get-OfflineLcuCap -Build 14393 -Server $false).Release | Should -Be 'Windows 10 LTSB 2016'
        (Get-OfflineLcuCap -Build 14393 -Server $true).Release | Should -Be 'Windows Server 2016'
    }

    It 'leaves build <Build> uncapped' -TestCases @(
        @{ Build = 0 }, @{ Build = 10240 }, @{ Build = 14392 }, @{ Build = 14394 }, @{ Build = 18363 }, @{ Build = 19040 }, @{ Build = 19046 }, @{ Build = 22631 }, @{ Build = 25398 }, @{ Build = 26200 }
    ) {
        Get-OfflineLcuCutoff -Build $Build | Should -BeNullOrEmpty
    }

    It 'marks only the Windows 10 cap as confirmed' {
        (Get-OfflineLcuCap -Build 19045).Confirmed | Should -BeTrue
        foreach ($Build in 14393, 17763, 20348, 26100) {
            (Get-OfflineLcuCap -Build $Build -Server $true).Confirmed | Should -BeFalse
        }
        (Get-OfflineLcuCap -Build 14393 -Server $false).Confirmed | Should -BeFalse
    }

    It 'says nothing about a cap before its cutoff has passed' {
        Get-OfflineLcuCapNote -Build 14393 -Server $true -Now ([datetime]'2026-11-15') | Should -BeNullOrEmpty
        Get-OfflineLcuCapNote -Build 14393 -Server $true -Now ([datetime]'2027-01-31') | Should -BeNullOrEmpty
        Get-OfflineLcuCapNote -Build 14393 -Server $false -Now ([datetime]'2026-10-31') | Should -BeNullOrEmpty
    }

    It 'reports the Windows 10 LTSB 2016 cap now that its cutoff has passed' {
        $Note = Get-OfflineLcuCapNote -Build 14393 -Server $false -Now ([datetime]'2026-11-15')
        $Note.Message | Should -Match 'Windows 10 LTSB 2016'
        $Note.Message | Should -Match 'capped at the October 2026 cumulative update'
        $Note.Record.NotAfter | Should -Be '2026-10'
    }

    It 'says nothing for a build with no cap' {
        Get-OfflineLcuCapNote -Build 26200 -Now ([datetime]'2040-01-01') | Should -BeNullOrEmpty
    }

    It 'reports a confirmed cap as a fact' {
        $Note = Get-OfflineLcuCapNote -Build 19045 -Now ([datetime]'2026-11-15')
        $Note.Message | Should -Match 'capped at the October 2025 cumulative update'
        $Note.Message | Should -Not -Match 'not been confirmed'
        $Note.Record.Status | Should -Be 'Confirmed'
        $Note.Record.NotAfter | Should -Be '2025-10'
    }

    It 'reports an unconfirmed cap as a prediction once its cutoff has passed' {
        $Note = Get-OfflineLcuCapNote -Build 14393 -Server $true -Now ([datetime]'2027-02-10')
        $Note.Message | Should -Match 'Windows Server 2016'
        $Note.Message | Should -Match 'capped at the January 2027 cumulative update'
        $Note.Message | Should -Match 'not been confirmed'
        $Note.Message | Should -Match '-UpdatePath'
        $Note.Record.Status | Should -Be 'Expected'
        $Note.Record.NotAfter | Should -Be '2027-01'
    }

    It 'applies no cutoff when -IgnoreOfflineUpdateCap turns the cap off' {
        Get-OfflineLcuCutoff -Build 19045 -Ignore $true | Should -BeNullOrEmpty
        Get-OfflineLcuCutoff -Build 14393 -Server $true -Ignore $true | Should -BeNullOrEmpty
    }

    It 'warns that an ignored cap will likely break the build, and records it as Ignored' {
        $Note = Get-OfflineLcuCapNote -Build 19045 -Now ([datetime]'2026-11-15') -Ignore $true
        $Note.Ignored | Should -BeTrue
        $Note.Message | Should -Match '^WARNING: -IgnoreOfflineUpdateCap'
        $Note.Message | Should -Match 'likely break the build'
        $Note.Message | Should -Match 'no workaround for ESU updates'
        $Note.Record.Status | Should -Be 'Ignored'
        $Note.Record.NotAfter | Should -Be '2025-10'
    }

    It 'says nothing about an ignored cap before its cutoff has passed' {
        Get-OfflineLcuCapNote -Build 20348 -Server $true -Now ([datetime]'2026-11-15') -Ignore $true | Should -BeNullOrEmpty
    }

    It 'logs an ignored cap as a yellow warning, still once per run' {
        Mock Write-HostTimestamp {}
        $script:OfflineLcuCapRecord = $null
        $script:OfflineLcuCapNoted = $null
        $script:IgnoreOfflineUpdateCap = $true
        try {
            Write-OfflineLcuCapNote -Build 19045
            Write-OfflineLcuCapNote -Build 19045
        }
        finally { $script:IgnoreOfflineUpdateCap = $false }
        Should -Invoke Write-HostTimestamp -Times 1 -Exactly -ParameterFilter { $ForegroundColor -eq 'Yellow' }
        $script:OfflineLcuCapRecord.Status | Should -Be 'Ignored'
    }

    It 'logs the cap once per run however many steps look it up, and keeps the record' {
        Mock Write-HostTimestamp {}
        $script:OfflineLcuCapRecord = $null
        $script:OfflineLcuCapNoted = $null
        Write-OfflineLcuCapNote -Build 19045
        Write-OfflineLcuCapNote -Build 19045
        Should -Invoke Write-HostTimestamp -Times 1 -Exactly
        $script:OfflineLcuCapRecord.Status | Should -Be 'Confirmed'
    }

    It 'neither logs nor records a cap that changes nothing yet' {
        Mock Write-HostTimestamp {}
        $script:OfflineLcuCapRecord = $null
        $script:OfflineLcuCapNoted = $null
        Write-OfflineLcuCapNote -Build 14393 -Server $true -Now ([datetime]'2026-11-15')
        Should -Invoke Write-HostTimestamp -Times 0 -Exactly
        $script:OfflineLcuCapRecord | Should -BeNullOrEmpty
    }

    It 'passes over the November 2025 update for capped media' {
        Mock Search-UpdateCatalog {
            @(
                [pscustomobject]@{ Title = '2025-10 Cumulative Update for Windows 10 Version 21H2 for x64-based Systems (KB5066791)'; LastUpdated = [datetime]'2025-10-14'; SizeMB = 700; Guid = 'a' }
                [pscustomobject]@{ Title = '2025-11 Cumulative Update for Windows 10 Version 21H2 for x64-based Systems (KB5068781)'; LastUpdated = [datetime]'2025-11-11'; SizeMB = 700; Guid = 'b' }
            )
        }
        $Entry = Get-CatalogLatestEntry -Query 'Cumulative Update' -NotAfter (Get-OfflineLcuCutoff -Build 19044)
        $Entry.Title | Should -Match 'KB5066791'
    }

    It 'passes over the February 2027 update for Windows Server 2016 media' {
        # Placeholder KB numbers: these updates have not been published yet.
        Mock Search-UpdateCatalog {
            @(
                [pscustomobject]@{ Title = '2027-01 Cumulative Update for Windows Server 2016 for x64-based Systems (KB5900001)'; LastUpdated = [datetime]'2027-01-12'; SizeMB = 1700; Guid = 'jan' }
                [pscustomobject]@{ Title = '2027-02 Cumulative Update for Windows Server 2016 for x64-based Systems (KB5900002)'; LastUpdated = [datetime]'2027-02-09'; SizeMB = 1700; Guid = 'feb' }
            )
        }
        $Entry = Get-CatalogLatestEntry -Query 'Cumulative Update' -NotAfter (Get-OfflineLcuCutoff -Build 14393 -Server $true)
        $Entry.Title | Should -Match 'KB5900001'
    }

    It 'passes over the November 2026 update for Windows 10 LTSB 2016 media but not for Server 2016' {
        Mock Search-UpdateCatalog {
            @(
                [pscustomobject]@{ Title = '2026-10 Cumulative Update for Windows 10 Version 1607 for x64-based Systems (KB5126868)'; LastUpdated = [datetime]'2026-10-13'; SizeMB = 1700; Guid = 'oct' }
                [pscustomobject]@{ Title = '2026-11 Cumulative Update for Windows 10 Version 1607 for x64-based Systems (KB5131291)'; LastUpdated = [datetime]'2026-11-10'; SizeMB = 1700; Guid = 'nov' }
            )
        }
        (Get-CatalogLatestEntry -Query 'Cumulative Update' -NotAfter (Get-OfflineLcuCutoff -Build 14393 -Server $false)).Title | Should -Match 'KB5126868'
        (Get-CatalogLatestEntry -Query 'Cumulative Update' -NotAfter (Get-OfflineLcuCutoff -Build 14393 -Server $true)).Title | Should -Match 'KB5131291'
    }

    It "searches again by month when the catalog's 25 newest results are all past the cap" {
        Mock Search-UpdateCatalog -ParameterFilter { $Query -notlike '2025-10 *' } {
            @([pscustomobject]@{ Title = '2026-10 Cumulative Update for Windows 10 Version 21H2 for x64-based Systems (KB5134125)'; LastUpdated = [datetime]'2026-10-26'; SizeMB = 700; Guid = 'new' })
        }
        Mock Search-UpdateCatalog -ParameterFilter { $Query -like '2025-10 *' } {
            @(
                [pscustomobject]@{ Title = '2025-10 Cumulative Update for Windows 10 Version 21H2 for x64-based Systems (KB5066791)'; LastUpdated = [datetime]'2025-10-14'; SizeMB = 700; Guid = 'oct' }
                [pscustomobject]@{ Title = '2025-11 Cumulative Update for Windows 10 Version 21H2 for x64-based Systems (KB5068781)'; LastUpdated = [datetime]'2025-11-11'; SizeMB = 700; Guid = 'nov' }
            )
        }
        $Entry = Get-CatalogLatestEntry -Query 'Cumulative Update for Windows 10 Version 21H2 for x64-based Systems' -NotAfter ([datetime]'2025-10-31')
        $Entry.Title | Should -Match 'KB5066791'
        Should -Invoke Search-UpdateCatalog -Times 1 -Exactly -ParameterFilter { $Query -eq '2025-10 Cumulative Update for Windows 10 Version 21H2 for x64-based Systems' }
    }

    It 'does not search again when the results already reach back past the cap' {
        Mock Search-UpdateCatalog { @([pscustomobject]@{ Title = 'x (KB1)'; LastUpdated = [datetime]'2025-09-09'; SizeMB = 1; Guid = 'sep' }) }
        @(Search-UpdateCatalogUpTo -Query 'q' -NotAfter ([datetime]'2025-10-31')).Count | Should -Be 1
        Should -Invoke Search-UpdateCatalog -Times 1 -Exactly
    }

    It 'keeps the Server and Dynamic Cumulative twins out of a client LCU search' {
        $script:EffectiveServer = $false
        $Exclude = Get-LcuTitleExclude
        '2025-10 Cumulative Update for Microsoft server operating system version 21H2 for x64-based Systems (KB5070884)' | Should -Match $Exclude
        '2025-10 Dynamic Cumulative Update for Windows 10 Version 21H2 for x64-based Systems (KB5066791)' | Should -Match $Exclude
        '2025-10 Cumulative Update for Windows 10 Version 21H2 for x64-based Systems (KB5066791)' | Should -Not -Match $Exclude
        $script:EffectiveServer = $true
        '2025-10 Cumulative Update for Microsoft server operating system version 21H2 for x64-based Systems (KB5070884)' | Should -Not -Match (Get-LcuTitleExclude)
        $script:EffectiveServer = $false
    }
}

Describe 'Telling the Dynamic Updates apart' {
    BeforeEach { $script:DynamicUpdateKindCache = @{} }

    It 'takes the kind from a Windows 11 title without reading the KB page' {
        Mock Invoke-WebRequest { throw 'should not be called' }
        Get-DynamicUpdateKind -Entry ([pscustomobject]@{ Title = '2026-10 Safe OS Dynamic Update for Windows 11, version 24H2 for x64-based Systems (KB5127654)' }) | Should -Be 'SafeOS'
        Get-DynamicUpdateKind -Entry ([pscustomobject]@{ Title = '2026-10 Setup Dynamic Update for Windows 11, version 24H2 for x64-based Systems (KB5127650)' }) | Should -Be 'Setup'
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }

    It "reads a plain Windows 10 title's kind off its catalog details page, once" {
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = '<span id="ScopedViewHandler_desc">ComponentUpdate:</span>' } }
        $Entry = [pscustomobject]@{ Title = '2025-07 Dynamic Update for Windows 10 Version 22H2 for x64-based Systems (KB5062691)'; Guid = 'safe-os' }
        Get-DynamicUpdateKind -Entry $Entry | Should -Be 'SafeOS'
        Get-DynamicUpdateKind -Entry $Entry | Should -Be 'SafeOS'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -like 'https://www.catalog.update.microsoft.com/ScopedViewInline.aspx?updateid=safe-os' }
    }

    It 'passes over an entry whose catalog details cannot be read or do not say' {
        Mock Invoke-WebRequest { throw 'unreachable' }
        Get-DynamicUpdateKind -Entry ([pscustomobject]@{ Title = '2025-07 Dynamic Update for Windows 10 Version 22H2 for x64-based Systems (KB5062682)'; Guid = 'a' }) | Should -BeNullOrEmpty
        Mock Invoke-WebRequest { [pscustomobject]@{ Content = '<span id="ScopedViewHandler_desc">Something else.</span>' } }
        Get-DynamicUpdateKind -Entry ([pscustomobject]@{ Title = '2025-07 Dynamic Update for Windows 10 Version 22H2 for x64-based Systems (KB5062682)'; Guid = 'b' }) | Should -BeNullOrEmpty
    }

    It 'picks the Safe OS update even when it is the smaller one of the month' {
        Mock Invoke-WebRequest -ParameterFilter { $Uri -like '*=kb5062691' } { [pscustomobject]@{ Content = '<span id="ScopedViewHandler_desc">ComponentUpdate:</span>' } }
        Mock Invoke-WebRequest -ParameterFilter { $Uri -like '*=kb5062682' } { [pscustomobject]@{ Content = '<span id="ScopedViewHandler_desc">SetupUpdate:</span>' } }
        $Candidates = @(
            [pscustomobject]@{ Title = '2025-07 Dynamic Update for Windows 10 Version 22H2 for x64-based Systems (KB5062682)'; LastUpdated = [datetime]'2025-07-08'; SizeMB = 21.6; Guid = 'kb5062682' }
            [pscustomobject]@{ Title = '2025-07 Dynamic Update for Windows 10 Version 22H2 for x64-based Systems (KB5062691)'; LastUpdated = [datetime]'2025-07-08'; SizeMB = 13.2; Guid = 'kb5062691' }
        )
        (Select-DynamicUpdateEntry -Candidates $Candidates -Kind 'SafeOS').Title | Should -Match 'KB5062691'
        (Select-DynamicUpdateEntry -Candidates $Candidates -Kind 'Setup').Title | Should -Match 'KB5062682'
    }

    It 'holds the search to the media product and architecture' {
        $Search = Get-DynamicUpdateSearch -Product 'Windows 10 Version 22H2' -CatalogArch 'x64'
        $Search.Query | Should -Be 'Dynamic Update Windows 10 Version 22H2 x64'
        '2025-10 Dynamic Update for Windows 10 Version 22H2 for x64-based Systems (KB5067017)' | Should -Match $Search.TitleInclude
        '2025-10 Safe OS Dynamic Update for Windows 11 Version 22H2 for x64-based Systems (KB5067019)' | Should -Not -Match $Search.TitleInclude
        '2025-10 Dynamic Update for Windows 10 Version 22H2 for ARM64-based Systems (KB5067017)' | Should -Not -Match $Search.TitleInclude
        '2025-10 Dynamic Cumulative Update for Windows 10 Version 22H2 for x64-based Systems (KB5066791)' | Should -Not -Match $Search.TitleInclude
        '2026-10 Dynamic Update for Microsoft server operating system version 21H2 for x64-based Systems (KB5126667)' | Should -Not -Match $Search.TitleInclude
        '2026-10 Safe OS Dynamic Update for Windows 11, version 24H2 for x64-based Systems (KB5127654)' | Should -Match (Get-DynamicUpdateSearch -Product 'Windows 11 Version 24H2' -CatalogArch 'x64').TitleInclude
    }
}

Describe 'Test-UpdatePackageFile' {
    BeforeAll {
        $script:Sample = Join-Path -Path $TestDrive -ChildPath 'sample.bin'
        Set-Content -LiteralPath $script:Sample -Value 'package contents'
        $script:SampleSha1 = (Get-FileHash -LiteralPath $script:Sample -Algorithm SHA1).Hash.ToLower()
    }

    It 'passes when the SHA-1 in the name matches' {
        $Path = Join-Path -Path $TestDrive -ChildPath "windows11.0-kb1-x64_$script:SampleSha1.msu"
        Copy-Item -LiteralPath $script:Sample -Destination $Path
        Test-UpdatePackageFile -Path $Path | Should -BeTrue
    }

    It 'fails when the SHA-1 in the name does not match' {
        $Path = Join-Path -Path $TestDrive -ChildPath ('windows11.0-kb2-x64_' + ('0' * 40) + '.cab')
        Copy-Item -LiteralPath $script:Sample -Destination $Path
        Test-UpdatePackageFile -Path $Path | Should -BeFalse
    }

    It 'passes an unsigned file whose name carries no hash' {
        $Path = Join-Path -Path $TestDrive -ChildPath 'plain.cab'
        Copy-Item -LiteralPath $script:Sample -Destination $Path
        Test-UpdatePackageFile -Path $Path | Should -BeTrue
    }
}

Describe 'Get-FileDownload' {
    BeforeEach {
        $script:Target = Join-Path -Path $TestDrive -ChildPath "$([guid]::NewGuid()).bin"
        Mock Start-BitsTransfer { throw 'BITS is unavailable' }
    }

    It 'gives the file its final name once complete' {
        Mock Invoke-WebRequest { Set-Content -LiteralPath $OutFile -Value 'done' }
        Get-FileDownload -Url 'https://example.test/a' -Destination $script:Target | Should -BeTrue
        Test-Path -LiteralPath $script:Target | Should -BeTrue
        Test-Path -LiteralPath "$script:Target.partial" | Should -BeFalse
    }

    It 'leaves nothing behind when a download dies partway' {
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value 'trunc'
            throw 'connection lost'
        }
        Get-FileDownload -Url 'https://example.test/a' -Destination $script:Target | Should -BeFalse
        Test-Path -LiteralPath $script:Target | Should -BeFalse
        Test-Path -LiteralPath "$script:Target.partial" | Should -BeFalse
    }
}

Describe 'Test-SameWriteTime' {
    BeforeAll {
        $script:WriteTime = [datetime]::new(2026, 10, 28, 17, 20, 29, [System.DateTimeKind]::Utc).AddTicks(801861)
    }

    It 'matches the time after a round trip through JSON' {
        # Windows PowerShell gives the string back and PowerShell 7 a DateTime, and both have to match.
        $Recorded = (@{ Time = $script:WriteTime.ToString('o') } | ConvertTo-Json | ConvertFrom-Json).Time
        Test-SameWriteTime -Recorded $Recorded -Actual $script:WriteTime | Should -BeTrue
    }

    It 'matches the recorded string and a DateTime' {
        Test-SameWriteTime -Recorded $script:WriteTime.ToString('o') -Actual $script:WriteTime | Should -BeTrue
        Test-SameWriteTime -Recorded $script:WriteTime -Actual $script:WriteTime | Should -BeTrue
    }

    It 'does not match a different time, even by a fraction of a second' {
        Test-SameWriteTime -Recorded $script:WriteTime.AddTicks(-801861).ToString('o') -Actual $script:WriteTime | Should -BeFalse
    }

    It 'does not match <Recorded>' -TestCases @(
        @{ Recorded = $null }
        @{ Recorded = '' }
        @{ Recorded = 'not a time' }
    ) {
        Test-SameWriteTime -Recorded $Recorded -Actual $script:WriteTime | Should -BeFalse
    }
}

Describe 'Reporting a DISM failure' {
    BeforeAll {
        # What DISM prints when a package fails. The line that explains it has neither "error" nor a code.
        $script:DismOutput = @(
            'Deployment Image Servicing and Management tool'
            'Version: 10.0.26100.1150'
            ''
            'Image Version: 10.0.22631.2428'
            ''
            'Processing 1 of 1 - Adding package Package_for_RollupFix~31bf3856ad364e35~amd64~~22621.6000.1.0'
            '[==========================100.0%==========================]'
            'An error occurred - Package_for_RollupFix Error: 0x800f0922'
            ''
            'Error: 0x800f0922'
            ''
            'The specified package is not applicable to this image.'
            ''
            'The DISM log file can be found at C:\Windows\Logs\DISM\dism.log'
        )
    }

    It 'takes the code from DISM''s Error line' {
        Get-DismErrorCode -Output $script:DismOutput -ExitCode 1 | Should -Be '0x800F0922'
    }

    It 'falls back to the exit code, written as hex' {
        Get-DismErrorCode -Output @('nothing useful') -ExitCode -2146498530 | Should -Be '0x800F081E'
    }

    It 'explains a known code whatever its case' {
        Get-DismErrorMeaning -Code '0x800f0922' | Should -Not -BeNullOrEmpty
        Get-DismErrorMeaning -Code '0x80070070' | Should -Match 'disk space'
    }

    It 'returns nothing for an unknown code' {
        Get-DismErrorMeaning -Code '0x12345678' | Should -BeNullOrEmpty
    }

    It 'keeps DISM''s explanation and drops the banner, progress bar and blank lines' {
        $Message = @(Get-DismMessage -Output $script:DismOutput)
        $Message | Should -Contain 'The specified package is not applicable to this image.'
        $Message | Should -Contain 'Error: 0x800f0922'
        $Message | Where-Object { $_ -match '^(Deployment Image|Version:|Image Version:|\[|The DISM log file)' } | Should -BeNullOrEmpty
        $Message | Where-Object { -not $_ } | Should -BeNullOrEmpty
    }

    It 'reads only the Error lines from a DISM log, without their timestamps' {
        $Log = Join-Path -Path $TestDrive -ChildPath 'dism.log'
        Set-Content -LiteralPath $Log -Value @(
            '2026-11-02 20:51:17, Info                  DISM   DISM Package Manager: Processing the package'
            '2026-11-02 20:51:18, Error                 CBS    Failed to install the package. [HRESULT = 0x800f0922]'
            '2026-11-02 20:51:18, Error                 DISM   DISM Package Manager: Failed while processing command add-package. hr:0x800f0922'
        )
        $Errors = @(Get-DismLogError -Path $Log)
        $Errors.Count | Should -Be 2
        $Errors[0] | Should -Be 'CBS Failed to install the package. [HRESULT = 0x800f0922]'
    }

    It 'returns nothing when the DISM log is missing' {
        @(Get-DismLogError -Path (Join-Path -Path $TestDrive -ChildPath 'missing.log')).Count | Should -Be 0
    }

    It 'writes a negative exit code as hex and leaves the others alone' {
        Format-ExitCode -Code -2146498525 | Should -Be '0x800F0823'
        Format-ExitCode -Code 3010 | Should -Be '3010'
    }

    It 'spots an image DISM says to discard, from its console output' {
        $Output = @('The specified image is no longer serviceable and may be corrupted.', 'Discard the modified image and start again.', 'Error: 0x80073713')
        Test-DismImageUnserviceable -Output $Output | Should -BeTrue
    }

    It 'spots an image DISM says to discard, from its log alone' {
        $Log = Join-Path -Path $TestDrive -ChildPath 'discard.log'
        Set-Content -LiteralPath $Log -Value '2026-11-07 11:42:23, Error                 DISM   DISM Package Manager: PID=4936 TID=9320 Discard this Windows image and try the operation again on a new Windows image. - GetCbsErrorMsg'
        Test-DismImageUnserviceable -Output @('Error: 0x800f0830') -LogPath $Log | Should -BeTrue
    }

    It "spots the ESU step refusing an offline image, logged as Info well before DISM's errors" {
        $Log = Join-Path -Path $TestDrive -ChildPath 'esu.log'
        Set-Content -LiteralPath $Log -Value @(
            '2026-11-07 12:47:11, Info                  CSI    00000002 ESU: Offline is not supported HRESULT_FROM_WIN32(1625).'
            '2026-11-07 12:47:38, Error                 DISM   DISM Package Manager: PID=8452 TID=9036 Discard this Windows image and try the operation again on a new Windows image. - GetCbsErrorMsg'
        )
        Test-DismEsuOfflineRefusal -LogPath $Log | Should -BeTrue
        Test-DismEsuOfflineRefusal -LogPath (Join-Path -Path $TestDrive -ChildPath 'discard.log') | Should -BeFalse
        Test-DismEsuOfflineRefusal -LogPath (Join-Path -Path $TestDrive -ChildPath 'missing.log') | Should -BeFalse
    }

    It 'does not treat an ordinary failure as unserviceable' {
        Test-DismImageUnserviceable -Output $script:DismOutput -LogPath (Join-Path -Path $TestDrive -ChildPath 'missing.log') | Should -BeFalse
    }
}

# Real update packages are hundreds of megabytes, so these are built with makecab to the same layout: an .msu is a
# cabinet of cabinets, and each package cabinet carries an update.mum naming the package.
Describe 'Servicing stack packages' {
    BeforeAll {
        function New-TestCabinet {
            param([string]$Path, [string[]]$Files)
            $Ddf = "$Path.ddf"
            Set-Content -LiteralPath $Ddf -Value (@(
                    ".Set CabinetNameTemplate=$(Split-Path -Leaf $Path)", ".Set DiskDirectoryTemplate=$(Split-Path -Parent $Path)",
                    '.Set Cabinet=on', '.Set Compress=on', '.Set RptFileName=nul', '.Set InfFileName=nul'
                ) + @($Files | ForEach-Object { "`"$_`"" }))
            makecab.exe /F $Ddf | Out-Null
            Remove-Item -LiteralPath $Ddf
        }
        $script:Pkg = Join-Path -Path $TestDrive -ChildPath 'packages'
        New-Item -ItemType Directory -Path $script:Pkg | Out-Null
        $Mum = Join-Path -Path $script:Pkg -ChildPath 'update.mum'
        Set-Content -LiteralPath (Join-Path $script:Pkg 'WSUSSCAN.cab') -Value 'x'

        Set-Content -LiteralPath $Mum -Value '<assembly><assemblyIdentity name="Package_for_ServicingStack_1161" /></assembly>'
        New-TestCabinet -Path (Join-Path $script:Pkg 'Windows10.0-KB5005260-x64.cab') -Files $Mum
        New-TestCabinet -Path (Join-Path $script:Pkg 'windows10.0-kb5005260-x64.msu') -Files (Join-Path $script:Pkg 'Windows10.0-KB5005260-x64.cab'), (Join-Path $script:Pkg 'WSUSSCAN.cab')
        Copy-Item -LiteralPath (Join-Path $script:Pkg 'Windows10.0-KB5005260-x64.cab') -Destination (Join-Path $script:Pkg 'SSU-19041.7801-x64.cab')

        Set-Content -LiteralPath $Mum -Value '<assembly><assemblyIdentity name="Package_for_RollupFix" /></assembly>'
        New-TestCabinet -Path (Join-Path $script:Pkg 'Windows10.0-KB5134125-x64.cab') -Files $Mum
        New-TestCabinet -Path (Join-Path $script:Pkg 'windows10.0-kb5134125-x64.msu') -Files (Join-Path $script:Pkg 'SSU-19041.7801-x64.cab'), (Join-Path $script:Pkg 'Windows10.0-KB5134125-x64.cab'), (Join-Path $script:Pkg 'WSUSSCAN.cab')
        New-TestCabinet -Path (Join-Path $script:Pkg 'windows10.0-kb5127683-x64-ndp48.msu') -Files (Join-Path $script:Pkg 'Windows10.0-KB5134125-x64.cab')
    }

    It 'lists the files inside an .msu' {
        Get-CabFileList -Path (Join-Path $script:Pkg 'windows10.0-kb5134125-x64.msu') | Should -Be @('SSU-19041.7801-x64.cab', 'Windows10.0-KB5134125-x64.cab', 'WSUSSCAN.cab')
    }

    It 'pulls out only the servicing stack from a combined update' {
        $Out = Join-Path -Path $TestDrive -ChildPath 'bundled'
        $Stack = Expand-ServicingStack -PackagePath (Join-Path $script:Pkg 'windows10.0-kb5134125-x64.msu') -Destination $Out
        $Stack.Name | Should -Be 'SSU-19041.7801-x64.cab'
        @(Get-ChildItem -LiteralPath $Out).Count | Should -Be 1
    }

    It 'returns nothing for an update that bundles no servicing stack' {
        Expand-ServicingStack -PackagePath (Join-Path $script:Pkg 'windows10.0-kb5127683-x64-ndp48.msu') -Destination (Join-Path $TestDrive 'none') | Should -BeNullOrEmpty
    }

    It 'recognises a standalone servicing stack update as <Name>' -TestCases @(
        @{ Name = 'windows10.0-kb5005260-x64.msu' }
        @{ Name = 'SSU-19041.7801-x64.cab' }
    ) {
        Test-StandaloneServicingStack -Path (Join-Path $script:Pkg $Name) -WorkDir $TestDrive | Should -BeTrue
    }

    It 'does not mistake <Name> for one' -TestCases @(
        @{ Name = 'windows10.0-kb5134125-x64.msu' }
        @{ Name = 'Windows10.0-KB5134125-x64.cab' }
        @{ Name = 'windows10.0-kb5127683-x64-ndp48.msu' }
    ) {
        Test-StandaloneServicingStack -Path (Join-Path $script:Pkg $Name) -WorkDir $TestDrive | Should -BeFalse
        @(Get-ChildItem -LiteralPath $TestDrive -Directory -Filter 'ssucheck_*').Count | Should -Be 0
    }

    It 'saves a failed package''s log under the KB and the image' {
        $LogDir = Join-Path -Path $TestDrive -ChildPath 'Logs'
        $LogStamp = '2026-11-02_20-50-53'
        $Source = Join-Path -Path $TestDrive -ChildPath 'pkg.log'
        Set-Content -LiteralPath $Source -Value 'log'
        $Package = 'windows11.0-kb5134130-x64_0e59d2f988a5422dfb489e97faed3b3835fc7568.msu'
        $First = Save-DismLog -Path $Source -Package $Package -ImageLabel 'install.wim index 1 (Windows 11 Pro)'
        Split-Path -Leaf $First | Should -Be 'KB5134130_install.wim_index_1_(Windows_11_Pro).log'
        Split-Path -Leaf (Split-Path -Parent $First) | Should -Be 'Windows-ISO-Updater_2026-11-02_20-50-53_DISM'
        $Second = Save-DismLog -Path $Source -Package $Package -ImageLabel 'install.wim index 1 (Windows 11 Pro)'
        Split-Path -Leaf $Second | Should -Be 'KB5134130_install.wim_index_1_(Windows_11_Pro)_2.log'
    }
}

Describe 'Get-PatchTuesdayStart' {
    It 'returns a time of day' {
        $Start = Get-PatchTuesdayStart
        $Start.TimeOfDay | Should -BeOfType [timespan]
        $Start.CrossesMidnight | Should -BeOfType [bool]
    }
}

Describe 'Get-DismPercent' {
    It 'reads <Expected> from <Line>' -TestCases @(
        @{ Line = '[=                          2.0%                           ]'; Expected = 2 }
        @{ Line = '[==========================100.0%==========================]'; Expected = 100 }
        @{ Line = '[===========                47,5%                          ]'; Expected = 47 }
        @{ Line = '  [====  10%  ]  '; Expected = 10 }
    ) {
        Get-DismPercent -Line $Line | Should -Be $Expected
    }

    It 'ignores <Line>' -TestCases @(
        @{ Line = 'The operation completed successfully.' }
        @{ Line = 'Image Version: 10.0.26100.1' }
        @{ Line = 'Free space is 15% of the disk [warning]' }
        @{ Line = '' }
    ) {
        Get-DismPercent -Line $Line | Should -BeNullOrEmpty
    }
}

Describe 'Get-WinHttpProxy' {
    BeforeAll {
        # The layout "netsh winhttp set proxy" writes: version, counter, flags, then a length-prefixed proxy and bypass list.
        function New-WinHttpSettings {
            param([string]$Proxy, [string]$Bypass = '')
            $Bytes = [System.Collections.Generic.List[byte]]::new()
            $Bytes.AddRange([System.BitConverter]::GetBytes([int]0x28))
            $Bytes.AddRange([System.BitConverter]::GetBytes([int]0))
            $Bytes.AddRange([System.BitConverter]::GetBytes([int]$(if ($Proxy) { 3 } else { 1 })))
            $Bytes.AddRange([System.BitConverter]::GetBytes([int]$Proxy.Length))
            $Bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes($Proxy))
            $Bytes.AddRange([System.BitConverter]::GetBytes([int]$Bypass.Length))
            $Bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes($Bypass))
            return , $Bytes.ToArray()
        }
    }

    It 'reads the proxy server' {
        Get-WinHttpProxy -Settings (New-WinHttpSettings -Proxy 'proxy.example.test:8080' -Bypass '<local>') | Should -Be 'proxy.example.test:8080'
    }

    It 'returns nothing for a direct connection' {
        Get-WinHttpProxy -Settings (New-WinHttpSettings -Proxy '') | Should -BeNullOrEmpty
    }

    It 'returns nothing for a missing or damaged value' {
        Get-WinHttpProxy -Settings $null | Should -BeNullOrEmpty
        Get-WinHttpProxy -Settings ([byte[]](1, 2, 3)) | Should -BeNullOrEmpty
        $Damaged = New-WinHttpSettings -Proxy 'proxy:8080'
        Get-WinHttpProxy -Settings $Damaged[0..17] | Should -BeNullOrEmpty
    }
}

Describe 'Test-VirtualMachineModel' {
    It 'recognises <Manufacturer> <Model>' -TestCases @(
        @{ Manufacturer = 'Microsoft Corporation'; Model = 'Virtual Machine' }
        @{ Manufacturer = 'VMware, Inc.'; Model = 'VMware20,1' }
        @{ Manufacturer = 'innotek GmbH'; Model = 'VirtualBox' }
        @{ Manufacturer = 'QEMU'; Model = 'Standard PC (Q35 + ICH9, 2009)' }
        @{ Manufacturer = 'Amazon EC2'; Model = 't3.large' }
    ) {
        Test-VirtualMachineModel -Manufacturer $Manufacturer -Model $Model | Should -BeTrue
    }

    It 'leaves <Manufacturer> <Model> alone' -TestCases @(
        @{ Manufacturer = 'Dell Inc.'; Model = 'OptiPlex 7090' }
        @{ Manufacturer = 'Microsoft Corporation'; Model = 'Surface Laptop 5' }
        @{ Manufacturer = 'ASUS'; Model = 'System Product Name' }
    ) {
        Test-VirtualMachineModel -Manufacturer $Manufacturer -Model $Model | Should -BeFalse
    }
}

Describe 'Format-Uptime' {
    It 'shows <Expected>' -TestCases @(
        @{ Uptime = [TimeSpan]::new(3, 4, 30, 0); Expected = '3 days 4 hours' }
        @{ Uptime = [TimeSpan]::new(1, 1, 0, 0); Expected = '1 day 1 hour' }
        @{ Uptime = [TimeSpan]::new(0, 5, 12, 0); Expected = '5 hours 12 minutes' }
        @{ Uptime = [TimeSpan]::new(0, 1, 1, 0); Expected = '1 hour 1 minute' }
        @{ Uptime = [TimeSpan]::new(0, 0, 12, 40); Expected = '12 minutes' }
        @{ Uptime = [TimeSpan]::new(0, 0, 0, 30); Expected = '0 minutes' }
    ) {
        Format-Uptime -Uptime $Uptime | Should -Be $Expected
    }
}

Describe 'Format-Gigabytes' {
    It 'shows <Expected> for <Bytes> bytes' -TestCases @(
        @{ Bytes = 1.5GB; Expected = '1.5 GB' }
        @{ Bytes = 63.7GB; Expected = '63.7 GB' }
        @{ Bytes = 476.9GB; Expected = '477 GB' }
    ) {
        Format-Gigabytes -Bytes $Bytes | Should -Be $Expected
    }
}

Describe 'Test-PathInList' {
    It 'finds the working folder whatever its case or trailing backslash' {
        Test-PathInList -List @('D:\Other', 'c:\wiso-work\') -Path 'C:\WISO-Work' | Should -BeTrue
    }

    It 'does not take a folder whose name only starts the same' {
        Test-PathInList -List @('C:\WISO-Work2', 'C:\WISO-Work\Mount') -Path 'C:\WISO-Work' | Should -BeFalse
    }

    It 'copes with an empty exclusion list' {
        Test-PathInList -List $null -Path 'C:\WISO-Work' | Should -BeFalse
    }
}

Describe 'Test-BitsUsable' {
    It 'allows a signed-in user' {
        Test-BitsUsable -UserSid 'S-1-5-21-1-2-3-1001' -GroupSids @('S-1-1-0', 'S-1-5-4', 'S-1-5-11') | Should -BeTrue
    }

    It 'allows <Name>, whose jobs run without anyone signed in' -TestCases @(
        @{ Name = 'SYSTEM'; Sid = 'S-1-5-18' }
        @{ Name = 'LOCAL SERVICE'; Sid = 'S-1-5-19' }
        @{ Name = 'NETWORK SERVICE'; Sid = 'S-1-5-20' }
    ) {
        Test-BitsUsable -UserSid $Sid -GroupSids @('S-1-5-6') | Should -BeTrue
    }

    It 'refuses a scheduled task running as a user who is not signed in' {
        Test-BitsUsable -UserSid 'S-1-5-21-1-2-3-1001' -GroupSids @('S-1-1-0', 'S-1-5-3', 'S-1-5-11') | Should -BeFalse
    }
}

Describe 'Get-RobocopyPercent' {
    It 'reads <Expected> from <Line>' -TestCases @(
        @{ Line = '  0.1%'; Expected = 0 }
        @{ Line = ' 47.5%'; Expected = 47 }
        @{ Line = ' 12,5%'; Expected = 12 }
        @{ Line = '100%'; Expected = 100 }
    ) {
        Get-RobocopyPercent -Line $Line | Should -Be $Expected
    }

    It 'ignores <Line>' -TestCases @(
        @{ Line = "`t    New File  `t`t 800.0 m`tC:\src\big.bin" }
        @{ Line = '[====   10.0%   ]' }
        @{ Line = '' }
    ) {
        Get-RobocopyPercent -Line $Line | Should -BeNullOrEmpty
    }
}

Describe 'Format-ProgressLine' {
    It 'fills the bar in proportion to the percentage' {
        $Line = Format-ProgressLine -Percent 50 -Detail '2m 13s' -Width 120 -Indent 4
        $Line | Should -Be ('    [' + ('#' * 20) + ('-' * 20) + ']  50%  2m 13s')
    }

    It 'draws the bar with the characters it is given' {
        $Line = Format-ProgressLine -Percent 25 -Detail 'x' -Width 120 -Fill ([string][char]0x2588) -Empty ([string][char]0x2591)
        $Line | Should -Be ('[' + ([string][char]0x2588 * 10) + ([string][char]0x2591 * 30) + ']  25%  x')
    }

    It 'never reaches the last column, whatever the width' {
        foreach ($Width in 20, 30, 40, 60, 80, 200) {
            foreach ($Percent in 0, 37, 100) {
                $Line = Format-ProgressLine -Percent $Percent -Detail '6.84 of 6.84 GB, 112 MB/s' -Width $Width -Indent 28
                $Line.Length | Should -BeLessThan $Width
            }
        }
    }

    It 'shows the detail alone when there is no percentage' {
        Format-ProgressLine -Percent -1 -Detail 'Writing the image: 1.24 GB so far (2m 10s)' -Width 120 -Indent 4 |
            Should -Be '    Writing the image: 1.24 GB so far (2m 10s)'
    }

    It 'keeps a detail-only line out of the last column' {
        $Line = Format-ProgressLine -Percent -1 -Detail ('x' * 60) -Width 50 -Indent 26
        $Line.Length | Should -BeLessThan 50
    }

    It 'drops the indent on a narrow console rather than squeezing the bar to nothing' {
        $Line = Format-ProgressLine -Percent 10 -Detail '5.0s' -Width 40 -Indent 28
        $Line | Should -Match '^\[[#-]{10,}\]'
    }
}

Describe 'Format-ByteProgress' {
    It 'shows gigabytes for a large transfer' {
        Format-ByteProgress -Done 1.5GB -Total 6GB -Elapsed ([TimeSpan]::FromSeconds(30)) | Should -Be '1.50 of 6.00 GB, 51 MB/s'
    }

    It 'shows megabytes for a small transfer' {
        Format-ByteProgress -Done 100MB -Total 400MB -Elapsed ([TimeSpan]::FromSeconds(10)) | Should -Be '100 of 400 MB, 10 MB/s'
    }

    It 'leaves the speed out until a second has passed' {
        Format-ByteProgress -Done 1MB -Total 400MB -Elapsed ([TimeSpan]::FromMilliseconds(200)) | Should -Be '1 of 400 MB'
    }
}

Describe 'Format-WrappedText' {
    It 'leaves a line that fits alone' {
        $Lines = @(Format-WrappedText -Text 'short line' -Width 40 -Indent 4)
        $Lines | Should -Be @('short line')
    }

    It 'does not wrap when the width is unknown' {
        $Text = 'x ' * 200
        @(Format-WrappedText -Text $Text -Width 0) | Should -Be @($Text)
    }

    It 'breaks between words and indents the continuation' {
        $Lines = @(Format-WrappedText -Text '[stamp] one two three four five' -Width 20 -Indent 8)
        $Lines | Should -Be @('[stamp] one two', '        three four', '        five')
    }

    It 'breaks a path after a separator' {
        $Lines = @(Format-WrappedText -Text 'saved to C:\Work\Output\image.iso' -Width 22 -Indent 3)
        $Lines[0] | Should -Be 'saved to'
        $Lines[1] | Should -Be '   C:\Work\Output\'
        $Lines[2] | Should -Be '   image.iso'
    }

    It 'cuts a word only when it is wider than the console' {
        $Lines = @(Format-WrappedText -Text ('a' * 25) -Width 10)
        $Lines | Should -Be @(('a' * 10), ('a' * 10), ('a' * 5))
    }

    It 'drops an indent that would leave too little room' {
        $Lines = @(Format-WrappedText -Text '[a long timestamp] word word word' -Width 24 -Indent 19)
        $Lines | Should -Be @('[a long timestamp] word', 'word word')
    }

    It 'never writes a line wider than the console, and loses no words' {
        $Text = '[09:13:38] Keeping only the Enterprise, Pro and Home editions to speed up the build: C:\WISO-Work\Output\Win11_25H2_Pro_x64_en-US_26200.7019.iso'
        foreach ($Width in 30, 47, 80, 100) {
            $Lines = @(Format-WrappedText -Text $Text -Width $Width -Indent 11)
            $Lines | ForEach-Object { $_.Length | Should -BeLessOrEqual $Width }
            (($Lines | ForEach-Object { $_.Trim() }) -join '') -replace '\s', '' | Should -Be ($Text -replace '\s', '')
        }
    }
}

Describe 'Select-DefaultEditions' {
    It 'keeps Enterprise, Pro and Home, highest tier first' {
        $Images = New-EditionList 'Windows 11 Home', 'Windows 11 Home N', 'Windows 11 Home Single Language', 'Windows 11 Education', 'Windows 11 Pro', 'Windows 11 Pro N', 'Windows 11 Pro Education', 'Windows 11 Pro for Workstations', 'Windows 11 Enterprise'
        Select-DefaultEditions -Images $Images | Should -Be @(9, 5, 1)
    }

    It 'keeps only the tiers the media carries' {
        Select-DefaultEditions -Images (New-EditionList 'Windows 11 Education', 'Windows 11 Pro') | Should -Be @(2)
    }

    It 'still keeps something when no tier matches' {
        Select-DefaultEditions -Images (New-EditionList 'Windows 11 Education') | Should -Be @(1)
    }

    It 'prefers Standard with the Desktop Experience on Server media' {
        $Images = New-EditionList 'Windows Server 2025 Standard', 'Windows Server 2025 Standard (Desktop Experience)', 'Windows Server 2025 Datacenter', 'Windows Server 2025 Datacenter (Desktop Experience)'
        Select-DefaultEditions -Images $Images -ServerMedia | Should -Be @(2)
    }
}

Describe 'Resolve-EditionIndexes' {
    BeforeAll {
        $script:Images = New-EditionList 'Windows 11 Home', 'Windows 11 Pro', 'Windows 11 Pro N'
    }

    It 'splits a comma-separated token' {
        Resolve-EditionIndexes -Images $script:Images -Tokens '1,3' | Should -Be @(1, 3)
    }

    It 'prefers an exact name over a partial match' {
        Resolve-EditionIndexes -Images $script:Images -Tokens 'Windows 11 Pro' | Should -Be @(2)
    }

    It 'reports what it could not match' {
        $Unmatched = $null
        Resolve-EditionIndexes -Images $script:Images -Tokens 'Home,Ultimate' -Unmatched ([ref]$Unmatched) | Should -Be @(1)
        @($Unmatched) | Should -Be @('Ultimate')
    }
}

Describe 'Add-UpdateGroup' {
    BeforeAll {
        # DISM is never run here: Invoke-Dism stands in, ending each call however the test says.
        function Invoke-Dism { param($ArgumentList) $global:LASTEXITCODE = $script:FakeExit; return $script:FakeOutput }
        function Add-ServicingResult { param($Image, $Package, $Result, $Detail, $Checkpoints) $script:Results.Add([pscustomobject]@{ Package = $Package; Result = $Result; Detail = $Detail }) }
        function Get-ConsoleWidth { 0 }
        function Write-HostLog { param($Message, $ForegroundColor) }
        function Start-Sleep { param($Seconds) }
        function Save-DismLog { param($Path, $Package, $ImageLabel) }
        $script:WorkRoot = $TestDrive
        $script:Lcu = @((Join-Path $TestDrive 'windows11.0-kb5043080-x64.msu'), (Join-Path $TestDrive 'windows11.0-kb5143579-x64.msu'))
        foreach ($File in $script:Lcu) { Set-Content -LiteralPath $File -Value 'x' }
    }

    BeforeEach {
        $script:Results = New-Object System.Collections.Generic.List[object]
        $script:ImageUnserviceable = $false
        # What DISM prints when the combined update goes into WinRE: the stack lands and the rest does not apply.
        $script:FakeOutput = @('Processing 1 of 1 - Adding package Package_for_RollupFix', 'Error: 0x8007007e', 'The specified module could not be found.')
        $script:FakeExit = -2147024770
    }

    It 'counts an accepted error code as applied, with the detail it is given' {
        Add-UpdateGroup -MountDir $TestDrive -Group $script:Lcu -ImageLabel 'winre.wim' -AcceptErrorCode '0x8007007E' -AcceptedDetail 'Servicing stack brought forward' | Should -BeTrue
        $script:Results.Count | Should -Be 1
        $script:Results[0].Result | Should -Be 'Applied'
        $script:Results[0].Package | Should -Be 'windows11.0-kb5143579-x64.msu'
        $script:Results[0].Detail | Should -Be 'Servicing stack brought forward'
    }

    It 'still fails on that error code when it is not accepted' {
        Add-UpdateGroup -MountDir $TestDrive -Group $script:Lcu -ImageLabel 'install.wim' | Should -BeFalse
        $script:Results[-1].Result | Should -Be 'Failed'
        $script:Results[-1].Detail | Should -Match '0x8007007E'
    }

    It 'does not accept a different error code' {
        $script:FakeOutput = @('Error: 0x80070228')
        $script:FakeExit = -2147024344
        Add-UpdateGroup -MountDir $TestDrive -Group $script:Lcu -ImageLabel 'winre.wim' -AcceptErrorCode '0x8007007E' | Should -BeFalse
        $script:Results[-1].Result | Should -Be 'Failed'
    }
}

Describe 'Remove-ImageResidue without -StripImageResidue' {
    BeforeAll {
        function Write-CMTraceLog { param($Message, $Type, $Component, $Line) $script:Logged.Add($Message) }
        function Write-HostTimestamp { param($Message, $ForegroundColor) $script:Console.Add($Message) }
        $script:StripImageResidue = $false
    }

    BeforeEach {
        $script:Logged = New-Object System.Collections.Generic.List[string]
        $script:Console = New-Object System.Collections.Generic.List[string]
        $script:Mount = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:Mount 'Windows\Logs\CBS') -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $script:Mount 'Windows\Logs\CBS\CBS.log'), (New-Object byte[] (2MB)))
    }

    It 'leaves the residue alone and logs what it measured, without a console line' {
        Remove-ImageResidue -MountDir $script:Mount
        Test-Path (Join-Path $script:Mount 'Windows\Logs\CBS\CBS.log') | Should -BeTrue
        $script:Console.Count | Should -Be 0
        $script:Logged.Count | Should -Be 1
        $script:Logged[0] | Should -Match 'Servicing residue left in place: 2 MB \(Windows\\Logs\\CBS 2\.0 MB\)'
    }

    It 'still warns on the console about leftovers clean media never has' {
        New-Item -ItemType Directory -Path (Join-Path $script:Mount 'Windows.old') | Out-Null
        Remove-ImageResidue -MountDir $script:Mount
        $script:Console.Count | Should -Be 1
        $script:Console[0] | Should -Match 'Windows\.old'
        Test-Path (Join-Path $script:Mount 'Windows.old') | Should -BeTrue
    }
}

Describe 'Sync-SetupEngine' {
    BeforeAll {
        # Each fake binary holds its own version as text, which the stand-in reader returns.
        $script:ReadVersion = { param($Path) [version](Get-Content -LiteralPath $Path -Raw).Trim() }
        function New-FakeFile { param($Root, $Relative, $Version) $Path = Join-Path $Root $Relative; New-Item -ItemType Directory -Path (Split-Path $Path) -Force | Out-Null; Set-Content -LiteralPath $Path -Value $Version -NoNewline }
    }

    BeforeEach {
        $script:Boot = Join-Path $TestDrive "boot_$([guid]::NewGuid().ToString('N'))"
        $script:Media = Join-Path $TestDrive "media_$([guid]::NewGuid().ToString('N'))"
        # December 2026: boot.wim at 10251, the media's engine from October's Setup DU at 9685.
        New-FakeFile $script:Boot 'SetupHost.exe' '10.0.26100.10251'
        New-FakeFile $script:Boot 'SetupCore.dll' '10.0.26100.10251'
        New-FakeFile $script:Boot 'en-us\SetupCore.dll.mui' '10.0.26100.10251'
        New-FakeFile $script:Boot 'wimgapi.dll' '10.0.26100.10251'
        New-FakeFile $script:Media 'SetupHost.exe' '10.0.26100.9685'
        New-FakeFile $script:Media 'SetupCore.dll' '10.0.26100.9685'
        New-FakeFile $script:Media 'en-us\SetupCore.dll.mui' '10.0.26100.9685'
        New-FakeFile $script:Media 'Facilitator.dll' '10.0.26100.9685'
    }

    It 'brings every older engine file up to boot.wim''s build, resource files included' {
        $Replaced = Sync-SetupEngine -From $script:Boot -To $script:Media -GetVersion $script:ReadVersion
        $Replaced | Sort-Object | Should -Be @('en-us\SetupCore.dll.mui', 'SetupCore.dll', 'SetupHost.exe')
        Get-Content (Join-Path $script:Media 'SetupHost.exe') -Raw | Should -Be '10.0.26100.10251'
        Get-Content (Join-Path $script:Media 'en-us\SetupCore.dll.mui') -Raw | Should -Be '10.0.26100.10251'
    }

    It 'adds nothing the media does not have, and leaves files only the media has alone' {
        Sync-SetupEngine -From $script:Boot -To $script:Media -GetVersion $script:ReadVersion | Out-Null
        Test-Path (Join-Path $script:Media 'wimgapi.dll') | Should -BeFalse
        Get-Content (Join-Path $script:Media 'Facilitator.dll') -Raw | Should -Be '10.0.26100.9685'
    }

    It 'changes nothing when a same-month Setup DU already matches boot.wim' {
        New-FakeFile $script:Media 'SetupHost.exe' '10.0.26100.10251'
        New-FakeFile $script:Media 'SetupCore.dll' '10.0.26100.10251'
        New-FakeFile $script:Media 'en-us\SetupCore.dll.mui' '10.0.26100.10251'
        @(Sync-SetupEngine -From $script:Boot -To $script:Media -GetVersion $script:ReadVersion).Count | Should -Be 0
    }

    It 'never downgrades a newer file on the media' {
        New-FakeFile $script:Media 'SetupCore.dll' '10.0.26100.10300'
        Sync-SetupEngine -From $script:Boot -To $script:Media -GetVersion $script:ReadVersion | Should -Not -Contain 'SetupCore.dll'
        Get-Content (Join-Path $script:Media 'SetupCore.dll') -Raw | Should -Be '10.0.26100.10300'
    }
}

Describe 'Test-NewerFileVersion' {
    It 'is true only for a strictly newer version' {
        Test-NewerFileVersion -Source '10.0.26100.10251' -Destination '10.0.26100.9685' | Should -BeTrue
        Test-NewerFileVersion -Source '10.0.26100.10251' -Destination '10.0.26100.10251' | Should -BeFalse
        Test-NewerFileVersion -Source '10.0.26100.9685' -Destination '10.0.26100.10251' | Should -BeFalse
    }

    It 'goes by build and revision, so SetupPlatform''s feature level cannot hide a newer build' {
        Test-NewerFileVersion -Source '1.99.26100.10251' -Destination '1.100.26100.9685' | Should -BeTrue
        Test-NewerFileVersion -Source '1.100.26100.9685' -Destination '1.99.26100.10251' | Should -BeFalse
    }

    It 'never replaces a file with an older build, whatever its revision' {
        Test-NewerFileVersion -Source '10.0.20348.4000' -Destination '10.0.26100.1' | Should -BeFalse
    }

    It 'never replaces a file with no version to compare' {
        Test-NewerFileVersion -Source '10.0.26100.10251' -Destination $null | Should -BeFalse
        Test-NewerFileVersion -Source $null -Destination '10.0.26100.9685' | Should -BeFalse
    }
}

Describe 'Test-SetupHostFitsEngine' {
    It 'lets boot.wim''s setuphost.exe in when it is the same build as the Setup engine' {
        Test-SetupHostFitsEngine -SetupHost '10.0.26100.10251' -Engine '10.0.26100.10251' | Should -BeTrue
    }

    It 'keeps it out when the Setup Dynamic Update is older than the cumulative update' {
        # December 2026: no December Setup DU, so October's engine (9685) met December's boot.wim (10251).
        Test-SetupHostFitsEngine -SetupHost '10.0.26100.10251' -Engine '10.0.26100.9685' | Should -BeFalse
    }

    It 'falls back to copying it when there is no engine to compare against' {
        Test-SetupHostFitsEngine -SetupHost '10.0.26100.10251' -Engine $null | Should -BeTrue
    }
}

Describe 'Get-LiveFileLength' {
    It 'reads the size of a file another handle is still writing' {
        $Path = Join-Path $TestDrive 'live.log'
        $Writer = [System.IO.File]::Open($Path, 'Create', 'Write', 'ReadWrite')
        try {
            $Writer.Write([byte[]](1..10), 0, 10); $Writer.Flush()
            Get-LiveFileLength -Path $Path | Should -Be 10
            $Writer.Write([byte[]](1..5), 0, 5); $Writer.Flush()
            Get-LiveFileLength -Path $Path | Should -Be 15
        }
        finally { $Writer.Dispose() }
    }

    It 'returns -1 for a file that is not there' {
        Get-LiveFileLength -Path (Join-Path $TestDrive 'missing.log') | Should -Be -1
    }
}

Describe 'Format-DismProgressDetail' {
    It 'says it is working before DISM shows a percentage' {
        Format-DismProgressDetail -Percent -1 -Elapsed ([TimeSpan]::FromSeconds(12.7)) -Unchanged 0 | Should -Be 'Working (12.0s)'
    }

    It 'shows only the time while the percentage is moving' {
        Format-DismProgressDetail -Percent 40 -Elapsed ([TimeSpan]::FromSeconds(95)) -Unchanged ([TimeSpan]::FromSeconds(20)) | Should -Be '1m 35s'
    }

    It 'calls out a percentage that has not moved for a minute' {
        Format-DismProgressDetail -Percent 40 -Elapsed ([TimeSpan]::FromSeconds(400)) -Unchanged ([TimeSpan]::FromSeconds(185.4)) | Should -Be '6m 40s, still working (at this percentage for 3m 05s)'
    }

    It 'says how recently DISM wrote to its log once the percentage has stalled' {
        Format-DismProgressDetail -Percent 100 -Elapsed ([TimeSpan]::FromSeconds(385)) -Unchanged ([TimeSpan]::FromSeconds(302)) -LogAge ([TimeSpan]::FromSeconds(4.6)) | Should -Be '6m 25s, still working (log written 4s ago)'
        Format-DismProgressDetail -Percent 100 -Elapsed ([TimeSpan]::FromSeconds(385)) -Unchanged ([TimeSpan]::FromSeconds(302)) -LogAge ([TimeSpan]::FromSeconds(190)) | Should -Be '6m 25s, still working (log written 3m 10s ago)'
    }

    It 'says the log is being written when it grew within the last second' {
        Format-DismProgressDetail -Percent 100 -Elapsed ([TimeSpan]::FromSeconds(385)) -Unchanged ([TimeSpan]::FromSeconds(302)) -LogAge ([TimeSpan]::FromSeconds(0.4)) | Should -Be '6m 25s, still working (log being written)'
    }

    It 'leaves the log out while the percentage is moving' {
        Format-DismProgressDetail -Percent 40 -Elapsed ([TimeSpan]::FromSeconds(95)) -Unchanged ([TimeSpan]::FromSeconds(20)) -LogAge ([TimeSpan]::FromSeconds(2)) | Should -Be '1m 35s'
    }

    It 'shows the log before DISM shows a percentage' {
        Format-DismProgressDetail -Percent -1 -Elapsed ([TimeSpan]::FromSeconds(12.7)) -Unchanged 0 -LogAge ([TimeSpan]::FromSeconds(1)) | Should -Be 'Working (12.0s, log written 1s ago)'
    }

    It 'does not round the hours of a long step up' {
        Format-Duration ([TimeSpan]::FromMinutes(96)) | Should -Be '1h 36m 00s'
    }
}

Describe 'Get-FeatureUpdateName' {
    It 'names build <Build> as <Name>' -TestCases @(
        @{ Build = 26100; Name = '24H2' }
        @{ Build = 19045; Name = '22H2' }
        @{ Build = 19044; Name = '21H2' }
        @{ Build = 19041; Name = '21H2' }
        @{ Build = 19042; Name = '21H2' }
        @{ Build = 19043; Name = '21H2' }
    ) {
        Get-FeatureUpdateName -Build $Build | Should -Be $Name
    }

    It 'returns nothing for a build it does not know' {
        Get-FeatureUpdateName -Build 18363 | Should -BeNullOrEmpty
    }
}

Describe 'Get-DefaultIsoName' {
    It 'describes the media' {
        $script:EffectiveServer = $false
        $Name = Get-DefaultIsoName -Images (New-EditionList 'Windows 11 Pro') -Indexes 1 -BuildString '10.0.26100.4061' -Architecture 'x64' -Locale 'en-US'
        $Name | Should -Match '^Win11_Pro_x64_enUS_26100\.4061_\d{8}-\d{4}\.iso$'
    }
}

Describe 'Test-RebuildNeeded' {
    BeforeEach {
        $script:Parameters = [ordered]@{ SkipDotNet = 'False' }
        $Iso = Join-Path -Path $TestDrive -ChildPath 'out.iso'
        Set-Content -LiteralPath $Iso -Value 'iso'
        $script:Stamp = [pscustomobject]@{
            Source         = [pscustomobject]@{ Sha256 = 'AAAA' }
            ParametersHash = Get-BuildParameterHash -Set $script:Parameters
            Parameters     = [pscustomobject]@{ SkipDotNet = 'False' }
            Updates        = [pscustomobject]@{ Catalog = @('LCU=KB1') }
            Output         = [pscustomobject]@{ Path = $Iso }
        }
    }

    It 'skips when nothing changed' {
        (Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB1').Rebuild | Should -BeFalse
    }

    It 'rebuilds with no stamp' {
        (Test-RebuildNeeded -Stamp $null -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB1').Rebuild | Should -BeTrue
    }

    It 'rebuilds when the source ISO changed' {
        (Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'BBBB' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB1').Rebuild | Should -BeTrue
    }

    It 'rebuilds when the last ISO is gone' {
        Remove-Item -LiteralPath $script:Stamp.Output.Path
        $Decision = Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB1'
        $Decision.Rebuild | Should -BeTrue
        $Decision.Reasons | Should -Match 'the ISO from the last build is gone'
    }

    It 'only notes a missing ISO with -IgnoreMissingIso' {
        Remove-Item -LiteralPath $script:Stamp.Output.Path
        $Decision = Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB1' -IgnoreMissingIso
        $Decision.Rebuild | Should -BeFalse
        $Decision.Reasons | Should -Match '-IgnoreMissingIso does not count'
    }

    It 'still rebuilds for anything else with -IgnoreMissingIso' {
        Remove-Item -LiteralPath $script:Stamp.Output.Path
        (Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'BBBB' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB1' -IgnoreMissingIso).Rebuild | Should -BeTrue
        (Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB2' -IgnoreMissingIso).Rebuild | Should -BeTrue
    }

    It 'does not rebuild only because the catalog could not be reached' {
        $Decision = Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates $null
        $Decision.Rebuild | Should -BeFalse
        $Decision.Reasons | Should -Match 'could not be reached'
    }

    It 'rebuilds when a build parameter changed' {
        $Changed = [ordered]@{ SkipDotNet = 'True' }
        (Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $Changed -ExpectedUpdates 'LCU=KB1').Rebuild | Should -BeTrue
    }

    It 'rebuilds when a newer update is available' {
        (Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB2').Rebuild | Should -BeTrue
    }

    It 'rebuilds when the last ISO is gone' {
        Remove-Item -LiteralPath $script:Stamp.Output.Path
        (Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates 'LCU=KB1').Rebuild | Should -BeTrue
    }

    It 'does not rebuild just because the catalog is unreachable' {
        $Result = Test-RebuildNeeded -Stamp $script:Stamp -SourceHash 'AAAA' -ParameterSet $script:Parameters -ExpectedUpdates $null
        $Result.Rebuild | Should -BeFalse
        $Result.Reasons -join ' ' | Should -Match 'could not be reached'
    }
}

Describe 'Read-ConfigFile' {
    BeforeAll {
        # Reads the real parameter block. Get-Command only parses the script and does not run it.
        $script:RealParameters = (Get-Command -Name (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..\Windows-ISO-Updater.ps1')).Path).Parameters
        $script:ProfileFile = Join-Path -Path $TestDrive -ChildPath 'profile.json'
        function Read-TestProfile {
            param([string]$Json)
            [System.IO.File]::WriteAllText($script:ProfileFile, $Json)
            Read-ConfigFile -Path $script:ProfileFile -Parameters $script:RealParameters -PathParameter @('IsoPath', 'WorkPath')
        }
    }

    It 'converts each kind of value to its parameter type' {
        $Values = Read-TestProfile '{ "Language": "English", "KeepIsoCount": 5, "AutoClean": true, "SkipDotNet": false, "KeepEditions": ["Pro", "Home"] }'
        $Values['Language'] | Should -Be 'English'
        $Values['KeepIsoCount'] | Should -Be 5
        $Values['AutoClean'].IsPresent | Should -BeTrue
        $Values['SkipDotNet'].IsPresent | Should -BeFalse
        $Values['KeepEditions'] | Should -Be @('Pro', 'Home')
    }

    It 'accepts a single string for a list parameter' {
        $Values = Read-TestProfile '{ "KeepEditions": "Pro" }'
        , $Values['KeepEditions'] | Should -BeOfType [string[]]
    }

    It 'uses the spelling of the real parameter name' {
        @((Read-TestProfile '{ "autoclean": true }').Keys) | Should -Be @('AutoClean')
    }

    It 'makes a relative path relative to the profile' {
        (Read-TestProfile '{ "IsoPath": "isos\\a.iso" }')['IsoPath'] | Should -Be (Join-Path -Path $TestDrive -ChildPath 'isos\a.iso')
    }

    It 'leaves an absolute path alone' {
        (Read-TestProfile '{ "WorkPath": "D:\\WISO" }')['WorkPath'] | Should -Be 'D:\WISO'
    }

    It 'ignores comments, $schema and nulls' {
        (Read-TestProfile '{ "_comment": "x", "$schema": "y", "Language": null }').Count | Should -Be 0
    }

    It 'refuses <Name> because it belongs on the command line' -TestCases @(
        @{ Name = 'ConfigPath' }, @{ Name = 'TaskPassword' }, @{ Name = 'PromptTaskPassword' }, @{ Name = 'TaskUsername' }, @{ Name = 'TaskName' }
        @{ Name = 'RegisterScheduledTask' }, @{ Name = 'UnregisterScheduledTask' }, @{ Name = 'Schedule' }, @{ Name = 'ScheduleTime' }, @{ Name = 'ScheduleDay' }
        @{ Name = 'Scheduled' }, @{ Name = 'CheckOnly' }, @{ Name = 'ListEditions' }, @{ Name = 'Force' }
    ) {
        $script:RealParameters.ContainsKey($Name) | Should -BeTrue
        { Read-TestProfile "{ `"$Name`": `"x`" }" } | Should -Throw '*cannot be set in a profile*'
    }

    It 'refuses <Json>' -TestCases @(
        @{ Json = '{ "IsoPth": "a.iso" }'; Message = '*not a parameter*' }
        @{ Json = '{ "Verbose": true }'; Message = '*not a parameter*' }
        @{ Json = '{ "AutoClean": "yes" }'; Message = '*true or false*' }
        @{ Json = '{ "Language": ["a", "b"] }'; Message = '*single value*' }
        @{ Json = '{ "Language": true }'; Message = '*single value*' }
        @{ Json = '{ "KeepEditions": [true] }'; Message = '*list of strings*' }
        @{ Json = '["IsoPath"]'; Message = '*JSON object*' }
        @{ Json = '{ not json'; Message = '*not valid JSON*' }
        @{ Json = ''; Message = '*JSON object*' }
    ) {
        { Read-TestProfile $Json } | Should -Throw $Message
    }

    It 'refuses a missing file' {
        { Read-ConfigFile -Path (Join-Path -Path $TestDrive -ChildPath 'missing.json') -Parameters $script:RealParameters } | Should -Throw '*was not found*'
    }

    It 'loads the example profile' {
        $Example = Join-Path -Path $PSScriptRoot -ChildPath '..\Examples\profile-win11-monthly.json'
        $Values = Read-ConfigFile -Path (Resolve-Path -LiteralPath $Example).Path -Parameters $script:RealParameters -PathParameter @('IsoPath')
        $Values['KeepEditions'].Count | Should -Be 2
    }
}

Describe 'Recorded command lines with a profile' {
    It 'writes out what the profile set, leaving out switches set to false' {
        $script:ScriptPath = 'C:\Tools\Windows-ISO-Updater.ps1'
        $script:ScriptBoundParameters = @{ ConfigPath = 'D:\p.json' }
        $script:ProfileValues = [ordered]@{ Language = 'English'; AutoClean = [switch]$true; SkipDotNet = [switch]$false }
        $Line = Get-ScriptCommandLine
        $Line | Should -Match '-ConfigPath "D:\\p\.json"'
        $Line | Should -Match '-Language "English"'
        $Line | Should -Match '-AutoClean'
        $Line | Should -Not -Match 'SkipDotNet'
    }

    It 'keeps only -ConfigPath in the scheduled task, so later profile edits apply' {
        $script:ScriptPath = 'C:\Tools\Windows-ISO-Updater.ps1'
        $script:ScriptBoundParameters = @{ ConfigPath = 'D:\p.json' }
        $script:ProfileValues = [ordered]@{ Language = 'English' }
        $Line = Get-ScheduledTaskArgumentString
        $Line | Should -Match "-ConfigPath 'D:\\p\.json'"
        $Line | Should -Not -Match 'Language'
    }
}

Describe 'Passwords stay out of recorded command lines' {
    BeforeEach {
        $script:ProfileValues = [ordered]@{}
        $script:ScriptPath = 'C:\Tools\Windows-ISO-Updater.ps1'
        $script:ScriptBoundParameters = @{
            IsoPath            = 'D:\a.iso'
            TaskUsername       = 'DOMAIN\Svc'
            TaskPassword       = 'hunter2'
            PromptTaskPassword = [switch]$true
        }
    }

    It 'leaves the password out of the build record command line' {
        $Line = Get-ScriptCommandLine
        $Line | Should -Not -Match 'hunter2'
        $Line | Should -Match 'D:\\a\.iso'
    }

    It 'leaves the password and its prompt out of the scheduled task' {
        $Line = Get-ScheduledTaskArgumentString
        $Line | Should -Not -Match 'hunter2'
        $Line | Should -Not -Match 'PromptTaskPassword'
        $Line | Should -Match '-Scheduled'
    }
}

Describe 'The version check' {
    BeforeAll {
        Add-Type -AssemblyName System.Net.Http
        function Write-CMTraceLog { param($Message, $Type) }
        $script:LatestReleaseUrl = 'https://github.com/bryceforsm/Windows-ISO-Updater/releases/latest'
        function New-FinishedCheck {
            param([string]$Json)
            [pscustomobject]@{ Client = $null; Task = [System.Threading.Tasks.Task]::FromResult($Json); Deadline = [datetime]::UtcNow.AddSeconds(3); Error = $null }
        }
    }

    It 'reports <Status> for v<Current> against release <Latest>' -TestCases @(
        @{ Current = '2026.11.22.1'; Latest = '2026.11.22.1'; Status = 'Latest' }
        @{ Current = '2026.11.07.5'; Latest = '2026.11.22.1'; Status = 'Outdated' }
        @{ Current = '2026.11.22.1'; Latest = '2026.11.07.5'; Status = 'Newer' }
        @{ Current = '2026.11.22.1'; Latest = 'v2026.11.22.1'; Status = 'Latest' }
        @{ Current = '2026.11.22.9'; Latest = '2026.11.22.10'; Status = 'Outdated' }
        @{ Current = '2026.11.22.1'; Latest = 'not-a-version'; Status = 'Failed' }
        @{ Current = '2026.11.22.1'; Latest = ''; Status = 'Failed' }
    ) {
        (Compare-ScriptVersion -Current $Current -Latest $Latest).Status | Should -Be $Status
    }

    It 'reads the tag and link from the release GitHub returns' {
        $Check = New-FinishedCheck -Json '{"tag_name":"2026.12.01.1","html_url":"https://github.com/bryceforsm/Windows-ISO-Updater/releases/tag/2026.12.01.1"}'
        $Result = Receive-VersionCheck -Check $Check -Current '2026.11.22.1'
        $Result.Status | Should -Be 'Outdated'
        $Result.Latest | Should -Be '2026.12.01.1'
        $Result.Url | Should -Match '/releases/tag/2026\.12\.01\.1$'
    }

    It 'fails quietly when the request could not be sent' {
        $Check = [pscustomobject]@{ Client = $null; Task = $null; Deadline = [datetime]::UtcNow; Error = 'No such host is known.' }
        $Result = Receive-VersionCheck -Check $Check -Current '2026.11.22.1'
        $Result.Status | Should -Be 'Failed'
        $Result.Reason | Should -Be 'No such host is known.'
    }

    It 'fails quietly with the inner error when the request faulted' {
        $Source = New-Object 'System.Threading.Tasks.TaskCompletionSource[string]'
        $Source.SetException([System.Net.Http.HttpRequestException]::new('Response status code does not indicate success: 403 (Forbidden).'))
        $Check = [pscustomobject]@{ Client = $null; Task = $Source.Task; Deadline = [datetime]::UtcNow.AddSeconds(3); Error = $null }
        $Result = Receive-VersionCheck -Check $Check -Current '2026.11.22.1'
        $Result.Status | Should -Be 'Failed'
        $Result.Reason | Should -Match '403'
    }

    It 'gives up once the deadline has passed instead of waiting' {
        $Source = New-Object 'System.Threading.Tasks.TaskCompletionSource[string]'
        $Check = [pscustomobject]@{ Client = $null; Task = $Source.Task; Deadline = [datetime]::UtcNow.AddMilliseconds(-1); Error = $null }
        $Timer = [System.Diagnostics.Stopwatch]::StartNew()
        $Result = Receive-VersionCheck -Check $Check -Current '2026.11.22.1'
        $Timer.Elapsed.TotalSeconds | Should -BeLessThan 1
        $Result.Status | Should -Be 'Failed'
        $Result.Reason | Should -Match 'did not answer in time'
    }

    It 'shows <Status> on the console' -TestCases @(
        @{ Status = 'Latest';   Color = 'Green';  Text = 'is the latest release' }
        @{ Status = 'Outdated'; Color = 'Yellow'; Text = 'is available' }
    ) {
        Mock Write-HostTimestamp {}
        Mock Write-CMTraceLog {}
        Write-VersionCheckResult -Result ([pscustomobject]@{ Status = $Status; Latest = '2026.12.01.1'; Url = $script:LatestReleaseUrl; Reason = $null }) -Current '2026.11.22.1'
        Should -Invoke Write-HostTimestamp -Times 1 -Exactly -ParameterFilter { $ForegroundColor -eq $Color -and $Message -match $Text }
        Should -Invoke Write-CMTraceLog -Times 0 -Exactly
    }

    It 'writes a <Status> check only to the log' -TestCases @(
        @{ Status = 'Failed' }, @{ Status = 'Skipped' }
    ) {
        Mock Write-HostTimestamp {}
        Mock Write-CMTraceLog {}
        Write-VersionCheckResult -Result ([pscustomobject]@{ Status = $Status; Latest = $null; Url = $script:LatestReleaseUrl; Reason = 'No such host is known.' }) -Current '2026.11.22.1'
        Should -Invoke Write-HostTimestamp -Times 0 -Exactly
        Should -Invoke Write-CMTraceLog -Times 1 -Exactly
    }
}

Describe 'The console style' {
    It 'uses <Kind> characters for <Name>' -TestCases @(
        @{ Name = 'Windows Terminal';                 Kind = 'Unicode'; Style = @{ CodePage = 437; WindowsTerminal = $true } }
        @{ Name = 'the VS Code terminal';             Kind = 'Unicode'; Style = @{ CodePage = 437; VsCode = $true } }
        @{ Name = 'a UTF-8 console';                  Kind = 'Unicode'; Style = @{ CodePage = 65001 } }
        @{ Name = 'a classic console on 437';         Kind = 'Oem';     Style = @{ CodePage = 437 } }
        @{ Name = 'a classic console on 850';         Kind = 'Oem';     Style = @{ CodePage = 850 } }
        @{ Name = 'a classic console on 932';         Kind = 'Ascii';   Style = @{ CodePage = 932 } }
        @{ Name = 'redirected output';                Kind = 'Ascii';   Style = @{ CodePage = 65001; WindowsTerminal = $true; Redirected = $true } }
        @{ Name = 'a scheduled run';                  Kind = 'Ascii';   Style = @{ CodePage = 65001; WindowsTerminal = $true; Scheduled = $true } }
    ) {
        (Get-ConsoleStyleSet @Style).Kind | Should -Be $Kind
    }

    It 'never draws outside the code page in a classic console' {
        $Style = Get-ConsoleStyleSet -CodePage 437
        $Oem = [System.Text.Encoding]::GetEncoding(437)
        foreach ($Key in 'Ok', 'Warn', 'Error', 'Rule', 'Side', 'TopLeft', 'TopRight', 'BottomLeft', 'BottomRight', 'BarFill', 'BarEmpty') {
            $Oem.GetString($Oem.GetBytes($Style[$Key])) | Should -Be $Style[$Key] -Because "$Key has to exist in code page 437"
        }
    }

    It 'draws the progress bar in ASCII when the code page has no blocks, even in Windows Terminal' {
        $Style = Get-ConsoleStyleSet -CodePage 932 -WindowsTerminal $true
        $Style.Kind | Should -Be 'Unicode'
        $Style.BarFill | Should -Be '#'
    }

    It 'uses only ASCII in the ASCII set' {
        $Style = Get-ConsoleStyleSet -CodePage 932
        foreach ($Value in $Style.Values | Where-Object { $_ -is [string] }) { $Value | Should -Match '^[\x20-\x7E]+$' }
    }

    It 'shows taskbar progress only in Windows Terminal with escape sequences on' {
        (Get-ConsoleStyleSet -CodePage 437 -WindowsTerminal $true -VirtualTerminal $true).TaskbarProgress | Should -BeTrue
        (Get-ConsoleStyleSet -CodePage 437 -WindowsTerminal $true -VirtualTerminal $false).TaskbarProgress | Should -BeFalse
        (Get-ConsoleStyleSet -CodePage 437 -VsCode $true -VirtualTerminal $true).TaskbarProgress | Should -BeFalse
        (Get-ConsoleStyleSet -CodePage 437 -WindowsTerminal $true -VirtualTerminal $true -Scheduled $true).TaskbarProgress | Should -BeFalse
    }

    It 'marks <Color> lines with the <Key> symbol' -TestCases @(
        @{ Color = 'Green'; Key = 'Ok' }, @{ Color = 'Yellow'; Key = 'Warn' }, @{ Color = 'DarkYellow'; Key = 'Warn' }, @{ Color = 'Red'; Key = 'Error' }
    ) {
        $Style = Get-ConsoleStyleSet -CodePage 65001
        Get-ConsoleSymbol -Color $Color -Style $Style | Should -Be $Style[$Key]
    }

    It 'leaves the symbol column blank for other colors' {
        Get-ConsoleSymbol -Color 'Cyan' -Style (Get-ConsoleStyleSet -CodePage 65001) | Should -Be ' '
        Get-ConsoleSymbol -Color 'Gray' -Style (Get-ConsoleStyleSet -CodePage 65001) | Should -Be ' '
    }
}

Describe 'Format-StepHeader' {
    It 'fills the rule out to one column short of the edge' {
        $Header = Format-StepHeader -Text 'Writing the build stamp...' -Width 80 -Rule '-' -PrefixLength 13
        (13 + $Header.Length) | Should -Be 79
        $Header | Should -Match '^Writing the build stamp\.\.\. -+$'
    }

    It 'leaves out the rule when the text nearly fills the line' {
        Format-StepHeader -Text ('x' * 64) -Width 80 -PrefixLength 13 | Should -Be ('x' * 64)
    }

    It 'adds a short rule when the width is unknown' {
        Format-StepHeader -Text 'Step' -Width 0 -Rule '-' | Should -Be 'Step ---'
    }
}

Describe 'Format-SummaryBox' {
    BeforeAll {
        $script:Rows = [ordered]@{ 'ISO' = 'C:\WISO-Work\Output\Win11.iso'; 'Size' = '6.84 GB'; 'Run time' = '39m 24s' }
    }

    It 'draws every line of the box the same width' {
        $Lines = @(Format-SummaryBox -Title 'Done' -Rows $script:Rows -Width 120 -Style (Get-ConsoleStyleSet -CodePage 65001))
        $Lines.Count | Should -Be 5
        @($Lines | ForEach-Object { $_.Length } | Select-Object -Unique).Count | Should -Be 1
        $Lines[1] | Should -Match ('ISO\s+' + [regex]::Escape('C:\WISO-Work\Output\Win11.iso'))
    }

    It 'lines the values up after the longest label' {
        $Lines = @(Format-SummaryBox -Title 'Done' -Rows $script:Rows -Width 120 -Style (Get-ConsoleStyleSet -CodePage 932))
        $Lines[1].IndexOf('C:\') | Should -Be $Lines[3].IndexOf('39m')
        $Lines[0] | Should -Match '^\+- Done -+\+$'
    }

    It 'lists the rows without a box when it would not fit' {
        $Lines = @(Format-SummaryBox -Title 'Done' -Rows $script:Rows -Width 30 -Style (Get-ConsoleStyleSet -CodePage 65001))
        $Lines[0] | Should -Be 'Done'
        $Lines[1] | Should -Match ('^  ISO\s+' + [regex]::Escape('C:\'))
    }

    It 'fits a title longer than every row' {
        $Lines = @(Format-SummaryBox -Title 'A much longer title than any row' -Rows ([ordered]@{ 'A' = 'b' }) -Width 120 -Style (Get-ConsoleStyleSet -CodePage 65001))
        @($Lines | ForEach-Object { $_.Length } | Select-Object -Unique).Count | Should -Be 1
    }
}

Describe 'Reading oscdimg output' {
    BeforeAll {
        # What oscdimg 2.56 printed for a real build: stdout, then stderr, whose percentages end in carriage returns.
        $script:OscdimgOutput = @(
            ''
            'OSCDIMG 2.56 CD-ROM and DVD-ROM Premastering Utility'
            'Copyright (C) Microsoft, 1993-2012. All rights reserved.'
            'Licensed only for producing Microsoft authorized content.'
            ''
            'Scanning source tree complete (985 files in 98 directories)'
            'Computing directory information complete'
            'Image file is 8879472640 bytes (before optimization)'
            'Writing 985 files in 98 directories to C:\WISO-Work\Output\Win11.iso'
            'Storage optimization saved 26 files, 17432576 bytes (1% of image)'
            'After optimization, image file is 8864307200 bytes'
            'Space saved because of embedding, sparseness or optimization = 17432576'
            'Done.'
            "0% complete`r1% complete`r2% complete`r99% complete`r0% complete`r99% complete`r100% complete`r"
        )
    }

    It 'reads the file count and what de-duplication saved' {
        $Summary = Get-OscdimgSummary -Output $script:OscdimgOutput
        $Summary.Files | Should -Be 985
        $Summary.Directories | Should -Be 98
        $Summary.SavedBytes | Should -Be 17432576
        $Summary.SavedPercent | Should -Be 1
        $Summary.Error | Should -BeNullOrEmpty
    }

    It 'picks out the first error' {
        (Get-OscdimgSummary -Output @('Scanning source tree', 'ERROR: Could not delete existing file "C:\x.iso"', 'ERROR: second')).Error | Should -Be 'Could not delete existing file "C:\x.iso"'
    }

    It 'keeps the banner, empty lines and percentages out of the log' {
        $Lines = @(Get-OscdimgLogLines -Output $script:OscdimgOutput)
        $Lines | Should -Not -Contain ''
        ($Lines | Where-Object { $_ -match 'complete$' -and $_ -match '^\d' }) | Should -BeNullOrEmpty
        ($Lines | Where-Object { $_ -match 'OSCDIMG|Copyright|Licensed' }) | Should -BeNullOrEmpty
        $Lines[0] | Should -Be 'Scanning source tree complete (985 files in 98 directories)'
        $Lines[-1] | Should -Be 'Done.'
    }

    It 'sums it up in one line' {
        Format-OscdimgSummary -Summary (Get-OscdimgSummary -Output $script:OscdimgOutput) | Should -Be '985 files in 98 directories, 17 MB saved by writing identical files once'
    }

    It 'says nothing about what it cannot read' {
        Format-OscdimgSummary -Summary (Get-OscdimgSummary -Output @('Done.')) | Should -Be ''
    }
}

Describe 'The image size comparison' {
    BeforeAll {
        function Write-HostLog { param($Message, $ForegroundColor) }
        $script:LineBreak = ''
    }

    BeforeEach {
        $script:WimSizes = New-Object System.Collections.Generic.List[psobject]
        $script:Esd = Join-Path -Path $TestDrive -ChildPath 'install.esd'
        $script:Wim = Join-Path -Path $TestDrive -ChildPath 'install.wim'
        [IO.File]::WriteAllBytes($script:Esd, (New-Object byte[] 4MB))
        [IO.File]::WriteAllBytes($script:Wim, (New-Object byte[] 7MB))
    }

    It 'starts ESD media from the install.esd it shipped' {
        Add-WimSizeSample -Label 'install.wim' -Path $script:Esd
        Add-WimSizeSample -Label 'install.wim' -Path $script:Wim
        $script:WimSizes.Count | Should -Be 1
        $script:WimSizes[0].BeforeName | Should -Be 'install.esd'
        $script:WimSizes[0].AfterName | Should -Be 'install.wim'
        $script:WimSizes[0].Before | Should -Be 4MB
        $script:WimSizes[0].After | Should -Be 7MB
    }

    It 'names both files and explains the change of format on ESD media' {
        Mock Write-HostLog {}
        Mock Write-HostTimestamp {}
        Mock Write-Host {}
        Add-WimSizeSample -Label 'install.wim' -Path $script:Esd
        Add-WimSizeSample -Label 'install.wim' -Path $script:Wim
        Show-WimSizeComparison
        Should -Invoke Write-HostLog -ParameterFilter { $Message -match '^  install\.esd -> install\.wim\s+4 MB ->\s+7 MB\s+\+3 MB$' }
        Should -Invoke Write-HostLog -ParameterFilter { $Message -match 'compressed far more tightly' }
    }

    It 'shows a plain WIM without the note' {
        Mock Write-HostLog {}
        Mock Write-HostTimestamp {}
        Mock Write-Host {}
        Add-WimSizeSample -Label 'install.wim' -Path $script:Wim
        Show-WimSizeComparison
        Should -Invoke Write-HostLog -ParameterFilter { $Message -match '^  install\.wim\s' }
        Should -Invoke Write-HostLog -Times 0 -ParameterFilter { $Message -match 'compressed far more tightly' }
    }

    It 'ends with an empty line rather than starting with one' {
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        Mock Write-HostLog { $script:Calls.Add("log:$Message") }
        Mock Write-HostTimestamp { $script:Calls.Add("stamp:$Message") }
        Mock Write-Host { $script:Calls.Add("host:$Object") }
        Add-WimSizeSample -Label 'install.wim' -Path $script:Wim
        Show-WimSizeComparison
        $script:Calls[0] | Should -Match '^stamp:Image sizes'
        $script:Calls[-1] | Should -Be 'host:'
    }
}

Describe 'Console indentation' {
    BeforeAll {
        function Get-ConsoleWidth { 120 }
    }

    It 'starts the message column after the timestamp, a space, the symbol and another space' {
        Get-MessageColumn | Should -Be 13
    }

    It 'moves a top-level line in a level inside a step' {
        Get-ConsoleIndent -Lead 0 -InStep $true | Should -Be 2
        Get-ConsoleIndent -Lead 1 -InStep $true | Should -Be 2
    }

    It 'leaves deeper lines inside a step, and every line outside one, as written' {
        Get-ConsoleIndent -Lead 2 -InStep $true | Should -Be 2
        Get-ConsoleIndent -Lead 4 -InStep $true | Should -Be 4
        Get-ConsoleIndent -Lead 0 -InStep $false | Should -Be 0
        Get-ConsoleIndent -Lead 4 -InStep $false | Should -Be 4
    }

    It 'puts a progress line one level under the last message' {
        $script:LastTextColumn = 17
        (New-ProgressLine).Indent | Should -Be 19
    }

    It 'keeps an indent it is given' {
        (New-ProgressLine -Indent 6).Indent | Should -Be 6
    }

    It 'uses the message column before any message has been written' {
        $script:LastTextColumn = $null
        (New-ProgressLine).Indent | Should -Be 15
    }
}
