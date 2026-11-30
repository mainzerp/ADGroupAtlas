# Stores the Entra app client secret encrypted with machine-scope DPAPI.
# The file can only be decrypted on this computer; restrict its NTFS ACL to the accounts that run the export.
param(
    [Parameter(Mandatory)][string]$Path,
    [SecureString]$Secret
)
$ErrorActionPreference = 'Stop'
if (!$Secret) { $Secret = Read-Host -Prompt 'Entra client secret value' -AsSecureString }
Add-Type -AssemblyName System.Security
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secret)
$plain = $null
try {
    $plain = [Text.Encoding]::UTF8.GetBytes([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr))
    if (!$plain.Length) { throw 'The client secret must not be empty.' }
    $protected = [Security.Cryptography.ProtectedData]::Protect($plain, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    [IO.File]::WriteAllBytes([IO.Path]::GetFullPath($Path), $protected)
} finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    if ($plain) { [Array]::Clear($plain, 0, $plain.Length) }
}
