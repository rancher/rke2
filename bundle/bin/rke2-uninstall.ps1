#Requires -RunAsAdministrator
<# 
.SYNOPSIS 
    Uninstalls the RKE2 Windows service and cleans the RKE2 Windows Agent (Worker) Node. Backup your data. Use at your own risk.
.DESCRIPTION 
    Run the script to uninstall the RKE2 Windows service and cleans the RKE2 Windows Agent (Worker) node of all RKE2 related data.
.NOTES
    This script needs to be run with Elevated permissions to allow for the complete collection of information.
    Backup your data.
    Use at your own risk.
.EXAMPLE 
    rke2-uninstall.ps1
    Uninstalls the RKE2 Windows service and cleans the RKE2 Windows Agent (Worker) Node
    rke2-uninstall.ps1 -Confirm $false
    Uninstalls the RKE2 Windows service and cleans the RKE2 Windows Agent (Worker) Node without asking for confirmations
#>

Param(
    [Parameter(Mandatory=$False)]
    [bool]$Confirm = $True
)

$ErrorActionPreference = 'Continue'
$WarningPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$RKE2_DATA_DIR = if ($env:RKE2_DATA_DIR) { $env:RKE2_DATA_DIR } else { "c:/var/lib/rancher/rke2" };
Set-StrictMode -Version Latest

function Test-Command($cmdname) {
    return [bool](Get-Command -Name $cmdname -ErrorAction SilentlyContinue)
}

function Write-LogInfo {
    Write-Host -NoNewline -ForegroundColor Blue "INFO: "
    Write-Host -ForegroundColor Gray ("{0,-44}" -f ($args -join " "))
}
function Write-LogWarn {
    Write-Host -NoNewline -ForegroundColor DarkYellow "WARN: "
    Write-Host -ForegroundColor Gray ("{0,-44}" -f ($args -join " "))
}
function Write-LogError {
    Write-Host -NoNewline -ForegroundColor DarkRed "ERROR: "
    Write-Host -ForegroundColor Gray ("{0,-44}" -f ($args -join " "))
}
function Write-LogFatal {
    Write-Host -NoNewline -ForegroundColor DarkRed "FATA: "
    Write-Host -ForegroundColor Gray ("{0,-44}" -f ($args -join " "))
    exit 255
}

# Items that could not be cleaned up, reported in the summary at the end of the run
$script:Failures = New-Object System.Collections.Generic.List[object]

function Add-Failure {
    param(
        [Parameter(Mandatory = $true)] [string] $Category,
        [Parameter(Mandatory = $true)] [string] $Item,
        [Parameter(Mandatory = $true)] [string] $Reason
    )
    $script:Failures.Add([pscustomobject]@{ Category = $Category; Item = $Item; Reason = $Reason })
}

