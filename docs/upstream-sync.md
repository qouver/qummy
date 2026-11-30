# Syncing from upstream Mummy

Qummy is a fork of [guzba/mummy](https://github.com/guzba/mummy). Upstream has
not committed since 2026-04-29, so a sync is a no-op today; this procedure
exists so that a real one is a drill rather than an improvisation if upstream
moves again.

Read-only by construction. Nothing here merges, pushes, tags or opens a pull
request. If a step surprises you, stop at step 6 and open an issue.

## Procedure

1. Fetch upstream into a remote-tracking ref, never into a branch:

   ```
   git fetch --no-tags upstream refs/heads/master:refs/remotes/upstream/master
   ```

2. Record both heads and both counts:

   ```
   git rev-parse HEAD refs/remotes/upstream/master
   git merge-base HEAD refs/remotes/upstream/master
   git rev-list --count HEAD..refs/remotes/upstream/master
   git rev-list --count refs/remotes/upstream/master..HEAD
   ```

3. What upstream moved since our merge base:

   ```
   git log --oneline <base>..refs/remotes/upstream/master
   ```

4. Overlap set, remembering our `src/mummy` to `src/qummy` rename:

   ```
   git diff --name-only -M <base> refs/remotes/upstream/master
   git diff --name-only -M <base> HEAD
   ```

   Paths in the first list with `mummy` in them map onto `qummy` in the second.
   A file in both lists is a file where a sync would conflict.

5. Check the overlap-fix sites by hand. They sit in the receive path of
   `src/qummy.nim` and their proof is `tests/test_overlappingrecv.nim` plus
   `tests/mutation_overlappingrecv.sh`; the mutation gate names the line
   numbers, so read them from the script instead of trusting a note. If
   upstream touched the same region, those four `moveMem` calls are the first
   thing to re-verify.

6. Stop. Write the log below. Open an issue proposing the sync; do not create a
   branch and do not touch `main`.

Rollback: none needed. Step 1 only writes a remote-tracking ref.

## Sync log

### 2026-11-30, local `main` `e734c63`, not pushed

```
upstream master : 01deb1ff694988635c7bf0f24f6088a0bdf6db5d
                  2026-04-29  Revert "Update mummy to use nimby to test."
merge base      : 01deb1ff694988635c7bf0f24f6088a0bdf6db5d
behind          : 0
ahead           : 107
```

Overlap set: empty, because upstream has not moved past our fork point. Every
file in that range is ours.

Since the merge base is still upstream's tip, the fork point and upstream's
head are the same commit: no upstream work is waiting, and none of our changes
conflict with it. The next sync becomes real work only when guzba commits again.

### 2026-11-29, local `main` `79c3a00`

```
upstream master : 01deb1ff694988635c7bf0f24f6088a0bdf6db5d
merge base      : 01deb1ff694988635c7bf0f24f6088a0bdf6db5d
behind          : 0
ahead           : 21
diff --stat     : 63 files, 2232 insertions(+), 317 deletions(-)
```

The four overlap-fix sites were present and unchanged in shape; the mutation
gate covers them.
