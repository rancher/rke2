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

$ErrorActionPreference = 'Stop'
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

    if ($response) {
        $output = $response | ConvertFrom-Json
        if ($output.PSObject.Properties['Error'] -and $output.Error) {
            throw $output.Error
        }
        if ($output.PSObject.Properties['Output']) { return $output.Output }
    }
}

function Invoke-Cleanup($Item, [scriptblock]$Action) {
    try {
        & $Action
    } catch {
        $failures.Add("$Item - $($_.Exception.Message)")
    }
}

function Stop-Processes($ProcessNames = @('rke2', 'kube-proxy', 'kubelet', 'containerd', 'wins', 'calico-node', 'flanneld')) {
    foreach ($ProcessName in $ProcessNames) {
        Invoke-Cleanup "Stop process $ProcessName" {
            foreach ($process in (Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
                Invoke-Cleanup "Stop process $ProcessName (PID $($process.Id))" {
                    Write-LogInfo "Stopping $ProcessName"
                    if ($Confirm) {
                        Stop-Process -InputObject $process
                    } else {
                        Stop-Process -InputObject $process -Force -Confirm:$false
                    }
                    if (-not $process.WaitForExit(30000)) {
                        throw "Timed out waiting for exit"
                    }
                }
            }
        }
    }
}

function Remove-FirewallRules {
    Get-NetFirewallRule -PolicyStore ActiveStore -Name "rke2*" -ErrorAction Ignore | ForEach-Object {
        $rule = $_
        Invoke-Cleanup "Remove firewall rule $($rule.Name)" {
            $rule | Remove-NetFirewallRule | Out-Null
        }
    }
}

function Invoke-CleanServices {
    foreach ($ServiceName in @('rke2', 'wins')) {
        Invoke-Cleanup "Clean service $ServiceName" {
            $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
            if (-not $service) { return }

            if ($service.Status -ne 'Stopped') {
                Write-LogInfo "Stopping $ServiceName service"
                if ($service.Status -ne 'StopPending') {
                    if ($Confirm) {
                        Stop-Service -Name $ServiceName
                    } else {
                        Stop-Service -Name $ServiceName -Force -Confirm:$false
                    }
                }
                $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
            }
            Write-LogInfo "Removing $ServiceName service"
            if ($PSVersionTable.PSVersion.Major -ge 6) {
                Remove-Service -Name $ServiceName
            } else {
                sc.exe delete $ServiceName
                if ($LASTEXITCODE -ne 0) { throw "sc.exe delete exited with $LASTEXITCODE" }
            }
        }
    }
}

function Reset-HNS () {
    Invoke-Cleanup "HNS networks" {
        Get-HnsNetwork | Where-Object { $_.Name -eq 'Calico' -or $_.Name -eq 'vxlan0' -or $_.Name -eq 'nat' -or $_.Name -eq 'External' -or $_.Name -eq 'flannel.4096' } | Select-Object Name, ID | ForEach-Object {
            Write-LogInfo "Cleaning up HnsNetwork $($_.Name) ..."
            $id = $_.ID
            Invoke-Cleanup "Delete HNS networks $id" {
                hnsdiag delete networks $id
                if ($LASTEXITCODE -ne 0) { throw "hnsdiag exited with $LASTEXITCODE" }
            }
        }
    }
    Invoke-Cleanup "HNS policies" {
        Invoke-HNSRequest -Method "GET" -Type "policylists" | Where-Object { -not [string]::IsNullOrEmpty($_.Id) } | ForEach-Object {
            Write-LogInfo "Cleaning up HNSPolicyList $($_.ID) ..."
            $id = $_.ID
            Invoke-Cleanup "Delete HNS policy $id" {
                Invoke-HNSRequest -Method "DELETE" -Type "policylists" -Id $id
            }
        }
    }
    Invoke-Cleanup "HNS endpoints" {
        Get-HnsEndpoint  | Select-Object Name, ID | ForEach-Object {
            Write-LogInfo "Cleaning up HnsEndpoint $($_.Name) ..."
            $id = $_.ID
            Invoke-Cleanup "Delete HNS endpoints $id" {
                hnsdiag delete endpoints $id
                if ($LASTEXITCODE -ne 0) { throw "hnsdiag exited with $LASTEXITCODE" }
            }
        }
    }
    Invoke-Cleanup "HNS namespaces" {
        Get-HnsNamespace  | Select-Object ID | ForEach-Object {
            Write-LogInfo "Cleaning up HnsEndpoint $($_.ID) ..."
            $id = $_.ID
            Invoke-Cleanup "Delete HNS namespace $id" {
                hnsdiag delete namespace $id
                if ($LASTEXITCODE -ne 0) { throw "hnsdiag exited with $LASTEXITCODE" }
            }
        }
    }
}

# clean up data
function Get-CustomDirectories {
    @($env:CATTLE_AGENT_BIN_PREFIX, $env:CATTLE_AGENT_VAR_DIR, $env:CATTLE_AGENT_CONFIG_DIR)
}

function Remove-Data {
    $cleanDirs = @("c:/usr", "c:/etc", "c:/run", "c:/var")
    foreach ($path in (Get-CustomDirectories)) {
        if (-not $path) { continue }
        # Never truncate an absolute path to a drive or expand wildcards.
        if ($path.TrimEnd([char[]]' .\/') -match '^[a-z]:$' -or
            $path -notmatch '^[a-z]:[\\/][^\\/]' -or $path -match '(^|[\\/])\.{1,2}([\\/]|$)') {
            $failures.Add("Skipped unsafe custom path $path")
            continue
        }
        $cleanDirs += $path
    }
    foreach ($dir in $cleanDirs) {
        Invoke-Cleanup "Remove directory $dir" {
            if (-not (Test-Path -LiteralPath $dir)) { return }
            Write-LogInfo "Cleaning $dir..."
            Get-ChildItem -LiteralPath $dir -Recurse -Attributes ReparsePoint | ForEach-Object {
                $link = $_
                Invoke-Cleanup "Remove link $($link.FullName)" { $link.Delete() }
            }
            Remove-Directory $dir
        }
    }
}

function Remove-Directory($Directory) {
    # Collect non-terminating errors so locked siblings do not interrupt recursion.
    $errors = @()
    try {
        Remove-Item -LiteralPath $Directory -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable errors
    } catch {
        $target = if ($_.TargetObject -and $_.TargetObject -ne $_.Exception.Message) { " [$($_.TargetObject)]" }
        $failures.Add("Remove $Directory$target - $($_.Exception.Message)")
        return
    }
    foreach ($failure in $errors) {
        $message = "Remove $Directory [$($failure.TargetObject)] - $($failure.Exception.Message)"
        if (-not $failures.Contains($message)) { $failures.Add($message) }
    }
}

function Remove-TempData {
    $tempDir = 'C:\Users\Administrator\AppData\Local\Temp\rke2-install'
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Directory $tempDir
    }
}

