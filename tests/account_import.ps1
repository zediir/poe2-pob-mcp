# Account/character-import flow against a TEST PoB (bridge on port 49101, started with POB_MCP_DEBUG=1).
# The PoE API network calls are stubbed (tests\TestHooks.lua); everything else is the real bridge + PoB code.
# -PoBSrc: the src\ folder of the TEST PoB checkout the bridge is installed in (TestHooks.lua is copied there)
param([Parameter(Mandatory = $true)][string]$PoBSrc)
$ErrorActionPreference = "Continue"
$env:POB_MCP_PORT = "49101"
$here = $PSScriptRoot
$py = Join-Path $here "..\host\.venv\Scripts\python.exe"
$drive = Join-Path $here "drive.py"
function Invoke-Bridge($cmd, $json = "{}") {
	Write-Host "`n=== $cmd $json"
	$json | & $py $drive $cmd - 2>&1 | ForEach-Object { "$_" }
}

Copy-Item (Join-Path $here "TestHooks.lua") (Join-Path $PoBSrc "PoBMCP\TestHooks.lua") -Force
Invoke-Bridge reload
Invoke-Bridge account_logout
Invoke-Bridge characters_list                      # expect AUTH_REQUIRED
Invoke-Bridge character_import '{"name": "StubTotems"}'   # expect AUTH_REQUIRED
Invoke-Bridge test_stub_poe
Invoke-Bridge account_status                       # authorized (stub token)
Invoke-Bridge characters_list
Invoke-Bridge character_import '{"name": "Nobody", "target": "current"}'   # expect NOT_FOUND
Invoke-Bridge character_import '{"name": "StubTotems", "onUnsaved": "discard"}'
Invoke-Bridge items_equipped
Invoke-Bridge skills_list
Invoke-Bridge character_import '{"name": "StubTotems", "target": "current", "parts": "items"}'   # expect WOULD_OVERWRITE
Invoke-Bridge character_import '{"name": "StubTotems", "target": "current", "parts": "items", "overwrite": true}'
Invoke-Bridge account_logout
