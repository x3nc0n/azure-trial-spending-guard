# The budget webhook is a wake-up signal only. Never trust its body or log its bearer URL.
param([object]$WebhookData)
__CORE__

$encodedConfig = Get-AutomationVariable -Name 'GuardConfig'
$configObject = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encodedConfig)) | ConvertFrom-Json
$config = @{}
$configObject.psobject.Properties | ForEach-Object {
    $config[$_.Name] = if ($_.Value -is [datetime]) { $_.Value.ToUniversalTime().ToString('o') } else { $_.Value }
}
Assert-GuardConfig $config
$arm = 'https://management.azure.com'
$tokens = @{}
$leaseId = $null
$leaseAcquired = $false
$blob = "https://$($config.StorageAccount).blob.core.windows.net/guard/trip.json"

function Get-GuardToken {
    param([string]$Audience)
    if (-not $tokens.ContainsKey($Audience) -or [datetimeoffset]::UtcNow -ge $tokens[$Audience].RefreshAt) {
        $uri = "$($env:IDENTITY_ENDPOINT)?resource=$([uri]::EscapeDataString($Audience))&api-version=2019-08-01"
        $token = Invoke-RestMethod -Uri $uri -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER; Metadata = 'true' } -TimeoutSec 30
        $tokens[$Audience] = @{ Value = $token.access_token; RefreshAt = [datetimeoffset]::UtcNow.AddMinutes(5) }
    }
    return $tokens[$Audience].Value
}

function Invoke-GuardHttp {
    param([string]$Method, [string]$Uri, [string]$Audience = 'https://management.azure.com/', [hashtable]$Headers = @{}, [string]$Body = '', [int[]]$Expected = @(200, 201, 202, 204))
    $requestHeaders = @{ Authorization = "Bearer $(Get-GuardToken $Audience)" }
    foreach ($key in $Headers.Keys) { $requestHeaders[$key] = $Headers[$key] }
    try {
        $args = @{ Method = $Method; Uri = $Uri; Headers = $requestHeaders; UseBasicParsing = $true; ErrorAction = 'Stop'; TimeoutSec = 30 }
        if ($Body -ne '') { $args.Body = [Text.Encoding]::UTF8.GetBytes($Body); $args.ContentType = 'application/json' }
        $response = Invoke-WebRequest @args
        if ([int]$response.StatusCode -notin $Expected) { throw "Unexpected HTTP status $($response.StatusCode)" }
        return $response
    } catch {
        if ($_.Exception.psobject.Properties['Response'] -and $_.Exception.Response -and [int]$_.Exception.Response.StatusCode -in $Expected) { return $_.Exception.Response }
        throw
    }
}

function Invoke-Blob {
    param([string]$Method, [string]$Suffix = '', [hashtable]$Headers = @{}, [string]$Body = '', [int[]]$Expected = @(200, 201, 202))
    $Headers['x-ms-version'] = '2023-11-03'
    $Headers['x-ms-date'] = [datetime]::UtcNow.ToString('R')
    return Invoke-GuardHttp $Method "$blob$Suffix" 'https://storage.azure.com/' $Headers $Body $Expected
}

function Renew-GuardLease {
    [void](Invoke-Blob 'PUT' '?comp=lease' @{ 'x-ms-lease-action' = 'renew'; 'x-ms-lease-id' = $leaseId })
}

