#!/usr/bin/env sh

# Copyright The OpenTelemetry Authors
# SPDX-License-Identifier: Apache-2.0

# Installs Ruby into the image under test for the ruby-versions test set. Usage:
#
#   install-ruby.sh none                       Ruby is already installed
#   install-ruby.sh apt|dnf|microdnf|apk <package>
#   install-ruby.sh dnf-module <module:stream> e.g. ruby:3.3 on RHEL 8 and its derivatives
#   install-ruby.sh source <version> <sha256>  statically linked CRuby from the ruby-lang.org source tarball (Debian)

set -eu

kind=$1
shift

case "$kind" in
  none)
    ;;
  apt)
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$1" > /dev/null
    rm -rf /var/lib/apt/lists/*
    ;;
  dnf)
    dnf install -y -q "$1"
    dnf clean all
    ;;
  dnf-module)
    dnf module enable -y -q "$1"
    dnf install -y -q ruby
    dnf clean all
    ;;
  microdnf)
    microdnf install -y "$1"
    microdnf clean all
    ;;
  apk)
    apk add --no-cache "$1"
    ;;
  source)
    version=$1
    sha256=$2
    build_dependencies="ca-certificates curl gcc make libc6-dev libyaml-dev zlib1g-dev libffi-dev"
    apt-get update -qq
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends $build_dependencies > /dev/null
    mkdir -p /tmp/ruby-build
    cd /tmp/ruby-build
    curl -fsSL -o ruby.tar.gz "https://cache.ruby-lang.org/pub/ruby/${version%.*}/ruby-${version}.tar.gz"
    echo "$sha256  ruby.tar.gz" | sha256sum -c -
    tar -xzf ruby.tar.gz --strip-components=1
    # Without --enable-shared, libruby is linked statically into the ruby executable.
    ./configure --prefix=/usr/local --disable-install-doc > /dev/null
    make -j"$(nproc)" > /dev/null
    make install > /dev/null
    cd /
    rm -rf /tmp/ruby-build
    ;;
  *)
    echo "install-ruby.sh: unknown installation kind: $kind"
    exit 1
    ;;
esac

ruby --version