# Runs a cleanup step so that a terminating error in it is recorded and does not stop the remaining steps
function Invoke-Step {
    param(
        [Parameter(Mandatory = $true)] [string] $Category,
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [scriptblock] $ScriptBlock
    )
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Stop'
    try {
        & $ScriptBlock
    }
    catch {
        $reason = "$($_.Exception.Message)".Trim()
        Write-LogWarn "$Name failed: $reason"
        Add-Failure -Category $Category -Item $Name -Reason $reason
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
}

function Write-FailureSummary {
    Write-Host ""
    Write-Host "==================== Uninstall summary ===================="
    if ($script:Failures.Count -eq 0) {
        Write-LogInfo "All cleanup steps completed without errors"
        return
    }
    Write-LogWarn "$($script:Failures.Count) item(s) could not be cleaned up and need manual follow-up:"
    $categoryTitles = [ordered]@{
        containerd  = "Containerd resources"
        process     = "Processes"
        service     = "Services"
        file        = "Files and directories"
        firewall    = "Firewall rules"
        environment = "Environment variables"
        hns         = "HNS resources"
    }
    $categories = @($categoryTitles.Keys) + @($script:Failures | ForEach-Object { $_.Category } | Where-Object { -not $categoryTitles.Contains($_) } | Select-Object -Unique)
    foreach ($category in $categories) {
        $items = @($script:Failures | Where-Object { $_.Category -eq $category })
        if ($items.Count -eq 0) {
            continue
        }
        $title = if ($categoryTitles.Contains($category)) { $categoryTitles[$category] } else { $category }
        Write-Host ""
        Write-Host "$title ($($items.Count)):"
        foreach ($failure in $items) {
            Write-Host "  - $($failure.Item): $($failure.Reason)"
        }
    }
    Write-Host ""
    Write-LogWarn "Resolve the items above manually (for example stop the processes locking files, or reboot the node) and re-run this script. It is safe to run repeatedly."
}

function Get-VmComputeNativeMethods() {
    $ret = 'VmCompute.PrivatePInvoke.NativeMethods' -as [type]
    if (-not $ret) {
        $signature = @'
[DllImport("vmcompute.dll")]
public static extern void HNSCall([MarshalAs(UnmanagedType.LPWStr)] string method, [MarshalAs(UnmanagedType.LPWStr)] string path, [MarshalAs(UnmanagedType.LPWStr)] string request, [MarshalAs(UnmanagedType.LPWStr)] out string response);
'@
        $ret = Add-Type -MemberDefinition $signature -Namespace VmCompute.PrivatePInvoke -Name "NativeMethods" -PassThru
    }
    return $ret
}

function Invoke-HNSRequest {
    param
    (
        [ValidateSet('GET', 'DELETE')]
        [parameter(Mandatory = $true)] [string] $Method,
        [ValidateSet('networks', 'endpoints', 'activities', 'policylists', 'endpointstats', 'plugins')]
        [parameter(Mandatory = $true)] [string] $Type,
        [parameter(Mandatory = $false)] [string] $Action,
        [parameter(Mandatory = $false)] [string] $Data = "",
        [parameter(Mandatory = $false)] [Guid] $Id = [Guid]::Empty
    )

    $hnsPath = "/$Type"
    if ($id -ne [Guid]::Empty) {
        $hnsPath += "/$id"
    }
    if ($Action) {
        $hnsPath += "/$Action"
    }

    $response = ""
    $hnsApi = Get-VmComputeNativeMethods
    $hnsApi::HNSCall($Method, $hnsPath, "$Data", [ref]$response)

    $output = @()
    if ($response) {
        try {
            $parsed = ($response | ConvertFrom-Json)
        }
        catch {
            throw "Could not parse the HNS response for $Method ${hnsPath}: $($_.Exception.Message)"
        }
        if ($parsed.PSObject.Properties['Error'] -and $parsed.Error) {
            throw "HNS $Method $hnsPath failed: $($parsed.Error)"
        }
        if ($parsed.PSObject.Properties['Output']) {
            $output = $parsed.Output
        }
    }

    return $output;
}

# cleanup
Write-Host "Beginning the uninstall process"

function Stop-ProcessBestEffort () {
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [int] $TimeoutSeconds = 60
    )
    if (-Not(Get-Process -Name $Name -ErrorAction SilentlyContinue)) {
        Write-LogInfo "$Name process is not running, skipping"
        return
    }
    Write-LogInfo "$Name process found, stopping now"
    try {
        if ($Confirm -eq $false) {
            Stop-Process -Name $Name -Force -Confirm:$false -ErrorAction Stop
        } else {
            Stop-Process -Name $Name -ErrorAction Stop
        }
    }
    catch {
        # The process may have exited on its own in the meantime
        Write-LogWarn "Could not stop $Name process gracefully: $($_.Exception.Message)"
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Process -Name $Name -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
        Write-LogInfo "Waiting for $Name process to stop"
        Start-Sleep -Seconds 2
    }
    if (Get-Process -Name $Name -ErrorAction SilentlyContinue) {
        Write-LogWarn "$Name process did not stop within $TimeoutSeconds seconds, terminating it forcefully"
        & taskkill.exe /F /T /IM "$Name.exe" | Out-Null
        Start-Sleep -Seconds 2
    }
    if (Get-Process -Name $Name -ErrorAction SilentlyContinue) {
        Add-Failure -Category "process" -Item $Name -Reason "process is still running and could not be terminated"
    }
}

