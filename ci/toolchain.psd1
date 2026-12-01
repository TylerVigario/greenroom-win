# The exact version of every PowerShell module the checks and the release run, in one place.
#
# CI installs these (.github/actions/setup, and the release), and ci/check.ps1 refuses to
# run a phase on any other version. A floor would let the rule set the gate enforces move
# under a green tree with no commit in between; an exact version is what was reviewed.
# PowerShell Gallery versions are immutable, so the version alone fixes the bytes.
#
# Bump a version here and nowhere else.
@{
    Modules = @{
        'Pester'                             = '5.9.1'
        'PSScriptAnalyzer'                   = '1.25.0'
        'Microsoft.PowerShell.PSResourceGet' = '1.3.1'
    }
}
