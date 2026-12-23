#description: Reinstalls the RDAgent on target VM. Supports Azure and Azure Local session hosts.
#tags: Nerdio, Preview

<#
Notes:

This scripted action is intended to be used with Nerdio's Auto-heal feature. It uninstalls
the RDAgent, removes the VM from the host pool, reinstalls the RDAgent, and adds the host
back to the host pool. 

Supports both Azure VMs and Azure Local session hosts. Azure Local hosts are managed with the
Az.ConnectedMachine (Arc run commands) and Az.StackHCIVM (VM restart) PowerShell modules.
Both modules must be available in the Automation Account for the selected runtime.

The agent is reinstalled from the RD Infra Agent installer found on the VM in
'C:\Program Files\Microsoft RDInfra\'. If the installer is missing, the script fails before the
agent is uninstalled and leaves the session host unchanged. The script also fails when the
uninstall or the install returns an error exit code.

This script is compatible with the ARM version of AVD (Spring 2020), and is not compatible with 
v1 (Fall 2019) Azure WVD.

#>

Write-output "Getting Host Pool Information"
$HostPool = Get-AzResource -ResourceId $HostpoolID
$HostPoolResourceGroupName = $HostPool.ResourceGroupName
$HostPoolName = $Hostpool.Name

function Test-AzureLocalSessionHost {
    param(
        [Parameter(Mandatory = $true)][string]$VMName,
        [Parameter(Mandatory = $true)][string]$ResourceGroupName
    )

    $VM = Get-AzVM -Name $VMName -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue
    if ($VM) {
        return $false
    }

    $AzureLocalVM = Get-AzStackHCIVMVirtualMachine -Name $VMName -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue
    if ($AzureLocalVM) {
        return $true
    }

    Throw "VM $VMName was not found in resource group $ResourceGroupName, neither as an Azure VM nor as an Azure Local VM"
}

Write-Output "Detecting session host type"
$IsAzureLocal = Test-AzureLocalSessionHost -VMName $AzureVMName -ResourceGroupName $AzureResourceGroupName
if ($IsAzureLocal) {
    Write-Output "Session host $AzureVMName is an Azure Local VM"
}
else {
    Write-Output "Session host $AzureVMName is an Azure VM"
}

function Invoke-SessionHostScript {
    param(
        [Parameter(Mandatory = $true)][string]$Script,
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$VMName,
        [Parameter(Mandatory = $true)][string]$ResourceGroupName,
        [string]$Location,
        [switch]$IsAzureLocal
    )

    if ($IsAzureLocal) {
        $RunCommandName = 'nmw-' + ($Label.ToLower() -replace '[^a-z0-9]+', '-')

        Write-Output "${Label}: executing Arc run command on $VMName"
        try {
            $RunCommand = New-AzConnectedMachineRunCommand -ResourceGroupName $ResourceGroupName -MachineName $VMName -RunCommandName $RunCommandName -Location $Location -SourceScript $Script -TimeoutInSecond 3600

            Write-Output "Output from RunCommand:"
            $RunCommand.InstanceViewOutput
            if ($RunCommand.InstanceViewExecutionState -ne 'Succeeded') {
                Throw "${Label}: run command did not complete successfully (state: $($RunCommand.InstanceViewExecutionState)). $($RunCommand.InstanceViewExecutionMessage) $($RunCommand.InstanceViewError)"
            }
            if ($RunCommand.InstanceViewError) {
                Throw "${Label}: error output from run command. $($RunCommand.InstanceViewError)"
            }
        }
        finally {
            Remove-AzConnectedMachineRunCommand -ResourceGroupName $ResourceGroupName -MachineName $VMName -RunCommandName $RunCommandName -ErrorAction SilentlyContinue | Out-Null
        }
    }
    else {
        $ScriptPath = ".\$Label-$VMName.ps1"
        $Script | Out-File $ScriptPath

        # Execute local script on remote VM
        Write-Output "${Label}: executing run command on $VMName"
        $RunCommand = Invoke-AzVMRunCommand -ResourceGroupName $ResourceGroupName -VMName "$VMName" -CommandId 'RunPowerShellScript' -ScriptPath $ScriptPath -ErrorAction Stop

        Write-Output "Output from RunCommand:"
        $RunCommand.Value | ? Code -eq 'ComponentStatus/StdOut/succeeded' | select message -ExpandProperty message

        #Check for errors
        $errors = $RunCommand.Value | ? Code -eq 'ComponentStatus/StdErr/succeeded'
        if ($errors.message) {
            Throw "${Label}: error output from run command. $($errors.message)"
        }
    }
}