function Stop-Processes () {
    $ProcessNames = @('rke2', 'kube-proxy', 'kubelet', 'containerd', 'wins', 'calico-node', 'flanneld')
    foreach ($ProcessName in $ProcessNames) {
        Invoke-Step -Category "process" -Name "Stop $ProcessName process" -ScriptBlock { Stop-ProcessBestEffort -Name $ProcessName }
    }
}

# clean up firewall rules
function Remove-FirewallRules () {
    Get-NetFirewallRule -PolicyStore ActiveStore -Name "rke2*" -ErrorAction Ignore | ForEach-Object {
        Write-LogInfo "Cleaning up firewall rule $($_.Name) ..."
        $_ | Remove-NetFirewallRule -ErrorAction Ignore | Out-Null
    }
}

function Remove-ServiceBestEffort () {
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [int] $TimeoutSeconds = 60
    )
    Write-LogInfo "Checking if $Name service exists"
    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-Not $service) {
        Write-LogInfo "$Name service does not exist, skipping"
        return
    }

    if ($service.Status -ne 'Stopped') {
        Write-LogInfo "$Name service found, stopping now"
        try {
            if ($Confirm -eq $false) {
                Start-Sleep -Seconds 1
                Stop-Service -Name $Name -Force -Confirm:$false -ErrorAction Stop
            } else {
                Stop-Service -Name $Name -ErrorAction Stop
            }
        }
        catch {
            Write-LogWarn "Could not stop $Name service gracefully: $($_.Exception.Message)"
        }

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Service -Name $Name -ErrorAction SilentlyContinue) -and (Get-Service -Name $Name).Status -ne 'Stopped' -and (Get-Date) -lt $deadline) {
            Write-LogInfo "Waiting for $Name service to stop"
            Start-Sleep -Seconds 2
        }

        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($service -and $service.Status -ne 'Stopped') {
            Write-LogWarn "$Name service did not stop within $TimeoutSeconds seconds, terminating its process"
            $serviceProcessId = (Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue).ProcessId
            if ($serviceProcessId) {
                Stop-Process -Id $serviceProcessId -Force -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 2
            }
            $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
            if ($service -and $service.Status -ne 'Stopped') {
                Add-Failure -Category "service" -Item $Name -Reason "service is still $($service.Status) and could not be stopped"
            }
        }
    }
    else {
        Write-LogInfo "$Name service is already stopped"
    }

    if (-Not(Get-Service -Name $Name -ErrorAction SilentlyContinue)) {
        return
    }
    Write-LogInfo "Removing the $Name service ..."
    try {
        if (($PSVersionTable.PSVersion.Major) -ge 6) {
            Remove-Service -Name $Name -ErrorAction Stop
        }
        else {
            sc.exe delete $Name | Out-Null
            # 1060: service does not exist, 1072: service is already marked for deletion
            if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 1060 -and $LASTEXITCODE -ne 1072) {
                throw "sc.exe delete exited with code $LASTEXITCODE"
            }
        }
    }
    catch {
        Add-Failure -Category "service" -Item $Name -Reason "could not remove service: $($_.Exception.Message)"
    }
}

function Invoke-CleanServices () {
    $ServiceNames = @('rke2', 'wins')
    # clean up wins and rke2 service
    foreach ($ServiceName in $ServiceNames) {
        Invoke-Step -Category "service" -Name "Remove $ServiceName service" -ScriptBlock { Remove-ServiceBestEffort -Name $ServiceName }
    }
}

function Invoke-HnsDiagDelete () {
    param(
        [Parameter(Mandatory = $true)] [string] $Type,
        [Parameter(Mandatory = $true)] [string] $Id
    )
    & hnsdiag delete $Type $Id
    if ($LASTEXITCODE -ne 0) {
        throw "hnsdiag delete $Type $Id exited with code $LASTEXITCODE"
    }
}

