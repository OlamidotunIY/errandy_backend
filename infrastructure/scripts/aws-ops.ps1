param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("ip", "state", "status", "start", "stop", "snapshot", "sync-dns", "region", "instance-id")]
    [string]$Action,

    [string]$TfDir = "infrastructure/terraform",
    [string]$CloudflareEnv = "infrastructure/tls/cloudflare.env"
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
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($val)) { return $null }
    return $val.Trim()
}

function Get-InstanceState($InstanceId, $Region) {
    $state = & aws ec2 describe-instances --instance-ids $InstanceId --region $Region --query "Reservations[0].Instances[0].State.Name" --output text 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($state) -or $state -eq "None") { return "not-found" }
    return $state.Trim()
}

function Get-LivePublicIp($InstanceId, $Region) {
    $ip = & aws ec2 describe-instances --instance-ids $InstanceId --region $Region --query "Reservations[0].Instances[0].PublicIpAddress" --output text 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ip) -or $ip -eq "None") { return "" }
    return $ip.Trim()
}

function Sync-CloudflareDns($PublicIp) {
    if (-not (Test-Path $CloudflareEnv)) {
        Write-Host "=> $CloudflareEnv not found; skipping local Cloudflare DNS sync."
        return
    }
    $cfg = @{}
    Get-Content $CloudflareEnv | ForEach-Object {
        $line = $_.Trim()
        if ($line -and -not $line.StartsWith("#") -and $line.Contains("=")) {
            $parts = $line.Split("=", 2)
            $cfg[$parts[0].Trim()] = $parts[1].Trim().Trim('"').Trim("'")
        }
    }
    $token = $cfg["CF_API_TOKEN"]
    $zoneId = $cfg["CF_ZONE_ID"]
    if (-not $token -or -not $zoneId) { return }
    $records = if ($cfg["CF_RECORDS"]) { $cfg["CF_RECORDS"].Split(",") } else { @("api.errandy.com.ng") }
    $proxied = if ($cfg["CF_PROXIED"] -eq "false") { $false } else { $true }
    $headers = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }

    foreach ($rawName in $records) {
        $recordName = $rawName.Trim()
        if (-not $recordName) { continue }
        try {
            $resp = Invoke-RestMethod -Method Get -Uri "https://api.cloudflare.com/client/v4/zones/$zoneId/dns_records?type=A&name=$recordName" -Headers $headers -ErrorAction Stop
            $existing = $resp.result | Select-Object -First 1
            if ($existing -and $existing.content -eq $PublicIp) { continue }
            $body = @{ type = "A"; name = $recordName; content = $PublicIp; ttl = 1; proxied = $proxied } | ConvertTo-Json
            if ($existing) {
                Invoke-RestMethod -Method Put -Uri "https://api.cloudflare.com/client/v4/zones/$zoneId/dns_records/$($existing.id)" -Headers $headers -Body $body -ErrorAction Stop | Out-Null
            } else {
                Invoke-RestMethod -Method Post -Uri "https://api.cloudflare.com/client/v4/zones/$zoneId/dns_records" -Headers $headers -Body $body -ErrorAction Stop | Out-Null
            }
            Write-Host "=> Synced Cloudflare DNS: $recordName -> $PublicIp"
        } catch {
            Write-Warning "Cloudflare DNS sync failed for ${recordName}: $($_.Exception.Message)"
        }
    }
}

Require-Command "terraform"
Require-Command "aws"

switch ($Action) {
    "instance-id" { $id = Get-TfOutput "instance_id"; if (-not $id) { exit 1 }; Write-Output $id }
    "region" { $r = Get-TfOutput "aws_region"; if (-not $r) { $r = "eu-north-1" }; Write-Output $r }
    "ip" {
        $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) { exit 1 }
        $ip = Get-LivePublicIp $id $r; if (-not $ip) { exit 1 }; Write-Output $ip
    }
    "state" {
        $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) { Write-Output "not-provisioned"; exit 0 }
        Write-Output (Get-InstanceState $id $r)
    }
    "status" {
        $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) { Write-Host "AWS State     : not-provisioned"; exit 0 }
        $state = Get-InstanceState $id $r
        $ip = if ($state -eq "running") { Get-LivePublicIp $id $r } else { "" }
        Write-Host "Instance ID   : $id"
        Write-Host "Region        : $r"
        Write-Host "AWS State     : $state"
        Write-Host "Public IP     : $(if ($ip) { $ip } else { 'none (instance not running)' })"
    }
    "start" {
        $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        if (-not $id) {
            Write-Host "=> Provisioning Errandy AWS infrastructure via Terraform..."
            & terraform "-chdir=$TfDir" init -upgrade
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            & terraform "-chdir=$TfDir" apply -auto-approve
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        } else {
            $state = Get-InstanceState $id $r
            if ($state -eq "stopping") { & aws ec2 wait instance-stopped --instance-ids $id --region $r; $state = "stopped" }
            if ($state -eq "stopped") {
                Write-Host "=> Starting Errandy EC2 instance $id ($r)..."
                & aws ec2 start-instances --instance-ids $id --region $r | Out-Null
                if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
            } elseif ($state -ne "running" -and $state -ne "pending") {
                Write-Error "Unexpected EC2 state '$state' for $id."
                exit 1
            }
        }
        & aws ec2 wait instance-running --instance-ids $id --region $r
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        $ip = ""
        for ($i = 0; $i -lt 24; $i++) { $ip = Get-LivePublicIp $id $r; if ($ip) { break }; Start-Sleep -Seconds 5 }
        if (-not $ip) { Write-Error "Timed out waiting for public IPv4 on $id."; exit 1 }
        Write-Host "=> EC2 Public IP: $ip"
        for ($i = 0; $i -lt 36; $i++) {
            if (Test-NetConnection -ComputerName $ip -Port 22 -InformationLevel Quiet -WarningAction SilentlyContinue) { break }
            Start-Sleep -Seconds 5
        }
        Sync-CloudflareDns $ip
    }
    "stop" {
        $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        if (-not $id -or -not $r) { Write-Error "No EC2 instance found in $TfDir Terraform state."; exit 1 }
        if ((Get-InstanceState $id $r) -eq "stopped") { Write-Host "=> Instance $id is already stopped."; exit 0 }
        & aws ec2 stop-instances --instance-ids $id --region $r | Out-Null
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        & aws ec2 wait instance-stopped --instance-ids $id --region $r
        Write-Host "=> Instance $id stopped. Compute billing is now $0.00/hr."
    }
    "sync-dns" {
        $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        $ip = Get-LivePublicIp $id $r
        if (-not $ip) { Write-Error "Instance $id has no active public IP."; exit 1 }
        Sync-CloudflareDns $ip
    }
    "snapshot" {
        $id = Get-TfOutput "instance_id"; $r = Get-TfOutput "aws_region"
        $volId = (& aws ec2 describe-instances --instance-ids $id --region $r --query "Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId" --output text).Trim()
        $desc = "errandy-k3s-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        $snapId = (& aws ec2 create-snapshot --volume-id $volId --region $r --description $desc --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=$desc},{Key=Project,Value=errandy}]" --query "SnapshotId" --output text).Trim()
        Write-Host "=> Snapshot started: $snapId"
    }
}
