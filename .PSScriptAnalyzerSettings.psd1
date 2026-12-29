@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        'PSAvoidUsingWriteHost',
        'PSAvoidUsingEmptyCatchBlock',
        'PSReviewUnusedParameter',
        'PSUseSingularNouns',
        'PSUseApprovedVerbs',
        'PSUseShouldProcessForStateChangingFunctions'
    )
}