# Every HNS resource is removed in its own step so that one failure does not prevent the rest from being cleaned
function Reset-HNS () {
    $hasHnsCommands = [bool](Get-Command Get-HnsNetwork -ErrorAction SilentlyContinue)
    $hasHnsdiag = [bool](Get-Command hnsdiag -ErrorAction SilentlyContinue)
    if (-Not $hasHnsCommands) {
        Write-LogWarn "HNS PowerShell commands are not available, skipping HNS networks, endpoints and namespaces"
    }
    if (-Not $hasHnsdiag) {
        Write-LogWarn "hnsdiag was not found in PATH, skipping HNS networks, endpoints and namespaces"
    }

    if ($hasHnsCommands -and $hasHnsdiag) {
        $networks = @(Invoke-Step -Category "hns" -Name "List HNS networks" -ScriptBlock {
            Get-HnsNetwork | Where-Object { $_.Name -eq 'Calico' -or $_.Name -eq 'vxlan0' -or $_.Name -eq 'nat' -or $_.Name -eq 'External' -or $_.Name -eq 'flannel.4096' } | Select-Object Name, ID
        })
        foreach ($network in $networks) {
            Invoke-Step -Category "hns" -Name "Remove HnsNetwork $($network.Name)" -ScriptBlock {
                Write-LogInfo "Cleaning up HnsNetwork $($network.Name) ..."
                Invoke-HnsDiagDelete -Type "networks" -Id $network.ID
            }
        }
    }

    $policyLists = @(Invoke-Step -Category "hns" -Name "List HNS policy lists" -ScriptBlock {
        Invoke-HNSRequest -Method "GET" -Type "policylists" | Where-Object { -not [string]::IsNullOrEmpty($_.Id) }
    })
    foreach ($policyList in $policyLists) {
        Invoke-Step -Category "hns" -Name "Remove HNSPolicyList $($policyList.ID)" -ScriptBlock {
            Write-LogInfo "Cleaning up HNSPolicyList $($policyList.ID) ..."
            Invoke-HNSRequest -Method "DELETE" -Type "policylists" -Id ($policyList.ID)
        }
    }

    if ($hasHnsCommands -and $hasHnsdiag) {
        $endpoints = @(Invoke-Step -Category "hns" -Name "List HNS endpoints" -ScriptBlock {
            Get-HnsEndpoint | Select-Object Name, ID
        })
        foreach ($endpoint in $endpoints) {
            Invoke-Step -Category "hns" -Name "Remove HnsEndpoint $($endpoint.Name)" -ScriptBlock {
                Write-LogInfo "Cleaning up HnsEndpoint $($endpoint.Name) ..."
                Invoke-HnsDiagDelete -Type "endpoints" -Id $endpoint.ID
            }
        }

        $hnsNamespaces = @(Invoke-Step -Category "hns" -Name "List HNS namespaces" -ScriptBlock {
            Get-HnsNamespace | Select-Object ID
        })
        foreach ($hnsNamespace in $hnsNamespaces) {
            Invoke-Step -Category "hns" -Name "Remove HnsNamespace $($hnsNamespace.ID)" -ScriptBlock {
                Write-LogInfo "Cleaning up HnsNamespace $($hnsNamespace.ID) ..."
                Invoke-HnsDiagDelete -Type "namespace" -Id $hnsNamespace.ID
            }
        }
    }
}

