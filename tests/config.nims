--path:"../src"

# Every test in this directory is compiled with the same allocator flag CI and
# the sanitizer builds use. It lives here, not in the workflow, so `nimble test`
# and CI run the same compile.
--define:useMalloc
