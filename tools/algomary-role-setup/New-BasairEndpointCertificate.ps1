# Optional owner-approved local endpoint certificate staging (Windows Server 2019).
# Creates only a NEW ACL-secured folder and an in-memory self-signed leaf.
# Does not install a CA, certificate, trust, gateway config or service change.
[CmdletBinding()]
param([string]$ServerIp,[string]$Root='C:\AI-Server')
$ErrorActionPreference='Stop'
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run on the AI server in Administrator PowerShell.'
}
if (-not $ServerIp) { $ServerIp=Read-Host 'Exact IPv4 address of this AI server approved for the HTTPS SAN' }
$ip=$null
if (-not [Net.IPAddress]::TryParse($ServerIp,[ref]$ip) -or $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $ip.ToString() -ne $ServerIp) {
  throw 'Enter a canonical IPv4 address, not a guessed or external hostname.'
}
if ($ip.Equals([Net.IPAddress]::Any) -or [Net.IPAddress]::IsLoopback($ip)) { throw 'Specify the actual server interface address.' }
$bound=@(Get-NetIPAddress -AddressFamily IPv4 -IPAddress $ServerIp -ErrorAction SilentlyContinue | Where-Object {$_.AddressState -eq 'Preferred'})
if ($bound.Count -ne 1) { throw 'The exact IPv4 is not a unique active address on this server; no certificate generated.' }
foreach($t in @('System.Security.Cryptography.X509Certificates.CertificateRequest','System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder','System.Security.Cryptography.RSACng')) {
  if (-not ($t -as [type])) { throw '.NET Framework 4.7.2 or newer cryptography support is required; no certificate generated.' }
}
$cfg=Join-Path $Root 'Config'
$py=Join-Path $Root 'Engines\Python312\python.exe'
$helper=Join-Path $Root 'DirectGateway\owner_tls.py'
if (-not (Test-Path -LiteralPath $py -PathType Leaf) -or -not (Test-Path -LiteralPath $helper -PathType Leaf)) { throw 'Installed 2.2 TLS helper or Python is absent.' }
if ((Get-FileHash -LiteralPath $helper -Algorithm SHA256).Hash.ToLowerInvariant() -ne '3ad31b7583278ce95d7b153492466a7707dcecb484007a541b3c793eb718adaf') { throw 'TLS helper source differs from audited 2.2; no certificate generated.' }
$preflight=@'
from pathlib import Path
import sys
root=Path(sys.argv[1])
sys.path.insert(0,str(root/'DirectGateway'))
from owner_tls import inspect_path,check_acl
inspect_path(root,True);inspect_path(root/'Config',True)
check_acl([(root,False),(root/'Config',False)])
print('Existing root/config permissions passed read-only check.')
'@
& $py -B -c $preflight $Root
if ($LASTEXITCODE -ne 0) { throw 'Existing server folder ACL was not approved; no certificate generated.' }
Write-Host "A 365-day self-signed SERVER LEAF for exact IP SAN $ServerIp will be generated in a private folder, without a CA or certificate-store import."
Write-Host 'The current HTTP gateway remains unchanged. Only the public .cer may later be trusted separately, by explicit fingerprint verification on intended clients.'
if ((Read-Host 'Type CREATE ENDPOINT CERT to authorize creation') -cne 'CREATE ENDPOINT CERT') { Write-Host 'Cancelled. Nothing changed.'; return }
$folder=Join-Path $cfg ('BasairEndpointCert-'+[Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $folder | Out-Null
& icacls.exe $folder '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not secure newly created folder; no key generated.' }
$aclCheck=@'
from pathlib import Path
import sys
root=Path(sys.argv[1]); folder=Path(sys.argv[2])
sys.path.insert(0,str(root/'DirectGateway'))
from owner_tls import inspect_path,check_acl
inspect_path(folder,True); check_acl([(folder,True)])
'@
& $py -B -c $aclCheck $Root $folder
if ($LASTEXITCODE -ne 0) { throw 'Private folder ACL failed verification; no key generated.' }
function Write-Pem([string]$File,[string]$Label,[byte[]]$Bytes) {
  $b64=[Convert]::ToBase64String($Bytes,[Base64FormattingOptions]::InsertLineBreaks)
  $text="-----BEGIN ${Label}-----`r`n$b64`r`n-----END ${Label}-----`r`n"
  [IO.File]::WriteAllText($File,$text,[Text.Encoding]::ASCII)
}
$key=$null; $rsa=$null; $cert=$null; $pkcs8=$null
try {
  # Ephemeral CNG RSA key: no Personal or Root Windows store is changed.
  $config=[Security.Cryptography.CngKeyCreationParameters]::new()
  $config.Provider=[Security.Cryptography.CngProvider]::MicrosoftSoftwareKeyStorageProvider
  $config.ExportPolicy=[Security.Cryptography.CngExportPolicies]([Security.Cryptography.CngExportPolicies]::AllowExport -bor [Security.Cryptography.CngExportPolicies]::AllowPlaintextExport)
  $config.KeyUsage=[Security.Cryptography.CngKeyUsages]([Security.Cryptography.CngKeyUsages]::Signing -bor [Security.Cryptography.CngKeyUsages]::Decryption)
  $config.Parameters.Add([Security.Cryptography.CngProperty]::new('Length',[BitConverter]::GetBytes([int]3072),[Security.Cryptography.CngPropertyOptions]::None))
  $key=[Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::Rsa,$null,$config)
  $rsa=[Security.Cryptography.RSACng]::new($key)
  $req=[Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$ServerIp",$rsa,[Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1)
  $san=[Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
  $san.AddIpAddress($ip)
  $req.CertificateExtensions.Add($san.Build($false))
  $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false,$false,0,$true))
  $usage=[Security.Cryptography.X509Certificates.X509KeyUsageFlags]([Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature -bor [Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyEncipherment)
  $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($usage,$true))
  $oids=[Security.Cryptography.OidCollection]::new()
  [void]$oids.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
  $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids,$false))
  $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension]::new($req.PublicKey,$false))
  $now=[DateTimeOffset]::UtcNow
  $cert=$req.CreateSelfSigned($now.AddMinutes(-5),$now.AddDays(365))
  $der=$cert.Export([Security.Cryptography.X509Certificates.X509ContentType]::Cert)
  $pkcs8=$key.Export([Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob)
  if ($pkcs8.Length -lt 512 -or $rsa.KeySize -lt 3072) { throw 'Private key export did not meet the expected strength.' }
  Write-Pem (Join-Path $folder 'certificate-chain.pem') 'CERTIFICATE' $der
  # Explicit leaf trust anchor (CA=false), not a CA able to sign others' certificates.
  Write-Pem (Join-Path $folder 'trusted-ca.pem') 'CERTIFICATE' $der
  Write-Pem (Join-Path $folder 'private-key.pem') 'PRIVATE KEY' $pkcs8
  $public=Join-Path $folder 'basair-endpoint-trust.cer'
  [IO.File]::WriteAllBytes($public,$der)
  & icacls.exe $folder '/setowner' '*S-1-5-32-544' '/T' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'Could not verify staged certificate ownership; do not trust or use these staged files.' }
  $verify=@'
