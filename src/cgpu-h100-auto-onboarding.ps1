# ----------------------------------------------------------------------------
# Copyright (c) Microsoft Corporation. All rights reserved.
# ----------------------------------------------------------------------------
#
# This Module helps onboard cgpu VMs in Window host.
#
# Onboarding Flow:
# 1: Create VM using Azure CLI.
# 2: Upload and prepare onboarding package to VM.
# 3: Validate kernel version and install CGPU driver.
# 4: Reboot and reconnect to VM
# 5: Attestation.
# 6: Install GPU docker tools.
# 7: Output connection ssh info and tensorflow execution command.
#
# Required parameters:
# 	rg: name of your resource group. (please do az login to your subscription and create a resource group)
#	adminusername: your adminusername
#	publickeypath: your public key path
#	privatekeypath: your private key path
#   desid: disk encryption set id. (only need if trying to use CMK, otherwith vm will be create through PMK)
#	cgppackagepath: your cgpu-onboarding-package.tar.gz path
#	vmnameprefix: the prefix of your vm. It will create from prefix1, prefix2, prefix3 till the number of retry specified;
#	totalvmnumber: the number of retry we want to perform.
#
# Optional parameters:
#    location: the location of your resources (if not specified, the default is centralus)
#    osdisksize: the size of your OS disk (if not specified, the default is 128 GB)
#    encryptiontype: the type of CVM encryption for the OS disk (if not specified, the default is DiskWithVMGuestState)
#	 osdistribution [Ubuntu22.04, Ubuntu24.04]: the OS distribution of the VM (if not specified, the default is Ubuntu22.04)
#	 skipazlogin: skip az login if you have already logged in
#    enablegpuverifierservice: enable gpu verifier service
#    enablesnapshot <timestamp>: enable Ubuntu snapshot service with the specified timestamp (default is enabled; value of 0 means it is disabled)
#    enableproposed: enable Ubuntu proposed source list (overrides snapshot)
#
# EG:
# CGPU-H100-Onboarding `
# -tenantid "8af6653d-c9c0-4957-ab01-615c7212a40b" `
# -subscriptionid "9269f664-5a68-4aee-9498-40a701230eb2" `
# -rg "cgpu-test-rg" `
# -location "centralus" `
# -publickeypath "E:\cgpu\.ssh\id_rsa.pub" `
# -privatekeypath "E:\cgpu\.ssh\id_rsa"  `
# -desid "/subscriptions/85c61f94-8912-4e82-900e-6ab44de9bdf8/resourceGroups/CGPU-CMK-KV/providers/Microsoft.Compute/diskEncryptionSets/CMK-Test-Des-03-01" `
# -cgpupackagepath "E:\cgpu\cgpu-onboarding-package.tar.gz" `
# -adminusername "adminusername" `
# -vmnameprefix "cgpu-test" `
# -osdisksize 128 `
# -totalvmnumber 2

