Do not update lemurs version unless the user asks for it. Create a new git tag when lemurs version is updated with annotation and brief message what has been included after previous tag. The version is stored in `LEMURS_VERSION` variable in `/bin/lemurs` file and is tested in `/tests/run.sh` file.

Do not use an installed `lemurs mort` or `lemurs julien` to implement changes to Lemurs' own provider decoding, autonomous execution, result parsing, run streaming or following, or lock and cleanup control paths. Complete those control-plane changes directly and verify the source build. Lemurs may be used for unrelated work in this repository only after the installed build has been updated to a verified revision.

Use `TEST_FILTER="…"` with `bash tests/run.sh` for focused local checks. Use `bash tests/remote.sh` for full-suite verification when the current committed branch is already published, or `bash tests/remote.sh --push` only when explicitly publishing the same-named branch is intended.

Remote tests cover only a clean committed snapshot. Await the exact dispatched GitHub Actions run and its successful result before claiming full-suite verification.
