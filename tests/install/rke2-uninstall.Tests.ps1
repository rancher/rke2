# pwsh -NoProfile -File tests/install/rke2-uninstall.Tests.ps1
# Import only the functions under test. Never source the elevated entry point.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$file = Join-Path $PSScriptRoot '../../bundle/bin/rke2-uninstall.ps1'
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors -join "`n") }
$names = @('Invoke-Cleanup', 'Invoke-CleanServices', 'Stop-Processes', 'Remove-Directory',
           'Remove-Data', 'Remove-TempData', 'Invoke-Rke2Uninstall')
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $names) {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}

$Confirm = $false
$RKE2_DATA_DIR = "c:/var/lib/rancher/rke2"
$calls = New-Object 'System.Collections.Generic.List[string]'
$warnings = New-Object 'System.Collections.Generic.List[string]'
function Write-LogInfo { $calls.Add($args[0]) }
function Write-LogWarn { $warnings.Add($args[0]) }
function Get-CustomDirectories {
    if ($inject) { @('D:/', 'D:/data/..', 'D:/custom[1]') }
}
function Remove-FirewallRules {}
function Remove-Containerd {}
function Reset-Environment {}
function Reset-MachineEnvironment {}
function Reset-HNS { $calls.Add('HNS') }
function Get-Service($Name) {
    if ($Name -eq 'wins') { return [pscustomobject]@{Status='Stopped'} }
    if ($inject) { return [pscustomobject]@{Status='Running'} }
}
function Stop-Service($Name, [switch]$Force, [switch]$Confirm) {
    $calls.Add("stop $Name")
    throw 'access denied'
}
function Remove-Service($Name) { $calls.Add("delete $Name") }
function sc.exe($operation, $Name) {
    $calls.Add("$operation $Name")
    $script:LASTEXITCODE = 0
}
function Get-Process($Name) {
    if ($inject -and $Name -eq 'kubelet') { [pscustomobject]@{Id=42} }
}
function Stop-Process($InputObject, [switch]$Force, [switch]$Confirm) {
    throw 'process denied'
}
function Test-Path($LiteralPath) { $true }
function Get-ChildItem($LiteralPath, [switch]$Recurse, $Attributes) {}
function Remove-Item {
    [CmdletBinding()]
    param($LiteralPath, [switch]$Recurse, [switch]$Force)
    $calls.Add("remove $LiteralPath")
    if ($inject -and $LiteralPath -eq 'c:/usr') {
        Write-Error -Message 'locked' -TargetObject 'c:/usr/busy.exe'
    }
    if ($inject -and $LiteralPath -eq 'c:/etc') { throw 'directory locked' }
}

foreach ($inject in @($true, $false)) {
    $calls.Clear()
    $warnings.Clear()
    Invoke-Rke2Uninstall
    foreach ($expected in @('delete wins', 'remove c:/var', 'remove C:\Users\Administrator\AppData\Local\Temp\rke2-install', 'HNS')) {
        if ($expected -notin $calls) { throw "Missing $expected in $calls" }
    }
    if ('stop wins' -in $calls -or 'delete rke2' -in $calls) { throw "Unexpected service action in $calls" }
    if ($inject) {
        if ('stop rke2' -notin $calls -or 'Finished!' -in $calls) { throw "Unexpected calls $calls" }
        if ('remove D:/' -in $calls -or 'remove D:/data/..' -in $calls -or 'remove D:/custom[1]' -notin $calls) {
            throw "Unexpected custom directory cleanup: $calls"
        }
        $expected = @(
            'Finished with cleanup failures. Check these items manually:'
            'Stop process kubelet (PID 42) - process denied'
            'Clean service rke2 - access denied'
            'Skipped unsafe custom path D:/'
            'Skipped unsafe custom path D:/data/..'
            'Remove c:/usr [c:/usr/busy.exe] - locked'
            'Remove c:/etc - directory locked'
        )
        if (($warnings -join "`n") -ne ($expected -join "`n")) { throw "Unexpected summary: $warnings" }
    } elseif ($warnings.Count -or 'stop rke2' -in $calls -or 'Finished!' -notin $calls) {
        throw "Missing services and processes should be harmless: $warnings $calls"
    }
}
Write-Output 'Windows uninstall mock tests passed'
