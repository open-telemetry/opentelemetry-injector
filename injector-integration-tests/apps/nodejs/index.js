// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

const process = require('node:process');
const { spawnSync } = require('node:child_process');

function echoEnvVar(envVarName) {
  const envVarValue = process.env[envVarName];
  if (!envVarValue) {
    process.stdout.write(`${envVarName}: -`);
  } else {
    process.stdout.write(`${envVarName}: ${envVarValue}`);
  }
}

function echoGlobalProperty(name) {
  const value = global[name];
  if (!value) {
    process.stdout.write(`${name}: -`);
  } else {
    process.stdout.write(`${name}: ${value}`);
  }
}

function main() {
  const command = process.argv[2];
  if (!command) {
    console.error('error: not enough arguments, the command for the app under test needs to be specifed');
    process.exit(1);
  }

  switch (command) {
    case 'non-existing':
      echoEnvVar('DOES_NOT_EXIST');
      break;
    case 'existing':
      echoEnvVar('TEST_VAR');
      break;
    case 'node-options':
      echoEnvVar('NODE_OPTIONS');
      break;
    case 'node-options-twice':
      echoEnvVar('NODE_OPTIONS');
      process.stdout.write('; ');
      echoEnvVar('NODE_OPTIONS');
      break;
    case 'verify-auto-instrumentation-agent-has-been-injected':
      echoGlobalProperty('otel_injector_nodejs_no_op_agent_has_been_loaded');
      break;
    case 'otel-resource-attributes':
      echoEnvVar('OTEL_RESOURCE_ATTRIBUTES');
      break;
    case 'verify-process-pid': {
      const processPid = process.env.OTEL_RESOURCE_ATTRIBUTES
        ?.split(',')
        .find((attribute) => attribute.startsWith('process.pid='))
        ?.slice('process.pid='.length);
      process.stdout.write(`process.pid matches process.pid: ${processPid === String(process.pid)}`);
      break;
    }
    case 'spawn-process-pid': {
      const child = spawnSync(process.execPath, [__filename, 'verify-process-pid'], { encoding: 'utf8' });
      if (child.error) throw child.error;
      process.stdout.write(child.stdout);
      break;
    }
    case 'java-tool-options':
      echoEnvVar('JAVA_TOOL_OPTIONS');
      break;
    case 'dotnet-startup-hooks':
      echoEnvVar('DOTNET_STARTUP_HOOKS');
      break;
    case 'rubyopt':
      echoEnvVar('RUBYOPT');
      break;
    case 'otel-ruby-additional-gem-path':
      echoEnvVar('OTEL_RUBY_ADDITIONAL_GEM_PATH');
      break;
    case 'custom-env-var':
      echoEnvVar(process.argv[3]);
      break;
    default:
      console.error(`unknown test app command: ${command}`);
      process.exit(1);
  }
}

main();
