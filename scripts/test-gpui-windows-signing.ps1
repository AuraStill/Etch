# Disposable GitHub-hosted Windows VM only. Never change any trusted root store.
param([string]$Path)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:ETCH_RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'This fixture requires a GitHub-hosted runner'
}

function Test-EtchFixtureSignature([string]$File) {
    $leaf = [System.Security.Cryptography.X509Certificates.X509Certificate]::CreateFromSignedFile($File)
    if ($leaf.GetCertHashString() -ne $env:ETCH_FIXTURE_CERT) { throw "Unexpected signer for $File" }
}
function Set-EtchFixtureSignature([string]$File) {
    & $env:ETCH_FIXTURE_TOOL sign /sha1 $env:ETCH_FIXTURE_CERT /fd SHA256 $File
    if ($LASTEXITCODE -ne 0) { throw "Could not sign $File with the ephemeral fixture certificate" }
    Test-EtchFixtureSignature $File
}
if ($Path) {
    Set-EtchFixtureSignature $Path
    return
}

$package = Join-Path $PSScriptRoot 'package-gpui-windows.ps1'
$env:ETCH_WINDOWS_CERT = $null
$expected = $false
try { & $package -Distribution } catch { $expected = $_.Exception.Message -like 'Set ETCH_WINDOWS_CERT*' }
if (-not $expected) { throw 'Distribution without credentials must fail before building' }

$nsis = Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe'
if (-not (Test-Path $nsis)) { $nsis = (Get-Command makensis.exe).Source }
$env:ETCH_FIXTURE_TOOL = (Get-ChildItem -Path "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\signtool.exe" -File |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1).FullName
$stage = Join-Path $env:RUNNER_TEMP ("Etch test " + [guid]::NewGuid())
New-Item -ItemType Directory -Path $stage | Out-Null
$install = Join-Path $stage 'installed'
$cert = New-SelfSignedCertificate -Subject 'CN=Etch CI disposable test' -Type CodeSigningCert -CertStoreLocation 'Cert:\CurrentUser\My' -KeyExportPolicy NonExportable
try {
    $env:ETCH_FIXTURE_CERT = $cert.Thumbprint
    $env:ETCH_WINDOWS_CERT = $cert.Thumbprint
    $expected = $false
    try { & $package -Distribution } catch { $expected = $_.Exception.Message -like 'Need a valid, trusted*' }
    if (-not $expected) { throw 'An untrusted certificate cannot sign a release' }

    # Exercise the actual NSIS callback and read the signatures back after extraction.
    # The temporary test installer and its payload never enter the artifacts directory.
    $app = Join-Path $stage 'Application.exe'
    Copy-Item -LiteralPath 'target\release\etch-desktop.exe' -Destination $app
    Set-EtchFixtureSignature $app
    $defines = @('/DSIGNED', "/DPWSH=$PSHOME\pwsh.exe", "/DSIGN_SCRIPT=$PSCommandPath",
                 "/DSTAGE=$stage", '/DVERSION=0.0.0-test')
    & $nsis @defines 'packaging\windows.nsi'
    if ($LASTEXITCODE -ne 0) { throw 'Signing test installer failed' }
    $installer = Join-Path $stage 'Installer.exe'
    Set-EtchFixtureSignature $installer
    $process = Start-Process -FilePath $installer -ArgumentList "/S /D=$install" -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw 'Silent installation failed' }
    $uninstaller = Join-Path $install 'Uninstall.exe'
    Test-EtchFixtureSignature (Join-Path $install 'EtchPreview.exe')
    Test-EtchFixtureSignature $uninstaller
    $process = Start-Process -FilePath $uninstaller -ArgumentList "/S _?=$install" -Wait -PassThru
    if ($process.ExitCode -ne 0 -or (Test-Path (Join-Path $install 'EtchPreview.exe'))) {
        throw 'Silent uninstallation failed'
    }
    Write-Host 'Verified test signatures on application, installer and extracted uninstaller'
} finally {
    Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($cert.Thumbprint)" -DeleteKey
    Remove-Item -LiteralPath $stage -Force -Recurse
    $env:ETCH_WINDOWS_CERT = $null
    $env:ETCH_FIXTURE_CERT = $null
    $env:ETCH_FIXTURE_TOOL = $null
}
