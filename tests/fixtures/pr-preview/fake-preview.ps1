# Stands in for Show-PrPreview.ps1: same parameters, echoes what it was given into the
# page so the test can see exactly how the sidecar invoked it.
param([string]$Repo, [string]$Branch, [string]$Base, [string]$OutFile, [switch]$NoOpen)
if ($Branch -eq 'missing') { Write-Host "[FAIL] No branch matching 'missing'."; exit 1 }
Set-Content -Path $OutFile -Value "<html>$Repo|$Branch|$Base|NoOpen=$NoOpen</html>"
