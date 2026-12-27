[CmdletBinding()]
param([switch]$Distribution)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sign = Join-Path $PSScriptRoot 'sign-gpui-windows.ps1'
$signed = $Distribution -or (Test-Path Env:ETCH_WINDOWS_CERT)
if ($signed) { & $sign -Check }

Push-Location (Join-Path $PSScriptRoot '..')
try {
    $manifest = cargo metadata --locked --format-version 1 --no-deps | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Cargo metadata failed' }
    $version = ($manifest.packages | Where-Object name -eq 'etch-desktop').version
    if ($version -notmatch '^\d+\.\d+\.\d+(-rc\.\d+)?$') { throw 'Invalid package version' }
    $release = Join-Path $manifest.target_directory 'release'
    $output = $release
    $product = 'Etch-Preview'
    $extra = @()
    if ($Distribution) {
        $output = Join-Path $manifest.target_directory "distribution\$version"
        $product = 'Etch'
        $extra = @('--features','distribution')
    }
    $final = Join-Path $output "$product-$version-x64.exe"
    if ($Distribution -and (Test-Path -LiteralPath $final)) { throw 'Distribution output already exists' }
    cargo build --locked --release -p etch-desktop @extra
    if ($LASTEXITCODE -ne 0) { throw 'Rust build failed' }
    $nsis = Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe'
    if (-not (Test-Path -LiteralPath $nsis)) { $nsis = (Get-Command makensis.exe).Source }
    $stage = Join-Path $output ('.etch-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    try {
        $app = Join-Path $stage 'Application.exe'
        Copy-Item -LiteralPath (Join-Path $release 'etch-desktop.exe') -Destination $app
        $defines = @("/DSTAGE=$stage", "/DVERSION=$version")
        if ($Distribution) { $defines += '/DDISTRIBUTION' }
        if ($signed) {
            & $sign -Path $app
            $defines += @('/DSIGNED', "/DPWSH=$PSHOME\pwsh.exe", "/DSIGN_SCRIPT=$sign")
        } else {
            Write-Warning 'Unsigned preview for testing only'
        }
        & $nsis @defines 'packaging\windows.nsi'
        if ($LASTEXITCODE -ne 0) { throw 'NSIS packaging or uninstaller signing failed' }
        $installer = Join-Path $stage 'Installer.exe'
        if ($signed) { & $sign -Path $installer }
        if ($Distribution) {
            [IO.File]::Move($installer, $final)
        } else {
            Move-Item -LiteralPath $installer -Destination $final -Force
        }
        Get-FileHash -LiteralPath $final -Algorithm SHA256
    } finally {
        Remove-Item -LiteralPath $stage -Force -Recurse
    }
} finally {
    Pop-Location
}