from pathlib import Path
import sys,ssl
root=Path(sys.argv[1]); folder=Path(sys.argv[2]); host=sys.argv[3]
sys.path.insert(0,str(root/'DirectGateway'))
from owner_tls import inspect_path,check_acl,bounded,verify_in_memory
cert=folder/'certificate-chain.pem'; key=folder/'private-key.pem'; trust=folder/'trusted-ca.pem'
inspect_path(folder,True)
bounded(cert,1024*1024); bounded(key,512*1024); bounded(trust,1024*1024)
check_acl([(folder,True),(cert,False),(key,True),(trust,False)])
server=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); server.minimum_version=ssl.TLSVersion.TLSv1_2
server.load_cert_chain(str(cert),str(key),password=lambda:b'')
client=ssl.create_default_context(cafile=str(trust)); client.hostname_checks_common_name=False
verify_in_memory(server,client,host)
print('Installed 2.2 TLS verifier accepted the exact certificate/key/trust and IP SAN in memory.')
'@
  & $py -B -c $verify $Root $folder $ServerIp
  if ($LASTEXITCODE -ne 0) { throw 'TLS handshake/SAN/ACL verification failed; no configuration changed, do not use this stage.' }
  Write-Host "Private certificate folder: $folder"
  Write-Host "Expected HTTPS: https://${ServerIp}:18110 (not activated)"
  Write-Host "PUBLIC certificate ONLY to copy: $public"
  Write-Host "Public DER certificate SHA256: $((Get-FileHash -LiteralPath $public -Algorithm SHA256).Hash)"
  Write-Host "Expires: $($cert.NotAfter.ToUniversalTime().ToString('u'))"
  Write-Host 'No trust installed. Have owner independently verify the public fingerprint and explicitly approve trust ONLY on intended client accounts before any HTTPS transition.'
} finally {
  if ($null -ne $pkcs8) { [Array]::Clear($pkcs8,0,$pkcs8.Length) }
  if ($null -ne $cert) {$cert.Dispose()}
  if ($null -ne $rsa) {$rsa.Dispose()}
  if ($null -ne $key) {$key.Dispose()}
}