function Reset-Environment () {
    $customVars = @('CATTLE_AGENT_BINARY_URL', 'CATTLE_AGENT_CONFIG_DIR', 'CATTLE_AGENT_BIN_PREFIX', 'CATTLE_AGENT_LOGLEVEL', 'CATTLE_AGENT_VAR_DIR', 'CATTLE_CA_CHECKSUM', 'CATTLE_ID', 'CATTLE_LABELS', 'CATTLE_PRESERVE_WORKDIR', 'CATTLE_REMOTE_ENABLED', 'CATTLE_RKE2_VERSION', 'CATTLE_ROLE_CONTROLPLANE', 'CATTLE_ROLE_ETCD', 'CATTLE_ROLE_WORKER', 'CATTLE_SERVER', 'CATTLE_SERVER_CHECKSUM', 'CATTLE_TOKEN', 'RANCHER_CERT', 'RKE2_RESOLV_CONF', 'RKE2_PATH' )
    Write-LogInfo "Cleaning RKE2 Environment Variables"
    foreach ($v in $customVars) {
        Invoke-Cleanup "Reset variable $v" {
            if ([Environment]::GetEnvironmentVariable($v, "Process")) {
                Write-LogInfo "Cleaning $v"
                [Environment]::SetEnvironmentVariable($v, $null, "Process")
            }
            if ([Environment]::GetEnvironmentVariable($v, "User")) {
                Write-LogInfo "Cleaning $v"
                [Environment]::SetEnvironmentVariable($v, $null, "User")
            }
        }
    }
}

