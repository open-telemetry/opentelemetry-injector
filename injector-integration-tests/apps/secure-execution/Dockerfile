# Copyright The OpenTelemetry Authors
# SPDX-License-Identifier: Apache-2.0

# Test image for the injector in secure-execution mode (AT_SECURE), i.e. in setuid/setgid programs and programs with
# file capabilities, see GHSA-c345-qx5j-77x6.
#
# On real hosts, the injector gets into setuid programs via /etc/ld.so.preload. This image does not use
# /etc/ld.so.preload, because that would also load the injector into the processes of the test harness, which do not
# run in secure-execution mode and would pass on environment variables they have modified to the program under test.
# Instead, the test cases use glibc's rules for LD_PRELOAD in secure-execution mode: a library name without a slash is
# preloaded if the library is located in a standard search directory and has the set-user-ID mode bit set. The
# injector code paths that are exercised are the same in both cases.
#
# The image runs as root (the test harness needs to reset /etc/opentelemetry/injector between test cases), the test
# cases drop to the unprivileged user "unprivileged" (uid 1000) via setpriv to run the program under test.

ARG base_image_build="debian:bookworm-slim"
ARG base_image_run="debian:bookworm-slim"

FROM ${base_image_build} AS build
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev
COPY injector-integration-tests/apps/secure-execution/print-env.c /build/print-env.c
# Export the dummy node::Start symbol from print-env, so that the injector recognizes it as Node.js (see print-env.c).
RUN gcc -Wl,--export-dynamic-symbol=_ZN4node5StartEiPPc -o /build/print-env /build/print-env.c

FROM ${base_image_run}

ARG injector_binary
RUN if [ -z "$injector_binary" ]; then \
      echo "Error: build argument injector_binary is required but not set."; \
      exit 1; \
    fi

ARG create_sdk_dummy_files_script
RUN if [ -z "$create_sdk_dummy_files_script" ]; then \
      echo "Error: build argument create_sdk_dummy_files_script is required but not set."; \
      exit 1; \
    fi

# Note: In contrast to the other test images, /etc/opentelemetry is not made world-writable here, the configuration in
# /etc/opentelemetry/injector must only be writable by root for the secure-execution test cases to be meaningful.
RUN mkdir -p /etc/opentelemetry/injector/conf.d

WORKDIR /usr/src/otel/injector/

COPY injector-integration-tests/apps/nodejs/no-op-agent no-op-agent

COPY injector-integration-tests/scripts/*.sh scripts/
COPY injector-integration-tests/tests/*.tests tests/
# Use a dedicated trusted configuration without conf.d drop-ins instead of injector-integration-tests/common/, see
# injector.conf. scripts/reset-config-file-directory.sh restores /etc/opentelemetry/injector from common/ before every
# test case.
COPY injector-integration-tests/apps/secure-execution/injector.conf common/injector.conf

RUN scripts/create-config-file-directory.sh
# A dummy Java agent, installed as /usr/lib/opentelemetry/jvm/javaagent.jar by the create_sdk_dummy_files_script. The
# injector only checks that the file exists, since the programs under test are not JVMs.
RUN touch no-op-agent/no-op-agent.jar
RUN ${create_sdk_dummy_files_script}

# The unprivileged user that runs the program under test.
RUN useradd --uid 1000 --user-group --no-create-home unprivileged

# The program under test, once as a regular executable and once as setuid-root executable.
COPY --from=build /build/print-env /usr/local/bin/print-env
COPY --from=build /build/print-env /usr/local/bin/print-env-setuid
RUN chown root:root /usr/local/bin/print-env /usr/local/bin/print-env-setuid \
    && chmod 0755 /usr/local/bin/print-env \
    && chmod 4755 /usr/local/bin/print-env-setuid

# Files that only root can read. The content mimics /etc/shadow and a credentials file. All secret values contain the
# marker "SECRET", the test cases verify that this marker never shows up in the output of the program under test.
RUN mkdir -p /root/secret.d \
    && printf 'root:$6$SECRETHASH$xyz:19000:0:99999:7:::\nAWS_SECRET_ACCESS_KEY=SECRETKEY123\nnot a key value pair SECRETLINE\n' \
      > /root/secret.conf \
    && cp /root/secret.conf /root/secret.d/secret.conf \
    && chmod 0700 /root /root/secret.d \
    && chmod 0600 /root/secret.conf /root/secret.d/secret.conf

# Files owned by the unprivileged user: an agent, configuration files and a malformed configuration file.
RUN mkdir -p /srv/unprivileged/agent /srv/unprivileged/conf.d \
    && cp no-op-agent/index.js /srv/unprivileged/agent/register.js \
    && printf 'nodejs_auto_instrumentation_agent_path=/srv/unprivileged/agent/register.js\n' \
      > /srv/unprivileged/conf.d/nodejs.conf \
    && printf 'auto_instrumentation_disabled=nodejs\n' > /srv/unprivileged/disable-nodejs.conf \
    && printf 'not a key value pair SHOULDNOTSHOW\nunknown_key=SHOULDNOTSHOW\nOTEL_X="unbalanced SHOULDNOTSHOW\n' \
      > /srv/unprivileged/malformed.conf \
    && chown -R unprivileged:unprivileged /srv/unprivileged

# The injector binary: /injector/libotelinject.so is used by the test harness, /usr/lib/libotelinject.so (with the
# set-user-ID mode bit) is used for preloading the injector into the program under test.
COPY dist/${injector_binary} /injector/libotelinject.so
COPY dist/${injector_binary} /usr/lib/libotelinject.so
RUN chown root:root /usr/lib/libotelinject.so && chmod 4755 /usr/lib/libotelinject.so

CMD ["scripts/run-tests-within-container.sh"]
