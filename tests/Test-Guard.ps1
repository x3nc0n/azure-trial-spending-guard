$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\Guard.Core.ps1"
$script:passed = 0
function Check([string]$Name, [scriptblock]$Test) {
    & $Test
    $script:passed++
    Write-Output "PASS $Name"
}
function Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected '$Expected', got '$Actual'" }
}
function Reject([scriptblock]$Action) {
    $rejected = $false
    try { & $Action } catch { $rejected = $true }
    if (-not $rejected) { throw 'Expected rejection' }
}
$config = @{
    SubscriptionId = '11111111-1111-1111-1111-111111111111'
    ControllerResourceGroup = 'controller'
    ScopeResourceGroup = 'test'
    BudgetName = 'budget'
    StorageAccount = 'guardstate'
    BudgetAmount = 100
    WarningPercent = 50
    EscalationPercent = 70
    StopPercent = 80
    DeletePercent = 90
    DryRun = $true
    DestructiveArmed = $false
    CutoffUtc = ''
}
function Budget($Amount = 95) {
    return [pscustomobject]@{ properties = [pscustomobject]@{
        category = 'Cost'; timeGrain = 'Monthly'; amount = 100
        currentSpend = [pscustomobject]@{ amount = $Amount; unit = 'USD' }
        timePeriod = [pscustomobject]@{ startDate = '2026-01-01T00:00:00Z'; endDate = '2027-01-01T00:00:00Z' }
    } }
}
$now = [datetimeoffset]'2026-12-10T00:00:00Z'
Check 'Readiness rejects installed private-only or unknown state networking' {
    Assert-GuardStateNetwork ([pscustomobject]@{ properties = [pscustomobject]@{ publicNetworkAccess = 'Enabled' } })
    foreach ($store in @($null, [pscustomobject]@{}, [pscustomobject]@{ properties = $null },
        [pscustomobject]@{ properties = [pscustomobject]@{ publicNetworkAccess = 'Disabled' } },
        [pscustomobject]@{ properties = [pscustomobject]@{} })) {
        try { Assert-GuardStateNetwork $store; throw 'Readiness accepted inaccessible or unknown networking' }
        catch { if ($_.Exception.Message -notlike 'STATE_NETWORK_BLOCKED:*') { throw } }
    }
}
Check 'Highest crossed tier wins; boundary is inclusive' {
    Equal (Get-GuardLevel $config (Budget 95) $now) 4
    Equal (Get-GuardLevel $config (Budget 80) $now) 3
    Equal (Get-GuardLevel $config (Budget 70) $now) 2
    Equal (Get-GuardLevel $config (Budget 50) $now) 1
    Equal (Get-GuardLevel $config (Budget 49.99) $now) 0
}
Check 'Invalid, missing, and stale budget data fail closed' {
    foreach ($value in @(-1, 'NaN', 'Infinity', 'not-a-cost', $null)) { Reject { Get-GuardLevel $config (Budget $value) $now } }
    Reject { Get-GuardLevel $config (Budget) ([datetimeoffset]'2028-01-01T00:00:00Z') }
    $b = Budget
    $b.properties.amount = 999
    Reject { Get-GuardLevel $config $b $now }
    $b = Budget
    $b.properties | Add-Member NoteProperty filter ([pscustomobject]@{ dimensions = @{ name = 'ResourceGroupName'; values = @('narrow') } })
    Reject { Get-GuardLevel $config $b $now }
}
Check 'Bad threshold ordering and unsafe booleans rejected' {
    $c = $config.Clone(); $c.StopPercent = 20
    Reject { Assert-GuardConfig $c }
    $c = $config.Clone(); $c.DryRun = 'false'
    Reject { Assert-GuardConfig $c }
}
Check 'Destructive arming distinct from stop and dry-run' {
    Equal (Get-GuardAction $config 4) 'Stop'
    $c = $config.Clone(); $c.DestructiveArmed = $true
    Equal (Get-GuardAction $c 4) 'DeleteResourceGroups'
    Equal (Get-GuardAction $c 3) 'Stop'
}
$root = "/subscriptions/$($config.SubscriptionId)/resourceGroups"
$group = [pscustomobject]@{ name = 'test'; id = "$root/test" }
Check 'Scope bounds exclude controller, other subscriptions and RGs' {
    Assert-GuardTarget $config "$root/test/providers/Microsoft.Compute/virtualMachines/a"
    Reject { Assert-GuardTarget $config "$root/controller" }
    Reject { Assert-GuardTarget $config "$root/test-evil" }
    Reject { Assert-GuardTarget $config '/subscriptions/other/resourceGroups/test' }
    Reject { Assert-GuardTarget $config "$root/test/../../controller" }
}
Check 'Dry-run emits intended calls but carries no live flag; retries use same idempotent target' {
    $calls = [Collections.Generic.List[string]]::new()
    $list = { param($id) [pscustomobject]@{ id = "$id/providers/Microsoft.Compute/virtualMachines/vm"; type = 'Microsoft.Compute/virtualMachines' } }
    $execute = { param($method, $path, $dry) $calls.Add("$method $path $dry") }
    Invoke-GuardPlan $config 3 @($group) $list $execute
    Invoke-GuardPlan $config 3 @($group) $list $execute
    Equal $calls.Count 2
    Equal $calls[0] $calls[1]
    Equal $calls[0] "POST $root/test/providers/Microsoft.Compute/virtualMachines/vm/deallocate?api-version=2024-07-01 True"
}
Check 'Armed cleanup preserves controller and deletes only selected RG' {
    $c = $config.Clone(); $c.DestructiveArmed = $true; $c.DryRun = $false
    $calls = [Collections.Generic.List[string]]::new()
    Invoke-GuardPlan $c 4 @($group, [pscustomobject]@{ name = 'controller'; id = "$root/controller" }) { throw 'Must not enumerate during RG cleanup' } { param($method, $path, $dry) $calls.Add("$method $path $dry") }
    Equal $calls.Count 1
    Equal $calls[0] "DELETE $root/test?api-version=2022-09-01 False"
}
Check 'Uniform VMSS and web supported; unsupported types never get guessed stop APIs' {
    Equal (Get-GuardStopRequest $config ([pscustomobject]@{ id = "$root/test/providers/Microsoft.Compute/virtualMachineScaleSets/v"; type = 'Microsoft.Compute/virtualMachineScaleSets'; properties = [pscustomobject]@{ orchestrationMode = 'Uniform' } })) "$root/test/providers/Microsoft.Compute/virtualMachineScaleSets/v/deallocate?api-version=2024-07-01"
    Equal (Get-GuardStopRequest $config ([pscustomobject]@{ id = "$root/test/providers/Microsoft.Web/sites/app"; type = 'Microsoft.Web/sites' })) "$root/test/providers/Microsoft.Web/sites/app/stop?api-version=2023-12-01"
    Equal (Get-GuardStopRequest $config ([pscustomobject]@{ id = "$root/test/providers/Microsoft.Storage/storageAccounts/a"; type = 'Microsoft.Storage/storageAccounts' })) $null
}
Check 'Flexible wrapper skipped, member VM handled; unknown VMSS mode rejected' {
    $wrapper = [pscustomobject]@{ id = "$root/test/providers/Microsoft.Compute/virtualMachineScaleSets/v"; type = 'Microsoft.Compute/virtualMachineScaleSets'; properties = [pscustomobject]@{ orchestrationMode = 'Flexible' } }
    $member = [pscustomobject]@{ id = "$root/test/providers/Microsoft.Compute/virtualMachines/member"; type = 'Microsoft.Compute/virtualMachines' }
    $calls = [Collections.Generic.List[string]]::new()
    Invoke-GuardPlan $config 3 @($group) { @($wrapper, $member) } { param($method,$path,$dry) $calls.Add($path) }
    Equal $calls.Count 1
    Equal $calls[0] "$($member.id)/deallocate?api-version=2024-07-01"
    Reject { Get-GuardStopRequest $config ([pscustomobject]@{ id = $wrapper.id; type = $wrapper.type }) }
    $wrapper.properties.orchestrationMode = 'Unknown'
    Reject { Get-GuardStopRequest $config $wrapper }
}
Check 'Execution errors propagate; no success-shaped fallback' {
    $c = $config.Clone(); $c.DestructiveArmed = $true
    Reject { Invoke-GuardPlan $c 4 @($group) { @() } { throw 'Locked RG' } }
}
Write-Output "$script:passed behavior checks passed"
