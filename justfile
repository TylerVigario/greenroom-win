# greenroom-win task runner.
#
# `just check` is the whole gate. CI runs the same phases out of this file, one per job,
# so a red X names the failure -- which is what keeps a green local run and a green pull
# request meaning the same thing. Anything CI enforced that was not reachable from here
# would make the pull request the only place a failure can be found.
#
# Recipes run under pwsh on every platform so there is one dialect rather than two, and
# the gate's logic lives in ci/check.ps1 -- just's shebang recipes require cygpath on
# Windows, which is this repository's whole audience.
#
# The gate needs NOTHING but pwsh and the modules ci/toolchain.psd1 names, at those exact
# versions. It has to stay runnable on a host with no network, which is the situation you
# are in precisely when something is already broken. `just setup` installs those modules,
# cocogitto and the git hooks.

set shell := ["pwsh", "-NoLogo", "-NoProfile", "-Command"]

# Recipe parameters reach recipes as environment variables. `verify` relies on it: a
# subject passed through shell quoting breaks on an apostrophe, because just quotes for
# POSIX (`'\''`) while pwsh escapes by doubling instead.
set export := true

# Show the recipes.
default:
    @just --list --unsorted

# Install what the checks need, at the versions ci/toolchain.psd1 names, and the git hooks.
setup:
    @pwsh -NoProfile -File ./ci/setup.ps1

# Everything CI enforces: manifest, parse, json, static analysis, tests.
check:
    @pwsh -NoProfile -File ./ci/check.ps1

# Validate the module manifest.
manifest:
    @pwsh -NoProfile -File ./ci/check.ps1 -Phase manifest

# Parse every .ps1, .psd1 and .ps1xml.
parse:
    @pwsh -NoProfile -File ./ci/check.ps1 -Phase parse

# Validate every JSON file, including the branch-protection payload.
json:
    @pwsh -NoProfile -File ./ci/check.ps1 -Phase json

# PSScriptAnalyzer, default rules, no settings file.
analyze:
    @pwsh -NoProfile -File ./ci/check.ps1 -Phase analyze

# Pester.
test:
    @pwsh -NoProfile -File ./ci/check.ps1 -Phase test

# The package a release would publish, packed the way the release packs it, into ./out.
package:
    @pwsh -NoProfile -File ./ci/pack.ps1 -OutputDirectory ./out -Validate

# The three below use the cocogitto `just setup` installs into .tools/, the version CI pins:
# a cog of another version can disagree with the gate about the same history. `just check`
# does not need it -- commit tooling is not something you should have to install to find
# out whether the tree is sound.

# Lint a subject the way CI lints a pull request title: `just verify "feat: add a thing"`.
verify subject:
    @./.tools/cog verify $env:subject

# Lint the whole history, as the post-merge check does.
lint:
    @./.tools/cog check

# What the next release would be, and what would be in it. Writes nothing, pushes nothing.
next:
    @./.tools/cog bump --auto --dry-run
    @./.tools/cog changelog
