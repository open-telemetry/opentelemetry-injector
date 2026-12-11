#!/usr/bin/env bash

# Copyright The OpenTelemetry Authors
# SPDX-License-Identifier: Apache-2.0

set -eu

cd "$(dirname "${BASH_SOURCE[0]}")"/../..

if [ -z "${ARCH:-}" ]; then
  ARCH=arm64
fi
if [ "$ARCH" = arm64 ]; then
  docker_platform=linux/arm64
  expected_cpu_architecture=aarch64
  injector_binary=libotelinject_arm64.so
elif [ "$ARCH" = amd64 ]; then
  docker_platform=linux/amd64
  expected_cpu_architecture=x86_64
  injector_binary=libotelinject_amd64.so
else
  echo "The architecture $ARCH is not supported."
  exit 1
fi

if [ -z "${LIBC:-}" ]; then
  LIBC=glibc
fi

if [ -z "${TEST_SET:-}" ]; then
  TEST_SET=default.tests
fi

if [[ "$TEST_SET" = "jvm-legacy.tests" && ( "$ARCH" != "amd64" || "$LIBC" != "glibc" ) ]]; then
  echo "skipping jvm-legacy.tests: the pinned Java 6 image supports only amd64/glibc"
  exit 0
fi

if [[ "$TEST_SET" = jvm-ibm8*.tests && "$ARCH" != "amd64" ]]; then
  echo "skipping $TEST_SET: IBM Java 8 images are not published for $ARCH"
  exit 0
fi

case "$TEST_SET" in
  jvm-openj9*.tests | jvm-graalvm*.tests | jvm-zing*.tests)
    if [[ "$LIBC" != "glibc" ]]; then
      echo "skipping $TEST_SET: this JVM image uses glibc"
      exit 0
    fi
    ;;
esac

# The images the ruby-versions test set runs on, one per entry, with the fields
#
#   <name> <libc flavor> <base image> <install-ruby.sh arguments>
#
# The test cases in ruby-versions.tests derive what to expect from the Ruby in the image, so they are the same for every
# image.
ruby_versions_images=(
  # Docker Official Images, Ruby built from source with --enable-shared (libruby.so).
  "ruby-3.1-bookworm glibc ruby:3.1-slim-bookworm none"
  "ruby-3.2-bookworm glibc ruby:3.2-slim-bookworm none"
  "ruby-3.3-bookworm glibc ruby:3.3-slim-bookworm none"
  "ruby-3.4-trixie glibc ruby:3.4-slim-trixie none"
  "ruby-4.0-trixie glibc ruby:4.0-slim-trixie none"
  "ruby-3.2-alpine musl ruby:3.2-alpine3.22 none"
  "ruby-3.4-alpine musl ruby:3.4-alpine3.22 none"

  # Distribution packages.
  "debian-12 glibc debian:bookworm-slim apt ruby"
  "debian-13 glibc debian:trixie-slim apt ruby"
  "ubuntu-20.04 glibc ubuntu:20.04 apt ruby"
  "ubuntu-22.04 glibc ubuntu:22.04 apt ruby"
  "ubuntu-24.04 glibc ubuntu:24.04 apt ruby"
  "almalinux-8 glibc almalinux:8 dnf-module ruby:3.3"
  "almalinux-9 glibc almalinux:9 dnf ruby"
  "almalinux-10 glibc almalinux:10 dnf ruby"
  # /usr/bin/ruby is a shell script that execs /usr/bin/ruby-mri.
  "fedora-42 glibc fedora:42 dnf ruby"
  "amazonlinux-2023 glibc amazonlinux:2023 dnf ruby3.2"
  "alpine-3.22 musl alpine:3.22 apk ruby"

  # Red Hat Universal Base Images: the Ruby builder images, and the base images with Ruby from the UBI repositories.
  "ubi8-ruby-31 glibc registry.access.redhat.com/ubi8/ruby-31 none"
  "ubi8-ruby-33 glibc registry.access.redhat.com/ubi8/ruby-33 none"
  "ubi9-ruby-30 glibc registry.access.redhat.com/ubi9/ruby-30 none"
  "ubi9-ruby-31 glibc registry.access.redhat.com/ubi9/ruby-31 none"
  "ubi9-ruby-33 glibc registry.access.redhat.com/ubi9/ruby-33 none"
  "ubi10-ruby-33 glibc registry.access.redhat.com/ubi10/ruby-33 none"
  "ubi8 glibc registry.access.redhat.com/ubi8/ubi dnf-module ruby:3.3"
  "ubi9 glibc registry.access.redhat.com/ubi9/ubi dnf ruby"
  "ubi9-minimal glibc registry.access.redhat.com/ubi9/ubi-minimal microdnf ruby"
  "ubi10 glibc registry.access.redhat.com/ubi10/ubi dnf ruby"

  # Statically linked CRuby (the ruby-build default, used by rbenv, asdf, and mise): the version symbol is in the
  # executable itself. Built from the source tarballs on ruby-lang.org, verified with the SHA-256 published there.
  "cruby-3.1.7-static glibc debian:bookworm-slim source 3.1.7 0556acd69f141ddace03fa5dd8d76e7ea0d8f5232edf012429579bcdaab30e7b"
  "cruby-3.4.13-static glibc debian:bookworm-slim source 3.4.13 d0d3bf3dd8c224a3c3b7ecd816a0f1b2cbcf4f87b5afcbdbe91d3fef177f351a"

  # Ruby implementations other than CRuby, which read RUBYOPT too, but must not be instrumented.
  "jruby-9.4 glibc jruby:9.4 none"
  "jruby-10 glibc jruby:10 none"
  "truffleruby-25 glibc ghcr.io/graalvm/truffleruby-community:25.0.0 none"
)