function Get-ArmList {
    param([string]$Path)
    $next = "$arm$Path"
    while ($next) {
        if (-not $next.StartsWith("$arm/", [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected ARM pagination origin' }
        Renew-GuardLease
        $data = (Invoke-GuardHttp 'GET' $next).Content | ConvertFrom-Json
        $data.value
        $next = if ($data.psobject.Properties['nextLink']) { $data.nextLink } else { $null }
    }
}

function Save-GuardState {
    [void](Invoke-Blob 'PUT' '' @{ 'x-ms-blob-type' = 'BlockBlob'; 'x-ms-lease-id' = $leaseId } ($state | ConvertTo-Json -Depth 20 -Compress))
}

function Get-GuardResources {
    param([string]$GroupId)
    foreach ($resource in @(Get-ArmList "$GroupId/resources?api-version=2021-04-01")) {
        if ($resource.type -ieq 'Microsoft.Compute/virtualMachineScaleSets') {
            Assert-GuardTarget $config $resource.id
            Renew-GuardLease
            $detail = (Invoke-GuardHttp 'GET' "$arm$($resource.id)?api-version=2024-07-01").Content | ConvertFrom-Json
            if ($detail.id -ine $resource.id -or $detail.type -ine $resource.type) { throw 'Hydrated VMSS does not match inventory target' }
            $detail
        } else { $resource }
    }
}

try {
    # Conditional creation plus a renewable finite lease prevents overlapping deliveries from racing state writes.
    [void](Invoke-Blob 'PUT' '' @{ 'x-ms-blob-type' = 'BlockBlob'; 'If-None-Match' = '*' } '{"version":1,"level":0,"outcomes":[]}' @(201, 412))
    $leaseId = [guid]::NewGuid().ToString()
    [void](Invoke-Blob 'PUT' '?comp=lease' @{ 'x-ms-lease-action' = 'acquire'; 'x-ms-lease-duration' = '60'; 'x-ms-proposed-lease-id' = $leaseId })
    $leaseAcquired = $true
    $state = (Invoke-Blob 'GET').Content | ConvertFrom-Json
    if ($state.version -ne 1 -or $state.level -notin 0,1,2,3,4) { throw 'Invalid persistent trip state' }
    $costError = $null
    $observed = 0
    try {
        $budget = (Invoke-GuardHttp 'GET' "$arm/subscriptions/$($config.SubscriptionId)/providers/Microsoft.Consumption/budgets/$($config.BudgetName)?api-version=2024-08-01").Content | ConvertFrom-Json
        $observed = Get-GuardLevel $config $budget
    } catch {
        $costError = $_
        Write-Warning "Authoritative budget check failed: $($_.Exception.Message)"
    }
    if ($config.CutoffUtc -and [datetimeoffset]::UtcNow -ge [datetimeoffset]::Parse($config.CutoffUtc)) { $observed = 4 }
    $state.level = [Math]::Max([int]$state.level, $observed)
    $state | Add-Member -Force NoteProperty checkedAtUtc ([datetime]::UtcNow.ToString('o'))
    $state | Add-Member -Force NoteProperty dryRun $config.DryRun
    $state.outcomes = @()
    Save-GuardState
    if ($state.level -eq 4 -and -not $config.DestructiveArmed) { Write-Warning 'Destructive tier latched but unarmed: only supported stop actions will run.' }
    $scope = "/subscriptions/$($config.SubscriptionId)"
    $groups = if ($config.ScopeResourceGroup) {
        @([pscustomobject]@{ name = $config.ScopeResourceGroup; id = "$scope/resourceGroups/$($config.ScopeResourceGroup)" })
    } elseif ($state.level -ge 3) { @(Get-ArmList "$scope/resourcegroups?api-version=2022-09-01") } else { @() }
    $execute = {
        param($method, $path, $dryRun)
        Renew-GuardLease
        if ($dryRun) {
            $state.outcomes += [pscustomobject]@{ target = $path; status = 'WouldExecute'; method = $method }
            Save-GuardState
            Write-Output "DryRun $method $path"
            return
        }
        try {
            $expected = if ($method -eq 'DELETE') { @(200,201,202,204,404) } else { @(200,201,202,204) }
            $response = Invoke-GuardHttp $method "$arm$path" 'https://management.azure.com/' @{} '' $expected
            $asyncOperation = $response.Headers['Azure-AsyncOperation']
            $pollUri = $asyncOperation
            if (-not $pollUri) { $pollUri = $response.Headers['Location'] }
            if ([int]$response.StatusCode -eq 202 -and -not $pollUri) { throw 'Accepted without operation monitor; completion unverified' }
            if ($pollUri) {
                if (-not $pollUri.StartsWith("$arm/", [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected operation monitor origin' }
                $completed = $false
                for ($i = 0; $i -lt 120; $i++) {
                    Start-Sleep -Seconds 10
                    Renew-GuardLease
                    $poll = Invoke-GuardHttp 'GET' $pollUri
                    $result = if ($poll.Content) { $poll.Content | ConvertFrom-Json } else { $null }
                    $status = if ($result -and $result.psobject.Properties['status']) { $result.status } else { '' }
                    if ($asyncOperation -and -not $status) { throw 'Async operation monitor omitted required status; completion unverified' }
                    if ($status -in @('Failed', 'Canceled', 'Cancelled')) { throw "Operation $status" }
                    if ($status -eq 'Succeeded' -or (-not $status -and [int]$poll.StatusCode -in @(200,204))) { $completed = $true; break }
                }
                if (-not $completed) { throw 'Operation timeout; next scheduled job will reassert trip' }
            }
            $state.outcomes += [pscustomobject]@{ target = $path; status = 'Completed'; method = $method }
        } catch {
            $state.outcomes += [pscustomobject]@{ target = $path; status = 'Failed'; method = $method; error = $_.Exception.Message }
            Write-Warning "Action failed for $path : $($_.Exception.Message)"
        }
        Save-GuardState
    }
    Invoke-GuardPlan $config $state.level $groups { param($id) @(Get-GuardResources $id) } $execute
    Write-Output ($state | ConvertTo-Json -Depth 20 -Compress)
    if (@($state.outcomes | Where-Object status -eq 'Failed').Count) { throw 'One or more actions failed. Inspect persisted outcomes; hourly schedule retries.' }
    if ($costError) { throw $costError }
} finally {
    if ($leaseAcquired) {
        # A failed acquisition must not release another job's lease.
        [void](Invoke-Blob 'PUT' '?comp=lease' @{ 'x-ms-lease-action' = 'release'; 'x-ms-lease-id' = $leaseId })
    }
}
