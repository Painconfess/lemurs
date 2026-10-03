Do not update lemurs version unless the user asks for it. Create a new git tag when lemurs version is updated with annotation and brief message what has been included after previous tag. The version is stored in `LEMURS_VERSION` variable in `/bin/lemurs` file and is tested in `/tests/run.sh` file.

Do not use an installed `lemurs mort` or `lemurs julien` to implement changes to Lemurs' own provider decoding, autonomous execution, result parsing, run streaming or following, or lock and cleanup control paths. Complete those control-plane changes directly and verify the source build. Lemurs may be used for unrelated work in this repository only after the installed build has been updated to a verified revision.

For implementation tasks, run focused local checks with `TEST_FILTER="…"` and `bash tests/run.sh`, then commit only the task's changes once the snapshot is clean. Never include unrelated user edits in the commit. If unrelated edits prevent a clean snapshot, stop and report the blocker.

Never publish directly from `master`; create or use a descriptive non-master feature branch. After committing, push the branch and create a pull request against `master`. Do not manually dispatch the full suite; the pull request normally runs it. Keep local checks focused unless the GitHub Actions minute-quota fallback below applies.

```bash
GH_CONFIG_DIR="$HOME/.config/gh-personal" \
  gh pr create --base master --fill
```

Keep the work GitHub account as the normal `gh` profile. Use the isolated personal profile for this repository's pull request commands. Pushing the same-named feature branch normally is standing authorization; never amend published history or force-push.

Await the exact pull request's checks. If they fail because of code or tests, fix the issue in a new commit and push normally so the pull request reruns them. If GitHub explicitly reports that its Actions minute quota is exhausted, run `env -u TEST_FILTER -u TEST_SHARD_INDEX -u TEST_SHARD_COUNT bash tests/run.sh` locally on the clean, exact PR head commit instead. Record the quota evidence, tested commit SHA, command, and result in the PR; rerun the full suite after any subsequent changes. This fallback does not apply to ordinary test failures or other CI errors.

Once all checks pass, or the quota fallback passes with no other failing checks, merge the pull request without waiting for user confirmation, delete its feature branch locally and remotely, switch to `master`, and pull the merged commit with `git pull --ff-only`. Do not bypass branch protection if quota-blocked checks prevent merging; report the blocker. Keep GitHub's automatic deletion of merged head branches enabled. Claim full-suite verification only after the PR checks or the local quota fallback succeeds, and state which supplied the evidence.

Explicit user instructions may opt out of committing, publishing, pull request creation or merging, or remote verification.

Delivery never merges a user feature PR automatically; the merge instruction above applies to development of Lemurs itself.
