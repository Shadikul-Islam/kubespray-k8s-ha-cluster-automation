# PSScriptAnalyzer settings: Invoke-ScriptAnalyzer -Path scripts -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
@{
    # New-LabVMs.ps1 is an interactive console script: Write-Host progress output is intended.
    ExcludeRules = @('PSAvoidUsingWriteHost')
}