# Returns the normalized absolute path, or $null if the path is empty or unsafe to remove recursively
function Resolve-CleanupPath () {
    param(
        [AllowEmptyString()] [AllowNull()] [string] $Path
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $null
    }
    $normalized = ($Path.Trim() -replace '/', '\')
    if ($normalized -notmatch '^[A-Za-z]:\\') {
        Write-LogWarn "Skipping $Path, it is not an absolute path"
        Add-Failure -Category "file" -Item $Path -Reason "skipped, not an absolute path"
        return $null
    }
    $normalized = $normalized.TrimEnd('\')
    if ($normalized -match '^[A-Za-z]:$') {
        Write-LogWarn "Skipping $Path, refusing to remove a drive root"
        Add-Failure -Category "file" -Item $Path -Reason "skipped, refusing to remove a drive root"
        return $null
    }
    if (($normalized -split '\\') -contains '..' -or ($normalized -split '\\') -contains '.') {
        Write-LogWarn "Skipping $Path, it contains relative path components"
        Add-Failure -Category "file" -Item $Path -Reason "skipped, contains relative path components"
        return $null
    }
    $protectedPaths = @(
        [Environment]::GetEnvironmentVariable('SystemRoot'),
        [Environment]::GetEnvironmentVariable('ProgramFiles'),
        [Environment]::GetEnvironmentVariable('ProgramFiles(x86)'),
        [Environment]::GetEnvironmentVariable('ProgramData'),
        (Join-Path -Path ([Environment]::GetEnvironmentVariable('SystemDrive')) -ChildPath 'Users')
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ($_ -replace '/', '\').TrimEnd('\') }
    if ($protectedPaths -contains $normalized) {
        Write-LogWarn "Skipping $Path, refusing to remove a protected system directory"
        Add-Failure -Category "file" -Item $Path -Reason "skipped, refusing to remove a protected system directory"
        return $null
    }
    return $normalized
}

# Removes a directory tree on a best-effort basis. Locked items are retried and then reported individually.
function Remove-PathBestEffort () {
    param(
        [Parameter(Mandatory = $true)] [string] $Path,
        [int] $Retries = 2,
        [int] $MaxReportedItems = 25
    )
    Write-LogInfo "Cleaning $Path..."
    if (-Not(Test-Path -LiteralPath $Path)) {
        Write-LogInfo "$Path does not exist, moving on"
        return
    }

    # Reparse points (symlinks, junctions) are deleted first so that the recursive removal never follows them
    $root = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($root -and ($root.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        try { $root.Delete() } catch { Write-LogWarn "Could not remove link ${Path}: $($_.Exception.Message)" }
    }
    else {
        $reparsePoints = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue)
        foreach ($reparsePoint in $reparsePoints) {
            try { $reparsePoint.Delete() } catch { Write-LogWarn "Could not remove link $($reparsePoint.FullName): $($_.Exception.Message)" }
        }
    }

    $removalErrors = $null
    for ($attempt = 0; $attempt -le $Retries; $attempt++) {
        if (-Not(Test-Path -LiteralPath $Path)) {
            return
        }
        if ($attempt -gt 0) {
            Write-LogInfo "Some items under $Path could not be removed, retrying in 3s ($attempt/$Retries)..."
            Start-Sleep -Seconds 3
        }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable removalErrors
    }
    if (-Not(Test-Path -LiteralPath $Path)) {
        return
    }

    $reasons = @{}
    foreach ($removalError in @($removalErrors)) {
        if ($removalError -and $removalError.TargetObject) {
            $reasons["$($removalError.TargetObject)"] = $removalError.Exception.Message
        }
    }
    # Directories are only reported when nothing inside them is left, otherwise their own failure is just a consequence
    $remaining = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue)
    if ($remaining.Count -eq 0) {
        $remaining = @(Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue)
    }
    foreach ($item in ($remaining | Select-Object -First $MaxReportedItems)) {
        $reason = if ($reasons.ContainsKey($item.FullName)) { $reasons[$item.FullName] } else { "could not be removed, it may be locked by another process" }
        Write-LogWarn "Could not remove $($item.FullName): $reason"
        Add-Failure -Category "file" -Item $item.FullName -Reason $reason
    }
    if ($remaining.Count -gt $MaxReportedItems) {
        $more = $remaining.Count - $MaxReportedItems
        Add-Failure -Category "file" -Item $Path -Reason "and $more more item(s) could not be removed"
    }
}

# clean up data
function Remove-Data () {
    $cleanDirs = @("c:/usr", "c:/etc", "c:/run", "c:/var")
    # Custom locations configured through the environment can live outside of the default directories
    $customDirs = @($env:CATTLE_AGENT_BIN_PREFIX, $env:CATTLE_AGENT_VAR_DIR, $env:CATTLE_AGENT_CONFIG_DIR, $RKE2_DATA_DIR)
    $seen = @{}
    foreach ($dir in ($cleanDirs + $customDirs)) {
        $resolved = Resolve-CleanupPath -Path $dir
        if (-Not $resolved -or $seen.ContainsKey($resolved.ToLowerInvariant())) {
            continue
        }
        $seen[$resolved.ToLowerInvariant()] = $true
        Invoke-Step -Category "file" -Name "Remove $resolved" -ScriptBlock { Remove-PathBestEffort -Path $resolved }
    }
}

function Remove-TempData () {
    Write-LogInfo "Cleaning Temp Install Directory..."
    $tempRoots = @($env:TMP, $env:TEMP, "C:\Users\Administrator\AppData\Local\Temp") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $seen = @{}
    foreach ($tempRoot in $tempRoots) {
        $tempInstallDir = Join-Path -Path $tempRoot -ChildPath "rke2-install"
        if ($seen.ContainsKey($tempInstallDir.ToLowerInvariant())) {
            continue
        }
        $seen[$tempInstallDir.ToLowerInvariant()] = $true
        Invoke-Step -Category "file" -Name "Remove $tempInstallDir" -ScriptBlock { Remove-PathBestEffort -Path $tempInstallDir }
    }
}


function Clear-EnvironmentVariable () {
    param(
        [Parameter(Mandatory = $true)] [string] $Name,
        [Parameter(Mandatory = $true)] [ValidateSet('Process', 'User', 'Machine')] [string] $Scope
    )
    try {
        if ([Environment]::GetEnvironmentVariable($Name, $Scope)) {
            Write-LogInfo "Cleaning $Name ($Scope)"
            [Environment]::SetEnvironmentVariable($Name, $null, $Scope)
        }
    }
    catch {
        Write-LogWarn "Could not clean $Name ($Scope): $($_.Exception.Message)"
        Add-Failure -Category "environment" -Item "$Name ($Scope)" -Reason $_.Exception.Message
    }
}

function Reset-Environment () {
    $customVars = @('CATTLE_AGENT_BINARY_URL', 'CATTLE_AGENT_CONFIG_DIR', 'CATTLE_AGENT_BIN_PREFIX', 'CATTLE_AGENT_LOGLEVEL', 'CATTLE_AGENT_VAR_DIR', 'CATTLE_CA_CHECKSUM', 'CATTLE_ID', 'CATTLE_LABELS', 'CATTLE_PRESERVE_WORKDIR', 'CATTLE_REMOTE_ENABLED', 'CATTLE_RKE2_VERSION', 'CATTLE_ROLE_CONTROLPLANE', 'CATTLE_ROLE_ETCD', 'CATTLE_ROLE_WORKER', 'CATTLE_SERVER', 'CATTLE_SERVER_CHECKSUM', 'CATTLE_TOKEN', 'RANCHER_CERT', 'RKE2_RESOLV_CONF', 'RKE2_PATH' )
    Write-LogInfo "Cleaning RKE2 Environment Variables"
    foreach ($v in $customVars) {
        foreach ($scope in @('Process', 'User', 'Machine')) {
            Clear-EnvironmentVariable -Name $v -Scope $scope
        }
    }
}

$script:ContainerdAddress = "\\.\\pipe\\containerd-containerd"

function Invoke-Ctr {
    param (
        [Parameter(Mandatory = $true)] [string[]] $CtrArgs
    )
    $output = & ctr -a $script:ContainerdAddress @CtrArgs
    if ($LASTEXITCODE -ne 0) {
        throw "ctr $($CtrArgs -join ' ') exited with code $LASTEXITCODE"
    }
    # Emit nothing rather than $null so callers can safely wrap the result in @()
    $output | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
}

function Remove-Containerd () {
    if (-Not(Get-Command ctr -ErrorAction SilentlyContinue)) {
        Write-LogWarn "ctr was not found in PATH, skipping containerd cleanup"
        return
    }

    if (Get-Command crictl -ErrorAction SilentlyContinue) {
        & crictl config --set runtime-endpoint="npipe:$script:ContainerdAddress"
        if ($LASTEXITCODE -ne 0) {
            Write-LogWarn "Could not configure crictl runtime endpoint (exit code $LASTEXITCODE)"
        }
    }

    try {
        Invoke-Ctr -CtrArgs @("version") | Out-Null
    }
    catch {
        Write-LogWarn "containerd is not reachable at $script:ContainerdAddress, skipping containerd cleanup"
        return
    }

    # We create a lockfile to prevent rke2 service from starting kubelet again
    Invoke-Step -Category "file" -Name "Create uninstall lock file" -ScriptBlock { Create-Lockfile }
    Invoke-Step -Category "process" -Name "Stop kubelet process" -ScriptBlock { Stop-ProcessBestEffort -Name "kubelet" }

    $namespaces = @()
    try {
        $namespaces = @(Find-Namespaces)
    }
    catch {
        Write-LogWarn "Could not list containerd namespaces: $($_.Exception.Message)"
    }
    if ($namespaces.Count -eq 0) {
        $namespaces = @('default', 'cattle-system', 'kube-system', 'fleet-default', 'calico-system')
        Write-LogInfo "Could not find containerd namespaces, will use default list instead:`r`n$namespaces"
    }
    foreach ($ns in $namespaces) {
        $tasks = @(Invoke-Step -Category "containerd" -Name "List tasks in namespace $ns" -ScriptBlock { Find-Tasks $ns })
        foreach ($task in $tasks) {
            Invoke-Step -Category "containerd" -Name "Remove task $task in namespace $ns" -ScriptBlock { Remove-Task $ns $task }
        }
        $containers = @(Invoke-Step -Category "containerd" -Name "List containers in namespace $ns" -ScriptBlock { Find-ContainersInNamespace $ns })
        foreach ($container in $containers) {
            Invoke-Step -Category "containerd" -Name "Remove container $container in namespace $ns" -ScriptBlock { Remove-Container $ns $container }
        }
        $images = @(Invoke-Step -Category "containerd" -Name "List images in namespace $ns" -ScriptBlock { Find-Images $ns })
        foreach ($image in $images) {
            Invoke-Step -Category "containerd" -Name "Remove image $image in namespace $ns" -ScriptBlock { Remove-Image $ns $image }
        }
    }

    # Resources in the namespace take a while to disappear. Snapshots are always the last to go.
    # For 180s, snapshots are checked and namespace won't be removed until snapshots are gone.
    # If timeout is reached, we will try removing snapshots directly. If that does not work, we stop trying and user is warned
    $endTime = (Get-Date).AddSeconds(180)
    Write-Output "Tasks, containers, images and snapshots are being deleted. This may take a while (timeout 180s)"
    while ($true) {
        try {
            $namespaces = @(Find-Namespaces)
        }
        catch {
            Add-Failure -Category "containerd" -Item "namespaces" -Reason "could not verify remaining namespaces: $($_.Exception.Message)"
            break
        }
        if ($namespaces.Count -eq 0) {
            Write-Output "All containerd resources have been deleted"
            break
        }

        if ((Get-Date) -ge $endTime) {
            Write-Output "Time out waiting for containerd resources to be removed. Trying to remove snapshots directly"
            foreach ($ns in $namespaces) {
                $snapshots = @(Invoke-Step -Category "containerd" -Name "List snapshots in namespace $ns" -ScriptBlock { Find-Snapshots $ns })
                foreach ($snapshot in $snapshots) {
                    Invoke-Step -Category "containerd" -Name "Remove snapshot $snapshot in namespace $ns" -ScriptBlock { Remove-Snapshot $ns $snapshot }
                }
            }
            # We wait for 20 seconds, try to remove the namespaces again and check one last time
            Start-Sleep -Seconds 20
            foreach ($ns in $namespaces) {
                try { Remove-Namespace $ns } catch { Write-LogWarn "Could not remove containerd namespace ${ns}: $($_.Exception.Message)" }
            }
            try {
                foreach ($ns in @(Find-Namespaces)) {
                    Add-Failure -Category "containerd" -Item "namespace $ns" -Reason "resources could not be removed. Files under $RKE2_DATA_DIR may not be removable"
                }
            }
            catch {
                Add-Failure -Category "containerd" -Item "namespaces" -Reason "could not verify remaining namespaces: $($_.Exception.Message)"
            }
            break
        }

        $snapshotsPending = $false
        foreach ($ns in $namespaces) {
            $snapshots = @()
            try { $snapshots = @(Find-Snapshots $ns) } catch { Write-LogWarn "Could not list snapshots in namespace ${ns}: $($_.Exception.Message)" }
            if ($snapshots.Count -gt 0) {
                $snapshotsPending = $true
            } else {
                try { Remove-Namespace $ns } catch { Write-LogInfo "Could not remove containerd namespace $ns yet, will retry: $($_.Exception.Message)" }
            }
        }
        if ($snapshotsPending) {
            Write-Output "Snapshots still present. Retrying namespace deletion in 10s..."
            Start-Sleep -Seconds 10
        } else {
            Start-Sleep -Seconds 2
        }
    }
}

function Find-Namespaces () {
    Invoke-Ctr -CtrArgs @("namespace", "list", "-q")
}

function Find-ContainersInNamespace() {
    $namespace = $args[0]
    Invoke-Ctr -CtrArgs @("-n", $namespace, "container", "list", "-q")
}

function Find-Tasks() {
    $namespace = $args[0]
    Invoke-Ctr -CtrArgs @("-n", $namespace, "task", "list", "-q")
}

function Find-Images() {
    $namespace = $args[0]
    Invoke-Ctr -CtrArgs @("-n", $namespace, "image", "list", "-q")
}

# The snapshots list does not have option "-q" to list only the keys
function Find-Snapshots() {
    $namespace = $args[0]
    # We skip the first line which is the header KEY
    Invoke-Ctr -CtrArgs @("-n", $namespace, "snapshot", "list") | Select-Object -Skip 1 | ForEach-Object {
        ($_ -split '\s+')[0]
    }
}

function Remove-Image() {
    $namespace = $args[0]
    $image = $args[1]
    Invoke-Ctr -CtrArgs @("-n", $namespace, "image", "rm", $image)
}

function Remove-Task() {
    $namespace = $args[0]
    $task = $args[1]
    Invoke-Ctr -CtrArgs @("-n", $namespace, "task", "delete", "--force", $task)
}

function Remove-Container() {
    $namespace = $args[0]
    $container = $args[1]
    Invoke-Ctr -CtrArgs @("-n", $namespace, "container", "delete", $container)
}

function Remove-Namespace() {
    $namespace = $args[0]
    Invoke-Ctr -CtrArgs @("namespace", "remove", $namespace)
}

function Remove-Snapshot() {
    $namespace = $args[0]
    $snapshot = $args[1]
    Invoke-Ctr -CtrArgs @("-n", $namespace, "snapshot", "delete", $snapshot)
}

function Create-Lockfile() {
    # We fetch ctr.exe path and place the lock there
    $command = Get-Command ctr -ErrorAction SilentlyContinue
    if ($command) {
        $executablePath = $command.Source
        $dataBinDirDirectory = Split-Path -Parent $executablePath
        $lockFilePath = Join-Path -Path $dataBinDirDirectory -ChildPath "rke2-uninstall.lock"
        # -Force so that a lock file left by a previous run does not fail the step
        New-Item -ItemType File -Path $lockFilePath -Force -Confirm:$false | Out-Null
    } else {
    # ctr should exist at this point but just in case we add this log
        Write-Host "ctr.exe not found, container cleanup and RKE2 uninstallation is unlikely to succeed."
    }
}

function Invoke-Rke2Uninstall () {
    $env:PATH += ";$env:CATTLE_AGENT_BIN_PREFIX/bin/;$RKE2_DATA_DIR/bin"
    Invoke-Step -Category "firewall" -Name "Remove firewall rules" -ScriptBlock { Remove-FirewallRules }
    Invoke-Step -Category "containerd" -Name "Clean containerd resources" -ScriptBlock { Remove-Containerd }
    Invoke-Step -Category "process" -Name "Stop RKE2 processes" -ScriptBlock { Stop-Processes }
    Invoke-Step -Category "service" -Name "Remove RKE2 services" -ScriptBlock { Invoke-CleanServices }
    Invoke-Step -Category "file" -Name "Remove RKE2 data directories" -ScriptBlock { Remove-Data }
    Invoke-Step -Category "file" -Name "Remove temp install directory" -ScriptBlock { Remove-TempData }
    Invoke-Step -Category "environment" -Name "Reset environment variables" -ScriptBlock { Reset-Environment }
    Write-LogInfo "HNS will be cleaned next, temporary network disruption may occur. HNS cleanup is the final step."
    Invoke-Step -Category "hns" -Name "Reset HNS" -ScriptBlock { Reset-HNS }
    Write-FailureSummary
    Write-LogInfo "Finished!"
}

Invoke-Rke2Uninstall
exit 0
