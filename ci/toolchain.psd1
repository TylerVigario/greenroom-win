# The exact version of every PowerShell module the checks and the release run, in one place.
#
# CI installs these (.github/actions/setup, and the release), `just setup` installs them on
# a working tree, and ci/check.ps1 refuses to run a phase on any other version. A floor
# would let the rule set the gate enforces move under a green tree with no commit in
# between; an exact version is what was reviewed.
# PowerShell Gallery versions are immutable, so the version alone fixes the bytes.
#
# Bump a version here, and for cocogitto also COG_VERSION and COG_SHA256 in the two workflows
# that install it on Linux runners; the Linux digest below is the one they check.
@{
    # cocogitto, for `just setup` and the commit-msg hook. Its releases are not immutable, so
    # each platform's archive is held by its digest as well as its version.
    Tools   = @{
        cocogitto = @{
            Version = '7.0.0'
            Windows = '074f68f05d270da5c0d69d3e234ec362bec4c6e3189c21d1c948d038603655d7'
            Linux   = 'e03938ff2c4c86d71c00c0f3284dbbe95c5ca76fe34a51f33e945c23010d59bb'
        }
    }
    Modules = @{
        'Pester'                             = '5.9.1'
        'PSScriptAnalyzer'                   = '1.25.0'
        'Microsoft.PowerShell.PSResourceGet' = '1.3.1'
    }
}
