# End-to-end scenario against a running PoB with the bridge.
# Builds a saved "totems" build, then runs the two user stories: "path to Refocus" and the act-3 gear check.
$ErrorActionPreference = "Continue"
$here = $PSScriptRoot
$py = Join-Path $here "..\host\.venv\Scripts\python.exe"
$drive = Join-Path $here "drive.py"
function Invoke-Bridge($cmd, $json = "{}") {
	Write-Host "`n=== $cmd $json"
	$json | & $py $drive $cmd - 2>&1 | ForEach-Object { "$_" }
}
$planned = (Join-Path $here "fixtures\planned_gear.txt") -replace '\\', '/'
$current = (Join-Path $here "fixtures\act3_gear.txt") -replace '\\', '/'

Invoke-Bridge build_new '{"onUnsaved": "discard"}'
Invoke-Bridge build_set '{"class": "Warrior", "ascendancy": "Titan"}'
Invoke-Bridge skill_group_add '{"gems": [{"name": "Shockwave Totem", "level": 12}], "label": "Totems", "makeMain": true}'
Invoke-Bridge item_add ('{"text": "@' + $planned + '"}')
Invoke-Bridge build_save '{"saveAs": "Shockwave Totems Test"}'
Invoke-Bridge build_new '{}'
Invoke-Bridge build_list '{"query": "totem"}'
Invoke-Bridge build_open '{"name": "Shockwave Totems Test"}'
Invoke-Bridge tree_search '{"query": "Refocus"}'
Invoke-Bridge tree_path_to '{"node": "Refocus"}'
Invoke-Bridge gear_compare ('{"text": "@' + $current + '", "act": 3, "level": 33}')
Invoke-Bridge state
