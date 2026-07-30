Do not update lemurs version unless the user asks for it. Create a new git tag when lemurs version is updated with annotation and brief message what has been included after previous tag. The version is stored in `LEMURS_VERSION` variable in `/bin/lemurs` file and is tested in `/tests/run.sh` file.

Do not use an installed `lemurs mort` or `lemurs julien` to implement changes to Lemurs' own provider decoding, autonomous execution, result parsing, run streaming or following, or lock and cleanup control paths. Complete those control-plane changes directly and verify the source build. Lemurs may be used for unrelated work in this repository only after the installed build has been updated to a verified revision.

For implementation tasks, run focused local checks with `TEST_FILTER="…"` and `bash tests/run.sh`, then commit only the task's changes once the snapshot is clean. Never include unrelated user edits in the commit. If unrelated edits prevent a clean snapshot, stop and report the blocker.

Never publish directly from `master`; create or use a descriptive non-master feature branch. After committing, run the full suite with:

```bash
GH_CONFIG_DIR="$HOME/.config/gh-personal" \
  bash tests/remote.sh --push
```

Keep the work GitHub account as the normal `gh` profile. Use the isolated personal profile only for this repository's remote tests. Treat `--push` as standing authorization for a normal, non-force update of the same-named feature branch. Never amend published history or force-push.

Remote tests cover only a clean committed snapshot. Await the exact dispatched GitHub Actions run and require its successful result before claiming full-suite verification. If the run fails, fix the issue in a new commit, publish normally, and rerun the full suite.

Explicit user instructions may opt out of committing, publishing, or remote verification.
