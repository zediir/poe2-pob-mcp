<#
.SYNOPSIS
  Installs the pob-mcp bridge into Path of Building (PoE2) and sets up the MCP host.

.DESCRIPTION
  - Creates %APPDATA%\pob-mcp\token (shared secret between the MCP host and the bridge).
  - Copies PoBMCP.lua and PoBMCP\ into the PoB install folder. These files are not in PoB's
    update manifest, so PoB's auto-updater leaves them alone; re-run this script only to
    update pob-mcp itself.
  - Creates "Path of Building (PoE2) + Claude" shortcuts (Desktop and Start Menu) that start
    PoB through PoBMCP.lua.
  - Creates the Python venv for the host and installs it.
#>
param(
	[string]$InstallDir = (Join-Path $env:APPDATA "Path of Building Community (PoE2)"),
	[switch]$NoShortcut,
	[switch]$NoHost
)
$ErrorActionPreference = "Stop"
$root = $PSScriptRoot

# 1. Token
$dataDir = Join-Path $env:APPDATA "pob-mcp"
New-Item -ItemType Directory -Force $dataDir | Out-Null
$tokenFile = Join-Path $dataDir "token"
if (-not (Test-Path $tokenFile)) {
	$bytes = New-Object byte[] 32
	[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
	$token = -join ($bytes | ForEach-Object { $_.ToString("x2") })
	[System.IO.File]::WriteAllText($tokenFile, $token)
	Write-Host "Created token: $tokenFile"
}

# 2. Bridge files
$defaultDir = Join-Path $env:APPDATA "Path of Building Community (PoE2)"
if (-not $InstallDir) { $InstallDir = $defaultDir }
# A relative -InstallDir is relative to where you ran the script from, not to PowerShell's location
$InstallDir = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Get-Location).ProviderPath, $InstallDir))
# A PoB source checkout keeps Launch.lua in src\
if (-not (Test-Path (Join-Path $InstallDir "Launch.lua")) -and (Test-Path (Join-Path $InstallDir "src\Launch.lua"))) {
	$InstallDir = Join-Path $InstallDir "src"
}
if (-not (Test-Path (Join-Path $InstallDir "Launch.lua"))) {
	throw "Launch.lua not found in '$InstallDir'. Pass -InstallDir with the PoB folder (the installed one is " +
		"'$defaultDir'), or leave -InstallDir out to use that."
}
Write-Host "Installing into $InstallDir"
Copy-Item (Join-Path $root "bridge\PoBMCP.lua") $InstallDir -Force
New-Item -ItemType Directory -Force (Join-Path $InstallDir "PoBMCP") | Out-Null
Copy-Item (Join-Path $root "bridge\PoBMCP\*.lua") (Join-Path $InstallDir "PoBMCP") -Force
Write-Host "Bridge installed into $InstallDir"

# 3. Shortcuts
if (-not $NoShortcut) {
	$exe = Get-ChildItem $InstallDir -Filter "Path of Building*.exe" | Select-Object -First 1
	if (-not $exe) { throw "PoB executable not found in $InstallDir" }
	$shell = New-Object -ComObject WScript.Shell
	$targets = @(
		[Environment]::GetFolderPath("Desktop"),
		(Join-Path ([Environment]::GetFolderPath("StartMenu")) "Programs")
	)
	foreach ($dir in $targets) {
		$lnk = $shell.CreateShortcut((Join-Path $dir "Path of Building (PoE2) + Claude.lnk"))
		$lnk.TargetPath = $exe.FullName
		$lnk.Arguments = '"' + (Join-Path $InstallDir "PoBMCP.lua") + '"'
		$lnk.WorkingDirectory = $InstallDir
		$lnk.IconLocation = $exe.FullName + ",0"
		$lnk.Description = "Path of Building (PoE2) with the pob-mcp bridge for Claude"
		$lnk.Save()
		Write-Host "Shortcut: $($lnk.FullName)"
	}
}

# 4. Host
if (-not $NoHost) {
	$venv = Join-Path $root "host\.venv"
	# Native tools write notices to stderr; judge them by exit code, not by stderr output
	$ErrorActionPreference = "Continue"
	if (-not (Test-Path (Join-Path $venv "Scripts\python.exe"))) {
		python -m venv $venv
		if ($LASTEXITCODE -ne 0) { throw "creating the venv failed" }
	}
	& (Join-Path $venv "Scripts\python.exe") -m pip install -q --disable-pip-version-check -e (Join-Path $root "host") 2>&1 | Write-Host
	if ($LASTEXITCODE -ne 0) { throw "pip install failed" }
	$ErrorActionPreference = "Stop"
	$hostExe = Join-Path $venv "Scripts\pob-mcp.exe"
	Write-Host ""
	Write-Host "Register with Claude Code:"
	Write-Host "  claude mcp add --scope user pob -- `"$hostExe`""
}
