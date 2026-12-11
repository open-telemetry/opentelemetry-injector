# Copyright The OpenTelemetry Authors
# SPDX-License-Identifier: Apache-2.0

ARG base_image_run="ruby:3.3-slim"
FROM ${base_image_run}

# Some images of the ruby-versions test set, like the Red Hat UBI Ruby builder images, run as an unprivileged user.
USER 0

# Installs Ruby for the images of the ruby-versions test set that do not ship it, see ruby_versions_images in
# injector-integration-tests/scripts/run-tests-for-container.sh and install-ruby.sh.
ARG ruby_install=none
COPY injector-integration-tests/apps/ruby/install-ruby.sh /usr/local/bin/install-ruby.sh
RUN sh /usr/local/bin/install-ruby.sh ${ruby_install}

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

RUN mkdir -p /etc/opentelemetry/injector/conf.d && chmod -R 777 /etc/opentelemetry

WORKDIR /usr/src/otel/injector/

COPY injector-integration-tests/apps/ruby/no-op-agent no-op-agent

COPY injector-integration-tests/apps/ruby app

COPY injector-integration-tests/scripts/*.sh scripts/
COPY injector-integration-tests/tests/*.tests tests/
COPY injector-integration-tests/common/ common/
COPY injector-integration-tests/common/injector.custom-location.conf /custom/config/path/injector.conf
COPY injector-integration-tests/common/injector.ruby-minimum-version.conf /custom/config/path/ruby-minimum.conf

RUN ${create_sdk_dummy_files_script}

COPY dist/${injector_binary} /injector/libotelinject.so

# Reset the entry point of images like the UBI builder images, which would otherwise wrap the test run.
ENTRYPOINT []
CMD ["scripts/run-tests-within-container.sh"]