function Restart-SessionHostVm {
    param(
        [Parameter(Mandatory = $true)][string]$VMName,
        [Parameter(Mandatory = $true)][string]$ResourceGroupName,
        [switch]$IsAzureLocal,
        [switch]$WaitArcAgentConnected
    )

    if ($IsAzureLocal) {
        Write-Output "Restarting Azure Local VM $VMName"
        Restart-AzStackHCIVMVirtualMachine -Name $VMName -ResourceGroupName $ResourceGroupName | Out-Null
        Write-Output "Azure Local VM restart completed"
        if ($WaitArcAgentConnected) {
            Wait-ArcAgentConnected -VMName $VMName -ResourceGroupName $ResourceGroupName
        }
    }
    else {
        Restart-AzVM -ResourceGroupName $ResourceGroupName -Name $VMName
    }
}

function Wait-ArcAgentConnected {
    param(
        [Parameter(Mandatory = $true)][string]$VMName,
        [Parameter(Mandatory = $true)][string]$ResourceGroupName
    )

    Write-Output "Waiting for Azure Arc agent on $VMName to reconnect"
    Start-Sleep -Seconds 60
    $Deadline = (Get-Date).AddMinutes(20)
    do {
        $AgentStatus = (Get-AzConnectedMachine -Name $VMName -ResourceGroupName $ResourceGroupName -ErrorAction SilentlyContinue).Status
        if ($AgentStatus -ne 'Connected') { Start-Sleep -Seconds 15 }
    } while ($AgentStatus -ne 'Connected' -and (Get-Date) -lt $Deadline)

    if ($AgentStatus -ne 'Connected') {
        Throw "Azure Arc agent on $VMName did not reconnect after restart. Last status: $AgentStatus"
    }
    Write-Output "Azure Arc agent is connected"
}

# msiexec exit codes that mean success: 0, 1641 (restart initiated) and 3010 (restart required)
$MsiSuccessExitCodes = '0, 1641, 3010'

$Script = @"
`$AgentInstaller = (Get-ChildItem 'C:\Program Files\Microsoft RDInfra\' -ErrorAction SilentlyContinue | ? name -Match Microsoft.RDInfra.RDAgent.Installer | sort lastwritetime -Descending | select -First 1).fullname
if (-not `$AgentInstaller) {
    throw "RD Infra Agent installer was not found in 'C:\Program Files\Microsoft RDInfra\'. The agent was not uninstalled."
}

`$tempFolder = [environment]::GetEnvironmentVariable('TEMP', 'Machine')
`$logsFolderName = "NMWLogs"
`$logsPath = "`$tempFolder\`$logsFolderName"
if (-not (Test-Path -Path `$logsPath)) {
    New-Item -Path `$tempFolder -Name `$logsFolderName -ItemType Directory -Force | Out-Null
}

