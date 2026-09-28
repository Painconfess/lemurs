Do not update lemurs version unless the user asks for it. Create a new git tag when lemurs version is updated with annotation and brief message what has been included after previous tag. The version is stored in `LEMURS_VERSION` variable in `/bin/lemurs` file and is tested in `/tests/run.sh` file.

Do not use an installed `lemurs mort` or `lemurs julien` to implement changes to Lemurs' own provider decoding, autonomous execution, result parsing, run streaming or following, or lock and cleanup control paths. Complete those control-plane changes directly and verify the source build. Lemurs may be used for unrelated work in this repository only after the installed build has been updated to a verified revision.

For implementation tasks, run focused local checks with `TEST_FILTER="…"` and `bash tests/run.sh`, then commit only the task's changes once the snapshot is clean. Never include unrelated user edits in the commit. If unrelated edits prevent a clean snapshot, stop and report the blocker.

Never publish directly from `master`; create or use a descriptive non-master feature branch. After committing, push the branch and create a pull request against the development base (`master` for stable v2, `v3-beta` for v3 beta). Do not manually dispatch the full suite; the pull request runs it.

```bash
GH_CONFIG_DIR="$HOME/.config/gh-personal" \
  gh pr create --base master --fill
```

Keep the work GitHub account as the normal `gh` profile. Use the isolated personal profile for this repository's pull request commands. Pushing the same-named feature branch normally is standing authorization; never amend published history or force-push.

Await the exact pull request's checks. If they fail, fix the issue in a new commit and push normally so the pull request reruns them. Once all checks pass, merge the pull request without waiting for user confirmation, delete its feature branch locally and remotely, switch to the development base, and pull the merged commit with `git pull --ff-only`. Keep GitHub's automatic deletion of merged head branches enabled. Do not claim full-suite verification until the pull request checks succeed.

Explicit user instructions may opt out of committing, publishing, pull request creation or merging, or remote verification.

Develop v3 through feature branches targeting `v3-beta`. Keep stable v2 on `master`. Beta delivery never merges a user feature PR automatically; the merge instruction above applies to development of Lemurs itself.
