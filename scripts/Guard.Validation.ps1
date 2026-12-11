function Test-GuardArmAbsence {
    param([string]$Message)
    if ($Message -match 'AADSTS|Authentication|AuthorizationFailed|SubscriptionNotFound|TenantNotFound|TokenExpired|InvalidGrant|az login') { return $false }
    $codes = 'ResourceNotFound|ResourceGroupNotFound|ParentResourceNotFound|DeploymentNotFound|PolicyDefinitionNotFound|PolicySetDefinitionNotFound|PolicyAssignmentNotFound|RoleDefinitionDoesNotExist|RoleDefinitionNotFound|RoleAssignmentDoesNotExist|RoleAssignmentNotFound|BudgetNotFound|NotFound|404'
    $reportedCodes = [regex]::Matches($Message, '(?i)"code"\s*:\s*"([^"]+)"')
    if ($reportedCodes.Count) {
        return @($reportedCodes | Where-Object { $_.Groups[1].Value -notin $codes.Split('|') }).Count -eq 0
    }
    $cliMessage = $Message -replace '(?s)^Azure CLI failed \([^)]*\):\s*', ''
    return $cliMessage -match ('(?i)^\s*ERROR:\s*\((?:' + $codes + ')\)') -or
        $cliMessage.Trim() -eq 'ERROR: Not Found'
}
