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

# Archives, extracted folders and junctions are all placed in this directory.
$destinationBase = if ($PSBoundParameters.ContainsKey('InstallRoot')) {
    Get-AbsolutePath $InstallRoot
} else {
    $PSScriptRoot
}

# iterate over all apps or the ones provided by `$AppName`
foreach ($app in ($portable | ?{-not $PSBoundParameters.ContainsKey('AppName') -or $_.name -in $AppName})) {

    $name        = $app.name
    $url         = $app.url
    $match       = $app.match
    $destination = $app.destination
    $expandHere  = ($null -ne $app.expandHere) -and $app.expandHere
    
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
        $asset = (Invoke-WebRequest $url).Content -split '\r?\n' |
            Where-Object { $_ -clike 'PRODUCT,*' } |
            ConvertFrom-Csv |
            Where-Object { $_.'RELATIVE-URL' -match 'sqlite-tools-win-x64-\d+\.zip$' }

        $uri     = [uri]::new([uri]$url, $asset.'RELATIVE-URL')
        $outFile = $uri.Segments[-1]
        $uri     = $uri.AbsoluteUri
    }
    {$_ -in 'github', 'gitlab', 'sqlite'} {
        if (-not (Test-Path -LiteralPath $destinationBase -PathType Container)) {
            New-Item -ItemType Directory -Path $destinationBase -Force | Out-Null
        }
        $outFile = Join-Path $destinationBase $outFile

        # Download if not present or forced to
        if ($Force -or (-not (Test-Path -LiteralPath $outFile -PathType Leaf))) {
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
        
        # `expandHere` handling: Either take the name without extension or—in case
        # of `expandHere`—get the folder name from the zip file.
        $nameWoExt = [System.IO.Path]::GetFileNameWithoutExtension($outFile)
        $expandDir = if ($expandHere) { $destinationBase } else { Join-Path $destinationBase $nameWoExt }
        $resultDir = if ($expandHere) {
            Join-Path $destinationBase (Get-ZipRootFile $outFile)
        } else {
            Join-Path $destinationBase $nameWoExt
        }
        
        # Unzip if not present or forced to
        if ($Force -or (-not (Test-Path -LiteralPath $resultDir -PathType Container))) {
            Write-Host "Expanding archive for '$name'..."
            Expand-Archive -LiteralPath $outFile -DestinationPath $expandDir -Force:$Force
            Write-Host "Expanding finished!" -ForegroundColor green
        }

        $destinationPath = Join-Path $destinationBase $destination
        $destinationParent = Split-Path -Parent $destinationPath
        if (-not (Test-Path -LiteralPath $destinationParent -PathType Container)) {
            New-Item -ItemType Directory -Path $destinationParent -Force | Out-Null
        }

        # Don't check existing junction; always force (re-)creation
        New-Item -ItemType Junction `
          -Path $destinationPath `
          -Target (Get-AbsolutePath $resultDir) `
          -Force |
        Out-Null
        Write-Host "Created junction $destinationPath -> $resultDir" -ForegroundColor green
    }
    default {
        Write-Error "Provider '$_' is unknown!"
    }
    }
}