param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("ip", "state", "status", "start", "stop", "snapshot", "region", "instance-id")]
    [string]$Action,

    [string]$TfDir = "infrastructure/terraform"
)

$ErrorActionPreference = "Continue"

function Require-Command($Name) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        Write-Error "Required command '$Name' was not found in PATH."
        exit 1
    }
}

function Get-TfOutput($Key) {
    $val = & terraform "-chdir=$TfDir" output -raw $Key 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($val)) {
        return $null
    }
    return $val.Trim()
}

function Get-InstanceState($InstanceId, $Region) {
    $state = & aws ec2 describe-instances `
        --instance-ids $InstanceId `
        --region $Region `
        --query "Reservations[0].Instances[0].State.Name" `
        --output text 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($state) -or $state -eq "None") {
        return "not-found"
    }
    return $state.Trim()
}

function Get-LivePublicIp($InstanceId, $Region) {
    $ip = & aws ec2 describe-instances `
        --instance-ids $InstanceId `
        --region $Region `
        --query "Reservations[0].Instances[0].PublicIpAddress" `
        --output text 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ip) -or $ip -eq "None") {
        return ""
    }
    return $ip.Trim()
}

Require-Command "terraform"
Require-Command "aws"

switch ($Action) {
    "instance-id" {
        $id = Get-TfOutput "instance_id"
        if (-not $id) { exit 1 }
        Write-Output $id
    }
    "region" {
        $r = Get-TfOutput "aws_region"
        if (-not $r) { $r = "eu-north-1" }
        Write-Output $r
    }
    "ip" {
        $id = Get-TfOutput "instance_id"
        $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) { exit 1 }
        $ip = Get-LivePublicIp $id $r
        if (-not $ip) { exit 1 }
        Write-Output $ip
    }
    "state" {
        $id = Get-TfOutput "instance_id"
        $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) {
            Write-Output "not-provisioned"
            exit 0
        }
        Write-Output (Get-InstanceState $id $r)
    }
    "status" {
        $id = Get-TfOutput "instance_id"
        $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) {
            Write-Host "AWS State     : not-provisioned"
            exit 0
        }
        $state = Get-InstanceState $id $r
        $ip = if ($state -eq "running") { Get-LivePublicIp $id $r } else { "" }
        Write-Host "Instance ID   : $id"
        Write-Host "Region        : $r"
        Write-Host "AWS State     : $state"
        Write-Host "Public IP     : $(if ($ip) { $ip } else { 'none (instance not running)' })"
    }
    "start" {
        $id = Get-TfOutput "instance_id"
        $r = Get-TfOutput "aws_region"

        if (-not $id) {
            Write-Host "=> No AWS instance provisioned yet. Running Terraform init + apply..."
            & terraform "-chdir=$TfDir" init -upgrade
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            & terraform "-chdir=$TfDir" apply -auto-approve
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            $id = Get-TfOutput "instance_id"
            $r = Get-TfOutput "aws_region"
        } else {
            $state = Get-InstanceState $id $r
            if ($state -eq "stopping") {
                Write-Host "=> Instance $id is stopping; waiting for stopped state..."
                & aws ec2 wait instance-stopped --instance-ids $id --region $r
                $state = "stopped"
            }
            if ($state -eq "stopped") {
                Write-Host "=> Starting EC2 instance $id ($r)..."
                & aws ec2 start-instances --instance-ids $id --region $r | Out-Null
                if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            } elseif ($state -ne "running" -and $state -ne "pending") {
                Write-Error "Unexpected EC2 state '$state' for $id. If the instance was terminated, run terraform apply."
                exit 1
            }
        }

        Write-Host "=> Waiting for EC2 instance $id to enter running state..."
        & aws ec2 wait instance-running --instance-ids $id --region $r
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

        $ip = ""
        for ($i = 0; $i -lt 24; $i++) {
            $ip = Get-LivePublicIp $id $r
            if ($ip) { break }
            Start-Sleep -Seconds 5
        }
        if (-not $ip) {
            Write-Error "Timed out waiting for public IPv4 on $id."
            exit 1
        }
        Write-Host "=> EC2 Instance ID: $id ($r)"
        Write-Host "=> EC2 Public IP  : $ip"

        Write-Host "=> Waiting for SSH (port 22) on $ip..."
        for ($i = 0; $i -lt 36; $i++) {
            $tcp = Test-NetConnection -ComputerName $ip -Port 22 -InformationLevel Quiet -WarningAction SilentlyContinue
            if ($tcp) { break }
            Start-Sleep -Seconds 5
        }
    }
    "stop" {
        $id = Get-TfOutput "instance_id"
        $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) {
            Write-Error "No EC2 instance found in $TfDir Terraform state."
            exit 1
        }
        $state = Get-InstanceState $id $r
        if ($state -eq "stopped") {
            Write-Host "=> Instance $id is already stopped ($0/hr compute)."
            exit 0
        }
        Write-Host "=> Stopping EC2 instance $id ($r)..."
        & aws ec2 stop-instances --instance-ids $id --region $r | Out-Null
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        & aws ec2 wait instance-stopped --instance-ids $id --region $r
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        Write-Host "=> Instance $id stopped. Compute billing is now $0.00/hr."
    }
    "snapshot" {
        $id = Get-TfOutput "instance_id"
        $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) {
            Write-Error "No EC2 instance found in $TfDir Terraform state."
            exit 1
        }
        $volId = (& aws ec2 describe-instances --instance-ids $id --region $r --query "Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId" --output text).Trim()
        if (-not $volId -or $volId -eq "None") {
            Write-Error "Could not determine root EBS volume ID for $id."
            exit 1
        }
        $desc = "errandy-k3s-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Write-Host "=> Creating EBS snapshot of $volId ($desc)..."
        $snapId = (& aws ec2 create-snapshot --volume-id $volId --region $r --description $desc `
            --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=$desc},{Key=Project,Value=errandy}]" `
            --query "SnapshotId" --output text).Trim()
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        Write-Host "=> Snapshot started: $snapId"

        $oldSnapsJson = & aws ec2 describe-snapshots --owner-ids self --region $r `
            --filters "Name=tag:Project,Values=errandy" `
            --query "reverse(sort_by(Snapshots, &StartTime))[3:].SnapshotId" --output json
        $oldSnaps = $oldSnapsJson | ConvertFrom-Json
        foreach ($oldId in $oldSnaps) {
            if ($oldId) {
                Write-Host "=> Pruning old EBS snapshot: $oldId"
                & aws ec2 delete-snapshot --snapshot-id $oldId --region $r | Out-Null
            }
        }
    }
}
