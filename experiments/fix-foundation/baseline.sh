#!/bin/sh
# The studies compare against the compiler before Fix became a primitive.
# This tree is shared by the original df15c06 and its cherry-pick 8b51cfa.
set -eu
tree=fab7df13e5974317cb9a826f608bf2acf981f9e7
git archive "$tree" src test/cases | tar -xf - -C "$1"
