[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][string]$ManifestPath
)
$ErrorActionPreference = 'Stop'
$azureCli = Get-Command az -CommandType Application | Select-Object -First 1 -ExpandProperty Source
$manifest = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
$prefix = $manifest.prefix
if ($manifest.finishedUtc -or $manifest.subscription -ne $SubscriptionId.ToString() -or $prefix -notmatch '^sgv-[0-9a-f]{10}$' -or
    -not @($manifest.checks | Where-Object { $_.name -eq 'ManualDryRunPlan' -and $_.status -in @('ExpectedTier4StopObserved','ExpectedTier4WebAppStopObserved') }).Count) {
    throw 'Disposable stop requires this subscription and a verified validation dry-run manifest'
}
$scope = "/subscriptions/$SubscriptionId"
$groupId = "$scope/resourceGroups/$prefix-workload"
$controllerId = "$scope/resourceGroups/$prefix-controller"
function Az([string[]]$Arguments) {
    $result = & $azureCli @Arguments --subscription $SubscriptionId.ToString() --only-show-errors --output json 2>&1 | Out-String
    if ($LASTEXITCODE) { throw "Disposable stop check failed: $result" }
    if (-not [string]::IsNullOrWhiteSpace($result)) { $result | ConvertFrom-Json }
}
function Get-Arm([string]$Path) { Az @('rest','--method','get','--url',"https://management.azure.com$Path") }
$group = Get-Arm "$groupId`?api-version=2022-09-01"
if ($group.tags.guardValidation -ne $prefix) { throw 'Workload group is not tagged as this disposable validation' }
$accounts = Get-Arm "$controllerId/providers/Microsoft.Automation/automationAccounts?api-version=2023-11-01"
if (@($accounts.value).Count -ne 1) { throw 'Expected exactly one disposable Automation account' }
$account = $accounts.value[0]
$variable = Get-Arm "$($account.id)/variables/GuardConfig?api-version=2023-11-01"
$encoded = $variable.properties.value | ConvertFrom-Json
$config = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)) | ConvertFrom-Json
if ($config.SubscriptionId -ne $SubscriptionId.ToString() -or $config.ScopeResourceGroup -ne "$prefix-workload" -or
    $config.ControllerResourceGroup -ne "$prefix-controller" -or $config.DestructiveArmed -isnot [bool] -or
    $config.DestructiveArmed -or $config.DryRun -isnot [bool] -or -not $config.DryRun) {
    throw 'Installed configuration is not bounded, unarmed validation in dry-run'
}
$roles = @(Az @('role','definition','list','--name',"$prefix workload guard"))
$expectedActions = @('*/read','Microsoft.Compute/virtualMachines/deallocate/action','Microsoft.Compute/virtualMachineScaleSets/deallocate/action','Microsoft.Web/sites/stop/action')
if ($roles.Count -ne 1 -or @($roles[0].permissions).Count -ne 1 -or
    @(Compare-Object @($roles[0].permissions[0].actions) $expectedActions).Count -or
    @($roles[0].permissions[0].dataActions | Where-Object { $_ }).Count) { throw 'Unexpected workload role permissions' }
$assignments = @(Az @('role','assignment','list','--all') | Where-Object principalId -eq $account.identity.principalId)
$workloadAssignments = @($assignments | Where-Object roleDefinitionId -eq $roles[0].id)
if ($workloadAssignments.Count -ne 1 -or $workloadAssignments[0].scope -ne $groupId) {
    throw 'Workload mutation role is not limited to this exact disposable RG'
}
foreach ($assignment in $assignments) {
    if ($assignment.roleDefinitionId -eq $roles[0].id) { continue }
    $isBudgetReader = $assignment.roleDefinitionId -like '*/72fafb9e-0641-4937-9268-a91bfd8191a3' -and $assignment.scope -eq $scope
    $isStateWriter = $assignment.roleDefinitionId -like '*/ba92f5b4-2d11-453d-a403-e96b0029c9fe' -and
        $assignment.scope.StartsWith("$controllerId/", [StringComparison]::OrdinalIgnoreCase)
    if (-not $isBudgetReader -and -not $isStateWriter) { throw 'Unexpected Automation identity assignment' }
}
$sites = @(Az @('resource','list','--resource-group',"$prefix-workload",'--resource-type','Microsoft.Web/sites'))
if ($sites.Count -ne 1 -or -not $sites[0].id.StartsWith("$groupId/providers/Microsoft.Web/sites/sgtest-", [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Expected one task-created disposable Web App'
}
$siteId = $sites[0].id
$before = Get-Arm "$siteId`?api-version=2023-12-01"
if ($before.properties.state -ne 'Running') { throw 'Disposable Web App must be Running to prove an actual transition' }
Az @('rest','--method','post','--url',"https://management.azure.com$siteId/stop?api-version=2023-12-01") | Out-Null
$stopped = $false
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Seconds 2
    $after = Get-Arm "$siteId`?api-version=2023-12-01"
    if ($after.properties.state -eq 'Stopped') { $stopped = $true; break }
}
if (-not $stopped) { throw 'Disposable Web App did not become Stopped' }
@{
    name = 'DisposableWebAppStop'; target = $siteId; before = 'Running'; after = 'Stopped'
    method = 'Operator ARM REST'; workloadRbacBounded = $true; destructiveArmed = $false
    guardDryRunUnchanged = $true; observedUtc = [datetime]::UtcNow.ToString('o')
} | ConvertTo-Json | Set-Content (Join-Path (Split-Path $ManifestPath) 'actual-stop.local.json')
Write-Output 'Disposable Web App Running -> Stopped confirmed. Guard configuration remains dry-run; this was an operator REST probe, not live runbook enforcement.'