function Reset-MachineEnvironment () {
    $customMachineVars = @('CATTLE_AGENT_VAR_DIR', 'CATTLE_AGENT_CONFIG_DIR', 'CATTLE_AGENT_BIN_PREFIX')
    Write-LogInfo "Cleaning RKE2 Machine Environment Variables"
    foreach ($v in $customMachineVars) {
        Invoke-Cleanup "Reset variable $v" {
            if ([Environment]::GetEnvironmentVariable($v, "Machine")) {
                Write-LogInfo "Cleaning $v"
                [Environment]::SetEnvironmentVariable($v, $null, "Machine")
            }
            if ([Environment]::GetEnvironmentVariable($v, "User")) {
                Write-LogInfo "Cleaning $v"
                [Environment]::SetEnvironmentVariable($v, $null, "User")
            }
        }
    }
}

function Remove-Containerd () {
    $CONTAINERD_ADDRESS = "\\.\\pipe\\containerd-containerd"
    Invoke-Cleanup "Configure crictl" {
        crictl config --set runtime-endpoint="npipe:$CONTAINERD_ADDRESS"
        if ($LASTEXITCODE -ne 0) { throw "crictl exited with $LASTEXITCODE" }
    }
    function Invoke-Ctr {
        param (
            [parameter()]
            [string[]]
            $cmd
        )
        ctr -a $CONTAINERD_ADDRESS @cmd
        if ($LASTEXITCODE -ne 0) {
            $message = "ctr $cmd exited with $LASTEXITCODE"
            if (-not $failures.Contains($message)) { $failures.Add($message) }
        }
    }

    if (Test-Command ctr) {
        # We create a lockfile to prevent rke2 service from starting kubelet again
        Invoke-Cleanup "Create uninstall lock" { Create-Lockfile }
        Stop-Processes -ProcessNames @('kubelet')
        $namespaces = $(Find-Namespaces)
        if (-Not($namespaces)) {
            $namespaces = @('default', 'cattle-system', 'kube-system', 'fleet-default', 'calico-system')
            Write-LogInfo "Could not find containerd namespaces, will use default list instead:`r`n$namespaces"
        }
        foreach ($ns in $namespaces) {
            $tasks = $(Find-Tasks $ns)
            foreach ($task in $tasks) {
                Remove-Task $ns $task
            }
            $containers = $(Find-ContainersInNamespace $ns)
            foreach ($container in $containers) {
                Remove-Container $ns $container
            }

            $images = $(Find-Images $ns)
            foreach ($image in $images) {
                Remove-Image $ns $image
            }
        }

        # Resources in the namespace take a while to disappear. Snapshots are always the last to go.
        # For 180s, snapshots are checked and namespace won't be removed until snapshots are gone.
        # If timeout is reached, we will try removing snapshots directly. If that does not work, we stop trying and user is warned
        $endTime = (Get-Date).AddSeconds(180)
        Write-Output "Tasks, containers, images and snapshots are being deleted. This may take a while (timeout 180s)"
        while ($true) {
            $namespaces = $(Find-Namespaces)
            # If there are still namespaces and timeout was not reached
            if ($namespaces -and (Get-Date) -lt $endTime) {
                foreach ($ns in $namespaces) {
                    $snapshots = $(Find-Snapshots $ns)
                    if ($snapshots) {
                        Write-Output "Snapshots still present. Retrying namespace deletion in 10s..."
                        Start-Sleep -Seconds 10
                    } else {
                        Remove-Namespace $ns
                    }
                }
            # if there are still namespaces and timeout was reached
            } elseif ($namespaces -and (Get-Date) -ge $endTime) {
                $failures.Add("Containerd namespaces remaining: $namespaces")
                Write-Output "Warning! Resources remain in containerd namespaces: $namespaces. " `
                "The uninstallation script might not be able to remove all files under $RKE2_DATA_DIR"
                break
            # if there are no namespaces
            } elseif (-not $namespaces) {
                Write-Output "All containerd resources have been deleted"
                break
            }
            if ((Get-Date) -ge $endTime) {
                Write-Output "Time out waiting for containerd resources to be removed. Trying to remove snapshots directly"
                foreach ($ns in $namespaces) {
                    $snapshots = $(Find-Snapshots $ns)
                    foreach ($snapshot in $snapshots) {
                        Remove-Snapshot $ns $snapshot
                    }
                    # We wait for 20 seconds, try to remove the namespaces again and iterate one last time
                    Start-Sleep -Seconds 20
		            Remove-Namespace $ns
                }
            }
        }
    }
    else {
        Write-LogError "PATH is misconfigured or ctr is missing from PATH"
        $failures.Add("Cannot clean up containerd resources without ctr")
    }
}

function Find-Namespaces () {
    Invoke-Ctr -cmd @('namespace', 'list', '-q')
}

function Find-ContainersInNamespace() {
    $namespace = $args[0]
    Invoke-Ctr -cmd @('-n', $namespace, 'container', 'list', '-q')
}

function Find-Tasks() {
    $namespace = $args[0]
    Invoke-Ctr -cmd @('-n', $namespace, 'task', 'list', '-q')
}

function Find-Images() {
    $namespace = $args[0]
    Invoke-Ctr -cmd @('-n', $namespace, 'image', 'list', '-q')
}

# The snapshots list does not have option "-q" to list only the keys
function Find-Snapshots() {
    $namespace = $args[0]
    # We skip the first line which is the header KEY
    Invoke-Ctr -cmd @('-n', $namespace, 'snapshot', 'list') | Select-Object -Skip 1 | ForEach-Object {
        ($_ -split '\s+')[0]
    }
}

function Remove-Image() {
    $namespace = $args[0]
    $image = $args[1]
    Invoke-Ctr -cmd @('-n', $namespace, 'image', 'rm', $image)
}

function Remove-Task() {
    $namespace = $args[0]
    $task = $args[1]
    Invoke-Ctr -cmd @('-n', $namespace, 'task', 'delete', '--force', $task)
}

function Remove-Container() {
    $namespace = $args[0]
    $container = $args[1]
    Invoke-Ctr -cmd @('-n', $namespace, 'container', 'delete', $container)
}

function Remove-Namespace() {
    $namespace = $args[0]
    Invoke-Ctr -cmd @('namespace', 'remove', $namespace)
}

function Remove-Snapshot() {
    $namespace = $args[0]
    $snapshot = $args[1]
    Invoke-Ctr -cmd @('-n', $namespace, 'snapshot', 'delete', $snapshot)
}

function Create-Lockfile() {
    # We fetch ctr.exe path and place the lock there
    $command = Get-Command ctr -ErrorAction SilentlyContinue
    if ($command) {
        $executablePath = $command.Source
        $dataBinDirDirectory = Split-Path -Parent $executablePath
        $lockFilePath = Join-Path -Path $dataBinDirDirectory -ChildPath "rke2-uninstall.lock"
        if ($Confirm -eq $false) {
            New-Item -ItemType File -Path $lockFilePath -Force -Confirm:$false
        } else {
            New-Item -ItemType File -Path $lockFilePath
        }
    } else {
    # ctr should exist at this point but just in case we add this log
        Write-Host "ctr.exe not found, container cleanup and RKE2 uninstallation is unlikely to succeed."
    }
}

function Invoke-Rke2Uninstall () {
    $failures = New-Object 'System.Collections.Generic.List[string]'
    Write-Host "Beginning the uninstall process"
    Invoke-Cleanup "Firewall" { Remove-FirewallRules }
    Invoke-Cleanup "Containerd" { Remove-Containerd }
    Invoke-Cleanup "Processes" { Stop-Processes }
    Invoke-Cleanup "Services" { Invoke-CleanServices }
    Invoke-Cleanup "Data" { Remove-Data }
    Invoke-Cleanup "Temporary install directory" { Remove-TempData }
    Invoke-Cleanup "Environment" { Reset-Environment }
    Invoke-Cleanup "Machine environment" { Reset-MachineEnvironment }
    Write-LogInfo "HNS will be cleaned next, temporary network disruption may occur. HNS cleanup is the final step."
    Invoke-Cleanup "HNS" { Reset-HNS }
    if ($failures.Count) {
        Write-LogWarn "Finished with cleanup failures. Check these items manually:"
        foreach ($failure in $failures) { Write-LogWarn $failure }
    } else {
        Write-LogInfo "Finished!"
    }
}

$env:PATH += ";$env:CATTLE_AGENT_BIN_PREFIX/bin/;$RKE2_DATA_DIR/bin"
Invoke-Rke2Uninstall
exit 0
