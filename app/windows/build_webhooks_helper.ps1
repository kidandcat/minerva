# Builds the minerva-webhooks.exe helper (..\relay\cmd\minerva-webhooks) for Windows into the
# destination directory (next to minerva.exe, where lib/webhooks/webhooks.dart looks).
# Without Go or the relay sources the app still builds, just without webhooks.
param(
  [Parameter(Mandatory = $true)]
  [string]$DestDir
)

$ErrorActionPreference = 'Stop'

$rawSrc = Join-Path $PSScriptRoot '..\..\relay'
if (-not (Test-Path $rawSrc)) {
  Write-Warning "relay sources not found at $rawSrc; Minerva is built without webhooks (minerva-webhooks.exe)."
  exit 0
}

if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
  Write-Warning 'Go not found; Minerva is built without webhooks (minerva-webhooks.exe).'
  exit 0
}

$src = Resolve-Path $rawSrc
New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
$dest = Join-Path $DestDir 'minerva-webhooks.exe'

Push-Location $src
try {
  $env:CGO_ENABLED = '0'
  $env:GOTOOLCHAIN = 'local'
  & go build -trimpath -ldflags='-s -w' -o $dest ./cmd/minerva-webhooks
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
  Pop-Location
}
