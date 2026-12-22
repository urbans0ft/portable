#Requires -Version 7.6
[CmdletBinding(SupportsShouldProcess)]
[OutputType([void])]
param(
    [ValidateScript({
        $_ -in (Get-Content (Join-Path $PSScriptRoot 'portable.json') -Raw |
            ConvertFrom-Json).name
    })]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete)

        (Get-Content (Join-Path $PSScriptRoot 'portable.json') -Raw |
            ConvertFrom-Json).name |
            Where-Object { $_ -like "$wordToComplete*" }
    })]
    [string[]]$AppName,
    [String]$InstallRoot,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

################################################################################

function Get-AbsolutePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )
    # Unlike `Resolve-Path` this also works for paths that don't exist yet.
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

################################################################################

function Select-Asset {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [PSCustomObject[]]$Assets
    )

    switch ($Assets.Count) {
        0 { throw 'No matching assets found.' }
        1 { return $Assets[0] }
        default {
            # Ambiguous match: let the user pick; `&` makes the number the hotkey.
            $choices = @(for ($i = 0; $i -lt $Assets.Count; $i++) {
                [System.Management.Automation.Host.ChoiceDescription]::new(
                    "&$($i + 1) $($Assets[$i].name)"
                )
            })

            $index = $Host.UI.PromptForChoice(
                'Select asset',
                'Multiple matching assets found. Which one do you want?',
                $choices,
                0
            )

            return $Assets[$index]
        }
    }
}

################################################################################

function Get-ZipRootFile {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $zip = [System.IO.Compression.ZipFile]::OpenRead((Get-AbsolutePath $Path))

    try {
        # The first path segment of every entry is its top level file or folder.
        $zip.Entries |
            ForEach-Object { ($_.FullName -split '[/\\]')[0] } |
            Select-Object -Unique
    }
    finally {
        $zip.Dispose()
    }
}

################################################################################

# test portable.json and get ps object
Test-Json -LiteralPath (Join-Path $PSScriptRoot 'portable.json') -SchemaFile (Join-Path $PSScriptRoot 'portable.schema.json') | Out-Null
$portable = Get-Content (Join-Path $PSScriptRoot 'portable.json') -Raw | ConvertFrom-Json

# Archives, extracted folders, junctions and the state are all placed in this directory.
$destinationBase = if ($PSBoundParameters.ContainsKey('InstallRoot')) {
    Get-AbsolutePath $InstallRoot
} else {
    $PSScriptRoot
}

# The state remembers every package version installed in this directory per app:
# { "<app name>": [{ "archiveName": "...", "folderName": "..." }] }
$statePath = Join-Path $destinationBase '.portable-state.json'
$state = if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json -AsHashtable
} else {
    @{}
}

