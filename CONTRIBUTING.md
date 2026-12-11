# Contributing

pg_helix has one maintainer. Issues and pull requests are welcome.

- **License.** Contributions are accepted under the PostgreSQL License, the license of this project (inbound = outbound). There is no CLA.
- **Pull requests.** Branch from `main` and open a pull request. It merges (squash only) when the required checks pass (`installcheck (16)`, `installcheck (17)`, `installcheck (18)` and `version-check`), the branch is up to date with `main`, and every review conversation is resolved. No approving review is required.
- **Tests.** Run the same script CI runs, once per PostgreSQL version:

  ```sh
  docker run --rm -v "$PWD":/src:ro postgres:17 /src/ci/run-tests.sh
  ```

  It runs the regression tests, the two-session concurrency tests and both examples. If you change an example, update its `.out` file in the same pull request.
- **Released SQL is frozen.** Never edit a released `sql/helix--X.Y.Z.sql`. A new version adds two files: an upgrade script `sql/helix--<old>--<new>.sql` and a full install script `sql/helix--<new>.sql`, both listed in the Makefile's `DATA`. Bump the version in `helix.control`, `version()`, `META.json` (`version`, `provides.helix`) and `CHANGELOG.md`; `sh ci/check-version.sh` checks that they agree. Update the available-versions check in `ci/run-tests.sh` to match. `ci/upgrade-check.sh` upgrades from every released version (its `for from in ...` list) and fails unless the result equals a fresh install; add each new release to that list.
- **No claims without tests.** Do not document a feature, guarantee or benchmark that a test or CI run in this repository does not back.
