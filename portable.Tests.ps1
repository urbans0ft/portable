Describe 'Portable installation state' {
BeforeAll {
    $sourceDirectory = $PSScriptRoot
}

BeforeEach {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root | Out-Null
    $root = (Get-Item $root).FullName
    Copy-Item (Join-Path $sourceDirectory 'portable.ps1') $root
    Copy-Item (Join-Path $sourceDirectory 'portable.schema.json') $root
    $configuration = @(
        @{
            name = 'Example'
            provider = 'github'
            url = 'https://example.com/releases/latest'
            match = '\.zip$'
            expandHere = $true
            destination = 'Example'
        }
    )
    ConvertTo-Json -InputObject $configuration | Set-Content (Join-Path $root 'portable.json')

    $global:portableTestVersion = '1'
    $global:portableTestDownloads = 0
    $global:portableTestFailDownload = $false
    Mock Invoke-RestMethod {
        [pscustomobject]@{
            assets = @(
                [pscustomobject]@{
                    name = "package-$global:portableTestVersion.zip"
                    browser_download_url = "https://example.com/package-$global:portableTestVersion.zip"
                }
            )
        }
    }
    Mock Invoke-WebRequest {
        param($Uri, $OutFile)
        $global:portableTestDownloads++
        if ($global:portableTestFailDownload) {
            [System.IO.File]::WriteAllText($OutFile, 'partial download')
            throw 'Download failed'
        }
        if (Test-Path -LiteralPath $OutFile) {
            Remove-Item -LiteralPath $OutFile -Force
        }
        $archive = [System.IO.Compression.ZipFile]::Open($OutFile, 'Create')
        try {
            $entry = $archive.CreateEntry("package-$global:portableTestVersion/app.txt")
            $writer = [System.IO.StreamWriter]::new($entry.Open())
            try { $writer.Write("version $global:portableTestVersion") }
            finally { $writer.Dispose() }
        }
        finally { $archive.Dispose() }
    }
}

AfterEach {
    Remove-Variable portableTestVersion, portableTestDownloads, portableTestFailDownload -Scope Global
}

    It 'installs only the selected apps when several names are given' {
        $configuration = @('First', 'Second', 'Third' | ForEach-Object {
            @{
                name = $_
                provider = 'github'
                url = 'https://example.com/releases/latest'
                match = '\.zip$'
                expandHere = $true
                destination = $_
            }
        })
        ConvertTo-Json -InputObject $configuration | Set-Content (Join-Path $root 'portable.json')

        & (Join-Path $root 'portable.ps1') -AppName First, Second

        Test-Path (Join-Path $root 'First') | Should -BeTrue
        Test-Path (Join-Path $root 'Second') | Should -BeTrue
        Test-Path (Join-Path $root 'Third') | Should -BeFalse
    }

    It 'selects the SQLite archive by the configured pattern' {
        $configuration = @(
            @{
                name = 'SQLite'
                provider = 'sqlite'
                url = 'https://example.com/download.html'
                match = '^sqlite-dll-win-x64-\d+\.zip$'
                destination = 'sqlite'
            }
        )
        ConvertTo-Json -InputObject $configuration | Set-Content (Join-Path $root 'portable.json')
        Mock Invoke-WebRequest -ParameterFilter { -not $OutFile } {
            [pscustomobject]@{
                Content = @(
                    '<!-- Download product data for scripts to read'
                    'PRODUCT,VERSION,RELATIVE-URL,SIZE-IN-BYTES,SHA3-HASH'
                    'PRODUCT,3.55.0,2026/sqlite-dll-win-x64-3550000.zip,1,abc'
                    'PRODUCT,3.55.0,2026/sqlite-tools-win-x64-3550000.zip,1,def'
                    '-->'
                ) -join "`n"
            }
        }

        & (Join-Path $root 'portable.ps1') -AppName SQLite

        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $Uri -eq 'https://example.com/2026/sqlite-dll-win-x64-3550000.zip'
        }
        (Get-Item (Join-Path $root 'sqlite')).Target | Should -Be (Join-Path $root 'sqlite-dll-win-x64-3550000')

        $configuration[0].match = 'no-such-file'
        ConvertTo-Json -InputObject $configuration | Set-Content (Join-Path $root 'portable.json')
        { & (Join-Path $root 'portable.ps1') -AppName SQLite } | Should -Throw '*No matching assets found*'
    }

    It 'reuses installed versions and stores each package separately' {
        & (Join-Path $root 'portable.ps1') -AppName Example
        $initialState = Get-Content (Join-Path $root '.portable-state.json') -Raw | ConvertFrom-Json
        ($initialState.Example -is [array]) | Should -BeTrue
        @($initialState.Example).Count | Should -Be 1
        $global:portableTestVersion = '2'
        & (Join-Path $root 'portable.ps1') -AppName Example
        $global:portableTestVersion = '1'
        & (Join-Path $root 'portable.ps1') -AppName Example

        $global:portableTestDownloads | Should -Be 2
        $state = Get-Content (Join-Path $root '.portable-state.json') -Raw | ConvertFrom-Json
        @($state.Example).Count | Should -Be 2
        $record = $state.Example | Where-Object archiveName -eq 'package-1.zip'
        $record.folderName | Should -Be 'package-1'
        @($record.PSObject.Properties.Name).Count | Should -Be 2
        (Get-Item (Join-Path $root 'Example')).Target | Should -Be (Join-Path $root 'package-1')
    }

    Context 'when every release uses the same archive name' {
        BeforeEach {
            $configPath = Join-Path $root 'portable.json'
            $configuration = @(Get-Content $configPath -Raw | ConvertFrom-Json)
            $configuration[0].expandHere = $false
            ConvertTo-Json -InputObject $configuration | Set-Content $configPath

            Mock Invoke-RestMethod {
                [pscustomobject]@{
                    tag_name = "v$global:portableTestVersion"
                    assets = @(
                        [pscustomobject]@{
                            name = 'package.zip'
                            browser_download_url = 'https://example.com/package.zip'
                        }
                    )
                }
            }
        }

        It 'installs a new version next to the old one and reuses both' {
            & (Join-Path $root 'portable.ps1') -AppName Example
            $global:portableTestVersion = '2'
            & (Join-Path $root 'portable.ps1') -AppName Example
            & (Join-Path $root 'portable.ps1') -AppName Example

            $global:portableTestDownloads | Should -Be 2
            (Get-Item (Join-Path $root 'Example')).Target | Should -Be (Join-Path $root 'package-v2')
            Test-Path (Join-Path $root 'package-v2.zip') | Should -BeTrue
            Get-Content (Join-Path $root 'package-v2\package-2\app.txt') | Should -Be 'version 2'
            Get-Content (Join-Path $root 'package\package-1\app.txt') | Should -Be 'version 1'

            $global:portableTestVersion = '1'
            & (Join-Path $root 'portable.ps1') -AppName Example

            $global:portableTestDownloads | Should -Be 2
            (Get-Item (Join-Path $root 'Example')).Target | Should -Be (Join-Path $root 'package')
            $state = Get-Content (Join-Path $root '.portable-state.json') -Raw | ConvertFrom-Json
            $state.Example.version | Should -Be @('v1', 'v2')
            $state.Example.archiveName | Should -Be @('package.zip', 'package.zip')
            $state.Example.folderName | Should -Be @('package', 'package-v2')
        }

        It 'adds the version to an existing record without downloading again' {
            & (Join-Path $root 'portable.ps1') -AppName Example
            $statePath = Join-Path $root '.portable-state.json'
            '{ "Example": [{ "archiveName": "package.zip", "folderName": "package" }] }' | Set-Content $statePath

            & (Join-Path $root 'portable.ps1') -AppName Example

            $global:portableTestDownloads | Should -Be 1
            $state = Get-Content $statePath -Raw | ConvertFrom-Json
            @($state.Example).Count | Should -Be 1
            $state.Example[0].version | Should -Be 'v1'
        }
    }

    It 'does not download a deleted archive again while its extracted folder is present' {
        & (Join-Path $root 'portable.ps1') -AppName Example
        Remove-Item (Join-Path $root 'package-1.zip')
        & (Join-Path $root 'portable.ps1') -AppName Example

        $global:portableTestDownloads | Should -Be 1
        Test-Path (Join-Path $root 'package-1.zip') | Should -BeFalse
        (Get-Item (Join-Path $root 'Example')).Target | Should -Be (Join-Path $root 'package-1')
    }

    It 'restores a missing extracted folder and downloads only if the archive is missing too, unless forced' {
        & (Join-Path $root 'portable.ps1') -AppName Example
        Remove-Item (Join-Path $root 'package-1.zip')
        Remove-Item (Join-Path $root 'package-1') -Recurse
        & (Join-Path $root 'portable.ps1') -AppName Example
        $global:portableTestDownloads | Should -Be 2
        Test-Path (Join-Path $root 'package-1\app.txt') | Should -BeTrue

        Remove-Item (Join-Path $root 'package-1') -Recurse
        & (Join-Path $root 'portable.ps1') -AppName Example
        $global:portableTestDownloads | Should -Be 2
        Test-Path (Join-Path $root 'package-1\app.txt') | Should -BeTrue

        Set-Content (Join-Path $root 'package-1\app.txt') 'changed'
        & (Join-Path $root 'portable.ps1') -AppName Example -Force
        $global:portableTestDownloads | Should -Be 3
        Get-Content (Join-Path $root 'package-1\app.txt') | Should -Be 'version 1'
    }

    It 'removes a failed forced download and preserves the existing state' {
        & (Join-Path $root 'portable.ps1') -AppName Example
        $statePath = Join-Path $root '.portable-state.json'
        $before = Get-Content $statePath -Raw
        $global:portableTestFailDownload = $true

        { & (Join-Path $root 'portable.ps1') -AppName Example -Force } | Should -Throw '*Download failed*'
        (Get-Content $statePath -Raw) | Should -Be $before
        Test-Path (Join-Path $root 'package-1.zip') | Should -BeFalse
    }

    It 'does not record a version when junction creation fails' {
        & (Join-Path $root 'portable.ps1') -AppName Example
        $statePath = Join-Path $root '.portable-state.json'
        $before = Get-Content $statePath -Raw
        $global:portableTestVersion = '2'
        Mock New-Item { throw 'Junction failed' } -ParameterFilter { $ItemType -eq 'Junction' }

        { & (Join-Path $root 'portable.ps1') -AppName Example } | Should -Throw '*Junction failed*'
        (Get-Content $statePath -Raw) | Should -Be $before
    }

    It 'does not write state when extraction fails' {
        Mock Expand-Archive { throw 'Extraction failed' }

        { & (Join-Path $root 'portable.ps1') -AppName Example } | Should -Throw '*Extraction failed*'
        Test-Path (Join-Path $root '.portable-state.json') | Should -BeFalse
    }

    It 'records and reuses an archive extracted into its own directory' {
        $configPath = Join-Path $root 'portable.json'
        $configuration = @(Get-Content $configPath -Raw | ConvertFrom-Json)
        $configuration[0].expandHere = $false
        ConvertTo-Json -InputObject $configuration | Set-Content $configPath

        $destination = Join-Path $root 'other'
        & (Join-Path $root 'portable.ps1') -AppName Example -InstallRoot $destination
        & (Join-Path $root 'portable.ps1') -AppName Example -InstallRoot $destination

        $global:portableTestDownloads | Should -Be 1
        $state = Get-Content (Join-Path $destination '.portable-state.json') -Raw | ConvertFrom-Json
        $state.Example[0].folderName | Should -Be 'package-1'
        Test-Path (Join-Path $destination 'package-1.zip') | Should -BeTrue
        (Get-Item (Join-Path $destination 'Example')).Target | Should -Be (Join-Path $destination 'package-1')
    }

    It 'finds the state of an install root when the script is run from another folder' {
        $destination = Join-Path $root 'other'
        & (Join-Path $root 'portable.ps1') -AppName Example -InstallRoot $destination
        Remove-Item (Join-Path $destination 'package-1.zip')

        $clone = Join-Path $root 'clone'
        New-Item -ItemType Directory -Path $clone | Out-Null
        Copy-Item (Join-Path $root 'portable.ps1'), (Join-Path $root 'portable.json'), (Join-Path $root 'portable.schema.json') $clone
        & (Join-Path $clone 'portable.ps1') -AppName Example -InstallRoot $destination

        $global:portableTestDownloads | Should -Be 1
    }

    It 'downloads and extracts into each destination and reuses them on later runs' {
        & (Join-Path $root 'portable.ps1') -AppName Example
        $destination = Join-Path $root 'other'
        & (Join-Path $root 'portable.ps1') -AppName Example -InstallRoot $destination
        & (Join-Path $root 'portable.ps1') -AppName Example -InstallRoot $destination
        & (Join-Path $root 'portable.ps1') -AppName Example

        $global:portableTestDownloads | Should -Be 2
        Test-Path (Join-Path $destination 'package-1.zip') | Should -BeTrue
        Test-Path (Join-Path $destination 'package-1\app.txt') | Should -BeTrue
        (Get-Item (Join-Path $destination 'Example')).Target | Should -Be (Join-Path $destination 'package-1')
        (Get-Item (Join-Path $root 'Example')).Target | Should -Be (Join-Path $root 'package-1')
    }
}