# The ruby-versions test set runs once per image of the current libc flavor in ruby_versions_images.
# RUBY_VERSIONS_IMAGES=<name>,<name> narrows it down to those images.
if [[ "$TEST_SET" = "ruby-versions.tests" && -z "${RUBY_VERSIONS_IMAGE:-}" ]]; then
  failed_ruby_versions_images=()
  for ruby_versions_image in "${ruby_versions_images[@]}"; do
    read -r name libc base_image _ <<< "$ruby_versions_image"
    if [[ "$libc" != "$LIBC" ]]; then
      continue
    fi
    if [[ -n "${RUBY_VERSIONS_IMAGES:-}" && ",$RUBY_VERSIONS_IMAGES," != *",$name,"* ]]; then
      continue
    fi
    echo "running test set ruby-versions.tests on $ARCH/$LIBC with the image $name"
    if ! RUBY_VERSIONS_IMAGE="$name" injector-integration-tests/scripts/run-tests-for-container.sh; then
      failed_ruby_versions_images+=("$name")
    fi
    # Each image of this test set is only used once; remove it to keep the disk from filling up. On CI, also remove
    # its base image, since the runners have limited disk space.
    docker rmi -f "otel-injector-test-$ARCH-$LIBC-ruby-versions-$name" > /dev/null 2>&1 || true
    if [[ "${CI:-}" = "true" ]]; then
      docker rmi -f "$base_image" > /dev/null 2>&1 || true
    fi
  done
  if [[ ${#failed_ruby_versions_images[@]} -gt 0 ]]; then
    echo "ruby-versions.tests failed on $ARCH/$LIBC with the images: ${failed_ruby_versions_images[*]}"
    exit 1
  fi
  exit 0
fi

# Note: Runtime-independent test sets like default.tests, sdk-does-not-exist.tests, and sdk-cannot-be-accessed.tests
# also use Node.js as the runtime for the container under test.
test_app="nodejs"
if [[ "$TEST_SET" = "bun.tests" ]]; then
  test_app="bun"
fi
if [[ "$TEST_SET" = "deno.tests" ]]; then
  test_app="deno"
fi
if [[ "$TEST_SET" = "nodejs-sea.tests" ]]; then
  test_app="nodejs-sea"
fi
if [[ "$TEST_SET" = "nodejs-libnode.tests" ]]; then
  test_app="nodejs-libnode"
fi
if [[ "$TEST_SET" = "dotnet.tests" ]]; then
  test_app="dotnet"
fi
if [[ "$TEST_SET" = "jvm.tests" ]]; then
  test_app="jvm"
fi
if [[ "$TEST_SET" = "jvm-openj9.tests" ]]; then
  test_app="jvm-openj9"
fi
if [[ "$TEST_SET" = "jvm-graalvm.tests" ]]; then
  test_app="jvm-graalvm"
fi
if [[ "$TEST_SET" = "jvm-zing.tests" ]]; then
  test_app="jvm-zing"
fi
if [[ "$TEST_SET" = "jvm-ibm8.tests" ]]; then
  test_app="jvm-ibm8"
fi
if [[ "$TEST_SET" = "jvm-legacy.tests" ]]; then
  test_app="jvm-legacy"
fi
if [[ "$TEST_SET" = "no-getenv-symbol.tests" ]]; then
  test_app="no-getenv-symbol"
fi
if [[ "$TEST_SET" = "python.tests" ]]; then
  test_app="python"
fi
if [[ "$TEST_SET" = "ruby.tests" || "$TEST_SET" = "ruby-versions.tests" ]]; then
  test_app="ruby"
fi
if [[ "$TEST_SET" = "no-libdl.tests" ]]; then
  test_app="no-libdl"
fi
if [[ "$TEST_SET" = "binary-validation.tests" ]]; then
  test_app="binary-validation"
fi
if [[ "$TEST_SET" = "copy-reloc.tests" ]]; then
  test_app="copy-reloc"
fi
if [[ "$TEST_SET" = "empty-gnu-hash-bucket.tests" ]]; then
  test_app="empty-gnu-hash-bucket"
fi
# A *-binary-scan test set runs in the image of the JVM test set it is named after, minus what names the version of
# its Java home (see injector-integration-tests/apps/jvm/Dockerfile).
remove_java_version=false
if [[ "$TEST_SET" = jvm*-binary-scan.tests ]]; then
  test_app="${TEST_SET%-binary-scan.tests}"
  remove_java_version=true
fi

# We also use the Node.js test app for non-runtime specific tests (e.g. injector-integration-tests/tests/default.tests
# etc.), so this is the default Dockerfile.
dockerfile_name="injector-integration-tests/apps/nodejs/Dockerfile"
image_name="otel-injector-test-$ARCH-$LIBC-$test_app"
if [[ "$TEST_SET" = "ruby-versions.tests" ]]; then
  image_name="$image_name-versions-$RUBY_VERSIONS_IMAGE"
fi
if [[ "$remove_java_version" = "true" ]]; then
  image_name="$image_name-binary-scan"
fi

base_image_run=unknown
base_image_build=unknown
case "$test_app" in
  "bun")
    dockerfile_name="injector-integration-tests/apps/bun/Dockerfile"
    base_image_run=oven/bun:1.4.5-debian
    if [[ "$LIBC" = "musl" ]]; then
      base_image_run=oven/bun:1.4.5-alpine
    fi
    ;;
  "deno")
    dockerfile_name="injector-integration-tests/apps/deno/Dockerfile"
    base_image_run=denoland/deno:debian-2.9.8
    if [[ "$LIBC" = "musl" ]]; then
      base_image_run=denoland/deno:alpine-2.9.8
    fi
    ;;
  "dotnet")
    dockerfile_name="injector-integration-tests/apps/dotnet/Dockerfile"
    base_image_build=mcr.microsoft.com/dotnet/sdk:9.0-bookworm-slim
    base_image_run=mcr.microsoft.com/dotnet/runtime:9.0-bookworm-slim
    if [[ "$LIBC" = "musl" ]]; then
      base_image_build=mcr.microsoft.com/dotnet/sdk:9.0-alpine
      base_image_run=mcr.microsoft.com/dotnet/runtime:9.0-alpine
    fi
    ;;
  "jvm")
    dockerfile_name="injector-integration-tests/apps/jvm/Dockerfile"
    base_image_build=maven:3.9-eclipse-temurin-21
    base_image_run=eclipse-temurin:21-jre
    if [[ "$LIBC" = "musl" ]]; then
      base_image_build=maven:3.9-eclipse-temurin-21-alpine
      base_image_run=eclipse-temurin:21-jre-alpine
    fi
    ;;
  "jvm-openj9")
    dockerfile_name="injector-integration-tests/apps/jvm/Dockerfile"
    base_image_build=maven:3.9-eclipse-temurin-21
    base_image_run=ibm-semeru-runtimes:open-21-jre-jammy
    ;;
  "jvm-graalvm")
    dockerfile_name="injector-integration-tests/apps/jvm/Dockerfile"
    base_image_build=maven:3.9-eclipse-temurin-21
    base_image_run=ghcr.io/graalvm/jdk-community:21
    ;;
  "jvm-zing")
    dockerfile_name="injector-integration-tests/apps/jvm/Dockerfile"
    base_image_build=maven:3.9-eclipse-temurin-21
    base_image_run=azul/prime:21
    ;;
  "jvm-ibm8")
    dockerfile_name="injector-integration-tests/apps/jvm/Dockerfile"
    base_image_build=maven:3.9-eclipse-temurin-21
    base_image_run=ibmjava:8-jre
    if [[ "$LIBC" = "musl" ]]; then
      # Last published in 2022, so this also covers an older IBM Java 8 service release.
      base_image_run=ibmjava:8-jre-alpine
    fi
    ;;
  "jvm-legacy")
    dockerfile_name="injector-integration-tests/apps/jvm-legacy/Dockerfile"
    base_image_build=eclipse-temurin:8-jdk
    # Pin by digest: this image is an archived Java 6 runtime that nothing refreshes, and the build arg below
    # overrides whatever default the Dockerfile carries, so the digest has to be here to take effect.
    base_image_run=vulhub/openjdk:oracle-jdk-6@sha256:35e7972fd3bec182151ec5b61832197e1655609b6a7bf7babebda33318ef5eb1
    ;;
  "nodejs")
    base_image_run=node:22.15.0-bookworm-slim
    if [[ "$LIBC" = "musl" ]]; then
      base_image_run=node:22.15.0-alpine3.21
    fi
    ;;
  "nodejs-sea")
    dockerfile_name="injector-integration-tests/apps/nodejs-sea/Dockerfile"
    base_image_run=node:22.15.0-bookworm-slim
    if [[ "$LIBC" = "musl" ]]; then
      base_image_run=node:22.15.0-alpine3.21
    fi
    ;;
  "nodejs-libnode")
    dockerfile_name="injector-integration-tests/apps/nodejs-libnode/Dockerfile"
    # We do not provide a musl variant: Alpine builds Node.js as a single executable, and the tests themselves skip for
    # LIBC=musl.
    base_image_run=debian:bookworm-slim
    ;;
  "python")
    dockerfile_name="injector-integration-tests/apps/python/Dockerfile"
    base_image_run=python:3.14-slim-bookworm
    if [[ "$LIBC" = "musl" ]]; then
      base_image_run=python:3.14-alpine3.23
    fi
    ;;
  "ruby")
    dockerfile_name="injector-integration-tests/apps/ruby/Dockerfile"
    base_image_run=ruby:3.3-slim
    if [[ "$LIBC" = "musl" ]]; then
      base_image_run=ruby:3.3-alpine
    fi
    if [[ "$TEST_SET" = "ruby-versions.tests" ]]; then
      ruby_versions_entry=""
      for ruby_versions_image in "${ruby_versions_images[@]}"; do
        if [[ "${ruby_versions_image%% *}" = "$RUBY_VERSIONS_IMAGE" ]]; then
          ruby_versions_entry=$ruby_versions_image
        fi
      done
      if [[ -z "$ruby_versions_entry" ]]; then
        echo "Unknown image for the ruby-versions test set: $RUBY_VERSIONS_IMAGE"
        exit 1
      fi
      read -r _ _ base_image_run ruby_install <<< "$ruby_versions_entry"
    fi
    ;;
  "no-getenv-symbol")
    dockerfile_name="injector-integration-tests/apps/no-getenv-symbol/Dockerfile"
    base_image_run=golang:1.26.3-trixie
    # We do not provide a different base image depending on the libc flavor, the point of this test scenario is to test
    # an app that depends on no libc whatsoever, so the test is the same for LIBC=musl and LIBC=glibc.
    ;;
  "no-libdl")
    dockerfile_name="injector-integration-tests/apps/no-libdl/Dockerfile"
    # UBI 8 provides glibc 2.28 (i.e. < 2.34, where libdl was still separate from libc), see the Dockerfile.
    base_image_run=registry.access.redhat.com/ubi8/ubi:8.10
    # We do not provide a different base image depending on the libc flavor: the tests themselves skip for LIBC=musl
    # because musl uses a different libc-detection path that is not affected by this bug.
    ;;
  "binary-validation")
    dockerfile_name="injector-integration-tests/apps/binary-validation/Dockerfile"
    base_image_run=debian:bookworm-slim
    ;;
  "copy-reloc")
    dockerfile_name="injector-integration-tests/apps/copy-reloc/Dockerfile"
    # node:16-bullseye-slim provides Debian Bullseye (glibc 2.31, i.e. < 2.34) plus a node binary whose
    # /usr/local/bin/node carries an R_*_COPY relocation on __environ. We do not provide a musl variant
    # because the tests themselves skip for LIBC=musl: the bug is in the glibc-specific fallback path.
    base_image_run=node:16-bullseye-slim
    ;;
  "empty-gnu-hash-bucket")
    dockerfile_name="injector-integration-tests/apps/empty-gnu-hash-bucket/Dockerfile"
    # UBI 8 provides glibc 2.28 (i.e. < 2.34, so /proc/self/maps shows libc-2.28.so, not libc.so.6), see the Dockerfile.
    base_image_run=registry.access.redhat.com/ubi8/ubi:8.10
    # We do not provide a different base image depending on the libc flavor: the tests themselves skip for
    # LIBC=musl because musl uses a different libc-detection path that is not affected by this bug.
    ;;
  *)
    echo "Unknown test app: $test_app"
    exit 1
    ;;