# iterate over all apps or the ones provided by `$AppName`
foreach ($app in ($portable | ?{-not $PSBoundParameters.ContainsKey('AppName') -or $_.name -in $AppName})) {

    $name        = $app.name
    $url         = $app.url
    $match       = $app.match
    $destination = $app.destination
    $expandHere  = ($null -ne $app.expandHere) -and $app.expandHere
    
    # `switch` runs every matching block in order: First the provider specific
    # ones determine `$uri` and `$outFile`, then the shared one does the install.
    switch ($app.provider) {
    {$_ -in 'github', 'gitlab'} {
        $release = Invoke-RestMethod -Uri $url
    }
    "gitlab" {
        $asset   = Select-Asset -Assets @($release.assets.links | Where-Object { $_.name -match $match })
        if ($null -eq $asset) {
            Write-Error "Didn't find the asset '$name' matching '$match'."
        }
        $uri     = $asset.direct_asset_url
        $outFile = $asset.name
    }
    "github" {
        $asset   = Select-Asset -Assets @($release.assets | Where-Object { $_.name -match $match })
        if ($null -eq $asset) {
            Write-Error "Didn't find the asset '$name' matching '$match'."
        }
        $uri     = $asset.browser_download_url
        $outFile = $asset.name
    }
    "sqlite" {
        # There is no release API, but the download page embeds a CSV list whose
        # header and rows all start with 'PRODUCT,'.
        $assets = (Invoke-WebRequest $url).Content -split '\r?\n' |
            Where-Object { $_ -clike 'PRODUCT,*' } |
            ConvertFrom-Csv |
            Select-Object 'RELATIVE-URL', @{ Name = 'name'; Expression = { Split-Path -Leaf $_.'RELATIVE-URL' } }

        $asset   = Select-Asset -Assets @($assets | Where-Object { $_.name -match $match })
        $uri     = [uri]::new([uri]$url, $asset.'RELATIVE-URL').AbsoluteUri
        $outFile = $asset.name
    }
    {$_ -in 'github', 'gitlab', 'sqlite'} {
        # Look up whether this exact package version has been installed before.
        $assetName = $outFile
        $records = @(if ($state.Contains($name)) { $state[$name] })
        $record = $records | Where-Object { $_.archiveName -eq $assetName }

        if (-not (Test-Path -LiteralPath $destinationBase -PathType Container)) {
            New-Item -ItemType Directory -Path $destinationBase -Force | Out-Null
        }
        $outFile = Join-Path $destinationBase $assetName

        # The archive is only needed if the recorded folder isn't present anymore.
        $isExtracted = $record -and
            (Test-Path -LiteralPath (Join-Path $destinationBase $record.folderName) -PathType Container)

        # Download if needed and not present or forced to
        if ($Force -or -not ($isExtracted -or (Test-Path -LiteralPath $outFile -PathType Leaf))) {
            Write-Host "Downloading asset for '$name'..."
            try {
                Invoke-WebRequest -Uri $uri -OutFile $outFile
            }
            catch {
                # Purge the partial file, or the next run would take it as cached.
                if (Test-Path -LiteralPath $outFile -PathType Leaf) {
                    Remove-Item -LiteralPath $outFile -Force
                }
                throw
            }
            Write-Host "Download finished!" -ForegroundColor green
        }
        
        # Determine the extracted folder: Prefer the recorded one. Otherwise take the
        # archive name without extension or—in case of `expandHere`, where the zip
        # brings its own root folder—get the folder name from the zip file.
        $nameWoExt = [System.IO.Path]::GetFileNameWithoutExtension($outFile)
        $expandDir = if ($expandHere) { $destinationBase } else { Join-Path $destinationBase $nameWoExt }
        $resultDir = if ($record) {
            Join-Path $destinationBase $record.folderName
        } elseif ($expandHere) {
            Join-Path $destinationBase (Get-ZipRootFile $outFile)
        } else {
            Join-Path $destinationBase $nameWoExt
        }
        
        # Unzip if not present or forced to
        # TODO(#1): Support `.7z` and self-extracting archives, e.g. MinGW and PortableGit.
        if ($Force -or (-not (Test-Path -LiteralPath $resultDir -PathType Container))) {
            Write-Host "Expanding archive for '$name'..."
            Expand-Archive -LiteralPath $outFile -DestinationPath $expandDir -Force:$Force
            Write-Host "Expanding finished!" -ForegroundColor green
        }

        # The app's `destination` may be nested, so ensure its parent exists.
        $destinationPath = Join-Path $destinationBase $destination
        $destinationParent = Split-Path -Parent $destinationPath
        if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
            New-Item -ItemType Directory -Path $destinationParent -Force | Out-Null
        }

        # Don't check existing junction; always force (re-)creation
        $junction = New-Item -ItemType Junction `
          -Path $destinationPath `
          -Target (Get-AbsolutePath $resultDir) `
          -Force
        # Nothing is returned with `-WhatIf`, so the state remains untouched then.
        if ($junction) {
            Write-Host "Created junction $destinationPath -> $resultDir" -ForegroundColor green
            # Everything succeeded: remember this version if it's a new one.
            if (-not $record) {
                $state[$name] = $records + @{
                    archiveName = $assetName
                    folderName  = Split-Path -Leaf $resultDir
                }
                $state | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $statePath
            }
        }
    }
    default {
        Write-Error "Provider '$_' is unknown!"
    }
    }
}