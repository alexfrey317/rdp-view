# Run once as the same Windows user who runs Chrome.
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-p]{32}$')][string]$ExtensionId,
    [string]$Bridge = "$env:LOCALAPPDATA\RDPView\mobile-v7\RdpViewBridge.exe"
)
$ErrorActionPreference = 'Stop'
$exe = (Get-Item -LiteralPath $Bridge).FullName
$name = 'com.rdpview.relay'
$manifest = Join-Path (Split-Path $exe) "$name.json"
$config = @{
    name = $name
    description = 'RDPView Relay'
    path = $exe
    type = 'stdio'
    allowed_origins = @("chrome-extension://$ExtensionId/")
}
[IO.File]::WriteAllText($manifest, ($config | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
$key = "HKCU:\Software\Google\Chrome\NativeMessagingHosts\$name"
New-Item -Path $key -Force | Out-Null
Set-Item -Path $key -Value $manifest
Write-Output "Registered Relay. Click the RDPView Relay extension in Chrome to connect."