esac



create_sdk_dummy_files_script="scripts/create-sdk-dummy-files.sh"
if [[ "$TEST_SET" = "sdk-does-not-exist.tests" ]]; then
  create_sdk_dummy_files_script="scripts/create-no-sdk-dummy-files.sh"
elif [[ "$TEST_SET" = "sdk-cannot-be-accessed.tests" ]]; then
  create_sdk_dummy_files_script="scripts/create-inaccessible-sdk-dummy-files.sh"
fi

docker rmi -f "$image_name" 2> /dev/null || true

set -x
docker build \
  --platform "$docker_platform" \
  --build-arg "base_image_build=${base_image_build}" \
  --build-arg "base_image_run=${base_image_run}" \
  --build-arg "injector_binary=${injector_binary}" \
  --build-arg "create_sdk_dummy_files_script=${create_sdk_dummy_files_script}" \
  --build-arg "remove_java_version=${remove_java_version}" \
  --build-arg "ruby_install=${ruby_install:-none}" \
  . \
  -f "$dockerfile_name" \
  -t "$image_name"
{ set +x; } 2> /dev/null

docker_run_extra_options=""
docker_run_extra_arguments=""
if [ "${INTERACTIVE:-}" = "true" ]; then
  docker_run_extra_options="--interactive --tty"
  if [ "$LIBC" = glibc ]; then
    docker_run_extra_arguments=/bin/bash
  elif [ "$LIBC" = musl ]; then
    docker_run_extra_arguments=/bin/sh
  else
    echo "The libc flavor $LIBC is not supported."
    exit 1
  fi
fi

if [ "$LIBC" = "musl" ]; then
  dotnet_arch="linux-musl-${ARCH/amd64/x64}"
else
  dotnet_arch="linux-${ARCH/amd64/x64}"
fi

set -x
# shellcheck disable=SC2086
docker run $docker_run_extra_options \
  --rm \
  --platform "$docker_platform" \
  --env EXPECTED_CPU_ARCHITECTURE="$expected_cpu_architecture" \
  --env LIBC_FLAVOR="$LIBC" \
  --env DOTNET_ARCH="$dotnet_arch" \
  --env TEST_SET="$TEST_SET" \
  --env TEST_CASES="${TEST_CASES:-}" \
  --env TEST_CASES_CONTAINING="${TEST_CASES_CONTAINING:-}" \
  --env VERBOSE="${VERBOSE:-}" \
  "$image_name" \
  $docker_run_extra_arguments
{ set +x; } 2> /dev/null
