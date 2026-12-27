# Used by packaging and by NSIS before it embeds the uninstaller.
[CmdletBinding(DefaultParameterSetName = 'Sign')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Sign')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Check')][switch]$Check
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:ETCH_WINDOWS_CERT -notmatch '^[A-Fa-f0-9]{40}$') {
    throw 'Set ETCH_WINDOWS_CERT to one CurrentUser\My code signing certificate thumbprint'
}
$thumbprint = $env:ETCH_WINDOWS_CERT.ToUpperInvariant()
$cert = Get-Item -LiteralPath "Cert:\CurrentUser\My\$thumbprint"
$eku = $cert.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.37' }
$now = Get-Date
if (-not $cert.HasPrivateKey -or $cert.NotBefore -gt $now -or $cert.NotAfter -le $now -or
    -not $eku -or '1.3.6.1.5.5.7.3.3' -notin $eku.EnhancedKeyUsages.Value -or
    -not $cert.Verify()) {
    throw 'Need a valid, trusted code signing certificate with an accessible private key'
}
$timestamp = [Uri]$env:ETCH_WINDOWS_TIMESTAMP_URL
if (-not $timestamp -or -not $timestamp.IsAbsoluteUri -or
    $timestamp.Scheme -notin @('https','http') -or $timestamp.UserInfo) {
    throw 'Set ETCH_WINDOWS_TIMESTAMP_URL to the RFC 3161 endpoint provided by your CA'
}
$sdk = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$tool = Get-ChildItem -Path "$sdk\10.*\x64\signtool.exe" -File |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending |
    Select-Object -First 1
if (-not $tool) { throw 'Install the Windows SDK x64 signing tools' }
if ($Check) { return }

$file = (Resolve-Path -LiteralPath $Path).ProviderPath
& $tool.FullName sign /sha1 $thumbprint /fd SHA256 /tr $timestamp.AbsoluteUri /td SHA256 $file
if ($LASTEXITCODE -ne 0) { throw 'Signing or RFC 3161 timestamp failed' }
& $tool.FullName verify /pa /all /tw $file
if ($LASTEXITCODE -ne 0) { throw 'SignTool verification failed' }
$sig = Get-AuthenticodeSignature -LiteralPath $file
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Thumbprint -ne $thumbprint -or
    -not $sig.TimeStamperCertificate -or $sig.SignatureType -ne 'Authenticode') {
    throw 'Missing trusted Authenticode signature, expected publisher or timestamp'
}
Write-Host "Verified signature and timestamp for $(Split-Path $file -Leaf)"