`$wvdAppsLogsFolderName = "WVDApps"
`$wvdAppsLogsPath = "`$logsPath\`$wvdAppsLogsFolderName"
if (-not (Test-Path -Path `$wvdAppsLogsPath)) {
    New-Item -Path `$logsPath -Name `$wvdAppsLogsFolderName -ItemType Directory -Force | Out-Null
}

`$AgentGuids = get-wmiobject Win32_Product | where-Object Name -eq 'Remote Desktop Services Infrastructure Agent' | select identifyingnumber -ExpandProperty identifyingnumber
Write-Output "Uninstalling any previous versions of RD Agent on VM"
Foreach (`$guid in `$AgentGuids) {
    `$avd_uninstall_status = Start-Process -FilePath "msiexec.exe" -ArgumentList "/x `$guid", "/quiet", "/qn", "/norestart", "/passive", "/l* `$wvdAppsLogsPath\RDAgentUninstall.log" -Wait -Passthru
    `$sts = `$avd_uninstall_status.ExitCode
    Write-Output "Uninstalling AVD Agetnt on VM Complete. Exit code=`$sts"
    if (`$sts -notin $MsiSuccessExitCodes) {
        throw "Uninstalling AVD Agent on VM failed. Exit code=`$sts"
    }
    
}
"@

write-output "Execute uninstall script on remote VM"
Invoke-SessionHostScript -Script $Script -Label 'Uninstall-AVDAgent' -VMName $AzureVMName -ResourceGroupName $AzureResourceGroupName -Location $AzureRegionName -IsAzureLocal:$IsAzureLocal

write-output "Restarting VM after uninstall"
Restart-SessionHostVm -VMName $AzureVMName -ResourceGroupName $AzureResourceGroupName -IsAzureLocal:$IsAzureLocal -WaitArcAgentConnected

$SessionHost = Get-AzWvdSessionHost -HostPoolName $hostpoolname -ResourceGroupName $HostPoolResourceGroupName | ? name -match $azureVMName
Remove-AzWvdSessionHost -ResourceGroupName $HostPoolResourceGroupName -HostPoolName $HostPoolName -Name ($SessionHost.name -split '/')[1]
write-output "Removed session host from host pool"

$RegistrationKey = Get-AzWvdRegistrationInfo -ResourceGroupName $HostPoolResourceGroupName -HostPoolName $HostPoolName
if (-not $RegistrationKey.Token) {
    # Generate New Registration Token
    Write-Output "Generate New Registration Token"
    $RegistrationKey = New-AzWvdRegistrationInfo -ResourceGroupName $HostPoolResourceGroupName -HostPoolName $HostPoolName -ExpirationTime $((get-date).ToUniversalTime().AddDays(1).ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ'))
}

$RegistrationToken = $RegistrationKey.token


$Script = @"
`$tempFolder = [environment]::GetEnvironmentVariable('TEMP', 'Machine')
`$logsFolderName = "NMWLogs"
`$logsPath = "`$tempFolder\`$logsFolderName"
if (-not (Test-Path -Path `$logsPath)) {
    New-Item -Path `$tempFolder -Name `$logsFolderName -ItemType Directory -Force | Out-Null
}

`$wvdAppsLogsFolderName = "WVDApps"
`$wvdAppsLogsPath = "`$logsPath\`$wvdAppsLogsFolderName"
if (-not (Test-Path -Path `$wvdAppsLogsPath)) {
    New-Item -Path `$logsPath -Name `$wvdAppsLogsFolderName -ItemType Directory -Force | Out-Null
}

`$AgentInstaller = (Get-ChildItem 'C:\Program Files\Microsoft RDInfra\' | ? name -Match Microsoft.RDInfra.RDAgent.Installer | sort lastwritetime -Descending | select -First 1).fullname
`$InstallerPath = '"' + `$AgentInstaller + '"'

Write-Output "Installing RD Infra Agent on VM `$InstallerPath"

`$agent_deploy_status = Start-Process -FilePath "msiexec.exe" -ArgumentList "/i `$installerPath", "/quiet", "/qn", "/norestart", "/passive", "REGISTRATIONTOKEN=$RegistrationToken", "/l* `$wvdAppsLogsPath\RDInfraAgentInstall.log" -Wait -Passthru
`$sts = `$agent_deploy_status.ExitCode
Write-Output "Installing RD Infra Agent on VM Complete. Exit code=`$sts"
`$Log = get-content `$wvdAppsLogsPath\RDInfraAgentInstall.log 
Write-output `$log
if (`$sts -notin $MsiSuccessExitCodes) {
    throw "Installing RD Infra Agent on VM failed. Exit code=`$sts"
}
"@

write-output "Execute reinstall script on remote VM"
Invoke-SessionHostScript -Script $Script -Label 'Reinstall-AVDAgent' -VMName $AzureVMName -ResourceGroupName $AzureResourceGroupName -Location $AzureRegionName -IsAzureLocal:$IsAzureLocal

write-output "Restarting VM after reinstall"
Restart-SessionHostVm -VMName $AzureVMName -ResourceGroupName $AzureResourceGroupName -IsAzureLocal:$IsAzureLocal

# re-assigning user
if ($SessionHost.assigneduser) {
    Update-AzWvdSessionHost -HostPoolName $hostpoolname -Name ($SessionHost.name -split '/')[1] -AssignedUser $SessionHost.AssignedUser -ResourceGroupName $HostPoolResourceGroupName
}