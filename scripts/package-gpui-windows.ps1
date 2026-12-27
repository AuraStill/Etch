$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')
cargo build --locked --release -p etch-desktop
if ($LASTEXITCODE) { throw 'Rust build failed' }
function Set-EtchPackageSignature([string]$Path) {
  if ($env:ETCH_WINDOWS_CERT) {
    $cert = Get-Item "Cert:\CurrentUser\My\$env:ETCH_WINDOWS_CERT"
    $result = Set-AuthenticodeSignature -FilePath $Path -Certificate $cert -HashAlgorithm SHA256
    if ($result.Status -ne 'Valid') { throw 'Signing failed' }
  }
}
Set-EtchPackageSignature 'target\release\etch-desktop.exe'
$nsis = Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe'
if (-not (Test-Path $nsis)) { $nsis = 'makensis.exe' }
& $nsis 'packaging\windows.nsi'
if ($LASTEXITCODE) { throw 'NSIS packaging failed' }
$installer = 'target\release\Etch-Preview-3.0.0-rc.4-x64.exe'
Set-EtchPackageSignature $installer
Get-FileHash $installer -Algorithm SHA256
