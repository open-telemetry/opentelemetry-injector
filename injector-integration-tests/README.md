Injector Integration Tests
==========================

This directory contains integration tests for the injector binary.
The tests in this folder do not use a multi-platform image; instead, an injector binary is build (in a container) per CPU architecture, and then used for testing.
Note that the Zig source code in `src` also contains Zig unit tests.
The integration tests for the DEB and RPM system packages live in [open-telemetry/opentelemetry-packaging](https://github.com/open-telemetry/opentelemetry-packaging).

The available test cases for the injector integration tests are listed in the files `injector-integration-tests/tests/*.tests`.

Usage
-----

* `scripts/test-all.sh` to run all tests.
* `ARCHITECTURES=arm64,amd64 scripts/test-all.sh` to run tests for a subset of CPU architectures.
  Can be combined with `LIBC_FLAVORS` and other flags.
* `LIBC_FLAVORS=glibc,musl scripts/test-all.sh` to run tests for a subset of libc flavors.
  Can be combined with `ARCHITECTURES` and other flags.
* `TEST_SETS=default,nodejs,jvm,sdk-does-not-exist,sdk-cannot-be-accessed` to only run a subset of test sets.
  The test set names are the different `injector-integration-tests/tests/*.tests` files.
  Can be combined with `ARCHITECTURES`, `LIBC_FLAVORS` etc.
* `SKIP_TEST_SETS=ruby-versions scripts/test-all.sh` to run every test set except the listed ones.
  Can be combined with `ARCHITECTURES`, `LIBC_FLAVORS` etc.
* `TEST_CASES="injects NODE_OPTIONS if it is not present" scripts/test-all.sh` to only run test cases whose names _exactly match_ one of the provided strings.
  The test cases are listed in the different test sets, i.e. the `injector-integration-tests/tests/*.tests` files.
  Can be combined with `ARCHITECTURES`, `LIBC_FLAVORS` etc., cannot be combined with `TEST_CASES_CONTAINING`.
* `TEST_CASES_CONTAINING=OTEL_RESOURCE_ATTRIBUTES,OTEL_RESOURCE_ATTRIBUTES scripts/test-all.sh` to only run tests cases whose names _contain_ one of the provided strings as a substring.
  The test cases are listed in the different `scripts/*.tests` files.
  Can be combined with `ARCHITECTURES`, `LIBC_FLAVORS` etc., cannot be combined with `TEST_CASES`.
* Set `VERBOSE=true` to set `OTEL_INJECTOR_LOG_LEVEL=debug` when running test cases and to always include the output from running the test case.
  Otherwise, the default log level (`error`) is used, and output is only printed to stdout when a test case fails.
* Set `INTERACTIVE=true` to get a shell into the container under test, instead of running a test.
  Best used when working on a test for one specific app/test set, you would usually want to combine this with something like `ARCHITECTURES=arm64 LIBC_FLAVORS=glibc TEST_SETS=dotnet INTERACTIVE=true scripts/test-all.sh` to narrow down the scope to one container under test.
* The `jvm-legacy` test set uses a legacy supplied [`vulhub/openjdk:oracle-jdk-6` image](https://hub.docker.com/layers/vulhub/openjdk/oracle-jdk-6/images/sha256-35e7972fd3bec182151ec5b61832197e1655609b6a7bf7babebda33318ef5eb1).
  It only supports `amd64` and `glibc`.
  Run it as `ARCHITECTURES=amd64 LIBC_FLAVORS=glibc TEST_SETS=jvm-legacy injector-integration-tests/scripts/test-all.sh`.
* The `ruby-versions` test set runs once per image listed in `ruby_versions_images` in [`scripts/run-tests-for-container.sh`](scripts/run-tests-for-container.sh), which covers CRuby from 2.7 to 4.0 from Docker Official Images, Linux distributions, Red Hat UBI, and source builds, as well as JRuby and TruffleRuby.
  The test cases derive their expectations from the Ruby in each image, so adding an image only takes a line in that list.
  Set `RUBY_VERSIONS_IMAGES` to a comma-separated list of image names to run only those, for example `TEST_SETS=ruby-versions RUBY_VERSIONS_IMAGES=ruby-3.1-bookworm,jruby-10 injector-integration-tests/scripts/test-all.sh`.
