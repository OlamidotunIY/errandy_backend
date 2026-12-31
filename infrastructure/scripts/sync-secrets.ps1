param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("push", "pull", "list")]
    [string]$Action,

    [Parameter(Mandatory = $true)]
    [string]$Prefix,

    [string]$Region = "eu-north-1",
    [string]$RootDir = ".",
    [string[]]$Files = @()
)

$ErrorActionPreference = "Stop"

if (-not (Get-Command "aws" -ErrorAction SilentlyContinue)) {
    Write-Error "AWS CLI ('aws') was not found in PATH."
    exit 1
}

$Prefix = "/" + $Prefix.Trim("/")
$RootPath = (Resolve-Path $RootDir).Path.TrimEnd("\")
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$SkipDirs = @(
    "node_modules", ".git", "dist", "build", ".dart_tool", ".venv", "__pycache__",
    ".next", ".terraform", "vendor", "coverage", ".gradle", "Pods", ".idea", ".vscode", "cdk.out"
)

$SecretPattern = "(^|\\)\.env($|\.)|infrastructure\\terraform\\terraform\.tfvars$|infrastructure\\tls\\cloudflare\.env$|infrastructure\\tls\\.*\.(pem|key)$|infrastructure\\Firebase\\.*\.json$|infrastructure\\firebase\\.*\.json$|infrastructure\\JWT\\.*\.pem$|android\\app\\google-services\.json$|ios\\Runner\\GoogleService-Info\.plist$|certs\\.*\.(pem|key)$|\.cert\\.*\.(pem|key)$|android\\key\.properties$"

function Find-DefaultSecretFiles([string]$Dir, [int]$BaseLen) {
    $results = New-Object System.Collections.Generic.List[string]
    Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.PSIsContainer) {
            if ($SkipDirs -notcontains $_.Name) {
                foreach ($child in (Find-DefaultSecretFiles $_.FullName $BaseLen)) {
                    $results.Add($child)
                }
            }
        } else {
            $rel = $_.FullName.Substring($BaseLen)
            if ($rel -match $SecretPattern -and $rel -notmatch "\.(example|sample|template)$") {
                $results.Add($rel)
            }
        }
    }
    return $results
}

function Get-AllSsmParameters([string]$PathPrefix, [string]$AwsRegion) {
    $all = @()
    $nextToken = $null
    do {
        $args = @(
            "ssm", "get-parameters-by-path",
            "--path", $PathPrefix,
            "--recursive",
            "--with-decryption",
            "--region", $AwsRegion,
            "--output", "json"
        )
        if ($nextToken) {
            $args += @("--next-token", $nextToken)
        }
        $raw = & aws @args
        if ($LASTEXITCODE -ne 0) {
            throw "aws ssm get-parameters-by-path failed with exit code $LASTEXITCODE"
        }
        $parsed = $raw | ConvertFrom-Json
        if ($parsed.Parameters) {
            $all += $parsed.Parameters
        }
        $nextToken = $parsed.NextToken
    } while ($nextToken)
    return $all
}

switch ($Action) {
    "push" {
        $targets = if ($Files.Count -gt 0) {
            $Files
        } else {
            Find-DefaultSecretFiles $RootPath ($RootPath.Length + 1)
        }

        if ($targets.Count -eq 0) {
            Write-Host "=> No matching secret files found under $RootPath."
            exit 0
        }

        $pushed = 0
        foreach ($relPath in $targets) {
            $normRel = ($relPath -replace "\\", "/").TrimStart("/")
            $fullPath = Join-Path $RootPath ($normRel -replace "/", "\")
            if (-not (Test-Path -LiteralPath $fullPath)) {
                Write-Warning "Skipping missing file: $normRel"
                continue
            }
            $item = Get-Item -LiteralPath $fullPath
            if ($item.Length -eq 0) {
                Write-Host "=> Skipping empty file: $normRel"
                continue
            }
            if ($item.Length -gt 4096) {
                Write-Warning "Skipping $normRel ($($item.Length) bytes exceeds SSM Standard 4096-byte limit)."
                continue
            }

            $paramName = "$Prefix/$normRel"
            $content = [System.IO.File]::ReadAllText($fullPath, [System.Text.Encoding]::UTF8)
            $tmp = [System.IO.Path]::GetTempFileName()
            try {
                [System.IO.File]::WriteAllText($tmp, $content, $Utf8NoBom)
                & aws ssm put-parameter `
                    --name $paramName `
                    --type "SecureString" `
                    --value "file://$tmp" `
                    --overwrite `
                    --region $Region | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    throw "Failed uploading $paramName to SSM Parameter Store."
                }
                Write-Host "=> Pushed $paramName ($($item.Length) bytes)"
                $pushed++
            } finally {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
        }
        Write-Host "=> Done. Pushed $pushed secret file(s) to SSM under $Prefix ($Region)."
    }

    "pull" {
        $params = Get-AllSsmParameters $Prefix $Region
        if ($params.Count -eq 0) {
            Write-Host "=> No parameters found in SSM under $Prefix ($Region)."
            exit 0
        }

        $pulled = 0
        foreach ($p in $params) {
            $name = [string]$p.Name
            if (-not $name.StartsWith("$Prefix/")) { continue }
            $rel = $name.Substring($Prefix.Length + 1)
            $dest = Join-Path $RootPath ($rel -replace "/", "\")
            $parent = Split-Path -Path $dest -Parent
            if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                New-Item -ItemType Directory -Path $parent -Force | Out-Null
            }
            [System.IO.File]::WriteAllText($dest, [string]$p.Value, $Utf8NoBom)
            Write-Host "=> Pulled $rel ($(([System.Text.Encoding]::UTF8.GetByteCount([string]$p.Value))) bytes)"
            $pulled++
        }
        Write-Host "=> Done. Pulled $pulled secret file(s) from SSM $Prefix ($Region)."
    }

    "list" {
        $params = Get-AllSsmParameters $Prefix $Region
        if ($params.Count -eq 0) {
            Write-Host "=> No parameters found in SSM under $Prefix ($Region)."
            exit 0
        }
        foreach ($p in $params) {
            $bytes = [System.Text.Encoding]::UTF8.GetByteCount([string]$p.Value)
            Write-Host "  $($p.Name) ($bytes bytes, v$($p.Version))"
        }
    }
}