function CGPU-H100-Onboarding{
		param(
		$tenantid,
		$subscriptionid,
		$rg,
		$location,
		$publickeypath,
		$privatekeypath,
		$encryptiontype,
		$desid,
		$cgpupackagepath,
		$adminusername,
		$vmnameprefix,
		$osdisksize,
		$totalvmnumber,
		[ValidateSet("Ubuntu22.04", "Ubuntu24.04", ErrorMessage="Unsupported OS Distribution. Please choose either Ubuntu22.04 or Ubuntu24.04.")]
		[string]$osdistribution="Ubuntu22.04",
		[bool]$skipazlogin=$false,
		[switch]$enablegpuverifierservice,
		[string]$enablesnapshot = "20261214T120000Z",
		[switch]$enableproposed
		)

		$ONBOARDING_PACKAGE_VERSION="V4.5.3"
		Write-Host "Confidential GPU H100 Onboarding Package Version: $ONBOARDING_PACKAGE_VERSION"

		$logpath=$(Get-Date -Format "MM-dd-yyyy_HH-mm-ss")
		if (!(Test-Path ".\logs\$logpath\"))
		{
			New-Item -ItemType Directory -Force -Path ".\logs\$logpath\"
			Write-Host "Created log file directory"
		}
		
		try {
			# Attempt to get the version of Azure CLI
			$azVersion = az --version
			# If the command runs successfully, it means Azure CLI is installed
			Write-Output "Azure Cli is installed current on $(az --version | Select-String 'azure-cli')"
			# Make sure minimum Azure CLI version is met
	 		$currentAzCLIVersion = (az --version | Select-String -Pattern 'azure-cli.*?([0-9\.]+)').Matches.Groups[1].Value
	 		$minimumAzCLIVersion="2.47.0"
			if ([System.Version]$minimumAzCLIVersion -gt [System.Version]$currentAzCLIVersion) {
				Write-Host "Current Azure CLI version found: $currentAzCLIVersion, expected >=$minimumAzCLIVersion"
    				az upgrade
			}
		} catch {
			Write-Host "Azure CLI is not installed, please try install Azure CLI first: https://learn.microsoft.com/en-us/cli/azure/install-azure-cli-windows?tabs=powershell"
			Write-Host "Note: you might need to restart powershell after install."
			return
		}

		Start-Transcript -Path .\logs\$logpath\current-operation.log -Append
		try {
			Auto-Onboard-CGPU-Multi-VM
		} finally {
			Stop-Transcript
		}
}


# Auto Create and Onboard Multiple CGPU VM for customer.
function Auto-Onboard-CGPU-Multi-VM {
	Write-Host "Tenant id: ${tenantid}"
	Write-Host "Subscription ID: ${subscriptionid}"
	Write-Host "Resource group: ${rg}"

	# Sets the location to centralus region if not otherwise specified
	if (-not $location) {
		$location = "centralus"
		Write-Host "Location not specified, defaulting to centralus region."
	}
	elseif ($location -eq "eastus2" -Or $location -eq "westeurope" -Or $location -eq "centralus") {
		Write-Host "Allowed location selected."
	}
	else {
		Write-Host "The selected location is not currently supported."
		return
	}
	Write-Host "Location: ${location}"

	Write-Host "Public key path:  ${publickeypath}"
	if (-not(Test-Path -Path $publickeypath -PathType Leaf)) {
		Write-Host "${publickeypath} does not exist, please verify file path"
		return
	}

	Write-Host "Private key path:  ${privatekeypath}"
	if (-not(Test-Path -Path $privatekeypath -PathType Leaf)) {
		Write-Host "${privatekeypath} does not exist, please verify file path"
		return
	}

	Write-Host "C-GPU onboarding package path:  ${cgpupackagepath}"
	if (-not(Test-Path -Path $cgpupackagepath -PathType Leaf)) {
		Write-Host "${cgpupackagepath} does not exist, please verify file path"
		return
	}

	# Sets the encryption type to DiskWithVMGuestState if not otherwise specified
	if (-not $encryptiontype) {
		$encryptiontype = "DiskWithVMGuestState"
		Write-Host "Encryption type not specified, defaulting to DiskWithVMGuestState."
	} elseif ($encryptiontype -ne "DiskWithVMGuestState" -And $desid) {
		Write-Host "Encryption type must be DiskWithVMGuestState if Disk Encryption Set ID is provided."
		return
	} elseif ($encryptiontype -eq "DiskWithVMGuestState" -Or $encryptiontype -eq "VMGuestStateOnly") {
		Write-Host "Allowed encryption type selected."
	} else {
		Write-Host "Encryption type must be DiskWithVMGuestState or VMGuestStateOnly."
		return
	}
	Write-Host "Encryption type: ${encryptiontype}"

	Write-Host "Admin user name:  ${adminusername}"
	Write-Host "Disk encryption set:  ${desid}"
	Write-Host "Vm Name prefix:  ${vmnameprefix}"
	Write-Host "Total VM number:  ${totalvmnumber}"
	Write-Host "OS distribution:  ${osdistribution}"

	# Makes sure the OS disk size is set to an allowed value
	if (-not $osdisksize) {
		$osdisksize = "128"
		Write-Host "No OS disk size specified, setting to default of 128 GB."
	}
	elseif ($osdisksize -ge "30" -and $osdisksize -le "4095") {
		Write-Host "Allowed OS disk size set."
	}
	else {
		Write-Host "OS disk size must be between 30 GB and 4095 GB."
		return
	}
	Write-Host "OS disk size: ${osdisksize}"

    # Enforce mutual exclusivity between -enableproposed and -enablesnapshot
    $enableProposedFlag = $enableproposed.IsPresent
    $enableSnapshotFlag = $enablesnapshot.IsPresent -and $enablesnapshot -ne "0"
    if ($enableProposedFlag -and $enableSnapshotFlag) {
        Write-Host "Error: You can only enable one feature at a time: either --enable-proposed or --enable-snapshot, not both."
        exit 1
    } elseif ($enableProposedFlag) {
        $additionalParams = "--enable-proposed"
    } elseif ($enablesnapshot -eq "0") {
        $additionalParams = ""
    } else {
        $additionalParams = "--enable-snapshot $enablesnapshot"
    }
    Write-Host "Optional parameters are: $additionalParams"

	if ($skipazlogin) {
		Write-Host "Skipping az login"
	}
	else {
		Write-Host "Clear previous account info."
		az account clear
		az login --tenant $tenantid 2>&1 | Out-File -filepath ".\logs\$logpath\login-operation.log"
		az account set --subscription $subscriptionid
		az account show
	}

	$global:issuccess = "succeeded"
	Prepare-Subscription-And-Rg 2>&1 | Out-File -filepath ".\logs\$logpath\login-operation.log"
	if ($global:issuccess -eq "failed") {
		Write-Host "Prepare-Subscription-And-Rg Failed"
		return
	}
	else {
		Write-Host "Prepare-Subscription-And-Rg Succeeded"
	}

	$successcount = 0
	$vmlogincommands = New-Object "String[]" ($totalvmnumber+1)
	for($i=1; $i -le $totalvmnumber; $i++) {
		if($i -eq 1) { 
			$vmname=${vmnameprefix}
		} else {
			$vmname=${vmnameprefix}+"-"+${i}
		}

		Write-Host "Start creating VM: ${vmname}"

		$result = Auto-Onboard-CGPU-Single-VM `
		-vmname $vmname
		
		if ($result -eq "succeeded") {
            		$successCount++
        	}

		Write-Host "Finished creating VM: ${vmname}"
	}

	Write-Host "******************************************************************************************"
	Write-Host "Please execute below commands to login to your VM(s):"
	for($i=1; $i -le $totalvmnumber; $i++) {
		Write-Host $vmlogincommands[$i]
	}
	Write-Host "Please execute the below commands to try attestation:"
	Write-Host "sudo gpu-attestation"
	Write-Host "sudo cpu-attestation";
	Write-Host "Please execute the below command to try a sample workload:"
	Write-Host "sudo docker run --runtime=nvidia --gpus all --ipc=host --ulimit memlock=-1 --ulimit stack=67108864 -v /home/${adminusername}/cgpu-onboarding-package:/home -it --rm nvcr.io/nvidia/pytorch:26.04-py3 python /home/mnist-sample-workload.py";
	Write-Host "******************************************************************************************"

	Write-Host "Total VM to onboard: ${totalvmnumber}, total Success: ${successcount}."
	Write-Host "Detailed logs can be found at: .\logs\$logpath"
	
	if (-not $skipazlogin) {
		az account clear
	}
	if ($successcount -ne $totalvmnumber) {
		$global:issuccess = "failed"
		throw "Onboarding failed for $($totalvmnumber - $successcount) VM(s). See .\logs\$logpath for details."
	}
}

function Prepare-Subscription-And-Rg {
	Write-Host "Prepare subscription and resource group: ${subscriptionid}"
	if ( "$(az account show | Select-String $subscriptionid)" -eq "" )
	{
		Write-Host "Couldn't set to the correct subscription, please confirm and re-login with your azure account."

		az account clear
		az login
		az account set --subscription $subscriptionid
		az config set core.display_region_identified=false

		if( "$(az account show | Select-String $subscriptionid)" -eq "")
		{
			Write-Host "The logged in azure account doesn't belongs to the subscription: ${subscription_id}. Please check subscriptionId or contact subscription owner to add your account."
			$global:issuccess = "failed"
			return
		}
	}

	Write-Host "SubscriptionId validation succeeded."
	Write-Host "Checking resource group...."
	if ($(az group exists --name $rg) -eq $false )
	{
		Write-Host "Resource group ${rg} does not exist, start creating resource group ${rg} in ${location} region"
		az group create --name ${rg} --location ${location}
		if ( $(az group exists --name $rg) -eq $false )
		{
			Write-Host "Resource group ${rg} creation failed, please check if your subscription is correct."
			$global:issuccess="failed"
			return
		}
		Write-Host "Resource group ${rg} creation succeeded."
	}

	Write-Host "Resource group ${rg} validation succeeded."
}

# Check that user has access to the direct share image 
function Check-Image-Access {
	Write-Host "Check image access for subscription: ${subscriptionid}"

	if( "$(az sig list-shared --location ${location} | Select-String "testGalleryDeirectShare")" -eq "")
	{
		Write-Host "Couldn't access direct share image from your subscription or tenant. Please make sure you have the necessary permissions."
		$global:issuccess = "failed"
		return
	}
}

# Auto Create and Onboard Single CGPU VM for customer.
function Auto-Onboard-CGPU-Single-VM {
	param($vmname)

	# Create VM
	$vmsshinfo=VM-Creation -rg $rg `
	 -location $location `
	 -publickeypath $publickeypath `
	 -vmname $vmname `
	 -adminusername $adminusername `
 	 -desid $desid `
	 -osdisksize $osdisksize `
	 -osdistribution $osdistribution `
	 -enableproposed:$enableproposed `
	 -enablesnapshot $enablesnapshot
	if ($global:issuccess -eq "failed") {
		Write-Host "Failed to create VM."
		return
	}

	# Upload package to VM and extract it.
	Package-Upload -vmsshinfo $vmsshinfo `
	 -privatekeypath $privatekeypath `
	 -cgpupackagepath $cgpupackagepath `
	 -adminusername $adminusername
	if ($global:issuccess -eq "failed") {
		Write-Host "Failed to Package-Upload."
		return
	}

	# Update kernel
	Update-Kernel -vmsshinfo $vmsshinfo `
	-privatekeypath $privatekeypath `
	-enablesnapshot $enablesnapshot `
	-enableproposed:$enableproposed
	if ($global:issuccess -eq "failed") {
		Write-Host "Failed Update-Kernel."
		return
	}

	# Install GPU driver
	Install-GPU-Driver -vmsshinfo $vmsshinfo `
	 -privatekeypath $privatekeypath
	if ($global:issuccess -eq "failed") {
		Write-Host "Failed Install-GPU-Driver."
		return
	}

	# Attestation
	Attestation -vmsshinfo $vmsshinfo `
	 -privatekeypath $privatekeypath
	if ($global:issuccess -eq "failed") {
		Write-Host "Failed attestation."
		return
	}

	# Install gpu tools for execute sample workload.
	Install-GPU-Tools -vmsshinfo $vmsshinfo `
	 -privatekeypath $privatekeypath
	if ($global:issuccess -eq "failed") {
		Write-Host "Failed Install gpu tools."
		return
	}

	# Optionally enable GPU verifier service
	if ($enablegpuverifierservice) {
		Enable-GPU-Verifier-Service -vmsshinfo $vmsshinfo -privatekeypath $privatekeypath
		if ($global:issuccess -eq "failed") {
			Write-Host "Failed to enable GPU verifier HTTP service. Continuing..."
		}
	}

	# Validation
	Validation -vmsshinfo $vmsshinfo `
	 -privatekeypath $privatekeypath
	if ($global:issuccess -eq "failed") {
		Write-Host "Failed validation."
		return
	}

	# Variables inherited from the calling function - could use $successcount instead of $i
	$vmlogincommands[$i] = "ssh -i ${privatekeypath} ${vmsshinfo}"

	return $global:issuccess
}

# Create VM With given information.
function VM-Creation {
	param($rg,
		$location,
		$vmname,
		$adminusername,
		$publickeypath,
		$desid,
		$osdisksize,
		$osdistribution,
		$enableproposed = $false,
		[string]$enablesnapshot = "20261214T120000Z")

	$global:issuccess = "failed"

	$publickeypath="@${publickeypath}"
	# Set image name and version
	switch ($osdistribution) {
		"Ubuntu22.04" { 
			$imagename = "Canonical:0001-com-ubuntu-confidential-vm-jammy:22_04-lts-cvm"
			if ($enableproposed.IsPresent -or $enablesnapshot -eq "0") {
				$imageversion = "latest"
			} else {
				$imageversion = "22.04.202612110"
			}
		}
		"Ubuntu24.04" { 
			$imagename = "Canonical:ubuntu-24_04-lts:cvm"
			if ($enableproposed.IsPresent -or $enablesnapshot -eq "0") {
				$imageversion = "latest"
			} else {
				$imageversion = "24.04.202612120"
			}
		}
		default { Write-Host "Unsupported OS Distribution"; return }
	}

	# Check if VM name already exists within given resource group
	($exists = az vm show --resource-group $rg --name $vmname) 2>$null
	if([string]::IsNullOrEmpty($exists)) {
		if (!$desid) {
			Write-Host "Disk encryption set ID is not set, using Platform Managed Key for VM creation"
			$result=az vm create `
				--resource-group $rg `
				--name $vmname `
				--location $location `
				--image ${imagename}:${imageversion} `
				--public-ip-sku Standard `
				--admin-username $adminusername `
				--ssh-key-values $publickeypath `
				--security-type ConfidentialVM `
				--os-disk-security-encryption-type $encryptiontype `
				--enable-secure-boot $true `
				--enable-vtpm $true `
				--size Standard_NCC40ads_H100_v5 `
				--os-disk-size-gb $osdisksize `
				--verbose
		} else {
			Write-Host "Disk encryption set ID has been set, using Customer Managed Key for VM creation:"
			$result=az vm create `
				--resource-group $rg `
				--name $vmname `
				--location $location `
				--image ${imagename}:${imageversion} `
				--public-ip-sku Standard `
				--admin-username $adminusername `
				--ssh-key-values $publickeypath `
				--security-type ConfidentialVM `
				--os-disk-security-encryption-type DiskWithVMGuestState `
				--enable-secure-boot $true `
				--enable-vtpm $true `
				--size Standard_NCC40ads_H100_v5 `
				--os-disk-size-gb $osdisksize `
				--os-disk-secure-vm-disk-encryption-set $desid `
				--verbose
		}

		# az vm fail or result being empty
		if ($? -eq $false -or [string]::IsNullOrEmpty($result)) {
			Write-Host "VM creation failed."
			return
		}

	} else {
		Write-Host "A virtual machine with the name $vmname already exists in $rg - please choose a unique name."
		return
	}

	Write-Host $result
	$resultjson = $result | ConvertFrom-Json
	$vmip= $resultjson.publicIpAddress
	$vmsshinfo=$adminusername+"@"+$vmip
	echo $vmsshinfo
	$global:issuccess = "succeeded"
	return
}

#Upload cgpu-onboarding-package.tar.gz to VM and extract it.
function Package-Upload {
	param($vmsshinfo,
		$adminusername,
		$privatekeypath,
		$cgpupackagepath)

	# Test VM connnection.
 	$isConnected=Try-Connect -vmsshinfo $vmsshinfo `
		-privatekeypath $privatekeypath

	if ($isConnected -eq $false) {
		Write-Host "VM connection failed after 50 retries."
		$global:issuccess = "failed"
		return
	}

	Write-Host "VM connection success."

	Write-Host "Starting Package-Upload."
	scp -i $privatekeypath $cgpupackagepath ${vmsshinfo}:/home/${adminusername}
	if ($LASTEXITCODE -ne 0) {
		Write-Host "ERROR: Package upload failed with exit code $LASTEXITCODE."
		$global:issuccess = "failed"
		return
	}
	Write-Host "Finished Package-Upload."
	Write-Host "Starting extracting package."
	Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "tar -zxvf cgpu-onboarding-package.tar.gz 2>&1;" | Out-Host
	if ($global:issuccess -eq "failed") { return }
	Write-Host "Finished extracting package."
	$global:issuccess = "succeeded"
}

function Update-Kernel {
    param($vmsshinfo, $privatekeypath, [string]$enablesnapshot, [switch]$enableproposed)

    # Test VM connection.
    $isConnected = Try-Connect -vmsshinfo $vmsshinfo -privatekeypath $privatekeypath
    if ($isConnected -eq $false) {
        Write-Host "VM connection failed after 50 retries."
        $global:issuccess = "failed"
        return
    }
    Write-Host "VM connection success."
    Write-Host "Start update kernel"
    Run-SSH-Command -privatekeypath $privatekeypath `
        -vmsshinfo $vmsshinfo `
        -command "cd cgpu-onboarding-package && sudo bash step-0-prepare-kernel.sh $additionalParams --no-reboot 2>&1;" | Out-Host
    if ($global:issuccess -eq "failed") { return }
    Write-Host "Finished update kernel."
    Run-SSH-Command -privatekeypath $privatekeypath `
        -vmsshinfo $vmsshinfo `
        -command "sudo shutdown -r +1 2>&1;" | Out-Host
    if ($global:issuccess -eq "failed") { return }
    Write-Host "Reboot scheduled in one minute..."
    Start-Sleep -Seconds 120

    $global:issuccess = "succeeded"
}

# Install Gpu driver.
function Install-GPU-Driver {
	param($vmsshinfo,
		$privatekeypath)

	# Test VM connnection.
 	$isConnected=Try-Connect -vmsshinfo $vmsshinfo `
		-privatekeypath $privatekeypath 

	if ($isConnected -eq $false) {
		Write-Host "VM connection failed after 50 retries."
		$global:issuccess = "failed"
		return
	} 
	Write-Host "VM connection success."

	Start-sleep -Seconds 15

	Write-Host "Start GPU Driver install."
	Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "cd cgpu-onboarding-package && sudo bash step-1-install-gpu-driver.sh 2>&1;" | Out-Host
	if ($global:issuccess -eq "failed") { return }
	Write-Host "Finished install driver."
	$global:issuccess = "succeeded"
}

# Attestation GPU.
function Attestation {
	param($vmsshinfo,
		$privatekeypath)

	# Test VM connnection.
 	$isConnected=Try-Connect -vmsshinfo $vmsshinfo `
		-privatekeypath $privatekeypath

	if ($isConnected -eq $false) {
		Write-Host "VM connection failed after 50 retries."
		$global:issuccess = "failed"
		return
	}
	Write-Host "VM connection success."

	Write-Host "Start installing attestation package - this may take up to 5 minutes."
	"" | Out-File -FilePath ".\logs\$logpath\attestation.log"
	Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "cd cgpu-onboarding-package && sudo bash step-2-attestation.sh 2>&1;" `
		-logfile ".\logs\$logpath\attestation.log" | Out-Host
	if ($global:issuccess -eq "failed") { return }

	Write-Host "Finished attestation."
	$global:issuccess = "succeeded"
}

# Install GPU Tools
function Install-GPU-Tools {
	param($vmsshinfo,
		$privatekeypath)

	# Test VM connnection.
 	$isConnected=Try-Connect -vmsshinfo $vmsshinfo `
		-privatekeypath $privatekeypath 

	if ($isConnected -eq $false) {
		Write-Host "VM connection failed after 50 retries."
		$global:issuccess = "failed"
		return
	} 
	Write-Host "VM connection success."

	Write-Host "Start install gpu tools."
	Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "cd cgpu-onboarding-package && sudo bash step-3-install-gpu-tools.sh 2>&1;" | Out-Host
	if ($global:issuccess -eq "failed") { return }
	Write-Host "Finish install gpu tools."
	$global:issuccess = "succeeded"
}

# Enable GPU verifier service
function Enable-GPU-Verifier-Service {
	param($vmsshinfo,
		$privatekeypath)

	# Test VM connnection.
 	$isConnected=Try-Connect -vmsshinfo $vmsshinfo `
		-privatekeypath $privatekeypath 

	if ($isConnected -eq $false) {
		Write-Host "VM connection failed after 50 retries."
		$global:issuccess = "failed"
		return
	} 
	Write-Host "VM connection success."

	Write-Host "Start enabling local GPU attestation verifier HTTP service."
	Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "cd cgpu-onboarding-package && sudo bash utilities-install-local-gpu-verfier-service.sh 2>&1;" `
		-logfile ".\logs\$logpath\attestation.log" | Out-Host
	if ($global:issuccess -eq "failed") { return }
	Write-Host "Finished enabling local GPU attestation verifier HTTP service."
	$global:issuccess = "succeeded"
}

# Run a command on the VM over SSH with keepalive options.
function Run-SSH-Command {
	param(
		$privatekeypath,
		$vmsshinfo,
		$command,
		$logfile
	)

	if ($logfile) {
		ssh -i $privatekeypath `
			-o "ServerAliveInterval 60" `
			-o "ServerAliveCountMax 10" `
			$vmsshinfo `
			$command 2>&1 | Tee-Object -FilePath $logfile -Append -ErrorAction Stop
	} else {
		ssh -i $privatekeypath `
			-o "ServerAliveInterval 60" `
			-o "ServerAliveCountMax 10" `
			$vmsshinfo `
			$command 2>&1
	}
	$sshExitCode = $LASTEXITCODE
	if ($sshExitCode -ne 0) {
		$global:issuccess = "failed"
		Write-Host "ERROR: SSH command on ${vmsshinfo} failed with exit code $sshExitCode."
	}
}

# Try to connect to VM with given SSH info with maximum retry of 50 times.
function Try-Connect {
	param($vmsshinfo,
		$privatekeypath)

	$connectionoutput="notconnected"
	$maxretrycount=50
	Write-Host "VM SSH info: ${vmsshinfo}"
	Write-Host $vmsshinfo
	Write-Host "Private key path: ${privatekeypath}"
	Write-Host $privatekeypath

	$currentRetry=0
	while ($connectionoutput -ne "connected" -and $currentRetry -lt $maxretrycount)
	{
		Write-Host "Trying to connect";
		$connectionoutput=ssh -n -i ${privatekeypath} `
			-o "StrictHostKeyChecking no" `
			-o "BatchMode yes" `
			-o "ConnectTimeout 10" `
			${vmsshinfo} "bash -c 'echo connected'"		
		Write-Host $connectionoutput
		if ($LASTEXITCODE -eq 0 -and $connectionoutput -eq "connected") {
			$global:issuccess = "succeeded"
			return $true
		}
		Start-sleep -Seconds 1
		$currentRetry++
	}
	$global:issuccess = "failed"
	return $false
}

function Validation {
	param($vmsshinfo,
			$privatekeypath)
	$global:issuccess = "succeeded"
	Write-Host "Started C-GPU capable validation."

	$securebootstate=$(Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "mokutil --sb-state;")
	if ($securebootstate -ne "SecureBoot enabled")
	{
		$global:issuccess="failed"
		Write-Host "Failed: secure boot state validation. Current secure boot state: ${securebootstate}"
	}
	else
	{
		Write-Host "Passed: secure boot state validation. Current secure boot state: ${securebootstate}"
	}

	$ccretrieve=$(Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "nvidia-smi conf-compute -f;")
	if ($ccretrieve -notcontains "CC status: ON")
	{
		$global:issuccess="failed"
		Write-Host "Failed: Confidential Compute retrieve validation. Current Confidential Compute retrieve state: ${ccretrieve}"
	}
	else 
	{
		Write-Host "Passed: Confidential Compute mode validation passed. Current Confidential Compute retrieve state: ${ccretrieve}"
	}

	$ccenvironment=$(Run-SSH-Command -privatekeypath $privatekeypath `
		-vmsshinfo $vmsshinfo `
		-command "nvidia-smi conf-compute -e;")
	if ($ccenvironment -ne "CC Environment: PRODUCTION")
	{
		$global:issuccess="failed"
		Write-Host "Failed: Confidential Compute environment validation. Current Confidential Compute environment state: ${ccenvironment}"
	}
	else
	{
		Write-Host "Passed: Confidential Compute environment validation. Current Confidential Compute environment: ${ccenvironment}"
	}

	$attestationsuccessstr="GPU Attestation is Successful."
	if (Select-String -Path ".\logs\$logpath\attestation.log" -Pattern $attestationsuccessstr)
	{
		Write-Host "Passed: Attestation validation passed."
	}
	else
	{
		$global:issuccess = "failed"
		Write-Host "Failed: Attestation validation failed."
	}

	Write-Host "Finished C-GPU capable validation."
}
