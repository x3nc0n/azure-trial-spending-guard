Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-GuardStateNetwork {
    param([object]$StateStore)
    if (-not $StateStore -or -not $StateStore.psobject.Properties['properties'] -or -not $StateStore.properties -or
        -not $StateStore.properties.psobject.Properties['publicNetworkAccess'] -or
        $StateStore.properties.publicNetworkAccess -ne 'Enabled') {
        throw 'STATE_NETWORK_BLOCKED: installed state storage publicNetworkAccess is not Enabled. This cloud worker cannot use private-only storage. Guard is NOT operational; do not weaken inherited settings. Private worker/network architecture is not included.'
    }
}

function Assert-GuardConfig {
    param([hashtable]$Config)
    foreach ($key in @('SubscriptionId', 'ControllerResourceGroup', 'BudgetName', 'StorageAccount', 'ScopeResourceGroup', 'BudgetAmount', 'WarningPercent', 'EscalationPercent', 'StopPercent', 'DeletePercent', 'DryRun', 'DestructiveArmed', 'CutoffUtc')) {
        if (-not $Config.ContainsKey($key)) { throw "Missing configuration: $key" }
    }
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($Config.SubscriptionId, [ref]$parsed)) { throw 'Invalid subscription ID' }
    if ($Config.BudgetAmount -le 0) { throw 'Budget must be positive' }
    $previous = 0
    foreach ($key in @('WarningPercent', 'EscalationPercent', 'StopPercent', 'DeletePercent')) {
        $value = [double]$Config[$key]
        if ([double]::IsNaN($value) -or $value -le $previous -or $value -gt 100) { throw 'Thresholds must increase, within (0,100]' }
        $previous = $value
    }
    if ($Config.DryRun -isnot [bool] -or $Config.DestructiveArmed -isnot [bool]) { throw 'Arming flags must be booleans' }
    foreach ($key in @('ControllerResourceGroup', 'BudgetName', 'StorageAccount')) {
        if ([string]::IsNullOrWhiteSpace($Config[$key])) { throw "Empty configuration: $key" }
    }
    if ($Config.ScopeResourceGroup -and $Config.ScopeResourceGroup -ieq $Config.ControllerResourceGroup) { throw 'Workload scope must exclude controller' }
    foreach ($key in @('CutoffUtc')) {
        if ($Config[$key]) {
            if ($Config[$key] -notmatch 'Z$') { throw "$key must use UTC Z notation" }
            [void][datetimeoffset]::Parse($Config[$key])
        }
    }
}

function Get-GuardLevel {
    param([hashtable]$Config, [object]$Budget, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    Assert-GuardConfig $Config
    $p = $Budget.properties
    if ($p.psobject.Properties['filter'] -and $p.filter -and @($p.filter.psobject.Properties).Count) { throw 'Filtered budget rejected: guard requires full subscription costs' }
    if ($p.psobject.Properties['filters'] -and $p.filters -and @($p.filters.psobject.Properties).Count) { throw 'Filtered budget rejected: guard requires full subscription costs' }
    if ($p.category -ne 'Cost' -or $p.timeGrain -ne 'Monthly' -or [decimal]$p.amount -ne [decimal]$Config.BudgetAmount) { throw 'Budget configuration mismatch' }
    if ($Now -lt [datetimeoffset]::Parse($p.timePeriod.startDate) -or $Now -ge [datetimeoffset]::Parse($p.timePeriod.endDate)) { throw 'Budget inactive or expired' }
    if ($null -eq $p.currentSpend -or $null -eq $p.currentSpend.amount -or [string]::IsNullOrWhiteSpace($p.currentSpend.unit)) { throw 'Cost data not ready; no financial cap can be inferred' }
    $amount = 0.0
    if (-not [double]::TryParse([string]$p.currentSpend.amount, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$amount) -or [double]::IsNaN($amount) -or [double]::IsInfinity($amount) -or $amount -lt 0) { throw 'Invalid spend amount' }
    $percent = $amount / [double]$Config.BudgetAmount * 100
    $level = 0
    $index = 0
    foreach ($key in @('WarningPercent', 'EscalationPercent', 'StopPercent', 'DeletePercent')) {
        $index++
        if ($percent -ge $Config[$key]) { $level = $index }
    }
    return $level
}

function Get-GuardAction {
    param([hashtable]$Config, [int]$Level)
    if ($Level -lt 0 -or $Level -gt 4) { throw 'Invalid trip level' }
    if ($Level -ge 4 -and $Config.DestructiveArmed) { return 'DeleteResourceGroups' }
    if ($Level -ge 3) { return 'Stop' }
    return 'Observe'
}

function Assert-GuardTarget {
    param([hashtable]$Config, [string]$Id)
    if ($Id -match '[\\%?#]' -or @($Id.Split('/') | Where-Object { $_ -in @('.', '..') }).Count) { throw "Noncanonical target rejected: $Id" }
    $root = "/subscriptions/$($Config.SubscriptionId)/resourceGroups/"
    if (-not $Id.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "Out-of-subscription target rejected: $Id" }
    $group = $Id.Substring($root.Length).Split('/')[0]
    if (-not $group -or $group -ieq $Config.ControllerResourceGroup) { throw "Controller/invalid target rejected: $Id" }
    if ($Config.ScopeResourceGroup -and $group -ine $Config.ScopeResourceGroup) { throw "Out-of-scope target rejected: $Id" }
}

function Get-GuardStopRequest {
    param([hashtable]$Config, [object]$Resource)
    Assert-GuardTarget $Config $Resource.id
    switch ($Resource.type.ToLowerInvariant()) {
        'microsoft.compute/virtualmachines' { return "$($Resource.id)/deallocate?api-version=2024-07-01" }
        'microsoft.compute/virtualmachinescalesets' {
            if (-not $Resource.psobject.Properties['properties'] -or -not $Resource.properties -or -not $Resource.properties.psobject.Properties['orchestrationMode']) { throw 'VMSS orchestration mode missing; hydrate resource before planning' }
            switch ($Resource.properties.orchestrationMode) {
                'Uniform' { return "$($Resource.id)/deallocate?api-version=2024-07-01" }
                'Flexible' { return $null }
                default { throw 'Unknown VMSS orchestration mode; refusing wrapper deallocation' }
            }
        }
        'microsoft.web/sites' { return "$($Resource.id)/stop?api-version=2023-12-01" }
        default { return $null }
    }
}

function Invoke-GuardPlan {
    param([hashtable]$Config, [int]$Level, [object[]]$Groups, [scriptblock]$ListResources, [scriptblock]$Execute)
    $action = Get-GuardAction $Config $Level
    if ($action -eq 'Observe') { return }
    foreach ($group in $Groups) {
        if ($group.name -ieq $Config.ControllerResourceGroup) { continue }
        Assert-GuardTarget $Config $group.id
        if ($action -eq 'DeleteResourceGroups') {
            & $Execute 'DELETE' "$($group.id)?api-version=2022-09-01" $Config.DryRun
        } else {
            foreach ($resource in (& $ListResources $group.id)) {
                $request = Get-GuardStopRequest $Config $resource
                if ($request) { & $Execute 'POST' $request $Config.DryRun }
                elseif ($resource.type -ieq 'Microsoft.Compute/virtualMachineScaleSets') { Write-Warning "Flexible VMSS wrapper skipped; member VMs must be in normal VM inventory/scope: $($resource.id)" }
                else { Write-Warning "Residual spend possible; unsupported stop type $($resource.type): $($resource.id)" }
            }
        }
    }
}
